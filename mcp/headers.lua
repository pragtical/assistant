local json = require "core.json"
local M = {}
local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function base64(text)
  local result = {}
  for index = 1, #text, 3 do
    local a, b, c = text:byte(index, index + 2)
    local number = a * 65536 + (b or 0) * 256 + (c or 0)
    local function char(shift) local value = math.floor(number / 2 ^ shift) % 64; return alphabet:sub(value + 1, value + 1) end
    result[#result + 1] = char(18) .. char(12) .. (b and char(6) or "=") .. (c and char(0) or "=")
  end
  return table.concat(result)
end

function M.value(value)
  value = tostring(value)
  if value:find("[^\t -~]") or value:match("^%s") or value:match("%s$") or value:match("^=%?base64%?.*%?=$") then
    return "=?base64?" .. base64(value) .. "?="
  end
  return value
end

---Mirror only statically reachable primitive properties, never arbitrary headers.
function M.parameters(schema, arguments)
  local headers, seen, count = {}, {}, 0
  local function walk(node, value, reachable, depth)
    count = count + 1
    if depth > 64 or count > 10000 then return false, "MCP header schema exceeds its limits" end
    local name = node["x-mcp-header"]
    if name ~= nil then
      if not reachable or type(name) ~= "string" or not name:match("^[!#$%%&'*+%.%^_`|~%w%-]+$")
        or seen[name:lower()] or node.type ~= "string" and node.type ~= "integer" and node.type ~= "boolean" then
        return false, "Invalid x-mcp-header schema annotation"
      end
      seen[name:lower()] = true
      if value ~= nil and value ~= json.null then
        if node.type == "integer" and (type(value) ~= "number" or value % 1 ~= 0 or math.abs(value) > 9007199254740991)
          or node.type == "string" and type(value) ~= "string" or node.type == "boolean" and type(value) ~= "boolean" then
          return false, "Invalid MCP mirrored parameter type"
        end
        headers["Mcp-Param-" .. name] = M.value(value)
      end
    end
    for key, child in pairs(node) do
      if type(child) == "table" then
        if key == "properties" then
          for property, property_schema in pairs(child) do
            if type(property_schema) == "table" then
              local property_value
              if type(value) == "table" then property_value = value[property] end
              local valid, err = walk(property_schema, property_value, reachable, depth + 1)
              if not valid then return false, err end
            end
          end
        else
          local valid, err = walk(child, nil, false, depth + 1)
          if not valid then return false, err end
        end
      end
    end
    return true
  end
  local ok, err = walk(schema or {}, arguments, true, 0)
  if not ok then return nil, err end
  return headers
end

return M
