-- Stream-JSON envelope validation/framing, ProviderCycleStateMachine,
-- inspect/quota parsers, and tool/usage/approval/result helpers.

local json = require("bazaar.json")
local time = require("bazaar.time")

local U = require("util")

local P = {}

P.LIFECYCLE_SETTLED_STATES = {
  completed = true,
  cancelled = true,
  discarded = true,
  refused = true,
}

P.SESSION_SCOPED_ENVELOPES = {
  user = true,
  assistant = true,
  system = true,
  result = true,
  stream_event = true,
  conversation_reset = true,
}

local RESULT_REQUIRED_FIELDS = {
  "subtype",
  "duration_ms",
  "duration_api_ms",
  "is_error",
  "num_turns",
  "session_id",
}

local RESULT_OPTIONAL_META_FIELDS = {
  "stop_reason",
  "total_cost_usd",
  "usage",
  "modelUsage",
  "terminal_reason",
  "origin",
}

local APPROVAL_REASON_FIELDS = {
  "description",
  "title",
  "display_name",
  "decision_reason",
}

-- ---------------------------------------------------------------------------
-- JSONL envelope validation & framing
-- ---------------------------------------------------------------------------

function P.validateEnvelope(value)
  if not U.isPlainObject(value) then
    error(U.protocolError("Claude envelope must be an object"))
  end
  local kind = value.type
  if not U.nonEmptyString(kind) then
    error(U.protocolError("Claude envelope requires a type"))
  end
  if kind == "control_response" then
    if not U.isPlainObject(value.response) then
      error(U.protocolError("control response requires a response object"))
    end
    if type(value.response.request_id) ~= "string" then
      error(U.protocolError("control response requires a request_id"))
    end
  elseif kind == "control_request" then
    if type(value.request_id) ~= "string" then
      error(U.protocolError("control request requires a request_id"))
    end
    if not U.isPlainObject(value.request) or type(value.request.subtype) ~= "string" then
      error(U.protocolError("control request requires a subtype"))
    end
  elseif kind == "assistant" then
    if not U.isPlainObject(value.message) then
      error(U.protocolError("assistant envelope requires a message"))
    end
  elseif kind == "result" then
    for i = 1, #RESULT_REQUIRED_FIELDS do
      local field = RESULT_REQUIRED_FIELDS[i]
      if U.isNull(value[field]) then
        error(U.protocolError("result envelope requires " .. field))
      end
    end
  elseif kind == "stream_event" then
    if not U.isPlainObject(value.event) then
      error(U.protocolError("stream event requires an event object"))
    end
  elseif kind == "system" then
    if type(value.subtype) ~= "string" then
      error(U.protocolError("system envelope requires a subtype"))
    end
  elseif kind == "user" then
    if not U.isPlainObject(value.message) then
      error(U.protocolError("user envelope requires a message"))
    end
  end
  return value
end

function P.decodeStdoutLine(line)
  if #line + 1 > U.MAX_JSONL_BYTES then
    error(U.protocolError("stdout JSONL item exceeds 1 MiB"))
  end
  local text = U.trim(line)
  if text == "" or text:sub(1, 1) ~= "{" then
    return nil
  end
  local ok, payload = pcall(json.decode, text)
  if not ok then
    error(U.protocolError("stdout contains invalid JSONL"))
  end
  if not U.isPlainObject(payload) then
    error(U.protocolError("stdout JSONL item must be an object"))
  end
  return P.validateEnvelope(payload)
end

function P.parseControlResponse(envelope)
  local msg = P.validateEnvelope(envelope)
  if msg.type ~= "control_response" then
    error(U.protocolError("expected a control response"))
  end
  local resp = msg.response
  if resp.subtype == "error" then
    local errMsg = U.nonEmptyString(resp.error)
      or (U.isJsTruthy(resp.error) and tostring(resp.error) or "Claude control request failed")
    error(U.controlError(errMsg))
  end
  return resp
end

function P.buildUserEnvelope(text, messageId)
  return {
    type = "user",
    session_id = "default",
    parent_tool_use_id = json.null,
    origin = { kind = "human" },
    uuid = messageId,
    message = {
      role = "user",
      content = tostring(text or ""),
    },
  }
end

function P.originKind(envelope)
  if type(envelope) ~= "table" or not U.isPlainObject(envelope.origin) then
    return nil
  end
  return U.nonEmptyString(envelope.origin.kind)
end

-- ---------------------------------------------------------------------------
-- ProviderCycleStateMachine (matching 0.3 client.py:28-133)
-- ---------------------------------------------------------------------------

local PROVIDER_CYCLE_TRANSITIONS = {
  ["IDLE:FOREGROUND_OPENED"] = "FOREGROUND",
  ["IDLE:FOREGROUND_CLOSED"] = "IDLE",
  ["IDLE:PROVIDER_WAKE_STARTED"] = "PROVIDER_WAKE",
  ["IDLE:PROVIDER_WAKE_FINISHED"] = "IDLE",
  ["FOREGROUND:FOREGROUND_CLOSED"] = "IDLE",
  ["FOREGROUND:PROVIDER_WAKE_STARTED"] = "PROVIDER_WAKE_ADOPTED",
  ["FOREGROUND:PROVIDER_WAKE_FINISHED"] = "FOREGROUND",
  ["PROVIDER_WAKE:FOREGROUND_OPENED"] = "PROVIDER_WAKE_ADOPTED",
  ["PROVIDER_WAKE:FOREGROUND_CLOSED"] = "PROVIDER_WAKE",
  ["PROVIDER_WAKE:PROVIDER_WAKE_STARTED"] = "PROVIDER_WAKE",
  ["PROVIDER_WAKE:PROVIDER_WAKE_FINISHED"] = "IDLE",
  ["PROVIDER_WAKE_ADOPTED:FOREGROUND_CLOSED"] = "PROVIDER_WAKE",
  ["PROVIDER_WAKE_ADOPTED:PROVIDER_WAKE_STARTED"] = "PROVIDER_WAKE_ADOPTED",
  ["PROVIDER_WAKE_ADOPTED:PROVIDER_WAKE_FINISHED"] = "FOREGROUND",
}

local ProviderCycle = {}
ProviderCycle.__index = ProviderCycle

function P.newProviderCycleStateMachine()
  return setmetatable({ state = "IDLE" }, ProviderCycle)
end

function ProviderCycle:providerWakeActive()
  return self.state == "PROVIDER_WAKE" or self.state == "PROVIDER_WAKE_ADOPTED"
end

function ProviderCycle:providerWakeAdopted()
  return self.state == "PROVIDER_WAKE_ADOPTED"
end

function ProviderCycle:_transition(event)
  local nextState = PROVIDER_CYCLE_TRANSITIONS[self.state .. ":" .. event]
  if not nextState then
    error("invalid Claude provider-cycle transition: " .. self.state .. " + " .. event)
  end
  self.state = nextState
end

function ProviderCycle:foregroundOpened()
  self:_transition("FOREGROUND_OPENED")
  return self:providerWakeAdopted()
end

function ProviderCycle:foregroundClosed()
  self:_transition("FOREGROUND_CLOSED")
end

function ProviderCycle:providerWakeStarted()
  self:_transition("PROVIDER_WAKE_STARTED")
end

function ProviderCycle:providerWakeFinished()
  self:_transition("PROVIDER_WAKE_FINISHED")
end

-- ---------------------------------------------------------------------------
-- Inspect & Quota response parsers
-- ---------------------------------------------------------------------------

function P.readSkillsFromInit(initControlRes)
  local response = type(initControlRes) == "table" and initControlRes.response or nil
  local skills = json.array()
  if not U.isPlainObject(response) or not U.isArray(response.commands) then
    return skills
  end
  for i = 1, #response.commands do
    local command = response.commands[i]
    if U.isPlainObject(command) and not U.isJsTruthy(command.builtin) then
      local name = U.nonEmptyString(command.name)
      if name then
        local rawDesc = type(command.description) == "string" and command.description or ""
        local scope = "system"
        local description = rawDesc
        local prefixProj = rawDesc:match("^(.-)%s*%(project%)%s*$")
        if prefixProj ~= nil then
          scope = "workspace"
          description = prefixProj
        else
          local prefixUser = rawDesc:match("^(.-)%s*%(user%)%s*$")
          if prefixUser ~= nil then
            scope = "personal"
            description = prefixUser
          end
        end
        skills[#skills + 1] = {
          name = name,
          scope = scope,
          description = description,
        }
      end
    end
  end
  return skills
end

function P.readModelsFromList(listResponse)
  local models = json.array()
  if not U.isPlainObject(listResponse) or not U.isArray(listResponse.models) then
    return models
  end
  for i = 1, #listResponse.models do
    local item = listResponse.models[i]
    if U.isPlainObject(item) then
      local value = U.nonEmptyString(item.value)
      if value then
        local name = U.nonEmptyString(item.displayName) or value
        local efforts = json.array()
        if U.isArray(item.supportedEffortLevels) then
          for j = 1, #item.supportedEffortLevels do
            local level = item.supportedEffortLevels[j]
            if U.nonEmptyString(level) then
              efforts[#efforts + 1] = level
            end
          end
        end
        local model = {
          id = value,
          name = name,
          efforts = efforts,
          default = (value == "default"),
        }
        local defEffort = U.nonEmptyString(item.defaultEffortLevel)
        if defEffort then
          model.defaultEffort = defEffort
        end
        models[#models + 1] = model
      end
    end
  end
  return models
end

local MCP_CONNECTION_MAP = {
  connected = "connected",
  pending = "connecting",
  disabled = "disabled",
  failed = "failed",
}

function P.mapMcpConnection(status)
  if type(status) ~= "string" or status == "" then
    return nil
  end
  return MCP_CONNECTION_MAP[status]
end

function P.mapMcpAuth(status)
  if status == "needs-auth" then
    return "signed_out"
  end
  return nil
end

function P.mapMcpStatus(status)
  if type(status) ~= "string" or status == "" then
    return ""
  end
  if status == "pending" then
    return "connecting"
  end
  return status
end

function P.readMcpServersFromStatus(statusResponse)
  local servers = json.array()
  if not U.isPlainObject(statusResponse) or not U.isArray(statusResponse.mcpServers) then
    return servers
  end
  for i = 1, #statusResponse.mcpServers do
    local item = statusResponse.mcpServers[i]
    if U.isPlainObject(item) then
      local name = U.nonEmptyString(item.name)
      if name then
        local connection = P.mapMcpConnection(item.status)
        local auth = P.mapMcpAuth(item.status)
        local status = P.mapMcpStatus(item.status)
        local errText = U.nonEmptyString(item.error)
          or (item.status == "failed" and "failed" or "")
        local tools = json.array()
        if U.isArray(item.tools) then
          for j = 1, #item.tools do
            local tool = item.tools[j]
            if U.isPlainObject(tool) then
              local toolName = U.nonEmptyString(tool.name)
              if toolName then
                local entry = { name = toolName }
                local desc = U.nonEmptyString(tool.description)
                if desc then
                  entry.description = desc
                end
                if U.isPlainObject(tool.inputSchema) then
                  entry.parameters = tool.inputSchema
                end
                tools[#tools + 1] = entry
              end
            end
          end
        end
        local server = { name = name }
        if connection then
          server.connection = connection
        end
        if auth then
          server.auth = auth
        end
        if status ~= "" then
          server.status = status
        end
        if errText ~= "" then
          server.error = errText
        end
        if #tools > 0 then
          server.tools = tools
        end
        servers[#servers + 1] = server
      end
    end
  end
  return servers
end

function P.parseResetsAtMs(value)
  if U.isNull(value) then
    return nil
  end
  if U.isFiniteNumber(value) and value > 0 then
    local truncated = value >= 0 and math.floor(value) or math.ceil(value)
    return math.tointeger(truncated) or truncated
  end
  if type(value) == "string" and U.trim(value) ~= "" then
    return U.parseIso8601Ms(value)
  end
  return nil
end

function P.buildQuotaWindow(spec)
  local windowObj = spec.windowObj
  if not U.isPlainObject(windowObj) then
    return nil
  end
  local utilization = windowObj.utilization
  if not U.isFiniteNumber(utilization) then
    return nil
  end
  local remainingPercent = math.max(0, math.min(100, 100 - utilization))
  local resetsAtMs = P.parseResetsAtMs(windowObj.resets_at)
  local label = spec.name or ""
  local win = {
    key = spec.key,
    label = label,
    group = label,
    name = label,
    remainingPercent = remainingPercent,
    durationSeconds = spec.durationSeconds,
    durationMinutes = spec.durationMinutes,
  }
  if resetsAtMs ~= nil then
    win.resetsAtMs = resetsAtMs
  end
  return win
end

function P.parseQuotaSnapshot(usageResponse, observedAtMs)
  if not U.isPlainObject(usageResponse) then
    return nil
  end
  if usageResponse.rate_limits_available ~= true then
    return nil
  end
  local limits = usageResponse.rate_limits
  if not U.isPlainObject(limits) then
    return nil
  end

  local candidates = {
    { key = "five_hour", name = "", durationMinutes = U.FIVE_HOUR_MINUTES, durationSeconds = U.FIVE_HOUR_SECONDS, windowObj = limits.five_hour },
    { key = "seven_day", name = "", durationMinutes = U.WEEK_MINUTES, durationSeconds = U.WEEK_SECONDS, windowObj = limits.seven_day },
    { key = "seven_day_opus", name = "Opus", durationMinutes = U.WEEK_MINUTES, durationSeconds = U.WEEK_SECONDS, windowObj = limits.seven_day_opus },
    { key = "seven_day_sonnet", name = "Sonnet", durationMinutes = U.WEEK_MINUTES, durationSeconds = U.WEEK_SECONDS, windowObj = limits.seven_day_sonnet },
    { key = "seven_day_oauth_apps", name = "OAuth apps", durationMinutes = U.WEEK_MINUTES, durationSeconds = U.WEEK_SECONDS, windowObj = limits.seven_day_oauth_apps },
  }

  if U.isArray(limits.model_scoped) then
    for i = 1, #limits.model_scoped do
      local modelLimit = limits.model_scoped[i]
      if U.isPlainObject(modelLimit) then
        local displayName = U.nonEmptyString(modelLimit.display_name)
        if displayName then
          local slug = displayName:lower():gsub("[^a-z0-9]+", "_"):gsub("^_+", ""):gsub("_+$", "")
          if slug == "" then
            slug = "model_" .. tostring(i - 1)
          end
          candidates[#candidates + 1] = {
            key = "model_" .. slug,
            name = displayName,
            durationMinutes = U.WEEK_MINUTES,
            durationSeconds = U.WEEK_SECONDS,
            windowObj = modelLimit,
          }
        end
      end
    end
  end

  local windows = json.array()
  for i = 1, #candidates do
    local win = P.buildQuotaWindow(candidates[i])
    if win then
      windows[#windows + 1] = win
    end
  end
  if #windows == 0 then
    return nil
  end
  return {
    observedAtMs = observedAtMs,
    windows = windows,
  }
end

-- ---------------------------------------------------------------------------
-- Tool details, Usage, Approval & Result helpers
-- ---------------------------------------------------------------------------

function P.contentText(value)
  if type(value) == "string" then
    return value
  end
  if not U.isNull(value) then
    local ok, encoded = pcall(json.encode, value)
    if ok then
      return encoded
    end
    return tostring(value)
  end
  return nil
end

function P.extractOutputText(output)
  if type(output) == "string" then
    return output
  end
  if U.isArray(output) then
    local parts = {}
    for i = 1, #output do
      local block = output[i]
      if U.isPlainObject(block) and block.type == "text" and type(block.text) == "string" then
        parts[#parts + 1] = block.text
      end
    end
    if #parts > 0 then
      return table.concat(parts, "\n")
    end
  end
  return nil
end

function P.buildToolDetail(name, input, output, toolUseResult)
  local text = P.extractOutputText(output)
  local args = U.isPlainObject(input) and input or nil

  if name == "Bash" and args and type(args.command) == "string" then
    local detail = { kind = "command", command = args.command }
    local desc = U.nonEmptyString(args.description)
    if desc then
      detail.description = desc
    end
    if text ~= nil then
      detail.output = text
    end
    return detail
  end
  if name == "Read" and args and type(args.file_path) == "string" then
    return { kind = "file", action = "read", path = args.file_path }
  end
  if (name == "Write" or name == "Edit") and args and type(args.file_path) == "string" then
    local changeKind = (U.isPlainObject(toolUseResult) and toolUseResult.type == "create") and "add" or "update"
    return {
      kind = "change",
      changes = json.array({ { path = args.file_path, kind = changeKind } }),
    }
  end
  if name == "NotebookEdit" and args and type(args.notebook_path) == "string" then
    local changeKind = (U.isPlainObject(toolUseResult) and toolUseResult.type == "create") and "add" or "update"
    return {
      kind = "change",
      changes = json.array({ { path = args.notebook_path, kind = changeKind } }),
    }
  end
  if name == "WebFetch" and args and type(args.url) == "string" then
    return { kind = "web", action = "open", url = args.url }
  end
  if name == "WebSearch" and args and type(args.query) == "string" then
    return { kind = "web", action = "search", query = args.query }
  end
  if (name == "Agent" or name == "Task") and args and type(args.description) == "string" then
    return { kind = "agent", description = args.description }
  end
  if type(name) == "string" and name:sub(1, 5) == "mcp__" then
    local rest = name:sub(6)
    local sep = string.find(rest, "__", 1, true)
    local server = sep and rest:sub(1, sep - 1) or rest
    local tool = sep and rest:sub(sep + 2) or ""
    local detail = { kind = "mcp", server = server, tool = tool, arguments = input }
    if text ~= nil then
      detail.result = text
    end
    return detail
  end
  local detail = { kind = "other", name = name, input = U.isNull(input) and json.null or input }
  if not U.isNull(output) then
    detail.output = output
  end
  return detail
end

function P.streamId(message)
  if type(message) ~= "table" then
    return nil
  end
  return U.nonEmptyString(message.parent_tool_use_id) or U.nonEmptyString(message.uuid)
end

local TURN_USAGE_MAP = {
  { "inputTokens", "input_tokens" },
  { "cachedInputTokens", "cache_read_input_tokens" },
  { "cacheWriteInputTokens", "cache_creation_input_tokens" },
  { "outputTokens", "output_tokens" },
  { "reasoningOutputTokens", "reasoning_output_tokens" },
}

local SESSION_USAGE_MAP = {
  { "inputTokens", "inputTokens" },
  { "cachedInputTokens", "cacheReadInputTokens" },
  { "cacheWriteInputTokens", "cacheCreationInputTokens" },
  { "outputTokens", "outputTokens" },
  { "reasoningOutputTokens", "thinkingTokens" },
}

local function readUsageCounts(source, mapping)
  local out = {}
  for i = 1, #mapping do
    local field = mapping[i][1]
    local key = mapping[i][2]
    local value = source[key]
    if not U.isNull(value) then
      if not U.isStrictInteger(value) then
        error(U.protocolError("Claude result usage " .. key .. " must be an integer"))
      end
      out[field] = math.tointeger(value) or value
    end
  end
  return out
end

local function sumTokenCounts(counts)
  local hasAny = false
  local total = 0
  for name, value in pairs(counts) do
    if value ~= nil and name ~= "reasoningOutputTokens" then
      hasAny = true
      total = total + value
    end
  end
  return hasAny and total or nil
end

function P.parseTurnUsage(usage)
  local counts = readUsageCounts(usage, TURN_USAGE_MAP)
  local totalTokens = sumTokenCounts(counts)
  if totalTokens ~= nil then
    counts.totalTokens = totalTokens
  end
  return counts
end

function P.parseSessionUsage(modelUsage)
  local totals = {}
  for _, entry in pairs(modelUsage) do
    if not U.isPlainObject(entry) then
      error(U.protocolError("Claude result modelUsage entries must be objects"))
    end
    local counts = readUsageCounts(entry, SESSION_USAGE_MAP)
    for field, count in pairs(counts) do
      if count ~= nil then
        totals[field] = (totals[field] or 0) + count
      end
    end
  end
  local totalTokens = sumTokenCounts(totals)
  if totalTokens ~= nil then
    totals.totalTokens = totalTokens
  end
  return totals
end

function P.buildResultMetadata(message)
  local metadata = {
    provider_thread_id = message.session_id,
    provider_subtype = message.subtype,
    duration_ms = message.duration_ms,
    duration_api_ms = message.duration_api_ms,
    num_turns = message.num_turns,
  }
  for i = 1, #RESULT_OPTIONAL_META_FIELDS do
    local field = RESULT_OPTIONAL_META_FIELDS[i]
    if not U.isNull(message[field]) then
      metadata[field] = message[field]
    end
  end
  if U.isArray(message.permission_denials) then
    metadata.permission_denial_count = #message.permission_denials
  end
  return metadata
end

function P.extractResultError(message)
  if U.isArray(message.errors) and #message.errors > 0 then
    local parts = {}
    for i = 1, #message.errors do
      parts[i] = tostring(message.errors[i])
    end
    return table.concat(parts, "; ")
  end
  local resStr = U.nonEmptyString(message.result)
  if resStr then
    return resStr
  end
  if U.isJsTruthy(message.api_error_status) then
    return "Claude API error (" .. tostring(message.api_error_status) .. ")"
  end
  return U.nonEmptyString(message.subtype) or "Claude turn failed"
end

function P.buildApprovalDetails(req, toolInput)
  local reasons = {}
  local seen = {}
  for i = 1, #APPROVAL_REASON_FIELDS do
    local value = req[APPROVAL_REASON_FIELDS[i]]
    if type(value) == "string" then
      local trimmed = U.trim(value)
      if trimmed ~= "" and not seen[trimmed] then
        seen[trimmed] = true
        reasons[#reasons + 1] = trimmed
      end
    end
  end

  local encodedInput = ""
  local ok, encoded = pcall(json.encode, toolInput)
  if ok and type(encoded) == "string" then
    encodedInput = encoded
  end

  local details = {}
  if #reasons > 0 then
    details.reason = U.capDetailString(table.concat(reasons, "\n"))
  end
  local toolName = U.nonEmptyString(req.tool_name)
  if toolName then
    details.tool_name = toolName
  end
  if encodedInput ~= "" then
    details.tool_input = U.capDetailString(encodedInput)
  end
  return details
end

function P.buildApprovalDescription(details)
  local parts = {}
  if details.reason then
    parts[#parts + 1] = details.reason
  end
  if details.tool_input then
    parts[#parts + 1] = details.tool_input
  end
  return U.capDetailString(table.concat(parts, "\n\n"))
end

-- 0.3 parity (approval.py:32-59, F100): require both valid control request_id and valid
-- tool_use_id; expose tool_use_id as public ApprovalRequest.requestId and keep controlRequestId
-- separate for the CLI control_response envelope.
function P.parseApprovalRequest(envelope, sessionId, turnId)
  if not U.isPlainObject(envelope) or envelope.type ~= "control_request" then
    error(U.protocolError("message is not a control request"))
  end
  local controlRequestId = U.nonEmptyString(envelope.request_id)
  if not controlRequestId then
    error(U.protocolError("permission control request requires a request_id"))
  end
  local req = envelope.request
  if not U.isPlainObject(req) or req.subtype ~= "can_use_tool" then
    error(U.protocolError("unsupported Claude control request subtype"))
  end
  local toolUseId = U.nonEmptyString(req.tool_use_id)
  if not toolUseId then
    error(U.protocolError("permission request requires a tool_use_id"))
  end
  local toolName = U.nonEmptyString(req.tool_name)
  if not toolName then
    error(U.protocolError("permission request requires a tool_name"))
  end
  local toolInput = req.input
  if not U.isPlainObject(toolInput) then
    error(U.protocolError("permission request input must be an object"))
  end

  local details = P.buildApprovalDetails(req, toolInput)
  local title = U.nonEmptyString(req.title)
    or U.nonEmptyString(req.display_name)
    or ("Allow Claude tool: " .. toolName)
  local description = P.buildApprovalDescription(details)

  return {
    controlRequestId = controlRequestId,
    toolUseId = toolUseId,
    toolName = toolName,
    toolInput = toolInput,
    title = title,
    description = description,
    request = {
      requestId = toolUseId,
      sessionId = sessionId,
      action = toolName,
      createdAtMs = time.nowMs(),
      turnId = turnId,
      details = details,
    },
  }
end

-- 0.3 parity (approval.py:64-74, F101): Claude Code ONLY offers ONCE approval (never session/always
-- and never sends updatedPermissions).
function P.parseApprovalDecision(decision, reason)
  local raw = type(decision) == "string" and U.trim(decision) or ""
  local lower = raw:lower()
  if lower == "approve" or lower == "approve:once" then
    return { approved = true, scope = "once" }
  end
  local extraReason = (type(reason) == "string" and U.trim(reason) ~= "") and U.trim(reason) or nil
  if lower:sub(1, 5) == "deny:" then
    local inlineReason = U.trim(raw:sub(6))
    return {
      approved = false,
      message = (inlineReason ~= "") and inlineReason or extraReason or U.DEFAULT_DENY_MESSAGE,
    }
  end
  if lower == "deny" or lower == "" then
    return { approved = false, message = extraReason or U.DEFAULT_DENY_MESSAGE }
  end
  if lower:sub(1, 8) == "approve:" then
    return {
      approved = false,
      message = extraReason or ("Unsupported approval scope: " .. raw),
    }
  end
  return { approved = false, message = extraReason or raw }
end

function P.buildApprovalResponse(approval, requestId, decision, reason)
  if type(approval) ~= "table" or type(approval.request) ~= "table" or requestId ~= approval.request.requestId then
    error(U.protocolError("approval result request id does not match tool use"))
  end
  local parsed = P.parseApprovalDecision(decision, reason)
  if parsed.approved then
    local updatedInput = {}
    for k, v in pairs(approval.toolInput) do
      updatedInput[k] = v
    end
    return {
      behavior = "allow",
      updatedInput = updatedInput,
    }
  end
  return {
    behavior = "deny",
    message = parsed.message,
  }
end

-- 0.3 parity (protocol.py:103-125, F103): distinguish execution / protocol / timeout /
-- connection_lost / unavailable, preserve process exit code, and only mark reconcile=true
-- for timeout or connection_lost when caller permits reconciliation.
function P.classifyFailure(err, needsReconciliation)
  local reason
  if U.isControlError(err) then
    reason = "execution"
  elseif U.isProtocolNotControl(err) then
    reason = "protocol"
  elseif U.isTimeoutError(err) then
    reason = "timeout"
  elseif U.isConnectionTransportError(err) then
    reason = "connection_lost"
  elseif U.isUnavailableError(err) then
    reason = "unavailable"
  else
    reason = "execution"
  end
  local canReconcile = (needsReconciliation == true)
    and (reason == "timeout" or reason == "connection_lost")
  local out = {
    status = "failed",
    failureReason = reason,
    error = U.errorMessage(err),
    reconcile = canReconcile,
  }
  if U.isProcessExited(err) and err.code ~= nil then
    out.code = tostring(err.code)
    out.exitCode = err.code
  end
  return out
end

return P
