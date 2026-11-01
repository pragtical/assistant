local test = require "core.test"
dofile("tests/helper.inc")
local common = require "core.common"
local json = require "core.json"
local Conversation = require "plugins.assistant.conversation"
local Ollama = require "plugins.assistant.agent.ollama"
local OpenAI = require "plugins.assistant.agent.openai"
local Anthropic = require "plugins.assistant.agent.anthropic"
local context = require "plugins.assistant.tool_context"
local tools = require "plugins.assistant.tools"
local router = require "plugins.assistant.tool_router"

local function add(value, role, text, meta)
  value:add(role, text, { meta = meta, autosave = false })
  return #value.messages
end

local function page(value, query, offset, limit, text_offset, end_index)
  local ok, result = context.with_active_conversation(value, function()
    return tools.conversation_history(query, offset, limit, text_offset, end_index)
  end)
  test.equal(ok, true)
  test.equal(#result <= 16000, true)
  return json.decode(result), result
end

test.describe("assistant conversation history tool", function()
  test.before_each(function(state)
    state.root = assistant_test_temp_path("history-tool")
    common.mkdirp(state.root)
    state.value = Conversation(Ollama(), state.root)
  end)
  test.after_each(function(state) common.rm(state.root, true) end)

  test.test("requires an executing conversation rather than consulting the focused UI", function()
    local ok, err = tools.conversation_history()
    test.equal(ok, false)
    test.equal(err:find("requires an active conversation", 1, true) ~= nil, true)
  end)

  test.test("searches literal text and returns stable original message indexes", function(state)
    add(state.value, "user", "Find axb")
    local expected = add(state.value, "assistant", "Read A.B in /exact/path")
    local result = page(state.value, "a.b")
    test.equal(#result.messages, 1)
    test.equal(result.messages[1].index, expected)
    test.equal(result.messages[1].text, "Read A.B in /exact/path")
    test.equal(result.has_more, false)
  end)

  test.test("hides system, provider-only, secret and raw metadata content", function(state)
    add(state.value, "system", "HIDDEN_SYSTEM")
    add(state.value, "user", "HIDDEN_PROVIDER", { provider_only = true })
    add(state.value, "user", "HIDDEN_ENV", { environment_context = true })
    add(state.value, "assistant", "HIDDEN_CONTEXT", { contextual = true })
    add(state.value, "user", "HIDDEN_SECRET", { is_secret = true })
    add(state.value, "assistant", "Visible answer", { provider_reasoning_content = "HIDDEN_REASONING",
      provider_message = { api_key = "HIDDEN_RAW" } })
    local result, encoded = page(state.value)
    test.equal(encoded:find("HIDDEN_", 1, true), nil)
    test.equal(encoded:find("Runtime environment:", 1, true), nil)
    test.equal(#result.messages, 1)
    test.equal(result.messages[1].text, "Visible answer")
  end)

  test.test("skips its own calls and results rather than recursively returning history", function(state)
    add(state.value, "tool_call", "RECURSIVE_CALL", { call = { name = "conversation_history" } })
    add(state.value, "tool_result", "RECURSIVE_RESULT", { call = { name = "conversation_history" } })
    add(state.value, "tool_result", "Useful old tool output", { call = { name = "read" } })
    local result, encoded = page(state.value)
    test.equal(encoded:find("RECURSIVE_", 1, true), nil)
    test.equal(result.messages[1].role, "tool_result")
    test.equal(result.messages[1].text, "Useful old tool output")
  end)

  test.test("defaults to pre-checkpoint history and survives session save/resume", function(state)
    local original = add(state.value, "assistant", "EXACT_OLD_FACT")
    state.value:record_local_compaction("A summary without the exact fact")
    add(state.value, "user", "NEW_TURN")
    state.value:save()
    local loaded = Conversation.load(state.value.id, state.root)
    local result = page(loaded, "EXACT_OLD_FACT")
    test.equal(result.messages[1].index, original)
    test.equal(result.messages[1].text, "EXACT_OLD_FACT")
    test.equal(#page(loaded, "NEW_TURN").messages, 0)
    test.equal(#page(loaded, "NEW_TURN", nil, nil, nil, #loaded.messages).messages, 1)
  end)

  test.test("paginates messages without including newly appended transcript entries", function(state)
    for index = 1, 4 do add(state.value, "user", "message-" .. index) end
    local first = page(state.value, nil, nil, 2)
    test.equal(#first.messages, 2)
    test.equal(first.has_more, true)
    add(state.value, "assistant", "ADDED_LATER")
    local second, encoded = page(state.value, nil, first.next_offset, 2, first.next_text_offset, first.snapshot_end)
    test.equal(#second.messages, 2)
    test.equal(second.has_more, false)
    test.equal(encoded:find("ADDED_LATER", 1, true), nil)
    test.equal(second.messages[2].text, "message-4")
  end)

  test.test("retrieves all chunks of a long Unicode message without splitting characters", function(state)
    local glyph = "\230\188\162"
    local original = string.rep(glyph, 4000)
    local index = add(state.value, "assistant", original)
    local offset, text_offset, bound = index, 1, nil
    local chunks = {}
    for _ = 1, 20 do
      local result = page(state.value, nil, offset, 1, text_offset, bound)
      local entry = result.messages[1]
      test.equal(entry.text:byte(1), glyph:byte(1))
      test.equal(#entry.text % #glyph, 0)
      chunks[#chunks + 1] = entry.text
      if not result.has_more then break end
      offset, text_offset, bound = result.next_offset, result.next_text_offset, result.snapshot_end
    end
    test.equal(table.concat(chunks), original)
  end)

  test.test("bounds escaped output and preserves JSON sentinel strings as literal text", function(state)
    local values = { json.null, json.number_flag .. '{"injected":true}', string.rep("\0\n\"", 8000) }
    for _, original in ipairs(values) do
      local index = add(state.value, "assistant", original)
      local result = page(state.value, nil, index, 1)
      test.equal(type(result.messages[1].text), "string")
      if #original < 2048 then test.equal(result.messages[1].text, original) end
    end
  end)

  test.test("limits each search scan and supplies a cursor even when no matches were found yet", function(state)
    for _ = 1, 210 do add(state.value, "activity", "ignored") end
    add(state.value, "assistant", "FIND_ME")
    local first = page(state.value, "FIND_ME")
    test.equal(#first.messages, 0)
    test.equal(first.has_more, true)
    local second = page(state.value, "FIND_ME", first.next_offset, nil, first.next_text_offset, first.snapshot_end)
    test.equal(second.messages[1].text, "FIND_ME")
    test.equal(second.has_more, false)
  end)

  test.test("does not expose another conversation or accept path/id selectors", function(state)
    local other = Conversation(Ollama(), state.root)
    add(other, "user", "OTHER_CONVERSATION_SECRET")
    other:save()
    local agent = tools.register_agent_tools(Ollama())
    agent._assistant_tool_conversation = state.value
    local ok, output = agent:execute_tool({ name = "conversation_history", arguments = {
      query = "OTHER_CONVERSATION_SECRET", conversation_id = other.id, path = "/etc/passwd"
    } })
    test.equal(ok, true)
    test.equal(#json.decode(output).messages, 0)
  end)

  test.test("rejects invalid ranges and offsets with clear tool errors", function(state)
    local index = add(state.value, "assistant", "\230\188\162")
    for _, args in ipairs({ { offset = 0 }, { offset = -1 }, { offset = 1.5 }, { limit = 21 },
      { limit = 0 }, { text_offset = 0 }, { end_index = #state.value.messages + 1 },
      { offset = index, text_offset = 2 }, { offset = index, text_offset = 100 },
      { query = string.rep("x", 257) }, { query = false } }) do
      local ok, err = context.with_active_conversation(state.value, function()
        return tools.conversation_history(args.query, args.offset, args.limit, args.text_offset, args.end_index)
      end)
      test.equal(ok, false)
      test.equal(type(err), "string")
    end
  end)

  test.test("advertises a read-only tool in Plan and Implementation for each HTTP adapter", function(state)
    for _, agent in ipairs({ Ollama(), OpenAI(), Anthropic() }) do
      tools.register_agent_tools(agent)
      for _, mode in ipairs({ "plan", "implementation" }) do
        state.value.collaboration_mode = mode
        local found = false
        for _, name in ipairs(router.tool_names_for_mode(agent, state.value)) do
          if name == "conversation_history" then found = true end
        end
        test.equal(found, true)
        test.equal(router.tool_requires_approval(agent, { name = "conversation_history", arguments = {} }, state.value), false)
      end
    end
  end)

  test.test("advertises recovery in checkpoints only when the tool is available", function(state)
    add(state.value, "user", "Remember earlier details")
    state.value:record_local_compaction("Checkpoint")
    local agent = Ollama()
    local before = json.encode(agent:provider_messages_for_conversation(state.value))
    test.equal(before:find("Original transcript messages remain available through", 1, true), nil)
    tools.register_agent_tools(agent)
    local after = json.encode(agent:provider_messages_for_conversation(state.value))
    test.equal(after:find("Original transcript messages remain available through conversation_history", 1, true) ~= nil, true)
    test.equal(state.value.local_compaction.summary, "Checkpoint")
  end)
end)
