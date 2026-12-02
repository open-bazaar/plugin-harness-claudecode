-- Claude Code stream-json protocol validation, argument building, and version checking.
local bcn = require "bcn"
local process = require "bcn.process"
local errors = require "errors"
local values = require "values"

local protocol = {}

protocol.MAX_JSONL_BYTES = 1024 * 1024
protocol.MINIMUM_VERSION = { 2, 1, 239 }

local RESULT_REQUIRED = {
	"subtype",
	"duration_ms",
	"duration_api_ms",
	"is_error",
	"num_turns",
	"session_id",
}

function protocol.validate_envelope(value)
	if not values.is_table(value) then
		error(errors.protocol("Claude envelope must be an object"), 0)
	end
	local kind = values.opt(value.type)
	if not values.is_string(kind) or kind == "" then
		error(errors.protocol("Claude envelope requires a type"), 0)
	end
	if kind == "control_response" then
		local response = values.opt(value.response)
		if not values.is_table(response) then
			error(errors.protocol("control response requires a response object"), 0)
		end
		if not values.is_string(values.opt(response.request_id)) then
			error(errors.protocol("control response requires a request_id"), 0)
		end
	elseif kind == "control_request" then
		if not values.is_string(values.opt(value.request_id)) then
			error(errors.protocol("control request requires a request_id"), 0)
		end
		local req = values.opt(value.request)
		if not values.is_table(req) or not values.is_string(values.opt(req.subtype)) then
			error(errors.protocol("control request requires a subtype"), 0)
		end
	elseif kind == "assistant" then
		if not values.is_table(values.opt(value.message)) then
			error(errors.protocol("assistant envelope requires a message"), 0)
		end
	elseif kind == "result" then
		for i = 1, #RESULT_REQUIRED do
			local field_name = RESULT_REQUIRED[i]
			if value[field_name] == nil then
				error(errors.protocol("result envelope requires " .. field_name), 0)
			end
		end
	elseif kind == "stream_event" then
		if not values.is_table(values.opt(value.event)) then
			error(errors.protocol("stream event requires an event object"), 0)
		end
	elseif kind == "system" then
		if not values.is_string(values.opt(value.subtype)) then
			error(errors.protocol("system envelope requires a subtype"), 0)
		end
	elseif kind == "user" then
		if not values.is_table(values.opt(value.message)) then
			error(errors.protocol("user envelope requires a message"), 0)
		end
	end
	return value
end

function protocol.parse_control_response(envelope)
	local msg = protocol.validate_envelope(envelope)
	if msg.type ~= "control_response" then
		error(errors.protocol("expected a control response"), 0)
	end
	local response = msg.response
	if values.opt(response.subtype) == "error" then
		local err_msg = values.opt(response.error)
		error(errors.control(err_msg ~= nil and tostring(err_msg) or "Claude control request failed"), 0)
	end
	return response
end

function protocol.decode_stdout_line(line)
	if type(line) ~= "string" then
		return nil
	end
	if #line + 1 > protocol.MAX_JSONL_BYTES then
		error(errors.protocol("stdout JSONL item exceeds 1 MiB"), 0)
	end
	local text = values.strip(line)
	if text == "" or text:byte(1) ~= 123 then -- '{'
		return nil
	end
	local ok, payload = pcall(bcn.json.decode, text)
	if not ok then
		error(errors.protocol("stdout contains invalid JSONL"), 0)
	end
	if not values.is_table(payload) or values.is_array(payload) then
		error(errors.protocol("stdout JSONL item must be an object"), 0)
	end
	return protocol.validate_envelope(payload)
end

function protocol.build_arguments(opts)
	local has_sid = opts.session_id ~= nil
	local has_resume = opts.resume ~= nil
	if has_sid == has_resume then
		error("exactly one of session_id or resume is required", 0)
	end
	local args = {
		"--output-format",
		"stream-json",
		"--verbose",
		"--append-system-prompt",
		opts.system_prompt or "",
	}
	if opts.model ~= nil then
		args[#args + 1] = "--model"
		args[#args + 1] = opts.model
	end
	args[#args + 1] = "--permission-prompt-tool"
	args[#args + 1] = "stdio"
	args[#args + 1] = "--permission-mode"
	args[#args + 1] = opts.permission_mode or "default"
	args[#args + 1] = "--disallowedTools"
	args[#args + 1] = "AskUserQuestion"
	if has_sid then
		args[#args + 1] = "--session-id=" .. opts.session_id
	else
		args[#args + 1] = "--resume=" .. opts.resume
	end
	args[#args + 1] = "--settings"
	args[#args + 1] = opts.settings
	args[#args + 1] = "--include-partial-messages"
	if opts.effort ~= nil then
		args[#args + 1] = "--effort"
		args[#args + 1] = opts.effort
	end
	args[#args + 1] = "--input-format"
	args[#args + 1] = "stream-json"
	return args
end

local function is_digit(b)
	return b ~= nil and b >= 48 and b <= 57
end

-- parse_version extracts the first standalone X.Y.Z semver tuple from text.
function protocol.parse_version(text)
	if type(text) ~= "string" then
		return nil
	end
	local pos = 1
	while true do
		local s, e, a, b, c = text:find("(%d+)%.(%d+)%.(%d+)", pos)
		if s == nil then
			return nil
		end
		local before = s > 1 and text:byte(s - 1) or nil
		local after = e < #text and text:byte(e + 1) or nil
		if not is_digit(before) and not is_digit(after) then
			return { tonumber(a), tonumber(b), tonumber(c) }
		end
		pos = e + 1
	end
end

function protocol.version_lt(a, b)
	if a[1] ~= b[1] then
		return a[1] < b[1]
	end
	if a[2] ~= b[2] then
		return a[2] < b[2]
	end
	return a[3] < b[3]
end

function protocol.format_version(parts)
	return string.format("%d.%d.%d", parts[1], parts[2], parts[3])
end

function protocol.check_version(workspace, env, timeout_ms)
	local ok, proc = pcall(process.spawn, {
		command = "claude",
		args = { "--version" },
		dir = workspace,
		env = env or values.EMPTY,
	})
	if not ok then
		error(errors.unavailable(errors.message(proc), errors.io_code(proc)), 0)
	end
	local stdout_parts, stderr_parts = {}, {}
	local out_done, err_done, exit_done = false, false, false
	local exit_code = nil
	local co = coroutine.running()
	local waiting = false
	local function wake()
		if waiting and out_done and err_done and exit_done then
			waiting = false
			bcn.wakeup(co)
		end
	end
	bcn.fork(function()
		pcall(function()
			while true do
				local line = proc:read_line()
				if line == nil then
					break
				end
				stdout_parts[#stdout_parts + 1] = line
			end
		end)
		out_done = true
		wake()
	end)
	bcn.fork(function()
		pcall(function()
			while true do
				local line = proc:read_error_line()
				if line == nil then
					break
				end
				stderr_parts[#stderr_parts + 1] = line
			end
		end)
		err_done = true
		wake()
	end)
	bcn.fork(function()
		local wok, code = pcall(proc.wait, proc)
		exit_code = wok and code or -1
		exit_done = true
		wake()
	end)
	local timed_out = false
	local budget = values.clamp_timeout_ms(timeout_ms, 60000)
	local handle = bcn.timeout(budget, function()
		if waiting then
			timed_out = true
			waiting = false
			pcall(proc.kill, proc)
			bcn.wakeup(co)
		end
	end)
	if not (out_done and err_done and exit_done) then
		waiting = true
		bcn.wait(co)
		waiting = false
	end
	handle.cancel()
	if timed_out then
		pcall(proc.kill, proc)
		error(errors.timeout("claude --version timed out"), 0)
	end
	local text = values.strip(table.concat(stdout_parts))
	local parsed = protocol.parse_version(text)
	if exit_code ~= 0 or parsed == nil then
		local stderr_text = values.strip(table.concat(stderr_parts))
		local detail = stderr_text ~= "" and stderr_text or text
		error(errors.protocol("cannot determine Claude Code version: " .. detail), 0)
	end
	if protocol.version_lt(parsed, protocol.MINIMUM_VERSION) then
		error(errors.protocol("Claude Code " .. text .. " is below required version 2.1.239"), 0)
	end
	return parsed, protocol.format_version(parsed)
end

return protocol
