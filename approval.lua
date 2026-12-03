-- Translate Claude Code can_use_tool control requests through the public approval contract.
local bcn = require "bcn"
local errors = require "errors"
local values = require "values"

local approval = {}

local MAX_APPROVAL_DETAIL <const> = 4000
local REASON_FIELDS = { "description", "title", "display_name", "decision_reason" }

local function build_details(req, tool_input)
	local reasons = {}
	local seen = {}
	for i = 1, #REASON_FIELDS do
		local val = values.opt(req[REASON_FIELDS[i]])
		if values.is_string(val) then
			local trimmed = bcn.text.trim(val)
			if trimmed ~= "" and not seen[trimmed] then
				seen[trimmed] = true
				reasons[#reasons + 1] = trimmed
			end
		end
	end
	local encoded_ok, encoded_input = pcall(bcn.json.encode, tool_input)
	if not encoded_ok or type(encoded_input) ~= "string" then
		encoded_input = ""
	end
	local details = {}
	if #reasons > 0 then
		details.reason = table.concat(reasons, "\n")
	end
	local tool_name = values.opt(req.tool_name)
	if values.is_string(tool_name) and tool_name ~= "" then
		details.tool_name = tool_name
	end
	if encoded_input ~= "" then
		details.tool_input = values.truncate_chars(encoded_input, MAX_APPROVAL_DETAIL, "…")
	end
	return details
end

function approval.parse_request(message, session_id, turn_id)
	if not values.is_table(message) or values.opt(message.type) ~= "control_request" then
		error(errors.protocol("message is not a control request"), 0)
	end
	local control_request_id = values.nonempty_string(values.opt(message.request_id))
	if control_request_id == nil then
		error(errors.protocol("permission control request requires a request_id"), 0)
	end
	local req = values.opt(message.request)
	if not values.is_table(req) or values.opt(req.subtype) ~= "can_use_tool" then
		error(errors.protocol("unsupported Claude control request subtype"), 0)
	end
	local tool_use_id = values.nonempty_string(values.opt(req.tool_use_id))
	if tool_use_id == nil then
		error(errors.protocol("permission request requires a tool_use_id"), 0)
	end
	local tool_name = values.nonempty_string(values.opt(req.tool_name))
	if tool_name == nil then
		error(errors.protocol("permission request requires a tool_name"), 0)
	end
	local tool_input = values.opt(req.input)
	if not values.is_table(tool_input) or bcn.json.is_array(tool_input) then
		error(errors.protocol("permission request input must be an object"), 0)
	end
	return {
		control_request_id = control_request_id,
		tool_name = tool_name,
		tool_input = tool_input,
		request = {
			request_id = tool_use_id,
			session_id = session_id,
			action = tool_name,
			created_at_ms = bcn.now(),
			turn_id = turn_id,
			details = build_details(req, tool_input),
			allowed_scopes = bcn.json.array({ "once" }),
		},
	}
end

function approval.build_response(envelope, result)
	if not values.is_table(result) or values.opt(result.request_id) ~= envelope.request.request_id then
		error("approval result request id does not match tool use", 0)
	end
	if values.opt(result.decision) == "approved" then
		return {
			behavior = "allow",
			updatedInput = values.copy_shallow(envelope.tool_input),
		}
	end
	local reason = values.nonempty_string(values.opt(result.reason))
	return {
		behavior = "deny",
		message = reason or "Permission denied by the user.",
	}
end

return approval
