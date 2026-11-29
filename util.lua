-- Shared constants, error constructors, type/time/config utilities, and subprocess helpers
-- for the official Claude Code harness plugin (Lua 5.5 / moelua).

local crypto = require("bazaar.crypto")
local json = require("bazaar.json")
local process = require("bazaar.process")
local secrets = require("bazaar.secrets")
local task = require("bazaar.task")
local time = require("bazaar.time")
local timers = require("bazaar.timers")

local U = {}

U.PLUGIN_VERSION = "0.4.0-rc.1"
U.CLIENT_APP = "bazaar-plugin-harness-claudecode/" .. U.PLUGIN_VERSION
U.MINIMUM_VERSION = { 2, 1, 239 }
U.MINIMUM_VERSION_STR = "2.1.239"

U.MAX_JSONL_BYTES = 1024 * 1024
U.TAIL_LIMIT = 64
U.MAX_APPROVAL_DETAIL = 4000
U.DEFAULT_STARTUP_TIMEOUT_SEC = 60
U.DEFAULT_SHUTDOWN_TIMEOUT_SEC = 5
U.UNUSABLE_CONNECTION_STOP_MS = 10000
U.WATCH_POLL_INTERVAL_MS = 2000
U.INTERRUPT_CONTROL_TIMEOUT_MS = 5000
U.CANCEL_RESULT_FALLBACK_MS = 3000
U.DEFAULT_DENY_MESSAGE = "Permission denied by the user."

U.FIVE_HOUR_MINUTES = 5 * 60
U.FIVE_HOUR_SECONDS = U.FIVE_HOUR_MINUTES * 60
U.WEEK_MINUTES = 7 * 24 * 60
U.WEEK_SECONDS = U.WEEK_MINUTES * 60

-- Capture the shared metatable attached by bazaar.json.array / luatask.MarkArray.
local ARRAY_MT = getmetatable(json.array())

-- ---------------------------------------------------------------------------
-- Typed errors
-- ---------------------------------------------------------------------------

local ERROR_MT = {
  __tostring = function(self)
    return self.message or "Claude Code error"
  end,
}

function U.formatExitMessage(info, stderrTail, resultErrorTail)
  local code = (type(info) == "table" and info.code ~= nil) and info.code or -1
  local sig = (type(info) == "table" and type(info.signal) == "string" and info.signal ~= "")
    and (" (signal=" .. info.signal .. ")")
    or ""
  local msg = "Claude CLI exited with code " .. tostring(code) .. sig
  if type(stderrTail) == "table" and #stderrTail > 0 then
    msg = msg .. ": " .. stderrTail[#stderrTail]
  elseif type(resultErrorTail) == "table" and #resultErrorTail > 0 then
    msg = msg .. ": " .. resultErrorTail[#resultErrorTail]
  elseif type(info) == "table" and type(info.error) == "string" and info.error ~= "" then
    msg = msg .. ": " .. info.error
  end
  return msg
end

function U.transportError(message)
  return setmetatable({
    _claudeError = true,
    kind = "transport",
    name = "ClaudeTransportError",
    message = tostring(message or "Claude transport error"),
  }, ERROR_MT)
end

function U.protocolError(message)
  return setmetatable({
    _claudeError = true,
    kind = "protocol",
    name = "ClaudeProtocolError",
    message = tostring(message or "Claude protocol error"),
  }, ERROR_MT)
end

function U.controlError(message)
  return setmetatable({
    _claudeError = true,
    kind = "control",
    name = "ClaudeControlError",
    message = tostring(message or "Claude control error"),
  }, ERROR_MT)
end

function U.processExited(info, stderrTail, resultErrorTail)
  local stderrCopy = {}
  if type(stderrTail) == "table" then
    for i = 1, #stderrTail do
      stderrCopy[i] = stderrTail[i]
    end
  end
  local resultErrCopy = {}
  if type(resultErrorTail) == "table" then
    for i = 1, #resultErrorTail do
      resultErrCopy[i] = resultErrorTail[i]
    end
  end
  return setmetatable({
    _claudeError = true,
    kind = "exited",
    name = "ClaudeProcessExited",
    message = U.formatExitMessage(info, stderrCopy, resultErrCopy),
    code = (type(info) == "table" and info.code ~= nil) and info.code or -1,
    signal = (type(info) == "table" and type(info.signal) == "string") and info.signal or "",
    stderrTail = stderrCopy,
    resultErrorTail = resultErrCopy,
  }, ERROR_MT)
end

function U.isTransportError(err)
  return type(err) == "table" and err._claudeError == true
end

function U.isProtocolError(err)
  return U.isTransportError(err) and (err.kind == "protocol" or err.kind == "control")
end

function U.isControlError(err)
  return U.isTransportError(err) and err.kind == "control"
end

function U.isProtocolNotControl(err)
  return U.isTransportError(err) and err.kind == "protocol"
end

function U.errorMessage(err)
  if type(err) == "table" and type(err.message) == "string" then
    return err.message
  end
  return tostring(err)
end

-- ---------------------------------------------------------------------------
-- Type, string, JSON & date helpers
-- ---------------------------------------------------------------------------

function U.trim(s)
  if type(s) ~= "string" then
    return ""
  end
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

function U.nonEmptyString(value)
  if type(value) == "string" and #value > 0 then
    return value
  end
  return nil
end

function U.isFiniteNumber(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

function U.isStrictInteger(value)
  if type(value) ~= "number" then
    return false
  end
  if math.type(value) == "integer" then
    return true
  end
  return U.isFiniteNumber(value) and math.floor(value) == value
end

function U.isNull(value)
  return value == nil or value == json.null
end

function U.isJsTruthy(value)
  return value ~= nil and value ~= json.null and value ~= false and value ~= 0 and value ~= ""
end

function U.isArray(value)
  if type(value) ~= "table" then
    return false
  end
  if ARRAY_MT ~= nil and getmetatable(value) == ARRAY_MT then
    return true
  end
  local count = 0
  local maxIdx = 0
  for k in pairs(value) do
    count = count + 1
    if type(k) ~= "number" or math.type(k) ~= "integer" or k < 1 then
      return false
    end
    if k > maxIdx then
      maxIdx = k
    end
  end
  return count > 0 and count == maxIdx
end

function U.isPlainObject(value)
  if type(value) ~= "table" then
    return false
  end
  if ARRAY_MT ~= nil and getmetatable(value) == ARRAY_MT then
    return false
  end
  local count = 0
  local maxIdx = 0
  local allSeq = true
  for k in pairs(value) do
    count = count + 1
    if allSeq then
      if type(k) ~= "number" or math.type(k) ~= "integer" or k < 1 then
        allSeq = false
      elseif k > maxIdx then
        maxIdx = k
      end
    end
  end
  if count > 0 and allSeq and maxIdx == count then
    return false
  end
  return true
end

function U.capDetailString(str)
  local maxChars = U.MAX_APPROVAL_DETAIL
  if #str <= maxChars then
    return str
  end
  local count = 0
  local i = 1
  local len = #str
  local cutEnd = 0
  while i <= len do
    local b = string.byte(str, i)
    local charLen = 1
    if b >= 0xF0 then
      charLen = 4
    elseif b >= 0xE0 then
      charLen = 3
    elseif b >= 0xC0 then
      charLen = 2
    end
    count = count + 1
    if count == maxChars - 1 then
      cutEnd = math.min(i + charLen - 1, len)
    elseif count > maxChars then
      return string.sub(str, 1, cutEnd) .. "…"
    end
    i = i + charLen
  end
  return str
end

function U.randomHex(byteCount)
  return crypto.hexEncode(crypto.randomBytes(byteCount))
end

function U.randomUUID()
  local raw = crypto.randomBytes(16)
  local b = { string.byte(raw, 1, 16) }
  b[7] = (b[7] & 0x0f) | 0x40
  b[9] = (b[9] & 0x3f) | 0x80
  local hex = crypto.hexEncode(string.char(table.unpack(b, 1, 16)))
  return hex:sub(1, 8)
    .. "-" .. hex:sub(9, 12)
    .. "-" .. hex:sub(13, 16)
    .. "-" .. hex:sub(17, 20)
    .. "-" .. hex:sub(21, 32)
end

-- Pure-Lua ISO 8601 / RFC 3339 timestamp parser returning Unix epoch milliseconds.
local function isLeapYear(y)
  return (y % 4 == 0 and y % 100 ~= 0) or (y % 400 == 0)
end

local DAYS_IN_MONTH = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }

local function daysFromCivil(y, m, d)
  if m <= 2 then
    y = y - 1
  end
  local era = (y >= 0 and y or (y - 399)) // 400
  local yoe = y - era * 400
  local doy = (153 * (m + (m > 2 and -3 or 9)) + 2) // 5 + d - 1
  local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
  return era * 146097 + doe - 719468
end

function U.parseIso8601Ms(raw)
  if type(raw) ~= "string" then
    return nil
  end
  local s = U.trim(raw)
  if s == "" then
    return nil
  end
  local ys, ms, ds, rest = s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)(.*)$")
  if not ys then
    return nil
  end
  local y = math.tointeger(ys)
  local m = math.tointeger(ms)
  local d = math.tointeger(ds)
  if not y or not m or not d or m < 1 or m > 12 then
    return nil
  end
  local maxDay = DAYS_IN_MONTH[m]
  if m == 2 and isLeapYear(y) then
    maxDay = 29
  end
  if d < 1 or d > maxDay then
    return nil
  end

  local hour, minute, sec, fracMs, tzOffsetSec = 0, 0, 0, 0, 0
  if rest ~= "" then
    local sep = rest:sub(1, 1)
    if sep ~= "T" and sep ~= "t" and sep ~= " " then
      return nil
    end
    local timePart = rest:sub(2)
    local hs, mins, afterMin = timePart:match("^(%d%d):(%d%d)(.*)$")
    if not hs then
      return nil
    end
    hour = math.tointeger(hs)
    minute = math.tointeger(mins)
    if not hour or not minute or hour > 23 or minute > 59 then
      return nil
    end

    local tzPart = afterMin
    local ss, afterSec = afterMin:match("^:(%d%d)(.*)$")
    if ss then
      sec = math.tointeger(ss)
      if not sec or sec > 60 then
        return nil
      end
      if sec == 60 then
        sec = 59
      end
      tzPart = afterSec
      local fracStr, afterFrac = afterSec:match("^%.(%d+)(.*)$")
      if fracStr then
        local msDigits = (fracStr .. "000"):sub(1, 3)
        fracMs = math.tointeger(msDigits) or 0
        tzPart = afterFrac
      end
    end

    if tzPart == "" or tzPart == "Z" or tzPart == "z" then
      tzOffsetSec = 0
    else
      local sign, tzh, tzm = tzPart:match("^([+-])(%d%d):?(%d%d)$")
      if not sign then
        return nil
      end
      local offH = math.tointeger(tzh)
      local offM = math.tointeger(tzm)
      if not offH or not offM or offH > 23 or offM > 59 then
        return nil
      end
      tzOffsetSec = (offH * 3600 + offM * 60) * (sign == "-" and -1 or 1)
    end
  end

  local days = daysFromCivil(y, m, d)
  local epochSec = days * 86400 + hour * 3600 + minute * 60 + sec - tzOffsetSec
  return epochSec * 1000 + fracMs
end

-- ---------------------------------------------------------------------------
-- Timers, deadlines & tails
-- ---------------------------------------------------------------------------

function U.clampDelayMs(ms)
  local num = tonumber(ms)
  if not U.isFiniteNumber(num) or num <= 0 then
    return 0
  end
  local n = math.ceil(num)
  local maxDelay = timers and tonumber(timers.maxDelayMs) or nil
  if U.isFiniteNumber(maxDelay) and maxDelay > 0 and n > maxDelay then
    n = math.floor(maxDelay)
  end
  return math.tointeger(n) or math.floor(n)
end

function U.nowMonotonicMs()
  if timers and type(timers.nowMs) == "function" then
    return timers.nowMs()
  end
  return time.nowMs()
end

function U.remainingMs(deadlineMs)
  local rem = deadlineMs - U.nowMonotonicMs()
  if rem <= 0 then
    error(U.transportError("Claude Code operation timed out"))
  end
  return U.clampDelayMs(rem)
end

function U.pushTail(arr, line)
  arr[#arr + 1] = line
  if #arr > U.TAIL_LIMIT then
    local excess = #arr - U.TAIL_LIMIT
    for _ = 1, excess do
      table.remove(arr, 1)
    end
  end
end

function U.statFingerprint(st)
  if type(st) ~= "table" or not st.exists or st.isDir then
    return "0"
  end
  return "1:" .. tostring(st.size or 0) .. ":" .. tostring(st.modTimeMs or 0)
end

-- ---------------------------------------------------------------------------
-- Config, secrets, environment & sandbox settings
-- ---------------------------------------------------------------------------

function U.readSecret(config, camelKey, snakeKey)
  local ok, val = pcall(function()
    return secrets.get(camelKey)
  end)
  if ok and U.nonEmptyString(val) then
    return val
  end
  if snakeKey and snakeKey ~= camelKey then
    local ok2, val2 = pcall(function()
      return secrets.get(snakeKey)
    end)
    if ok2 and U.nonEmptyString(val2) then
      return val2
    end
  end
  local fromCfg = nil
  if type(config) == "table" then
    fromCfg = U.nonEmptyString(config[camelKey])
      or (snakeKey and U.nonEmptyString(config[snakeKey]) or nil)
  end
  if fromCfg then
    pcall(function()
      if secrets and type(secrets.register) == "function" then
        secrets.register(fromCfg)
      end
    end)
    return fromCfg
  end
  return nil
end

function U.readStringOption(config, camelKey, snakeKey)
  if type(config) ~= "table" then
    return nil
  end
  return U.nonEmptyString(config[camelKey])
    or (snakeKey and U.nonEmptyString(config[snakeKey]) or nil)
end

function U.resolveStartupTimeoutMs(config, input)
  if type(input) == "table" and not U.isNull(input.startupTimeoutMs) then
    local inputMs = tonumber(input.startupTimeoutMs)
    if U.isFiniteNumber(inputMs) and inputMs > 0 then
      return U.clampDelayMs(inputMs)
    end
  end
  if type(config) == "table" then
    local rawSec = config.startupTimeoutSec
    if U.isNull(rawSec) then
      rawSec = config.startup_timeout_sec
    end
    local cfgSec = tonumber(rawSec)
    if U.isFiniteNumber(cfgSec) and cfgSec > 0 then
      return U.clampDelayMs(cfgSec * 1000)
    end
  end
  return U.DEFAULT_STARTUP_TIMEOUT_SEC * 1000
end

function U.resolveShutdownTimeoutMs(config, input)
  if type(input) == "table" and not U.isNull(input.shutdownTimeoutMs) then
    local inputMs = tonumber(input.shutdownTimeoutMs)
    if U.isFiniteNumber(inputMs) and inputMs >= 0 then
      return U.clampDelayMs(inputMs)
    end
  end
  if type(config) == "table" then
    local rawSec = config.shutdownTimeoutSec
    if U.isNull(rawSec) then
      rawSec = config.shutdown_timeout_sec
    end
    local cfgSec = tonumber(rawSec)
    if U.isFiniteNumber(cfgSec) and cfgSec >= 0 then
      return U.clampDelayMs(cfgSec * 1000)
    end
  end
  return U.DEFAULT_SHUTDOWN_TIMEOUT_SEC * 1000
end

function U.buildEnv(config, extraEnv)
  local env = {}
  if type(extraEnv) == "table" then
    for k, v in pairs(extraEnv) do
      if not U.isNull(v) then
        env[k] = v
      end
    end
  end
  local apiKey = U.readSecret(config, "apiKey", "api_key")
  local bedrockApiKey = U.readSecret(config, "bedrockApiKey", "bedrock_api_key")
  local bedrockRegion = U.readStringOption(config, "bedrockRegion", "bedrock_region")

  if apiKey then
    env.ANTHROPIC_API_KEY = apiKey
  end
  if bedrockApiKey then
    env.CLAUDE_CODE_USE_BEDROCK = "1"
    env.AWS_BEARER_TOKEN_BEDROCK = bedrockApiKey
  end
  if bedrockRegion then
    env.AWS_REGION = bedrockRegion
  end
  env.CLAUDE_AGENT_SDK_CLIENT_APP = U.CLIENT_APP
  return env
end

function U.buildSandboxSettings(sandboxPolicy)
  if sandboxPolicy == "danger-full-access" then
    return { sandbox = { enabled = false } }
  end
  return {
    sandbox = {
      enabled = true,
      failIfUnavailable = true,
      autoAllowBashIfSandboxed = true,
      allowUnsandboxedCommands = true,
      network = {
        allowedDomains = json.array({ "*" }),
        allowAllUnixSockets = true,
        allowLocalBinding = true,
      },
    },
  }
end

function U.buildSessionArgs(opts)
  local instructions = (not U.isNull(opts.instructions)) and tostring(opts.instructions) or ""
  local args = json.array({
    "--output-format", "stream-json",
    "--verbose",
    "--append-system-prompt", instructions,
  })
  if opts.model then
    args[#args + 1] = "--model"
    args[#args + 1] = opts.model
  end
  args[#args + 1] = "--permission-prompt-tool"
  args[#args + 1] = "stdio"
  args[#args + 1] = "--permission-mode"
  args[#args + 1] = opts.permissionMode
  args[#args + 1] = "--disallowedTools"
  args[#args + 1] = "AskUserQuestion"
  if opts.resumeId then
    args[#args + 1] = "--resume=" .. opts.resumeId
  else
    args[#args + 1] = "--session-id=" .. opts.sessionId
  end
  args[#args + 1] = "--settings"
  args[#args + 1] = opts.settingsJson
  args[#args + 1] = "--include-partial-messages"
  if opts.effort then
    args[#args + 1] = "--effort"
    args[#args + 1] = opts.effort
  end
  args[#args + 1] = "--input-format"
  args[#args + 1] = "stream-json"
  return args
end

-- ---------------------------------------------------------------------------
-- Semver parsing & subprocess helpers
-- ---------------------------------------------------------------------------

function U.parseSemverParts(text)
  if type(text) ~= "string" then
    return nil
  end
  local trimmed = U.trim(text)
  local a, b, c = trimmed:match("(%d+)%.(%d+)%.(%d+)")
  if not a then
    return nil
  end
  return { math.tointeger(a), math.tointeger(b), math.tointeger(c) }
end

function U.compareSemver(a, b)
  for i = 1, 3 do
    if a[i] ~= b[i] then
      return a[i] < b[i] and -1 or 1
    end
  end
  return 0
end

function U.formatSemver(parts)
  return tostring(parts[1]) .. "." .. tostring(parts[2]) .. "." .. tostring(parts[3])
end

function U.runCollect(command, args, env, cwd, timeoutMs)
  local execOpts = {
    command = command,
    args = json.array(args or {}),
    cwd = cwd or "",
    env = env,
  }
  if timeoutMs ~= nil then
    execOpts.timeoutMs = math.max(1, U.clampDelayMs(timeoutMs))
  end

  local ok, resOrErr = pcall(process.exec, execOpts)
  if not ok then
    return {
      code = -1,
      stdout = "",
      stderr = U.errorMessage(resOrErr),
      spawnError = true,
    }
  end
  return resOrErr
end

function U.checkClaudeVersion(env, cwd, timeoutMs)
  local res = U.runCollect("claude", { "--version" }, env, cwd, timeoutMs)
  if res.spawnError then
    error(U.transportError(U.nonEmptyString(res.stderr) or "claude executable not found"))
  end
  if res.timedOut then
    error(U.transportError("claude --version timed out"))
  end
  local text = U.trim(res.stdout)
  local parts = U.parseSemverParts(text)
  if res.code ~= 0 or not parts then
    local detail = U.nonEmptyString(U.trim(res.stderr))
      or U.nonEmptyString(text)
      or ("exit code " .. tostring(res.code))
    error(U.protocolError("cannot determine Claude Code version: " .. detail))
  end
  if U.compareSemver(parts, U.MINIMUM_VERSION) < 0 then
    error(U.protocolError(
      "Claude Code " .. text .. " is below required version " .. U.MINIMUM_VERSION_STR
    ))
  end
  return { parts = parts, version = U.formatSemver(parts) }
end

-- Staged process shutdown: closeStdin (0.6x) -> SIGTERM (0.9x) -> SIGKILL (1.0x).
function U.stopProcessStaged(proc, timeoutMs)
  if not proc then
    return
  end
  local totalMs = math.max(300, U.clampDelayMs(timeoutMs or (U.DEFAULT_SHUTDOWN_TIMEOUT_SEC * 1000)))
  local exited = false
  local stageTok = nil

  task.fork(function()
    pcall(proc.wait, proc)
    exited = true
    if stageTok ~= nil then
      local tok = stageTok
      stageTok = nil
      task.wakeup(tok, true)
    end
  end)

  local function waitStage(stageMs)
    if exited then
      return true
    end
    local delay = U.clampDelayMs(stageMs)
    if delay <= 0 then
      return exited
    end
    local tok = {}
    stageTok = tok
    pcall(task.wait, tok, delay)
    if stageTok == tok then
      stageTok = nil
    end
    return exited
  end

  -- Stage 1: close stdin for graceful EOF shutdown (0 -> 0.6x).
  pcall(proc.closeStdin, proc)
  local stage1Ms = math.ceil(totalMs * 0.6)
  if waitStage(stage1Ms) then
    return
  end

  -- Stage 2: SIGTERM (0.6x -> 0.9x).
  pcall(proc.signal, proc, "SIGTERM")
  local stage2Ms = math.ceil(totalMs * 0.3)
  if waitStage(stage2Ms) then
    return
  end

  -- Stage 3: SIGKILL + wait (0.9x -> 1.0x).
  pcall(proc.kill, proc)
  local stage3Ms = math.max(200, totalMs - stage1Ms - stage2Ms)
  waitStage(stage3Ms)
end

return U
