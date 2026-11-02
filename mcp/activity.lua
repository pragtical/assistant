local common = require "core.common"
local json = require "core.json"
local Tool = require "plugins.assistant.tool"

local M = {}

local function short(value)
  local chars = {}
  for char in common.utf8_chars(tostring(value or ""):gsub("[%c]", " "):gsub("`", "'")) do
    if #chars == 180 then return table.concat(chars) .. "..." end
    chars[#chars + 1] = char
  end
  return table.concat(chars)
end

local function arguments(call)
  if type(call.arguments) == "table" then return call.arguments end
  local ok, args = pcall(json.decode, call.arguments_text or call.arguments or "")
  return ok and type(args) == "table" and args or {}
end

function M.render(call, status, result, server, target)
  call = call or {}
  local args = arguments(call)
  if not server then
    server = args.server
    target = args.name or call.name
    local id, name = tostring(call.name):match("^mcp__(.-)__(.+)$")
    if id then server, target = id, name end
  end
  local nested = type(args.arguments) == "table" and args.arguments or args
  local label = "**MCP**"
  if server then label = label .. " " .. Tool.ticked(short(server)) end
  label = label .. " / " .. Tool.ticked(short(target or call.name))
  local detail = nested.url or args.uri or nested.query or args.query or nested.target or nested.path
  if detail then label = label .. ": " .. Tool.ticked(short(detail)) end
  if status == "blocked" or status == "error" or status == "denied" then
    local reason = Tool.result_text(result)
    local ok, decoded = pcall(json.decode, reason)
    if ok and type(decoded) == "table" then
      reason = decoded.content and decoded.content[1] and decoded.content[1].text or decoded.message or reason
    end
    reason = reason:match("^[^\n]+") or ""
    if reason == "" and status == "blocked" then reason = "tool unavailable; rediscover its definition" end
    if reason == "" and status == "denied" then reason = "user denied this call" end
    label = label .. " (" .. status .. ")"
    if reason ~= "" then label = label .. ": " .. Tool.ticked(short(reason)) end
  else
    label = label .. Tool.status_suffix(status)
  end
  return label
end

function M.decorate(spec, server, target)
  spec.compact_activity_markdown = function(call, status, result)
    return M.render(call, status, result, server, target)
  end
  spec.activity_markdown = function(call, status, result)
    local label = M.render(call, status, result, server, target)
    local detail = result ~= nil and Tool.activity_result_detail(result)
    return label .. (detail and "\n\n" .. detail or "")
  end
  return spec
end

return M
