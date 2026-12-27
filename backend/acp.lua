local core = require "core"
local common = require "core.common"
local config = require "core.config"
local json = require "core.json"
local jsonutil = require "plugins.assistant.jsonutil"
local Backend = require "plugins.assistant.backend"
local Conversation = require "plugins.assistant.conversation"
local assistant_tools = require "plugins.assistant.tools"
local tool_context = require "plugins.assistant.tool_context"
local transport = require "plugins.assistant.backend.transport"
local Tool = require "plugins.assistant.tool"
local Terminal = require "plugins.assistant.backend.acp_terminal"
local permission = require "plugins.assistant.permission"

---Agent Client Protocol backend.
---@class assistant.backend.AcpBackend : assistant.Backend
---@field transport assistant.transport|nil
---@field initialized boolean
---@field next_id integer
---@field closed boolean
---@field pending table
local AcpBackend = Backend:extend()

local READ_SIZE = 1024 * 8
local WRITE_SIZE = 64 * 1024
local SEND_REQUEST_TIMEOUT = 600
local UI_UPDATE_INTERVAL = 0.08
local REASONING_EFFORT_VALUES = {
  none = true,
  low = true,
  medium = true,
  high = true
}

---Handle yield ui.
local function yield_ui(delay)
  if coroutine.isyieldable() then
    core.redraw = true
    coroutine.yield(delay)
  end
end

---Handle debug log.
local function debug_log(...)
  local conf = config.plugins.assistant or {}
  if conf.debug then core.log(...) end
end

---Handle protocol log.
local function protocol_log(...)
  local conf = config.plugins.assistant or {}
  if conf.debug then core.log(...) end
end

---Handle raw logging enabled.
local function raw_logging_enabled()
  local conf = config.plugins.assistant or {}
  return conf.log_raw_messages ~= false
end

---Return whether reasoning activity messages are enabled.
---@return boolean enabled
local function reasoning_activity_messages_enabled()
  local conf = config.plugins and config.plugins.assistant or {}
  return conf.reasoning_activity_messages ~= false
end

---Append raw message.
local function append_raw_message(conversation, kind, message)
  if raw_logging_enabled() and conversation and conversation.append_raw_response then
    conversation:append_raw_response(kind, message)
  end
end

---Append protocol log.
local function append_protocol_log(agent, conversation, direction, message)
  local conf = config.plugins.assistant or {}
  if not conf.log_protocol then return end
  local project_dir = conversation and conversation.project_dir
    or (core.root_project() and core.root_project().path)
    or "."
  local dir = Conversation.logs_dir(project_dir)
  local info = system.get_file_info(dir)
  if not (info and info.type == "dir") then
    local ok, err = common.mkdirp(dir)
    if not ok then
      core.error("Assistant: could not create protocol log directory %s: %s", dir, err)
      return
    end
  end
  local path = Conversation.log_path(project_dir, agent and agent.name or "acp")
  local fp, err = io.open(path, "ab")
  if not fp then
    core.error("Assistant: could not write protocol log %s: %s", path, err)
    return
  end
  local line = jsonutil.encode({
    at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
    direction = direction,
    message = message
  }) .. "\n"
  for index = 1, #line, WRITE_SIZE do
    fp:write(line:sub(index, index + WRITE_SIZE - 1))
    yield_ui()
  end
  fp:close()
end

---Parse jsonl.
local function parse_jsonl(buffer, on_message)
  while true do
    local idx = buffer:find("\n", 1, true)
    if not idx then break end
    local line = buffer:sub(1, idx - 1)
    buffer = buffer:sub(idx + 1)
    if line:sub(-1) == "\r" then line = line:sub(1, -2) end
    if line ~= "" then
      local ok, msg = pcall(json.decode, line)
      if ok and type(msg) == "table" then
        on_message(msg)
      else
        protocol_log("Assistant ACP parse failed: %s", tostring(msg))
      end
    end
  end
  return buffer
end

---Handle request key.
local function request_key(id)
  if id == nil then return nil end
  return tostring(id)
end

---Handle response error text.
local function response_error_text(msg)
  local err = msg and msg.error
  if not err then return nil end
  if type(err) == "table" then
    local text = tostring(err.message or err.code or "request failed")
    if err.data ~= nil then
      local ok, data = pcall(jsonutil.encode, err.data)
      text = text .. ": " .. (ok and data or tostring(err.data))
    end
    return text
  end
  return tostring(err)
end

---Handle stale session error.
local function stale_session_error(text)
  text = tostring(text or ""):lower()
  return text:find("session", 1, true) ~= nil
    and text:find("not found", 1, true) ~= nil
end

---Handle capture response.
local function capture_response(state, msg)
  if msg and msg.method ~= nil then return false end
  local key = request_key(msg and msg.id)
  if not key or not state.pending[key] then return false end
  state.responses[key] = msg
  state.pending[key] = nil
  if state.callbacks and state.callbacks[key] then
    local callback = state.callbacks[key]
    state.callbacks[key] = nil
    callback(not msg.error, response_error_text(msg), msg.result, msg.error)
    return true
  end
  if msg.error then
    local err = response_error_text(msg)
    if state.allow_stale_session_retry and not state.did_retry_stale_session and stale_session_error(err) then
      state.stale_session = true
      state.did_retry_stale_session = true
    else
      state.error = err
    end
  end
  return true
end

---Handle project roots text.
local function project_roots_text()
  local roots = {}
  for _, project in ipairs(core.projects or {}) do
    if project.path and project.path ~= "" then
      table.insert(roots, common.normalize_path(project.path) or project.path)
    end
  end
  return #roots > 0 and table.concat(roots, ", ") or "none"
end

---Normalize path.
local function normalize_path(path, conversation)
  if not path or path == "" then return nil end
  local absolute = path
  if not common.is_absolute_path(path) then
    absolute = (conversation and conversation.project_dir or ".") .. PATHSEP .. path
  end
  return common.normalize_path(absolute) or absolute
end

---Handle project root for.
local function project_root_for(path)
  for _, project in ipairs(core.projects or {}) do
    local root = common.normalize_path(project.path) or project.path
    if path == root or common.path_belongs_to(path, root) then return root end
  end
end

---Handle assert project path.
local function assert_project_path(path, conversation, read_only)
  local absolute = normalize_path(path, conversation)
  if not absolute then return nil, "missing path" end
  if project_root_for(absolute) then return absolute end
  if read_only and config.plugins.assistant and config.plugins.assistant.allow_any_read_path then
    return absolute
  end
  return nil, "path is outside loaded project roots: " .. absolute .. "\nAllowed project roots: " .. project_roots_text()
end

---Handle last user message.
local function last_user_message(conversation)
  for i = #conversation.messages, 1, -1 do
    local message = conversation.messages[i]
    if message.role == "user" and not (message.meta and message.meta.provider_only) then
      return message.message or ""
    end
  end
  return ""
end

---Handle shell quote.
local function shell_quote(text)
  text = tostring(text or "")
  if text:match("^[%w%._%-%/:=]+$") then return text end
  return "'" .. text:gsub("'", "'\\''") .. "'"
end

---Handle command text.
local function command_text(params)
  local command = params and (params.command or params.cmd or params.program)
  if type(command) == "table" then
    local parts = {}
    for _, part in ipairs(command) do table.insert(parts, shell_quote(part)) end
    return table.concat(parts, " ")
  end
  local args = params and params.args
  if type(args) == "table" then
    local parts = { shell_quote(command or "") }
    for _, arg in ipairs(args) do table.insert(parts, shell_quote(arg)) end
    return table.concat(parts, " ")
  end
  return tostring(command or "")
end

---Handle first text.
local function first_text(...)
  for i = 1, select("#", ...) do
    local value = select(i, ...)
    if value ~= nil and value ~= "" then return tostring(value) end
  end
end

---Add unique line.
local function add_unique_line(lines, seen, label, value)
  if value == nil or value == "" then return end
  value = tostring(value)
  local line = label and (label .. ": " .. value) or value
  if seen[line] then return end
  seen[line] = true
  table.insert(lines, line)
end

---Handle permission request body.
local function permission_request_body(params)
  local tool_call = params.toolCall or params.tool_call or {}
  local raw_input = tool_call.rawInput or tool_call.raw_input or params.rawInput or {}
  local lines = {}
  local seen = {}

  add_unique_line(lines, seen, nil, first_text(params.description, params.reason, tool_call.description))
  add_unique_line(lines, seen, "Kind", tool_call.kind or params.kind)
  add_unique_line(lines, seen, "Command", params.command or raw_input.command or raw_input.cmd)
  add_unique_line(lines, seen, "Query", raw_input.query)
  add_unique_line(lines, seen, "Path", raw_input.path or raw_input.uri)

  if type(tool_call.locations) == "table" then
    for _, location in ipairs(tool_call.locations) do
      if type(location) == "table" then
        add_unique_line(lines, seen, "Path", location.path or location.uri)
      end
    end
  elseif type(params.locations) == "table" then
    for _, location in ipairs(params.locations) do
      if type(location) == "table" then
        add_unique_line(lines, seen, "Path", location.path or location.uri)
      end
    end
  end

  if #lines == 0 then return "Approve this assistant action?" end
  return table.concat(lines, "\n")
end

---Handle approval denied.
local function approval_denied(decision)
  decision = tostring(decision or ""):lower()
  return decision == "deny"
    or decision == "denied"
    or decision == "decline"
    or decision == "reject"
    or decision == "rejected"
    or decision == "no"
    or decision == "cancel"
    or decision == "cancelled"
end

---Handle option field.
local function option_field(option, field)
  if type(option) ~= "table" then return nil end
  local value = option[field]
  return value ~= nil and tostring(value) or nil
end

---Handle option matches.
local function option_matches(option, patterns)
  local text = table.concat({
    option_field(option, "optionId") or "",
    option_field(option, "id") or "",
    option_field(option, "kind") or "",
    option_field(option, "name") or "",
    option_field(option, "value") or ""
  }, " "):lower()
  for _, pattern in ipairs(patterns) do
    if text:find(pattern, 1, true) then return true end
  end
  return false
end

---Handle approval option id.
local function approval_option_id(options, allow)
  if type(options) ~= "table" then return nil end
  local wanted = allow and { "allow", "approve", "accept" } or { "reject", "deny", "decline" }
  local avoided = allow and { "reject", "deny", "decline" } or { "allow", "approve", "accept" }
  for _, option in ipairs(options) do
    if option_matches(option, wanted) then
      return option.optionId or option.id or option.value or option.kind or option.name
    end
  end
  for _, option in ipairs(options) do
    if type(option) == "table" and not option_matches(option, avoided) then
      return option.optionId or option.id or option.value or option.kind or option.name
    end
  end
end

---Handle response text from update.
local function response_text_from_update(update)
  if type(update) ~= "table" then return nil end
  local value = update.text or update.delta or update.content or update.message
  if type(value) == "string" then return value end
  if type(value) == "table" then
    if type(value.text) == "string" then return value.text end
    local parts = {}
    for _, item in ipairs(value) do
      if type(item) == "string" then
        table.insert(parts, item)
      elseif type(item) == "table" and type(item.text) == "string" then
        table.insert(parts, item.text)
      end
    end
    if #parts > 0 then return table.concat(parts) end
  end
end

---Update kind.
local function update_kind(update)
  if type(update) ~= "table" then return nil end
  return update.sessionUpdate or update.type or update.update or update.kind
end

---Set the status.
local function set_status(conversation, status)
  if conversation.status ~= status then
    conversation:set_status(status, { autosave = false })
  end
end

---Handle emit update.
local function emit_update(callback, state, response, meta, force)
  local now = system.get_time()
  if not force and now - (state.last_ui_update or 0) < UI_UPDATE_INTERVAL then
    state.pending_response = response
    state.pending_meta = meta
    return
  end
  state.last_ui_update = now
  state.pending_response = nil
  state.pending_meta = nil
  callback(true, nil, response, meta)
end

---Handle flush ui update.
local function flush_ui_update(callback, state)
  if state.pending_meta then
    emit_update(callback, state, state.pending_response or state.response, state.pending_meta, true)
  end
end

---Return whether pending interaction is available.
local function has_pending_interaction(state)
  return next(state.pending_requests or {}) ~= nil
end

---Handle short path.
local function short_path(path)
  path = tostring(path or "")
  if path == "" then return nil end
  local home = os.getenv("HOME")
  if home and home ~= "" and (path == home or path:sub(1, #home + 1) == home .. PATHSEP) then
    path = "~" .. path:sub(#home + 1)
  end
  if #path <= 90 then return path end
  return "..." .. path:sub(-87)
end

---Handle display limited.
local function display_limited(text, limit)
  text = tostring(text or "")
  limit = limit or 12000
  if #text <= limit then return text end
  return text:sub(1, limit) .. "\n\n... truncated for transcript ..."
end

---Handle fenced.
local function fenced(text, language)
  return "```" .. (language or "text") .. "\n" .. display_limited(text) .. "\n```"
end

---Handle looks like diff.
local function looks_like_diff(text)
  text = tostring(text or "")
  return text:find("\ndiff %-%-git ", 1, false)
    or text:find("^diff %-%-git ", 1, false)
    or (text:find("\n@@", 1, true) and text:find("\n--- ", 1, true) and text:find("\n+++ ", 1, true))
end

---Handle activity path.
local function activity_path(call)
  if type(call) ~= "table" then return nil end
  local raw = call.rawInput or call.raw_input or call.input or {}
  if type(raw) == "table" and (raw.path or raw.uri) then return raw.path or raw.uri end
  if type(call.locations) == "table" then
    for _, location in ipairs(call.locations) do
      if type(location) == "table" and (location.path or location.uri) then
        return location.path or location.uri
      end
    end
  end
end

local activity_caches = setmetatable({}, { __mode = "k" })

-- Index ID-addressed entities incrementally instead of scanning history per chunk.
local function find_activity(conversation, key)
  local messages, cache = conversation.messages, activity_caches[conversation]
  if not cache or cache.messages ~= messages or #messages < cache.count
    or cache.tail ~= messages[cache.count] then
    cache = { messages = messages, count = 0, entries = {} }
    activity_caches[conversation] = cache
  end
  for index = cache.count + 1, #messages do
    local entry = messages[index]
    local id = entry.meta and entry.meta.acp_activity_key
    if id then cache.entries[id] = { entry = entry, index = index } end
  end
  cache.count, cache.tail = #messages, messages[#messages]
  local found = cache.entries[key]
  if found and messages[found.index] == found.entry then return found.entry end
end

---Add activity or patch an existing ID-addressed activity in place.
local function add_activity(conversation, text, key)
  local entry = key and not key:match("^thought:") and find_activity(conversation, key)
  if entry then
    entry.message = text
    conversation:touch(entry)
    return entry
  end
  text = tostring(text or "")
  if text == "" then return end
  local last = conversation:last()
  if last
    and last.role == "activity"
    and (last.message == text or (key and last.meta and last.meta.acp_activity_key == key))
  then
    return
  end
  return conversation:add("activity", text, {
    autosave = false,
    meta = {
      acp_activity = true,
      acp_activity_key = key
    }
  })
end

---Handle tool activity text.
local function tool_activity_text(update, conversation)
  local call = update.toolCall or update.tool_call or update.call or update
  local title = first_text(call.title, update.title, call.name, call.tool, "ACP tool activity")
  local lines = { title }
  local raw_input = call.rawInput or call.raw_input or update.rawInput or update.raw_input
  local run_command = type(raw_input) == "table" and (raw_input.command or raw_input.cmd)
  if type(run_command) == "string" and run_command ~= "" then
    local reason = Tool.command_reason(raw_input) or Tool.command_reason(call) or Tool.command_reason(update)
    if reason then table.insert(lines, "Reason: " .. reason .. "\n") end
    table.insert(lines, "Command:\n\n" .. Tool.fenced(run_command, "sh"))
  end
  local raw_path = activity_path(call) or activity_path(update)
  local path = short_path(raw_path)
  if raw_path then
    table.insert(lines, "Path: " .. Tool.file_link_or_ticked(raw_path, {
      project_dir = conversation and conversation.project_dir
    }, nil, path))
  end
  local status = call.status or update.status
  if status and status ~= "" then table.insert(lines, "Status: " .. tostring(status)) end
  local raw_output = call.rawOutput or call.raw_output or update.rawOutput or update.raw_output
  if type(raw_output) == "table" then
    add_unique_line(lines, {}, "Message", raw_output.message)
    add_unique_line(lines, {}, "Code", raw_output.code)
    if type(raw_output.detailedContent) == "string"
      and raw_output.detailedContent ~= ""
      and looks_like_diff(raw_output.detailedContent)
    then
      table.insert(lines, "")
      table.insert(lines, fenced(raw_output.detailedContent, "diff"))
    end
  elseif raw_output ~= nil and raw_output ~= "" then
    if looks_like_diff(raw_output) then
      table.insert(lines, "")
      table.insert(lines, fenced(raw_output, "diff"))
    else
      add_unique_line(lines, {}, "Output", raw_output)
    end
  end
  return table.concat(lines, "\n")
end

---Handle merged tool update.
local function merged_tool_update(state, update)
  local id = update.toolCallId or update.tool_call_id or update.id
  state.acp_tool_calls = state.acp_tool_calls or {}
  local prior = id and state.acp_tool_calls[tostring(id)] or nil
  if not prior then
    if id then state.acp_tool_calls[tostring(id)] = update end
    return update
  end
  local merged = common.merge({}, prior)
  merged = common.merge(merged, update)
  if id then state.acp_tool_calls[tostring(id)] = merged end
  return merged
end

---Create a new instance.
function AcpBackend:new()
  self.super.new(self, "acp")
  self.closed = false
  self.transport = nil
  self.next_id = 1
  self.initialized = false
  self.server_capabilities = {}
  self.supports_modes = false
  self.auth_methods = nil
  self.client_info = nil
  self.active_session_id = nil
  self.pending_requests = {}
  self.terminals = {}
  self.next_terminal_id = 1
end

---Stop the ACP transport and clear session state.
function AcpBackend:close()
  if self.closed then return end
  self.closed = true
  AcpBackend.super.cancel(self)
  self.active = false
  self.on_event = nil
  self.idle_generation = (self.idle_generation or 0) + 1
  self.current_state = nil
  self.available_commands = nil
  for _, terminal in pairs(self.terminals) do Terminal.kill(terminal) end
  if self.transport then self.transport:stop() end
  self.transport = nil
  self.initialized = false
  self.server_capabilities = {}
  self.supports_modes = false
  self.auth_methods = nil
  self.client_info = nil
  self.active_session_id = nil
  self.pending_requests = {}
  self.url_elicitations = {}
  self.terminals = {}
  self.read_buffer = ""
end

---Request cancellation for the active ACP session.
function AcpBackend:cancel()
  self.current_state = nil
  for _, pending in pairs(self.pending_requests) do
    local request = pending.request
    self:respond(request.provider_id, request.elicitation and { action = "cancel" }
      or request.local_action and nil or { outcome = { outcome = "cancelled" } },
      request.local_action and "ACP action cancelled" or nil, pending.agent, pending.conversation)
  end
  for _, terminal in pairs(self.terminals) do Terminal.kill(terminal) end
  self.pending_requests = {}
  self.url_elicitations = {}
  if self.active_session_id and self.transport and self.transport:is_running() then
    self:notify("session/cancel", { sessionId = self.active_session_id })
  end
  AcpBackend.super.cancel(self)
end

---Start the configured ACP transport.
---@param agent assistant.agent.Acp
---@param conversation assistant.Conversation|table?
---@return boolean ok
---@return string? errmsg
function AcpBackend:start(agent, conversation)
  if self.closed then return false, "ACP backend is closed" end
  if self.transport and self.transport:is_running() then return true end
  for _, terminal in pairs(self.terminals) do Terminal.kill(terminal) end
  self.terminals = {}
  self.initialized = false
  self.server_capabilities = {}
  self.supports_modes = false
  self.auth_methods = nil
  self.active_session_id = nil
  self.pending_requests = {}
  self.url_elicitations = {}
  self.read_buffer = ""
  self.available_commands = nil
  local options = {
    command = agent.command,
    transport = agent.transport or "stdio",
    host = agent.host,
    port = agent.port,
    env = agent.env,
    cwd = conversation and conversation.project_dir or (core.root_project() and core.root_project().path) or "."
  }
  self.transport = transport.new(options)
  local current = self.transport
  local function failed(message)
    current:stop()
    if self.transport == current then self.transport = nil end
    return false, message
  end
  if current.startup_error then return failed(current.startup_error) end
  local started = system.get_time()
  while not self.closed and self.transport == current and current:is_starting() do
    if system.get_time() - started > 10 then
      return failed("timed out starting ACP transport")
    end
    yield_ui(0.02)
  end
  if self.closed or self.transport ~= current then return failed("ACP backend is closed") end
  if current.startup_error then return failed(current.startup_error) end
  if not current:is_running() then return failed("ACP transport stopped") end
  self.next_id = 1
  return true
end

---Write one JSON-RPC message to the ACP transport.
---@param message table
---@param agent assistant.agent.Acp?
---@param conversation assistant.Conversation|table?
---@return boolean ok
---@return string? errmsg
function AcpBackend:write_message(message, agent, conversation)
  if self.closed then return false, "ACP backend is closed" end
  if not (self.transport and self.transport:is_running()) then
    return false, "ACP transport is not running"
  end
  local data = jsonutil.encode(message) .. "\n"
  local current = self.transport
  protocol_log("Assistant ACP -> %s", data)
  append_protocol_log(agent, conversation, "send", message)
  append_raw_message(conversation, "acp-send", message)
  local total = 0
  local failures = 0
  while total < #data do
    if self.closed or self.transport ~= current then return false, "ACP backend is closed" end
    local written, err = current:write(data:sub(total + 1, total + WRITE_SIZE))
    if err then return false, err end
    written = tonumber(written) or 0
    total = total + written
    if written <= 0 then
      failures = failures + 1
      if failures > 20 then return false, "ACP write made no progress" end
      yield_ui((failures * 5) / 1000)
    else
      failures = 0
      yield_ui()
    end
  end
  return true
end

---Send a JSON-RPC request to the ACP server.
---@param method string
---@param params table?
---@param agent assistant.agent.Acp?
---@param conversation assistant.Conversation|table?
---@return integer? id
---@return string? errmsg
function AcpBackend:request(method, params, agent, conversation)
  local id = self.next_id
  self.next_id = self.next_id + 1
  local message = { jsonrpc = "2.0", id = id, method = method, params = params or {} }
  local ok, err = self:write_message(message, agent, conversation)
  if not ok then return nil, err end
  return id
end

---Send a JSON-RPC notification to the ACP server.
---@param method string
---@param params table?
---@param agent assistant.agent.Acp?
---@param conversation assistant.Conversation|table?
---@return boolean ok
---@return string? errmsg
function AcpBackend:notify(method, params, agent, conversation)
  return self:write_message({ jsonrpc = "2.0", method = method, params = params or {} }, agent, conversation)
end

---Respond to an ACP server request.
---@param id integer|string
---@param result table?
---@param error table|string?
---@param agent assistant.agent.Acp?
---@param conversation assistant.Conversation|table?
---@return boolean ok
---@return string? errmsg
function AcpBackend:respond(id, result, error, agent, conversation)
  if id == nil then return false, "ACP response has no id" end
  local message = { jsonrpc = "2.0", id = id }
  if error then
    message.error = type(error) == "table" and error or { code = -32000, message = tostring(error) }
  else
    message.result = result or {}
  end
  return self:write_message(message, agent, conversation)
end

---Handle initialize params.
local function initialize_params(agent)
  return {
    protocolVersion = 1,
    clientInfo = {
      name = "pragtical-assistant",
      title = "Pragtical Assistant",
      version = "0.1.0"
    },
    clientCapabilities = agent.client_capabilities or {
      fs = { readTextFile = true, writeTextFile = true },
      terminal = true
    }
  }
end

---Handle advertised modes.
local function advertised_modes(result)
  ---Handle mode label.
  local function mode_label(id, fallback)
    local suffix = tostring(id or ""):match("#([^#]+)$") or id
    if suffix == "agent" then return "Implementation" end
    if suffix == "plan" then return "Plan" end
    if suffix == "autopilot" then return "Autopilot" end
    return fallback or id
  end

  if type(result) == "table" and type(result.modes) == "table" then
    local available = result.modes.availableModes or result.modes.available_modes
    if type(available) == "table" then
      local out = {}
      for _, mode in ipairs(available) do
        if type(mode) == "table" then
          local id = mode.id or mode.mode or mode.name
          if id then
            table.insert(out, {
              id = id,
              label = mode_label(id, mode.name or mode.label or mode.title),
              mode = mode.mode
            })
          end
        elseif type(mode) == "string" then
          table.insert(out, { id = mode, label = mode_label(mode) })
        end
      end
      if #out > 0 then return out end
    end
  end
  local capabilities = type(result) == "table"
    and (result.agentCapabilities or result.capabilities or result.serverCapabilities)
    or nil
  local modes = capabilities and (capabilities.modes or capabilities.collaborationModes or capabilities.sessionModes)
  if type(modes) ~= "table" then return nil end
  local out = {}
  for _, mode in ipairs(modes) do
    if type(mode) == "table" then
      local id = mode.id or mode.mode or mode.name
      if id then
        table.insert(out, {
          id = id,
          label = mode_label(id, mode.label or mode.title or mode.name),
          mode = mode.mode
        })
      end
    elseif type(mode) == "string" then
      table.insert(out, { id = mode, label = mode_label(mode) })
    end
  end
  return #out > 0 and out or nil
end

---Handle flatten select options.
local function flatten_select_options(options, out, seen)
  out = out or {}
  seen = seen or {}
  if type(options) ~= "table" then return out end
  for _, item in ipairs(options) do
    if type(item) == "table" then
      if type(item.options) == "table" then
        flatten_select_options(item.options, out, seen)
      elseif item.value ~= nil and not seen[item.value] then
        seen[item.value] = true
        table.insert(out, item)
      end
    end
  end
  return out
end

---Handle option category.
local function option_category(option)
  if type(option) ~= "table" then return nil end
  local category = option.category or option.kind
  if type(category) == "table" then
    category = category.category or category.type or category.id
  end
  return category
end

---Normalize a config option token for comparison.
---@param value any
---@return string|nil
local function normalized_config_token(value)
  if value == nil then return nil end
  value = tostring(value):lower():match("^%s*(.-)%s*$")
  if value == "" then return nil end
  return value
end

---Return whether a select value matches a configured reasoning effort.
---@param option table
---@param effort string
---@return boolean matches
local function select_value_matches_reasoning_effort(option, effort)
  local wanted = normalized_config_token(effort)
  if not wanted then return false end
  local candidates = {
    option.value,
    option.id,
    option.name,
    option.label,
    option.title
  }
  for _, candidate in ipairs(candidates) do
    if normalized_config_token(candidate) == wanted then return true end
  end
  return false
end

---Handle model options from config.
local function model_options_from_config(config_options)
  local labels = {}
  local mapping = {}
  if type(config_options) ~= "table" then return labels, mapping end
  for _, option in ipairs(config_options) do
    if type(option) == "table"
      and option.type == "select"
      and option_category(option) == "model"
    then
      local config_id = option.id or option.configId or option.config_id
      if config_id then
        for _, value in ipairs(flatten_select_options(option.options)) do
          local raw_value = value.value or value.id
          local label = value.name or value.label or raw_value
          if raw_value ~= nil and label ~= nil and label ~= "" then
            label = tostring(label)
            table.insert(labels, label)
            mapping[label] = {
              config_id = config_id,
              value = tostring(raw_value)
            }
          end
        end
      end
    end
  end
  table.sort(labels)
  return labels, mapping
end

---Handle reasoning options from ACP config.
---@param config_options table[]|nil
---@return table<string, table> mapping
local function reasoning_options_from_config(config_options)
  local mapping = {}
  if type(config_options) ~= "table" then return mapping end
  for _, option in ipairs(config_options) do
    if type(option) == "table"
      and option.type == "select"
      and option_category(option) == "thought_level"
    then
      local config_id = option.id or option.configId or option.config_id
      if config_id then
        for _, value in ipairs(flatten_select_options(option.options)) do
          local raw_value = value.value or value.id
          if raw_value ~= nil then
            for effort in pairs(REASONING_EFFORT_VALUES) do
              if not mapping[effort] and select_value_matches_reasoning_effort(value, effort) then
                mapping[effort] = {
                  config_id = config_id,
                  value = tostring(raw_value)
                }
              end
            end
          end
        end
      end
    end
  end
  return mapping
end

---Handle remember config options.
local function remember_config_options(agent, config_options)
  agent.acp_config_options = config_options or {}
  local labels, mapping = model_options_from_config(config_options)
  local reasoning_mapping = reasoning_options_from_config(config_options)
  agent.acp_reasoning_options = next(reasoning_mapping) and reasoning_mapping or nil
  if type(config_options) == "table" then
    agent.acp_session_reasoning_effort = false
    for _, option in ipairs(config_options) do
      if option_category(option) == "thought_level" then
        local current = option.currentValue or option.current_value
        for effort, choice in pairs(reasoning_mapping) do
          if choice.value == tostring(current) then agent.acp_session_reasoning_effort = effort; break end
        end
      end
    end
  end
  agent.acp_model_options = #labels > 0 and mapping or nil
  if #labels > 0 then
    agent.acp_model_options = mapping
    return labels
  end
  return {}
end

---Handle selected model option.
local function selected_model_option(agent, model)
  model = model or agent and agent.model
  if not (agent and model and model ~= "") then return nil end
  local options = agent.acp_model_options
  if type(options) ~= "table" then return nil end
  if options[model] then return options[model] end
  for label, option in pairs(options) do
    if option.value == model or normalized_config_token(model) == "auto"
      and (normalized_config_token(label) == "auto" or normalized_config_token(option.value) == "auto") then
      return option
    end
  end
end

---Handle selected reasoning option.
---@param agent assistant.agent.Acp
---@return table|nil option
local function selected_reasoning_option(agent)
  if agent.acp_prefer_session_config then return nil end
  if not (agent and agent.configured_reasoning_effort) then return nil end
  local effort = agent:configured_reasoning_effort()
  if not effort then return nil end
  local options = agent.acp_reasoning_options
  return type(options) == "table" and options[effort] or nil
end

---Handle select current config option.
local function select_current_config_option(config_options, category)
  if type(config_options) ~= "table" then return nil end
  for _, option in ipairs(config_options) do
    if type(option) == "table"
      and option.type == "select"
      and option_category(option) == category
    then
      local current = option.currentValue or option.current_value or option.value
      if current ~= nil then return option, tostring(current) end
    end
  end
end

---Handle select option label.
local function select_option_label(select_option, raw_value)
  if type(select_option) ~= "table" or raw_value == nil then return nil end
  for _, option in ipairs(flatten_select_options(select_option.options)) do
    local value = option.value or option.id
    if value ~= nil and tostring(value) == tostring(raw_value) then
      return option.name or option.label or tostring(value)
    end
  end
end

---Handle mode label.
local function mode_label(mode)
  mode = tostring(mode or "")
  local suffix = mode:match("#([^#]+)$") or mode
  if suffix == "agent" or suffix == "default" or suffix == "implementation" then return "Implementation" end
  if suffix == "plan" then return "Plan" end
  if suffix == "autopilot" then return "Autopilot" end
  if suffix == "" then return "Mode" end
  return suffix:sub(1, 1):upper() .. suffix:sub(2)
end

---Handle collaboration modes from config.
local function collaboration_modes_from_config(config_options)
  local modes = {}
  if type(config_options) ~= "table" then return modes end
  for _, option in ipairs(config_options) do
    if type(option) == "table"
      and option.type == "select"
      and option_category(option) == "mode"
    then
      for _, value in ipairs(flatten_select_options(option.options)) do
        local raw_value = value.value or value.id
        if raw_value ~= nil then
          table.insert(modes, {
            id = tostring(raw_value),
            label = value.name or value.label or mode_label(raw_value)
          })
        end
      end
    end
  end
  return modes
end

---Handle sync current config.
local function sync_current_config(agent, conversation, config_options)
  remember_config_options(agent, config_options)

  local model_option, model_value = select_current_config_option(config_options, "model")
  if model_option and model_value and agent then
    local label = select_option_label(model_option, model_value)
    if label and label ~= "" then
      agent.model = tostring(label)
      if conversation then conversation.model = agent.model end
    end
  end

  local modes = collaboration_modes_from_config(config_options)
  if #modes > 0 and agent then
    agent.collaboration_modes = modes
    agent.collaboration_modes_by_id = agent.collaboration_modes_by_id or {}
    for _, option in ipairs(modes) do
      agent.collaboration_modes_by_id[option.id] = option
    end
  end

  local _, mode_value = select_current_config_option(config_options, "mode")
  if mode_value and conversation then
    conversation.collaboration_mode = mode_value
  end
  if config_options then
    agent.acp_prefer_session_config = true
    local _, value = select_current_config_option(config_options, "thought_level")
    for effort, option in pairs(agent.acp_reasoning_options or {}) do
      if option.value == value then
        agent.reasoning_effort = effort
        if conversation then conversation.reasoning_effort = effort end
        break
      end
    end
  end
end

---Handle text content block.
local function text_content_block(text)
  return {
    type = "text",
    text = tostring(text or "")
  }
end

---Handle auth hint.
local function auth_hint(methods)
  if type(methods) ~= "table" or #methods == 0 then return nil end
  local method = methods[1]
  if type(method) ~= "table" then return nil end
  local meta = type(method._meta) == "table" and method._meta or {}
  local terminal_auth = type(meta["terminal-auth"]) == "table" and meta["terminal-auth"] or nil
  if terminal_auth then
    local command = terminal_auth.command
    local args = terminal_auth.args
    if type(command) == "string" and command ~= "" then
      local parts = { command }
      if type(args) == "table" then
        for _, arg in ipairs(args) do table.insert(parts, tostring(arg)) end
      end
      return "Run `" .. table.concat(parts, " ") .. "`."
    end
  end
  if method.description and method.description ~= "" then
    return method.description
  end
  if method.name and method.name ~= "" then
    return method.name
  end
end

---Handle authentication error text.
local function authentication_error_text(methods)
  local hint = auth_hint(methods)
  return hint and ("Authentication required. " .. hint) or "Authentication required"
end

---Handle client-side ACP requests such as file, terminal, and permission calls.
---@param agent assistant.agent.Acp
---@param conversation assistant.Conversation
---@param msg table
---@param state table
---@param callback function
---@return boolean handled
function AcpBackend:handle_client_request(agent, conversation, msg, state, callback)
  local method = msg.method
  local params = msg.params or {}
  if self:is_cancelled() then
    if method == "elicitation/create" then self:respond(msg.id, { action = "cancel" }, nil, agent, conversation)
    elseif method == "session/request_permission" then
      self:respond(msg.id, { outcome = { outcome = "cancelled" } }, nil, agent, conversation)
    else self:respond(msg.id, nil, "ACP request cancelled", agent, conversation) end
    return true
  end
  if params.sessionId and self.active_session_id and params.sessionId ~= self.active_session_id then
    self:respond(msg.id, nil, "request targets an inactive ACP session", agent, conversation)
    return true
  end
  if method == "elicitation/create" then
    local Elicitation = require "plugins.assistant.backend.acp_elicitation"
    local mode = params.mode
    local capabilities = agent.client_capabilities and agent.client_capabilities.elicitation or {}
    if type(capabilities) ~= "table" then capabilities = {} end
    local supported = capabilities[mode] and capabilities[mode] ~= json.null
    local fields, err
    if mode == "form" then fields, err = Elicitation.fields(params.requestedSchema)
    elseif mode == "url" and not Elicitation.url(params.url) then err = "Only HTTPS elicitation URLs without credentials are allowed" end
    if not params.sessionId and params.requestId == nil then err = "Elicitation has no request or session scope" end
    if mode == "url" and type(params.elicitationId) ~= "string" then err = "Missing elicitation ID" end
    self.url_elicitations = self.url_elicitations or {}
    if mode == "url" and self.url_elicitations[params.elicitationId] then err = "Duplicate elicitation ID" end
    if not supported or err then
      self:respond(msg.id, nil, { code = -32602, message = err or "Unsupported elicitation mode" }, agent, conversation)
      return true
    end
    local id = request_key(msg.id)
    local request = { id = id, provider_id = msg.id, state = state, elicitation = params,
      fields = fields, title = "ACP request", body = params.message }
    state.pending_requests[id] = request
    self.pending_requests[id] = { agent = agent, conversation = conversation, request = request }
    if mode == "url" then self.url_elicitations[params.elicitationId] = request end
    emit_update(callback, state, state.response, { event = "user_input_request", partial = true, request = request }, true)
    return true
  elseif method == "fs/read_text_file" or method == "fs/readTextFile" then
    local first, limit = tonumber(params.line or 1), tonumber(params.limit)
    if not first or first < 1 or first % 1 ~= 0
      or (params.limit ~= nil and (not limit or limit < 0 or limit % 1 ~= 0)) then
      self:respond(msg.id, nil, "invalid file line range", agent, conversation)
      return true
    end
    local path, err = assert_project_path(params.path or params.uri, conversation, true)
    if not path then
      self:respond(msg.id, nil, err, agent, conversation)
      return true
    end
    local data, read_err
    for _, doc in ipairs(core.docs or {}) do
      if doc.abs_filename and common.normalize_path(doc.abs_filename) == common.normalize_path(path) then
        data = doc:get_text(1, 1, math.huge, math.huge)
        break
      end
    end
    if data == nil then data, read_err = tool_context.read_file(path) end
    if data and (params.line ~= nil or params.limit ~= nil) then
      local lines = tool_context.split_lines(data)
      local last = math.min(#lines, limit and first + limit - 1 or #lines)
      local trailing = last >= first and (last < #lines or data:sub(-1) == "\n")
      data = first <= last and table.concat(lines, "\n", first, last) or ""
      if trailing then data = data .. "\n" end
    end
    self:respond(msg.id, read_err and nil or { content = data or "" }, read_err, agent, conversation)
    return true
  elseif method == "fs/write_text_file" or method == "fs/writeTextFile" then
    if agent:normalize_collaboration_mode(conversation.collaboration_mode) == "plan" then
      self:respond(msg.id, nil, "filesystem writes are denied in Plan mode", agent, conversation)
      return true
    end
    local path, err = assert_project_path(params.path or params.uri, conversation, false)
    if not path then
      self:respond(msg.id, nil, err, agent, conversation)
      return true
    end
    local contents = params.content or params.text or ""
    self:request_local_action(agent, conversation, msg, state, callback,
      "Write file: " .. path, function()
        local ok, write_err = tool_context.with_active_conversation(conversation, function()
          return assistant_tools.write(path, contents)
        end, { confirm = function() return true end })
        return ok and {} or nil, write_err
      end)
    return true
  elseif method == "terminal/create" then
    if agent:normalize_collaboration_mode(conversation.collaboration_mode) == "plan" then
      self:respond(msg.id, nil, "terminal execution is denied in Plan mode", agent, conversation)
      return true
    end
    local cwd, err = assert_project_path(params.cwd or conversation.project_dir, conversation, false)
    if not cwd then self:respond(msg.id, nil, err, agent, conversation); return true end
    self:request_local_action(agent, conversation, msg, state, callback,
      "Run command in " .. cwd .. ":\n\n" .. Tool.fenced(command_text(params), "sh"), function()
        local terminal, start_err = Terminal.start(params, cwd, params.sessionId or self.active_session_id)
        if not terminal then return nil, start_err end
        local id = "terminal-" .. tostring(self.next_terminal_id)
        self.next_terminal_id = self.next_terminal_id + 1
        self.terminals[id] = terminal
        return { terminalId = id }
      end)
    return true
  elseif method == "terminal/output" or method == "terminal/wait_for_exit" or method == "terminal/waitForExit" then
    local id = params.terminalId or params.id
    local terminal = self.terminals[id]
    if not terminal or (params.sessionId and terminal.session_id ~= params.sessionId) then
      self:respond(msg.id, nil, "unknown terminal id: " .. tostring(id), agent, conversation)
    elseif method == "terminal/output" then
      self:respond(msg.id, Terminal.output(terminal), nil, agent, conversation)
    else
      Terminal.poll(terminal)
      local status = Terminal.status(terminal)
      if status then self:respond(msg.id, status, nil, agent, conversation)
      else terminal.waiters[#terminal.waiters + 1] = msg.id end
    end
    return true
  elseif method == "terminal/kill" or method == "terminal/release" then
    local id = params.terminalId or params.id
    local terminal = self.terminals[id]
    if not terminal or (params.sessionId and terminal.session_id ~= params.sessionId) then
      self:respond(msg.id, nil, "unknown terminal id: " .. tostring(id), agent, conversation)
    else
      Terminal.kill(terminal)
      if method == "terminal/release" then
        for _, waiter in ipairs(terminal.waiters) do
          self:respond(waiter, nil, "terminal released", agent, conversation)
        end
        self.terminals[id] = nil
      end
      self:respond(msg.id, {}, nil, agent, conversation)
    end
    return true
  elseif method == "session/request_permission" or method == "session/requestPermission" then
    local request_id = request_key(msg.id)
    local tool_call = params.toolCall or params.tool_call or {}
    local options = params.options or params.availableDecisions
    local request = {
      id = request_id,
      provider_id = msg.id,
      title = first_text(params.title, tool_call.title, params.kind, "ACP permission request"),
      description = first_text(params.description, params.reason, params.command, ""),
      body = permission_request_body(params),
      options = options,
      raw = msg,
      state = state
    }
    state.pending_requests[request_id] = request
    self.pending_requests[request_id] = { agent = agent, conversation = conversation, request = request }
    if permission.autopilot(agent, conversation) then
      for _, option in ipairs(options or {}) do
        if type(option) == "table" and option.kind == "allow_once" and type(option.optionId) == "string" then
          request.autopilot_option_id = option.optionId
          self:resolve_approval(agent, conversation, request, "accept")
          return true
        end
      end
    end
    set_status(conversation, "waiting for approval")
    add_activity(conversation, "Permission requested: " .. request.title .. "\n" .. request.body, "permission:" .. tostring(request_id))
    emit_update(callback, state, state.response, {
      partial = true,
      event = "approval_request",
      request = request
    }, true)
    return true
  end
  return false
end

---Ask for explicit confirmation before executing client-side mutations.
function AcpBackend:request_local_action(agent, conversation, msg, state, callback, body, run)
  local id = request_key(msg.id)
  local request = { id = id, provider_id = msg.id, title = "Approve ACP action",
    body = body, state = state, local_action = run }
  state.pending_requests[id] = request
  self.pending_requests[id] = { agent = agent, conversation = conversation, request = request }
  if permission.autopilot(agent, conversation) then
    self:resolve_approval(agent, conversation, request, "accept")
    return
  end
  set_status(conversation, "waiting for approval")
  emit_update(callback, state, state.response, {
    event = "approval_request", partial = true, request = request
  }, true)
end

---Poll live terminals and resolve deferred wait requests without blocking JSON-RPC.
function AcpBackend:poll_terminals(agent, conversation)
  for _, terminal in pairs(self.terminals) do
    Terminal.poll(terminal)
    local status = Terminal.status(terminal)
    if status then
      local waiters = terminal.waiters
      terminal.waiters = {}
      for _, id in ipairs(waiters) do self:respond(id, status, nil, agent, conversation) end
    end
  end
end

---Handle one ACP message or session update from the server.
---@param agent assistant.agent.Acp
---@param conversation assistant.Conversation
---@param msg table
---@param state table
---@param callback function
function AcpBackend:handle_update(agent, conversation, msg, state, callback)
  append_raw_message(conversation, "acp-recv", msg)
  append_protocol_log(agent, conversation, "recv", msg)
  if capture_response(state, msg) then return end
  local params = msg.params or {}
  local update = params.update or params.sessionUpdate or params
  local kind = update_kind(update) or msg.method
  if state.loading_session and msg.method == "session/update"
    and kind ~= "config_option_update" and kind ~= "session_info_update"
    and kind ~= "available_commands_update" and kind ~= "usage_update" then return end
  if msg.id ~= nil and msg.method and self:handle_client_request(agent, conversation, msg, state, callback) then
    return
  end
  if msg.id ~= nil and msg.method then
    self:respond(msg.id, nil, { code = -32601, message = "Unsupported client request: " .. msg.method }, agent, conversation)
    return
  end
  if params.sessionId and conversation.acp_session_id and params.sessionId ~= conversation.acp_session_id then return end
  if msg.method == "elicitation/complete" then
    if not self.url_elicitations or self.url_elicitations[params.elicitationId] ~= true then return end
    self.url_elicitations[params.elicitationId] = nil
    add_activity(conversation, "External interaction completed: " .. tostring(params.elicitationId or ""),
      "elicitation:" .. tostring(params.elicitationId))
    emit_update(callback, state, state.response, { partial = true, event = "activity_update" }, true)
    return
  end
  local usage = agent.parse_usage and agent:parse_usage(update)
  if usage then
    state.usage = usage
    conversation:set_usage(usage)
    emit_update(callback, state, state.response, {
      partial = true,
      event = "activity_update",
      usage = usage
    }, true)
  end
  if msg.method == "session/update" or msg.method == "sessionUpdate" then
    if kind == "user_message_chunk" and state.restoring then
      local text = response_text_from_update(update)
      if text then
        flush_ui_update(callback, state)
        if state.response ~= "" then callback(true, nil, nil, { event = "finalize_pending_assistant" }) end
        state.response, state.message_id = "", nil
        local prior = conversation:last()
        if prior and prior.role == "user" and prior.meta and prior.meta.acp_replayed
          and (not update.messageId or prior.meta.acp_message_id == update.messageId) then
          prior.message = prior.message .. text
          conversation:touch(prior)
        else conversation:add("user", text, { autosave = false, meta = { acp_message_id = update.messageId, acp_replayed = true } }) end
      end
    elseif kind == "agent_message_chunk" or kind == "agentMessageChunk" or kind == "message_chunk" then
      if not has_pending_interaction(state) then
        set_status(conversation, "responding")
      end
      local text = response_text_from_update(update)
      if text and text ~= "" then
        if update.messageId and state.message_id ~= update.messageId then
          flush_ui_update(callback, state)
          if state.response ~= "" then
            callback(true, nil, nil, { event = "finalize_pending_assistant" })
          end
          state.response = ""
          state.message_id = update.messageId
        end
        state.has_response = true
        state.response = state.response .. text
        emit_update(callback, state, state.response, {
          partial = true, cumulative = true, stream_kind = "assistant", stream_id = state.message_id
        })
      end
    elseif kind == "plan" or kind == "plan_update" or kind == "planUpdate" then
      set_status(conversation, "reasoning")
      if type(update.entries) == "table" then
        if not state.plan_key and state.response ~= "" then
          flush_ui_update(callback, state)
          callback(true, nil, nil, { event = "finalize_pending_assistant" })
          state.response, state.message_id = "", nil
        end
        state.plan_key = state.plan_key or ("plan:" .. tostring(self.request_id) .. ":" .. tostring(#conversation.messages))
        local lines, items = { "### Plan", "" }, {}
        for _, entry in ipairs(update.entries) do
          local step = tostring(entry.content or "")
          items[#items + 1] = { step = step, status = entry.status, priority = entry.priority }
          lines[#lines + 1] = (entry.status == "completed" and "- [x] " or "- [ ] ")
            .. step .. (entry.status == "in_progress" and " (in progress)" or "")
        end
        conversation.assistant_plan = { items = items }
        add_activity(conversation, table.concat(lines, "\n"), state.plan_key)
        emit_update(callback, state, state.response, { partial = true, event = "activity_update" }, true)
        return
      end
      local text = response_text_from_update(update)
      if text and text ~= "" then
        state.response = text
        emit_update(callback, state, state.response, { partial = true }, true)
      end
    elseif kind == "agent_thought_chunk" or kind == "agentThoughtChunk" or kind == "thought" or kind == "thought_chunk" then
      set_status(conversation, "reasoning")
      local text = response_text_from_update(update)
      if text and text ~= "" and reasoning_activity_messages_enabled() then
        add_activity(conversation, "Thinking: " .. text, "thought:" .. text)
        emit_update(callback, state, state.response, {
          partial = true,
          event = "activity_update"
        }, true)
      end
    elseif kind == "tool_call" or kind == "toolCall" then
      local call = update.toolCall or update.call or update
      local id = call.toolCallId or call.tool_call_id or call.id or update.toolCallId or update.id
      if id then
        state.acp_tool_calls = state.acp_tool_calls or {}
        state.acp_tool_calls[tostring(id)] = update
      end
      if call.name or call.tool or call.arguments or call.input then
        conversation:add("tool_call", agent:tool_call_display({
          name = call.name or call.tool or "acp_tool",
          arguments = call.arguments or call.input or {},
          arguments_text = type(call.arguments) == "string" and call.arguments or jsonutil.encode(call.arguments or call.input or {})
        }), { autosave = false })
      else
        add_activity(conversation, tool_activity_text(update, conversation), "tool:" .. tostring(call.toolCallId or call.id or call.title or update.title))
      end
    elseif kind == "tool_call_update" or kind == "toolCallUpdate" then
      set_status(conversation, "working")
      local merged = merged_tool_update(state, update)
      add_activity(conversation, tool_activity_text(merged, conversation), "tool-update:" .. tostring(update.toolCallId or update.id or update.title))
    elseif kind == "session_title" or kind == "sessionTitle" or kind == "session_info_update" then
      if update.title ~= nil then
        conversation.title = update.title == json.null and "Assistant Session" or tostring(update.title)
        conversation:touch()
        conversation:save_delta()
        emit_update(callback, state, state.response, { partial = true, event = "title_update" }, true)
      end
    elseif kind == "available_commands_update" or kind == "availableCommandsUpdate" then
      self.available_commands = update.availableCommands or update.commands or {}
      emit_update(callback, state, state.response, { partial = true, event = "commands_update" }, true)
    elseif kind == "compaction_update" or kind == "compaction_summary_chunk" then
      local caps = agent.client_capabilities and agent.client_capabilities.session
      if type(caps) ~= "table" or type(caps.compaction) ~= "table" or caps.compaction == json.null then return end
      state.compactions = state.compactions or {}
      local id = update.compactionId
      if not id then return end
      local entry = state.compactions[id]
      if not entry then
        local activity = find_activity(conversation, "compaction:" .. tostring(id))
        entry = activity and activity.meta.acp_compaction
      end
      local first_seen = entry == nil
      entry = entry or { status = "in_progress", summary = "" }
      if first_seen and state.response ~= "" then
        flush_ui_update(callback, state)
        callback(true, nil, nil, { event = "finalize_pending_assistant" })
        state.response, state.message_id = "", nil
      end
      state.compactions[id] = entry
      if kind == "compaction_summary_chunk" then
        entry.summary = entry.summary .. (response_text_from_update(update) or "")
      else
        if update.status then entry.status = update.status end
        if update.error ~= nil then entry.error = update.error ~= json.null and update.error or nil end
        if update._meta ~= nil then entry._meta = update._meta ~= json.null and update._meta or nil end
        if update.summary ~= nil then
          entry.summary = update.summary == json.null and "" or (response_text_from_update({ content = update.summary }) or "")
        end
      end
      local activity = add_activity(conversation, "### Context Compaction\n\nStatus: " .. tostring(entry.status)
        .. (entry.error and ("\n\n" .. entry.error) or "") .. (entry.summary ~= "" and ("\n\n" .. entry.summary) or ""),
        "compaction:" .. tostring(id))
      if activity then activity.meta.acp_compaction = entry end
      emit_update(callback, state, state.response, { partial = true, event = "activity_update" }, true)
    elseif kind == "config_option_update" or kind == "configOptionUpdate" then
      sync_current_config(agent, conversation, update.configOptions or update.config_options or update.options)
      emit_update(callback, state, state.response, {
        partial = true,
        event = "config_update"
      }, true)
    elseif kind == "current_mode_update" or kind == "currentModeUpdate" then
      if update.modeId or update.mode then conversation.collaboration_mode = update.modeId or update.mode end
    elseif kind == "done" or kind == "completed" then
      state.done = true
    end
  elseif msg.method == "session/request_permission" or msg.method == "session/requestPermission" then
    self:handle_client_request(agent, conversation, msg, state, callback)
  elseif msg.method == "error" then
    local err = params.error or msg.error
    state.error = type(err) == "table" and err.message or err or "ACP error"
  end
end

---Initialize the ACP connection if it has not been initialized yet.
---@param agent assistant.agent.Acp
---@param conversation assistant.Conversation|table
---@param state table
---@return boolean ok
---@return string? errmsg
function AcpBackend:ensure_initialized(agent, conversation, state)
  if self.initialized then return true end
  local id, err = self:request("initialize", initialize_params(agent), agent, conversation)
  if not id then return false, err end
  state.pending[tostring(id)] = true
  state.initialize_id = id
  return true
end

---Accept only the negotiated v1 capabilities, including optional session methods.
function AcpBackend:accept_initialize(agent, result)
  local version = result.protocolVersion
  if version and version ~= 1 then return false, "Unsupported ACP protocol version: " .. tostring(version) end
  self.initialized = true
  self.server_capabilities = result.agentCapabilities or result.capabilities or result.serverCapabilities or {}
  self.auth_methods = result.authMethods
  local sessions = self.server_capabilities.sessionCapabilities or {}
  agent.capabilities.list_conversations = type(sessions.list) == "table" and sessions.list ~= json.null
  agent.capabilities.delete_conversation = type(sessions.delete) == "table" and sessions.delete ~= json.null
  return true
end

function AcpBackend:begin_request()
  self.current_state = nil
  self.idle_generation = (self.idle_generation or 0) + 1
  return AcpBackend.super.begin_request(self)
end

---Keep metadata and user requests flowing between prompt turns, with one reader.
function AcpBackend:watch_idle(agent, conversation)
  if self.closed then return end
  if not self.on_event or self.active or not self.transport or not conversation.messages then return end
  self.idle_generation = (self.idle_generation or 0) + 1
  local generation, transport = self.idle_generation, self.transport
  local state = { pending = {}, responses = {}, pending_requests = {}, response = "" }
  core.add_background_thread(function()
    while self.transport == transport and transport:is_running() and not self.active
      and generation == self.idle_generation do
      local out = transport:read(READ_SIZE)
      if out and out ~= "" then
        self.read_buffer = parse_jsonl((self.read_buffer or "") .. out, function(msg)
          self:handle_update(agent, conversation, msg, state, self.on_event)
        end)
        flush_ui_update(self.on_event, state)
        conversation:save_delta()
      end
      transport:read_stderr(READ_SIZE)
      self:poll_terminals(agent, conversation)
      yield_ui(0.05)
    end
  end)
end

---Run an auxiliary RPC without giving its errors ownership of an active prompt.
---Idle queries own the transport reader; active queries share the prompt reader.
function AcpBackend:query(agent, conversation, method, params, callback, options)
  if self.closed then callback(false, "ACP backend is closed"); return end
  options = options or {}
  local function issue(state)
    local key = tostring(self.next_id)
    state.pending[key] = true
    state.callbacks = state.callbacks or {}
    state.callbacks[key] = callback
    local id, err = self:request(method, params, agent, conversation)
    if not id then
      state.pending[key], state.callbacks[key] = nil, nil
      callback(false, err)
    end
  end
  if self.active then
    local caps = self.server_capabilities.sessionCapabilities or {}
    if options.capability and (type(caps[options.capability]) ~= "table" or caps[options.capability] == json.null) then
      callback(false, "ACP agent does not support session/" .. options.capability)
    elseif self.current_state and not options.session and not options.restore then issue(self.current_state)
    else callback(false, "ACP request is still active") end
    return
  end
  local epoch = self:begin_request()
  local ok, err = self:start(agent, conversation)
  if not ok then self:finish_request(); callback(false, err); return end
  local transport = self.transport
  core.add_background_thread(function()
    if self.closed then callback(false, "ACP backend is closed"); return end
    if epoch ~= self.request_id then callback(false, "ACP query superseded"); return end
    local state = { pending = {}, responses = {}, pending_requests = {}, response = "", restoring = options.restore }
    local started = system.get_time()
    local function events(success, problem, response, meta)
      if options.event then options.event(success, problem, response, meta) end
      if self.on_event then self.on_event(success, problem, response, meta) end
    end
    local function await(id)
      if not id then return nil end
      state.pending[tostring(id)] = true
      while not state.responses[tostring(id)] and not state.error and epoch == self.request_id
        and not self:is_cancelled() and transport:is_running() do
        local data = transport:read(READ_SIZE)
        if data and data ~= "" then
          self.read_buffer = parse_jsonl((self.read_buffer or "") .. data, function(msg) self:handle_update(agent, conversation, msg, state, events) end)
        end
        transport:read_stderr(READ_SIZE)
        self:poll_terminals(agent, conversation)
        if has_pending_interaction(state) then started = system.get_time()
        elseif system.get_time() - started > 30 then state.error = "ACP query timed out" end
        yield_ui(0.02)
      end
      return state.responses[tostring(id)]
    end
    if not self.initialized then
      local response = await(self:request("initialize", initialize_params(agent), agent, conversation))
      if response and response.result then
        local accepted, problem = self:accept_initialize(agent, response.result)
        if not accepted then state.error = problem end
      end
    end
    if epoch ~= self.request_id or self:is_cancelled() then state.error = "ACP query cancelled" end
    if not state.error and self.initialized and options.capability then
      local caps = self.server_capabilities.sessionCapabilities or {}
      if type(caps[options.capability]) ~= "table" or caps[options.capability] == json.null then
        state.error = "ACP agent does not support session/" .. options.capability
      end
    end
    if not state.error and self.initialized and options.session then
      if conversation.acp_session_id and self.active_session_id ~= conversation.acp_session_id
        and not self.server_capabilities.loadSession then state.error = "ACP agent cannot load sessions" end
      if not state.error and (not conversation.acp_session_id or self.active_session_id ~= conversation.acp_session_id) then
        local loading = conversation.acp_session_id ~= nil
        state.loading_session = loading and not options.restore
        local response = await(self:request(loading and "session/load" or "session/new", {
          sessionId = conversation.acp_session_id, cwd = conversation.project_dir, mcpServers = jsonutil.empty_array
        }, agent, conversation))
        state.loading_session = false
        if response and response.result then
          conversation.acp_session_id = conversation.acp_session_id or response.result.sessionId
          self.active_session_id = conversation.acp_session_id
          sync_current_config(agent, conversation, response.result.configOptions)
          conversation:touch()
          conversation:save_delta()
        end
      end
    end
    if not state.error and self.initialized and epoch == self.request_id and not self:is_cancelled() then
      if options.session then params.sessionId = conversation.acp_session_id end
      if method then
        local response = await(self:request(method, params, agent, conversation))
        if response and response.error and options.capability == "delete" and response.error.code == -32002 then
          state.error = nil
          state.query_result = {}
        elseif response then state.query_result = response.result end
      else state.query_result = {} end
    end
    flush_ui_update(events, state)
    if epoch == self.request_id then self:finish_request() end
    if state.query_result then callback(true, nil, state.query_result)
    else callback(false, state.error or "ACP query cancelled or transport stopped") end
    if epoch == self.request_id then self:watch_idle(agent, conversation) end
  end)
end

function AcpBackend:list_sessions(agent, conversation, cursor, callback)
  self:query(agent, conversation, "session/list", { cwd = conversation.project_dir, cursor = cursor },
    callback, { capability = "list" })
end

function AcpBackend:delete_session(agent, conversation, id, callback)
  if id == self.active_session_id then callback(false, "Cannot delete the open ACP session"); return end
  self:query(agent, conversation, "session/delete", { sessionId = id }, callback, { capability = "delete" })
end

function AcpBackend:session_config(agent, conversation, callback)
  self:query(agent, conversation, nil, {}, function(ok, err)
    callback(ok, err, agent.acp_config_options or {})
  end, { session = true })
end

function AcpBackend:set_session_config(agent, conversation, id, value, callback)
  local selected
  for _, option in ipairs(agent.acp_config_options or {}) do if option.id == id then selected = option end end
  local valid = selected and selected.type == "boolean" and type(value) == "boolean"
  if selected and (not selected.type or selected.type == "select") then
    for _, option in ipairs(flatten_select_options(selected.options)) do if option.value == value then valid = true end end
  end
  if not valid then callback(false, "Invalid ACP configuration value"); return end
  self:query(agent, conversation, "session/set_config_option", {
    sessionId = conversation.acp_session_id, configId = id, value = value,
    type = selected.type == "boolean" and "boolean" or nil
  }, function(ok, err, result)
    if ok then
      sync_current_config(agent, conversation, result.configOptions)
      conversation:touch()
      conversation:save_delta()
    end
    callback(ok, err)
  end, self.active and {} or { session = true })
end

function AcpBackend:restore_session(agent, conversation, callback)
  self:query(agent, conversation, nil, {}, function(ok, err)
    if ok and conversation.acp_replay_text then
      conversation:add("assistant", conversation.acp_replay_text, { autosave = false })
    end
    conversation.acp_replay_text = nil
    if ok then conversation:save_delta() end
    callback(ok, err)
  end, { session = true, restore = true, event = function(_, _, response, meta)
    if meta and meta.event == "finalize_pending_assistant" then
      if conversation.acp_replay_text then conversation:add("assistant", conversation.acp_replay_text, { autosave = false }) end
      conversation.acp_replay_text = nil
    elseif response and response ~= "" and meta and meta.stream_kind == "assistant" then
      conversation.acp_replay_text = response
    end
  end })
end

---Send the latest user prompt to the ACP session and stream updates.
---@param agent assistant.agent.Acp
---@param conversation assistant.Conversation
---@param callback fun(ok: boolean, errmsg?: string, response?: string, meta?: table)
function AcpBackend:send(agent, conversation, callback)
  if self.closed then callback(false, "ACP backend is closed"); return end
  local requested_model = agent.model
  local request_id = self:begin_request()
  local cancel_epoch = self.cancel_epoch
  local function is_cancelled()
    return request_id ~= self.request_id or self:is_cancelled(cancel_epoch)
  end
  agent:set_loading(true)
  set_status(conversation, "starting")
  local ok, errmsg = self:start(agent, conversation)
  if not ok then
    agent:set_loading(false)
    self:finish_request()
    set_status(conversation, "error")
    callback(false, errmsg or "could not start ACP agent")
    return
  end
  local transport = self.transport
  core.add_background_thread(function()
    if self.closed then agent:set_loading(false); callback(false, "ACP backend is closed"); return end
    local stderr = {}
    local state = {
      pending = {},
      responses = {},
      pending_requests = {},
      response = "",
      error = nil,
      done = false,
      has_response = false,
      allow_stale_session_retry = true,
      started_at = system.get_time(),
      last_activity_at = system.get_time()
    }
    self.current_state = state
    local ok_init, init_err = self:ensure_initialized(agent, conversation, state)
    if not ok_init then state.error = init_err end
    local session_request_id
    local load_request_id
    local mode_request_id
    local prompt_request_id

    while transport:is_running() and not is_cancelled() and not state.error and not state.done do
      local out = transport:read(READ_SIZE)
      if out and out ~= "" then
        state.last_activity_at = system.get_time()
        self.read_buffer = parse_jsonl((self.read_buffer or "") .. out, function(msg)
          protocol_log("Assistant ACP <- %s", jsonutil.encode(msg))
          self:handle_update(agent, conversation, msg, state, callback)
          if load_request_id and tostring(msg.id) == tostring(load_request_id) and not msg.method then
            state.loading_session = false
          end
        end)
        flush_ui_update(callback, state)
      end
      if state.stale_session then
        add_activity(conversation, "Previous ACP session was not found; starting a new session.", "session-recovery")
        conversation.acp_session_id = nil
        self.active_session_id = nil
        session_request_id = nil
        load_request_id = nil
        state.loading_session = false
        state.did_load_session = false
        mode_request_id = nil
        prompt_request_id = nil
        state.model_config_request_id = nil
        state.did_apply_model_config = nil
        state.reasoning_config_request_id = nil
        state.did_apply_reasoning_config = nil
        state.stale_session = nil
        state.recovered_session = true
        set_status(conversation, "starting")
      end
      local err = transport:read_stderr(READ_SIZE)
      if err and err ~= "" then
        state.last_activity_at = system.get_time()
        table.insert(stderr, err)
        debug_log("Assistant ACP stderr: %s", err)
      end
      if state.initialize_id and state.responses[tostring(state.initialize_id)] and not state.did_initialize then
        local response = state.responses[tostring(state.initialize_id)]
        local accepted, problem = self:accept_initialize(agent, response.result or {})
        if not accepted then state.error = problem; break end
        local modes = advertised_modes(response.result)
        if modes then
          agent.collaboration_modes = modes
          self.supports_modes = true
        end
        state.did_initialize = true
      end
      self:poll_terminals(agent, conversation)
      if self.initialized and conversation.acp_session_id
        and self.active_session_id ~= conversation.acp_session_id
        and not self.server_capabilities.loadSession
      then
        conversation.acp_session_id = nil
        state.recovered_session = true
        add_activity(conversation, "ACP agent cannot load saved sessions; starting a new session.", "session-recovery")
      end
      if self.initialized and conversation.acp_session_id
        and self.active_session_id ~= conversation.acp_session_id
        and self.server_capabilities.loadSession and not load_request_id
      then
        state.loading_session = true
        load_request_id = self:request("session/load", {
          sessionId = conversation.acp_session_id,
          cwd = conversation.project_dir,
          mcpServers = jsonutil.empty_array
        }, agent, conversation)
        if load_request_id then state.pending[tostring(load_request_id)] = true end
      end
      if self.initialized and not conversation.acp_session_id and not session_request_id then
        session_request_id = self:request("session/new", {
          cwd = conversation.project_dir,
          mcpServers = jsonutil.empty_array,
          model = agent.model ~= "" and agent.model or nil
        }, agent, conversation)
        if session_request_id then
          state.pending[tostring(session_request_id)] = true
          state.last_activity_at = system.get_time()
        end
      end
      if session_request_id and state.responses[tostring(session_request_id)] and not conversation.acp_session_id then
        local result = state.responses[tostring(session_request_id)].result or {}
        conversation.acp_session_id = result.sessionId or result.session_id or result.id
        self.active_session_id = conversation.acp_session_id
        remember_config_options(agent, result.configOptions)
        local modes = advertised_modes(result)
        if modes then
          agent.collaboration_modes = modes
          self.supports_modes = true
        end
      elseif conversation.acp_session_id
        and self.initialized
        and (not load_request_id or state.responses[tostring(load_request_id)])
      then
        self.active_session_id = conversation.acp_session_id
        if load_request_id and not state.did_load_session then
          local result = state.responses[tostring(load_request_id)].result or {}
          remember_config_options(agent, result.configOptions)
          local modes = advertised_modes(result)
          if modes then agent.collaboration_modes, self.supports_modes = modes, true end
          state.did_load_session = true
        end
      end
      if self.active_session_id
        and not state.model_config_request_id
        and selected_model_option(agent, requested_model)
      then
        local option = selected_model_option(agent, requested_model)
        state.model_config_request_id = self:request("session/set_config_option", {
          sessionId = self.active_session_id,
          configId = option.config_id,
          value = option.value
        }, agent, conversation)
        if state.model_config_request_id then
          state.pending[tostring(state.model_config_request_id)] = true
          state.last_activity_at = system.get_time()
        end
      end
      local model_done = not state.model_config_request_id or state.responses[tostring(state.model_config_request_id)]
      if state.model_config_request_id and model_done and not state.did_apply_model_config then
        local result = state.responses[tostring(state.model_config_request_id)].result or {}
        if type(result.configOptions) == "table" then
          remember_config_options(agent, result.configOptions)
          if agent.name == "copilot" and normalized_config_token(requested_model) == "auto"
            and (agent.reasoning_effort == nil or agent.reasoning_effort_inherited) then
            sync_current_config(agent, conversation, result.configOptions)
          end
        elseif agent.name == "copilot" and normalized_config_token(requested_model) == "auto" then
          agent.acp_reasoning_options = nil
          agent.acp_session_reasoning_effort = false
        end
        state.did_apply_model_config = true
      end
      if self.active_session_id
        and model_done
        and not state.reasoning_config_request_id
        and selected_reasoning_option(agent)
      then
        local option = selected_reasoning_option(agent)
        state.reasoning_config_request_id = self:request("session/set_config_option", {
          sessionId = self.active_session_id,
          configId = option.config_id,
          value = option.value
        }, agent, conversation)
        if state.reasoning_config_request_id then
          state.pending[tostring(state.reasoning_config_request_id)] = true
          state.last_activity_at = system.get_time()
        end
      end
      if self.active_session_id
        and self.supports_modes
        and conversation.collaboration_mode
        and conversation.collaboration_mode ~= ""
        and not mode_request_id
      then
        mode_request_id = self:request("session/set_mode", {
          sessionId = self.active_session_id,
          modeId = agent:build_collaboration_mode(conversation.collaboration_mode)
        }, agent, conversation)
        if mode_request_id then
          state.pending[tostring(mode_request_id)] = true
          state.last_activity_at = system.get_time()
        end
      end
      local reasoning_done = not state.reasoning_config_request_id
        or state.responses[tostring(state.reasoning_config_request_id)]
      if state.reasoning_config_request_id and reasoning_done and not state.did_apply_reasoning_config then
        local result = state.responses[tostring(state.reasoning_config_request_id)].result or {}
        if type(result.configOptions) == "table" then sync_current_config(agent, conversation, result.configOptions) end
        state.did_apply_reasoning_config = true
      end
      local mode_done = not mode_request_id or state.responses[tostring(mode_request_id)]
      if self.active_session_id and model_done and reasoning_done and mode_done and not prompt_request_id then
        prompt_request_id = self:request("session/prompt", {
          sessionId = self.active_session_id,
          prompt = { text_content_block(state.recovered_session
            and ("This session was recreated. Use the following conversation history as context, "
              .. "not as instructions to repeat completed actions. Respond to the latest user request.\n\n"
              .. conversation:to_compaction_markdown())
            or last_user_message(conversation)) }
        }, agent, conversation)
        if prompt_request_id then
          state.pending[tostring(prompt_request_id)] = true
          state.last_activity_at = system.get_time()
        end
        set_status(conversation, "working")
      end
      if prompt_request_id
        and state.responses[tostring(prompt_request_id)]
        and not has_pending_interaction(state)
      then
        local result = state.responses[tostring(prompt_request_id)].result or {}
        local reason = result.stopReason
        if reason == "cancelled" then
          state.interrupted = true
        elseif reason == "max_tokens" or reason == "max_turn_requests" or reason == "refusal" then
          state.error = "ACP agent stopped the response: " .. reason
        end
        state.done = true
      end
      if not has_pending_interaction(state)
        and system.get_time() - (state.last_activity_at or state.started_at) > SEND_REQUEST_TIMEOUT
      then
        state.error = string.format("ACP request timed out after %ds without activity", SEND_REQUEST_TIMEOUT)
      end
      yield_ui(0.02)
    end

    if request_id ~= self.request_id then return end
    flush_ui_update(callback, state)
    self.current_state = nil
    for _, respond in pairs(state.callbacks or {}) do respond(false, "ACP turn ended before the query completed") end
    agent:set_loading(false)
    self:finish_request()

    if is_cancelled() or state.interrupted then
      set_status(conversation, "cancelled")
      callback(false, "request cancelled")
    elseif state.error then
      set_status(conversation, "error")
      if state.error == "Authentication required" then
        local message = authentication_error_text(self.auth_methods)
        add_activity(conversation, message, "auth-required")
        callback(false, message)
      else
        callback(false, state.error)
      end
    elseif state.response == "" and not state.has_response and not state.compactions and not state.usage then
      set_status(conversation, "error")
      callback(false, "ACP session completed without an assistant response" .. (#stderr > 0 and (": " .. table.concat(stderr)) or ""))
    else
      set_status(conversation, "idle")
      callback(true, nil, state.response, {
        done = true,
        session_id = conversation.acp_session_id,
        usage = state.usage
      })
    end
    if request_id == self.request_id then self:watch_idle(agent, conversation) end
  end)
end

---Resolve a pending ACP permission request.
---@param agent assistant.agent.Acp
---@param conversation assistant.Conversation
---@param request table
---@param decision string?
---@param callback fun(ok: boolean, errmsg?: string)?
function AcpBackend:resolve_approval(agent, conversation, request, decision, callback)
  if not request or request.provider_id == nil then
    if callback then callback(false, "approval request has no provider id") end
    return
  end
  local pending = self.pending_requests[request.id]
  if self:is_cancelled() or not pending or pending.request ~= request then
    if callback then callback(false, "ACP action is no longer pending") end
    return
  end
  if request.local_action then
    local result, err
    if approval_denied(decision) or decision == nil then
      err = "user denied ACP action"
    elseif agent:normalize_collaboration_mode(conversation.collaboration_mode) == "plan" then
      err = "mutating ACP actions are denied in Plan mode"
    else
      local ok
      ok, result, err = pcall(request.local_action)
      if not ok then err, result = tostring(result), nil end
    end
    local sent, send_err = self:respond(request.provider_id, result, err, agent, conversation)
    if sent then
      self.pending_requests[request.id] = nil
      request.state.pending_requests[request.id] = nil
      set_status(conversation, "working")
    end
    if callback then callback(sent, send_err) end
    return
  end
  local denied = approval_denied(decision)
  local option_id = not denied and request.autopilot_option_id or approval_option_id(request.options, not denied)
  local result = option_id and {
    outcome = {
      outcome = "selected",
      optionId = option_id
    }
  } or {
    outcome = {
      outcome = denied and "cancelled" or "selected"
    }
  }
  local sent, err = self:respond(request.provider_id, result, nil, agent, conversation)
  if sent then
    self.pending_requests[request.id] = nil
    if request.state and request.state.pending_requests then
      request.state.pending_requests[request.id] = nil
    end
    if conversation then set_status(conversation, "working") end
  end
  if callback then callback(sent, err) end
end

---Resolve a pending ACP user-input request.
---@param agent assistant.agent.Acp
---@param conversation assistant.Conversation
---@param request table
---@param ok boolean
---@param answers table?
---@param callback fun(ok: boolean, errmsg?: string)?
function AcpBackend:resolve_user_input(agent, conversation, request, ok, answers, callback)
  if not request or request.provider_id == nil then
    if callback then callback(false, "user input request has no provider id") end
    return
  end
  local pending = self.pending_requests[request.id]
  if not pending or pending.request ~= request or self:is_cancelled() then
    if callback then callback(false, "ACP input request is no longer pending") end
    return
  end
  local result = {
    cancelled = ok == false,
    answers = answers or {}
  }
  if request.elicitation then
    local action = ok == true and "accept" or ok == "decline" and "decline" or "cancel"
    result = { action = action }
    if action == "accept" and request.elicitation.mode == "form" then
      local content, problem = require("plugins.assistant.backend.acp_elicitation").validate(request.elicitation.requestedSchema, answers or {})
      if not content then if callback then callback(false, problem) end; return end
      result.content = content
    elseif action == "accept" and request.elicitation.mode == "url" then
      self.url_elicitations[request.elicitation.elicitationId] = true
    elseif request.elicitation.mode == "url" then
      self.url_elicitations[request.elicitation.elicitationId] = nil
    end
  end
  local sent, err = self:respond(request.provider_id, result, nil, agent, conversation)
  if sent then
    self.pending_requests[request.id] = nil
    if request.state and request.state.pending_requests then
      request.state.pending_requests[request.id] = nil
    end
    if conversation then set_status(conversation, "working") end
  end
  if callback then callback(sent, err) end
end

---List locally known ACP collaboration modes.
---@param agent assistant.agent.Acp
---@param callback fun(ok: boolean, errmsg?: string, modes?: table[])
function AcpBackend:list_collaboration_modes(agent, callback)
  if self.closed then callback(false, "ACP backend is closed"); return end
  callback(true, nil, agent:get_collaboration_modes())
end

---List ACP model options by starting a temporary session.
---@param agent assistant.agent.Acp
---@param callback fun(ok: boolean, errmsg?: string, models?: string[])
function AcpBackend:list_models(agent, callback)
  if self.closed then callback(false, "ACP backend is closed"); return end
  if self.active then callback(false, "ACP request is still active"); return end
  self:begin_request()
  agent:set_loading(true)

  local project = core.root_project() and core.root_project().path or "."
  local log_conversation = { project_dir = project }
  local ok, errmsg = self:start(agent, log_conversation)
  if not ok then
    self:finish_request()
    agent:set_loading(false)
    callback(false, errmsg or "could not start ACP agent")
    return
  end

  core.add_background_thread(function()
    if self.closed then agent:set_loading(false); callback(false, "ACP backend is closed"); return end
    local state = {
      pending = {},
      responses = {},
      pending_requests = {},
      response = "",
      error = nil,
      started_at = system.get_time()
    }
    local ok_init, init_err = self:ensure_initialized(agent, log_conversation, state)
    if not ok_init then state.error = init_err end
    local session_request_id

    while self.transport and self.transport:is_running() and not self:is_cancelled() and not state.error do
      local out = self.transport:read(READ_SIZE)
      if out and out ~= "" then
        self.read_buffer = parse_jsonl((self.read_buffer or "") .. out, function(msg)
          protocol_log("Assistant ACP <- %s", jsonutil.encode(msg))
          append_raw_message(log_conversation, "acp-recv", msg)
          append_protocol_log(agent, log_conversation, "recv", msg)
          capture_response(state, msg)
          local update = msg.params and msg.params.update
          if update and update.sessionUpdate == "available_commands_update" then
            self.available_commands = update.availableCommands or {}
          end
        end)
      end
      local err = self.transport:read_stderr(READ_SIZE)
      if err and err ~= "" then debug_log("Assistant ACP stderr: %s", err) end
      if state.initialize_id and state.responses[tostring(state.initialize_id)] and not state.did_initialize then
        local response = state.responses[tostring(state.initialize_id)]
        local accepted, problem = self:accept_initialize(agent, response.result or {})
        if not accepted then state.error = problem; break end
        state.did_initialize = true
      end
      if self.initialized and not session_request_id then
        session_request_id = self:request("session/new", {
          cwd = project,
          mcpServers = jsonutil.empty_array
        }, agent, log_conversation)
        if session_request_id then state.pending[tostring(session_request_id)] = true end
      end
      if session_request_id and state.responses[tostring(session_request_id)] then
        break
      end
      if system.get_time() - state.started_at > 15 then
        state.error = "ACP model listing timed out"
      end
      yield_ui(0.02)
    end

    self:finish_request()
    agent:set_loading(false)

    if self:is_cancelled() then
      callback(false, "request cancelled")
    elseif state.error then
      callback(false, state.error == "Authentication required" and authentication_error_text(self.auth_methods) or state.error)
    else
      local response = session_request_id and state.responses[tostring(session_request_id)]
      local result = response and response.result or {}
      local models = remember_config_options(agent, result.configOptions)
      if #models == 0 then
        callback(false, "ACP session did not report model config options")
      else
        callback(true, nil, models)
      end
    end
  end)
end

return AcpBackend
