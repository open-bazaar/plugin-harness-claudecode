-- Shared value helpers for the Claude Code harness plugin, handling bcn.json.null cleanly.
local bcn = require "bcn"

local values = {}

-- EMPTY is a shared read-only empty table for defaulting missing objects without
-- allocating. Never write into it.
values.EMPTY = {}

function values.is_null(v)
	return v == nil or v == bcn.json.null
end

function values.opt(v)
	if v == nil or v == bcn.json.null then
		return nil
	end
	return v
end

function values.is_string(v)
	return type(v) == "string"
end

function values.nonempty_string(v)
	if type(v) == "string" and v ~= "" then
		return v
	end
	return nil
end

function values.is_bool(v)
	return type(v) == "boolean"
end

function values.is_table(v)
	return type(v) == "table"
end

function values.is_int(v)
	return type(v) == "number" and math.type(v) == "integer"
end

function values.is_number(v)
	return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local ARRAY_MT = getmetatable(bcn.json.array())

function values.is_array(v)
	if type(v) ~= "table" then
		return false
	end
	if getmetatable(v) == ARRAY_MT then
		return true
	end
	local max_i, count = 0, 0
	for k in pairs(v) do
		count = count + 1
		if type(k) == "number" and math.type(k) == "integer" and k >= 1 then
			if k > max_i then
				max_i = k
			end
		else
			return false
		end
	end
	if count > 0 then
		return max_i == count
	end
	return getmetatable(v) ~= nil
end

local function is_space(b)
	return b == 32 or (b >= 9 and b <= 13)
end

function values.strip(s)
	if type(s) ~= "string" then
		return ""
	end
	local i, j = 1, #s
	while i <= j and is_space(s:byte(i)) do
		i = i + 1
	end
	while j >= i and is_space(s:byte(j)) do
		j = j - 1
	end
	if i == 1 and j == #s then
		return s
	end
	return s:sub(i, j)
end

function values.starts_with(s, prefix)
	return type(s) == "string" and s:find(prefix, 1, true) == 1
end

function values.copy_shallow(t)
	local out = {}
	if t ~= nil then
		for k, v in pairs(t) do
			out[k] = v
		end
	end
	return out
end

-- strip_nulls removes nil / bcn.json.null entries recursively, mirroring Pydantic's
-- model_dump(mode="json", exclude_none=True). Copy-on-write: clean immutable tables
-- are returned as-is without allocating replacement trees.
function values.strip_nulls(v)
	if v == nil or v == bcn.json.null then
		return nil
	end
	if type(v) ~= "table" then
		return v
	end
	local mt = getmetatable(v)
	if mt == ARRAY_MT then
		local n = #v
		if n == 0 then
			return v
		end
		local arr = nil
		for i = 1, n do
			local orig = v[i]
			local item = values.strip_nulls(orig)
			if arr ~= nil then
				if item ~= nil then
					arr[#arr + 1] = item
				end
			elseif item ~= orig then
				arr = table.create(n, 0)
				for j = 1, i - 1 do
					arr[j] = v[j]
				end
				if item ~= nil then
					arr[#arr + 1] = item
				end
			end
		end
		if arr ~= nil then
			return bcn.json.array(arr)
		end
		return v
	end
	local max_i, count, is_seq = 0, 0, true
	for k in pairs(v) do
		count = count + 1
		if type(k) == "number" and math.type(k) == "integer" and k >= 1 then
			if k > max_i then
				max_i = k
			end
		else
			is_seq = false
		end
	end
	if is_seq and count > 0 and max_i == count then
		local arr = table.create(count, 0)
		for i = 1, count do
			local item = values.strip_nulls(v[i])
			if item ~= nil then
				arr[#arr + 1] = item
			end
		end
		return bcn.json.array(arr)
	end
	if count == 0 and mt ~= nil then
		return bcn.json.array({})
	end
	local out = nil
	for k, val in pairs(v) do
		local cleaned = values.strip_nulls(val)
		if out ~= nil then
			if cleaned ~= nil then
				out[k] = cleaned
			end
		elseif cleaned ~= val then
			out = {}
			for pk, pv in pairs(v) do
				if pk == k then
					break
				end
				out[pk] = pv
			end
			if cleaned ~= nil then
				out[k] = cleaned
			end
		end
	end
	return out or v
end

function values.clamp_timeout_ms(timeout_ms, default_ms)
	local ms = tonumber(timeout_ms)
	if ms == nil or ms ~= ms or ms == math.huge then
		ms = default_ms or 600000
	end
	if ms < 0 then
		ms = 0
	end
	local max_ms = bcn.timer_max_delay_ms or 3600000
	if ms > max_ms then
		ms = max_ms
	end
	return math.floor(ms)
end

-- truncate_chars truncates s to max_chars Unicode codepoints, appending suffix
-- ("…") when truncated.
function values.truncate_chars(s, max_chars, suffix)
	if type(s) ~= "string" or max_chars <= 0 then
		return ""
	end
	local ok, len = pcall(utf8.len, s)
	if not ok or len == nil then
		if #s <= max_chars then
			return s
		end
		return s:sub(1, max_chars - 1) .. (suffix or "…")
	end
	if len <= max_chars then
		return s
	end
	local cut = utf8.offset(s, max_chars)
	if cut == nil then
		return s
	end
	return s:sub(1, cut - 1) .. (suffix or "…")
end

return values
