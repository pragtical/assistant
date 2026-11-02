local common = require "core.common"
local json = require "core.json"
local jsonutil = require "plugins.assistant.jsonutil"
local routing = require "plugins.assistant.mcp.headers"

local M = {}
M.__index = M

function M.new(options, receive, failure)
  local ok, http = pcall(require, "core.http")
  if not ok then return nil, "MCP HTTP is unavailable because networking is disabled" end
  return setmetatable({ options = options, receive = receive, failure = failure, http = http, pending = {} }, M)
end

function M:send(message, request_options)
  if self.closed then return false, "MCP transport closed" end
  local pending = { cancelled = false, method = message.method }
  local expects_reply = message.method ~= nil and message.id ~= nil
  local key = expects_reply and message.id or pending
  self.pending[key] = pending
  local headers = common.merge({}, self.options.headers)
  headers["Content-Type"], headers.Accept = "application/json", "application/json, text/event-stream"
  if not self.legacy then
    headers["MCP-Protocol-Version"] = "2026-07-28"
    headers["Mcp-Method"] = message.method
    local name = message.params and (message.params.name or message.params.uri)
    headers["Mcp-Name"] = name and routing.value(name)
    if message.method == "tools/call" then
      local schema = self.schemas and self.schemas[message.params.name]
      local mirrored, err = routing.parameters(schema, message.params.arguments)
      if not mirrored then self.pending[key] = nil; return false, err end
      for header, value in pairs(mirrored) do headers[header] = value end
    end
  else
    headers["MCP-Protocol-Version"] = self.version or "2025-11-25"
    headers["Mcp-Session-Id"] = self.session
  end
  local buffer, count, content_type, delivered, response_status = "", 0, "", false, 0
  local event_data = {}
  local function deliver(text)
    local ok, value = pcall(json.decode, text)
    if not ok or type(value) ~= "table" then pending.error = "Invalid MCP JSON response"; pending.cancelled = true; return end
    if value.jsonrpc ~= "2.0" then pending.error = "Invalid MCP JSON-RPC response"; pending.cancelled = true; return end
    if value.id ~= nil and value.method == nil then
      if not expects_reply or value.id ~= message.id or delivered then return end
      delivered = true
      self.pending[key] = nil
    elseif value.method == "notifications/progress" then
      local token = message.params and message.params._meta and message.params._meta.progressToken
      if type(value.params) ~= "table" or token == nil or value.params.progressToken ~= token then return end
    elseif value.method ~= nil and value.id ~= nil and not self.legacy then
      pending.error = "Modern MCP servers must use MRTR, not server-initiated requests"
      pending.cancelled = true
      return
    end
    self.receive(value)
  end
  local function drain_sse(final)
    while true do
      local ending = buffer:find("[\r\n]")
      if not ending then break end
      if not final and buffer:sub(ending, ending) == "\r" and ending == #buffer then break end
      local line = buffer:sub(1, ending - 1)
      local length = buffer:sub(ending, ending + 1) == "\r\n" and 2 or 1
      buffer = buffer:sub(ending + length)
      if line == "" then
        if #event_data > 0 then deliver(table.concat(event_data, "\n")); event_data = {} end
        if delivered or pending.cancelled then break end
      else
        local value = line:match("^data: ?(.*)$")
        if value then event_data[#event_data + 1] = value end
      end
    end
  end
  self.http.request("POST", self.options.url, {
    headers = headers, body = jsonutil.encode(message, { literal_strings = true }),
    decode_json = false, timeout = request_options and request_options.timeout
      or self.options.connection_timeout or 30,
    is_cancelled = function() return self.closed or pending.cancelled or delivered end,
    on_redirect = function(info)
      if info.status >= 300 and info.status < 400 then
        pending.cancelled, pending.error = true, "MCP redirects are refused; configure the final endpoint explicitly"
        -- core.http clones options on redirect. Never forward credentials.
        for key in pairs(headers) do headers[key] = nil end
      end
    end,
    on_header = function(info)
      response_status = info.status or 0
      local values = info.headers or {}
      content_type = tostring(values["content-type"] or values["Content-Type"] or ""):lower()
      if self.legacy and message.method == "initialize" then
        self.session = values["mcp-session-id"] or values["Mcp-Session-Id"] or self.session
      end
    end,
    on_chunk = function(text)
      if pending.cancelled or self.closed then return end
      if delivered then return end
      count = count + #text
      if count > 4 * 1024 * 1024 then pending.cancelled, pending.error = true, "MCP response exceeds 4 MB"; return end
      buffer = buffer .. text
      if response_status < 300 and content_type:find("text/event-stream", 1, true) then
        drain_sse(false)
      end
    end,
    on_done = function(ok, _, result, info)
      self.pending[key] = nil
      if not self.closed and not pending.cancelled and response_status < 300
        and content_type:find("text/event-stream", 1, true) then drain_sse(true) end
      if delivered then return end
      if self.closed or pending.cancelled and not pending.error then return end
      if pending.error then self.receive({ jsonrpc = "2.0", id = message.id, error = { message = pending.error } }); return end
      local status = info and info.status or 0
      if status == 401 or status == 403 then
        self.receive({ jsonrpc = "2.0", id = message.id, error = { code = status,
          http_status = status, message = "MCP authorization required; configure credential environment bindings" } }); return
      end
      if status >= 300 then
        local parsed, value = pcall(json.decode, buffer)
        local err = parsed and type(value) == "table" and value.error
        err = type(err) == "table" and common.merge({}, err)
          or { code = status, message = "MCP HTTP status " .. tostring(status) }
        err.http_status = status
        self.receive({ jsonrpc = "2.0", id = message.id, error = err })
        return
      end
      if not content_type:find("text/event-stream", 1, true) and buffer ~= "" then deliver(buffer)
      elseif type(result) == "table" and result.jsonrpc then deliver(jsonutil.encode(result)) end
      if expects_reply and not delivered then
        self.receive({ jsonrpc = "2.0", id = message.id, error = { code = status,
          message = ok and "MCP response ended without a matching result" or "MCP HTTP request failed" } })
      end
    end
  })
  return true
end

function M:cancel(id)
  local pending = self.pending[id]
  if pending then
    pending.cancelled = true; self.pending[id] = nil
    if self.legacy and pending.method ~= "initialize" and not self.closed then
      self:send({ jsonrpc = "2.0", method = "notifications/cancelled", params = { requestId = id } })
    end
  end
end

function M:close()
  self.closed = true
  for _, pending in pairs(self.pending) do pending.cancelled = true end
  self.pending, self.options.headers = {}, {}
end

return M
