local test = require "core.test"
dofile("tests/helper.inc")
local core = require "core"
local config = require "core.config"
local http = require "core.http"
local json = require "core.json"
local common = require "core.common"
local Kimi = require "plugins.assistant.agent.kimi"
local Conversation = require "plugins.assistant.conversation"
local HttpBackend = require "plugins.assistant.backend.http"

test.describe("Kimi provider", function()
  test.before_each(function(context)
    context.post, context.request = http.post, http.request
    context.project = assistant_test_temp_path("kimi")
    common.mkdirp(context.project)
  end)
  test.after_each(function(context)
    http.post, http.request = context.post, context.request
    common.rm(context.project, true)
  end)

  test.it("uses the shared HTTP backend and configurable Moonshot authentication", function()
    local agent = Kimi({ api_key = "synthetic-key" })
    test.equal(agent.name, "kimi")
    test.equal(agent.backend, "http")
    test.equal(agent.model, "kimi-k3.1-pro")
    test.equal(agent.base_url, "https://api.moonshot.ai")
    test.equal(agent.endpoint, "/v1/chat/completions")
    test.equal(agent.api_key_env, "MOONSHOT_API_KEY")
    test.equal(agent:get_headers().Authorization, "Bearer synthetic-key")
    test.equal(agent.model_metadata.context_window, 1048576)
    test.equal(agent:has_capability("vision"), true)
    agent:configure({ model = "kimi-k3", base_url = "https://example.invalid", api_key = "another-key" })
    test.equal(agent.model, "kimi-k3")
    test.equal(agent:get_headers().Authorization, "Bearer another-key")
  end)

  test.it("uses valid K3 parameters for chat, compaction and titles", function(context)
    local agent = Kimi({ reasoning_effort = "high", options = { max_tokens = 16000 } })
    local conversation = Conversation(agent, context.project)
    conversation:add("user", "Create Tetris", { autosave = false })
    local payload = agent:build_payload(conversation)
    test.equal(payload.temperature, nil)
    test.equal(payload.top_p, nil)
    test.equal(payload.thinking, nil)
    test.equal(payload.reasoning_effort, "high")
    test.equal(payload.max_completion_tokens, 16000)
    test.equal(payload.max_tokens, nil)
    test.equal(payload.prompt_cache_key, conversation.id)
    local compact = agent:build_compact_payload(conversation)
    test.equal(compact.reasoning_effort, "high")
    test.equal(compact.temperature, nil)
    test.equal(compact.max_completion_tokens, 16000)
    local title = agent:build_title_payload("Create Tetris")
    test.equal(title.reasoning_effort, "low")
    test.equal(title.thinking, nil)
    test.equal(title.temperature, nil)
    test.equal(title.max_completion_tokens, 8192)
    test.equal(agent.reasoning_effort, "high")
  end)

  test.it("keeps the provider's default effort unless explicitly configured", function(context)
    local agent = Kimi({ reasoning_effort = "low", reasoning_effort_inherited = true })
    local conversation = Conversation(agent, context.project)
    test.equal(agent:build_payload(conversation).reasoning_effort, nil)
    test.equal(agent:display_reasoning_effort(), "max")
    agent.reasoning_effort_inherited = false
    agent.reasoning_effort = "medium"
    test.equal(agent:build_payload(conversation).reasoning_effort, "high")
    agent.reasoning_effort = "max"
    test.equal(agent:build_payload(conversation).reasoning_effort, "max")
  end)

  test.it("handles K2.6 thinking controls and context changes", function(context)
    local agent = Kimi()
    local conversation = Conversation(agent, context.project)
    agent.model = "kimi-k2.6"
    local payload = agent:build_payload(conversation)
    test.equal(agent.model_metadata.context_window, 262144)
    test.equal(conversation.options.context, 262144)
    test.equal(payload.thinking.type, "enabled")
    test.equal(payload.thinking.keep, "all")
    test.equal(payload.reasoning_effort, nil)
    local title = agent:build_title_payload("Create Tetris")
    test.equal(title.thinking.type, "disabled")
    test.equal(title.max_tokens, 256)
    agent.reasoning_effort = "none"
    test.equal(agent:build_payload(conversation).thinking.type, "disabled")
    agent.model = "kimi-k3"
    test.equal(agent:build_payload(conversation).reasoning_effort, "low")
    test.equal(conversation.options.context, 1048576)
  end)

  test.it("does not send unsupported thinking controls to K2.7", function(context)
    local agent = Kimi({ model = "kimi-k2.7-code", reasoning_effort = "none" })
    local conversation = Conversation(agent, context.project)
    local payload = agent:build_payload(conversation)
    test.equal(payload.thinking, nil)
    test.equal(payload.reasoning_effort, nil)
    test.equal(payload.temperature, nil)
    test.equal(agent:build_title_payload("Create Tetris").max_tokens, 8192)
    local custom = Kimi({ options = { context = 32000 } })
    custom.model = "kimi-k2.6"
    custom:build_payload(Conversation(custom, context.project))
    test.equal(custom.options.context, 32000)
  end)

  for _, streaming in ipairs({ false, true }) do
    test.it("replays reasoning through HTTP tool rounds (stream=" .. tostring(streaming) .. ")", function(context)
      local agent = Kimi({ stream = streaming, reasoning_effort = "low" })
      agent:register_tool("read", { params = { { name = "path", type = "string" } },
        callback = function(path) return "synthetic result: " .. path end })
      agent.tool_requires_approval = function() return false end
      local conversation = Conversation(agent, context.project)
      conversation:add("user", "Inspect the synthetic result", { autosave = false })
      local rounds, second_payload, response, failure = 0
      local function respond(options)
        rounds = rounds + 1
        if rounds > 1 then second_payload = json.decode(options.body) end
        local call = { id = "kimi_read", index = 0, type = "function",
          ["function"] = { name = "read", arguments = '{"path":"sample"}' } }
        local message = rounds == 1 and { content = "", reasoning_content = "synthetic reasoning",
          tool_calls = { call } } or { content = "done" }
        if streaming then
          options.on_header({ status = 200 })
          options.on_chunk("data: " .. json.encode({ choices = { { delta = message,
            finish_reason = rounds == 1 and "tool_calls" or "stop" } } }) .. "\n\n")
          options.on_chunk("data: [DONE]\n\n")
          options.on_done(true, nil, nil, { status = 200 })
        else
          options.on_done(true, nil, { choices = { { message = message } } }, { status = 200 })
        end
      end
      http.post = function(_, _, _, options) respond(options) end
      http.request = function(_, _, options) respond(options) end
      local backend = HttpBackend()
      backend:send(agent, conversation, function(ok, err, text, meta)
        if not ok then failure = err end
        if meta and meta.done then response = text end
      end)
      local deadline = system.get_time() + 3
      while backend.active and system.get_time() < deadline do coroutine.yield(0.01) end
      test.equal(failure, nil)
      test.equal(response, "done")
      test.equal(rounds, 2)
      local reasoning
      for _, message in ipairs(second_payload.messages) do
        if message.tool_calls then reasoning = message.reasoning_content end
      end
      test.equal(reasoning, "synthetic reasoning")
    end)
  end
end)
