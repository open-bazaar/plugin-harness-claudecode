-- Own a Claude Code stream-json CLI process, correlate controls, and route
-- persistent-session provider turns and provider-wake cycles.
local bcn = require "bcn"
local process = require "bcn.process"
local errors = require "errors"
local protocol = require "protocol"
local values = require "values"

local client_mod = {}

local EMPTY = values.EMPTY
local STDERR_TAIL_LIMIT <const> = 64

local PROVIDER_CYCLE_TRANSITIONS = {
	IDLE = {
		FOREGROUND_OPENED = "FOREGROUND",
		FOREGROUND_CLOSED = "IDLE",
		PROVIDER_WAKE_STARTED = "PROVIDER_WAKE",
		PROVIDER_WAKE_FINISHED = "IDLE",
	},
	FOREGROUND = {
		FOREGROUND_CLOSED = "IDLE",
		PROVIDER_WAKE_STARTED = "PROVIDER_WAKE_ADOPTED",
		PROVIDER_WAKE_FINISHED = "FOREGROUND",
	},
	PROVIDER_WAKE = {
		FOREGROUND_OPENED = "PROVIDER_WAKE_ADOPTED",
		FOREGROUND_CLOSED = "PROVIDER_WAKE",
		PROVIDER_WAKE_STARTED = "PROVIDER_WAKE",
		PROVIDER_WAKE_FINISHED = "IDLE",
	},
	PROVIDER_WAKE_ADOPTED = {
		FOREGROUND_CLOSED = "PROVIDER_WAKE",
		PROVIDER_WAKE_STARTED = "PROVIDER_WAKE_ADOPTED",
		PROVIDER_WAKE_FINISHED = "FOREGROUND",
	},
}

local SETTLED_LIFECYCLE = {
	completed = true,
	cancelled = true,
	discarded = true,
	refused = true,
}

local ProviderCycle = {}
ProviderCycle.__index = ProviderCycle

local function new_provider_cycle()
	return setmetatable({ state = "IDLE" }, ProviderCycle)
end

function ProviderCycle:provider_wake_active()
	return self.state == "PROVIDER_WAKE" or self.state == "PROVIDER_WAKE_ADOPTED"
end

function ProviderCycle:provider_wake_adopted()
	return self.state == "PROVIDER_WAKE_ADOPTED"
end

function ProviderCycle:transition(event)
	local row = PROVIDER_CYCLE_TRANSITIONS[self.state]
	local next_state = row and row[event] or nil
	if next_state == nil then
		error("invalid Claude provider-cycle transition: " .. tostring(self.state) .. " + " .. tostring(event), 0)
	end
	self.state = next_state
end

function ProviderCycle:foreground_opened()
	self:transition("FOREGROUND_OPENED")
	return self:provider_wake_adopted()
end

function ProviderCycle:foreground_closed()
	self:transition("FOREGROUND_CLOSED")
end

function ProviderCycle:provider_wake_started()
	self:transition("PROVIDER_WAKE_STARTED")
end

function ProviderCycle:provider_wake_finished()
	self:transition("PROVIDER_WAKE_FINISHED")
end

-- EventQueue buffers routed business envelopes or terminal errors for one foreground turn.
local EventQueue = {}
EventQueue.__index = EventQueue

local function new_event_queue()
	return setmetatable({
		head = 1,
		tail = 0,
		waiter = nil,
	}, EventQueue)
end

function EventQueue:push(item)
	local tail = self.tail + 1
	self.tail = tail
	self[tail] = item
	local w = self.waiter
	if w ~= nil and w.waiting then
		w.waiting = false
		self.waiter = nil
		bcn.wakeup(w.co)
	end
end

function EventQueue:wake()
	local w = self.waiter
	if w ~= nil and w.waiting then
		w.waiting = false
		self.waiter = nil
		bcn.wakeup(w.co)
	end
end

function EventQueue:pop_wait(stop_fn, state)
	while true do
		if stop_fn ~= nil and stop_fn() then
			return nil
		end
		if self.head <= self.tail then
			local head = self.head
			local item = self[head]
			self[head] = nil
			if head == self.tail then
				self.head, self.tail = 1, 0
			else
				self.head = head + 1
			end
			return item
		end
		if state == nil then
			state = {}
		end
		state.co = coroutine.running()
		state.waiting = true
		self.waiter = state
		if state.waiting and self.head > self.tail and not (stop_fn ~= nil and stop_fn()) then
			bcn.wait(state.co)
		end
		if self.waiter == state then
			self.waiter = nil
		end
		state.waiting = false
	end
end

local function user_envelope(text, message_id)
	return {
		type = "user",
		session_id = "default",
		message = { role = "user", content = text },
		parent_tool_use_id = bcn.json.null,
		origin = { kind = "human" },
		uuid = message_id,
	}
end

local function origin_kind(envelope)
	local origin = values.opt(envelope.origin)
	if not values.is_table(origin) then
		return nil
	end
	return values.nonempty_string(values.opt(origin.kind))
end

local function append_tail(buf, item, limit)
	if #buf >= limit then
		table.remove(buf, 1)
	end
	buf[#buf + 1] = item
end

local Client = {}
Client.__index = Client

function client_mod.start(opts)
	local ok, proc = pcall(process.spawn, {
		command = "claude",
		args = opts.args or EMPTY,
		dir = opts.dir,
		env = opts.env or EMPTY,
		trim_newline = true,
	})
	if not ok then
		error(errors.unavailable(errors.message(proc), errors.io_code(proc)), 0)
	end
	local self = setmetatable({
		proc = proc,
		timeout_ms = values.clamp_timeout_ms(opts.timeout_ms, 60000),
		source = opts.source,
		pending = {}, -- request_id -> waiter
		inflight_requests = {}, -- request_id -> { cancelled = bool }
		write_queue = bcn.newqueue(),
		route_queue = bcn.newqueue(),
		turn_inbox = nil,
		message_sequence = 0,
		provider_cycle = new_provider_cycle(),
		message_observer = nil,
		control_request_handler = nil,
		request_counter = 0,
		stderr_tail = {},
		result_error_tail = {},
		fatal_error = nil,
		exit_code = nil,
		exited = false,
		exit_waiters = {},
		reader_done = false,
		errors_done = false,
		io_waiters = {},
		closed = false,
		close_started = false,
		close_done = false,
		close_waiters = {},
	}, Client)

	bcn.fork(function()
		self:read_loop()
	end)
	bcn.fork(function()
		self:read_errors_loop()
	end)
	bcn.fork(function()
		self:watch_loop()
	end)
	return self
end

function Client:is_running()
	return not self.closed and not self.exited and not self.reader_done and self.exit_code == nil and self.fatal_error == nil
end

function Client:provider_wake_active()
	return self.provider_cycle:provider_wake_active()
end

function Client:has_foreground_turn()
	return self.turn_inbox ~= nil
end

function Client:set_message_observer(observer)
	self.message_observer = observer
end

function Client:set_control_request_handler(handler)
	self.control_request_handler = handler
end

function Client:clear_control_request_handler(handler)
	if self.control_request_handler ~= handler then
		return
	end
	self.control_request_handler = nil
	for _, state in pairs(self.inflight_requests) do
		state.cancelled = true
	end
	self.inflight_requests = {}
end

function Client:next_request_id()
	self.request_counter = self.request_counter + 1
	return "req_" .. tostring(self.request_counter) .. "_" .. bcn.random_token(6)
end

function Client:wake_io_waiters()
	if self.reader_done and self.errors_done and #self.io_waiters > 0 then
		local waiters = self.io_waiters
		self.io_waiters = {}
		for i = 1, #waiters do
			bcn.wakeup(waiters[i])
		end
	end
end

function Client:publish_failure(err)
	local inbox = self.turn_inbox
	if inbox ~= nil then
		inbox.queue:push({ __transport_error = err })
	end
end

function Client:fail_pending(err)
	local pending = self.pending
	self.pending = {}
	for _, waiter in pairs(pending) do
		if not waiter.done then
			waiter.done = true
			waiter.ok = false
			waiter.err = err
			if waiter.waiting then
				waiter.waiting = false
				bcn.wakeup(waiter.co)
			end
		end
	end
end

function Client:fail(err)
	if self.fatal_error == nil then
		self.fatal_error = err
	end
	self:fail_pending(err)
	self:publish_failure(err)
end

local function write_line_locked(self, data)
	if self.fatal_error ~= nil and not errors.is(self.fatal_error, "ClaudeProcessExited") then
		error(self.fatal_error, 0)
	end
	if self.closed or self.exited or self.reader_done or self.exit_code ~= nil then
		error(errors.not_running(), 0)
	end
	if self.fatal_error ~= nil then
		error(self.fatal_error, 0)
	end
	local ok = pcall(self.proc.write, self.proc, data .. "\n")
	if ok then
		if self.source ~= nil then
			self.source:publish(data, "sent")
		end
		return
	end
	error(errors.exited(self.exit_code, self.stderr_tail, self.result_error_tail), 0)
end

function Client:send(envelope)
	protocol.validate_envelope(envelope)
	local data = bcn.json.encode(envelope)
	if #data + 1 > protocol.MAX_JSONL_BYTES then
		error(errors.protocol("outgoing JSONL item exceeds 1 MiB"), 0)
	end
	return self.write_queue(write_line_locked, self, data)
end

function Client:initialize(timeout_ms)
	return self:control({ subtype = "initialize", hooks = bcn.json.null }, timeout_ms)
end

function Client:control(request, timeout_ms)
	local subtype = values.is_table(request) and values.nonempty_string(values.opt(request.subtype)) or nil
	if subtype == nil then
		error(errors.protocol("control request requires a subtype"), 0)
	end
	local request_id = self:next_request_id()
	local waiter = {
		co = coroutine.running(),
		waiting = false,
		done = false,
		ok = false,
		value = nil,
		err = nil,
	}
	self.pending[request_id] = waiter
	local write_ok, write_err = pcall(self.send, self, {
		type = "control_request",
		request_id = request_id,
		request = request,
	})
	if not write_ok then
		if self.pending[request_id] == waiter then
			self.pending[request_id] = nil
		end
		error(write_err, 0)
	end
	if not waiter.done then
		local budget = values.clamp_timeout_ms(timeout_ms, self.timeout_ms)
		waiter.waiting = true
		bcn.sleep(budget, waiter.co)
		waiter.waiting = false
		if not waiter.done then
			waiter.done = true
			waiter.ok = false
			waiter.err = errors.timeout("Claude control request timed out: " .. subtype)
		end
	end
	if self.pending[request_id] == waiter then
		self.pending[request_id] = nil
	end
	if not waiter.ok then
		error(waiter.err, 0)
	end
	return protocol.parse_control_response(waiter.value)
end

local function open_turn_locked(self, inbox, text)
	if self.turn_inbox ~= nil then
		error("Claude client already has a foreground turn", 0)
	end
	inbox.minimum_sequence = self.message_sequence + 1
	self.turn_inbox = inbox
	inbox.adopted_provider_wake = self.provider_cycle:foreground_opened()
	local message_id = bcn.uuid.v7()
	inbox.pending_human_messages[message_id] = true
	inbox.pending_count = inbox.pending_count + 1
	local send_ok, send_err = pcall(self.send, self, user_envelope(text, message_id))
	if not send_ok then
		inbox.pending_human_messages[message_id] = nil
		inbox.pending_count = inbox.pending_count - 1
		error(send_err, 0)
	end
end

function Client:open_turn(text)
	local inbox = {
		minimum_sequence = self.message_sequence + 1,
		adopted_provider_wake = false,
		pending_human_messages = {},
		pending_count = 0,
		accepting_input = true,
		result = nil,
		queue = new_event_queue(),
	}
	local ok, err = pcall(self.route_queue, open_turn_locked, self, inbox, text)
	if not ok then
		return inbox, err
	end
	return inbox, nil
end

local function close_turn_locked(self, inbox)
	if self.turn_inbox == inbox then
		self.turn_inbox = nil
		self.provider_cycle:foreground_closed()
	end
end

function Client:close_turn(inbox)
	self.route_queue(close_turn_locked, self, inbox)
end

local function send_user_message_locked(self, text)
	local inbox = self.turn_inbox
	if inbox == nil or not inbox.accepting_input then
		return false
	end
	local message_id = bcn.uuid.v7()
	inbox.pending_human_messages[message_id] = true
	inbox.pending_count = inbox.pending_count + 1
	local send_ok, send_err = pcall(self.send, self, user_envelope(text, message_id))
	if not send_ok then
		inbox.pending_human_messages[message_id] = nil
		inbox.pending_count = inbox.pending_count - 1
		error(send_err, 0)
	end
	return true
end

function Client:send_user_message(text)
	return self.route_queue(send_user_message_locked, self, text)
end

local function route_business_message_locked(self, envelope, sequence)
	local origin = origin_kind(envelope)
	if envelope.type == "system" and values.opt(envelope.subtype) == "task_notification" then
		self.provider_cycle:provider_wake_started()
	elseif envelope.type == "user" and origin ~= nil and origin ~= "human" then
		self.provider_cycle:provider_wake_started()
	end
	local inbox = self.turn_inbox
	if inbox ~= nil and self.provider_cycle:provider_wake_adopted() then
		inbox.adopted_provider_wake = true
	end
	if inbox ~= nil and sequence >= inbox.minimum_sequence then
		if envelope.type == "result" and (origin == nil or origin == "human" or inbox.adopted_provider_wake) then
			inbox.result = envelope
		else
			if envelope.type == "command_lifecycle" and SETTLED_LIFECYCLE[values.opt(envelope.state)] then
				local cmd_uuid = values.opt(envelope.command_uuid)
				if cmd_uuid ~= nil and inbox.pending_human_messages[cmd_uuid] then
					inbox.pending_human_messages[cmd_uuid] = nil
					inbox.pending_count = inbox.pending_count - 1
				end
			end
			inbox.queue:push(envelope)
		end
		if inbox.result ~= nil and inbox.pending_count <= 0 then
			inbox.accepting_input = false
			inbox.queue:push(inbox.result)
			inbox.result = nil
		end
	end
	if envelope.type == "result" and origin ~= nil and origin ~= "human" then
		self.provider_cycle:provider_wake_finished()
	end
end

function Client:handle_control_request(envelope, state)
	local request_id = envelope.request_id
	local handled_ok, response = pcall(function()
		local handler = self.control_request_handler
		if handler == nil then
			error(errors.protocol("Claude control request has no active turn handler"), 0)
		end
		return handler(envelope)
	end)
	if state.cancelled or self.closed then
		if self.inflight_requests[request_id] == state then
			self.inflight_requests[request_id] = nil
		end
		return
	end
	if not handled_ok then
		bcn.log.warning("Claude control request handler failed (%s): %s", tostring(request_id), errors.message(response))
		local send_ok, send_err = pcall(self.send, self, {
			type = "control_response",
			response = {
				subtype = "error",
				request_id = request_id,
				error = "permission bridge failed: " .. errors.message(response),
			},
		})
		if not send_ok then
			self:publish_failure(
				errors.is_transport(send_err) and send_err
					or errors.transport("control response write failed: " .. errors.message(send_err))
			)
		end
	else
		local send_ok, send_err = pcall(self.send, self, {
			type = "control_response",
			response = {
				subtype = "success",
				request_id = request_id,
				response = response,
			},
		})
		if not send_ok then
			self:publish_failure(
				errors.is_transport(send_err) and send_err
					or errors.transport("control response write failed: " .. errors.message(send_err))
			)
		end
	end
	if self.inflight_requests[request_id] == state then
		self.inflight_requests[request_id] = nil
	end
end

function Client:route_business_message(envelope, sequence)
	self.route_queue(route_business_message_locked, self, envelope, sequence)
end

function Client:read_loop()
	local ok, err = pcall(function()
		while true do
			local line = self.proc:read_line()
			if line == nil then
				break
			end
			if self.source ~= nil then
				self.source:publish(line, "received")
			end
			local envelope = protocol.decode_stdout_line(line)
			if envelope ~= nil then
				if envelope.type == "result" then
					local tail = self.result_error_tail
					for i = #tail, 1, -1 do
						tail[i] = nil
					end
					local errs = values.opt(envelope.errors)
					if values.is_table(errs) then
						for i = 1, #errs do
							local item = errs[i]
							if values.is_string(item) then
								local trimmed = values.strip(item)
								if trimmed ~= "" then
									append_tail(tail, trimmed, STDERR_TAIL_LIMIT)
								end
							end
						end
					end
				end
				if envelope.type == "control_response" then
					local resp = values.opt(envelope.response)
					local request_id = values.is_table(resp) and values.opt(resp.request_id) or nil
					if values.is_string(request_id) then
						local waiter = self.pending[request_id]
						self.pending[request_id] = nil
						if waiter ~= nil and not waiter.done then
							waiter.done = true
							waiter.ok = true
							waiter.value = envelope
							if waiter.waiting then
								waiter.waiting = false
								bcn.wakeup(waiter.co)
							end
						end
					end
				elseif envelope.type == "control_request" then
					local request_id = values.nonempty_string(values.opt(envelope.request_id))
					if request_id == nil then
						self:publish_failure(errors.protocol("incoming control request requires a request_id"))
					elseif not self.closed then
						local state = { cancelled = false }
						self.inflight_requests[request_id] = state
						bcn.fork(function()
							self:handle_control_request(envelope, state)
						end)
					end
				elseif envelope.type == "control_cancel_request" then
					local request_id = values.opt(envelope.request_id)
					if values.is_string(request_id) then
						local state = self.inflight_requests[request_id]
						self.inflight_requests[request_id] = nil
						if state ~= nil then
							state.cancelled = true
						end
					end
				else
					self.message_sequence = self.message_sequence + 1
					local seq = self.message_sequence
					self:route_business_message(envelope, seq)
					if self.message_observer ~= nil then
						self.message_observer(envelope)
					end
				end
			end
		end
	end)
	if not ok then
		local fail_err = err
		if not errors.is_transport(fail_err) then
			fail_err = errors.protocol(errors.message(fail_err))
		end
		self:fail(fail_err)
		if not self.exited then
			pcall(self.proc.kill, self.proc)
		end
	end
	self.reader_done = true
	self:wake_io_waiters()
end

function Client:read_errors_loop()
	pcall(function()
		while true do
			local line = self.proc:read_error_line()
			if line == nil then
				break
			end
			append_tail(self.stderr_tail, line, STDERR_TAIL_LIMIT)
			bcn.log.debug("Claude CLI stderr: %s", line)
			if self.source ~= nil then
				self.source:stderr(line)
			end
		end
	end)
	self.errors_done = true
	self:wake_io_waiters()
end

function Client:watch_loop()
	local ok, code = pcall(self.proc.wait, self.proc)
	if not ok then
		code = -1
	end
	self.exit_code = code
	local co = coroutine.running()
	while not (self.reader_done and self.errors_done) do
		self.io_waiters[#self.io_waiters + 1] = co
		bcn.wait(co)
	end
	self.exited = true
	if #self.exit_waiters > 0 then
		local waiters = self.exit_waiters
		self.exit_waiters = {}
		for i = 1, #waiters do
			local w = waiters[i]
			if w.waiting then
				w.waiting = false
				bcn.wakeup(w.co)
			end
		end
	end
	if self.source ~= nil then
		pcall(self.source.close, self.source, code)
	end
	local err = self.fatal_error or errors.exited(code, self.stderr_tail, self.result_error_tail)
	self:fail(err)
end

function Client:wait_exit(timeout_ms)
	if self.exited then
		return true
	end
	local budget = values.clamp_timeout_ms(timeout_ms, 0)
	if budget <= 0 then
		return self.exited
	end
	local co = coroutine.running()
	local state = { co = co, waiting = true }
	self.exit_waiters[#self.exit_waiters + 1] = state
	if not self.exited then
		bcn.sleep(budget, co)
	end
	state.waiting = false
	return self.exited
end

function Client:force_kill()
	self.closed = true
	pcall(self.proc.close_stdin, self.proc)
	if not self.exited then
		pcall(self.proc.kill, self.proc)
	end
end

function Client:close(timeout_ms)
	self.closed = true
	self.control_request_handler = nil
	for _, state in pairs(self.inflight_requests) do
		state.cancelled = true
	end
	self.inflight_requests = {}
	if not self.close_started then
		self.close_started = true
		local budget = values.clamp_timeout_ms(timeout_ms, self.timeout_ms)
		bcn.fork(function()
			pcall(function()
				pcall(self.proc.close_stdin, self.proc)
				local started = bcn.monotonic_ms()
				local graceful = math.floor(budget * 0.6)
				if not self:wait_exit(graceful) then
					if not self.exited then
						pcall(self.proc.kill, self.proc)
					end
					local remaining = budget - (bcn.monotonic_ms() - started)
					if remaining > 0 then
						self:wait_exit(remaining)
					end
				end
				if not self.exited then
					pcall(self.proc.kill, self.proc)
					self:wait_exit(500)
				end
			end)
			self:fail(errors.exited(self.exit_code, self.stderr_tail, self.result_error_tail))
			if self.source ~= nil then
				pcall(self.source.close, self.source, self.exit_code)
			end
			self.close_done = true
			local waiters = self.close_waiters
			self.close_waiters = {}
			for i = 1, #waiters do
				local w = waiters[i]
				if w.waiting then
					w.waiting = false
					bcn.wakeup(w.co)
				end
			end
		end)
	end
	return {
		done = function()
			return self.close_done
		end,
		force = function()
			self:force_kill()
		end,
		wait = function(wait_ms)
			if self.close_done then
				return true
			end
			local co = coroutine.running()
			local state = { co = co, waiting = true }
			self.close_waiters[#self.close_waiters + 1] = state
			if not self.close_done then
				if wait_ms ~= nil then
					bcn.sleep(values.clamp_timeout_ms(wait_ms, 0), co)
				else
					bcn.wait(co)
				end
			end
			state.waiting = false
			return self.close_done
		end,
	}
end

function Client:aclose(timeout_ms)
	local task = self:close(timeout_ms)
	task.wait(timeout_ms)
end

return client_mod
