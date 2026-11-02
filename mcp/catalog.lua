local core = require "core"
local headers = require "plugins.assistant.mcp.headers"
local M = {}

function M.list(client, method, field, cancelled)
  client.catalogs = client.catalogs or {}
  local cache = client.catalogs[method]
  if cache and cache.expires > system.get_time() and cache.revision == client.catalog_revision then return cache.items end
  local items, seen, cursor, ttl = {}, {}, nil, 300
  for _ = 1, 100 do
    local result, err = client:await(method, { cursor = cursor }, cancelled)
    if not result then return nil, err and err.message or "MCP catalog failed" end
    if type(result[field]) ~= "table" then return nil, "Invalid MCP catalog response" end
    for _, item in ipairs(result[field]) do
      if type(item) ~= "table" then return nil, "Invalid MCP catalog entry" end
      local valid, problem = true
      if method == "tools/list" and client.options and client.options.transport == "streamable_http" and not client.legacy then
        if type(item.inputSchema) ~= "table" then valid, problem = false, "Invalid tool input schema"
        else valid, problem = headers.parameters(item.inputSchema, nil) end
      end
      if valid then items[#items + 1] = item
      else core.warn("Assistant MCP: excluded tool %s: %s", tostring(item.name), tostring(problem)) end
      if #items > 1000 then return nil, "MCP catalog exceeds 1000 entries" end
    end
    ttl = math.min(ttl, math.max(0, (tonumber(result.ttlMs) or 300000) / 1000))
    cursor = result.nextCursor
    if not cursor then
      table.sort(items, function(a, b) return tostring(a.name or a.uri) < tostring(b.name or b.uri) end)
      client.catalogs[method] = { items = items, expires = system.get_time() + ttl, revision = client.catalog_revision }
      if method == "tools/list" and client.transport then
        client.transport.schemas = {}
        for _, item in ipairs(items) do if type(item.name) == "string" then client.transport.schemas[item.name] = item.inputSchema end end
      end
      return items
    end
    if type(cursor) ~= "string" or cursor == "" or seen[cursor] then return nil, "Invalid MCP pagination cursor" end
    seen[cursor] = true
  end
  return nil, "MCP pagination exceeds 100 pages"
end

return M
