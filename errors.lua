-- Structured Claude Code error types and HarnessFailure classification.
local errors = {}

local error_mt = {
	__tostring = function(e)
		return e.message or e.kind or "Claude Code error"
	end,
}

local function make(kind, message, code, is_transport, is_protocol)
	return setmetatable({
		kind = kind,
		message = tostring(message or kind),
		code = code,
		is_transport = is_transport == true,
		is_protocol = is_protocol == true,
	}, error_mt)
end

function errors.transport(message, code)
	return make("ClaudeTransportError", message or "Claude CLI transport failed", code, true, false)
end

function errors.protocol(message)
	return make("ClaudeProtocolError", message or "Claude protocol error", nil, true, true)
end

function errors.control(message)
	return make("ClaudeControlError", message or "Claude control request failed", nil, true, true)
end

function errors.not_running(message)
	return make("ClaudeProcessNotRunning", message or "Claude CLI process is not running", nil, true, false)
end

function errors.exited(returncode, stderr_tail, result_error_tail)
	local msg = "Claude CLI exited with code " .. tostring(returncode)
	if type(stderr_tail) == "table" and #stderr_tail > 0 then
		msg = msg .. ": " .. tostring(stderr_tail[#stderr_tail])
	elseif type(result_error_tail) == "table" and #result_error_tail > 0 then
		msg = msg .. ": " .. tostring(result_error_tail[#result_error_tail])
	end
	local e = make("ClaudeProcessExited", msg, returncode, true, false)
	e.returncode = returncode
	e.stderr_tail = stderr_tail
	e.result_error_tail = result_error_tail
	return e
end

function errors.timeout(message)
	return make("TimeoutError", message or "Claude request timed out", nil, false, false)
end

function errors.unavailable(message, code)
	return make("FileNotFoundError", message or "Claude executable not found: claude", code, false, false)
end

function errors.is(err, kind)
	return type(err) == "table" and err.kind == kind
end

function errors.is_transport(err)
	return type(err) == "table" and err.is_transport == true
end

function errors.is_protocol(err)
	return type(err) == "table" and err.is_protocol == true
end

function errors.io_code(err)
	if type(err) == "table" and type(err.code) == "string" and err.code ~= "" then
		return err.code
	end
	return nil
end

function errors.message(err)
	if type(err) == "table" and type(err.message) == "string" and err.message ~= "" then
		return err.message
	end
	local s = tostring(err)
	return s ~= "" and s or "Claude Code error"
end

function errors.failure(err, needs_reconciliation)
	local reason = "execution"
	local code = nil
	local message = errors.message(err)
	if type(err) == "table" then
		if err.kind == "ClaudeControlError" then
			reason = "execution"
		elseif err.is_protocol then
			reason = "protocol"
		elseif err.kind == "TimeoutError" then
			reason = "timeout"
		elseif err.is_transport then
			reason = "connection_lost"
			if err.kind == "ClaudeProcessExited" then
				code = err.returncode
			end
		elseif err.kind == "FileNotFoundError" then
			reason = "unavailable"
			code = err.code
		end
	end
	return {
		reason = reason,
		message = message,
		needs_reconciliation = (needs_reconciliation == true)
			and (reason == "timeout" or reason == "connection_lost"),
		code = code,
	}
end

return errors
