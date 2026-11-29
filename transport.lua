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
  self.sourceAudit = opts.sourceAudit or nil

  self.stderrTail = {}
  self.resultErrorTail = {}
  self.pendingControls = {} -- requestId -> { tok, done, value, err }
  self.requestCounter = 0

  self.stopping = false
  self.exited = false
  self.closed = false
  self.fatalError = nil
  self._lastExitInfo = nil
  self._closingTok = nil
  self._exitWaitTok = nil
  self._stderrDone = false
  self._stderrWaitTok = nil

  local spawnOk, procOrErr = pcall(process.spawn, {
    command = "claude",
    args = json.array(opts.args or {}),
    cwd = opts.cwd or "",
    env = opts.env,
  })
  if not spawnOk then
    local msg = U.errorMessage(procOrErr)
    if U.isNotFoundSpawnError(msg) then
      error(U.unavailableError(msg))
    end
    error(U.executionError(msg))
  end
  self.proc = procOrErr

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
  -- 0.3 parity (F97, client.py:224-249): drop any queued item whose caller timed out
  -- before it reached stdin.
  task.fork(function()
    while true do
      local item, ok = self.writeChan:recv()
      if not ok then
        break
      end
      if not item.cancelled then
        local err = nil
        if self.fatalError then
          err = self.fatalError
        elseif self.exited or self.stopping then
          err = U.processExited(self._lastExitInfo or {}, self.stderrTail, self.resultErrorTail)
        else
          -- 0.3 parity (F94, process.py:215-217): audit sent line before writeStdin yields
          -- so sequence ordering strictly precedes any immediate stdout response.
          if self.sourceAudit then
            self.sourceAudit:publish(item.line, "sent")
          end
          local writeOk, writeErr = pcall(self.proc.writeStdin, self.proc, item.line)
          if not writeOk then
            err = U.processExited(
              self._lastExitInfo or { error = U.errorMessage(writeErr) },
              self.stderrTail,
              self.resultErrorTail
            )
          end
        end
        if item.tok ~= nil and not item.cancelled then
          if err ~= nil then
            task.interrupt(item.tok, err)
          else
            task.wakeup(item.tok)
          end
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
      if self.sourceAudit then
        self.sourceAudit:stderr(line .. "\n")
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
      -- 0.3 parity (F94, process.py:379-382): emit raw received line BEFORE decode/filter/projection.
      if self.sourceAudit then
        self.sourceAudit:publish(line .. "\n", "received")
      end
      if not self:_processStdoutLine(line) then
        break
      end
    end

    local waitOk, exitInfo = pcall(self.proc.wait, self.proc)
    if not waitOk or type(exitInfo) ~= "table" then
      exitInfo = { error = (not waitOk) and U.errorMessage(exitInfo) or nil }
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
      local pending = self.pendingControls[requestId]
      if pending ~= nil then
        self.pendingControls[requestId] = nil
        pending.done = true
        pending.value = env
        if pending.tok ~= nil then
          local tok = pending.tok
          pending.tok = nil
          task.wakeup(tok, env)
        end
      end
    end
    return true
  end

  if self.onEnvelope then
    local ok, err = pcall(self.onEnvelope, env)
    if not ok then
      local fatal = U.isClaudeError(err) and err or U.protocolError(U.errorMessage(err))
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
  task.fork(function()
    if type(self.proc.snapshotChildren) == "function" then
      pcall(self.proc.snapshotChildren, self.proc)
    end
    pcall(self.proc.signal, self.proc, "SIGTERM")
  end)
  if self.onFatalError then
    self.onFatalError(err)
  end
end

function ClaudeJsonlTransport:_onExit(info)
  if self.exited then
    return
  end
  self.exited = true
  self._lastExitInfo = info
  self.writeChan:close()

  local exitCode = (type(info) == "table" and U.isStrictInteger(info.code))
    and (math.tointeger(info.code) or info.code)
    or nil
  if self.sourceAudit then
    self.sourceAudit:close(exitCode)
  end

  local exitError = self.fatalError or U.processExited(info, self.stderrTail, self.resultErrorTail)
  self:_failAllControls(exitError)

  if not self.stopping and not self.fatalError and self.onUnexpectedExit then
    self.onUnexpectedExit(exitError, info)
  end

  if self._exitWaitTok ~= nil then
    local tok = self._exitWaitTok
    self._exitWaitTok = nil
    task.wakeup(tok)
  end
end

function ClaudeJsonlTransport:_failAllControls(err)
  local tokens = {}
  for reqId, pending in pairs(self.pendingControls) do
    self.pendingControls[reqId] = nil
    if not pending.done then
      pending.done = true
      pending.err = err
      if pending.tok ~= nil then
        tokens[#tokens + 1] = pending.tok
        pending.tok = nil
      end
    end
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
      error(U.processExited(self._lastExitInfo or {}, self.stderrTail, self.resultErrorTail))
    end
    return nil
  end
  local tok = waitReply and {} or nil
  local item = { line = line, tok = tok, cancelled = false }
  local sent = self.writeChan:try_send(item)
  if not sent then
    if waitReply then
      error(U.processExited(self._lastExitInfo or {}, self.stderrTail, self.resultErrorTail))
    end
    return nil
  end
  return item
end

function ClaudeJsonlTransport:sendEnvelope(obj, timeoutMs)
  if timeoutMs ~= nil then
    local delay = U.clampDelayMs(timeoutMs)
    if delay <= 0 then
      error(U.timeoutError("Claude stdin write timed out"))
    end
    local item = self:_enqueueEnvelope(obj, true)
    local ok, err = pcall(task.wait, item.tok, delay)
    if not ok then
      item.cancelled = true
      if U.isClaudeError(err) then
        error(err)
      end
      if U.isTimeoutWaitError(err) then
        error(U.timeoutError("Claude stdin write timed out"))
      end
      error(U.transportError(U.errorMessage(err)))
    end
    return
  end
  local item = self:_enqueueEnvelope(obj, true)
  local ok, err = pcall(task.wait, item.tok)
  if not ok then
    item.cancelled = true
    error(err)
  end
end

function ClaudeJsonlTransport:sendEnvelopeDetached(obj)
  pcall(self._enqueueEnvelope, self, obj, false)
end

-- 0.3 parity (F97, client.py:224-249): share the single timeout budget across queued send
-- and response wait, and cancel the queued writeChan item before stdin write on timeout.
function ClaudeJsonlTransport:control(request, timeoutMs)
  if not U.isPlainObject(request) or not U.nonEmptyString(request.subtype) then
    error(U.protocolError("control request requires a subtype"))
  end
  if self.fatalError then
    error(self.fatalError)
  end
  if self.exited or self.stopping then
    error(U.processExited(self._lastExitInfo or {}, self.stderrTail, self.resultErrorTail))
  end

  local budgetMs = U.clampDelayMs(timeoutMs)
  if budgetMs <= 0 then
    error(U.timeoutError("Claude control request " .. request.subtype .. " timed out"))
  end
  local deadlineMs = U.nowMonotonicMs() + budgetMs

  local requestId = self:_nextRequestId()
  local pending = { tok = nil, done = false, value = nil, err = nil }
  self.pendingControls[requestId] = pending

  local enqOk, sendItemOrErr = pcall(self._enqueueEnvelope, self, {
    type = "control_request",
    request_id = requestId,
    request = request,
  }, true)
  if not enqOk then
    if self.pendingControls[requestId] == pending then
      self.pendingControls[requestId] = nil
    end
    error(sendItemOrErr)
  end
  local sendItem = sendItemOrErr

  local sendRemMs = deadlineMs - U.nowMonotonicMs()
  if sendRemMs <= 0 then
    sendItem.cancelled = true
    if self.pendingControls[requestId] == pending then
      self.pendingControls[requestId] = nil
    end
    error(U.timeoutError("Claude control request " .. request.subtype .. " timed out"))
  end

  local writeOk, writeErr = pcall(task.wait, sendItem.tok, U.clampDelayMs(sendRemMs))
  if not writeOk then
    sendItem.cancelled = true
    if self.pendingControls[requestId] == pending then
      self.pendingControls[requestId] = nil
    end
    if U.isClaudeError(writeErr) then
      error(writeErr)
    end
    if U.isTimeoutWaitError(writeErr) then
      error(U.timeoutError("Claude control request " .. request.subtype .. " timed out"))
    end
    error(U.transportError(U.errorMessage(writeErr)))
  end

  local res
  if pending.done then
    if pending.err ~= nil then
      error(pending.err)
    end
    res = pending.value
  else
    local waitRemMs = deadlineMs - U.nowMonotonicMs()
    if waitRemMs <= 0 then
      if self.pendingControls[requestId] == pending then
        self.pendingControls[requestId] = nil
      end
      error(U.timeoutError("Claude control request " .. request.subtype .. " timed out"))
    end
    local respTok = {}
    pending.tok = respTok
    local ok, resOrErr = pcall(task.wait, respTok, U.clampDelayMs(waitRemMs))
    pending.tok = nil
    if self.pendingControls[requestId] == pending then
      self.pendingControls[requestId] = nil
    end
    if not ok then
      if U.isClaudeError(resOrErr) then
        error(resOrErr)
      end
      if U.isTimeoutWaitError(resOrErr) then
        error(U.timeoutError("Claude control request " .. request.subtype .. " timed out"))
      end
      error(U.transportError(U.errorMessage(resOrErr)))
    end
    res = resOrErr
  end

  return P.parseControlResponse(res)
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

function ClaudeJsonlTransport:replyControlSuccess(requestId, payload, timeoutMs)
  self:sendEnvelope({
    type = "control_response",
    response = {
      subtype = "success",
      request_id = requestId,
      response = payload,
    },
  }, timeoutMs)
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
  local stopError = self.fatalError or U.processExited(self._lastExitInfo or {}, self.stderrTail, self.resultErrorTail)
  self:_failAllControls(stopError)
  self.writeChan:close()

  local tok = {}
  self._closingTok = tok
  local effectiveTimeout = timeoutMs ~= nil and timeoutMs or self.shutdownTimeoutMs
  pcall(U.stopProcessStaged, self.proc, effectiveTimeout)
  if not self.exited then
    local exitTok = {}
    self._exitWaitTok = exitTok
    pcall(task.wait, exitTok, 250)
    if self._exitWaitTok == exitTok then
      self._exitWaitTok = nil
    end
  end
  if self.sourceAudit then
    local exitCode = (type(self._lastExitInfo) == "table" and U.isStrictInteger(self._lastExitInfo.code))
      and (math.tointeger(self._lastExitInfo.code) or self._lastExitInfo.code)
      or nil
    self.sourceAudit:close(exitCode)
  end
  self.closed = true
  self._closingTok = nil
  task.multi_wakeup(tok)
end

ClaudeJsonlTransport.__close = ClaudeJsonlTransport.close

return ClaudeJsonlTransport
