-- Publish every native Claude Code stream-json line before projection or routing.
local bcn = require "bcn"
local values = require "values"

local source = {}

local EVENT_NAMES = {
	sent = "harness.source.sent",
	received = "harness.source.received",
}

-- bcn.audit.publish encodes context and payload before returning, so this scratch
-- payload is refilled per packet instead of allocating a new table each time.
local scratch_payload = { provider = "claudecode" }

local SourceAudit = {}
SourceAudit.__index = SourceAudit

function source.new(context)
	return setmetatable({
		context = values.copy_shallow(context),
		id = bcn.uuid.v7(),
		sequence = 0,
		closed_emitted = false,
	}, SourceAudit)
end

function SourceAudit:set_turn_id(turn_id)
	self.context.turn_id = turn_id
end

function SourceAudit:stderr(data)
	local payload = scratch_payload
	payload.source_id = self.id
	payload.sequence = nil
	payload.direction = nil
	payload.data = data
	payload.occurred_at_ms = nil
	payload.monotonic_ns = nil
	bcn.audit.publish("harness.source.stderr", self.context, payload)
	payload.data = nil
end

function SourceAudit:publish(data, direction)
	local occurred_at_ms = bcn.now()
	local observed = bcn.monotonic_ns()
	self.sequence = self.sequence + 1
	local payload = scratch_payload
	payload.source_id = self.id
	payload.sequence = self.sequence
	payload.direction = direction
	payload.data = data
	payload.occurred_at_ms = occurred_at_ms
	payload.monotonic_ns = observed
	bcn.audit.publish(EVENT_NAMES[direction], self.context, payload, occurred_at_ms)
	payload.data = nil
end

function SourceAudit:close(returncode)
	if self.closed_emitted then
		return
	end
	self.closed_emitted = true
	self.context.turn_id = nil
	bcn.audit.publish("harness.source.closed", self.context, {
		provider = "claudecode",
		source_id = self.id,
		sequence = self.sequence,
		returncode = returncode,
	})
end

return source
