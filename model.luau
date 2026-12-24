--!nonstrict
-- Pure data layer: turns mise's JSON into the rows the views draw. No tern.* calls beyond what the caller hands in,
-- so every function runs under Lune against captured fixtures.
--
-- Facts this file depends on (see test/fixtures and the spec, section 7):
--   * `ls --json` is an object keyed by tool, each value an array of version records.
--   * A record has a `source` only when a loaded config requests it; `installed` and `active` are independent.
--   * Tern's JSON decoder drops key order, so every list is sorted here.

local Model = {}

-- Decoded arrays carry Tern's protected array tag; copy into a plain table.
function Model.list(value: any): { any }
	local out = {}
	if type(value) == "table" then
		for _, item in value do
			table.insert(out, item)
		end
	end
	return out
end

-- Splits "1.10.2-rc1" into alternating numeric and text parts.
local function parts(v: string): { { number | string } }
	local out = {}
	local i = 1
	while i <= #v do
		local num = string.match(v, "^%d+", i)
		if num then
			table.insert(out, tonumber(num))
			i += #num
		else
			local word = string.match(v, "^%a+", i)
			if word then
				table.insert(out, string.lower(word))
				i += #word
			else
				i += 1
			end
		end
	end
	return out
end

-- -1, 0 or 1; numeric parts compare as numbers, a release outranks its pre-release text ("1.0" > "1.0-rc1").
function Model.version_cmp(a: string, b: string): number
	local pa, pb = parts(a), parts(b)
	for i = 1, math.max(#pa, #pb) do
		local x, y = pa[i], pb[i]
		if x == nil and y == nil then return 0 end
		if x == nil then return if type(y) == "string" then 1 else -1 end
		if y == nil then return if type(x) == "string" then -1 else 1 end
		if type(x) == "number" and type(y) == "number" then
			if x ~= y then return if x < y then -1 else 1 end
		elseif type(x) == "number" then
			return 1
		elseif type(y) == "number" then
			return -1
		elseif x ~= y then
			return if x < y then -1 else 1
		end
	end
	return 0
end

local function str(v: any): string?
	return if type(v) == "string" and v ~= "" then v else nil
end

-- `ls --json` (any scope) as records, sorted by tool then newest version first.
function Model.parse_ls(obj: any): { any }
	local out = {}
	if type(obj) ~= "table" then return out end
	for tool, versions in obj do
		for _, r in Model.list(versions) do
			if type(r) == "table" then
				local source = if type(r.source) == "table" then r.source else {}
				table.insert(out, {
					tool = tool,
					version = str(r.version) or "",
					requested = str(r.requested_version),
					install_path = str(r.install_path),
					installed = r.installed == true,
					active = r.active == true,
					source_path = str(source.path),
					source_type = str(source.type),
				})
			end
		end
	end
	table.sort(out, function(a, b)
		if a.tool ~= b.tool then return a.tool < b.tool end
		return Model.version_cmp(a.version, b.version) > 0
	end)
	return out
end

-- `outdated --json` as a map tool -> entry. `update` is true only for an installed version older than `latest`
-- (a missing tool is a Missing state, not an update; a failed or empty check is the caller's `nil`).
function Model.parse_outdated(obj: any): { [string]: any }
	local out = {}
	if type(obj) ~= "table" then return out end
	for tool, e in obj do
		if type(e) == "table" then
			local current, latest, bump = str(e.current), str(e.latest), str(e.bump)
			out[tool] = {
				tool = tool,
				requested = str(e.requested),
				current = current,
				latest = latest,
				bump = bump,
				source_path = if type(e.source) == "table" then str(e.source.path) else nil,
				update = current ~= nil and latest ~= nil and Model.version_cmp(current, latest) < 0,
			}
		end
	end
	return out
end

-- `tasks ls --json`: visible tasks, sorted by name.
function Model.parse_tasks(list: any): { any }
	local out = {}
	for _, t in Model.list(list) do
		if type(t) == "table" and type(t.name) == "string" and t.hide ~= true then
			table.insert(out, {
				name = t.name,
				description = str(t.description),
				source = str(t.source),
				dir = str(t.dir),
				aliases = Model.list(t.aliases),
				global = t.global == true,
				file = str(t.file),
				toml = str(t.source) ~= nil and string.match(string.lower(t.source), "%.toml$") ~= nil and t.file == nil,
				depends = Model.list(t.depends),
			})
		end
	end
	table.sort(out, function(a, b) return a.name < b.name end)
	return out
end

-- `config ls --json`: the config stack as mise reports it (nearest first, as printed).
function Model.parse_config(list: any): { any }
	local out = {}
	for _, c in Model.list(list) do
		if type(c) == "table" and type(c.path) == "string" then
			table.insert(out, { path = c.path, tools = Model.list(c.tools), override = c.override == true })
		end
	end
	return out
end

-- The recognisable failure kinds in mise's stderr.
function Model.error_kind(stderr: string): string?
	local lower = string.lower(stderr)
	if string.find(lower, "not trusted", 1, true) or string.find(lower, "mise trust", 1, true) then
		return "UNTRUSTED_CONFIG"
	elseif string.find(lower, "no such tool", 1, true) or string.find(lower, "not found in registry", 1, true)
		or string.find(lower, "unknown tool", 1, true) or string.find(lower, "no backend", 1, true) then
		return "TOOL_NOT_FOUND"
	elseif string.find(lower, "unable to connect", 1, true) or string.find(lower, "dns error", 1, true)
		or string.find(lower, "error sending request", 1, true) or string.find(lower, "timed out", 1, true)
		or string.find(lower, "network", 1, true) then
		return "NETWORK"
	end
	return nil
end

-- The config path an UNTRUSTED_CONFIG error names ("... config file /x/mise.toml is not trusted").
function Model.untrusted_path(stderr: string): string?
	for line in string.gmatch(stderr, "[^\r\n]+") do
		local path = string.match(line, "[Cc]onfig file ([^%s]+) is not trusted") or string.match(line, "mise trust ([^\r\n]+)")
		if path then
			path = string.gsub(path, "^['\"]", "")
			path = string.gsub(path, "['\"]$", "")
			return path
		end
	end
	return nil
end

local function base(path: string?): string
	if not path then return "" end
	return string.match(path, "([^/\\]+)$") or path
end
Model.basename = base

-- Directory part, no trailing separator.
function Model.dirname(path: string): string
	return string.match(path, "^(.*)[/\\][^/\\]*$") or ""
end

-- What two spellings of one path share: separators folded, no trailing separator, case-insensitive on Windows, and
-- on macOS /private/var, /private/tmp and /private/etc are the same places as /var, /tmp and /etc (a terminal reports
-- one spelling, mise the other).
function Model.path_key(path: string, windows: boolean): string
	local k = string.gsub(string.gsub(path, "\\", "/"), "/+", "/")
	k = string.gsub(k, "/+$", "")
	if windows then return string.lower(k) end
	for _, top in { "var", "tmp", "etc" } do
		if k == "/private/" .. top or string.sub(k, 1, #top + 10) == "/private/" .. top .. "/" then return string.sub(k, 9) end
	end
	return k
end

function Model.same_path(a: string?, b: string?, windows: boolean): boolean
	if not a or not b then return false end
	return Model.path_key(a, windows) == Model.path_key(b, windows)
end

-- "npm:@scope/tool" as its short name and where it comes from: "tool", "npm:@scope". Registry tools have no second part.
function Model.split_tool(tool: string): (string, string)
	local by, name = string.match(tool, "^(.*)[/:]([^/:]+)$")
	return name or tool, by or ""
end

-- Rows for one scope. `records` are what the scope's read returned; `all` the plain `ls --json` (installed + requested);
-- `outdated` a map from parse_outdated, or nil when not checked; `global` the global read, which tells this folder's
-- requests from the global ones. Returns the rows and the installed versions nothing here asks for. A row is a record plus
-- { id, name, by, state = "missing"|"update"|"ready"|"unused", update_to?, bump_to?, here, global_request? }.
function Model.rows(records: { any }, all: { any }, outdated: { [string]: any }?, global: { any }?, windows: boolean): ({ any }, { any })
	local rows, unused, seen = {}, {}, {}
	local requests, paths = {}, {}
	for _, r in global or {} do
		requests[r.tool] = r.requested or r.version
		if r.source_path then paths[Model.path_key(r.source_path, windows)] = true end
	end
	local function row_of(r, state: string, where: string)
		local row = table.clone(r)
		row.id = r.tool .. "@" .. r.version .. "|" .. where
		row.name, row.by = Model.split_tool(r.tool)
		row.state = state
		return row
	end
	for _, r in records do
		local o = outdated and outdated[r.tool]
		local update = o and o.update and (o.current == r.version or o.current == nil)
		local row = row_of(r, if not r.installed then "missing" elseif update then "update" else "ready", r.source_path or "")
		if row.state == "update" then row.update_to = o.latest end
		if o and o.bump and o.bump ~= r.version then row.bump_to = o.bump end
		row.here = r.source_path ~= nil and not paths[Model.path_key(r.source_path, windows)]
		if row.here and requests[r.tool] ~= (r.requested or r.version) then row.global_request = requests[r.tool] end
		table.insert(rows, row)
		seen[r.tool .. "@" .. r.version] = true
	end
	for _, r in all do
		if r.installed and not seen[r.tool .. "@" .. r.version] then table.insert(unused, row_of(r, "unused", "installed")) end
	end
	return rows, unused
end

-- Case-insensitive substring over the fields people type from.
function Model.matches(row: any, query: string): boolean
	if query == "" then return true end
	local q = string.lower(query)
	for _, f in { row.tool, row.name, row.version, row.description } do
		if f and string.find(string.lower(f), q, 1, true) then return true end
	end
	return false
end

-- "node 24.1 · py 3.13 +3": first `limit` tools by name, then a count.
function Model.widget_text(current: { any }, limit: number): string
	if #current == 0 then return "no tools" end
	local names, shown = {}, {}
	for _, r in current do
		if not shown[r.tool] then
			shown[r.tool] = true
			table.insert(names, r)
		end
	end
	local out = {}
	for i = 1, math.min(limit, #names) do
		local r = names[i]
		local short = string.match(r.tool, "([^:/]+)$") or r.tool
		table.insert(out, short .. " " .. (r.version ~= "" and r.version or (r.requested or "?")))
	end
	local text = table.concat(out, " · ")
	if #names > limit then text ..= " +" .. tostring(#names - limit) end
	return text
end

-- Jobs -------------------------------------------------------------------------------------------------------------
-- Every change and task run is a job. Measured on mise 2026.12.12: installs and upgrades side by side are safe, two
-- commands that write the same config lose edits without an error, and a removal must not overlap an install.

local KIND_OF = { install = "fetch", upgrade = "fetch", uninstall = "delete", prune = "delete", run = "run" }

-- "run" | "fetch" | "write" | "delete": what a command does, which decides what may run beside it.
function Model.job_kind(op: string, bump: boolean?): string
	return if op == "upgrade" and bump then "write" else KIND_OF[op] or "write"
end

local CLASH = {
	run = {}, fetch = { delete = true }, write = { write = true, delete = true }, delete = { fetch = true, write = true, delete = true },
}
local ACTIVE = { waiting = true, starting = true, running = true }

function Model.job_active(job: any): boolean
	return ACTIVE[job.state] == true
end

-- The first of `jobs` that a new job of this kind has to wait for, or nil.
function Model.conflict(kind: string, jobs: { any }): any
	for _, job in jobs do
		if ACTIVE[job.state] and CLASH[kind][job.kind] then return job end
	end
	return nil
end

-- "12s", "3m", "1h 5m".
function Model.duration(seconds: number): string
	local s = math.max(0, math.floor(seconds))
	if s < 60 then return s .. "s" end
	local m = s // 60
	return if m < 60 then m .. "m" else m // 60 .. "h " .. m % 60 .. "m"
end

function Model.job_time(job: any, now: number?): string?
	return if now and job.at and job.state == "running" then Model.duration(now - job.at) else nil
end

-- One job by name, folder (when it is not `cwd`) and time; several by how many run, wait and failed. Also whether one failed.
function Model.jobs_text(jobs: { any }, cwd: string?, windows: boolean, now: number?): (string, boolean)
	local running, waiting, failed = {}, {}, {}
	for _, job in jobs do table.insert(if job.state == "failed" then failed elseif job.state == "waiting" then waiting else running, job) end
	local words = {}
	if #failed > 0 then table.insert(words, if #failed == 1 then failed[1].title .. " failed" else #failed .. " failed") end
	if #jobs == 1 and #running == 1 then
		local job = running[1]
		local elsewhere = job.place and job.cwd and cwd and not Model.same_path(job.cwd, cwd, windows)
		table.insert(words, job.title .. (if elsewhere then " in " .. job.place else ""))
		local time = Model.job_time(job, now)
		if time then table.insert(words, time) end
	elseif #running > 0 then table.insert(words, #running .. " running") end
	if #waiting > 0 then table.insert(words, #waiting .. " waiting") end
	return table.concat(words, " · "), #failed > 0
end

-- The status bar ---------------------------------------------------------------------------------------------------
-- One fixed segment (what the folder asks for) and up to four that exist only while they have something to say.

-- kv key and accepted values of every choice; the first value is the default.
Model.BAR = {
	mode = { key = "mise.widgetMode", values = { "local", "global", "mixed", "merged" } },
	show = { key = "mise.widgetShow", values = { "counters", "tools" } },
	layout = { key = "mise.barLayout", values = { "separate", "combined", "widgets" } },
	missing = { key = "mise.barMissing", values = { "on", "off" } },
	updates = { key = "mise.barUpdates", values = { "all", "on", "off" } },
	tasks = { key = "mise.barTasks", values = { "folder", "all", "off" } },
	job = { key = "mise.barJob", values = { "on", "off" } },
	every = { key = "mise.updateEvery", values = { "6h", "off", "1h", "24h" } },
	runin = { key = "mise.runIn", values = { "terminal", "panel" } },
	opens = { key = "mise.terminalOpens", values = { "below", "tab" } },
}
Model.SEGMENTS = { "main", "jobs", "missing", "updates", "tasks" }

-- The chosen value of one option, or its default when nothing valid is saved.
function Model.option(name: string, get: (string) -> any): string
	local def = Model.BAR[name]
	local v = get(def.key)
	return if table.find(def.values, v) then v else def.values[1]
end

function Model.bar_options(get: (string) -> any): { [string]: string }
	local out = {}
	for name in Model.BAR do out[name] = Model.option(name, get) end
	return out
end

local function plural(n: number, one: string, many: string?): string
	return tostring(n) .. " " .. (if n == 1 then one else many or one .. "s")
end
Model.plural = plural

-- Tools of a parse_outdated map that have a newer version: { tool, from, to }, sorted by name.
function Model.update_list(map: { [string]: any }?): { any }
	local out = {}
	for _, e in map or {} do
		if e.update then table.insert(out, { tool = e.tool, from = e.current, to = e.latest }) end
	end
	table.sort(out, function(x, y) return x.tool < y.tool end)
	return out
end

-- The tools of `merged` that a config of the folder asks for: those no global config holds. nil until both lists are read.
function Model.local_tools(merged: { any }?, global: { any }?, windows: boolean): { any }?
	if not merged or not global then return nil end
	local paths, out = {}, {}
	for _, r in global do if r.source_path then paths[Model.path_key(r.source_path, windows)] = true end end
	for _, r in merged do
		if r.source_path and not paths[Model.path_key(r.source_path, windows)] then table.insert(out, r) end
	end
	return out
end

-- What the bar says about a folder. `snap` is its snapshot { merged, outdated, tasks }, `gsnap` the global one
-- { tools, outdated }; both may be nil or partial while they are read. Returns { ready, segments = { { id, text, icon, tone } },
-- lists = { missing, updates, tasks, jobs } }. Segments that have nothing to say are absent; "main" always is there.
-- `now` (os.time) adds for how long the only job has been running.
function Model.bar(snap: any, gsnap: any, jobs: { any }, o: { [string]: string }, windows: boolean, now: number?): any
	local mc, gc = snap and snap.merged, gsnap and gsnap.tools
	local lc = Model.local_tools(mc, gc, windows)
	local list = if o.mode == "global" then gc elseif o.mode == "local" then lc else mc
	local missing, updates, tasks = {}, {}, {}
	for _, r in list or {} do if not r.installed then table.insert(missing, r) end end
	local source = snap and snap.outdated
	if o.updates == "on" and o.mode == "global" then source = gsnap and gsnap.outdated end
	local here, version = {}, {}
	for _, r in lc or {} do here[r.tool] = true end
	for _, r in (if source == (snap and snap.outdated) then mc else gc) or {} do version[r.tool] = r.version end
	for _, u in source or {} do
		-- The lists are read more often than the updates: one whose tool moved on since is done.
		local done = u.from ~= nil and version[u.tool] ~= nil and version[u.tool] ~= u.from
		if not done and (o.updates == "all" or o.mode ~= "local" or here[u.tool]) then table.insert(updates, u) end
	end
	for _, t in (snap and snap.tasks) or {} do
		if o.tasks == "all" or not t.global then table.insert(tasks, t) end
	end

	local text
	if list == nil then text = "mise"
	elseif o.show == "tools" then text = Model.widget_text(list, 2)
	elseif o.mode == "mixed" then
		text = if lc and gc then #lc .. " local, " .. #gc .. " global" else plural(#list, "tool")
	elseif o.mode == "merged" then text = plural(#list, "tool")
	else text = #list .. " " .. o.mode end

	local out = {
		ready = list ~= nil, lists = { missing = missing, updates = updates, tasks = tasks, jobs = jobs },
		segments = { { id = "main", text = text, icon = "package", tone = if list == nil then "muted" else nil } },
	}
	local function add(id: string, words: string, icon: string, tone: string?)
		table.insert(out.segments, { id = id, text = words, icon = icon, tone = tone })
	end
	if o.job == "on" and #jobs > 0 then
		local words, failed = Model.jobs_text(jobs, snap and snap.cwd, windows, now)
		add("jobs", words, if failed then "warn" else "terminal", if failed then "error" else "accent")
	end
	if o.missing == "on" and #missing > 0 then add("missing", #missing .. " missing", "download", "warning") end
	if o.updates ~= "off" and #updates > 0 then add("updates", plural(#updates, "update"), "arrow-up", "accent") end
	if o.tasks ~= "off" and #tasks > 0 then add("tasks", plural(#tasks, "task"), "play") end
	return out
end

-- One command line for a pane's shell. `program` is what Tern says runs there ("pwsh", "cmd", "nu", "bash"...); an unknown
-- one gets the family the system starts by default.
function Model.shell_line(program: string?, argv: { string }, windows: boolean): string
	local name = string.gsub(string.lower(program or ""), "%.exe$", "")
	local family = if name == "pwsh" or name == "powershell" then "pwsh" elseif name == "cmd" or name == "nu" then name
		elseif name == "bash" or name == "zsh" or name == "fish" or name == "sh" or name == "dash" then "posix"
		elseif windows then "pwsh" else "posix"
	local words = {}
	for i, arg in argv do
		local plain = arg ~= "" and string.sub(arg, 1, 1) ~= "@" and not string.find(arg, if family == "posix" then "[^%w%-%._/:=@%%+,]" else "[^%w%-%._/\\:=@+]")
		local word = arg
		if not plain then
			if family == "cmd" then word = '"' .. string.gsub(arg, '"', '""') .. '"'
			elseif family == "pwsh" then word = "'" .. string.gsub(arg, "'", "''") .. "'"
			elseif family == "nu" then word = '"' .. string.gsub(string.gsub(arg, "\\", "\\\\"), '"', '\\"') .. '"'
			else word = "'" .. string.gsub(arg, "'", "'\\''") .. "'" end
			if i == 1 and family == "pwsh" then word = "& " .. word elseif i == 1 and family == "nu" then word = "^" .. word end
		end
		table.insert(words, word)
	end
	return table.concat(words, " ")
end

-- Exit codes of a command its user stopped with Ctrl+C.
function Model.interrupted(status: number): boolean
	return status == 130 or status == 3221225786 or status == -1073741510
end

-- Whether a command line someone typed may have changed what mise reports (install, use, upgrade, ...).
local CHANGES = { install = true, i = true, use = true, u = true, upgrade = true, up = true, uninstall = true, unuse = true, rm = true,
	remove = true, prune = true, trust = true, untrust = true, settings = true, link = true, set = true, unset = true, sync = true, reshim = true }
function Model.changes_mise(line: string): boolean
	local rest = string.match(string.lower(line), "mise[%.exe]*['\"]?%s+(.+)$")
	if not rest then return false end
	for word in string.gmatch(rest, "[^%s;|&]+") do
		if string.sub(word, 1, 1) ~= "-" then return CHANGES[word] == true or string.find(rest, "^tasks%s+add") ~= nil end
	end
	return false
end

-- A short stable hash for kv keys (FNV-1a, 32 bit), hex.
function Model.hash(text: string): string
	local h = 2166136261
	for i = 1, #text do
		h = bit32.bxor(h, string.byte(text, i))
		h = (h * 16777619) % 4294967296
	end
	return string.format("%08x", h)
end

return Model
