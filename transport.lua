-- Base JSONL Control Transport shared by ephemeral inspect/quota calls
-- and persistent ClaudeSession instances (Lua 5.5 / idiomatic bazaar.process + bazaar.task).

local json = require("bazaar.json")
local log = require("bazaar.log")
local process = require("bazaar.process")
local task = require("bazaar.task")

local U = require("util")
local P = require("protocol")

local ClaudeJsonlTransport = {}
ClaudeJsonlTransport.__index = ClaudeJsonlTransport

function ClaudeJsonlTransport.new(opts)
  local self = setmetatable({}, ClaudeJsonlTransport)
  self.shutdownTimeoutMs = opts.shutdownTimeoutMs or (U.DEFAULT_SHUTDOWN_TIMEOUT_SEC * 1000)
  self.onEnvelope = opts.onEnvelope or nil
  self.onFatalError = opts.onFatalError or nil
  self.onUnexpectedExit = opts.onUnexpectedExit or nil

  self.stderrTail = {}
  self.resultErrorTail = {}
  self.pendingControls = {} -- requestId -> waitToken
  self.requestCounter = 0

  self.stopping = false
  self.exited = false
  self.closed = false
  self.fatalError = nil
  self._closingTok = nil
  self._stderrDone = false
  self._stderrWaitTok = nil

  self.proc = process.spawn({
    command = "claude",
    args = json.array(opts.args or {}),
    cwd = opts.cwd or "",
    env = opts.env,
  })

  self.writeChan = task.channel()
  self:_startLoops()
  return self
end

function ClaudeJsonlTransport:_nextRequestId()
  self.requestCounter = self.requestCounter + 1
  return "req_" .. tostring(self.requestCounter) .. "_" .. U.randomHex(4)
end

function ClaudeJsonlTransport:_startLoops()
  -- Serialized stdin writer coroutine backed by an unbounded cooperative channel.
  task.fork(function()
    while true do
      local item, ok = self.writeChan:recv()
      if not ok then
        break
      end
      local err = nil
      if self.fatalError then
        err = self.fatalError
      elseif self.exited or self.stopping then
        err = U.processExited({ code = -1 }, self.stderrTail, self.resultErrorTail)
      else
        local writeOk, writeErr = pcall(self.proc.writeStdin, self.proc, item.line)
        if not writeOk then
          err = U.processExited(
            { code = -1, error = U.errorMessage(writeErr) },
            self.stderrTail,
            self.resultErrorTail
          )
        end
      end
      if item.tok ~= nil then
        if err ~= nil then
          task.interrupt(item.tok, err)
        else
          task.wakeup(item.tok)
        end
      end
    end
  end)

  -- Pull-based stderr line reader coroutine.
  task.fork(function()
    while true do
      local ok, line = pcall(self.proc.readStderrLine, self.proc)
      if not ok or line == nil then
        break
      end
      if U.trim(line) ~= "" then
        U.pushTail(self.stderrTail, line)
        log.debug("claude stderr", { text = string.sub(line, 1, 500) })
      end
    end
    self._stderrDone = true
    if self._stderrWaitTok ~= nil then
      local tok = self._stderrWaitTok
      self._stderrWaitTok = nil
      task.wakeup(tok)
    end
  end)

  -- Pull-based stdout NDJSON reader coroutine + exit supervision.
  task.fork(function()
    while not self.fatalError do
      local ok, line = pcall(self.proc.readLine, self.proc, U.MAX_JSONL_BYTES)
      if not ok then
        if not self.stopping and not self.fatalError then
          local errMsg = U.errorMessage(line)
          if errMsg:find("exceeds", 1, true) or errMsg:find("limit", 1, true) then
            self:_triggerFatal(U.protocolError("stdout JSONL item exceeds 1 MiB"))
          else
            self:_triggerFatal(U.transportError("Claude CLI stdout read failed: " .. errMsg))
          end
        end
        break
      end
      if line == nil then
        break
      end
      if not self:_processStdoutLine(line) then
        break
      end
    end

    local waitOk, exitInfo = pcall(self.proc.wait, self.proc)
    if not waitOk or type(exitInfo) ~= "table" then
      exitInfo = { code = -1, error = (not waitOk) and U.errorMessage(exitInfo) or nil }
    end
    if not self._stderrDone then
      local tok = {}
      self._stderrWaitTok = tok
      pcall(task.wait, tok, 200)
      if self._stderrWaitTok == tok then
        self._stderrWaitTok = nil
      end
    end
    self:_onExit(exitInfo)
  end)
end

function ClaudeJsonlTransport:_processStdoutLine(rawLine)
  local decOk, envOrErr = pcall(P.decodeStdoutLine, rawLine)
  if not decOk then
    local err = U.isProtocolError(envOrErr) and envOrErr or U.protocolError(U.errorMessage(envOrErr))
    self:_triggerFatal(err)
    return false
  end
  local env = envOrErr
  if not env then
    return true
  end

  if env.type == "result" then
    self.resultErrorTail = {}
    if U.isArray(env.errors) then
      for i = 1, #env.errors do
        local errItem = env.errors[i]
        if type(errItem) == "string" then
          local trimmed = U.trim(errItem)
          if trimmed ~= "" then
            U.pushTail(self.resultErrorTail, trimmed)
          end
        end
      end
    end
  end

  if env.type == "control_response" then
    local requestId = type(env.response) == "table" and env.response.request_id or nil
    if type(requestId) == "string" then
      local tok = self.pendingControls[requestId]
      if tok ~= nil then
        self.pendingControls[requestId] = nil
        task.wakeup(tok, env)
      end
    end
    return true
  end

  if self.onEnvelope then
    local ok, err = pcall(self.onEnvelope, env)
    if not ok then
      local fatal = U.isTransportError(err) and err or U.protocolError(U.errorMessage(err))
      self:_triggerFatal(fatal)
      return false
    end
  end
  return true
end

function ClaudeJsonlTransport:_triggerFatal(err)
  if self.fatalError then
    return
  end
  self.fatalError = err
  self.writeChan:close()
  self:_failAllControls(err)
  pcall(self.proc.signal, self.proc, "SIGTERM")
  if self.onFatalError then
    self.onFatalError(err)
  end
end

function ClaudeJsonlTransport:_onExit(info)
  if self.exited then
    return
  end
  self.exited = true
  self.writeChan:close()

  local exitError = self.fatalError or U.processExited(info, self.stderrTail, self.resultErrorTail)
  self:_failAllControls(exitError)

  if not self.stopping and not self.fatalError and self.onUnexpectedExit then
    self.onUnexpectedExit(exitError, info)
  end
end

function ClaudeJsonlTransport:_failAllControls(err)
  local tokens = {}
  for reqId, tok in pairs(self.pendingControls) do
    tokens[#tokens + 1] = tok
    self.pendingControls[reqId] = nil
  end
  for i = 1, #tokens do
    task.interrupt(tokens[i], err)
  end
end

function ClaudeJsonlTransport:_enqueueEnvelope(obj, waitReply)
  local validated = P.validateEnvelope(obj)
  local line = json.encode(validated) .. "\n"
  if #line > U.MAX_JSONL_BYTES then
    error(U.protocolError("outgoing JSONL item exceeds 1 MiB"))
  end
  if self.fatalError then
    if waitReply then
      error(self.fatalError)
    end
    return nil
  end
  if self.writeChan:closed() or self.exited or self.stopping then
    if waitReply then
      error(U.processExited({ code = -1 }, self.stderrTail, self.resultErrorTail))
    end
    return nil
  end
  local tok = waitReply and {} or nil
  local sent = self.writeChan:try_send({ line = line, tok = tok })
  if not sent then
    if waitReply then
      error(U.processExited({ code = -1 }, self.stderrTail, self.resultErrorTail))
    end
    return nil
  end
  return tok
end

function ClaudeJsonlTransport:sendEnvelope(obj)
  local tok = self:_enqueueEnvelope(obj, true)
  task.wait(tok)
end

function ClaudeJsonlTransport:sendEnvelopeDetached(obj)
  pcall(self._enqueueEnvelope, self, obj, false)
end

function ClaudeJsonlTransport:control(request, timeoutMs)
  if not U.isPlainObject(request) or not U.nonEmptyString(request.subtype) then
    error(U.protocolError("control request requires a subtype"))
  end
  if self.fatalError then
    error(self.fatalError)
  end
  if self.exited or self.stopping then
    error(U.processExited({ code = -1 }, self.stderrTail, self.resultErrorTail))
  end

  local requestId = self:_nextRequestId()
  local tok = {}
  self.pendingControls[requestId] = tok

  task.fork(function()
    local sendOk, sendErr = pcall(self.sendEnvelope, self, {
      type = "control_request",
      request_id = requestId,
      request = request,
    })
    if not sendOk and self.pendingControls[requestId] == tok then
      self.pendingControls[requestId] = nil
      task.interrupt(tok, sendErr)
    end
  end)

  local ok, resOrErr = pcall(task.wait, tok, U.clampDelayMs(timeoutMs))
  if self.pendingControls[requestId] == tok then
    self.pendingControls[requestId] = nil
  end
  if not ok then
    if U.isTransportError(resOrErr) then
      error(resOrErr)
    end
    local msg = U.errorMessage(resOrErr)
    if msg == "timeout" or msg:sub(-9) == ": timeout" then
      error(U.transportError("Claude control request " .. request.subtype .. " timed out"))
    end
    error(U.transportError(msg))
  end
  return P.parseControlResponse(resOrErr)
end

function ClaudeJsonlTransport:replyControlError(requestId, errorMessage)
  if not U.nonEmptyString(requestId) then
    return
  end
  local msg = U.nonEmptyString(errorMessage)
    or (U.isJsTruthy(errorMessage) and tostring(errorMessage) or "Control request error")
  self:sendEnvelopeDetached({
    type = "control_response",
    response = {
      subtype = "error",
      request_id = requestId,
      error = msg,
    },
  })
end

function ClaudeJsonlTransport:replyControlSuccess(requestId, payload)
  self:sendEnvelope({
    type = "control_response",
    response = {
      subtype = "success",
      request_id = requestId,
      response = payload,
    },
  })
end

function ClaudeJsonlTransport:replyControlSuccessDetached(requestId, payload)
  self:sendEnvelopeDetached({
    type = "control_response",
    response = {
      subtype = "success",
      request_id = requestId,
      response = payload,
    },
  })
end

function ClaudeJsonlTransport:close(timeoutMs)
  if self.closed then
    return
  end
  if self._closingTok ~= nil then
    task.multi_wait(self._closingTok)
    return
  end
  self.stopping = true
  local stopError = self.fatalError or U.processExited({ code = 0 }, self.stderrTail, self.resultErrorTail)
  self:_failAllControls(stopError)
  self.writeChan:close()

  local tok = {}
  self._closingTok = tok
  local effectiveTimeout = timeoutMs ~= nil and timeoutMs or self.shutdownTimeoutMs
  pcall(U.stopProcessStaged, self.proc, effectiveTimeout)
  self.closed = true
  self._closingTok = nil
  task.multi_wakeup(tok)
end

ClaudeJsonlTransport.__close = ClaudeJsonlTransport.close

return ClaudeJsonlTransport
