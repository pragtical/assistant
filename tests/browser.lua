local test = require "core.test"
dofile("tests/helper.inc")
local core = require "core"
local config = require "core.config"
local common = require "core.common"
local json = require "core.json"
local browser = require "plugins.assistant.web.browser"
local runtime = require "plugins.assistant.web.runtime"
local setup = require "plugins.assistant.web.setup"
local context = require "plugins.assistant.tool_context"
local tools = require "plugins.assistant.tools"
local PromptView = require "plugins.assistant.promptview"
local Conversation = require "plugins.assistant.conversation"
local Ollama = require "plugins.assistant.agent.ollama"
local hash = require "plugins.assistant.web.sha256"
local SetupView = require "plugins.assistant.ui.websearchsetup"
local RootView = require "core.rootview"
local keymap = require "core.keymap"

test.describe("optional browser search", function()
  local old_config, old_start, old_confirm, root, fake, behavior, calls
  test.before_each(function()
    old_config, old_start = config.plugins.assistant, process.start
    config.plugins.assistant = common.merge({}, old_config)
    config.plugins.assistant.web_search_provider = "browser"
    config.plugins.assistant.web_browser_engine = "google"
    config.plugins.assistant.web_browser_channel = "chromium"
    config.plugins.assistant.web_browser_search_delay = 3
    config.plugins.assistant.web_browser_node = "test-node"
    root = assistant_test_temp_path("browser")
    common.mkdirp(root)
    calls, behavior = {}, "result"
    old_confirm = context.set_confirm_write(function() return true end)
    fake = { buffer = "", chunks = {}, alive = true }
    function fake:emit(value)
      local line = json.encode(value) .. "\n"
      for offset = 1, #line, 13 do table.insert(self.chunks, line:sub(offset, offset+12)) end
    end
    function fake:write(data)
      local written = math.min(11, #data)
      self.buffer = self.buffer .. data:sub(1, written)
      local ending = self.buffer:find("\n", 1, true)
      if ending then
        local message = json.decode(self.buffer:sub(1, ending-1))
        self.buffer = self.buffer:sub(ending+1)
        table.insert(calls, message)
        if message.method == "initialize" then self:emit({ event = "ready", protocol = behavior == "version" and 99 or 1,
          methods = behavior ~= "old-helper" and { "search", "fetch" } or nil,
          channels = { "chromium", "chrome", "msedge" } })
        elseif message.method == "search" or message.method == "fetch" or message.method == "resume" then
          if message.method ~= "resume" then self.operation = message.method end
          if behavior == "challenge" and message.method ~= "resume" then
            self:emit({ event = "needs_intervention", id = message.id, engine = "google", reason = "captcha", headed = false })
          elseif behavior == "malformed" then self.chunks = { "not json\n" }
          elseif behavior == "oversized" then self.chunks = { string.rep("x", 65537) }
          elseif behavior == "error" then self:emit({ event = "error", id = message.id, code = "rate_limited", message = "HTTP 429" })
          elseif behavior == "exit" then self.alive = false
          elseif self.operation == "fetch" then self:emit({ event = "result", kind = "page", id = message.id,
            url = "https://example.com/page", title = "Example page", status = 200,
            text = "Alpha\nneedle [literal]\nNeedle other", truncated = behavior == "truncated" })
          else self:emit({ event = "result", id = message.id, url = "https://www.google.com/search?q=test", results = {
            { title = "Example", url = "https://example.com/", snippet = "Result snippet" }
          } }) end
        end
      end
      return written
    end
    function fake:read_stdout() return table.remove(self.chunks, 1) end
    function fake:read_stderr() return "" end
    function fake:running() return self.alive end
    function fake:close_stream() self.alive = false end
    function fake:kill() self.alive = false end
    process.start = function(argv)
      if argv[1] ~= "test-node" then return nil, "Unrelated subprocess disabled in browser fixture" end
      return fake
    end
  end)
  test.after_each(function()
    browser.stop()
    process.start, config.plugins.assistant = old_start, old_config
    context.set_confirm_write(old_confirm)
    common.rm(root, true)
  end)

  test.it("does not launch a process when disabled or when setup view opens", function()
    local launches = 0
    process.start = function() launches = launches+1; return fake end
    config.plugins.assistant.web_search_provider = "http"
    test.equal(browser.search("test"), false)
    local view = SetupView()
    view:set_size(420, 700)
    view:update()
    test.equal(launches, 0)
    test.ok(view.instructions.original_label:find("npm ci", 1, true))
  end)

  test.it("renders setup at narrow widths and supports keyboard navigation", function()
    local previous_root, previous_view = core.root_view, core.active_view
    local ok, err = pcall(function()
      core.root_view = RootView()
      core.root_view.root_node.is_primary_node = true
      core.root_view.size.y = 700
      local view = SetupView()
      core.root_view:get_active_node():add_view(view)
      for _, width in ipairs({ 900, 420 }) do
        core.root_view.size.x = width
        core.root_view:update(); core.root_view:update()
        for _, button in ipairs(view.buttons) do
          test.ok(button.position.x >= view.position.x)
          test.ok(button.position.x + button:get_width() <= view.position.x + view.size.x)
        end
        local content_width = view.instructions:get_content_size()
        test.ok(content_width <= view.instructions:get_width() + 1)
        local directory = os.getenv("ASSISTANT_BROWSER_SCREENSHOTS")
        if directory then
          core.clip_rect_stack = { { 0, 0, width, 700 } }
          renderer.begin_frame(core.window)
          renderer.set_clip_rect(0, 0, width, 700)
          core.root_view:draw(); renderer.end_frame()
          renderer.to_canvas(core.window, 0, 0, width, 700):save_image(directory .. "/setup-" .. width .. ".png")
        end
      end
      core.set_active_view(view)
      keymap.on_key_pressed("tab")
      test.equal(core.active_view, view.check)
      keymap.on_key_pressed("tab")
      test.equal(core.active_view, view.install)
      view:focus_control(-1)
      test.equal(core.active_view, view.check)
    end)
    core.root_view, core.active_view = previous_root, previous_view
    assert(ok, err)
  end)

  test.it("handles partial writes and fragmented result frames", function()
    local ok, result = browser.search("test", 3, 2000, { project_dir = root })
    test.equal(ok, true)
    test.ok(result:find("https://example.com/", 1, true))
    test.ok(result:find("untrusted data", 1, true))
    test.equal(calls[2].limit, 3)
    test.equal(calls[2].engine, "google")
    test.equal(calls[2].channel, "chromium")
    test.equal(calls[2].searchDelay, 3000)
  end)

  test.it("forwards an explicitly selected installed browser channel", function()
    config.plugins.assistant.web_browser_channel = "chrome"
    local ok, result = browser.search("test", 3, 2000, { project_dir = root })
    test.equal(ok, true, result)
    test.equal(calls[2].channel, "chrome")
  end)

  test.it("defaults to DuckDuckGo when no browser engine is configured", function()
    config.plugins.assistant.web_browser_engine = nil
    local ok, result = browser.search("test", 3, 2000, { project_dir = root })
    test.equal(ok, true, result)
    test.equal(calls[2].engine, "duckduckgo")
    test.ok(tools.approval_key("web_search"):find(":duckduckgo:", 1, true))
    test.ok(tools.approval_body("web_search", "Arguments: test"):find("duckduckgo", 1, true))
    test.ok(tools.approval_details("web_search"):find("duckduckgo", 1, true))
  end)

  test.it("routes verification to its conversation and resumes the same tool call", function()
    behavior = "challenge"
    local conversation, actions = { project_dir = root }, {}
    browser.register_view(conversation, function(message, respond)
      table.insert(actions, message.event)
      if respond then respond("resume") end
    end)
    local ok, result = browser.search("test", 2, 2000, conversation)
    test.equal(ok, true, result)
    test.same(actions, { "needs_intervention", "finished" })
    test.equal(calls[3].method, "resume", json.encode(calls))
    test.equal(calls[3].id, calls[2].id)
  end)

  test.it("fetches rendered page text and searches it without using HTTP", function()
    local ok, result = tools.web_fetch("https://example.com/page")
    test.equal(ok, true, result)
    test.ok(result:find("Rendered page text", 1, true))
    test.ok(result:find("needle [literal]", 1, true))
    test.equal(calls[2].method, "fetch")
    ok, result = tools.web_find("https://example.com/page", "[literal]")
    test.equal(ok, true, result)
    test.ok(result:find("2:needle [literal]", 1, true))
    test.equal(calls[3].method, "fetch")
    ok, result = tools.web_find("https://example.com/page", "^Needle", false)
    test.equal(ok, true, result)
    test.ok(result:find("3:Needle other", 1, true))
    behavior = "truncated"
    ok, result = tools.web_find("https://example.com/page", "missing")
    test.equal(ok, true, result)
    test.ok(result:find("truncated", 1, true))
  end)

  test.it("resumes browser page verification through the same conversation", function()
    behavior = "challenge"
    local conversation = { project_dir = root }
    browser.register_view(conversation, function(_, respond) if respond then respond("resume") end end)
    local ok, result = browser.fetch("https://example.com/page", 2000, conversation)
    test.equal(ok, true, result)
    test.equal(result.body, "Alpha\nneedle [literal]\nNeedle other")
    test.equal(calls[3].method, "resume")
    test.equal(calls[3].id, calls[2].id)
  end)

  test.it("rejects browser page writes and custom headers instead of falling back to HTTP", function()
    test.equal(tools.web_fetch("https://example.com/page", "POST", nil, "payload"), false)
    test.equal(tools.web_fetch("https://example.com/page", "GET", { Authorization = "secret" }), false)
    test.equal(browser.fetch("http://example.com/page"), false)
    test.equal(#calls, 0)
  end)

  test.it("asks for browser page permission separately from HTTP grants", function()
    local registered = tools.register_agent_tools(Ollama()).tools
    test.equal(registered.web_fetch.requires_approval({ url = "https://example.com/page" }), true)
    test.equal(registered.web_find.requires_approval({ url = "https://example.com/page" }), true)
    test.equal(tools.approval_key("web_fetch"), "web_fetch:browser:page")
    context.set_confirm_write(function() return false end)
    test.equal(tools.web_fetch("https://example.com/page"), false)
    test.equal(#calls, 0)
  end)

  test.it("reports old helpers without leaving page requests pending", function()
    behavior = "old-helper"
    local ok, result = browser.fetch("https://example.com/page")
    test.equal(ok, false)
    test.ok(result:find("Repair/update", 1, true))
    test.equal(browser.is_busy(), false)
  end)

  test.it("reports verification without an Assistant view instead of hanging", function()
    behavior = "challenge"
    local ok, result = browser.search("test", 2, 2000, { project_dir = root })
    test.equal(ok, false)
    test.ok(result:find("human verification", 1, true))
  end)

  test.it("cancels while awaiting verification and ignores stale Resume callbacks", function()
    behavior = "challenge"
    local conversation, stale, cancelled = { project_dir = root }, nil, false
    browser.register_view(conversation, function(_, respond)
      if respond then stale = respond; cancelled = true end
    end)
    local ok = browser.search("test", 2, 2000, conversation, { is_cancelled = function() return cancelled end })
    test.equal(ok, false)
    local count = #calls
    stale("resume")
    test.equal(#calls, count)
  end)

  for _, failure in ipairs({ "version", "malformed", "oversized", "error", "exit" }) do
    test.it("finishes with a clear error for " .. failure, function()
      behavior = failure
      local ok, result = browser.search("test", 2, 2000, { project_dir = root })
      test.equal(ok, false)
      test.ok(type(result) == "string" and #result > 0)
    end)
  end

  test.it("rejects invalid arguments before starting the helper", function()
    local launches = 0
    process.start = function() launches = launches+1; return fake end
    test.equal(browser.search("", 2), false)
    test.equal(browser.search("test", 11), false)
    test.equal(browser.search("test", 1.5), false)
    test.equal(launches, 0)
  end)

  test.it("keeps browser grants separate from HTTP and other engines", function()
    local google = tools.approval_key("web_search")
    test.ok(google ~= "web_search")
    config.plugins.assistant.web_browser_engine = "bing"
    test.ok(tools.approval_key("web_search") ~= google)
    config.plugins.assistant.web_search_provider = "http"
    test.equal(tools.approval_key("web_search"), "web_search")
    test.equal(tools.approval_key("read"), "read")
  end)

  test.it("validates managed manifests before downloading executable artifacts", function()
    test.equal(setup.validate_manifest({}, "linux-x64"), nil)
    test.equal(setup.validate_manifest({ version = runtime.version, platforms = {} }, "linux-x64"), nil)
    local artifact = { url = "https://github.com/pragtical/assistant/releases/download/browser-v1.0.0/test", sha256 = string.rep("a", 64) }
    local manifest = { version = runtime.version, platforms = { ["linux-x64"] = { node = artifact, bundle = artifact } } }
    test.not_nil(setup.validate_manifest(manifest, "linux-x64"))
    artifact.url = "http://github.com/unsafe"
    test.equal(setup.validate_manifest(manifest, "linux-x64"), nil)
  end)

  test.it("matches standard SHA-256 vectors including padding and chunk boundaries", function()
    local vectors = {
      { "", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" },
      { "abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" },
      { string.rep("a", 1000000), "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0" }
    }
    for _, vector in ipairs(vectors) do
      local path = root .. PATHSEP .. "hash"
      local file = assert(io.open(path, "wb")); file:write(vector[1]); file:close()
      test.equal(hash(path), vector[2])
    end
  end)

  test.it("isolates active tool context across yielding conversations", function()
    local a, b = {}, {}
    local first = coroutine.create(function()
      context.with_active_conversation(a, function()
        test.equal(context.active_conversation(), a)
        coroutine.yield()
        test.equal(context.active_conversation(), a)
      end)
    end)
    test.ok(coroutine.resume(first))
    context.with_active_conversation(b, function() test.equal(context.active_conversation(), b) end)
    test.ok(coroutine.resume(first))
    test.equal(context.active_conversation(), nil)
  end)

  test.it("does not leak a waiting tool approval into another coroutine", function()
    context.set_confirm_write(function() return false end)
    local approved = coroutine.create(function()
      context.with_active_conversation({}, function()
        test.equal(context.confirm("write_path", root), true)
        coroutine.yield()
        test.equal(context.confirm("write_path", root), true)
      end, { confirm = function() return true end })
    end)
    test.ok(coroutine.resume(approved))
    test.equal(context.confirm("write_path", root), false)
    test.ok(coroutine.resume(approved))
    test.equal(context.confirm("write_path", root), false)
  end)

  test.it("uses inline choices for origin permission without approving on selection", function()
    local agent, actions = Ollama(), {}
    local view = PromptView({ agent = agent, conversation = Conversation(agent, root), backend = { cancel = function() end } })
    view:handle_browser_search({ id = "browser-origin", reason = "origin", origin = "https://example.com" }, function(action)
      table.insert(actions, action)
    end)
    test.equal(#actions, 0)
    test.ok(view.request_panel:submit())
    test.same(actions, { "approve_origin" })
    view:handle_browser_search({ id = "browser-origin", event = "finished" })
    test.equal(view.pending_browser_request, nil)
    view:cancel()
  end)
end)
