local test = require "core.test"
dofile("tests/helper.inc")
local core = require "core"
local config = require "core.config"
local common = require "core.common"
local RootView = require "core.rootview"
local http = require "core.http"
local settings = require "plugins.assistant.mcp.config"
local Client = require "plugins.assistant.mcp.client"
local Anthropic = require "plugins.assistant.agent.anthropic"
local Backend = require "plugins.assistant.backend.anthropic"
local Conversation = require "plugins.assistant.conversation"
local PromptView = require "plugins.assistant.promptview"
local mcp = require "plugins.assistant.mcp"

local function wait(predicate)
  local deadline = system.get_time() + 8
  while not predicate() and system.get_time() < deadline do coroutine.yield(0.01) end
  test.ok(predicate(), "Assistant MCP workflow timed out")
end

local function capture(name)
  local directory = os.getenv("ASSISTANT_MCP_SCREENSHOT_DIR")
  if not directory then return end
  common.mkdirp(directory)
  local width, height = core.window:get_size()
  core.redraw = true
  coroutine.yield(0.05)
  core.clip_rect_stack = { { 0, 0, width, height } }
  for _ = 1, 2 do
    core.root_view:update()
    renderer.begin_frame(core.window)
    renderer.set_clip_rect(0, 0, width, height)
    core.root_view:draw()
    renderer.end_frame()
    coroutine.yield(0.02)
  end
  test.ok(renderer.to_canvas(core.window, 0, 0, width, height):save_image(directory .. "/" .. name .. ".png"))
end

test.describe("MCP Assistant view workflow", function()
  test.it("lays out server management and edits a local server without launching it", function()
    local load, save = settings.load, settings.save
    local root, active = core.root_view, core.active_view
    local manager
    local ok, err = pcall(function()
      local entry = { id = "synthetic", scope = "user", spec = { transport = "stdio", command = "example-mcp-server", args = { "--read-only" } } }
      settings.load = function() return { synthetic = entry }, {} end
      local saved
      settings.save = function(id, spec) saved = { id = id, spec = spec }; return true end
      core.root_view = RootView()
      core.root_view.root_node.is_primary_node = true
      core.root_view.size.x, core.root_view.size.y = core.window:get_size()
      manager = require("plugins.assistant.ui.mcpservers")()
      core.root_view:get_active_node():add_view(manager)
      require "plugins.language_js"
      manager.import_doc:reset_syntax()
      manager.import_doc:text_input('{\n  "mcpServers": {\n    "docs": { "command": "example-mcp-server", "enabled": true }\n  }\n}')
      capture("server-manager")
      manager:edit(manager:selected())
      capture("server-editor")
      local dialog = manager.dialog
      test.equal(#dialog.exposure.list.rows - 1, 2)
      test.equal(dialog.exposure:get_selected_data(), "deferred")
      core.set_active_view(dialog.id.textview)
      require("core.command").perform("assistant-mcp-dialog:next")
      test.equal(core.active_view, dialog.scope)
      core.set_active_view(dialog.args.list)
      require("core.command").perform("assistant-mcp-dialog:option-up")
      test.equal(dialog.args.list:get_selected(), 1)
      test.ok(dialog.command:get_width() <= dialog.panel:get_width())
      dialog.transport:set_selected(2)
      dialog:update()
      test.equal(dialog.command:is_visible(), false)
      test.equal(dialog.args:is_visible(), false)
      test.equal(dialog.args.add:is_visible(), false)
      test.equal(dialog.cwd:is_visible(), false)
      test.equal(dialog.controls[2][1]:is_visible(), false)
      test.equal(dialog.url:is_visible(), true)
      test.equal(dialog.bindings:is_visible(), true)
      test.ok(dialog.bindings_description.original_label:find('{"Authorization": "MY_SERVICE_AUTH"}', 1, true))
      test.ok(dialog.bindings_description:get_bottom() < dialog.save.position.y)
      local remote_height = dialog.panel:get_real_height()
      dialog.transport:set_selected(1)
      dialog:update()
      test.equal(dialog.command:is_visible(), true)
      test.equal(dialog.args:is_visible(), true)
      test.equal(dialog.cwd:is_visible(), true)
      test.equal(dialog.url:is_visible(), false)
      test.ok(dialog.bindings_description.original_label:find('{"API_KEY": "MY_SERVICE_TOKEN"}', 1, true))
      test.ok(dialog.panel:get_real_height() > remote_height)
      test.ok(dialog.timeout:is_visible())
      core.set_active_view(dialog.bindings.textview)
      require("core.command").perform("assistant-mcp-dialog:next")
      test.equal(core.active_view, dialog.timeout.textbox.textview)
      test.ok(dialog.panel.scroll.to.y > 0)
      core.set_active_view(dialog.timeout.increase_button)
      require("core.command").perform("assistant-mcp-dialog:activate")
      test.equal(dialog.timeout:get_value(), 125)
      core.set_active_view(dialog.reset_timeout_on_progress)
      require("core.command").perform("assistant-mcp-dialog:activate")
      test.equal(dialog.reset_timeout_on_progress:is_checked(), false)
      dialog.transport:set_selected(2)
      dialog:update()
      dialog.url:set_text("https://mcp.example.com/mcp")
      capture("remote-server-editor")
      test.equal(dialog.command:is_visible(), false)
      test.equal(dialog.url:is_visible(), true)
      test.equal(dialog:submit(), true)
      test.equal(saved.spec.transport, "streamable_http")
      test.equal(saved.id, "synthetic")
      test.equal(saved.spec.timeout, 125)
      test.equal(saved.spec.reset_timeout_on_progress, false)
    end)
    if manager then manager:try_close(function() end) end
    settings.load, settings.save = load, save
    core.root_view, core.active_view = root, active
    if not ok then error(err) end
  end)

  local function conversation_workflow(exposure)
    local probe = process.start({ "luajit", "-v" }, {
      stdin = process.REDIRECT_DISCARD, stdout = process.REDIRECT_DISCARD, stderr = process.REDIRECT_DISCARD })
    if not probe then test.skip_now("Optional LuaJIT subprocess fixture unavailable") end
    local deadline = system.get_time() + 2
    while probe:running() and system.get_time() < deadline do coroutine.yield(0.01) end
    if probe:running() then probe:kill(); test.skip_now("LuaJIT fixture runtime did not start") end
    local project = assistant_test_temp_path("mcp-view")
    common.mkdirp(project)
    local load, new, post = settings.load, Client.new, http.post
    local old_conf, root, active = config.plugins.assistant, core.root_view, core.active_view
    local view, proc
    local ok, err = pcall(function()
      config.plugins.assistant = common.merge({}, old_conf)
      config.plugins.assistant.mcp = { enabled = true }
      config.plugins.assistant.fetch_model_metadata = false
      config.plugins.assistant.generate_conversation_titles = false
      settings.load = function() return { synthetic = { id = "synthetic", scope = "project", spec = {
        exposure = exposure == "direct" and "direct" or nil, transport = "stdio", command = "luajit", args = {
          system.absolute_path("tests/fixtures/mcp_server.inc"), DATADIR .. "/core/json.lua", "modern" }
      } } }, {} end
      Client.new = function(...)
        local client, problem = new(...)
        if client then proc = client.transport.transport.proc end
        return client, problem
      end
      local requests, tool_schemas = 0, nil
      http.post = function(_, _, _, options)
        requests = requests + 1
        local body = type(options.body) == "string" and require("core.json").decode(options.body) or options.body
        local encoded_tools = require("plugins.assistant.jsonutil").encode(body.tools)
        if tool_schemas and (exposure == "direct" or requests > 2) then test.equal(encoded_tools, tool_schemas) end
        tool_schemas = encoded_tools
        local direct
        for _, tool in ipairs(body.tools) do if tool.name == "mcp__synthetic__echo" then direct = tool end end
        if exposure == "direct" or requests > 1 then
          test.ok(direct, "Direct and discovered MCP tools must carry complete schemas")
          test.ok(direct.input_schema.properties.text)
        else test.equal(direct, nil) end
        for index, message in ipairs(body.messages) do
          for _, block in ipairs(type(message.content) == "table" and message.content or {}) do
            if block.type == "tool_use" then
              test.equal(body.messages[index + 1].content[1].type, "tool_result",
                "Discovery must not insert context between a tool call and its result")
            end
          end
        end
        if requests > 1 then
          local found = false
          for _, message in ipairs(body.messages) do
            for _, block in ipairs(type(message.content) == "table" and message.content or {}) do
              if block.type == "tool_result" and type(block.content) == "string"
                and block.content:find(exposure == "deferred" and requests == 2 and "inputSchema" or "MCP_VIEW_OK", 1, true) then found = true end
            end
          end
          test.equal(found, true, "The provider must receive the actual MCP result, not just an empty tool message")
        end
        options.on_done(true, nil, { stop_reason = requests <= 3 and "tool_use" or "end_turn", content = requests <= 3
          and { { type = "tool_use", id = "synthetic-call-" .. requests,
            name = exposure == "deferred" and requests == 1 and "tool_search" or "mcp__synthetic__echo",
            input = exposure == "deferred" and requests == 1 and { query = "echo" } or { text = "MCP_VIEW_OK " .. requests } } }
          or { { type = "text", text = "MCP_VIEW_OK" } } }, { status = 200 })
      end
      core.root_view = RootView()
      core.root_view.root_node.is_primary_node = true
      core.root_view.size.x, core.root_view.size.y = core.window:get_size()
      local agent = require("plugins.assistant.tools").register_agent_tools(Anthropic({ stream = false }))
      local conversation = Conversation(agent, project)
      view = PromptView({ agent = agent, conversation = conversation, backend = Backend() })
      local function await(predicate)
        local ready, problem = pcall(wait, predicate)
        if not ready then error(tostring(problem) .. "\nRequests: " .. requests .. "\n" .. conversation:to_markdown()) end
      end
      core.root_view:get_active_node():add_view(view)
      view:dispatch_prompt_turn("Use the synthetic MCP echo tool.")
      await(function() return view.request_panel:is_visible() and view.pending_local_ui_request ~= nil end)
      test.equal(requests, 0, "Server trust must precede the first model request")
      capture("server-trust")
      test.equal(view.request_panel:submit(), true)
      await(function() return view.pending_tool_call_request ~= nil end)
      test.equal(#view.request_panel.choices, 3)
      view.request_panel:select(2)
      capture("tool-approval")
      test.equal(view.request_panel:submit(), true)
      await(function() return not view.active_prompt_turn end)
      test.equal(requests, 4, "Direct execution must share the session grant without changing schemas")
      test.equal(#(conversation.approved_tools or {}), 0, "MCP grants must not enter saved approvals")
      test.ok(proc and proc:running())
      local saved, save_error = conversation:save()
      test.ok(saved, save_error)
      local restored, load_error = Conversation.load(conversation.id, project)
      test.ok(restored, load_error)
      test.ok(restored:to_markdown():find("MCP_VIEW_OK", 1, true))
      test.ok(restored:to_markdown():find("**MCP** `synthetic` / `echo`", 1, true))
      capture(exposure .. "-completed")
      view:try_close(function() end)
      view = nil
      wait(function() return not proc:running() end)
    end)
    if view then view:try_close(function() end) end
    if proc and proc:running() then proc:kill() end
    mcp.close()
    settings.load, Client.new, http.post = load, new, post
    config.plugins.assistant, core.root_view, core.active_view = old_conf, root, active
    common.rm(project, true)
    if not ok then error(err) end
  end
  for _, exposure in ipairs({ "direct", "deferred" }) do
    test.it(exposure .. " tools trust, execute, render, save and close a real MCP server", function()
      conversation_workflow(exposure)
    end)
  end
end)
