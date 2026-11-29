-- Native stream-json source audit publisher (matching 0.3 source.py, F94).
-- Emits every raw sent/received JSONL line, stderr line, and close boundary
-- BEFORE filtering or projection via bazaar.audit.emit.

local json = require("bazaar.json")
local time = require("bazaar.time")
local auditOk, auditMod = pcall(require, "bazaar.audit")
local audit = auditOk and auditMod or nil

local U = require("util")

local SourceAudit = {}
SourceAudit.__index = SourceAudit

function SourceAudit.new(opts)
  local o = type(opts) == "table" and opts or {}
  return setmetatable({
    id = U.randomUUIDv7(),
    sequence = 0,
    turnId = nil,
    closed = false,
    agentId = U.nonEmptyString(o.agentId),
    sessionId = U.nonEmptyString(o.sessionId),
    providerSessionId = U.nonEmptyString(o.providerSessionId),
  }, SourceAudit)
end

function SourceAudit:_context(includeTurn)
  local ctx = {
    harness = "claudecode",
  }
  if self.agentId then
    ctx.agent_id = self.agentId
  end
  if self.sessionId then
    ctx.session_id = self.sessionId
  end
  if self.providerSessionId then
    ctx.provider_session_id = self.providerSessionId
  end
  if includeTurn and U.nonEmptyString(self.turnId) then
    ctx.turn_id = self.turnId
  end
  return ctx
end

function SourceAudit:stderr(data)
  if not audit or type(audit.emit) ~= "function" then
    return
  end
  local occurredAtMs = time.nowMs()
  local monoNs = U.nowMonotonicNs()
  pcall(audit.emit, "harness.source.stderr", {
    provider = "claudecode",
    source_id = self.id,
    data = tostring(data or ""),
  }, {
    level = "info",
    occurredAtMs = occurredAtMs,
    monotonicNs = monoNs,
    context = self:_context(true),
  })
end

function SourceAudit:publish(data, direction)
  local occurredAtMs = time.nowMs()
  local monoNs = U.nowMonotonicNs()
  self.sequence = self.sequence + 1
  if not audit or type(audit.emit) ~= "function" then
    return
  end
  pcall(audit.emit, "harness.source." .. tostring(direction), {
    provider = "claudecode",
    source_id = self.id,
    sequence = self.sequence,
    direction = direction,
    data = tostring(data or ""),
    occurred_at_ms = occurredAtMs,
    monotonic_ns = monoNs,
  }, {
    level = "info",
    occurredAtMs = occurredAtMs,
    monotonicNs = monoNs,
    context = self:_context(true),
  })
end

function SourceAudit:close(returncode)
  if self.closed then
    return
  end
  self.closed = true
  if not audit or type(audit.emit) ~= "function" then
    return
  end
  local occurredAtMs = time.nowMs()
  local monoNs = U.nowMonotonicNs()
  pcall(audit.emit, "harness.source.closed", {
    provider = "claudecode",
    source_id = self.id,
    sequence = self.sequence,
    returncode = (returncode ~= nil) and returncode or json.null,
  }, {
    level = "info",
    occurredAtMs = occurredAtMs,
    monotonicNs = monoNs,
    context = self:_context(false),
  })
end

return SourceAudit
