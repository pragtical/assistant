local json = require "core.json"
local jsonutil = require "plugins.assistant.jsonutil"

local M = {}

-- ACP forms deliberately support only MCP's restricted, flat schema.
function M.fields(schema)
  if type(schema) ~= "table" or schema.type ~= "object" or type(schema.properties) ~= "table" then
    return nil, "Elicitation requires a flat object schema"
  end
  local fields, required = {}, {}
  if schema.required ~= nil and type(schema.required) ~= "table" then return nil, "Invalid required fields" end
  for _, name in ipairs(schema.required or {}) do required[name] = true end
  for name, property in pairs(schema.properties) do
    if type(name) ~= "string" or type(property) ~= "table" then return nil, "Invalid elicitation property" end
    local kind = property.type
    if kind ~= "string" and kind ~= "boolean" and kind ~= "number" and kind ~= "integer"
      and not (kind == "array" and type(property.items) == "table"
        and (type(property.items.enum) == "table" or type(property.items.anyOf) == "table")) then
      return nil, "Unsupported elicitation field: " .. name
    end
    for _, bound in ipairs({ "minimum", "maximum", "minLength", "maxLength", "minItems", "maxItems" }) do
      if property[bound] ~= nil and type(property[bound]) ~= "number" then
        return nil, "Invalid schema bound: " .. bound
      end
    end
    if property.enum ~= nil and type(property.enum) ~= "table"
      or property.oneOf ~= nil and type(property.oneOf) ~= "table"
      or property.enumNames ~= nil and type(property.enumNames) ~= "table" then return nil, "Invalid enum schema" end
    for _, option in ipairs(property.oneOf or {}) do
      if type(option) ~= "table" or type(option.const) ~= "string" then return nil, "Invalid enum choice" end
    end
    if kind == "array" then
      for _, option in ipairs(property.items.anyOf or {}) do
        if type(option) ~= "table" or type(option.const) ~= "string" then return nil, "Invalid array choice" end
      end
    end
    if property.format and property.format ~= "email" and property.format ~= "uri"
      and property.format ~= "date" and property.format ~= "date-time" then
      return nil, "Unsupported field format: " .. tostring(property.format)
    end
    local normalized = name:lower():gsub("[^%a]", "")
    local sensitive = { password = true, passphrase = true, apikey = true, accesstoken = true,
      refreshtoken = true, privatekey = true, recoverycode = true, paymentcredentials = true }
    if property.pattern or property.format == "password" or property.writeOnly or sensitive[normalized] then
      return nil, "Unsupported or sensitive elicitation field: " .. name
    end
    fields[#fields + 1] = { id = name, schema = property, required = required[name] == true }
  end
  table.sort(fields, function(a, b) return a.id < b.id end)
  return fields
end

function M.value(field, input, selected)
  local p, value = field.schema, selected
  if value == nil then
    if input == "" and not field.required then return nil, nil, true end
    if p.type == "boolean" then
      if input == "true" then value = true elseif input == "false" then value = false end
    elseif p.type == "number" or p.type == "integer" then value = tonumber(input)
    elseif p.type == "array" then
      if not input:match("^%s*%[") then return nil, "Expected a JSON array" end
      local ok, decoded = pcall(json.decode, input)
      if ok then value = decoded end
    else value = input end
  end
  if p.type == "boolean" and type(value) ~= "boolean"
    or (p.type == "number" or p.type == "integer") and type(value) ~= "number"
    or p.type == "string" and type(value) ~= "string"
    or p.type == "array" and type(value) ~= "table" then return nil, "Invalid " .. p.type end
  if type(value) == "number" then
    if value ~= value or value == math.huge or value == -math.huge
      or p.type == "integer" and value % 1 ~= 0
      or p.minimum and value < p.minimum or p.maximum and value > p.maximum then
      return nil, "Number outside allowed range"
    end
  elseif type(value) == "string" then
    local length = utf8.len(value)
    if not length or p.minLength and length < p.minLength or p.maxLength and length > p.maxLength then
      return nil, "Invalid string length"
    end
    if p.format == "email" and not value:match("^[^%s@]+@[^%s@]+%.[^%s@]+$")
      or p.format == "uri" and not value:match("^[%a][%w+.-]*:")
      or p.format == "date" and not value:match("^%d%d%d%d%-%d%d%-%d%d$")
      or p.format == "date-time" and not value:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d") then
      return nil, "Invalid " .. p.format
    end
  end
  local function in_enum(v, values)
    for _, candidate in ipairs(values) do if candidate == v then return true end end
    return false
  end
  if p.enum and not in_enum(value, p.enum) then return nil, "Choose an allowed value" end
  if p.oneOf then
    local found = false
    for _, option in ipairs(p.oneOf) do if option.const == value then found = true end end
    if not found then return nil, "Choose an allowed value" end
  end
  if p.type == "array" then
    if p.minItems and #value < p.minItems or p.maxItems and #value > p.maxItems then
      return nil, "Invalid number of selections"
    end
    local seen = {}
    local allowed = p.items.enum or {}
    if p.items.anyOf then
      allowed = {}
      for _, option in ipairs(p.items.anyOf) do allowed[#allowed + 1] = option.const end
    end
    for k, v in pairs(value) do
      if type(k) ~= "number" or k % 1 ~= 0 or k < 1 or k > #value
        or not in_enum(v, allowed) or p.uniqueItems and seen[v] then return nil, "Invalid selection" end
      seen[v] = true
    end
    if #value == 0 then value = jsonutil.empty_array end
  end
  return value
end

function M.validate(schema, answers)
  local fields, err = M.fields(schema)
  if not fields then return nil, err end
  local result = {}
  for _, field in ipairs(fields) do
    local value = answers[field.id]
    if value == nil then
      if field.required then return nil, "Missing field: " .. field.id end
    else
      local valid, problem = M.value(field, "", value)
      if problem then return nil, field.id .. ": " .. problem end
      result[field.id] = valid
    end
  end
  return result
end

function M.url(url)
  if type(url) ~= "string" or url:find("[%c%s]") then return nil end
  local host = url:match("^https://([^/?#]+)")
  if not host or host:find("@", 1, true) then return nil end
  return host
end

return M
