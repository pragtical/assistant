local test = require "core.test"
dofile("tests/helper.inc")
local common = require "core.common"
local jsonutil = require "plugins.assistant.jsonutil"
local Conversation = require "plugins.assistant.conversation"

local function write(project, text)
  local file = assert(io.open(project .. "/AGENTS.md", "wb"))
  file:write(text)
  file:close()
end

local function messages(payload)
  return payload.messages or payload.input
end

local function assert_prefix(before, after)
  test.equal(after.system, before.system)
  test.equal(after.instructions, before.instructions)
  for index, message in ipairs(messages(before)) do
    test.equal(jsonutil.encode(messages(after)[index]), jsonutil.encode(message))
  end
end

test.describe("append-only instruction context", function()
  test.before_each(function(ctx)
    ctx.project = assistant_test_temp_path("instruction-context")
    common.mkdirp(ctx.project)
  end)
  test.after_each(function(ctx) common.rm(ctx.project, true) end)

  for _, provider in ipairs({ "ollama", "openai", "anthropic", "deepseek_anthropic" }) do
    test.it(provider .. " preserves prefixes across instruction edits, deletion, restoration and resume", function(ctx)
      local agent = require("plugins.assistant.agent." .. provider)()
      write(ctx.project, "ORIGINAL_PROJECT_RULE")
      local conversation = Conversation(agent, ctx.project)
      conversation:add("user", "Continue the task", { autosave = false })
      local before = agent:build_payload(conversation)
      for _, rule in ipairs({ "UPDATED_PROJECT_RULE", "", "RESTORED_PROJECT_RULE" }) do
        if rule == "" then os.remove(ctx.project .. "/AGENTS.md") else write(ctx.project, rule) end
        local after = agent:build_payload(conversation)
        assert_prefix(before, after)
        test.equal(#messages(after), #messages(before) + 1)
        local last = messages(after)[#messages(after)]
        test.equal(last.role, "user")
        local text = type(last.content) == "table" and last.content[1].text or last.content
        test.ok(text:find(rule == "" and "no longer apply" or rule, 1, true))
        test.equal(conversation:to_markdown():find("PROJECT_RULE", 1, true), nil)
        test.equal(jsonutil.encode(agent:build_payload(conversation)), jsonutil.encode(after))
        test.equal(conversation:save(), true)
        conversation = assert(Conversation.load(conversation.id, ctx.project))
        local resumed = agent:build_payload(conversation)
        test.equal(jsonutil.encode(resumed), jsonutil.encode(after))
        before = resumed
      end
    end)

    test.it(provider .. " appends assistant guidance changes using a supported role", function(ctx)
      local agent = require("plugins.assistant.agent." .. provider)()
      local original = agent.get_role_message
      local custom = "CUSTOM_GUIDANCE_ONE"
      agent.get_role_message = function(self, ...) return original(self, ...) .. "\n" .. custom end
      local conversation = Conversation(agent, ctx.project)
      conversation:add("user", "Continue", { autosave = false })
      local before = agent:build_payload(conversation)
      custom = "CUSTOM_GUIDANCE_TWO"
      local after = agent:build_payload(conversation)
      assert_prefix(before, after)
      local last = messages(after)[#messages(after)]
      test.equal(last.role, provider == "openai" and "developer" or "user")
      local text = type(last.content) == "table" and last.content[1].text or last.content
      test.ok(text:find(custom, 1, true))
      test.equal(jsonutil.encode(agent:build_payload(conversation)), jsonutil.encode(after))
      test.equal(conversation:save(), true)
      local loaded = assert(Conversation.load(conversation.id, ctx.project))
      test.equal(jsonutil.encode(agent:build_payload(loaded)), jsonutil.encode(after))
      local fallback = require("plugins.assistant.agent.ollama")()
      fallback.get_role_message = agent.get_role_message
      local converted = fallback:provider_messages_for_conversation(loaded)
      for _, message in ipairs(converted) do test.not_equal(message.role, "developer") end
      conversation:record_local_compaction("Checkpoint with current guidance")
      local checkpoint = agent:build_payload(conversation)
      test.ok(jsonutil.encode(messages(checkpoint)):find("CUSTOM_GUIDANCE_TWO", 1, true))
      custom = "CUSTOM_GUIDANCE_THREE"
      local updated = agent:build_payload(conversation)
      assert_prefix(checkpoint, updated)
      test.ok(jsonutil.encode(messages(updated)):find(custom, 1, true))
    end)

    test.it(provider .. " keeps checkpoint instruction context stable after later updates", function(ctx)
      local agent = require("plugins.assistant.agent." .. provider)()
      write(ctx.project, "OLD_PROJECT_RULE")
      local conversation = Conversation(agent, ctx.project)
      write(ctx.project, "CHECKPOINT_PROJECT_RULE")
      conversation:refresh_context(agent)
      conversation:add("user", "Continue", { autosave = false })
      conversation:record_local_compaction("Work checkpoint")
      local before = agent:build_payload(conversation)
      local encoded = jsonutil.encode(messages(before))
      test.ok(encoded:find("CHECKPOINT_PROJECT_RULE", 1, true))
      test.equal(encoded:find("OLD_PROJECT_RULE", 1, true), nil)
      write(ctx.project, "AFTER_CHECKPOINT_RULE")
      local after = agent:build_payload(conversation)
      assert_prefix(before, after)
      test.ok(jsonutil.encode(messages(after)):find("AFTER_CHECKPOINT_RULE", 1, true))
      test.equal(conversation:save(), true)
      local loaded = assert(Conversation.load(conversation.id, ctx.project))
      test.equal(jsonutil.encode(agent:build_payload(loaded)), jsonutil.encode(after))
    end)
  end
end)
