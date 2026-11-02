local core = require "core"
local Transport = require "plugins.assistant.backend.transport.stdio"
local json = require "core.json"
local jsonutil = require "plugins.assistant.jsonutil"

local M = {}
M.__index = M
M.limit = 4 * 1024 * 1024

function M.new(options, receive, failure)
  -- Avoid passing the editor's complete credential-bearing environment.
  local safe = { PATH = true, HOME = true, USERPROFILE = true, SYSTEMROOT = true,
    TEMP = true, TMP = true, TMPDIR = true, LANG = true, LC_ALL = true,
    DISPLAY = true, WAYLAND_DISPLAY = true, XDG_RUNTIME_DIR = true,
    XAUTHORITY = true, DBUS_SESSION_BUS_ADDRESS = true }
  local env = options.env
  local transport_options = { command = options.command, cwd = options.cwd }
  transport_options.env = function(system_env)
    local parts = {}
    for key, value in pairs(system_env) do if safe[key:upper()] and env[key] == nil then parts[#parts + 1] = key .. "=" .. value end end
    for key, value in pairs(env) do parts[#parts + 1] = key .. "=" .. value end
    return table.concat(parts, "\0") .. "\0"
  end
  local transport = Transport(transport_options)
  if not transport.startup_ok then
    transport:stop()
    return nil, string.format("Could not start MCP executable %q. Check its runtime, permissions and working directory. "
      .. "Commands must be on Pragtical's PATH; use an absolute path for programs installed outside it.", tostring(options.command[1]))
  end
  local self = setmetatable({ transport = transport, input = "", output = "" }, M)
  core.add_thread(function()
    while not self.closed do
      local ok = pcall(function()
        if #self.input > 0 then
          local written, err = transport:write(self.input)
          if err and err ~= "operation would block" then error("write failed") end
          if written and written > 0 then self.input = self.input:sub(written + 1) end
        end
        -- Drain stderr but never expose arbitrary server diagnostics/secrets.
        for _ = 1, 16 do local text = transport:read_stderr(16384); if not text or text == "" then break end end
        for _ = 1, 16 do
          local text = transport:read(16384)
          if not text or text == "" then break end
          self.output = self.output .. text
          while true do
            local ending = self.output:find("\n", 1, true)
            if not ending then break end
            if ending > M.limit then error("oversized message") end
            local line = self.output:sub(1, ending - 1)
            self.output = self.output:sub(ending + 1)
            local message = json.decode(line)
            if type(message) ~= "table" then error("invalid message") end
            receive(message)
          end
          if #self.output > M.limit then error("oversized message") end
        end
        if not transport:is_running() then error("process exited") end
      end)
      if not ok then self:close(); failure("MCP process exited or sent an invalid protocol message"); return end
      coroutine.yield(0.01)
    end
  end)
  return self
end

function M:send(message)
  local text = jsonutil.encode(message, { literal_strings = true }) .. "\n"
  if self.closed or #self.input + #text > M.limit then return false, "MCP write queue unavailable or full" end
  self.input = self.input .. text
  return true
end

function M:close()
  if self.closed then return end
  self.closed = true
  local transport, proc = self.transport, self.transport.proc
  if proc then
    pcall(proc.close_stream, proc, process.STREAM_STDIN)
    core.add_thread(function()
      local deadline = system.get_time() + 1
      while proc:running() and system.get_time() < deadline do
        proc:read_stdout(16384); proc:read_stderr(16384)
        coroutine.yield(0.02)
      end
      transport:stop()
    end)
  else transport:stop() end
  self.transport, self.input, self.output = nil, "", ""
end

return M
