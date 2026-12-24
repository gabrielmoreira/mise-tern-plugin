--!nonstrict
local fs = require("@lune/fs")
local Lib = require("../lib")
local Shim = require("../shim")
local check, eq = Lib.check, Lib.eq

local ROOT = Lib.root()
local FX = ROOT .. "/test/fixtures/windows/2026.10.15/"
local Model = Shim.load(ROOT .. "/model.luau")

local function fixture(name: string): any
	local text = fs.readFile(FX .. name)
	if string.match(text, "^%s*$") then return nil end
	return Shim.tern.json.decode(text)
end

Lib.section("version_cmp")
eq("numeric, not lexical", Model.version_cmp("1.10", "1.9"), 1)
eq("equal", Model.version_cmp("22.1.0", "22.1.0"), 0)
eq("release outranks pre-release", Model.version_cmp("1.0.0", "1.0.0-rc1"), 1)
eq("shorter older", Model.version_cmp("22", "22.1"), -1)

Lib.section("parse_ls on captured fixtures")
local all = Model.parse_ls(fixture("ls.out"))
check("ls fixture has records", #all >= 3, #all)
local by = {}
for _, r in all do by[r.tool .. "@" .. r.version] = r end
check("installed but not requested has no source", by["jq@1.7.1"] and by["jq@1.7.1"].installed and by["jq@1.7.1"].source_path == nil)
check("requested + installed is active", by["jq@1.6"] and by["jq@1.6"].active and by["jq@1.6"].requested == "1.6")
check("missing request is not installed", by["node@26.13.1"] and not by["node@26.13.1"].installed and by["node@26.13.1"].requested == "latest")
check("sorted by tool then newest first", all[1].tool == "jq" and all[1].version == "1.7.1" and all[2].version == "1.6")

Lib.section("rows: what is asked for here, and what is only installed")
local current = Model.parse_ls(fixture("ls-current.out"))
local rows, unused = Model.rows(current, all, nil, {}, true)
local states = {}
for _, r in rows do states[r.tool] = r.state end
eq("jq requested here is ready", states.jq, "ready")
eq("node requested here is missing", states.node, "missing")
eq("one version nothing here asks for", #unused, 1)
eq("it is told apart", unused[1].state, "unused")
eq("and named", unused[1].version, "1.7.1")

Lib.section("outdated")
local od = Model.parse_outdated(fixture("outdated.out"))
check("node is listed", od.node ~= nil)
check("a missing tool is not an Update", od.node.update == false, tostring(od.node.update))
local synthetic = Model.parse_outdated({ node = { name = "node", requested = "22", current = "22.1.0", latest = "22.3.0", bump = "22", source = { path = "/x/mise.toml" } } })
check("older installed than latest is an Update", synthetic.node.update == true)
local function rec(tool, version, path, installed, requested)
	return { tool = tool, version = version, requested = requested or version, installed = installed ~= false, source_path = path }
end
local LOCAL, GLOBAL = "C:\\proj\\mise.toml", "C:\\Users\\x\\.config\\mise\\config.toml"
local withod = Model.rows({ rec("node", "22.1.0", LOCAL, true, "22") }, {}, synthetic, {}, true)
eq("row has an update", withod[1].state, "update")
eq("and its target", withod[1].update_to, "22.3.0")

Lib.section("rows: the folder's own tools and the global ones")
local gl = { rec("node", "20.19.0", GLOBAL, true, "20"), rec("fd", "10", GLOBAL) }
local mixed = Model.rows({ rec("node", "22.1.0", LOCAL, true, "22"), rec("fd", "10", "c:/users/x/.config/mise/config.toml") }, {}, nil, gl, true)
eq("the folder's request is here", mixed[1].here, true)
eq("with the global request it replaces", mixed[1].global_request, "20")
eq("a global tool is not, however its path is spelled", mixed[2].here, false)
eq("nor does it replace anything", mixed[2].global_request, nil)
eq("local tools are those no global config holds", #Model.local_tools({ rec("node", "22", LOCAL), rec("fd", "10", GLOBAL) }, gl, true), 1)
eq("unknown until both lists are read", Model.local_tools({}, nil, true), nil)

Lib.section("tasks and config")
local tasks = Model.parse_tasks(fixture("tasks-ls.out"))
eq("two tasks, alphabetical", tasks[1].name, "build")
eq("description kept", tasks[1].description, "Build the app")
check("hidden tasks are dropped", #Model.parse_tasks({ { name = "x", hide = true }, { name = "y" } }) == 1)
local cfg = Model.parse_config(fixture("config-ls.out"))
eq("config stack in mise's order", #cfg, 2)

Lib.section("errors and paths")
eq("untrusted detected", Model.error_kind("mise ERROR Config files in C:/x/mise.toml are not trusted. Run `mise trust`"), "UNTRUSTED_CONFIG")
eq("network detected", Model.error_kind("error sending request for url"), "NETWORK")
eq("other is nil", Model.error_kind("boom"), nil)
check("same path ignores case and separators on Windows", Model.same_path("C:\\Proj\\", "c:/proj", true))
check("same path is exact elsewhere", not Model.same_path("/A/b", "/a/b", false))
eq("dirname", Model.dirname("C:\\a\\b\\mise.toml"), "C:\\a\\b")

Lib.section("widget text")
eq("two tools then a count", Model.widget_text({ { tool = "node", version = "24.1.0" }, { tool = "python", version = "3.13" }, { tool = "go", version = "1.25" } }, 2), "node 24.1.0 · python 3.13 +1")
eq("backend prefix is shortened", Model.widget_text({ { tool = "aqua:pnpm/pnpm", version = "10" } }, 2), "pnpm 10")
eq("empty", Model.widget_text({}, 2), "no tools")

Lib.section("the status bar")
local DEFAULTS = Model.bar_options(function() return nil end)
eq("local counter by default", DEFAULTS.mode, "local")
eq("updates count the global ones too", DEFAULTS.updates, "all")
eq("a value nobody offers falls back", Model.option("mode", function() return "nonsense" end), "local")
local function options(over)
	local out = table.clone(DEFAULTS)
	for k, v in over or {} do out[k] = v end
	return out
end
local gsnap = { tools = { rec("jq", "1", GLOBAL), rec("bat", "1", GLOBAL), rec("fd", "1", GLOBAL) } }
local snap = {
	merged = { rec("node", "1", LOCAL), rec("go", "1", LOCAL, false), rec("jq", "1", GLOBAL), rec("bat", "1", GLOBAL), rec("fd", "1", GLOBAL) },
	outdated = { { tool = "node", from = "1", to = "2" }, { tool = "jq", from = "1", to = "2" } },
	tasks = { { name = "build" }, { name = "lint" }, { name = "tidy", global = true } },
}
local function bar(over, jobs, s, g)
	local parts = {}
	for _, seg in Model.bar(if s == nil then snap else s, if g == nil then gsnap else g, jobs or {}, options(over), true).segments do table.insert(parts, seg.id .. "=" .. seg.text) end
	return table.concat(parts, " | ")
end
eq("one segment per thing to say", bar(), "main=2 local | missing=1 missing | updates=2 updates | tasks=2 tasks")
eq("updates of the counted tools only", bar({ updates = "on" }), "main=2 local | missing=1 missing | updates=1 update | tasks=2 tasks")
eq("global", bar({ mode = "global", updates = "off", tasks = "off" }), "main=3 global")
eq("mixed", bar({ mode = "mixed", updates = "off", tasks = "off", missing = "off" }), "main=2 local, 3 global")
eq("merged", bar({ mode = "merged", updates = "off", tasks = "all", missing = "off" }), "main=5 tools | tasks=3 tasks")
eq("names instead of counts", bar({ show = "tools", updates = "off", tasks = "off", missing = "off" }), "main=node 1 · go 1")
eq("nothing read yet", Model.bar(nil, nil, {}, DEFAULTS, true).segments[1].text, "mise")
eq("an empty folder keeps the fixed segment", bar(nil, nil, { merged = {}, tasks = {} }), "main=0 local")
local moved = table.clone(snap)
moved.merged = { rec("node", "2", LOCAL), rec("jq", "1", GLOBAL) }
eq("an update that was installed since is not counted", bar({ tasks = "off" }, nil, moved), "main=1 local | updates=1 update")
local function job(kind, state, title, over)
	local j = { id = title, kind = kind, state = state, title = title }
	for k, v in over or {} do j[k] = v end
	return j
end
eq("one job is named", bar({ updates = "off", tasks = "off", missing = "off" }, { job("run", "running", "build") }), "main=2 local | jobs=build")
local QUIET = { updates = "off", tasks = "off", missing = "off" }
eq("those that wait are not said to run", bar(QUIET, { job("run", "running", "build"), job("run", "starting", "lint"), job("fetch", "waiting", "x") }), "main=2 local | jobs=2 running · 1 waiting")
eq("a failure comes first and hides nothing", bar(QUIET, { job("run", "running", "build"), job("run", "failed", "lint") }), "main=2 local | jobs=lint failed · 1 running")
eq("several failures are counted", bar(QUIET, { job("run", "failed", "a"), job("run", "failed", "b") }), "main=2 local | jobs=2 failed")
local function jobs_text(list, cwd)
	for _, seg in Model.bar({ cwd = cwd, merged = {} }, gsnap, list, options(QUIET), true, 1000).segments do if seg.id == "jobs" then return seg.text end end
	return nil
end
eq("one job says for how long", jobs_text({ job("run", "running", "build", { at = 988 }) }), "build · 12s")
eq("in minutes after the first", jobs_text({ job("run", "running", "build", { at = 1000 - 200 }) }), "build · 3m")
eq("and in hours", jobs_text({ job("run", "running", "build", { at = 1000 - 3900 }) }), "build · 1h 5m")
eq("one that has not started has no time", jobs_text({ job("run", "starting", "build", { at = 988 }) }), "build")
eq("a job of another folder names it", jobs_text({ job("run", "running", "build", { at = 988, cwd = "C:\\ws\\api", place = "api" }) }, "C:\\ws\\web"), "build in api · 12s")
eq("one of this folder does not", jobs_text({ job("run", "running", "build", { at = 988, cwd = "c:/ws/web", place = "web" }) }, "C:\\ws\\web"), "build · 12s")

Lib.section("what may run side by side")
local function clash(kind, other) return Model.conflict(kind, { job(other, "running", "other") }) ~= nil end
check("tasks never wait, for tasks or changes", not clash("run", "run") and not clash("run", "delete") and not clash("run", "write"))
check("and hold nothing back", not clash("fetch", "run") and not clash("write", "run") and not clash("delete", "run"))
check("installs and upgrades run together", not clash("fetch", "fetch") and not clash("fetch", "write"))
check("config writers take turns", clash("write", "write"))
check("removals are alone among changes", clash("delete", "fetch") and clash("delete", "delete") and clash("fetch", "delete") and clash("write", "delete"))
check("a failed job holds nothing back", Model.conflict("write", { job("write", "failed", "x") }) == nil)
eq("upgrade downloads", Model.job_kind("upgrade", nil), "fetch")
eq("upgrade --bump writes the config", Model.job_kind("upgrade", true), "write")
eq("use writes", Model.job_kind("use", nil), "write")
eq("prune removes", Model.job_kind("prune", nil), "delete")

Lib.section("command lines for the shell of the pane")
local argv = { "C:\\Program Files\\mise.exe", "run", "say", "--", "two words", "it's", "a$b" }
eq("PowerShell", Model.shell_line("pwsh.exe", argv, true), "& 'C:\\Program Files\\mise.exe' run say -- 'two words' 'it''s' 'a$b'")
eq("cmd", Model.shell_line("cmd.exe", { "mise", "run", "two words" }, true), 'mise run "two words"')
eq("bash", Model.shell_line("bash", { "mise", "run", "it's", "a$b" }, false), "mise run 'it'\\''s' 'a$b'")
eq("an unknown shell gets the system's family", Model.shell_line(nil, { "mise", "x y" }, true), "mise 'x y'")
eq("a splat is quoted in PowerShell", Model.shell_line("pwsh", { "mise", "use", "@scope/x" }, true), "mise use '@scope/x'")
check("Ctrl+C is told from a failure", Model.interrupted(130) and Model.interrupted(-1073741510) and not Model.interrupted(1))
check("typed commands that change mise", Model.changes_mise("mise use node@22") and Model.changes_mise("& 'C:\\x\\mise.exe' up") and Model.changes_mise("mise -y install"))
check("and those that do not", not Model.changes_mise("mise ls") and not Model.changes_mise("mise run install-x") and not Model.changes_mise("git status"))

Lib.section("path keys")
check("macOS /private spellings are one place", Model.same_path("/private/var/folders/x/app", "/var/folders/x/app/", false))
check("only the system links are folded", not Model.same_path("/private/home/x", "/home/x", false))
check("a folder merely named like one is not folded", not Model.same_path("/private/variable/x", "/variable/x", false))
check("Windows ignores case and separators", Model.same_path("C:\\Work\\App", "c:/work/app", true))
check("a doubled separator is the same folder", Model.same_path("/tmp//a", "/tmp/a", false) and Model.same_path("C:\\a\\\\b", "c:/a/b", true))
check("and macOS paths stay case-sensitive", not Model.same_path("/a/App", "/a/app", false))

Lib.finish()
