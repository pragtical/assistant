local test = require "core.test"
dofile("tests/helper.inc")
local common = require "core.common"
local config = require "core.config"
local http = require "core.http"
local Conversation = require "plugins.assistant.conversation"
local Ollama = require "plugins.assistant.agent.ollama"
local OpenAI = require "plugins.assistant.agent.openai"
local Anthropic = require "plugins.assistant.agent.anthropic"
local Kimi = require "plugins.assistant.agent.kimi"
local DeepSeek = require "plugins.assistant.agent.deepseek_anthropic"
local HttpBackend = require "plugins.assistant.backend.http"
local AnthropicBackend = require "plugins.assistant.backend.anthropic"
local PromptView = require "plugins.assistant.promptview"

test.describe("oversized checkpoint recovery", function()
  local old_config, old_post, root, views
  test.before_each(function()
    old_config, old_post = config.plugins.assistant, http.post
    config.plugins.assistant = common.merge({}, old_config)
    config.plugins.assistant.fetch_model_metadata = false
    config.plugins.assistant.log_raw_messages = false
    root, views = assistant_test_temp_path("compaction-sizing"), {}
    common.mkdirp(root)
  end)
  test.after_each(function()
    for _, view in ipairs(views) do view:try_close(function() end) end
    config.plugins.assistant, http.post = old_config, old_post
    common.rm(root, true)
  end)

  test.it("loads threshold policy without requiring networking", function()
    local env = setmetatable({ require = function(name)
      test.ok(name ~= "core.http", "Policy loading must not require a networking-enabled editor")
      return require(name)
    end }, { __index = _G })
    local policy = assert(loadfile("backend/compaction.lua", "t", env))()
    test.equal(policy.enabled(Ollama()), true)
  end)

  for _, provider in ipairs({
    { name = "HTTP", agent = Ollama, backend = HttpBackend },
    { name = "Anthropic", agent = Anthropic, backend = AnthropicBackend }
  }) do
    local function result(text, truncated)
      return provider.name == "HTTP" and { choices = {
        { message = { content = text }, finish_reason = truncated and "length" or "stop" } } }
        or { content = { { type = "text", text = text } }, stop_reason = truncated and "max_tokens" or "end_turn" }
    end
    local function setup(text)
      local agent, backend = provider.agent { stream = false }, provider.backend()
      local value = Conversation(agent, root)
      value.save = function() return true end
      value:add("user", "Preserve the entire source", { autosave = false })
      value:add("tool_result", text or ("FIRST_MARKER\n" .. string.rep("\195\169", 2500) .. "\nLAST_MARKER"), { autosave = false })
      local sources, build = {}, agent.build_compact_payload
      agent.build_compact_payload = function(self, conversation, source)
        sources[#sources + 1] = source
        return build(self, conversation, source)
      end
      return agent, backend, value, sources
    end

    test.it(provider.name .. " splits rejected input losslessly and commits only the final merge", function()
      local agent, backend, value, sources = setup()
      local count, returned, successful = #value.messages, 0, nil
      local original = value.messages[count].message
      http.post = function(_, _, _, request)
        test.equal(backend.active, true)
        test.equal(value.local_compaction, nil)
        local index = #sources
        if index == 1 then request.on_done(false, nil, { error = "prompt is too large" }, { status = 413 })
        else
          if index == 4 then
            test.ok(sources[4]:find("left checkpoint", 1, true))
            test.ok(sources[4]:find("right checkpoint", 1, true))
          end
          request.on_done(true, nil, result(index == 2 and "left checkpoint" or index == 3 and "right checkpoint" or "final checkpoint"), { status = 200 })
        end
      end
      backend:local_compact(agent, value, function(ok) returned, successful = returned + 1, ok end)
      test.equal(returned, 1)
      test.equal(successful, true)
      test.equal(#sources, 4)
      test.equal(sources[2] .. sources[3], sources[1])
      test.equal(sources[2]:uclean(), sources[2])
      test.equal(sources[3]:uclean(), sources[3])
      test.equal(value.local_compaction.summary, "final checkpoint")
      test.equal(value.local_compaction.message_count, count)
      test.equal(value.messages[count].message, original)
      test.equal(backend.active, false)
    end)

    for _, failure in ipairs({ "server", "empty", "truncated", "cancel", "stale" }) do
      test.it(provider.name .. " preserves history when a section fails: " .. failure, function()
        local agent, backend, value, sources = setup()
        local original, request_count, ok_value = value.messages[#value.messages].message, 0, nil
        local checkpoint = { summary = "Existing checkpoint", message_count = 0 }
        value.local_compaction = checkpoint
        http.post = function(_, _, _, request)
          request_count = request_count + 1
          if request_count == 1 then request.on_done(false, nil, { error = "too big" }, { status = 413 })
          elseif request_count == 2 then request.on_done(true, nil, result("left checkpoint"), { status = 200 })
          elseif failure == "server" then request.on_done(false, "unavailable", {}, { status = 503 })
          elseif failure == "cancel" then
            backend:cancel()
            request.on_done(true, nil, result("stale reply"), { status = 200 })
          elseif failure == "stale" then
            value.messages[#value.messages].message = "Edited source"
            request.on_done(true, nil, result("stale reply"), { status = 200 })
          else request.on_done(true, nil, result(failure == "empty" and "" or "truncated", failure == "truncated"), { status = 200 }) end
        end
        backend:local_compact(agent, value, function(ok) ok_value = ok end)
        test.equal(ok_value, false)
        test.equal(#sources, 3)
        test.equal(value.local_compaction, checkpoint)
        test.equal(value.messages[#value.messages].message, failure == "stale" and "Edited source" or original)
        test.equal(backend.active, false)
      end)
    end

    test.it(provider.name .. " stops shrinking when even a minimal section is rejected", function()
      local agent, backend, value, sources = setup()
      local ok_value
      http.post = function(_, _, _, request) request.on_done(false, nil, { error = "too big" }, { status = 413 }) end
      backend:local_compact(agent, value, function(ok) ok_value = ok end)
      test.equal(ok_value, false)
      test.ok(#sources > 1 and #sources < 10)
      test.equal(value.local_compaction, nil)
    end)

    test.it(provider.name .. " does not split ordinary server errors", function()
      local agent, backend, value, sources = setup()
      local ok_value
      http.post = function(_, _, _, request) request.on_done(false, "unavailable", {}, { status = 503 }) end
      backend:local_compact(agent, value, function(ok) ok_value = ok end)
      test.equal(ok_value, false)
      test.equal(#sources, 1)
    end)

    test.it(provider.name .. " also recovers explicit context-length errors", function()
      local agent, backend, value, sources = setup()
      local ok_value
      http.post = function(_, _, _, request)
        if #sources == 1 then
          request.on_done(false, nil, { error = { code = "context_length_exceeded", message = "maximum context length exceeded" } }, { status = 400 })
        else request.on_done(true, nil, result("Concise checkpoint"), { status = 200 }) end
      end
      backend:local_compact(agent, value, function(ok) ok_value = ok end)
      test.equal(ok_value, true)
      test.equal(#sources, 4)
    end)

    test.it(provider.name .. " recovers Ollama prompt-too-long errors", function()
      local agent, backend, value, sources = setup()
      local checkpoint = { summary = "Previous checkpoint", message_count = 0 }
      value.local_compaction = checkpoint
      local count = #value.messages
      local original = value.messages[count].message
      local ok_value
      http.post = function(_, _, _, request)
        test.equal(value.local_compaction, checkpoint)
        if #sources == 1 then
          request.on_done(false, nil, {
            error = "prompt too long; exceeded max context length by 385237 tokens (ref: test-reference)"
          }, { status = 400 })
        else request.on_done(true, nil, result("Concise checkpoint"), { status = 200 }) end
      end
      backend:local_compact(agent, value, function(ok) ok_value = ok end)
      test.equal(ok_value, true)
      test.equal(#sources, 4)
      test.equal(sources[2] .. sources[3], sources[1])
      test.equal(value.local_compaction.summary, "Concise checkpoint")
      test.equal(value.messages[count].message, original)
    end)

    test.it(provider.name .. " does not split unrelated bad requests", function()
      local agent, backend, value, sources = setup()
      local ok_value
      http.post = function(_, _, _, request)
        request.on_done(false, nil, { error = "unsupported parameter" }, { status = 400 })
      end
      backend:local_compact(agent, value, function(ok) ok_value = ok end)
      test.equal(ok_value, false)
      test.equal(#sources, 1)
      test.equal(value.local_compaction, nil)
    end)

    test.it(provider.name .. " rejects section summaries that cannot reduce the input", function()
      local agent, backend, value, sources = setup()
      local ok_value, error_value
      http.post = function(_, _, _, request)
        if #sources == 1 then request.on_done(false, nil, {}, { status = 413 })
        else request.on_done(true, nil, result(string.rep("s", #sources[1])), { status = 200 }) end
      end
      backend:local_compact(agent, value, function(ok, err) ok_value, error_value = ok, err end)
      test.equal(ok_value, false)
      test.ok(error_value:find("did not reduce", 1, true))
      test.equal(#sources, 3)
      test.equal(value.local_compaction, nil)
    end)
  end

  test.it("uses explicit section text in every compaction payload adapter", function()
    local value = Conversation(Ollama(), root)
    value:add("user", "ORIGINAL_HISTORY", { autosave = false })
    for _, agent in ipairs({ Ollama(), OpenAI(), Anthropic(), Kimi(), DeepSeek() }) do
      local text = require("core.json").encode(agent:build_compact_payload(value, "SECTION_ONLY"))
      test.ok(text:find("SECTION_ONLY", 1, true))
      test.equal(text:find("ORIGINAL_HISTORY", 1, true), nil)
    end
  end)

  test.it("does not send the full conversation when automatic compaction fails", function()
    config.plugins.assistant.auto_compact = true
    config.plugins.assistant.auto_compact_min_new_messages = 0
    local agent = Ollama()
    local value, sent = Conversation(agent, root), 0
    value:set_usage({ total_tokens = 950000, context = 1000000 })
    local view = PromptView { agent = agent, conversation = value, backend = {
      local_compact = function(_, _, _, done) done(false, "HTTP 413") end,
      send = function() sent = sent + 1 end, cancel = function() end, close = function() end
    } }
    views[#views + 1] = view
    view.prompt_doc:text_input("Continue")
    view:submit()
    test.equal(sent, 0)
    test.equal(view.active_prompt_turn, false)
    test.ok(value:to_markdown():find("Automatic compaction failed", 1, true))
  end)
end)
