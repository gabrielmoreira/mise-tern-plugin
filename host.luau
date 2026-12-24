--!nonstrict
-- The panel's service half: it owns the store and the text of the fields, and returns the node trees panel.luau draws.
-- What needs a window (a terminal, a file, the chooser) goes through the `mise://` route.

local Store = require("./store")
local View = require("./view")
local Redaction = require("./redaction")
local ui = View.ui

local POLL_MS = 60 * 1000
local TICK_MS = 2 * 1000

local running: { [number]: any } = {}
local Panel

local function encode(text: string): string
	return (string.gsub(text, "[^%w%-%._~]", function(c) return string.format("%%%02X", string.byte(c)) end))
end

local function alive(state): boolean
	if running[state.cx.pane] ~= state then return false end
	for _, p in tern.pane.list() do
		if p.pane == state.cx.pane then return true end
	end
	running[state.cx.pane] = nil
	return false
end

-- Fields -----------------------------------------------------------------------------------------------------------

local FIELDS = { "f_filter", "f_args", "f_add", "f_value", "f_t_name" }
for _, key in Store.TASK_TEXT_KEYS do table.insert(FIELDS, "f_t_" .. key) end

-- `n` counts the edits of the field this half has heard, so the panel can tell an older text from a new one.
local function make_input(state)
	return function(key: string, placeholder: string, aria: string, icon: string?)
		local rows = View.MULTILINE[key]
		return ui.node(if rows then "editor" else "input", {
			key = key, text = state.fields[key], n = state.heard[key], placeholder = placeholder, aria = aria, icon = icon, rows = rows,
		})
	end
end

local function focus(state, key: string?)
	state.focus = { n = state.focus.n + 1, key = key }
end

-- The fields on screen, in Tab order.
local function shown_fields(state): { string }
	local S = state.store
	if S.dialog then return View.dialog_fields(S.dialog) end
	if S.setup.status ~= "ok" or S.filters[S.tab] == nil then return {} end
	return if S.tab == "tasks" and Store.current_task(S) then { "f_filter", "f_args" } else { "f_filter" }
end

-- After any change: the search holds the text of its screen, a dialog starts with its own texts and takes the focus, and
-- arguments typed for one task do not stay for the next.
local function settle(state)
	local S = state.store
	local d = S.dialog
	state.fields.f_filter = S.filters[S.tab] or ""
	local task = S.tab == "tasks" and Store.current_task(S)
	local name = task and task.name
	if name ~= state.task_seen then state.task_seen, state.fields.f_args = name, "" end
	if d and not d.prefilled then
		d.prefilled = true
		for _, key in FIELDS do
			if key ~= "f_filter" and key ~= "f_args" then state.fields[key] = (d.prefill and d.prefill[key]) or "" end
		end
	end
	if d ~= state.dialog_seen then
		state.dialog_seen = d
		focus(state, shown_fields(state)[1])
	elseif S.tab ~= state.tab_seen or S.setup.status ~= state.setup_seen then
		focus(state, shown_fields(state)[1])
	end
	state.tab_seen, state.setup_seen = S.tab, S.setup.status
end

-- Actions ------------------------------------------------------------------------------------------------------------

local SUBMIT = { ["add.submit"] = true, ["task.submit"] = true, ["setting.submit"] = true, ["taskform.submit"] = true }

-- What an open dialog lets through: its own actions, not a click that was on its way to the screen behind it.
local function allowed(act: string): boolean
	return act == "dialog.close" or act == "dialog.stop" or SUBMIT[act] == true or act == "trust" or act == "copy" or act == "open"
		or string.find(act, "^plan%.") ~= nil or string.find(act, "^add%.") ~= nil or string.find(act, "^upgrade%.") ~= nil
		or string.find(act, "^remove%.") ~= nil or string.find(act, "^taskform%.") ~= nil
end

local function act_on(state, act: string, value: string?)
	local S = state.store
	if S.dialog and not allowed(act) then return end
	if act == "copy" and value then
		state.cx:copy(value)
		state.cx:toast("info", "Copied", Redaction.text(value))
	elseif SUBMIT[act] then
		Store.submit(S, state.fields)
	elseif act == "add.pick" and S.dialog and S.dialog.kind == "add" then
		state.fields.f_add = value
		focus(state, "f_add")
	else
		Store.dispatch(S, act, value)
	end
end

local function move_cursor(S, step: number)
	local order = Store.order(S)
	local at = table.find(order, S.cursor or "")
	S.cursor = if at then order[math.clamp(at + step, 1, #order)] elseif step > 0 then order[1] else order[#order]
	-- The table's inspector shows the row the arrows are on.
	if S.tab == "tasks" and S.cursor then S.task = string.sub(S.cursor, 6) end
end

-- Enter on a screen: the row the arrows are on, else the first one that matches what was typed.
local function enter(state): boolean
	local S = state.store
	if S.tab == "tasks" and state.focus_field == "f_args" then return Store.submit(S, state.fields) end
	local order = Store.order(S)
	local target = if S.cursor and table.find(order, S.cursor) then S.cursor elseif Store.filter(S) ~= "" then order[1] else nil
	if not target then return false end
	local name = string.match(target, "^task:(.+)$")
	if not name then
		Store.dispatch(S, "select", target)
	elseif S.tab == "tasks" then
		-- The task is on screen now; its arguments come next, and Enter there runs it.
		Store.dispatch(S, "task.select", name)
		focus(state, "f_args")
	else
		Store.dispatch(S, "task.run", name)
	end
	return true
end

local function poll(state)
	state.timer = tern.timer(TICK_MS, function()
		state.timer = nil
		if not alive(state) then return end
		local S = state.store
		Store.follow(S)
		if tern.now() - state.polled >= POLL_MS and not S.running and not S.dialog then
			state.polled = tern.now()
			Store.refresh(S, true)
		end
		poll(state)
	end)
end

Panel = {
	init = function(cx, args, _saved)
		local previous = running[cx.pane]
		if previous and previous.timer then previous.timer:cancel() end
		local state
		state = { cx = cx, fields = {}, heard = {}, focus = { n = 0, key = nil }, polled = tern.now() }
		for _, key in FIELDS do state.fields[key] = "" end
		state.store = Store.new({
			pane = cx.pane,
			redraw = function(_)
				settle(state)
				if alive(state) then cx:render() end
			end,
			effect = function(_, kind: string, data)
				if kind == "copy" then
					cx:copy(data.text)
					cx:toast("info", "Copied", Redaction.text(data.text))
					return
				elseif kind == "toast" then
					cx:toast(data.level, data.text)
					return
				end
				local query = {}
				for k, v in data do table.insert(query, encode(tostring(k)) .. "=" .. encode(tostring(v))) end
				table.sort(query)
				cx:open("mise://" .. kind .. (if #query > 0 then "?" .. table.concat(query, "&") else ""))
			end,
		})
		running[cx.pane] = state
		Store.start(state.store)
		-- The window opens the panel on a screen or a dialog: { action, value? }.
		if args and args[1] then act_on(state, args[1], args[2]) end
		settle(state)
		poll(state)
		return state
	end,

	title = function(state): string?
		return if state.store.cwd then "mise · " .. View.folder_name(state.store) else "mise"
	end,

	model = function(state, _cx)
		local S = state.store
		local input = make_input(state)
		local main = View.render(S, input)
		local layer = ui.col({})
		local keys = {}
		if S.dialog then
			local dialog = View.dialog(S, input, function(key) return state.fields[key] end)
			layer = ui.col({ ui.node("overlay", {
				key = "dialog", role = View.role("dialog"), head = dialog.title, foot = true, actions = { close = "dialog.close" },
			}, {
				View.button("", "dialog.close", { key = "close", icon = "x", title = "Close" }),
				View.with(ui.col(dialog.children), { key = "form", role = View.role("form") }),
				View.with(ui.row(dialog.foot), { key = "dialog-foot", role = View.role("dialog-foot") }),
			}) })
		else
			keys = { "f5", "up", "down" }
			if S.filters[S.tab] ~= nil then table.insert(keys, "/") end
			if Store.filter(S) ~= "" or S.selected then table.insert(keys, "escape") end
		end
		return { main = main, layer = layer, keys = keys, focus = state.focus, cursor = if S.cursor and not S.dialog then View.key_of(S.cursor) else nil }
	end,

	key = function(state, key, _cx): boolean?
		local S = state.store
		local name = key.name
		local used = true
		if S.dialog then
			if name == "escape" or name == "esc" then
				Store.dispatch(S, "dialog.close")
			elseif name == "enter" or name == "submit" then
				if S.dialog.kind == "upgrade" then Store.dispatch(S, "upgrade.run")
				elseif S.dialog.kind == "plan" and S.dialog.phase ~= "review" then
					if S.dialog.phase ~= "running" then Store.dispatch(S, "dialog.close") end
				else used = Store.submit(S, state.fields) end
			else
				used = false
			end
		elseif name == "escape" or name == "esc" then
			if Store.filter(S) ~= "" then S.filters[S.tab], S.cursor = "", nil
			elseif S.selected then S.selected = nil
			else return false end
		elseif name == "up" or name == "down" then
			move_cursor(S, if name == "down" then 1 else -1)
		elseif name == "/" then
			focus(state, "f_filter")
		elseif name == "enter" then
			used = enter(state)
		elseif name == "f5" then
			Store.refresh(S)
		else
			used = false
		end
		if used then settle(state) end
		return used
	end,

	event = function(state, ev, cx)
		local S = state.store
		if ev.ev == "key" then
			if Panel.key(state, { name = ev.value }, cx) then cx:render() end
			return
		end
		local edit = string.match(ev.ev, "^input:(%d+)$")
		if edit then
			local key = ev.key
			state.heard[key] = tonumber(edit)
			if type(ev.value) ~= "string" or not table.find(shown_fields(state), key) then return end
			state.focus_field = key
			local text = if View.MULTILINE[key] then (string.gsub(ev.value, "\r\n?", "\n")) else (string.gsub(ev.value, "[\r\n]+", " "))
			if text == state.fields[key] then return end
			state.fields[key] = text
			if key == "f_filter" then
				S.filters[S.tab] = text
				S.cursor, S.selected = nil, nil
				-- What Enter would act on is marked while typing.
				if text ~= "" then S.cursor = Store.order(S)[1] end
				if S.tab == "tasks" then S.task = nil end
			end
		elseif ev.ev == "focus" then
			state.focus_field = ev.key
			return
		elseif ev.ev == "action" then
			-- The panel sends `act=value` in one string; the window half, through "message", sends the two apart.
			local act, value = ev.act, ev.value
			if act == nil and type(value) == "string" then
				local head, tail = string.match(value, "^([^=]*)=(.*)$")
				act, value = head or value, tail
			end
			if type(act) ~= "string" then return end
			if act == "follow" then Store.follow(S) else act_on(state, act, value) end
		else
			return
		end
		settle(state)
		cx:render()
	end,
}

tern.block.define("panel", Panel)

-- What the window half tells one panel; false when that panel is not running (yet).
tern.on("message", function(ev)
	local state = running[ev.data.pane]
	if not state or not alive(state) then return false end
	Panel.event(state, ev.data.event, state.cx)
	return true
end)
