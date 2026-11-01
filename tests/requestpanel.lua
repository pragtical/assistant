local test = require "core.test"
dofile("tests/helper.inc")
local core = require "core"
local keymap = require "core.keymap"
local command = require "core.command"
local RootView = require "core.rootview"
local PromptView = require "plugins.assistant.promptview"
local Conversation = require "plugins.assistant.conversation"
local Ollama = require "plugins.assistant.agent.ollama"

local original_view
local original_root
local original_escape
local function make_view(options)
  local agent = Ollama()
  local view = PromptView({ agent = agent, conversation = Conversation(agent, "/tmp") })
  core.root_view.root_node:add_view(view)
  view:set_position(0, 0)
  view:set_size(900, 700)
  view.request_panel:enter("Approval", options)
  core.root_view:update()
  core.root_view:update()
  return view, view.request_panel
end

local function choices()
  return {
    { text = "Allow", info = "Allow once", decision = "accept" },
    { text = "Deny", info = "Keep blocked", decision = "decline" },
    { text = "Allow session", info = "Session scope", decision = "acceptForSession" },
    { text = "Cancel", info = "Cancel request", decision = "cancel" }
  }
end

test.describe("assistant inline request panel", function()
  test.before_each(function()
    original_view, original_root = core.active_view, core.root_view
    core.root_view = RootView()
    core.root_view.root_node.is_primary_node = true
    core.root_view.size.x, core.root_view.size.y = 900, 700
    core.active_view = core.root_view.root_node.active_view
    -- Installed plugins can bind Escape unconditionally (for example games).
    original_escape = keymap.map.escape
    keymap.map.escape = { "assistant-request:dismiss" }
  end)
  test.after_each(function()
    if core.root_view.cancel_mouse_capture then core.root_view:cancel_mouse_capture() end
    core.root_view, core.active_view = original_root, original_view
    keymap.map.escape = original_escape
  end)

  test.it("navigates choices with arrows and submits only on Return", function()
    local result
    local _, panel = make_view({ suggest = choices, submit = function(_, choice) result = choice end })
    test.equal(core.active_view, panel)
    test.equal(panel.list:get_selected(), 1)
    keymap.on_key_pressed("down")
    test.equal(panel.list:get_selected(), 2)
    test.equal(panel.description.original_label, "Keep blocked")
    keymap.on_key_pressed("down")
    keymap.on_key_pressed("down")
    keymap.on_key_pressed("down")
    test.equal(panel.list:get_selected(), 4)
    test.equal(panel.list.scroll.to.y > 0, true)
    keymap.on_key_pressed("up")
    test.equal(result, nil)
    keymap.on_key_pressed("return")
    test.equal(result.decision, "acceptForSession")
    test.equal(panel:is_visible(), false)
  end)

  test.it("selects a clicked option and submits with the button", function()
    local result
    local view, panel = make_view({ suggest = choices, submit = function(_, choice) result = choice end })
    local list = panel.list
    local x, y = list:get_content_offset()
    y = y + list.rows[2].y + list.rows[2].h / 2
    x = x + 10
    core.root_view:on_mouse_pressed("left", x, y, 1)
    core.root_view:on_mouse_released("left", x, y)
    test.equal(list:get_selected(), 2)
    test.equal(panel.description.original_label, "Keep blocked")
    test.equal(result, nil)
    local button = panel.submit_button
    x, y = button.position.x + button:get_width() / 2, button.position.y + button:get_height() / 2
    core.root_view:on_mouse_pressed("left", x, y, 1)
    core.root_view:on_mouse_released("left", x, y)
    test.equal(result and result.decision, "decline")
  end)

  test.it("focuses free text and submits with Enter without changing the prompt", function()
    local result
    local view, panel = make_view({ allow_text = true, submit = function(text) result = text end })
    local draft = view.prompt_doc:get_text(1, 1, math.huge, math.huge)
    test.equal(core.active_view, panel.input.textview)
    core.active_view:on_text_input("An answer")
    keymap.on_key_pressed("enter")
    test.equal(result, "An answer")
    test.equal(view.prompt_doc:get_text(1, 1, math.huge, math.huge), draft)
  end)

  test.it("switches between choices and free text with Tab", function()
    local result
    local _, panel = make_view({ suggest = choices, allow_text = true, submit = function(text) result = text end })
    keymap.on_key_pressed("tab")
    test.equal(core.active_view, panel.input.textview)
    core.active_view:on_text_input("Custom answer")
    keymap.on_key_pressed("tab")
    test.equal(core.active_view, panel)
    keymap.on_key_pressed("return")
    test.equal(result, "Custom answer")
  end)

  test.it("dismisses without granting permission and does not intercept prompt keys", function()
    local cancelled, submitted = false, false
    local view, panel = make_view({ suggest = choices,
      cancel = function() cancelled = true end,
      submit = function() submitted = true end })
    keymap.on_key_pressed("escape")
    test.equal(cancelled, true)
    test.equal(submitted, false)
    test.equal(panel:is_visible(), false)
    core.set_active_view(view.prompt)
    test.equal(command.perform("assistant-request:next"), false)
    test.equal(command.perform("assistant-request:submit"), false)
  end)

  test.it("supports Tab and Home/End navigation without submitting choices", function()
    local submitted = false
    local _, panel = make_view({ suggest = choices, submit = function() submitted = true end })
    keymap.on_key_pressed("tab")
    test.equal(panel.list:get_selected(), 2)
    keymap.on_key_pressed("end")
    test.equal(panel.list:get_selected(), 4)
    keymap.on_key_pressed("tab")
    test.equal(panel.list:get_selected(), 1)
    keymap.on_key_pressed("home")
    test.equal(panel.list:get_selected(), 1)
    test.equal(submitted, false)
  end)

  test.it("sends a keyboard-selected answer through the conversation backend", function()
    local answer
    local view, panel = make_view({ submit = function() end })
    panel:clear()
    view.backend.resolve_user_input = function(_, _, _, request, ok, answers, callback)
      test.equal(request.id, "question-1")
      test.equal(ok, true)
      answer = answers.language
      callback(true)
    end
    view:handle_user_input_request({ id = "question-1", questions = {
      { id = "language", question = "Choose a language", options = {
        { label = "C", value = "c" }, { label = "Lua", value = "lua" }
      } }
    } })
    core.root_view:update()
    keymap.on_key_pressed("down")
    keymap.on_key_pressed("return")
    test.equal(answer, "lua")
    test.equal(view.interaction_current, nil)
    test.equal(core.active_view, view.prompt)
  end)

  test.it("queues provider permissions and never approves on selection alone", function()
    local resolved = {}
    local view, panel = make_view({ submit = function() end })
    panel:clear()
    view.backend.resolve_approval = function(_, _, _, request, decision, callback)
      resolved[#resolved + 1] = { id = request.id, decision = decision }
      callback(true)
    end
    view:handle_approval_request({ id = "permission-1" })
    view:handle_approval_request({ id = "permission-2" })
    keymap.on_key_pressed("down")
    test.equal(#resolved, 0)
    keymap.on_key_pressed("return")
    test.equal(resolved[1].id, "permission-1")
    test.equal(resolved[1].decision, "decline")
    test.equal(panel:is_visible(), true)
    test.equal(core.active_view, panel)
    keymap.on_key_pressed("return")
    test.equal(resolved[2].id, "permission-2")
    test.equal(resolved[2].decision, "accept")
  end)

  test.it("selecting a choice replaces a previously typed custom answer", function()
    local result
    local _, panel = make_view({ suggest = choices, allow_text = true,
      submit = function(_, choice) result = choice end })
    panel.input:set_text("Old custom answer")
    panel.list:on_row_click(2)
    keymap.on_key_pressed("return")
    test.equal(result.decision, "decline")
  end)

  test.it("renders the panel and keeps click targets inside it", function()
    local view, panel = make_view({ suggest = choices, allow_text = true,
      body = "Which permission should apply to this command?", submit = function() end })
    for _, width in ipairs({ 900, 420 }) do
      core.root_view.size.x = width
      core.root_view:update()
      core.root_view:update()
      test.equal(panel.list.position.y >= panel.position.y, true)
      test.equal(panel.submit_button.position.y + panel.submit_button:get_height()
        <= panel.position.y + panel:get_height(), true)
      test.equal(view.transcript.position.y + view.transcript.size.y <= panel.position.y, true)
      core.clip_rect_stack = { { 0, 0, width, core.root_view.size.y } }
      renderer.begin_frame(core.window)
      renderer.set_clip_rect(0, 0, width, core.root_view.size.y)
      core.root_view:draw()
      renderer.end_frame()
      local directory = os.getenv("ASSISTANT_PANEL_SCREENSHOTS")
      if directory then
        local frame = renderer.to_canvas(core.window, 0, 0, width, core.root_view.size.y)
        frame:save_image(directory .. "/request-panel-" .. width .. ".png")
      end
    end
  end)
end)
