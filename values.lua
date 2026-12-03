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
	local len = utf8.len(s)
	if len == nil then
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
