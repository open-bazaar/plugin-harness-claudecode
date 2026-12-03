-- Query Claude Code CLI metadata (version, models, workspace skills, MCP servers)
-- without creating an agent session or turn.
local bcn = require "bcn"
local client_mod = require "client"
local errors = require "errors"
local protocol = require "protocol"
local skills_mod = require "skills"
local values = require "values"

local inspection = {}

local EMPTY = values.EMPTY

local CONNECTION = {
	connected = "connected",
	pending = "connecting",
	disabled = "disabled",
}

local function read_models(response)
	local out = {}
	if not values.is_table(response) then
		return bcn.json.array(out)
	end
	local items = values.opt(response.models)
	if not values.is_table(items) then
		return bcn.json.array(out)
	end
	for _, item in ipairs(items) do
		if values.is_table(item) then
			local value = values.nonempty_string(values.opt(item.value))
			if value ~= nil then
				local name = values.opt(item.displayName)
				local raw_efforts = values.opt(item.supportedEffortLevels)
				local efforts = {}
				if values.is_table(raw_efforts) and bcn.json.is_array(raw_efforts) then
					for _, effort in ipairs(raw_efforts) do
						if values.is_string(effort) then
							efforts[#efforts + 1] = effort
						end
					end
				end
				out[#out + 1] = {
					id = value,
					name = values.is_string(name) and name or value,
					efforts = bcn.json.array(efforts),
					default = (value == "default"),
				}
			end
		end
	end
	return bcn.json.array(out)
end

local function read_mcp_servers(response)
	local out = {}
	if not values.is_table(response) then
		return bcn.json.array(out)
	end
	local items = values.opt(response.mcpServers)
	if not values.is_table(items) then
		return bcn.json.array(out)
	end
	for _, item in ipairs(items) do
		if values.is_table(item) then
			local name = values.nonempty_string(values.opt(item.name))
			if name ~= nil then
				local status = values.opt(item.status)
				local err_text = values.nonempty_string(values.opt(item.error))
				local connection = nil
				if status == "failed" then
					connection = { kind = "failed", reason = err_text or "failed" }
				elseif values.is_string(status) then
					connection = CONNECTION[status]
				end
				local auth = status == "needs-auth" and "signed_out" or nil
				local tools = {}
				local raw_tools = values.opt(item.tools)
				if values.is_table(raw_tools) and bcn.json.is_array(raw_tools) then
					for _, tool in ipairs(raw_tools) do
						if values.is_table(tool) and values.is_string(values.opt(tool.name)) then
							local desc = values.opt(tool.description)
							local schema = values.opt(tool.inputSchema)
							tools[#tools + 1] = {
								name = tool.name,
								description = values.is_string(desc) and desc or nil,
								input_schema = (values.is_table(schema) and not bcn.json.is_array(schema))
									and bcn.json.strip_nulls(schema) or nil,
							}
						end
					end
				end
				out[#out + 1] = {
					name = name,
					connection = connection,
					auth = auth,
					tools = bcn.json.array(tools),
				}
			end
		end
	end
	return bcn.json.array(out)
end

function inspection.inspect(workspace, timeout_ms)
	local budget = values.clamp_timeout_ms(timeout_ms, 60000)
	local deadline = bcn.monotonic_ms() + budget
	local function remaining()
		local rem = deadline - bcn.monotonic_ms()
		if rem <= 0 then
			error(errors.timeout("Claude inspection timed out"), 0)
		end
		return rem
	end

	local version = nil
	local client = nil
	local ok, result = pcall(function()
		local _, formatted = protocol.check_version(workspace, EMPTY, remaining())
		version = formatted
		client = client_mod.start({
			args = {
				"-p",
				"--input-format",
				"stream-json",
				"--output-format",
				"stream-json",
				"--verbose",
			},
			dir = workspace,
			env = EMPTY,
			timeout_ms = remaining(),
		})
		local initialized = client:initialize(remaining())
		local models_ans = client:control({ subtype = "list_models" }, remaining())
		local servers_ans = client:control({ subtype = "mcp_status" }, remaining())
		return {
			available = true,
			version = version,
			models = read_models(models_ans.response),
			skills = skills_mod.read(initialized),
			mcp_servers = read_mcp_servers(servers_ans.response),
			error = nil,
		}
	end)
	if client ~= nil then
		pcall(client.aclose, client, 5000)
	end
	if ok then
		return result
	end
	return {
		available = version ~= nil,
		version = version,
		models = bcn.json.array({}),
		skills = bcn.json.array({}),
		mcp_servers = bcn.json.array({}),
		error = errors.message(result),
	}
end

return inspection
