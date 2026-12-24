--!nonstrict
-- The card over the status bar, one per segment: the folder's tools, what is missing, what has an update, the tasks and
-- what runs now. Drawn by panel.luau like the panel; this half only builds node trees from the window's snapshots, and
-- window.luau mounts it and runs what a click asks for.

local Model = require("./model")
local View = require("./view")
local ui = View.ui

local Popup = {}

local plural = Model.plural

-- `kind`: main | missing | updates | tasks | jobs
function Popup.new(kind: string)
	return { kind = kind, q = "", heard = nil, cursor = nil, order = {}, focus = { n = 1, key = if kind == "tasks" then "f_filter" else nil } }
end

local function item(key: string, name: string, side, sub: string?, extra)
	return View.with(ui.col({
		View.row("item-top", { View.text(name, "item-title cut"), side }),
		if sub and sub ~= "" then View.text(sub, "item-sub cut") else nil,
	}), { key = View.key_of(key), class = "item" .. (extra and extra.class or ""), role = extra and extra.role, actions = extra and extra.actions, title = extra and extra.title })
end

local function versions(spans)
	return View.with(ui.text(spans), { class = "item-side" })
end

local function named(tool: string): string
	return (Model.split_tool(tool))
end

local function by(tool: string): string
	local _, from = Model.split_tool(tool)
	return from
end

local function tool_item(r, newer: { [string]: any })
	local u = newer[r.tool]
	local side = if not r.installed then { ui.span("Missing", "warning") }
		elseif u then { ui.span(r.version, "mono"), ui.span(" → " .. u.to, "mono accent") } else { ui.span(r.version, "mono") }
	return item("tool:" .. r.tool .. r.version .. tostring(r.source_path), named(r.tool), versions(side), by(r.tool), { title = r.tool .. " " .. r.version })
end

-- Rows under a heading; nothing when there are none.
local function group(out, title: string, rows, draw)
	if #rows == 0 then return end
	table.insert(out, View.plain_group(title))
	for _, r in rows do table.insert(out, draw(r)) end
end

local KIND = {}

local GLOBAL_SHOWN = 12

-- Every card ends the same way: where it looks, what else it offers, and the way to the panel in the corner.
local function foot(where: string, d, target: string, extra)
	local more = View.button("Open mise", "panel=" .. target, { variant = "default" })
	return { View.with(View.text(where, "cut count-text", "muted"), { title = d.cwd }), extra or more, if extra then more else nil }
end

function KIND.main(p, d)
	local out, newer = {}, {}
	for _, u in d.updates_all do newer[u.tool] = u end
	local here, global = {}, {}
	for _, r in d.locals or {} do here[r] = true end
	for _, r in d.merged or {} do if not here[r] then table.insert(global, r) end end
	local lists = d.bar.lists
	if #d.jobs > 0 then
		table.insert(out, View.row("line", { View.text((Model.jobs_text(d.jobs, d.cwd, d.windows, d.now)), "cut"), View.button("Show", "kind=jobs") }))
	end
	if #lists.missing > 0 then
		table.insert(out, View.row("line", { View.text(#lists.missing .. " missing", "cut", "warning"), View.button("Install all", "install", { icon = "download" }) }))
	end
	if #lists.updates > 0 then
		table.insert(out, View.row("line", { View.text(plural(#lists.updates, "update"), "cut", "accent"), View.button("Review…", "upgrade", { icon = "arrow-up" }) }))
	end
	if not d.merged or not d.locals then
		table.insert(out, ui.progress(nil, "Reading tools…"))
	else
		local function draw(r) return tool_item(r, newer) end
		group(out, "This folder", d.locals, draw)
		if #d.locals == 0 then table.insert(out, View.hint("This folder has no tools of its own.")) end
		local shown = table.move(global, 1, math.min(GLOBAL_SHOWN, #global), 1, {})
		group(out, "Global", shown, draw)
		if #global > #shown then table.insert(out, View.button("All " .. #global .. " global tools", "panel=tools:global")) end
	end
	return {
		title = d.name, body = out,
		foot = foot(View.short_path(d.cwd), d, "home", View.button(plural(#lists.tasks, "task"), "kind=tasks", { icon = "play" })),
	}
end

function KIND.missing(_p, d)
	local rows, out = d.bar.lists.missing, {}
	for _, r in rows do
		table.insert(out, item("missing:" .. r.tool .. r.version, named(r.tool), versions({ ui.span(r.requested or r.version, "mono") }), by(r.tool), { title = r.tool }))
	end
	if #rows == 0 then table.insert(out, View.empty("check", "Nothing is missing")) end
	return { title = #rows .. " missing", act = if #rows > 0 then View.button("Install all", "install", { icon = "download", variant = "primary" }) else nil, body = out,
		foot = foot(d.name, d, "tools:missing") }
end

function KIND.updates(_p, d)
	local rows, out = d.bar.lists.updates, {}
	local own = {}
	for _, r in d.locals or {} do own[r.tool] = true end
	local here, global = {}, {}
	for _, u in rows do table.insert(if own[u.tool] then here else global, u) end
	local function draw(u)
		return item("update:" .. u.tool, named(u.tool), versions({ ui.span((u.from or "?") .. " ", "mono muted"), ui.span("→ " .. u.to, "mono accent") }), by(u.tool), { title = u.tool })
	end
	group(out, "This folder", here, draw)
	group(out, "Global", global, draw)
	if #rows == 0 then table.insert(out, View.empty("check", "Everything is up to date")) end
	return { title = plural(#rows, "update"), act = if #rows > 0 then View.button("Upgrade…", "upgrade", { icon = "arrow-up", variant = "primary" }) else nil, body = out,
		foot = foot(d.name .. (if d.checked then " · checked " .. d.checked else ""), d, "tools:updates") }
end

function KIND.tasks(p, d)
	local out, order, seen, groups = {}, {}, {}, { recent = {}, here = {}, global = {} }
	local named_task = {}
	for _, t in d.tasks do named_task[t.name] = t end
	local function add(where, t)
		if not t or seen[t.name] or not Model.matches(t, p.q) then return end
		seen[t.name] = true
		table.insert(where, t)
	end
	for _, name in d.recent do add(groups.recent, named_task[name]) end
	for _, t in d.tasks do add(if t.global then groups.global else groups.here, t) end
	for _, list in { groups.recent, groups.here, groups.global } do for _, t in list do table.insert(order, t.name) end end
	p.order = order
	-- What Enter runs is always marked: the row the arrows are on, else the first match of what was typed.
	if p.cursor and not table.find(order, p.cursor) then p.cursor = nil end
	local current = p.cursor or (if p.q ~= "" then order[1] else nil)
	local function draw(t)
		return View.with(ui.row({
			ui.node("icon", { name = "play", small = true }), View.text(t.name, "cut"), View.text(t.description or "", "cut tr-more", "muted"),
		}), {
			key = View.key_of("task:" .. t.name), class = "tr" .. (if t.name == current then " cur" else ""), role = View.role("task:" .. t.name),
			actions = { click = "run=" .. t.name }, title = "Run " .. t.name .. (if t.description then "\n" .. t.description else ""),
		})
	end
	group(out, "Recent", groups.recent, draw)
	group(out, "This folder", groups.here, draw)
	group(out, "Global", groups.global, draw)
	if #order == 0 then
		table.insert(out, if not d.read_tasks then ui.progress(nil, "Reading tasks…") elseif p.q ~= "" then View.empty("search", "No task matches") else View.empty("play", "No tasks here"))
	end
	return { title = "Run a task", body = out, search = "Type to find, Enter runs it", cursor = current and "task:" .. current,
		foot = foot(d.name, d, "tasks", if #d.jobs > 0 then View.button(if #d.jobs == 1 then "1 job" else #d.jobs .. " jobs", "kind=jobs", { icon = "terminal" }) else nil) }
end

function KIND.jobs(_p, d)
	local out = {}
	for _, job in d.jobs do 
		table.insert(out, View.job_row(job, d.jobs, d.now, if job.panel and job.panel == d.job_panel then "dialog.show=" .. job.panel else nil))
	end
	if #out == 0 then table.insert(out, View.empty("check", "Nothing is running")) end
	return { title = "Running now", body = { View.with(View.col("jobs", out), { role = View.role("jobs"), key = "jobs" }) },
		foot = foot(d.name, d, "activity", View.button("Run a task", "kind=tasks", { icon = "play" })) }
end

-- `d`: { cwd, name, bar = Model.bar(...), locals?, merged?, updates_all, tasks, read_tasks, recent = {names}, jobs, now, windows, checked?,
-- job_panel?: the pane of the panel that runs a change, when it is in this window }
function Popup.model(p, d)
	local card = KIND[p.kind](p, d)
	return {
		main = View.with(ui.col({
			View.with(ui.row({
				View.with(View.text(card.title, "cut"), { role = View.role("screen") }),
				View.with(ui.row({ card.act, View.button("", "close", { icon = "x", title = "Close", key = "close" }) }), { role = View.role("tools") }),
			}), { role = View.role("header"), key = "header" }),
			if card.search then ui.node("input", { key = "f_filter", text = p.q, n = p.heard, placeholder = card.search, aria = "Find a task", icon = "search" }) else nil,
			View.with(ui.col(card.body), { role = View.role("body"), key = "body:" .. p.kind }),
			View.with(ui.row(card.foot), { role = View.role("popup-foot"), key = "foot" }),
		}), { role = View.role("popup"), key = "popup" }),
		layer = ui.col({}), keys = if p.kind == "tasks" then { "up", "down" } else {}, focus = p.focus, popover = true,
		cursor = if card.cursor then View.key_of(card.cursor) else nil,
	}
end

-- Applies what only changes the card. Returns true to redraw it, or the action and its value for the window to run.
function Popup.event(p, ev): (boolean | string | nil, string?)
	local edit = string.match(ev.ev, "^input:(%d+)$")
	if edit and ev.key == "f_filter" then
		p.heard, p.q, p.cursor = tonumber(edit), string.gsub(ev.value, "[\r\n]+", ""), nil
		return true
	elseif ev.ev == "key" then
		if p.kind ~= "tasks" or #p.order == 0 then return nil end
		local at = table.find(p.order, p.cursor)
		if ev.value == "up" or ev.value == "down" then
			local step = if ev.value == "down" then 1 else -1
			-- With text typed the first match is already marked, so the first step leaves from there.
			p.cursor = if at then p.order[math.clamp(at + step, 1, #p.order)] elseif p.q ~= "" then p.order[math.clamp(1 + step, 1, #p.order)]
				elseif step > 0 then p.order[1] else p.order[#p.order]
			return true
		elseif ev.value == "enter" then
			local name = p.cursor or (if p.q ~= "" then p.order[1] else nil)
			if name then return "run", name end
		end
		return nil
	elseif ev.ev ~= "action" then
		return nil
	end
	local act, value = string.match(ev.value, "^([^=]*)=(.*)$")
	act = act or ev.value
	if act == "kind" then
		p.kind, p.q, p.cursor = value, "", nil
		p.focus = { n = p.focus.n + 1, key = if value == "tasks" then "f_filter" else nil }
		return true
	end
	return act, value
end

return Popup
