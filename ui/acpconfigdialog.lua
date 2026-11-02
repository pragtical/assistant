local core = require "core"
local command = require "core.command"
local keymap = require "core.keymap"
local style = require "core.style"
local Dialog = require "widget.dialog"
local Label = require "widget.label"
local ListBox = require "widget.listbox"
local SelectBox = require "widget.selectbox"
local CheckBox = require "widget.checkbox"
local Button = require "widget.button"

local ConfigDialog = Dialog:extend()

function ConfigDialog:new(options, apply)
  ConfigDialog.super.new(self, "Agent Session Settings")
  self.options, self.apply = options, apply
  self.list = ListBox(self.panel)
  self.list:add_column("Setting")
  self.list:add_column("Value")
  self.description = Label(self.panel, "", true)
  self.toggle = CheckBox(self.panel, "Enabled")
  self.apply_button = Button(self.panel, "Apply")
  self.apply_button:set_icon(">")
  self.apply_button.on_click = function() self:submit() end
  self.list.on_row_click = function(_, index) self:select(index) end
  self:populate()
end

function ConfigDialog:populate(selected_id)
  self.list:clear()
  local selected = 1
  for index, option in ipairs(self.options) do
    self.list:add_row({ style.text, option.name or option.id, ListBox.COLEND, style.text, tostring(option.currentValue) })
    if option.id == selected_id then selected = index end
  end
  if #self.options > 0 then self:select(selected) end
end

function ConfigDialog:select(index)
  local option = self.options[index]
  if not option then return end
  self.index = index
  self.list:set_selected(index)
  self.description:set_label(option.description or option.name or option.id)
  if self.selector then self.selector:destroy(); self.selector = nil end
  if option.type == "boolean" then
    self.toggle:show()
    self.toggle:set_checked(option.currentValue == true)
  else
    self.toggle:hide()
    self.selector = SelectBox(self.panel, option.name or option.id)
    local selected, count, seen = 1, 0, {}
    local function append(values, group)
      for _, value in ipairs(values or {}) do
        if value.options then append(value.options, value.name or value.label or value.group)
        elseif value.value ~= nil and not seen[value.value] then
          seen[value.value] = true
          count = count + 1
          self.selector:add_option((group and (group .. ": ") or "") .. (value.name or value.value), value.value)
          if value.value == option.currentValue then selected = count end
        end
      end
    end
    append(option.options)
    self.selector:set_selected(selected)
  end
  self.perform_update_size_position = true
  if self:is_visible() then self:update_size_position() end
  self:schedule_update()
end

function ConfigDialog:submit()
  if self.busy then return end
  local option = self.options[self.index]
  if not option then return end
  local value
  if option.type == "boolean" then value = self.toggle:is_checked()
  else value = self.selector:get_selected_data() end
  self.busy = true
  self.apply(option.id, value, function(ok, err, options)
    self.busy = false
    if not self:is_visible() then return end
    if ok then self.options = options; self:populate(option.id)
    else self.description:set_label(err or "Could not update setting") end
  end)
end

function ConfigDialog:show()
  ConfigDialog.super.show(self)
  core.set_active_view(self)
end

function ConfigDialog:change_value(delta)
  local option = self.options[self.index]
  if not option then return end
  if option.type == "boolean" then self.toggle:set_checked(not self.toggle:is_checked())
  elseif self.selector then
    local count = #self.selector.list.rows - 1
    if count > 0 then self.selector:set_selected(((self.selector:get_selected() - 1 + delta) % count) + 1) end
  end
end

function ConfigDialog:on_close()
  ConfigDialog.super.on_close(self)
  self:destroy()
end

function ConfigDialog:update_size_position()
  local width = math.min(660 * SCALE, core.root_view.size.x - style.padding.x * 2)
  local height = math.min(500 * SCALE, core.root_view.size.y - style.padding.y * 2)
  self:set_size(width, height)
  ConfigDialog.super.update_size_position(self)
  width = self.size.x
  local p, available = style.padding.x, self.panel:get_height()
  self.list:set_position(p, p)
  self.list:set_size(width - p * 2, math.max(60 * SCALE, available - 190 * SCALE))
  local editor = self.toggle:is_visible() and self.toggle or self.selector
  if editor then
    editor:set_position(p, self.list:get_bottom() + p)
    if editor == self.selector then editor:set_size(width - p * 2) end
  end
  self.description:set_position(p, (editor and editor:get_bottom() or self.list:get_bottom()) + p)
  self.description:set_size(width - p * 2, 50 * SCALE)
  self.apply_button:set_position(p, available - self.apply_button:get_height() - p)
end

command.add(function()
  local view = core.active_view
  while view do
    if view.is and view:is(ConfigDialog) and view:is_visible() then return true, view end
    view = view.parent
  end
  return false
end, {
  ["assistant-acp-settings:previous"] = function(dialog) dialog:select(math.max(1, (dialog.index or 1) - 1)) end,
  ["assistant-acp-settings:next"] = function(dialog) dialog:select(math.min(#dialog.options, (dialog.index or 0) + 1)) end,
  ["assistant-acp-settings:decrease"] = function(dialog) dialog:change_value(-1) end,
  ["assistant-acp-settings:increase"] = function(dialog) dialog:change_value(1) end,
  ["assistant-acp-settings:apply"] = function(dialog) dialog:submit() end,
  ["assistant-acp-settings:close"] = function(dialog) dialog:on_close() end
})

keymap.add {
  ["up"] = "assistant-acp-settings:previous", ["down"] = "assistant-acp-settings:next",
  ["shift+tab"] = "assistant-acp-settings:previous", ["tab"] = "assistant-acp-settings:next",
  ["left"] = "assistant-acp-settings:decrease", ["right"] = "assistant-acp-settings:increase",
  ["space"] = "assistant-acp-settings:increase", ["return"] = "assistant-acp-settings:apply",
  ["enter"] = "assistant-acp-settings:apply", ["escape"] = "assistant-acp-settings:close"
}

return ConfigDialog
