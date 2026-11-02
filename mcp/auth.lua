local M = {}

---Credentials are runtime-only environment bindings, never saved values.
function M.redact(value, options, depth)
  depth = depth or 0
  if depth > 64 then return "[MCP nesting limit]" end
  if type(value) == "string" then
    for _, bindings in ipairs({ options.env or {}, options.headers or {} }) do
      for _, secret in pairs(bindings) do
        if type(secret) == "string" and #secret > 0 then
          value = value:gsub(secret:gsub("(%W)", "%%%1"), function() return "[redacted]" end)
        end
      end
    end
  elseif type(value) == "table" then
    local result = {}
    for key, item in pairs(value) do result[key] = M.redact(item, options, depth + 1) end
    return result
  end
  return value
end

return M
