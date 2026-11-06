local core = require "core"
local command = require "core.command"
local keymap = require "core.keymap"
local style = require "core.style"
local json = require "core.json"
local jsonutil = require "plugins.assistant.jsonutil"
local Dialog = require "widget.dialog"
local Label = require "widget.label"
local TextBox = require "widget.textbox"
local ItemsList = require "widget.itemslist"
local SelectBox = require "widget.selectbox"
local Button = require "widget.button"
local NumberBox = require "widget.numberbox"
local CheckBox = require "widget.checkbox"
local settings = require "plugins.assistant.mcp.config"

local ServerDialog = Dialog:extend()

function ServerDialog:new(project, entry, on_saved)
  ServerDialog.super.new(self, entry and "Edit MCP Server" or "Add MCP Server")
  self.project, self.entry, self.on_saved = project, entry, on_saved
  self.controls = {}
  local function field(label, value)
    local heading, control = Label(self.panel, label), TextBox(self.panel, value or "")
    self.controls[#self.controls + 1] = { heading, control }
    return control
  end
  local spec = entry and entry.spec or {}
  self.id = field("Name", entry and entry.id)
  self.scope_label = Label(self.panel, "Scope")
  self.scope = SelectBox(self.panel, "Scope")
  self.scope:add_option("User", "user")
  if project then self.scope:add_option("Current Project", "project") end
  self.scope:set_selected(entry and entry.scope == "project" and 2 or 1)
  self.transport_label = Label(self.panel, "Transport")
  self.transport = SelectBox(self.panel, "Transport")
  self.transport:add_option("Local Process", "stdio")
  self.transport:add_option("Remote URL", "streamable_http")
  self.transport:set_selected(spec.transport == "streamable_http" and 2 or 1)
  self.transport.on_change = function()
    self.perform_update_size_position = true
    self:schedule_update()
  end
  self.exposure_label = Label(self.panel, "Tool Exposure")
  self.exposure = SelectBox(self.panel, "Tool Exposure")
  self.exposure:add_option("Direct", "direct")
  self.exposure:add_option("Deferred (default, tool search)", "deferred")
  local exposure = spec.exposure or settings.defaults.exposure
  self.exposure:set_selected(exposure == "deferred" and 2 or 1)
  self.description_label = Label(self.panel, "Server Description (optional)")
  self.description = TextBox(self.panel, spec.description or "")
  self.command = field("Executable", spec.command)
  self.args = ItemsList(self.panel)
  for _, argument in ipairs(spec.args or {}) do self.args:add_item(argument) end
  self.controls[#self.controls + 1] = { Label(self.panel, "Arguments"), self.args }
  self.cwd = field("Working Directory (optional)", spec.cwd)
  self.url = field("MCP Endpoint URL", spec.url)
  self.bindings = field("Environment Bindings (JSON name to variable name)", jsonutil.encode(spec.env_from_env or spec.headers_from_env or {}))
  self.bindings_label = self.controls[#self.controls][1]
  local function seconds(label, key, maximum)
    local control = NumberBox(self.panel, spec[key] or settings.defaults[key], 1, maximum, 5)
    self.controls[#self.controls + 1] = { Label(self.panel, label), control, shared = true }
    return control
  end
  self.timeout = seconds("Tool Inactivity Timeout (seconds)", "timeout", 600)
  self.max_timeout = seconds("Tool Absolute Timeout (seconds)", "max_timeout", 3600)
  self.connection_timeout = seconds("Connection / Discovery Timeout (seconds)", "connection_timeout", 120)
  self.reset_timeout_on_progress = CheckBox(self.panel, "Extend inactivity timeout on progress")
  self.reset_timeout_on_progress:set_checked(spec.reset_timeout_on_progress ~= false)
  self.bindings_description = Label(self.panel, "", true)
  self.error = Label(self.panel, "", true)
  self.save = Button(self.panel, "Save")
  self.save:set_icon(">")
  self.save.on_click = function() self:submit() end
  self.focus_controls = { self.id, self.scope, self.transport, self.exposure, self.description, self.command, self.args.list,
    self.args.add, self.args.remove, self.cwd, self.url, self.bindings, self.save }
  for _, control in ipairs({ self.timeout, self.max_timeout, self.connection_timeout }) do
    for _, child in ipairs({ control.textbox, control.decrease_button, control.increase_button }) do
      table.insert(self.focus_controls, #self.focus_controls, child)
    end
  end
  table.insert(self.focus_controls, #self.focus_controls, self.reset_timeout_on_progress)
  for _, control in ipairs(self.focus_controls) do
    control.mcpdialog = self
    if control.textview then control.textview.mcpdialog = self end
  end
  self.args.list.mcpdialog, self.args.add.mcpdialog, self.args.remove.mcpdialog = self, self, self
end

function ServerDialog:move_focus(delta)
  local controls, index = {}, 0
  for _, control in ipairs(self.focus_controls) do
    if control:is_visible() then
      controls[#controls + 1] = control
      if core.active_view == control or core.active_view == control.textview then index = #controls end
    end
  end
  local control = controls[(index - 1 + delta) % #controls + 1]
  core.set_active_view(control.textview or control)
  local anchor = control
  while anchor.parent and anchor.parent ~= self.panel do anchor = anchor.parent end
  local top, bottom = anchor:get_position().y, anchor:get_bottom()
  local scroll = self.panel.scroll.to.y
  if top < scroll then scroll = top
  elseif bottom > scroll + self.panel:get_height() then scroll = bottom - self.panel:get_height() end
  self.panel.scroll.to.y = math.max(0, scroll)
end

function ServerDialog:submit()
  local id = self.id:get_text()
  if self.entry and (id ~= self.entry.id or self.scope:get_selected_data() ~= self.entry.scope) then
    self.error:set_label("Name and scope cannot change while editing."); return false
  end
  local kind = self.transport:get_selected_data()
  local ok, bindings = pcall(json.decode, self.bindings:get_text())
  if not ok or type(bindings) ~= "table" then self.error:set_label("Invalid binding object"); return false end
  local spec = { transport = kind, enabled = not self.entry or self.entry.spec.enabled ~= false }
  spec.exposure = self.exposure:get_selected_data()
  if self.description:get_text() ~= "" then spec.description = self.description:get_text() end
  spec.timeout, spec.max_timeout = self.timeout:get_value(), self.max_timeout:get_value()
  spec.connection_timeout = self.connection_timeout:get_value()
  spec.reset_timeout_on_progress = self.reset_timeout_on_progress:is_checked()
  if kind == "stdio" then
    spec.command, spec.args, spec.env_from_env = self.command:get_text(), self.args:get_items(), bindings
    if self.cwd:get_text() ~= "" then spec.cwd = self.cwd:get_text() end
  else spec.url, spec.headers_from_env = self.url:get_text(), bindings end
  local saved, err = settings.save(id, spec, self.scope:get_selected_data() == "project" and self.project or nil)
  if not saved then self.error:set_label(tostring(err)); return false end
  if self.on_saved then self.on_saved() end
  self:on_close()
  return true
end

function ServerDialog:update_size_position()
  self:set_size(math.min(680 * SCALE, core.root_view.size.x - style.padding.x * 2), math.min(720 * SCALE, core.root_view.size.y - style.padding.y * 2))
  ServerDialog.super.update_size_position(self)
  local p, y, width = style.padding.x, 0, self.panel:get_width() - style.padding.x * 2
  local function place(widget)
    widget:set_position(p, y); widget:set_size(width)
    if widget.word_wrap then widget:wrap_text() end
    y = y + widget:get_height() + style.padding.y / 2
  end
  place(self.controls[1][1]); place(self.id)
  place(self.scope_label); place(self.scope)
  place(self.transport_label); place(self.transport)
  place(self.exposure_label); place(self.exposure)
  place(self.description_label); place(self.description)
  local local_process = self.transport:get_selected_data() == "stdio"
  self.bindings_label:set_label(local_process
    and "Environment Bindings (JSON name to variable name)"
    or "Header Bindings (JSON header to variable name)")
  self.bindings_description:set_label(local_process
    and 'Example: {"API_KEY": "MY_SERVICE_TOKEN"}\nPasses the value of your existing MY_SERVICE_TOKEN environment variable to the server as API_KEY. Both entries are names, not secret values. Leave {} for none.'
    or 'Example: {"Authorization": "MY_SERVICE_AUTH"}\nUses the value of your existing MY_SERVICE_AUTH environment variable as the Authorization header, including Bearer if required. Enter names, not secret values. Leave {} for none.')
  for index = 2, #self.controls do
    local pair = self.controls[index]
    local visible = pair.shared or pair[2] == self.bindings or (pair[2] == self.url) ~= local_process
    if visible then
      pair[1]:show(); pair[2]:show(); place(pair[1]); place(pair[2])
      if pair[2] == self.bindings then place(self.bindings_description) end
    else pair[1]:hide(); pair[2]:hide() end
  end
  place(self.reset_timeout_on_progress)
  place(self.error)
  self.save:set_position(p, y)
  local height = y + self.save:get_height() + self.title:get_height() + style.padding.y * 3
  self:set_size(self.size.x, math.min(height, core.root_view.size.y - style.padding.y * 2))
  ServerDialog.super.update_size_position(self)
end

function ServerDialog:on_close()
  if self.closed then return end
  self.closed = true
  ServerDialog.super.on_close(self)
  for _, pair in ipairs(self.controls) do
    local control = pair[2].textbox or pair[2]
    if control.textview then control.textview.doc:on_close() end
  end
  self.description.textview.doc:on_close()
  self:destroy()
end

command.add(function()
  local view = core.active_view
  return view and view.mcpdialog and not view.mcpdialog.closed, view and view.mcpdialog
end, {
  ["assistant-mcp-dialog:next"] = function(dialog) dialog:move_focus(1) end,
  ["assistant-mcp-dialog:previous"] = function(dialog) dialog:move_focus(-1) end,
  ["assistant-mcp-dialog:save"] = function(dialog) dialog:submit() end,
  ["assistant-mcp-dialog:close"] = function(dialog) dialog:on_close() end
})
command.add(function()
  local view = core.active_view
  return view and view.mcpdialog and (view == view.mcpdialog.scope or view == view.mcpdialog.transport
    or view == view.mcpdialog.exposure or view == view.mcpdialog.args.list), view
end, {
  ["assistant-mcp-dialog:option-up"] = function(select)
    local count = select.list and #select.list.rows - 1 or #select.rows
    if count > 0 then select:set_selected(math.max(1, (select:get_selected() or 1) - 1)) end
  end,
  ["assistant-mcp-dialog:option-down"] = function(select)
    local count = select.list and #select.list.rows - 1 or #select.rows
    if count > 0 then select:set_selected(math.min(count, (select:get_selected() or 0) + 1)) end
  end
})
command.add(function()
  local view = core.active_view
  local dialog = view and view.mcpdialog
  if not dialog or dialog.closed then return false end
  if view == dialog.args.add or view == dialog.args.remove or view == dialog.save
    or view == dialog.reset_timeout_on_progress then return true, view end
  for _, number in ipairs({ dialog.timeout, dialog.max_timeout, dialog.connection_timeout }) do
    if view == number.decrease_button or view == number.increase_button then return true, view end
  end
  return false
end, {
  ["assistant-mcp-dialog:activate"] = function(control)
    local dialog = control.mcpdialog
    if control == dialog.reset_timeout_on_progress then control:set_checked(not control:is_checked())
    elseif control == dialog.args.add or control == dialog.args.remove or control == dialog.save then control:on_click()
    else
      for _, number in ipairs({ dialog.timeout, dialog.max_timeout, dialog.connection_timeout }) do
        if control == number.decrease_button then number:decrease(); return end
        if control == number.increase_button then number:increase(); return end
      end
      return false
    end
  end
})
keymap.add {
  ["tab"] = "assistant-mcp-dialog:next", ["shift+tab"] = "assistant-mcp-dialog:previous",
  ["ctrl+return"] = "assistant-mcp-dialog:save", ["ctrl+enter"] = "assistant-mcp-dialog:save",
  ["escape"] = "assistant-mcp-dialog:close",
  ["return"] = "assistant-mcp-dialog:activate", ["enter"] = "assistant-mcp-dialog:activate",
  ["space"] = "assistant-mcp-dialog:activate",
  ["up"] = "assistant-mcp-dialog:option-up", ["down"] = "assistant-mcp-dialog:option-down"
}

return ServerDialog
