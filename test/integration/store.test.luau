--!nonstrict
-- The store against the real mise, in a throwaway world: reading, previews, installing, adding, removing, tasks,
-- settings, the widget snapshot and stale-answer handling.
local fs = require("@lune/fs")
local Lib = require("../lib")
local Shim = require("../shim")
local World = require("./world")
local check, eq = Lib.check, Lib.eq

local ROOT = Lib.root()
local w = World.new("store")
local Cli = Shim.load(ROOT .. "/misecli.luau")
local Store = Shim.load(ROOT .. "/store.luau")
local Plan = Shim.load(ROOT .. "/plan.luau")
local Model = Shim.load(ROOT .. "/model.luau")

local function new_store(cwd: string)
	Shim.tern.kv.set("mise.focus", { cwd = cwd })
	local S = Store.new({
		pane = 7, redraw = function() end,
		effect = function(_, kind, data) table.insert(Shim.effects, { "effect", kind, data }) end,
	})
	Store.start(S)
	Shim.wait_for(function() return S.setup.status == "ok" or S.setup.status == "missing" end, 40)
	return S
end

local function settled(S, keys: { string }): boolean
	return Shim.wait_for(function()
		for _, k in keys do
			local d = S.ds[k]
			if not d or d.status == "loading" then return false end
		end
		return true
	end, 60)
end

local function row_for(S, tool: string)
	for _, r in (Store.rows(S, "merged")) or {} do if r.tool == tool then return r end end
	return nil
end

-- Presses the plan's button and waits for its end. An instant change closes its own dialog when it worked.
local function run_dialog(S, timeout_s: number?): boolean
	Store.dispatch(S, "plan.run")
	return Shim.wait_for(function() return S.running == nil and not (S.dialog and S.dialog.phase == "review" and not S.dialog.confirm) end, timeout_s or 120)
end

local function effect_of(kind: string): any
	for i = #Shim.effects, 1, -1 do
		local e = Shim.effects[i]
		if e[1] == "effect" and e[2] == kind then return e[3] end
	end
	return nil
end

-- Reads every list again, as opening each screen would.
local function reread(S, tab: string)
	Store.dispatch(S, "tab", tab)
	settled(S, Store.needs(S))
end

-- Setup ------------------------------------------------------------------------------------------------------------
Lib.section("setup finds mise and its flags")
local proj = w.project("app", '[tools]\njq = "1.7.1"\n')
local S = new_store(proj)
eq("mise found", S.setup.status, "ok")
check("version parsed", Cli.version ~= nil and string.match(Cli.version, "^%d+%.%d+%.%d+$") ~= nil, Cli.version)
check("flag probes saw --dry-run on use", Cli.caps.use_dry_run == true)
check("flag probes saw --no-prune on unuse", Cli.caps.unuse_no_prune == true)
check("flag probes saw --prunable on ls", Cli.caps.ls_prunable == true)

-- Reading ------------------------------------------------------------------------------------------------------------
Lib.section("merged read: a requested tool that is not installed is Missing")
reread(S, "tools")
local jq = row_for(S, "jq")
check("jq is requested here", jq ~= nil)
eq("and missing", jq and jq.state, "missing")
eq("request text kept", jq and jq.requested, "1.7.1")
eq("it belongs to this folder", jq and jq.here, true)
check("the source is this project's mise.toml", jq and jq.source_path and string.find(string.lower(jq.source_path), "app[/\\]mise.toml") ~= nil, jq and jq.source_path)
check("global is empty in a fresh world", #(Store.data(S, "global") or {}) == 0)
local view = Store.tool_view(S)
eq("the view counts it", view.counts.missing, 1)
eq("and puts it first", view.groups[1].key, "missing")

-- Install --------------------------------------------------------------------------------------------------------------
Lib.section("installing goes to a terminal by default")
Shim.effects = {}
Store.dispatch(S, "install.missing")
local asked = effect_of("run")
eq("no dialog stays open", S.dialog, nil)
eq("the window gets the command", asked and asked.args, '["install"]')
eq("with its folder", asked and asked.cwd, proj)
eq("and what it is", asked and asked.op, "install")
check("nothing ran in the panel", not fs.isDir(w.env.MISE_INSTALLS_DIR .. "/jq"))
eq("and where it applies", asked and asked.place, "app")

-- mise took 9 s and more to remove one tool from a real config, with the whole panel behind a dialog.
Lib.section("so does a removal from a config")
Shim.effects = {}
Store.dispatch(S, "remove.open", jq.id)
Store.dispatch(S, "remove.config")
eq("the plan has a short name", S.dialog.plan.title, "Remove jq")
Store.dispatch(S, "plan.run")
asked = effect_of("run")
eq("no dialog stays open", S.dialog, nil)
eq("the window gets it", asked and asked.op, "unuse")
check("the panel edited nothing", string.find(fs.readFile(proj .. "/mise.toml"), "jq", 1, true) ~= nil)

Lib.section("or in the panel, when the settings say so")
Shim.kv["mise.runIn"] = "panel"
Shim.kv["mise.jobs"] = { { id = "x", kind = "delete", op = "prune", title = "Prune unused versions", state = "running", at = os.time(), argv = { "prune" } } }
Store.dispatch(S, "install.missing")
check("it does not overlap a removal in a terminal", S.dialog.phase == "review" and S.dialog.warning ~= nil and string.find(S.dialog.warning, "Prune unused versions", 1, true) ~= nil, S.dialog.warning)
Shim.kv["mise.jobs"] = nil
Store.dispatch(S, "plan.run")
eq("claimed while it runs", Shim.kv["mise.panelJob"] and Shim.kv["mise.panelJob"].kind, "fetch")
eq("it says which panel runs it", Shim.kv["mise.panelJob"].panel, 7)
local hidden = S.dialog
Store.dispatch(S, "dialog.close")
check("closing the dialog leaves the screen free and the change running", S.dialog == nil and S.running == hidden and not hidden.cancelled)
Store.dispatch(S, "install.missing")
check("a second one waits for it", S.dialog.phase == "review" and S.dialog.warning ~= nil, S.dialog.warning)
Store.dispatch(S, "dialog.close")
Store.dispatch(S, "dialog.show")
check("and it can be looked at again", S.dialog == hidden)
Store.dispatch(S, "dialog.close")
Shim.effects = {}
check("run finishes", Shim.wait_for(function() return S.running == nil end, 120))
eq("its end is said, as nobody sees it", (effect_of("toast") or {}).text, hidden.plan.title .. ": done")
eq("without a dialog in the way", S.dialog, nil)
S.dialog = hidden
eq("phase done", S.dialog.phase, "done")
check("history recorded the run", #S.history == 1 and S.history[1].status == "ok" and string.find(S.history[1].argv, "install", 1, true) ~= nil)
check("history persisted to kv", Shim.kv["mise.history"] ~= nil)
check("jq is on disk", fs.isDir(w.env.MISE_INSTALLS_DIR .. "/jq"))
Store.dispatch(S, "dialog.close")
reread(S, "tools")
jq = row_for(S, "jq")
eq("jq is ready now", jq and jq.state, "ready")
eq("version is concrete", jq and jq.version, "1.7.1")
eq("mutation stamped kv changed", Shim.kv["mise.changed"] ~= nil, true)
eq("claim released", Shim.kv["mise.panelJob"], nil)

-- Snapshot for the widget ---------------------------------------------------------------------------------------------
Lib.section("snapshot published for the widget")
local snap = Shim.kv[Store.snapshot_key(proj)]
check("snapshot exists for the folder", snap ~= nil)
eq("it lists jq", snap and snap.merged[1].tool, "jq")
check("and the global list", Shim.kv[Store.GLOBAL_SNAPSHOT] ~= nil and #Shim.kv[Store.GLOBAL_SNAPSHOT].tools == 0)
eq("the bar reads it", Model.bar(snap, Shim.kv[Store.GLOBAL_SNAPSHOT], {}, Model.bar_options(Shim.tern.kv.get), S.windows).segments[1].text, "1 local")

-- Also installed ------------------------------------------------------------------------------------------------------
Lib.section("installed but not requested here")
local other = w.project("other", "")
Store.set_cwd(S, other)
settled(S, Store.needs(S))
local rows, unused = Store.rows(S, "merged")
eq("no tools in an empty project", #rows, 0)
eq("jq is only installed", #unused, 1)
eq("in a group of its own", Store.tool_view(S).groups[1].key, "unused")
Store.set_cwd(S, proj)
settled(S, Store.needs(S))

-- Add (project) --------------------------------------------------------------------------------------------------------
Lib.section("Add to project")
Store.dispatch(S, "add")
eq("add dialog", S.dialog.kind, "add")
Store.submit(S, { f_add = "  " })
check("empty input is refused in place", S.dialog.kind == "add" and S.dialog.error ~= nil)
Store.submit(S, { f_add = "jq@1.6 extra" })
check("spaces are refused", S.dialog.kind == "add" and S.dialog.error ~= nil)
local before = fs.readFile(proj .. "/mise.toml")
check("config untouched so far", string.find(before, "1.7.1", 1, true) ~= nil)
Store.submit(S, { f_add = "jq@1.6" })
check("argv has use then the spec", S.dialog.plan.argv[1] == "use" and S.dialog.plan.argv[#S.dialog.plan.argv] == "jq@1.6", table.concat(S.dialog.plan.argv, " "))
check("run", Shim.wait_for(function() return S.running == nil end, 120))
local after = fs.readFile(proj .. "/mise.toml")
check("config now requests 1.6", string.find(after, "1.6", 1, true) ~= nil, after)
Store.dispatch(S, "dialog.close")
reread(S, "tools")
jq = row_for(S, "jq")
eq("project now wants 1.6", jq and jq.requested, "1.6")
rows, unused = Store.rows(S, "merged")
eq("1.7.1 stays installed, not requested", #unused, 1)

-- Remove ------------------------------------------------------------------------------------------------------------
Lib.section("Uninstall guard and config removal")
Store.dispatch(S, "remove.open", jq.id)
eq("remove dialog", S.dialog.kind, "remove")
Store.dispatch(S, "remove.uninstall")
check("active version cannot be uninstalled", S.dialog.kind == "remove" and S.dialog.error ~= nil, S.dialog.error)
Store.dispatch(S, "remove.config")
eq("unuse plan", S.dialog.plan.id, "unuse")
check("unuse targets this config", string.find(table.concat(S.dialog.plan.argv, " "), "--path", 1, true) ~= nil)
check("run", run_dialog(S))
eq("an instant change closes its dialog", S.dialog, nil)
eq("and says so", effect_of("toast") and effect_of("toast").level, "success")
check("config no longer requests jq", not string.find(fs.readFile(proj .. "/mise.toml"), "jq", 1, true), fs.readFile(proj .. "/mise.toml"))
reread(S, "tools")
rows, unused = Store.rows(S, "merged")
eq("jq is requested nowhere", #rows, 0)
local target
for _, r in unused do if r.version == "1.7.1" then target = r end end
check("and still installed", target ~= nil)
Store.dispatch(S, "remove.open", target.id)
Store.dispatch(S, "remove.uninstall")
eq("uninstall plan is dangerous", S.dialog.plan.danger, true)
Shim.wait_for(function() return S.dialog.dry and S.dialog.dry.status ~= "loading" end, 30)
eq("first run press only asks to confirm", (function() Store.dispatch(S, "plan.run") return S.dialog.phase end)(), "review")
check("confirm flag set", S.dialog.confirm == true)
check("final run", run_dialog(S))
Store.dispatch(S, "dialog.close")
check("version directory is gone", not fs.isDir(w.env.MISE_INSTALLS_DIR .. "/jq/1.7.1"))

-- Tasks ------------------------------------------------------------------------------------------------------------
Lib.section("tasks")
local tproj = w.project("tasks", '[tasks.build]\ndescription = "Build the app"\nrun = "echo built"\n[tasks.test]\nrun = "echo tested"\n')
Store.set_cwd(S, tproj)
Store.dispatch(S, "tab", "tasks")
settled(S, { "tasks" })
local list = Store.task_list(S)
eq("two tasks", #list, 2)
eq("alphabetical", list[1].name, "build")
eq("the first one is shown below", Store.current_task(S).name, "build")
Shim.effects = {}
Store.dispatch(S, "task.select", "test")
Store.submit(S, { f_args = "--flag 'two words'" })
local ran = effect_of("run")
eq("the window gets the task and its arguments", ran and ran.args, '["run","test","--","--flag","two words"]')
eq("with its folder", ran and ran.cwd, tproj)
eq("and its name", ran and ran.task, "test")
Shim.kv["mise.recent"] = { [Store.project_key(tproj)] = { "test" } }
list = Store.task_list(S)
eq("the one run lately comes first", list[1].name, "test")
eq("no duplicate", #list, 2)
eq("it is offered first too", Store.quick_tasks(S, 6)[1].name, "test")
Shim.effects = {}
Store.run_task(S, "gone", "")
check("a task that no longer exists is not run", effect_of("run") == nil and effect_of("toast").level == "error")
local split = Store.split_args("--flag 'two words' \"x y\" z")
eq("split args", table.concat(split, "|"), "--flag|two words|x y|z")

-- Task authoring --------------------------------------------------------------------------------------------------------
Lib.section("create a task by writing its table, then having mise read it back")
local tfile = tproj .. "/mise.toml"
Store.dispatch(S, "tab", "tasks")
settled(S, { "tasks" })
Store.dispatch(S, "task.new")
eq("form opens", S.dialog.kind, "taskform")
Store.submit(S, { f_t_name = "", f_t_run = "echo hi" })
check("name is required", S.dialog.error ~= nil and S.dialog.kind == "taskform")
Store.submit(S, { f_t_name = "bad name", f_t_run = "echo hi" })
check("no spaces in names", S.dialog.error ~= nil)
Store.submit(S, { f_t_name = "build", f_t_run = "echo hi" })
check("duplicate names refused", S.dialog.error ~= nil and string.find(S.dialog.error, "already exists", 1, true) ~= nil)
Store.submit(S, { f_t_name = "hello", f_t_run = "" })
check("command required", S.dialog.error ~= nil)
Store.dispatch(S, "taskform.bool", "quiet")
Store.submit(S, { f_t_name = "hello", f_t_run = "echo \"hi there\" && echo 'x'", f_t_description = "Say hi", f_t_depends = "build, test", f_t_dir = "" })
eq("review plan", S.dialog.kind, "plan")
local added = table.concat(S.dialog.plan.file_edit.diff, "\n")
check("the review shows the table that will be appended", string.find(added, "+ [tasks.hello]", 1, true) and string.find(added, '+ description = "Say hi"', 1, true) and string.find(added, '+ depends = ["build", "test"]', 1, true) and string.find(added, "+ quiet = true", 1, true), added)
check("it goes to the folder's own mise.toml", Model.same_path(S.dialog.plan.file_edit.path, tfile, S.windows), S.dialog.plan.file_edit.path)
Store.dispatch(S, "plan.back")
eq("Back returns to the form", S.dialog.kind, "taskform")
Store.submit(S, { f_t_name = "hello", f_t_run = "echo \"hi there\" && echo 'x'", f_t_description = "Say hi", f_t_depends = "build, test", f_t_dir = "" })
check("run", run_dialog(S))
eq("created", S.dialog, nil)
local created = fs.readFile(tfile)
check("file has the table", string.find(created, "[tasks.hello]", 1, true) ~= nil, created)
check("the command is written as typed, not shell-quoted", string.find(created, [[run = "echo \"hi there\" && echo 'x'"]], 1, true) ~= nil, created)
check("what was already in the file is untouched", string.find(created, 'run = "echo built"', 1, true) ~= nil)
settled(S, { "tasks" })
check("listed", Store.task(S, "hello") ~= nil)
eq("script flag false for toml tasks", Store.task(S, "hello").toml, true)

Lib.section("edit a task: only changed lines are rewritten")
fs.writeFile(tfile, fs.readFile(tfile) .. "\n# keep me\n[tasks.hello.env]\nFOO = \"bar\"\n")
Store.dispatch(S, "refresh")
settled(S, { "tasks" })
local def = Store.task_definition(S, "hello")
check("its lines are found", def.block ~= nil and def.block.kind == "table")
Store.dispatch(S, "task.edit", "hello")
eq("edit form", S.dialog.kind, "taskform")
eq("prefilled from the file", S.dialog.prefill.f_t_description, "Say hi")
eq("quiet loaded", S.dialog.bools.quiet, true)
Store.submit(S, { f_t_run = S.dialog.prefill.f_t_run, f_t_description = "Say hi", f_t_depends = "build, test" })
check("no changes is reported", S.dialog.kind == "taskform" and S.dialog.error == "Nothing changed.", S.dialog.error)
Store.submit(S, { f_t_run = S.dialog.prefill.f_t_run, f_t_description = "Greet", f_t_depends = "build, test", f_t_dir = "sub" })
eq("review", S.dialog.kind, "plan")
local diff = table.concat(S.dialog.plan.file_edit.diff, "\n")
check("diff shows exactly the changes", string.find(diff, '- description = "Say hi"', 1, true) and string.find(diff, '+ description = "Greet"', 1, true) and string.find(diff, '+ dir = "sub"', 1, true), diff)
check("preview did not write", string.find(fs.readFile(tfile), "Say hi", 1, true) ~= nil)
check("run edit", run_dialog(S))
eq("saved", S.dialog, nil)
local edited = fs.readFile(tfile)
check("description changed", string.find(edited, 'description = "Greet"', 1, true) ~= nil, edited)
check("comment and sub-table kept", string.find(edited, "# keep me", 1, true) ~= nil and string.find(edited, 'FOO = "bar"', 1, true) ~= nil)
check("other tasks untouched", string.find(edited, "[tasks.build]", 1, true) ~= nil and string.find(edited, 'run = "echo built"', 1, true) ~= nil)
check("history names the file edit", string.find(S.history[1].argv, "[tasks.hello]", 1, true) ~= nil)

Lib.section("a file mise cannot read is rolled back")
settled(S, { "tasks" })
Store.dispatch(S, "task.edit", "hello")
Store.submit(S, { f_t_run = S.dialog.prefill.f_t_run, f_t_description = "Greet", f_t_depends = "build, test", f_t_dir = "sub", f_t_alias = "h" })
local good = fs.readFile(tfile)
-- Corrupt the plan's text so mise cannot parse it: the plugin must put the old file back.
S.dialog.plan.file_edit.after = good .. "\n[tasks.hello\nbroken ===\n"
check("run broken edit", run_dialog(S))
eq("reported as failed", S.dialog.phase, "failed")
eq("file restored byte for byte", fs.readFile(tfile), good)
check("stderr/message explains", string.find(S.dialog.stderr_tail or "", "restored", 1, true) ~= nil, S.dialog.stderr_tail)
Store.dispatch(S, "dialog.close")

Lib.section("a file changed under the dialog is not overwritten")
settled(S, { "tasks" })
Store.dispatch(S, "task.edit", "hello")
Store.submit(S, { f_t_run = S.dialog.prefill.f_t_run, f_t_description = "Other", f_t_depends = "build, test", f_t_dir = "sub" })
fs.writeFile(tfile, fs.readFile(tfile) .. "# edited elsewhere\n")
check("run", run_dialog(S))
eq("refused", S.dialog.phase, "failed")
check("external edit survives", string.find(fs.readFile(tfile), "edited elsewhere", 1, true) ~= nil and not string.find(fs.readFile(tfile), '"Other"', 1, true))
Store.dispatch(S, "dialog.close")

Lib.section("a multi-line command is created and edited as a script")
local script = "set -e\necho one\nif true; then\n  echo two\nfi"
Store.dispatch(S, "task.new")
Store.submit(S, { f_t_name = "multiline", f_t_run = script })
eq("review", S.dialog.kind, "plan")
check("run create", run_dialog(S))
eq("created", S.dialog, nil)
settled(S, { "tasks" })
Store.dispatch(S, "task.select", "multiline")
Store.dispatch(S, "task.edit", "multiline")
eq("form shows the whole script", S.dialog.prefill.f_t_run, script)
Store.submit(S, { f_t_run = script .. "\necho three", f_t_description = "" })
eq("review edit", S.dialog.kind, "plan")
check("run edit", run_dialog(S))
eq("saved", S.dialog, nil)
local ml = fs.readFile(tfile)
check("script kept readable in the file", string.find(ml, "  echo two\nfi\necho three", 1, true) ~= nil, ml)
settled(S, { "tasks" })
check("mise still lists it after the rewrite", Store.task(S, "multiline") ~= nil)

Lib.section("a folder without a config gets a new mise.toml, trusted")
local bare = w.root .. "/bare"
fs.writeDir(bare)
Store.set_cwd(S, bare)
settled(S, { "tasks", "config" })
Store.dispatch(S, "task.new")
Store.submit(S, { f_t_name = "first", f_t_run = "echo a && echo b" })
eq("review", S.dialog.kind, "plan")
check("plan says it creates the file", S.dialog.plan.file_edit.new_file == true and string.find(S.dialog.plan.effects[1], "Creates mise.toml", 1, true) ~= nil, S.dialog.plan.effects[1])
check("nothing is written during review", not fs.isFile(bare .. "/mise.toml"))
check("run create", run_dialog(S))
eq("created", S.dialog, nil)
check("file has just the table", fs.readFile(bare .. "/mise.toml") == '[tasks.first]\nrun = "echo a && echo b"\n', fs.readFile(bare .. "/mise.toml"))
settled(S, { "tasks" })
check("mise lists the task, so the file is trusted", Store.task(S, "first") ~= nil)
Store.set_cwd(S, tproj)
settled(S, { "tasks" })

Lib.section("locked values and delete")
fs.writeFile(tfile, '[tasks.multi]\nrun = [\n  "echo a",\n  "echo b",\n]\ndescription = "Two"\n\n[tasks.keep]\nrun = "echo k"\n')
Store.dispatch(S, "refresh")
settled(S, { "tasks" })
Store.dispatch(S, "task.edit", "multi")
eq("edit form for multi", S.dialog.kind, "taskform")
eq("run is locked", S.dialog.form.locked.run, "multi-line value")
Store.submit(S, { f_t_run = "ignored", f_t_description = "Two edited" })
eq("review", S.dialog.kind, "plan")
local d2 = table.concat(S.dialog.plan.file_edit.diff, "\n")
check("only the description changes", not string.find(d2, "echo", 1, true) and string.find(d2, "Two edited", 1, true) ~= nil, d2)
Store.dispatch(S, "dialog.close")
Store.dispatch(S, "task.delete", "multi")
eq("delete is a dangerous plan", S.dialog.plan.danger, true)
Store.dispatch(S, "plan.run")
check("needs confirmation", S.dialog.confirm == true and S.dialog.phase == "review")
check("delete runs", run_dialog(S))
eq("deleted", S.dialog, nil)
local left = fs.readFile(tfile)
check("only the other task remains", not string.find(left, "multi", 1, true) and string.find(left, "[tasks.keep]", 1, true) ~= nil, left)

-- Settings -----------------------------------------------------------------------------------------------------------
Lib.section("settings write the global config only after review")
Store.dispatch(S, "tab", "settings")
Store.dispatch(S, "settings.tab", "mise")
settled(S, { "settings" })
check("settings read (a setting with no default and no value is absent, not null)", Store.setting(S, "upgrade.prune_after") ~= nil and Store.setting(S, "minimum_release_age") == nil)
Store.dispatch(S, "setting.edit", "minimum_release_age")
Store.submit(S, { f_value = "3d" })
eq("setting plan", S.dialog.plan.id, "setting")
check("global config untouched before confirm", not fs.isFile(w.env.MISE_GLOBAL_CONFIG_FILE) or not string.find(fs.readFile(w.env.MISE_GLOBAL_CONFIG_FILE), "3d", 1, true))
check("run", run_dialog(S))
check("global config has the value", string.find(fs.readFile(w.env.MISE_GLOBAL_CONFIG_FILE), "3d", 1, true) ~= nil)
settled(S, { "settings" })
eq("re-read shows it", Store.setting(S, "minimum_release_age").value, "3d")
Store.dispatch(S, "setting.reset", "minimum_release_age")
check("reset run", run_dialog(S))
check("reset removed the key", not string.find(fs.readFile(w.env.MISE_GLOBAL_CONFIG_FILE), "3d", 1, true))

-- Failures -----------------------------------------------------------------------------------------------------------
Lib.section("failures are shown, recorded and recoverable")
Store.dispatch(S, "add")
Store.submit(S, { f_add = "definitely-not-a-real-tool-xyz@1" })
check("run reports failure", Shim.wait_for(function() return S.running == nil end, 90))
eq("phase failed", S.dialog.phase, "failed")
check("stderr kept for display", S.dialog.stderr_tail ~= nil and S.dialog.stderr_tail ~= "")
eq("history has the failure", S.history[1].status, "failed")
eq("claim released after a failure", Shim.kv["mise.panelJob"], nil)
Store.dispatch(S, "dialog.close")

-- Stale answers ------------------------------------------------------------------------------------------------------
Lib.section("an answer for a folder the user left is dropped")
local S2 = new_store(proj)
Store.set_cwd(S2, tproj)
Store.set_cwd(S2, other)
settled(S2, { "current" })
eq("state reflects the last folder", S2.cwd, other)
eq("current read belongs to it", #(Store.data(S2, "current") or {}), 0)

Shim.settle(30)
w.cleanup()
Lib.finish()
