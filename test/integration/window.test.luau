--!nonstrict
-- The window half against real mise and a pretend window: what the bar says per folder and per option, its cards, where the
-- panel goes, and how changes and tasks share the terminals.
local fs = require("@lune/fs")
local Lib = require("../lib")
local Shim = require("../shim")
local World = require("./world")
local check, eq = Lib.check, Lib.eq
local ROOT = Lib.root()

local w = World.new("window")
-- A global tool, a project with one tool and two tasks, and an empty one.
fs.writeFile(w.env.MISE_GLOBAL_CONFIG_FILE, '[tools]\njq = "1.7.1"\n')
local proj = w.project("app", '[tools]\nbat = "latest"\n[tasks.build]\ndescription = "Build the app"\nrun = "echo hi"\n[tasks.lint]\nrun = "echo lint"\n')
local empty = w.project("empty", "")

-- A window with one tab. New terminals show their prompt only when the test says so, as a slow profile would.
local win = { focused = 1, next = 10, panes = {}, root = nil }
win.panes[1] = { pane = 1, kind = "terminal", cwd = proj, tab = 1, at_prompt = true, program = "pwsh" }
win.root = { pane = 1 }
local function replace_leaf(node, id, with)
	if node.pane then return if node.pane == id then with else node end
	node[1], node[2] = replace_leaf(node[1], id, with), replace_leaf(node[2], id, with)
	return node
end
local function new_terminal(launch, tab)
	local id = win.next
	win.next += 1
	win.panes[id] = { pane = id, kind = "terminal", cwd = launch.cwd, tab = tab, at_prompt = false, program = "pwsh" }
	return id
end
local splits = 0
Shim.cx.session = {
	focused = function() return win.focused end,
	pane = function(_, id) return win.panes[id] end,
	panes = function() local out = {} for _, p in win.panes do table.insert(out, p) end table.sort(out, function(a, b) return a.pane < b.pane end) return out end,
	tab_of = function(_, id) return win.panes[id] and win.panes[id].tab end,
	layout = function() return { root = win.root } end,
	event = function() error("cx.session:event reaches no block drawn by a UI bundle") end,
}
Shim.cx.layout = {
	split = function(_, target, dir, launch, reveal)
		local id = new_terminal(launch, win.panes[target].tab)
		splits += 1
		win.root = replace_leaf(win.root, target, { split = dir, id = splits, ratio = 0.5, { pane = target }, { pane = id } })
		table.insert(Shim.effects, { "split", target, dir, launch, reveal, id })
		return id
	end,
	new_tab = function(_, launch, reveal)
		local id = new_terminal(launch, 2)
		table.insert(Shim.effects, { "tab", launch, reveal, id })
		return id
	end,
	set_ratio = function(_, _tab, id, ratio) table.insert(Shim.effects, { "ratio", id, ratio }) return true end,
	focus = function(_, id) win.focused = id table.insert(Shim.effects, { "focus", id }) end,
	close = function() end, unpark = function() end,
}
Shim.cx.docs = { open = function(_, path, opts) table.insert(Shim.effects, { "docs", path, opts }) return 5 end }
Shim.cx.prompt = function() return nil end
Shim.cx.new_block = function(_, kind, args, how, opts)
	table.insert(Shim.effects, { "new_block", kind, args, how, opts })
	win.panes[7] = { pane = 7, kind = "plugin", block = kind, tab = 1 }
	return 7
end

Shim.load(ROOT .. "/window.luau")
-- Tern stops a bar that takes more than 4 ms: drawing it must never be what searches the disk for mise.
eq("the first bar draws before mise was looked for", Shim.status_fn(win.panes[1])[1].text, "mise")
local Store = Shim.load(ROOT .. "/store.luau")
local kv = Shim.kv
-- Nor what reads kv: the first read after a change parses the whole file, which alone took 7 ms with real data.
local reads_while_drawing = 0
local function draw(fn, pane)
	local store = Shim.tern.kv
	local get = store.get
	store.get = function(k) reads_while_drawing += 1 return get(k) end
	local out = fn(pane or win.panes[1])
	store.get = get
	return out
end

local function fire(name, ev) for _, fn in Shim.handlers[name] or {} do fn(ev or {}, Shim.cx) end end
local function encode(text) return (string.gsub(text, "[^%w]", function(c) return string.format("%%%02X", string.byte(c)) end)) end
local function link(kind, data)
	local q = {}
	for k, v in data or {} do table.insert(q, k .. "=" .. encode(v)) end
	return Shim.route({ url = "mise://" .. kind .. "?" .. table.concat(q, "&") }, Shim.cx)
end
local function run(op, title, args, extra)
	local data = { op = op, title = title, args = Shim.tern.json.encode(args), cwd = proj }
	for k, v in extra or {} do data[k] = v end
	return link("run", data)
end
local function task(name) return run("run", name, { "run", name }, { task = name }) end
local function bar(pane)
	local parts = {}
	for _, s in draw(Shim.status_fn, pane) or {} do table.insert(parts, s.text) end
	return table.concat(parts, " | ")
end
local function shows(name, want)
	Shim.wait_for(function() return bar() == want end, 5)
	eq(name, bar(), want)
end
local function job(title)
	for _, j in kv["mise.jobs"] or {} do if j.title == title then return j end end
	return nil
end
local function states()
	local parts = {}
	for _, j in kv["mise.jobs"] or {} do table.insert(parts, j.title .. ":" .. j.state) end
	return table.concat(parts, " ")
end
-- Lets the shell of a job show its prompt, and waits for the command to be typed there.
local function ready(title)
	win.panes[job(title).pane].at_prompt = true
	return Shim.wait_for(function() local j = job(title) return j ~= nil and j.state == "running" end, 5)
end
local function start_event(title)
	local j = job(title)
	win.panes[j.pane].at_prompt = false
	fire("command_started", { pane = j.pane, line = j.line })
end
local function finish(title, status)
	local j = job(title)
	win.panes[j.pane].at_prompt = true
	win.panes[j.pane].last = { line = j.line, status = status, took_ms = 1200 }
	fire("command_finished", { pane = j.pane, line = j.line, status = status, took_ms = 1200 })
end
local function effects(kind)
	local out = {}
	for _, e in Shim.effects do if e[1] == kind then table.insert(out, e) end end
	return out
end
local function toasts() local out = {} for _, e in effects("toast") do table.insert(out, e[2] .. ": " .. e[3]) end return table.concat(out, " | ") end

Lib.section("what it registers")
check("the segments of the bar", Shim.status_fn ~= nil)
for _, id in { "mise", "jobs", "missing", "updates", "tasks" } do check("widget " .. id, Shim.widgets[id] ~= nil) end
for _, id in { "open", "tasks", "upgrade", "close", "refresh", "bar-main", "bar-jobs", "bar-missing", "bar-updates", "bar-tasks" } do check("command " .. id, Shim.commands[id] ~= nil) end

Lib.section("the bar follows the focused folder")
kv["mise.updateEvery"] = "off"
eq("nothing read yet", bar(), "mise")
fire("focus", { pane = 1 })
check("the lists arrive", Shim.wait_for(function() return bar() == "1 local | 1 missing | 2 tasks" end, 60), bar())
eq("the folder is recorded for the panel", kv["mise.focus"] and kv["mise.focus"].cwd, proj)
local seg = draw(Shim.status_fn)[2]
eq("each segment has its own click", seg.command, "plugin.mise.bar-missing")
eq("and the tone the bar knows", seg.tone, "warn")
win.panes[1].cwd = empty
fire("cwd", { pane = 1 })
check("another folder, other counts: the dynamic ones are gone", Shim.wait_for(function() return bar() == "0 local" end, 60), bar())
eq("the first folder keeps its own", bar({ kind = "terminal", cwd = proj }), "1 local | 1 missing | 2 tasks")
win.panes[2] = { pane = 2, kind = "plugin", block = "mise.panel", tab = 1 }
win.focused = 2
fire("focus", { pane = 2 })
Shim.settle(5)
eq("the panel in focus keeps the last shell's folder", kv["mise.focus"].cwd, empty)
eq("and the bar still speaks of it", bar(win.panes[2]), "0 local")
win.panes[2], win.focused, win.panes[1].cwd = nil, 1, proj
fire("focus", { pane = 1 })
Shim.settle(20)

Lib.section("every option")
local function with(options, want)
	for k, v in options do kv[k] = v end
	link("bar")
	shows(want, want)
	for k in options do kv[k] = nil end
end
with({ ["mise.widgetMode"] = "global" }, "1 global | 1 missing | 2 tasks")
with({ ["mise.widgetMode"] = "mixed" }, "1 local, 1 global | 2 missing | 2 tasks")
with({ ["mise.widgetMode"] = "merged", ["mise.barMissing"] = "off" }, "2 tools | 2 tasks")
with({ ["mise.barTasks"] = "off" }, "1 local | 1 missing")
with({ ["mise.barLayout"] = "combined" }, "1 local · 1 missing · 2 tasks")
kv["mise.barLayout"] = "widgets"
link("bar")
check("widgets: no segments", Shim.wait_for(function() return draw(Shim.status_fn) == nil end, 5))
eq("the widget speaks instead", draw(Shim.widgets.missing.render).text, "1 missing")
eq("a widget with nothing to say hides", draw(Shim.widgets.jobs.render), nil)
kv["mise.barLayout"] = nil
link("bar")
shows("and the segments come back", "1 local | 1 missing | 2 tasks")
eq("drawing never reads kv", reads_while_drawing, 0)

Lib.section("cards over the bar")
-- Each card has an id of its own; at most one is up.
local function card() local _, m = next(Shim.mounts) return m end
local function act(value) card().spec.event({ ev = "action", key = "x", value = value }, Shim.cx) end
Shim.commands["bar-tasks"].run(Shim.cx)
check("a click opens the card", card() ~= nil and card().spec.slot == "statusbar.popover")
eq("typing takes the focus", card().model.focus.key, "f_filter")
Shim.commands["bar-tasks"].run(Shim.cx)
eq("a second click closes it", card(), nil)
Shim.commands["bar-tasks"].run(Shim.cx)
Shim.commands["bar-missing"].run(Shim.cx)
check("another segment changes the card", card() ~= nil and card().model.main.c[1].c[1].p.spans[1].t == "1 missing")
Shim.effects = {}
act("install")
eq("Install all closes it", card(), nil)
eq("and starts a job that names what the bar counted", job("Install bat@latest") and table.concat(job("Install bat@latest").argv, " "), "install bat@latest")
link("job.stop", { id = job("Install bat@latest").id })
eq("a job that has not started typing is not interrupted", #effects("run"), 0)
win.panes[job("Install bat@latest").pane] = nil
fire("pane_closed", { pane = 10 })
eq("closing its terminal takes it away", kv["mise.jobs"] and #kv["mise.jobs"], 0)

Lib.section("a task runs in a real shell below, once its prompt is there")
Shim.effects = {}
task("build")
local split = effects("split")[1]
check("below the shell in focus", split ~= nil and split[2] == 1 and split[3] == "down", split)
eq("in the project", split[4].cwd, proj)
eq("with no command: a pane that runs one closes with it", split[4].command, nil)
eq("the focus stays where it was", split[5].focus, false)
eq("waiting for the prompt", states(), "build:starting")
eq("nothing typed yet", #effects("run"), 0)
check("the prompt shows and it runs", ready("build"))
check("typed as a person would, with Return", string.match(effects("run")[1][3], "run build\r$") ~= nil and string.find(effects("run")[1][3], "mise", 1, true) ~= nil, effects("run")[1][3])
-- The time goes on by itself, though nothing about the job changes.
check("the bar names it and counts the time", Shim.wait_for(function() return string.match(bar(), "^1 local | build · [2-9]s | 1 missing | 2 tasks$") ~= nil end, 8), bar())
Shim.commands["bar-main"].run(Shim.cx)
eq("the job knows its folder", job("build").place, "app")
act("kind=jobs")
local function texts(node, out)
	out = out or {}
	for _, s in (node.p and node.p.spans) or {} do table.insert(out, s.t) end
	if node.p and type(node.p.text) == "string" then table.insert(out, node.p.text) end
	for _, c in node.c or {} do texts(c, out) end
	return out
end
local function card_time() return string.match(table.concat(texts(card().model.main), "|"), "app · (%d+)s") end
local first = card_time()
check("so does its card, with the folder", first ~= nil, table.concat(texts(card().model.main), "|"))
check("and it goes on there too", Shim.wait_for(function() return tonumber(card_time()) > tonumber(first) end, 8), card_time())
act("close")
eq("remembered as recent", Store.recent_of(proj)[1], "build")
eq("and as running", kv["mise.taskRuns"][Store.project_key(proj)].build.state, "running")

Lib.section("tasks and changes side by side")
Shim.effects = {}
start_event("build")
task("build")
eq("the same task twice shows the one that runs", #effects("split"), 0)
check("and says so", string.find(toasts(), "already running", 1, true) ~= nil, toasts())
win.focused = 1
task("lint")
run("upgrade", "Upgrade node", { "upgrade", "node" })
run("upgrade", "Upgrade jq", { "upgrade", "jq" })
eq("all of them start", states(), "build:running lint:starting Upgrade node:starting Upgrade jq:starting")
local s = effects("split")
check("beside each other, not on top of the shell", #s == 2 and s[1][3] == "right" and s[2][3] == "right", #s)
eq("a fourth would be too narrow: it gets a tab", #effects("tab"), 1)
local ratios = effects("ratio")
local shares = {}
for i = math.max(1, #ratios - 1), #ratios do table.insert(shares, string.format("%.2f", ratios[i][3])) end
eq("with equal shares, and more room for the shell above", table.concat(shares, " "), "0.33 0.50")
check("the upgrades run at the same time", ready("Upgrade node") and ready("Upgrade jq") and ready("lint"))
for _, kind in { "main", "missing", "updates", "tasks", "jobs" } do
	Shim.commands["bar-main"].run(Shim.cx)
	act("kind=" .. kind)
	local parts = card().model.main.c
	local foot = parts[#parts].c
	eq(kind .. ": Open mise is the last thing in the foot", foot[#foot].p.text, "Open mise")
	check(kind .. ": and the folder the first", string.find(table.concat(texts(foot[1])), "app", 1, true) ~= nil, table.concat(texts(foot[1])))
	act("close")
end
shows("counted in the bar", "1 local | 4 running | 1 missing | 2 tasks")

Lib.section("what mise would mix up waits its turn")
Shim.effects = {}
run("prune", "Prune unused versions", { "prune" })
run("use", "Add fd to this project", { "use", "fd" })
eq("a removal waits for the installs, and the next change for it", states(), "build:running lint:running Upgrade node:running Upgrade jq:running Prune unused versions:waiting Add fd to this project:waiting")
check("the user is told for what", string.find(toasts(), "Prune unused versions waits for Upgrade node", 1, true) ~= nil, toasts())
task("build2")
check("a task still starts at once", job("build2").state == "starting")
start_event("Upgrade node") finish("Upgrade node", 0)
eq("one of two done: still waiting", job("Prune unused versions").state, "waiting")
start_event("Upgrade jq") finish("Upgrade jq", 0)
eq("both done: it starts by itself, in a prompt already there", job("Prune unused versions").state, "running")
eq("the config change waits for the removal", job("Add fd to this project").state, "waiting")
check("an idle terminal is used again", job("Prune unused versions").pane == 12 or job("Prune unused versions").pane == 13, job("Prune unused versions").pane)
check("done changes leave the list and are said", string.find(toasts(), "success: Upgrade node: done", 1, true) ~= nil and job("Upgrade node") == nil, toasts())
start_event("Prune unused versions") finish("Prune unused versions", 0)
eq("then its turn comes", job("Add fd to this project").state, "running")
link("job.dismiss", { id = job("Add fd to this project").id })
check("one that started cannot be dismissed", job("Add fd to this project") ~= nil)

Lib.section("a panel's own change counts too")
kv["mise.panelJob"] = { id = "p", kind = "write", op = "setting", title = "Set x", state = "running", at = os.time(), panel = true }
run("use", "Add rg to this project", { "use", "rg" })
eq("it waits for the panel", job("Add rg to this project").state, "waiting")
link("job.dismiss", { id = job("Add rg to this project").id })
eq("a waiting one can be cancelled", job("Add rg to this project"), nil)
kv["mise.panelJob"] = nil

Lib.section("failures stay, stops do not")
ready("build2")
finish("lint", 3)
eq("a failed task stays with its exit code", job("lint") and job("lint").state .. job("lint").status, "failed3")
check("the bar says it", string.find(bar(), "lint failed", 1, true) ~= nil, bar())
eq("history has it", kv["mise.history"][1].title .. " " .. kv["mise.history"][1].status, "lint failed")
Shim.effects = {}
link("job.show", { id = job("lint").id })
eq("Show goes to its terminal", effects("focus")[1][2], job("lint").pane)
win.focused = 1
link("job.dismiss", { id = job("lint").id })
eq("dismissed", job("lint"), nil)
link("job.stop", { id = job("build").id })
eq("Stop presses Ctrl+C there", effects("run")[1][3], "\3")
finish("build", 1)
eq("however the shell reports it, it was stopped", kv["mise.history"][1].title .. " " .. kv["mise.history"][1].status, "build stopped")
eq("and leaves the list", job("build"), nil)
win.panes[job("build2").pane] = nil
fire("pane_closed", { pane = 99 })
eq("closing the terminal of a running task ends it as stopped", kv["mise.history"][1].title .. " " .. kv["mise.history"][1].status, "build2 stopped")

Lib.section("a missed end is noticed")
check("it is running", job("Add fd to this project").state == "running")
local fd = job("Add fd to this project")
local list = table.clone(kv["mise.jobs"])
for i, j in list do if j.id == fd.id then list[i] = table.clone(j) list[i].at = os.time() - 60 end end
kv["mise.jobs"] = list
win.panes[fd.pane].last = { line = fd.line, status = 0, took_ms = 10 }
check("from the shell's last command", Shim.wait_for(function() return job("Add fd to this project") == nil end, 6), states())
eq("as done", kv["mise.history"][1].status, "ok")

Lib.section("in a new tab, when the settings say so")
kv["mise.terminalOpens"] = "tab"
for id in win.panes do if id ~= 1 and id ~= 7 then win.panes[id].last = { line = "something else", status = 0, took_ms = 1 } end end
Shim.effects = {}
task("build")
eq("a tab, not a split", #effects("tab") .. "/" .. #effects("split"), "1/0")
eq("without switching to it", effects("tab")[1][3].focus, false)
kv["mise.terminalOpens"] = nil

Lib.section("the panel")
Shim.effects, Shim.told = {}, {}
Shim.commands.open.run(Shim.cx)
local nb = effects("new_block")[1]
eq("new block of the plugin's kind", nb and nb[2], "mise.panel")
eq("beside the focused pane", nb and nb[4], "beside")
Shim.commands.tasks.run(Shim.cx)
eq("an open one is told instead of opened again", #effects("new_block"), 1)
local said = Shim.told[#Shim.told]
eq("through the host", said and said.pane .. " " .. said.event.act .. " " .. said.event.value, "7 go tasks")

Lib.section("the output of a change that runs in a panel")
local function offers(node, action)
	if type(node) ~= "table" then return false end
	if node.p and node.p.actions and node.p.actions.click == action then return true end
	for _, child in node.c or {} do if offers(child, action) then return true end end
	return false
end
win.panes[8] = { pane = 8, kind = "plugin", block = "mise.panel", tab = 1 }
kv["mise.panelJob"] = { id = "p", kind = "fetch", op = "install", title = "Install jq", state = "running", at = os.time(), panel = 8 }
Shim.commands["bar-jobs"].run(Shim.cx)
check("the card offers to show it", card() ~= nil and offers(card().model.main, "dialog.show=8"))
Shim.effects, Shim.told = {}, {}
act("dialog.show=8")
eq("the card closes", card(), nil)
eq("the panel that runs it takes the focus, not the last one used", effects("focus")[1] and effects("focus")[1][2], 8)
eq("and opens the dialog", Shim.told[1] and Shim.told[1].pane .. " " .. Shim.told[1].event.act, "8 dialog.show")
win.panes[8], win.focused = nil, 1
Shim.commands["bar-jobs"].run(Shim.cx)
check("a panel of another window cannot be shown from here", card() ~= nil and not offers(card().model.main, "dialog.show=8"))
Shim.commands["bar-jobs"].run(Shim.cx)
kv["mise.panelJob"] = nil
Shim.effects = {}
link("edit", { path = "C:/x/mise.toml", line = "4" })
check("edit opens the file", effects("docs")[1] and effects("docs")[1][2] == "C:/x/mise.toml" and effects("docs")[1][3].line == 4)
eq("a link it does not know is left to others", link("nonsense"), nil)

Shim.settle(30)
w.cleanup()
Lib.finish()
