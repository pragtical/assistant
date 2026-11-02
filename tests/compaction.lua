local test = require "core.test"
dofile("tests/helper.inc")
local common = require "core.common"
local config = require "core.config"
local http = require "core.http"
local Conversation = require "plugins.assistant.conversation"
local PromptView = require "plugins.assistant.promptview"
local Ollama = require "plugins.assistant.agent.ollama"
local OpenAI = require "plugins.assistant.agent.openai"
local Anthropic = require "plugins.assistant.agent.anthropic"
local HttpBackend = require "plugins.assistant.backend.http"
local AnthropicBackend = require "plugins.assistant.backend.anthropic"

local function conversation(context)
  local result = Conversation(Ollama(), context.project)
  result:add("user", "First request", { autosave = false })
  return result
end

test.describe("assistant checkpoint compaction", function()
  test.before_each(function(context)
    context.project = assistant_test_temp_path("checkpoint")
    common.mkdirp(context.project)
    context.config, context.post = config.plugins.assistant, http.post
    config.plugins.assistant = common.merge({}, context.config)
    config.plugins.assistant.verbose_tool_calling = false
    config.plugins.assistant.auto_compact = true
    config.plugins.assistant.auto_compact_threshold = 0.85
    config.plugins.assistant.auto_compact_min_input_tokens = 0
    config.plugins.assistant.auto_compact_max_input_tokens = 0
    config.plugins.assistant.auto_compact_min_new_messages = 0
  end)
  test.after_each(function(context)
    config.plugins.assistant, http.post = context.config, context.post
    common.rm(context.project, true)
  end)

  test.test("retains recent exact user requests without replaying historical tool preambles", function(context)
    local value = conversation(context)
    value:add("assistant", "OLD_PREAMBLE", { autosave = false })
    value:add("tool_call", "Old call", { autosave = false })
    value:add("tool_result", "Old result", { autosave = false })
    value:add("user", "Keep exact_identifier and /exact/path", { autosave = false })
    value:record_local_compaction("Work completed; exact verification is still pending.")
    local encoded = require("core.json").encode(value:to_provider_messages())
    test.equal(encoded:find("OLD_PREAMBLE", 1, true), nil)
    test.equal(encoded:find("Keep exact_identifier and /exact/path", 1, true) ~= nil, true)
    test.equal(encoded:find("not a new request or a grant of permission", 1, true) ~= nil, true)
    test.equal(value:to_markdown():find("OLD_PREAMBLE", 1, true) ~= nil, true)
  end)

  test.test("recompacts the checkpoint plus new context, not the original transcript", function(context)
    local value = conversation(context)
    value:add("assistant", "OBSOLETE_RAW_OUTPUT", { autosave = false })
    value:record_local_compaction("PREVIOUS_CHECKPOINT")
    value:add("user", "NEW_REQUEST", { autosave = false })
    value:add("tool_result", "HIDDEN_TOOL_RESULT", { autosave = false })
    local source = value:to_compaction_markdown()
    test.equal(source:find("OBSOLETE_RAW_OUTPUT", 1, true), nil)
    test.equal(source:find("PREVIOUS_CHECKPOINT", 1, true) ~= nil, true)
    test.equal(source:find("NEW_REQUEST", 1, true) ~= nil, true)
    test.equal(source:find("HIDDEN_TOOL_RESULT", 1, true) ~= nil, true)
    test.equal(source:find("Runtime environment:", 1, true), nil)
    for _, agent in ipairs({ Ollama(), OpenAI(), Anthropic() }) do
      local payload = require("core.json").encode(agent:build_compact_payload(value))
      test.equal(payload:find("OBSOLETE_RAW_OUTPUT", 1, true), nil)
      test.equal(payload:find("PREVIOUS_CHECKPOINT", 1, true) ~= nil, true)
      test.equal(payload:find("Pending user requests and next steps", 1, true) ~= nil, true)
    end
  end)

  test.test("bounds retained requests but never truncates the latest user request", function(context)
    local value = conversation(context)
    for index = 1, 5 do value:add("user", "request-" .. index, { autosave = false }) end
    value:record_local_compaction("Summary")
    test.equal(value.local_compaction.retained_message_count, 3)
    local huge = string.rep("x", 13000)
    value:add("user", huge, { autosave = false })
    value:record_local_compaction("Another summary")
    test.equal(value.local_compaction.retained_message_count, 1)
    local messages = value:to_provider_messages()
    test.equal(messages[#messages].content, huge)
    test.equal(Conversation.load(value.id, context.project).local_compaction.retained_message_count, 1)
  end)

  test.test("includes the latest plan state when summarizing an earlier checkpoint", function(context)
    local value = conversation(context)
    value.assistant_plan = { items = { { step = "Finish the backend", status = "in_progress" } } }
    value:record_local_compaction("Earlier work")
    test.ok(value.local_compaction.summary:find("Finish the backend (in_progress)", 1, true))
    value.assistant_plan.items[1].status = "completed"
    local source = value:to_compaction_markdown()
    test.ok(source:find("## Latest task plan state", 1, true))
    test.ok(source:find("Finish the backend (completed)", 1, true))
    value:record_local_compaction("The backend work is finished.")
    test.equal(value.local_compaction.summary, "The backend work is finished.")
  end)

  test.test("invalidates pre-compaction usage rather than treating summarizer usage as context", function(context)
    local value = conversation(context)
    value:set_usage({ total_tokens = 900000, context = 1000000 })
    value:record_local_compaction("Summary", { usage = { total_tokens = 1234 } })
    test.equal(value.usage, nil)
    test.equal(value.local_compaction.usage.total_tokens, 1234)
  end)

  for _, provider in ipairs({
    { name = "HTTP", backend = HttpBackend, agent = Ollama,
      result = { choices = { { message = { content = "Checkpoint summary" } } } } },
    { name = "Anthropic", backend = AnthropicBackend, agent = Anthropic,
      result = { content = { { type = "text", text = "Checkpoint summary" } } } }
  }) do
    test.test(provider.name .. " keeps messages appended while compaction was pending", function(context)
      local options, ok_value
      http.post = function(_, _, _, request) options = request end
      local value = conversation(context)
      local cutoff = #value.messages
      provider.backend():local_compact(provider.agent(), value, function(ok) ok_value = ok end)
      value:add("user", "Arrived during compaction", { autosave = false })
      options.on_done(true, nil, provider.result, { status = 200 })
      test.equal(ok_value, true)
      test.equal(value.local_compaction.message_count, cutoff)
      local messages = value:to_provider_messages()
      test.equal(messages[#messages].content, "Arrived during compaction")
    end)

    test.test(provider.name .. " rejects stale compaction without replacing history", function(context)
      local options, ok_value
      http.post = function(_, _, _, request) options = request end
      local value = conversation(context)
      value:add("assistant", "Original ending", { autosave = false })
      provider.backend():local_compact(provider.agent(), value, function(ok) ok_value = ok end)
      value.messages[3].message = "Edited while summarizing"
      options.on_done(true, nil, provider.result, { status = 200 })
      test.equal(ok_value, false)
      test.equal(value.local_compaction, nil)
      test.equal(value.messages[3].message, "Edited while summarizing")
    end)

    test.test(provider.name .. " refuses compaction with unresolved tool calls", function(context)
      local requested, ok_value = false, nil
      http.post = function() requested = true end
      local value = conversation(context)
      value:add("tool_call", "Pending", { meta = { call = { id = "pending", name = "read" } }, autosave = false })
      provider.backend():local_compact(provider.agent(), value, function(ok) ok_value = ok end)
      test.equal(ok_value, false)
      test.equal(requested, false)
      test.equal(value.local_compaction, nil)
    end)
  end

  local function auto_compacts(context, used, ceiling, window)
    config.plugins.assistant.auto_compact_max_input_tokens = ceiling == nil and 200000 or ceiling
    local agent = Ollama()
    local value = Conversation(agent, context.project)
    if window == false then
      agent.options.context, agent.model_metadata.context_window, value.options.context = nil, nil, nil
      value:set_usage({ total_tokens = used })
    else
      value:set_usage({ total_tokens = used, context = window or 1000000 })
    end
    local compacted = false
    local view = PromptView({ agent = agent, conversation = value, backend = {
      local_compact = function(_, _, _, callback) compacted = true; callback(true) end,
      send = function() end
    } })
    view:dispatch_prompt_turn("Continue the task")
    return compacted
  end

  test.test("does not compact a million-token context at 700k used by default", function(context)
    test.equal(auto_compacts(context, 700000), false)
  end)
  test.test("compacts a million-token context at the configured 85 percent threshold", function(context)
    test.equal(auto_compacts(context, 850000), true)
  end)
  test.test("ignores absolute ceilings when the context window is known", function(context)
    test.equal(auto_compacts(context, 250000, 200000), false)
    test.equal(auto_compacts(context, 700000, 200000), false)
    test.equal(auto_compacts(context, 850000, 200000), true)
  end)
  test.test("keeps the 200k fallback only when the context window is unknown", function(context)
    test.equal(auto_compacts(context, 199999, nil, false), false)
    test.equal(auto_compacts(context, 200000, nil, false), true)
  end)
  test.test("honors a custom ceiling even when the context window is unknown", function(context)
    test.equal(auto_compacts(context, 250000, 300000, false), false)
    test.equal(auto_compacts(context, 300000, 300000, false), true)
  end)
  test.test("does not invent token usage when none was reported", function(context)
    test.equal(auto_compacts(context, nil, 0, false), false)
  end)
  test.test("zero disables only the unknown-window fallback", function(context)
    test.equal(auto_compacts(context, 900000, 0, false), false)
    test.equal(auto_compacts(context, 850000, 0), true)
  end)
  test.test("uses the configured percentage rather than a fixed 85 percent", function(context)
    config.plugins.assistant.auto_compact_threshold = 0.7
    test.equal(auto_compacts(context, 699999, 100000), false)
    test.equal(auto_compacts(context, 700000, 100000), true)
  end)
  test.test("does not let the fallback minimum disable compaction on small known windows", function(context)
    config.plugins.assistant.auto_compact_min_input_tokens = 50000
    test.equal(auto_compacts(context, 9000, 200000, 10000), true)
  end)
end)
