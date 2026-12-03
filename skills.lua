-- Project native Claude Code initialize commands as workspace/personal/system skills.
local bcn = require "bcn"
local values = require "values"

local skills = {}

local function strip_source_tag(description)
	local s = description:find("%s*%(project%)%s*$")
	if s ~= nil then
		return description:sub(1, s - 1), "workspace"
	end
	s = description:find("%s*%(user%)%s*$")
	if s ~= nil then
		return description:sub(1, s - 1), "personal"
	end
	return description, "system"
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
