--!nonstrict
-- Moments: items sorted by date, split where nothing happened for a while. The gap that starts a new group grows with
-- age, so recent work splits by hours and old work by weeks. Ported from ginga's date-groups.ts. Pure; times in seconds.
local Moments = {}

local HOUR, DAY = 3600, 86400
local LARGE, DEPTH = 20, 2 -- a group above LARGE items is split at its widest gap, at most DEPTH times

local function limit(age: number): number
	local days = math.max(0, age) / DAY
	return math.clamp(2 * HOUR * (1 + days) ^ 0.85, 2 * HOUR, 30 * DAY)
end

local function day_of(t: number)
	local d = os.date("*t", t)
	return os.time({ year = d.year, month = d.month, day = d.day, hour = 12 }), d
end

local function short(t: number, year: boolean): string
	local d = os.date("*t", t)
	return os.date("%b", t) .. " " .. tostring(d.day) .. (if year then ", " .. tostring(d.year) else "")
end

local function part_of_day(hour: number): string
	return if hour < 5 then "early morning" elseif hour < 12 then "morning" elseif hour < 18 then "afternoon"
		elseif hour < 22 then "evening" else "night"
end

-- "Today, afternoon", "Dec 9", "Dec 2 – 4", "Oct – Nov 2025": the year only when it is not the current one.
function Moments.label(old: number, new: number, now: number): string
	local first, a = day_of(old)
	local last, b = day_of(new)
	local today, c = day_of(now)
	local other_year = a.year ~= c.year or b.year ~= c.year
	if first == last then
		local days = math.floor((today - last) / DAY + 0.5)
		local base = if days <= 0 then "Today" elseif days == 1 then "Yesterday" else short(new, other_year)
		if new - old > 4 * HOUR or days > 14 then return base end
		return base .. ", " .. part_of_day(os.date("*t", math.floor((old + new) / 2)).hour)
	end
	if last == today and today - first < 1.5 * DAY then return "Yesterday and today" end
	if new - old <= 35 * DAY then
		if a.year ~= b.year then return short(old, true) .. " – " .. short(new, true) end
		local tail = if a.month == b.month then tostring(b.day) else short(new, false)
		return short(old, false) .. " – " .. tail .. (if other_year then ", " .. tostring(b.year) else "")
	end
	return os.date("%b", old) .. (if a.year ~= b.year then " " .. tostring(a.year) else "") .. " – " .. os.date("%b", new)
		.. (if other_year then " " .. tostring(b.year) else "")
end

local function split(group, date, now: number, depth: number, out)
	local at, widest = nil, 0
	if #group > LARGE and depth < DEPTH then
		for i = 2, #group do
			local gap = date[group[i - 1]] - date[group[i]]
			if gap > widest then at, widest = i, gap end
		end
	end
	if not at or widest < limit(now - date[group[1]]) / 2 then
		table.insert(out, group)
		return
	end
	split(table.move(group, 1, at - 1, 1, {}), date, now, depth + 1, out)
	split(table.move(group, at, #group, 1, {}), date, now, depth + 1, out)
end

-- The heading of every item. `sorted` is newest first and `date[item]` its time; items without one come last.
function Moments.headings(sorted: { any }, date: { [any]: number }, now: number): { [any]: string }
	local groups, out = {}, {}
	for _, item in sorted do
		local group = groups[#groups]
		local previous = group and group[#group]
		if not date[item] then
			out[item] = "Older"
		elseif previous and date[previous] - date[item] <= limit(now - date[previous]) then
			table.insert(group, item)
		else
			table.insert(groups, { item })
		end
	end
	local final = {}
	for _, group in groups do split(group, date, now, 0, final) end
	for _, group in final do
		local text = Moments.label(date[group[#group]], date[group[1]], now)
		for _, item in group do out[item] = text end
	end
	return out
end

return Moments
