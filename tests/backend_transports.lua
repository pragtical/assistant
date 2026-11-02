local test = require "core.test"
dofile("tests/helper.inc")
local Stdio = require "plugins.assistant.backend.transport.stdio"
local Tcp = require "plugins.assistant.backend.transport.tcp"

test.describe("assistant transport shutdown", function()
  for _, kind in ipairs({ "stdio", "tcp" }) do
    for _, running in ipairs({ true, false }) do
      test.it("releases " .. kind .. " handles safely with running=" .. tostring(running), function()
        local kills, closes = 0, 0
        local proc = { running = function() return running and kills == 0 end,
          kill = function() test.equal(running, true); kills = kills + 1 end }
        local class = kind == "stdio" and Stdio or Tcp
        local connection = setmetatable({ proc = proc, startup_ok = true }, class)
        if kind == "tcp" then
          connection.socket = { close = function() closes = closes + 1 end }
          connection.state = "connecting"
        end
        connection:stop()
        connection:stop()
        test.equal(connection.proc, nil)
        test.equal(connection.startup_ok, false)
        test.equal(connection:is_running(), false)
        test.equal(connection:is_starting(), false)
        test.equal(kills, running and 1 or 0)
        if kind == "tcp" then
          test.equal(connection.socket, nil)
          test.equal(closes, 1)
          -- A stopped pending connection must not retry on the next read/update.
          connection.next_attempt, connection.deadline = 0, math.huge
          connection.address = {}
          connection:update()
          local data, err = connection:read(1024)
          test.equal(data, nil)
          test.equal(err, "tcp transport is stopped")
          test.equal(connection.socket, nil)
          test.equal(connection:write("ignored"), nil)
        end
      end)
    end
  end
end)
