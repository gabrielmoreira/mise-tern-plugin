--!nonstrict
-- The panel's state and effects. One store per panel; the view only reads `S`, the host only calls `Store.dispatch` and
-- `Store.submit`. A read whose folder or data moved on is dropped when it answers. Changes that download, build or delete
-- become jobs the window half runs in a terminal (kv "mise.jobs"), side by side where mise allows it; the short ones run
-- here after a review. Everything a panel starts ends up in the Activity history.

local Cli = require("./misecli")
local Model = require("./model")
local Plan = require("./plan")
local Locate = require("./locate")
local Tasks = require("./tasks")
local Redaction = require("./redaction")

local Store = {}

local READ_GAP_MS = 60
local HISTORY_MAX = 100
local TAIL_MAX = 4 * 1024
local OUTPUT_LINES = 200
local PANEL_JOB_STALE_S = 15 * 60

-- Changes that download, build, delete or can take a while run in a real terminal; the rest are quick file edits. Taking a
-- tool out of a config looks like one, but mise was seen to need 9 s and more for it.
local TERMINAL_OPS = { run = true, install = true, use = true, unuse = true, upgrade = true, uninstall = true, prune = true }
-- Changes with nothing to read afterwards: their dialog closes by itself when they worked.
local INSTANT_OPS = { trust = true, setting = true, unuse = true, task_create = true, task_edit = true, task_delete = true, task_add = true }
Store.TERMINAL_OPS = TERMINAL_OPS

-- Dataset definitions: how each read is made and parsed. `cwd` datasets follow the folder shown, `net` ones ask the network.
local DS = {
	current = { op = "ls", input = function(S) return { scope = "merged", cwd = S.cwd } end, parse = Model.parse_ls, cwd = true },
	global = { op = "ls", input = function(_) return { scope = "global" } end, parse = Model.parse_ls },
	all = { op = "ls", input = function(S) return { scope = "all", cwd = S.cwd } end, parse = Model.parse_ls, cwd = true },
	outdated_merged = { op = "outdated", input = function(S) return { scope = "merged", cwd = S.cwd } end, parse = Model.parse_outdated, cwd = true, net = true },
	outdated_global = { op = "outdated", input = function(_) return { scope = "global" } end, parse = Model.parse_outdated, net = true },
	tasks = { op = "tasks", input = function(S) return { cwd = S.cwd } end, parse = Model.parse_tasks, cwd = true },
	config = { op = "config", input = function(S) return { cwd = S.cwd } end, parse = Model.parse_config, cwd = true },
	doctor = { op = "doctor", input = function(S) return { cwd = S.cwd } end, parse = function(v) return v end, cwd = true },
	settings = { op = "settings", input = function(S) return { cwd = S.cwd } end, parse = function(v) return v or {} end, cwd = true },
}

local function now_s(): number
	return os.time()
end

-- Construction ------------------------------------------------------------------------------------------------

Store.TABS = { "home", "tools", "tasks", "config", "activity", "settings", "overview" }

-- `pane`: the panel this state belongs to.
function Store.new(opts: { pane: number?, redraw: (any) -> (), effect: (any, string, any) -> () }): any
	local scope = tern.kv.get("mise.scope")
	return {
		redraw_fn = opts.redraw,
		effect_fn = opts.effect,
		pane = opts.pane,
		tab = "home",
		scope = if scope == "global" or scope == "local" then scope else "merged", -- of the Tools screen
		view = "all", -- of the Tools screen: all | updates | missing
		shut = { ready = true, unused = true }, -- groups whose rows are hidden
		task = nil, -- the task below the table: a name, false when closed, nil for the most recent one
		task_filter = "all", -- all | local | global | the groups ticked, { [id] = true }
		activity = "all", -- all | failed
		settings_tab = "bar", -- bar | run | mise
		filters = { home = "", tools = "", tasks = "" },
		cursor = nil, -- the row the arrow keys are on
		selected = nil, -- the row that is open
		cwd = nil,
		pinned_cwd = nil,
		setup = { status = "idle" },
		ds = {},
		dialog = nil,
		history = {},
		windows = tern.runtime.os == "windows",
	}
end

local function redraw(S)
	S.redraw_fn(S)
end

local function effect(S, kind: string, data: any)
	S.effect_fn(S, kind, data)
end

-- What is typed in the search field of the screen shown.
function Store.filter(S): string
	return S.filters[S.tab] or ""
end

-- Datasets -----------------------------------------------------------------------------------------------------

-- { status = "idle"|"loading"|"ok"|"stale"|"error"|"nocwd", value?, error?, at? }. An older value stays while a new read runs.
function Store.state(S, key: string): any
	return S.ds[key] or { status = "idle" }
end

function Store.data(S, key: string): any
	local d = S.ds[key]
	return d and d.value
end

-- Marks reads as out of date. `cwd`: the folder changed, so its values go too. `quiet`: the periodic pass, which leaves
-- network reads and reads still under way alone.
local function expire(S, how: { cwd: boolean?, quiet: boolean? })
	for key, def in DS do
		local d = S.ds[key]
		if d and not (how.cwd and not def.cwd) and not (how.quiet and (def.net or d.status == "loading")) then
			S.ds[key] = if how.cwd then nil else { status = "stale", value = d.value }
		end
	end
end

local scheduled = 0

local function load(S, key: string, force: boolean?)
	local def = DS[key]
	local d = S.ds[key]
	if d and (d.status == "loading" or (d.status == "ok" and not force)) then return end
	if def.cwd and not S.cwd then
		S.ds[key] = { status = "nocwd" }
		return
	end
	local previous = d and d.value
	local mine = { status = "loading", value = previous }
	S.ds[key] = mine
	-- Reads are spaced so opening a screen never starts a burst of mise processes.
	local delay = scheduled * READ_GAP_MS
	scheduled += 1
	tern.timer(delay, function()
		scheduled = math.max(0, scheduled - 1)
		if S.ds[key] ~= mine then return end
		Cli.run(def.op, def.input(S), function(result)
			if S.ds[key] ~= mine then return end
			if result.ok then
				S.ds[key] = { status = "ok", value = def.parse(result.value), at = now_s() }
				if key == "current" or key == "tasks" then S.untrusted = nil end
				Store.publish(S, key)
			else
				S.ds[key] = { status = "error", error = result.error, value = previous }
				if result.error.code == "UNTRUSTED_CONFIG" then S.untrusted = result.error.untrusted_path or S.untrusted or true end
			end
			redraw(S)
		end)
	end)
end

-- The update check of a scope: what a folder asks for includes the global tools it does not replace.
local function outdated_key(scope: string): string
	return if scope == "global" then "outdated_global" else "outdated_merged"
end

-- Datasets the current screen needs.
function Store.needs(S): { string }
	local tab = S.tab
	if tab == "home" then return { "current", "global", "tasks", "outdated_merged" }
	elseif tab == "tools" then return { "current", "global", "all", outdated_key(S.scope) }
	elseif tab == "tasks" then return { "tasks", "global", "config" }
	elseif tab == "overview" then return { "current", "global", "all" }
	elseif tab == "config" then return { "config" }
	elseif tab == "settings" and S.settings_tab == "mise" then return { "settings" }
	end
	return {}
end

-- Reads whatever the screen shows and has not loaded.
function Store.ensure(S)
	if not Cli.exe then return end
	for _, key in Store.needs(S) do load(S, key) end
	if S.dialog and S.dialog.kind == "upgrade" then
		for _, key in { "current", "global", outdated_key(S.dialog.scope) } do load(S, key) end
	end
end

-- Reads everything on screen again; the periodic pass (`quiet`) does not ask the network.
function Store.refresh(S, quiet: boolean?)
	if S.setup.status == "missing" then
		if not quiet then Store.start(S) end
		return
	end
	expire(S, { quiet = quiet })
	Store.ensure(S)
	redraw(S)
end

-- Snapshots: what the status bar shows, kept in kv for the window half.
-- Per folder { cwd, at, merged = {tools}, outdated = {{tool, from, to}}, outdated_at, tasks = {{name, description, global}} };
-- global { at, tools, outdated, outdated_at } under one key.
Store.GLOBAL_SNAPSHOT = "mise.snap.global"

function Store.snapshot_key(cwd: string): string
	return "mise.snap." .. Model.hash(string.lower(string.gsub(cwd, "\\", "/")))
end

-- Writes one read into its snapshot; `field` names what `value` is.
function Store.snapshot(cwd: string?, field: string, value: any)
	local key = if cwd then Store.snapshot_key(cwd) else Store.GLOBAL_SNAPSHOT
	local snap = tern.kv.get(key) or {}
	local out = {}
	for k, v in snap do out[k] = v end
	out.cwd, out.at, out.error = cwd, now_s(), nil
	if field == "merged" or field == "tools" then
		out[field] = {}
		for _, r in value do
			table.insert(out[field], { tool = r.tool, version = r.version, requested = r.requested, installed = r.installed, source_path = r.source_path })
		end
	elseif field == "outdated" then
		out.outdated, out.outdated_at = Model.update_list(value), now_s()
	elseif field == "tasks" then
		out.tasks = {}
		for _, t in value do table.insert(out.tasks, { name = t.name, description = t.description, global = t.global or nil }) end
	elseif field == "error" then
		out.error = value
	end
	tern.kv.set(key, out)
	tern.kv.set("mise.snapped", tern.now())
end

local PUBLISHED = { current = "merged", global = "tools", outdated_merged = "outdated", outdated_global = "outdated", tasks = "tasks" }

function Store.publish(S, key: string)
	local field = PUBLISHED[key]
	if field then Store.snapshot(if DS[key].cwd then S.cwd else nil, field, Store.data(S, key)) end
end

-- Jobs ---------------------------------------------------------------------------------------------------------------
-- The window half owns kv "mise.jobs", because only a window sees a shell command end. A change that runs inside a panel
-- is kv "mise.panelJob", with that panel's pane as `panel`; it counts when a new one asks whether it has to wait.

function Store.jobs(): { any }
	local out = {}
	for _, job in Model.list(tern.kv.get("mise.jobs")) do table.insert(out, job) end
	local own = tern.kv.get("mise.panelJob")
	if own and now_s() - (own.at or 0) < PANEL_JOB_STALE_S then table.insert(out, own) end
	return out
end

local function jobs_signature(): string
	local parts = {}
	for _, job in Store.jobs() do table.insert(parts, job.id .. job.state .. (if job.stopping then "!" else "")) end
	return table.concat(parts, " ")
end

local job_count = 0
function Store.new_id(): string
	job_count += 1
	return string.format("%d-%d-%04x", now_s(), job_count, math.random(0, 65535))
end

-- What changed outside this panel: the focused folder, another surface's change, a job that moved on.
function Store.follow(S)
	if tern.kv.get("mise.executable") ~= S.exe_seen and S.setup.status ~= "loading" and S.setup.status ~= "idle" then
		Store.start(S)
		return
	end
	local focus = tern.kv.get("mise.focus")
	local cwd = S.pinned_cwd or (focus and focus.cwd)
	if cwd and cwd ~= S.cwd then Store.set_cwd(S, cwd) end
	local jobs = jobs_signature()
	local moved = jobs ~= S.jobs_seen
	S.jobs_seen = jobs
	local stamp = tern.kv.get("mise.changed")
	if stamp ~= S.changed_seen and not S.running then
		S.changed_seen = stamp
		S.history = Model.list(tern.kv.get("mise.history"))
		Store.refresh(S)
	elseif moved then
		S.history = Model.list(tern.kv.get("mise.history"))
		redraw(S)
	end
end

function Store.set_cwd(S, cwd: string)
	if cwd == S.cwd then return end
	S.cwd = cwd
	S.untrusted = nil
	S.cursor, S.selected, S.task = nil, nil, nil
	S.task_filter = "all"
	expire(S, { cwd = true })
	Store.ensure(S)
	redraw(S)
end

-- Startup -------------------------------------------------------------------------------------------------------

function Store.start(S)
	S.setup = { status = "loading" }
	redraw(S)
	local override = tern.kv.get("mise.executable")
	S.exe_seen = override
	Cli.setup(if type(override) == "string" and override ~= "" then override else nil, function(info)
		S.setup = { status = if info.ok then "ok" else "missing", info = info }
		local focus = tern.kv.get("mise.focus")
		if S.cwd == nil and focus then S.cwd = focus.cwd end
		S.changed_seen, S.jobs_seen = tern.kv.get("mise.changed"), jobs_signature()
		S.history = Model.list(tern.kv.get("mise.history"))
		Store.ensure(S)
		Store.drift(S)
		redraw(S)
	end)
end

-- What the drift banner is about, so "hide" lasts until the values change.
function Store.drift_signature(S): string
	local parts = {}
	for _, d in S.drift or {} do table.insert(parts, d.name .. "=" .. d.saved .. "|" .. tostring(d.live)) end
	return table.concat(parts, ";")
end

-- Read-only drift check: a directory variable persisted in the user environment but absent from this process.
function Store.drift(S)
	if not Locate.persisted_argv("MISE_DATA_DIR") then
		S.drift = {}
		return
	end
	S.drift = nil
	Locate.drift(function(name, cb)
		local argv = Locate.persisted_argv(name)
		local ok = pcall(tern.process.run, argv, { timeout_ms = 5000 }, function(r)
			cb(if r.status == 0 then Locate.parse_persisted(r.stdout or "") else nil)
		end)
		if not ok then cb(nil) end
	end, function(list)
		S.drift = list
		redraw(S)
	end)
end

-- Tools ------------------------------------------------------------------------------------------------------------

local function by_name(a, b): boolean
	local x, y = string.lower(a.name), string.lower(b.name)
	if x ~= y then return x < y end
	return a.id < b.id
end

-- The rows of a scope sorted by name, and the installed versions nothing here asks for. nil while they are read.
-- `od` replaces the update check already loaded.
function Store.rows(S, scope: string, od: any?): ({ any }?, { any })
	local global = Store.data(S, "global")
	if not global and Store.state(S, "global").status == "error" then global = {} end
	local source = if scope == "global" then global else Store.data(S, "current")
	if not source or not global then return nil, {} end
	local rows, unused = Model.rows(source, Store.data(S, "all") or {}, od or Store.data(S, outdated_key(scope)), global, S.windows)
	if scope == "local" then
		local here = {}
		for _, r in rows do if r.here then table.insert(here, r) end end
		rows = here
	end
	table.sort(rows, by_name)
	table.sort(unused, by_name)
	return rows, unused
end

function Store.is_shut(S, key: string): boolean
	return S.shut[key] == true and Store.filter(S) == ""
end

-- What the Tools screen shows: { counts = { all, updates, missing }, groups = { { key, title, rows, tone?, action? } } }, or
-- nil while loading.
function Store.tool_view(S): any
	local rows, unused = Store.rows(S, S.scope)
	if not rows then return nil end
	local q = Store.filter(S)
	local missing, updates, here, others, ready, idle, total = {}, {}, {}, {}, {}, {}, 0
	for _, r in rows do
		if Model.matches(r, q) then
			total += 1
			if r.state == "missing" then
				table.insert(missing, r)
			else
				if r.state == "update" then table.insert(updates, r) end
				table.insert(if r.here then here elseif r.state == "update" then others else ready, r)
			end
		end
	end
	for _, r in unused do if Model.matches(r, q) then table.insert(idle, r) end end
	local groups = {}
	local function add(key: string, title: string, list: { any }, extra: any?)
		if #list == 0 then return end
		local g = { key = key, title = title, rows = list }
		for k, v in extra or {} do g[k] = v end
		table.insert(groups, g)
	end
	-- The counts of the tabs decide which exist, so a view whose last row went away falls back to all of them.
	local view = if (S.view == "missing" and #missing == 0 and q == "") then "all" else S.view
	if view == "updates" then
		add("updates", "Updates", updates, { action = "upgrade", where = true })
	else
		add("missing", "Missing", missing, { tone = "warning", action = "install", where = true })
		if view == "all" then
			add("here", "This folder", here)
			add("others", "Global updates", others, { action = "upgrade" })
			-- On its own screen the global list is the answer, so it starts open there.
			add(if S.scope == "global" then "global" else "ready", "Global, up to date", ready)
			if S.scope == "merged" then add("unused", "Installed, not used here", idle, { action = "prune" }) end
		end
	end
	return { view = view, counts = { all = total, updates = #updates, missing = #missing }, groups = groups }
end

local HITS = 12

-- What the search on the first screen finds: { tasks, tools }, names before descriptions and the folder before global.
function Store.home_hits(S): { tasks: { any }, tools: { any } }
	local q = string.lower(Store.filter(S))
	local function pick(list: { any }): { any }
		local kept, rank = {}, {}
		for i, x in list do
			if Model.matches(x, q) then
				table.insert(kept, x)
				rank[x] = (if string.find(string.lower(x.name), q, 1, true) then 0 else 2000) + (if x.here then 0 else 1000) + i
			end
		end
		table.sort(kept, function(a, b) return rank[a] < rank[b] end)
		return table.move(kept, 1, math.min(HITS, #kept), 1, {})
	end
	local tasks = {}
	for _, t in Store.data(S, "tasks") or {} do
		local copy = table.clone(t)
		copy.here = not t.global
		table.insert(tasks, copy)
	end
	return { tasks = pick(tasks), tools = pick((Store.rows(S, "merged")) or {}) }
end

-- The folder's own tools, those that are missing first.
function Store.home_tools(S): { any }?
	local rows = Store.rows(S, "local")
	if not rows then return nil end
	local missing, rest = {}, {}
	for _, r in rows do table.insert(if r.state == "missing" then missing else rest, r) end
	return table.move(rest, 1, #rest, #missing + 1, missing)
end

-- The rows the arrow keys walk, top to bottom: tool row ids and "task:<name>".
function Store.order(S): { string }
	local ids = {}
	if S.tab == "tools" then
		local view = Store.tool_view(S)
		for _, g in (view and view.groups) or {} do
			if not Store.is_shut(S, g.key) then
				for _, r in g.rows do table.insert(ids, r.id) end
			end
		end
	elseif S.tab == "tasks" then
		for _, t in Store.task_list(S) do table.insert(ids, "task:" .. t.name) end
	elseif S.tab == "home" and Store.filter(S) ~= "" then
		local hits = Store.home_hits(S)
		for _, t in hits.tasks do table.insert(ids, "task:" .. t.name) end
		for _, r in hits.tools do table.insert(ids, r.id) end
	elseif S.tab == "home" then
		for _, r in Store.home_tools(S) or {} do table.insert(ids, r.id) end
	end
	return ids
end

function Store.find_row(S, id: string): any
	for _, scope in { S.scope, "merged" } do
		local rows, unused = Store.rows(S, scope)
		for _, list in { rows or {}, unused } do
			for _, r in list do if r.id == id then return r end end
		end
	end
	return nil
end

-- Config files that belong to the global scope, judged from the global read (never from computed locations).
function Store.global_paths(S): { [string]: boolean }
	local out = {}
	for _, r in Store.data(S, "global") or {} do
		if r.source_path then out[Model.path_key(r.source_path, S.windows)] = true end
	end
	return out
end

-- "global config", "mise.toml in this folder" or "mise.toml in <dir> (parent)" for a config file path.
function Store.where_label(S, path: string?): string
	if not path then return "no config file" end
	if Store.global_paths(S)[Model.path_key(path, S.windows)] then return "global config" end
	local dir = Model.dirname(path)
	if S.cwd and Model.same_path(dir, S.cwd, S.windows) then return Model.basename(path) .. " in this folder" end
	return Model.basename(path) .. " in " .. (string.match(dir, "([^/\\]+)$") or dir) .. " (parent)"
end

-- Tasks ------------------------------------------------------------------------------------------------------------

function Store.project_key(cwd: string): string
	return if tern.runtime.os == "windows" then string.lower(string.gsub(cwd, "\\", "/")) else cwd
end

-- Names of the tasks last run from a folder, newest first.
function Store.recent_of(cwd: string?): { string }
	local recent = tern.kv.get("mise.recent")
	return Model.list(recent and cwd and recent[Store.project_key(cwd)])
end

-- The last run of a task from this plugin: { state = "running"|"done"|"failed"|"stopped", at, took_ms?, status? } or nil.
function Store.task_run_state(S, name: string): any
	local runs = tern.kv.get("mise.taskRuns")
	local here = runs and S.cwd and runs[Store.project_key(S.cwd)]
	return here and here[name]
end

function Store.task(S, name: string): any
	for _, t in Store.data(S, "tasks") or {} do
		if t.name == name then return t end
	end
	return nil
end

-- Where a task belongs: "global", its prefix with the colon ("lint:"), or "local" for the folder's tasks without one.
local function group_of(t): string
	return if t.global then "global" else string.match(t.name, "^[^:]+:") or "local"
end

function Store.in_group(S, id: string): boolean
	local filter = S.task_filter
	if type(filter) == "table" then return filter[id] == true end
	return filter == "all" or (filter == "global") == (id == "global")
end

-- The groups that have tasks, by name: { { id, title, n, on } }. Tasks without a prefix come first, global ones last.
function Store.task_groups(S): { any }
	local by, out = {}, {}
	for _, t in Store.data(S, "tasks") or {} do
		local id = group_of(t)
		if not by[id] then
			by[id] = { id = id, title = if id == "global" then "Global" elseif id == "local" then "No prefix" else string.sub(id, 1, -2), n = 0, on = Store.in_group(S, id) }
			table.insert(out, by[id])
		end
		by[id].n += 1
	end
	local function rank(g) return if g.id == "local" then 0 elseif g.id == "global" then 2 else 1 end
	table.sort(out, function(a, b)
		local x, y = rank(a), rank(b)
		return if x ~= y then x < y else a.title < b.title
	end)
	return out
end

local function listed(ids: string, id: string): boolean
	return table.find(string.split(ids, "\n"), id) ~= nil
end

-- Ticks each group `keep(id, on)` says. What a filter of its own covers becomes that filter, so tasks added later follow it.
local function set_groups(S, keep: (string, boolean) -> boolean)
	local on, off_local, off_global, any_local = {}, false, false, false
	for _, g in Store.task_groups(S) do
		local ticked = keep(g.id, g.on)
		if ticked then on[g.id] = true end
		if g.id == "global" then off_global = not ticked
		else
			any_local = any_local or ticked
			off_local = off_local or not ticked
		end
	end
	S.task_filter = if next(on) and not off_local and not off_global then "all"
		elseif any_local and not off_local then "local"
		elseif on.global and not any_local then "global"
		else on
	S.task, S.cursor = nil, nil
end

-- The filters above the table: { { id, title, n } }. The groups menu beside them narrows further.
function Store.task_chips(S): { any }
	local n, global = 0, 0
	for _, t in Store.data(S, "tasks") or {} do
		n += 1
		if t.global then global += 1 end
	end
	return { { id = "all", title = "All", n = n }, { id = "local", title = "Local", n = n - global }, { id = "global", title = "Global", n = global } }
end

-- The tasks of the table: this folder's before the global ones, the ones run lately first.
function Store.task_list(S): { any }
	local q = S.filters.tasks
	local rank, out = {}, {}
	for i, name in Store.recent_of(S.cwd) do rank[name] = i end
	for _, t in Store.data(S, "tasks") or {} do
		if Store.in_group(S, group_of(t)) and Model.matches(t, q) then table.insert(out, t) end
	end
	table.sort(out, function(a, b)
		if a.global ~= b.global then return b.global end
		local x, y = rank[a.name] or math.huge, rank[b.name] or math.huge
		if x ~= y then return x < y end
		return a.name < b.name
	end)
	return out
end

-- The task shown below the table, or nil when it is closed or there is none.
function Store.current_task(S): any
	if S.task == false then return nil end
	local list = Store.task_list(S)
	for _, t in list do if t.name == S.task then return t end end
	return list[1]
end

-- Tasks to offer as buttons: the recent ones, then the folder's.
function Store.quick_tasks(S, limit: number): { any }
	local out, seen = {}, {}
	local function add(t)
		if t and not seen[t.name] and #out < limit then
			seen[t.name] = true
			table.insert(out, t)
		end
	end
	for _, name in Store.recent_of(S.cwd) do add(Store.task(S, name)) end
	for _, t in Store.data(S, "tasks") or {} do if not t.global then add(t) end end
	return out
end

-- History ------------------------------------------------------------------------------------------------------

-- Adds an entry to the history every surface shares: { op, title, args, argv (as shown), cwd, status = "ok"|"failed"|"stopped",
-- exit?, took_ms?, output_tail?, bump? }.
function Store.history_add(entry: any): { any }
	entry.id, entry.at = Store.new_id(), now_s()
	local list = { entry }
	for _, h in Model.list(tern.kv.get("mise.history")) do
		if #list < HISTORY_MAX then table.insert(list, h) end
	end
	tern.kv.set("mise.history", list)
	return list
end

-- Plans and dialogs ----------------------------------------------------------------------------------------------

local function open_plan(S, plan: any)
	local prev = S.dialog
	S.dialog = { kind = "plan", plan = plan, phase = "review", output = {},
		return_to = if prev and prev.kind ~= "plan" then prev else nil }
	if plan.dry then
		S.dialog.dry = { status = "loading" }
		local dialog = S.dialog
		Cli.run("use_dry", { argv = plan.dry.argv, cwd = plan.cwd }, function(result)
			if S.dialog ~= dialog then return end
			if result.ok then
				dialog.dry = { status = "ok", text = Redaction.text((result.text or "") .. (if result.stderr and result.stderr ~= "" then "\n" .. result.stderr else "")) }
			else
				dialog.dry = { status = "error", text = (result.error.stderr_tail or result.error.message) }
			end
			redraw(S)
		end)
	end
	redraw(S)
end

-- A change that runs goes on without its dialog: S.running keeps it.
local function close_dialog(S)
	S.dialog = nil
	redraw(S)
end

local function finish_run(S, dialog: any, status: number, took_ms: number, stderr_tail: string)
	local plan, ok = dialog.plan, status == 0
	dialog.phase = if ok then "done" else "failed"
	dialog.status, dialog.took_ms = status, took_ms
	dialog.stderr_tail = stderr_tail
	if not ok and Model.error_kind(stderr_tail) == "UNTRUSTED_CONFIG" then dialog.untrusted_path = Model.untrusted_path(stderr_tail) end
	tern.kv.set("mise.panelJob", nil)
	S.running = nil
	local tail = table.concat(dialog.output, "\n")
	if #tail > TAIL_MAX then tail = "…" .. string.sub(tail, -TAIL_MAX) end
	S.history = Store.history_add({
		op = plan.id, title = plan.title, args = if #plan.argv > 0 then plan.argv else nil, bump = plan.bump,
		argv = plan.display or Plan.command_text(Cli.exe, plan.argv), cwd = plan.cwd,
		status = if ok then "ok" elseif dialog.cancelled then "stopped" else "failed",
		exit = status, took_ms = took_ms, output_tail = Redaction.text(tail),
	})
	if S.dialog ~= dialog then
		-- Hidden while it ran: a dialog now would interrupt something else.
		effect(S, "toast", { level = if ok then "success" else "error", text = plan.title .. (if ok then ": done" else " failed. Activity has the details.") })
	elseif ok and INSTANT_OPS[plan.id] then
		-- Nothing left to read: say it in a toast and go back to the screen.
		S.dialog = nil
		effect(S, "toast", { level = "success", text = if plan.file_edit then dialog.output[#dialog.output] else plan.title .. ": done" })
	end
	-- Whatever happened, the inventory may differ now: read it again rather than infer it.
	S.changed_seen = tern.now()
	tern.kv.set("mise.changed", S.changed_seen)
	Store.refresh(S)
end

-- Claims the change that runs inside this panel, or says in the dialog what it has to wait for.
local function claim(S, dialog: any): boolean
	local plan = dialog.plan
	local kind = Model.job_kind(plan.id, plan.bump)
	local other = Model.conflict(kind, Store.jobs())
	if not other and S.running then other = S.running.plan end
	if other then
		dialog.warning = other.title .. " is still running, and mise would mix the two up. Try again when it is done."
		redraw(S)
		return false
	end
	dialog.warning = nil
	dialog.phase, dialog.output = "running", {}
	S.running = dialog
	tern.kv.set("mise.panelJob", { id = Store.new_id(), kind = kind, op = plan.id, title = plan.title, state = "running", at = now_s(), panel = S.pane or true,
		cwd = plan.cwd, place = Store.place_of(S, plan.cwd, plan.target) })
	redraw(S)
	return true
end

-- Hands a command to the window half, which runs it in a terminal once nothing it clashes with is running.
local function run_in_terminal(S, job: { op: string, title: string, args: { string }, cwd: string?, bump: boolean?, task: string?, place: string? })
	effect(S, "run", {
		op = job.op, title = job.title, args = tern.json.encode(job.args), cwd = job.cwd or Cli.neutral_cwd(),
		bump = if job.bump then "1" else nil, task = job.task, place = job.place or Store.place_of(S, job.cwd),
	})
end

-- Where a command applies, in a word: the folder's name, or "Global".
function Store.place_of(S, cwd: string?, target: string?): string
	if not cwd or cwd == Cli.neutral_cwd() or target == "global" or (target and Store.global_paths(S)[Model.path_key(target, S.windows)]) then return "Global" end
	return Model.basename((string.gsub(cwd, "[/\\]+$", "")))
end

local function run_plan(S)
	local dialog = S.dialog
	if not dialog or dialog.kind ~= "plan" or dialog.phase ~= "review" then return end
	local plan = dialog.plan
	if plan.danger and not dialog.confirm then
		dialog.confirm = true
		redraw(S)
		return
	end
	if TERMINAL_OPS[plan.id] and Model.option("runin", tern.kv.get) == "terminal" then
		S.dialog = nil
		run_in_terminal(S, { op = plan.id, title = plan.title, args = plan.argv, cwd = plan.cwd, bump = plan.bump, place = Store.place_of(S, plan.cwd, plan.target) })
		redraw(S)
		return
	end
	if not claim(S, dialog) then return end
	if plan.file_edit then
		Store.run_file_edit(S, dialog)
		return
	end
	dialog.handle = Cli.exec(plan.argv, { cwd = plan.cwd }, {
		line = function(text: string)
			table.insert(dialog.output, Redaction.text(text))
			if #dialog.output > OUTPUT_LINES then table.remove(dialog.output, 1) end
			redraw(S)
		end,
		exit = function(status: number, took_ms: number, stderr_tail: string)
			finish_run(S, dialog, status, took_ms, stderr_tail)
		end,
	})
end

-- Runs a change whose command the user already saw: no review in between.
local function run_now(S, plan: any)
	plan.dry = nil
	S.dialog = { kind = "plan", plan = plan, phase = "review", output = {} }
	run_plan(S)
end

-- Writes a reviewed task edit, has mise read the result back, restores the file when mise cannot.
function Store.run_file_edit(S, dialog: any)
	local plan = dialog.plan
	local fe = plan.file_edit
	local started = tern.now()
	local function done(ok: boolean, message: string)
		table.insert(dialog.output, message)
		finish_run(S, dialog, if ok then 0 else 1, tern.now() - started, if ok then "" else message)
	end
	local ok, current = pcall(tern.fs.read, fe.path)
	if fe.new_file then
		if ok then
			done(false, fe.path .. " appeared since you reviewed this. Close and create the task again.")
			return
		end
	elseif not ok or current ~= fe.before then
		done(false, "The file changed since you reviewed it. Close this and open the task again.")
		return
	end
	local wrote, why = pcall(tern.fs.write, fe.path, fe.after)
	if not wrote then
		done(false, "Could not write " .. fe.path .. ": " .. tostring(why))
		return
	end
	local function check_back()
		Cli.run("tasks_check", { cwd = plan.cwd }, function(result)
			local present = false
			if result.ok then
				for _, t in Model.list(result.value) do
					if type(t) == "table" and t.name == fe.name then present = true end
				end
			end
			local wanted = fe.kind ~= "delete"
			if result.ok and present == wanted then
				if fe.kind == "create" then S.task = fe.name end
				done(true, (if fe.kind == "create" then "Created " elseif wanted then "Saved " else "Deleted ") .. fe.name .. ". mise reads it back fine.")
			else
				pcall(tern.fs.write, fe.path, fe.before)
				local reason = if result.ok then "mise does not list the task after the change" else (result.error.stderr_tail or result.error.message)
				done(false, "mise could not read the result, so the file was restored. " .. tostring(reason))
			end
		end)
	end
	if not fe.new_file then
		check_back()
		return
	end
	-- A config mise has not seen is untrusted until it is told otherwise; the user reviewed the content above.
	Cli.run("trust_path", { cwd = plan.cwd, path = fe.path }, function(trusted)
		if not trusted.ok then
			pcall(tern.fs.write, fe.path, "")
			done(false, "mise would not trust the new file, so it was emptied. " .. tostring(trusted.error.stderr_tail or trusted.error.message))
			return
		end
		check_back()
	end)
end

local function cancel_run(S)
	local dialog = S.running
	if dialog and dialog.handle then
		dialog.cancelled = true
		dialog.handle.kill()
	end
end

-- Upgrade ------------------------------------------------------------------------------------------------------------

-- What the open upgrade dialog offers: rows with a newer version, each with `picked`. nil while they are read.
function Store.upgrade_list(S): { any }?
	local d = S.dialog
	local plain = Store.data(S, outdated_key(d.scope))
	if not plain then return nil end
	local rows = Store.rows(S, d.scope, if d.bump then d.od else nil)
	if not rows then return nil end
	local out, seen = {}, {}
	for _, r in rows do
		if r.state == "update" and not seen[r.tool] then
			seen[r.tool] = true
			r.picked = d.picked[r.tool]
			if r.picked == nil then
				-- Raising the versions finds more tools; those wait to be chosen.
				local known = plain[r.tool] and plain[r.tool].update
				r.picked = known and (d.want == nil or d.want == r.tool or (d.want == "@here" and r.here) or (d.want == "@global" and not r.here)) or false
			end
			table.insert(out, r)
		end
	end
	return out
end

-- The plan of the open upgrade dialog, or nil when nothing is picked.
function Store.upgrade_plan(S): any
	local d, tools = S.dialog, {}
	for _, r in Store.upgrade_list(S) or {} do if r.picked then table.insert(tools, r.tool) end end
	if #tools == 0 then return nil end
	local cwd = if d.scope == "global" or not S.cwd then Cli.neutral_cwd() else S.cwd
	local plan = Plan.upgrade(cwd, tools, { bump = d.bump, keep_old = d.keep_old }, Cli.caps)
	plan.bump = d.bump or nil
	return plan
end

local function toggle_bump(S, dialog: any)
	dialog.bump = not dialog.bump
	if not dialog.bump or dialog.od then return end
	dialog.loading = true
	Cli.run("outdated", { scope = if dialog.scope == "global" then "global" else "merged", cwd = S.cwd, bump = true }, function(result)
		dialog.loading = false
		if result.ok then dialog.od = Model.parse_outdated(result.value)
		else dialog.bump, dialog.error = false, "mise could not look for newer versions: " .. tostring(result.error.message) end
		redraw(S)
	end)
end

-- Add ----------------------------------------------------------------------------------------------------------------

local function open_add(S)
	S.dialog = { kind = "add", target = if S.scope == "global" and S.tab == "tools" or not S.cwd then "global" else "project", pin = false }
	if Store.data(S, "registry") or S.registry_loading then return end
	S.registry_loading = true
	Cli.run("registry", {}, function(result)
		S.registry_loading = false
		if result.ok then
			local names = {}
			for _, e in Model.list(result.value) do
				if type(e) == "table" and type(e.short) == "string" then
					table.insert(names, { short = e.short, description = e.description })
				end
			end
			table.sort(names, function(a, b) return a.short < b.short end)
			S.ds.registry = { status = "ok", value = names }
		else
			S.ds.registry = { status = "error", error = result.error }
		end
		redraw(S)
	end)
end

-- Registry tools whose name holds `text`, the ones that start with it first.
function Store.registry_hits(S, text: string, limit: number): { any }
	local q = string.lower(text)
	local starts, holds = {}, {}
	if q == "" or string.find(q, "[@:%s]") then return starts end
	for _, e in Store.data(S, "registry") or {} do
		local at = string.find(e.short, q, 1, true)
		if at then table.insert(if at == 1 then starts else holds, e) end
	end
	for _, e in holds do table.insert(starts, e) end
	return table.move(starts, 1, math.min(limit, #starts), 1, {})
end

-- The plan of the open Add dialog for a typed reference, passed through unchanged; else nil and what is wrong with it.
function Store.add_plan(S, text: string): (any, string?)
	local spec = string.match(text, "^%s*(.-)%s*$")
	if spec == "" then return nil, "Enter a tool name or reference, like node@22 or github:owner/tool." end
	if string.find(spec, "%s") then return nil, "A tool reference has no spaces." end
	return Plan.use(if S.dialog.target == "global" then Cli.neutral_cwd() else S.cwd, spec, S.dialog.target, { pin = S.dialog.pin }, Cli.caps), nil
end

-- Actions -----------------------------------------------------------------------------------------------------------

-- Splits typed arguments into separate argv entries; double or single quotes group words.
function Store.split_args(text: string): { string }
	local out, cur, quote = {}, nil, nil
	for ch in string.gmatch(text, utf8.charpattern) do
		if quote then
			if ch == quote then quote = nil else cur = (cur or "") .. ch end
		elseif ch == '"' or ch == "'" then
			quote = ch
			cur = cur or ""
		elseif string.find(ch, "^%s$") then
			if cur then table.insert(out, cur) cur = nil end
		else
			cur = (cur or "") .. ch
		end
	end
	if cur then table.insert(out, cur) end
	return out
end

-- The argv of `mise run`, without the executable.
function Store.task_args(name: string, typed: string): { string }
	local args = { "run", name }
	local extra = Store.split_args(typed)
	if #extra > 0 then table.insert(args, "--") end
	return table.move(extra, 1, #extra, #args + 1, args)
end

-- Runs a task in a terminal; `typed` is what the user entered as arguments, "" for none.
function Store.run_task(S, name: string, typed: string)
	if not Store.task(S, name) then
		effect(S, "toast", { level = "error", text = name .. " is no longer defined in this folder" })
		return
	end
	run_in_terminal(S, { op = "run", title = name, args = Store.task_args(name, typed), cwd = S.cwd, task = name })
end

local function show(S, tab: string)
	S.tab = if table.find(Store.TABS, tab) then tab else "home"
	S.cursor, S.selected = nil, nil
	Store.ensure(S)
end

-- "tools:missing", "tools:local.updates", "tasks:local" or "tasks": a screen and how it is filtered.
local function go(S, target: string)
	local tab, how = string.match(target, "^(%w+):?(.*)$")
	S.filters[tab] = ""
	if tab == "tools" then
		S.scope, S.view = "merged", "all"
		for word in string.gmatch(how, "%w+") do
			if word == "local" or word == "global" then S.scope = word elseif word == "missing" or word == "updates" then S.view = word end
		end
	elseif tab == "tasks" then
		S.task_filter = if how == "local" or how == "global" then how else "all"
	end
	show(S, tab)
end

local function find_history(S, id: string): any
	for _, h in S.history do if h.id == id then return h end end
	return nil
end

-- Actions that only a dialog of one kind answers.
local DIALOG = {}

DIALOG.add = {
	["add.target"] = function(_, d, value) d.target = value end,
	["add.pin"] = function(_, d) d.pin = not d.pin end,
}
DIALOG.upgrade = {
	["upgrade.pick"] = function(S, d, value)
		for _, r in Store.upgrade_list(S) or {} do if r.tool == value then d.picked[value] = not r.picked end end
	end,
	["upgrade.group"] = function(S, d, value) -- "here" or "global": all of them, or none when all are picked
		local group, all = {}, true
		for _, r in Store.upgrade_list(S) or {} do
			if r.here == (value == "here") then
				table.insert(group, r.tool)
				all = all and r.picked
			end
		end
		for _, tool in group do d.picked[tool] = not all end
	end,
	["upgrade.bump"] = toggle_bump,
	["upgrade.keep"] = function(_, d) d.keep_old = not d.keep_old end,
	["upgrade.run"] = function(S)
		local plan = Store.upgrade_plan(S)
		if plan then run_now(S, plan) end
	end,
}
DIALOG.remove = {
	["remove.config"] = function(S, d)
		local r = d.row
		open_plan(S, Plan.unuse(S.cwd or Cli.neutral_cwd(), r.tool, r.requested or r.version, r.source_path, Cli.caps))
	end,
	["remove.uninstall"] = function(S, d)
		local r = d.row
		d.error = Plan.uninstall_guard(Store.data(S, "current") or {}, r.tool, r.version)
		if not d.error then open_plan(S, Plan.uninstall(S.cwd or Cli.neutral_cwd(), r.tool, r.version, Cli.caps)) end
	end,
}
DIALOG.plan = {
	["plan.run"] = run_plan,
	["plan.back"] = function(S, d) if d.phase == "review" then S.dialog = d.return_to end end,
	["plan.copy"] = function(S, d) effect(S, "copy", { text = Plan.command_text(Cli.exe, d.plan.argv) }) end,
}
DIALOG.taskform = {
	["taskform.adv"] = function(_, d) d.advanced = not d.advanced end,
	["taskform.bool"] = function(_, d, value) d.bools[value] = not d.bools[value] end,
	["taskform.file"] = function(_, d) d.as_file = not d.as_file end,
	["taskform.source"] = function(_, d) d.show_source = not d.show_source end,
}

local ACTIONS = {
	tab = show,
	go = go,
	view = function(S, value) S.view, S.cursor, S.selected = value, nil, nil end,
	scope = function(S, value)
		S.scope, S.cursor, S.selected = value, nil, nil
		tern.kv.set("mise.scope", value)
		Store.ensure(S)
	end,
	shut = function(S, value) S.shut[value] = not S.shut[value] or nil end,
	select = function(S, value)
		S.cursor = value
		S.selected = if S.selected == value then nil else value
	end,
	refresh = function(S) Store.refresh(S) end,
	["load.outdated"] = function(S) load(S, outdated_key(S.scope), true) end,
	["doctor.run"] = function(S) load(S, "doctor", true) end,
	["drift.hide"] = function(S) tern.kv.set("mise.driftHidden", Store.drift_signature(S)) end,
	["folder.stay"] = function(S) S.pinned_cwd = S.cwd end,
	["folder.follow"] = function(S)
		S.pinned_cwd = nil
		Store.follow(S)
	end,

	-- Jobs
	["dialog.show"] = function(S) S.dialog = S.running or S.dialog end,
	["job.show"] = function(S, value) effect(S, "job.show", { id = value }) end,
	["job.stop"] = function(S, value) effect(S, "job.stop", { id = value }) end,
	["job.dismiss"] = function(S, value) effect(S, "job.dismiss", { id = value }) end,

	-- Tools
	add = open_add,
	["install.missing"] = function(S)
		-- Merged is what a plain `mise install` covers here; the local list names its own tools.
		local names
		if S.scope == "local" and S.tab == "tools" then
			names = {}
			for _, r in Store.rows(S, "local") or {} do
				if r.state == "missing" then table.insert(names, r.tool .. "@" .. (r.requested or r.version)) end
			end
		end
		run_now(S, Plan.install(if S.scope == "global" and S.tab == "tools" or not S.cwd then Cli.neutral_cwd() else S.cwd, names, Cli.caps))
	end,
	["install.one"] = function(S, value)
		local r = Store.find_row(S, value)
		if r then run_now(S, Plan.install(S.cwd or Cli.neutral_cwd(), { r.tool .. "@" .. (r.requested or r.version) }, Cli.caps)) end
	end,
	-- value: a tool, "@here", "@global", or nothing for all of them.
	["upgrade.review"] = function(S, value)
		S.dialog = { kind = "upgrade", scope = if S.tab == "tools" and S.scope == "global" or not S.cwd then "global" else "merged",
			want = value, picked = {}, bump = false, keep_old = false }
		Store.ensure(S)
	end,
	["remove.open"] = function(S, value)
		local row = Store.find_row(S, value)
		if row then S.dialog = { kind = "remove", row = row } end
	end,
	trust = function(S, value) open_plan(S, Plan.trust(S.cwd or Cli.neutral_cwd(), value)) end,
	prune = function(S) open_plan(S, Plan.prune(S.cwd or Cli.neutral_cwd(), Cli.caps)) end,
	open = function(S, value)
		local path, line = string.match(value, "^(.*)&line=(%d+)$")
		effect(S, "edit", { path = path or value, line = line })
	end,

	-- Tasks
	["task.filter"] = function(S, value) S.task_filter, S.task, S.cursor = value, nil, nil end,
	-- The groups menu. Several groups come as one text, a line each.
	["task.toggle"] = function(S, value) set_groups(S, function(id, on) if id == value then return not on end return on end) end,
	["task.show"] = function(S, value) set_groups(S, function(id, on) return on or listed(value, id) end) end,
	["task.hide"] = function(S, value) set_groups(S, function(id, on) return on and not listed(value, id) end) end,
	["task.only"] = function(S, value) set_groups(S, function(id) return listed(value, id) end) end,
	["task.select"] = function(S, value) S.task, S.cursor = value, "task:" .. value end,
	["task.close"] = function(S) S.task, S.cursor = false, nil end,
	["task.open"] = function(S, value)
		go(S, "tasks")
		S.task, S.cursor = value, "task:" .. value
	end,
	["task.run"] = function(S, value) Store.run_task(S, value, "") end,
	["task.new"] = function(S) Store.open_taskform(S, "create", nil) end,
	["task.edit"] = function(S, value) Store.open_taskform(S, "edit", value) end,
	["task.delete"] = function(S, value) Store.delete_task(S, value) end,

	-- Activity
	activity = function(S, value) S.activity, S.selected = value, nil end,
	["history.again"] = function(S, value)
		local h = find_history(S, value)
		if h and h.args then
			run_in_terminal(S, { op = h.op, title = h.title, args = h.args, cwd = h.cwd, bump = h.bump, task = if h.op == "run" then h.title else nil })
		end
	end,

	-- Settings
	["settings.tab"] = function(S, value)
		S.settings_tab = value
		Store.ensure(S)
	end,
	option = function(S, value)
		local name, choice = string.match(value, "^(%w+):(%w+)$")
		local def = name and Model.BAR[name]
		if def and table.find(def.values, choice) then
			tern.kv.set(def.key, choice)
			effect(S, "bar", {})
		end
	end,
	["setting.edit"] = function(S, value) S.dialog = { kind = "setting", key = value } end,
	["setting.reset"] = function(S, value) open_plan(S, Plan.setting_unset(S.cwd or Cli.neutral_cwd(), value)) end,
	["exe.choose"] = function(S) effect(S, "choose_exe", {}) end,
}

function Store.dispatch(S, act: string, value: string?)
	local dialog = S.dialog
	if act == "dialog.close" then
		close_dialog(S)
		return
	elseif act == "dialog.stop" then
		cancel_run(S)
		return
	end
	local own = dialog and DIALOG[dialog.kind] and DIALOG[dialog.kind][act]
	if own then
		own(S, dialog, value)
	elseif ACTIONS[act] then
		ACTIONS[act](S, value)
	else
		return
	end
	redraw(S)
end

-- Tasks as text -------------------------------------------------------------------------------------------------------

local function read_file(path: string): string?
	local ok, text = pcall(tern.fs.read, path)
	return if ok then text else nil
end

-- Loads the lines that define a task: { path, text, block } or { path, reason }.
function Store.task_definition(S, name: string): any
	local task = Store.task(S, name)
	if not task then return { reason = "The task is no longer defined here." } end
	if not task.toml then
		return { path = task.file or task.source, reason = "script", task = task }
	end
	local text = read_file(task.source)
	if not text then return { path = task.source, reason = "Could not read " .. tostring(task.source), task = task } end
	local block = Tasks.find(text, name)
	if not block then return { path = task.source, reason = "Could not find [tasks." .. name .. "] in the file.", task = task } end
	if block.kind == "inline" then return { path = task.source, reason = "inline", text = text, block = block, task = task } end
	return { path = task.source, text = text, block = block, task = task }
end

local TASK_TEXT_KEYS = {}
for _, k in Tasks.KEYS do if k.kind ~= "bool" then table.insert(TASK_TEXT_KEYS, k.key) end end
Store.TASK_TEXT_KEYS = TASK_TEXT_KEYS

-- mode: "create" | "edit". The fields are prefilled from the file; empty ones stay out of the TOML.
function Store.open_taskform(S, mode: string, name: string?)
	local d = { kind = "taskform", mode = mode, name = name, bools = {}, prefill = {}, advanced = false }
	if mode == "edit" and name then
		local def = Store.task_definition(S, name)
		if def.reason or not def.block or def.block.kind ~= "table" then
			S.dialog = { kind = "taskinfo", name = name, def = def }
			redraw(S)
			return
		end
		d.def = def
		d.form = Tasks.form(def.block)
		for key, text in d.form.values do d.prefill["f_t_" .. key] = text end
		for key, on in d.form.bools do d.bools[key] = on end
		for _, key in { "alias", "dir", "shell", "sources", "outputs", "hide", "quiet", "silent", "raw", "depends_post", "wait_for", "run_windows" } do
			if d.form.values[key] or d.form.bools[key] then d.advanced = true end
		end
	end
	S.dialog = d
	redraw(S)
end

local function typed_from(S, fields: { [string]: string }): any
	local d = S.dialog
	local typed = { values = {}, bools = table.clone(d.bools) }
	for _, key in TASK_TEXT_KEYS do typed.values[key] = fields["f_t_" .. key] or "" end
	return typed
end
Store.typed_from = typed_from

-- What saving the open form would write: { lines, diff } for edit, { lines } for create. nil when invalid.
function Store.taskform_preview(S, fields: { [string]: string }): any
	local d = S.dialog
	local typed = typed_from(S, fields)
	if d.mode == "create" then
		local name = string.match(fields.f_t_name or "", "^%s*(.-)%s*$")
		return { lines = Tasks.new_block(if name == "" then "name" else name, typed), typed = typed }
	end
	local changes = Tasks.changes(d.form, typed)
	local lines, err = Tasks.apply(d.def.block, changes)
	if not lines then return { error = err, typed = typed } end
	return { lines = lines, diff = Tasks.diff(d.def.block.lines, lines), changes = changes, typed = typed }
end

-- Where a new task is written: the config in the focused folder (mise.toml first), else a new mise.toml there.
-- Returns the path and its text (nil when the file does not exist yet).
function Store.create_target(S): (string, string?)
	local best
	for _, c in Store.data(S, "config") or {} do
		if S.cwd and Model.same_path(Model.dirname(c.path), S.cwd, S.windows) and not Store.global_paths(S)[Model.path_key(c.path, S.windows)] then
			local base_name = string.lower(Model.basename(c.path))
			if base_name == "mise.toml" then best = c.path break end
			if best == nil and (base_name == ".mise.toml" or base_name == "mise.local.toml") then best = c.path end
		end
	end
	if best then return best, read_file(best) or "" end
	local sep = if S.cwd and string.find(S.cwd, "\\", 1, true) then "\\" else "/"
	local path = (string.gsub(S.cwd or "", "[/\\]$", "")) .. sep .. "mise.toml"
	local existing = read_file(path)
	return path, existing
end

function Store.delete_task(S, name: string)
	local def = Store.task_definition(S, name)
	if def.reason or not def.block or def.block.kind ~= "table" then
		S.dialog = { kind = "taskinfo", name = name, def = def }
		redraw(S)
		return
	end
	local after = Tasks.splice(def.block, nil)
	local diff = {}
	for _, l in def.block.lines do table.insert(diff, "- " .. l) end
	local plan = Plan.file_edit(S.cwd or Cli.neutral_cwd(), def.path, name, "delete", def.text, after, diff)
	open_plan(S, plan)
end

local function submit_taskform(S, fields: { [string]: string })
	local d = S.dialog
	local preview = Store.taskform_preview(S, fields)
	if preview.error then
		d.error = preview.error
		redraw(S)
		return
	end
	if d.mode == "create" then
		local name = string.match(fields.f_t_name or "", "^%s*(.-)%s*$")
		if name == "" then d.error = "Give the task a name." redraw(S) return end
		if string.find(name, "%s") then d.error = "A task name has no spaces. Use - or : to separate words." redraw(S) return end
		if Store.task(S, name) then d.error = "A task named " .. name .. " already exists here." redraw(S) return end
		if not S.cwd then d.error = "No folder is in focus." redraw(S) return end
		local run = preview.typed.values.run
		if (run == nil or run == "") and not d.as_file then d.error = "Enter the command to run." redraw(S) return end
		if d.as_file then
			open_plan(S, Plan.task_add(S.cwd, name, preview.typed, true, Tasks.split_list))
			return
		end
		-- mise's `tasks add` shell-quotes the command, which breaks anything with &&, quotes or several lines. The
		-- table is written to the file directly instead, and mise reads it back.
		local path, text = Store.create_target(S)
		local eol = if text and string.find(text, "\r\n", 1, true) then "\r\n" else "\n"
		local block = table.concat(preview.lines, eol)
		local body = if text == nil or string.match(text, "^%s*$") then block .. eol else string.gsub(text, "%s+$", "") .. eol .. eol .. block .. eol
		local diff = {}
		for _, l in preview.lines do table.insert(diff, "+ " .. l) end
		local plan = Plan.file_edit(S.cwd, path, name, "create", text or "", body, diff, text == nil)
		open_plan(S, plan)
		return
	end
	if #preview.changes == 0 then
		d.error = "Nothing changed."
		redraw(S)
		return
	end
	local newtext = Tasks.splice(d.def.block, preview.lines)
	local plan = Plan.file_edit(S.cwd or Cli.neutral_cwd(), d.def.path, d.name, "edit", d.def.text, newtext, preview.diff)
	open_plan(S, plan)
end

-- Enter or a form's main button, with the text of the fields. Returns whether it did something.
function Store.submit(S, fields: { [string]: string }): boolean
	local dialog = S.dialog
	if not dialog then
		local task = S.tab == "tasks" and Store.current_task(S)
		if not task then return false end
		Store.run_task(S, task.name, fields.f_args or "")
		return true
	end
	if dialog.kind == "add" then
		local plan, err = Store.add_plan(S, fields.f_add or "")
		if plan then run_now(S, plan) else dialog.error = err end
		redraw(S)
		return true
	elseif dialog.kind == "taskform" then
		submit_taskform(S, fields)
		return true
	elseif dialog.kind == "setting" then
		local v = string.match(fields.f_value or "", "^%s*(.-)%s*$")
		if v == "" then
			dialog.error = "Enter a value."
			redraw(S)
			return true
		end
		open_plan(S, Plan.setting(S.cwd or Cli.neutral_cwd(), dialog.key, v))
		return true
	elseif dialog.kind == "plan" and dialog.phase == "review" then
		run_plan(S)
		return true
	end
	return false
end

-- One setting from the extended listing; dotted keys ("upgrade.prune_after") are nested objects there.
function Store.setting(S, key: string): any
	local node = Store.data(S, "settings")
	for part in string.gmatch(key, "[^%.]+") do
		if type(node) ~= "table" then return nil end
		node = node[part]
	end
	return node
end

return Store
