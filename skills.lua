-- Project native Claude Code initialize commands as workspace/personal/system skills.
local bcn = require "bcn"
local values = require "values"

local skills = {}

local function strip_source_tag(description)
	-- Prepend a non-space sentinel so bcn.text.trim trims only trailing Unicode whitespace.
	local trimmed = bcn.text.trim("x" .. description)
	local tag_len, source
	if #trimmed >= 10 and trimmed:sub(-9) == "(project)" then
		tag_len, source = 9, "workspace"
	elseif #trimmed >= 7 and trimmed:sub(-6) == "(user)" then
		tag_len, source = 6, "personal"
	else
		return description, "system"
	end
	local cleaned = bcn.text.trim(trimmed:sub(1, #trimmed - tag_len))
	return cleaned:sub(2), source
end

function skills.read(answer)
	local out = {}
	if not values.is_table(answer) then
		return bcn.json.array(out)
	end
	local resp = values.opt(answer.response)
	local commands = values.is_table(resp) and values.opt(resp.commands) or nil
	if not values.is_table(commands) then
		return bcn.json.array(out)
	end
	for _, cmd in ipairs(commands) do
		if values.is_table(cmd) and values.opt(cmd.builtin) ~= true then
			local name = values.opt(cmd.name)
			local description = values.opt(cmd.description)
			if values.is_string(name) and values.is_string(description) then
				local cleaned, src = strip_source_tag(description)
				out[#out + 1] = {
					name = name,
					description = cleaned,
					source = src,
				}
			end
		end
	end
	return bcn.json.array(out)
end

return skills
