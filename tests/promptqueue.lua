local test = require "core.test"
dofile("tests/helper.inc")
local core = require "core"
local common = require "core.common"
local command = require "core.command"
local RootView = require "core.rootview"
local PromptView = require "plugins.assistant.promptview"
local Conversation = require "plugins.assistant.conversation"
local Ollama = require "plugins.assistant.agent.ollama"
local Anthropic = require "plugins.assistant.agent.anthropic"
local HttpBackend = require "plugins.assistant.backend.http"
local AnthropicBackend = require "plugins.assistant.backend.anthropic"
local http = require "core.http"
local json = require "core.json"
local config = require "core.config"
dofile("init.lua")

local function wait_until(predicate)
  local deadline = system.get_time() + 2
  while not predicate() and system.get_time() < deadline do coroutine.yield(0) end
  test.equal(predicate(), true)
end

local function submit(view, text)
  view.prompt_doc:insert(1, 1, text)
  view:submit()
end

local function make_view(context)
  local calls, callbacks = {}, {}
  local agent = Ollama()
  local backend = {
    send = function(_, _, conversation, callback)
      calls[#calls + 1] = conversation:last().message
      callbacks[#calls] = callback
    end,
    cancel = function() end
  }
  local view = PromptView({ agent = agent, backend = backend,
    conversation = Conversation(agent, context.project) })
  core.root_view.root_node:add_view(view)
  core.root_view:update()
  return view, calls, callbacks
end

local function click(widget)
  local x = widget.position.x + widget:get_width() / 2
  local y = widget.position.y + widget:get_height() / 2
  core.root_view:on_mouse_pressed("left", x, y, 1)
  core.root_view:on_mouse_released("left", x, y)
end

test.describe("assistant prompt queue", function()
  test.before_each(function(context)
    context.http_post, context.http_request = http.post, http.request
    context.fetch_model_metadata = config.plugins.assistant.fetch_model_metadata
    config.plugins.assistant.fetch_model_metadata = false
    context.root, context.active = core.root_view, core.active_view
    context.last, context.next = core.last_active_view, core.next_active_view
    context.project = assistant_test_temp_path("prompt-queue")
    common.mkdirp(context.project)
    core.root_view = RootView()
    core.root_view.root_node.is_primary_node = true
    core.root_view.size.x, core.root_view.size.y = 900, 900
    core.active_view = core.root_view.root_node.active_view
  end)
  test.after_each(function(context)
    http.post, http.request = context.http_post, context.http_request
    config.plugins.assistant.fetch_model_metadata = context.fetch_model_metadata
    if context.view then context.view.closed = true end
    if core.root_view.cancel_mouse_capture then core.root_view:cancel_mouse_capture() end
    core.root_view, core.active_view = context.root, context.active
    core.last_active_view, core.next_active_view = context.last, context.next
    common.rm(context.project, true)
  end)

  test.test("drains FIFO one turn at a time without reentering terminal callbacks", function(context)
    local view, calls, callbacks = make_view(context)
    context.view = view
    submit(view, "first")
    submit(view, "second")
    submit(view, "third")
    test.same(view.prompt_queue, { "second", "third" })
    callbacks[1](true, nil, "done", { done = true })
    test.equal(#calls, 1)
    wait_until(function() return #calls == 2 end)
    test.same(calls, { "first", "second" })
    callbacks[2](true, nil, "done", { done = true })
    wait_until(function() return #calls == 3 end)
    test.same(calls, { "first", "second", "third" })
    test.equal(#view.prompt_queue, 0)
    callbacks[3](true, nil, "done", { done = true })
  end)

  test.test("cancellation keeps queued prompts paused and ignores stale completion", function(context)
    local view, calls, callbacks = make_view(context)
    context.view = view
    submit(view, "first")
    submit(view, "second")
    view:cancel()
    callbacks[1](true, nil, "late", { done = true })
    test.same(view.prompt_queue, { "second" })
    test.equal(view.prompt_queue_paused, true)
    test.equal(#calls, 1)
    test.equal(view:drain_prompt_queue(), false)
    view:toggle_prompt_queue()
    wait_until(function() return #calls == 2 end)
    test.equal(calls[2], "second")
  end)

  test.test("safe boundaries preserve paused input and ignore stale callbacks", function(context)
    local view, calls, callbacks = make_view(context)
    context.view = view
    submit(view, "first")
    submit(view, "second")
    view.prompt_queue_paused = true
    callbacks[1](true, nil, nil, { event = "tool_batch_complete" })
    test.same(view.prompt_queue, { "second" })
    view:cancel()
    view.prompt_queue_paused = false
    callbacks[1](true, nil, nil, { event = "tool_batch_complete" })
    test.same(view.prompt_queue, { "second" })
    test.equal(#calls, 1)
  end)

  for _, accepted in ipairs({ true, false }) do
    test.test("native steering preserves queue ownership until "
      .. (accepted and "acknowledged" or "rejected"), function(context)
      local view, _, callbacks = make_view(context)
      context.view = view
      local acknowledge, submitted
      view.backend.steer = function(_, _, _, texts, callback)
        submitted, acknowledge = texts, callback
        return true
      end
      submit(view, "first")
      submit(view, "second")
      test.same(submitted, { "second" })
      test.same(view.prompt_queue, { "second" })
      test.equal(view:remove_queued_prompt(1), false)
      test.equal(view:edit_queued_prompt(1), false)
      submit(view, "third")
      acknowledge(accepted)
      test.same(view.prompt_queue, accepted and { "third" } or { "second", "third" })
      callbacks[1](true, nil, "done", { done = true })
    end)
  end

  test.test("cancelling native steering keeps its input and ignores late acknowledgement", function(context)
    local view = make_view(context)
    context.view = view
    local acknowledge
    view.backend.steer = function(_, _, _, _, callback)
      acknowledge = callback
      return true
    end
    submit(view, "first")
    submit(view, "second")
    view:cancel()
    acknowledge(true)
    test.same(view.prompt_queue, { "second" })
    test.equal(view.prompt_queue_paused, true)
  end)

  test.test("empty safe boundaries do not add continuation messages", function(context)
    local view, _, callbacks = make_view(context)
    context.view = view
    submit(view, "first")
    local count = #view.conversation.messages
    callbacks[1](true, nil, nil, { event = "tool_batch_complete" })
    test.equal(#view.conversation.messages, count)
  end)

  test.test("delivered input remains in history if the following request fails", function(context)
    local view, _, callbacks = make_view(context)
    context.view = view
    submit(view, "first")
    submit(view, "second")
    callbacks[1](true, nil, nil, { event = "tool_batch_complete" })
    callbacks[1](false, "request failed")
    test.same(view.prompt_queue, {})
    local delivered = 0
    for _, message in ipairs(view.conversation.messages) do
      if message.role == "user" and message.message == "second" then
        delivered = delivered + 1
      end
    end
    test.equal(delivered, 1)
  end)

  test.test("safe boundaries do not deliver input with unresolved tools", function(context)
    local view, _, callbacks = make_view(context)
    context.view = view
    submit(view, "first")
    submit(view, "second")
    view.conversation:add("tool_call", "pending", {
      meta = { call = { id = "pending", name = "read" } }, autosave = false
    })
    callbacks[1](true, nil, nil, { event = "tool_batch_complete" })
    test.same(view.prompt_queue, { "second" })
  end)

  for _, family in ipairs({ "http", "anthropic" }) do
    for _, streaming in ipairs({ false, true }) do
      test.test(family .. " delivers queued prompts after the complete tool batch (stream="
        .. tostring(streaming) .. ")", function(context)
        local agent = family == "http" and Ollama({ stream = streaming })
          or Anthropic({ stream = streaming })
        local backend = family == "http" and HttpBackend() or AnthropicBackend()
        local executed, requests, second_payload = 0, 0
        local view
        agent.tool_requires_approval = function() return false end
        agent:register_tool("read", {
          params = { { name = "path", type = "string" } },
          callback = function(path)
            executed = executed + 1
            test.equal(path, tostring(executed))
            test.same(view.prompt_queue, { "new direction", "also test it" })
            return "result " .. path
          end
        })
        view = PromptView({ agent = agent, backend = backend,
          conversation = Conversation(agent, context.project) })
        context.view = view
        view.conversation.title = "Queue Test"
        core.root_view.root_node:add_view(view)
        local function respond(options)
          requests = requests + 1
          if requests == 1 then
            submit(view, "new direction")
            submit(view, "also test it")
            view.prompt_doc:insert(1, 1, "unsent draft")
          else
            second_payload = json.decode(options.body)
          end
          local calls, blocks = {}, {}
          for i = 1, 2 do
            calls[i] = { id = "call_" .. i, type = "function",
              ["function"] = { name = "read", arguments = json.encode({ path = tostring(i) }) } }
            blocks[i] = { type = "tool_use", id = "call_" .. i,
              name = "read", input = { path = tostring(i) } }
          end
          if not streaming then
            local result = family == "http"
              and { choices = { { message = requests == 1
                and { content = "", tool_calls = calls } or { content = "done" } } } }
              or { role = "assistant", content = requests == 1 and blocks
                or { { type = "text", text = "done" } },
                stop_reason = requests == 1 and "tool_use" or "end_turn" }
            options.on_done(true, nil, result, { status = 200 })
          else
            options.on_header({ status = 200 })
            local function emit(name, data)
              options.on_chunk((name and "event: " .. name .. "\n" or "")
                .. "data: " .. json.encode(data) .. "\n\n")
            end
            if family == "http" then
              for i, call in ipairs(calls) do call.index = i - 1 end
              emit(nil, { choices = { { delta = requests == 1
                and { tool_calls = calls } or { content = "done" },
                finish_reason = requests == 1 and "tool_calls" or "stop" } } })
              options.on_chunk("data: [DONE]\n\n")
            else
              emit("message_start", { message = { role = "assistant", content = {} } })
              if requests == 1 then
                for i, block in ipairs(blocks) do
                  emit("content_block_start", { index = i - 1, content_block = block })
                  emit("content_block_delta", { index = i - 1,
                    delta = { type = "input_json_delta", partial_json = json.encode(block.input) } })
                  emit("content_block_stop", { index = i - 1 })
                end
              else
                emit("content_block_start", { index = 0,
                  content_block = { type = "text", text = "" } })
                emit("content_block_delta", { index = 0,
                  delta = { type = "text_delta", text = "done" } })
                emit("content_block_stop", { index = 0 })
              end
              emit("message_delta", { delta = {
                stop_reason = requests == 1 and "tool_use" or "end_turn" } })
              emit("message_stop", {})
            end
            options.on_done(true, nil, nil, { status = 200 })
          end
        end
        http.post = function(_, _, _, options) respond(options) end
        http.request = function(_, _, options) respond(options) end
        submit(view, "original task")
        wait_until(function() return not view:has_active_prompt_turn() end)
        test.equal(executed, 2)
        test.equal(requests, 2)
        test.same(view.prompt_queue, {})
        local users = {}
        for _, message in ipairs(view.conversation.messages) do
          if message.role == "user" and not (message.meta and message.meta.provider_only) then
            users[#users + 1] = message.message
          end
        end
        test.same(users, { "original task", "new direction", "also test it" })
        local encoded = json.encode(second_payload.messages)
        test.equal(encoded:find("new direction", 1, true) ~= nil, true)
        test.equal(encoded:find("Continue the task", 1, true) ~= nil, true)
        test.equal(encoded:find("result 2", 1, true) < encoded:find("new direction", 1, true), true)
        test.equal(view.conversation:to_markdown():find("Continue the task", 1, true), nil)
        test.equal(view.prompt_doc:get_text(1, 1, math.huge, math.huge), "unsent draft")
      end)
    end
  end

  test.test("provider failures pause pending work until explicitly resumed", function(context)
    local view, calls, callbacks = make_view(context)
    context.view = view
    submit(view, "first")
    submit(view, "second")
    callbacks[1](false, "HTTP 429")
    test.equal(view.prompt_queue_paused, true)
    test.equal(#calls, 1)
    submit(view, "third")
    test.same(view.prompt_queue, { "second", "third" })
    test.equal(#calls, 1)
    view:toggle_prompt_queue()
    wait_until(function() return #calls == 2 end)
    test.equal(calls[2], "second")
  end)

  test.test("does not overwrite a draft when restoring queued input", function(context)
    local view = make_view(context)
    context.view = view
    view:queue_prompt("first queued")
    view:queue_prompt("last queued")
    view.prompt_doc:insert(1, 1, "draft")
    test.equal(view:edit_queued_prompt(), false)
    test.equal(#view.prompt_queue, 2)
    view:clear_prompt()
    test.equal(view:edit_queued_prompt(), true)
    test.same(view.prompt_queue, { "first queued" })
    test.equal(view.prompt_doc:get_text(1, 1, math.huge, math.huge), "last queued")
  end)

  test.test("removes exactly the selected prompt and updates previews", function(context)
    local view = make_view(context)
    context.view = view
    view:queue_prompt("first\nline")
    view:queue_prompt("second")
    view:queue_prompt("third")
    test.equal(view.queue_panel:is_visible(), true)
    test.equal(view.queue_panel.list:get_row_text(1), "1. first line")
    test.equal(view:remove_queued_prompt(2), true)
    test.same(view.prompt_queue, { "first\nline", "third" })
    test.equal(view.queue_panel.list:get_row_text(2), "2. third")
    test.equal(view:remove_queued_prompt(9), false)
  end)

  test.test("waits for pending permissions and backend cleanup", function(context)
    local view, calls = make_view(context)
    context.view = view
    view:queue_prompt("follow up")
    view.pending_approval_request = { id = "approval" }
    test.equal(view:drain_prompt_queue(), false)
    view.pending_approval_request = nil
    view.backend.active = true
    test.equal(view:drain_prompt_queue(), false)
    view.backend.active = false
    view:update()
    wait_until(function() return #calls == 1 end)
    test.equal(calls[1], "follow up")
  end)

  test.test("new input cannot bypass an older queued prompt", function(context)
    local view, calls = make_view(context)
    context.view = view
    view:queue_prompt("older")
    submit(view, "newer")
    wait_until(function() return #calls == 1 end)
    test.equal(calls[1], "older")
    test.same(view.prompt_queue, { "newer" })
  end)

  test.test("sending from the prompt queues input rather than approving a visible permission", function(context)
    local view, calls = make_view(context)
    context.view = view
    local approved = false
    view.pending_approval_request = { id = "permission" }
    view.request_panel:enter("Approve tool", { suggest = function()
      return { { text = "Allow" }, { text = "Deny" } }
    end, submit = function() approved = true end })
    view.prompt_doc:insert(1, 1, "Do this after the current turn")
    core.set_active_view(view.prompt)
    test.equal(command.perform("assistant-conversation:send"), true)
    test.equal(approved, false)
    test.equal(#calls, 0)
    test.same(view.prompt_queue, { "Do this after the current turn" })
    test.equal(view.request_panel:is_visible(), true)
  end)

  test.test("cancelling a scheduled drain does not send its queued prompt", function(context)
    local view, calls = make_view(context)
    context.view = view
    view:queue_prompt("pending")
    view:drain_prompt_queue()
    view:cancel()
    wait_until(function() return not view.prompt_queue_scheduled end)
    test.equal(#calls, 0)
    test.same(view.prompt_queue, { "pending" })
  end)

  test.test("ignores whitespace-only submissions without clearing them", function(context)
    local view, calls = make_view(context)
    context.view = view
    submit(view, "  \n ")
    test.equal(#calls, 0)
    test.equal(#view.prompt_queue, 0)
    test.equal(view:queue_prompt(" \n "), false)
    test.equal(view.prompt_doc:get_text(1, 1, math.huge, math.huge), "  \n ")
  end)

  test.test("restores editor state with queued work paused and draft intact", function(context)
    local view = make_view(context)
    context.view = view
    view.prompt_queue_paused = true
    view:queue_prompt("unsent first")
    view:queue_prompt("unsent second")
    view.prompt_doc:insert(1, 1, "unfinished draft")
    local state = view:get_state()
    test.same(state.prompt_queue, { "unsent first", "unsent second" })
    state.prompt_queue[3] = false
    state.prompt_queue[4] = "  "
    local restored = PromptView.from_state(state)
    test.not_nil(restored)
    restored.closed = true
    test.same(restored.prompt_queue, { "unsent first", "unsent second" })
    test.equal(restored.prompt_queue_paused, true)
    test.equal(restored.prompt_doc:get_text(1, 1, math.huge, math.huge), "unfinished draft")
    for _, message in ipairs(restored.conversation.messages) do
      test.equal(message.message == "unsent first" or message.message == "unsent second", false)
    end
  end)

  test.test("native queue controls select, pause, remove and restore input", function(context)
    local view = make_view(context)
    context.view = view
    submit(view, "running")
    submit(view, "first queued")
    submit(view, "second queued")
    core.root_view:update()
    core.root_view:update()
    local panel = view.queue_panel
    local x, y = panel.list:get_content_offset()
    local row = panel.list.rows[2]
    core.root_view:on_mouse_pressed("left", x + 10, y + row.y + row.h / 2, 1)
    core.root_view:on_mouse_released("left", x + 10, y + row.y + row.h / 2)
    test.equal(panel.list:get_selected(), 2)
    click(panel.toggle)
    test.equal(view.prompt_queue_paused, true)
    click(panel.remove)
    test.same(view.prompt_queue, { "first queued" })
    core.root_view:update()
    click(panel.edit)
    test.equal(#view.prompt_queue, 0)
    test.equal(view.prompt_doc:get_text(1, 1, math.huge, math.huge), "first queued")
    test.equal(panel:is_visible(), false)
  end)

  test.test("renders queue previews beside pending permissions without overlap", function(context)
    local view = make_view(context)
    context.view = view
    view.active_prompt_turn = true
    view:queue_prompt("Add tests after the implementation is finished")
    view:queue_prompt("Review error handling and preserve existing changes")
    view:queue_prompt("Summarize verification results")
    view.request_panel:enter("Approve tool", {
      body = "Run the project tests?", suggest = function()
        return { { text = "Allow", info = "Execute the requested command" }, { text = "Deny" } }
      end, submit = function() end
    })
    for _, width in ipairs({ 900, 420 }) do
      core.root_view.size.x = width
      core.root_view:update()
      core.root_view:update()
      local queue, request = view.queue_panel, view.request_panel
      test.equal(request.position.y + request:get_height() <= queue.position.y, true)
      test.equal(view.transcript.position.y + view.transcript.size.y <= request.position.y, true)
      test.equal(queue.remove:get_right() <= width, true)
      core.clip_rect_stack = { { 0, 0, width, core.root_view.size.y } }
      renderer.begin_frame(core.window)
      renderer.set_clip_rect(0, 0, width, core.root_view.size.y)
      core.root_view:draw()
      renderer.end_frame()
      local directory = os.getenv("ASSISTANT_QUEUE_SCREENSHOTS")
      if directory then
        local frame = renderer.to_canvas(core.window, 0, 0, width, core.root_view.size.y)
        frame:save_image(directory .. "/prompt-queue-" .. width .. ".png")
      end
    end
  end)
end)
