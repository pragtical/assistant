local Terminal = {}
local DEFAULT_LIMIT = 64 * 1024
local MAX_LIMIT = 1024 * 1024

---Create an ACP terminal without waiting for the command to complete.
function Terminal.start(params, cwd, session_id)
  if type(params.command) ~= "string" or params.command == "" then
    return nil, "terminal command must name an executable"
  end
  if params.args ~= nil and type(params.args) ~= "table" then return nil, "terminal args must be an array" end
  if params.env ~= nil and type(params.env) ~= "table" then return nil, "terminal env must be an array" end
  local command, env = { params.command }, {}
  for _, arg in ipairs(params.args or {}) do
    if type(arg) ~= "string" then return nil, "terminal arguments must be strings" end
    command[#command + 1] = arg
  end
  for _, entry in ipairs(params.env or {}) do
    if type(entry) ~= "table" or type(entry.name) ~= "string" or type(entry.value) ~= "string" then
      return nil, "terminal environment entries require string names and values"
    end
    env[entry.name] = entry.value
  end
  local proc, err = process.start(command, {
    cwd = cwd, env = next(env) and env or nil,
    stdin = process.REDIRECT_DISCARD, stdout = process.REDIRECT_PIPE,
    stderr = process.REDIRECT_STDOUT
  })
  if not proc then return nil, err or "could not start terminal" end
  return {
    proc = proc, session_id = session_id, output = "", truncated = false,
    limit = math.max(0, math.min(MAX_LIMIT, math.floor(tonumber(params.outputByteLimit) or DEFAULT_LIMIT))),
    waiters = {}
  }
end

---Drain bounded chunks on every protocol iteration to avoid pipe deadlocks.
function Terminal.poll(terminal)
  for _ = 1, 16 do
    local chunk = terminal.proc:read_stdout(8192)
    if not chunk or chunk == "" then break end
    terminal.output = terminal.output .. chunk
    if #terminal.output > terminal.limit then
      local start = #terminal.output - terminal.limit + 1
      while start <= #terminal.output do
        local byte = terminal.output:byte(start)
        if byte < 128 or byte >= 192 then break end
        start = start + 1
      end
      terminal.output = terminal.output:sub(start)
      terminal.truncated = true
    end
  end
  local code = terminal.proc:wait(0)
  if code ~= nil then terminal.exit_code = code end
end

function Terminal.status(terminal)
  if terminal.exit_code == nil then return nil end
  return { exitCode = terminal.exit_code }
end

function Terminal.output(terminal)
  Terminal.poll(terminal)
  return { output = terminal.output, truncated = terminal.truncated,
    exitStatus = Terminal.status(terminal) }
end

function Terminal.kill(terminal)
  if terminal.proc:running() then terminal.proc:kill() end
  Terminal.poll(terminal)
end

return Terminal
