local core = require "core"
local common = require "core.common"
local protocol = require "plugins.assistant.mcp.protocol"
local auth = require "plugins.assistant.mcp.auth"
local defaults = require("plugins.assistant.mcp.config").defaults

local Client = {}
Client.__index = Client

function Client.new(options, factory)
  local self = setmetatable({ options = options, pending = {}, progress = {}, serial = 0, capabilities = {} }, Client)
  if not factory then factory = require("plugins.assistant.mcp." .. (options.transport == "stdio" and "stdio" or "http")).new end
  -- A transport or a LuaJIT trace can keep these callbacks alive after close.
  -- Detach their shared target without weakening ownership of a live client.
  local target = self
  function self.detach() target = nil end
  local ok, transport, err = pcall(factory, options,
    function(message) if target then target:receive(message) end end,
    function(problem) if target then target:close(problem) end end)
  if not ok or not transport then self.detach() end
  if not ok then return nil, "MCP transport could not start; check its endpoint, executable and runtime" end
  if not transport then return nil, err end
  if self.closed then transport:close(); return nil, self.close_reason or "MCP transport closed during startup" end
  self.transport = transport
  return self
end

function Client:receive(message)
  if self.closed or type(message) ~= "table" or message.jsonrpc ~= "2.0" then return end
  if message.method then
    if type(message.method) ~= "string" then return end
    if message.id == nil and message.method == "notifications/progress" then
      local params = message.params
      if type(params) == "table" and (type(params.progressToken) == "string" or type(params.progressToken) == "number") then
        local update = self.progress[params.progressToken]
        if update then update(params.progress) end
      end
    elseif message.id ~= nil and self.legacy then
      core.add_thread(function()
        local result, err
        if message.method == "ping" then result = {}
        elseif message.method == "elicitation/create" and self.elicit then result, err = self.elicit(message.params)
        else err = "Unsupported MCP client request" end
        if not self.closed then self.transport:send({ jsonrpc = "2.0", id = message.id,
          result = result, error = err and { code = -32601, message = err } or nil }) end
      end)
    elseif message.id == nil and (message.method == "notifications/tools/list_changed"
      or message.method == "notifications/resources/list_changed" or message.method == "notifications/prompts/list_changed") then
      self.catalog_revision = (self.catalog_revision or 0) + 1
    end
    return
  end
  local pending = self.pending[message.id]
  if not pending then return end
  self.pending[message.id] = nil
  local err = type(message.error) == "table" and auth.redact(message.error, self.options) or nil
  if message.error ~= nil and not err or message.result ~= nil and message.error ~= nil
    or not err and type(message.result) ~= "table" then
    err = { code = -32603, message = "MCP returned an invalid response" }
  end
  if err then err.message = type(err.message) == "string" and auth.redact(err.message, self.options) or "Invalid MCP error response" end
  pending(message.result, err)
end

---@return table handle
function Client:request(method, params, callback, timeout)
  self.serial = self.serial + 1
  local id, owner = self.serial, self
  local execution = method == "tools/call" or method == "resources/read" or method == "prompts/get"
  local idle = timeout or (execution and (self.options.timeout or defaults.timeout)
    or (self.options.connection_timeout or defaults.connection_timeout))
  local reset = execution and timeout == nil and self.options.reset_timeout_on_progress ~= false
  local maximum = reset and (self.options.max_timeout or defaults.max_timeout) or idle
  local started = system.get_time()
  local deadline, absolute = started + idle, started + maximum
  local token = execution and ("assistant-mcp-" .. id) or nil
  local function complete(result, err)
    if not owner then return end
    owner.pending[id] = nil
    if token then owner.progress[token] = nil end
    -- A caller may retain the cancel handle even after the timer exits.
    local notify = callback
    owner, callback = nil, nil
    notify(result, err)
  end
  local handle = {}
  function handle.cancel(reason)
    local client = owner
    if not client then return end
    complete(nil, { message = reason or "MCP request cancelled" })
    if client.transport and not client.closed then
      if client.transport.cancel then client.transport:cancel(id)
      else client.transport:send({ jsonrpc = "2.0", method = "notifications/cancelled", params = { requestId = id } }) end
    end
  end
  if self.closed then complete(nil, { message = "MCP client closed" }); return handle end
  params = common.merge({}, params)
  params._meta = common.merge({}, params._meta)
  if not self.legacy then params._meta = common.merge(params._meta, protocol.metadata(self.capabilities)) end
  if token then
    params._meta.progressToken = token
    local previous = -math.huge
    self.progress[token] = function(value)
      local now = system.get_time()
      if type(value) ~= "number" or value ~= value or value < 0 or value == math.huge
        or value <= previous or now >= deadline or now >= absolute then return end
      previous = value
      if reset then deadline = math.min(now + idle, absolute) end
    end
  end
  if next(params._meta) == nil then params._meta = nil end
  self.pending[id] = complete
  local ok, err = self.transport:send({ jsonrpc = "2.0", id = id, method = method, params = params },
    { timeout = maximum + 1 })
  if not ok then complete(nil, { message = err or "MCP send failed" }); return handle end
  if not owner then return handle end
  core.add_thread(function()
    while owner do
      local now = system.get_time()
      if now >= deadline or now >= absolute then
        local server = owner.options.server_id or "server"
        local target = params.name or params.uri
        local operation = method .. (type(target) == "string" and (" (" .. target:sub(1, 160) .. ")") or "")
        local limit = now >= absolute and "absolute limit" or "inactivity limit"
        handle.cancel(auth.redact(string.format("MCP %s: %s timed out after %.2fs (%s %.2fs); the operation may have completed; not retried",
          server, operation, now - started, limit, now >= absolute and maximum or idle), owner.options))
        return
      end
      coroutine.yield(0.02)
    end
  end)
  return handle
end

---Cooperative bridge for the existing coroutine-based tool executor.
function Client:await(method, params, cancelled, timeout)
  if not coroutine.isyieldable() then return nil, { message = "MCP requests require an asynchronous editor thread" } end
  local done, result, err
  local handle = self:request(method, params, function(value, problem) result, err, done = value, problem, true end, timeout)
  while not done do
    if cancelled and cancelled() then handle.cancel() end
    if not done then coroutine.yield(0.01) end
  end
  return result, err
end

function Client:connect(cancelled)
  local result, err = self:await("server/discover", {}, cancelled,
    math.min(5, self.options.connection_timeout or defaults.connection_timeout))
  if cancelled and cancelled() then return nil, "MCP connection cancelled" end
  if self.closed then return nil, self.close_reason or "MCP transport closed" end
  if result then
    if not protocol.supported(result.supportedVersions, protocol.modern) then return nil, "Unsupported MCP protocol version" end
    self.server_capabilities = result.capabilities or {}
  elseif protocol.modern_error(err) then return nil, "Server requires unsupported MCP capabilities or version"
  elseif err and (err.code == 401 or err.code == 403) then return nil, err.message
  elseif self.options.transport == "streamable_http"
    and (not err or not err.http_status or err.http_status < 400 or err.http_status >= 500
      or err.http_status == 429) then
    return nil, err and err.message or "MCP discovery failed"
  else
    self.legacy = true
    self.transport.legacy = true
    local legacy = require "plugins.assistant.mcp.legacy"
    result, err = legacy.connect(self, cancelled)
    if not result then return nil, err end
  end
  self.server_instructions = type(result.instructions) == "string" and result.instructions or nil
  self.ready = true
  return true
end

function Client:close(reason)
  if self.closed then return end
  self.closed = true
  self.close_reason = reason
  self.detach()
  if self.transport then self.transport:close() end
  self.transport, self.elicit = nil, nil
  self.options.env, self.options.headers = nil, nil
  local pending = self.pending
  self.pending = {}
  for _, callback in pairs(pending) do callback(nil, { message = reason or "MCP client closed" }) end
end

return Client
