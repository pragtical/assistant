local core = require "core"
local json = require "core.json"
local Elicitation = require "plugins.assistant.backend.acp_elicitation"
local permission = require "plugins.assistant.permission"

local M = {}

local function new_state(backend, callback)
  return { backend = backend, callback = callback, pending = {}, responses = {}, pending_requests = {},
    steering_requests = {}, command_reasons = {}, command_items = {}, messages = {}, response = "",
    raw_responses = {}, started_at = system.get_time(), last_activity_at = system.get_time() }
end

function M.install(Class, h)
  local close = Class.close
  function Class:close()
    self.closed = true
    if self.event_state then
      self.event_state.error = "Codex connection closed"
      h.flush_raw(self.event_conversation, self.event_state, true)
    end
    for _, waiter in pairs(self.rpc_pending or {}) do waiter.reply = { error = { message = "Codex connection closed" } } end
    close(self)
    self.active, self.sending = false, false
    self.rpc_pending = {}
    self.on_event = nil
    self.event_agent, self.event_conversation, self.event_state = nil, nil, nil
    self.background_state, self.idle_assistants, self.loaded_threads = nil, nil, {}
    self.thread_approval_policies = {}
  end
  function Class:idle_event(ok, err, response, meta)
    local conversation = self.event_conversation
    if conversation and meta and meta.stream_kind == "assistant" and response and response ~= "" then
      local id = meta.stream_id or self.active_turn_id or "legacy"
      self.idle_assistants = self.idle_assistants or {}
      local entry = id and self.idle_assistants[id]
      if not entry then
        entry = conversation:add("assistant", response, { autosave = false, meta = { codex_item_id = id } })
        if id then self.idle_assistants[id] = entry end
      else entry.message = response; conversation:touch(entry) end
      if meta.item_completed then conversation:save_delta() end
    end
    if self.on_event then self.on_event(ok, err, response, meta) end
  end
  function Class:bind_session(agent, conversation)
    if not conversation.messages then return end
    if self.event_conversation == conversation and self.event_state then return end
    self.event_agent, self.event_conversation = agent, conversation
    self.event_state = new_state(self, function(...) self:idle_event(...) end)
  end

  function Class:start_reader(agent, conversation)
    self:bind_session(agent, conversation)
    if self.reader_proc == self.proc then return end
    self.reader_generation = (self.reader_generation or 0) + 1
    local generation, proc = self.reader_generation, self.proc
    self.reader_proc, self.rpc_pending, self.loaded_threads = proc, {}, {}
    self.client_requests, self.stderr_tail = {}, ""
    core.add_background_thread(function()
      local buffer = ""
      while self.proc == proc and generation == self.reader_generation and proc:running() do
        local out = proc:read_stdout(8192)
        if out and out ~= "" then
          buffer = h.parse_jsonl(buffer .. out, function(msg)
            h.log_message(self.event_agent or agent, self.event_conversation or conversation, msg)
            local key = msg.id ~= nil and tostring(msg.id)
            local waiter = not msg.method and key and self.rpc_pending[key]
            if waiter then
              waiter.reply = msg
              self.rpc_pending[key] = nil
              if self.event_conversation then h.raw(self.event_conversation, self.event_state, "appserver-message", msg) end
            elseif self.event_state then
              local state, current = self.event_state, self.event_conversation
              if msg.method == "turn/started" and not state.compaction and (state.done or not self.turn_state) then
                state = new_state(self, function(...) self:idle_event(...) end)
                state.background = true
                state.before_steering_delivery = function() h.flush_ui(state.callback, state) end
                self.event_state, self.background_state = state, state
                self.active = true
                self.event_agent:set_loading(true)
              end
              h.apply_message(self.event_agent, current, msg, state, state.callback)
              if state == self.background_state and state.done then
                self.background_state = nil
                if not self.turn_state then self.active = false; self.event_agent:set_loading(false) end
                current:save_delta()
                self:idle_event(true, nil, nil, { event = "background_turn_done" })
              end
            elseif msg.id ~= nil and msg.method then
              self:respond(msg.id, nil, { code = -32601, message = "No conversation is attached to this client request" }, agent, conversation)
            end
          end)
        end
        local stderr = proc:read_stderr(8192)
        if stderr and stderr ~= "" then self.stderr_tail = (self.stderr_tail .. stderr):sub(-65536) end
        if self.event_state then
          h.flush_ui(self.event_state.callback, self.event_state)
          h.flush_raw(self.event_conversation, self.event_state)
        end
        coroutine.yield(0.02)
      end
      if generation == self.reader_generation then
        for _, waiter in pairs(self.rpc_pending) do
          waiter.reply = { error = { code = -32000, message = "Codex process stopped" } }
        end
        self.rpc_pending = {}
        if self.turn_state and not self.turn_state.done then self.turn_state.error = "Codex process stopped" end
        if self.background_state then
          self.background_state = nil
          if not self.turn_state then self.active = false; self.event_agent:set_loading(false) end
          if self.on_event then self.on_event(false, "Codex process stopped") end
        end
      end
    end)
  end

  ---Wait for one correlated RPC; unrelated notifications continue through the reader.
  function Class:rpc(agent, conversation, method, params, timeout)
    if not self.proc or not self.proc:running() then return nil, "Codex process is not running" end
    local key, waiter = tostring(self.next_id), {}
    self.rpc_pending[key] = waiter
    local _, err = self:request(method, params, agent, conversation)
    if err then self.rpc_pending[key] = nil; return nil, err end
    local generation, started = self.reader_generation, system.get_time()
    while not waiter.reply and self.proc and self.proc:running()
      and generation == self.reader_generation and not self:is_cancelled() do
      if self.event_state and h.pending(self.event_state) then started = system.get_time() end
      if system.get_time() - started > (timeout or 30) then break end
      coroutine.yield(0.02)
    end
    if self.rpc_pending[key] == waiter then self.rpc_pending[key] = nil end
    local response = waiter.reply
    if not response then return nil, self:is_cancelled() and "request cancelled" or "Codex RPC timed out or disconnected" end
    if response.error then return nil, response.error.message or "Codex RPC failed", response.error end
    return response.result or {}
  end

  function Class:connect(agent, conversation)
    if self.closed then return nil, "Codex connection closed" end
    local ok, err = self:start_server(agent, conversation)
    if not ok then return nil, err end
    self:start_reader(agent, conversation)
    if not self.initialized then
      local result
      result, err = self:rpc(agent, conversation, "initialize", h.initialize_params())
      if not result then return nil, err end
      self.initialized = true
      self.server_info = result
      self:notify("initialized", {}, agent, conversation)
    end
    return true
  end

  function Class:sync_thread(agent, conversation, result)
    local thread = result.thread or {}
    if thread.id then conversation.codex_thread_id = thread.id end
    if type(thread.name) == "string" and thread.name ~= "" then conversation.title = thread.name end
    if type(result.model) == "string" then agent.model, conversation.model = result.model, result.model end
    local effort = result.reasoningEffort or result.effort
    if effort ~= nil then
      agent.reasoning_effort = effort ~= json.null and effort or ""
      agent.appserver_effective_reasoning_effort = agent.reasoning_effort
      conversation.reasoning_effort = agent.reasoning_effort
    end
    if type(result.collaborationMode) == "table" then conversation.collaboration_mode = result.collaborationMode.mode end
    conversation:touch()
  end

  function Class:load_thread(agent, conversation, restore)
    if self.loaded_threads[conversation.codex_thread_id] and not restore then return {} end
    local method = conversation.codex_thread_id and "thread/resume" or "thread/start"
    local wanted_effort = agent.reasoning_effort
    local params = { threadId = conversation.codex_thread_id, excludeTurns = true,
      cwd = conversation.project_dir, model = agent.model ~= "" and agent.model or nil,
      approvalPolicy = permission.approval_policy(agent, conversation), approvalsReviewer = "user", sandbox = agent:appserver_sandbox(),
      serviceName = "pragtical_assistant", developerInstructions = agent:appserver_instructions(conversation) }
    local result, err, rpc_error = self:rpc(agent, conversation, method, params)
    if not result then return nil, err, rpc_error end
    self:sync_thread(agent, conversation, result)
    if wanted_effort ~= nil and wanted_effort ~= "" and not agent.reasoning_effort_inherited then
      agent.reasoning_effort, conversation.reasoning_effort = wanted_effort, wanted_effort
    end
    if not conversation.codex_thread_id then return nil, "Codex did not return a thread ID" end
    self.loaded_threads[conversation.codex_thread_id] = true
    self.thread_approval_policies = self.thread_approval_policies or {}
    self.thread_approval_policies[conversation.codex_thread_id] = params.approvalPolicy
    if restore then
      local turns, cursor, seen = {}, nil, {}
      repeat
        local page, problem, failure = self:rpc(agent, conversation, "thread/turns/list", {
          threadId = conversation.codex_thread_id, cursor = cursor, limit = 100, sortDirection = "asc", itemsView = "full" })
        if not page then
          if failure and failure.code == -32601 then
            local legacy = result.thread and result.thread.turns
            if not legacy or #legacy == 0 then
              local read
              read, problem = self:rpc(agent, conversation, "thread/read", { threadId = conversation.codex_thread_id, includeTurns = true })
              if not read then return nil, problem end
              legacy = read.thread and read.thread.turns
            end
            turns = legacy or {}; break
          end
          return nil, problem
        end
        for _, turn in ipairs(page.data or {}) do turns[#turns + 1] = turn end
        cursor = page.nextCursor
        if cursor == json.null then cursor = nil end
        if cursor and (seen[cursor] or #turns > 10000) then return nil, "Invalid or oversized Codex history pagination" end
        if cursor then seen[cursor] = true end
      until not cursor
      self:import_history(conversation, turns)
    end
    return result
  end

  ---Auxiliary methods share the reader and never make their RPC errors fail a turn.
  function Class:query(agent, conversation, method, params, callback, options)
    options = options or {}
    if self.active and not self.turn_state and not self.background_state then callback(false, "codex app-server is busy"); return end
    if (self.turn_state or self.background_state) and options.load then callback(false, "codex app-server is busy"); return end
    if (self.turn_state or self.background_state) and self.event_conversation ~= conversation then callback(false, "Codex is serving another conversation"); return end
    local owns = not self.active
    if owns then self:begin_request(); agent:set_loading(true) end
    local operation = self.request_id
    core.add_background_thread(function()
      local configured_effort = options.configure_reasoning and not agent.reasoning_effort_inherited
        and agent.reasoning_effort ~= "" and agent.reasoning_effort or nil
      local ok, err = self:connect(agent, conversation)
      if ok and options.load then ok, err = self:load_thread(agent, conversation, options.restore) end
      if ok and configured_effort then
        local effort = agent:configured_appserver_reasoning_effort()
        if effort then
          local updated, problem, failure = self:rpc(agent, conversation, "thread/settings/update", {
            threadId = conversation.codex_thread_id, effort = effort })
          if not updated and not (failure and failure.code == -32601) then ok, err = nil, problem
          else agent.reasoning_effort, conversation.reasoning_effort = effort, effort; conversation:touch() end
        end
      end
      local result, rpc_error
      if ok then
        if options.load then params.threadId = conversation.codex_thread_id end
        if method then result, err, rpc_error = self:rpc(agent, conversation, method, params)
        else result = {} end
      end
      if owns and operation == self.request_id then self:finish_request(); self.active = self.background_state ~= nil; agent:set_loading(self.active) end
      callback(result ~= nil, err, result, rpc_error)
    end)
  end

  function Class:prepare(agent, conversation, callback)
    if self.active then if callback then callback(false, "codex app-server is busy") end; return end
    self:query(agent, conversation, nil, {}, function(ok, err)
      if not ok then if callback then callback(false, err) end; return end
      self:list_models(agent, function()
        self:query(agent, conversation, nil, {}, function(ready, problem)
          if ready then conversation:set_status("idle") end
          if callback then callback(ready, problem) end
        end, { load = true, configure_reasoning = true })
      end)
    end)
  end

  function Class:send(agent, conversation, callback)
    if self.active or self.sending then callback(false, "codex app-server is busy"); return end
    local queued = self.start_queued_id
    local queued_client_id = self.start_queued_client_id
    self.start_queued_id = nil
    self.start_queued_client_id = nil
    self:begin_request()
    local operation = self.request_id
    self.sending = true
    agent:set_loading(true)
    local state = new_state(self, callback)
    state.before_steering_delivery = function() h.flush_ui(callback, state) end
    self.event_agent, self.event_conversation, self.event_state, self.turn_state = agent, conversation, state, state
    local client_id = queued_client_id or (conversation.id .. ":user:" .. tostring(#conversation.messages))
    for i = #conversation.messages, 1, -1 do
      local message = conversation.messages[i]
      if message.role == "user" and not (message.meta and message.meta.provider_only) then
        message.meta = message.meta or {}; message.meta.codex_client_id = client_id
        conversation:touch(message)
        break
      end
    end
    conversation:set_status("starting")
    core.add_background_thread(function()
      local ok, err = self:connect(agent, conversation)
      if ok then ok, err = self:load_thread(agent, conversation) end
      if not ok then state.error = err end
      if ok then
        self.active_thread_id = conversation.codex_thread_id
        local params = { threadId = conversation.codex_thread_id,
          input = { { type = "text", text = h.last_user(conversation) } }, cwd = conversation.project_dir,
          approvalPolicy = permission.approval_policy(agent, conversation), approvalsReviewer = "user", sandboxPolicy = h.sandbox(agent, conversation),
          model = agent.model ~= "" and agent.model or nil, clientUserMessageId = client_id }
        if conversation.collaboration_mode and conversation.collaboration_mode ~= "" then
          params.collaborationMode = agent:build_collaboration_mode(conversation.collaboration_mode)
        else params.effort = agent:configured_appserver_reasoning_effort() end
        local policy = params.approvalPolicy
        if queued then
          -- Queue starts inherit settings and cannot carry turn overrides.
          if (self.thread_approval_policies or {})[conversation.codex_thread_id] ~= policy then
            local updated
            updated, err = self:rpc(agent, conversation, "thread/settings/update", {
              threadId = conversation.codex_thread_id, approvalPolicy = policy, approvalsReviewer = "user" })
            if not updated then state.error = err or "Could not apply permissions before starting queued work" end
          end
          params = { threadId = conversation.codex_thread_id, queuedSubmissionId = queued }
        end
        local result
        if not state.error then
          result, err = self:rpc(agent, conversation, queued and "thread/queue/start" or "turn/start", params)
        end
        if not result then state.error = state.error or err
        elseif result.turn and not state.done then
          self.active_turn_id, state.active_turn_id = result.turn.id, result.turn.id
        end
        if result then
          self.thread_approval_policies = self.thread_approval_policies or {}
          self.thread_approval_policies[conversation.codex_thread_id] = policy
        end
      end
      while not state.done and not state.error and not self:is_cancelled() and self.proc and self.proc:running() do
        if not h.pending(state) and system.get_time() - state.last_activity_at > 600 then
          state.error = "Codex turn timed out without activity"
          if self.active_turn_id then self:request("turn/interrupt", { threadId = conversation.codex_thread_id, turnId = self.active_turn_id }) end
        end
        coroutine.yield(0.02)
      end
      if operation ~= self.request_id then return end
      h.flush_ui(callback, state)
      h.flush_raw(conversation, state, true)
      self.sending, self.turn_state = false, nil
      if not self.background_state then self.active_thread_id, self.active_turn_id = nil, nil end
      self:finish_request()
      self.active = self.background_state ~= nil
      agent:set_loading(self.active)
      for key, respond in pairs(state.steering_requests) do
        state.steering_requests[key] = nil; respond(false, "turn ended before steering was acknowledged")
      end
      if self.event_state == state then self.event_state = new_state(self, function(...) self:idle_event(...) end) end
      if self:is_cancelled() or state.interrupted then conversation:set_status("cancelled"); callback(false, "request cancelled")
      elseif state.error then conversation:set_status("error"); callback(false, state.error)
      elseif not state.done then conversation:set_status("error"); callback(false, "Codex process stopped unexpectedly")
      elseif state.response == "" and not state.has_assistant_response and not state.compaction and not state.has_plan then
        conversation:set_status("error"); callback(false, "codex turn completed without an assistant response")
      else
        conversation:set_status(self.background_state and "working" or "idle")
        callback(true, nil, state.response, { done = true, usage = state.usage, thread_id = conversation.codex_thread_id })
      end
    end)
  end

  function Class:compact(agent, conversation, callback)
    if self.active then callback(false, "codex app-server is busy"); return end
    if not conversation.codex_thread_id then callback(false, "Codex conversation has no app-server thread to compact yet"); return end
    self:begin_request(); agent:set_loading(true); conversation:set_status("compacting")
    local operation = self.request_id
    core.add_background_thread(function()
      local ok, err = self:connect(agent, conversation)
      if ok then ok, err = self:load_thread(agent, conversation) end
      local state = self.event_state
      if ok then
        state = new_state(self, function(...) if self.on_event then self.on_event(...) end end)
        state.compaction = true
        self.event_state = state
        ok, err = self:rpc(agent, conversation, "thread/compact/start", { threadId = conversation.codex_thread_id })
        local started = system.get_time()
        while ok and not state.done and not state.error and not self:is_cancelled() and self.proc and self.proc:running() do
          if system.get_time() - started > 600 then err = "Codex compaction timed out"; break end
          coroutine.yield(0.02)
        end
        err = err or state.error
        ok = ok and state.done and not err and not state.interrupted and not self:is_cancelled()
      end
      if operation ~= self.request_id then return end
      self:finish_request(); agent:set_loading(false)
      conversation:set_status(ok and "idle" or "error")
      callback(ok == true, err or (not ok and "Compaction cancelled or process stopped" or nil))
    end)
  end

  function Class:resolve_user_input(agent, conversation, request, accepted, answers, callback)
    local pending = self.client_requests and self.client_requests[tostring(request.id)]
    if pending ~= request or request.generation ~= self.reader_generation or request.locally_resolved then
      if callback then callback(false, "Codex input request is no longer pending") end; return
    end
    local result
    if request.async_input then
      request.locally_resolved = true
      self.client_requests[request.id] = nil
      if accepted then
        local lines = {}
        for _, question in ipairs(request.questions) do lines[#lines + 1] = question.question .. ": " .. tostring((answers or {})[question.id] or "") end
        if self.on_event then self.on_event(true, nil, table.concat(lines, "\n"), { event = "async_answer" }) end
      end
      if callback then callback(true) end
      return
    end
    if request.elicitation then
      local action = accepted == true and "accept" or accepted == "decline" and "decline" or "cancel"
      result = { action = action, content = json.null, _meta = json.null }
      if action == "accept" and request.elicitation.mode == "form" then
        local content, err = Elicitation.validate(request.elicitation.requestedSchema, answers or {})
        if not content then if callback then callback(false, err) end; return end
        result.content = content
      end
    else result = agent:format_user_input_response(request, accepted, answers or {}) end
    local ok, err = self:respond(request.provider_id, result, nil, agent, conversation)
    if ok then request.locally_resolved = true end
    if callback then callback(ok, err) end
  end

  function Class:resolve_approval(agent, conversation, request, decision, callback)
    local pending = self.client_requests and self.client_requests[tostring(request.id)]
    if pending ~= request or request.generation ~= self.reader_generation or request.locally_resolved then
      if callback then callback(false, "Codex approval is no longer pending") end; return
    end
    local result = agent:format_approval_response(request, decision or "decline")
    local ok, err = self:respond(request.provider_id, result, nil, agent, conversation)
    if ok then request.locally_resolved = true end
    if callback then callback(ok, err) end
  end

  function Class:list_models(agent, callback)
    local conversation = self.event_conversation or { project_dir = core.root_project() and core.root_project().path or "." }
    local models, catalog, cursors = {}, {}, {}
    local function page(cursor)
      self:query(agent, conversation, "model/list", { limit = 100, cursor = cursor, includeHidden = false }, function(ok, err, result)
        if not ok then callback(false, err); return end
        for _, model in ipairs(result.data or {}) do
          local name = type(model) == "table" and (model.model or model.id or model.displayName) or model
          if name and not catalog[name] then models[#models + 1] = name; catalog[name] = model end
        end
        local next_cursor = result.nextCursor
        if next_cursor and next_cursor ~= json.null then
          if cursors[next_cursor] then callback(false, "Codex repeated a model-list cursor"); return end
          cursors[next_cursor] = true; page(next_cursor); return
        end
        agent.appserver_models = catalog
        self.last_model_response = { result = { data = result.data } }
        table.sort(models)
        if #models == 0 then callback(false, "Model listing returned no models for Codex") else callback(true, nil, models) end
      end)
    end
    page()
  end

  function Class:list_collaboration_modes(agent, callback)
    if self.active and not self.turn_state and not self.background_state then
      core.add_thread(function()
        local deadline = system.get_time() + 30
        while self.active and system.get_time() < deadline do coroutine.yield(0.02) end
        if self.active then callback(false, "codex app-server is busy") else self:list_collaboration_modes(agent, callback) end
      end)
      return
    end
    self:query(agent, self.event_conversation or { project_dir = core.root_project().path }, "collaborationMode/list", {},
      function(ok, err, result)
        local modes = ok and h.modes(result) or nil
        if modes then agent.collaboration_modes = modes; agent.collaboration_modes_by_id = {}
          for _, mode in ipairs(modes) do agent.collaboration_modes_by_id[mode.id] = mode end end
        callback(ok, err, modes)
      end)
  end

  function Class:session_options(agent)
    local models = {}
    for id, model in pairs(agent.appserver_models or {}) do
      models[#models + 1] = { value = id, name = type(model) == "table" and model.displayName or id }
    end
    table.sort(models, function(a, b) return a.value < b.value end)
    local options = { { id = "model", name = "Model", type = "select", category = "model", currentValue = agent.model, options = models } }
    local model = agent.appserver_models and agent.appserver_models[agent.model]
    if type(model) == "table" and type(model.supportedReasoningEfforts) == "table" and #model.supportedReasoningEfforts > 0 then
      local efforts = {}
      for _, effort in ipairs(model.supportedReasoningEfforts) do efforts[#efforts + 1] = {
        name = effort.reasoningEffort, value = effort.reasoningEffort, description = effort.description } end
      options[#options + 1] = { id = "effort", name = "Reasoning Effort", type = "select", category = "thought_level",
        currentValue = agent:configured_appserver_reasoning_effort(), options = efforts }
    end
    agent.session_config_options = options
    return options
  end

  function Class:session_config(agent, conversation, callback)
    self:list_models(agent, function(ok, err)
      if not ok then callback(false, err); return end
      self:query(agent, conversation, nil, {}, function(success, problem)
        callback(success, problem, success and self:session_options(agent) or nil)
      end, { load = true, configure_reasoning = true })
    end)
  end

  function Class:set_session_config(agent, conversation, id, value, callback)
    local params = { threadId = conversation.codex_thread_id }
    local model = agent.appserver_models and agent.appserver_models[value]
    if id == "model" and model then
      params.model = value
      if type(model) == "table" then
        for _, effort in ipairs(model.supportedReasoningEfforts or {}) do
          if effort.reasoningEffort == model.defaultReasoningEffort then params.effort = model.defaultReasoningEffort end
        end
      end
    elseif id == "effort" then
      local current = agent.appserver_models and agent.appserver_models[agent.model]
      for _, effort in ipairs(type(current) == "table" and current.supportedReasoningEfforts or {}) do
        if effort.reasoningEffort == value then params.effort = value end
      end
      if not params.effort then callback(false, "Unsupported reasoning effort for this model"); return end
    else callback(false, "Invalid Codex session setting"); return end
    self:query(agent, conversation, "thread/settings/update", params, function(ok, err, _, rpc_error)
      if not ok and not (rpc_error and rpc_error.code == -32601) then callback(false, err); return end
      if params.model then agent.model, conversation.model = params.model, params.model end
      if params.effort then
        agent.reasoning_effort, conversation.reasoning_effort = params.effort, params.effort
        agent.reasoning_effort_inherited = false
      end
      self:session_options(agent)
      conversation:touch(); conversation:save_delta()
      callback(true)
    end, { load = true })
  end

  function Class:rename_conversation(agent, conversation, title, callback)
    self:query(agent, conversation, "thread/name/set", { threadId = conversation.codex_thread_id, name = title }, callback)
  end

  function Class:list_sessions(agent, conversation, cursor, callback)
    self:query(agent, conversation, "thread/list", { cwd = conversation.project_dir, cursor = cursor, limit = 50,
      archived = self.browse_archived or false }, function(ok, err, result)
      if not ok then callback(false, err); return end
      local sessions = {}
      for _, thread in ipairs(result.data or {}) do sessions[#sessions + 1] = {
        sessionId = thread.id, title = thread.name or thread.preview or thread.id, cwd = thread.cwd,
        updatedAt = thread.updatedAt and tostring(thread.updatedAt), provider = "codex", archived = self.browse_archived,
        delete_warning = "This permanently deletes the provider thread and its descendant threads. Local conversation files are kept."
      } end
      callback(true, nil, { sessions = sessions, nextCursor = result.nextCursor })
    end)
  end

  function Class:delete_session(agent, conversation, id, callback)
    if conversation.codex_thread_id == id then callback(false, "Cannot delete the open provider thread"); return end
    self:query(agent, conversation, "thread/delete", { threadId = id }, callback)
  end

  function Class:archive_session(agent, conversation, id, archived, callback)
    if conversation.codex_thread_id == id then callback(false, "Cannot archive the open provider thread"); return end
    self:query(agent, conversation, archived and "thread/unarchive" or "thread/archive", { threadId = id }, callback)
  end

  function Class:import_history(conversation, turns)
    local seen = {}
    for _, message in ipairs(conversation.messages) do if message.meta and message.meta.codex_item_id then seen[message.meta.codex_item_id] = true end end
    for _, turn in ipairs(turns) do
      for _, item in ipairs(turn.items or {}) do
        if not seen[item.id] then
          local role, text
          if item.type == "userMessage" then
            role, text = "user", ""
            for _, content in ipairs(item.content or {}) do if content.text then text = text .. content.text end end
          elseif item.type == "agentMessage" then role, text = "assistant", item.text
          elseif item.type == "plan" then role, text = "activity", item.text
          elseif item.type == "contextCompaction" then role, text = "activity", "Context compacted" end
          if role and text and text ~= "" then conversation:add(role, text, { autosave = false,
            meta = { codex_item_id = item.id, phase = item.phase } }); seen[item.id] = true end
        end
      end
    end
  end

  function Class:restore_session(agent, conversation, callback)
    self:query(agent, conversation, nil, {}, function(ok, err)
      if ok then conversation:save_delta() end
      callback(ok, err)
    end, { load = true, restore = true })
  end

  function Class:provider_queue(agent, conversation, method, params, callback)
    params.threadId = conversation.codex_thread_id
    local needs_load = method == "add" and not (self.loaded_threads and self.loaded_threads[conversation.codex_thread_id])
    self:query(agent, conversation, "thread/queue/" .. method, params, callback, { load = needs_load })
  end

  function Class:read_account_limits(agent, conversation, callback)
    self:query(agent, conversation, "account/rateLimits/read", {}, function(ok, err, result)
      if ok then self.account_rate_limits = result.rateLimitsByLimitId or result.rateLimits end
      callback(ok, err, result)
    end)
  end
end

return M
