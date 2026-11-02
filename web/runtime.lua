local common = require "core.common"
local config = require "core.config"
local json = require "core.json"
local runtime = {}
local source = debug.getinfo(1, "S").source:sub(2)
runtime.plugin_dir = common.dirname(common.dirname(system.absolute_path(source)))
runtime.version = "1.0.0"

function runtime.directory()
  return USERDIR .. PATHSEP .. "assistant-browser"
end

function runtime.platform()
  if PLATFORM ~= "Windows" and PLATFORM ~= "Mac OS X" and PLATFORM ~= "Linux" then
    return nil, "Unsupported browser runtime platform: " .. tostring(PLATFORM)
  end
  local osname = PLATFORM == "Windows" and "win32" or PLATFORM == "Mac OS X" and "darwin" or "linux"
  local arch = tostring(ARCH or ""):lower()
  if arch:find("aarch64", 1, true) or arch:find("arm64", 1, true) then arch = "arm64"
  elseif arch:find("x86_64", 1, true) or arch:find("amd64", 1, true) then arch = "x64"
  else return nil, "Unsupported browser runtime architecture: " .. arch end
  return osname .. "-" .. arch
end

function runtime.resolve()
  local conf = config.plugins.assistant or {}
  local node = conf.web_browser_node
  local helper = runtime.plugin_dir .. PATHSEP .. "browser-helper" .. PATHSEP .. "main.mjs"
  local env = {}
  if not node or node == "" then
    local file = io.open(runtime.directory() .. PATHSEP .. "active.json", "rb")
    if not file then file = io.open(runtime.directory() .. PATHSEP .. "active.json.old", "rb") end
    local active = file and json.decode(file:read(4096))
    if file then file:close() end
    if type(active) == "table" and type(active.version) == "string"
      and active.version:match("^%d[%w._-]*$") and not active.version:find("..", 1, true)
    then
      local root = runtime.directory() .. PATHSEP .. "versions" .. PATHSEP .. active.version
      node = root .. PATHSEP .. (PLATFORM == "Windows" and "node.exe" or "node")
      helper = root .. PATHSEP .. "helper" .. PATHSEP .. "main.mjs"
      env.PLAYWRIGHT_BROWSERS_PATH = root .. PATHSEP .. "browsers"
    else
      node = "node"
    end
  end
  return { node, helper }, env
end

function runtime.instructions()
  local root = runtime.plugin_dir .. PATHSEP .. "browser-helper"
  local quote = PLATFORM == "Windows" and function(s) return "'" .. s:gsub("'", "''") .. "'" end
    or function(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
  return "Node.js 22 LTS or newer, Playwright 1.64.1, and matching Chromium are required.\n"
    .. "Manual installation (" .. tostring(PLATFORM) .. "):\ncd " .. quote(root)
    .. "\nnpm ci --ignore-scripts\nnpx playwright install chromium\n"
    .. (PLATFORM == "Linux" and "Missing Linux system libraries: run npx playwright install-deps chromium manually.\n" or "")
    .. "A graphical desktop is required for manual CAPTCHA verification.\n"
    .. "Browser Channel can select separately installed Google Chrome or Microsoft Edge; managed setup installs only bundled Chromium.\n"
    .. "Managed installation uses private storage: " .. runtime.directory()
end

return runtime
