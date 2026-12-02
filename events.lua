-- Normalize one persistent Claude Code stream into provider-neutral 0.4 turn events.
local bcn = require "bcn"
local errors = require "errors"
local protocol = require "protocol"
local values = require "values"

local events = {}

local EMPTY = values.EMPTY

local SESSION_ID_REQUIRED_TYPES = {
	user = true,
	assistant = true,
	system = true,
	result = true,
	stream_event = true,
	conversation_reset = true,
}

local PROGRESS_SUBTYPES = {
	tool_progress = true,
	task_notification = true,
	task_updated = true,
}

local RESULT_OPTIONAL_METADATA = {
	"stop_reason",
	"total_cost_usd",
	"usage",
	"modelUsage",
	"terminal_reason",
	"origin",
}

local RESULT_INT_FIELDS = {
	"duration_ms",
	"duration_api_ms",
	"num_turns",
}

local TURN_USAGE_KEYS = {
	{ field = "input_tokens", key = "input_tokens" },
	{ field = "cached_input_tokens", key = "cache_read_input_tokens" },
	{ field = "cache_write_input_tokens", key = "cache_creation_input_tokens" },
	{ field = "output_tokens", key = "output_tokens" },
	{ field = "reasoning_output_tokens", key = "reasoning_output_tokens" },
}

local MODEL_USAGE_KEYS = {
	{ field = "input_tokens", key = "inputTokens" },
	{ field = "cached_input_tokens", key = "cacheReadInputTokens" },
	{ field = "cache_write_input_tokens", key = "cacheCreationInputTokens" },
	{ field = "output_tokens", key = "outputTokens" },
	{ field = "reasoning_output_tokens", key = "thinkingTokens" },
}

local function stream_id_for(message)
	return values.nonempty_string(values.opt(message.parent_tool_use_id))
		or values.nonempty_string(values.opt(message.uuid))
end

local function content_text(value)
	local v = values.opt(value)
	if v == nil then
		return nil
	end
	if values.is_string(v) then
		return v
	end
	local ok, encoded = pcall(bcn.json.encode, v)
	if ok and values.is_string(encoded) then
		return encoded
	end
	return tostring(v)
end

local function extract_result_text(output)
	local v = values.opt(output)
	if values.is_string(v) then
		return v
	end
	if values.is_table(v) and values.is_array(v) then
		local parts = {}
		for i = 1, #v do
			local block = v[i]
			if values.is_table(block) and values.opt(block.type) == "text" then
				local txt = values.opt(block.text)
				if values.is_string(txt) then
					parts[#parts + 1] = txt
				end
			end
		end
		if #parts > 0 then
			return table.concat(parts, "\n")
		end
	end
	return nil
end

local function build_detail(name, input, output, tool_use_result)
	local text = extract_result_text(output)
	local inp = values.opt(input)
	if name == "Bash" and values.is_table(inp) and values.is_string(values.opt(inp.command)) then
		return {
			kind = "command",
			command = inp.command,
			description = values.nonempty_string(values.opt(inp.description)),
			output = text,
		}
	end
	if name == "Read" and values.is_table(inp) and values.is_string(values.opt(inp.file_path)) then
		return {
			kind = "file",
			action = "read",
			path = inp.file_path,
		}
	end
	if (name == "Write" or name == "Edit") and values.is_table(inp) and values.is_string(values.opt(inp.file_path)) then
		local change_kind = (values.is_table(tool_use_result) and values.opt(tool_use_result.type) == "create")
			and "add"
			or "update"
		return {
			kind = "change",
			changes = bcn.json.array({ { path = inp.file_path, kind = change_kind } }),
		}
	end
	if name == "NotebookEdit" and values.is_table(inp) and values.is_string(values.opt(inp.notebook_path)) then
		local change_kind = (values.is_table(tool_use_result) and values.opt(tool_use_result.type) == "create")
			and "add"
			or "update"
		return {
			kind = "change",
			changes = bcn.json.array({ { path = inp.notebook_path, kind = change_kind } }),
		}
	end
	if name == "WebFetch" and values.is_table(inp) and values.is_string(values.opt(inp.url)) then
		return {
			kind = "web",
			action = "open",
			url = inp.url,
		}
	end
	if name == "WebSearch" and values.is_table(inp) and values.is_string(values.opt(inp.query)) then
		return {
			kind = "web",
			action = "search",
			query = inp.query,
		}
	end
	if (name == "Agent" or name == "Task") and values.is_table(inp) and values.is_string(values.opt(inp.description)) then
		return {
			kind = "agent",
			description = inp.description,
		}
	end
	if values.starts_with(name, "mcp__") then
		local rest = name:sub(6)
		local sep = rest:find("__", 1, true)
		local server = sep ~= nil and rest:sub(1, sep - 1) or rest
		local tool = sep ~= nil and rest:sub(sep + 2) or ""
		return {
			kind = "mcp",
			server = server,
			tool = tool,
			arguments = values.strip_nulls(inp),
			result = text,
		}
	end
	return {
		kind = "other",
		name = name,
		input = values.strip_nulls(inp),
		output = values.strip_nulls(output),
	}
end

local function read_counts(src, spec)
	local counts = {}
	for i = 1, #spec do
		local entry = spec[i]
		local val = values.opt(src[entry.key])
		if val ~= nil then
			if not values.is_int(val) then
				error(errors.protocol("Claude result usage " .. entry.key .. " must be an integer"), 0)
			end
			counts[entry.field] = val
		end
	end
	return counts
end

local function sum_counts(counts)
	local total = 0
	local has_any = false
	for name, count in pairs(counts) do
		if count ~= nil and name ~= "reasoning_output_tokens" then
			total = total + count
			has_any = true
		end
	end
	if not has_any then
		return nil
	end
	return total
end

local function token_usage(usage)
	local counts = read_counts(usage, TURN_USAGE_KEYS)
	counts.total_tokens = sum_counts(counts)
	return counts
end

local function accumulate_counts(totals, src, spec)
	for i = 1, #spec do
		local entry = spec[i]
		local val = values.opt(src[entry.key])
		if val ~= nil then
			if not values.is_int(val) then
				error(errors.protocol("Claude result usage " .. entry.key .. " must be an integer"), 0)
			end
			totals[entry.field] = (totals[entry.field] or 0) + val
		end
	end
end

local function session_usage(model_usage)
	local totals = {}
	for _, entry in pairs(model_usage) do
		if not values.is_table(entry) or values.is_array(entry) then
			error(errors.protocol("Claude result modelUsage entries must be objects"), 0)
		end
		accumulate_counts(totals, entry, MODEL_USAGE_KEYS)
	end
	totals.total_tokens = sum_counts(totals)
	return totals
end

local function result_metadata(message)
	local metadata = {
		provider_thread_id = message.session_id,
		provider_subtype = message.subtype,
		duration_ms = message.duration_ms,
		duration_api_ms = message.duration_api_ms,
		num_turns = message.num_turns,
	}
	for i = 1, #RESULT_OPTIONAL_METADATA do
		local k = RESULT_OPTIONAL_METADATA[i]
		local v = values.opt(message[k])
		if v ~= nil then
			metadata[k] = values.strip_nulls(v)
		end
	end
	local denials = values.opt(message.permission_denials)
	if values.is_table(denials) and values.is_array(denials) then
		metadata.permission_denial_count = #denials
	end
	return metadata
end

local function result_error(message)
	local errs = values.opt(message.errors)
	if values.is_table(errs) and #errs > 0 then
		local parts = {}
		for i = 1, #errs do
			parts[i] = tostring(errs[i])
		end
		return table.concat(parts, "; ")
	end
	local res = values.nonempty_string(values.opt(message.result))
	if res ~= nil then
		return res
	end
	return nil
end

local TurnEventStream = {}
TurnEventStream.__index = TurnEventStream

function events.new_stream(opts)
	local stream
	stream = setmetatable({
		inbox = opts.inbox,
		agent_address = opts.agent_address,
		stream_id = opts.stream_id,
		session_id = opts.session_id,
		turn_id = opts.turn_id,
		provider_thread_id = opts.provider_thread_id,
		claude_version = opts.claude_version,
		on_closed = opts.on_closed,
		on_unusable = opts.on_unusable,
		initial_error = opts.initial_error,
		initial_error_state = opts.initial_error_state or "unknown",
		initial_error_kind = opts.initial_error_kind or "provider_unknown",
		initial_emitted = false,
		terminal_emitted = false,
		closed = false,
		closed_callback_called = false,
		pending = {},
		pending_head = 1,
		pending_tail = 0,
		calls = {}, -- call_id -> { name, input, started_ns }
		block_stream_ids = {}, -- index -> block_id
		raw = EMPTY,
		raw_clean = nil,
		wait_state = {},
		is_stopped = function()
			return stream.closed or stream.terminal_emitted
		end,
	}, TurnEventStream)
	return stream
end

function TurnEventStream:push_pending(item)
	if item ~= nil then
		local tail = self.pending_tail + 1
		self.pending_tail = tail
		self.pending[tail] = item
	end
end

function TurnEventStream:pop_pending()
	local head = self.pending_head
	if head <= self.pending_tail then
		local item = self.pending[head]
		self.pending[head] = nil
		if head == self.pending_tail then
			self.pending_head = 1
			self.pending_tail = 0
		else
			self.pending_head = head + 1
		end
		return item
	end
	return nil
end

function TurnEventStream:output_event(payload)
	local raw = self.raw or EMPTY
	local raw_clean = self.raw_clean
	if raw_clean == nil then
		raw_clean = values.strip_nulls(raw)
		self.raw_clean = raw_clean
	end
	local kind = values.opt(raw.type)
	local subtype = values.opt(raw.subtype)
	local provider_event = nil
	if subtype ~= nil and subtype ~= "" then
		provider_event = tostring(kind) .. "." .. tostring(subtype)
	elseif kind ~= nil and kind ~= "" then
		provider_event = tostring(kind)
	end
	return {
		session_id = self.session_id,
		turn_id = self.turn_id,
		payload = payload,
		provider = "claudecode",
		provider_event = provider_event,
		provider_session_id = self.provider_thread_id,
		occurred_at_ms = bcn.now(),
		raw = raw_clean,
	}
end

function TurnEventStream:runtime_event(event_name, state, error_kind, error_message, metadata)
	local payload
	if state == "started" then
		payload = {
			type = "started",
			event_name = event_name,
			metadata = metadata or EMPTY,
		}
	elseif state == "completed" then
		payload = {
			type = "completed",
			event_name = event_name,
			metadata = metadata or EMPTY,
		}
	elseif state == "cancelled" then
		payload = {
			type = "cancelled",
			event_name = event_name,
			metadata = metadata or EMPTY,
		}
	else
		local reason
		if error_kind == "protocol" then
			reason = "protocol"
		elseif state == "unknown" then
			reason = "connection_lost"
		else
			reason = "execution"
		end
		payload = {
			type = "failed",
			event_name = event_name,
			failure = {
				reason = reason,
				message = error_message or error_kind or "Claude turn failed",
				needs_reconciliation = (state == "unknown"),
				code = error_kind,
			},
			metadata = metadata or EMPTY,
		}
	end
	return self:output_event(payload)
end

function TurnEventStream:call_closed()
	if self.closed_callback_called then
		return
	end
	self.closed_callback_called = true
	if self.on_closed ~= nil then
		pcall(self.on_closed)
	end
end

function TurnEventStream:terminal_event(state, event_name, error_kind, error_message, metadata)
	self.terminal_emitted = true
	for k in pairs(self.calls) do
		self.calls[k] = nil
	end
	for k in pairs(self.block_stream_ids) do
		self.block_stream_ids[k] = nil
	end
	local ev = self:runtime_event(event_name, state, error_kind, error_message, metadata)
	self:call_closed()
	return ev
end

function TurnEventStream:text_delta(call_id, kind, text)
	if call_id == nil or text == nil then
		return nil
	end
	return self:output_event({
		type = "tool.text.delta",
		call_id = call_id,
		kind = kind,
		text = text,
	})
end

function TurnEventStream:validate_cli_version(message)
	local actual = values.opt(message.claude_code_version)
	local expected = protocol.format_version(self.claude_version)
	if actual ~= expected then
		error(errors.protocol("Claude initialization version mismatch: expected " .. expected .. ", got " .. tostring(actual)), 0)
	end
end

function TurnEventStream:tool_result_event(block, message)
	local call_id = values.nonempty_string(values.opt(block.tool_use_id))
	if call_id == nil then
		error(errors.protocol("tool result requires a tool_use_id"), 0)
	end
	local is_error = values.opt(block.is_error)
	if is_error ~= nil and not values.is_bool(is_error) then
		error(errors.protocol("tool result is_error must be a boolean"), 0)
	end
	local output = values.opt(block.content)
	local rec = self.calls[call_id]
	self.calls[call_id] = nil
	local name = rec ~= nil and rec.name or call_id
	local input = rec ~= nil and rec.input or nil
	local started = rec ~= nil and rec.started_ns or nil
	local duration_ms = started ~= nil and ((bcn.monotonic_ns() - started) // 1000000) or nil
	local call = {
		call_id = call_id,
		name = name,
		parent_call_id = values.nonempty_string(values.opt(message.parent_tool_use_id)),
		duration_ms = duration_ms,
		detail = build_detail(name, input, output, values.opt(message.tool_use_result)),
	}
	if is_error == true then
		return self:output_event({
			type = "tool.failed",
			call = call,
			error_message = content_text(output),
		})
	end
	return self:output_event({
		type = "tool.completed",
		call = call,
	})
end

function TurnEventStream:map_user(message)
	local raw_message = values.opt(message.message)
	local content = values.is_table(raw_message) and values.opt(raw_message.content) or nil
	local emitted = false
	if values.is_table(content) and values.is_array(content) then
		for i = 1, #content do
			local block = content[i]
			if values.is_table(block) and values.opt(block.type) == "tool_result" then
				self:push_pending(self:tool_result_event(block, message))
				emitted = true
			end
		end
	end
	if emitted then
		return
	end
	local tool_result = values.opt(message.tool_use_result)
	if tool_result == nil then
		return
	end
	self:push_pending(self:text_delta(stream_id_for(message), "progress", content_text(tool_result)))
end

function TurnEventStream:map_system(message)
	local subtype = values.opt(message.subtype)
	if subtype == "init" then
		self:validate_cli_version(message)
		local model = values.nonempty_string(values.opt(message.model))
		if model ~= nil then
			self:push_pending(self:output_event({
				type = "model.updated",
				model = model,
			}))
		end
		return
	end
	if subtype == "compact_boundary" then
		self:push_pending(self:output_event({
			type = "context.compaction.completed",
			compaction_id = stream_id_for(message),
		}))
		return
	end
	if subtype == "task_started" then
		local call_id = values.nonempty_string(values.opt(message.task_id)) or stream_id_for(message)
		if call_id == nil then
			return
		end
		local description = values.nonempty_string(values.opt(message.description))
		local task_type = values.nonempty_string(values.opt(message.task_type))
		local detail
		if task_type == "local_agent" then
			detail = { kind = "agent", description = description }
		else
			detail = { kind = "other", name = task_type or "task", input = description }
		end
		self:push_pending(self:output_event({
			type = "tool.started",
			call = {
				call_id = call_id,
				name = "task",
				parent_call_id = values.nonempty_string(values.opt(message.parent_tool_use_id)),
				detail = detail,
			},
		}))
		return
	end
	if PROGRESS_SUBTYPES[subtype] then
		local call_id = values.nonempty_string(values.opt(message.task_id)) or stream_id_for(message)
		self:push_pending(self:text_delta(call_id, "progress", values.nonempty_string(values.opt(message.summary))))
	end
end

function TurnEventStream:map_stream_event(message)
	local raw_event = values.opt(message.event)
	if not values.is_table(raw_event) then
		error(errors.protocol("stream event requires an event object"), 0)
	end
	local event_type = values.opt(raw_event.type)
	if event_type == "content_block_delta" then
		local delta = values.opt(raw_event.delta)
		if not values.is_table(delta) then
			error(errors.protocol("content block delta requires delta"), 0)
		end
		local delta_type = values.opt(delta.type)
		local content = values.opt(delta.text)
		local index = values.opt(raw_event.index)
		if not values.is_int(index) then
			index = nil
		end
		if delta_type == "input_json_delta" then
			local partial = values.opt(delta.partial_json)
			local sid = (index ~= nil and self.block_stream_ids[index]) or stream_id_for(message)
			self:push_pending(self:text_delta(sid, "input", values.is_string(partial) and partial or nil))
			return
		end
		local content_kind
		if delta_type == "thinking_delta" then
			content = values.opt(delta.thinking)
			content_kind = "reasoning_text"
		elseif delta_type == "summary_text_delta" then
			content_kind = "reasoning_summary"
		elseif delta_type == "signature_delta" then
			return
		elseif delta_type == "text_delta" then
			content_kind = "agent_message"
		else
			return
		end
		if not values.is_string(content) then
			return
		end
		self:push_pending(self:output_event({
			type = "content.delta",
			kind = content_kind,
			text = content,
			index = index,
		}))
		return
	end
	if event_type == "content_block_start" then
		local block = values.opt(raw_event.content_block)
		if not values.is_table(block) or values.opt(block.type) ~= "tool_use" then
			return
		end
		local index = values.opt(raw_event.index)
		local block_id = values.nonempty_string(values.opt(block.id))
		if values.is_int(index) and block_id ~= nil then
			self.block_stream_ids[index] = block_id
		end
		return
	end
	if event_type == "content_block_stop" then
		local index = values.opt(raw_event.index)
		if values.is_int(index) then
			self.block_stream_ids[index] = nil
		end
		return
	end
end

function TurnEventStream:map_assistant(message)
	local raw_message = values.opt(message.message)
	if not values.is_table(raw_message) then
		error(errors.protocol("assistant envelope requires a message"), 0)
	end
	local content = values.opt(raw_message.content)
	if not values.is_table(content) or not values.is_array(content) then
		error(errors.protocol("assistant message content must be a list"), 0)
	end
	for i = 1, #content do
		local block = content[i]
		if values.is_table(block) and values.opt(block.type) == "tool_use" then
			local call_id = values.nonempty_string(values.opt(block.id))
			local name = values.nonempty_string(values.opt(block.name))
			if call_id == nil or name == nil then
				error(errors.protocol("tool use requires id and name"), 0)
			end
			local input = values.opt(block.input)
			self.calls[call_id] = {
				name = name,
				input = input,
				started_ns = bcn.monotonic_ns(),
			}
			self:push_pending(self:output_event({
				type = "tool.started",
				call = {
					call_id = call_id,
					name = name,
					parent_call_id = values.nonempty_string(values.opt(message.parent_tool_use_id)),
					detail = build_detail(name, input),
				},
			}))
		end
	end
end

function TurnEventStream:map_result(message)
	if not values.is_string(values.opt(message.subtype)) or not values.is_bool(values.opt(message.is_error)) then
		error(errors.protocol("Claude result fields are invalid"), 0)
	end
	for i = 1, #RESULT_INT_FIELDS do
		local field_name = RESULT_INT_FIELDS[i]
		if not values.is_int(values.opt(message[field_name])) then
			error(errors.protocol("Claude result " .. field_name .. " is invalid"), 0)
		end
	end
	local origin = values.opt(message.origin)
	if values.is_table(origin) and values.opt(origin.kind) ~= "human" and not self.inbox.adopted_provider_wake then
		return
	end
	local metadata = result_metadata(message)
	local usage = values.opt(message.usage)
	local model_usage = values.opt(message.modelUsage)
	local cost = values.opt(message.total_cost_usd)
	if usage ~= nil and (not values.is_table(usage) or values.is_array(usage)) then
		error(errors.protocol("Claude result usage must be an object"), 0)
	end
	if model_usage ~= nil and (not values.is_table(model_usage) or values.is_array(model_usage)) then
		error(errors.protocol("Claude result modelUsage must be an object"), 0)
	end
	if cost ~= nil and (not values.is_number(cost) or values.is_bool(cost)) then
		error(errors.protocol("Claude result total_cost_usd must be numeric"), 0)
	end
	if usage ~= nil or model_usage ~= nil or cost ~= nil then
		self:push_pending(self:output_event({
			type = "usage.updated",
			total = model_usage ~= nil and session_usage(model_usage) or EMPTY,
			last = usage ~= nil and token_usage(usage) or nil,
			cost_usd = cost ~= nil and (cost + 0.0) or nil,
		}))
	end
	if values.opt(message.deferred_tool_use) then
		self:push_pending(self:terminal_event(
			"failed",
			"claudecode.turn.failed",
			"provider_deferred",
			"Claude deferred a tool without executing it",
			metadata
		))
		return
	end
	local errs = values.opt(message.errors)
	local has_errors = values.is_table(errs) and #errs > 0
	if message.subtype ~= "success"
		or message.is_error == true
		or has_errors
		or values.opt(message.api_error_status) ~= nil then
		self:push_pending(self:terminal_event(
			"failed",
			"claudecode.turn.failed",
			"provider_failed",
			result_error(message),
			metadata
		))
		return
	end
	self:push_pending(self:terminal_event(
		"completed",
		"claudecode.turn.completed",
		nil,
		nil,
		metadata
	))
end

function TurnEventStream:map_message(message)
	local kind = values.opt(message.type)
	local session_id = values.opt(message.session_id)
	if SESSION_ID_REQUIRED_TYPES[kind] and not values.is_string(session_id) then
		error(errors.protocol(tostring(kind) .. " envelope requires a session_id"), 0)
	end
	if session_id ~= nil and session_id ~= self.provider_thread_id then
		error(errors.protocol("Claude envelope belongs to another session"), 0)
	end
	if kind == "result" then
		self:map_result(message)
	elseif kind == "stream_event" then
		self:map_stream_event(message)
	elseif kind == "assistant" then
		self:map_assistant(message)
	elseif kind == "user" then
		self:map_user(message)
	elseif kind == "system" then
		self:map_system(message)
	elseif kind == "rate_limit_event" then
		return
	elseif kind == "conversation_reset" then
		if self.on_unusable ~= nil then
			pcall(self.on_unusable, errors.protocol("Claude conversation was reset"))
		end
		self:push_pending(self:terminal_event(
			"unknown",
			"claudecode.turn.conversation_reset",
			"provider_unknown",
			"Claude conversation was reset"
		))
	else
		if bcn.log.enabled("debug") then
			bcn.log.debug("skipping unknown Claude envelope type: %s", tostring(kind))
		end
	end
end

function TurnEventStream:next_event()
	if self.closed then
		return nil
	end
	local queued = self:pop_pending()
	if queued ~= nil then
		return queued
	end
	if self.terminal_emitted then
		return nil
	end
	if not self.initial_emitted then
		self.initial_emitted = true
		if self.initial_error ~= nil then
			if self.on_unusable ~= nil then
				pcall(self.on_unusable, self.initial_error)
			end
			return self:terminal_event(
				self.initial_error_state,
				"claudecode.turn.start.unknown",
				self.initial_error_kind,
				errors.message(self.initial_error)
			)
		end
		return self:runtime_event(
			"claudecode.turn.started",
			"started",
			nil,
			nil,
			{ provider_thread_id = self.provider_thread_id }
		)
	end
	while not self.closed and not self.terminal_emitted do
		local item = self.inbox.queue:pop_wait(self.is_stopped, self.wait_state)
		if item == nil then
			return nil
		end
		if item.__transport_error ~= nil then
			local err = item.__transport_error
			if self.on_unusable ~= nil then
				pcall(self.on_unusable, err)
			end
			local is_proto = errors.is_protocol(err)
			return self:terminal_event(
				"unknown",
				is_proto and "claudecode.turn.protocol.unknown" or "claudecode.turn.transport.unknown",
				is_proto and "protocol" or "provider_unknown",
				errors.message(err)
			)
		end
		self.raw = item
		self.raw_clean = nil
		local ok, err = pcall(self.map_message, self, item)
		if not ok then
			if self.on_unusable ~= nil then
				pcall(self.on_unusable, err)
			end
			local is_transport = errors.is_transport(err) and not errors.is_protocol(err)
			return self:terminal_event(
				"unknown",
				is_transport and "claudecode.turn.transport.unknown" or "claudecode.turn.protocol.unknown",
				is_transport and "provider_unknown" or "protocol",
				errors.message(err)
			)
		end
		local next_item = self:pop_pending()
		if next_item ~= nil then
			return next_item
		end
	end
	return nil
end

function TurnEventStream:emit(event)
	bcn.send(self.agent_address, "turn_event", self.stream_id, event)
end

function TurnEventStream:start_pump()
	bcn.fork(function()
		pcall(function()
			while not self.closed do
				local ev = self:next_event()
				if ev == nil then
					break
				end
				self:emit(ev)
			end
		end)
		self.closed = true
		pcall(self.emit, self, nil)
	end)
end

function TurnEventStream:close()
	self.closed = true
	if self.inbox ~= nil and self.inbox.queue ~= nil then
		self.inbox.queue:wake()
	end
	if not self.terminal_emitted and self.on_unusable ~= nil then
		pcall(self.on_unusable, errors.transport("Claude turn stream closed before a terminal result"))
	end
	self:call_closed()
end

return events
