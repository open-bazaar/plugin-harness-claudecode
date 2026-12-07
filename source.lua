-- Publish every native Claude Code stream-json line through bcn.events, before
-- projection or routing, for whoever follows it.
local bcn = require "bcn"
local values = require "values"

local source = {}

local EVENT_NAMES = {
	sent = "harness.source.sent",
	received = "harness.source.received",
}

-- bcn.events.publish encodes context and payload before returning, so this scratch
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
	if not bcn.events.subscribed("harness.source.stderr") then
		return
	end
	local payload = scratch_payload
	payload.source_id = self.id
	payload.sequence = nil
	payload.direction = nil
	payload.data = data
	payload.occurred_at_ms = nil
	payload.monotonic_ns = nil
	bcn.events.publish("harness.source.stderr", self.context, payload)
	payload.data = nil
end

function SourceAudit:publish(data, direction)
	self.sequence = self.sequence + 1
	-- every line would be one event; when nobody follows them, build none
	if not bcn.events.subscribed(EVENT_NAMES[direction]) then
		return
	end
	local occurred_at_ms = bcn.now()
	local observed = bcn.monotonic_ns()
	local payload = scratch_payload
	payload.source_id = self.id
	payload.sequence = self.sequence
	payload.direction = direction
	payload.data = data
	payload.occurred_at_ms = occurred_at_ms
	payload.monotonic_ns = observed
	bcn.events.publish(EVENT_NAMES[direction], self.context, payload, occurred_at_ms)
	payload.data = nil
end

function SourceAudit:close(returncode)
	if self.closed_emitted then
		return
	end
	self.closed_emitted = true
	self.context.turn_id = nil
	bcn.events.publish("harness.source.closed", self.context, {
		provider = "claudecode",
		source_id = self.id,
		sequence = self.sequence,
		returncode = returncode,
	})
end

return source
