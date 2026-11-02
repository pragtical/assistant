local test = require "core.test"
dofile("tests/helper.inc")
local core = require "core"
local http = require "core.http"
local json = require "core.json"
local config = require "core.config"
local Anthropic = require "plugins.assistant.agent.anthropic"
local DeepSeek = require "plugins.assistant.agent.deepseek_anthropic"
local Backend = require "plugins.assistant.backend.anthropic"
local Conversation = require "plugins.assistant.conversation"
local ModelDialog = require "plugins.assistant.ui.modeldialog"
local common = require "core.common"
local PromptView = require "plugins.assistant.promptview"

local function event(name, value)
  return (name and "event: " .. name .. "\n" or "") .. "data: " .. json.encode(value) .. "\n\n"
end

local function conversation(agent)
  local value = Conversation(agent, core.root_project().path)
  value.save = function() end
  value:add("user", "Synthetic request", { autosave = false })
  return value
end

test.describe("Anthropic and DeepSeek Messages API conformance", function()
  test.before_each(function(context)
    context.get, context.post, context.request = http.get, http.post, http.request
    context.fetch = config.plugins.assistant.fetch_model_metadata
    context.titles = config.plugins.assistant.generate_conversation_titles
    config.plugins.assistant.fetch_model_metadata = false
  end)
  test.after_each(function(context)
    http.get, http.post, http.request = context.get, context.post, context.request
    config.plugins.assistant.fetch_model_metadata = context.fetch
    config.plugins.assistant.generate_conversation_titles = context.titles
    if context.view then context.view:try_close(function() end) end
    if context.project then common.rm(context.project, true) end
    if context.dialog then context.dialog:on_close() end
  end)

  test.it("uses the current API version without removed sampling fields", function()
    local agent = Anthropic({ reasoning_effort = "high", options = { temperature = 0.2, top_p_sampling = 0.8 } })
    test.equal(agent:get_headers()["anthropic-version"], "2026-10-21")
    local payload = agent:build_payload(conversation(agent))
    test.equal(payload.thinking.type, "adaptive")
    test.equal(payload.output_config.effort, "high")
    for _, value in ipairs({ payload, agent:build_title_payload("Title"), agent:build_compact_payload(conversation(agent)) }) do
      test.equal(value.temperature, nil)
      test.equal(value.top_p, nil)
      test.equal(value.top_k, nil)
    end
    test.equal(agent:build_title_payload("Title").thinking.type, "between_tools")
    test.equal(agent:build_compact_payload(conversation(agent)).thinking.type, "between_tools")
  end)

  test.it("does not disable mandatory thinking or exhaust tiny auxiliary budgets", function()
    local agent = Anthropic({ model = "claude-opus-5-5", reasoning_effort = "max" })
    local title = agent:build_title_payload("Title")
    test.equal(title.thinking.type, "adaptive")
    test.equal(title.output_config.effort, "low")
    test.ok(title.max_tokens >= 4096)
    local compact = agent:build_compact_payload(conversation(agent))
    test.ok(compact.max_tokens >= 8192)
    test.equal(agent:build_payload(conversation(agent)).output_config.effort, "max")
    test.equal(agent.reasoning_effort, "max")
  end)

  test.it("uses model capabilities instead of guessing custom model aliases", function()
    local agent = Anthropic({ model = "custom-model", reasoning_effort = "high" })
    agent:parse_models_response({ data = { { id = "custom-model", max_input_tokens = 300000, max_tokens = 24000,
      capabilities = { image_input = { supported = false }, effort = { supported = true, high = { supported = true } },
        thinking = { supported = true, types = { adaptive = { supported = true }, disabled = { supported = false } } } } } } })
    test.equal(agent.model_metadata.context_window, 300000)
    test.equal(agent.model_metadata.max_output_tokens, 24000)
    test.equal(agent:has_capability("vision"), false)
    test.equal(#agent:reasoning_options(), 1)
    test.equal(agent:reasoning_options()[1].value, "high")
    test.equal(agent:build_title_payload("Title").thinking.type, "adaptive")
    test.equal(agent:build_title_payload("Title").output_config.effort, "high")
  end)

  test.it("supports legacy manual thinking without invalid budgets", function()
    local agent = Anthropic({ model = "claude-sonnet-4-20250514", reasoning_effort = "high", options = { max_tokens = 2048 } })
    local payload = agent:build_payload(conversation(agent))
    test.equal(payload.thinking.type, "enabled")
    test.ok(payload.thinking.budget_tokens < payload.max_tokens)
    test.ok(payload.thinking.budget_tokens >= 1024)
    test.ok(payload.max_tokens - payload.thinking.budget_tokens >= 1024)
    test.equal(agent:build_title_payload("Title").thinking.type, "disabled")
  end)

  test.it("supports all DeepSeek efforts and disables thinking for compaction", function()
    for value, canonical in pairs({ low = "low", minimal = "low", medium = "high", high = "high", xhigh = "high", max = "max", ultra = "max" }) do
      local agent = DeepSeek({ reasoning_effort = value })
      test.equal(agent:build_payload(conversation(agent)).output_config.effort, canonical)
      test.equal(agent:build_compact_payload(conversation(agent)).thinking.type, "disabled")
      test.equal(agent:build_compact_payload(conversation(agent)).output_config, nil)
    end
  end)

  test.it("enables Flash vision but not Pro and follows discovered modalities", function()
    local agent = DeepSeek({ model = "deepseek-flash" })
    test.equal(agent:has_capability("vision"), true)
    agent.model = "deepseek-v4-pro"
    test.equal(agent:has_capability("vision"), false)
    agent.model = "new-model"
    agent:parse_models_response({ data = { { id = "new-model", input_modalities = { "text", "image" } } } })
    test.equal(agent:has_capability("vision"), true)
  end)

  test.it("resolves canonical model metadata for aliases and clears stale limits", function()
    local agent = Anthropic({ model = "alias" })
    agent:parse_model_metadata({ id = "canonical", max_input_tokens = 300000, max_tokens = 10000 })
    test.equal(agent.model_metadata.context_window, 300000)
    test.equal(agent.model_metadata.max_output_tokens, 10000)
    agent.model = "claude-sonnet-4-20250514"
    agent:configure_provider({})
    test.equal(agent.model_metadata.context_window, 200000)
    test.equal(agent.model_metadata.max_output_tokens, 8192)
    agent.model = "alias"
    agent:configure_provider({})
    test.equal(agent.model_metadata.context_window, 300000)
    test.equal(agent.model_metadata.max_output_tokens, 10000)
  end)

  test.it("paginates native model discovery and filters retired entries", function()
    local requests, success, models = 0
    local agent, backend = Anthropic(), Backend()
    http.get = function(url, params, options)
      requests = requests + 1
      test.equal(url, "https://api.anthropic.com/v1/models")
      test.equal(params.limit, 100)
      if requests == 1 then
        options.on_done(true, nil, { data = { { id = "model-a" }, { id = "retired", lifecycle = "retired" } },
          has_more = true, last_id = "model-a" }, { status = 200 })
      else
        test.equal(params.after_id, "model-a")
        options.on_done(true, nil, { data = { { id = "model-b" } }, has_more = false }, { status = 200 })
      end
    end
    backend:list_models(agent, function(ok, _, value) success, models = ok, value end)
    test.equal(success, true)
    test.same(models, { "model-a", "model-b" })
    test.equal(requests, 2)
    test.equal(backend.active, false)
  end)

  test.it("discovers DeepSeek models at its own endpoint, not Claude's list", function()
    http.get = function(url, params, options)
      test.equal(url, "https://api.deepseek.com/models")
      test.equal(params, nil)
      test.ok(options.headers["x-api-key"])
      options.on_done(true, nil, { data = { { id = "deepseek-flash" }, { id = "deepseek-v4-pro" } } }, { status = 200 })
    end
    local names
    Backend():list_models(DeepSeek({ api_key = "synthetic-key" }), function(ok, _, result) test.equal(ok, true); names = result end)
    test.same(names, { "deepseek-flash", "deepseek-v4-pro" })
  end)

  test.it("reports discovery failures and rejects repeated pagination cursors", function()
    for _, bad in ipairs({ "http", "cursor" }) do
      http.get = function(_, _, options)
        if bad == "http" then options.on_done(true, nil, { error = { message = "Unauthorized" } }, { status = 401 })
        else options.on_done(true, nil, { data = { { id = "a" } }, has_more = true, last_id = "a" }, { status = 200 }) end
      end
      local failure
      Backend():list_models(Anthropic(), function(ok, err) test.equal(ok, false); failure = err end)
      test.ok(failure:find(bad == "http" and "Unauthorized" or "pagination", 1, true))
    end
  end)

  test.it("ignores stale discovery replies after cancellation", function()
    local pending, success
    http.get = function(_, _, options) pending = options end
    local backend, agent = Backend(), Anthropic()
    backend:list_models(agent, function(ok) success = ok end)
    backend:cancel()
    pending.on_done(true, nil, { data = { { id = "stale" } } }, { status = 200 })
    test.equal(success, false)
    test.equal(agent.messages_models, nil)
  end)

  test.it("refreshes model metadata before building an authenticated request", function()
    config.plugins.assistant.fetch_model_metadata = true
    local agent = Anthropic({ api_key = "synthetic-key", model = "alias", stream = false })
    http.get = function(url, _, options)
      test.equal(url, "https://api.anthropic.com/v1/models/alias")
      options.on_done(true, nil, { id = "alias", max_input_tokens = 400000, max_tokens = 10000 }, { status = 200 })
    end
    http.post = function(_, _, _, options)
      local payload = json.decode(options.body)
      test.ok(payload.max_tokens <= 10000)
      options.on_done(true, nil, { content = { { type = "text", text = "Done" } }, stop_reason = "end_turn" }, { status = 200 })
    end
    Backend():send(agent, conversation(agent), function() end)
    test.equal(agent.model_metadata.context_window, 400000)
    test.equal(agent.model_metadata.max_output_tokens, 10000)
  end)

  for _, operation in ipairs({ "title", "compact" }) do
    test.it("discovers thinking capabilities before an auxiliary " .. operation .. " request", function()
      config.plugins.assistant.fetch_model_metadata = true
      local agent = Anthropic({ model = "custom-alias", api_key = "synthetic-key" })
      http.get = function(_, _, options)
        options.on_done(true, nil, { id = "canonical-model", max_tokens = 12000,
          capabilities = { effort = { supported = true, low = { supported = true } },
            thinking = { supported = true, types = { adaptive = { supported = true }, disabled = { supported = false } } } } }, { status = 200 })
      end
      local posted = false
      http.post = function(_, _, _, options)
        local payload = json.decode(options.body)
        test.equal(payload.thinking.type, "adaptive")
        test.equal(payload.output_config.effort, "low")
        test.ok(payload.max_tokens >= 4096)
        posted = true
        options.on_done(true, nil, { content = { { type = "text", text = "Synthetic summary" } }, stop_reason = "end_turn" }, { status = 200 })
      end
      local success
      local backend, history = Backend(), conversation(agent)
      local function callback(ok) success = ok end
      if operation == "title" then backend:generate_conversation_title(agent, history, "Title", callback)
      else backend:local_compact(agent, history, callback) end
      test.equal(posted, true)
      test.equal(success, true)
    end)

    test.it("cancels an auxiliary " .. operation .. " during metadata discovery", function()
      config.plugins.assistant.fetch_model_metadata = true
      local pending, failure
      http.get = function(_, _, options) pending = options end
      http.post = function() error("Cancelled metadata query must not send a message") end
      local agent, backend = Anthropic({ api_key = "synthetic-key" }), Backend()
      local function callback(ok, err) if not ok then failure = err end end
      if operation == "title" then backend:generate_conversation_title(agent, conversation(agent), "Title", callback)
      else backend:local_compact(agent, conversation(agent), callback) end
      backend:cancel()
      pending.on_done(true, nil, { id = agent.model }, { status = 200 })
      test.equal(failure, "request cancelled")
      test.equal(agent.messages_models, nil)
      test.equal(backend.active, false)
    end)
  end

  test.it("updates model-specific reasoning choices in the model dialog", function(context)
    local agent = Anthropic()
    local dialog = ModelDialog({ "claude-sonnet-5-5", "claude-opus-5-5" }, "claude-sonnet-5-5", "none",
      function(model) return agent:reasoning_options(model) end)
    context.dialog = dialog
    test.equal(dialog:get_selected_reasoning_effort(), "none")
    dialog.list:set_selected(2)
    dialog:refresh_reasoning_options()
    test.equal(dialog:get_selected_reasoning_effort(), "low")
    for _, option in ipairs(dialog.reasoning_options) do test.not_equal(option.value, "none") end
  end)

  test.it("keeps an existing max effort selected when opening the model dialog", function(context)
    local agent = DeepSeek({ reasoning_effort = "max" })
    local dialog = ModelDialog({ agent.model }, agent.model, agent:display_reasoning_effort(),
      function(model) return agent:reasoning_options(model) end)
    context.dialog = dialog
    test.equal(dialog:get_selected_reasoning_effort(), "max")
  end)

  test.it("surfaces unnamed DeepSeek SSE errors instead of generic truncation", function()
    http.request = function(_, _, options)
      options.on_header({ status = 200 })
      options.on_chunk(event(nil, { error = { message = "Generation timed out" } }))
      options.on_done(true, nil, nil, { status = 200 })
    end
    local failure
    local agent = DeepSeek({ stream = true })
    Backend():send(agent, conversation(agent), function(ok, err) if not ok then failure = err end end)
    test.ok(failure:find("Generation timed out", 1, true))
  end)

  test.it("preserves initial text, server results, citations, signatures and final usage", function()
    local result_meta, response
    http.request = function(_, _, options)
      options.on_header({ status = 200 })
      options.on_chunk(event("message_start", { message = { usage = { input_tokens = 99, output_tokens = 0 } } }))
      options.on_chunk(event("content_block_start", { index = 0, content_block = { type = "thinking", thinking = "", signature = "" } }))
      options.on_chunk(event("content_block_delta", { index = 0, delta = { type = "signature_delta", signature = "opaque" } }))
      options.on_chunk(event("content_block_stop", { index = 0 }))
      options.on_chunk(event("content_block_start", { index = 1, content_block = { type = "server_tool_use", id = "search", name = "web_search", input = {} } }))
      options.on_chunk(event("content_block_delta", { index = 1, delta = { type = "input_json_delta", partial_json = '{"query":"synthetic"}' } }))
      options.on_chunk(event("content_block_stop", { index = 1 }))
      options.on_chunk(event("content_block_start", { index = 2, content_block = { type = "web_search_tool_result", tool_use_id = "search",
        content = { { type = "web_search_result", url = "https://example.com", encrypted_content = "opaque-result", title = "Example" } } } }))
      options.on_chunk(event("content_block_stop", { index = 2 }))
      options.on_chunk(event("content_block_start", { index = 3, content_block = { type = "text", text = "Initial " } }))
      options.on_chunk(event("content_block_delta", { index = 3, delta = { type = "text_delta", text = "answer" } }))
      options.on_chunk(event("content_block_delta", { index = 3, delta = { type = "citations_delta", citation = { type = "web_search_result_location", url = "https://example.com" } } }))
      options.on_chunk(event("content_block_stop", { index = 3 }))
      options.on_chunk(event("message_delta", { delta = { stop_reason = "end_turn" }, usage = {
        input_tokens = 10, cache_read_input_tokens = 20, cache_creation_input_tokens = 0, output_tokens = 7,
        server_tool_use = { web_search_requests = 1, tool_search = 1 } } }))
      options.on_chunk(event("message_stop", {}))
      options.on_done(true, nil, nil, { status = 200 })
    end
    local agent = DeepSeek({ stream = true })
    local history = conversation(agent)
    Backend():send(agent, history, function(ok, err, text, meta)
      test.equal(ok, true, err)
      if meta and meta.done then response, result_meta = text, meta end
    end)
    test.equal(response, "Initial answer")
    test.equal(result_meta.usage.total_tokens, 37)
    test.equal(result_meta.usage.server_tool_use.tool_search, 1)
    test.equal(result_meta.provider_content[1].signature, "opaque")
    test.equal(result_meta.provider_content[2].input.query, "synthetic")
    test.equal(result_meta.provider_content[3].content[1].encrypted_content, "opaque-result")
    test.equal(result_meta.provider_content[4].citations[1].url, "https://example.com")
    history:add("assistant", response, { autosave = false, meta = { provider_content = result_meta.provider_content } })
    local payload = agent:build_payload(history)
    test.equal(payload.messages[#payload.messages].content[1].signature, "opaque")
  end)

  test.it("continues server pause_turn responses without executing server tools locally", function()
    local calls, final = 0
    http.post = function(_, _, _, options)
      calls = calls + 1
      if calls == 1 then
        options.on_done(true, nil, { content = { { type = "server_tool_use", id = "s", name = "web_search", input = { query = "synthetic" } } },
          stop_reason = "pause_turn" }, { status = 200 })
      else
        local payload = json.decode(options.body)
        test.equal(payload.messages[#payload.messages].content[1].id, "s")
        options.on_done(true, nil, { content = { { type = "text", text = "Finished" } }, stop_reason = "end_turn" }, { status = 200 })
      end
    end
    local agent = Anthropic({ stream = false })
    Backend():send(agent, conversation(agent), function(ok, err, text, meta)
      test.equal(ok, true, err)
      if meta and meta.done then final = text end
    end)
    coroutine.yield(0.1)
    test.equal(calls, 2)
    test.equal(final, "Finished")
  end)

  test.it("keeps native tool inputs supplied in the opening stream block", function()
    local calls, executed, final = 0, 0
    local agent = DeepSeek({ stream = true })
    agent.tools = { time = { description = "Synthetic tool", params = {}, read_only = true, callback = function() end } }
    agent.tool_names_for_mode = function() return { "time" } end
    agent.execute_tool = function(_, call)
      executed = executed + 1
      test.equal(call.arguments.format, "utc")
      return true, "synthetic result"
    end
    http.request = function(_, _, options)
      calls = calls + 1
      options.on_header({ status = 200 })
      options.on_chunk(event("message_start", { message = {} }))
      options.on_chunk(event("content_block_start", { index = 0, content_block = calls == 1
        and { type = "tool_use", id = "call", name = "time", input = { format = "utc" } }
        or { type = "text", text = "Done" } }))
      options.on_chunk(event("content_block_stop", { index = 0 }))
      options.on_chunk(event("message_delta", { delta = { stop_reason = calls == 1 and "tool_use" or "end_turn" } }))
      options.on_chunk(event("message_stop", {}))
      options.on_done(true, nil, nil, { status = 200 })
    end
    Backend():send(agent, conversation(agent), function(ok, err, text, meta)
      test.equal(ok, true, err)
      if meta and meta.done then final = text end
    end)
    coroutine.yield(0.2)
    test.equal(executed, 1)
    test.equal(final, "Done")
  end)

  test.it("resumes streaming pause_turn responses with the original content", function()
    local calls, final = 0
    http.request = function(_, _, options)
      calls = calls + 1
      local payload = json.decode(options.body)
      if calls == 2 then test.equal(payload.messages[#payload.messages].content[1].id, "server-call") end
      options.on_header({ status = 200 })
      options.on_chunk(event("message_start", { message = {} }))
      options.on_chunk(event("content_block_start", { index = 0, content_block = calls == 1
        and { type = "server_tool_use", id = "server-call", name = "web_search", input = { query = "synthetic" } }
        or { type = "text", text = "Complete" } }))
      options.on_chunk(event("content_block_stop", { index = 0 }))
      options.on_chunk(event("message_delta", { delta = { stop_reason = calls == 1 and "pause_turn" or "end_turn" } }))
      options.on_chunk(event("message_stop", {}))
      options.on_done(true, nil, nil, { status = 200 })
    end
    local agent = Anthropic({ stream = true })
    Backend():send(agent, conversation(agent), function(ok, err, text, meta)
      test.equal(ok, true, err)
      if meta and meta.done then final = text end
    end)
    coroutine.yield(0.1)
    test.equal(calls, 2)
    test.equal(final, "Complete")
  end)

  test.it("persists signed provider content through the Assistant view and resume", function(context)
    context.project = assistant_test_temp_path("signed-messages")
    common.mkdirp(context.project)
    config.plugins.assistant.generate_conversation_titles = false
    local agent = Anthropic({ model = "claude-opus-5-5", stream = false })
    local blocks = { { type = "thinking", thinking = "", signature = "synthetic-signature" }, { type = "text", text = "Answer" } }
    http.post = function(_, _, _, options)
      options.on_done(true, nil, { content = blocks, stop_reason = "end_turn" }, { status = 200 })
    end
    local history = Conversation(agent, context.project)
    local view = PromptView({ agent = agent, backend = Backend(), conversation = history })
    context.view = view
    view:dispatch_prompt_turn("Synthetic request")
    local restored = Conversation.load(history.id, context.project)
    test.ok(restored)
    local payload = agent:build_payload(restored)
    test.equal(payload.messages[#payload.messages].content[1].signature, "synthetic-signature")
    test.equal(payload.messages[#payload.messages].content[2].text, "Answer")
  end)
end)
