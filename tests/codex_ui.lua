local test = require "core.test"
dofile("tests/helper.inc")
local core = require "core"
local common = require "core.common"
local RootView = require "core.rootview"
local PromptView = require "plugins.assistant.promptview"
local Codex = require "plugins.assistant.agent.codex"
local Backend = require "plugins.assistant.backend.appserver"
local Conversation = require "plugins.assistant.conversation"
local Controls = require "plugins.assistant.ui.codexcontrols"

local old_root, old_active, old_window
local function fixture()
  local agent, backend = Codex(), Backend()
  backend.prepare = function(_, _, _, callback) callback(true) end
  backend.list_collaboration_modes = function(_, _, callback) callback(true, nil, agent:get_collaboration_modes()) end
  local conversation = Conversation(agent, core.root_project().path)
  conversation.save = function() end
  local view = PromptView({ agent = agent, backend = backend, conversation = conversation })
  core.root_view.root_node:add_view(view)
  view:set_size(900, 700)
  return view
end

local function capture(name)
  local path = os.getenv("ASSISTANT_CODEX_SCREENSHOTS")
  if not path then return end
  common.mkdirp(path)
  core.redraw = true
  coroutine.yield(0.1)
  core.root_view:update(); core.root_view:update()
  local width, height = core.root_view.size.x, core.root_view.size.y
  core.clip_rect_stack = { { 0, 0, width, height } }
  renderer.begin_frame(core.window)
  renderer.set_clip_rect(0, 0, width, height)
  renderer.draw_rect(0, 0, width, height, require("core.style").background)
  core.root_view:draw()
  renderer.end_frame()
  assert(renderer.to_canvas(core.window, 0, 0, width, height):save_image(path .. "/" .. name .. ".png"))
end

test.describe("Codex provider controls", function()
  test.before_each(function()
    old_root, old_active = core.root_view, core.active_view
    old_window = { system.get_window_size(core.window) }
    core.root_view = RootView()
    core.root_view.root_node.is_primary_node = true
    core.root_view.size.x, core.root_view.size.y = 900, 700
    core.active_view = core.root_view.root_node.active_view
  end)
  test.after_each(function()
    if core.root_view.cancel_mouse_capture then core.root_view:cancel_mouse_capture() end
    core.root_view, core.active_view = old_root, old_active
    system.set_window_size(core.window, table.unpack(old_window))
  end)

  test.it("shows only the model's advertised reasoning choices", function()
    local view = fixture()
    view.agent.model = "fixture-model"
    view.agent.appserver_models = { [view.agent.model] = { displayName = "Fixture Model", defaultReasoningEffort = "xhigh",
      supportedReasoningEfforts = { { reasoningEffort = "none" }, { reasoningEffort = "xhigh" } } } }
    view.backend.session_config = function(backend, agent, _, callback) callback(true, nil, backend:session_options(agent)) end
    view:open_session_settings()
    local dialog = view.session_config_dialog
    dialog:select(2)
    core.root_view:update()
    test.equal(#dialog.selector.list.rows, 3)
    test.equal(dialog.selector:get_selected_data(), "xhigh")
    test.ok(dialog.selector.position.y >= dialog.list:get_bottom())
    capture("codex-settings")
    dialog:on_close()
  end)

  test.it("closes owned embedded documents exactly once when the conversation closes", function()
    local view = fixture()
    local docs = { view.prompt_doc, view.raw_transcript_doc, view.request_panel.input.textview.doc }
    local closed = {}
    for _, doc in ipairs(docs) do
      local on_close = doc.on_close
      doc.on_close = function(self)
        closed[self] = (closed[self] or 0) + 1
        on_close(self)
      end
    end
    local prepare, modes
    view.backend.prepare = function(_, _, _, callback) prepare = callback end
    view.backend.list_collaboration_modes = function(_, _, callback) modes = callback end
    view:prepare_backend()
    view:refresh_collaboration_modes()
    view:try_close(function() end)
    view:try_close(function() end)
    prepare(true)
    modes(true, nil, view.agent:get_collaboration_modes())
    for _, doc in ipairs(docs) do test.equal(closed[doc], 1) end
    test.equal(view.backend.on_event, nil)
  end)

  test.it("keeps a draft until queue acknowledgement and clears it only if unchanged", function()
    local view = fixture()
    local acknowledge
    view.prompt_doc:insert(1, 1, "Draft")
    view.backend.provider_queue = function(_, _, _, method, _, callback)
      if method == "list" then callback(true, nil, { data = {} }) else acknowledge = callback end
    end
    Controls.queue(view)
    view.request_panel:submit()
    test.equal(view.request_panel.input:get_text(), "Draft")
    view.request_panel:submit()
    test.equal(view.prompt_doc:get_text(1, 1, math.huge, math.huge), "Draft")
    acknowledge(true)
    test.equal(view.prompt_doc:get_text(1, 1, math.huge, math.huge), "")
    test.equal(view.request_panel.title.original_label, "Codex Provider Queue")
  end)

  test.it("refreshes the header after session discovery changes the effective effort", function()
    local view = fixture()
    view.agent.model, view.agent.reasoning_effort = "fixture-model", "low"
    view.agent.appserver_models = { [view.agent.model] = { displayName = "Fixture", defaultReasoningEffort = "low",
      supportedReasoningEfforts = { { reasoningEffort = "low" }, { reasoningEffort = "xhigh" } } } }
    view:refresh_controls()
    test.ok(view.status.label:find("(low)", 1, true))
    view.backend.session_config = function(backend, agent, _, callback)
      agent.reasoning_effort = "xhigh"
      callback(true, nil, backend:session_options(agent))
    end
    view:open_session_settings()
    test.equal(view.session_config_dialog.options[2].currentValue, "xhigh")
    test.ok(view.status.label:find("(xhigh)", 1, true))
    view.session_config_dialog:on_close()
  end)

  test.it("does not overwrite a draft edited while native queuing is pending", function()
    local view = fixture()
    local acknowledge
    view.prompt_doc:insert(1, 1, "Draft")
    view.backend.provider_queue = function(_, _, _, method, _, callback)
      if method == "list" then callback(true, nil, { data = {} }) else acknowledge = callback end
    end
    Controls.queue(view)
    view.request_panel:submit(); view.request_panel:submit()
    view.prompt_doc:insert(1, 6, " edited")
    acknowledge(true)
    test.equal(view.prompt_doc:get_text(1, 1, math.huge, math.huge), "Draft edited")
  end)

  test.it("starts an explicitly selected native queued submission", function()
    local view, started = fixture()
    view.backend.provider_queue = function(_, _, _, _, _, callback)
      callback(true, nil, { data = { { id = "queued", clientUserMessageId = "client", input = { { type = "text", text = "Queued work" } } } } })
    end
    view.dispatch_prompt_turn = function(_, text) started = text end
    Controls.queue(view)
    view.request_panel:submit()
    view.request_panel:submit()
    test.equal(started, "Queued work")
    test.equal(view.backend.start_queued_id, "queued")
    test.equal(view.backend.start_queued_client_id, "client")
  end)

  test.it("falls back cleanly when native queuing is unavailable", function()
    local view = fixture()
    view.prompt_doc:insert(1, 1, "Keep this")
    view.backend.provider_queue = function(_, _, _, _, _, callback) callback(false, "user message queue is unavailable") end
    Controls.queue(view)
    test.equal(view.request_panel.title.original_label, "Provider Queue Unavailable")
    view.request_panel:dismiss()
    test.equal(view.interaction_current, nil)
    test.equal(view.prompt_doc:get_text(1, 1, math.huge, math.huge), "Keep this")
  end)

  test.it("shows account limits locally and renders provider queue controls", function()
    local view = fixture()
    view.backend.read_account_limits = function(_, _, _, callback)
      callback(true, nil, { rateLimits = { limitName = "Codex", primary = { usedPercent = 25 } } })
    end
    Controls.limits(view)
    test.ok(view.request_panel.body.original_label:find("25.0%% used"))
    capture("codex-account-limits")
    view.request_panel:select(2); view.request_panel:submit()
    view.backend.provider_queue = function(_, _, _, _, _, callback)
      callback(true, nil, { data = { { id = "q", input = { { type = "text", text = "Review synthetic change" } } } } })
    end
    Controls.queue(view)
    capture("codex-provider-queue")
    test.equal(view.request_panel:is_visible(), true)
    core.root_view.size.x, core.root_view.size.y = 420, 650
    system.set_window_size(core.window, 420, 650, 0, 0)
    coroutine.yield(0.1)
    core.root_view:update()
    test.ok(view.request_panel.submit_button:get_right() <= view.request_panel.size.x)
    test.ok(view.title:get_right() <= view.mode_select.position.x)
    capture("codex-provider-queue-narrow")
  end)

  test.it("edits, reorders and explicitly deletes native queue items", function()
    local view = fixture()
    local items = {
      { id = "one", input = { { type = "text", text = "First" } } },
      { id = "two", input = { { type = "text", text = "Second" } } }
    }
    view.backend.provider_queue = function(_, _, _, method, params, callback)
      if method == "update" then
        for _, item in ipairs(items) do if item.id == params.queuedSubmissionId then item.input = params.input end end
      elseif method == "reorder" then
        test.same(params.queuedSubmissionIds, { "two", "one" }); items[1], items[2] = items[2], items[1]
      elseif method == "delete" then
        test.equal(params.queuedSubmissionId, "two"); table.remove(items, 1)
      end
      callback(true, nil, { data = items })
    end
    Controls.queue(view)
    view.request_panel:submit()
    view.request_panel:select(3); view.request_panel:submit()
    view.request_panel.input:set_text("Edited")
    view.request_panel:submit()
    test.equal(items[1].input[1].text, "Edited")
    view.request_panel:submit()
    view.request_panel:select(4); view.request_panel:submit()
    test.equal(items[1].id, "two")
    view.request_panel:submit()
    view.request_panel:select(5); view.request_panel:submit()
    test.equal(#items, 2)
    view.request_panel:select(2); view.request_panel:submit()
    test.equal(#items, 1)
    test.equal(items[1].id, "one")
  end)
end)
