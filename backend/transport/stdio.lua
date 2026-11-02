local core = require "core"
local Object = require "core.object"

---@class assistant.transport.stdio : assistant.transport, core.object
---@field public kind '"stdio"'
---@field public proc process | nil
---@field public startup_ok boolean
---@field public startup_error string | nil
---@field super core.object
local StdioTransport = Object:extend()

---Create a new instance.
---@param options table
function StdioTransport:new(options)
  self.kind = "stdio"
  self.proc = nil
  self.startup_ok = false
  self.startup_error = nil

  if not options.command or #options.command == 0 then
    self.startup_error = "stdio transport requires a command"
    return
  end

  self.proc = process.start(options.command, {
    stderr = process.REDIRECT_PIPE,
    cwd = options.cwd or (core.root_project() and core.root_project().path) or ".",
    env = options.env
  })

  if not self.proc then
    self.startup_error = "failed to start stdio transport process"
    return
  end

  self.startup_ok = true
end

---Update update.
function StdioTransport:update()
end

---Return whether starting.
---@return boolean
function StdioTransport:is_starting()
  return false
end

---Write write.
---@param data string
---@return integer? written
---@return string? errmsg
function StdioTransport:write(data)
  if not self.proc then
    return nil, "stdio transport is not running"
  end
  return self.proc:write(data)
end

---Read read.
---@param amount integer
---@return string? data
---@return string? errmsg
function StdioTransport:read(amount)
  if not self.proc then
    return nil, "stdio transport is not running"
  end
  return self.proc:read_stdout(amount)
end

---Read stderr.
---@param amount integer
---@return string? data
---@return string? errmsg
function StdioTransport:read_stderr(amount)
  if not self.proc then
    return nil, "stdio transport is not running"
  end
  return self.proc:read_stderr(amount)
end

---Return whether running.
---@return boolean
function StdioTransport:is_running()
  return self.proc and self.proc:running() or false
end

---Handle stop.
function StdioTransport:stop()
  if self.proc and self.proc:running() then self.proc:kill() end
  self.proc = nil
  self.startup_ok = false
end

return StdioTransport
