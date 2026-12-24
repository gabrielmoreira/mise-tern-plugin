-- mise's panel. A pure UI program: it draws the node trees host.luau returns from `model` and sends every click, edit
-- and key back. It holds no state of its own beyond what the DOM needs (focus, scroll, embedded documents).
--
-- To the host:  ui.send(key, "action", "act=value") · ui.send(field, "input:N", text), N its Nth edit · ui.send(field, "focus", "")
--               ui.send("panel", "key", name)
local kit = tern.kit
local view = kit.view()

-- Names the host may use that are not icon names of their own. The kit refuses an unknown name and the panel fails.
local ICONS = {
	["git-branch"] = "branch", pencil = "pen", warning = "warn", cloud = "broadcast", refresh = "fetch", filter = "funnel",
	["chevron-down"] = "chev", ["chevron-right"] = "chev-r",
}

-- Rebuilt by each pass: the parent of every node, the nodes that answer clicks, the key of each field, and the
-- native documents to embed.
local up, clickable, fields, embeds = {}, {}, {}, {}
local used, scope
local focus_seen, cursor_seen, embedded, layered = 0, nil, {}, false

-- Which menu is open. Only the panel needs to know, so it stays here and a change redraws the last model.
-- `menu_query` is what was typed in its search.
local open_menu: string? = nil
local menu_query = ""
local last_model

local draw, render

-- A click bubbles through every clickable ancestor; only the innermost one acts. The target may be an icon or a label
-- inside a node: those are not in `up`, but their key nests under the node's own.
local function innermost(target: string): string?
	local key: string? = target
	while key and not clickable[key] do key = up[key] or string.match(key, "^(.*)/[^/]*$") end
	return key
end

local function send_key(ui, ev)
	ui.send("panel", "key", ev.value) -- Tern refuses an event without a key
end

-- A node with its own key keeps its element, focus and scroll when it moves; the others are keyed by position.
local function place(parent, index: number, p, tag: string, props)
	local node
	if p.key then
		local key = p.key
		local n = (used[key] or 0) + 1
		used[key] = n
		if n > 1 then key ..= "~" .. n end
		node = kit.place(scope, key, parent, tag, props)
	else
		node = kit.el(parent, index, tag, props)
	end
	up[node.key] = parent.key
	if props.on and props.on.click then clickable[node.key] = true end
	return node
end

local function set_menu(ui, key: string?)
	if open_menu == key then return end
	open_menu, menu_query = key, ""
	render(ui, last_model)
	if key and fields.menu then ui.focus(fields.menu) end
end

-- `keep`: the menu it is in stays open, for ticking several.
local function click(action: string, keep: boolean?)
	return function(ui, ev, node)
		if innermost(ev.target) ~= node.key then return end
		if not keep then set_menu(ui, nil) end
		ui.send(node.key, "action", action)
		-- After a tick with the pointer, typing goes on filtering; with the keyboard the focus stays on the tick.
		if keep and ev.value ~= "enter" and fields.menu then ui.focus(fields.menu) end
	end
end

-- A clickable row claims Enter for everything inside it, so a button there claims its own: the innermost claim wins.
local ENTER = { enter = "press" }
local function press(run)
	return { click = run, shortcut = run }
end

local function span_class(style: string?): string
	return if style and style ~= "" then "s-" .. string.gsub(style, " ", " s-") else ""
end

local function spans(parent, list)
	for i, s in list do
		if s.t ~= "" then kit.el(parent, "s" .. i, "span", { class = span_class(s.s), text = s.t }) end
	end
end

local function glyph(parent, key: string, name: string)
	kit.el(parent, key, "span", { class = "ic", ["aria-hidden"] = "true", icon = ICONS[name] or name })
end

local function children(parent, list)
	for i, child in list or {} do draw(parent, i, child) end
end

local KIND = {}

local function box(kind: string)
	return function(parent, index, p, c)
		local action = p.actions and p.actions.click
		local node = place(parent, index, p, "div", {
			class = kind .. (if p.class then " " .. p.class else ""), ["data-role"] = p.role, title = p.title,
			role = if action then "button" else nil, tabindex = if action then "0" else nil,
			on = if action then press(click(action)) else nil, keys = if action then ENTER else nil,
		})
		children(node, c)
	end
end
KIND.row, KIND.col = box("row"), box("col")

function KIND.text(parent, index, p)
	local list = p.spans or {}
	local only = if #list == 1 then list[1] else nil
	local node = place(parent, index, p, "div", {
		class = "text " .. (if only then span_class(only.s) else "") .. (if p.class then " " .. p.class else ""), ["data-role"] = p.role, title = p.title,
		text = if only then only.t else nil,
	})
	if not only then spans(node, list) end
end

function KIND.icon(parent, index, p)
	kit.el(parent, index, "span", { class = if p.small then "ic" else "ic big", ["aria-hidden"] = "true", icon = ICONS[p.name] or p.name })
end

function KIND.button(parent, index, p)
	local off = p.disabled ~= nil and p.disabled ~= false
	local text = p.text or ""
	local title = if type(p.disabled) == "string" then p.disabled else p.title
	local node = place(parent, index, p, "button", {
		-- `look`: this panel's own, for what `variant` cannot say; Tern refuses a variant it does not know.
		class = "btn v-" .. (p.look or p.variant or "default") .. " z-" .. (p.size or "sm") .. (if text == "" then " sq" else "") .. (if p.on then " on" else "") .. (if p.busy then " busy" else "") .. (if p.tone then " tone-" .. p.tone else ""),
		type = "button", ["data-role"] = p.role, title = title,
		["aria-label"] = if text == "" then title else nil,
		["aria-pressed"] = if p.on ~= nil then tostring(p.on == true) elseif p.check ~= nil then tostring(p.check) else nil,
		["aria-disabled"] = if off then "true" else nil,
		-- A disabled button still swallows the click, so the row around it does not open.
		on = press(if off or not p.actions or not p.actions.click then function() end else click(p.actions.click, p.keep)), keys = ENTER,
	})
	if p.check ~= nil then
		kit.el(node, "box", "span", { class = "check" .. (if p.check then " on" else ""), ["aria-hidden"] = "true", icon = if p.check then "check" else nil })
	elseif p.tick ~= nil then
		if p.tick then glyph(node, "ic", "check") else kit.el(node, "ic", "span", { class = "ic" }) end
	elseif p.icon then
		glyph(node, "ic", p.icon)
	end
	if text ~= "" then kit.el(node, "t", "span", { class = "lbl", text = text }) end
	if p.count then kit.el(node, "n", "span", { class = "count", text = tostring(p.count) }) end
end

-- What a menu with a `search` holds: the items the typed text finds, and buttons that tick or clear all of those at once.
-- Enter ticks them and nothing else. The host hears `<pick>.show`, `.hide` or `.only` with their ids, a line each.
local function pick_list(list, p, c)
	local found, ids = {}, {}
	local q = string.lower(menu_query)
	for _, item in c do
		if string.find(string.lower(item.p.text), q, 1, true) then
			table.insert(found, item)
			table.insert(ids, item.p.id)
		end
	end
	local all = table.concat(ids, "\n")
	local field = kit.el(list, "q", "input", {
		class = "field", type = "text", value = menu_query, placeholder = p.search, ["aria-label"] = p.search, autocomplete = "off", spellcheck = "false",
		["data-role"] = "mise.menu-search",
		on = {
			input = function(ui, ev)
				menu_query = ev.value
				render(ui, last_model)
			end,
			-- The arrows stay in the field: they would move the table behind the menu.
			shortcut = function(ui, ev)
				if ev.value ~= "enter" or #found == 0 then return end
				set_menu(ui, nil)
				ui.send("panel", "action", p.pick .. ".only=" .. all)
			end,
		},
		keys = { enter = "enter", up = "up", down = "down" },
	})
	fields.menu = field.key
	local bulk = kit.el(list, "bulk", "div", { class = "menu-bulk" })
	up[bulk.key] = list.key
	for i, b in { { "Select all", "show" }, { "Select none", "hide" } } do
		KIND.button(bulk, i, {
			key = "bulk:" .. b[2], role = "mise.menu:" .. b[2], text = b[1], variant = "quiet", keep = true,
			disabled = #found == 0, actions = { click = p.pick .. "." .. b[2] .. "=" .. all },
		})
	end
	local items = kit.el(list, "items", "div", { class = "menu-items" })
	up[items.key] = list.key
	children(items, found)
	if #found == 0 then kit.el(items, "none", "div", { class = "menu-none", text = "No match" }) end
end

-- A button that opens a menu of buttons below it. Choosing one, Escape and a press outside close it.
function KIND.menu(parent, index, p, c)
	local node = place(parent, index, p, "span", { class = "menu-root", ["data-role"] = p.role })
	local key = node.key
	local open = open_menu == key
	local text = p.text or ""
	local trigger = kit.el(node, "b", "button", {
		class = "btn v-" .. (p.look or "quiet") .. (if text == "" then " sq" else "") .. (if p.on then " on" else "") .. (if open then " open" else ""), type = "button", title = p.title,
		["aria-label"] = if text == "" then p.title else nil, ["aria-haspopup"] = "menu", ["aria-expanded"] = tostring(open),
		on = press(function(ui) set_menu(ui, if open then nil else key) end), keys = ENTER,
	})
	clickable[trigger.key] = true
	if text ~= "" then kit.el(trigger, "t", "span", { class = "lbl", text = text }) end
	glyph(trigger, "ic", p.icon or "chev")
	if not open then return end
	local list = kit.el(node, "m", "div", {
		class = "menu", role = "menu", layer = { tier = "menu" },
		anchor = { target = trigger.key, side = "below", gap = 4, margin = 8, sizing = "fit" },
		on = { dismiss = function(ui) set_menu(ui, nil) end },
	})
	up[list.key] = key
	clickable[list.key] = true
	if p.search then pick_list(list, p, c) else children(list, c) end
end

function KIND.sep(parent, index)
	kit.el(parent, index, "div", { class = "sep", role = "separator" })
end

function KIND.badge(parent, index, p)
	local action = p.actions and p.actions.click
	place(parent, index, p, if action then "button" else "span", {
		class = "badge tone-" .. (p.tone or "muted"), type = if action then "button" else nil,
		["data-role"] = p.role, title = p.title, text = p.text, on = if action then press(click(action)) else nil, keys = if action then ENTER else nil,
	})
end

function KIND.kv(parent, index, p)
	local node = place(parent, index, p, "div", { class = "kv", ["data-role"] = p.role })
	for i, item in p.items or {} do
		spans(kit.el(node, "k" .. i, "div", { class = "k" }), item.k)
		spans(kit.el(node, "v" .. i, "div", { class = "v" }), item.v)
	end
end

function KIND.progress(parent, index, p)
	local node = place(parent, index, p, "div", { class = "progress", role = "status" })
	kit.el(node, "spin", "span", { class = "spin", ["aria-hidden"] = "true" })
	spans(node, p.label or {})
end

function KIND.code(parent, index, p)
	local node = place(parent, index, p, "div", { class = "code", text = if p.spans then nil else p.text })
	if p.spans then spans(node, p.spans) end
end

function KIND.card(parent, index, p, c)
	local node = place(parent, index, p, "section", { class = "card tone-" .. (p.tone or "none"), ["data-role"] = p.role })
	local head = kit.el(node, "head", "header", { class = "card-head" })
	if p.icon then glyph(head, "ic", p.icon) end
	spans(kit.el(head, "t", "div", { class = "card-title" }), p.head or {})
	if p.meta then spans(kit.el(head, "m", "div", { class = "card-meta" }), p.meta) end
	children(kit.el(node, "body", "div", { class = "card-body" }), c)
end

function KIND.md(parent, index, p)
	local node = place(parent, index, p, "div", { class = "md" })
	embeds[node.key] = p.token
end

-- What each field holds: the text it was last given or that the user typed (`n`: how many edits so far). The host's
-- answer to one keystroke may arrive after the next ones, and must not put the older text back.
local typed = {}
-- Fields this pass gives another text than they hold. Tern skips a value equal to the last one it was sent, even when the
-- user typed since, so these are set twice.
local restated

local function value_of(p): string
	local heard, t = p.n or 0, typed[p.key]
	if t and t.waiting and t.n > heard then return t.text end
	local text = p.text or ""
	if t and t.text ~= text then restated[p.key] = text end
	typed[p.key] = { n = heard, text = text }
	return text
end

local function typing(p)
	return function(ui, ev)
		local t = typed[p.key]
		t.n, t.text, t.waiting = t.n + 1, ev.value, true
		ui.send(p.key, "input:" .. t.n, ev.value)
	end
end

function KIND.input(parent, index, p)
	local holder = parent
	if p.icon then
		holder = kit.place(scope, "box:" .. p.key, parent, "div", { class = "search" })
		up[holder.key] = parent.key
		glyph(holder, "ic", p.icon)
	end
	local node = place(holder, index, p, "input", {
		class = "field", type = "text", value = value_of(p), placeholder = p.placeholder, ["aria-label"] = p.aria or p.placeholder,
		autocomplete = "off", spellcheck = "false",
		on = {
			input = typing(p),
			focus = function(ui) ui.send(p.key, "focus", "") end,
			shortcut = send_key,
		},
		keys = { enter = "enter" },
	})
	fields[p.key] = node.key
end

-- Several lines: Return is a line break, Ctrl or Cmd with it submits the form.
function KIND.editor(parent, index, p)
	local node = place(parent, index, p, "textarea", {
		class = "field area", rows = tostring(p.rows or 3), value = value_of(p), placeholder = p.placeholder, ["aria-label"] = p.aria or p.placeholder,
		spellcheck = "false",
		on = {
			input = typing(p),
			focus = function(ui) ui.send(p.key, "focus", "") end,
			keydown = function(ui, ev) if ev.value == "Enter" and ev.primary then ui.send("panel", "key", "submit") end end,
		},
	})
	fields[p.key] = node.key
end

-- A dialog: `head` names it, the first child is its close button, the last one (`foot`) its actions.
function KIND.overlay(parent, index, p, c)
	local shade = place(parent, index, p, "div", {
		class = "shade", layer = { tier = "modal", trap = "modal" },
		on = { dismiss = function(ui) ui.send("panel", "action", p.actions.close) end, shortcut = send_key },
		keys = { escape = "escape", up = if p.arrows then "up" else nil, down = if p.arrows then "down" else nil },
	})
	local sheet = kit.el(shade, "sheet", "section", { class = "dialog", role = "dialog", ["aria-modal"] = "true", ["aria-label"] = p.head })
	up[sheet.key] = shade.key
	local head = kit.el(sheet, "head", "header", { class = "dialog-head" })
	up[head.key] = sheet.key
	kit.el(head, "t", "h2", { text = p.head })
	local last = if p.foot then #c else #c + 1
	draw(head, 1, c[1])
	local body = kit.el(sheet, "body", "div", { class = "dialog-body" })
	up[body.key] = sheet.key
	for i = 2, last - 1 do draw(body, i, c[i]) end
	if p.foot then draw(sheet, last, c[last]) end
end

draw = function(parent, index: number, node)
	local kind = KIND[node.k]
	if not kind then error("mise panel cannot draw a " .. tostring(node.k) .. " node") end
	kind(parent, index, node.p or {}, node.c)
end

render = function(ui, model)
	last_model = model
	up, clickable, fields, embeds, used, restated = {}, {}, {}, {}, {}, {}
	local keys = {}
	for _, name in model.keys or {} do keys[name] = name end
	view.render(ui, "", nil, function(root)
		local panel = kit.el(root, "panel", "div", {
			class = "dv", tabindex = "-1", keys = keys,
			on = {
				shortcut = send_key,
				-- Return on the panel itself; a focused button or row keeps its own.
				keydown = function(u, ev, node)
					if ev.value == "Enter" and ev.target == node.key then u.send("panel", "key", "enter") end
				end,
			},
		})
		scope = panel
		draw(panel, 1, model.main)
		children(panel, model.layer and model.layer.c)
	end)
	for key, text in restated do
		if fields[key] then
			ui.field(fields[key], text .. " ")
			ui.field(fields[key], text)
		end
	end
	for key, token in embeds do
		if embedded[key] ~= token then ui.embed(key, "native", token) end
	end
	embedded = embeds
	local focus = model.focus
	if focus and focus.n ~= focus_seen then
		focus_seen = focus.n
		local field = fields[focus.key] or "panel"
		if model.popover and not layered then
			layered = true -- the window's focus is elsewhere, and only a new layer may take it
			ui.layer("panel", "popover", { trap = "none", focus = field })
		else
			ui.focus(field)
		end
	end
	if model.cursor ~= cursor_seen then
		cursor_seen = model.cursor
		local key = cursor_seen and ("panel/" .. cursor_seen)
		if key and up[key] then ui.scroll_into_view(key, "nearest") end
	end
end

return {
	mount = render,
	update = render,
	event = function(ui, ev) view.event(ui, ev) end,
}
