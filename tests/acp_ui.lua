local test = require "core.test"
dofile("tests/helper.inc")
local core = require "core"
local keymap = require "core.keymap"
local RootView = require "core.rootview"
local PromptView = require "plugins.assistant.promptview"
local Acp = require "plugins.assistant.agent.acp"
local Conversation = require "plugins.assistant.conversation"
local Backend = require "plugins.assistant.backend.acp"
local Dialog = require "plugins.assistant.ui.acpconfigdialog"

local root, active
local function capture(name)
  local path = os.getenv("ASSISTANT_ACP_SCREENSHOTS")
  if not path then return end
  require("core.common").mkdirp(path)
  core.root_view:update()
  core.root_view:update()
  local width, height = core.root_view.size.x, core.root_view.size.y
  core.clip_rect_stack = { { 0, 0, width, height } }
  renderer.begin_frame(core.window)
  renderer.set_clip_rect(0, 0, width, height)
  core.root_view:draw()
  renderer.end_frame()
  assert(renderer.to_canvas(core.window, 0, 0, width, height):save_image(path .. "/" .. name .. ".png"))
end
local function view_fixture()
  local agent, backend = Acp(), Backend()
  local conversation = Conversation(agent, core.root_project().path)
  conversation.save = function() end
  local view = PromptView({ agent = agent, backend = backend, conversation = conversation })
  core.root_view.root_node:add_view(view)
  view:set_size(900, 700)
  return view
end

test.describe("ACP inline and settings UI", function()
  test.before_each(function()
    root, active = core.root_view, core.active_view
    core.root_view = RootView()
    core.root_view.root_node.is_primary_node = true
    core.root_view.size.x, core.root_view.size.y = 900, 700
    core.active_view = core.root_view.root_node.active_view
  end)
  test.after_each(function()
    if core.root_view.cancel_mouse_capture then core.root_view:cancel_mouse_capture() end
    core.root_view, core.active_view = root, active
  end)

  test.it("reviews typed answers and lets users edit before sending", function()
    local view, result = view_fixture()
    view.backend.resolve_user_input = function(_, _, _, _, action, answers) result = { action = action, answers = answers } end
    local request = { id = "form", elicitation = { mode = "form", message = "Choose" }, fields = {
      { id = "name", required = true, schema = { type = "string", default = "Example" } },
      { id = "enabled", required = true, schema = { type = "boolean", default = false } }
    } }
    view:handle_user_input_request(request)
    local panel = view.request_panel
    test.equal(panel.input:get_text(), "Example")
    panel:submit()
    test.equal(panel.choices[panel.list:get_selected()].value, false)
    panel:submit()
    test.equal(result, nil)
    test.equal(panel.title.original_label, "Review Answers")
    capture("form-review")
    panel:select(2)
    panel:submit()
    test.equal(panel.input:get_text(), "Example")
    panel.input:set_text("Edited")
    panel:submit()
    panel:submit()
    panel:submit()
    test.equal(result.action, true)
    test.same(result.answers, { name = "Edited", enabled = false })
    test.equal(view.interaction_current, nil)
  end)

  test.it("declines and cancels forms without sending answers", function()
    local view, action = view_fixture()
    view.backend.resolve_user_input = function(_, _, _, _, value) action = value end
    local request = { id = "form", elicitation = { mode = "form" }, fields = {
      { id = "count", required = true, schema = { type = "integer" } }
    } }
    view:handle_user_input_request(request)
    view.request_panel:select(2)
    view.request_panel:submit()
    test.equal(action, "decline")
    test.equal(view.interaction_current, nil)
    view:handle_user_input_request(request)
    view.request_panel:dismiss()
    test.equal(action, false)
    test.equal(view.interaction_current, nil)
  end)

  test.it("does not open external URLs until explicit approval", function()
    local view = view_fixture()
    local Interaction = require "plugins.assistant.ui.acpinteraction"
    local original, opened, action = Interaction.open_url
    Interaction.open_url = function(url) opened = url end
    view.backend.resolve_user_input = function(_, _, _, _, value) action = value end
    local ok, err = pcall(function()
      view:handle_user_input_request({ id = "url", elicitation = {
        mode = "url", message = "Sign in", url = "https://example.com/connect" } })
      test.equal(opened, nil)
      test.ok(view.request_panel.body.original_label:find("example.com", 1, true))
      view.request_panel:submit()
      test.equal(opened, "https://example.com/connect")
      test.equal(action, true)
    end)
    Interaction.open_url = original
    if not ok then error(err) end
  end)

  test.it("selects slash commands without submitting or replacing a draft automatically", function()
    local view = view_fixture()
    view.backend.available_commands = {
      { name = "compact", description = "Compact history" }, { name = "usage", description = "Show usage" }
    }
    view.prompt_doc:insert(1, 1, "/co")
    core.set_active_view(view.prompt)
    test.equal(view:slash_command_prefix(), "co")
    test.equal(view:show_agent_commands("co"), true)
    test.equal(#view.request_panel.choices, 1)
    view.request_panel:submit()
    test.equal(view.prompt_doc:get_text(1, 1, math.huge, math.huge), "/compact ")
    test.equal(view.active_prompt_turn, false)
  end)

  test.it("uses native booleans and grouped selects and applies explicitly", function()
    local applied
    local options = {
      { id = "enabled", name = "Feature", type = "boolean", currentValue = false },
      { id = "model-config", name = "Variant", category = "model_config", type = "select", currentValue = "fast",
        options = { { group = "Modes", options = {
          { name = "Fast", value = "fast" }, { name = "Careful", value = "careful" }, { name = "Fast", value = "fast" }
        } } } }
    }
    local dialog = Dialog(options, function(id, value, done) applied = { id, value }; done(true, nil, options) end)
    dialog:show()
    core.root_view:update()
    capture("session-settings")
    test.equal(dialog.toggle:is_visible(), true)
    test.equal(dialog.toggle:is_checked(), false)
    dialog.toggle:set_checked(true)
    test.equal(applied, nil)
    keymap.on_key_pressed("return")
    test.same(applied, { "enabled", true })
    keymap.on_key_pressed("down")
    test.equal(dialog.selector:get_selected_data(), "fast")
    test.equal(#dialog.selector.list.rows, 3)
    core.root_view:update()
    test.ok(dialog.selector.position.y >= dialog.list:get_bottom())
    test.ok(dialog.description.position.y >= dialog.selector:get_bottom())
    test.ok(dialog.apply_button.position.y >= dialog.description:get_bottom())
    capture("session-settings-select")
    keymap.on_key_pressed("right")
    keymap.on_key_pressed("return")
    test.same(applied, { "model-config", "careful" })
    dialog:on_close()
  end)

  test.it("fits settings within a narrow editor window", function()
    core.root_view.size.x, core.root_view.size.y = 420, 650
    local dialog = Dialog({
      { id = "flag", name = "Feature", type = "boolean", currentValue = true },
      { id = "mode", name = "Mode", type = "select", currentValue = "agent",
        description = "Controls how the agent responds.",
        options = { { name = "Agent", value = "agent" }, { name = "Plan", value = "plan" } } }
    }, function() end)
    dialog:show()
    core.root_view:update()
    core.root_view:update()
    test.ok(dialog.size.x <= 420)
    test.ok(dialog.apply_button.position.y >= dialog.toggle:get_bottom())
    dialog:select(2)
    core.root_view:update()
    test.ok(dialog.selector.position.y >= dialog.list:get_bottom())
    test.ok(dialog.description.position.y >= dialog.selector:get_bottom())
    test.ok(dialog.apply_button.position.y >= dialog.description:get_bottom())
    capture("session-settings-narrow")
    dialog:on_close()
  end)

  test.it("supports titled multi-select enums with defaults and keyboard toggling", function()
    local view, result = view_fixture()
    view.backend.resolve_user_input = function(_, _, _, _, _, answers) result = answers end
    view:handle_user_input_request({ id = "array", elicitation = { mode = "form", message = "Colors" }, fields = {
      { id = "colors", required = true, schema = { type = "array", minItems = 1, default = { "red" },
        items = { anyOf = { { const = "red", title = "Red" }, { const = "blue", title = "Blue" } } } } }
    } })
    local panel = view.request_panel
    test.equal(#panel.checkboxes, 2)
    test.equal(panel.checkboxes[1]:is_checked(), true)
    keymap.on_key_pressed("tab")
    keymap.on_key_pressed("tab")
    test.equal(core.active_view, panel.checkboxes[2])
    keymap.on_key_pressed("space")
    test.equal(panel.checkboxes[2]:is_checked(), true)
    panel:submit()
    test.equal(result, nil)
    panel:submit()
    test.same(result.colors, { "red", "blue" })
  end)

  test.it("renders ACP message boundaries through the real conversation callback", function()
    local view = view_fixture()
    view.backend.send = function(backend, agent, conversation, callback)
      local state = { pending = {}, responses = {}, pending_requests = {}, response = "" }
      for _, update in ipairs({
        { sessionUpdate = "agent_message_chunk", messageId = "one", content = { text = "First answer" } },
        { sessionUpdate = "agent_message_chunk", messageId = "two", content = { text = "Second answer" } }
      }) do
        backend:handle_update(agent, conversation, { method = "session/update", params = { update = update } }, state, callback)
      end
      callback(true, nil, state.response, { done = true })
    end
    view:dispatch_prompt_turn("Example")
    local answers = {}
    for _, message in ipairs(view.conversation.messages) do
      if message.role == "assistant" then answers[#answers + 1] = message.message end
    end
    test.same(answers, { "First answer", "Second answer" })
    test.equal(view.active_prompt_turn, false)
  end)

  test.it("omits optional answers without declining the form", function()
    local view, result = view_fixture()
    view.backend.resolve_user_input = function(_, _, _, _, action, answers) result = { action, answers } end
    view:handle_user_input_request({ id = "optional", elicitation = { mode = "form" }, fields = {
      { id = "nickname", required = false, schema = { type = "string", enum = { "one", "two" } } }
    } })
    view.request_panel:select(3)
    view.request_panel:submit()
    view.request_panel:submit()
    test.equal(result[1], true)
    test.equal(result[2].nickname, nil)
  end)

  test.it("paginates provider history and confirms deletion separately from local history", function()
    local view = view_fixture()
    view.agent.capabilities.delete_conversation = true
    view.backend.server_capabilities = { loadSession = true }
    local cursors, deleted = {}, 0
    view.backend.list_sessions = function(_, _, _, cursor, callback)
      cursors[#cursors + 1] = cursor or "first"
      callback(true, nil, { sessions = { { sessionId = "remote", title = "Remote" } }, nextCursor = cursor and nil or "second" })
    end
    view.backend.delete_session = function(_, _, _, id, callback)
      test.equal(id, "remote")
      deleted = deleted + 1
      callback(true)
    end
    local count = #view.conversation.messages
    require("plugins.assistant.ui.acpinteraction").sessions(view, function() end)
    view.request_panel:select(2)
    view.request_panel:submit()
    test.equal(cursors[2], "second")
    view.request_panel:select(1)
    view.request_panel:submit()
    view.request_panel:select(3)
    view.request_panel:submit()
    test.equal(deleted, 0)
    view.request_panel:select(2)
    view.request_panel:submit()
    test.equal(deleted, 1)
    test.equal(#view.conversation.messages, count)
  end)
end)
