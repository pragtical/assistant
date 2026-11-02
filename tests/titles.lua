local test = require "core.test"
dofile("tests/helper.inc")
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local http = require "core.http"
local json = require "core.json"
local Conversation = require "plugins.assistant.conversation"
local PromptView = require "plugins.assistant.promptview"
local DeepSeek = require "plugins.assistant.agent.deepseek"
local DeepSeekAnthropic = require "plugins.assistant.agent.deepseek_anthropic"
local HttpBackend = require "plugins.assistant.backend.http"
local AnthropicBackend = require "plugins.assistant.backend.anthropic"
local OpenAI = require "plugins.assistant.agent.openai"
local LlamaCpp = require "plugins.assistant.agent.llamacpp"
local Lms = require "plugins.assistant.agent.lms"
local Ollama = require "plugins.assistant.agent.ollama"
local Anthropic = require "plugins.assistant.agent.anthropic"

test.describe("conversation title recovery", function()
  test.before_each(function(context)
    context.post, context.warn = http.post, core.warn
    context.generate, context.debug = config.plugins.assistant.generate_conversation_titles,
      config.plugins.assistant.debug
    config.plugins.assistant.generate_conversation_titles = true
    config.plugins.assistant.debug = false
    context.project = assistant_test_temp_path("conversation-titles")
    common.mkdirp(context.project)
  end)

  test.after_each(function(context)
    if context.view then context.view.closed = true end
    http.post, core.warn = context.post, context.warn
    config.plugins.assistant.generate_conversation_titles = context.generate
    config.plugins.assistant.debug = context.debug
    common.rm(context.project, true)
  end)

  test.it("disables title thinking without changing conversation or compaction reasoning", function(context)
    local agent = DeepSeek({ reasoning_effort = "medium" })
    local conversation = Conversation(agent, context.project)
    conversation:add("user", "Create a Tetris game", { autosave = false })
    local title = agent:build_title_payload("Create a Tetris game")
    test.equal(title.thinking.type, "disabled")
    test.equal(title.reasoning_effort, "none")
    test.equal(title.max_tokens, 256)
    test.equal(title.tools, nil)
    test.equal(agent:build_payload(conversation).reasoning_effort, "medium")
    test.equal(agent.reasoning_effort, "medium")
    local compact = agent:build_compact_payload(conversation)
    test.equal(compact.thinking, nil)
    test.equal(compact.reasoning_effort, nil)
    local anthropic = DeepSeekAnthropic({ reasoning_effort = "high" })
    local anthropic_title = anthropic:build_title_payload("Create a Tetris game")
    test.equal(anthropic_title.thinking.type, "disabled")
    test.equal(anthropic_title.output_config, nil)
    test.equal(anthropic_title.max_tokens, 256)
    test.equal(anthropic.reasoning_effort, "high")
  end)

  test.it("disables local-provider title thinking without mutating normal requests", function(context)
    for _, class in ipairs({ LlamaCpp, Lms, Ollama }) do
      local agent = class({ reasoning_effort = "high" })
      local conversation = Conversation(agent, context.project)
      local before = json.encode(agent:build_payload(conversation))
      local title = agent:build_title_payload("Create Tetris")
      test.equal(title.reasoning_effort, class == Lms and "off" or "none")
      test.equal(title.max_tokens, 32)
      if class == LlamaCpp then test.equal(title.chat_template_kwargs.enable_thinking, false) end
      test.equal(json.encode(agent:build_payload(conversation)), before)
      test.equal(agent.reasoning_effort, "high")
    end
  end)

  test.it("uses the model's supported no-upfront-thinking mode for Anthropic titles", function(context)
    local agent = Anthropic({ reasoning_effort = "high" })
    local conversation = Conversation(agent, context.project)
    local before = json.encode(agent:build_payload(conversation))
    test.equal(agent:build_title_payload("Create Tetris").thinking.type, "between_tools")
    test.equal(json.encode(agent:build_payload(conversation)), before)
  end)

  test.it("uses model-compatible OpenAI title effort and leaves normal requests alone", function(context)
    local cases = {
      { model = "gpt-4.1" },
      { model = "gpt-5", effort = "minimal" },
      { model = "gpt-5-mini", effort = "minimal" },
      { model = "gpt-5.1", effort = "none" },
      { model = "gpt-5.4", effort = "none" },
      { model = "gpt-5.1-codex", effort = "low" },
      { model = "gpt-5-pro", effort = "high" },
      { model = "gpt-5.4-pro", effort = "medium" },
      { model = "o3", effort = "low" },
      { model = "o4-mini", effort = "low" },
      { model = "gpt-6-astra", effort = "low" },
      { model = "ft:gpt-5.1:org:custom:123", effort = "none" }
    }
    for _, case in ipairs(cases) do
      local agent = OpenAI({ model = case.model, reasoning_effort = "high" })
      local conversation = Conversation(agent, context.project)
      local before = json.encode(agent:build_payload(conversation))
      local title = agent:build_title_payload("Create Tetris")
      test.equal(title.reasoning and title.reasoning.effort, case.effort, case.model)
      if case.effort and case.effort ~= "none" then
        test.equal(title.temperature, nil)
        test.equal(title.top_p, nil)
        test.equal(title.max_output_tokens, 4096)
      else
        test.equal(title.max_output_tokens, 32)
      end
      test.equal(title.model, case.model)
      test.equal(json.encode(agent:build_payload(conversation)), before)
      test.equal(agent.reasoning_effort, "high")
    end
  end)

  test.it("honors custom OpenAI title effort metadata", function()
    local agent = OpenAI({ model = "custom-reasoning-model", reasoning_effort = "high",
      model_metadata = { title_reasoning_effort = "none" } })
    test.equal(agent:build_title_payload("Create Tetris").reasoning.effort, "none")
    test.equal(agent.reasoning_effort, "high")
  end)

  test.it("recovers an idle default title using a separate non-thinking request", function(context)
    local agent = DeepSeek({ reasoning_effort = "medium" })
    local conversation = Conversation(agent, context.project)
    conversation:add("user", "Create a Tetris game", { autosave = false })
    conversation:add("assistant", "Task completed", { autosave = false })
    local count = #conversation.messages
    local sent
    http.post = function(_, _, _, options)
      sent = json.decode(options.body)
      options.on_done(true, nil, { choices = { { message = { content = "Tetris Game" },
        finish_reason = "stop" } } }, { status = 200 })
    end
    local view = PromptView({ agent = agent, conversation = conversation, backend = HttpBackend() })
    context.view = view
    test.equal(view:ensure_conversation_title(), true)
    test.equal(sent.reasoning_effort, "none")
    test.equal(sent.thinking.type, "disabled")
    test.equal(sent.max_tokens, 256)
    test.equal(conversation.title, "Tetris Game")
    test.equal(#conversation.messages, count)
    test.equal(view:ensure_conversation_title(), false)
  end)

  test.it("warns once without debug logging and recovers on a later retry", function(context)
    local agent = DeepSeek()
    local conversation = Conversation(agent, context.project)
    conversation:add("user", "Create a Tetris game", { autosave = false })
    local requests, warnings = 0, {}
    core.warn = function(format, ...) warnings[#warnings + 1] = string.format(format, ...) end
    http.post = function(_, _, _, options)
      requests = requests + 1
      options.on_done(true, nil, { choices = { { message = {
        content = requests <= 2 and "" or "Tetris Game" }, finish_reason = "stop" } } }, { status = 200 })
    end
    local view = PromptView({ agent = agent, conversation = conversation, backend = HttpBackend() })
    context.view = view
    test.equal(view:ensure_conversation_title(), true)
    test.equal(#warnings, 1)
    test.ok(warnings[1]:find("finish reason: stop", 1, true))
    test.equal(view:ensure_conversation_title(), false)
    test.equal(requests, 1)
    view.title_retry_at = 0
    view:ensure_conversation_title()
    test.equal(#warnings, 1)
    view.title_retry_at = 0
    view:ensure_conversation_title()
    test.equal(conversation.title, "Tetris Game")
    test.equal(view.title_failures, nil)
    test.equal(view.title_retry_at, nil)
  end)

  for _, family in ipairs({ "http", "anthropic" }) do
    test.it("rejects incomplete " .. family .. " title responses", function(context)
      local backend = family == "http" and HttpBackend() or AnthropicBackend()
      local agent = family == "http" and DeepSeek() or DeepSeekAnthropic()
      local conversation = Conversation(agent, context.project)
      http.post = function(_, _, _, options)
        local result = family == "http"
          and { choices = { { message = { content = "Incomplete" }, finish_reason = "length" } } }
          or { content = { { type = "text", text = "Incomplete" } }, stop_reason = "max_tokens" }
        options.on_done(true, nil, result, { status = 200 })
      end
      local success, failure
      backend:generate_conversation_title(agent, conversation, "Create Tetris", function(ok, err)
        success, failure = ok, err
      end)
      test.equal(success, false)
      test.ok(failure:find(family == "http" and "length" or "max_tokens", 1, true))
      test.equal(conversation.title, "Assistant Session")
    end)
  end
end)
