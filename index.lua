-- Official Claude Code CLI (stream-json) harness plugin for Bazaar Compute 0.4 (Lua 5.5 / moelua).

local json = require("bazaar.json")
local time = require("bazaar.time")

local U = require("util")
local P = require("protocol")
local ClaudeJsonlTransport = require("transport")
local ClaudeSession = require("session")

local sessions = {}
local sessionSpecs = {}
local reconcilingSessions = {}

local function normalizeInstructions(raw)
  if U.isArray(raw) then
    local parts = {}
    for i = 1, #raw do
      if not U.isNull(raw[i]) then
        parts[#parts + 1] = tostring(raw[i])
      end
    end
    return table.concat(parts, "\n\n")
  end
  if not U.isNull(raw) then
    return tostring(raw)
  end
  return ""
end

local function inspect(ctx, config)
  local cfg = type(config) == "table" and config or {}
  local env = U.buildEnv(cfg, {})
  local workspace = (type(ctx) == "table" and U.nonEmptyString(ctx.workspace)) or ""
  -- 0.3 parity (F104, inspection.py:39-62): each stage (version check, process start,
  -- initialize, list_models, mcp_status) receives the full timeout budget independently.
  local stageTimeoutMs = U.resolveInspectTimeoutMs(ctx)
  local shutdownMs = U.resolveShutdownTimeoutMs(cfg)
  local stopTimeoutMs = (type(ctx) == "table" and not U.isNull(ctx.timeoutMs))
    and stageTimeoutMs
    or shutdownMs

  local version = nil
  local transport = nil

  local ok, resultOrErr = pcall(function()
    local ver = U.checkClaudeVersion(env, workspace, stageTimeoutMs)
    version = ver.version

    transport = ClaudeJsonlTransport.new({
      args = json.array({
        "-p",
        "--input-format", "stream-json",
        "--output-format", "stream-json",
        "--verbose",
      }),
      cwd = workspace,
      env = env,
      shutdownTimeoutMs = stopTimeoutMs,
      onEnvelope = function(envObj)
        if transport and envObj.type == "control_request" and U.nonEmptyString(envObj.request_id) then
          transport:replyControlError(envObj.request_id, "Unsupported control request subtype")
        end
      end,
    })

    local initialized = transport:control(
      { subtype = "initialize", hooks = json.null },
      stageTimeoutMs
    )
    local modelsRes = transport:control(
      { subtype = "list_models" },
      stageTimeoutMs
    )
    local mcpRes = transport:control(
      { subtype = "mcp_status" },
      stageTimeoutMs
    )

    return {
      available = true,
      version = version,
      models = P.readModelsFromList(type(modelsRes) == "table" and modelsRes.response or nil),
      skills = P.readSkillsFromInit(initialized),
      mcpServers = P.readMcpServersFromStatus(type(mcpRes) == "table" and mcpRes.response or nil),
    }
  end)

  if transport then
    pcall(function()
      transport:close(stopTimeoutMs)
    end)
  end

  if ok then
    return resultOrErr
  end

  local failed = {
    available = (version ~= nil),
    models = json.array(),
    skills = json.array(),
    mcpServers = json.array(),
    error = U.errorMessage(resultOrErr),
  }
  if version ~= nil then
    failed.version = version
  end
  return failed
end

local function readQuota(ctx, config)
  local cfg = type(config) == "table" and config or {}
  local env = U.buildEnv(cfg, {})
  local workspace = (type(ctx) == "table" and U.nonEmptyString(ctx.workspace)) or ""
  -- 0.3 parity (F104, runtime.py:183-189): process start, initialize, and get_usage
  -- each receive the full startup timeout budget independently.
  local stageTimeoutMs = U.resolveInspectTimeoutMs(ctx)
  local shutdownMs = U.resolveShutdownTimeoutMs(cfg)

  local args = json.array({
    "-p",
    "--input-format", "stream-json",
    "--output-format", "stream-json",
    "--verbose",
    "--no-session-persistence",
    "--strict-mcp-config",
    "--settings", '{"disableAllHooks":true}',
  })
  local model = U.readStringOption(cfg, "model", "model")
  if model then
    args[#args + 1] = "--model"
    args[#args + 1] = model
  end

  local transport = nil
  local ok, snap = pcall(function()
    transport = ClaudeJsonlTransport.new({
      args = args,
      cwd = workspace,
      env = env,
      shutdownTimeoutMs = shutdownMs,
      onEnvelope = function(envObj)
        if transport and envObj.type == "control_request" and U.nonEmptyString(envObj.request_id) then
          transport:replyControlError(envObj.request_id, "Unsupported control request subtype")
        end
      end,
    })

    transport:control(
      { subtype = "initialize", hooks = json.null },
      stageTimeoutMs
    )
    local usageRes = transport:control(
      { subtype = "get_usage", skip_behaviors = true },
      stageTimeoutMs
    )
    local observedAtMs = time.nowMs()
    return P.parseQuotaSnapshot(type(usageRes) == "table" and usageRes.response or nil, observedAtMs)
  end)

  if transport then
    pcall(function()
      transport:close(shutdownMs)
    end)
  end

  if ok then
    return snap
  end
  return nil
end

local function spawnInitializedSession(spec, providerThreadId, resume, timeoutMs)
  local deadlineMs = U.nowMonotonicMs() + timeoutMs
  local versionInfo = U.checkClaudeVersion(spec.env, spec.workspace, U.remainingMs(deadlineMs))
  local args = U.buildSessionArgs({
    instructions = spec.instructions,
    settingsJson = spec.settingsJson,
    permissionMode = spec.permissionMode,
    sessionId = (not resume) and providerThreadId or nil,
    resumeId = resume and providerThreadId or nil,
    model = spec.model,
    effort = spec.effort,
  })
  local sess = ClaudeSession.new({
    agentId = spec.agentId,
    sessionId = spec.sessionId,
    providerThreadId = providerThreadId,
    claudeVersion = versionInfo.version,
    claudeVersionParts = versionInfo.parts,
    model = spec.model or "",
    workspace = spec.workspace,
    env = spec.env,
    args = args,
    shutdownTimeoutMs = spec.shutdownMs,
    emit = spec.emit,
  })
  local initOk, initErr = pcall(function()
    sess:initialize(U.remainingMs(deadlineMs))
  end)
  if not initOk then
    pcall(function()
      sess:close()
    end)
    error(initErr)
  end
  return sess, versionInfo
end

local function openSession(_ctx, config, input, emit)
  local cfg = type(config) == "table" and config or {}
  local inp = type(input) == "table" and input or {}

  local startupMs = U.resolveStartupTimeoutMs(cfg, inp)
  local shutdownMs = U.resolveShutdownTimeoutMs(cfg, inp)

  local resumeId = U.nonEmptyString(inp.resumeSessionId)
  local providerThreadId = resumeId or U.randomUUID()
  local sessionId = U.nonEmptyString(inp.sessionId) or providerThreadId

  local prevRec = reconcilingSessions[sessionId]
  if prevRec then
    prevRec.closed = true
    reconcilingSessions[sessionId] = nil
    local recSess = prevRec.sess
    prevRec.sess = nil
    if recSess then
      pcall(function()
        recSess:close()
      end)
    end
  end
  local existing = sessions[sessionId]
  if existing then
    sessions[sessionId] = nil
    pcall(function()
      existing:close()
    end)
  end

  local workspace = U.nonEmptyString(inp.workspace) or ""
  local env = U.buildEnv(cfg, inp.env)
  local agentId = type(inp.env) == "table" and U.nonEmptyString(inp.env.BCN_AGENT_ID) or nil
  local model = U.readStringOption(cfg, "model", "model")
  local effort = U.readStringOption(cfg, "effort", "effort")
  local permissionMode = (inp.sandboxPolicy == "danger-full-access") and "bypassPermissions" or "default"
  local settingsJson = json.encode(U.buildSandboxSettings(inp.sandboxPolicy))
  local instructions = normalizeInstructions(inp.instructions)

  local spec = {
    agentId = agentId,
    sessionId = sessionId,
    providerThreadId = providerThreadId,
    workspace = workspace,
    env = env,
    model = model,
    effort = effort,
    permissionMode = permissionMode,
    settingsJson = settingsJson,
    instructions = instructions,
    startupMs = startupMs,
    shutdownMs = shutdownMs,
    emit = emit,
  }
  sessionSpecs[sessionId] = spec

  local openOk, sessOrErr, versionInfo = pcall(spawnInitializedSession, spec, providerThreadId, resumeId ~= nil, startupMs)
  if not openOk then
    if sessionSpecs[sessionId] == spec then
      sessionSpecs[sessionId] = nil
    end
    -- 0.3 parity (F103, runtime.py:2580-2583): return structured failure with needs_reconciliation=false.
    local failed = P.classifyFailure(sessOrErr, false)
    failed.sessionId = sessionId
    return failed
  end
  local sess = sessOrErr
  if sessionSpecs[sessionId] ~= spec then
    pcall(function()
      sess:close()
    end)
    return {
      status = "failed",
      sessionId = sessionId,
      failureReason = "unavailable",
      error = "Claude Code session was closed during open",
      reconcile = false,
    }
  end

  sessions[sessionId] = sess
  sess:startInstructionWatcher()

  if emit then
    emit({
      type = "session_started",
      sessionId = sessionId,
      providerThreadId = providerThreadId,
      model = sess.model,
      metadata = {
        providerThreadId = providerThreadId,
        claudeVersion = versionInfo.version,
      },
    })
  end

  return {
    sessionId = sessionId,
    providerSessionId = providerThreadId,
    providerThreadId = providerThreadId,
    model = sess.model,
  }
end

-- 0.3 parity (contrib-claudecode/runtime.py:264-319): stop the existing process and reopen
-- a fresh Claude Code CLI connection resuming the same providerThreadId.
local function reconcileSession(sessionId, input)
  if reconcilingSessions[sessionId] ~= nil then
    return {
      status = "failed",
      sessionId = tostring(sessionId or ""),
      failureReason = "unavailable",
      error = "Claude Code session reconciliation is already in progress",
      reconcile = true,
    }
  end
  local inp = type(input) == "table" and input or {}
  local spec = sessionSpecs[sessionId]
  local existing = sessions[sessionId]
  sessions[sessionId] = nil

  local providerThreadId = (existing and U.nonEmptyString(existing.providerThreadId))
    or (spec and U.nonEmptyString(spec.providerThreadId))
    or U.nonEmptyString(inp.providerThreadId)
    or U.nonEmptyString(inp.providerSessionId)
    or nil

  if not providerThreadId then
    if existing then
      pcall(function()
        existing:close()
      end)
    end
    return {
      status = "failed",
      sessionId = tostring(sessionId or ""),
      failureReason = "state_mismatch",
      error = "cannot reconcile without a provider thread",
      reconcile = false,
    }
  end
  if not spec then
    if existing then
      pcall(function()
        existing:close()
      end)
    end
    return {
      status = "failed",
      sessionId = tostring(sessionId or ""),
      failureReason = "unavailable",
      error = "No session input owns this Claude Code session",
      reconcile = false,
    }
  end

  local rec = {
    spec = spec,
    sess = existing,
    closed = false,
  }
  reconcilingSessions[sessionId] = rec

  local function isClosed()
    return rec.closed or reconcilingSessions[sessionId] ~= rec or sessionSpecs[sessionId] ~= spec
  end

  local function finish(res)
    if reconcilingSessions[sessionId] == rec then
      reconcilingSessions[sessionId] = nil
    end
    return res
  end

  if existing then
    pcall(function()
      existing:close()
    end)
    rec.sess = nil
  end

  if isClosed() then
    return finish({
      status = "failed",
      sessionId = tostring(sessionId or ""),
      failureReason = "unavailable",
      error = "Claude Code session was closed during reconciliation",
      reconcile = false,
    })
  end

  local timeoutMs = spec.startupMs
  local rawTimeout = tonumber(inp.timeoutMs)
  if U.isFiniteNumber(rawTimeout) and rawTimeout > 0 then
    timeoutMs = U.clampDelayMs(rawTimeout)
  end

  local openOk, sessOrErr = pcall(spawnInitializedSession, spec, providerThreadId, true, timeoutMs)
  if not openOk then
    if isClosed() then
      return finish({
        status = "failed",
        sessionId = tostring(sessionId or ""),
        failureReason = "unavailable",
        error = "Claude Code session was closed during reconciliation",
        reconcile = false,
      })
    end
    -- 0.3 parity (F103, protocol.py:103-125, runtime.py:2636-2639): classify exact reason,
    -- preserve exit code, and only allow reconcile=true for timeout or connection_lost.
    local failed = P.classifyFailure(sessOrErr, true)
    failed.sessionId = tostring(sessionId or "")
    return finish(failed)
  end

  local sess = sessOrErr
  rec.sess = sess
  if isClosed() then
    pcall(function()
      sess:close()
    end)
    rec.sess = nil
    return finish({
      status = "failed",
      sessionId = tostring(sessionId or ""),
      failureReason = "unavailable",
      error = "Claude Code session was closed during reconciliation",
      reconcile = false,
    })
  end

  sessions[sessionId] = sess
  sess:startInstructionWatcher()
  return finish({
    status = "confirmed",
    sessionId = sessionId,
    providerSessionId = providerThreadId,
    providerThreadId = providerThreadId,
    recoveredTurn = false,
  })
end

local function startTurn(sessionId, input)
  local sess = sessions[sessionId]
  if not sess or sess.closed or sess.broken then
    return {
      status = "failed",
      failureReason = "unavailable",
      error = "claudecode: session " .. tostring(sessionId) .. " is not open",
      reconcile = true,
    }
  end
  return sess:startTurn(input)
end

local function steerTurn(sessionId, turnId, inputText)
  local sess = sessions[sessionId]
  if not sess or sess.closed or sess.broken then
    return false
  end
  return sess:steerTurn(turnId, inputText)
end

local function cancelTurn(sessionId, turnId)
  local sess = sessions[sessionId]
  if not sess or sess.closed then
    return
  end
  sess:cancelTurn(turnId)
end

local function respondApproval(sessionId, requestId, decision, reason)
  local sess = sessions[sessionId]
  if not sess or sess.closed or sess.broken then
    return
  end
  local ok, err = pcall(function()
    sess:respondApproval(requestId, decision, reason)
  end)
  if not ok then
    error(U.errorMessage(err), 0)
  end
end

local function hasBackgroundJob(sessionId)
  local sess = sessions[sessionId]
  if not sess then
    return false
  end
  return sess:hasBackgroundJob()
end

local function closeSession(sessionId)
  sessionSpecs[sessionId] = nil
  local rec = reconcilingSessions[sessionId]
  if rec then
    rec.closed = true
    reconcilingSessions[sessionId] = nil
    local recSess = rec.sess
    rec.sess = nil
    if recSess then
      pcall(function()
        recSess:close()
      end)
    end
  end
  local sess = sessions[sessionId]
  if not sess then
    return
  end
  sessions[sessionId] = nil
  sess:close()
end

return {
  inspect = inspect,
  readQuota = readQuota,
  openSession = openSession,
  reconcileSession = reconcileSession,
  startTurn = startTurn,
  steerTurn = steerTurn,
  cancelTurn = cancelTurn,
  respondApproval = respondApproval,
  hasBackgroundJob = hasBackgroundJob,
  closeSession = closeSession,
}
