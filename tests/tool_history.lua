local test = require "core.test"
dofile("tests/helper.inc")
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local json = require "core.json"
local jsonutil = require "plugins.assistant.jsonutil"
local http = require "core.http"
local Conversation = require "plugins.assistant.conversation"
local tools = require "plugins.assistant.tools"
local Ollama = require "plugins.assistant.agent.ollama"
local OpenAI = require "plugins.assistant.agent.openai"
local Anthropic = require "plugins.assistant.agent.anthropic"
local DeepSeek = require "plugins.assistant.agent.deepseek_anthropic"

local providers = {
  { name = "chat", create = Ollama }, { name = "responses", create = OpenAI },
  { name = "anthropic", create = Anthropic }, { name = "deepseek-anthropic", create = DeepSeek }
}
local large = string.rep("history-must-stay-identical-", 4000)

local function same(a, b)
  if type(a) ~= type(b) then return false end
  if type(a) ~= "table" then return a == b end
  for key, value in pairs(a) do if not same(value, b[key]) then return false end end
  for key in pairs(b) do if a[key] == nil then return false end end
  return true
end

local function history(agent, project)
  local conversation = Conversation(agent, project)
  conversation.refresh_context = function() end
  conversation.refresh_environment_context = function() end
  return conversation
end

local function append_exchange(agent, conversation, name, id)
  local call = { id = id, call_id = id, name = name,
    arguments = { path = "sample.txt", content = large, patch = large, url = "https://example.com" } }
  call.arguments_text = json.encode(call.arguments)
  conversation:add("tool_call", "Call", { autosave = false, meta = {
    call = call, provider_message = agent:tool_call_provider_message({ call }) } })
  local messages = agent:tool_result_provider_messages(call, large)
  conversation:add("tool_result", "Display preview", { autosave = false, meta = {
    call = call, status = "ok", provider_message = messages[1], provider_messages = messages } })
end

test.describe("stable tool history", function()
  test.before_each(function(ctx)
    ctx.project = assistant_test_temp_path("stable-tool-history")
    common.mkdirp(ctx.project)
    ctx.config, ctx.post = config.plugins.assistant, http.post
    ctx.thread, ctx.background = core.add_thread, core.add_background_thread
    config.plugins.assistant = common.merge({}, ctx.config)
    config.plugins.assistant.fetch_model_metadata = false
  end)
  test.after_each(function(ctx)
    config.plugins.assistant, http.post = ctx.config, ctx.post
    core.add_thread, core.add_background_thread = ctx.thread, ctx.background
    common.rm(ctx.project, true)
  end)

  for _, provider in ipairs(providers) do
    test.it(provider.name .. " appends plan updates without rewriting earlier requests", function(ctx)
      local agent = tools.register_agent_tools(provider.create())
      local conversation = history(agent, ctx.project)
      conversation:add("user", "Complete the task", { autosave = false })
      for index, statuses in ipairs({ { "in_progress", "pending" }, { "completed", "in_progress" },
        { "completed", "completed" } }) do
        local before = agent:build_payload(conversation)
        local prefix = {}
        for i, message in ipairs(before.messages or before.input) do prefix[i] = jsonutil.encode(message) end
        local plan = { explanation = "Task checklist", items = {
          { step = "Implement", status = statuses[1] }, { step = "Verify", status = statuses[2] } } }
        local call = { id = "plan-" .. index, call_id = "plan-" .. index, name = "update_plan",
          arguments = { explanation = plan.explanation, plan = plan.items } }
        call.arguments_text = jsonutil.encode(call.arguments)
        conversation.assistant_plan = plan
        conversation:add("tool_call", "Plan update", { autosave = false, meta = {
          call = call, provider_message = agent:tool_call_provider_message({ call }) } })
        conversation:add("assistant", "UI checklist", { autosave = false, meta = { plan_update = true } })
        local results = agent:tool_result_provider_messages(call, "plan updated")
        conversation:add("tool_result", "Plan updated", { autosave = false, meta = {
          call = call, provider_message = results[1], provider_messages = results } })
        local after = agent:build_payload(conversation)
        test.equal(after.system, before.system)
        test.equal(after.instructions, before.instructions)
        local messages = after.messages or after.input
        for i, encoded in ipairs(prefix) do test.equal(jsonutil.encode(messages[i]), encoded) end
        test.ok(jsonutil.encode(messages):find("update_plan", 1, true))
        test.equal(jsonutil.encode(messages):find("UI checklist", 1, true), nil)
        conversation:add("assistant", "Progress recorded", { autosave = false })
        conversation:add("user", "Continue", { autosave = false })
      end
    end)

    test.it(provider.name .. " preserves complete large results", function()
      local agent = tools.register_agent_tools(provider.create())
      local message = agent:tool_result_provider_message({ id = "full", call_id = "full", name = "read" }, large)
      local result = message.output or (type(message.content) == "table" and message.content[1].content) or message.content
      test.ok(result:find(large, 1, true))
    end)

    test.it(provider.name .. " keeps completed exchanges as an unchanged request prefix", function(ctx)
      local agent = tools.register_agent_tools(provider.create())
      local conversation = history(agent, ctx.project)
      conversation:add("user", "Initial request", { autosave = false })
      for index, name in ipairs({ "read", "write", "apply_patch", "web_fetch" }) do
        append_exchange(agent, conversation, name, "history-" .. index)
      end
      conversation:add("assistant", "First task completed", { autosave = false })
      local before = agent:build_payload(conversation)
      local prefix = before.messages or before.input
      local encoded = json.encode(prefix)
      test.ok(encoded:find(large, 1, true))
      local tool_outputs = 0
      for _, message in ipairs(prefix) do
        if message.role == "tool" or message.type == "function_call_output" then tool_outputs = tool_outputs + 1 end
        for _, block in ipairs(type(message.content) == "table" and message.content or {}) do
          if block.type == "tool_result" then tool_outputs = tool_outputs + 1 end
        end
      end
      test.equal(tool_outputs, 4, "Completed tool exchanges must not become summaries or file snapshots")
      conversation:add("user", "Next request", { autosave = false })
      local after = agent:build_payload(conversation)
      local messages = after.messages or after.input
      for index, message in ipairs(prefix) do test.equal(json.encode(messages[index]), json.encode(message)) end
      test.equal(json.encode(prefix), encoded, "Building a later request must not mutate earlier payloads")
    end)

    test.it(provider.name .. " retains full tool history through session save and resume", function(ctx)
      local agent = tools.register_agent_tools(provider.create())
      local conversation = history(agent, ctx.project)
      append_exchange(agent, conversation, "write", "saved-call")
      conversation:add("assistant", "Completed", { autosave = false })
      test.equal(conversation:save(), true)
      local restored = assert(Conversation.load(conversation.id, ctx.project))
      restored.refresh_context, restored.refresh_environment_context = conversation.refresh_context, conversation.refresh_environment_context
      local before, after = agent:build_payload(conversation), agent:build_payload(restored)
      test.ok(same(after.messages or after.input, before.messages or before.input), "Resumed tool exchanges must retain all fields and full text")
      test.ok(json.encode(after):find(large, 1, true))
    end)
  end

  for _, provider in ipairs({ { name = "http", create = Ollama }, { name = "anthropic", create = Anthropic } }) do
    test.it(provider.name .. " never rewrites a consumed tool result on turn completion", function(ctx)
      core.add_thread = function(fn) fn(); return "test" end
      core.add_background_thread = core.add_thread
      local agent = provider.create({ stream = false })
      agent:register_tool("read", { read_only = true, callback = function() return large end,
        params = { { name = "path", type = "string" } } })
      local conversation = history(agent, ctx.project)
      conversation:add("user", "Read a file", { autosave = false })
      local backend = require("plugins.assistant.backend." .. provider.name)()
      local requests, bodies, failures = 0, {}, {}
      http.post = function(_, _, _, options)
        requests = requests + 1
        bodies[requests] = json.decode(options.body)
        local result
        if provider.name == "anthropic" then
          result = { stop_reason = requests == 1 and "tool_use" or "end_turn", content = requests == 1
            and { { type = "tool_use", id = "full-call", name = "read", input = { path = "sample.txt" } } }
            or { { type = "text", text = "Completed" } } }
        else
          result = { choices = { { message = requests == 1 and { content = "", tool_calls = {
            { id = "full-call", type = "function", ["function"] = { name = "read", arguments = '{"path":"sample.txt"}' } }
          } } or { content = "Completed" } } } }
        end
        options.on_done(true, nil, result, { status = 200 })
      end
      local function callback(ok, err) if not ok then failures[#failures + 1] = err end end
      backend:send(agent, conversation, callback)
      test.equal(#failures, 0, failures[1])
      test.equal(requests, 2)
      local saved
      for _, message in ipairs(conversation.messages) do
        if message.role == "tool_result" then saved = json.encode(message.meta.provider_messages) end
      end
      test.ok(saved and saved:find(large, 1, true))
      conversation:add("user", "Continue with another task", { autosave = false })
      backend:send(agent, conversation, callback)
      test.equal(#failures, 0, failures[1])
      test.equal(requests, 3)
      test.ok(json.encode(bodies[3]):find(large, 1, true))
      for _, message in ipairs(conversation.messages) do
        if message.role == "tool_result" then test.equal(json.encode(message.meta.provider_messages), saved) end
      end
      backend:cancel()
    end)
  end
end)
