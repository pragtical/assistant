local core = require "core"
local common = require "core.common"
local json = require "core.json"
local runtime = require "plugins.assistant.web.runtime"
local setup = { stage = "Not checked", detail = "", busy = false, ready = false, downloaded = 0 }
setup.manifest_url = "https://github.com/pragtical/assistant/releases/download/browser-v1.0.0/manifest.json"

local function changed(stage, detail)
  setup.stage, setup.detail = stage, tostring(detail or ""):sub(-4096)
  core.redraw = true
end

function setup.cancel()
  setup.cancelled = true
  if setup.process then pcall(setup.process.kill, setup.process) end
end

local function yield_check()
  if setup.cancelled then error("Setup cancelled.") end
  coroutine.yield(0.01)
end

local function run(argv, env, timeout)
  local proc, err = process.start(argv, { cwd = runtime.plugin_dir, env = env,
    stdin = process.REDIRECT_DISCARD, stdout = process.REDIRECT_PIPE, stderr = process.REDIRECT_PIPE })
  if not proc then error("Could not start runtime: " .. tostring(err)) end
  setup.process = proc
  local deadline, streams = system.get_time() + (timeout or 45), { read_stdout = "", read_stderr = "" }
  local function drain()
    for _, name in ipairs({ "read_stdout", "read_stderr" }) do
      local count = 0
      while count < 65536 do
        local chunk = proc[name](proc, 8192)
        if not chunk or chunk == "" then break end
        count = count + #chunk
        streams[name] = (streams[name] .. chunk):sub(-8192)
      end
    end
  end
  repeat
    drain()
    if system.get_time() > deadline then proc:kill(); error("Runtime check timed out.") end
    if proc:running() then yield_check() end
  until not proc:running()
  drain()
  setup.process = nil
  if proc:returncode() ~= 0 then
    local detail = streams.read_stderr .. streams.read_stdout
    error(detail ~= "" and detail or "Runtime exited unsuccessfully.")
  end
  return streams.read_stdout
end

local function job(fn)
  if setup.busy then return false end
  setup.busy, setup.cancelled = true, false
  core.add_thread(function()
    local ok, err = pcall(fn)
    if not ok then
      if setup.process and setup.process:running() then pcall(setup.process.kill, setup.process) end
      setup.ready = false
      changed(setup.cancelled and "Cancelled" or "Failed", err)
    end
    setup.process, setup.busy = nil, false
    core.redraw = true
  end)
  return true
end

local function validate_check(result)
  local info = json.decode(result:match("([^\n]+)\n?$") or result)
  if type(info) ~= "table" or info.ready ~= true or info.protocol ~= 1 then error("Unexpected helper check response.") end
  return info
end

function setup.check()
  return job(function()
    changed("Checking", "Starting the helper and a local headless browser. No search query is sent.")
    local command, env = runtime.resolve()
    table.insert(command, "--check")
    local channel = require("core.config").plugins.assistant.web_browser_channel or "chromium"
    if channel ~= "chromium" then table.insert(command, "--channel=" .. channel) end
    local result = run(command, env)
    local info = validate_check(result)
    setup.ready = true
    changed("Ready", "Node " .. tostring(info.node) .. "\nBrowser: " .. tostring(info.browser)
      .. (info.version and ("\nVersion: " .. tostring(info.version)) or ""))
  end)
end

local function safe_source(url)
  local host = tostring(url):match("^https://([%w.-]+)/")
  return host == "github.com" or host == "release-assets.githubusercontent.com"
    or host == "objects.githubusercontent.com"
end

local function download(url, filename, max_bytes)
  if not safe_source(url) then error("Untrusted browser dependency download source.") end
  local http = require "core.http"
  local file = assert(io.open(filename, "wb"))
  local done, successful, message, data, rejected = false, false, nil, 0, false
  setup.downloaded, setup.total = 0, nil
  local function stop() return setup.cancelled or rejected end
  http.request("GET", url, {
    timeout = 300, decode_json = false, is_cancelled = stop,
    on_redirect = function(info)
      if not safe_source(info.url) then rejected = true end
      for name, value in pairs(info.headers or {}) do
        if tostring(name):lower() == "location" then
          if type(value) ~= "string" or (not value:match("^/[^/]") and not safe_source(value)) then rejected = true end
        end
      end
    end,
    on_header = function(info)
      if not safe_source(info.url) or info.status ~= 200 then
        rejected, message = true, "Dependency download returned HTTP " .. tostring(info.status)
      end
      for name, value in pairs(info.headers or {}) do
        if tostring(name):lower() == "content-length" then setup.total = tonumber(value) end
      end
      if setup.total and setup.total > max_bytes then rejected = true; message = "Download size exceeds its limit." end
    end,
    on_chunk = function(chunk)
      if stop() then return end
      data = data + #chunk
      if data > max_bytes then rejected, message = true, "Download size exceeds its limit."; return end
      local ok, err = file:write(chunk)
      if not ok then rejected, message = true, tostring(err) end
      setup.downloaded = data
      core.redraw = true
    end,
    on_done = function(ok, err)
      file:close(); file = nil
      successful, message, done = ok and not rejected, message or err, true
    end
  })
  while not done do
    -- Wait for HTTP to close the destination before removing a cancelled file.
    coroutine.yield(0.01)
  end
  if not successful or setup.cancelled then os.remove(filename); error(message or "Download cancelled or failed.") end
end

function setup.validate_manifest(manifest, platform)
  if type(manifest) ~= "table" or manifest.version ~= runtime.version or type(manifest.platforms) ~= "table" then
    return nil, "Unsupported browser bundle manifest."
  end
  local entry = manifest.platforms[platform]
  if type(entry) ~= "table" then return nil, "No managed bundle is published for " .. platform .. ". Use manual installation." end
  for _, component in ipairs({ "node", "bundle" }) do
    local item = entry[component]
    if type(item) ~= "table" or not safe_source(item.url) or type(item.sha256) ~= "string"
      or #item.sha256 ~= 64 or item.sha256:find("[^0-9a-f]")
    then return nil, "Invalid browser artifact metadata." end
  end
  return entry
end

function setup.install()
  if not rawget(_G, "net") then changed("Unavailable", "Networking is disabled. Use manual installation instructions."); return false end
  if require("plugins.assistant.web.browser").is_busy() then
    changed("Search running", "Finish or cancel browser searches before installing or updating dependencies.")
    return false
  end
  return job(function()
    local platform, platform_err = runtime.platform()
    if not platform then error(platform_err) end
    local root = runtime.directory()
    common.mkdirp(root)
    local lock = root .. PATHSEP .. "install.lock"
    if not system.mkdir(lock) then error("Another installer is active, or an interrupted install left install.lock. Check before removing it.") end
    local destination
    local ok, err = pcall(function()
      changed("Downloading manifest", setup.manifest_url)
      local manifest_file = root .. PATHSEP .. "manifest.download"
      download(setup.manifest_url, manifest_file, 131072)
      local file = assert(io.open(manifest_file, "rb"))
      local manifest = json.decode(file:read("*a")); file:close(); os.remove(manifest_file)
      local entry, entry_err = setup.validate_manifest(manifest, platform)
      if not entry then error(entry_err) end
      local version = runtime.version .. "-" .. platform .. "-" .. tostring(math.floor(system.get_time()*1000000))
      destination = root .. PATHSEP .. "versions" .. PATHSEP .. version
      common.mkdirp(destination)
      local hash = require "plugins.assistant.web.sha256"
      local node = destination .. PATHSEP .. (PLATFORM == "Windows" and "node.exe" or "node")
      local bundle = destination .. PATHSEP .. "bundle.zip"
      for _, component in ipairs({ { "node", node, 200*1024*1024 }, { "bundle", bundle, 1200*1024*1024 } }) do
        changed("Downloading " .. component[1], entry[component[1]].url)
        download(entry[component[1]].url, component[2], component[3])
        changed("Verifying " .. component[1], "SHA-256")
        local digest, digest_err = hash(component[2], function()
          if setup.cancelled then error("Setup cancelled.") end
          coroutine.yield(0)
        end)
        if digest ~= entry[component[1]].sha256 then error(digest_err or "Artifact checksum mismatch.") end
      end
      if PLATFORM ~= "Windows" then run({ "chmod", "700", node }) end
      changed("Extracting", "Installing verified helper and Chromium in private storage.")
      run({ node, runtime.plugin_dir .. PATHSEP .. "browser-helper" .. PATHSEP .. "bootstrap.cjs",
        "--extract", bundle, destination }, nil, 180)
      os.remove(bundle)
      changed("Validating", "Starting the managed helper and headless Chromium.")
      validate_check(run({ node, destination .. PATHSEP .. "helper" .. PATHSEP .. "main.mjs", "--check" },
        { PLAYWRIGHT_BROWSERS_PATH = destination .. PATHSEP .. "browsers" }))
      local browser = require "plugins.assistant.web.browser"
      if browser.is_busy() then error("A browser search started during installation. Finish it before retrying setup.") end
      browser.stop()
      while not browser.is_stopped() do yield_check() end
      local active = root .. PATHSEP .. "active.json"
      local temporary = active .. ".new"
      local file = assert(io.open(temporary, "wb")); assert(file:write(json.encode({ version = version }))); file:close()
      local old = io.open(active, "rb")
      if old then old:close(); assert(os.rename(active, active .. ".old")) end
      local renamed, rename_err = os.rename(temporary, active)
      if not renamed then os.rename(active .. ".old", active); error(rename_err) end
      os.remove(active .. ".old")
      require("core.config").plugins.assistant.web_browser_node = ""
      destination = nil
      setup.ready = true
      changed("Ready", "Managed browser installed. Browser search remains opt-in.")
    end)
    if destination then common.rm(destination, true) end
    system.rmdir(lock)
    if not ok then error(err) end
  end)
end

function setup.remove()
  if setup.busy then return end
  return job(function()
    local browser = require "plugins.assistant.web.browser"
    browser.stop()
    while not browser.is_stopped() do yield_check() end
    setup.ready = false
    -- Never touch a manually selected Node executable or personal browser profile.
    local directory = runtime.directory() .. PATHSEP .. "versions"
    if system.get_file_info(directory) then
      local ok, err = common.rm(directory, true)
      if not ok then error(err) end
    end
    os.remove(runtime.directory() .. PATHSEP .. "active.json")
    changed("Removed", "Managed runtime removed. Dedicated verification profiles and the selected web provider were retained. Repair browser dependencies or select HTTP explicitly to change transport.")
  end)
end

function setup.reset_profiles()
  if setup.busy then return end
  return job(function()
    local browser = require "plugins.assistant.web.browser"
    browser.stop()
    while not browser.is_stopped() do yield_check() end
    local command = runtime.resolve()
    run({ command[1], runtime.plugin_dir .. PATHSEP .. "browser-helper" .. PATHSEP .. "bootstrap.cjs",
      "--remove-profiles", runtime.directory() .. PATHSEP .. "profiles" })
    changed("Profiles reset", "Dedicated browser profiles removed.")
  end)
end

return setup
