local test = require "core.test"
dofile("tests/helper.inc")
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local http = require "core.http"
local json = require "core.json"
local Conversation = require "plugins.assistant.conversation"
local Ollama = require "plugins.assistant.agent.ollama"
local Anthropic = require "plugins.assistant.agent.anthropic"
local HttpBackend = require "plugins.assistant.backend.http"
local AnthropicBackend = require "plugins.assistant.backend.anthropic"
local PromptView = require "plugins.assistant.promptview"

local function sse(kind, value)
  return (kind and "event: " .. kind .. "\n" or "") .. "data: " .. json.encode(value) .. "\n\n"
end

test.describe("mid-task automatic compaction", function()
  local old, root, views
  test.before_each(function()
    old = { config = config.plugins.assistant, post = http.post, request = http.request,
      thread = core.add_thread, background = core.add_background_thread, active = core.active_view }
    config.plugins.assistant = common.merge({}, old.config)
    config.plugins.assistant.fetch_model_metadata = false
    config.plugins.assistant.generate_conversation_titles = false
    config.plugins.assistant.log_raw_messages = false
    config.plugins.assistant.auto_compact = true
    config.plugins.assistant.auto_compact_threshold = 0.85
    config.plugins.assistant.auto_compact_min_new_messages = 0
    config.plugins.assistant.auto_compact_max_input_tokens = 1
    core.add_thread = function(fn) fn(); return "synthetic-thread" end
    core.add_background_thread = core.add_thread
    root, views = assistant_test_temp_path("midtask-checkpoint"), {}
    common.mkdirp(root)
  end)
  test.after_each(function()
    for _, view in ipairs(views) do view:try_close(function() end) end
    config.plugins.assistant, http.post, http.request = old.config, old.post, old.request
    core.add_thread, core.add_background_thread = old.thread, old.background
    core.set_active_view(old.active)
    common.rm(root, true)
  end)

  for _, provider in ipairs({
    { name = "HTTP", agent = Ollama, backend = HttpBackend },
    { name = "Anthropic", agent = Anthropic, backend = AnthropicBackend }
  }) do
    for _, stream in ipairs({ false, true }) do
      local prefix = provider.name .. " SSE=" .. tostring(stream) .. " "
      local function fixture(options)
        options = options or {}
        local agent = provider.agent { stream = stream, model_metadata = { context_window = 1000 } }
        local value, backend = Conversation(agent, root), provider.backend()
        value.save = function() return true end
        local state = { models = 0, compacts = 0, executions = 0, events = {}, requests = {} }
        agent:register_tool("read", { read_only = not options.approval, params = { { name = "path", type = "string" } },
          callback = function()
            state.executions = state.executions + 1
            if state.on_tool then state.on_tool() end
            return true, "TOOL_RESULT_" .. state.executions
          end })
        if options.question then
          agent:register_tool("request_user_input", { read_only = true, params = {
            { name = "questions", type = "array" }
          }, callback = function() return true end })
        end
        local function respond(request, is_stream)
          state.models = state.models + 1
          state.requests[#state.requests + 1] = request.body
          local index = state.models
          if options.overflow and index >= 2 and (index == 2 or options.repeat_overflow) then
            local failure = { error = { message = "prompt is too large to process" } }
            if is_stream then
              request.on_header({ status = 413 })
              request.on_chunk(json.encode(failure))
              request.on_done(false, "HTTP 413", nil, { status = 413 })
            else request.on_done(false, "HTTP 413", failure, { status = 413 }) end
            return
          end
          local use_tool = not options.final_only and (index == 1 or options.more_tools and index == 2)
          local usage = index == 1 and { prompt_tokens = options.below and 400 or 900, completion_tokens = 10 }
            or options.fresh_usage and { prompt_tokens = 900, completion_tokens = 10 } or nil
          if options.no_usage then usage = nil end
          local calls = {
            { id = "read-" .. index .. "-1", type = "function", ["function"] = { name = "read", arguments = '{"path":"one"}' } },
            { id = "read-" .. index .. "-2", type = "function", ["function"] = { name = "read", arguments = '{"path":"two"}' } }
          }
          if options.question then calls[1]["function"] = { name = "request_user_input",
            arguments = json.encode({ questions = { { id = "choice", question = "Which approach?" } } }) } end
          local blocks = use_tool and {
            { type = "tool_use", id = calls[1].id, name = calls[1]["function"].name, input = json.decode(calls[1]["function"].arguments) },
            { type = "tool_use", id = calls[2].id, name = "read", input = { path = "two" } }
          } or { { type = "text", text = "Finished" } }
          if not is_stream then
            request.on_done(true, nil, provider.name == "HTTP" and { choices = { { message = {
              content = use_tool and "" or "Finished", tool_calls = use_tool and calls or nil } } }, usage = usage }
              or { content = blocks, stop_reason = use_tool and "tool_use" or "end_turn",
                usage = usage and { input_tokens = usage.prompt_tokens, output_tokens = usage.completion_tokens } }, { status = 200 })
          else
            request.on_header({ status = 200 })
            if provider.name == "HTTP" then
              local deltas = {}
              for i, call in ipairs(calls) do deltas[i] = { index = i - 1, id = call.id, type = "function", ["function"] = call["function"] } end
              request.on_chunk(sse(nil, { choices = { { delta = use_tool and { tool_calls = deltas } or { content = "Finished" } } } }))
              request.on_chunk(sse(nil, { choices = { { delta = {}, finish_reason = use_tool and "tool_calls" or "stop" } }, usage = usage }))
              request.on_chunk("data: [DONE]\n\n")
            else
              request.on_chunk(sse("message_start", { message = { usage = usage and { input_tokens = usage.prompt_tokens, output_tokens = 0 } } }))
              for i, block in ipairs(blocks) do
                request.on_chunk(sse("content_block_start", { index = i - 1, content_block = block }))
                request.on_chunk(sse("content_block_stop", { index = i - 1 }))
              end
              request.on_chunk(sse("message_delta", { delta = { stop_reason = use_tool and "tool_use" or "end_turn" }, usage = usage and { output_tokens = usage.completion_tokens } }))
              request.on_chunk(sse("message_stop", {}))
            end
            request.on_done(true, nil, nil, { status = 200 })
          end
        end
        http.request = function(_, _, request) respond(request, true) end
        http.post = function(_, _, _, request)
          local payload = json.decode(request.body)
          if payload.tools and #payload.tools > 0 then respond(request, false); return end
          state.compacts = state.compacts + 1
          state.compact_request = request
          test.equal(backend.active, true)
          test.equal(backend.request_id, 1)
          test.equal(state.executions, options.question and 1 or 2 * state.compacts)
          test.equal(value:has_unresolved_tool_calls(), false)
          test.ok(request.body:find("TOOL_RESULT_" .. math.max(1, state.executions - 1), 1, true))
          if options.hold then return end
          if options.compact_fail then request.on_done(false, "unavailable", {}, { status = 503 }); return end
          request.on_done(true, nil, provider.name == "HTTP"
            and { choices = { { message = { content = "Work so far; continue remaining tasks." } } } }
            or { content = { { type = "text", text = "Work so far; continue remaining tasks." } } }, { status = 200 })
        end
        state.release = function()
          state.compact_request.on_done(true, nil, provider.name == "HTTP"
            and { choices = { { message = { content = "Completed reads; implement the remaining task." } } } }
            or { content = { { type = "text", text = "Completed reads; implement the remaining task." } } }, { status = 200 })
        end
        state.send = function()
          backend:send(agent, value, function(ok, err, text, meta)
            if not ok then state.error = err end
            if meta and meta.done then state.done, state.answer = true, text end
            if meta and meta.event == "user_input_request" then state.question = meta.request end
            if meta and meta.event then state.events[#state.events + 1] = meta.event end
          end)
        end
        return state, agent, value, backend
      end

      test.it(prefix .. "compacts after all tools and resumes the same turn", function()
        local state, _, value, backend = fixture()
        state.send()
        test.equal(state.done, true, state.error)
        test.equal(state.answer, "Finished")
        test.equal(state.executions, 2)
        test.equal(state.compacts, 1)
        test.equal(state.models, 2)
        test.equal(backend.request_id, 1)
        test.equal(backend.active, false)
        test.equal(value.usage, nil)
        test.equal(value.local_compaction.trigger, "auto")
        test.ok(state.requests[2]:find("Continue the unfinished task", 1, true))
        local continuation = value.messages[value.local_compaction.message_count + 2]
        test.equal(continuation.meta.provider_only, true)
        test.equal(continuation.meta.compaction_continuation, true)
      end)

      test.it(prefix .. "waits for all tool approvals", function()
        local state, agent, value, backend = fixture { approval = true }
        state.send()
        test.equal(state.executions, 0)
        test.equal(state.compacts, 0)
        for i = 1, 2 do
          test.not_nil(backend.pending_tool_call)
          backend:resolve_tool_call(agent, value, {}, "allow", function() end)
          if i == 1 then test.equal(state.compacts, 0) end
        end
        test.equal(state.done, true, state.error)
        test.equal(state.compacts, 1)
      end)

      test.it(prefix .. "waits for the user's answer before compacting", function()
        local state, agent, value, backend = fixture { question = true }
        state.send()
        test.not_nil(state.question)
        test.equal(state.compacts, 0)
        test.equal(state.executions, 0)
        backend:resolve_user_input(agent, value, state.question, true, { choice = { answers = { "First" } } })
        test.equal(state.done, true, state.error)
        test.equal(state.compacts, 1)
        test.equal(value:has_unresolved_tool_calls(), false)
      end)

      test.it(prefix .. "does not reuse stale usage on the next batch", function()
        local state = fixture { more_tools = true }
        state.send()
        test.equal(state.done, true, state.error)
        test.equal(state.executions, 4)
        test.equal(state.models, 3)
        test.equal(state.compacts, 1)
      end)

      test.it(prefix .. "honors fresh usage for another checkpoint", function()
        local state = fixture { more_tools = true, fresh_usage = true }
        state.send()
        test.equal(state.done, true, state.error)
        test.equal(state.compacts, 2)
      end)

      test.it(prefix .. "keeps known-window thresholds instead of fallback ceilings", function()
        local state = fixture { below = true }
        state.send()
        test.equal(state.done, true, state.error)
        test.equal(state.compacts, 0)
      end)

      test.it(prefix .. "does not invent usage or compact completed answers", function()
        local state = fixture { no_usage = true }
        state.send()
        test.equal(state.done, true, state.error)
        test.equal(state.compacts, 0)
        state = fixture { final_only = true }
        state.send()
        test.equal(state.done, true, state.error)
        test.equal(state.compacts, 0)
      end)

      test.it(prefix .. "respects disabled automatic compaction even on a size error", function()
        config.plugins.assistant.auto_compact = false
        local state = fixture { overflow = true }
        state.send()
        test.equal(state.models, 2)
        test.equal(state.compacts, 0)
        test.ok(state.error:find("413", 1, true))
      end)

      test.it(prefix .. "stops safely if checkpoint creation fails", function()
        local state, _, value, backend = fixture { compact_fail = true }
        state.send()
        test.equal(state.done, nil)
        test.ok(state.error:find("Automatic compaction failed", 1, true))
        test.equal(state.models, 1)
        test.equal(value.local_compaction, nil)
        test.equal(value:has_unresolved_tool_calls(), false)
        test.equal(backend.active, false)
      end)

      test.it(prefix .. "cancels a pending checkpoint without restarting generation", function()
        local state, _, value, backend = fixture { hold = true }
        state.send()
        test.equal(state.compacts, 1)
        test.equal(backend.active, true)
        backend:cancel()
        state.release()
        test.equal(state.models, 1)
        test.equal(state.error, "request cancelled")
        test.equal(value.local_compaction, nil)
        test.equal(backend.active, false)
      end)

      test.it(prefix .. "does not let a stale checkpoint affect a newer turn", function()
        local state, _, value, backend = fixture { hold = true }
        state.send()
        backend:cancel()
        state.send()
        test.equal(state.done, true, state.error)
        state.release()
        test.equal(state.models, 2)
        test.equal(backend.request_id, 2)
        test.equal(backend.active, false)
        test.equal(value.local_compaction, nil)
      end)

      for _, repeat_error in ipairs({ false, true }) do
        test.it(prefix .. "recovers an oversized generation once (repeat=" .. tostring(repeat_error) .. ")", function()
          local state = fixture { below = true, overflow = true, repeat_overflow = repeat_error }
          state.send()
          test.equal(state.executions, 2)
          test.equal(state.models, 3)
          test.equal(state.compacts, 1)
          test.equal(state.done == true, not repeat_error)
          if repeat_error then test.ok(state.error:find("413", 1, true)) end
        end)
      end

      test.it(prefix .. "delivers user input queued before and during checkpointing", function()
        local state, agent, value, backend = fixture { hold = true }
        local view = PromptView { agent = agent, conversation = value, backend = backend }
        views[#views + 1] = view
        state.on_tool = function() if state.executions == 1 then view:queue_prompt("BEFORE_CHECKPOINT") end end
        view.prompt_doc:text_input("Finish the original task")
        view:submit()
        test.equal(state.compacts, 1)
        test.equal(view.active_prompt_turn, true)
        view:queue_prompt("DURING_CHECKPOINT")
        state.release()
        test.equal(view.active_prompt_turn, false)
        test.equal(#view.prompt_queue, 0)
        test.ok(state.requests[2]:find("BEFORE_CHECKPOINT", 1, true))
        test.ok(state.requests[2]:find("DURING_CHECKPOINT", 1, true))
        test.equal(value:to_markdown():find("Continue the unfinished task", 1, true), nil)
      end)
    end
  end

  for _, stream in ipairs({ false, true }) do
    test.it("preserves Anthropic server pause/resume before compacting SSE=" .. tostring(stream), function()
      local agent = Anthropic { stream = stream, model_metadata = { context_window = 1000 } }
      local value, backend = Conversation(agent, root), AnthropicBackend()
      value.save = function() return true end
      value:add("user", "Search the server-side reference", { autosave = false })
      local calls, compacts, finished = 0, 0, false
      local block = { type = "server_tool_use", id = "server-search", name = "web_search", input = { query = "reference" } }
      local function respond(request, streaming)
        if request.body:find("Conversation To Summarize", 1, true) then
          compacts = compacts + 1
          request.on_done(true, nil, { content = { { type = "text", text = "Server reference was found." } } }, { status = 200 })
          return
        end
        calls = calls + 1
        if calls == 2 then
          test.equal(compacts, 0)
          local payload = json.decode(request.body)
          test.same(payload.messages[#payload.messages].content, { block })
        end
        local content = calls == 1 and { block } or { { type = "text", text = "Server search finished." } }
        local stop = calls == 1 and "pause_turn" or "end_turn"
        if not streaming then
          request.on_done(true, nil, { content = content, stop_reason = stop,
            usage = { input_tokens = 900, output_tokens = 10 } }, { status = 200 })
        else
          request.on_header({ status = 200 })
          request.on_chunk(sse("message_start", { message = { usage = { input_tokens = 900, output_tokens = 0 } } }))
          request.on_chunk(sse("content_block_start", { index = 0, content_block = content[1] }))
          request.on_chunk(sse("content_block_stop", { index = 0 }))
          request.on_chunk(sse("message_delta", { delta = { stop_reason = stop }, usage = { output_tokens = 10 } }))
          request.on_chunk(sse("message_stop", {}))
          request.on_done(true, nil, nil, { status = 200 })
        end
      end
      http.request = function(_, _, request) respond(request, true) end
      http.post = function(_, _, _, request) respond(request, false) end
      backend:send(agent, value, function(ok, err, _, meta)
        test.equal(ok, true, err)
        if meta and meta.done then finished = true end
      end)
      test.equal(finished, true)
      test.equal(calls, 2)
      test.equal(value:has_unresolved_tool_calls(), false)
      local compacted = false
      backend:local_compact(agent, value, function(ok) compacted = ok end)
      test.equal(compacted, true)
      test.equal(compacts, 1)
    end)
  end
end)
