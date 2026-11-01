local test = require "core.test"
dofile("tests/helper.inc")
local core = require "core"
local command = require "core.command"
local keymap = require "core.keymap"
local PromptView = require "plugins.assistant.promptview"
local Conversation = require "plugins.assistant.conversation"
local Ollama = require "plugins.assistant.agent.ollama"
dofile("init.lua")

local function text(view)
  return view.prompt_doc:get_text(1, 1, math.huge, math.huge)
end

local function make_view(messages)
  local agent = Ollama()
  local conversation = Conversation(agent, "/tmp")
  for _, message in ipairs(messages or {}) do
    conversation:add(message.role or "user", message.text, { meta = message.meta, autosave = false })
  end
  local view = PromptView({ agent = agent, conversation = conversation, backend = { send = function() end } })
  core.set_active_view(view.prompt)
  return view
end

local function history_key(key)
  local ctrl = keymap.modkeys.ctrl
  keymap.modkeys.ctrl = true
  local handled = keymap.on_key_pressed(key)
  keymap.modkeys.ctrl = ctrl
  return handled
end

test.describe("assistant sent prompt history", function()
  test.before_each(function(context)
    context.active, context.last, context.next = core.active_view, core.last_active_view, core.next_active_view
  end)
  test.after_each(function(context)
    core.active_view, core.last_active_view, core.next_active_view = context.active, context.last, context.next
  end)

  test.it("browses oldest/newest boundaries and restores the exact draft", function()
    local view = make_view({ { text = "first" }, { text = "second\nline" } })
    view.prompt_doc:insert(1, 1, "draft  \n")
    local draft = text(view)
    test.equal(history_key("up"), true)
    test.equal(text(view), "second\nline")
    history_key("up")
    history_key("up")
    test.equal(text(view), "first")
    history_key("down")
    test.equal(text(view), "second\nline")
    history_key("down")
    test.equal(text(view), draft)
    history_key("down")
    test.equal(text(view), draft)
  end)

  test.it("excludes responses, runtime context and unsent queued prompts", function()
    local view = make_view({
      { text = "actual prompt" },
      { role = "assistant", text = "response" },
      { text = "environment", meta = { provider_only = true } },
      { text = "context", meta = { contextual = true } },
      { text = "  " }
    })
    view:queue_prompt("not sent yet")
    history_key("up")
    test.equal(text(view), "actual prompt")
    history_key("up")
    test.equal(text(view), "actual prompt")
    test.equal(#view.prompt_queue, 1)
  end)

  test.it("keeps edits to recalled input without modifying sent messages", function()
    local view = make_view({ { text = "first" }, { text = "second" } })
    history_key("up")
    view.prompt_doc:insert(1, 7, " edited")
    history_key("up")
    history_key("down")
    test.equal(text(view), "second edited")
    test.equal(view.conversation:last().message, "second")
  end)

  test.it("does not change input when there is no sent history", function()
    local view = make_view()
    view.prompt_doc:insert(1, 1, "new draft")
    history_key("up")
    history_key("down")
    test.equal(text(view), "new draft")
  end)

  test.it("only enables history commands in the prompt editor", function()
    local view = make_view({ { text = "sent" } })
    for _, focus in ipairs({ view, view.transcript, view.raw_transcript, view.request_panel.input.textview }) do
      core.set_active_view(focus)
      test.equal(command.perform("assistant-conversation:previous-prompt"), false)
      test.equal(command.perform("assistant-conversation:next-prompt"), false)
    end
    core.set_active_view(view.prompt)
    test.equal(command.perform("assistant-conversation:previous-prompt"), true)
    test.equal(text(view), "sent")
  end)

  test.it("clearing a recalled prompt starts a fresh history browsing session", function()
    local view = make_view({ { text = "sent" } })
    view.prompt_doc:insert(1, 1, "old draft")
    history_key("up")
    view:clear_prompt()
    history_key("down")
    test.equal(text(view), "")
    history_key("up")
    history_key("down")
    test.equal(text(view), "")
  end)

  test.it("queueing a recalled prompt resets browsing without sending it", function()
    local view = make_view({ { text = "sent" } })
    view.active_prompt_turn = true
    view.prompt_doc:insert(1, 1, "old draft")
    history_key("up")
    view:submit()
    test.same(view.prompt_queue, { "sent" })
    history_key("down")
    test.equal(text(view), "")
    history_key("up")
    test.equal(text(view), "sent")
    history_key("down")
    test.equal(text(view), "")
  end)

  test.it("holds a stable history snapshot while another prompt is sent", function()
    local view = make_view({ { text = "first" }, { text = "second" } })
    history_key("up")
    view.conversation:add("user", "newest", { autosave = false })
    history_key("up")
    test.equal(text(view), "first")
    history_key("down")
    history_key("down")
    test.equal(text(view), "")
    history_key("up")
    test.equal(text(view), "newest")
  end)
end)
