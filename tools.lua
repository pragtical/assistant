local context = require "plugins.assistant.tool_context"
local file = require "plugins.assistant.tool.file"
local applypatch = require "plugins.assistant.tool.applypatch"
local process = require "plugins.assistant.tool.process"
local git = require "plugins.assistant.tool.git"
local misc = require "plugins.assistant.tool.misc"
local memory = require "plugins.assistant.tool.memory"
local history = require "plugins.assistant.tool.history"
local Tool = require "plugins.assistant.tool"

---Facade and registry for assistant tools.
---
---Tool implementations live in `tool/*` modules. This facade exposes their
---callbacks for tests/direct use and registers declarative tool specs with an
---agent.
---@class assistant.tools
local tools = {}
local has_net = rawget(_G, "net") ~= nil
local web = has_net and require "plugins.assistant.tool.web" or nil
local modules = {
  misc,
  file,
  applypatch,
  process,
  git,
  memory,
  history
}
if has_net then
  table.insert(modules, 5, web)
end
local external_tools = {}

tools.set_confirm_write = context.set_confirm_write
tools.confirm = context.confirm
tools.read_path_allowed_without_confirmation = context.read_path_allowed_without_confirmation

---Keep browser grants separate from old HTTP tool-wide approvals.
function tools.approval_key(name)
  local conf = require("core.config").plugins.assistant or {}
  if (name == "web_fetch" or name == "web_find") and conf.web_search_provider == "browser" then
    return name .. ":browser:page"
  end
  if name == "web_search" and conf.web_search_provider == "browser" then
    return name .. ":browser:" .. tostring(conf.web_browser_engine or "duckduckgo")
      .. ":" .. tostring(conf.web_browser_url or "")
  end
  return name
end

---Check or grant conversation approval, allowing tools to own transient scopes.
function tools.session_approval(agent, conversation, call, grant)
  local name = agent.resolve_tool_name and agent:resolve_tool_name(call.name) or call.name
  local spec = agent.tools[name] or {}
  if spec.allow_session_approval == false then return false end
  if spec.session_approval then return spec.session_approval(call, grant, conversation) end
  if grant then
    return conversation.approve_tool and conversation:approve_tool(tools.approval_key(name)) or false
  end
  return conversation.tool_approved and conversation:tool_approved(tools.approval_key(name)) or false
end

function tools.approval_details(name)
  local conf = require("core.config").plugins.assistant or {}
  if (name == "web_fetch" or name == "web_find") and conf.web_search_provider == "browser" then
    return "\n\nBrowser page reading: load the requested HTTPS page and public third-party resources in the shared Assistant-owned project profile. Unexpected top-level origins require separate approval."
  end
  if name == "web_search" and conf.web_search_provider == "browser" then
    return "\n\nBrowser search: send this query to " .. tostring(conf.web_browser_engine or "duckduckgo")
      .. " and load public third-party page resources in an Assistant-owned profile. "
      .. "Unexpected top-level origins require a separate approval."
  end
  return ""
end

---Show the actual web transport before arguments can push it below the fold.
function tools.approval_body(name, body)
  if name ~= "web_search" and name ~= "web_fetch" and name ~= "web_find" then return body end
  local conf = require("core.config").plugins.assistant or {}
  local transport = "HTTP"
  if conf.web_search_provider == "browser" then
    transport = "Browser (" .. tostring(conf.web_browser_channel or "chromium")
      .. (name == "web_search" and (", " .. tostring(conf.web_browser_engine or "duckduckgo")) or "") .. ")"
  end
  return "Web transport: " .. transport .. "\n\n" .. body .. tools.approval_details(name)
end

tools.search = file.search
tools.list = file.list
tools.read = file.read
tools.file_info = file.file_info
tools.write = file.write_file
tools.edit = file.edit

tools.apply_patch = applypatch.apply_patch

tools.exec_command = process.exec_command
tools.write_stdin = process.write_stdin
tools.exec_status = process.exec_status
tools.send_eof = process.send_eof
tools.interrupt_exec = process.interrupt_exec
tools.close_exec = process.close_exec

tools.web_fetch = web and web.web_fetch or nil
tools.web_search = web and web.web_search or nil
tools.web_find = web and web.web_find or nil

tools.git_status = git.git_status
tools.git_diff = git.git_diff

tools.search_memory = memory.search_memory
tools.remember = memory.remember
tools.forget = memory.forget
tools.conversation_history = history.conversation_history

tools.time = misc.time
tools.tool_catalog = misc.tool_catalog
tools.update_plan = misc.update_plan
tools.request_user_input = misc.request_user_input
tools.implement_plan = misc.implement_plan

---Register an external assistant tool.
---@param name string
---@param spec assistant.ToolSpec
---@return boolean ok
---@return string|nil err
function tools.register_external_tool(name, spec)
  spec.name = name
  local tool = spec
  if getmetatable(tool) ~= Tool then
    local ok, result = pcall(function()
      return Tool:new(spec)
    end)
    if not ok then return false, result end
    tool = result
  end
  external_tools[name] = tool
  return true
end

---Remove a registered external assistant tool.
---@param name string
---@return boolean removed
function tools.unregister_external_tool(name)
  local removed = external_tools[name] ~= nil
  external_tools[name] = nil
  return removed
end

---Handle registration of agent tools.
---@param agent assistant.Agent
---@return assistant.Agent agent
function tools.register_agent_tools(agent)
  for _, module in ipairs(modules) do
    for _, tool in ipairs(module.tools or {}) do
      tool:register(agent, tools)
    end
  end
  for _, tool in pairs(external_tools) do
    tool:register(agent, tools)
  end
  return agent
end

return tools
