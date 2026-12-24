--!nonstrict
-- Window half: reads what the status bar shows for the focused folder, draws its segments and their cards, places the
-- panel, and runs changes and tasks in real terminals (kv "mise.jobs"), as many side by side as mise allows.

local Cli = require("./misecli")
local Locate = require("./locate")
local Model = require("./model")
local Plan = require("./plan")
local Popup = require("./popup")
local Redaction = require("./redaction")
local Store = require("./store")

local OWNER = "mise"
local KIND = OWNER .. ".panel"
local LIST_TTL_MS = 60 * 1000
local PANEL_RATIO = 0.34
local EVERY_MS = { ["1h"] = 3600 * 1000, ["6h"] = 6 * 3600 * 1000, ["24h"] = 24 * 3600 * 1000 }

local kv = tern.kv
local windows = tern.runtime.os == "windows"

local refresh_popup, pump, redraw -- set below

local function expand(path: string?): string?
	if not path or path == "" then return nil end
	return Locate.expand(path)
end

local function is_shell(info): boolean
	return info ~= nil and info.block ~= KIND and (info.kind == "terminal" or info.kind == "agent")
end

-- The folder of the focused shell, nothing else (a content block keeps the last shell's folder).
local function focused_folder(cx): string?
	local focused = cx.session:focused()
	local info = focused and cx.session:pane(focused)
	return if is_shell(info) then expand(info.cwd) else nil
end

local function last_folder(): string?
	local focus = kv.get("mise.focus")
	return focus and focus.cwd
end

local function ensure_exe(): boolean
	if Cli.exe then return true end
	local found = Locate.find(kv.get("mise.executable"))
	Cli.located, Cli.exe = found, found.path
	return Cli.exe ~= nil
end

-- Reads for the bar -------------------------------------------------------------------------------------------------

local reading: { [string]: boolean } = {}
local read_at: { [string]: number } = {} -- when this window last read a list; cleared by a change
local recheck: { [string]: boolean } = {} -- update checks an upgrade made out of date

local function read(op: string, scope: string?, cwd: string?, field: string, parse)
	local token = field .. "|" .. (cwd or "")
	if reading[token] then return end
	reading[token] = true
	read_at[token] = tern.now()
	Cli.run(op, { scope = scope, cwd = cwd }, function(result)
		reading[token] = nil
		if result.ok then Store.snapshot(cwd, field, parse(result.value))
		elseif field ~= "outdated" then Store.snapshot(cwd, "error", result.error.code) end
		redraw()
	end)
end

local function due(field: string, cwd: string?): boolean
	local at = read_at[field .. "|" .. (cwd or "")]
	return at == nil or tern.now() - at >= LIST_TTL_MS
end

local function outdated_due(cwd: string?, every: number): boolean
	local key = if cwd then Store.snapshot_key(cwd) else Store.GLOBAL_SNAPSHOT
	if recheck[key] then
		recheck[key] = nil
		return true
	end
	-- A check that failed waits a while too.
	local tried = read_at["outdated|" .. (cwd or "")]
	if tried and tern.now() - tried < LIST_TTL_MS * 10 then return false end
	local snap = kv.get(key)
	return not snap or not snap.outdated_at or (os.time() - snap.outdated_at) * 1000 >= every
end

local function read_snapshots(cwd: string)
	if not ensure_exe() then return end
	if due("merged", cwd) then read("ls", "merged", cwd, "merged", Model.parse_ls) end
	if due("tools", nil) then read("ls", "global", nil, "tools", Model.parse_ls) end
	local options = Model.bar_options(kv.get)
	if options.tasks ~= "off" and due("tasks", cwd) then read("tasks", nil, cwd, "tasks", Model.parse_tasks) end
	local every = EVERY_MS[options.every]
	if every and options.updates ~= "off" then
		if options.mode == "global" and options.updates == "on" then
			if outdated_due(nil, every) then read("outdated", "global", nil, "outdated", Model.parse_outdated) end
		elseif outdated_due(cwd, every) then
			read("outdated", "merged", cwd, "outdated", Model.parse_outdated)
		end
	end
end

local scheduled
local function schedule()
	if scheduled then scheduled:cancel() end
	scheduled = tern.timer(250, function(cx)
		scheduled = nil
		ensure_exe()
		if not cx then return end
		local cwd = focused_folder(cx)
		if cwd and last_folder() ~= cwd then kv.set("mise.focus", { cwd = cwd, at = os.time() }) end
		cwd = cwd or last_folder()
		if cwd then read_snapshots(cwd) end
		redraw(cwd)
		refresh_popup(cx)
	end)
end

-- mise may answer otherwise now. `tools`: a tool was installed or removed, so the known updates may be done.
local function changed(tools: boolean)
	table.clear(read_at)
	if tools then
		recheck[Store.GLOBAL_SNAPSHOT] = true
		local cwd = last_folder()
		if cwd then recheck[Store.snapshot_key(cwd)] = true end
	end
	kv.set("mise.changed", tern.now())
	schedule()
end

-- Panels -------------------------------------------------------------------------------------------------------------

-- The one way from the window to a panel: `cx.session:event` reaches no block drawn by a UI bundle, and says nothing.
local function tell(cx, pane: number, act: string, value: string?)
	cx.hosts:send(nil, { pane = pane, event = { ev = "action", act = act, value = value } }):next(function(_, err)
		if err then tern.log.warn("mise: the panel did not hear " .. act .. ": " .. tostring(err)) end
	end)
end

local function panels(cx): { number }
	local out = {}
	for _, pane in cx.session:panes() do if pane.block == KIND then table.insert(out, pane.pane) end end
	return out
end

local function find_panel(cx): number?
	local cached = kv.get("mise.pane")
	local info = cached and cx.session:pane(cached)
	if info and info.block == KIND then return cached end
	return panels(cx)[1]
end

local function show_panel(cx, pane: number, act: string?, value: string?)
	local info = cx.session:pane(pane)
	if info and info.parked then cx.layout:unpark(pane, { focus = true }) else cx.layout:focus(pane) end
	if act then tell(cx, pane, act, value) end
end

-- Shows the panel, opening it when there is none, and has it do `act` (a screen, a dialog).
local function open_panel(cx, act: string?, value: string?)
	local pane = find_panel(cx)
	if pane then show_panel(cx, pane, act, value) return end
	pane = cx:new_block(KIND, if act then { act, value } else nil, "beside", { target = cx.session:focused(), dir = "right", ratio = 1 - PANEL_RATIO, focus = true })
	if not pane then
		cx:toast("error", "The mise panel is not loaded on this host", "Reload the plugin and try again.")
		return
	end
	kv.set("mise.pane", pane)
end

-- Jobs ---------------------------------------------------------------------------------------------------------------
-- A job waits, starts (its shell is getting ready), runs, and leaves the list when it worked or was stopped; a failed one
-- stays until it is dismissed or its terminal closes. Only this file writes the list. Each job belongs to the window that
-- started it, which is the one that sees its terminal.

local PROMPT_POLL_MS = 250
local PROMPT_MAX_MS = 20 * 1000
local ORPHAN_S = 30 * 60
local RECENT_MAX = 6

-- Terminals this window opened for jobs: { line = the last command it typed there }. A pane someone used for something
-- else since is left alone. Kept in memory only: a pane number may mean another shell after a restart.
local run_panes: { [number]: { line: string } } = {}
local last_shell: { [number]: number } = {} -- the shell last in focus, per tab
local begun: { [string]: boolean } = {} -- jobs whose command the shell reported as started
local waiters: { [string]: boolean } = {} -- jobs whose shell is being waited for

local function window_key(cx): string
	local current = cx.sessions:current()
	return tostring(current.host) .. ":" .. tostring(current.id)
end

local function job_list(): { any }
	local out = {}
	for _, job in Model.list(kv.get("mise.jobs")) do table.insert(out, table.clone(job)) end
	return out
end

local function find_job(jobs: { any }, id: string): (any, number?)
	for i, job in jobs do if job.id == id then return job, i end end
	return nil, nil
end

local function save_jobs(cx, jobs: { any })
	kv.set("mise.jobs", jobs)
	redraw()
	refresh_popup(cx)
	for _, pane in panels(cx) do tell(cx, pane, "follow") end
end

local function update_job(cx, id: string, fields: { [string]: any })
	local jobs = job_list()
	local job = find_job(jobs, id)
	if not job then return end
	for k, v in fields do job[k] = v end
	save_jobs(cx, jobs)
end

-- What the task lists say about the last run of a task.
local function note_run(job, run: { [string]: any })
	if job.op ~= "run" or not job.task then return end
	local key = Store.project_key(job.cwd)
	local runs = table.clone(kv.get("mise.taskRuns") or {})
	runs[key] = table.clone(runs[key] or {})
	run.at = os.time()
	runs[key][job.task] = run
	kv.set("mise.taskRuns", runs)
end

local function note_recent(job)
	if job.op ~= "run" or not job.task then return end
	local names = { job.task }
	for _, name in Store.recent_of(job.cwd) do
		if name ~= job.task and #names < RECENT_MAX then table.insert(names, name) end
	end
	local recent = table.clone(kv.get("mise.recent") or {})
	recent[Store.project_key(job.cwd)] = names
	kv.set("mise.recent", recent)
end

-- Takes a job off the list, or marks it failed, and tells everyone. `status`: its exit code, nil when its terminal closed.
local function finish_job(cx, id: string, status: number?, took_ms: number?)
	local jobs = job_list()
	local job, at = find_job(jobs, id)
	if not job then return end
	begun[id], waiters[id] = nil, nil
	local outcome = if status == 0 then "ok" elseif status == nil or job.stopping or Model.interrupted(status) then "stopped" else "failed"
	if outcome == "failed" then
		job.state, job.status, job.stopping = "failed", status, nil
	else
		table.remove(jobs, at)
	end
	note_run(job, { state = if outcome == "ok" then "done" else outcome, status = status, took_ms = took_ms, pane = job.pane })
	Store.history_add({
		op = job.op, title = job.title, args = job.argv, bump = job.bump, argv = job.command, cwd = job.cwd, status = outcome, exit = status, took_ms = took_ms,
	})
	-- Even a change that failed may have done half of it.
	if job.op ~= "run" then changed(true) end
	save_jobs(cx, jobs)
	-- The one looking at the terminal has seen it.
	if job.pane == nil or cx.session:focused() ~= job.pane then
		if outcome == "ok" then cx:toast("success", job.title .. ": done")
		elseif outcome == "failed" then cx:toast("error", job.title .. " failed", "Exit code " .. status .. ". Its terminal is still open.") end
	end
	pump(cx)
end

-- Where a job runs ---------------------------------------------------------------------------------------------------

local function same_folder(a: string?, b: string?): boolean
	return a ~= nil and b ~= nil and Model.same_path(a, b, windows)
end

-- A terminal of an earlier job that is back at its prompt in the same folder.
local function idle_pane(cx, job, jobs, tab: number?): number?
	for pane, held in run_panes do
		local info = cx.session:pane(pane)
		local busy = info == nil or not info.at_prompt or info.parked or not same_folder(expand(info.cwd), job.cwd)
			or (info.last and info.last.line ~= held.line) or (tab ~= nil and info.tab ~= tab)
		for _, other in jobs do if other.pane == pane then busy = true end end
		if not busy then return pane end
	end
	return nil
end

-- The leaves under a node of the tab's tree, and how many of them are terminals of jobs.
local function count(node): (number, number)
	if not node then return 0, 0 end
	if node.pane then return 1, if run_panes[node.pane] then 1 else 0 end
	local a, x = count(node[1])
	local b, y = count(node[2])
	return a + b, x + y
end

-- Terminals of jobs stand side by side with equal widths, and leave the shell above them the larger share.
local function share_out(cx, tab: number, node)
	if not node or node.pane then return end
	local all, runs = count(node)
	local first, first_runs = count(node[1])
	if all == runs and node.split == "right" then
		cx.layout:set_ratio(tab, node.id, first / all)
	elseif node.split == "down" and runs == all - first and first_runs == 0 and runs == 1 then
		cx.layout:set_ratio(tab, node.id, 0.6)
	end
	share_out(cx, tab, node[1])
	share_out(cx, tab, node[2])
end

local MAX_BESIDE = 3 -- narrower ones are unreadable: the next job opens in a tab of its own

local function open_terminal(cx, job, jobs): number?
	local focused = cx.session:focused()
	local tab = focused and cx.session:tab_of(focused)
	local apart = Model.option("opens", kv.get) == "tab"
	local pane = idle_pane(cx, job, jobs, if apart then nil else tab)
	if pane then return pane end
	local launch = { cwd = job.cwd }
	if tab and not apart then
		local beside, below, count_beside = nil, nil, 0
		for _, p in cx.session:panes() do
			if p.tab == tab and not p.floating and not p.parked then
				if run_panes[p.pane] then beside, count_beside = p.pane, count_beside + 1
				elseif p.pane == last_shell[tab] or (below == nil and p.kind == "terminal") then below = p.pane end
			end
		end
		if not beside then pane = cx.layout:split(below or focused, "down", launch, { focus = false })
		elseif count_beside < MAX_BESIDE then pane = cx.layout:split(beside, "right", launch, { focus = false }) end
	end
	local split = pane ~= nil
	pane = pane or cx.layout:new_tab(launch, { focus = false })
	if pane then
		run_panes[pane] = { line = "" }
		local layout = split and cx.session:layout(tab)
		if layout then share_out(cx, tab, layout.root) end
	end
	return pane
end

-- Types the job's command once its shell shows a prompt: earlier, a profile that still loads would eat it.
local function type_when_ready(cx, id: string, asked_at: number)
	local job = find_job(job_list(), id)
	if not job or job.state ~= "starting" then waiters[id] = nil return end
	local info = cx.session:pane(job.pane)
	if not info then
		finish_job(cx, id, nil, nil)
		return
	end
	local waited = tern.now() - asked_at
	if not info.at_prompt and waited < PROMPT_MAX_MS then
		waiters[id] = true
		tern.timer(PROMPT_POLL_MS, function(here)
			if here then type_when_ready(here, id, asked_at) else waiters[id] = nil end
		end)
		return
	end
	waiters[id] = nil
	local argv = { if Cli.located and Cli.located.source == "PATH" then "mise" else Cli.exe }
	table.move(job.argv, 1, #job.argv, 2, argv)
	local line = Model.shell_line(info.program, argv, windows)
	run_panes[job.pane] = { line = line }
	-- The shell can be gone by now (closed, or one that never came up). That must not leave the job starting forever.
	local ok, why = pcall(cx.run, cx, job.pane, line .. "\r")
	if not ok then
		waiters[id] = nil
		run_panes[job.pane] = nil
		note_run(job, { state = "failed", status = 1, pane = nil })
		local jobs = job_list()
		local _, at = find_job(jobs, id)
		if at then table.remove(jobs, at) end
		save_jobs(cx, jobs)
		cx:toast("error", job.title .. " could not start", tostring(why))
		pump(cx)
		return
	end
	if info.at_prompt then
		note_run(job, { state = "running", pane = job.pane })
		update_job(cx, id, { state = "running", at = os.time(), line = line })
	else
		-- Without shell integration nobody says when it ends, so it cannot stay on the list.
		local jobs = job_list()
		local _, at = find_job(jobs, id)
		table.remove(jobs, at)
		save_jobs(cx, jobs)
		cx:toast("info", job.title .. " was started", "This shell does not report when a command ends, so mise cannot follow it.")
		pump(cx)
	end
end

-- Starts every job of this window that nothing before it holds back.
pump = function(cx)
	local mine = window_key(cx)
	local jobs = job_list()
	local ahead = {}
	local own = Store.jobs()
	if #own > #jobs then table.insert(ahead, own[#own]) end -- the change a panel runs itself
	for _, job in jobs do
		if job.state == "waiting" and job.owner == mine and not Model.conflict(job.kind, ahead) then
			local pane = open_terminal(cx, job, jobs)
			if not pane then
				cx:toast("error", "Could not open a terminal for " .. job.title)
				local _, at = find_job(jobs, job.id)
				table.remove(jobs, at)
				save_jobs(cx, jobs)
				return pump(cx)
			end
			job.state, job.pane, job.at = "starting", pane, os.time()
			save_jobs(cx, jobs)
			type_when_ready(cx, job.id, tern.now())
			return pump(cx) -- the list may have changed on the way
		end
		table.insert(ahead, job)
	end
end

local function same_command(a: { string }, b: { string }): boolean
	return table.concat(a, "\0") == table.concat(b, "\0")
end

local function show_job(cx, job)
	if job.pane and cx.session:pane(job.pane) then cx.layout:focus(job.pane) end
end

-- `spec`: { op, title, argv (without the executable), cwd, bump?, task? }
local function enqueue(cx, spec)
	if not ensure_exe() then
		cx:toast("error", "mise was not found", "Open the panel to choose it.")
		return
	end
	local jobs = job_list()
	for _, job in jobs do
		if Model.job_active(job) and same_command(job.argv, spec.argv) and same_folder(job.cwd, spec.cwd) then
			cx:toast("info", job.title .. (if job.state == "waiting" then " is already waiting" else " is already running"))
			show_job(cx, job)
			return
		end
	end
	local kind = Model.job_kind(spec.op, spec.bump)
	local other = Model.conflict(kind, Store.jobs())
	local job = {
		id = Store.new_id(), kind = kind, op = spec.op, title = spec.title, argv = spec.argv, command = Plan.command_text(Cli.exe, spec.argv),
		cwd = spec.cwd, place = spec.place or Store.place_of({}, spec.cwd), bump = spec.bump or nil, task = spec.task, state = "waiting", at = os.time(), owner = window_key(cx),
	}
	table.insert(jobs, job)
	note_recent(job)
	save_jobs(cx, jobs)
	if other then cx:toast("info", job.title .. " waits for " .. other.title, "mise would mix the two up. It starts by itself.") end
	pump(cx)
end

local function stop_job(cx, id: string)
	local job = find_job(job_list(), id)
	if not job or job.state ~= "running" then return end
	update_job(cx, id, { stopping = true })
	if not pcall(cx.run, cx, job.pane, "\3") then finish_job(cx, id, nil, nil) end
end

local function dismiss_job(cx, id: string)
	local jobs = job_list()
	local job, at = find_job(jobs, id)
	if not job or (job.state ~= "failed" and job.state ~= "waiting") then return end
	table.remove(jobs, at)
	save_jobs(cx, jobs)
	pump(cx)
end

-- Jobs whose terminal is gone, whose end was missed (a reload), or that were left by a window that closed.
local function tend_jobs(cx)
	local mine = window_key(cx)
	for _, job in job_list() do
		if job.owner == mine then
			local info = job.pane and cx.session:pane(job.pane)
			if job.pane and not info then
				if job.state == "failed" then dismiss_job(cx, job.id) else finish_job(cx, job.id, nil, nil) end
			elseif job.state == "starting" and not waiters[job.id] then
				type_when_ready(cx, job.id, tern.now())
			elseif job.state == "running" and info.at_prompt and info.last and info.last.line == job.line and os.time() - job.at > 5 then
				finish_job(cx, job.id, info.last.status, info.last.took_ms)
			end
		elseif Model.job_active(job) and os.time() - job.at > ORPHAN_S and not (job.pane and cx.session:pane(job.pane)) then
			local jobs = job_list()
			local _, at = find_job(jobs, job.id)
			table.remove(jobs, at)
			note_run(job, { state = "stopped" })
			save_jobs(cx, jobs)
		end
	end
	pump(cx)
end

tern.on("command_started", function(ev, _cx)
	for _, job in Model.list(kv.get("mise.jobs")) do
		if job.pane == ev.pane and job.state == "running" then begun[job.id] = true end
	end
end)

tern.on("command_finished", function(ev, cx)
	for _, job in job_list() do
		if job.pane == ev.pane and job.state == "running" and (begun[job.id] or ev.line == job.line) then
			finish_job(cx, job.id, ev.status, ev.took_ms)
			return
		end
	end
	if type(ev.line) == "string" and Model.changes_mise(ev.line) then changed(true) end
end)

tern.on("pane_closed", function(ev, cx)
	run_panes[ev.pane] = nil
	if cx then tend_jobs(cx) end
end)

-- The status bar -----------------------------------------------------------------------------------------------------

local TONE = { warning = "warn" }

-- Tern pauses a bar that takes 4 ms to draw, and the first kv read after a change can take longer than that. So
-- redraw() works out what the focused folder's bar says, from an event or a timer, and drawing only looks it up here.
local bars: { [string]: any } = {} -- folder -> { segments, trouble? }
local folder: string? -- the last shell's folder
local layout = Model.option("layout", kv.get)

local function folder_of(pane): string?
	return if is_shell(pane) then expand(pane.cwd) else folder
end

-- What the bar says of a folder: Model.bar's result, or one segment that names what is wrong.
local function work_out(cwd: string?): any
	if not Cli.exe then
		return { trouble = "mise was not found. Click to choose it.", lists = {}, segments = { { id = "main", text = "mise not found", icon = "warn", tone = "warning" } } }
	end
	local snap = cwd and kv.get(Store.snapshot_key(cwd))
	if snap and snap.error and not snap.merged then
		return { trouble = "mise reported a problem here (" .. tostring(snap.error) .. ").", lists = {}, segments = { { id = "main", text = "mise", icon = "warn", tone = "warning" } } }
	end
	return Model.bar(snap or { cwd = cwd }, kv.get(Store.GLOBAL_SNAPSHOT), Store.jobs(), Model.bar_options(kv.get), windows, os.time())
end

redraw = function(cwd: string?)
	folder = cwd or folder or last_folder()
	layout = Model.option("layout", kv.get)
	local bar = work_out(folder)
	bars[folder or ""] = { segments = bar.segments, trouble = bar.trouble }
	tern.chrome.refresh()
end

local NOT_YET = { segments = { { id = "main", text = "mise", icon = "package" } } }

local function bar_for(pane): any
	return bars[folder_of(pane) or ""] or NOT_YET
end

local function command_of(id: string): string
	return "plugin." .. OWNER .. ".bar-" .. id
end

tern.chrome.status(function(pane)
	if layout == "widgets" then return nil end
	local segments = {}
	if layout == "combined" then
		local words, tone = {}, nil
		for _, s in bar_for(pane).segments do
			table.insert(words, s.text)
			if s.tone == "error" or (s.tone == "warning" and tone ~= "error") then tone = s.tone end
		end
		return { { text = table.concat(words, " · "), icon = "package", tone = TONE[tone] or tone, command = command_of("main") } }
	end
	for _, s in bar_for(pane).segments do
		table.insert(segments, { text = s.text, icon = s.icon, tone = TONE[s.tone] or s.tone, command = command_of(s.id) })
	end
	return segments
end)

local WIDGETS = {
	main = { "mise", "mise", "package", "Tools of the focused tab's folder. The panel's Settings choose what it counts." },
	jobs = { "jobs", "mise: running", "terminal", "Changes and tasks that run now, or failed." },
	missing = { "missing", "mise: missing", "download", "Tools a config asks for that are not installed." },
	updates = { "updates", "mise: updates", "arrow-up", "Tools with a newer version." },
	tasks = { "tasks", "mise: tasks", "play", "Tasks of the focused tab's folder." },
}

for _, id in Model.SEGMENTS do
	local w = WIDGETS[id]
	tern.chrome.widget(w[1], {
		name = w[2], icon = w[3], description = w[4],
		render = function(pane)
			local bar = bar_for(pane)
			for _, s in bar.segments do
				if s.id == id then
					return { text = s.text, icon = s.icon, tone = TONE[s.tone] or s.tone, command = command_of(id), title = bar.trouble or folder_of(pane) }
				end
			end
			return nil
		end,
	})
end

-- Cards over the bar -------------------------------------------------------------------------------------------------

-- Every card is mounted under its own id: a click from one segment to the next closes one card and opens another at once,
-- and the end of the first must not take the second with it.
local popup, popup_id
local popup_n = 0

local function minutes_ago(at: number?): string?
	if not at then return nil end
	local m = math.floor((os.time() - at) / 60)
	return if m < 1 then "just now" elseif m < 60 then m .. " min ago" else math.floor(m / 60) .. " h ago"
end

local function popup_data(cx): any
	local focused = cx.session:focused()
	local cwd = folder_of(focused and cx.session:pane(focused))
	local snap = (cwd and kv.get(Store.snapshot_key(cwd))) or {}
	local gsnap = kv.get(Store.GLOBAL_SNAPSHOT) or {}
	local own = kv.get("mise.panelJob")
	return {
		job_panel = if own and table.find(panels(cx), own.panel) then own.panel else nil,
		cwd = cwd or "", name = if cwd then Model.basename(string.gsub(cwd, "[/\\]+$", "")) else "mise",
		bar = Model.bar(snap, gsnap, Store.jobs(), Model.bar_options(kv.get), windows), now = os.time(), windows = windows,
		merged = snap.merged, locals = Model.local_tools(snap.merged, gsnap.tools, windows), updates_all = snap.outdated or {},
		tasks = snap.tasks or {}, read_tasks = snap.tasks ~= nil, recent = Store.recent_of(cwd), jobs = Store.jobs(), checked = minutes_ago(snap.outdated_at),
	}
end

refresh_popup = function(cx)
	if popup then tern.ui.update(popup_id, Popup.model(popup, popup_data(cx))) end
end

local function close_popup()
	if popup then
		popup = nil
		tern.ui.unmount(popup_id)
	end
end

-- The missing tools of the bar's own count: a plain `mise install` when it counts everything, else those by name.
local function install_missing(cx)
	local d = popup_data(cx)
	local mode, names = Model.option("mode", kv.get), nil
	if mode == "local" then
		names = {}
		for _, r in d.bar.lists.missing do table.insert(names, r.tool .. "@" .. (r.requested or r.version)) end
	end
	local cwd = if mode == "global" or d.cwd == "" then Cli.neutral_cwd() else d.cwd
	local plan = Plan.install(cwd, names, Cli.caps)
	enqueue(cx, { op = plan.id, title = plan.title, argv = plan.argv, cwd = cwd })
end

local function run_task(cx, name: string)
	local cwd = popup_data(cx).cwd
	enqueue(cx, { op = "run", title = name, argv = Store.task_args(name, ""), cwd = cwd, task = name })
end

local function popup_action(cx, act: string, value: string?)
	if act == "job.stop" then stop_job(cx, value) return end
	if act == "job.dismiss" then dismiss_job(cx, value) return end
	-- The rest leaves the card: what comes next takes the focus.
	close_popup()
	if act == "run" then run_task(cx, value)
	elseif act == "install" then install_missing(cx)
	elseif act == "upgrade" then
		open_panel(cx, "upgrade.review", if Model.option("updates", kv.get) == "all" then nil else ({ ["local"] = "@here", global = "@global" })[Model.option("mode", kv.get)])
	elseif act == "panel" then open_panel(cx, "go", value)
	elseif act == "dialog.show" then
		local pane = tonumber(value)
		if pane and table.find(panels(cx), pane) then show_panel(cx, pane, act) end
	elseif act == "job.show" then
		local job = find_job(job_list(), value)
		if job then show_job(cx, job) end
	end
end

local PANEL_FOR = { main = "home", missing = "tools:missing", updates = "tools:updates", tasks = "tasks", jobs = "activity" }

-- A click on a segment toggles its card. One running job needs no list: the click goes to its terminal.
local function segment_click(cx, kind: string)
	local before = popup and popup.kind
	if popup then close_popup() end
	if before == kind then return end
	if not Cli.exe then open_panel(cx) return end
	if kind == "jobs" then
		local jobs = Store.jobs()
		if #jobs == 1 and jobs[1].pane and jobs[1].state == "running" then show_job(cx, jobs[1]) return end
	end
	schedule() -- the card may show older numbers for a moment
	local card = Popup.new(kind)
	popup_n += 1
	popup, popup_id = card, "mise-popup-" .. popup_n
	local ok, why = pcall(tern.ui.mount, popup_id, {
		ui = "popover", slot = "statusbar.popover", model = Popup.model(popup, popup_data(cx)),
		event = function(ev, here)
			if popup ~= card then return end
			local act, value = Popup.event(card, ev)
			if act == true then refresh_popup(here) elseif act then popup_action(here, act, value) end
		end,
		closed = function(reason, err, here)
			if popup == card then popup = nil end
			if reason == "failed" then here:toast("error", "The mise card stopped", Redaction.text(tostring(err))) end
		end,
	})
	if not ok then
		tern.log.warn("mise: no card over the status bar: " .. tostring(why))
		popup = nil
		open_panel(cx, "go", PANEL_FOR[kind])
	end
end

local CARD_TITLE = { main = "Tools of this folder", jobs = "Running now", missing = "Missing tools", updates = "Updates", tasks = "Run a task" }
for _, id in Model.SEGMENTS do
	tern.command({ id = "bar-" .. id, title = "mise: " .. CARD_TITLE[id], icon = WIDGETS[id][3], run = function(cx) segment_click(cx, id) end })
end

-- Commands -----------------------------------------------------------------------------------------------------------

tern.command({ id = "open", title = "mise: Open", icon = "package", run = function(cx) open_panel(cx) end })
tern.command({ id = "tasks", title = "mise: Tasks", icon = "play", run = function(cx) open_panel(cx, "go", "tasks") end })
tern.command({ id = "upgrade", title = "mise: Upgrade tools", icon = "arrow-up", run = function(cx) open_panel(cx, "upgrade.review") end })
tern.command({
	id = "close", title = "mise: Close panel", icon = "x",
	run = function(cx)
		local pane = find_panel(cx)
		if pane then cx.layout:close(pane) end
	end,
})
tern.command({ id = "refresh", title = "mise: Refresh", icon = "refresh", run = function(_cx) changed(true) end })

-- Requests of a panel --------------------------------------------------------------------------------------------------

local function decode(text: string): string
	return (string.gsub(string.gsub(text, "+", " "), "%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

local LINK = {
	run = function(cx, data)
		enqueue(cx, { op = data.op, title = data.title, argv = tern.json.decode(data.args), cwd = data.cwd, bump = data.bump == "1", task = data.task, place = data.place })
	end,
	["job.show"] = function(cx, data)
		local job = find_job(job_list(), data.id)
		if job then show_job(cx, job) end
	end,
	["job.stop"] = function(cx, data) stop_job(cx, data.id) end,
	["job.dismiss"] = function(cx, data) dismiss_job(cx, data.id) end,
	edit = function(cx, data)
		local ok, why = pcall(function() cx.docs:open(data.path, { how = "beside", line = tonumber(data.line) }) end)
		if not ok then cx:toast("error", "Could not open the file", tostring(why)) end
	end,
	choose_exe = function(cx)
		local value = cx:prompt({ placeholder = "Full path to the mise executable", value = kv.get("mise.executable") })
		if value and value ~= "" then
			kv.set("mise.executable", value)
			Cli.exe = nil
			changed(true)
			cx:toast("info", "mise path saved", value)
		end
	end,
	bar = function() schedule() end,
}

tern.route.link(function(link, cx)
	local kind, query = string.match(link.url, "^mise://([%w%._-]+)%??(.*)$")
	if not kind or not LINK[kind] then return nil end
	local data = {}
	for k, v in string.gmatch(query, "([^&=]+)=([^&]*)") do data[decode(k)] = decode(v) end
	LINK[kind](cx, data)
	return { handled = true }
end)

-- Following the session ------------------------------------------------------------------------------------------------

tern.on("focus", function(ev, cx)
	local pane = ev.pane or cx.session:focused()
	local info = pane and cx.session:pane(pane)
	if is_shell(info) and info.tab and not run_panes[pane] then last_shell[info.tab] = pane end
	-- Another tab, another folder: what is known of it shows at once, and schedule() reads what is not.
	if Cli.exe and is_shell(info) then redraw(expand(info.cwd)) end
	schedule()
end)
for _, name in { "tab_created", "tab_closed", "pane_created", "pane_closed", "cwd", "session_ended" } do
	tern.on(name, function() schedule() end)
end
tern.on("window_start", function() schedule() end)
tern.timer(0, function() schedule() end)

-- What a panel or another window did arrives through kv; a tick also starts what waited and finds ends that were missed.
local TICK_MS = 2000
local REREAD_TICKS = 150
local seen, seen_change
local ticks = 0
local function tick(cx)
	ticks += 1
	if cx then
		tend_jobs(cx)
		local parts = { tostring(kv.get("mise.snapped")), tostring(kv.get("mise.changed")), if kv.get("mise.panelJob") then "job" else "" }
		for _, value in Model.bar_options(kv.get) do table.insert(parts, value) end
		for _, job in Store.jobs() do table.insert(parts, job.id .. job.state) end
		table.sort(parts)
		local now = table.concat(parts, "|")
		if now ~= seen then
			local stamp = kv.get("mise.changed")
			if seen ~= nil and stamp ~= seen_change then table.clear(read_at) end
			seen, seen_change = now, stamp
			schedule()
		elseif ticks % REREAD_TICKS == 0 then
			schedule() -- a folder left alone still gets its update check
		else
			-- The time of what runs goes on, though nothing about it changed.
			for _, job in Store.jobs() do
				if job.state == "running" then
					redraw()
					if popup and popup.kind ~= "tasks" then refresh_popup(cx) end
					break
				end
			end
		end
	end
	tern.timer(TICK_MS, tick)
end
tern.timer(TICK_MS, tick)
