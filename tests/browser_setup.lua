local test = require "core.test"
dofile("tests/helper.inc")
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local json = require "core.json"
local http = require "core.http"
local setup = require "plugins.assistant.web.setup"
local runtime = require "plugins.assistant.web.runtime"
local browser = require "plugins.assistant.web.browser"

test.describe("optional browser installer", function()
  local root, old_directory, old_request, old_start, old_provider, old_channel, mode, requests, commands
  local abc_hash = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
  local function write(name, text)
    local file = assert(io.open(root .. PATHSEP .. name, "wb")); file:write(text); file:close()
  end
  local function read(name)
    local file = assert(io.open(root .. PATHSEP .. name, "rb")); local text = file:read("*a"); file:close(); return text
  end
  local function wait()
    local deadline = system.get_time() + 5
    while setup.busy and system.get_time() < deadline do coroutine.yield(0.01) end
    test.equal(setup.busy, false)
  end
  test.before_each(function()
    browser.stop()
    root = assistant_test_temp_path("browser-installer")
    common.mkdirp(root)
    old_directory, old_request, old_start = runtime.directory, http.request, process.start
    old_provider = config.plugins.assistant.web_search_provider
    old_channel = config.plugins.assistant.web_browser_channel
    config.plugins.assistant.web_browser_channel = "chromium"
    runtime.directory = function() return root end
    setup.ready, setup.stage, setup.detail = false, "Not checked", ""
    requests, mode, commands = 0, "success", {}
    http.request = function(_, url, options)
      requests = requests+1
      local data = "abc"
      if url == setup.manifest_url then
        local item = { url = "https://github.com/pragtical/assistant/releases/download/browser-v1.0.0/artifact", sha256 = abc_hash }
        if mode == "checksum" then item.sha256 = string.rep("0", 64) end
        data = json.encode({ version = runtime.version, platforms = { [runtime.platform()] = { node = item, bundle = item } } })
      end
      options.on_header({ status = 200, headers = { ["content-length"] = tostring(#data) }, url = url })
      options.on_chunk(data)
      if mode == "cancel" then setup.cancel(); options.on_done(false, "cancelled")
      else options.on_done(true) end
    end
    process.start = function(argv)
      table.insert(commands, argv)
      local fake = { output = json.encode({ ready = true, protocol = 1, node = "22", browser = "fixture" }) .. "\n" }
      if mode == "late_output" then fake.output = nil end
      function fake:read_stdout() local out = self.output; self.output = nil; return out end
      function fake:read_stderr()
        if mode == "stderr_warning" and not self.warned then self.warned = true; return "Browser diagnostic warning\n" end
        return ""
      end
      function fake:running()
        if mode == "late_output" and not self.exited then
          self.exited = true
          self.output = json.encode({ ready = true, protocol = 1, node = "22", browser = "fixture" }) .. "\n"
        end
        return false
      end
      function fake:kill() end
      function fake:returncode()
        return ((mode == "extract" and argv[3] == "--extract") or mode == "check_failure") and 1 or 0
      end
      return fake
    end
  end)
  test.after_each(function()
    if setup.busy then setup.cancel(); wait() end
    runtime.directory, http.request, process.start = old_directory, old_request, old_start
    config.plugins.assistant.web_search_provider = old_provider
    config.plugins.assistant.web_browser_channel = old_channel
    common.rm(root, true)
  end)
  test.it("verifies, extracts, checks, and activates only after explicit installation", function()
    test.equal(requests, 0)
    setup.install(); wait()
    test.equal(setup.stage, "Ready")
    test.equal(setup.ready, true)
    test.equal(requests, 3)
    test.not_nil(json.decode(read("active.json")).version)
    test.equal(system.get_file_info(root .. PATHSEP .. "install.lock"), nil)
  end)
  test.it("checks the explicitly selected installed browser channel", function()
    config.plugins.assistant.web_browser_channel = "chrome"
    setup.check(); wait()
    test.equal(setup.ready, true)
    test.equal(commands[1][3], "--check")
    test.equal(commands[1][4], "--channel=chrome")
  end)
  test.it("keeps the prior installation active after a checksum failure", function()
    write("active.json", '{"version":"previous"}')
    mode = "checksum"
    setup.install(); wait()
    test.equal(setup.stage, "Failed")
    test.equal(json.decode(read("active.json")).version, "previous")
    test.equal(system.get_file_info(root .. PATHSEP .. "install.lock"), nil)
  end)
  test.it("does not activate a bundle whose extraction fails", function()
    mode = "extract"
    setup.install(); wait()
    test.equal(setup.stage, "Failed")
    test.equal(system.get_file_info(root .. PATHSEP .. "active.json"), nil)
  end)
  test.it("cancels and cleans partial installation state without changing the selected provider", function()
    config.plugins.assistant.web_search_provider = "browser"
    mode = "cancel"
    setup.install(); wait()
    test.equal(setup.stage, "Cancelled")
    test.equal(config.plugins.assistant.web_search_provider, "browser")
    test.equal(system.get_file_info(root .. PATHSEP .. "active.json"), nil)
    test.equal(system.get_file_info(root .. PATHSEP .. "install.lock"), nil)
  end)
  test.it("keeps HTTP selected when a setup operation is cancelled", function()
    config.plugins.assistant.web_search_provider = "http"
    mode = "cancel"
    setup.install(); wait()
    test.equal(setup.stage, "Cancelled")
    test.equal(config.plugins.assistant.web_search_provider, "http")
  end)
  test.it("does not switch browser mode to HTTP when dependency checks fail", function()
    config.plugins.assistant.web_search_provider = "browser"
    mode = "check_failure"
    setup.check(); wait()
    test.equal(setup.stage, "Failed")
    test.equal(config.plugins.assistant.web_search_provider, "browser")
  end)
  test.it("keeps the selected provider when managed dependencies are removed", function()
    config.plugins.assistant.web_search_provider = "browser"
    setup.remove(); wait()
    test.equal(setup.stage, "Removed")
    test.equal(config.plugins.assistant.web_search_provider, "browser")
  end)
  test.it("refuses another installer without removing its lock", function()
    system.mkdir(root .. PATHSEP .. "install.lock")
    setup.install(); wait()
    test.equal(setup.stage, "Failed")
    test.equal(requests, 0)
    test.not_nil(system.get_file_info(root .. PATHSEP .. "install.lock"))
  end)
  test.it("drains a helper response that arrives immediately before process exit", function()
    mode = "late_output"
    setup.check(); wait()
    test.equal(setup.stage, "Ready", setup.detail)
    test.equal(setup.ready, true)
  end)
  test.it("keeps stderr diagnostics separate from the helper JSON check response", function()
    mode = "stderr_warning"
    setup.check(); wait()
    test.equal(setup.stage, "Ready", setup.detail)
  end)
end)
