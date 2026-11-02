local test = require "core.test"
dofile("tests/helper.inc")
local core = require "core"
local Client = require "plugins.assistant.mcp.client"
local catalog = require "plugins.assistant.mcp.catalog"

test.describe("MCP real subprocess", function()
  for _, mode in ipairs({ "modern", "legacy" }) do
    test.it("discovers, executes and closes a real " .. mode .. " stdio server", function()
      local fixture = system.absolute_path("tests/fixtures/mcp_server.inc")
      test.ok(fixture, "Synthetic MCP fixture not found")
      local client, err = Client.new({ transport = "stdio", command = { "luajit", fixture, DATADIR .. "/core/json.lua", mode }, env = {}, timeout = 3 })
      if not client then test.skip_now("Optional LuaJIT subprocess fixture unavailable: " .. tostring(err)) end
      local proc = client.transport.transport.proc
      local messages = {}
      local receive = client.receive
      client.receive = function(self, message)
        messages[#messages + 1] = require("core.json").encode(message)
        return receive(self, message)
      end
      local ok, problem = pcall(function()
        local connected, failure = client:connect()
        test.ok(connected, tostring(failure) .. " " .. table.concat(messages, " "))
        test.equal(not not client.legacy, mode == "legacy")
        local tools = catalog.list(client, "tools/list", "tools")
        test.equal(tools[1].name, "echo")
        local result, call_error = client:await("tools/call", { name = "echo", arguments = { text = "Synthetic UTF-8: \195\169" } })
        test.ok(result, call_error and call_error.message)
        test.equal(result.content[1].text, "Synthetic UTF-8: \195\169")
      end)
      client:close()
      local weak = setmetatable({ client }, { __mode = "v" })
      client = nil
      local deadline = system.get_time() + 3
      while proc:running() and system.get_time() < deadline do coroutine.yield(0.02) end
      if proc:running() then proc:kill() end
      test.equal(proc:running(), false)
      for _ = 1, 5 do collectgarbage("collect"); coroutine.yield(0.03) end
      test.equal(weak[1], nil, "Closed MCP client retained by a timer or transport")
      if not ok then error(problem) end
    end)
  end
end)
