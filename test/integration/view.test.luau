--!nonstrict
-- Every screen and dialog rendered from real store state: no Lua errors, expected texts and actions present.
local fs = require("@lune/fs")
local Lib = require("../lib")
local Shim = require("../shim")
local World = require("./world")
local check, eq = Lib.check, Lib.eq
local ROOT = Lib.root()

local w = World.new("view")
local Cli = Shim.load(ROOT .. "/misecli.luau")
local Store = Shim.load(ROOT .. "/store.luau")
local View = Shim.load(ROOT .. "/view.luau")
local Model = Shim.load(ROOT .. "/model.luau")

local function collect(node, out)
	out = out or { text = {}, acts = {}, roles = {}, fields = {} }
	if type(node) ~= "table" then return out end
	local p = node.p or {}
	local function add_spans(spans)
		for _, s in spans or {} do if type(s) == "table" and s.t then table.insert(out.text, s.t) end end
	end
	add_spans(p.spans)
	add_spans(p.head)
	if p.text then table.insert(out.text, tostring(p.text)) end
	if node.k == "code" and p.text then table.insert(out.text, p.text) end
	if p.actions and p.actions.click then table.insert(out.acts, p.actions.click) end
	if p.role then table.insert(out.roles, p.role) end
	if p.head and type(p.head) == "string" then table.insert(out.text, p.head) end
	for _, k in node.c or {} do collect(k, out) end
	for _, item in p.items or {} do
		if type(item) == "table" then for _, cell in item do if type(cell) == "table" then if cell.t then table.insert(out.text, cell.t) else add_spans(cell) end end end end
	end
	return out
end

local function has_text(out, needle: string): boolean
	for _, t in out.text do if string.find(t, needle, 1, true) then return true end end
	return false
end

local function render(S, name: string, texts: { [string]: string }?)
	local inputs = {}
	local function input(key, placeholder, _aria, _icon)
		inputs[key] = true
		return { k = "input", p = { key = key, placeholder = placeholder } }
	end
	local ok, main = pcall(View.render, S, input)
	check(name .. ": renders", ok, main)
	if not ok then return collect(nil) end
	local out = collect(main)
	out.inputs = inputs
	out.keys = {}
	-- The panel reads "/" in a key as nesting, and two rows with one key would share an element.
	local bad
	local function keys(node)
		local k = node.p and node.p.key
		if k then
			if string.find(k, "/", 1, true) or out.keys[k] then bad = k end
			out.keys[k] = true
		end
		for _, c in node.c or {} do keys(c) end
	end
	keys(main)
	check(name .. ": keys are unique and flat", bad == nil, bad)
	if S.dialog then
		local shown = {}
		inputs = shown
		local dlg = View.dialog(S, input, function(key) return (texts and texts[key]) or "" end)
		local d = collect({ k = "col", p = {}, c = table.move(dlg.foot, 1, #dlg.foot, #dlg.children + 1, table.clone(dlg.children)) })
		d.title, d.fields = dlg.title, shown
		out.dialog = d
		-- Tab order, focus and what counts as typed all come from this list.
		local listed = {}
		for _, key in View.dialog_fields(S.dialog) do listed[key] = true end
		local same = true
		for key in shown do same = same and listed[key] == true end
		for key in listed do same = same and shown[key] == true end
		check(name .. ": every field drawn is a field the host knows", same)
	end
	return out
end

local function acts(out, name: string): boolean
	return table.find(out.acts, name) ~= nil
end

local function settled(S)
	return Shim.wait_for(function()
		for _, k in Store.needs(S) do
			local d = S.ds[k]
			if not d or d.status == "loading" then return false end
		end
		return true
	end, 60)
end

fs.writeFile(w.env.MISE_GLOBAL_CONFIG_FILE, '[tools]\nshfmt = "3.10.0"\njq = "1.6"\n')
local proj = w.project("app", '[tools]\njq = "1.7.1"\n\n[tasks.build]\ndescription = "Build the app"\nrun = "echo hi"\n[tasks.multi]\nrun = [\n  "a",\n  "b",\n]\n[tasks."check:a"]\nrun = "a"\n[tasks."check:b"]\nrun = "b"\n[tasks."check:c"]\nrun = "c"\n')
Shim.tern.kv.set("mise.focus", { cwd = proj })
local effects = {}
local S = Store.new({ redraw = function() end, effect = function(_, kind, data) table.insert(effects, { kind, data }) end })

Lib.section("before mise is known")
render(S, "idle")
Store.start(S)
Shim.wait_for(function() return S.setup.status == "ok" end, 40)
settled(S)

Lib.section("the project screen")
local out = render(S, "home")
check("names the folder", has_text(out, "app"))
check("its counters lead to the lists", acts(out, "go=tools:local") and acts(out, "go=tools:local.updates") and acts(out, "go=tasks:local") and acts(out, "go=tools:global"))
-- jq is this folder's, shfmt only the global config's, and neither is installed.
local function count(o, label: string): string?
	local at = table.find(o.text, label)
	return if at then o.text[at - 1] else nil
end
eq("the first counter is about this folder", count(out, "local tool"), "1")
check("a global tool is not listed as this folder's", not table.find(out.roles, "mise.tool:shfmt") and not has_text(out, "shfmt"))
check("what the folder misses is one click away", acts(out, "go=tools:local.missing"))
check("what is missing globally has its own line", has_text(out, "Global: 1 missing") and acts(out, "go=tools:global.missing"))
do
	local before = { current = S.ds.current, global = S.ds.global, outdated_merged = S.ds.outdated_merged }
	local function put(key: string, value) local d = table.clone(before[key]); d.status, d.value = "ok", value; S.ds[key] = d end
	local GLOBAL_FILE = w.env.MISE_GLOBAL_CONFIG_FILE
	local function rec(tool: string, path: string, installed: boolean) return { tool = tool, version = "1.0.0", requested = "1", installed = installed, active = true, source_path = path } end
	local function newer(...) local o = {}; for _, t in { ... } do o[t] = { update = true, current = "1.0.0", latest = "1.1.0" } end; return o end
	local g = { rec("fd", GLOBAL_FILE, true), rec("bat", GLOBAL_FILE, true), rec("gone", GLOBAL_FILE, false) }
	put("global", g)
	put("current", { rec("node", proj .. "/mise.toml", true), rec("deno", w.root .. "/mise.toml", true), g[1], g[2], g[3] })
	put("outdated_merged", newer("node", "fd", "bat"))
	local o = render(S, "home, both kinds")
	eq("a parent folder's tools are local", count(o, "local tools"), "2")
	eq("the updates are the folder's", count(o, "update"), "1")
	check("reviewing them leaves the global ones out", acts(o, "upgrade.review=@here") and not acts(o, "upgrade.review"))
	check("the global line has both", has_text(o, "Global: 1 missing, 2 updates") and acts(o, "go=tools:global"))
	check("and only local rows are listed", has_text(o, "node") and has_text(o, "deno") and not has_text(o, "gone"))
	check("nor do the arrow keys stop on a global one", #Store.order(S) == 2)
	put("outdated_merged", newer("fd"))
	o = render(S, "home, global updates only")
	eq("a global update is not the folder's", count(o, "updates"), "0")
	put("current", { g[1], g[2], g[3] })
	o = render(S, "home, nothing local")
	eq("no local tools is said as such", count(o, "local tools"), "0")
	check("and nothing is listed", has_text(o, "None. Everything comes from the global config.") and not has_text(o, "gone"))
	put("global", { g[1] })
	put("current", { g[1] })
	put("outdated_merged", {})
	check("nothing to say about the global ones, no line", not has_text(render(S, "home, global fine"), "Global:"))
	for k, d in before do S.ds[k] = d end
end
for target, want in { ["local.missing"] = "local missing", ["global.updates"] = "global updates", missing = "merged missing", ["global"] = "global all" } do
	Store.dispatch(S, "go", "tools:" .. target)
	eq("go " .. target, S.scope .. " " .. S.view, want)
end
Store.dispatch(S, "go", "home")
settled(S)
check("tasks run in one click", acts(out, "task.run=build"))
check("its tools are listed", has_text(out, "jq") and has_text(out, "Missing"))
check("it can stay on a folder", acts(out, "folder.stay") and acts(out, "folder.follow"))
S.filters.home = "bui"
out = render(S, "home search")
check("the search finds tasks", acts(out, "task.open=build") and not has_text(out, "multi"))
S.filters.home = "jq"
out = render(S, "home search tools")
check("and tools", has_text(out, "jq") and not acts(out, "task.open=build"))
S.filters.home = "zzz"
check("and says when nothing matches", has_text(render(S, "home no hits"), "Nothing matches"))
S.filters.home = ""

Lib.section("tools")
Store.dispatch(S, "go", "tools:")
settled(S)
out = render(S, "tools merged")
check("missing ones come with an action", acts(out, "install.missing") and has_text(out, "Missing"))
check("views and scopes", acts(out, "view=updates") and acts(out, "view=missing") and acts(out, "scope=global") and acts(out, "scope=local") and acts(out, "scope=merged"))
check("the global version it replaces", has_text(out, "instead of the global 1.6"))
local row
for _, r in Store.rows(S, "merged") do if r.tool == "jq" then row = r end end
Store.dispatch(S, "select", row.id)
out = render(S, "tools selected")
check("details show where it comes from", has_text(out, "Config") and acts(out, "install.one=" .. row.id) and acts(out, "remove.open=" .. row.id))
for scope, words in { ["local"] = "Only this folder", global = "Only the global config" } do
	Store.dispatch(S, "scope", scope)
	settled(S)
	out = render(S, "tools " .. scope)
	check(scope .. " says what it covers", has_text(out, words))
	eq(scope .. ": shfmt is global only", has_text(out, "shfmt"), scope == "global")
end
Store.dispatch(S, "scope", "merged")
S.filters.tools = "nothing-like-this"
check("a search without matches", has_text(render(S, "tools no match"), "No tool matches"))
S.filters.tools = ""

Lib.section("dialogs of the tools")
Store.dispatch(S, "add")
Shim.wait_for(function() return Store.data(S, "registry") ~= nil end, 30)
out = render(S, "add", { f_add = "ripgr" })
eq("add dialog", out.dialog.title, "Add a tool")
check("names from the registry", acts(out.dialog, "add.pick=ripgrep"), table.concat(out.dialog.acts, " "))
check("the command as it will run", has_text(out.dialog, "use ripgr"))
Store.dispatch(S, "dialog.close")
Store.dispatch(S, "remove.open", row.id)
out = render(S, "remove")
check("a missing tool can only leave the config", acts(out.dialog, "remove.config") and not acts(out.dialog, "remove.uninstall"))
Store.dispatch(S, "remove.config")
out = render(S, "plan")
check("the plan shows its command and can go back", has_text(out.dialog, "unuse") and acts(out.dialog, "plan.run") and acts(out.dialog, "plan.back"))
Store.dispatch(S, "dialog.close")
S.ds.outdated_merged = { status = "ok", value = Model.parse_outdated({
	shfmt = { name = "shfmt", requested = "3.10.0", current = "3.10.0", latest = "3.12.0", source = { path = w.env.MISE_GLOBAL_CONFIG_FILE } },
}) }
for _, r in Store.data(S, "current") do if r.tool == "shfmt" then r.installed = true end end
Store.dispatch(S, "upgrade.review")
out = render(S, "upgrade")
check("offers what is newer, under where it is asked for", has_text(out.dialog, "3.12.0") and acts(out.dialog, "upgrade.pick=shfmt") and acts(out.dialog, "upgrade.group=global"))
check("all picked, with the command", has_text(out.dialog, "Upgrade 1") and has_text(out.dialog, "upgrade shfmt"))
Store.dispatch(S, "upgrade.pick", "shfmt")
out = render(S, "upgrade nothing picked")
check("nothing picked cannot run", has_text(out.dialog, "Pick at least one tool"))
Store.dispatch(S, "dialog.close")
out = render(S, "tools with an update")
check("the update shows both versions", has_text(out, "3.12.0") and acts(out, "upgrade.review=@global"))

Lib.section("tasks")
Store.dispatch(S, "tab", "tasks")
settled(S)
out = render(S, "tasks")
check("lists them", has_text(out, "build") and has_text(out, "multi"))
check("each prefix can be ticked, and so can the tasks without one", acts(out, "task.toggle=check:") and acts(out, "task.toggle=local") and acts(out, "task.filter=local"))
check("new task", acts(out, "task.new"))
check("Global stays when there is none", acts(out, "task.filter=global") and has_text(out, "Global"))
Store.dispatch(S, "task.filter", "global")
check("and says so", has_text(render(S, "no global tasks"), "No global tasks"))
do
	local before = S.ds.tasks
	S.ds.tasks = table.clone(before)
	S.ds.tasks.value = {}
	Store.dispatch(S, "task.filter", "local")
	local o = render(S, "no local tasks")
	check("Local stays too, names the folder and offers a new one", acts(o, "task.filter=local") and has_text(o, "Local") and has_text(o, "No tasks in app") and acts(o, "task.new"))
	S.ds.tasks = before
	Store.dispatch(S, "task.filter", "all")
end
check("the first one is open below, ready to run", out.inputs.f_args == true and acts(out, "task.submit"))
Store.dispatch(S, "task.select", "build")
out = render(S, "task selected")
check("shows the source", has_text(out, "[tasks.build]") and has_text(out, '"Build the app"'))
check("edit, delete and open", acts(out, "task.edit=build") and acts(out, "task.delete=build"))
Store.dispatch(S, "task.select", "multi")
check("multi-line source shown", has_text(render(S, "multi selected"), '"a",'))
Store.dispatch(S, "task.close")
check("it can be closed", not render(S, "inspector closed").inputs.f_args)
Store.dispatch(S, "task.only", "check:")
check("only the ticked groups", not has_text(render(S, "tasks filtered"), "multi") and #Store.task_list(S) > 0)
Store.dispatch(S, "task.toggle", "local")
check("one more", has_text(render(S, "two groups"), "multi"))
do
	local every = {}
	for _, g in Store.task_groups(S) do table.insert(every, g.id) end
	Store.dispatch(S, "task.hide", table.concat(every, "\n"))
	out = render(S, "no group")
	check("none ticked says so and offers all", #Store.task_list(S) == 0 and has_text(out, "No group is ticked") and acts(out, "task.filter=all"))
	Store.dispatch(S, "task.show", table.concat(every, "\n"))
	check("all ticked is All again", S.task_filter == "all")
	Store.dispatch(S, "task.toggle", "check:")
	check("unticking from All leaves the others", #Store.task_list(S) > 0 and not Store.in_group(S, "check:") and Store.in_group(S, "local"))
	Store.dispatch(S, "task.filter", "local")
	check("Local ticks every group of the folder", Store.in_group(S, "check:") and Store.in_group(S, "local"))
end
Store.dispatch(S, "task.filter", "all")
Shim.kv["mise.taskRuns"] = { [Store.project_key(proj)] = { build = { state = "failed", at = os.time() - 7200, status = 1, took_ms = 1500 }, multi = { state = "running", at = os.time() } } }
Store.dispatch(S, "task.select", "build")
out = render(S, "tasks with runs")
check("how the last run ended", has_text(out, "Failed") and has_text(out, "Running") and has_text(out, "Failed 2 h ago, 1.5 s"), table.concat(out.text, " | "))
Shim.kv["mise.taskRuns"] = nil
Store.dispatch(S, "task.new")
out = render(S, "task form create")
check("create form fields", out.dialog.fields.f_t_name and out.dialog.fields.f_t_run and out.dialog.fields.f_t_description and out.dialog.fields.f_t_depends)
check("a command may take several lines, a name may not", View.MULTILINE.f_t_run ~= nil and View.MULTILINE.f_t_name == nil)
check("advanced fields hidden until asked", not out.dialog.fields.f_t_dir)
Store.dispatch(S, "taskform.adv")
Store.dispatch(S, "taskform.source")
out = render(S, "task form advanced + source")
check("advanced fields shown", out.dialog.fields.f_t_dir and out.dialog.fields.f_t_sources and out.dialog.fields.f_t_shell)
check("source preview shows a header", has_text(out.dialog, "[tasks.name]"))
Store.dispatch(S, "dialog.close")
Store.dispatch(S, "task.edit", "multi")
out = render(S, "task form locked")
check("locked run is not a field", not out.dialog.fields.f_t_run and has_text(out.dialog, "multi-line value"))
Store.dispatch(S, "dialog.close")

Lib.section("what runs now, on every screen")
Shim.kv["mise.jobs"] = {
	{ id = "a", kind = "fetch", op = "upgrade", title = "Upgrade node", command = "mise upgrade node", state = "running", pane = 5, at = os.time(), place = "api" },
	{ id = "b", kind = "delete", op = "prune", title = "Prune unused versions", command = "mise prune", state = "waiting", at = os.time() },
	{ id = "c", kind = "run", op = "run", title = "build", command = "mise run build", state = "failed", status = 3, pane = 6, at = os.time() },
}
for _, tab in { "home", "tools", "tasks", "activity" } do
	Store.dispatch(S, "tab", tab)
	out = render(S, tab .. " with jobs")
	check(tab .. ": running, waiting and failed", acts(out, "job.show=a") and acts(out, "job.stop=a") and acts(out, "job.dismiss=b") and acts(out, "job.dismiss=c") and has_text(out, "waits for Upgrade node") and has_text(out, "build failed (exit 3)"))
end
check("and where", has_text(out, "api"))
Shim.kv["mise.jobs"] = nil
Shim.kv["mise.panelJob"] = { id = "p", kind = "write", op = "setting", title = "Set x", state = "running", at = os.time(), panel = true }
S.running = { kind = "plan", phase = "running", plan = { title = "Set x" }, output = {}, handle = {} }
check("a hidden change can be opened again", acts(render(S, "hidden change"), "dialog.show"))
S.dialog = S.running
out = render(S, "running change")
check("while it runs: hide it or stop it", acts(out.dialog, "dialog.close") and acts(out.dialog, "dialog.stop") and has_text(out.dialog, "Hide"), table.concat(out.dialog.acts, " "))
S.dialog, S.running, Shim.kv["mise.panelJob"] = nil, nil, nil

Lib.section("the drift banner can be hidden until what it reports changes")
S.drift = { { name = "MISE_INSTALLS_DIR", saved = "<saved>", live = nil } }
check("banner shown", has_text(render(S, "drift shown"), "Environment differs"))
Store.dispatch(S, "drift.hide")
check("hide is remembered and silences this report", not has_text(render(S, "drift hidden"), "Environment differs"))
S.drift = { { name = "MISE_INSTALLS_DIR", saved = "<other>", live = nil } }
check("a different report comes back", has_text(render(S, "drift changed"), "Environment differs"))
S.drift = {}
Shim.tern.kv.set("mise.driftHidden", nil)

Lib.section("the other screens")
Store.dispatch(S, "tab", "overview")
settled(S)
Store.dispatch(S, "doctor.run")
Shim.wait_for(function() return Store.state(S, "doctor").status ~= "loading" end, 60)
out = render(S, "overview")
check("about shows version, folders and health", has_text(out, "Version") and has_text(out, "Folders") and has_text(out, "Activated in a shell"))
Store.dispatch(S, "tab", "config")
settled(S)
check("config files", has_text(render(S, "config"), "mise.toml"))
S.history = { { id = "1", at = os.time(), op = "run", title = "build", args = { "run", "build" }, argv = "mise run build", cwd = proj, status = "failed", exit = 2, took_ms = 900 } }
Store.dispatch(S, "tab", "activity")
Store.dispatch(S, "select", "h:1")
out = render(S, "activity")
check("an entry opens with its command and can run again", has_text(out, "mise run build") and acts(out, "history.again=1") and has_text(out, "Failed"))
Store.dispatch(S, "tab", "settings")
for _, tab in { "bar", "run", "mise" } do
	Store.dispatch(S, "settings.tab", tab)
	settled(S)
	out = render(S, "settings " .. tab)
	if tab == "bar" then
		for _, act in { "option=mode:global", "option=mode:mixed", "option=show:tools", "option=layout:combined", "option=layout:widgets", "option=updates:off", "option=tasks:all", "option=job:off", "option=missing:off" } do
			check("offers " .. act, acts(out, act))
		end
		check("shows the bar as it is", table.find(out.roles, "mise.preview") ~= nil and has_text(out, "1 local"), table.concat(out.text, " | "))
	elseif tab == "run" then
		check("offers where and how often", acts(out, "option=runin:panel") and acts(out, "option=opens:tab") and acts(out, "option=every:1h"))
	else
		check("settings rows", has_text(out, "upgrade.prune_after") and acts(out, "setting.edit=minimum_release_age"))
	end
end
Store.dispatch(S, "option", "mode:global")
eq("a choice is saved", Shim.kv["mise.widgetMode"], "global")
Store.dispatch(S, "option", "mode:bogus")
eq("one nobody offers is not", Shim.kv["mise.widgetMode"], "global")
Shim.kv["mise.widgetMode"] = nil
Store.dispatch(S, "setting.edit", "minimum_release_age")
check("setting dialog", render(S, "setting dialog").dialog.fields.f_value)
Store.dispatch(S, "dialog.close")

Lib.section("mise missing")
Cli.exe = nil
local S2 = Store.new({ redraw = function() end, effect = function() end })
S2.setup = { status = "missing", info = { steps = { { label = "PATH", result = "not found" } } } }
for _, tab in Store.TABS do
	S2.tab = tab
	out = render(S2, "missing " .. tab)
end
S2.tab = "home"
out = render(S2, "missing")
check("explains and offers to choose", has_text(out, "mise was not found") and acts(out, "exe.choose"))

Shim.settle(30)
w.cleanup()
Lib.finish()
