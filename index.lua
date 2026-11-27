-- Official Claude Code CLI (stream-json) harness plugin for Bazaar Compute 0.4 (Lua 5.5 / moelua).

local json = require("bazaar.json")
local time = require("bazaar.time")

local U = require("util")
local P = require("protocol")
local ClaudeJsonlTransport = require("transport")
local ClaudeSession = require("session")

local sessions = {}

local function inspect(_ctx, config)
  local cfg = type(config) == "table" and config or {}
  local env = U.buildEnv(cfg, {})
  local totalBudgetMs = U.resolveStartupTimeoutMs(cfg)
  local shutdownMs = U.resolveShutdownTimeoutMs(cfg)
  local deadlineMs = U.nowMonotonicMs() + totalBudgetMs

  local version = nil
  local transport = nil

  local ok, resultOrErr = pcall(function()
    local ver = U.checkClaudeVersion(env, "", U.remainingMs(deadlineMs))
    version = ver.version

    transport = ClaudeJsonlTransport.new({
      args = json.array({
        "-p",
        "--input-format", "stream-json",
        "--output-format", "stream-json",
        "--verbose",
      }),
      cwd = "",
      env = env,
      shutdownTimeoutMs = shutdownMs,
      onEnvelope = function(envObj)
        if transport and envObj.type == "control_request" and U.nonEmptyString(envObj.request_id) then
          transport:replyControlError(envObj.request_id, "Unsupported control request subtype")
        end
      end,
    })

    local initialized = transport:control(
      { subtype = "initialize", hooks = json.null },
      U.remainingMs(deadlineMs)
    )
    local modelsRes = transport:control(
      { subtype = "list_models" },
      U.remainingMs(deadlineMs)
    )
    local mcpRes = transport:control(
      { subtype = "mcp_status" },
      U.remainingMs(deadlineMs)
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
      transport:close(shutdownMs)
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

local function readQuota(_ctx, config)
  local cfg = type(config) == "table" and config or {}
  local env = U.buildEnv(cfg, {})
  local totalBudgetMs = U.resolveStartupTimeoutMs(cfg)
  local shutdownMs = U.resolveShutdownTimeoutMs(cfg)
  local deadlineMs = U.nowMonotonicMs() + totalBudgetMs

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
      cwd = "",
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
      U.remainingMs(deadlineMs)
    )
    local usageRes = transport:control(
      { subtype = "get_usage", skip_behaviors = true },
      U.remainingMs(deadlineMs)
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

local function openSession(_ctx, config, input, emit)
  local cfg = type(config) == "table" and config or {}
  local inp = type(input) == "table" and input or {}

  local startupMs = U.resolveStartupTimeoutMs(cfg, inp)
  local shutdownMs = U.resolveShutdownTimeoutMs(cfg, inp)
  local deadlineMs = U.nowMonotonicMs() + startupMs

  local resumeId = U.nonEmptyString(inp.resumeSessionId)
  local providerThreadId = resumeId or U.randomUUID()
  local sessionId = U.nonEmptyString(inp.sessionId) or providerThreadId

  local existing = sessions[sessionId]
  if existing then
    sessions[sessionId] = nil
    pcall(function()
      existing:close()
    end)
  end

  local workspace = U.nonEmptyString(inp.workspace) or ""
  local env = U.buildEnv(cfg, inp.env)
  local verOk, versionInfo = pcall(function()
    return U.checkClaudeVersion(env, workspace, U.remainingMs(deadlineMs))
  end)
  if not verOk then
    error(U.errorMessage(versionInfo), 0)
  end

  local model = U.readStringOption(cfg, "model", "model")
  local effort = U.readStringOption(cfg, "effort", "effort")
  local permissionMode = (inp.sandboxPolicy == "danger-full-access") and "bypassPermissions" or "default"
  local settingsJson = json.encode(U.buildSandboxSettings(inp.sandboxPolicy))

  local args = U.buildSessionArgs({
    instructions = (not U.isNull(inp.instructions)) and tostring(inp.instructions) or "",
    settingsJson = settingsJson,
    permissionMode = permissionMode,
    sessionId = (not resumeId) and providerThreadId or nil,
    resumeId = resumeId,
    model = model,
    effort = effort,
  })

  local sess = ClaudeSession.new({
    sessionId = sessionId,
    providerThreadId = providerThreadId,
    claudeVersion = versionInfo.version,
    claudeVersionParts = versionInfo.parts,
    model = model or "",
    workspace = workspace,
    env = env,
    args = args,
    shutdownTimeoutMs = shutdownMs,
    emit = emit,
  })

  local initOk, initErr = pcall(function()
    sess:initialize(U.remainingMs(deadlineMs))
  end)
  if not initOk then
    pcall(function()
      sess:close()
    end)
    error(U.errorMessage(initErr), 0)
  end

  sessions[sessionId] = sess
  sess:startInstructionWatcher()

  if emit then
    emit({
      type = "session_started",
      sessionId = sessionId,
      model = sess.model,
      metadata = {
        providerThreadId = providerThreadId,
        claudeVersion = versionInfo.version,
      },
    })
  end

  return {
    sessionId = sessionId,
    model = sess.model,
  }
end

local function startTurn(sessionId, input)
  local sess = sessions[sessionId]
  if not sess or sess.closed or sess.broken then
    error("claudecode: session " .. tostring(sessionId) .. " is not open", 0)
  end
  return sess:startTurn(input)
end

local function steerTurn(sessionId, turnId, inputText)
  local sess = sessions[sessionId]
  if not sess or sess.closed or sess.broken then
    error("claudecode: session " .. tostring(sessionId) .. " is not open", 0)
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

local function respondApproval(sessionId, requestId, decision)
  local sess = sessions[sessionId]
  if not sess or sess.closed or sess.broken then
    return
  end
  local ok, err = pcall(function()
    sess:respondApproval(requestId, decision)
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
  startTurn = startTurn,
  steerTurn = steerTurn,
  cancelTurn = cancelTurn,
  respondApproval = respondApproval,
  hasBackgroundJob = hasBackgroundJob,
  closeSession = closeSession,
}
