local M = { modern = "2026-07-28", legacy = "2025-11-25" }

function M.metadata(capabilities)
  return {
    ["io.modelcontextprotocol/protocolVersion"] = M.modern,
    ["io.modelcontextprotocol/clientInfo"] = { name = "pragtical-assistant", version = "0.2.0" },
    ["io.modelcontextprotocol/clientCapabilities"] = capabilities or {}
  }
end

function M.modern_error(error)
  return error and (error.code == -32022 or error.code == -32021 or error.code == -32020)
end

function M.supported(versions, version)
  if type(versions) ~= "table" then return false end
  for _, value in ipairs(versions or {}) do if value == version then return true end end
  return false
end

return M
