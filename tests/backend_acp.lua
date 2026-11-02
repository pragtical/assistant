local test = require "core.test"
dofile("tests/helper.inc")
local config = require "core.config"
local core = require "core"
local Conversation = require "plugins.assistant.conversation"
local AcpBackend = require "plugins.assistant.backend.acp"
local Copilot = require "plugins.assistant.agent.copilot"
local jsonutil = require "plugins.assistant.jsonutil"

local real_process = process

local function fake_proc(stdout_chunks)
  local proc = {
    stdout_chunks = stdout_chunks or {},
    writes = {},
    killed = false
  }
  function proc:running()
    return not self.killed
  end
  function proc:read_stdout()
    if #self.stdout_chunks == 0 then return "" end
    return table.remove(self.stdout_chunks, 1)
  end
  function proc:read_stderr()
    return ""
  end
  function proc:write(data)
    table.insert(self.writes, data)
    return #data
  end
  function proc:kill()
    self.killed = true
  end
  return proc
end

local function install_process(proc)
  process = {
    REDIRECT_PIPE = real_process.REDIRECT_PIPE,
    start = function(command)
      test.same(command, { "copilot", "--acp", "--stdio" })
      return proc
    end
  }
end

test.describe("assistant ACP backend", function()
  local old_reasoning_activity_messages
  local old_reasoning_effort
  local old_verbose_activity

  test.before_each(function()
    old_reasoning_activity_messages = config.plugins.assistant.reasoning_activity_messages
    old_reasoning_effort = config.plugins.assistant.reasoning_effort
    old_verbose_activity = config.plugins.assistant.verbose_activity
    config.plugins.assistant.reasoning_activity_messages = true
    config.plugins.assistant.verbose_activity = false
  end)

  test.after_each(function()
    process = real_process
    config.plugins.assistant.reasoning_activity_messages = old_reasoning_activity_messages
    config.plugins.assistant.reasoning_effort = old_reasoning_effort
    config.plugins.assistant.verbose_activity = old_verbose_activity
  end)

  test.it("defaults Copilot configuration to auto without replacing an explicit model", function()
    local agent_config = require "plugins.assistant.agent_config"
    test.equal(Copilot().model, "auto")
    test.equal(Copilot():display_reasoning_effort(), nil)
    test.equal(agent_config.resolve("copilot", { agents = {} }).model, "auto")
    test.equal(agent_config.resolve("copilot", { agents = { copilot = { model = "chosen" } } }).model, "chosen")
    test.equal(Copilot({ model = "chosen" }).model, "chosen")
  end)

  test.it("permanently closes Copilot transport, terminals and callbacks", function()
    local proc = fake_proc()
    install_process(proc)
    local agent, backend = Copilot(), AcpBackend()
    local conversation = Conversation(agent, "project")
    test.equal(backend:start(agent, conversation), true)
    local terminal = { killed = false }
    function terminal:running() return not self.killed end
    function terminal:kill() self.killed = true end
    function terminal:read_stdout() return "" end
    function terminal:wait() return self.killed and 137 or nil end
    backend.terminals.one = { proc = terminal, output = "", limit = 100, waiters = {} }
    backend.on_event = function() error("Closed backend emitted an event") end
    backend.pending_requests.one = { request = { id = "one" } }
    backend.read_buffer = "partial JSON"
    backend:close()
    backend:close()
    test.equal(proc.killed, true)
    test.equal(terminal.killed, true)
    test.equal(backend.transport, nil)
    test.equal(backend.on_event, nil)
    test.equal(backend.current_state, nil)
    test.equal(next(backend.pending_requests), nil)
    test.equal(next(backend.terminals), nil)
    test.equal(backend.read_buffer, "")
    local starts = 0
    process.start = function() starts = starts + 1; return proc end
    local failures = 0
    local function rejected(ok, err)
      test.equal(ok, false)
      test.equal(err, "ACP backend is closed")
      failures = failures + 1
    end
    backend:send(agent, conversation, rejected)
    backend:query(agent, conversation, "session/list", {}, rejected)
    backend:list_models(agent, rejected)
    backend:list_collaboration_modes(agent, rejected)
    test.equal(backend:start(agent, conversation), false)
    test.equal(failures, 4)
    test.equal(starts, 0)
  end)

  test.it("rejects a queued ACP query after its transport closes", function()
    local proc = fake_proc()
    install_process(proc)
    local agent, backend, failure = Copilot(), AcpBackend()
    backend:query(agent, Conversation(agent, "project"), "session/list", {}, function(ok, err)
      if not ok then failure = err end
    end)
    backend:close()
    coroutine.yield(0.1)
    test.equal(failure, "ACP backend is closed")
    test.equal(#proc.writes, 0)
    test.equal(backend.active, false)
    test.equal(backend.transport, nil)
  end)

  test.it("safely closes while ACP transport startup is suspended", function()
    local transports = require "plugins.assistant.backend.transport"
    local new = transports.new
    local backend, agent = AcpBackend(), Copilot()
    local stopped = 0
    local fake = { is_starting = function() return true end, stop = function() stopped = stopped + 1 end }
    transports.new = function() return fake end
    local task = coroutine.create(function() return backend:start(agent, Conversation(agent, "project")) end)
    local resumed, result = coroutine.resume(task)
    transports.new = new
    test.equal(resumed, true)
    test.equal(coroutine.status(task), "suspended")
    backend:close()
    local completed, ok, err = coroutine.resume(task)
    test.equal(completed, true)
    test.equal(ok, false)
    test.equal(err, "ACP backend is closed")
    test.ok(stopped >= 1)
    test.equal(backend.transport, nil)
  end)

  test.it("cancelling ACP still allows a later request", function()
    local proc = fake_proc({ '{"id":1,"result":{"protocolVersion":1}}\n', '{"id":2,"result":{}}\n' })
    install_process(proc)
    local backend, agent, success = AcpBackend(), Copilot()
    backend:cancel()
    backend:query(agent, Conversation(agent, "project"), "session/list", {}, function(ok) success = ok end)
    coroutine.yield(0.2)
    test.equal(success, true)
    test.equal(proc.killed, false)
    backend:close()
  end)

  for _, operation in ipairs({ "send", "list_models" }) do
    test.it("rejects delayed ACP " .. operation .. " after closing", function()
      local proc = fake_proc()
      install_process(proc)
      local backend, agent, failure = AcpBackend(), Copilot()
      local function callback(ok, err) if not ok then failure = err end end
      if operation == "send" then backend:send(agent, Conversation(agent, "project"), callback)
      else backend:list_models(agent, callback) end
      backend:close()
      coroutine.yield(0.1)
      test.equal(failure, "ACP backend is closed")
      test.equal(#proc.writes, 0)
      test.equal(proc.killed, true)
      test.equal(agent:loading(), false)
      test.equal(backend.current_state, nil)
      test.equal(backend.active, false)
    end)
  end

  test.it("stops an ACP partial write safely when its backend closes", function()
    local proc = fake_proc()
    function proc:write() return 1 end
    install_process(proc)
    local backend, agent = AcpBackend(), Copilot()
    test.equal(backend:start(agent, Conversation(agent, "project")), true)
    local task = coroutine.create(function() return backend:notify("example", { text = "partial" }) end)
    test.equal(coroutine.resume(task), true)
    test.equal(coroutine.status(task), "suspended")
    backend:close()
    local resumed, ok, err = coroutine.resume(task)
    test.equal(resumed, true)
    test.equal(ok, false)
    test.equal(err, "ACP backend is closed")
  end)

  test.it("creates a new session without probing an unsupported saved session", function()
    local proc = fake_proc({
      '{"id":1,"result":{"protocolVersion":1,"agentCapabilities":{}}}\n',
      '{"id":2,"result":{"sessionId":"fresh"}}\n',
      '{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"recovered"}}}}\n',
      '{"id":3,"result":{"stopReason":"end_turn"}}\n'
    })
    install_process(proc)
    local agent, backend = Copilot(), AcpBackend()
    local conversation = Conversation(agent, "project")
    conversation.acp_session_id = "old"
    conversation:add("user", "remember this requirement", { autosave = false })
    conversation:add("assistant", "previous progress", { autosave = false })
    conversation:add("user", "continue", { autosave = false })
    backend:send(agent, conversation, function() end)
    coroutine.yield(0.4)
    local writes = table.concat(proc.writes)
    test.equal(conversation.acp_session_id, "fresh")
    test.equal(writes:find('"method":"session/load"', 1, true), nil)
    test.equal(writes:find('"sessionId":"old"', 1, true), nil)
    test.ok(writes:find("remember this requirement", 1, true))
    test.ok(writes:find("previous progress", 1, true))
    backend:close()
  end)

  test.it("rejects an incompatible ACP protocol version", function()
    local proc = fake_proc({ '{"id":1,"result":{"protocolVersion":2}}\n' })
    install_process(proc)
    local agent, backend, failure = Copilot(), AcpBackend()
    backend:send(agent, Conversation(agent, "project"), function(ok, err)
      if not ok then failure = err end
    end)
    coroutine.yield(0.4)
    test.equal(failure, "Unsupported ACP protocol version: 2")
    test.equal(table.concat(proc.writes):find('"method":"session/new"', 1, true), nil)
    backend:close()
  end)

  test.it("requires approval and manages ACP terminal output, wait, kill and release", function()
    local agent, backend = Copilot(), AcpBackend()
    local conversation = Conversation(agent, core.root_project().path)
    local state = { pending_requests = {}, response = "" }
    local replies, approval, starts = {}, nil, 0
    local terminal_proc = { chunks = { "hello" } }
    function terminal_proc:read_stdout() return table.remove(self.chunks, 1) or "" end
    function terminal_proc:wait() return self.code end
    function terminal_proc:running() return self.code == nil end
    function terminal_proc:kill() self.code = 137 end
    process = { REDIRECT_PIPE = real_process.REDIRECT_PIPE,
      REDIRECT_STDOUT = real_process.REDIRECT_STDOUT, REDIRECT_DISCARD = real_process.REDIRECT_DISCARD,
      start = function(argv)
        starts = starts + 1
        test.same(argv, { "example", "argument with spaces" })
        return terminal_proc
      end }
    backend.respond = function(_, id, result, err)
      replies[id] = { result = result, err = err }
      return true
    end
    local function request(id, method, params)
      backend:handle_client_request(agent, conversation,
        { id = id, method = method, params = params or {} }, state, function(_, _, _, meta)
          if meta and meta.request then approval = meta.request end
        end)
    end
    request("create", "terminal/create", { command = "example", args = { "argument with spaces" },
      cwd = core.root_project().path, sessionId = "session" })
    test.equal(starts, 0)
    test.not_nil(approval)
    backend:resolve_approval(agent, conversation, approval, "accept")
    test.equal(starts, 1)
    local id = replies.create.result.terminalId
    request("output", "terminal/output", { terminalId = id, sessionId = "session" })
    test.equal(replies.output.result.output, "hello")
    test.equal(replies.output.result.truncated, false)
    test.equal(replies.output.result.exitStatus, nil)
    request("wait", "terminal/wait_for_exit", { terminalId = id })
    test.equal(replies.wait, nil)
    request("cross", "terminal/output", { terminalId = id, sessionId = "other" })
    test.not_nil(replies.cross.err)
    request("kill", "terminal/kill", { terminalId = id })
    test.not_nil(backend.terminals[id])
    backend:poll_terminals(agent, conversation)
    test.equal(replies.wait.result.exitCode, 137)
    request("final", "terminal/output", { terminalId = id })
    test.equal(replies.final.result.exitStatus.exitCode, 137)
    request("release", "terminal/release", { terminalId = id })
    test.equal(backend.terminals[id], nil)
    request("missing", "terminal/output", { terminalId = id })
    test.not_nil(replies.missing.err)
  end)

  test.it("does not launch a denied client terminal", function()
    local agent, backend = Copilot(), AcpBackend()
    local conversation = Conversation(agent, core.root_project().path)
    local state, approval, response_error = { pending_requests = {}, response = "" }
    backend.respond = function(_, _, _, err) response_error = err; return true end
    backend:handle_client_request(agent, conversation, { id = "create", method = "terminal/create",
      params = { command = "must-not-run", cwd = core.root_project().path } }, state,
      function(_, _, _, meta) approval = meta.request end)
    backend:resolve_approval(agent, conversation, approval, "decline")
    test.equal(response_error, "user denied ACP action")
    test.equal(next(backend.terminals), nil)
  end)

  test.it("does not execute a stale approval after cancellation and a new turn", function()
    local agent, backend = Copilot(), AcpBackend()
    local conversation = Conversation(agent, core.root_project().path)
    local state, approval = { pending_requests = {}, response = "" }
    backend:handle_client_request(agent, conversation, { id = "create", method = "terminal/create",
      params = { command = "must-not-run", cwd = core.root_project().path } }, state,
      function(_, _, _, meta) approval = meta.request end)
    backend:cancel()
    backend:begin_request()
    local success, failure
    backend:resolve_approval(agent, conversation, approval, "accept", function(ok, err)
      success, failure = ok, err
    end)
    test.equal(success, false)
    test.equal(failure, "ACP action is no longer pending")
    test.equal(next(backend.terminals), nil)
  end)

  test.it("creates a session and streams ACP message chunks", function()
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}\n',
      '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"session-1"}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"type":"agent_message_chunk","text":"po"}}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"type":"agent_message_chunk","text":"ng"}}}\n',
      '{"jsonrpc":"2.0","id":3,"result":{}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    agent.collaboration_modes_by_id = {
      implementation = { id = "implementation", label = "Implementation" }
    }
    local conversation = Conversation(agent, "project")
    conversation:add("user", "hello", { autosave = false })
    local backend = AcpBackend()
    local response

    backend:send(agent, conversation, function(ok, _, text, meta)
      if ok and meta and meta.done then response = text end
    end)

    coroutine.yield(0.4)

    test.equal(conversation.acp_session_id, "session-1")
    test.equal(response, "pong")
    test.equal(table.concat(proc.writes):find('"method":"initialize"', 1, true) ~= nil, true)
    test.equal(table.concat(proc.writes):find('"method":"session/prompt"', 1, true) ~= nil, true)
    test.equal(table.concat(proc.writes):find('"prompt":[{', 1, true) ~= nil, true)
    test.equal(table.concat(proc.writes):find('"text":"hello"', 1, true) ~= nil, true)
    test.equal(table.concat(proc.writes):find('"mcpServers":[]', 1, true) ~= nil, true)
  end)

  test.it("streams Copilot ACP content text chunks", function()
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}\n',
      '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"session-1"}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hello"}}}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":" there"}}}}\n',
      '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    local conversation = Conversation(agent, "project")
    conversation:add("user", "hello", { autosave = false })
    local backend = AcpBackend()
    local response

    backend:send(agent, conversation, function(ok, _, text, meta)
      if ok and meta and meta.done then response = text end
    end)

    coroutine.yield(0.4)

    test.equal(response, "hello there")
  end)

  test.it("records ACP token usage updates for context left", function()
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}\n',
      '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"session-1"}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"token_usage_update","tokenUsage":{"modelContextWindow":1000,"total":{"totalTokens":2500},"last":{"inputTokens":120,"outputTokens":30,"totalTokens":150}}}}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"ok"}}}}\n',
      '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    local conversation = Conversation(agent, "project")
    conversation:add("user", "hello", { autosave = false })
    local backend = AcpBackend()
    local usage

    backend:send(agent, conversation, function(ok, _, _, meta)
      if ok and meta and meta.usage then usage = meta.usage end
    end)

    coroutine.yield(0.4)

    test.equal(usage.total_tokens, 150)
    test.equal(usage.cumulative_total_tokens, 2500)
    test.equal(conversation:context_left(), 850)
  end)

  test.it("surfaces Copilot ACP permission tool call details and selected option", function()
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}\n',
      '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"session-1"}}\n',
      '{"jsonrpc":"2.0","id":100,"method":"session/request_permission","params":{"sessionId":"session-1","options":[{"kind":"allow_once","optionId":"allow_once","name":"Allow once"},{"kind":"allow_always","optionId":"allow_always","name":"Always allow"},{"kind":"reject_once","optionId":"reject_once","name":"Deny"}],"toolCall":{"toolCallId":"call-1","locations":[{"path":"external/session-state/session-1/plan.md"}],"kind":"read","title":"Access paths outside trusted directories","rawInput":{"path":"external/session-state/session-1/plan.md"},"status":"pending"}}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"ok"}}}}\n',
      '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    local conversation = Conversation(agent, "project")
    conversation:add("user", "plan this", { autosave = false })
    local backend = AcpBackend()
    local requested

    backend:send(agent, conversation, function(ok, _, _, meta)
      if ok and meta and meta.event == "approval_request" then
        requested = meta.request
        backend:resolve_approval(agent, conversation, requested, "accept")
      end
    end)
    coroutine.yield(0.4)

    test.equal(requested.title, "Access paths outside trusted directories")
    test.equal(requested.body:find("Kind: read", 1, true) ~= nil, true)
    test.equal(requested.body:find("external/session-state/session-1/plan.md", 1, true) ~= nil, true)
    test.equal(#requested.options, 3)
    test.equal(backend.pending_requests[requested.id], nil)
    test.equal(requested.state.pending_requests[requested.id], nil)
    local writes = table.concat(proc.writes)
    test.equal(writes:find('"outcome":{', 1, true) ~= nil, true)
    test.equal(writes:find('"outcome":"selected"', 1, true) ~= nil, true)
    test.equal(writes:find('"optionId":"allow_once"', 1, true) ~= nil, true)
  end)

  test.it("does not finish a turn while a permission request is pending", function()
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}\n',
      '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"session-1"}}\n',
      '{"jsonrpc":"2.0","id":100,"method":"session/request_permission","params":{"sessionId":"session-1","options":[{"kind":"allow_once","optionId":"allow_once","name":"Allow once"},{"kind":"reject_once","optionId":"reject_once","name":"Deny"}],"toolCall":{"toolCallId":"call-1","kind":"execute","title":"Run tests","rawInput":{"command":"make test"},"status":"pending"}}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"done"}}}}\n',
      '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    local conversation = Conversation(agent, "project")
    conversation:add("user", "run tests", { autosave = false })
    local backend = AcpBackend()
    local requested
    local response

    backend:send(agent, conversation, function(ok, _, text, meta)
      if ok and meta and meta.event == "approval_request" then
        requested = meta.request
      elseif ok and meta and meta.done then
        response = text
      end
    end)
    coroutine.yield(0.4)

    test.equal(requested.title, "Run tests")
    test.equal(response, nil)
    test.equal(conversation.status, "waiting for approval")

    backend:resolve_approval(agent, conversation, requested, "accept")
    coroutine.yield(0.4)

    test.equal(response, "done")
    test.equal(conversation.status, "idle")
  end)

  test.it("does not treat same-id permission requests as prompt responses", function()
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}\n',
      '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"session-1"}}\n',
      '{"jsonrpc":"2.0","id":3,"method":"session/request_permission","params":{"sessionId":"session-1","options":[{"kind":"allow_once","optionId":"allow_once","name":"Allow once"},{"kind":"reject_once","optionId":"reject_once","name":"Deny"}],"toolCall":{"toolCallId":"call-1","kind":"edit","title":"Edit file","rawInput":{"path":"test.c"},"status":"pending"}}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"fixed"}}}}\n',
      '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    local conversation = Conversation(agent, "project")
    conversation:add("user", "fix it", { autosave = false })
    local backend = AcpBackend()
    local requested
    local response

    backend:send(agent, conversation, function(ok, _, text, meta)
      if ok and meta and meta.event == "approval_request" then
        requested = meta.request
      elseif ok and meta and meta.done then
        response = text
      end
    end)
    coroutine.yield(0.4)

    test.equal(requested.title, "Edit file")
    test.equal(response, nil)
    test.equal(conversation.status, "waiting for approval")

    backend:resolve_approval(agent, conversation, requested, "accept")
    coroutine.yield(0.4)

    test.equal(response, "fixed")
    test.equal(conversation.status, "idle")
  end)

  test.it("records Copilot ACP thoughts and tool activity in the transcript", function()
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}\n',
      '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"session-1"}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"Planning score display improvements"}}}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"tool_call","toolCallId":"call-1","kind":"read","title":"Viewing project/main.c","rawInput":{"path":"project/main.c"},"status":"pending"}}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call-1","title":"Viewing project/main.c","status":"completed"}}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"tool_call","toolCallId":"exec-1","kind":"execute","title":"Run tests","rawInput":{"command":"make test","justification":"Check the regression."},"status":"pending"}}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"tool_call_update","toolCallId":"exec-1","status":"completed"}}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"done"}}}}\n',
      '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    local conversation = Conversation(agent, "project")
    conversation:add("user", "improve score", { autosave = false })
    local backend = AcpBackend()

    backend:send(agent, conversation, function() end)
    coroutine.yield(0.4)

    local md = conversation:to_markdown()
    test.equal(md:find("## Activity", 1, true), nil)
    test.equal(md:find("**Thinking**: Planning score display improvements", 1, true) ~= nil, true)
    test.ok(md:find("Reason: Check the regression.", 1, true))
    test.ok(md:find("```sh\nmake test\n```", 1, true))
    test.equal(md:find("Viewing project/main.c", 1, true) ~= nil, true)
    test.equal(md:find("`project/main.c`", 1, true) ~= nil, true)
    test.equal(md:find("(completed)", 1, true) ~= nil, true)
  end)

  test.it("hides Copilot ACP thought activity when disabled but keeps tool activity", function()
    config.plugins.assistant.reasoning_activity_messages = false
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}\n',
      '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"session-1"}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"Planning score display improvements"}}}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"tool_call","toolCallId":"call-1","kind":"read","title":"Viewing project/main.c","rawInput":{"path":"project/main.c"},"status":"pending"}}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call-1","title":"Viewing project/main.c","status":"completed"}}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"done"}}}}\n',
      '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    local conversation = Conversation(agent, "project")
    conversation:add("user", "improve score", { autosave = false })
    local backend = AcpBackend()
    local statuses = {}
    local original_set_status = conversation.set_status
    conversation.set_status = function(this, status, options)
      table.insert(statuses, status)
      return original_set_status(this, status, options)
    end

    backend:send(agent, conversation, function() end)
    coroutine.yield(0.4)

    local md = conversation:to_markdown()
    test.equal(md:find("Thinking: Planning score display improvements", 1, true), nil)
    test.equal(md:find("Viewing project/main.c", 1, true) ~= nil, true)
    test.equal(md:find("(completed)", 1, true) ~= nil, true)
    test.equal(table.concat(statuses, ","):find("reasoning", 1, true) ~= nil, true)
  end)

  test.it("records failed Copilot ACP tool update messages", function()
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}\n',
      '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"session-1"}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"tool_call","toolCallId":"call-1","kind":"read","title":"Creating plan.md","rawInput":{"path":"project/plan.md"},"status":"pending"}}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call-1","status":"failed","rawOutput":{"message":"The user rejected this tool call.","code":"rejected"}}}}\n',
      '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    local conversation = Conversation(agent, "project")
    conversation:add("user", "plan", { autosave = false })
    local backend = AcpBackend()

    backend:send(agent, conversation, function() end)
    coroutine.yield(0.4)

    local md = conversation:to_markdown()
    test.equal(md:find("Creating plan.md", 1, true) ~= nil, true)
    test.equal(md:find("(failed)", 1, true) ~= nil, true)
  end)

  test.it("renders Copilot ACP file edit diffs in activity messages", function()
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}\n',
      '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"session-1"}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"tool_call","toolCallId":"call-1","kind":"edit","title":"Editing main.c","rawInput":{"path":"project/main.c"},"status":"pending"}}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call-1","status":"completed","rawOutput":{"detailedContent":"diff --git a/main.c b/main.c\\n--- a/main.c\\n+++ b/main.c\\n@@ -1 +1 @@\\n-old\\n+new"}}}}\n',
      '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    local conversation = Conversation(agent, "project")
    conversation:add("user", "edit", { autosave = false })
    local backend = AcpBackend()

    backend:send(agent, conversation, function() end)
    coroutine.yield(0.4)

    local md = conversation:to_markdown()
    test.equal(md:find("## Activity", 1, true), nil)
    test.equal(md:find("**Editing main.c**:", 1, true) ~= nil, true)
    test.equal(md:find("```diff", 1, true) ~= nil, true)
    test.equal(md:find("diff --git a/main.c b/main.c", 1, true) ~= nil, true)
    test.equal(md:find("+new", 1, true) ~= nil, true)
  end)

  test.it("lists models from ACP session config options", function()
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"agentCapabilities":{}}}\n',
      '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"session-1","configOptions":[{"id":"model","type":"select","category":"model","currentValue":"b","options":[{"name":"Model B","value":"b"},{"name":"Model A","value":"a"}]}]}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    local backend = AcpBackend()
    local models

    backend:list_models(agent, function(ok, _, result)
      if ok then models = result end
    end)
    coroutine.yield(0.4)

    test.same(models, { "Model A", "Model B" })
    test.same(agent.acp_model_options["Model A"], {
      config_id = "model",
      value = "a"
    })
    test.equal(table.concat(proc.writes):find('"mcpServers":[]', 1, true) ~= nil, true)
  end)

  test.it("reports ACP error data with invalid params", function()
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"agentCapabilities":{}}}\n',
      '{"jsonrpc":"2.0","id":2,"error":{"code":-32602,"message":"Invalid params","data":{"expected":"array","path":"mcpServers"}}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    local backend = AcpBackend()
    local errmsg

    backend:list_models(agent, function(ok, err)
      if not ok then errmsg = err end
    end)
    coroutine.yield(0.4)

    test.equal(errmsg:find("Invalid params", 1, true) ~= nil, true)
    test.equal(errmsg:find("mcpServers", 1, true) ~= nil, true)
  end)

  test.it("sets selected ACP model before sending a prompt", function()
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"agentCapabilities":{}}}\n',
      '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"session-1","configOptions":[{"id":"model","type":"select","category":"model","currentValue":"a","options":[{"name":"Model B","value":"b"},{"name":"Model A","value":"a"}]}]}}\n',
      '{"jsonrpc":"2.0","id":3,"result":{"configOptions":[]}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"type":"agent_message_chunk","text":"ok"}}}\n',
      '{"jsonrpc":"2.0","id":4,"result":{}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    agent.model = "Model B"
    local conversation = Conversation(agent, "project")
    conversation:add("user", "hello", { autosave = false })
    local backend = AcpBackend()

    backend:send(agent, conversation, function() end)
    coroutine.yield(0.4)

    local writes = table.concat(proc.writes)
    test.equal(writes:find('"method":"session/set_config_option"', 1, true) ~= nil, true)
    test.equal(writes:find('"configId":"model"', 1, true) ~= nil, true)
    test.equal(writes:find('"value":"b"', 1, true) ~= nil, true)
  end)

  for _, model_name in ipairs({ "auto", "Auto" }) do
    test.it("waits for " .. model_name .. " model options before configuring reasoning", function()
      config.plugins.assistant.reasoning_effort = "low"
      local models = { id = "model", type = "select", category = "model", currentValue = "other",
        options = { { name = "Auto", value = "auto" }, { name = "Other", value = "other" } } }
      local reasoning = { id = "thinking", type = "select", category = "thought_level", currentValue = "low",
        options = { { name = "Low", value = "low" } } }
      local selected = { id = "model", type = "select", category = "model", currentValue = "auto", options = models.options }
      local proc = fake_proc({
        jsonutil.encode({ id = 1, result = { protocolVersion = 1, agentCapabilities = {} } }) .. "\n",
        jsonutil.encode({ id = 2, result = { sessionId = "auto-session", configOptions = { models, reasoning } } }) .. "\n",
        jsonutil.encode({ id = 3, result = { configOptions = { selected } } }) .. "\n",
        '{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"text":"ok"}}}}\n',
        '{"id":4,"result":{"stopReason":"end_turn"}}\n'
      })
      install_process(proc)
      local agent, backend = Copilot(), AcpBackend()
      agent.model = model_name
      agent.reasoning_effort, agent.reasoning_effort_inherited = "low", true
      local conversation = Conversation(agent, "project")
      conversation:add("user", "hello", { autosave = false })
      local done
      backend:send(agent, conversation, function(ok, _, _, meta) if meta and meta.done then done = ok end end)
      coroutine.yield(0.4)
      local writes = table.concat(proc.writes)
      test.ok(writes:find('"configId":"model"', 1, true))
      test.ok(writes:find('"value":"auto"', 1, true))
      test.equal(writes:find('"configId":"thinking"', 1, true), nil)
      test.equal(agent:display_reasoning_effort(), nil)
      test.equal(done, true)
      backend:close()
    end)
  end

  test.it("uses the provider reasoning default for Auto instead of inherited effort", function()
    local models = { id = "model", type = "select", category = "model", currentValue = "auto",
      options = { { name = "Auto", value = "auto" } } }
    local reasoning = { id = "thinking", type = "select", category = "thought_level", currentValue = "medium",
      options = { { name = "Low", value = "low" }, { name = "Medium", value = "medium" } } }
    local proc = fake_proc({
      jsonutil.encode({ id = 1, result = { agentCapabilities = {} } }) .. "\n",
      jsonutil.encode({ id = 2, result = { sessionId = "auto-session", configOptions = { models, reasoning } } }) .. "\n",
      jsonutil.encode({ id = 3, result = { configOptions = { models, reasoning } } }) .. "\n",
      '{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"text":"ok"}}}}\n',
      '{"id":4,"result":{"stopReason":"end_turn"}}\n'
    })
    install_process(proc)
    local agent, backend = Copilot(), AcpBackend()
    agent.model, agent.reasoning_effort, agent.reasoning_effort_inherited = "Auto", "low", true
    local conversation = Conversation(agent, "project")
    conversation:add("user", "hello", { autosave = false })
    backend:send(agent, conversation, function() end)
    coroutine.yield(0.4)
    test.equal(table.concat(proc.writes):find('"configId":"thinking"', 1, true), nil)
    test.equal(agent:display_reasoning_effort(), "medium")
    test.equal(conversation.reasoning_effort, "medium")
    backend:close()
  end)

  test.it("sets ACP thought level before sending a prompt", function()
    config.plugins.assistant.reasoning_effort = "low"
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"agentCapabilities":{}}}\n',
      '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"session-1","configOptions":[{"id":"thinking","type":"select","category":"thought_level","currentValue":"medium","options":[{"name":"None","value":"none"},{"name":"Low","value":"low"},{"name":"Medium","value":"medium"},{"name":"High","value":"high"}]}]}}\n',
      '{"jsonrpc":"2.0","id":3,"result":{"configOptions":[]}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"type":"agent_message_chunk","text":"ok"}}}\n',
      '{"jsonrpc":"2.0","id":4,"result":{}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    local conversation = Conversation(agent, "project")
    conversation:add("user", "hello", { autosave = false })
    local backend = AcpBackend()

    backend:send(agent, conversation, function() end)
    coroutine.yield(0.4)

    local writes = table.concat(proc.writes)
    test.equal(writes:find('"method":"session/set_config_option"', 1, true) ~= nil, true)
    test.equal(writes:find('"configId":"thinking"', 1, true) ~= nil, true)
    test.equal(writes:find('"value":"low"', 1, true) ~= nil, true)
    test.equal(writes:find('"method":"session/prompt"', 1, true) ~= nil, true)
  end)

  test.it("does not set ACP thought level when value or option is invalid", function()
    config.plugins.assistant.reasoning_effort = "invalid"
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"agentCapabilities":{}}}\n',
      '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"session-1","configOptions":[{"id":"thinking","type":"select","category":"thought_level","currentValue":"medium","options":[{"name":"None","value":"none"},{"name":"Low","value":"low"}]}]}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"type":"agent_message_chunk","text":"ok"}}}\n',
      '{"jsonrpc":"2.0","id":3,"result":{}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    local conversation = Conversation(agent, "project")
    conversation:add("user", "hello", { autosave = false })
    local backend = AcpBackend()

    backend:send(agent, conversation, function() end)
    coroutine.yield(0.4)

    local writes = table.concat(proc.writes)
    test.equal(writes:find('"configId":"thinking"', 1, true), nil)
    test.equal(writes:find('"method":"session/prompt"', 1, true) ~= nil, true)
  end)

  test.it("syncs ACP model and mode config updates into the conversation", function()
    local agent_mode = "https://agentclientprotocol.com/protocol/session-modes#agent"
    local plan_mode = "https://agentclientprotocol.com/protocol/session-modes#plan"
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"agentCapabilities":{}}}\n',
      '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"session-1","configOptions":[{"id":"model","type":"select","category":"model","currentValue":"gpt-5.4","options":[{"name":"Auto","value":"auto"},{"name":"GPT-5.4","value":"gpt-5.4"}]}]}}\n',
      '{"jsonrpc":"2.0","id":3,"result":{}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"config_option_update","configOptions":[{"id":"model","type":"select","category":"model","currentValue":"auto","options":[{"name":"Auto","value":"auto"},{"name":"GPT-5.4","value":"gpt-5.4"}]},{"id":"mode","type":"select","category":"mode","currentValue":"' .. plan_mode .. '","options":[{"name":"Agent","value":"' .. agent_mode .. '"},{"name":"Plan","value":"' .. plan_mode .. '"}]}]}}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"ok"}}}}\n',
      '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    agent.model = "Auto"
    local conversation = Conversation(agent, "project")
    conversation:add("user", "hello", { autosave = false })
    local backend = AcpBackend()
    local saw_config_update = false

    backend:send(agent, conversation, function(ok, _, _, meta)
      if ok and meta and meta.event == "config_update" then
        saw_config_update = true
      end
    end)
    coroutine.yield(0.4)

    test.equal(saw_config_update, true)
    test.equal(agent.model, "Auto")
    test.equal(conversation.collaboration_mode, plan_mode)
    test.equal(#agent.collaboration_modes, 2)
    local writes = table.concat(proc.writes)
    test.equal(writes:find('"method":"session/set_config_option"', 1, true) ~= nil, true)
    test.equal(writes:find('"value":"auto"', 1, true) ~= nil, true)
  end)

  test.it("adds an authentication recovery hint to ACP authentication errors", function()
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"agentCapabilities":{},"authMethods":[{"name":"Login","_meta":{"terminal-auth":{"command":"copilot","args":["login"]}}}]}}\n',
      '{"jsonrpc":"2.0","id":2,"error":{"code":-32001,"message":"Authentication required"}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    local conversation = Conversation(agent, "project")
    conversation:add("user", "hello", { autosave = false })
    local backend = AcpBackend()
    local errmsg

    backend:send(agent, conversation, function(ok, err)
      if not ok then errmsg = err end
    end)
    coroutine.yield(0.4)

    test.equal(errmsg, "Authentication required. Run `copilot login`.")
    local md = conversation:to_markdown()
    test.equal(md:find("## Activity", 1, true), nil)
    test.equal(md:find("Run `copilot login`.", 1, true) ~= nil, true)
  end)

  test.it("loads a persisted ACP session and ignores replayed history", function()
    local proc = fake_proc({
      '{"id":1,"result":{"agentCapabilities":{"loadSession":true}}}\n',
      '{"method":"session/update","params":{"sessionId":"saved-session","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"old answer"}}}}\n',
      '{"id":2,"result":{}}\n',
      '{"method":"session/update","params":{"sessionId":"saved-session","update":{"sessionUpdate":"config_option_update","configOptions":[{"id":"reasoning","type":"select","category":"thought_level","options":[{"value":"high","name":"High"}]}]}}}\n',
      '{"method":"session/update","params":{"sessionId":"saved-session","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"new answer"}}}}\n',
      '{"id":3,"result":{"stopReason":"end_turn"}}\n'
    })
    install_process(proc)
    local agent, backend = Copilot(), AcpBackend()
    agent.reasoning_effort = "none"
    local conversation = Conversation(agent, "project")
    conversation.acp_session_id = "saved-session"
    conversation:add("user", "continue", { autosave = false })
    local response
    backend:send(agent, conversation, function(ok, _, text, meta)
      if ok and meta and meta.done then response = text end
    end)
    coroutine.yield(0.4)
    test.equal(response, "new answer")
    test.not_nil(agent.acp_reasoning_options)
    test.not_nil(agent.acp_reasoning_options.high)
    local writes = table.concat(proc.writes)
    test.ok(writes:find('"method":"session/load"', 1, true))
    test.equal(writes:find('"method":"session/new"', 1, true), nil)
    backend:close()
  end)

  test.it("initializes again when replacing a stopped transport", function()
    local proc = fake_proc({
      '{"id":1,"result":{"agentCapabilities":{}}}\n',
      '{"id":2,"result":{"sessionId":"new-session"}}\n',
      '{"method":"session/update","params":{"sessionId":"new-session","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"ready"}}}}\n',
      '{"id":3,"result":{"stopReason":"end_turn"}}\n'
    })
    install_process(proc)
    local agent, backend = Copilot(), AcpBackend()
    backend.transport = { is_running = function() return false end }
    backend.initialized = true
    backend.server_capabilities = { loadSession = true }
    local response
    backend:send(agent, Conversation(agent, "project"), function(ok, _, text, meta)
      if ok and meta and meta.done then response = text end
    end)
    coroutine.yield(0.4)
    test.equal(response, "ready")
    test.ok(table.concat(proc.writes):find('"method":"initialize"', 1, true))
    backend:close()
  end)

  test.it("creates a fresh ACP session when a persisted session is missing after restart", function()
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"agentCapabilities":{"loadSession":true}}}\n',
      '{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"Session stale-session not found"}}\n',
      '{"jsonrpc":"2.0","id":3,"result":{"sessionId":"session-2"}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session-2","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"continued"}}}}\n',
      '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    local conversation = Conversation(agent, "project")
    conversation.acp_session_id = "stale-session"
    conversation:add("user", "continue", { autosave = false })
    local backend = AcpBackend()
    local response

    backend:send(agent, conversation, function(ok, _, text, meta)
      if ok and meta and meta.done then response = text end
    end)
    coroutine.yield(0.4)

    local writes = table.concat(proc.writes)
    test.equal(response, "continued")
    test.equal(conversation.acp_session_id, "session-2")
    test.equal(conversation:to_markdown():find("Previous ACP session was not found", 1, true) ~= nil, true)
    test.equal(writes:find('"sessionId":"stale-session"', 1, true) ~= nil, true)
    test.equal(writes:find('"method":"session/new"', 1, true) ~= nil, true)
    test.equal(writes:find('"sessionId":"session-2"', 1, true) ~= nil, true)
  end)

  test.it("sends session mode when the ACP server advertises modes", function()
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"capabilities":{"sessionModes":[{"id":"plan","label":"Plan"}]}}}\n',
      '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"session-1"}}\n',
      '{"jsonrpc":"2.0","id":3,"result":{}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"update":{"type":"agent_message_chunk","text":"ok"}}}\n',
      '{"jsonrpc":"2.0","id":4,"result":{}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    local conversation = Conversation(agent, "project")
    conversation.collaboration_mode = "plan"
    conversation:add("user", "plan this", { autosave = false })
    local backend = AcpBackend()

    backend:send(agent, conversation, function() end)
    coroutine.yield(0.4)

    local writes = table.concat(proc.writes)
    test.equal(writes:find('"method":"session/set_mode"', 1, true) ~= nil, true)
    test.equal(writes:find('"modeId":"plan"', 1, true) ~= nil, true)
  end)

  test.it("maps generic implementation mode to advertised ACP agent mode", function()
    local agent_mode = "https://agentclientprotocol.com/protocol/session-modes#agent"
    local plan_mode = "https://agentclientprotocol.com/protocol/session-modes#plan"
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"agentCapabilities":{"sessionModes":["' .. agent_mode .. '","' .. plan_mode .. '"]}}}\n',
      '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"session-1"}}\n',
      '{"jsonrpc":"2.0","id":3,"result":{}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"update":{"type":"agent_message_chunk","text":"ok"}}}\n',
      '{"jsonrpc":"2.0","id":4,"result":{}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    local conversation = Conversation(agent, "project")
    conversation.collaboration_mode = "implementation"
    conversation:add("user", "hello", { autosave = false })
    local backend = AcpBackend()

    backend:send(agent, conversation, function() end)
    coroutine.yield(0.4)

    local writes = table.concat(proc.writes)
    test.equal(writes:find('"method":"session/set_mode"', 1, true) ~= nil, true)
    test.equal(writes:find('"modeId":"' .. agent_mode .. '"', 1, true) ~= nil, true)
  end)

  test.it("denies mutating ACP filesystem requests in plan mode", function()
    local proc = fake_proc({
      '{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}\n',
      '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"session-1"}}\n',
      '{"jsonrpc":"2.0","id":"server-write","method":"fs/writeTextFile","params":{"path":"denied.txt","content":"no"}}\n',
      '{"jsonrpc":"2.0","method":"session/update","params":{"update":{"type":"agent_message_chunk","text":"ok"}}}\n',
      '{"jsonrpc":"2.0","id":3,"result":{}}\n'
    })
    install_process(proc)

    local agent = Copilot()
    local conversation = Conversation(agent, "project")
    conversation.collaboration_mode = "plan"
    conversation:add("user", "inspect only", { autosave = false })
    local backend = AcpBackend()

    backend:send(agent, conversation, function() end)
    coroutine.yield(0.4)

    local writes = table.concat(proc.writes)
    test.equal(writes:find('"id":"server-write"', 1, true) ~= nil, true)
    test.equal(writes:find('filesystem writes are denied in Plan mode', 1, true) ~= nil, true)
  end)
end)
