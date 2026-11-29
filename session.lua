-- Persistent ClaudeSession managing turns, stream events, approvals,
-- background tasks, provider-wake lifecycle, and instruction file watching.

local json = require("bazaar.json")
local log = require("bazaar.log")
local task = require("bazaar.task")
local time = require("bazaar.time")
local timers = require("bazaar.timers")
local fsOk, fsMod = pcall(require, "bazaar.fs")
local fs = fsOk and fsMod or nil

local U = require("util")
local P = require("protocol")
local SourceAudit = require("source")
local ClaudeJsonlTransport = require("transport")

local ClaudeSession = {}
ClaudeSession.__index = ClaudeSession

function ClaudeSession.new(opts)
  local self = setmetatable({}, ClaudeSession)
  self.sessionId = opts.sessionId
  self.providerThreadId = opts.providerThreadId
  self.claudeVersion = opts.claudeVersion
  self.claudeVersionParts = opts.claudeVersionParts
  self.model = opts.model or ""
  self.workspace = opts.workspace or ""
  self.env = opts.env or {}
  self.shutdownTimeoutMs = opts.shutdownTimeoutMs
  self.emit = opts.emit

  self.closed = false
  self.broken = false
  self.expiredEmitted = false
  self.closeFinished = false
  self._closingTok = nil
  self._currentRaw = nil

  self.providerCycle = P.newProviderCycleStateMachine()
  self.activeTurn = nil
  self.activeBackgroundTaskIds = {}
  self.pendingApprovals = {} -- toolUseId -> approval envelope (F100)
  self.pendingApprovalsByControlId = {} -- controlRequestId -> toolUseId

  self.watchTimer = nil
  self.watchStopped = false

  self.sourceAudit = SourceAudit.new({
    agentId = opts.agentId,
    sessionId = self.sessionId,
    providerSessionId = self.providerThreadId,
  })

  self.transport = ClaudeJsonlTransport.new({
    args = opts.args,
    cwd = self.workspace,
    env = self.env,
    shutdownTimeoutMs = self.shutdownTimeoutMs,
    sourceAudit = self.sourceAudit,
    onEnvelope = function(envObj)
      self:_handleEnvelope(envObj)
    end,
    onFatalError = function(err)
      self:_handleFatalError(err)
    end,
    onUnexpectedExit = function(err)
      self:_handleUnexpectedExit(err)
    end,
  })

  return self
end

function ClaudeSession:initialize(timeoutMs)
  return self.transport:control({ subtype = "initialize", hooks = json.null }, timeoutMs)
end

function ClaudeSession:_clearPendingApprovals()
  self.pendingApprovals = {}
  self.pendingApprovalsByControlId = {}
end

function ClaudeSession:_emitEvent(ev, rawEnvelope)
  if not self.emit then
    return
  end
  if U.nonEmptyString(self.providerThreadId) then
    if not U.nonEmptyString(ev.providerSessionId) then
      ev.providerSessionId = self.providerThreadId
    end
    if not U.nonEmptyString(ev.providerThreadId) then
      ev.providerThreadId = self.providerThreadId
    end
  end
  local meta = type(ev.metadata) == "table" and ev.metadata or {}
  if meta.provider == nil then
    meta.provider = "claudecode"
  end
  if U.nonEmptyString(self.providerThreadId) and meta.provider_session_id == nil then
    meta.provider_session_id = self.providerThreadId
  end
  if meta.occurred_at_ms == nil then
    meta.occurred_at_ms = time.nowMs()
  end
  local raw = nil
  if rawEnvelope ~= false then
    raw = rawEnvelope ~= nil and rawEnvelope or self._currentRaw
  end
  if type(raw) == "table" then
    local kind = U.nonEmptyString(raw.type)
    local subtype = U.nonEmptyString(raw.subtype)
    if meta.provider_event == nil then
      if kind and subtype then
        meta.provider_event = kind .. "." .. subtype
      elseif kind then
        meta.provider_event = kind
      end
    end
    if meta.raw == nil then
      meta.raw = raw
    end
  end
  ev.metadata = meta
  self.emit(ev)
end

function ClaudeSession:_emitSessionExpired(metadata)
  if self.expiredEmitted or self.transport.stopping then
    return
  end
  self.expiredEmitted = true
  local ev = { type = "session_expired", sessionId = self.sessionId }
  if metadata then
    ev.metadata = metadata
  end
  self:_emitEvent(ev, false)
end

function ClaudeSession:_retireUnusable()
  self.broken = true
  self:_stopWatcher()
  self:_emitSessionExpired({ reason = "process_exited", preserveThread = true })
  if not self.closeFinished and self._closingTok == nil then
    local tok = {}
    self._closingTok = tok
    task.fork(function()
      pcall(function()
        self.transport:close(U.UNUSABLE_CONNECTION_STOP_MS)
      end)
      self.closeFinished = true
      self._closingTok = nil
      task.multi_wakeup(tok)
    end)
  end
end

function ClaudeSession:_closeActiveTurn(turn)
  if self.activeTurn == turn then
    self.activeTurn = nil
    if self.sourceAudit then
      self.sourceAudit.turnId = nil
    end
    self.providerCycle:foregroundClosed()
  end
  if turn.cancelWaitTok ~= nil then
    local ctok = turn.cancelWaitTok
    turn.cancelWaitTok = nil
    task.wakeup(ctok)
  end
  turn.calls = {}
  turn.blockStreamIds = {}
end

function ClaudeSession:_failActiveTurn(turn, opts)
  if not turn or turn.settled then
    return
  end
  turn.settled = true
  turn.acceptingInput = false
  self:_clearPendingApprovals()
  self:_closeActiveTurn(turn)

  local msg = U.nonEmptyString(opts.errorMessage) or "Claude turn failed"
  local reason = opts.failureReason or "execution"
  local reconcile = opts.reconcile == true
  local code = U.nonEmptyString(opts.code)
  local failure = {
    status = "failed",
    failureReason = reason,
    error = msg,
    reconcile = reconcile,
  }
  if code then
    failure.code = code
  end
  if opts.exitCode ~= nil then
    failure.exitCode = opts.exitCode
  end
  turn.outcome = { ok = false, err = msg, failure = failure }
  local ev = {
    type = "turn_failed",
    sessionId = self.sessionId,
    turnId = turn.turnId,
    error = msg,
    failureReason = reason,
  }
  if reconcile then
    ev.reconcile = true
  end
  if code then
    ev.code = code
  end
  if opts.metadata or opts.exitCode ~= nil then
    local meta = type(opts.metadata) == "table" and opts.metadata or {}
    if opts.exitCode ~= nil and meta.exitCode == nil then
      meta.exitCode = opts.exitCode
    end
    ev.metadata = meta
  end
  self:_emitEvent(ev, opts.rawEnvelope)
  task.wakeup(turn.doneTok)
end

function ClaudeSession:_cancelActiveTurn(turn, metadata, rawEnvelope)
  if not turn or turn.settled then
    return
  end
  turn.settled = true
  turn.acceptingInput = false
  self:_clearPendingApprovals()
  self:_closeActiveTurn(turn)

  turn.outcome = { ok = true, value = { status = "cancelled" } }
  local ev = {
    type = "turn_cancelled",
    sessionId = self.sessionId,
    turnId = turn.turnId,
  }
  if metadata then
    ev.metadata = metadata
  end
  self:_emitEvent(ev, rawEnvelope)
  task.wakeup(turn.doneTok)
end

function ClaudeSession:_completeActiveTurn(turn, resultSummary, metadata, rawEnvelope)
  if not turn or turn.settled then
    return
  end
  turn.settled = true
  turn.acceptingInput = false
  self:_clearPendingApprovals()
  self:_closeActiveTurn(turn)

  turn.outcome = { ok = true, value = resultSummary }
  local ev = {
    type = "turn_completed",
    sessionId = self.sessionId,
    turnId = turn.turnId,
  }
  if metadata then
    ev.metadata = metadata
  end
  self:_emitEvent(ev, rawEnvelope)
  task.wakeup(turn.doneTok)
end

function ClaudeSession:_handleFatalError(err)
  self.broken = true
  self:_clearPendingApprovals()
  local classified = P.classifyFailure(err, true)
  if self.activeTurn then
    self:_failActiveTurn(self.activeTurn, {
      errorMessage = classified.error,
      failureReason = classified.failureReason,
      code = classified.code or (classified.failureReason == "protocol" and "protocol" or nil),
      exitCode = classified.exitCode,
      reconcile = classified.reconcile,
    })
  end
  self._currentRaw = nil
  self:_retireUnusable()
end

function ClaudeSession:_handleUnexpectedExit(err)
  self.closed = true
  self.broken = true
  self:_clearPendingApprovals()
  self:_stopWatcher()
  local classified = P.classifyFailure(err, true)
  if self.activeTurn then
    self:_failActiveTurn(self.activeTurn, {
      errorMessage = classified.error,
      failureReason = classified.failureReason,
      code = classified.code,
      exitCode = classified.exitCode,
      reconcile = classified.reconcile,
      rawEnvelope = false,
    })
  end
  self:_emitSessionExpired({ reason = "process_exited", preserveThread = true })
end

function ClaudeSession:_validateSessionId(env)
  if not P.SESSION_SCOPED_ENVELOPES[env.type] then
    return
  end
  if type(env.session_id) ~= "string" then
    error(U.protocolError(env.type .. " envelope requires a session_id"))
  end
  if U.nonEmptyString(self.providerThreadId) and env.session_id ~= self.providerThreadId then
    error(U.protocolError("Claude envelope belongs to another session"))
  end
end

function ClaudeSession:_validateCliVersion(env)
  local actual = env.claude_code_version
  if type(actual) ~= "string" or U.trim(actual) == "" then
    error(U.protocolError(
      "Claude initialization version mismatch: expected " .. self.claudeVersion .. ", got " .. tostring(actual)
    ))
  end
  local parsed = U.parseSemverParts(actual)
  if not parsed or U.compareSemver(parsed, U.MINIMUM_VERSION) < 0 then
    error(U.protocolError(
      "Claude Code " .. actual .. " is below required version " .. U.MINIMUM_VERSION_STR
    ))
  end
  local parsedStr = U.formatSemver(parsed)
  if parsedStr ~= self.claudeVersion then
    error(U.protocolError(
      "Claude initialization version mismatch: expected " .. self.claudeVersion .. ", got " .. actual
    ))
  end
end

function ClaudeSession:_observeBackgroundTasks(env)
  if env.type ~= "system" or env.subtype ~= "background_tasks_changed" then
    return
  end
  if not U.isArray(env.tasks) then
    return
  end
  local nextTasks = {}
  for i = 1, #env.tasks do
    local task = env.tasks[i]
    if U.isPlainObject(task) then
      local taskId = U.nonEmptyString(task.task_id)
      if taskId then
        nextTasks[taskId] = true
      end
    end
  end
  self.activeBackgroundTaskIds = nextTasks
end

function ClaudeSession:_handleIncomingControlRequest(env)
  local controlReqId = U.nonEmptyString(env.request_id)
  if not controlReqId then
    error(U.protocolError("incoming control request requires a request_id"))
  end
  if not self.activeTurn then
    self.transport:replyControlError(controlReqId, "Claude control request has no active turn handler")
    return
  end

  local parseOk, approvalOrErr = pcall(P.parseApprovalRequest, env, self.sessionId, self.activeTurn.turnId)
  if not parseOk then
    log.warn("Claude control request handler failed", {
      provider_request_id = controlReqId,
      error = U.errorMessage(approvalOrErr),
    })
    self.transport:replyControlError(controlReqId, U.errorMessage(approvalOrErr))
    return
  end
  local approval = approvalOrErr

  self.pendingApprovals[approval.toolUseId] = approval
  self.pendingApprovalsByControlId[approval.controlRequestId] = approval.toolUseId

  self:_emitEvent({
    type = "approval_requested",
    sessionId = self.sessionId,
    turnId = self.activeTurn.turnId,
    requestId = approval.request.requestId,
    title = approval.title,
    description = approval.description,
    action = approval.toolName,
    allowedScopes = json.array({ "once" }),
    details = approval.request.details,
  }, env)
end

function ClaudeSession:_handleControlCancelRequest(env)
  local controlReqId = U.nonEmptyString(env.request_id)
  local toolUseId = controlReqId and self.pendingApprovalsByControlId[controlReqId] or nil
  if toolUseId and self.pendingApprovals[toolUseId] then
    self.pendingApprovalsByControlId[controlReqId] = nil
    self.pendingApprovals[toolUseId] = nil
    self:_emitEvent({
      type = "approval_cancelled",
      sessionId = self.sessionId,
      turnId = self.activeTurn and self.activeTurn.turnId or "",
      requestId = toolUseId,
    }, env)
  end
end

function ClaudeSession:_handleConversationReset(env)
  if type(env.session_id) == "string" and U.nonEmptyString(self.providerThreadId) and env.session_id ~= self.providerThreadId then
    error(U.protocolError("Claude envelope belongs to another session"))
  end
  if self.activeTurn then
    self:_failActiveTurn(self.activeTurn, {
      errorMessage = "Claude conversation was reset",
      failureReason = "connection_lost",
      reconcile = true,
      rawEnvelope = env,
    })
  end
  self:_retireUnusable()
end

function ClaudeSession:_handleEnvelope(env)
  self._currentRaw = env
  self:_handleEnvelopeBody(env)
  self._currentRaw = nil
end

function ClaudeSession:_handleEnvelopeBody(env)
  if env.type == "control_request" then
    self:_handleIncomingControlRequest(env)
    return
  end
  if env.type == "control_cancel_request" then
    self:_handleControlCancelRequest(env)
    return
  end

  -- Background task tracking runs across both idle and active turns.
  self:_observeBackgroundTasks(env)

  -- Conversation reset retires the session immediately.
  if env.type == "conversation_reset" or (env.type == "system" and env.subtype == "conversation_reset") then
    self:_handleConversationReset(env)
    return
  end

  -- System init can arrive before or during a turn; enforce version & model update.
  if env.type == "system" and env.subtype == "init" then
    self:_validateSessionId(env)
    self:_validateCliVersion(env)
    local model = U.nonEmptyString(env.model)
    if model then
      self.model = model
      self:_emitEvent({
        type = "model_updated",
        sessionId = self.sessionId,
        turnId = self.activeTurn and self.activeTurn.turnId or "",
        model = self.model,
      })
    end
    return
  end

  -- Provider-wake state transitions (matching 0.3 client.py:434-468).
  local origin = P.originKind(env)
  if env.type == "system" and env.subtype == "task_notification" then
    self.providerCycle:providerWakeStarted()
  elseif env.type == "user" and origin ~= nil and origin ~= "human" then
    self.providerCycle:providerWakeStarted()
  end

  local turn = self.activeTurn
  if turn and self.providerCycle:providerWakeAdopted() then
    turn.adoptedProviderWake = true
  end

  if turn then
    self:_validateSessionId(env)

    if env.type == "result" then
      if origin == nil or origin == "human" or turn.adoptedProviderWake then
        turn.bufferedResult = env
      end
    elseif env.type == "command_lifecycle" then
      local cmdUuid = U.nonEmptyString(env.command_uuid)
      if P.LIFECYCLE_SETTLED_STATES[env.state] and cmdUuid then
        turn.pendingHumanMessages[cmdUuid] = nil
      end
    else
      self:_dispatchTurnEnvelope(turn, env)
    end

    if turn.bufferedResult ~= nil and next(turn.pendingHumanMessages) == nil then
      turn.acceptingInput = false
      local resultEnv = turn.bufferedResult
      turn.bufferedResult = nil
      self:_handleResultEnvelope(turn, resultEnv)
    end
  end

  if env.type == "result" and origin ~= nil and origin ~= "human" then
    self.providerCycle:providerWakeFinished()
  end
end

function ClaudeSession:_dispatchTurnEnvelope(turn, env)
  local kind = env.type
  if kind == "stream_event" then
    self:_handleStreamEvent(turn, env)
  elseif kind == "assistant" then
    self:_handleAssistantEnvelope(turn, env)
  elseif kind == "user" then
    self:_handleUserEnvelope(turn, env)
  elseif kind == "system" then
    self:_handleSystemEnvelope(turn, env)
  elseif kind == "rate_limit_event" then
    return
  else
    log.debug("skipping unknown Claude envelope type", { providerType = kind })
  end
end

function ClaudeSession:_handleStreamEvent(turn, env)
  local rawEvent = env.event
  if not U.isPlainObject(rawEvent) then
    error(U.protocolError("stream event requires an event object"))
  end
  local eventType = rawEvent.type
  if eventType == "content_block_start" then
    local block = rawEvent.content_block
    if U.isPlainObject(block) and block.type == "tool_use" then
      local idx = rawEvent.index
      local blockId = U.nonEmptyString(block.id)
      if U.isStrictInteger(idx) and blockId then
        turn.blockStreamIds[math.tointeger(idx) or idx] = blockId
      end
    end
    return
  end
  if eventType == "content_block_stop" then
    local idx = rawEvent.index
    if U.isStrictInteger(idx) then
      turn.blockStreamIds[math.tointeger(idx) or idx] = nil
    end
    return
  end
  if eventType ~= "content_block_delta" then
    return
  end

  local delta = rawEvent.delta
  if not U.isPlainObject(delta) then
    error(U.protocolError("content block delta requires delta"))
  end
  local deltaType = delta.type
  local index = U.isStrictInteger(rawEvent.index) and (math.tointeger(rawEvent.index) or rawEvent.index) or nil

  if deltaType == "input_json_delta" then
    local partial = delta.partial_json
    local callId = (index ~= nil and turn.blockStreamIds[index] or nil) or P.streamId(env)
    if callId and type(partial) == "string" and #partial > 0 then
      self:_emitEvent({
        type = "tool_delta",
        sessionId = self.sessionId,
        turnId = turn.turnId,
        toolCallId = callId,
        text = partial,
        metadata = { kind = "input" },
      })
    end
    return
  end
  if deltaType == "signature_delta" then
    return
  end
  if deltaType == "text_delta" then
    if type(delta.text) == "string" and #delta.text > 0 then
      local out = {
        type = "content_delta",
        sessionId = self.sessionId,
        turnId = turn.turnId,
        text = delta.text,
      }
      if index ~= nil then
        out.metadata = { index = index }
      end
      self:_emitEvent(out)
    end
    return
  end
  if deltaType == "thinking_delta" then
    if type(delta.thinking) == "string" and #delta.thinking > 0 then
      local metadata = { kind = "reasoning_text" }
      if index ~= nil then
        metadata.index = index
      end
      self:_emitEvent({
        type = "thought_delta",
        sessionId = self.sessionId,
        turnId = turn.turnId,
        text = delta.thinking,
        metadata = metadata,
      })
    end
    return
  end
  if deltaType == "summary_text_delta" then
    if type(delta.text) == "string" and #delta.text > 0 then
      local metadata = { kind = "reasoning_summary" }
      if index ~= nil then
        metadata.index = index
      end
      self:_emitEvent({
        type = "thought_delta",
        sessionId = self.sessionId,
        turnId = turn.turnId,
        text = delta.text,
        metadata = metadata,
      })
    end
  end
end

function ClaudeSession:_handleAssistantEnvelope(turn, env)
  local rawMessage = env.message
  if not U.isPlainObject(rawMessage) then
    error(U.protocolError("assistant envelope requires a message"))
  end
  local content = rawMessage.content
  if not U.isArray(content) then
    error(U.protocolError("assistant message content must be a list"))
  end
  local parentCallId = U.nonEmptyString(env.parent_tool_use_id)
  for i = 1, #content do
    local block = content[i]
    if U.isPlainObject(block) and block.type == "tool_use" then
      local callId = U.nonEmptyString(block.id)
      local name = U.nonEmptyString(block.name)
      if not callId or not name then
        error(U.protocolError("tool use requires id and name"))
      end
      local toolInput = block.input
      turn.calls[callId] = {
        name = name,
        input = toolInput,
        startedMs = U.nowMonotonicMs(),
      }
      local metadata = { detail = P.buildToolDetail(name, toolInput, nil, nil) }
      if parentCallId then
        metadata.parentCallId = parentCallId
      end
      self:_emitEvent({
        type = "tool_started",
        sessionId = self.sessionId,
        turnId = turn.turnId,
        toolName = name,
        toolCallId = callId,
        metadata = metadata,
      })
    end
  end
end

function ClaudeSession:_handleUserEnvelope(turn, env)
  local rawMessage = env.message
  local content = U.isPlainObject(rawMessage) and rawMessage.content or nil
  local parentCallId = U.nonEmptyString(env.parent_tool_use_id)
  local emittedToolResult = false

  if U.isArray(content) then
    for i = 1, #content do
      local block = content[i]
      if U.isPlainObject(block) and block.type == "tool_result" then
        emittedToolResult = true
        local callId = U.nonEmptyString(block.tool_use_id)
        if not callId then
          error(U.protocolError("tool result requires a tool_use_id"))
        end
        local isError = block.is_error
        if not U.isNull(isError) and type(isError) ~= "boolean" then
          error(U.protocolError("tool result is_error must be a boolean"))
        end
        local output = U.isNull(block.content) and nil or block.content
        local tracked = turn.calls[callId]
        turn.calls[callId] = nil

        local name = tracked and tracked.name or callId
        local input = tracked and tracked.input or nil
        local durationMs = tracked and math.max(0, U.nowMonotonicMs() - tracked.startedMs) or nil

        local metadata = {
          isError = (isError == true),
          detail = P.buildToolDetail(name, input, output, env.tool_use_result),
        }
        if durationMs ~= nil then
          metadata.durationMs = durationMs
        end
        if parentCallId then
          metadata.parentCallId = parentCallId
        end

        local ev = {
          type = (isError == true) and "tool_failed" or "tool_completed",
          sessionId = self.sessionId,
          turnId = turn.turnId,
          toolName = name,
          toolCallId = callId,
          metadata = metadata,
        }
        if isError == true then
          ev.error = U.nonEmptyString(P.contentText(output)) or "tool failed"
        end
        self:_emitEvent(ev)
      end
    end
  end

  if not emittedToolResult and not U.isNull(env.tool_use_result) then
    local callId = P.streamId(env)
    local text = P.contentText(env.tool_use_result)
    if callId and U.nonEmptyString(text) then
      self:_emitEvent({
        type = "tool_delta",
        sessionId = self.sessionId,
        turnId = turn.turnId,
        toolCallId = callId,
        text = text,
        metadata = { kind = "progress" },
      })
    end
  end
end

function ClaudeSession:_handleSystemEnvelope(turn, env)
  local subtype = env.subtype
  if subtype == "compact_boundary" then
    self:_emitEvent({
      type = "context_compaction_completed",
      sessionId = self.sessionId,
      turnId = turn.turnId,
      metadata = { compactionId = P.streamId(env) or "" },
    })
    return
  end
  if subtype == "task_started" then
    local callId = U.nonEmptyString(env.task_id) or P.streamId(env)
    if not callId then
      return
    end
    local description = U.nonEmptyString(env.description)
    local taskType = U.nonEmptyString(env.task_type)
    local parentCallId = U.nonEmptyString(env.parent_tool_use_id)
    local detail
    if taskType == "local_agent" then
      detail = { kind = "agent", description = description }
    else
      detail = { kind = "other", name = taskType or "task", input = description }
    end
    local metadata = { detail = detail }
    if parentCallId then
      metadata.parentCallId = parentCallId
    end
    self:_emitEvent({
      type = "tool_started",
      sessionId = self.sessionId,
      turnId = turn.turnId,
      toolName = "task",
      toolCallId = callId,
      metadata = metadata,
    })
    return
  end
  if subtype == "tool_progress" or subtype == "task_notification" or subtype == "task_updated" then
    local callId = U.nonEmptyString(env.task_id) or P.streamId(env)
    local summary = U.nonEmptyString(env.summary)
    if callId and summary then
      self:_emitEvent({
        type = "tool_delta",
        sessionId = self.sessionId,
        turnId = turn.turnId,
        toolCallId = callId,
        text = summary,
        metadata = { kind = "progress", subtype = subtype },
      })
    end
  end
end

function ClaudeSession:_handleResultEnvelope(turn, env)
  self._currentRaw = env
  if type(env.subtype) ~= "string" or type(env.is_error) ~= "boolean" then
    error(U.protocolError("Claude result fields are invalid"))
  end
  local intFields = { "duration_ms", "duration_api_ms", "num_turns" }
  for i = 1, #intFields do
    local field = intFields[i]
    if not U.isStrictInteger(env[field]) then
      error(U.protocolError("Claude result " .. field .. " is invalid"))
    end
  end

  local origin = P.originKind(env)
  if origin ~= nil and origin ~= "human" and not turn.adoptedProviderWake then
    return
  end

  local usage = env.usage
  local modelUsage = env.modelUsage
  local cost = env.total_cost_usd
  local hasUsage = not U.isNull(usage)
  local hasModelUsage = not U.isNull(modelUsage)
  local hasCost = not U.isNull(cost)

  if hasUsage and not U.isPlainObject(usage) then
    error(U.protocolError("Claude result usage must be an object"))
  end
  if hasModelUsage and not U.isPlainObject(modelUsage) then
    error(U.protocolError("Claude result modelUsage must be an object"))
  end
  if hasCost and not U.isFiniteNumber(cost) then
    error(U.protocolError("Claude result total_cost_usd must be numeric"))
  end

  -- 0.3 parity (events.py:329-355, F102): ONLY modelUsage populates session totals;
  -- when modelUsage is absent, leave total unset (json.null) and report single-turn usage
  -- exclusively in last while preserving total_cost_usd as cumulative cost.
  if hasUsage or hasModelUsage or hasCost then
    local last = hasUsage and P.parseTurnUsage(usage) or nil
    local usagePayload = {
      total = hasModelUsage and P.parseSessionUsage(modelUsage) or json.null,
    }
    if last then
      usagePayload.last = last
    end
    if hasCost then
      usagePayload.costUsd = tonumber(cost)
    elseif hasModelUsage then
      usagePayload.costUsd = json.null
    end
    self:_emitEvent({
      type = "usage_updated",
      sessionId = self.sessionId,
      turnId = turn.turnId,
      model = self.model,
      usage = usagePayload,
    }, env)
  end

  local metadata = P.buildResultMetadata(env)

  if turn.cancelling then
    self:_cancelActiveTurn(turn, metadata, env)
    return
  end

  if U.isJsTruthy(env.deferred_tool_use) then
    self:_failActiveTurn(turn, {
      errorMessage = "Claude deferred a tool without executing it",
      failureReason = "execution",
      code = "provider_deferred",
      reconcile = false,
      metadata = metadata,
      rawEnvelope = env,
    })
    return
  end

  local hasErrors = U.isArray(env.errors) and #env.errors > 0
  if env.subtype ~= "success" or env.is_error == true or hasErrors or U.isJsTruthy(env.api_error_status) then
    self:_failActiveTurn(turn, {
      errorMessage = P.extractResultError(env),
      failureReason = "execution",
      code = "provider_failed",
      reconcile = false,
      metadata = metadata,
      rawEnvelope = env,
    })
    return
  end

  self:_completeActiveTurn(turn, {
    subtype = env.subtype,
    numTurns = env.num_turns,
    durationMs = env.duration_ms,
  }, metadata, env)
end

-- ---------------------------------------------------------------------------
-- Turn lifecycle, steering, cancellation, approvals & background jobs
-- ---------------------------------------------------------------------------

function ClaudeSession:startTurn(input)
  if self.closed or self.broken or self.transport.exited then
    return {
      status = "failed",
      failureReason = "unavailable",
      error = "claudecode: session " .. tostring(self.sessionId) .. " is not open",
      reconcile = true,
    }
  end
  if self.activeTurn ~= nil then
    return {
      status = "failed",
      failureReason = "state_mismatch",
      error = "claudecode: session " .. tostring(self.sessionId) .. " already has an active turn: " .. tostring(self.activeTurn.turnId),
      reconcile = false,
    }
  end

  local turnId = (type(input) == "table" and not U.isNull(input.turnId)) and tostring(input.turnId) or ""
  local messageId = U.randomUUID()
  local doneTok = {}

  local adoptedProviderWake = self.providerCycle:foregroundOpened()
  local turn = {
    turnId = turnId,
    adoptedProviderWake = adoptedProviderWake,
    pendingHumanMessages = { [messageId] = true },
    acceptingInput = true,
    bufferedResult = nil,
    cancelling = false,
    cancelWaitTok = nil,
    calls = {},
    blockStreamIds = {},
    settled = false,
    doneTok = doneTok,
    outcome = nil,
  }
  self.activeTurn = turn
  self._currentRaw = {}
  if self.sourceAudit then
    self.sourceAudit.turnId = turnId
  end

  local inputText = (type(input) == "table" and not U.isNull(input.inputText)) and tostring(input.inputText) or ""
  local sendOk, sendErr = pcall(function()
    self.transport:sendEnvelope(P.buildUserEnvelope(inputText, messageId))
  end)
  if not sendOk then
    turn.pendingHumanMessages[messageId] = nil
    local classified = P.classifyFailure(sendErr, true)
    local defaultCode = classified.failureReason == "protocol" and "protocol"
      or (classified.failureReason == "execution" and "provider_failed" or "provider_unknown")
    self:_failActiveTurn(turn, {
      errorMessage = classified.error,
      failureReason = classified.failureReason,
      code = classified.code or defaultCode,
      exitCode = classified.exitCode,
      reconcile = classified.reconcile,
      rawEnvelope = {},
    })
    self:_retireUnusable()
  else
    self:_emitEvent({
      type = "turn_started",
      sessionId = self.sessionId,
      turnId = turnId,
      metadata = {
        provider_thread_id = self.providerThreadId,
      },
    }, {})
  end

  if not turn.settled then
    task.wait(doneTok)
  end
  local outcome = turn.outcome
  if not outcome or not outcome.ok then
    if outcome and type(outcome.failure) == "table" then
      return outcome.failure
    end
    return {
      status = "failed",
      failureReason = "execution",
      error = U.errorMessage(outcome and outcome.err or "Claude turn failed"),
      reconcile = false,
    }
  end
  return outcome.value
end

function ClaudeSession:steerTurn(turnId, inputText)
  if self.closed or self.broken or self.transport.exited then
    return false
  end
  local turn = self.activeTurn
  if not turn or not turn.acceptingInput or turn.settled then
    return false
  end
  if U.nonEmptyString(turnId) and U.nonEmptyString(turn.turnId) and turn.turnId ~= turnId then
    return false
  end

  local messageId = U.randomUUID()
  local text = (not U.isNull(inputText)) and tostring(inputText) or ""
  turn.pendingHumanMessages[messageId] = true
  local ok = pcall(function()
    self.transport:sendEnvelope(P.buildUserEnvelope(text, messageId))
  end)
  if not ok then
    turn.pendingHumanMessages[messageId] = nil
    return false
  end
  return true
end

function ClaudeSession:cancelTurn(turnId)
  if self.closed or self.transport.exited then
    return
  end
  local turn = self.activeTurn
  if turn and U.nonEmptyString(turnId) and U.nonEmptyString(turn.turnId) and turn.turnId ~= turnId then
    return
  end

  if turn then
    turn.cancelling = true
    turn.acceptingInput = false
  end

  -- Unblock any pending permission prompt so the CLI can process interrupt cleanly.
  local pendingList = {}
  for _, approval in pairs(self.pendingApprovals) do
    pendingList[#pendingList + 1] = approval
  end
  self:_clearPendingApprovals()
  for i = 1, #pendingList do
    local approval = pendingList[i]
    self.transport:replyControlSuccessDetached(approval.controlRequestId, {
      behavior = "deny",
      message = "Turn cancelled.",
    })
  end

  local controlTimeoutMs = math.min(self.shutdownTimeoutMs, U.INTERRUPT_CONTROL_TIMEOUT_MS)
  local ok, err = pcall(function()
    self.transport:control({ subtype = "interrupt" }, controlTimeoutMs)
  end)
  if not ok then
    log.debug("claude interrupt control failed", {
      sessionId = self.sessionId,
      error = U.errorMessage(err),
    })
  end

  -- Fallback so startTurn never hangs if CLI never emits a terminal result after interrupt.
  if turn and not turn.settled and not self.closed then
    if turn.cancelWaitTok ~= nil then
      local prevTok = turn.cancelWaitTok
      turn.cancelWaitTok = nil
      task.wakeup(prevTok)
    end
    local ctok = {}
    turn.cancelWaitTok = ctok
    pcall(task.wait, ctok, U.CANCEL_RESULT_FALLBACK_MS)
    if turn.cancelWaitTok == ctok then
      turn.cancelWaitTok = nil
    end
    if not turn.settled and not self.closed then
      if turn.bufferedResult ~= nil then
        local resultEnv = turn.bufferedResult
        turn.bufferedResult = nil
        turn.pendingHumanMessages = {}
        local resOk, resErr = pcall(function()
          self:_handleResultEnvelope(turn, resultEnv)
        end)
        if not resOk then
          local classified = P.classifyFailure(resErr, true)
          self:_failActiveTurn(turn, {
            errorMessage = classified.error,
            failureReason = classified.failureReason,
            code = classified.code,
            exitCode = classified.exitCode,
            reconcile = classified.reconcile,
            rawEnvelope = resultEnv,
          })
          self:_retireUnusable()
        end
      else
        self:_cancelActiveTurn(turn, nil, false)
        self:_retireUnusable()
      end
    end
  end
end

function ClaudeSession:respondApproval(requestId, decision, reason)
  if self.closed or self.broken or self.transport.exited then
    return
  end
  local pending = self.pendingApprovals[requestId]
  if not pending then
    return
  end
  local payload = P.buildApprovalResponse(pending, requestId, decision, reason)
  self.pendingApprovals[requestId] = nil
  self.pendingApprovalsByControlId[pending.controlRequestId] = nil

  self.transport:replyControlSuccess(pending.controlRequestId, payload, 10000)
end

function ClaudeSession:hasBackgroundJob()
  if self.closed or self.broken or self.transport.exited then
    return false
  end
  return next(self.activeBackgroundTaskIds) ~= nil or self.providerCycle:providerWakeActive()
end

-- ---------------------------------------------------------------------------
-- Instruction file watcher via bazaar.fs.stat + bazaar.timers
-- ---------------------------------------------------------------------------

function ClaudeSession:startInstructionWatcher()
  if not fs or type(fs.stat) ~= "function" then
    return
  end

  local candidates = {}
  local ws = self.workspace:gsub("/+$", "")
  local filenames = { "AGENTS.md", "CLAUDE.md" }
  for i = 1, #filenames do
    local filename = filenames[i]
    candidates[#candidates + 1] = (ws ~= "") and (ws .. "/" .. filename) or filename
  end

  local configDirRaw = U.nonEmptyString(self.env.CLAUDE_CONFIG_DIR)
  local configDir = configDirRaw and configDirRaw:gsub("/+$", "") or "~/.claude"
  if
    configDirRaw
    and not configDir:match("^/")
    and not configDir:match("^~")
    and not configDir:match("^[A-Za-z]:")
    and ws ~= ""
  then
    configDir = ws .. "/" .. configDir
  end
  for i = 1, #filenames do
    candidates[#candidates + 1] = configDir .. "/" .. filenames[i]
  end

  local baseline = {}
  local baselineCount = 0
  for i = 1, #candidates do
    local filePath = candidates[i]
    local ok, st = pcall(fs.stat, filePath)
    if ok then
      if baseline[filePath] == nil then
        baselineCount = baselineCount + 1
      end
      baseline[filePath] = U.statFingerprint(st)
    end
  end

  if baselineCount == 0 or self.closed or self.watchStopped then
    return
  end

  task.fork(function()
    pcall(self._runWatchLoop, self, baseline)
  end)
end

function ClaudeSession:_runWatchLoop(baseline)
  while not self.watchStopped and not self.closed and not self.broken and not self.expiredEmitted do
    local timer <close> = timers.create(U.WATCH_POLL_INTERVAL_MS)
    self.watchTimer = timer
    local waitOk = pcall(timer.wait, timer)
    if self.watchTimer == timer then
      self.watchTimer = nil
    end
    if not waitOk then
      return
    end
    if self.watchStopped or self.closed or self.broken or self.expiredEmitted then
      return
    end
    for filePath, prevFingerprint in pairs(baseline) do
      if self.watchStopped or self.closed or self.expiredEmitted then
        return
      end
      local ok, st = pcall(fs.stat, filePath)
      if ok then
        local nextFingerprint = U.statFingerprint(st)
        if nextFingerprint ~= prevFingerprint then
          self:_emitSessionExpired({ reason = "instructions_changed", path = filePath })
          return
        end
      end
    end
  end
end

function ClaudeSession:_stopWatcher()
  self.watchStopped = true
  if self.watchTimer then
    local tm = self.watchTimer
    self.watchTimer = nil
    pcall(tm.cancel, tm)
  end
end

function ClaudeSession:close()
  self.closed = true
  self:_stopWatcher()
  self:_clearPendingApprovals()
  if self.activeTurn and not self.activeTurn.settled then
    local turn = self.activeTurn
    if turn.cancelling then
      self:_cancelActiveTurn(turn, nil, false)
    else
      self:_failActiveTurn(turn, {
        errorMessage = "claudecode: session " .. tostring(self.sessionId) .. " closed",
        failureReason = "connection_lost",
        reconcile = true,
        rawEnvelope = false,
      })
    end
  end
  if self.closeFinished then
    return
  end
  if self._closingTok ~= nil then
    task.multi_wait(self._closingTok)
    return
  end
  local tok = {}
  self._closingTok = tok
  pcall(function()
    self.transport:close(self.shutdownTimeoutMs)
  end)
  self.closeFinished = true
  self._closingTok = nil
  task.multi_wakeup(tok)
end

return ClaudeSession
