local core = require "core"
local config = require "core.config"
local json = require "core.json"
local jsonutil = require "plugins.assistant.jsonutil"
local Backend = require "plugins.assistant.backend"
local Conversation = require "plugins.assistant.conversation"
local Tool = require "plugins.assistant.tool"

---Persistent JSON-RPC app-server backend.
---@class assistant.backend.AppServerBackend : assistant.Backend
---@field proc process|nil
---@field initialized boolean
---@field next_id integer
---@field pending table
---@field sending boolean Whether a turn reader is still consuming the process
local AppServerBackend = Backend:extend()

local READ_SIZE = 1024 * 8
local WRITE_SIZE = 64 * 1024
local UI_UPDATE_INTERVAL = 0.08
local RAW_RESPONSE_FLUSH_INTERVAL = 0.5
local RAW_RESPONSE_FLUSH_COUNT = 25

---Handle debug log.
local function debug_log(...)
  local conf = config.plugins.assistant or {}
  if conf.debug then
    core.log(...)
  end
end

---Handle protocol log.
local function protocol_log(...)
  local conf = config.plugins.assistant or {}
  if conf.debug then
    core.log(...)
  end
end

---Write chunks.
local function write_chunks(writer, text)
  text = tostring(text or "")
  local index = 1
  local failures = 0
  while index <= #text do
    local chunk = text:sub(index, math.min(#text, index + WRITE_SIZE - 1))
    local written, errmsg = writer(chunk)
    if errmsg then return false, errmsg end
    written = tonumber(written) or #chunk
    if written <= 0 then
      failures = failures + 1
      if failures > 20 then return false, "write made no progress" end
    else
      failures = 0
      index = index + written
    end
    if coroutine.isyieldable() then
      core.redraw = true
      coroutine.yield()
    end
  end
  return true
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
    local ok, err = require("core.common").mkdirp(dir)
    if not ok then
      core.error("Assistant: could not create protocol log directory %s: %s", dir, err)
      return
    end
  end
  local path = Conversation.log_path(project_dir, agent and agent.name or "appserver")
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
  local ok, errmsg = write_chunks(function(chunk)
    fp:write(chunk)
    return #chunk
  end, line)
  fp:close()
  if not ok then
    core.error("Assistant: could not write protocol log %s: %s", path, errmsg)
  end
end

---Handle raw logging enabled.
local function raw_logging_enabled()
  local conf = config.plugins.assistant or {}
  return conf.log_raw_messages ~= false
end

---Append raw message.
local function append_raw_message(conversation, kind, message)
  if conversation and type(conversation.append_raw_response) == "function" then
    conversation:append_raw_response(kind, message)
  end
end

---Create a new instance.
function AppServerBackend:new()
  self.super.new(self, "appserver")
  self.proc = nil
  self.next_id = 1
  self.initialized = false
  self.last_model_response = nil
  self.active_thread_id = nil
  self.active_turn_id = nil
  self.interrupting = false
  self.sending = false
  self.client_requests = {}
end

---Request cancellation for the active turn or terminate the backend request.
function AppServerBackend:cancel()
  for _, request in pairs(self.client_requests or {}) do
    if not request.locally_resolved then
      if not request.async_input then
        local result = request.elicitation and { action = "cancel", content = json.null, _meta = json.null }
          or request.questions and self.event_agent:format_user_input_response(request, false, {})
          or request.kind == "permissions" and { permissions = {}, scope = "turn" }
          or self.event_agent:format_approval_response(request, "cancel")
        self:respond(request.provider_id, result)
      end
      request.locally_resolved = true
    end
  end
  self.client_requests = {}
  if self.proc and self.proc:running() and self.active_thread_id and self.active_turn_id then
    self.interrupting = true
    self:request("turn/interrupt", {
      threadId = self.active_thread_id,
      turnId = self.active_turn_id
    })
    return
  end
  AppServerBackend.super.cancel(self)
  if self.proc and self.proc:running() then
    self.proc:terminate()
  end
end

---Stop the app-server process and clear cached request state.
function AppServerBackend:close()
  self.reader_generation = (self.reader_generation or 0) + 1
  self.client_requests = {}
  self.reader_proc = nil
  if self.turn_state then self.turn_state.error = "Codex connection closed" end
  if self.proc and self.proc:running() then
    self.proc:terminate()
  end
  self.proc = nil
  self.initialized = false
  self.last_model_response = nil
  self.active_thread_id = nil
  self.active_turn_id = nil
  self.interrupting = false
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
      local ok, message = pcall(json.decode, line)
      if not ok then
        protocol_log("Assistant app-server parse failed: %s", tostring(message))
      elseif type(message) == "table" then
        on_message(message)
      end
    end
  end
  return buffer
end

---Handle request key.
local function request_key(id)
  if id == nil then return nil end
  if type(id) == "number" then return tostring(id) end
  if type(id) == "string" then return id end
  return tostring(id)
end

---Handle request id from message.
local function request_id_from_message(message)
  local params = type(message) == "table" and message.params or nil
  local request = params and type(params.request) == "table" and params.request or nil
  ---Handle present.
  local function present(value)
    if value ~= nil and value ~= "" then
      return tostring(value)
    end
  end
  return present(message and message.id)
    or present(params and params.id)
    or present(params and params.requestId)
    or present(params and params.request_id)
    or present(params and params.serverRequestId)
    or present(params and params.server_request_id)
    or present(params and params.callId)
    or present(params and params.itemId)
    or present(params and params.turnId)
    or present(params and params.threadId)
    or present(request and request.id)
    or present(request and request.requestId)
end


---Handle capture response.
local function capture_response(state, msg)
  if type(msg) ~= "table" or msg.id == nil then return false, nil end
  if msg.method ~= nil then return false, nil end
  local key = request_key(msg.id)
  if not key then return false, nil end
  local steering = state.steering_requests and state.steering_requests[key]
  if steering then
    state.steering_requests[key] = nil
    if not msg.error then
      state.before_steering_delivery()
    end
    steering(not msg.error, msg.error and msg.error.message)
    return true, key
  end
  if state.pending[key] then
    state.responses[key] = msg
    if msg.error then
      state.error = msg.error.message or "codex app-server request failed"
    end
    return true, key
  end
  return false, key
end

---Return whether pending interaction is available.
local function has_pending_interaction(state)
  for _, request in pairs(state.pending_requests or {}) do
    if not request.locally_resolved then return true end
  end
  return false
end

---Handle sandbox policy.
local function sandbox_policy(agent, conversation)
  if agent.sandbox == "read-only" then
    return { type = "readOnly" }
  elseif agent.sandbox == "danger-full-access" then
    return { type = "dangerFullAccess" }
  end
  return {
    type = "workspaceWrite",
    writableRoots = { conversation.project_dir or "." },
    networkAccess = true
  }
end

---Handle shell command.
local function shell_command(command)
  local text = table.concat(command, " ")
  if PLATFORM == "Windows" then
    return { "cmd", "/C", text }
  end
  return { "sh", "-lc", text }
end

---Handle file exists.
local function file_exists(path)
  local info = system.get_file_info(path)
  return info and info.type == "file"
end

---Resolve resolved command.
local function resolved_command(command)
  if command:find("[/\\]") then return command end
  local home = os.getenv("HOME")
  local candidates = {}
  if home and home ~= "" then
    table.insert(candidates, home .. PATHSEP .. "Applications" .. PATHSEP .. "bin" .. PATHSEP .. command)
    table.insert(candidates, home .. PATHSEP .. ".local" .. PATHSEP .. "bin" .. PATHSEP .. command)
    table.insert(candidates, home .. PATHSEP .. "bin" .. PATHSEP .. command)
  end
  table.insert(candidates, "/usr/local/bin/" .. command)
  table.insert(candidates, "/opt/homebrew/bin/" .. command)
  for _, candidate in ipairs(candidates) do
    if file_exists(candidate) then return candidate end
  end
  return command
end

---Send a JSON-RPC request to the app-server.
---@param method string
---@param params table?
---@param agent assistant.agent.Codex?
---@param conversation assistant.Conversation?
---@return integer id
---@return string? errmsg
function AppServerBackend:request(method, params, agent, conversation)
  local id = self.next_id
  self.next_id = self.next_id + 1
  local message = { id = id, method = method, params = params or {} }
  local encoded = jsonutil.encode(message)
  protocol_log("Assistant app-server -> %s", encoded)
  append_protocol_log(agent, conversation, "request", message)
  append_raw_message(conversation, "appserver-request", message)
  local ok, errmsg = write_chunks(function(chunk)
    return self.proc:write(chunk)
  end, encoded .. "\n")
  if not ok then
    core.error("Assistant app-server request write failed: %s", errmsg)
  end
  return id, ok and nil or errmsg
end

---Submit queued user input to the active turn without cancelling its tools.
---@return boolean started
function AppServerBackend:steer(agent, conversation, texts, callback)
  local state = self.background_state or self.turn_state
  if not state or state.done or state.error or self.interrupting or self:is_cancelled()
    or not (self.proc and self.proc:running())
    or not self.active_turn_id or self.active_thread_id ~= conversation.codex_thread_id
    or has_pending_interaction(state) or next(state.steering_requests)
  then return false end
  local input = {}
  for _, text in ipairs(texts) do input[#input + 1] = { type = "text", text = text } end
  input[#input + 1] = { type = "text", text = Backend.QUEUED_CONTINUATION }
  local key = tostring(self.next_id)
  state.steering_requests[key] = callback
  local _, err = self:request("turn/steer", {
    threadId = self.active_thread_id, expectedTurnId = self.active_turn_id, input = input
  }, agent, conversation)
  if err and state.steering_requests[key] then
    state.steering_requests[key] = nil
    callback(false, err)
  end
  return true
end

---Send a JSON-RPC notification to the app-server.
---@param method string
---@param params table?
---@param agent assistant.agent.Codex?
---@param conversation assistant.Conversation?
function AppServerBackend:notify(method, params, agent, conversation)
  local message = { method = method, params = params or {} }
  local encoded = jsonutil.encode(message)
  protocol_log("Assistant app-server -> %s", encoded)
  append_protocol_log(agent, conversation, "notify", message)
  append_raw_message(conversation, "appserver-notify", message)
  local ok, errmsg = write_chunks(function(chunk)
    return self.proc:write(chunk)
  end, encoded .. "\n")
  if not ok then
    core.error("Assistant app-server notification write failed: %s", errmsg)
  end
end

---Respond to an app-server request that needs client input.
---@param id string|integer
---@param result table?
---@param error table|string?
---@param agent assistant.agent.Codex?
---@param conversation assistant.Conversation?
---@return boolean ok
---@return string? errmsg
function AppServerBackend:respond(id, result, error, agent, conversation)
  if not (self.proc and self.proc:running()) then return false, "codex app-server is not running" end
  local message = { id = id }
  if error then
    message.error = type(error) == "table" and error or { message = tostring(error) }
  else
    message.result = result or {}
  end
  local encoded = jsonutil.encode(message)
  protocol_log("Assistant app-server -> %s", encoded)
  append_protocol_log(agent, conversation, "response", message)
  append_raw_message(conversation, "appserver-response", message)
  local ok, errmsg = write_chunks(function(chunk)
    return self.proc:write(chunk)
  end, encoded .. "\n")
  if not ok then return false, errmsg end
  return true
end

---Start the persistent app-server process if needed.
---@param agent assistant.agent.Codex
---@param conversation assistant.Conversation|table
---@return boolean ok
---@return string? errmsg
function AppServerBackend:start_server(agent, conversation)
  if self.proc and self.proc:running() then return true end
  local command = { resolved_command(agent.command), "app-server" }
  local options = {
    cwd = conversation.project_dir or ".",
    stdin = process.REDIRECT_PIPE,
    stdout = process.REDIRECT_PIPE,
    stderr = process.REDIRECT_PIPE
  }
  local proc, errmsg = process.start(command, options)
  if not proc then
    proc, errmsg = process.start(command, {
      cwd = conversation.project_dir or ".",
      stderr = process.REDIRECT_PIPE
    })
  end
  if not proc then
    proc, errmsg = process.start(shell_command(command), options)
  end
  if not proc then
    proc, errmsg = process.start(shell_command(command))
  end
  if not proc then
    return false, string.format(
      "%s while starting `%s`",
      errmsg or "could not start process",
      table.concat(command, " ")
    )
  end
  self.proc = proc
  self.next_id = 1
  self.initialized = false
  debug_log("Assistant app-server started: %s", table.concat(command, " "))
  return true
end


---Return true when the app-server process is running and initialized.
---@return boolean
function AppServerBackend:ready()
  return self.proc and self.proc:running() and self.initialized
end

---Handle defer until idle.

---Handle initialize params.
local function initialize_params()
  return {
    capabilities = {
      experimentalApi = true,
      requiredHumanApproval = true
    },
    clientInfo = {
      name = "pragtical-assistant",
      title = "Pragtical Assistant",
      version = "0.1.0"
    }
  }
end



---Handle collaboration modes from response.
local function collaboration_modes_from_response(response)
  local modes = {}
  local result = response and response.result or response
  local data = type(result) == "table" and (result.data or result.modes or result.collaborationModes) or nil
  if type(data) ~= "table" then data = type(result) == "table" and result or nil end
  if type(data) ~= "table" then return modes end
  for _, item in ipairs(data) do
    if type(item) == "table" then
      local id = item.id or item.mode or item.name
      if id then
        table.insert(modes, {
          id = id,
          label = item.displayName or item.title or item.label or item.name or id,
          mode = item.mode,
          model = item.model,
          reasoning_effort = item.reasoning_effort or item.reasoningEffort
        })
      end
    elseif type(item) == "string" then
      table.insert(modes, { id = item, label = item })
    end
  end
  table.sort(modes, function(a, b)
    return tostring(a.label or a.id) < tostring(b.label or b.id)
  end)
  return modes
end


---Handle last user message.
local function last_user_message(conversation)
  for i = #conversation.messages, 1, -1 do
    local message = conversation.messages[i]
    if message.role == "user" and not (message.meta and message.meta.provider_only) then
      return message.message or "" end
  end
  return ""
end

---Set the conversation status.
local function set_conversation_status(conversation, status)
  if conversation.status ~= status then
    conversation:set_status(status, { autosave = false })
  end
end

---Handle display limited.
local function display_limited(text, limit)
  text = tostring(text or "")
  limit = limit or 12000
  if #text <= limit then return text end
  return text:sub(1, limit) .. "\n\n... truncated for transcript ..."
end

---Handle fenced.
local function fenced(text, language, limit)
  return "```" .. (language or "text") .. "\n" .. display_limited(text, limit) .. "\n```"
end

---Handle file change activity.
local function file_change_activity(item, conversation)
  if type(item) ~= "table" or (item.type ~= "fileChange" and item.type ~= "patch") then return nil end
  local parts = { "Editing files" }
  local changes = item.changes
  if type(changes) ~= "table" then return nil end
  local added = false
  for _, change in ipairs(changes) do
    if type(change) == "table" and type(change.diff) == "string" and change.diff ~= "" then
      local path = change.path or change.uri
      table.insert(parts, "")
      if path and path ~= "" then
        table.insert(parts, Tool.file_link_or_ticked(path, {
          project_dir = conversation and conversation.project_dir
        }))
        table.insert(parts, "")
      end
      table.insert(parts, fenced(change.diff, "diff"))
      added = true
    end
  end
  if not added then return nil end
  return table.concat(parts, "\n")
end

---Handle command text.
local function command_text(item)
  if type(item) ~= "table" then return nil end
  if type(item.command) == "string" and item.command ~= "" then return item.command end
  if type(item.commandLine) == "string" and item.commandLine ~= "" then return item.commandLine end
  if type(item.commandActions) == "table" then
    for _, action in ipairs(item.commandActions) do
      if type(action) == "table" and type(action.command) == "string" and action.command ~= "" then
        return action.command
      end
    end
  end
end

---Handle command status.
local function command_status(item)
  if type(item) ~= "table" then return nil end
  local command = command_text(item)
  if not command then return "running command" end
  return "running command: " .. command
end

---Handle command activity.
local function command_activity(item, state)
  if type(item) ~= "table" or (item.type ~= "commandExecution" and item.type ~= "command") then return nil end
  local command = command_text(item)
  local parts = { "Running command" }
  local key = item.id and tostring(item.id)
  local reason = Tool.command_reason(item) or (key and state.command_reasons[key])
  if reason then
    if key then state.command_reasons[key] = reason end
    table.insert(parts, "")
    table.insert(parts, "Reason: " .. reason)
  end
  if command then
    table.insert(parts, "")
    table.insert(parts, Tool.fenced(command, "sh"))
  end
  if item.cwd and item.cwd ~= "" then
    table.insert(parts, "")
    table.insert(parts, "Cwd: `" .. tostring(item.cwd) .. "`")
  end
  if item.status and item.status ~= "" then
    table.insert(parts, "Status: " .. tostring(item.status))
  end
  if item.exitCode ~= nil then
    table.insert(parts, "Exit: " .. tostring(item.exitCode))
  end
  if type(item.aggregatedOutput) == "string" and item.aggregatedOutput ~= "" then
    table.insert(parts, "")
    table.insert(parts, "Output:")
    table.insert(parts, fenced(item.aggregatedOutput, "text", 4000))
  end
  return table.concat(parts, "\n")
end

---Add or update activity.
local activity_indexes = setmetatable({}, { __mode = "k" })
local function upsert_activity(conversation, text, key)
  text = tostring(text or "")
  if text == "" then return end
  if key then
    local messages, index = conversation.messages, activity_indexes[conversation]
    if not index or index.messages ~= messages or #messages < index.count or messages[index.count] ~= index.tail then
      index = { messages = messages, count = 0, entries = {} }; activity_indexes[conversation] = index
    end
    for i = index.count + 1, #messages do
      local entry = messages[i]
      local id = entry.meta and entry.meta.appserver_activity_key
      if id then index.entries[id] = { entry = entry, index = i } end
    end
    index.count, index.tail = #messages, messages[#messages]
    local found = index.entries[key]
    if found and messages[found.index] == found.entry then
      found.entry.message = text; conversation:touch(found.entry); return
    end
  end
  local last = conversation:last()
  if last
    and last.role == "activity"
    and (last.message == text or (key and last.meta and last.meta.appserver_activity_key == key))
  then
    last.message = text
    conversation:touch(last)
    return
  end
  conversation:add("activity", text, {
    autosave = false,
    meta = {
      appserver_activity = true,
      appserver_activity_key = key
    }
  })
end

---Switch the cumulative response stream when the app-server starts a new item.
---@param state table
---@param kind string
---@param item_id string|nil
local function use_response_stream(state, kind, item_id)
  item_id = item_id and tostring(item_id) or nil
  if state.response_stream_kind ~= kind or state.response_item_id ~= item_id then
    state.response = ""
    state.response_stream_kind = kind
    state.response_item_id = item_id
  end
end

---Return metadata for cumulative response updates.
---@param state table
---@return table
local function response_stream_meta(state)
  return {
    partial = true,
    stream_kind = state.response_stream_kind,
    stream_id = state.response_item_id,
    cumulative = true
  }
end

---Compact thread.
local function compact_thread(thread)
  if type(thread) ~= "table" then return thread end
  local compacted = {}
  for key, value in pairs(thread) do
    if key ~= "turns" then compacted[key] = value end
  end
  if type(thread.turns) == "table" then
    compacted.turns = {
      omitted = true,
      count = #thread.turns
    }
  end
  return compacted
end

---Compact appserver message.
local function compact_appserver_message(message)
  if type(message) ~= "table" then return message end
  local result = message.result
  if type(result) ~= "table" or type(result.thread) ~= "table" then return message end
  local compacted = {}
  for key, value in pairs(message) do compacted[key] = value end
  compacted.result = {}
  for key, value in pairs(result) do compacted.result[key] = value end
  compacted.result.thread = compact_thread(result.thread)
  return compacted
end

---Handle queue raw response.
local function queue_raw_response(conversation, state, kind, data)
  if not raw_logging_enabled() then return end
  if not state.raw_responses then
    conversation:append_raw_response(kind, compact_appserver_message(data))
    return
  end
  table.insert(state.raw_responses, {
    created_at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
    kind = kind,
    data = compact_appserver_message(data)
  })
end

---Handle flush raw responses.
local function flush_raw_responses(conversation, state, force)
  if not (state.raw_responses and #state.raw_responses > 0) then return end
  local now = system.get_time()
  if not force
    and #state.raw_responses < RAW_RESPONSE_FLUSH_COUNT
    and now - (state.last_raw_flush or 0) < RAW_RESPONSE_FLUSH_INTERVAL
  then
    return
  end
  local batch = state.raw_responses
  state.raw_responses = {}
  state.last_raw_flush = now
  conversation:append_raw_responses(batch)
end

---Handle emit update.
local function emit_update(callback, state, response, meta, force)
  local now = system.get_time()
  if not force and now - (state.last_ui_update or 0) < UI_UPDATE_INTERVAL then
    state.pending_ui_response = response
    state.pending_ui_meta = meta
    return
  end
  state.last_ui_update = now
  state.pending_ui_response = nil
  state.pending_ui_meta = nil
  callback(true, nil, response, meta)
end

---Handle flush ui update.
local function flush_ui_update(callback, state)
  if state.pending_ui_meta then
    emit_update(callback, state, state.pending_ui_response or state.response, state.pending_ui_meta, true)
  end
end

---Handle status for item.
local function status_for_item(item)
  if type(item) ~= "table" then return "working" end
  if item.type == "reasoning" then return "reasoning" end
  if item.type == "webSearch" then return "searching" end
  if item.type == "agentMessage" then return "responding" end
  if item.type == "tool" or item.type == "toolCall" or item.type == "toolExecution" then return "running command" end
  if item.type == "commandExecution" or item.type == "command" then return command_status(item) end
  if item.type == "fileChange" or item.type == "patch" then return "editing files" end
  return "working"
end

---Handle apply message.
local function apply_message(agent, conversation, msg, state, callback)
  local params = msg.params or {}
  if params.threadId and conversation.codex_thread_id and params.threadId ~= conversation.codex_thread_id then
    if msg.id ~= nil and msg.method then state.backend:respond(msg.id, nil, { code = -32602, message = "Inactive thread" }, agent, conversation) end
    return
  end
  if params.turnId and state.active_turn_id and params.turnId ~= state.active_turn_id and msg.method ~= "serverRequest/resolved" then return end
  if msg.method == "turn/completed" and params.turn and state.active_turn_id and params.turn.id ~= state.active_turn_id then return end
  state.last_activity_at = system.get_time()
  table.insert(state.messages, msg)
  if #state.messages > 100 then table.remove(state.messages, 1) end
  queue_raw_response(conversation, state, "appserver-message", msg)
  if capture_response(state, msg) then
    return
  end

  if msg.method == "item/tool/requestUserInput" then
    local request = agent:normalize_user_input_request(msg)
    if request then
      if request.id ~= nil then
        state.pending_requests[tostring(request.id)] = request
        request.generation = state.backend.reader_generation
        request.owner_state = state
        state.backend.client_requests[tostring(request.id)] = request
      end
      set_conversation_status(conversation, "waiting for input")
      emit_update(callback, state, state.response, {
        partial = true,
        event = "user_input_request",
        request = request
      }, true)
    else
      state.error = "unsupported user input request"
    end
  elseif msg.method == "item/commandExecution/requestApproval"
    or msg.method == "item/fileChange/requestApproval"
    or msg.method == "item/permissions/requestApproval"
    or msg.method == "item/tool/requestApproval"
    or msg.method == "item/tool/call/requestApproval"
    or msg.method == "execCommandApproval"
    or msg.method == "applyPatchApproval"
  then
    local request = agent:normalize_approval_request(msg)
    if request then
      request.options = agent:approval_options(request)
      if params.additionalPermissions then
        request.body = (request.body or "") .. "\n\nAdditional permissions:\n" .. jsonutil.encode(params.additionalPermissions)
      end
      request.generation = state.backend.reader_generation
      request.owner_state = state
      state.backend.client_requests[tostring(request.id)] = request
      if request.kind == "command" then
        local params = msg.params or {}
        local key = params.itemId or params.callId
        local reason = Tool.command_reason(params)
        if key and reason then
          state.command_reasons[tostring(key)] = reason
        end
      end
      if request.id ~= nil then
        state.pending_requests[tostring(request.id)] = request
      end
      set_conversation_status(conversation, "waiting for approval")
      emit_update(callback, state, state.response, {
        partial = true,
        event = "approval_request",
        request = request
      }, true)
    else
      state.error = "unsupported approval request"
    end
  elseif msg.method == "serverRequest/resolved" then
    local request_id = request_id_from_message(msg)
    local pending_request = request_id and state.pending_requests[request_id] or nil
    if request_id and pending_request then
      state.pending_requests[request_id] = nil
    end
    if request_id then state.backend.client_requests[request_id] = nil end
    emit_update(callback, state, state.response, {
      partial = true,
      event = "request_resolved",
      request_id = request_id,
      request = pending_request
    }, true)
  elseif msg.method == "thread/started" then
    local thread = msg.params and msg.params.thread
    if thread and thread.id then conversation.codex_thread_id = thread.id end
  elseif msg.method == "turn/plan/updated" then
    set_conversation_status(conversation, "reasoning")
    local params = msg.params or {}
    local plan = params.plan
    if type(plan) == "table" then
      local lines = {}
      if params.explanation and params.explanation ~= "" then
        table.insert(lines, params.explanation)
        table.insert(lines, "")
      end
      for _, item in ipairs(plan) do
        if type(item) == "table" then
          local step = tostring(item.step or "")
          if item.status == "completed" then
            table.insert(lines, string.format("- [x] %s", step))
          elseif item.status == "in_progress" then
            table.insert(lines, string.format("- [ ] **%s** _(in progress)_", step))
          else
            table.insert(lines, string.format("- [ ] %s", step))
          end
        else
          table.insert(lines, "- " .. tostring(item))
        end
      end
      conversation.assistant_plan = { explanation = params.explanation, items = plan }
      state.has_plan = true
      upsert_activity(conversation, table.concat(lines, "\n"), "plan:" .. tostring(params.turnId or state.active_turn_id or "current"))
      emit_update(callback, state, state.response, { partial = true, event = "activity_update", force_transcript = true }, true)
    end
  elseif msg.method == "turn/plan/delta" or msg.method == "item/plan/delta" then
    set_conversation_status(conversation, "reasoning")
    local delta = msg.params and (msg.params.delta or msg.params.text)
    if type(delta) == "string" and delta ~= "" then
      use_response_stream(state, "plan", msg.params and msg.params.itemId)
      state.has_assistant_response = true
      state.response = state.response .. delta
      emit_update(callback, state, state.response, response_stream_meta(state))
    end
  elseif msg.method == "turn/started" then
    set_conversation_status(conversation, "working")
    local turn = msg.params and msg.params.turn
    if msg.params and msg.params.threadId then state.backend.active_thread_id = msg.params.threadId end
    if turn and turn.id then
      state.backend.active_turn_id = turn.id
      state.active_turn_id = turn.id
      state.started_turn = true
    end
  elseif msg.method == "item/agentMessage/delta" then
    set_conversation_status(conversation, "responding")
    local delta = msg.params and (msg.params.delta or msg.params.text)
    if type(delta) == "string" and delta ~= "" then
      use_response_stream(state, "assistant", msg.params and msg.params.itemId)
      state.has_assistant_response = true
      state.response = state.response .. delta
      emit_update(callback, state, state.response, response_stream_meta(state))
    end
  elseif msg.method == "item/started" then
    local item = msg.params and msg.params.item
    set_conversation_status(conversation, status_for_item(item))
    if type(item) == "table" and item.type == "userMessage" then
      local text = {}
      for _, part in ipairs(item.content or {}) do if part.text then text[#text + 1] = part.text end end
      local entry
      for i = #conversation.messages, 1, -1 do
        local message = conversation.messages[i]
        if message.role == "user" and message.meta and (message.meta.codex_item_id == item.id
          or item.clientId and message.meta.codex_client_id == item.clientId) then entry = message; break end
      end
      if not entry then entry = conversation:add("user", table.concat(text, "\n"), { autosave = false, meta = {} }) end
      entry.meta.codex_item_id, entry.meta.codex_client_id = item.id, item.clientId
      conversation:touch(entry)
      emit_update(callback, state, state.response, { event = "activity_update", partial = true, force_transcript = true }, true)
    elseif type(item) == "table" and (item.type == "commandExecution" or item.type == "command") then
      state.command_items = state.command_items or {}
      state.command_items[tostring(item.id)] = item
      upsert_activity(conversation, command_activity(item, state), "command:" .. tostring(item.id or ""))
      emit_update(callback, state, state.response, {
        partial = true,
        event = "activity_update"
      }, true)
    elseif item and item.type == "contextCompaction" then
      state.compaction_usage = state.usage
      upsert_activity(conversation, "Context compaction in progress", "compaction:" .. tostring(item.id))
      emit_update(callback, state, state.response, { partial = true, event = "activity_update" }, true)
    end
  elseif msg.method == "item/completed" then
    local item = msg.params and msg.params.item
    if type(item) == "table" and item.type == "plan" and type(item.text) == "string" then
      use_response_stream(state, "plan", item.id)
      state.has_assistant_response = true
      state.response = item.text
      emit_update(callback, state, state.response, response_stream_meta(state), true)
    elseif type(item) == "table" and item.type == "agentMessage" and type(item.text) == "string" then
      use_response_stream(state, "assistant", item.id)
      state.has_assistant_response = true
      state.response = item.text
      local meta = response_stream_meta(state)
      meta.item_completed, meta.phase = true, item.phase
      emit_update(callback, state, state.response, meta, true)
      if item.delivery == "async" and type(item.questions) == "table" and #item.questions > 0 then
        local request = { id = "async:" .. tostring(item.id), async_input = true, questions = {},
          generation = state.backend.reader_generation }
        for index, question in ipairs(item.questions) do
          local options = {}
          for _, option in ipairs(question.options or {}) do options[#options + 1] = { label = option, value = option } end
          request.questions[#request.questions + 1] = { id = tostring(index), question = question.title, options = options, allow_other = true }
        end
        state.backend.client_requests[request.id] = request
        emit_update(callback, state, state.response, { partial = true, event = "user_input_request", request = request }, true)
      end
    elseif type(item) == "table" and item.type == "contextCompaction" then
      if state.usage == state.compaction_usage then conversation:set_usage(nil) end
      upsert_activity(conversation, "Context compaction completed", "compaction:" .. tostring(item.id))
      emit_update(callback, state, state.response, { partial = true, event = "activity_update" }, true)
    elseif type(item) == "table" and (item.type == "fileChange" or item.type == "patch") then
      upsert_activity(conversation, file_change_activity(item, conversation), "file-change:" .. tostring(item.id or ""))
      emit_update(callback, state, state.response, {
        partial = true,
        event = "activity_update"
      }, true)
    elseif type(item) == "table" and (item.type == "commandExecution" or item.type == "command") then
      upsert_activity(conversation, command_activity(item, state), "command:" .. tostring(item.id or ""))
      if conversation.status and tostring(conversation.status):find("^running command:", 1, false) then
        set_conversation_status(conversation, "working")
      end
      emit_update(callback, state, state.response, {
        partial = true,
        event = "activity_update"
      }, true)
    end
  elseif msg.method == "item/tool/call" then
    if msg.id ~= nil then
      state.backend:respond(msg.id, {
        success = false,
        contentItems = { { type = "inputText", text = "Client-side dynamic tools are not registered by this client." } }
      }, nil, agent, conversation)
    else
      set_conversation_status(conversation, "working")
    end
  elseif msg.method == "mcpServer/elicitation/request" then
    local validator = require "plugins.assistant.backend.acp_elicitation"
    local mode = params.mode or "form"
    local fields, err
    if mode == "form" then fields, err = validator.fields(params.requestedSchema)
    elseif mode == "url" then if not validator.url(params.url) then err = "Unsafe MCP interaction URL" end
    else err = "Unsupported MCP elicitation mode" end
    if err then
      state.backend:respond(msg.id, { action = "cancel", content = json.null, _meta = json.null }, nil, agent, conversation)
      upsert_activity(conversation, "MCP input request cancelled: " .. err, "mcp-elicitation:" .. tostring(msg.id))
    else
      local request = { id = tostring(msg.id), provider_id = msg.id, generation = state.backend.reader_generation,
        fields = fields, elicitation = { mode = mode, message = (params.serverName or "MCP server") .. ": " .. (params.message or ""),
          requestedSchema = params.requestedSchema, url = params.url }, body = params.message }
      if params.turnId then request.owner_state = state end
      state.pending_requests[request.id] = request
      state.backend.client_requests[request.id] = request
      emit_update(callback, state, state.response, { partial = true, event = "user_input_request", request = request }, true)
    end
  elseif msg.method == "item/tool/call/completed" then
    local item = msg.params and msg.params.item
    if type(item) == "table" and type(item.text) == "string" and item.text ~= "" then
      state.response = state.response .. item.text
      emit_update(callback, state, state.response, { partial = true })
    end
  elseif msg.method == "thread/tokenUsage/updated" then
    state.usage = agent:parse_usage(msg.params)
    if state.usage then conversation:set_usage(state.usage) end
    emit_update(callback, state, state.response, { partial = true, event = "activity_update", usage = state.usage }, true)
  elseif msg.method == "thread/compacted" then
    upsert_activity(conversation, "Context compaction completed", "compaction:legacy:" .. tostring(params.turnId))
    if state.compaction then state.done = true end
    conversation:set_usage(nil)
    emit_update(callback, state, state.response, { partial = true, event = "activity_update" }, true)
  elseif msg.method == "thread/name/updated" then
    if type(params.threadName) == "string" then conversation.title = params.threadName; conversation:touch(); conversation:save_delta() end
    emit_update(callback, state, state.response, { event = "title_update", partial = true }, true)
  elseif msg.method == "thread/settings/updated" then
    state.backend:sync_thread(agent, conversation, params.threadSettings or params)
    if agent.appserver_models then state.backend:session_options(agent) end
    emit_update(callback, state, state.response, { event = "config_update", partial = true }, true)
  elseif msg.method == "thread/queue/changed" then
    state.backend.queue_revision = (state.backend.queue_revision or 0) + 1
  elseif msg.method == "thread/archived" or msg.method == "thread/deleted" or msg.method == "thread/closed" then
    state.backend.loaded_threads[params.threadId] = nil
    emit_update(callback, state, state.response, { event = "activity_update", partial = true }, true)
  elseif msg.method == "model/rerouted" then
    upsert_activity(conversation, "Model rerouted from " .. tostring(params.fromModel) .. " to " .. tostring(params.toModel)
      .. ": " .. tostring(params.reason), "model-reroute:" .. tostring(params.turnId))
    emit_update(callback, state, state.response, { event = "activity_update", partial = true }, true)
  elseif msg.method == "account/rateLimits/updated" then
    state.backend.account_rate_limits = params.rateLimitsByLimitId or params.rateLimits
    emit_update(callback, state, state.response, { event = "activity_update", partial = true }, true)
  elseif msg.method == "turn/diff/updated" then
    upsert_activity(conversation, "Turn changes\n\n" .. fenced(params.diff or "", "diff", 16000), "turn-diff:" .. tostring(params.turnId))
    emit_update(callback, state, state.response, { event = "activity_update", partial = true, force_transcript = true }, true)
  elseif msg.method == "item/reasoning/summaryTextDelta" then
    if config.plugins.assistant.reasoning_activity_messages ~= false then
      state.reasoning_summaries = state.reasoning_summaries or {}
      local key = tostring(params.itemId) .. ":" .. tostring(params.summaryIndex or 0)
      local text = (state.reasoning_summaries[key] or "") .. (params.delta or "")
      state.reasoning_summaries[key] = text
      upsert_activity(conversation, "Reasoning summary\n\n" .. text, "reasoning:" .. key)
      emit_update(callback, state, state.response, { event = "activity_update", partial = true }, true)
    end
  elseif msg.method == "item/commandExecution/outputDelta" then
    local key = tostring(params.itemId)
    state.command_items = state.command_items or {}
    local item = state.command_items[key] or { id = key, type = "commandExecution" }
    item.aggregatedOutput = ((item.aggregatedOutput or "") .. (params.delta or "")):sub(-65536)
    state.command_items[key] = item
    upsert_activity(conversation, command_activity(item, state), "command:" .. key)
    emit_update(callback, state, state.response, { event = "activity_update", partial = true }, true)
  elseif msg.method == "thread/status/changed" then
    local status = msg.params and msg.params.status
    local raw_status = status
    status = type(status) == "table" and status.type or status
    if status == "active" then
      local flags = type(raw_status) == "table" and raw_status.activeFlags or nil
      local waiting_approval = false
      local waiting_input = false
      for _, flag in ipairs(flags or {}) do
        if flag == "waitingOnApproval" then waiting_approval = true end
        if flag == "waitingOnUserInput" then waiting_input = true end
        if flag == "waitingOnToolApproval" then waiting_approval = true end
        if flag == "waitingOnToolInput" then waiting_input = true end
      end
      if waiting_approval then
        set_conversation_status(conversation, "waiting for approval")
      elseif waiting_input then
        set_conversation_status(conversation, "waiting for input")
      else
        set_conversation_status(conversation, "working")
      end
    elseif status == "interrupted" then
      state.interrupted = true
      state.done = true
      set_conversation_status(conversation, "cancelled")
    elseif (status == "ready" or status == "idle") and not has_pending_interaction(state) then
      -- Only turn/completed is terminal; status notifications can arrive first.
      set_conversation_status(conversation, "idle")
    end
  elseif msg.method == "mcpServer/startupStatus/updated" then
    local params = msg.params or {}
    if params.status == "starting" then
      set_conversation_status(conversation, "starting")
    elseif params.status == "ready" and conversation.status == "starting" then
      set_conversation_status(conversation, "working")
    end
  elseif msg.method == "error" then
    local params = msg.params or {}
    local err = params.error or msg.error
    local message = type(err) == "table" and err.message or err or "codex app-server error"
    if params.willRetry then
      upsert_activity(conversation, "Codex is retrying: " .. tostring(message), "provider-retry")
      emit_update(callback, state, state.response, { partial = true, event = "activity_update" }, true)
    else
      state.error = message
    end
  elseif msg.method == "turn/completed" then
    local turn = msg.params and msg.params.turn
    if turn and turn.id then state.done_turn_id = turn.id end
    if turn and turn.status == "failed" then
      local err = turn.error
      state.error = type(err) == "table" and err.message or "codex turn failed"
    elseif turn and turn.status == "interrupted" then
      state.interrupted = true
    end
    for id, request in pairs(state.pending_requests) do
      if request.owner_state == state then
        if not request.locally_resolved then
          local result = request.elicitation and { action = "cancel", content = json.null, _meta = json.null }
            or request.questions and agent:format_user_input_response(request, false, {})
            or agent:format_approval_response(request, "cancel")
          state.backend:respond(request.provider_id, result, nil, agent, conversation)
        end
        state.backend.client_requests[id] = nil
        state.pending_requests[id] = nil
        emit_update(callback, state, state.response, { event = "request_resolved", request_id = id, partial = true }, true)
      end
    end
    state.backend.active_thread_id = nil
    state.backend.active_turn_id = nil
    state.backend.interrupting = false
    state.done = true
    state.active_turn_id = nil
  elseif msg.id ~= nil and msg.method then
    state.backend:respond(msg.id, nil, {
      code = -32601, message = "Unsupported client request: " .. tostring(msg.method)
    }, agent, conversation)
  end
end

require("plugins.assistant.backend.appserver_session").install(AppServerBackend, {
  parse_jsonl = parse_jsonl, apply_message = apply_message, initialize_params = initialize_params,
  sandbox = sandbox_policy, last_user = last_user_message, modes = collaboration_modes_from_response,
  flush_ui = flush_ui_update, flush_raw = flush_raw_responses, raw = queue_raw_response,
  pending = has_pending_interaction,
  log_message = function(agent, conversation, msg)
    append_protocol_log(agent, conversation, "event", compact_appserver_message(msg))
  end
})

return AppServerBackend
