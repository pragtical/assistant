local test = require "core.test"
dofile("tests/helper.inc")
local core = require "core"
local json = require "core.json"
local jsonutil = require "plugins.assistant.jsonutil"
local Acp = require "plugins.assistant.agent.acp"
local Backend = require "plugins.assistant.backend.acp"
local Conversation = require "plugins.assistant.conversation"
local Elicitation = require "plugins.assistant.backend.acp_elicitation"

local function fixture()
  local agent, backend = Acp(), Backend()
  local conversation = Conversation(agent, core.root_project().path)
  conversation.save = function() end
  conversation.acp_session_id = "session"
  local state = { pending = {}, responses = {}, pending_requests = {}, response = "" }
  local events, replies = {}, {}
  local callback = function(_, _, response, meta) events[#events + 1] = { response = response, meta = meta } end
  backend.respond = function(_, id, result, err) replies[id] = { result = result, error = err }; return true end
  local update = function(value)
    backend:handle_update(agent, conversation, { method = "session/update", params = { sessionId = "session", update = value } }, state, callback)
  end
  return agent, backend, conversation, state, events, replies, update, callback
end

local function transport(backend, respond)
  local connection = { writes = {}, output = {}, live = true }
  function connection:is_running() return self.live end
  function connection:read() return table.remove(self.output, 1) or "" end
  function connection:read_stderr() return "" end
  function connection:stop() self.live = false end
  function connection:write(text)
    local request = json.decode(text)
    self.writes[#self.writes + 1] = request
    for _, reply in ipairs(respond(request) or {}) do self.output[#self.output + 1] = jsonutil.encode(reply) .. "\n" end
    return #text
  end
  backend.transport = connection
  backend.start = function() return true end
  return connection
end

test.describe("ACP v1 integration", function()
  test.it("uses standard context usage and cumulative cost", function()
    local _, _, conversation, _, _, _, update = fixture()
    update({ sessionUpdate = "usage_update", used = 53000, size = 200000, cost = { amount = 0.045, currency = "USD" } })
    test.equal(conversation:context_left(), 147000)
    test.equal(conversation.usage.cost.amount, 0.045)
  end)

  test.it("keeps separate message IDs and appends continuations", function()
    local _, _, _, state, events, _, update = fixture()
    update({ sessionUpdate = "agent_message_chunk", messageId = "one", content = { text = "A" } })
    update({ sessionUpdate = "agent_message_chunk", content = { text = "B" } })
    test.equal(state.response, "AB")
    update({ sessionUpdate = "agent_message_chunk", messageId = "two", content = { text = "C" } })
    test.equal(state.response, "C")
    local finalized = 0
    for _, event in ipairs(events) do if event.meta.event == "finalize_pending_assistant" then finalized = finalized + 1 end end
    test.equal(finalized, 1)
  end)

  test.it("replaces structured plans in place without overwriting assistant text", function()
    local _, _, conversation, state, _, _, update = fixture()
    update({ sessionUpdate = "plan", entries = { { content = "Read", priority = "high", status = "pending" } } })
    local count = #conversation.messages
    update({ sessionUpdate = "plan", entries = { { content = "Read", priority = "high", status = "completed" } } })
    test.equal(#conversation.messages, count)
    test.ok(conversation:last().message:find("[x]", 1, true))
    test.equal(state.response, "")
    test.equal(conversation.assistant_plan.items[1].status, "completed")
  end)

  test.it("uses command snapshots and session metadata, ignoring foreign sessions", function()
    local agent, backend, conversation, state, _, _, update = fixture()
    update({ sessionUpdate = "available_commands_update", availableCommands = { { name = "compact" } } })
    test.equal(backend.available_commands[1].name, "compact")
    update({ sessionUpdate = "available_commands_update", availableCommands = {} })
    test.equal(#backend.available_commands, 0)
    update({ sessionUpdate = "session_info_update", title = "Good title" })
    test.equal(conversation.title, "Good title")
    backend:handle_update(agent, conversation, { method = "session/update", params = { sessionId = "other",
      update = { sessionUpdate = "session_info_update", title = "Wrong" } } }, state, function() end)
    test.equal(conversation.title, "Good title")
    update({ sessionUpdate = "session_info_update", title = json.null })
    test.equal(conversation.title, "Assistant Session")
  end)

  test.it("patches compaction summaries and preserves their timeline position across turns", function()
    local agent, backend, conversation, _, _, _, update = fixture()
    update({ sessionUpdate = "compaction_update", compactionId = "cmp", status = "in_progress" })
    local index = #conversation.messages
    conversation:add("assistant", "Later", { autosave = false })
    update({ sessionUpdate = "compaction_summary_chunk", compactionId = "cmp", content = { text = "First" } })
    backend:handle_update(agent, conversation, { method = "session/update", params = { update = {
      sessionUpdate = "compaction_update", compactionId = "cmp", status = "completed" } } },
      { pending = {}, responses = {}, response = "" }, function() end)
    test.ok(conversation.messages[index].message:find("First", 1, true))
    test.ok(conversation.messages[index].message:find("completed", 1, true))
    test.equal(conversation:last().message, "Later")
    update({ sessionUpdate = "compaction_update", compactionId = "cmp", status = "failed", summary = json.null, error = "Oops" })
    test.equal(conversation.messages[index].meta.acp_compaction.summary, "")
    update({ sessionUpdate = "compaction_update", compactionId = "cmp", status = "completed", summary = { { text = "Replacement" } }, error = json.null })
    test.equal(conversation.messages[index].meta.acp_compaction.summary, "Replacement")
    test.equal(conversation.messages[index].meta.acp_compaction.error, nil)
  end)

  test.it("reads unsaved editor text and applies one-based ranges", function()
    local agent, backend, conversation, state, _, replies = fixture()
    local Doc = require "core.doc"
    local doc = Doc()
    doc.abs_filename = conversation.project_dir .. "/unsaved-acp-example.txt"
    doc:insert(1, 1, "one\ntwo\nthree\n")
    core.docs[#core.docs + 1] = doc
    backend:handle_client_request(agent, conversation, { id = 7, method = "fs/read_text_file",
      params = { path = doc.abs_filename, line = 2, limit = 1 } }, state, function() end)
    table.remove(core.docs)
    test.equal(replies[7].error, nil)
    test.equal(replies[7].result.content, "two\n")
  end)

  test.it("rejects invalid file ranges", function()
    local agent, backend, conversation, state, _, replies = fixture()
    backend:handle_client_request(agent, conversation, { id = 8, method = "fs/read_text_file",
      params = { path = conversation.project_dir .. "/AGENTS.md", line = 0 } }, state, function() end)
    test.equal(replies[8].error, "invalid file line range")
  end)

  test.it("validates form values and rejects unsupported schemas", function()
    local fields = Elicitation.fields({ type = "object", properties = {
      count = { type = "integer", minimum = 1, maximum = 3 }, name = { type = "string", minLength = 2 }
    }, required = { "count" } })
    test.equal(Elicitation.value(fields[1], "2"), 2)
    local _, err = Elicitation.value(fields[1], "2.5")
    test.not_nil(err)
    test.equal(Elicitation.fields({ type = "object", properties = { nested = { type = "object" } } }), nil)
    test.equal(Elicitation.fields({ type = "object", properties = { secret = { type = "string", format = "password" } } }), nil)
  end)

  test.it("validates booleans, enum arrays and required fields", function()
    local schema = { type = "object", properties = {
      enabled = { type = "boolean" }, labels = { type = "array", items = { enum = { "a", "b" } }, uniqueItems = true }
    }, required = { "enabled" } }
    test.same(Elicitation.validate(schema, { enabled = false, labels = { "a" } }), { enabled = false, labels = { "a" } })
    test.equal(Elicitation.validate(schema, {}), nil)
    test.equal(Elicitation.validate(schema, { enabled = true, labels = { "a", "a" } }), nil)
  end)

  test.it("replies to inline elicitation with ACP action and typed content", function()
    local agent, backend, conversation, state, events, replies, _, callback = fixture()
    backend:handle_client_request(agent, conversation, { id = "form", method = "elicitation/create", params = {
      sessionId = "session", mode = "form", message = "Choose", requestedSchema = {
        type = "object", properties = { enabled = { type = "boolean" } }, required = { "enabled" }
      } } }, state, callback)
    local request = events[#events].meta.request
    backend:resolve_user_input(agent, conversation, request, true, { enabled = false })
    test.same(replies.form.result, { action = "accept", content = { enabled = false } })
    test.equal(backend.pending_requests.form, nil)
    local failure
    backend:resolve_user_input(agent, conversation, request, true, {}, function(ok) failure = not ok end)
    test.equal(failure, true)
  end)

  test.it("rejects unadvertised elicitation and unsafe URLs", function()
    local agent, backend, conversation, state, _, replies = fixture()
    agent.client_capabilities.elicitation.url = nil
    backend:handle_client_request(agent, conversation, { id = "url", method = "elicitation/create", params = {
      requestId = 1, mode = "url", elicitationId = "auth", url = "https://example.com/auth" } }, state, function() end)
    test.equal(replies.url.error.code, -32602)
    test.equal(Elicitation.url("javascript:alert(1)"), nil)
    test.equal(Elicitation.url("https://user:password@example.com"), nil)
    test.equal(Elicitation.url("https://example.com/auth"), "example.com")
  end)

  test.it("ignores unknown and duplicate URL completion notifications", function()
    local agent, backend, conversation, state, _, _, _, callback = fixture()
    local msg = { method = "elicitation/complete", params = { elicitationId = "unknown" } }
    local count = #conversation.messages
    backend:handle_update(agent, conversation, msg, state, callback)
    test.equal(#conversation.messages, count)
    backend.url_elicitations = { unknown = true }
    backend:handle_update(agent, conversation, msg, state, callback)
    backend:handle_update(agent, conversation, msg, state, callback)
    test.equal(#conversation.messages, count + 1)
  end)

  test.it("gates session listing after initialization and passes pagination cursors", function()
    local agent, backend, conversation = fixture()
    local connection = transport(backend, function(request)
      if request.method == "initialize" then return { { id = request.id, result = {
        protocolVersion = 1, agentCapabilities = { sessionCapabilities = { list = {}, delete = {} } } } } }
      else return { { id = request.id, result = { sessions = { { sessionId = "remote", title = "Remote" } }, nextCursor = "next" } } } end
    end)
    local result
    backend:list_sessions(agent, conversation, "cursor", function(ok, err, value) test.equal(err, nil); result = value end)
    coroutine.yield(0.3)
    test.equal(result.sessions[1].sessionId, "remote")
    test.equal(connection.writes[2].params.cursor, "cursor")
    test.equal(agent:has_capability("delete_conversation"), true)
    backend:close()
  end)

  test.it("does not call unsupported session methods", function()
    local agent, backend, conversation = fixture()
    local connection = transport(backend, function(request)
      return { { id = request.id, result = { protocolVersion = 1, agentCapabilities = {} } } }
    end)
    local failure
    backend:list_sessions(agent, conversation, nil, function(ok, err) failure = err end)
    coroutine.yield(0.2)
    test.ok(failure:find("does not support", 1, true))
    test.equal(#connection.writes, 1)
    backend:close()
  end)

  test.it("treats deleting a missing remote session as success", function()
    local agent, backend, conversation = fixture()
    backend.initialized = true
    backend.server_capabilities = { sessionCapabilities = { delete = {} } }
    transport(backend, function(request) return { { id = request.id, error = { code = -32002, message = "Missing" } } } end)
    local success
    backend:delete_session(agent, conversation, "gone", function(ok) success = ok end)
    coroutine.yield(0.2)
    test.equal(success, true)
    backend:close()
  end)

  test.it("sets boolean session options and replaces the full option snapshot", function()
    local agent, backend, conversation = fixture()
    backend.initialized, backend.active_session_id = true, "session"
    agent.acp_config_options = { { id = "feature", type = "boolean", currentValue = false } }
    local connection = transport(backend, function(request)
      return { { id = request.id, result = { configOptions = { { id = "feature", type = "boolean", currentValue = true } } } } }
    end)
    local success
    backend:set_session_config(agent, conversation, "feature", true, function(ok) success = ok end)
    coroutine.yield(0.2)
    test.equal(success, true)
    test.equal(connection.writes[1].params.type, "boolean")
    test.equal(agent.acp_config_options[1].currentValue, true)
    backend:close()
  end)

  test.it("keeps auxiliary RPC errors out of active prompt errors", function()
    local agent, backend, conversation, state = fixture()
    backend.active, backend.current_state, backend.initialized = true, state, true
    transport(backend, function() end)
    local failure
    backend:query(agent, conversation, "session/set_config_option", {}, function(ok, err) failure = err end)
    backend:handle_update(agent, conversation, { id = 1, error = { code = -32602, message = "Invalid" } }, state, function() end)
    test.equal(state.error, nil)
    test.equal(failure, "Invalid")
    backend:close()
  end)

  test.it("restores provider history with user and assistant message boundaries", function()
    local agent, backend, conversation = fixture()
    backend.initialized = true
    backend.server_capabilities = { loadSession = true }
    transport(backend, function(request)
      return {
        { method = "session/update", params = { sessionId = "session", update = { sessionUpdate = "user_message_chunk", content = { text = "Question" } } } },
        { method = "session/update", params = { sessionId = "session", update = { sessionUpdate = "agent_message_chunk", messageId = "a", content = { text = "Answer" } } } },
        { id = request.id, result = {} }
      }
    end)
    local success
    backend:restore_session(agent, conversation, function(ok) success = ok end)
    coroutine.yield(0.2)
    test.equal(success, true)
    test.equal(conversation:last().message, "Answer")
    test.equal(conversation.messages[#conversation.messages - 1].message, "Question")
    backend:close()
  end)

  test.it("processes delayed metadata while idle and hands the reader to queries", function()
    local agent, backend, conversation = fixture()
    backend.initialized = true
    backend.server_capabilities = { sessionCapabilities = { list = {} } }
    local notifications = 0
    backend.on_event = function() notifications = notifications + 1 end
    local connection = transport(backend, function(request) return { { id = request.id, result = { sessions = {} } } } end)
    connection.output[1] = jsonutil.encode({ method = "session/update", params = { sessionId = "session",
      update = { sessionUpdate = "available_commands_update", availableCommands = { { name = "usage" } } } } }) .. "\n"
    backend:watch_idle(agent, conversation)
    coroutine.yield(0.15)
    test.equal(backend.available_commands[1].name, "usage")
    test.equal(notifications > 0, true)
    local completed
    backend:list_sessions(agent, conversation, nil, function(ok) completed = ok end)
    coroutine.yield(0.2)
    test.equal(completed, true)
    backend:close()
  end)

  test.it("cancels pending elicitation and refuses stale answers", function()
    local agent, backend, conversation, state, events, replies, _, callback = fixture()
    backend:handle_client_request(agent, conversation, { id = "form", method = "elicitation/create", params = {
      sessionId = "session", mode = "form", requestedSchema = { type = "object", properties = {} } } }, state, callback)
    local request = events[#events].meta.request
    backend:cancel()
    test.equal(replies.form.result.action, "cancel")
    local failed
    backend:resolve_user_input(agent, conversation, request, true, {}, function(ok) failed = not ok end)
    test.equal(failed, true)
    backend:close()
  end)
end)
