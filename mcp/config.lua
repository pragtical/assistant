local common = require "core.common"
local config = require "core.config"
local json = require "core.json"
local jsonutil = require "plugins.assistant.jsonutil"

local M = { defaults = { timeout = 120, connection_timeout = 30,
  max_timeout = 600, reset_timeout_on_progress = true } }
local fields = { enabled = true, transport = true, command = true, args = true,
  cwd = true, url = true, env_from_env = true, headers_from_env = true,
  timeout = true, connection_timeout = true, max_timeout = true,
  reset_timeout_on_progress = true, approval = true }

local function read(path)
  local file = io.open(path, "rb")
  if not file then return { version = 1, servers = {} } end
  local text = file:read(1048577); file:close()
  if #text > 1048576 then return nil, "MCP configuration exceeds 1 MB" end
  local ok, value = pcall(json.decode, text)
  if not ok or type(value) ~= "table" or value.version ~= 1 or type(value.servers) ~= "table" then
    return nil, "Invalid MCP configuration (expected version 1 and servers object)"
  end
  return value
end

function M.path(project)
  return project and project .. "/.pragtical/assistant/mcp.json" or USERDIR .. "/assistant/mcp.json"
end

local function strings(map)
  if map == nil then return true end
  if type(map) ~= "table" then return false end
  for key, value in pairs(map) do
    if type(key) ~= "string" or not key:match("^[%w_-]+$")
      or type(value) ~= "string" or not value:match("^[%a_][%w_]*$") then return false end
  end
  return true
end

---@param id string
---@param spec table
---@return table|nil, string|nil
function M.validate(id, spec)
  if type(id) ~= "string" or #id > 48 or not id:match("^[%w_-]+$") then return nil, "Invalid server name" end
  if type(spec) ~= "table" then return nil, "Server definition must be an object" end
  for key in pairs(spec) do if not fields[key] then return nil, "Unsupported MCP setting: " .. tostring(key) end end
  local result = common.merge({}, spec)
  result.transport = result.transport or (spec.command and "stdio" or "streamable_http")
  if result.enabled ~= nil and type(result.enabled) ~= "boolean" then return nil, "enabled must be boolean" end
  if result.approval and result.approval ~= "ask" then return nil, "MCP calls require approval" end
  if not strings(result.env_from_env) or not strings(result.headers_from_env) then
    return nil, "Credential bindings must map names to environment variable names"
  end
  for key, maximum in pairs({ timeout = 600, connection_timeout = 120, max_timeout = 3600 }) do
    local value = result[key]
    if value ~= nil and (type(value) ~= "number" or value ~= value or value < 1 or value > maximum) then
      return nil, key .. " must be between 1 and " .. maximum .. " seconds"
    end
  end
  if (result.max_timeout or M.defaults.max_timeout) < (result.timeout or M.defaults.timeout) then
    return nil, "max_timeout must be at least timeout"
  end
  if result.reset_timeout_on_progress ~= nil and type(result.reset_timeout_on_progress) ~= "boolean" then
    return nil, "reset_timeout_on_progress must be boolean"
  end
  if result.cwd ~= nil and (type(result.cwd) ~= "string" or result.cwd:find("%z")) then return nil, "Invalid working directory" end
  if result.transport == "stdio" then
    if type(result.command) ~= "string" or result.command == "" or result.command:find("[%c]") or result.url then
      return nil, "Local servers require one executable and a separate argument list"
    end
    if result.args ~= nil and type(result.args) ~= "table" then return nil, "args must be an array" end
    for key, arg in pairs(result.args or {}) do
      if type(key) ~= "number" or key < 1 or key % 1 ~= 0 or key > #result.args
        or type(arg) ~= "string" or arg:find("%z") then return nil, "Invalid argument list" end
    end
    if result.headers_from_env then return nil, "HTTP headers are not valid for stdio" end
  elseif result.transport == "streamable_http" then
    if result.command or result.args or result.env_from_env then return nil, "HTTP servers cannot launch processes" end
    if type(result.url) ~= "string" or result.url:find("[%c%s@#]") then return nil, "Invalid MCP URL" end
    local scheme, host = result.url:match("^(https?)://([^/:?]+)")
    if not scheme or scheme == "http" and host ~= "localhost" and host ~= "127.0.0.1" then
      return nil, "Use HTTPS, or explicitly trusted localhost HTTP"
    end
  else return nil, "Supported transports are stdio and streamable_http" end
  return result
end

-- This is an exact identity, not a security-sensitive short hash.
function M.identity(spec)
  local function encode(value)
    if type(value) ~= "table" then return jsonutil.encode(value) end
    local keys, out = {}, {}
    for key in pairs(value) do keys[#keys + 1] = key end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    for _, key in ipairs(keys) do out[#out + 1] = jsonutil.encode(tostring(key)) .. ":" .. encode(value[key]) end
    return "{" .. table.concat(out, ",") .. "}"
  end
  return encode(spec)
end

function M.load(project)
  local result, errors = {}, {}
  local function merge(source, scope)
    if source ~= nil and type(source) ~= "table" then errors[#errors + 1] = scope .. " servers must be an object"; return end
    for id, spec in pairs(source or {}) do
      local valid, err = M.validate(id, spec)
      if result[id] then errors[#errors + 1] = tostring(id) .. ": conflicting " .. scope .. " definition"
      elseif valid then result[id] = { id = id, spec = valid, scope = scope, project = project }
      else errors[#errors + 1] = tostring(id) .. ": " .. err end
    end
  end
  local conf = config.plugins.assistant or {}
  local user, err = read(M.path())
  if user then merge(user.servers, "user") else errors[#errors + 1] = err end
  merge(conf.mcp and conf.mcp.servers, "settings")
  if project then
    local data, problem = read(M.path(project))
    if data then merge(data.servers, "project") else errors[#errors + 1] = problem end
  end
  return result, errors
end

function M.save(id, spec, project)
  if type(id) ~= "string" or not id:match("^[%w_-]+$") then return false, "Invalid MCP server ID" end
  if spec then local valid, err = M.validate(id, spec); if not valid then return false, err end; spec = valid end
  local path = M.path(project)
  local data, err = read(path)
  if not data then return false, err end
  data.servers[id] = spec
  local payload = jsonutil.encode(data, { literal_strings = true })
  common.mkdirp(path:match("^(.*)/"))
  local file, problem = io.open(path .. ".tmp", "wb")
  if not file then return false, problem end
  local ok, write_error = file:write(payload)
  local closed = file:close()
  if not ok or not closed then os.remove(path .. ".tmp"); return false, write_error or "Could not save MCP settings" end
  local renamed, rename_error = os.rename(path .. ".tmp", path)
  if not renamed and PLATFORM == "Windows" and system.get_file_info(path) then
    local backed_up = os.rename(path, path .. ".backup")
    if backed_up then
      renamed, rename_error = os.rename(path .. ".tmp", path)
      if renamed then os.remove(path .. ".backup") else os.rename(path .. ".backup", path) end
    end
  end
  if not renamed then os.remove(path .. ".tmp"); return false, rename_error end
  -- Plugins may wrap os.rename; success must mean the replacement happened.
  if system.get_file_info(path .. ".tmp") then
    return false, "MCP configuration was not replaced; edits remain in the temporary file"
  end
  local saved = io.open(path, "rb")
  if not saved then return false, "Could not verify the saved MCP configuration" end
  local contents = saved:read(#payload + 1)
  saved:close()
  if contents ~= payload then return false, "Saved MCP configuration does not match the requested changes" end
  return true
end

function M.resolve(spec, project)
  local result = common.merge({}, spec)
  result.command = spec.command and { spec.command } or nil
  for _, arg in ipairs(spec.args or {}) do result.command[#result.command + 1] = arg end
  result.cwd = spec.cwd or project or "."
  if project and not common.is_absolute_path(result.cwd) then result.cwd = project .. "/" .. result.cwd end
  result.env, result.headers = {}, {}
  for _, pair in ipairs({ { spec.env_from_env, result.env }, { spec.headers_from_env, result.headers } }) do
    for name, variable in pairs(pair[1] or {}) do
      local value = os.getenv(variable)
      if not value or value == "" or value:find("[\r\n%z]") then return nil, "Missing or invalid environment binding: " .. name end
      pair[2][name] = value
    end
  end
  return result
end

function M.import(text)
  local ok, value = pcall(json.decode, text)
  if not ok or type(value) ~= "table" then return nil, "Expected JSON object" end
  local source = value.mcpServers or value.servers
  if type(source) ~= "table" then return nil, "Expected mcpServers or servers" end
  local result = {}
  for id, spec in pairs(source) do
    if type(spec) == "table" and spec.type then
      spec = common.merge({}, spec)
      if spec.transport then return nil, "Use either type or transport, not both" end
      spec.transport = (spec.type == "http" or spec.type == "streamable-http") and "streamable_http" or spec.type
      spec.type = nil
    end
    local valid, err = M.validate(id, spec)
    if not valid then return nil, tostring(id) .. ": " .. err end
    result[id] = valid
  end
  return result
end

return M
