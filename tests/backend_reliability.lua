local test = require "core.test"
dofile("tests/helper.inc")
local common = require "core.common"
local config = require "core.config"
local http = require "core.http"
local json = require "core.json"
local Conversation = require "plugins.assistant.conversation"
local Ollama = require "plugins.assistant.agent.ollama"
local OpenAI = require "plugins.assistant.agent.openai"
local Anthropic = require "plugins.assistant.agent.anthropic"
local HttpBackend = require "plugins.assistant.backend.http"
local AnthropicBackend = require "plugins.assistant.backend.anthropic"
local tools = require "plugins.assistant.tools"
local permission = require "plugins.assistant.permission"

local function event(kind, data)
  return (kind and ("event: " .. kind .. "\n") or "")
    .. "data: " .. json.encode(data) .. "\n\n"
end

test.describe("backend reliability", function()
  local old_config, old_request, old_post, root
  local old_add_thread, old_add_background_thread
  test.before_each(function()
    old_add_thread, old_add_background_thread = core.add_thread, core.add_background_thread
    old_config, old_request, old_post = config.plugins.assistant, http.request, http.post
    config.plugins.assistant = common.merge({}, old_config)
    config.plugins.assistant.fetch_model_metadata = false
    config.plugins.assistant.log_raw_messages = false
    config.plugins.assistant.reasoning_activity_messages = true
    config.plugins.assistant.request_timeout_ms = 123000
    root = assistant_test_temp_path("backend-reliability")
    common.mkdirp(root)
  end)
  test.after_each(function()
    core.add_thread, core.add_background_thread = old_add_thread, old_add_background_thread
    config.plugins.assistant, http.request, http.post = old_config, old_request, old_post
    common.rm(root, true)
  end)

  for _, provider in ipairs {
    { name = "HTTP", agent = Ollama, backend = HttpBackend },
    { name = "Anthropic", agent = Anthropic, backend = AnthropicBackend }
  } do
    for _, scenario in ipairs {
      { name = "polling", tool = "exec_status", repetitions = 6, read_only = true },
      { name = "retry after failure", tool = "read", repetitions = 2, read_only = true, fail_first = true },
      { name = "approved writes", tool = "write", repetitions = 2, read_only = false },
      { name = "Autopilot writes", tool = "write", repetitions = 2, read_only = false, autopilot = true },
      { name = "revoked Autopilot", tool = "write", repetitions = 2, read_only = false, autopilot = true, revoke = true }
    } do
      test.it(provider.name .. " executes explicit identical calls for " .. scenario.name, function()
        core.add_thread = function(fn) fn(); return "test-thread" end
        core.add_background_thread = core.add_thread
        local requests, executions, approvals, response, final_payload = 0, 0, 0, nil, nil
        local args = scenario.tool == "exec_status" and { session_id = 7 } or { path = "sample.txt" }
        local agent = provider.agent { stream = false }
        agent:register_tool(scenario.tool, {
          params = scenario.tool == "exec_status" and { { name = "session_id", type = "integer" } }
            or { { name = "path", type = "string" } },
          read_only = scenario.read_only,
          callback = function()
            executions = executions + 1
            if scenario.fail_first and executions == 1 then return false, "Temporary failure" end
            return true, "fresh result " .. executions
          end
        })
        http.post = function(_, _, _, options)
          requests = requests + 1
          local payload = json.decode(options.body)
          test.ok(payload.tools and #payload.tools > 0, "Tools must stay available throughout the turn")
          local result
          if requests <= scenario.repetitions then
            result = provider.name == "HTTP" and { choices = { { message = { role = "assistant", tool_calls = {
              { id = "explicit-" .. requests, type = "function", ["function"] = {
                name = scenario.tool, arguments = json.encode(args) } }
            } } } } } or { stop_reason = "tool_use", content = {
              { type = "tool_use", id = "explicit-" .. requests, name = scenario.tool, input = args }
            } }
          else
            final_payload = options.body
            result = provider.name == "HTTP" and { choices = { { message = { role = "assistant", content = "Finished" } } } }
              or { stop_reason = "end_turn", content = { { type = "text", text = "Finished" } } }
          end
          options.on_done(true, nil, result, { status = 200 })
        end
        local conversation, backend = Conversation(agent, root), provider.backend()
        if scenario.autopilot then permission.grant_autopilot(conversation, agent) end
        backend:send(agent, conversation, function(ok, err, text, meta)
          test.equal(ok, true, err)
          if scenario.revoke and meta and meta.event == "tool_batch_complete" then
            permission.revoke_autopilot(conversation)
          end
          if meta and meta.event == "tool_call_request" then
            approvals = approvals + 1
            backend:resolve_tool_call(agent, conversation, meta.request, "allow", function() end)
          elseif meta and meta.done then response = text end
        end)
        test.equal(executions, scenario.repetitions)
        test.equal(requests, scenario.repetitions + 1)
        test.equal(approvals, scenario.revoke and 1 or (scenario.read_only or scenario.autopilot) and 0 or scenario.repetitions)
        test.ok(final_payload:find("fresh result " .. scenario.repetitions, 1, true))
        test.equal(response, "Finished")
        test.equal(backend.active, false)
      end)
    end

    test.it(provider.name .. " preserves deltas equal to or starting with previous text", function()
      http.request = function(_, _, options)
        options.on_header({ status = 200 })
        for _, text in ipairs { "a", "a", "aa" } do
          options.on_chunk(provider.name == "HTTP"
            and event(nil, { choices = { { delta = { content = text } } } })
            or event("content_block_delta", { index = 0, delta = { type = "text_delta", text = text } }))
        end
        options.on_chunk(provider.name == "HTTP"
          and event(nil, { choices = { { delta = {}, finish_reason = "stop" } } })
          or event("message_stop", {}))
        options.on_done(true, nil, nil, { status = 200 })
      end
      local agent = provider.agent { stream = true }
      local response
      provider.backend():send(agent, Conversation(agent, root), function(ok, _, text, meta)
        if ok and meta and meta.done then response = text end
      end)
      test.equal(response, "aaaa")
    end)

    test.it(provider.name .. " ignores cancelled response callbacks after a new send", function()
      local requests = {}
      http.post = function(_, _, _, options) table.insert(requests, options) end
      local agent = provider.agent { stream = false }
      local conversation, backend = Conversation(agent, root), provider.backend()
      local stale_callbacks = 0
      backend:send(agent, conversation, function() stale_callbacks = stale_callbacks + 1 end)
      backend:cancel()
      backend:send(agent, conversation, function() end)
      test.equal(requests[1].is_cancelled(), true)
      test.equal(requests[2].is_cancelled(), false)
      requests[1].on_done(true, nil, {}, { status = 200 })
      test.equal(stale_callbacks, 0)
      test.equal(agent:loading(), true)
      test.equal(backend.active, true)
      test.equal(conversation.status, "running")
      requests[2].on_done(true, nil, {}, { status = 200 })
      test.equal(agent:loading(), false)
    end)

    test.it(provider.name .. " does not finish before HTTP stream completion", function()
      local request
      http.request = function(_, _, options) request = options end
      local agent, backend = provider.agent { stream = true }, provider.backend()
      backend:send(agent, Conversation(agent, root), function() end)
      request.on_header({ status = 200 })
      request.on_chunk(provider.name == "HTTP"
        and event(nil, { choices = { { delta = {}, finish_reason = "stop" } } })
        or event("message_stop", {}))
      test.equal(backend.active, true)
      request.on_done(true, nil, nil, { status = 200 })
      test.equal(backend.active, false)
    end)

    test.it(provider.name .. " keeps model listing from replacing an active turn", function()
      local request
      http.post = function(_, _, _, options) request = options end
      local agent, backend = provider.agent { stream = false }, provider.backend()
      backend:send(agent, Conversation(agent, root), function() end)
      local id = backend.request_id
      local rejected
      backend:list_models(agent, function(ok) rejected = not ok end)
      test.equal(rejected, true)
      test.equal(backend.request_id, id)
      test.equal(backend.active, true)
      request.on_done(true, nil, {}, { status = 200 })
    end)

    test.it(provider.name .. " remains active while a streamed tool waits for approval", function()
      http.request = function(_, _, options)
        options.on_header({ status = 200 })
        if provider.name == "HTTP" then
          options.on_chunk(event(nil, { choices = { { delta = { tool_calls = { {
            index = 0, id = "modify-1", type = "function",
            ["function"] = { name = "modify", arguments = "{}" }
          } } }, finish_reason = "tool_calls" } } }))
        else
          options.on_chunk(event("content_block_start", {
            index = 0, content_block = { type = "tool_use", id = "modify-1", name = "modify" }
          }))
          options.on_chunk(event("content_block_delta", { index = 0, delta = { type = "input_json_delta", partial_json = "{}" } }))
          options.on_chunk(event("content_block_stop", { index = 0 }))
          options.on_chunk(event("message_stop", {}))
        end
        options.on_done(true, nil, nil, { status = 200 })
      end
      local agent, backend = provider.agent { stream = true }, provider.backend()
      agent:register_tool("modify", { read_only = false, params = {}, callback = function() error("not approved") end })
      local requested
      backend:send(agent, Conversation(agent, root), function(ok, _, _, meta)
        if ok and meta and meta.event == "tool_call_request" then requested = true end
      end)
      test.equal(requested, true)
      test.equal(backend.active, true)
      backend:cancel()
    end)

    test.it(provider.name .. " times out compaction and rejects truncated summaries", function()
      http.post = function(_, _, _, options)
        test.equal(options.timeout, 123)
        options.on_done(true, nil, provider.name == "HTTP"
          and { choices = { { message = { content = "partial" }, finish_reason = "length" } } }
          or { content = { { type = "text", text = "partial" } }, stop_reason = "max_tokens" },
          { status = 200 })
      end
      local agent = provider.agent { stream = false }
      local conversation = Conversation(agent, root)
      local messages = #conversation.messages
      local failed
      provider.backend():local_compact(agent, conversation, function(ok) failed = not ok end)
      test.equal(failed, true)
      test.equal(#conversation.messages, messages)
    end)

    test.it(provider.name .. " allows new plan work after an older completed plan", function()
      local requests, executed, response = 0, 0
      http.post = function(_, _, _, options)
        requests = requests + 1
        local result
        if requests == 1 then
          result = provider.name == "HTTP" and {
            choices = { { message = { tool_calls = { {
              id = "lookup-1", type = "function",
              ["function"] = { name = "lookup", arguments = "{}" }
            } } } } }
          } or { content = { { type = "tool_use", id = "lookup-1", name = "lookup", input = {} } } }
        else
          result = provider.name == "HTTP"
            and { choices = { { message = { content = "new plan needs more research" } } } }
            or { content = { { type = "text", text = "new plan needs more research" } } }
        end
        options.on_done(true, nil, result, { status = 200 })
      end
      local agent = provider.agent { stream = false }
      agent:register_tool("lookup", { read_only = true, params = {}, callback = function()
        executed = executed + 1
        return "inspected"
      end })
      local conversation = Conversation(agent, root)
      conversation.collaboration_mode = "plan"
      conversation:add("assistant", "<proposed_plan>\nOld plan\n</proposed_plan>", { autosave = false })
      conversation:add("user", "Investigate a different approach", { autosave = false })
      provider.backend():send(agent, conversation, function(ok, _, text, meta)
        if ok and meta and meta.done then response = text end
      end)
      coroutine.yield(0.1)
      test.equal(executed, 1)
      test.equal(requests, 2)
      test.equal(response, "new plan needs more research")
    end)
  end

  test.it("preserves answer and reasoning text arriving in the same chunk", function()
    local agent = Ollama()
    local text, _, _, _, meta = agent:parse_stream_event(json.encode {
      choices = { { delta = { content = "answer", reasoning_content = "thinking" } } }
    })
    test.equal(text, "answer")
    test.equal(meta.text, "thinking")
  end)

  test.it("uses authoritative Responses tool arguments from output_item.done", function()
    local delta = OpenAI():parse_stream_tool_call_deltas(json.encode {
      type = "response.output_item.done", output_index = 2,
      item = { type = "function_call", id = "fc-1", call_id = "call-1", name = "read", arguments = '{"path":"ok"}' }
    })
    test.equal(delta[1].final_arguments, '{"path":"ok"}')
    test.equal(delta[1].arguments, nil)
  end)

  test.it("retains Anthropic input and cache usage across output-only updates", function()
    http.request = function(_, _, options)
      options.on_header({ status = 200 })
      options.on_chunk(event("message_start", { message = { usage = {
        input_tokens = 10, cache_read_input_tokens = 5, output_tokens = 0
      } } }))
      options.on_chunk(event("message_delta", { delta = { stop_reason = "end_turn" }, usage = { output_tokens = 3 } }))
      options.on_chunk(event("message_stop", {}))
      options.on_done(true, nil, nil, { status = 200 })
    end
    local agent = Anthropic { stream = true }
    local usage
    AnthropicBackend():send(agent, Conversation(agent, root), function(ok, _, _, meta)
      if ok and meta and meta.done then usage = meta.usage end
    end)
    test.equal(usage.input_tokens, 10)
    test.equal(usage.output_tokens, 3)
    test.equal(usage.total_tokens, 18)
  end)

  test.it("does not execute Anthropic tool calls stopped by an output limit", function()
    local agent = Anthropic { stream = true }
    local executed = false
    agent:register_tool("lookup", { read_only = true, params = {}, callback = function() executed = true end })
    http.request = function(_, _, options)
      options.on_header({ status = 200 })
      options.on_chunk(event("content_block_start", {
        index = 0, content_block = { type = "tool_use", name = "lookup", id = "lookup-1" }
      }))
      options.on_chunk(event("content_block_delta", { index = 0, delta = { type = "input_json_delta", partial_json = "{}" } }))
      options.on_chunk(event("content_block_stop", { index = 0 }))
      options.on_chunk(event("message_delta", { delta = { stop_reason = "max_tokens" } }))
      options.on_chunk(event("message_stop", {}))
      options.on_done(true, nil, nil, { status = 200 })
    end
    local err
    AnthropicBackend():send(agent, Conversation(agent, root), function(ok, message) if not ok then err = message end end)
    test.ok(err:find("max_tokens", 1, true))
    test.equal(executed, false)
  end)

  for _, streaming in ipairs { false, true } do
    test.it("rejects failed Responses output with streaming " .. tostring(streaming), function()
      local result = { status = "failed", error = { message = "provider failure" } }
      http.post = function(_, _, _, options) options.on_done(true, nil, result, { status = 200 }) end
      http.request = function(_, _, options)
        options.on_header({ status = 200 })
        options.on_chunk(event(nil, { type = "response.failed", response = result }))
        options.on_done(true, nil, nil, { status = 200 })
      end
      local agent = OpenAI { stream = streaming }
      local failed, message
      HttpBackend():send(agent, Conversation(agent, root), function(ok, err)
        if not ok then failed, message = true, err end
      end)
      test.equal(failed, true)
      test.ok(message:find("provider failure", 1, true))
    end)
  end

  for _, provider in ipairs {
    { agent = OpenAI, backend = HttpBackend, chunk = event(nil, { type = "response.output_text.delta", delta = "partial" }) },
    { agent = Anthropic, backend = AnthropicBackend, chunk = event("content_block_delta", {
      delta = { type = "text_delta", text = "partial" }
    }) }
  } do
    test.it("reports a disconnected " .. provider.agent().name .. " stream", function()
      http.request = function(_, _, options)
        options.on_header({ status = 200 })
        options.on_chunk(provider.chunk)
        options.on_done(true, nil, nil, { status = 200 })
      end
      local agent = provider.agent { stream = true }
      local failure
      provider.backend():send(agent, Conversation(agent, root), function(ok, err)
        if not ok then failure = err end
      end)
      test.not_nil(failure)
      test.ok(failure:find("stream ended", 1, true))
    end)
  end

  test.it("requires approval for process mutations while allowing status polling", function()
    local agent = tools.register_agent_tools(Ollama())
    for _, name in ipairs { "write_stdin", "send_eof", "interrupt_exec", "close_exec" } do
      test.equal(agent:tool_requires_approval { name = name, arguments = { session_id = 1 } }, true)
    end
    test.equal(agent:tool_requires_approval { name = "exec_status", arguments = { session_id = 1 } }, false)
  end)

  test.it("instructs implementation models to act after progress updates", function()
    local agent = Ollama { model = "kimi-k3:cloud" }
    local instructions = agent:get_mode_instructions { collaboration_mode = "implementation" }
    test.ok(instructions:find("call the appropriate tool in the same turn", 1, true))
    test.ok(instructions:find("Do not require the user to say `continue`", 1, true))
  end)

  test.it("keeps tool results as data instead of asking for a premature answer", function()
    local agent = Ollama { model = "kimi-k3:cloud" }
    local message = agent:tool_result_provider_message({ name = "read", id = "read-1" }, "file contents", { compact = false })
    test.equal(message.role, "tool")
    test.equal(message.content, "Tool `read` result:\nfile contents")
  end)

  test.it("assigns distinct IDs to streamed calls without provider IDs", function()
    local requests, executed, second_body = 0, 0
    http.request = function(_, _, options)
      requests = requests + 1
      options.on_header({ status = 200 })
      if requests == 1 then
        options.on_chunk(event(nil, { choices = { { delta = { tool_calls = {
          { index = 0, ["function"] = { name = "lookup_one", arguments = "{}" } },
          { index = 1, ["function"] = { name = "lookup_two", arguments = "{}" } }
        } }, finish_reason = "tool_calls" } } }))
      else
        second_body = json.decode(options.body)
        options.on_chunk(event(nil, { choices = { { delta = { content = "done" }, finish_reason = "stop" } } }))
      end
      options.on_done(true, nil, nil, { status = 200 })
    end
    local agent = Ollama { stream = true }
    for _, name in ipairs { "lookup_one", "lookup_two" } do
      agent:register_tool(name, { read_only = true, params = {}, callback = function()
        executed = executed + 1
        return "inspected"
      end })
    end
    local response
    HttpBackend():send(agent, Conversation(agent, root), function(ok, _, text, meta)
      if ok and meta and meta.done then response = text end
    end)
    coroutine.yield(0.1)
    test.equal(executed, 2)
    test.equal(response, "done")
    local ids = {}
    for _, message in ipairs(second_body.messages) do
      for _, call in ipairs(message.tool_calls or {}) do ids[call.id] = true end
      if message.role == "tool" then test.equal(ids[message.tool_call_id], true) end
    end
    test.equal(ids.call_stream_0, true)
    test.equal(ids.call_stream_1, true)
  end)
end)
