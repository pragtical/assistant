local protocol = require "plugins.assistant.mcp.protocol"
local M = {}

function M.connect(client, cancelled)
  local result, err = client:await("initialize", { protocolVersion = protocol.legacy,
    clientInfo = { name = "pragtical-assistant", version = "0.2.0" }, capabilities = client.capabilities }, cancelled)
  if not result then return nil, err and err.message or "MCP initialization failed" end
  if not protocol.supported({ protocol.legacy, "2025-06-18", "2025-03-26" }, result.protocolVersion) then
    return nil, "Unsupported legacy MCP protocol version"
  end
  client.transport.version = result.protocolVersion
  client.server_capabilities = result.capabilities or {}
  local ok, problem = client.transport:send({ jsonrpc = "2.0", method = "notifications/initialized" })
  if not ok then return nil, problem end
  return result
end

return M
