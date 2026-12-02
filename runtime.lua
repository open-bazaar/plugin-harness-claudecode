-- Implement the public 0.4 Harness contract with session-owned Claude Code processes.
local bcn = require "bcn"
local fs = require "bcn.fs"
local approval = require "approval"
local client_mod = require "client"
local errors = require "errors"
local events = require "events"
local protocol = require "protocol"
local source_mod = require "source"
local values = require "values"

local runtime_mod = {}

local EMPTY = values.EMPTY
local UNUSABLE_CONNECTION_STOP_MS <const> = 10000
local WATCH_POLL_MS <const> = 400
local WEEK_MINUTES <const> = 7 * 24 * 60
local WATCH_CANDIDATES = {
	"AGENTS.md",
	"CLAUDE.md",
	"~/.claude/AGENTS.md",
	"~/.claude/CLAUDE.md",
}

local function sandbox_settings(mode)
	if mode == "danger-full-access" then
		return { sandbox = { enabled = false } }
	end
	return {
		sandbox = {
			enabled = true,
			failIfUnavailable = true,
			autoAllowBashIfSandboxed = true,
			allowUnsandboxedCommands = true,
			network = {
				allowedDomains = bcn.json.array({ "*" }),
				allowAllUnixSockets = true,
				allowLocalBinding = true,
			},
		},
	}
end

local function observe_background(connection, message)
	if values.opt(message.type) ~= "system" or values.opt(message.subtype) ~= "background_tasks_changed" then
		return
	end
	local tasks = values.opt(message.tasks)
	if not values.is_table(tasks) or not values.is_array(tasks) then
		return
	end
	local ids = {}
	local count = 0
	for i = 1, #tasks do
		local task = tasks[i]
		if values.is_table(task) then
			local task_id = values.nonempty_string(values.opt(task.task_id))
			if task_id ~= nil and not ids[task_id] then
				ids[task_id] = true
				count = count + 1
			end
		end
	end
	connection.active_background_task_ids = ids
	connection.active_background_count = count
end

local function parse_quota_window(name, duration_minutes, win, out)
	if not values.is_table(win) then
		return
	end
	local util = values.opt(win.utilization)
	if not values.is_number(util) or values.is_bool(util) then
		return
	end
	local resets_at_ms = nil
	local resets_raw = values.nonempty_string(values.opt(win.resets_at))
	if resets_raw ~= nil then
		local ok, parsed = pcall(bcn.time.parse, resets_raw)
		if ok and values.is_int(parsed) then
			resets_at_ms = parsed
		end
	end
	out[#out + 1] = {
		name = name,
		duration_minutes = duration_minutes,
		remaining_pct = math.max(0, 100 - util),
		resets_at_ms = resets_at_ms,
	}
end

local ClaudeCodeHarness = {}
ClaudeCodeHarness.__index = ClaudeCodeHarness

function runtime_mod.new(input, options)
	options = options or {}
	local startup_sec = tonumber(input.startup_timeout) or 60
	local shutdown_sec = tonumber(input.shutdown_timeout) or 5
	return setmetatable({
		input = input,
		agent_address = ".agent." .. input.agent_id,
		startup_timeout_ms = values.clamp_timeout_ms(startup_sec * 1000, 60000),
		shutdown_timeout_ms = values.clamp_timeout_ms(shutdown_sec * 1000, 5000),
		model = values.nonempty_string(values.opt(options.model)),
		effort = values.nonempty_string(values.opt(options.effort)),
		api_key = values.nonempty_string(values.opt(options.api_key)),
		bedrock_api_key = values.nonempty_string(values.opt(options.bedrock_api_key)),
		bedrock_region = values.nonempty_string(values.opt(options.bedrock_region)),
		sessions = {}, -- session_id -> SessionInput
		connections = {}, -- session_id -> connection
		closing = {}, -- list of close handles
		stopping = false,
	}, ClaudeCodeHarness)
end

function ClaudeCodeHarness:environment(extra)
	local env = values.copy_shallow(extra)
	if self.api_key ~= nil then
		env.ANTHROPIC_API_KEY = self.api_key
	end
	if self.bedrock_api_key ~= nil then
		env.CLAUDE_CODE_USE_BEDROCK = "1"
		env.AWS_BEARER_TOKEN_BEDROCK = self.bedrock_api_key
	end
	if self.bedrock_region ~= nil then
		env.AWS_REGION = self.bedrock_region
	end
	local ver = (bcn.instance and bcn.instance.version) or "0.4.0-rc.1"
	env.CLAUDE_AGENT_SDK_CLIENT_APP = "bazaar-contrib-claude-code/" .. tostring(ver)
	return env
end

function ClaudeCodeHarness:stop_watch(connection)
	if connection == nil then
		return
	end
	connection.watch_stopped = true
	if connection.watch_co ~= nil then
		local co = connection.watch_co
		connection.watch_co = nil
		bcn.wakeup(co)
	end
end

local function resolve_watch_path(workspace, candidate)
	if candidate:sub(1, 2) == "~/" then
		return candidate
	end
	local ws_base = values.nonempty_string(workspace)
	if ws_base == nil then
		return candidate
	end
	local trimmed = ws_base:gsub("[/\\]+$", "")
	if trimmed == "" then
		return "/" .. candidate
	end
	return trimmed .. "/" .. candidate
end

function ClaudeCodeHarness:start_watch(session_id, connection)
	local workspace = values.opt(connection.workspace)
	local watched = {}
	for i = 1, #WATCH_CANDIDATES do
		local path = resolve_watch_path(workspace, WATCH_CANDIDATES[i])
		local ok, st = pcall(fs.stat, path)
		if ok and values.is_table(st) and not st.dir then
			watched[#watched + 1] = {
				path = path,
				size = st.size,
				modified_ms = st.modified_ms,
			}
		else
			watched[#watched + 1] = {
				path = path,
				size = nil,
				modified_ms = nil,
			}
		end
	end
	if #watched == 0 then
		return
	end
	connection.watched_files = watched
	bcn.fork(function()
		local co = coroutine.running()
		connection.watch_co = co
		while not connection.watch_stopped and not self.stopping do
			bcn.sleep(WATCH_POLL_MS, co)
			if connection.watch_stopped or self.stopping then
				break
			end
			local changed = false
			for i = 1, #watched do
				local entry = watched[i]
				local ok, st = pcall(fs.stat, entry.path)
				if not ok or not values.is_table(st) or st.dir then
					if entry.size ~= nil or entry.modified_ms ~= nil then
						entry.size = nil
						entry.modified_ms = nil
						changed = true
					end
				elseif st.size ~= entry.size or st.modified_ms ~= entry.modified_ms then
					entry.size = st.size
					entry.modified_ms = st.modified_ms
					changed = true
				end
			end
			if changed and not connection.watch_stopped and not self.stopping then
				bcn.send(self.agent_address, "harness_expire", session_id)
			end
		end
		if connection.watch_co == co then
			connection.watch_co = nil
		end
	end)
end

function ClaudeCodeHarness:close_connection(connection, timeout_ms)
	if connection == nil then
		return nil
	end
	self:stop_watch(connection)
	if connection.close_task ~= nil then
		return connection.close_task
	end
	if connection.client == nil then
		return nil
	end
	local task = connection.client:close(timeout_ms)
	connection.close_task = task
	self.closing[#self.closing + 1] = task
	return task
end

function ClaudeCodeHarness:prune_closing()
	local active = {}
	for i = 1, #self.closing do
		local task = self.closing[i]
		if not task.done() then
			active[#active + 1] = task
		end
	end
	self.closing = active
end

function ClaudeCodeHarness:retire_connection(session_id, connection)
	if self.connections[session_id] ~= connection then
		return
	end
	self.connections[session_id] = nil
	self:close_connection(connection, UNUSABLE_CONNECTION_STOP_MS)
end

function ClaudeCodeHarness:open_connection(session_req, provider_thread_id, resume, timeout_ms)
	local env = self:environment(session_req.environment)
	local budget = math.min(values.clamp_timeout_ms(timeout_ms, self.startup_timeout_ms), self.startup_timeout_ms)
	local deadline = bcn.monotonic_ms() + budget
	local function remaining()
		local rem = deadline - bcn.monotonic_ms()
		if rem <= 0 then
			error(errors.timeout("Claude startup timed out"), 0)
		end
		return rem
	end

	local claude_version = protocol.check_version(session_req.workspace, env, remaining())
	local instructions = {}
	for _, item in ipairs(session_req.instructions or EMPTY) do
		instructions[#instructions + 1] = tostring(item)
	end
	local prompt = table.concat(instructions, "\n\n")
	local settings = bcn.json.encode(sandbox_settings(session_req.sandbox_policy))
	local permission_mode = session_req.sandbox_policy == "danger-full-access"
		and "bypassPermissions"
		or "default"
	local args = protocol.build_arguments({
		system_prompt = prompt,
		settings = settings,
		permission_mode = permission_mode,
		session_id = not resume and provider_thread_id or nil,
		resume = resume and provider_thread_id or nil,
		model = self.model,
		effort = self.effort,
	})
	local source = source_mod.new({
		agent_id = self.input.agent_id,
		harness = "claudecode",
		session_id = session_req.id,
		provider_session_id = provider_thread_id,
	})
	local client = client_mod.start({
		args = args,
		dir = session_req.workspace,
		env = env,
		timeout_ms = remaining(),
		source = source,
	})
	local init_ok, init_err = pcall(function()
		return client:initialize(remaining())
	end)
	if not init_ok then
		pcall(client.aclose, client, values.clamp_timeout_ms(timeout_ms, self.shutdown_timeout_ms))
		error(init_err, 0)
	end
	local connection = {
		client = client,
		source = source,
		workspace = session_req.workspace,
		provider_thread_id = provider_thread_id,
		claude_version = claude_version,
		active_turn_id = nil,
		active_stream = nil,
		active_background_task_ids = {},
		active_background_count = 0,
		watch_stopped = false,
		watch_co = nil,
		close_task = nil,
	}
	client:set_message_observer(function(message)
		if values.opt(message.type) == "conversation_reset"
			and not client:has_foreground_turn()
			and not self.stopping then
			bcn.fork(function()
				self:retire_connection(session_req.id, connection)
			end)
			return
		end
		observe_background(connection, message)
	end)
	self:start_watch(session_req.id, connection)
	return connection
end

function ClaudeCodeHarness:start_session(request, timeout_ms)
	if self.stopping then
		error("Claude Code runtime is not started", 0)
	end
	local budget = values.clamp_timeout_ms(timeout_ms, 600000)
	self.sessions[request.id] = request
	local previous = self.connections[request.id]
	self.connections[request.id] = nil
	if previous ~= nil then
		local task = self:close_connection(previous, budget)
		if task ~= nil then
			task.wait(budget)
		end
	end
	self:prune_closing()

	local provider_thread_id = bcn.uuid.v7()
	local ok, conn = pcall(self.open_connection, self, request, provider_thread_id, false, budget)
	if not ok then
		return {
			status = "failed",
			failure = errors.failure(conn, false),
		}
	end
	self.connections[request.id] = conn
	return {
		status = "confirmed",
		value = {
			id = request.id,
			provider_thread_id = provider_thread_id,
		},
		receipt = {
			provider_thread_id = provider_thread_id,
		},
	}
end

function ClaudeCodeHarness:reconcile_session(session, _turn, _stream_id, _has_approval, timeout_ms)
	if self.stopping then
		error("Claude Code runtime is not started", 0)
	end
	local provider_thread_id = values.nonempty_string(values.opt(session.provider_thread_id))
	if provider_thread_id == nil then
		return {
			status = "failed",
			failure = {
				reason = "state_mismatch",
				message = "cannot reconcile without a provider thread",
				needs_reconciliation = false,
			},
		}
	end
	local request = self.sessions[session.id]
	if request == nil then
		return {
			status = "failed",
			failure = {
				reason = "unavailable",
				message = "No session input owns this Claude Code session",
				needs_reconciliation = false,
			},
		}
	end
	local budget = values.clamp_timeout_ms(timeout_ms, 60000)
	local previous = self.connections[session.id]
	self.connections[session.id] = nil
	if previous ~= nil then
		local task = self:close_connection(previous, budget)
		if task ~= nil then
			task.wait(budget)
		end
	end
	self:prune_closing()

	local ok, conn = pcall(self.open_connection, self, request, provider_thread_id, true, budget)
	if not ok then
		return {
			status = "failed",
			failure = errors.failure(conn, true),
		}
	end
	self.connections[session.id] = conn
	return {
		status = "confirmed",
		value = {
			session = session,
			has_stream = false,
		},
		receipt = {
			provider_thread_id = provider_thread_id,
		},
	}
end

function ClaudeCodeHarness:start_turn(session, turn, stream_id, timeout_ms)
	if self.stopping then
		error("Claude Code runtime is not started", 0)
	end
	local budget = values.clamp_timeout_ms(timeout_ms, 600000)
	local connection = self.connections[session.id]
	if connection == nil or not connection.client:is_running() then
		return { unavailable = true, message = "Claude Code process is not running" }
	end
	if connection.active_turn_id ~= nil then
		error("runtime session already has an active turn: " .. tostring(connection.active_turn_id), 0)
	end
	connection.active_turn_id = turn.id
	if connection.source ~= nil then
		connection.source.turn_id = turn.id
	end

	local function handle_permission(message)
		local envelope = approval.parse_request(message, session.id, turn.id)
		local result = bcn.call(self.agent_address, "request_approval", envelope.request, budget)
		return approval.build_response(envelope, result)
	end

	connection.client:set_control_request_handler(handle_permission)
	local inbox, initial_error = connection.client:open_turn(turn.input_text)
	if initial_error ~= nil then
		connection.client:clear_control_request_handler(handle_permission)
		if errors.is(initial_error, "ClaudeProcessNotRunning") then
			connection.client:close_turn(inbox)
			if connection.active_turn_id == turn.id then
				connection.active_turn_id = nil
				if connection.source ~= nil then
					connection.source.turn_id = nil
				end
			end
			return { unavailable = true, message = errors.message(initial_error) }
		end
	end

	local initial_error_state, initial_error_kind = "unknown", "provider_unknown"
	if errors.is(initial_error, "ClaudeControlError") then
		initial_error_state, initial_error_kind = "failed", "provider_failed"
	elseif errors.is_protocol(initial_error) then
		initial_error_state, initial_error_kind = "failed", "protocol"
	end

	local stream = events.new_stream({
		inbox = inbox,
		agent_address = self.agent_address,
		stream_id = stream_id,
		session_id = session.id,
		turn_id = turn.id,
		provider_thread_id = connection.provider_thread_id,
		claude_version = connection.claude_version,
		initial_error = initial_error,
		initial_error_state = initial_error_state,
		initial_error_kind = initial_error_kind,
		on_closed = function()
			connection.client:clear_control_request_handler(handle_permission)
			connection.client:close_turn(inbox)
			if connection.active_turn_id == turn.id then
				connection.active_turn_id = nil
				if connection.source ~= nil then
					connection.source.turn_id = nil
				end
				connection.active_stream = nil
			end
		end,
		on_unusable = function()
			self:retire_connection(session.id, connection)
		end,
	})
	connection.active_stream = stream
	stream:start_pump()
	return { ok = true }
end

function ClaudeCodeHarness:close_turn(session_id, stream_id)
	local connection = self.connections[session_id]
	if connection == nil or connection.active_stream == nil then
		return
	end
	if stream_id ~= nil and connection.active_stream.stream_id ~= stream_id then
		return
	end
	connection.active_stream:close()
end

function ClaudeCodeHarness:steer_turn(session, turn, input_text)
	if self.stopping then
		return false
	end
	local connection = self.connections[session.id]
	if connection == nil or not connection.client:is_running() then
		return false
	end
	if connection.active_turn_id ~= turn.id then
		return false
	end
	local ok, accepted = pcall(connection.client.send_user_message, connection.client, input_text)
	return ok and accepted == true
end

function ClaudeCodeHarness:has_background_job(session)
	local connection = self.connections[session.id]
	if connection == nil then
		return false
	end
	return connection.active_background_count > 0 or connection.client:provider_wake_active()
end

function ClaudeCodeHarness:stop_session(session, timeout_ms)
	local budget = values.clamp_timeout_ms(timeout_ms, self.shutdown_timeout_ms)
	self.sessions[session.id] = nil
	local connection = self.connections[session.id]
	self.connections[session.id] = nil
	if connection ~= nil then
		if connection.active_stream ~= nil then
			connection.active_stream.terminal_emitted = true
			connection.active_stream:close()
		end
		local task = self:close_connection(connection, budget)
		if task ~= nil and not task.wait(budget) then
			bcn.log.warning("Claude Code session %s cleanup continues in the background", tostring(session.id))
		end
	end
	self:prune_closing()
	return { status = "confirmed", value = session }
end

function ClaudeCodeHarness:read_quota(timeout_ms)
	local budget = values.clamp_timeout_ms(timeout_ms, self.startup_timeout_ms)
	local args = {
		"-p",
		"--input-format",
		"stream-json",
		"--output-format",
		"stream-json",
		"--verbose",
		"--no-session-persistence",
		"--strict-mcp-config",
		"--settings",
		'{"disableAllHooks":true}',
	}
	if self.model ~= nil then
		args[#args + 1] = "--model"
		args[#args + 1] = self.model
	end
	local client = nil
	local ok, usage, observed_at_ms = pcall(function()
		client = client_mod.start({
			args = args,
			dir = self.input.workspace,
			env = self:environment(EMPTY),
			timeout_ms = budget,
		})
		client:initialize(budget)
		local result = client:control({ subtype = "get_usage", skip_behaviors = true }, budget)
		return values.opt(result.response), bcn.now()
	end)
	if client ~= nil then
		pcall(client.aclose, client, self.shutdown_timeout_ms)
	end
	if not ok or not values.is_table(usage) then
		return nil
	end
	if values.opt(usage.rate_limits_available) ~= true then
		return nil
	end
	local limits = values.opt(usage.rate_limits)
	if not values.is_table(limits) then
		return nil
	end
	local windows = {}
	parse_quota_window(nil, 5 * 60, values.opt(limits.five_hour), windows)
	parse_quota_window(nil, WEEK_MINUTES, values.opt(limits.seven_day), windows)
	parse_quota_window("Opus", WEEK_MINUTES, values.opt(limits.seven_day_opus), windows)
	parse_quota_window("Sonnet", WEEK_MINUTES, values.opt(limits.seven_day_sonnet), windows)
	parse_quota_window("OAuth apps", WEEK_MINUTES, values.opt(limits.seven_day_oauth_apps), windows)
	local scoped = values.opt(limits.model_scoped)
	if values.is_table(scoped) and values.is_array(scoped) then
		for i = 1, #scoped do
			local model_win = scoped[i]
			if values.is_table(model_win) then
				local display_name = values.nonempty_string(values.opt(model_win.display_name))
				if display_name ~= nil then
					parse_quota_window(display_name, WEEK_MINUTES, model_win, windows)
				end
			end
		end
	end
	if #windows == 0 then
		return nil
	end
	return {
		observed_at_ms = observed_at_ms or bcn.now(),
		windows = bcn.json.array(windows),
	}
end

function ClaudeCodeHarness:aclose()
	if self.stopping then
		return
	end
	self.stopping = true
	for _, connection in pairs(self.connections) do
		if connection.active_stream ~= nil then
			connection.active_stream.terminal_emitted = true
			connection.active_stream:close()
		end
		self:close_connection(connection, self.shutdown_timeout_ms)
	end
	self.connections = {}
	self.sessions = {}
	self:prune_closing()
	if #self.closing == 0 then
		return
	end
	local deadline = bcn.monotonic_ms() + self.shutdown_timeout_ms
	for i = 1, #self.closing do
		local task = self.closing[i]
		local remaining = deadline - bcn.monotonic_ms()
		if remaining <= 0 or not task.wait(remaining) then
			bcn.log.warning("Forcing Claude Code cleanup at the node shutdown deadline")
			for j = 1, #self.closing do
				self.closing[j].force()
			end
			for j = 1, #self.closing do
				self.closing[j].wait(500)
			end
			break
		end
	end
	self.closing = {}
end

return runtime_mod
