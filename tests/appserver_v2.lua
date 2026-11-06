local test = require "core.test"
dofile("tests/helper.inc")
local core = require "core"
local config = require "core.config"
local json = require "core.json"
local jsonutil = require "plugins.assistant.jsonutil"
local Codex = require "plugins.assistant.agent.codex"
local Backend = require "plugins.assistant.backend.appserver"
local Conversation = require "plugins.assistant.conversation"
local permission = require "plugins.assistant.permission"

local backends = {}
local function event(method, params) return { method = method, params = params } end
local function result(request, value) return { id = request.id, result = value or {} } end
local function error_reply(request, code, message) return { id = request.id, error = { code = code, message = message } } end
local function fixture(handler)
  local backend, agent = Backend(), Codex({ model = "test-model", reasoning_effort = "low" })
  local conversation = Conversation(agent, core.root_project().path)
  conversation.save = function() end
  local proc = { output = {}, writes = {}, killed = false, incoming = "" }
  function proc:running() return not self.killed end
  function proc:terminate() self.killed = true end
  function proc:read_stdout() return table.remove(self.output, 1) or "" end
  function proc:read_stderr() return "" end
  function proc:emit(message) self.output[#self.output + 1] = jsonutil.encode(message) .. "\n" end
  function proc:write(data)
    self.incoming = self.incoming .. data
    while self.incoming:find("\n", 1, true) do
      local index = self.incoming:find("\n", 1, true)
      local request = json.decode(self.incoming:sub(1, index - 1))
      self.incoming = self.incoming:sub(index + 1)
      self.writes[#self.writes + 1] = request
      local replies = handler and handler(request, self)
      if replies == nil and request.id ~= nil and request.method then
        if request.method == "initialize" then replies = { result(request) }
        elseif request.method == "thread/start" or request.method == "thread/resume" then
          replies = { result(request, { thread = { id = "thread" }, model = "test-model" }) }
        else replies = { error_reply(request, -32601, "Unsupported") } end
      end
      for _, reply in ipairs(replies or {}) do self:emit(reply) end
    end
    return #data
  end
  backend.proc = proc
  backends[#backends + 1] = backend
  return backend, agent, conversation, proc
end

local function completed(turn)
  return event("turn/completed", { threadId = "thread", turn = { id = turn or "turn", status = "completed" } })
end

test.describe("Codex app-server v2 integration", function()
  local old_reasoning
  test.before_each(function() old_reasoning = config.plugins.assistant.reasoning_activity_messages; config.plugins.assistant.reasoning_activity_messages = true end)
  test.after_each(function()
    for _, backend in ipairs(backends) do backend:close() end
    backends = {}; config.plugins.assistant.reasoning_activity_messages = old_reasoning
  end)

  test.it("uses native Autopilot approvals per turn without widening the sandbox", function()
    local turns = 0
    local backend, agent, conversation, proc = fixture(function(request)
      if request.method == "turn/start" then
        turns = turns + 1
        return { result(request, { turn = { id = "turn" } }), completed() }
      end
    end)
    permission.grant_autopilot(conversation, agent)
    conversation:add("user", "Do the task", { autosave = false })
    backend:send(agent, conversation, function() end)
    coroutine.yield(0.2)
    test.equal(turns, 1)
    local starts = {}
    for _, request in ipairs(proc.writes) do
      if request.method == "thread/start" or request.method == "turn/start" then
        test.equal(request.params.approvalPolicy, "never")
        if request.method == "turn/start" then test.equal(request.params.sandboxPolicy.type, "workspaceWrite") end
        starts[#starts + 1] = request
      end
    end
    test.equal(#starts, 2)
    permission.revoke_autopilot(conversation)
    conversation:add("user", "Next task", { autosave = false })
    backend:send(agent, conversation, function() end)
    coroutine.yield(0.2)
    test.equal(turns, 2)
    for index = #proc.writes, 1, -1 do
      if proc.writes[index].method == "turn/start" then
        test.same(proc.writes[index].params.approvalPolicy, agent.approval_policy)
        break
      end
    end
  end)

  for _, supported in ipairs({ true, false }) do
    test.it("refreshes permissions before queued turns (settings supported=" .. tostring(supported) .. ")", function()
      local queued, updates = 0, 0
      local backend, agent, conversation = fixture(function(request)
        if request.method == "turn/start" then
          return { result(request, { turn = { id = "turn" } }), completed() }
        elseif request.method == "thread/settings/update" then
          updates = updates + 1
          test.ok(type(request.params.approvalPolicy) == "table")
          return { supported and result(request) or error_reply(request, -32601, "Unsupported") }
        elseif request.method == "thread/queue/start" then
          queued = queued + 1
          return { result(request, { turn = { id = "turn" } }),
            event("item/agentMessage/delta", { threadId = "thread", turnId = "turn", itemId = "answer", delta = "Done" }), completed() }
        end
      end)
      permission.grant_autopilot(conversation, agent)
      conversation:add("user", "Initial task", { autosave = false })
      backend:send(agent, conversation, function() end)
      coroutine.yield(0.2)
      permission.revoke_autopilot(conversation)
      backend.start_queued_id = "queued"
      local finished, success
      backend:send(agent, conversation, function(ok, _, _, meta)
        if not ok or meta and meta.done then finished, success = true, ok end
      end)
      coroutine.yield(0.2)
      test.equal(updates, 1)
      test.equal(queued, supported and 1 or 0)
      test.equal(finished, true)
      test.equal(success, supported)
    end)
  end

  test.it("keeps reading idle title, usage and account notifications", function()
    local backend, agent, conversation, proc = fixture()
    local ready, events = false, 0
    backend.on_event = function() events = events + 1 end
    backend:query(agent, conversation, nil, {}, function(ok) ready = ok end, { load = true })
    coroutine.yield(0.2)
    test.equal(ready, true)
    proc:emit(event("thread/name/updated", { threadId = "thread", threadName = "Provider title" }))
    proc:emit(event("thread/tokenUsage/updated", { threadId = "thread", tokenUsage = { modelContextWindow = 1000,
      last = { inputTokens = 100, outputTokens = 20, totalTokens = 120 } } }))
    proc:emit(event("account/rateLimits/updated", { rateLimits = { primary = { usedPercent = 25 } } }))
    coroutine.yield(0.15)
    test.equal(conversation.title, "Provider title")
    test.equal(conversation:context_left(), 880)
    test.equal(backend.account_rate_limits.primary.usedPercent, 25)
    test.ok(events >= 3)
  end)

  test.it("releases attached session state and refuses reconnection after closing", function()
    local backend, agent, conversation, proc = fixture()
    local ready
    backend:query(agent, conversation, nil, {}, function(ok) ready = ok end, { load = true })
    coroutine.yield(0.2)
    test.equal(ready, true)
    backend.on_event = function() end
    backend:close()
    test.equal(proc:running(), false)
    test.equal(backend.event_state, nil)
    test.equal(backend.event_conversation, nil)
    test.equal(backend.event_agent, nil)
    test.equal(backend.on_event, nil)
    local started = false
    backend.start_server = function() started = true; return true end
    local connected, err = backend:connect(agent, conversation)
    test.equal(connected, nil)
    test.equal(err, "Codex connection closed")
    test.equal(started, false)
  end)

  test.it("does not start a delayed query after the owning conversation closes", function()
    local backend, agent, conversation, proc = fixture()
    local success, failure
    backend:query(agent, conversation, nil, {}, function(ok, err) success, failure = ok, err end)
    backend:close()
    coroutine.yield(0.15)
    test.equal(success, false)
    test.equal(failure, "Codex connection closed")
    test.equal(#proc.writes, 0)
  end)

  test.it("does not let foreign thread or turn events finish the current turn", function()
    local backend, agent, conversation, proc = fixture(function(request)
      if request.method == "turn/start" then return {
        result(request, { turn = { id = "turn" } }),
        event("turn/started", { threadId = "thread", turn = { id = "turn" } }),
        event("turn/completed", { threadId = "other", turn = { id = "turn", status = "failed" } }),
        event("turn/completed", { threadId = "thread", turnId = "other", turn = { id = "other", status = "failed" } }),
        event("item/agentMessage/delta", { threadId = "thread", turnId = "turn", itemId = "answer", delta = "Done" }), completed()
      } end
    end)
    local answer, failure
    conversation:add("user", "Synthetic request", { autosave = false })
    backend:send(agent, conversation, function(ok, err, text, meta)
      if not ok then failure = err elseif meta and meta.done then answer = text end
    end)
    coroutine.yield(0.3)
    test.equal(failure, nil)
    test.equal(answer, "Done")
  end)

  test.it("waits beyond the compaction acknowledgement and reports completion", function()
    local ack, done
    local backend, agent, conversation, proc = fixture(function(request)
      if request.method == "thread/compact/start" then ack = true; return { result(request) } end
    end)
    conversation.codex_thread_id = "thread"
    conversation:set_usage({ total_tokens = 900, context = 1000 })
    backend:compact(agent, conversation, function(ok) done = ok end)
    coroutine.yield(0.2)
    test.equal(ack, true)
    test.equal(done, nil)
    test.equal(agent:loading(), true)
    proc:emit(event("item/started", { threadId = "thread", item = { id = "cmp", type = "contextCompaction" } }))
    proc:emit(event("item/completed", { threadId = "thread", item = { id = "cmp", type = "contextCompaction" } }))
    proc:emit(completed("compact"))
    coroutine.yield(0.15)
    test.equal(done, true)
    test.equal(conversation:last().message, "Context compaction completed")
    test.equal(conversation.usage, nil)
  end)

  test.it("reports a delayed compaction failure rather than successful acknowledgement", function()
    local backend, agent, conversation, proc = fixture(function(request)
      if request.method == "thread/compact/start" then return { result(request) } end
    end)
    conversation.codex_thread_id = "thread"
    local success, failure
    backend:compact(agent, conversation, function(ok, err) success, failure = ok, err end)
    coroutine.yield(0.2)
    proc:emit(event("turn/completed", { threadId = "thread", turn = { id = "compact", status = "failed", error = { message = "Summary failed" } } }))
    coroutine.yield(0.1)
    test.equal(success, false)
    test.equal(failure, "Summary failed")
  end)

  test.it("uses model metadata including none and new reasoning efforts", function()
    local agent = Codex({ model = "model", reasoning_effort = "none" })
    agent.appserver_models = { model = { supportedReasoningEfforts = {
      { reasoningEffort = "none" }, { reasoningEffort = "xhigh" }
    }, defaultReasoningEffort = "xhigh" } }
    test.equal(agent:configured_appserver_reasoning_effort(), "none")
    agent.reasoning_effort = "xhigh"
    test.equal(agent:configured_appserver_reasoning_effort(), "xhigh")
    agent.reasoning_effort = "unsupported"
    test.equal(agent:configured_appserver_reasoning_effort(), "xhigh")
  end)

  test.it("paginates model discovery and retains capabilities", function()
    local backend, agent = fixture(function(request)
      if request.method == "model/list" then
        if not request.params.cursor then return { result(request, { data = {
          { model = "one", displayName = "One", supportedReasoningEfforts = { { reasoningEffort = "high" } }, defaultReasoningEffort = "high" }
        }, nextCursor = "next" }) }
        else return { result(request, { data = { { model = "two" } } }) } end
      end
    end)
    local names
    backend:list_models(agent, function(ok, err, models) test.equal(err, nil); names = models end)
    coroutine.yield(0.2)
    test.same(names, { "one", "two" })
    test.equal(agent.appserver_models.one.defaultReasoningEffort, "high")
  end)

  test.it("rejects invalid reasoning choices and supports older settings servers", function()
    local backend, agent, conversation = fixture()
    agent.appserver_models = { [agent.model] = { supportedReasoningEfforts = { { reasoningEffort = "xhigh" } }, defaultReasoningEffort = "xhigh" } }
    local valid, invalid
    backend:set_session_config(agent, conversation, "effort", "low", function(ok) invalid = not ok end)
    test.equal(invalid, true)
    backend:set_session_config(agent, conversation, "effort", "xhigh", function(ok) valid = ok end)
    coroutine.yield(0.2)
    test.equal(valid, true)
    test.equal(agent.reasoning_effort, "xhigh")
  end)

  test.it("forwards memories and custom instructions without duplicating AGENTS or runtime context", function()
    local agent = Codex()
    local conversation = Conversation(agent, core.root_project().path)
    test.equal(agent:appserver_instructions(conversation):find("You are Pragma", 1, true), nil)
    conversation.messages[1].message = "MANUALLY_EDITED_SYSTEM_MARKER"
    test.ok(agent:appserver_instructions(conversation):find("MANUALLY_EDITED_SYSTEM_MARKER", 1, true))
    conversation.project_instructions = "AGENTS_MARKER"
    conversation.messages = { { role = "system", message = agent:get_role_message(conversation.project_dir, conversation.project_instructions) },
      { role = "system", message = "CUSTOM_MARKER" }, { role = "user", message = "RUNTIME_MARKER", meta = { provider_only = true } } }
    conversation.memories = { { title = "Preference", content = "MEMORY_MARKER" } }
    local instructions = agent:appserver_instructions(conversation)
    test.ok(instructions:find("CUSTOM_MARKER", 1, true))
    test.ok(instructions:find("MEMORY_MARKER", 1, true))
    test.equal(instructions:find("AGENTS_MARKER", 1, true), nil)
    test.equal(instructions:find("RUNTIME_MARKER", 1, true), nil)
  end)

  test.it("keeps auxiliary errors from failing a running turn", function()
    local backend, agent, conversation, proc = fixture(function(request)
      if request.method == "turn/start" then return { result(request, { turn = { id = "turn" } }) } end
    end)
    local failure, answered
    backend:send(agent, conversation, function(ok, err, _, meta) if not ok then failure = err elseif meta and meta.done then answered = true end end)
    coroutine.yield(0.2)
    local unsupported
    backend:query(agent, conversation, "unsupported/method", {}, function(ok) unsupported = not ok end)
    coroutine.yield(0.1)
    test.equal(unsupported, true)
    test.equal(failure, nil)
    proc:emit(event("item/agentMessage/delta", { itemId = "answer", delta = "Done" }))
    proc:emit(completed())
    coroutine.yield(0.1)
    test.equal(answered, true)
  end)

  test.it("presents MCP forms inline and preserves numeric request IDs", function()
    local backend, agent, conversation, proc = fixture()
    local pending
    backend.on_event = function(_, _, _, meta) if meta and meta.request then pending = meta.request end end
    backend:query(agent, conversation, nil, {}, function() end, { load = true })
    coroutine.yield(0.2)
    proc:emit({ id = 77, method = "mcpServer/elicitation/request", params = { threadId = "thread", serverName = "Fixture",
      mode = "form", requestedSchema = { type = "object", properties = { count = { type = "integer", minimum = 1 } }, required = { "count" } } } })
    coroutine.yield(0.1)
    test.not_nil(pending)
    local success
    backend:resolve_user_input(agent, conversation, pending, true, { count = 2 }, function(ok) success = ok end)
    test.equal(success, true)
    local response = proc.writes[#proc.writes]
    test.equal(response.id, 77)
    test.same(response.result.content, { count = 2 })
    test.equal(response.result.action, "accept")
    local stale
    backend:resolve_user_input(agent, conversation, pending, true, { count = 2 }, function(ok) stale = not ok end)
    test.equal(stale, true)
  end)

  test.it("does not open MCP URLs without a user input request", function()
    local backend, agent, conversation, proc = fixture()
    local pending
    backend.on_event = function(_, _, _, meta) if meta and meta.request then pending = meta.request end end
    backend:query(agent, conversation, nil, {}, function() end, { load = true })
    coroutine.yield(0.2)
    proc:emit({ id = "auth", method = "mcpServer/elicitation/request", params = { threadId = "thread", serverName = "Fixture",
      mode = "url", url = "https://example.com/authorize", message = "Sign in" } })
    coroutine.yield(0.1)
    test.equal(pending.elicitation.mode, "url")
    backend:resolve_user_input(agent, conversation, pending, "decline", {})
    test.equal(proc.writes[#proc.writes].result.action, "decline")
  end)

  test.it("restricts mandatory human approvals and retains structured network rules", function()
    local agent = Codex()
    local request = { raw = { kind = "humanCommand" }, available_decisions = { "acceptForSession" }, kind = "command" }
    request.options = agent:approval_options(request)
    test.equal(#request.options, 3)
    test.same(agent:format_approval_response(request, "acceptForSession"), { decision = "decline" })
    test.same(agent:format_approval_response(request, "cancel"), { decision = "cancel" })
    local rule = { applyNetworkPolicyAmendment = { network_policy_amendment = { host = "example.com", action = "allow" } } }
    request = { raw = {}, available_decisions = { rule }, kind = "command" }
    request.options = agent:approval_options(request)
    test.same(agent:format_approval_response(request, request.options[1].decision), { decision = rule })
  end)

  test.it("refuses stale approvals after resolution or connection replacement", function()
    local backend, agent, conversation, proc = fixture()
    local request
    backend.on_event = function(_, _, _, meta) if meta and meta.request then request = meta.request end end
    backend:query(agent, conversation, nil, {}, function() end, { load = true })
    coroutine.yield(0.2)
    proc:emit({ id = 8, method = "item/commandExecution/requestApproval", params = { threadId = "thread", command = "synthetic-command" } })
    coroutine.yield(0.1)
    proc:emit(event("serverRequest/resolved", { threadId = "thread", requestId = 8 }))
    coroutine.yield(0.1)
    local refused
    backend:resolve_approval(agent, conversation, request, "accept", function(ok) refused = not ok end)
    test.equal(refused, true)
  end)

  test.it("restores paginated history in order with native names and no duplicate items", function()
    local backend, agent, conversation = fixture(function(request)
      if request.method == "thread/resume" then return { result(request, { thread = { id = "thread", name = "Native title" } }) } end
      if request.method == "thread/turns/list" then
        if not request.params.cursor then return { result(request, { data = { { id = "one", items = {
          { id = "question", type = "userMessage", content = { { type = "text", text = "Question" } } }
        } } }, nextCursor = "next" }) }
        else return { result(request, { data = { { id = "two", items = { { id = "answer", type = "agentMessage", text = "Answer" } } } } }) } end
      end
    end)
    conversation.codex_thread_id = "thread"
    local loaded
    backend:restore_session(agent, conversation, function(ok) loaded = ok end)
    coroutine.yield(0.3)
    test.equal(loaded, true)
    test.equal(conversation.title, "Native title")
    test.equal(conversation:last().message, "Answer")
    test.equal(conversation.messages[#conversation.messages - 1].message, "Question")
  end)

  test.it("uses native archive, delete and queue methods without touching local history", function()
    local methods = {}
    local backend, agent, conversation = fixture(function(request)
      if request.method == "thread/list" then return { result(request, { data = { { id = "remote", name = "Remote" } } }) } end
      if request.method:match("^thread/queue/") or request.method == "thread/archive" or request.method == "thread/delete" then
        methods[request.method] = true; return { result(request, { data = {} }) }
      end
    end)
    local count, done = #conversation.messages, 0
    backend:list_sessions(agent, conversation, nil, function(ok, err, data) test.equal(ok, true); test.equal(data.sessions[1].provider, "codex") end)
    coroutine.yield(0.2)
    backend:archive_session(agent, conversation, "remote", false, function(ok) if ok then done = done + 1 end end)
    coroutine.yield(0.1)
    backend:delete_session(agent, conversation, "remote", function(ok) if ok then done = done + 1 end end)
    coroutine.yield(0.1)
    backend:provider_queue(agent, conversation, "add", { input = { { type = "text", text = "Queued" } }, clientUserMessageId = "client" }, function(ok) if ok then done = done + 1 end end)
    coroutine.yield(0.2)
    test.equal(done, 3)
    test.equal(methods["thread/archive"], true)
    test.equal(methods["thread/delete"], true)
    test.equal(methods["thread/queue/add"], true)
    test.equal(#conversation.messages, count)
  end)

  test.it("renders command output, reasoning summaries, diffs and reroutes", function()
    local backend, agent, conversation, proc = fixture()
    backend:query(agent, conversation, nil, {}, function() end, { load = true })
    coroutine.yield(0.2)
    proc:emit(event("item/started", { item = { id = "cmd", type = "commandExecution", command = "echo synthetic" } }))
    proc:emit(event("item/commandExecution/outputDelta", { itemId = "cmd", delta = "OUTPUT_MARKER" }))
    proc:emit(event("item/reasoning/summaryTextDelta", { itemId = "reason", delta = "SUMMARY_MARKER" }))
    proc:emit(event("turn/diff/updated", { turnId = "turn", diff = "+DIFF_MARKER" }))
    proc:emit(event("model/rerouted", { fromModel = "one", toModel = "two", reason = "Unavailable" }))
    coroutine.yield(0.2)
    local text = conversation:to_markdown()
    local messages = {}
    for _, message in ipairs(conversation.messages) do messages[#messages + 1] = message.message end
    text = table.concat(messages, "\n")
    test.ok(text:find("OUTPUT_MARKER", 1, true))
    test.ok(text:find("SUMMARY_MARKER", 1, true))
    test.ok(text:find("DIFF_MARKER", 1, true))
    test.ok(text:find("Model rerouted", 1, true))
  end)

  test.it("turns asynchronous message questions into nonblocking inline questions", function()
    local backend, agent, conversation, proc = fixture()
    local question, answer
    backend.on_event = function(_, _, text, meta)
      if meta.event == "user_input_request" then question = meta.request elseif meta.event == "async_answer" then answer = text end
    end
    backend:query(agent, conversation, nil, {}, function() end, { load = true })
    coroutine.yield(0.2)
    proc:emit(event("item/completed", { item = { id = "async", type = "agentMessage", text = "Which option?", delivery = "async",
      questions = { { title = "Choose", options = { "One", "Two" } } } } }))
    coroutine.yield(0.15)
    test.equal(question.async_input, true)
    backend:resolve_user_input(agent, conversation, question, true, { ["1"] = "Two" })
    test.equal(answer, "Choose: Two")
  end)

  test.it("separates an automatically started queued turn from the preceding completion", function()
    local backend, agent, conversation = fixture(function(request)
      if request.method == "turn/start" then return {
        result(request, { turn = { id = "turn" } }),
        event("item/completed", { item = { type = "agentMessage", id = "first", text = "First answer" } }),
        completed(),
        event("turn/started", { threadId = "thread", turn = { id = "queued" } }),
        event("item/started", { item = { type = "userMessage", id = "queued-user", clientId = "client-q", content = { { type = "text", text = "Queued request" } } } }),
        event("item/completed", { item = { type = "agentMessage", id = "queued-answer", text = "Queued answer" } }),
        completed("queued")
      } end
    end)
    local response
    backend:send(agent, conversation, function(ok, _, text, meta) if ok and meta and meta.done then response = text end end)
    coroutine.yield(0.4)
    test.equal(response, "First answer")
    test.equal(conversation:last().message, "Queued answer")
    test.equal(conversation.messages[#conversation.messages - 1].message, "Queued request")
    test.equal(backend.active, false)
  end)

  test.it("keeps background queue execution active and accepts more queued input", function()
    local backend, agent, conversation, proc = fixture(function(request)
      if request.method == "thread/queue/add" then return { result(request, { queuedSubmission = { id = "q" } }) } end
    end)
    backend:query(agent, conversation, nil, {}, function() end, { load = true })
    coroutine.yield(0.2)
    proc:emit(event("turn/started", { threadId = "thread", turn = { id = "background" } }))
    coroutine.yield(0.1)
    test.equal(backend.active, true)
    local queued
    backend:provider_queue(agent, conversation, "add", { input = { { type = "text", text = "More" } }, clientUserMessageId = "next" }, function(ok) queued = ok end)
    coroutine.yield(0.1)
    test.equal(queued, true)
    test.equal(backend.active, true)
    proc:emit(completed("background"))
    coroutine.yield(0.1)
    test.equal(backend.active, false)
  end)

  test.it("discovers supported reasoning choices before a prepared conversation starts", function()
    local backend, agent, conversation, proc = fixture(function(request)
      if request.method == "model/list" then return { result(request, { data = { { model = "default-model", isDefault = true,
        supportedReasoningEfforts = { { reasoningEffort = "high" } }, defaultReasoningEffort = "high" } } }) } end
      if request.method == "thread/start" then
        test.equal(request.params.model, nil)
        return { result(request, { thread = { id = "thread" }, model = "default-model", reasoningEffort = "high" }) }
      end
    end)
    agent.model = ""
    agent.reasoning_effort_inherited = true
    local ready
    backend:prepare(agent, conversation, function(ok) ready = ok end)
    coroutine.yield(0.2)
    test.equal(ready, true)
    test.equal(agent.model, "default-model")
    test.equal(agent:configured_appserver_reasoning_effort(), "high")
    for _, request in ipairs(proc.writes) do test.equal(request.method == "turn/start", false) end
  end)

  test.it("prefers Codex's configured defaults to inherited plugin and catalog defaults", function()
    local backend, agent, conversation, proc = fixture(function(request)
      if request.method == "model/list" then return { result(request, { data = {
        { model = "catalog-default", isDefault = true },
        { model = "configured-model", supportedReasoningEfforts = { { reasoningEffort = "low" }, { reasoningEffort = "xhigh" } }, defaultReasoningEffort = "low" }
      } }) } end
      if request.method == "thread/start" then
        test.equal(request.params.model, nil)
        return { result(request, { thread = { id = "thread" }, model = "configured-model", reasoningEffort = "xhigh" }) }
      end
    end)
    agent.model, agent.reasoning_effort, agent.reasoning_effort_inherited = "", "low", true
    local ready
    backend:prepare(agent, conversation, function(ok) ready = ok end)
    coroutine.yield(0.3)
    test.equal(ready, true)
    test.equal(agent.model, "configured-model")
    test.equal(agent:display_reasoning_effort(), "xhigh")
    test.equal(conversation.reasoning_effort, "xhigh")
    agent.collaboration_modes_by_id = { default = { id = "default", mode = "default", reasoning_effort = "low" } }
    test.equal(agent:build_collaboration_mode("default").settings.reasoning_effort, "xhigh")
    for _, request in ipairs(proc.writes) do test.equal(request.method == "thread/settings/update", false) end
  end)

  test.it("applies an explicit user reasoning override while preparing the thread", function()
    local applied
    local backend, agent, conversation = fixture(function(request)
      if request.method == "model/list" then return { result(request, { data = {
        { model = "test-model", supportedReasoningEfforts = { { reasoningEffort = "low" }, { reasoningEffort = "high" } }, defaultReasoningEffort = "low" }
      } }) } end
      if request.method == "thread/start" then return { result(request, {
        thread = { id = "thread" }, model = "test-model", reasoningEffort = "low" }) } end
      if request.method == "thread/settings/update" then applied = request.params.effort; return { result(request) } end
    end)
    agent.reasoning_effort, agent.reasoning_effort_inherited = "high", false
    local ready
    backend:prepare(agent, conversation, function(ok) ready = ok end)
    coroutine.yield(0.3)
    test.equal(ready, true)
    test.equal(applied, "high")
    test.equal(agent:display_reasoning_effort(), "high")
    test.equal(conversation.reasoning_effort, "high")
  end)

  test.it("keeps an explicit model reasoning choice over collaboration presets", function()
    local agent = Codex({ model = "chosen", reasoning_effort = "xhigh" })
    agent.appserver_models = { chosen = { supportedReasoningEfforts = { { reasoningEffort = "xhigh" } }, defaultReasoningEffort = "xhigh" } }
    agent.collaboration_modes_by_id = { plan = { id = "plan", mode = "plan", reasoning_effort = "medium" } }
    test.equal(agent:build_collaboration_mode("plan").settings.reasoning_effort, "xhigh")
  end)

  test.it("invalidates unanswered approvals when their turn completes", function()
    local backend, agent, conversation = fixture(function(request)
      if request.method == "turn/start" then return {
        result(request, { turn = { id = "turn" } }),
        { id = 91, method = "item/commandExecution/requestApproval", params = { threadId = "thread", turnId = "turn", command = "fixture" } },
        event("item/completed", { item = { type = "agentMessage", id = "answer", text = "Done" } }), completed()
      } end
    end)
    local pending
    backend:send(agent, conversation, function(_, _, _, meta) if meta and meta.event == "approval_request" then pending = meta.request end end)
    coroutine.yield(0.3)
    test.not_nil(pending)
    local refused
    backend:resolve_approval(agent, conversation, pending, "accept", function(ok) refused = not ok end)
    test.equal(refused, true)
    test.same(agent:format_user_input_response({ questions = { { id = "q" } } }, false, {}), { answers = {} })
  end)
end)
