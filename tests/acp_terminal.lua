local test = require "core.test"
dofile("tests/helper.inc")
local Terminal = require "plugins.assistant.backend.acp_terminal"

test.describe("ACP terminal processes", function()
  test.it("keeps real command output separate from its nonzero exit code", function()
    local params = PLATFORM == "Windows"
      and { command = "cmd", args = { "/C", "echo terminal-output & exit /b 7" } }
      or { command = "sh", args = { "-c", "printf terminal-output; exit 7" } }
    local terminal, err = Terminal.start(params, nil, "test")
    test.not_nil(terminal, err)
    local deadline = system.get_time() + 3
    repeat
      Terminal.poll(terminal)
      if terminal.exit_code == nil then coroutine.yield(0.01) end
    until terminal.exit_code ~= nil or system.get_time() >= deadline
    Terminal.kill(terminal)
    test.equal(terminal.exit_code, 7)
    test.ok(terminal.output:find("terminal-output", 1, true))
    test.equal(terminal.truncated, false)
  end)

  test.it("retains a bounded UTF-8 tail and reports truncation", function()
    local proc = { chunks = { "prefix " .. string.char(0xe2, 0x82, 0xac) .. "tail" } }
    function proc:read_stdout() return table.remove(self.chunks, 1) end
    function proc:wait() return 0 end
    local terminal = { proc = proc, output = "", truncated = false, limit = 6 }
    local result = Terminal.output(terminal)
    test.equal(result.output, "tail")
    test.equal(result.truncated, true)
    test.equal(result.exitStatus.exitCode, 0)
  end)
end)
