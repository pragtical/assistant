local core = require "core"
local common = require "core.common"
local command = require "core.command"
local keymap = require "core.keymap"
local config = require "core.config"
local style = require "core.style"
local Widget = require "widget"
local Label = require "widget.label"
local Button = require "widget.button"
local TextBox = require "widget.textbox"
local ProgressBar = require "widget.progressbar"
local MessageBox = require "widget.messagebox"
local runtime = require "plugins.assistant.web.runtime"
local setup = require "plugins.assistant.web.setup"

---Optional browser dependency installation and diagnostics.
local SetupView = Widget:extend()

local function break_long_words(text, width, font)
  return text:gsub("%S+", function(word)
    if font:get_width(word) <= width then return word end
    local lines, line = {}, ""
    for char in common.utf8_chars(word) do
      if line ~= "" and font:get_width(line .. char) > width then
        table.insert(lines, line); line = ""
      end
      line = line .. char
    end
    table.insert(lines, line)
    return table.concat(lines, "\n")
  end)
end

function SetupView:new()
  SetupView.super.new(self, nil, false)
  self.type_name = "plugins.assistant.ui.WebSearchSetup"
  self.name = "Assistant Browser Search Setup"
  self.border.width = 0
  self.scrollable = true
  self.websearchsetup = self
  self.heading = Label(self, "Browser Search Setup")
  self.platform = Label(self, tostring(runtime.platform() or PLATFORM) .. " / Playwright 1.64.1")
  self.status = Label(self, "", true)
  self.progress = ProgressBar(self, 0)
  self.transfer = Label(self, "")
  self.detail = Label(self, "", true)
  self.detail.scrollable = true
  self.node_label = Label(self, "Node executable (empty uses managed runtime or PATH)", true)
  self.node = TextBox(self, config.plugins.assistant.web_browser_node or "", "node")
  self.node.on_change = function(_, value) config.plugins.assistant.web_browser_node = value end
  self.check = Button(self, "Check Again")
  self.install = Button(self, "Download / Repair")
  self.cancel = Button(self, "Cancel")
  self.remove = Button(self, "Remove Runtime")
  self.reset = Button(self, "Reset Profiles")
  self.enable = Button(self, "Enable Browser")
  self.buttons = { self.check, self.install, self.cancel, self.enable, self.remove, self.reset }
  self.check.on_click = function() setup.check() end
  self.cancel.on_click = function() setup.cancel() end
  self.install.on_click = function()
    MessageBox.warning("Install Assistant Browser", "Download a verified private Node runtime, helper, and Chromium from "
      .. setup.manifest_url .. "? This may use several hundred MB. Installation does not enable search or install system libraries.",
      function(_, option) if option == 1 then setup.install() end end)
  end
  self.remove.on_click = function()
    MessageBox.warning("Remove Managed Browser", "Remove only Assistant-managed browser binaries? Manual installations and profiles are retained.",
      function(_, option) if option == 1 then setup.remove() end end)
  end
  self.reset.on_click = function()
    MessageBox.warning("Reset Browser Profiles", "Delete all Assistant-owned browser profiles and their verification cookies?", function(_, option)
      if option == 1 then setup.reset_profiles() end
    end)
  end
  self.enable.on_click = function()
    if setup.ready then config.plugins.assistant.web_search_provider = "browser"
    else core.warn("Assistant: check browser dependencies before enabling browser search.") end
  end
  self.instructions = Label(self, runtime.instructions(), true)
  self.copy = Button(self, "Copy Instructions")
  self.copy.on_click = function() system.set_clipboard(runtime.instructions()) end
  self.focus_controls = { self.check, self.install, self.cancel, self.enable, self.node, self.copy, self.remove, self.reset }
  for _, control in ipairs(self.focus_controls) do
    control.websearchsetup = self
    if control.textview then control.textview.websearchsetup = self end
  end
  self:show()
end

function SetupView:get_name() return self.name end

function SetupView:update()
  local configured_node = config.plugins.assistant.web_browser_node or ""
  if core.active_view ~= self.node.textview and self.node:get_text() ~= configured_node then self.node:set_text(configured_node) end
  for _, control in ipairs(self.buttons) do
    control.border.color = core.active_view == control and style.accent or style.divider
  end
  local signature = table.concat({ setup.stage, setup.detail, tostring(setup.busy), tostring(setup.ready),
    tostring(setup.downloaded), tostring(setup.total), config.plugins.assistant.web_search_provider or "http",
    tostring(self:get_font()), self:get_font():get_size(), self.size.x, self.size.y, SCALE }, "\n")
  if signature == self.last_signature then return SetupView.super.update(self) end
  self.last_signature = signature
  self.status:set_label(setup.stage .. (setup.busy and "..." or "")
    .. (config.plugins.assistant.web_search_provider == "browser" and " / Browser provider enabled" or ""))
  self.detail:set_label(setup.detail)
  self.progress.show_percent = setup.total ~= nil and setup.total > 0
  self.progress:set_percent(self.progress.show_percent and math.min(100, math.floor(setup.downloaded / setup.total * 100)) or 0)
  local p, gap = style.padding.x, style.padding.y
  local width = math.max(80, math.min(960*SCALE, self.size.x - p*2))
  self.detail:set_label(break_long_words(setup.detail, width, self.detail:get_font()))
  self.instructions:set_label(break_long_words(runtime.instructions(), width, self.instructions:get_font()))
  local y = gap
  local function place(widget, height)
    widget:set_position(p, y)
    widget:set_size(width, height)
    if widget.wrap_text then widget:wrap_text() end
    y = y + widget:get_height() + gap
  end
  place(self.heading); place(self.platform); place(self.status)
  if setup.busy and setup.stage:find("Downloading", 1, true) then
    self.transfer:set_label(string.format("Downloaded %.1f MB%s", setup.downloaded/1048576,
      setup.total and string.format(" / %.1f MB", setup.total/1048576) or " (total size unknown)"))
    self.transfer:show(); place(self.transfer)
    if self.progress.show_percent then self.progress:show(); place(self.progress) else self.progress:hide() end
  else self.progress:hide(); self.transfer:hide() end
  if setup.detail ~= "" then self.detail:show(); place(self.detail, 90*SCALE) else self.detail:hide() end
  local columns = math.max(1, math.min(3, math.floor(width / (160*SCALE))))
  local button_width = (width - gap*(columns-1))/columns
  local button_height = self.check:get_height()
  for index, button in ipairs(self.buttons) do
    local col, row = (index-1)%columns, math.floor((index-1)/columns)
    button:set_position(p+col*(button_width+gap), y+row*(button_height+gap))
    button:set_size(button_width, button_height)
  end
  y = y + math.ceil(#self.buttons/columns)*(button_height+gap)
  place(self.node_label); place(self.node)
  place(self.instructions)
  place(self.copy)
  return SetupView.super.update(self)
end

function SetupView:focus_control(delta)
  local index = 0
  for i, control in ipairs(self.focus_controls) do
    if core.active_view == control or core.active_view == control.textview then index = i; break end
  end
  index = (index - 1 + delta) % #self.focus_controls + 1
  local control = self.focus_controls[index]
  if control.textview then self:swap_active_child(control) else core.set_active_view(control) end
  local top, bottom = self.position.y + style.padding.y, self.position.y + self.size.y - style.padding.y
  if control.position.y < top then self.scroll.to.y = math.max(0, self.scroll.to.y + control.position.y - top)
  elseif control.position.y + control:get_height() > bottom then
    self.scroll.to.y = self.scroll.to.y + control.position.y + control:get_height() - bottom
  end
  self:schedule_update()
end

command.add(function()
  local view = core.active_view
  return view and view.websearchsetup ~= nil, view and view.websearchsetup
end, {
  ["assistant-browser-setup:next"] = function(view) view:focus_control(1) end,
  ["assistant-browser-setup:previous"] = function(view) view:focus_control(-1) end,
  ["assistant-browser-setup:activate"] = function(view)
    local active = core.active_view
    if active == view.node.textview then setup.check()
    elseif active.on_click then active:on_click()
    else setup.check() end
  end
})
keymap.add {
  ["tab"] = "assistant-browser-setup:next", ["shift+tab"] = "assistant-browser-setup:previous",
  ["return"] = "assistant-browser-setup:activate", ["enter"] = "assistant-browser-setup:activate"
}

function SetupView:try_close(do_close)
  if setup.busy then
    MessageBox.warning("Browser Setup Running", "Continue setup in the background? Reopen Browser Search Setup to view progress. Choose No to cancel setup.",
      function(_, option)
        if option ~= 1 then setup.cancel() end
        SetupView.super.try_close(self, do_close)
      end)
  else SetupView.super.try_close(self, do_close) end
end

return SetupView
