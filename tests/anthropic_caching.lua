local test = require "core.test"
dofile("tests/helper.inc")
local core = require "core"
local config = require "core.config"
local http = require "core.http"
local json = require "core.json"
local Anthropic = require "plugins.assistant.agent.anthropic"
local DeepSeek = require "plugins.assistant.agent.deepseek_anthropic"
local Backend = require "plugins.assistant.backend.anthropic"
local Conversation = require "plugins.assistant.conversation"
local agent_config = require "plugins.assistant.agent_config"

local function conversation(agent)
  local value = Conversation(agent, core.root_project().path)
  value.save = function() end
  value:add("user", "Synthetic cache request", { autosave = false })
  return value
end

local function event(name, value)
  return "event: " .. name .. "\ndata: " .. json.encode(value) .. "\n\n"
end

test.describe("Anthropic automatic prompt caching", function()
  test.before_each(function(context)
    context.post, context.request = http.post, http.request
    context.fetch = config.plugins.assistant.fetch_model_metadata
    config.plugins.assistant.fetch_model_metadata = false
  end)
  test.after_each(function(context)
    http.post, http.request = context.post, context.request
    config.plugins.assistant.fetch_model_metadata = context.fetch
  end)

  test.it("defaults to short retention and exposes all choices in settings", function()
    local agent = Anthropic()
    test.equal(agent_config.resolve("anthropic", {}).cache_retention, "short")
    test.equal(agent.cache_retention, "short")
    local payload = agent:build_payload(conversation(agent))
    test.equal(payload.cache_control.type, "ephemeral")
    test.equal(payload.cache_control.ttl, nil)
    local found
    for _, field in ipairs(agent_config.get_agent_spec("anthropic")) do
      if field.path == "anthropic.cache_retention" then found = field end
    end
    test.ok(found)
    test.equal(found.default, "short")
    test.equal(#found.values, 3)
    agent_config.apply(agent, { agents = { anthropic = { cache_retention = "long" } } })
    test.equal(agent:conversation_cache_control().ttl, "1h")
    test.equal(pcall(function() Anthropic({ cache_retention = false }) end), false)
  end)

  test.it("applies retention changes without changing messages or reasoning", function()
    local agent = Anthropic({ reasoning_effort = "high" })
    local history = conversation(agent)
    local initial = agent:build_payload(history)
    agent:configure({ cache_retention = "long" })
    local longer = agent:build_payload(history)
    test.equal(longer.cache_control.ttl, "1h")
    test.equal(json.encode(longer.messages), json.encode(initial.messages))
    test.equal(longer.system, initial.system)
    test.equal(longer.output_config.effort, "high")
    agent:configure({})
    test.equal(agent.cache_retention, "long")
    agent:configure({ cache_retention = "none" })
    test.equal(agent:build_payload(history).cache_control, nil)
    test.equal(pcall(function() agent:configure({ cache_retention = "invalid" }) end), false)
    test.equal(agent.cache_retention, "none")
  end)

  test.it("gates caching on the effective destination and explicit capability", function()
    for _, base in ipairs({ "http://api.anthropic.com", "https://api.anthropic.com.example",
      "https://api.anthropic.com@other.example", "https://other.example", "https://api.anthropic.com/proxy" }) do
      test.equal(Anthropic({ base_url = base }):conversation_cache_control(), nil)
    end
    test.ok(Anthropic({ base_url = "https://api.anthropic.com/" }):conversation_cache_control())
    test.ok(Anthropic({ base_url = "https://api.anthropic.com:443" }):conversation_cache_control())
    test.equal(Anthropic({ endpoint = "https://other.example/v1/messages" }):conversation_cache_control(), nil)
    test.ok(Anthropic({ base_url = "https://other.example", endpoint = "https://api.anthropic.com/v1/messages" }):conversation_cache_control())
    local agent = Anthropic({ base_url = "https://compatible.example" })
    agent:configure({ capabilities = { automatic_prompt_caching = true }, cache_retention = "long" })
    test.equal(agent:conversation_cache_control().ttl, "1h")
    agent:configure({ capabilities = { automatic_prompt_caching = false } })
    test.equal(agent:conversation_cache_control(), nil)
    test.equal(Anthropic({ capabilities = { automatic_prompt_caching = false } }):conversation_cache_control(), nil)
  end)

  test.it("never sends native cache controls to DeepSeek or auxiliary requests", function()
    for _, retention in ipairs({ "none", "short", "long" }) do
      local agent = Anthropic({ cache_retention = retention })
      test.equal(agent:build_title_payload("Synthetic title").cache_control, nil)
      test.equal(agent:build_compact_payload(conversation(agent)).cache_control, nil)
      local deepseek = DeepSeek({ cache_retention = retention,
        capabilities = { automatic_prompt_caching = true } })
      deepseek:configure({ cache_retention = retention })
      test.equal(deepseek:build_payload(conversation(deepseek)).cache_control, nil)
      test.equal(deepseek:build_title_payload("Synthetic title").cache_control, nil)
      test.equal(deepseek:build_compact_payload(conversation(deepseek)).cache_control, nil)
    end
  end)

  test.it("recognizes cache-only partial usage without dropping counters", function()
    local agent = Anthropic()
    test.equal(agent:parse_usage({ cache_read_input_tokens = 1200 }).total_tokens, 1200)
    test.equal(agent:parse_usage({ usage = { cache_creation_input_tokens = 900 } }).total_tokens, 900)
    local usage = agent:parse_usage({ input_tokens = 10, output_tokens = 20,
      cache_creation_input_tokens = 1000, cache_read_input_tokens = 2000 })
    test.equal(usage.total_tokens, 3030)
    test.equal(usage.cache_creation_input_tokens, 1000)
    test.equal(usage.cache_read_input_tokens, 2000)
  end)

  for _, stream in ipairs({ false, true }) do
    for _, stop_reason in ipairs({ "tool_use", "pause_turn" }) do
      local streaming, reason = stream, stop_reason
      test.it("keeps caching through " .. reason .. " with streaming " .. tostring(streaming), function()
        local agent = Anthropic({ stream = streaming, cache_retention = "long" })
        local history = conversation(agent)
        local calls, executed, final = 0, 0
        agent.tools = { time = { description = "Synthetic tool", params = {}, read_only = true, callback = function() end } }
        agent.tool_names_for_mode = function() return { "time" } end
        agent.execute_tool = function()
          executed = executed + 1
          return true, "synthetic result"
        end
        local function response(options)
          calls = calls + 1
          local payload = json.decode(options.body)
          test.equal(payload.cache_control.type, "ephemeral")
          test.equal(payload.cache_control.ttl, "1h")
          test.equal(payload.stream, streaming)
          if calls == 2 then
            local last = payload.messages[#payload.messages].content[1]
            test.equal(last.type, reason == "tool_use" and "tool_result" or "server_tool_use")
          end
          local block = calls == 1
            and { type = reason == "tool_use" and "tool_use" or "server_tool_use",
              id = "synthetic-call", name = "time", input = {} }
            or { type = "text", text = "Complete" }
          local usage = { input_tokens = 10, output_tokens = 20,
            cache_creation_input_tokens = 1000, cache_read_input_tokens = 2000 }
          if streaming then
            options.on_header({ status = 200 })
            options.on_chunk(event("message_start", { message = { usage = usage } }))
            options.on_chunk(event("content_block_start", { index = 0, content_block = block }))
            options.on_chunk(event("content_block_stop", { index = 0 }))
            options.on_chunk(event("message_delta", { delta = { stop_reason = calls == 1 and reason or "end_turn" },
              usage = { output_tokens = 30, cache_read_input_tokens = 2000 } }))
            options.on_chunk(event("message_stop", {}))
            options.on_done(true, nil, nil, { status = 200 })
          else
            options.on_done(true, nil, { content = { block }, usage = usage,
              stop_reason = calls == 1 and reason or "end_turn" }, { status = 200 })
          end
        end
        http.request = function(_, _, options) response(options) end
        http.post = function(_, _, _, options) response(options) end
        Backend():send(agent, history, function(ok, err, text, meta)
          test.equal(ok, true, err)
          if meta and meta.done then final = text end
        end)
        coroutine.yield(0.2)
        test.equal(calls, 2)
        test.equal(executed, reason == "tool_use" and 1 or 0)
        test.equal(final, "Complete")
        test.equal(history.usage.cache_read_input_tokens, 2000)
        test.equal(history.usage.cache_creation_input_tokens, 1000)
        test.equal(history.usage.total_tokens, streaming and 3040 or 3030)
      end)
    end
  end
end)
