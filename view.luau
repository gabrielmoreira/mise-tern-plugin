--!nonstrict
-- The node trees panel.luau draws, as a pure function of the store. A rail names the screens; each has a fixed top (title,
-- search, tabs, what runs now) over one scrolling body. Every click is an action `name` or `name=value`.

local Store = require("./store")
local Model = require("./model")
local Plan = require("./plan")
local Locate = require("./locate")
local Moments = require("./moments")
local Redaction = require("./redaction")
local Cli = require("./misecli")


-- Tern's constructors stop at the first nil of a child list and lose the rest without an error, and "this child only when"
-- leaves such a nil. These close the gaps first.
local function dense(list)
	if not list then return nil end
	local out = {}
	for i = 1, table.maxn(list) do
		if list[i] ~= nil then table.insert(out, list[i]) end
	end
	return out
end

local ui = setmetatable({
	row = function(list) return tern.ui.row(dense(list)) end,
	col = function(list) return tern.ui.col(dense(list)) end,
	node = function(kind, props, list) return tern.ui.node(kind, props, dense(list)) end,
}, { __index = tern.ui })
local View = {}

local plural = Model.plural

-- Building blocks -------------------------------------------------------------------------------------------------

local function role(name: string): string
	return "mise." .. name
end

local function with(node, props)
	local p = node.p or {}
	for k, v in props do p[k] = v end
	node.p = p
	return node
end

local function button(text: string, action: string?, props)
	local p = { actions = { click = action }, size = "sm", variant = "quiet", role = if action then role("btn:" .. action) else nil }
	for k, v in props or {} do p[k] = v end
	return ui.button(text, p)
end

local function text(value: string, class: string?, style: string?)
	return with(ui.text(ui.span(value, style)), { class = class })
end

local function hint(value: string)
	return with(ui.text(ui.span(value, "muted")), { role = role("hint") })
end

local function row(class: string, kids)
	return with(ui.row(kids), { class = class })
end

local function col(class: string, kids)
	return with(ui.col(kids), { class = class })
end

local function clicked(node, action: string, title: string?)
	return with(node, { actions = { click = action }, role = role("btn:" .. action), title = title })
end

local function empty(icon: string, title: string, note: string?, action)
	return col("empty", { ui.node("icon", { name = icon }), text(title, nil, "strong"), if note then hint(note) else nil, action })
end

-- One of a few, side by side: { { value, label } }.
local function segments(action: string, options, value: string)
	local kids = {}
	for _, o in options do table.insert(kids, button(o[2], action .. o[1], { on = o[1] == value })) end
	return row("segments", kids)
end

local function tabs(action: string, options, value: string)
	local kids = {}
	for _, o in options do table.insert(kids, button(o[2], action .. o[1], { look = "tab", on = o[1] == value, count = o[3] })) end
	return with(row("texttabs", kids), { key = "tabs" })
end

local function head2(title: string, tail)
	return row("head2", { text(title, "cut"), tail })
end

local function section(title: string, tail)
	return with(ui.row({ text(title, "cut"), tail }), { role = role("section") })
end

local function fact_list(facts)
	local items = {}
	for _, f in facts do
		if f[2] and f[2] ~= "" then table.insert(items, { k = { ui.span(f[1], "muted") }, v = { ui.span(f[2], f[3]) } }) end
	end
	return ui.node("kv", { items = items })
end

local function check(label: string, action: string, on: boolean, title: string?)
	return button(label, action, { check = on, title = title })
end

local function bounded(value: string, limit: number): string
	local n = utf8.len(value)
	if n == nil or n <= limit then return value end
	return string.sub(value, 1, (utf8.offset(value, limit + 1) :: number) - 1) .. "…"
end

local function ago(at: number): string
	local d = math.max(0, os.time() - at)
	if d < 60 then return "just now" end
	if d < 3600 then return math.floor(d / 60) .. " min ago" end
	if d < 86400 then return math.floor(d / 3600) .. " h ago" end
	local days = math.floor(d / 86400)
	return if days == 1 then "yesterday" else days .. " days ago"
end

local function duration(ms: number?): string?
	if not ms then return nil end
	local s = ms / 1000
	if s < 10 then return string.format("%.1f s", s) end
	if s < 100 then return math.floor(s + 0.5) .. " s" end
	return math.floor(s / 60) .. " min " .. math.floor(s % 60) .. " s"
end

-- A path as people write it: "~" for the home folder.
local function short_path(path: string): string
	local home = tern.getenv("USERPROFILE") or tern.getenv("HOME")
	local value = string.gsub(path, "\\", "/")
	if home and home ~= "" then
		home = string.gsub(home, "\\", "/")
		if string.lower(string.sub(value, 1, #home)) == string.lower(home) and string.find(string.sub(value, #home + 1, #home + 1), "^/?$") then
			return "~" .. string.sub(value, #home + 1)
		end
	end
	return value
end

local function folder_name(S): string
	return if S.cwd then Model.basename(string.gsub(S.cwd, "[/\\]+$", "")) else "No folder"
end

-- Row ids hold paths, and the panel reads "/" in a key as nesting.
function View.key_of(id: string): string
	return "r:" .. Model.hash(id)
end

-- Errors ---------------------------------------------------------------------------------------------------------

local ERROR_TITLE = {
	NOT_FOUND = "mise was not found",
	TIMEOUT = "mise took too long",
	BAD_OUTPUT = "mise printed something unexpected",
	UNTRUSTED_CONFIG = "A config file is not trusted",
	TOOL_NOT_FOUND = "mise does not know that tool",
	NETWORK = "mise could not reach the network",
}

local function error_card(e, key: string, retry)
	local title = ERROR_TITLE[e.code] or "mise failed"
	local message = Redaction.text(e.message or "The operation failed.")
	local detail = if e.stderr_tail and e.stderr_tail ~= "" then Redaction.text(e.stderr_tail) else nil
	local body = { ui.text(message), if detail then ui.code(detail) else nil }
	table.insert(body, ui.row({ retry, button("Copy details", "copy=" .. table.concat({ title, "Code: " .. tostring(e.code), message, detail }, "\n"), { icon = "copy", role = role("btn:copy") }) }))
	return ui.node("card", { key = key, tone = "error", icon = "warn", head = { ui.span(title, "strong") }, meta = { ui.span(tostring(e.code), "muted") } }, body)
end

-- What a dataset shows before it has a value; nil when it has one or the read failed after one.
local function waiting(S, key: string, label: string)
	local d = Store.state(S, key)
	if d.value ~= nil then return nil end
	if d.status == "error" then return error_card(d.error, "err-" .. key, button("Try again", "refresh", { icon = "refresh", variant = "default" })) end
	if d.status == "nocwd" then return empty("folder", "No folder yet", "Focus a terminal and this panel shows what its folder uses.") end
	return ui.progress(nil, label)
end

-- Frame: rail, headers, what runs now --------------------------------------------------------------------------------

local NAV = {
	{ "Project", "home", "home" }, { "Tools", "tools", "package" }, { "Tasks", "tasks", "play" },
	{ "Config files", "config", "file" }, { "Activity", "activity", "clock" },
}

local function rail(S)
	local missing = 0
	for _, r in (Store.rows(S, "merged")) or {} do if r.state == "missing" then missing += 1 end end
	local kids = {}
	for _, item in NAV do
		local n = if item[2] == "tools" and missing > 0 then missing else nil
		table.insert(kids, button("", "tab=" .. item[2], {
			icon = item[3], on = S.tab == item[2], key = "nav-" .. item[2], count = n, tone = if n then "warning" else nil,
			title = item[1] .. (if n then "\n" .. n .. " missing" else ""),
		}))
	end
	table.insert(kids, with(ui.col({}), { role = role("rail-gap") }))
	table.insert(kids, button("", "tab=settings", { icon = "sliders", on = S.tab == "settings", key = "nav-settings", title = "Settings" }))
	return with(ui.col(kids), { role = role("rail"), key = "rail" })
end

local function folder_menu(S, label: string)
	local pinned = S.pinned_cwd ~= nil
	return ui.node("menu", { key = "folder", text = label, title = (S.cwd or "No terminal is focused") .. "\n" .. (if pinned then "Stays on this folder" else "Follows the selected tab") }, {
		button("Follow the selected tab", "folder.follow", { tick = not pinned }),
		button("Stay on this folder", "folder.stay", { tick = pinned }),
		ui.node("sep", {}),
		button("Copy path", "copy=" .. tostring(S.cwd), { icon = "copy", role = role("btn:copy-path") }),
	})
end

local function more_menu()
	return ui.node("menu", { key = "more", icon = "more", title = "More" }, {
		button("Check for updates", "load.outdated", { icon = "arrow-up" }),
		button("About this mise", "tab=overview", { icon = "info" }),
		button("Prune unused versions…", "prune", { icon = "trash" }),
		ui.node("sep", {}),
		button("Choose mise…", "exe.choose", { icon = "folder" }),
	})
end

local function reload(S)
	local busy = false
	for _, d in S.ds do if d.status == "loading" then busy = true end end
	return button("", "refresh", { icon = "refresh", key = "refresh", title = "Read from mise again", busy = busy })
end

local TITLE = { tools = "Tools", tasks = "Tasks", config = "Config", activity = "Activity", settings = "Settings", overview = "About this mise" }

local function header(S)
	local tools = {}
	if S.tab ~= "settings" and S.tab ~= "activity" then
		if S.tab ~= "overview" then table.insert(tools, folder_menu(S, folder_name(S))) end
		table.insert(tools, more_menu())
		table.insert(tools, reload(S))
	end
	local off = if S.setup.status ~= "ok" then "mise is not available" else nil
	if S.tab == "tools" then table.insert(tools, button("", "add", { icon = "plus", variant = "default", title = "Add a tool", disabled = off }))
	elseif S.tab == "tasks" then table.insert(tools, button("", "task.new", { icon = "plus", variant = "default", title = "New task", disabled = off or (if S.cwd then nil else "No folder is in focus") })) end
	return with(ui.row({ with(text(TITLE[S.tab]), { role = role("screen") }), with(ui.row(tools), { role = role("tools") }) }), { role = role("header"), key = "header" })
end

local function hero(S)
	return with(col("hero", {
		row("hero-top", { with(text(folder_name(S), "hero-name cut"), { title = S.cwd }), more_menu(), reload(S) }),
		if S.cwd then folder_menu(S, (if S.pinned_cwd then "Pinned: " else "") .. short_path(S.cwd)) else hint("Focus a terminal and this page shows its folder."),
	}), { key = "hero" })
end

-- One line per change or task that is running, waits or failed, here and in the status bar's card. `now` adds for how long
-- it has been running; `show`: the action that opens the dialog of one that runs in a panel.
function View.job_row(job, jobs, now: number?, show: string?)
	local lead, title = ui.progress(nil, {}), job.title
	local acts = {}
	if job.state == "failed" then
		lead, title = ui.node("icon", { name = "warn", small = true }), job.title .. " failed" .. (if job.status then " (exit " .. job.status .. ")" else "")
	elseif job.state == "waiting" then
		local other = Model.conflict(job.kind, jobs)
		lead, title = ui.node("icon", { name = "clock", small = true }), job.title .. (if other and other.id ~= job.id then " waits for " .. other.title else " waits")
	end
	if show then table.insert(acts, button("Show", show, { title = "What it says" })) end
	if job.pane then table.insert(acts, button("Show", "job.show=" .. job.id, { title = "Go to its terminal" })) end
	if job.state == "running" and not job.panel then
		table.insert(acts, button("", "job.stop=" .. job.id, { icon = "stop", title = "Stop (Ctrl+C)", disabled = if job.stopping then "Stopping" else nil }))
	elseif job.state == "failed" or job.state == "waiting" then
		table.insert(acts, button("", "job.dismiss=" .. job.id, { icon = "x", title = if job.state == "waiting" then "Cancel" else "Dismiss" }))
	end
	local side = {}
	if job.place then table.insert(side, job.place) end
	table.insert(side, Model.job_time(job, now))
	local kids = { lead, with(text(title, "job-title cut"), { title = job.command }), with(text(table.concat(side, " · "), "job-side", "muted"), { title = job.cwd }) }
	return with(row("job " .. job.state, table.move(acts, 1, #acts, 4, kids)), { key = "job:" .. job.id, role = role("job") })
end

local function jobs_block(S)
	local jobs = Store.jobs()
	if #jobs == 0 then return nil end
	local kids = {}
	for _, job in jobs do table.insert(kids, View.job_row(job, jobs, nil, if job.panel and S.running and not S.dialog then "dialog.show" else nil)) end
	return with(col("jobs", kids), { key = "jobs", role = role("jobs") })
end

local function warning_card(key: string, title: string, body)
	return ui.node("card", { key = key, tone = "warning", icon = "warn", head = { ui.span(title, "strong") } }, body)
end

-- What stands between the plugin and mise: setup, a drifted environment, an untrusted config.
local function alerts(S)
	local out = {}
	if S.setup.status == "loading" then
		table.insert(out, ui.progress(nil, "Looking for mise…"))
	elseif S.setup.status == "missing" then
		local steps = {}
		for _, st in (S.setup.info and S.setup.info.steps) or {} do
			table.insert(steps, { tostring(st.label or st.where or st[1] or ""), tostring(st.result or st.status or st[2] or ""), "mono" })
		end
		table.insert(out, warning_card("missing", "mise was not found", {
			ui.text("The plugin runs mise to read and change your tools. It looked here and found nothing:"),
			if #steps > 0 then fact_list(steps) else nil,
			ui.row({ button("Choose mise…", "exe.choose", { variant = "primary", icon = "folder" }), button("Try again", "refresh") }),
		}))
	end
	if S.drift and #S.drift > 0 and tern.kv.get("mise.driftHidden") ~= Store.drift_signature(S) then
		local facts = {}
		for _, d in S.drift do table.insert(facts, { d.name, (d.live or "unset here") .. ", saved as " .. d.saved, "mono" }) end
		table.insert(out, warning_card("drift", "Environment differs from your saved settings", {
			ui.text("These variables are saved for your user but Tern was started without them, so mise here may look in other folders than your shell does. Restart Tern after changing them."),
			fact_list(facts),
			ui.row({ button("Hide until it changes", "drift.hide", { title = "Shown again if the saved values change" }) }),
		}))
	end
	if S.untrusted then
		local path = if type(S.untrusted) == "string" then S.untrusted else nil
		table.insert(out, warning_card("untrusted", "Untrusted config", {
			ui.text(if path then ("mise will not read " .. short_path(path) .. " until you trust it.") else "mise refused to read a config file here until you trust it."),
			if path then ui.row({ button("Trust…", "trust=" .. path, { variant = "primary" }), button("Open file", "open=" .. path, { icon = "file" }) }) else nil,
		}))
	end
	return out
end

-- Tool rows ----------------------------------------------------------------------------------------------------------

local function version_spans(r)
	if r.state == "missing" then return { ui.span("Missing", "warning") } end
	local spans = { ui.span(r.version, "mono") }
	if r.state == "update" then table.insert(spans, ui.span(" → " .. r.update_to, "mono accent")) end
	return spans
end

local function tool_actions(S, r)
	local acts = {}
	if r.state == "missing" then table.insert(acts, button("Install", "install.one=" .. r.id, { icon = "download", variant = "default" }))
	elseif r.state == "update" then table.insert(acts, button("Upgrade…", "upgrade.review=" .. r.tool, { icon = "arrow-up", variant = "default" })) end
	if r.source_path then table.insert(acts, button("Open config", "open=" .. r.source_path, { icon = "file", variant = "default" })) end
	table.insert(acts, button("Remove…", "remove.open=" .. r.id, { icon = "trash", variant = "danger" }))
	return acts
end

-- `where`: name the config, for lists that mix the folder's tools and the global ones.
local function tool_row(S, r, where: boolean?)
	local open = S.selected == r.id
	local sub = {}
	if r.by ~= "" then table.insert(sub, r.by) end
	if r.state ~= "unused" then
		if r.requested and r.requested ~= r.version and r.requested ~= "latest" then table.insert(sub, "asks for " .. r.requested) end
		if r.global_request then table.insert(sub, "instead of the global " .. r.global_request) end
		if where then table.insert(sub, Store.where_label(S, r.source_path)) end
	end
	local kids = {
		row("item-top", { text(r.name, "item-title cut"), with(ui.text(version_spans(r)), { class = "item-side" }) }),
		if #sub > 0 then text(table.concat(sub, " · "), "item-sub cut") else nil,
	}
	if open then
		table.insert(kids, col("more", {
			fact_list({
				{ "Requested", r.requested, "mono" }, { "Config", if r.source_path then short_path(r.source_path) else nil, "mono" },
				{ "Installed at", if r.installed and r.install_path then short_path(r.install_path) else nil, "mono" },
				{ "Global version", r.global_request, "mono" },
			}),
			row("acts", tool_actions(S, r)),
		}))
	else
		local tools = {}
		for _, node in tool_actions(S, r) do
			node.p.title, node.p.text, node.p.variant = node.p.text, "", "quiet"
			table.insert(tools, node)
		end
		table.insert(kids, row("item-tools", tools))
	end
	return with(ui.col(kids), {
		key = View.key_of(r.id), role = role("tool:" .. r.tool), class = "item" .. (if open then " open" else "") .. (if S.cursor == r.id then " cur" else ""),
		actions = { click = "select=" .. r.id }, title = if open then nil else r.tool .. " " .. r.version .. (if r.source_path then "\n" .. r.source_path else ""),
	})
end

local function list(key: string, kids)
	return with(ui.col(kids), { key = key, role = role("list") })
end

local function plain_group(title: string)
	return with(text(title, "grp plain"), { key = "group:" .. title })
end

-- Tasks shared by the first screen, the table and the popup ------------------------------------------------------------

-- What to say about the last run: "Running", "Failed", "2 h ago"; nil when it never ran from here.
local function run_span(S, name: string)
	local run = Store.task_run_state(S, name)
	if not run then return nil end
	if run.state == "running" then return ui.span("Running", "accent") end
	if run.state == "failed" then return ui.span("Failed", "error") end
	return ui.span(ago(run.at), "muted")
end

function View.task_row(S, t, action: string)
	local span = run_span(S, t.name)
	local id = "task:" .. t.name
	return with(ui.col({
		row("item-top", {
			text(t.name, "item-title cut"), if span then with(ui.text(span), { class = "item-side" }) else nil,
			button("", "task.run=" .. t.name, { icon = "play", title = "Run " .. t.name }),
		}),
		if t.description then text(bounded(t.description, 200), "item-sub cut") else nil,
	}), {
		key = View.key_of(id), role = role("task:" .. t.name), class = "item" .. (if S.cursor == id then " cur" else ""),
		actions = { click = action .. "=" .. t.name }, title = t.name .. (if t.description then "\n" .. t.description else ""),
	})
end

-- Project --------------------------------------------------------------------------------------------------------------

local function fact(n: string, label: string, target: string, style: string?)
	return clicked(col("fact", { text(n, "fact-n", style), text(label, "fact-l cut") }), "go=" .. target)
end

local function home_search(S)
	local hits = Store.home_hits(S)
	local kids = {}
	if #hits.tasks > 0 then
		table.insert(kids, plain_group("Tasks"))
		for _, t in hits.tasks do table.insert(kids, View.task_row(S, t, "task.open")) end
	end
	if #hits.tools > 0 then
		table.insert(kids, plain_group("Tools"))
		for _, r in hits.tools do table.insert(kids, tool_row(S, r, true)) end
	end
	if #kids == 0 then return { empty("search", "Nothing matches", "The search looks at the tasks and the tools of this folder and the global ones.") } end
	return { list("hits", kids) }
end

local RUNS = 6

local function home_body(S)
	if Store.filter(S) ~= "" then return home_search(S) end
	local wait = waiting(S, "current", "Reading tools…")
	local rows = Store.rows(S, "merged")
	if not rows then return { wait or ui.progress(nil, "Reading tools…") } end
	local here, global = { all = 0, missing = 0, update = 0 }, { all = 0, missing = 0, update = 0 }
	for _, r in rows do
		local n = if r.here then here else global
		n.all += 1
		if n[r.state] then n[r.state] += 1 end
	end
	local od = Store.state(S, "outdated_merged")
	local tasks = Store.data(S, "tasks")
	local own = 0
	for _, t in tasks or {} do if not t.global then own += 1 end end
	local out = { with(ui.row({
		fact(tostring(here.all), if here.all == 1 then "local tool" else "local tools", "tools:local", if here.all == 0 then "muted" else nil),
		fact(if od.value then tostring(here.update) elseif od.status == "error" then "?" else "…", if here.update == 1 then "update" else "updates", "tools:local.updates", if here.update > 0 then "accent" else "muted"),
		fact(if tasks then tostring(own) else "…", if own == 1 then "task" else "tasks", "tasks:local", if own == 0 then "muted" else nil),
		fact(tostring(global.all), "global", "tools:global", if global.all == 0 then "muted" else nil),
	}), { class = "facts", key = "facts" }) }

	local quick = Store.quick_tasks(S, RUNS)
	table.insert(out, head2("Run", if own > 0 then button("All " .. own, "go=tasks:local") else button("New task", "task.new", { icon = "plus" })))
	if #quick > 0 then
		local kids = {}
		for _, t in quick do
			table.insert(kids, button(t.name, "task.run=" .. t.name, { icon = "play", key = "run:" .. Model.hash(t.name), title = t.description or t.name }))
		end
		table.insert(out, with(ui.row(kids), { class = "runs", key = "runs" }))
	else
		table.insert(out, waiting(S, "tasks", "Reading tasks…") or hint("No tasks in this folder."))
	end

	table.insert(out, head2("Tools in this folder", ui.row({
		if here.missing > 0 then button(here.missing .. " missing", "go=tools:local.missing", { icon = "download" }) else nil,
		button("Add", "add", { icon = "plus" }),
	})))
	local tools = Store.home_tools(S) or {}
	if #tools > 0 then
		local kids = {}
		for _, r in tools do table.insert(kids, tool_row(S, r)) end
		table.insert(out, list("here", kids))
	else
		table.insert(out, hint(if global.all > 0 then "None. Everything comes from the global config." else "None yet."))
	end

	if here.update > 0 then
		table.insert(out, head2(plural(here.update, "update") .. " in this folder", button("Review…", "upgrade.review=@here")))
	elseif od.status == "error" then
		table.insert(out, head2("Updates", button("Try again", "load.outdated", { icon = "refresh" })))
		table.insert(out, hint(ERROR_TITLE[od.error.code] or "The check for updates failed."))
	end

	if global.missing + global.update > 0 then
		local words = {}
		if global.missing > 0 then table.insert(words, global.missing .. " missing") end
		if global.update > 0 then table.insert(words, plural(global.update, "update")) end
		local only = if global.update == 0 then ".missing" elseif global.missing == 0 then ".updates" else ""
		table.insert(out, head2("Global: " .. table.concat(words, ", "), button("Show", "go=tools:global" .. only)))
	end

	local last = S.history[1]
	if last then
		table.insert(out, head2("Last change", button("Activity", "tab=activity")))
		table.insert(out, hint(last.title .. (if last.status == "failed" then " failed, " elseif last.status == "stopped" then " stopped, " else ", ") .. ago(last.at)))
	end
	return out
end

-- Tools ----------------------------------------------------------------------------------------------------------------

local COVERS = { merged = "Folder and global", ["local"] = "Only this folder", global = "Only the global config" }
local SCOPES = { { "merged", "Merged" }, { "local", "Local" }, { "global", "Global" } }
local GROUP_ACTION = {
	install = { "Install all", "install.missing" }, prune = { "Prune…", "prune" }, upgrade = { "Upgrade…", "upgrade.review" },
}

local function tools_tabs(S, view)
	local options = { { "all", "All", view.counts.all }, { "updates", "Updates", view.counts.updates } }
	if view.counts.missing > 0 then table.insert(options, { "missing", "Missing", view.counts.missing }) end
	return tabs("view=", options, view.view)
end

local function group(S, g, draw)
	local shut = Store.is_shut(S, g.key)
	local act = g.action and GROUP_ACTION[g.action]
	local target = act and act[2] .. (if g.key == "others" then "=@global" else "")
	local kids = { clicked(row("grp" .. (if shut then " shut" else "") .. (if g.tone then " " .. g.tone else ""), {
		ui.node("icon", { name = "chev", small = true }), text(g.title, "grp-name cut"), text(tostring(#g.rows), "grp-count"),
		if act then button(act[1], target) else nil,
	}), "shut=" .. g.key) }
	kids[1].p.key = "group:" .. g.key
	if not shut then for _, r in g.rows do table.insert(kids, draw(r)) end end
	return kids
end

local function tools_body(S, view)
	if not view then return { waiting(S, if S.scope == "global" then "global" else "current", "Reading tools…") or ui.progress(nil, "Reading tools…") } end
	local out = { row("line", { text(COVERS[S.scope], "cut"), segments("scope=", SCOPES, S.scope) }) }
	local od = Store.state(S, if S.scope == "global" then "outdated_global" else "outdated_merged")
	if od.status == "error" then
		table.insert(out, error_card(od.error, "err-outdated", button("Check again", "load.outdated", { icon = "refresh", variant = "default" })))
	end
	local kids = {}
	for _, g in view.groups do
		for _, node in group(S, g, function(r) return tool_row(S, r, g.where) end) do table.insert(kids, node) end
	end
	if #kids > 0 then
		table.insert(out, list("tools", kids))
	elseif Store.filter(S) ~= "" then
		table.insert(out, empty("search", "No tool matches", "Clear the search to see all of them."))
	elseif view.view == "updates" then
		table.insert(out, if od.value or od.status == "error" then empty("check", "Everything is up to date") else ui.progress(nil, "Checking for updates…"))
	else
		table.insert(out, empty("package", "No tools here", if S.scope == "local" then "This folder has no tools of its own." else "Nothing asks for a tool yet.",
			button("Add a tool", "add", { icon = "plus", variant = "primary" })))
	end
	return out
end

-- Tasks ----------------------------------------------------------------------------------------------------------------

local function task_table(S)
	local early = waiting(S, "tasks", "Reading tasks…")
	if early then return { col("", { early }) } end
	local current = Store.current_task(S)
	local out = {}
	for _, t in Store.task_list(S) do
		local id, run = "task:" .. t.name, Store.task_run_state(S, t.name)
		table.insert(out, with(ui.row({
			button("", "task.run=" .. t.name, { icon = "play", title = "Run " .. t.name }),
			text(t.name, "cut"),
			with(ui.text(if run and (run.state == "running" or run.state == "failed") then run_span(S, t.name) else ui.span(t.description or "", "muted")), { class = "cut tr-more" }),
		}), {
			key = View.key_of(id), role = role("task:" .. t.name), class = "tr" .. (if current and current.name == t.name then " on" else "") .. (if S.cursor == id then " cur" else ""),
			actions = { click = "task.select=" .. t.name }, title = t.name .. (if t.description then "\n" .. t.description else ""),
		}))
	end
	if #out > 0 then return out end
	if S.filters.tasks ~= "" then return { empty("search", "No task matches", "Clear the search to see all of them.") } end
	if S.task_filter == "global" then return { empty("play", "No global tasks", "Tasks of the global config show up here.") } end
	if type(S.task_filter) == "table" then
		return { empty("filter", if next(S.task_filter) then "No tasks in these groups" else "No group is ticked", "Tick one in Groups, or see every task.", button("Show all", "task.filter=all", { variant = "primary" })) }
	end
	return { empty("play", "No tasks in " .. folder_name(S), "Tasks in this folder's mise.toml show up here.", button("New task", "task.new", { icon = "plus", variant = "primary" })) }
end

-- TOML with its keys and strings coloured. Good enough for the lines of one table; a line it cannot read stays plain.
function View.toml_spans(lines: { string }): { any }
	local spans, block = {}, nil
	for i, line in lines do
		if i > 1 then table.insert(spans, ui.span("\n")) end
		if block then
			table.insert(spans, ui.span(line, "str"))
			if string.find(line, block, 1, true) then block = nil end
		elseif string.find(line, "^%s*%[") or string.find(line, "^%s*#") then
			table.insert(spans, ui.span(line, "muted"))
		else
			local key, eq, value = string.match(line, "^(%s*[%w_%-%.\"']+)(%s*=%s*)(.*)$")
			if key then
				table.insert(spans, ui.span(key, "key"))
				table.insert(spans, ui.span(eq))
				table.insert(spans, ui.span(value, if string.find(value, "^[\"'%[]") then "str" else nil))
				local quote = string.match(value, "^(\"\"\")") or string.match(value, "^(''')")
				if quote and not string.find(value, quote, 4, true) then block = quote end
			else
				table.insert(spans, ui.span(line))
			end
		end
	end
	return spans
end

local function diff_node(lines: { string })
	local spans = {}
	for i, line in lines do
		local mark = string.sub(line, 1, 1)
		table.insert(spans, ui.span((if i > 1 then "\n" else "") .. line, if mark == "+" then "add" elseif mark == "-" then "del" else nil))
	end
	return ui.node("code", { spans = spans })
end

local function inspector(S, input)
	local t = Store.current_task(S)
	if not t then return nil end
	local def = Store.task_definition(S, t.name)
	local run = Store.task_run_state(S, t.name)
	local last = "Not run from here yet"
	if run then
		last = if run.state == "running" then "Running now"
			else (if run.state == "failed" then "Failed " elseif run.state == "stopped" then "Stopped " else "") .. ago(run.at) .. (if run.took_ms then ", " .. duration(run.took_ms) else "")
	end
	local after = {}
	for _, d in t.depends do table.insert(after, if type(d) == "table" then tostring(d.name or d.task or d[1] or "") else tostring(d)) end
	local file = def.path or t.source
	local acts = {}
	if def.block and def.block.kind == "table" then
		table.insert(acts, button("Edit…", "task.edit=" .. t.name, { icon = "pencil", variant = "default" }))
	end
	if file then
		local line = def.block and (def.block.first or def.block.line)
		table.insert(acts, button("Open file", "open=" .. file .. (if line then "&line=" .. line else ""), { icon = "file" }))
	end
	if def.block and def.block.kind == "table" then
		table.insert(acts, button("Delete…", "task.delete=" .. t.name, { icon = "trash", variant = "danger" }))
	end
	return with(col("insp", {
		row("insp-head", { text(t.name, "item-title cut"), button("", "task.close", { icon = "x", title = "Close" }) }),
		if t.description then text(t.description) else nil,
		row("argrow", { input("f_args", "Arguments, if any", "Arguments of " .. t.name), button("Run", "task.submit", { icon = "play", variant = "primary", size = "md" }) }),
		fact_list({ { "Last run", last }, { "Runs after", table.concat(after, ", ") }, { "Defined in", if file then short_path(file) else nil, "mono" } }),
		if def.block and def.block.lines then ui.node("code", { spans = View.toml_spans(def.block.lines) }) else nil,
		row("acts", acts),
	}), { key = "insp", role = role("inspector") })
end

local function chips(S)
	local kids = {}
	for _, c in Store.task_chips(S) do
		table.insert(kids, button(c.title, "task.filter=" .. c.id, { look = "chip", on = S.task_filter == c.id, count = c.n }))
	end
	local groups = Store.task_groups(S)
	if #groups > 1 then
		local ticked, items = {}, {}
		for _, g in groups do
			if g.on then table.insert(ticked, g.title) end
			table.insert(items, button(g.title, "task.toggle=" .. g.id, { key = "group:" .. g.id, id = g.id, check = g.on, count = g.n, keep = true }))
		end
		local some = type(S.task_filter) == "table"
		table.insert(kids, ui.node("menu", {
			key = "groups", icon = "filter", look = "chip", on = some, title = "Choose groups of tasks", search = "Filter groups", pick = "task",
			text = if not some then "Groups" elseif #ticked == 0 then "None" elseif #ticked <= 2 then table.concat(ticked, ", ") else #ticked .. " of " .. #groups .. " groups",
		}, items))
	end
	return with(row("chips", kids), { key = "chips" })
end

-- Config, activity, about ------------------------------------------------------------------------------------------------

local function config_body(S)
	local early = waiting(S, "config", "Reading the config files…")
	if early then return { early } end
	local files = Store.data(S, "config")
	if #files == 0 then return { empty("file", "No config files", "Adding a tool to this folder creates a mise.toml.", button("Add a tool", "add", { icon = "plus", variant = "primary" })) } end
	local kids = {}
	for i, c in files do
		local names = {}
		for _, t in c.tools do table.insert(names, (Model.split_tool(tostring(t)))) end
		table.insert(kids, with(ui.col({
			row("item-top", { text(Model.basename(c.path), "item-title cut"), if #names > 0 then text(plural(#names, "tool"), "item-side") else nil }),
			text(short_path(Model.dirname(c.path)), "item-sub cut"),
			if #names > 0 then text(table.concat(names, ", "), "item-sub cut") else nil,
			row("item-tools", { button("", "open=" .. c.path, { icon = "file", title = "Open" }), button("", "copy=" .. c.path, { icon = "copy", title = "Copy path", role = role("btn:copy") }) }),
		}), { key = "config" .. i, class = "item", role = role("config"), actions = { click = "open=" .. c.path }, title = c.path }))
	end
	return { hint("Nearest first. A tool in one of them wins over the same tool further down."), list("config", kids) }
end

local STATUS = { failed = { "Failed", "error" }, stopped = { "Stopped", "muted" } }

local function activity_body(S)
	local shown, dates = {}, {}
	for _, h in S.history do
		if S.activity == "all" or h.status == "failed" then
			table.insert(shown, h)
			dates[h] = h.at
		end
	end
	if #shown == 0 then
		return { if S.activity == "failed" then empty("check", "Nothing failed") else empty("clock", "Nothing yet", "Tasks you run and changes you make from here are listed with how they ended.") }
	end
	local headings, last = Moments.headings(shown, dates, os.time()), nil
	local kids = {}
	for _, h in shown do
		if headings[h] ~= last then
			last = headings[h]
			table.insert(kids, plain_group(last))
		end
		local id = "h:" .. h.id
		local open = S.selected == id
		local status = STATUS[h.status]
		local side = {}
		if status then table.insert(side, ui.span(status[1] .. " ", status[2])) end
		table.insert(side, ui.span(os.date("%H:%M", h.at), "muted"))
		local more
		if open then
			local acts = { button("Copy command", "copy=" .. h.argv, { icon = "copy", variant = "default", role = role("btn:copy") }) }
			if h.args and Store.TERMINAL_OPS[h.op] then table.insert(acts, button("Run again", "history.again=" .. h.id, { icon = "refresh", variant = "default" })) end
			more = col("more", {
				ui.code(h.argv),
				if h.output_tail and h.output_tail ~= "" then ui.code(h.output_tail) else nil,
				fact_list({ { "Folder", short_path(tostring(h.cwd)), "mono" }, { "Took", duration(h.took_ms) }, { "Exit code", if h.status ~= "ok" and h.exit then tostring(h.exit) else nil } }),
				row("acts", acts),
			})
		end
		table.insert(kids, with(ui.col({
			row("item-top", { text(h.title, "item-title cut"), with(ui.text(side), { class = "item-side" }) }),
			if not open then text(h.argv, "item-sub cut", "mono") else nil,
			more,
		}), { key = View.key_of(id), role = role("history"), class = "item" .. (if open then " open" else ""), actions = { click = "select=" .. id } }))
	end
	return { list("history", kids) }
end

local function overview_body(S)
	local info = S.setup.info or {}
	local out = { section("mise", button("Choose another…", "exe.choose", { icon = "folder" })), fact_list({
		{ "Version", tostring(info.version or "?") }, { "Executable", if info.path then short_path(info.path) else nil, "mono" },
		{ "Found through", info.source }, { "Installed with", info.method },
	}) }
	local doctor = Store.state(S, "doctor")
	local dirs = {}
	for _, r in Locate.directory_rows(doctor.value and doctor.value.dirs) do
		table.insert(dirs, { r.key, short_path(tostring(r.value)) .. (if r.predicted then "\nexpected " .. short_path(r.predicted) else ""), "mono" })
	end
	table.insert(out, section("Folders"))
	table.insert(out, fact_list(dirs))
	if not doctor.value then table.insert(out, hint("Worked out from the environment. mise doctor reports the real ones.")) end
	table.insert(out, section("Health", button(if doctor.value then "Run again" else "Run mise doctor", "doctor.run", { icon = "refresh", busy = doctor.status == "loading" })))
	if doctor.status == "error" then
		table.insert(out, error_card(doctor.error, "err-doctor"))
	elseif doctor.value then
		local v, clean = doctor.value, true
		for _, kind in { { "errors", "Problem", "error" }, { "warnings", "Warning", "warning" } } do
			for i, message in Model.list(v[kind[1]]) do
				clean = false
				table.insert(out, ui.node("card", { key = kind[1] .. i, tone = kind[3], icon = "warn", head = { ui.span(kind[2], "strong") } }, { ui.text(Redaction.text(bounded(tostring(message), 600))) }))
			end
		end
		if clean then table.insert(out, ui.text(ui.span("No problems reported.", "success"))) end
		table.insert(out, fact_list({ { "Activated in a shell", if v.activated then "yes" else "no" }, { "Shims on PATH", if v.shims_on_path then "yes" else "no" } }))
	else
		table.insert(out, hint(if doctor.status == "loading" then "Running mise doctor…" else "Not checked yet."))
	end
	local _, unused = Store.rows(S, "merged")
	table.insert(out, section("Cleanup", button("Prune…", "prune", { icon = "trash" })))
	table.insert(out, hint(if #unused == 0 then "Every installed version is used in this folder." else plural(#unused, "installed version is", "installed versions are") .. " not used in this folder. Prune only deletes the ones no config asks for."))
	return out
end

-- Settings ---------------------------------------------------------------------------------------------------------------

View.SETTINGS = { "minimum_release_age", "auto_install", "upgrade.prune_after", "upgrade.auto_prune", "cache_prune_age", "prereleases", "experimental" }

local CHECKS = "In the background, for the folder in focus."
-- { option of Model.BAR, title, { { value, label } }, what each value means }
local OPTIONS = {
	bar = {
		{ "mode", "Fixed counter", { { "local", "Local" }, { "global", "Global" }, { "mixed", "Mixed" }, { "merged", "Merged" } }, {
			["local"] = "Tools this tab's folder asks for. Changes when you change tab.", global = "Tools in the global config, the same in every tab.",
			mixed = "Both counts side by side.", merged = "Everything active in this folder." } },
		{ "show", "Shows", { { "counters", "Counts" }, { "tools", "Names" } } },
		{ "layout", "Dynamic ones", { { "separate", "Separate" }, { "combined", "One segment" }, { "widgets", "Widgets" } }, {
			separate = "Each one is its own segment and exists only while it has something to say.", combined = "Everything inside the fixed counter. Takes less of the bar.",
			widgets = "Nothing by itself: place the mise widgets you want in Tern's bar settings." } },
		{ "missing", "Missing tools", { { "on", "Show" }, { "off", "Hide" } } },
		{ "updates", "Updates", { { "on", "Same scope" }, { "all", "Always all" }, { "off", "Hide" } }, {
			on = "Counts only the tools of the fixed counter.", all = "Counts global updates too, whatever the fixed counter shows." } },
		{ "tasks", "Tasks", { { "folder", "This folder" }, { "all", "With global" }, { "off", "Hide" } } },
		{ "job", "Running now", { { "on", "Show" }, { "off", "Hide" } } },
	},
	run = {
		{ "runin", "Run changes in", { { "terminal", "Terminal" }, { "panel", "Panel" } }, {
			terminal = "A real shell: colours, progress bars and prompts work, and you can scroll back.", panel = "Plain text inside the panel. Tasks still open a terminal." } },
		{ "opens", "Terminal opens", { { "below", "Below" }, { "tab", "In a new tab" } }, { below = "Several at once stand side by side." } },
		{ "every", "Check for updates", { { "off", "Only here" }, { "1h", "1 h" }, { "6h", "6 h" }, { "24h", "24 h" } }, {
			off = "Only while this panel shows them.", ["1h"] = CHECKS, ["6h"] = CHECKS, ["24h"] = CHECKS } },
	},
}

-- The bar as it looks now, from the numbers of the folder shown.
local function preview(S)
	local options = Model.bar_options(tern.kv.get)
	local bar = Model.bar(tern.kv.get(if S.cwd then Store.snapshot_key(S.cwd) else ""), tern.kv.get(Store.GLOBAL_SNAPSHOT), Store.jobs(), options, S.windows)
	local kids = {}
	if options.layout == "combined" then
		local words = {}
		for _, s in bar.segments do table.insert(words, s.text) end
		kids = { row("seg", { ui.node("icon", { name = "package", small = true }), text(table.concat(words, " · "), "cut") }) }
	else
		for _, s in bar.segments do
			table.insert(kids, row("seg" .. (if s.tone then " tone-" .. s.tone else ""), { ui.node("icon", { name = s.icon, small = true }), text(s.text) }))
		end
	end
	return with(row("preview", kids), { role = role("preview") })
end

local function setting(name, control, note: string?)
	return with(ui.col({
		with(ui.row({ with(name, { role = role("setting-name") }), control }), { role = role("setting-top") }),
		if note then hint(note) else nil,
	}), { role = role("setting") })
end

local function settings_body(S)
	local out = {}
	if S.settings_tab == "mise" then
		local early = waiting(S, "settings", "Reading mise's settings…")
		if early then return { early } end
		table.insert(out, hint("Written to the global mise config. Changing them installs nothing."))
		for _, key in View.SETTINGS do
			local e = Store.setting(S, key)
			local value = e and e.value
			local shown = if value == nil then "not set" elseif type(value) == "table" then tern.json.encode(value) else tostring(value)
			table.insert(out, setting(text(key, nil, "mono"), ui.row({
				button(shown, "setting.edit=" .. key, { icon = "pencil", title = "Change " .. key }),
				if value ~= nil then button("", "setting.reset=" .. key, { icon = "undo", title = "Use mise's own value" }) else nil,
			}), if e and e.description then bounded(e.description, 220) else nil))
		end
		return out
	end
	if S.settings_tab == "bar" then table.insert(out, preview(S)) end
	for _, o in OPTIONS[S.settings_tab] do
		local value = Model.option(o[1], tern.kv.get)
		table.insert(out, setting(text(o[2]), segments("option=" .. o[1] .. ":", o[3], value), o[4] and o[4][value]))
	end
	return out
end

-- Entry points ---------------------------------------------------------------------------------------------------------

local SEARCH = { home = "Run a task or find a tool", tools = "Search tools", tasks = "Search tasks" }

-- `input(key, placeholder, aria, icon?)` makes one of the host's text fields.
function View.render(S, input)
	local kids, body, class = { if S.tab == "home" then hero(S) else header(S) }, nil, nil
	local ready = S.setup.status == "ok"
	local view = if S.tab == "tools" and ready then Store.tool_view(S) else nil
	if SEARCH[S.tab] and ready then table.insert(kids, input("f_filter", SEARCH[S.tab], SEARCH[S.tab], "search")) end
	if view then table.insert(kids, tools_tabs(S, view)) end
	if S.tab == "tasks" and ready and Store.data(S, "tasks") then table.insert(kids, chips(S)) end
	if S.tab == "settings" then table.insert(kids, tabs("settings.tab=", { { "bar", "Status bar" }, { "run", "Behaviour" }, { "mise", "mise" } }, S.settings_tab)) end
	if S.tab == "activity" then
		local failed = 0
		for _, h in S.history do if h.status == "failed" then failed += 1 end end
		table.insert(kids, tabs("activity=", { { "all", "All", #S.history }, { "failed", "Failed", failed } }, S.activity))
	end
	local warnings = alerts(S)
	if #warnings > 0 then table.insert(kids, with(ui.col(warnings), { role = role("alerts"), key = "alerts" })) end
	table.insert(kids, jobs_block(S))
	if S.tab == "settings" and (ready or S.settings_tab ~= "mise") then body = settings_body(S)
	elseif S.tab == "activity" then body = activity_body(S)
	elseif not ready then body = {}
	elseif S.tab == "home" then body = home_body(S)
	elseif S.tab == "tools" then body = tools_body(S, view)
	elseif S.tab == "tasks" then body, class = task_table(S), "table"
	elseif S.tab == "config" then body = config_body(S)
	elseif S.tab == "overview" then body = overview_body(S)
	else body = {} end
	table.insert(kids, with(ui.col(body), { role = role("body"), key = "body:" .. S.tab, class = class }))
	if S.tab == "tasks" and ready then table.insert(kids, inspector(S, input)) end
	return with(ui.row({ rail(S), with(ui.col(kids), { role = role("main"), key = "main" }) }), { role = role("root"), key = "root" })
end

-- Dialogs ---------------------------------------------------------------------------------------------------------

local function foot_button(label: string, action: string, props)
	local p = { size = "md" }
	for k, v in props or {} do p[k] = v end
	return button(label, action, p)
end

local CANCEL = "dialog.close"

local function trouble(message: string?)
	return if message then with(ui.text(ui.span(message, "error")), { role = role("error") }) else nil
end

local function plan_dialog(d)
	local plan = d.plan
	if d.phase ~= "review" then
		local kids = {}
		if d.phase == "running" then table.insert(kids, ui.progress(nil, plan.title .. "…")) end
		if #d.output > 0 then table.insert(kids, ui.code(table.concat(d.output, "\n"))) end
		if d.phase == "done" then
			table.insert(kids, ui.text(ui.span("Done in " .. duration(d.took_ms) .. ".", "success")))
		elseif d.phase == "failed" then
			table.insert(kids, ui.text(ui.span(if d.cancelled then "Stopped." else "Failed with exit code " .. tostring(d.status) .. ".", "error")))
			if #d.output == 0 and d.stderr_tail ~= "" then table.insert(kids, ui.code(d.stderr_tail)) end
			if d.untrusted_path then table.insert(kids, ui.row({ button("Trust…", "trust=" .. d.untrusted_path, { variant = "primary" }) })) end
		end
		return { title = plan.title, children = kids, foot = if d.phase == "running" then { if d.handle then foot_button("Stop", "dialog.stop", { variant = "danger" }) else nil, foot_button("Hide", CANCEL, { variant = "primary" }) }
			else { foot_button("Close", CANCEL, { variant = "primary" }) } }
	end
	local kids = { if plan.file_edit then diff_node(plan.file_edit.diff) else ui.code(Plan.command_text(Cli.exe, plan.argv)) }
	for _, e in plan.effects do table.insert(kids, ui.text(e)) end
	local facts = {}
	for _, w in plan.where do table.insert(facts, { w[1], short_path(tostring(w[2])), "mono" }) end
	table.insert(kids, fact_list(facts))
	if plan.dry then
		table.insert(kids, section("What mise says it would do"))
		if d.dry.status == "loading" then table.insert(kids, ui.progress(nil, "Asking mise…"))
		elseif d.dry.status == "ok" then table.insert(kids, ui.code(if string.match(d.dry.text, "^%s*$") then "Nothing to do." else d.dry.text))
		else table.insert(kids, hint("The preview failed: " .. tostring(d.dry.text))) end
	end
	if d.warning then table.insert(kids, with(ui.text(ui.span(d.warning, "warning")), { role = role("warning") })) end
	if d.confirm then table.insert(kids, ui.text(ui.span("This cannot be undone. Press Confirm to go on.", "warning"))) end
	local label = if plan.danger then (if d.confirm then "Confirm" else plan.verb .. "…") else plan.verb
	return { title = plan.title, children = kids, foot = {
		foot_button("Cancel", CANCEL),
		if d.return_to then foot_button("Back", "plan.back") else nil,
		if not plan.file_edit then foot_button("Copy command", "plan.copy", { icon = "copy" }) else nil,
		foot_button(label, "plan.run", { variant = if plan.danger then "danger" else "primary" }),
	} }
end

local HITS = 7

local function add_dialog(S, d, input, text_of)
	local typed = text_of("f_add")
	local kids = { input("f_add", "node@22, python, github:owner/tool", "Tool to add", "search") }
	local picks = {}
	for _, e in Store.registry_hits(S, typed, HITS) do
		if e.short ~= typed then
			table.insert(picks, with(ui.row({ text(e.short, "cut"), if e.description then text(e.description, "cut", "muted") else nil }), {
				class = "pick", role = role("pick:" .. e.short), actions = { click = "add.pick=" .. e.short }, title = e.description,
			}))
		end
	end
	if #picks > 0 then table.insert(kids, with(ui.col(picks), { class = "picks", key = "picks" }))
	elseif typed == "" then table.insert(kids, hint(if S.registry_loading then "Reading the tool registry…" else "Type a name to search mise's registry, or a full reference.")) end
	table.insert(kids, row("formline", { text("Write to"), segments("add.target=", { { "project", "This folder" }, { "global", "Global" } }, d.target) }))
	if Cli.caps.use_pin then table.insert(kids, check("Pin the exact version", "add.pin", d.pin)) end
	local plan = Store.add_plan(S, typed)
	table.insert(kids, ui.code(if plan then Plan.command_text(Cli.exe, plan.argv) else "mise use …"))
	table.insert(kids, trouble(d.error))
	return { title = "Add a tool", children = kids, foot = { foot_button("Cancel", CANCEL), foot_button("Add", "add.submit", { variant = "primary", disabled = plan == nil }) } }
end

local function upgrade_dialog(S, d)
	local rows, kids = Store.upgrade_list(S), {}
	local picked = 0
	local od = Store.state(S, if d.scope == "global" then "outdated_global" else "outdated_merged")
	if not rows then
		table.insert(kids, if S.setup.status == "missing" then hint("mise was not found.")
			elseif od.status == "error" then error_card(od.error, "err-upgrade") else ui.progress(nil, "Checking for updates…"))
	elseif #rows == 0 then
		table.insert(kids, hint("Everything is up to date."))
	end
	for _, side in { { "here", "This folder" }, { "global", "Global" } } do
		local lines, all = {}, true
		for _, r in rows or {} do
			if r.here == (side[1] == "here") then
				if r.picked then picked += 1 else all = false end
				table.insert(lines, with(ui.row({
					with(ui.row(if r.picked then { ui.node("icon", { name = "check", small = true }) } else {}), { class = "check" .. (if r.picked then " on" else "") }),
					text(r.name, "cut"),
					with(ui.text({ ui.span((r.version ~= "" and r.version or "?") .. " → ", "mono muted"), ui.span(r.update_to, "mono") }), { class = "pick-side" }),
				}), { class = "pick", key = "pick:" .. Model.hash(r.tool), role = role("pick:" .. r.tool), actions = { click = "upgrade.pick=" .. r.tool }, title = r.tool }))
			end
		end
		if #lines > 0 then
			table.insert(kids, row("pick-head", { text(side[2]), button(if all then "None" else "All", "upgrade.group=" .. side[1]) }))
			table.insert(kids, with(ui.col(lines), { class = "picks", key = "picks-" .. side[1] }))
		end
	end
	if rows and (#rows > 0 or d.bump) or d.loading then
		table.insert(kids, check("Also raise the versions written in the config", "upgrade.bump", d.bump, "mise upgrade --bump: a request such as node 22 may become node 24"))
		if d.loading then table.insert(kids, ui.progress(nil, "Looking for newer versions than the config asks for…")) end
		if Cli.caps.upgrade_no_prune then table.insert(kids, check("Keep the old versions installed", "upgrade.keep", d.keep_old)) end
	end
	local plan = rows and picked > 0 and Store.upgrade_plan(S)
	if rows and #rows > 0 then
		table.insert(kids, ui.code(if plan then Plan.command_text(Cli.exe, plan.argv) else "Pick at least one tool"))
		if plan then
			local where = if Model.option("runin", tern.kv.get) == "panel" then "Runs here in the panel." elseif Model.option("opens", tern.kv.get) == "tab" then "Runs in a terminal, in a new tab." else "Runs in a terminal below."
			table.insert(kids, hint(where .. " You can start other tasks and changes meanwhile."))
		end
	end
	table.insert(kids, trouble(d.error))
	return { title = "Upgrade tools", children = kids, foot = {
		foot_button("Cancel", CANCEL),
		foot_button(if picked > 0 then "Upgrade " .. picked else "Upgrade", "upgrade.run", { variant = "primary", disabled = not plan or d.loading == true }),
	} }
end

local function remove_dialog(d)
	local r, kids = d.row, {}
	if r.source_path then
		table.insert(kids, setting(text("Remove it from the config"), button("Remove…", "remove.config", { variant = "default", icon = "file" }),
			"Deletes the line in " .. Model.basename(r.source_path) .. ". The installed files stay."))
	end
	if r.installed then
		table.insert(kids, setting(text("Uninstall " .. r.version), button("Uninstall…", "remove.uninstall", { variant = "danger", icon = "trash" }),
			"Deletes the files. Configs stay as they are."))
	end
	table.insert(kids, trouble(d.error))
	return { title = "Remove " .. r.name, children = kids, foot = { foot_button("Cancel", CANCEL) } }
end

local TASKINFO = {
	script = "This task is a script file. Edit the file itself.",
	inline = "This task is written on one line under [tasks], a shape this form cannot change. Edit the file itself.",
}

-- Text fields that hold more than a line, with how many lines the editor shows before it scrolls.
View.MULTILINE = { f_t_run = 6, f_t_description = 3, f_t_run_windows = 4 }

local ADVANCED = {
	{ "dir", "Folder", "web" }, { "alias", "Aliases, comma separated", "b" }, { "sources", "Sources", "src/**/*" }, { "outputs", "Outputs", "dist/**/*" },
	{ "depends_post", "Runs afterwards, comma separated", "" }, { "wait_for", "Waits for, comma separated", "" }, { "shell", "Shell", "bash -c" },
	{ "run_windows", "Command on Windows", "" },
}

local function taskform_dialog(S, d, input, text_of)
	local kids = {}
	local function field(key: string, title: string, placeholder: string)
		local locked = d.form and d.form.locked[key]
		table.insert(kids, text(title, nil, "muted strong"))
		table.insert(kids, if locked then hint("Not editable here (" .. locked .. "). Open the file.") else input("f_t_" .. key, placeholder, title))
	end
	if d.mode == "create" then field("name", "Name", "build") end
	if d.mode == "create" and d.as_file then
		table.insert(kids, hint("mise creates a script file in the project's task folder; write the commands in it."))
	else
		field("run", "Command", "bun run build")
	end
	field("description", "Description", "What this task does")
	field("depends", "Runs after, comma separated", "lint, generate")
	table.insert(kids, button("More options", "taskform.adv", { icon = if d.advanced then "chevron-down" else "chevron-right" }))
	if d.advanced then
		for _, f in ADVANCED do field(f[1], f[2], f[3]) end
		local toggles = {}
		for _, k in { "hide", "quiet", "silent", "raw" } do table.insert(toggles, check(k, "taskform.bool=" .. k, d.bools[k] == true)) end
		table.insert(kids, ui.row(toggles))
		if d.mode == "create" then table.insert(kids, ui.row({ check("As a script file", "taskform.file", d.as_file == true) })) end
	end
	table.insert(kids, button("Source", "taskform.source", { icon = if d.show_source then "chevron-down" else "chevron-right" }))
	if d.show_source then
		local fields = { f_t_name = text_of("f_t_name") }
		for _, key in Store.TASK_TEXT_KEYS do fields["f_t_" .. key] = text_of("f_t_" .. key) end
		local result = Store.taskform_preview(S, fields)
		if result.error then table.insert(kids, hint(result.error))
		elseif result.diff and #result.diff > 0 then table.insert(kids, diff_node(result.diff))
		else table.insert(kids, ui.node("code", { spans = View.toml_spans(result.lines) })) end
	end
	table.insert(kids, trouble(d.error))
	return { title = if d.mode == "create" then "New task" else "Edit " .. d.name, children = kids,
		foot = { foot_button("Cancel", CANCEL), foot_button("Review…", "taskform.submit", { variant = "primary" }) } }
end

-- The open dialog as { title, children, foot }. `text_of(key)` is what a field holds.
function View.dialog(S, input, text_of)
	local d = S.dialog
	if d.kind == "plan" then return plan_dialog(d)
	elseif d.kind == "add" then return add_dialog(S, d, input, text_of)
	elseif d.kind == "upgrade" then return upgrade_dialog(S, d)
	elseif d.kind == "remove" then return remove_dialog(d)
	elseif d.kind == "taskform" then return taskform_dialog(S, d, input, text_of)
	elseif d.kind == "taskinfo" then
		local def = d.def
		return { title = d.name, children = { ui.text(TASKINFO[def.reason] or def.reason or "The lines that define this task were not found.") }, foot = {
			foot_button("Cancel", CANCEL), if def.path then foot_button("Open file", "open=" .. def.path, { icon = "file", variant = "primary" }) else nil,
		} }
	end
	return { title = d.key, children = { input("f_value", "New value", "New value"), hint("Written to the global mise config. You see the command first."), trouble(d.error) },
		foot = { foot_button("Cancel", CANCEL), foot_button("Review…", "setting.submit", { variant = "primary" }) } }
end

-- The text fields a dialog shows, in Tab order.
function View.dialog_fields(d): { string }
	if d.kind == "add" then return { "f_add" } elseif d.kind == "setting" then return { "f_value" } elseif d.kind ~= "taskform" then return {} end
	local out = {}
	local function on(key: string)
		if not (d.form and d.form.locked[key]) then table.insert(out, "f_t_" .. key) end
	end
	if d.mode == "create" then on("name") end
	if not (d.mode == "create" and d.as_file) then on("run") end
	on("description")
	on("depends")
	if d.advanced then for _, f in ADVANCED do on(f[1]) end end
	return out
end

View.ui, View.button, View.with, View.role, View.hint, View.text, View.row, View.col = ui, button, with, role, hint, text, row, col
View.empty, View.list, View.plain_group, View.short_path, View.folder_name = empty, list, plain_group, short_path, folder_name

return View
