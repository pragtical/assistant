-- Synthetic server: invoked explicitly by mcp_process.lua, never as a test suite.
local json = dofile(assert(arg[1]))
local legacy = arg[2] == "legacy"
io.stdout:setvbuf("no")
for line in io.lines() do
  local request = json.decode(line)
  if request.id then
    local result, err
    if request.method == "server/discover" then
      if legacy then err = { code = -32601, message = "Initialize first" }
      else result = { supportedVersions = { "2026-07-28" }, capabilities = { tools = {} } } end
    elseif request.method == "initialize" then result = { protocolVersion = "2025-11-25", capabilities = { tools = {} } }
    elseif request.method == "tools/list" then result = { tools = {
      { name = "echo", description = "Return the synthetic input", inputSchema = { type = "object", properties = { text = { type = "string" } }, required = { "text" } } }
    } }
    elseif request.method == "tools/call" then result = { content = { { type = "text", text = request.params.arguments.text } } }
    else err = { code = -32601, message = "Unknown test method" } end
    local response = json.encode({ jsonrpc = "2.0", id = request.id, result = result, error = err }) .. "\n"
    -- Real pipe reads must tolerate partial JSON and UTF-8 sequences.
    for index = 1, #response, 7 do io.stdout:write(response:sub(index, index + 6)) end
  end
end
