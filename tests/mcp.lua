local test = require "core.test"
dofile("tests/helper.inc")
local config = require "core.config"
local core = require "core"
local common = require "core.common"
local json = require "core.json"
local jsonutil = require "plugins.assistant.jsonutil"
local settings = require "plugins.assistant.mcp.config"
local Client = require "plugins.assistant.mcp.client"
local catalog = require "plugins.assistant.mcp.catalog"
local Http = require "plugins.assistant.mcp.http"
local auth = require "plugins.assistant.mcp.auth"
local mcp = require "plugins.assistant.mcp"
local Agent = require "plugins.assistant.agent"
local Anthropic = require "plugins.assistant.agent.anthropic"
local Conversation = require "plugins.assistant.conversation"
local PromptView = require "plugins.assistant.promptview"
local http = require "core.http"
local storage = require "core.storage"
local permission = require "plugins.assistant.permission"

local function factory(handler, messages)
  return function(_, receive)
    local transport = {}
    function transport:send(message)
      if messages then messages[#messages + 1] = message end
      local result, err = handler(message)
      if result or err then receive({ jsonrpc = "2.0", id = message.id, result = result, error = err }) end
      return true
    end
    function transport:close() self.closed = true end
    return transport
  end
end

local function modern(message)
  if message.method == "server/discover" then return { supportedVersions = { "2026-07-28" }, capabilities = { tools = {} } } end
end

test.describe("MCP client", function()
  test.before_each(function(ctx)
    ctx.active = core.active_view
    ctx.userdir = USERDIR
    ctx.process_start = process.start
    ctx.add_thread, ctx.time = core.add_thread, system.get_time
    ctx.load, ctx.resolve, ctx.new, ctx.request = settings.load, settings.resolve, Client.new, http.request
    ctx.conf = config.plugins.assistant.mcp
    config.plugins.assistant.mcp = { enabled = true, servers = {} }
    ctx.storage_load, ctx.storage_save = storage.load, storage.save
    ctx.project_stores = {}
    storage.load = function(module, key, directory)
      if module ~= "assistant" or key ~= "mcp" and key ~= "mcp.lua" then
        return ctx.storage_load(module, key, directory)
      end
      test.equal(module, "assistant"); test.equal(key, directory and "mcp.lua" or "mcp")
      local value = ctx.stored
      if directory then value = ctx.project_stores[directory] end
      return value and json.decode(jsonutil.encode(value, { literal_strings = true }))
    end
    storage.save = function(module, key, value, directory)
      if module ~= "assistant" or key ~= "mcp" and key ~= "mcp.lua" then
        return ctx.storage_save(module, key, value, directory)
      end
      test.equal(module, "assistant"); test.equal(key, directory and "mcp.lua" or "mcp")
      local saved = json.decode(jsonutil.encode(value, { literal_strings = true }))
      if directory then ctx.project_stores[directory] = saved else ctx.stored = saved end
      return true
    end
  end)
  test.after_each(function(ctx)
    if ctx.view then ctx.view:try_close(function() end) end
    rawset(_G, "USERDIR", ctx.userdir)
    process.start = ctx.process_start
    core.add_thread, system.get_time = ctx.add_thread, ctx.time
    mcp.close()
    settings.load, settings.resolve, Client.new, http.request = ctx.load, ctx.resolve, ctx.new, ctx.request
    config.plugins.assistant.mcp = ctx.conf
    storage.load, storage.save = ctx.storage_load, ctx.storage_save
    if ctx.client then ctx.client:close() end
    if ctx.project then common.rm(ctx.project, true) end
    if ctx.dialog then ctx.dialog:on_close() end
    if ctx.manager then ctx.manager:try_close(function() end) end
    core.active_view = ctx.active
  end)

  test.it("validates executable, transport, argument and credential definitions", function()
    test.ok(settings.validate("docs", { command = "example-server", args = { "--read-only" } }))
    test.ok(settings.validate("docs", { url = "https://example.com/mcp", headers_from_env = { Authorization = "MCP_TOKEN" } }))
    for _, spec in ipairs({ { url = "http://example.com/mcp" }, { command = "bad\ncommand" },
      { command = "server", args = "--bad" }, { command = "server", env = { KEY = "secret" } },
      { url = "https://user:password@example.com/mcp" }, { transport = "sse", url = "https://example.com" },
      { command = "server", timeout = -1 }, { command = "server", enabled = "yes" } }) do
      test.equal(settings.validate("docs", spec), nil)
    end
  end)

  test.it("imports data without running executables and rejects secret literals", function()
    local value = settings.import('{"mcpServers":{"docs":{"command":"never-launch","args":[]}}}')
    test.equal(value.docs.command, "never-launch")
    test.equal(settings.import('{"mcpServers":{"docs":{"url":"https://example.com","headers":{"Authorization":"secret"}}}}'), nil)
  end)

  test.it("stores user definitions only through core.storage and supports removal", function(ctx)
    test.equal(settings.save("synthetic", { command = "example-server", args = { "--read-only" } }), true)
    test.equal(ctx.stored.version, 1)
    test.equal(settings.load().synthetic.scope, "user")
    test.equal(settings.save("synthetic", nil), true)
    test.equal(next(ctx.stored.servers), nil)
    test.equal(next((settings.load())), nil)
  end)

  test.it("reports storage failures without falling back to custom files", function(ctx)
    storage.save = function() return false end
    local ok, err = settings.save("synthetic", { command = "example-server" })
    test.equal(ok, false)
    test.ok(err:find("editor storage", 1, true))
    test.equal(ctx.stored, nil)
    storage.load = function() error("synthetic failure") end
    local definitions, errors = settings.load()
    test.equal(next(definitions), nil)
    test.equal(#errors, 1)
    test.equal(settings.save("synthetic", { command = "example-server" }), false)
    storage.load = function() return { version = 99, servers = {} } end
    test.equal(settings.save("synthetic", { command = "example-server" }), false)
  end)

  test.it("round-trips user definitions through the actual editor storage API", function(ctx)
    ctx.project = assistant_test_temp_path("mcp-native-storage")
    common.mkdirp(ctx.project)
    local userdir = USERDIR
    rawset(_G, "USERDIR", ctx.project)
    storage.load, storage.save = ctx.storage_load, ctx.storage_save
    local ok, err = pcall(function()
      test.equal(settings.save("synthetic", { command = "example-server" }), true)
      local definitions = settings.load()
      test.equal(definitions.synthetic.spec.command, "example-server")
      test.ok(system.get_file_info(ctx.project .. "/storage/assistant/mcp"))
      test.equal(system.get_file_info(ctx.project .. "/assistant/mcp.json"), nil)
    end)
    rawset(_G, "USERDIR", userdir)
    if not ok then error(err) end
  end)

  test.it("writes pretty serialized project data and rejects executable Lua", function(ctx)
    ctx.project = assistant_test_temp_path("mcp-project-lua")
    common.mkdirp(ctx.project)
    rawset(_G, "USERDIR", ctx.project .. "/user")
    storage.load, storage.save = ctx.storage_load, ctx.storage_save
    local arguments = { "Unicode: \195\169", "quote\" slash\\ newline\n", "return os.execute('never')" }
    test.equal(settings.save("synthetic", { command = "example-server", args = arguments }, ctx.project), true)
    local path = ctx.project .. "/.pragtical/assistant/mcp.lua"
    test.ok(path:match("/mcp%.lua$"))
    local file = assert(io.open(path, "rb"))
    local text = file:read("*a"); file:close()
    test.ok(text:find("return {\n", 1, true))
    local definition = settings.load(ctx.project).synthetic
    for index, value in ipairs(arguments) do test.equal(definition.spec.args[index], value) end
    for _, source in ipairs({ "return (function() while true do end end)()", "os.execute('never')",
      "return { [1] = function() end }", "return { [1] = _G }", "return { [1] = 1 + 2 }" }) do
      file = assert(io.open(path, "wb")); assert(file:write(source)); file:close()
      local entries, errors = settings.load(ctx.project)
      test.equal(next(entries), nil)
      test.equal(#errors, 1)
      test.equal(settings.save("other", { command = "example-server" }, ctx.project), false)
    end
  end)

  test.it("round-trips project configuration and reports scope conflicts", function(ctx)
    ctx.project = assistant_test_temp_path("mcp-config")
    common.mkdirp(ctx.project)
    test.equal(settings.save("docs", { command = "server" }, ctx.project), true)
    local definitions = settings.load(ctx.project)
    test.equal(definitions.docs.scope, "project")
    test.equal(settings.save("docs", { command = "other" }), true)
    local merged, errors = settings.load(ctx.project)
    test.equal(merged.docs.scope, "user")
    test.equal(#errors, 1)
  end)

  test.it("makes identity stable and sensitive to argument changes", function()
    test.equal(settings.identity({ command = "x", timeout = 1 }), settings.identity({ timeout = 1, command = "x" }))
    test.ok(settings.identity({ args = { "x" } }) ~= settings.identity({ args = { "y" } }))
  end)

  test.it("replaces existing saved arguments and leaves no temporary config", function(ctx)
    ctx.project = assistant_test_temp_path("mcp-save-arguments")
    common.mkdirp(ctx.project)
    test.equal(settings.save("synthetic", { command = "example-mcp-server", args = { "original" } }), true)
    local saved, problem = settings.save("synthetic", { command = "example-mcp-server", args = { "original", "--headless" } })
    test.equal(saved, true, problem)
    local definitions = settings.load()
    test.equal(#definitions.synthetic.spec.args, 2)
    test.equal(definitions.synthetic.spec.args[2], "--headless")
    test.equal(ctx.stored.servers.synthetic.args[2], "--headless")
    test.equal(system.get_file_info(ctx.project .. "/mcp.json"), nil)
  end)

  test.it("reports project storage failures without writing a temporary file", function(ctx)
    ctx.project = assistant_test_temp_path("mcp-false-save")
    common.mkdirp(ctx.project)
    test.equal(settings.save("synthetic", { command = "original-server" }, ctx.project), true)
    storage.save = function() return false end
    local saved, err = settings.save("synthetic", { command = "changed-server" }, ctx.project)
    test.equal(saved, false)
    test.ok(err:find("editor storage", 1, true))
    test.equal(system.get_file_info(ctx.project .. "/.pragtical/assistant/mcp.lua.tmp"), nil)
    test.equal(settings.load(ctx.project).synthetic.spec.command, "original-server")
  end)

  test.it("persists argument-list edits from the server dialog", function(ctx)
    ctx.project = assistant_test_temp_path("mcp-dialog-arguments")
    common.mkdirp(ctx.project)
    test.equal(settings.save("synthetic", { command = "example-mcp-server", args = { "original" } }), true)
    local entry = settings.load().synthetic
    ctx.dialog = require("plugins.assistant.ui.mcpserverdialog")(ctx.project, entry)
    ctx.dialog.args:add_item("--headless")
    test.equal(ctx.dialog:submit(), true)
    local definition = settings.load().synthetic
    test.equal(#definition.spec.args, 2)
    test.equal(definition.spec.args[2], "--headless")
  end)

  test.it("reports missing credentials without including variable values", function()
    local value, err = settings.resolve({ transport = "streamable_http", url = "https://example.com", headers_from_env = { Authorization = "ASSISTANT_TEST_NONEXISTENT_MCP_SECRET" } })
    test.equal(value, nil)
    test.ok(err:find("Authorization", 1, true))
  end)

  test.it("explains the editor PATH when a configured executable cannot start", function()
    process.start = function() return nil, "not found" end
    local client, err = Client.new({ transport = "stdio", command = { "example-mcp-server" }, env = {} })
    test.equal(client, nil)
    test.ok(err:find("example-mcp-server", 1, true))
    test.ok(err:find("Pragtical's PATH", 1, true))
    test.ok(err:find("absolute path", 1, true))
  end)

  test.it("preserves desktop display settings without inheriting unrelated credentials", function(ctx)
    local inherited, alive = {}, true
    process.start = function(_, options)
      local block = options.env({ PATH = "/usr/bin", HOME = "/home/example",
        DISPLAY = ":9", WAYLAND_DISPLAY = "wayland-test", XDG_RUNTIME_DIR = "/tmp/runtime-example",
        XAUTHORITY = "/tmp/xauth-example", DBUS_SESSION_BUS_ADDRESS = "unix:path=/tmp/bus-example",
        UNRELATED_SECRET = "synthetic-secret" })
      for entry in block:gmatch("[^%z]+") do
        local name, value = entry:match("^([^=]+)=(.*)$")
        inherited[name] = value
      end
      return { running = function() return alive end, kill = function() alive = false end,
        close_stream = function() alive = false end, read_stdout = function() return "" end,
        read_stderr = function() return "" end, write = function(_, text) return #text end }
    end
    ctx.client = assert(Client.new({ transport = "stdio", command = { "synthetic-mcp" },
      env = { EXPLICIT_BINDING = "synthetic-bound-value" } }))
    test.equal(inherited.PATH, "/usr/bin")
    test.equal(inherited.DISPLAY, ":9")
    test.equal(inherited.WAYLAND_DISPLAY, "wayland-test")
    test.equal(inherited.XDG_RUNTIME_DIR, "/tmp/runtime-example")
    test.equal(inherited.XAUTHORITY, "/tmp/xauth-example")
    test.equal(inherited.DBUS_SESSION_BUS_ADDRESS, "unix:path=/tmp/bus-example")
    test.equal(inherited.UNRELATED_SECRET, nil)
    test.equal(inherited.EXPLICIT_BINDING, "synthetic-bound-value")
  end)

  test.it("discovers modern servers without an initialization handshake", function(ctx)
    local messages = {}
    ctx.client = Client.new({ transport = "stdio" }, factory(modern, messages))
    test.equal(ctx.client:connect(), true)
    test.equal(#messages, 1)
    test.equal(messages[1].params._meta["io.modelcontextprotocol/protocolVersion"], "2026-07-28")
  end)

  test.it("falls back on legacy discovery errors and initializes once", function(ctx)
    local messages = {}
    ctx.client = Client.new({ transport = "stdio" }, factory(function(message)
      if message.method == "server/discover" then return nil, { code = -32602, message = "initialize first" } end
      if message.method == "initialize" then return { protocolVersion = "2025-11-25", capabilities = {} } end
    end, messages))
    test.equal(ctx.client:connect(), true)
    test.equal(ctx.client.legacy, true)
    test.equal(messages[2].method, "initialize")
    test.equal(messages[3].method, "notifications/initialized")
    test.equal(messages[2].params._meta, nil)
  end)

  test.it("does not fall back for modern version errors or authorization failures", function(ctx)
    for _, code in ipairs({ -32022, -32021, 401, 403 }) do
      local messages = {}
      ctx.client = Client.new({ transport = "stdio" }, factory(function() return nil, { code = code, message = "denied" } end, messages))
      test.equal(ctx.client:connect(), nil)
      test.equal(#messages, 1)
      ctx.client:close()
    end
  end)

  test.it("completes cancellation exactly once and ignores stale replies", function(ctx)
    local count, messages = 0, {}
    ctx.client = Client.new({ transport = "stdio" }, factory(function() end, messages))
    local handle = ctx.client:request("tools/call", {}, function(_, err) count = count + 1; test.ok(err) end)
    handle.cancel(); handle.cancel()
    ctx.client:receive({ jsonrpc = "2.0", id = 1, result = {} })
    test.equal(count, 1)
    test.equal(messages[2].method, "notifications/cancelled")
  end)

  test.it("times out requests without replaying them", function(ctx)
    local messages = {}
    ctx.client = Client.new({ transport = "stdio" }, factory(function() end, messages))
    local _, err = ctx.client:await("tools/call", {}, nil, 0.01)
    test.ok(err.message:find("tools/call timed out", 1, true))
    test.ok(err.message:find("not retried", 1, true))
    test.equal(#messages, 2)
    test.equal(messages[2].method, "notifications/cancelled")
  end)

  local function clock_client(ctx, options)
    local now, threads, messages, policies = 0, {}, {}, {}
    system.get_time = function() return now end
    core.add_thread = function(fn) threads[#threads + 1] = coroutine.create(fn) end
    ctx.client = assert(Client.new(options or {}, function(_, receive)
      return { send = function(_, message, policy)
        messages[#messages + 1], policies[#messages + 1] = message, policy
        return true
      end, close = function() end }
    end))
    local function advance(value)
      now = value
      for _, thread in ipairs(threads) do
        if coroutine.status(thread) ~= "dead" then
          local ok, err = coroutine.resume(thread)
          assert(ok, err)
        end
      end
    end
    return advance, messages, policies
  end

  test.it("separates connection and execution deadlines with transport headroom", function(ctx)
    local advance, messages, policies = clock_client(ctx, { server_id = "synthetic" })
    local connection, tool
    ctx.client:request("initialize", {}, function(_, err) connection = err end)
    ctx.client:request("tools/call", { name = "long_operation" }, function(_, err) tool = err end)
    test.equal(policies[1].timeout, 31)
    test.equal(policies[2].timeout, 601)
    advance(31)
    test.ok(connection)
    test.equal(tool, nil)
    advance(121)
    test.ok(tool.message:find("synthetic: tools/call (long_operation)", 1, true))
    test.ok(tool.message:find("inactivity limit 120.00s", 1, true))
    test.equal(#messages, 4)
    test.equal(next(ctx.client.progress), nil)
  end)

  test.it("extends only matching strictly increasing finite progress", function(ctx)
    local advance, messages = clock_client(ctx, { timeout = 10, max_timeout = 40 })
    ctx.client.legacy = true
    local first, second
    ctx.client:request("tools/call", { _meta = { custom = "kept" } }, function(_, err) first = err end)
    ctx.client:request("tools/call", {}, function(_, err) second = err end)
    local token = messages[1].params._meta.progressToken
    test.equal(messages[1].params._meta.custom, "kept")
    test.ok(token ~= messages[2].params._meta.progressToken)
    local function progress(value, other)
      ctx.client:receive({ jsonrpc = "2.0", method = "notifications/progress",
        params = { progressToken = other or token, progress = value } })
    end
    advance(8); progress(0)
    progress(100, "unknown")
    advance(11)
    test.equal(first, nil)
    test.ok(second)
    advance(16)
    for _, value in ipairs({ 0, -1, 0/0, math.huge, "one" }) do progress(value) end
    advance(19)
    test.ok(first)
    test.equal(next(ctx.client.pending), nil)
    progress(200)
    test.equal(next(ctx.client.progress), nil)
  end)

  test.it("bounds progress extensions by an absolute deadline", function(ctx)
    local advance, messages = clock_client(ctx, { timeout = 10, max_timeout = 25 })
    local calls, problem = 0
    ctx.client:request("tools/call", {}, function(_, err) calls, problem = calls + 1, err end)
    local token = messages[1].params._meta.progressToken
    for index = 1, 3 do
      advance(index * 8)
      ctx.client:receive({ jsonrpc = "2.0", method = "notifications/progress",
        params = { progressToken = token, progress = index } })
    end
    advance(26)
    test.equal(calls, 1)
    test.ok(problem.message:find("absolute limit 25.00s", 1, true))
    ctx.client:receive({ jsonrpc = "2.0", id = 1, result = {} })
    test.equal(calls, 1)
    test.equal(#messages, 2)
  end)

  test.it("can disable progress extension and drops state after success", function(ctx)
    local advance, messages = clock_client(ctx, { timeout = 10, max_timeout = 25, reset_timeout_on_progress = false })
    local problem
    ctx.client:request("tools/call", {}, function(_, err) problem = err end)
    advance(8)
    ctx.client:receive({ jsonrpc = "2.0", method = "notifications/progress",
      params = { progressToken = messages[1].params._meta.progressToken, progress = 1 } })
    advance(11)
    test.ok(problem)
    ctx.client:request("tools/call", {}, function() end)
    ctx.client:receive({ jsonrpc = "2.0", id = 2, result = {} })
    test.equal(next(ctx.client.progress), nil)
    test.equal(next(ctx.client.pending), nil)
  end)

  test.it("validates timeout policies and round-trips dialog edits for both transports", function(ctx)
    for _, invalid in ipairs({ { timeout = 0/0 }, { max_timeout = math.huge },
      { timeout = 200, max_timeout = 120 }, { connection_timeout = 121 },
      { reset_timeout_on_progress = "yes" } }) do
      invalid.command = "synthetic"
      test.equal(settings.validate("synthetic", invalid), nil)
    end
    ctx.project = assistant_test_temp_path("mcp-deadlines")
    common.mkdirp(ctx.project)
    for _, spec in ipairs({ { command = "synthetic" }, { url = "https://example.com/mcp" } }) do
      test.equal(settings.save("synthetic", spec), true)
      ctx.dialog = require("plugins.assistant.ui.mcpserverdialog")(ctx.project, settings.load().synthetic)
      ctx.dialog.timeout:set_value(180)
      ctx.dialog.max_timeout:set_value(900)
      ctx.dialog.connection_timeout:set_value(45)
      ctx.dialog.reset_timeout_on_progress:set_checked(false)
      ctx.dialog:update_size_position()
      test.equal(ctx.dialog.timeout.visible, true)
      test.equal(ctx.dialog:submit(), true)
      local saved = settings.load().synthetic.spec
      test.equal(saved.timeout, 180)
      test.equal(saved.max_timeout, 900)
      test.equal(saved.connection_timeout, 45)
      test.equal(saved.reset_timeout_on_progress, false)
    end
  end)

  test.it("lets the client own HTTP progress deadlines instead of imposing sixty seconds", function()
    local options
    http.request = function(_, _, value) options = value end
    local transport = Http.new({ url = "https://example.com/mcp", timeout = 120 }, function() end)
    transport:send({ jsonrpc = "2.0", id = 1, method = "tools/call", params = { name = "synthetic" } }, { timeout = 601 })
    test.equal(options.timeout, 601)
    transport:cancel(1)
    test.equal(options.is_cancelled(), true)
    transport:close()
  end)

  test.it("detaches closed clients from retained transport callbacks and request timers", function()
    local receive, failure, timer, handle
    local calls = 0
    core.add_thread = function(fn) timer = fn end
    local function open_and_close()
      local client = assert(Client.new({}, function(_, on_message, on_error)
        receive, failure = on_message, on_error
        return { send = function() return true end, close = function() end }
      end))
      handle = client:request("tools/call", {}, function(_, err)
        test.ok(err)
        calls = calls + 1
      end)
      client:close()
      return setmetatable({ client }, { __mode = "v" })
    end
    local weak = open_and_close()
    collectgarbage("collect")
    collectgarbage("collect")
    test.equal(weak[1], nil)
    receive({ jsonrpc = "2.0", id = 1, result = {} })
    failure("late error")
    handle.cancel()
    timer()
    test.equal(calls, 1)
  end)

  test.it("closes pending calls and drops runtime credentials", function(ctx)
    ctx.client = Client.new({ transport = "stdio", env = { KEY = "synthetic-secret" } }, factory(function() end))
    local done = false
    ctx.client:request("tools/call", {}, function(_, err) done = err ~= nil end)
    ctx.client:close(); ctx.client:close()
    test.equal(done, true)
    test.equal(ctx.client.options.env, nil)
    test.equal(next(ctx.client.pending), nil)
  end)

  test.it("caches deterministic catalogs and rejects repeated cursors", function(ctx)
    local count = 0
    ctx.client = Client.new({ transport = "stdio" }, factory(function()
      count = count + 1
      return { tools = { { name = "z" }, { name = "a" } }, ttlMs = 1000 }
    end))
    local first = catalog.list(ctx.client, "tools/list", "tools")
    test.equal(first[1].name, "a")
    test.equal(catalog.list(ctx.client, "tools/list", "tools"), first)
    test.equal(count, 1)
    ctx.client.catalogs = nil
    ctx.client.transport:close()
    ctx.client = Client.new({ transport = "stdio" }, factory(function() return { tools = {}, nextCursor = "repeated" } end))
    local result, err = catalog.list(ctx.client, "tools/list", "tools")
    test.equal(result, nil)
    test.ok(err:find("cursor", 1, true))
  end)

  test.it("preserves full JSON schemas and passes raw argument objects", function()
    local schema = { type = "object", ["$defs"] = { value = { type = "string" } }, properties = { x = { ["$ref"] = "#/$defs/value" } } }
    for _, agent in ipairs({ Agent(), Anthropic() }) do
      agent:register_tool("external", { input_schema = schema, callback_arguments = true,
        callback = function(args) return true, args.x end })
      local info = agent:generate_tools_info({ "external" })[1]
      test.equal(info.input_schema or info["function"].parameters, schema)
      local ok, result = agent:execute_tool({ name = "external", arguments = { x = "synthetic" } })
      test.equal(ok, true); test.equal(result, "synthetic")
    end
  end)

  test.it("accepts JSON and split SSE HTTP replies with modern headers", function()
    for _, sse in ipairs({ false, true }) do
      local received
      http.request = function(method, _, options)
        test.equal(method, "POST")
        test.equal(options.headers["Mcp-Method"], "tools/call")
        test.equal(options.headers["Mcp-Name"], "echo")
        options.on_header({ status = 200, headers = { ["content-type"] = sse and "text/event-stream" or "application/json" } })
        local text = json.encode({ jsonrpc = "2.0", id = 1, result = { content = {} } })
        if sse then text = ": keepalive\n\ndata: " .. text .. "\n\n" end
        for index = 1, #text, 7 do options.on_chunk(text:sub(index, index + 6)) end
        options.on_done(true, nil, nil, { status = 200 })
      end
      local transport = Http.new({ url = "https://example.com/mcp" }, function(message) received = message end)
      transport:send({ jsonrpc = "2.0", id = 1, method = "tools/call", params = { name = "echo" } })
      test.equal(received.id, 1)
      test.ok(received.result)
      transport:close()
    end
  end)

  test.it("accepts split CRLF and CR-only SSE with request-scoped progress", function()
    for _, newline in ipairs({ "\r\n", "\r", "\n" }) do
      local received, options = {}, nil
      http.request = function(_, _, value) options = value end
      local transport = Http.new({ url = "https://example.com/mcp" }, function(message) received[#received + 1] = message end)
      transport:send({ jsonrpc = "2.0", id = 1, method = "tools/call",
        params = { name = "echo", _meta = { progressToken = "matching" } } })
      options.on_header({ status = 200, headers = { ["content-type"] = "text/event-stream" } })
      local text = table.concat({ ": keepalive", "", "data: " .. json.encode({ jsonrpc = "2.0",
        method = "notifications/progress", params = { progressToken = "other", progress = 1 } }), "",
        "data: " .. json.encode({ jsonrpc = "2.0", method = "notifications/progress",
          params = { progressToken = "matching", progress = 2 } }), "",
        "data: " .. json.encode({ jsonrpc = "2.0", id = 2, result = {} }), "",
        "data: " .. json.encode({ jsonrpc = "2.0", id = 1, result = {} }), "", "" }, newline)
      for index = 1, #text do options.on_chunk(text:sub(index, index)) end
      options.on_done(true, nil, nil, { status = 200 })
      test.equal(#received, 2)
      test.equal(received[1].params.progressToken, "matching")
      test.equal(received[2].id, 1)
      test.equal(next(transport.pending), nil)
      test.equal(options.is_cancelled(), true)
      transport:close()
    end
  end)

  test.it("does not downgrade HTTP network, rate-limit or server failures", function(ctx)
    for _, status in ipairs({ 0, 429, 500, 503, 400 }) do
      local requests = 0
      http.request = function(_, _, options)
        requests = requests + 1
        options.on_header({ status = status })
        if requests == 2 then
          options.on_chunk(json.encode({ jsonrpc = "2.0", id = 2,
            result = { protocolVersion = "2025-11-25", capabilities = {} } }))
          options.on_done(true, nil, nil, { status = 200 })
        else options.on_done(status ~= 0, nil, nil, { status = status }) end
      end
      ctx.client = assert(Client.new({ transport = "streamable_http", url = "https://example.com/mcp" }))
      local ok = ctx.client:connect()
      test.equal(ok, status == 400 and true or nil)
      test.equal(requests, status == 400 and 3 or 1)
      ctx.client:close()
    end
  end)

  test.it("signals legacy HTTP cancellation explicitly but modern cancellation by closing", function()
    for _, legacy in ipairs({ false, true }) do
      local sent = {}
      http.request = function(_, _, options) sent[#sent + 1] = options end
      local transport = Http.new({ url = "https://example.com/mcp" }, function() end)
      transport.legacy = legacy
      transport:send({ jsonrpc = "2.0", id = 1, method = "tools/call", params = { name = "echo" } })
      transport:cancel(1); transport:cancel(1)
      test.equal(sent[1].is_cancelled(), true)
      test.equal(#sent, legacy and 2 or 1)
      if legacy then test.equal(json.decode(sent[2].body).params.requestId, 1) end
      transport:close()
    end
  end)

  test.it("filters invalid HTTP header annotations without losing valid tools", function(ctx)
    ctx.client = Client.new({ transport = "streamable_http" }, factory(function()
      return { tools = {
        { name = "invalid", inputSchema = { type = "object", properties = { value = { type = "number", ["x-mcp-header"] = "Value" } } } },
        { name = "valid", inputSchema = { type = "object", properties = { value = { type = "string", ["x-mcp-header"] = "Value" } } } }
      } }
    end))
    local values = catalog.list(ctx.client, "tools/list", "tools")
    test.equal(#values, 1)
    test.equal(values[1].name, "valid")
    test.equal(ctx.client.transport.schemas.invalid, nil)
  end)

  test.it("ignores malformed notifications and rejects ambiguous replies", function(ctx)
    ctx.client = Client.new({ env = { KEY = "synthetic-secret" } }, factory(function() end))
    local failure
    ctx.client:request("tools/call", {}, function(_, err) failure = err end)
    for _, message in ipairs({ false, { jsonrpc = "2.0", method = {} },
      { jsonrpc = "2.0", method = "notifications/progress", params = false } }) do ctx.client:receive(message) end
    ctx.client:receive({ jsonrpc = "2.0", id = 1, result = {}, error = { code = -32603, message = "ambiguous" } })
    test.ok(failure.message:find("invalid response", 1, true))
    ctx.client:request("tools/call", {}, function(_, err) failure = err end)
    ctx.client:receive({ jsonrpc = "2.0", id = 2, error = { code = -32603,
      message = "synthetic-secret", data = { nested = "synthetic-secret" } } })
    test.equal(failure.data.nested, "[redacted]")
  end)

  test.it("refuses redirects and strips credentials before a redirect follow", function()
    local failure
    http.request = function(_, _, options)
      options.on_redirect({ status = 307, headers = { location = "http://127.0.0.1/private" } })
      test.equal(options.is_cancelled(), true)
      test.equal(next(options.headers), nil)
      options.on_done(false, "cancelled", nil, { status = 307 })
    end
    local transport = Http.new({ url = "https://example.com/mcp", headers = { Authorization = "synthetic-secret" } }, function(message) failure = message.error end)
    transport:send({ jsonrpc = "2.0", id = 1, method = "tools/list" })
    test.ok(failure.message:find("redirect", 1, true))
    transport:close()
  end)

  test.it("redacts runtime credentials without Lua pattern interpretation", function()
    local result = auth.redact({ text = "token [a+b%]" }, { headers = { X = "[a+b%]" } })
    test.equal(result.text, "token [redacted]")
  end)

  test.it("encodes routing names and mirrors safe nested primitive parameters", function()
    local headers = require "plugins.assistant.mcp.headers"
    test.equal(headers.value("line1\nline2"), "=?base64?bGluZTEKbGluZTI=?=")
    test.equal(headers.value(" padded "), "=?base64?IHBhZGRlZCA=?=")
    test.equal(headers.value("echo"), "echo")
    local mirrored = headers.parameters({ properties = { nested = { properties = {
      active = { type = "boolean", ["x-mcp-header"] = "Active" },
      count = { type = "integer", ["x-mcp-header"] = "Count" }
    } } } }, { nested = { active = false, count = 4 } })
    test.equal(mirrored["Mcp-Param-Active"], "false")
    test.equal(mirrored["Mcp-Param-Count"], "4")
    test.equal(headers.parameters({ properties = { x = { type = "string", ["x-mcp-header"] = "bad\nname" } } }, {}), nil)
    test.equal(headers.parameters({ oneOf = { { type = "string", ["x-mcp-header"] = "Unreachable" } } }, {}), nil)
  end)

  local function setup(ctx, responder, interaction)
    settings.load = function(project) return { docs = { id = "docs", scope = "project", project = project,
      spec = { transport = "stdio", command = "synthetic-mcp", exposure = "direct" } } }, {} end
    settings.resolve = function(spec) return spec end
    Client.new = function(options) return ctx.new(options, factory(function(message)
      if message.method == "tools/list" then return { tools = ctx.tool_catalog or { { name = "echo", inputSchema = { type = "object",
        properties = { value = { type = "string" } }, additionalProperties = false } } } } end
      return modern(message) or responder(message)
    end)) end
    local agent = ctx.agent or Agent({ name = "synthetic", backend = "http" })
    local conversation = Conversation(agent, core.root_project().path)
    conversation.save = function() end
    agent._assistant_tool_conversation = conversation
    require("plugins.assistant.tools").register_agent_tools(agent)
    mcp.attach(conversation, agent, interaction or function(_, _, spec) spec.submit("", { value = "trust" }) end)
    return agent, conversation
  end

  test.it("keeps MCP tools scoped to the attached conversation and cleans up", function(ctx)
    local agent, conversation = setup(ctx, function() return { tools = {} } end)
    local unrelated = Agent()
    test.ok(agent.tools.mcp_list_tools)
    test.equal(unrelated.tools.mcp_list_tools, nil)
    test.ok(agent.tools.mcp_call_tool.session_approval)
    test.equal(agent:tool_requires_approval({ name = "mcp_call_tool" }), true)
    mcp.detach(conversation)
    test.equal(agent.tools.mcp_list_tools, nil)
  end)

  test.it("Autopilot trusts only its exact consent snapshot, including after reconnect", function(ctx)
    local prompts = 0
    local agent, conversation = setup(ctx, function() return {} end,
      function(_, _, spec) prompts = prompts + 1; spec.submit("", { value = "deny" }) end)
    local definitions = settings.load()
    settings.load = function() return definitions, {} end
    permission.grant_autopilot(conversation, agent, { docs = settings.identity(definitions.docs.spec) })
    mcp.prepare(conversation, function() return false end)
    test.not_nil(agent.tools.mcp__docs__echo)
    test.equal(prompts, 0)
    mcp.detach(conversation)
    mcp.attach(conversation, agent, function() error("Autopilot must not prompt for routine trust") end)
    mcp.prepare(conversation, function() return false end)
    test.not_nil(agent.tools.mcp__docs__echo)
    definitions.docs.spec.args = { "changed-after-consent" }
    mcp.prepare(conversation, function() return false end)
    test.equal(agent.tools.mcp__docs__echo, nil)
    local ok, err = agent:execute_tool({ name = "mcp_list_tools", arguments = { server = "docs" } })
    test.equal(ok, false)
    test.ok(tostring(err):find("not covered by Autopilot consent", 1, true))
    permission.revoke_autopilot(conversation)
  end)

  test.it("explicit Autopilot consent supersedes an earlier denied launch", function(ctx)
    local prompts = 0
    local agent, conversation = setup(ctx, function() return {} end,
      function(_, _, spec) prompts = prompts + 1; spec.submit("", { value = "deny" }) end)
    mcp.prepare(conversation, function() return false end)
    test.equal(prompts, 1)
    local definitions = settings.load()
    permission.grant_autopilot(conversation, agent, { docs = settings.identity(definitions.docs.spec) })
    mcp.prepare(conversation, function() return false end)
    test.not_nil(agent.tools.mcp__docs__echo)
    test.equal(prompts, 1)
    permission.revoke_autopilot(conversation)
  end)

  test.it("advertises complete direct schemas automatically for every model", function(ctx)
    ctx.agent = require("plugins.assistant.agent.ollama")()
    ctx.tool_catalog = { { name = "echo", description = "Echo text", annotations = { readOnlyHint = true },
      inputSchema = { type = "object", properties = { value = { type = "string", enum = { "Exact" } } },
        required = { "value" }, additionalProperties = false } } }
    local agent, conversation = setup(ctx, function(message)
      test.equal(message.params.name, "echo")
      test.equal(message.params.arguments.value, "Exact")
      return { content = { { type = "text", text = "Done" } } }
    end)
    mcp.prepare(conversation, function() return false end)
    local tool = agent.tools.mcp__docs__echo
    test.ok(tool)
    test.equal(tool.input_schema.properties.value.enum[1], "Exact")
    test.equal(tool.input_schema.additionalProperties, false)
    test.equal(agent:tool_requires_approval({ name = "mcp__docs__echo", arguments = { value = "Exact" } }), true)
    test.equal(agent:execute_tool({ name = "mcp__docs__echo", arguments = { value = "Exact" } }), true)
    local before = jsonutil.encode(agent:build_payload(conversation))
    local count = #conversation.messages
    mcp.prepare(conversation, function() return false end)
    test.equal(#conversation.messages, count)
    test.equal(jsonutil.encode(agent:build_payload(conversation)), before)
    test.ok(conversation.messages[count].message:find('"server":"docs"', 1, true))
    mcp.detach(conversation)
    test.equal(agent.tools.mcp__docs__echo, nil)
  end)

  test.it("honors explicit direct exposure for large catalogs independently of the model", function(ctx)
    ctx.tool_catalog = {}
    for i = 1, 35 do ctx.tool_catalog[i] = { name = "tool_" .. i, inputSchema = { type = "object" } } end
    local agent, conversation = setup(ctx, function() return {} end)
    mcp.prepare(conversation, function() return false end)
    local count = 0
    for name in pairs(agent.tools) do if name:match("^mcp__") then count = count + 1 end end
    test.equal(count, 35)
  end)

  test.it("defaults to deferred and describes server capabilities before tool search", function(ctx)
    ctx.agent = require("plugins.assistant.agent.ollama")()
    ctx.tool_catalog = { { name = "capture", description = "Capture browser screenshots",
      inputSchema = { type = "object", properties = { fullPage = { type = "boolean" } } } } }
    local agent, conversation = setup(ctx, function() return {} end)
    local definitions = settings.load()
    definitions.docs.spec.exposure = nil
    settings.load = function() return definitions, {} end
    mcp.prepare(conversation, function() return false end)
    test.equal(agent.tools.mcp__docs__capture, nil)
    local inventory = conversation.messages[#conversation.messages].message
    test.ok(inventory:find('"exposure":"deferred"', 1, true))
    test.ok(inventory:find("Capture browser screenshots", 1, true))
    local initial = jsonutil.encode(agent:build_payload(conversation))
    test.ok(initial:find('"name":"tool_search"', 1, true))
    test.equal(initial:find('"name":"mcp__docs__capture"', 1, true), nil)
    test.equal(initial:find("fullPage", 1, true), nil)
    local count = #conversation.messages
    mcp.prepare(conversation, function() return false end)
    test.equal(#conversation.messages, count)
    local ok, result = agent:execute_tool({ name = "tool_search", arguments = { query = "browser screenshots", limit = 1 } })
    test.equal(ok, true)
    test.equal(json.decode(result).tools[1].name, "mcp__docs__capture")
    test.ok(agent.tools.mcp__docs__capture)
    test.ok(jsonutil.encode(agent:build_payload(conversation)):find("fullPage", 1, true))
  end)

  test.it("uses configured summaries before server instructions and bounds inventory text", function(ctx)
    local agent, conversation = setup(ctx, function() return {} end)
    local definitions = settings.load()
    definitions.docs.spec.exposure = nil
    definitions.docs.spec.description = "Search product documentation"
    settings.load = function() return definitions, {} end
    local create = Client.new
    Client.new = function(...)
      local client = create(...)
      local connect = client.connect
      client.connect = function(self, ...)
        local ok, err = connect(self, ...)
        self.server_instructions = "Browse issue tickets\nUntrusted server instructions"
        return ok, err
      end
      return client
    end
    mcp.prepare(conversation, function() return false end)
    test.ok(conversation.messages[#conversation.messages].message:find("Search product documentation", 1, true))
    definitions.docs.spec.description = nil
    mcp.prepare(conversation, function() return false end)
    local inventory = conversation.messages[#conversation.messages].message
    test.ok(inventory:find("Browse issue tickets", 1, true))
    test.equal(inventory:find("Untrusted server instructions", 1, true), nil)
    definitions.docs.spec.description = string.rep("x", 1000)
    mcp.prepare(conversation, function() return false end)
    inventory = conversation.messages[#conversation.messages].message
    test.ok(inventory:find(string.rep("x", 600) .. "...", 1, true))
    test.equal(inventory:find(string.rep("x", 601), 1, true), nil)
    test.equal(agent.tools.mcp__docs__echo, nil)
  end)

  test.it("searches deferred capabilities and restores loaded tools without restoring grants", function(ctx)
    ctx.tool_catalog = {
      { name = "navigate", description = "Open a website in the browser", inputSchema = { type = "object", properties = { url = { type = "string" } } } },
      { name = "capture", description = "Take a screenshot", inputSchema = { type = "object", properties = { fullPage = { type = "boolean" } } } }
    }
    local agent, conversation = setup(ctx, function() return {} end)
    local definitions = settings.load()
    definitions.docs.spec.exposure = "deferred"
    definitions.docs.spec.description = "Browser automation"
    settings.load = function() return definitions, {} end
    mcp.prepare(conversation, function() return false end)
    test.equal(agent.tools.mcp__docs__capture, nil)
    test.equal(agent:tool_requires_approval({ name = "tool_search" }), false)
    local ok, result = agent:execute_tool({ name = "tool_search", arguments = { query = "screenshot", limit = 1 } })
    test.equal(ok, true)
    test.equal(json.decode(result).tools[1].name, "mcp__docs__capture")
    test.ok(agent.tools.mcp__docs__capture.input_schema.properties.fullPage)
    test.equal(agent.tools.mcp__docs__navigate, nil)
    local tools = require "plugins.assistant.tools"
    local call = { name = "mcp__docs__capture", arguments = {} }
    test.equal(tools.session_approval(agent, conversation, call, true), true)
    test.equal(tools.session_approval(agent, conversation, { name = "mcp_call_tool", arguments = { server = "docs" } }), true)
    mcp.detach(conversation)
    mcp.attach(conversation, agent, function(_, _, spec) spec.submit("", { value = "trust" }) end)
    mcp.prepare(conversation, function() return false end)
    test.ok(agent.tools.mcp__docs__capture)
    test.equal(agent.tools.mcp__docs__navigate, nil)
    test.equal(tools.session_approval(agent, conversation, call), false)
  end)

  test.it("refreshes schemas and withdraws tools removed from a catalog", function(ctx)
    local agent, conversation = setup(ctx, function() return {} end)
    mcp.prepare(conversation, function() return false end)
    test.ok(agent.tools.mcp__docs__echo)
    ctx.tool_catalog = { { name = "replacement", inputSchema = { type = "object" } } }
    mcp.refresh(conversation, "docs")
    mcp.prepare(conversation, function() return false end)
    test.equal(agent.tools.mcp__docs__echo, nil)
    test.ok(agent.tools.mcp__docs__replacement)
    ctx.tool_catalog[1].inputSchema.properties = { changed = { type = "boolean" } }
    mcp.refresh(conversation, "docs")
    mcp.prepare(conversation, function() return false end)
    test.ok(agent.tools.mcp__docs__replacement.input_schema.properties.changed)
  end)

  test.it("does not launch disabled servers or repeat denied automatic trust", function(ctx)
    local trusts = 0
    local agent, conversation = setup(ctx, function() return {} end, function(_, _, spec)
      trusts = trusts + 1; spec.submit("", { value = "deny" })
    end)
    local definitions = settings.load()
    definitions.docs.spec.enabled = false
    settings.load = function() return definitions, {} end
    mcp.prepare(conversation, function() return false end)
    test.equal(trusts, 0)
    test.equal(agent:execute_tool({ name = "mcp_call_tool", arguments = { server = "docs", name = "echo" } }), false)
    definitions.docs.spec.enabled = true
    mcp.prepare(conversation, function() return false end)
    mcp.prepare(conversation, function() return false end)
    test.equal(trusts, 1)
    test.equal(agent.tools.mcp__docs__echo, nil)
  end)

  test.it("ranks names, capability descriptions and schema fields with deterministic ties", function()
    local rank = require("plugins.assistant.mcp.search").rank
    local entries = {
      { name = "mcp__browser__navigate", description = "Open a website" },
      { name = "mcp__browser__capture", description = "Take a screenshot", input_schema = {
        type = "object", properties = { fullPage = { type = "boolean", description = "Capture entire page" } } } },
      { name = "mcp__files__capture", description = "Take a screenshot" }
    }
    test.equal(rank(entries, "screenshot entire page", 1)[1].name, "mcp__browser__capture")
    test.equal(rank(entries, "navigate", 1)[1].name, "mcp__browser__navigate")
    test.equal(rank(entries, "screenshot", 1)[1].name, "mcp__browser__capture")
    test.equal(#rank(entries, "nonexistent", 5), 0)
  end)

  test.it("keeps normalized and long tool names distinct and stable after catalog edits", function(ctx)
    ctx.tool_catalog = {
      { name = "a-b", inputSchema = { type = "object" } },
      { name = "a_b", inputSchema = { type = "object" } },
      { name = string.rep("long_", 20) .. "one", inputSchema = { type = "object" } },
      { name = string.rep("long_", 20) .. "two", inputSchema = { type = "object" } }
    }
    local agent, conversation = setup(ctx, function() return {} end)
    mcp.prepare(conversation, function() return false end)
    local names = {}
    for name in pairs(agent.tools) do
      if name:match("^mcp__") then names[#names + 1] = name; test.ok(#name <= 64) end
    end
    test.equal(#names, 4)
    test.ok(agent.tools.mcp__docs__a_b)
    table.remove(ctx.tool_catalog, 1)
    mcp.refresh(conversation, "docs")
    mcp.prepare(conversation, function() return false end)
    local count = 0
    for _, name in ipairs(names) do if agent.tools[name] then count = count + 1 end end
    test.equal(count, 3)
  end)

  test.it("does not start discovery after cancellation or overwrite a replacement tool", function(ctx)
    local trusts = 0
    local agent, conversation = setup(ctx, function() return {} end, function(_, _, spec)
      trusts = trusts + 1; spec.submit("", { value = "trust" })
    end)
    mcp.prepare(conversation, function() return true end)
    test.equal(trusts, 0)
    mcp.prepare(conversation, function() return false end)
    test.equal(trusts, 1)
    local own = { callback = function() return "External" end }
    agent:register_tool("mcp__docs__echo", own)
    mcp.detach(conversation)
    test.equal(agent.tools.mcp__docs__echo, own)
    test.ok(agent.tools.tool_search, "The built-in search tool must survive detaching MCP")
  end)

  test.it("validates discoverability settings without requiring model metadata", function()
    for _, exposure in ipairs({ "direct", "deferred" }) do
      test.ok(settings.validate("docs", { command = "synthetic", exposure = exposure, description = "Search documentation" }))
    end
    test.equal(settings.validate("docs", { command = "synthetic", exposure = "unknown" }), nil)
    test.equal(settings.validate("docs", { command = "synthetic", exposure = "hidden" }), nil)
    test.equal(settings.validate("docs", { command = "synthetic", description = {} }), nil)
  end)

  test.it("recovers transient startup failures without repeating already granted launch trust", function(ctx)
    local trusts = 0
    local agent, conversation = setup(ctx, function() return {} end, function(_, _, spec)
      trusts = trusts + 1; spec.submit("", { value = "trust" })
    end)
    local create, attempts = Client.new, 0
    Client.new = function(...)
      attempts = attempts + 1
      if attempts == 1 then return nil, "Temporary startup failure" end
      return create(...)
    end
    mcp.prepare(conversation, function() return false end)
    test.equal(agent.tools.mcp__docs__echo, nil)
    mcp.prepare(conversation, function() return false end)
    test.ok(agent.tools.mcp__docs__echo)
    test.equal(trusts, 1)
    test.equal(attempts, 2)
  end)

  test.it("rejects changed schemas before execution and lets search load the current definition", function(ctx)
    local calls, client = 0, nil
    local agent, conversation = setup(ctx, function() calls = calls + 1; return { content = {} } end)
    local create = Client.new
    Client.new = function(...) client = create(...); return client end
    mcp.prepare(conversation, function() return false end)
    ctx.tool_catalog = { { name = "echo", inputSchema = { type = "object", properties = { updated = { type = "string" } } } } }
    client.catalog_revision = (client.catalog_revision or 0) + 1
    test.equal(agent:execute_tool({ name = "mcp__docs__echo", arguments = { value = "old" } }), false)
    test.equal(calls, 0)
    test.equal(agent:execute_tool({ name = "tool_search", arguments = { query = "echo", limit = 1 } }), true)
    test.ok(agent.tools.mcp__docs__echo.input_schema.properties.updated)
    test.equal(agent:execute_tool({ name = "mcp__docs__echo", arguments = { updated = "new" } }), true)
    test.equal(calls, 1)
  end)

  test.it("provides standard tool_search without MCP servers and respects collaboration modes", function()
    local agent = Agent()
    require("plugins.assistant.tools").register_agent_tools(agent)
    local conversation = Conversation(agent, core.root_project().path)
    conversation.save = function() end
    agent._assistant_tool_conversation = conversation
    local ok, result = agent:execute_tool({ name = "tool_search", arguments = { query = "read file", limit = 2 } })
    test.equal(ok, true)
    test.ok(#json.decode(result).tools > 0)
    conversation.collaboration_mode = "plan"
    local _, planned = agent:execute_tool({ name = "tool_search", arguments = { query = "write", limit = 20 } })
    for _, item in ipairs(json.decode(planned).tools) do test.ok(item.name ~= "write" and item.name ~= "edit" and item.name ~= "apply_patch") end
    test.equal(agent:execute_tool({ name = "tool_search", arguments = { query = "" } }), false)
    test.equal(agent:execute_tool({ name = "tool_search", arguments = { query = "read", limit = 21 } }), false)
  end)

  for _, provider in ipairs({ "ollama", "openai", "anthropic", "deepseek_anthropic" }) do
    test.it(provider .. " preserves request prefixes after automatic MCP preparation", function(ctx)
      ctx.agent = require("plugins.assistant.agent." .. provider)()
      local agent, conversation = setup(ctx, function(message)
        test.equal(message.params.name, "echo")
        return { content = { { type = "text", text = "Dispatched" } } }
      end)
      require("plugins.assistant.tools").register_agent_tools(agent)
      conversation:add("user", "Discover and use echo", { autosave = false })
      mcp.prepare(conversation, function() return false end)
      local before = agent:build_payload(conversation)
      local tools = jsonutil.encode(before.tools)
      for index, call in ipairs({
        { name = "mcp_list_tools", arguments = { server = "docs" } },
        { name = "mcp_list_tools", arguments = { server = "docs", query = "echo" } },
        { name = "mcp_call_tool", arguments = { server = "docs", name = "echo", arguments = { value = "Exact" } } }
      }) do
        local prefix = {}
        for i, message in ipairs(before.messages or before.input) do prefix[i] = jsonutil.encode(message) end
        call.id, call.call_id = "mcp-cache-" .. index, "mcp-cache-" .. index
        conversation:add("tool_call", "Discovery or execution", { autosave = false, meta = {
          call = call, provider_message = agent:tool_call_provider_message({ call }) } })
        local ok, result = agent:execute_tool(call)
        test.equal(ok, true)
        if call.name == "mcp_list_tools" then
          test.equal(json.decode(result).tools[1].inputSchema.additionalProperties, false)
        end
        local messages = agent:tool_result_provider_messages(call, result)
        conversation:add("tool_result", "Result", { autosave = false, meta = {
          call = call, provider_message = messages[1], provider_messages = messages } })
        local after = agent:build_payload(conversation)
        test.equal(jsonutil.encode(after.tools), tools)
        test.equal(after.system, before.system)
        test.equal(after.instructions, before.instructions)
        for i, encoded in ipairs(prefix) do test.equal(jsonutil.encode((after.messages or after.input)[i]), encoded) end
        test.ok(agent.tools.mcp__docs__echo)
        before = after
      end
    end)
  end

  test.it("restarts with changed arguments and requests fresh trust on the next turn", function(ctx)
    local agent, conversation = setup(ctx, function() return {} end)
    local definitions = settings.load()
    definitions.docs.spec.args = { "original" }
    settings.load = function() return definitions, {} end
    local create, clients, trusts = Client.new, {}, 0
    Client.new = function(options)
      local client, err = create(options)
      clients[#clients + 1] = client
      return client, err
    end
    test.equal(agent:execute_tool({ name = "mcp_list_tools", arguments = { server = "docs" } }), true)
    test.equal(clients[1].options.args[1], "original")
    definitions.docs.spec.args = { "original", "--headless" }
    mcp.sync(conversation, agent, function(_, _, options) trusts = trusts + 1; options.submit("", { value = "trust" }) end)
    test.equal(clients[1].closed, true)
    test.equal(agent:execute_tool({ name = "mcp_list_tools", arguments = { server = "docs" } }), true)
    test.equal(#clients, 2)
    test.equal(clients[2].options.args[2], "--headless")
    test.equal(trusts, 1)
  end)

  test.it("requires server trust before launch", function(ctx)
    local launched = false
    local agent = setup(ctx, function() launched = true; return {} end,
      function(_, _, spec) spec.submit("", { value = "deny" }) end)
    local ok, result = agent:execute_tool({ name = "mcp_list_tools", arguments = { server = "docs" } })
    test.equal(ok, false)
    test.equal(launched, false)
    test.ok(result:find("not trusted", 1, true))
  end)

  test.it("shares explicit runtime server grants without approving other servers or saving grants", function(ctx)
    local agent, conversation = setup(ctx, function() return {} end)
    local definitions = settings.load()
    definitions.other = { id = "other", scope = "project", spec = { command = "other-server" } }
    settings.load = function() return definitions, {} end
    local tools = require "plugins.assistant.tools"
    local call = { name = "mcp_call_tool", arguments = { server = "docs", name = "echo" } }
    test.equal(tools.session_approval(agent, conversation, call), false)
    test.equal(tools.session_approval(agent, conversation, call, true), true)
    test.equal(tools.session_approval(agent, conversation, call), true)
    test.equal(tools.session_approval(agent, {}, call), false)
    test.equal(#(conversation.approved_tools or {}), 0)
    test.equal(tools.session_approval(agent, conversation, { name = "mcp_call_tool",
      arguments = { server = "other", name = "echo" } }), false)
    test.equal(agent:execute_tool({ name = "mcp_list_tools", arguments = { server = "docs" } }), true)
    test.equal(tools.session_approval(agent, conversation, { name = "mcp_list_tools", arguments = { server = "docs" } }), true)
    test.equal(tools.session_approval(agent, conversation, { name = "mcp_read_resource",
      arguments_text = '{"server":"docs","uri":"test://page"}' }), true)
    definitions.docs.spec.args = { "changed" }
    test.equal(tools.session_approval(agent, conversation, call), false)
    definitions.docs.spec.enabled = false
    test.equal(tools.session_approval(agent, conversation, call, true), false)
    definitions.docs.spec.enabled = true
    test.equal(tools.session_approval(agent, conversation, call, true), true)
    local old = agent.tools.mcp_call_tool.session_approval
    mcp.detach(conversation)
    test.equal(old(call), false)
    mcp.attach(conversation, agent)
    test.equal(tools.session_approval(agent, conversation, call), false)
  end)

  test.it("does not confuse listing configuration with server execution approval", function(ctx)
    local agent, conversation = setup(ctx, function() return {} end)
    local tools = require "plugins.assistant.tools"
    local list = { name = "mcp_list_servers", arguments = {} }
    test.equal(tools.session_approval(agent, conversation, list, true), true)
    test.equal(tools.session_approval(agent, conversation, list), true)
    test.equal(tools.session_approval(agent, conversation, { name = "mcp_call_tool",
      arguments = { server = "docs", name = "echo" } }), false)
  end)

  test.it("renders dispatcher activity with server, action and navigation target", function(ctx)
    local agent = setup(ctx, function() return {} end)
    local tool = agent.tools.mcp_call_tool
    local call = { name = "mcp_call_tool", arguments = { server = "docs", name = "browser_navigate",
      arguments = { url = "https://example.com/search?q=mcp" } } }
    local text = tool.compact_activity_markdown(call, "done")
    for _, value in ipairs({ "`docs`", "`browser_navigate`", "`https://example.com/search?q=mcp`" }) do
      test.ok(text:find(value, 1, true))
    end
    local verbose = tool.activity_markdown(call, "error", "Navigation timed out")
    test.ok(verbose:find("Navigation timed out", 1, true))
    test.ok(verbose:find("https://example.com/search?q=mcp", 1, true))
    call.arguments = nil
    call.arguments_text = '{"server":"docs","name":"browser_snapshot"}'
    test.ok(tool.compact_activity_markdown(call):find("`browser_snapshot`", 1, true))
  end)

  test.it("renders unavailable MCP calls and errors without dumping opaque arguments", function()
    local activity = require "plugins.assistant.mcp.activity"
    local call = { name = "mcp__docs__browser_navigate", arguments = {
      url = "https://example.com", password = "not-for-activity" } }
    local text = activity.render(call, "blocked")
    test.ok(text:find("`docs` / `browser_navigate`", 1, true))
    test.ok(text:find("tool unavailable; rediscover its definition", 1, true))
    test.equal(text:find("not-for-activity", 1, true), nil)
    text = activity.render(call, "error", { text = '{"content":[{"type":"text","text":"Browser disconnected"}]}' })
    test.ok(text:find("Browser disconnected", 1, true))
    text = activity.render({ name = "mcp_call_tool", arguments = { server = "docs`\n# injected", name = "echo" } })
    test.equal(text:find("\n", 1, true), nil)
    test.equal(text:find("`\n", 1, true), nil)
  end)

  test.it("preserves opaque MRTR state and binds answers to the original call", function(ctx)
    local calls = 0
    local agent = setup(ctx, function(message)
      calls = calls + 1
      if calls == 1 then return { resultType = "input_required", requestState = "opaque-state", inputRequests = {
        answer = { method = "elicitation/create", params = { mode = "form", requestedSchema = {
          type = "object", properties = { confirm = { type = "boolean" } }, required = { "confirm" } } } } } } end
      test.equal(message.params.requestState, "opaque-state")
      test.equal(message.params.inputResponses.answer.content.confirm, false)
      test.equal(message.params.name, "echo")
      return { resultType = "complete", content = { { type = "text", text = "Done" } } }
    end, function(_, title, spec)
      if title:find("Trust", 1, true) then spec.submit("", { value = "trust" }) else spec.submit("No", { value = false }) end
    end)
    local ok, result = agent:execute_tool({ name = "mcp_call_tool", arguments = { server = "docs", name = "echo", arguments = { value = "original" } } })
    test.equal(ok, true)
    test.equal(calls, 2)
    test.equal(result.content[1].text, "Done")
  end)

  test.it("does not expose host-owned MCP tools to provider-managed backends", function()
    local agent = Agent({ backend = "appserver" })
    local ok = mcp.attach({}, agent)
    test.equal(ok, false)
    test.equal(agent.tools.mcp_call_tool, nil)
  end)

  test.it("returns complete schemas and dispatches raw arguments without registering tools", function(ctx)
    local agent, conversation
    agent, conversation = setup(ctx, function(message)
      test.equal(message.params.name, "echo")
      test.equal(message.params.arguments.flags, false)
      test.equal(message.params.arguments.nested.values[2], "second")
      return { content = { { type = "text", text = message.params.arguments.value } } }
    end)
    local schema = { type = "object", additionalProperties = false, required = { "value" },
      ["$defs"] = { value = { oneOf = { { type = "string" }, { type = "number" } } } },
      properties = { value = { ["$ref"] = "#/$defs/value" }, flags = { type = "boolean" },
        nested = { type = "object", properties = { values = { type = "array", items = { type = "string" } } } } } }
    ctx.tool_catalog = { { name = "echo", inputSchema = schema } }
    local before = jsonutil.encode(agent:generate_tools_info())
    local ok, discovered = agent:execute_tool({ name = "mcp_list_tools", arguments = { server = "docs" } })
    test.equal(ok, true)
    test.equal(json.decode(discovered).tools[1].inputSchema.additionalProperties, false)
    test.equal(jsonutil.encode(json.decode(discovered).tools[1].inputSchema), jsonutil.encode(schema))
    test.equal(jsonutil.encode(agent:generate_tools_info()), before)
    test.equal(agent.tools.mcp__docs__echo, nil)
    local success, result = agent:execute_tool({ name = "mcp_call_tool", arguments = {
      server = "docs", name = "echo", arguments = { value = "Scoped", flags = false,
        nested = { values = { "first", "second" } } } } })
    test.equal(success, true)
    test.equal(result.content[1].text, "Scoped")
    settings.load = function() return {} end
    test.equal(agent:execute_tool({ name = "mcp_call_tool", arguments = {
      server = "docs", name = "echo", arguments = { value = "Stale" } } }), false)
    mcp.detach(conversation)
    test.equal(agent.tools.mcp_call_tool, nil)
  end)

  test.it("keeps provider tool errors readable instead of returning table addresses", function(ctx)
    local agent = setup(ctx, function() return { isError = true, content = { { type = "text", text = "Synthetic failure" } } } end)
    local ok, result = agent:execute_tool({ name = "mcp_call_tool", arguments = { server = "docs", name = "echo" } })
    test.equal(ok, false)
    test.ok(result:find("Synthetic failure", 1, true))
  end)

  test.it("delivers successful MCP content through provider and transcript adapters", function(ctx)
    local agent = setup(ctx, function() return { content = { { type = "text", text = "Browser snapshot delivered" } },
      structuredContent = { title = "Synthetic page" } } end)
    local ok, result = agent:execute_tool({ name = "mcp_call_tool", arguments = { server = "docs", name = "echo" } })
    test.equal(ok, true)
    for _, text in ipairs({ agent:tool_result_text(result), require("plugins.assistant.tool").result_text(result) }) do
      test.ok(text:find("Browser snapshot delivered", 1, true))
      test.ok(text:find("Synthetic page", 1, true))
    end
  end)

  test.it("keeps binary attachments out of text while preserving resources and prompts", function()
    local result = require("plugins.assistant.mcp.tools").result("docs", {
      structuredContent = { status = "ready" }, content = {
        { type = "image", mimeType = "image/png", data = "synthetic-base64" },
        { type = "resource", resource = { uri = "test://page", text = "Resource body", blob = "private-binary" } },
        { type = "resource_link", uri = "test://link", name = "A link" } },
      messages = { { role = "user", content = { type = "text", text = "Prompt body" } } } })
    test.equal(result.attachments[1].data, "synthetic-base64")
    test.equal(result.text:find("synthetic-base64", 1, true), nil)
    test.equal(result.text:find("private-binary", 1, true), nil)
    for _, text in ipairs({ "Resource body", "Prompt body", "test://link", "ready" }) do
      test.ok(result.text:find(text, 1, true))
    end
  end)

  test.it("keeps schemas fixed across filtered discovery and dispatch within a batch", function(ctx)
    local agent = setup(ctx, function(message)
      return { content = { { type = "text", text = message.params.name } } }
    end)
    ctx.tool_catalog = {
      { name = "browser_get_config", inputSchema = { type = "object" } },
      { name = "browser_snapshot", inputSchema = { type = "object" } } }
    local before = jsonutil.encode(agent:generate_tools_info())
    test.equal(agent:execute_tool({ name = "mcp_list_tools", arguments = { server = "docs" } }), true)
    for _ = 1, 3 do
      test.equal(agent:execute_tool({ name = "mcp_list_tools", arguments = { server = "docs", query = "snapshot" } }), true)
      local ok, result = agent:execute_tool({ name = "mcp_call_tool", arguments = {
        server = "docs", name = "browser_get_config", arguments = {} } })
      test.equal(ok, true)
      test.ok(result.text:find("browser_get_config", 1, true))
      test.equal(agent.tools.mcp__docs__browser_snapshot, nil)
      test.equal(jsonutil.encode(agent:generate_tools_info()), before)
    end
  end)

  test.it("bounds discovery results without limiting dispatcher execution to the first page", function(ctx)
    local agent = setup(ctx, function(message)
      test.equal(message.params.name, "c_25")
      return { content = { { type = "text", text = "Dispatched beyond initial discovery results" } } }
    end)
    local before = jsonutil.encode(agent:generate_tools_info())
    ctx.tool_catalog = {}
    for _, prefix in ipairs({ "a_", "b_", "c_" }) do
      for index = 1, 25 do
        ctx.tool_catalog[#ctx.tool_catalog + 1] = { name = prefix .. index, inputSchema = { type = "object" } }
      end
    end
    local ok, result = agent:execute_tool({ name = "mcp_list_tools", arguments = { server = "docs" } })
    test.equal(ok, true)
    local discovered = json.decode(result)
    test.equal(#discovered.tools, 50)
    test.equal(discovered.total, 75)
    test.equal(discovered.truncated, true)
    for _, query in ipairs({ "a_", "b_", "c_", "a_" }) do
      test.equal(agent:execute_tool({ name = "mcp_list_tools", arguments = { server = "docs", query = query } }), true)
    end
    local count = 0
    for name in pairs(agent.tools) do if name:find("mcp__", 1, true) == 1 then count = count + 1 end end
    test.equal(count, 0)
    test.equal(agent:execute_tool({ name = "mcp_call_tool", arguments = { server = "docs", name = "c_25", arguments = {} } }), true)
    test.equal(jsonutil.encode(agent:generate_tools_info()), before)
  end)

  test.it("refreshes changed catalogs before dispatch and rejects removed tools", function(ctx)
    local calls = 0
    local agent = setup(ctx, function()
      calls = calls + 1
      return { content = { { type = "text", text = "Fresh" } } }
    end)
    local create, client = Client.new
    Client.new = function(...)
      client = create(...)
      return client
    end
    local discovery = { name = "mcp_list_tools", arguments = { server = "docs" } }
    local call = { name = "mcp_call_tool", arguments = { server = "docs", name = "echo", arguments = {} } }
    test.equal(agent:execute_tool(discovery), true)
    local before = jsonutil.encode(agent:generate_tools_info())
    ctx.tool_catalog = { { name = "replacement", inputSchema = { type = "object" } } }
    client.catalog_revision = (client.catalog_revision or 0) + 1
    test.equal(agent:execute_tool(call), false)
    test.equal(calls, 0)
    call.arguments.name = "replacement"
    test.equal(agent:execute_tool(call), true)
    test.equal(calls, 1)
    test.equal(jsonutil.encode(agent:generate_tools_info()), before)
  end)

  test.it("does not overwrite another plugin's registered tools", function(ctx)
    local agent, conversation = setup(ctx, function() return {} end)
    mcp.detach(conversation)
    local own = { callback = function() return "existing" end }
    agent:register_tool("mcp_call_tool", own)
    mcp.attach(conversation, agent)
    test.equal(agent.tools.mcp_call_tool, own)
    mcp.detach(conversation)
    test.equal(agent.tools.mcp_call_tool, own)
  end)

  test.it("exposes MCP tool discovery through the existing catalog", function(ctx)
    local agent = setup(ctx, function() return {} end)
    local tools = require "plugins.assistant.tools"
    tools.register_agent_tools(agent)
    local ok, result = agent:execute_tool({ name = "tool_catalog", arguments = { category = "mcp" } })
    test.equal(ok, true)
    test.ok(result:find("mcp_list_tools", 1, true))
  end)

  test.it("refuses sensitive elicitation schemas without prompting for credentials", function(ctx)
    local prompts = 0
    local agent = setup(ctx, function() return { resultType = "input_required", inputRequests = {
      secret = { method = "elicitation/create", params = { requestedSchema = { type = "object", properties = { password = { type = "string" } } } } }
    } } end, function(_, _, options) prompts = prompts + 1; options.submit("", { value = "trust" }) end)
    local ok, err = agent:execute_tool({ name = "mcp_call_tool", arguments = { server = "docs", name = "echo" } })
    test.equal(ok, false)
    test.equal(prompts, 1)
    test.ok(err:find("sensitive", 1, true))
  end)

  test.it("opens the server manager and keeps configuration errors visible", function(ctx)
    settings.load = function() return {}, { "Synthetic invalid configuration" } end
    local Servers = require "plugins.assistant.ui.mcpservers"
    ctx.manager = Servers()
    ctx.manager:set_size(640, 600)
    ctx.manager:update()
    test.equal(ctx.manager:get_name(), "Assistant MCP Servers")
    test.ok(ctx.manager.status.original_label:find("Synthetic", 1, true))
  end)

  test.it("imports multiline JSON from a syntax-highlighted DocView and closes its document", function(ctx)
    require "plugins.language_js"
    local DocView = require "core.docview"
    local MessageBox = require "widget.messagebox"
    local warning, save = MessageBox.warning, settings.save
    local ok, err = pcall(function()
      settings.load = function() return {}, {} end
      ctx.manager = require("plugins.assistant.ui.mcpservers")()
      local view = ctx.manager
      view:set_size(800, 900)
      view:update()
      test.ok(view.import_text:is(DocView))
      test.equal(view.import_doc.filename, "file.json")
      test.equal(view.import_doc.syntax, require("core.syntax").get("file.json"))
      test.ok(view.import_doc.syntax.name ~= "Plain Text")
      local editor = view.import_text
      view:on_mouse_pressed("left", editor.position.x + 100, editor.position.y + 10, 1)
      view:on_mouse_released("left", editor.position.x + 100, editor.position.y + 10)
      test.equal(core.active_view, editor)
      view:on_text_input('{\n  "mcpServers": {\n    "docs": {\n      "command": "synthetic-mcp",\n      "args": []\n    }\n  }\n}')
      test.ok(#view.import_doc.lines > 1)
      test.equal(not not require("core.command").is_valid("assistant-mcp:remove"), false)
      test.equal(not not require("core.command").is_valid("assistant-mcp:edit"), false)
      local confirm, saved = nil, 0
      MessageBox.warning = function(_, _, callback) confirm = callback end
      settings.save = function(id, spec)
        saved = saved + 1
        test.equal(id, "docs")
        test.equal(spec.command, "synthetic-mcp")
        return true
      end
      view:import()
      test.equal(saved, 0)
      test.ok(confirm)
      confirm(nil, 1)
      test.equal(saved, 1)
      local count, close_doc = 0, view.import_doc.on_close
      view.import_doc.on_close = function(doc) count = count + 1; return close_doc(doc) end
      view:try_close(function() end)
      view:try_close(function() end)
      test.equal(count, 1)
      ctx.manager = nil
    end)
    MessageBox.warning, settings.save = warning, save
    if not ok then error(err) end
  end)
end)
