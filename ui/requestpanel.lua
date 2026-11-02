local core = require "core"
local style = require "core.style"
local command = require "core.command"
local keymap = require "core.keymap"
local Widget = require "widget"
local Label = require "widget.label"
local ListBox = require "widget.listbox"
local TextBox = require "widget.textbox"
local Button = require "widget.button"
local CheckBox = require "widget.checkbox"

---An embedded, explicitly submitted assistant interaction.
---@class assistant.ui.RequestPanel : widget
local RequestPanel = Widget:extend()

function RequestPanel:new(parent)
  RequestPanel.super.new(self, parent)
  self.type_name = "plugins.assistant.ui.RequestPanel"
  self.assistant_prompt_view = parent
  self.request_panel = self
  self.border.width = 0
  self.scrollable = true
  self.title = Label(self, "")
  self.body = Label(self, "", true)
  self.body.scrollable = true
  self.list = ListBox(self)
  self.list.border.width = 0
  self.list:add_column("Choice")
  self.checkboxes = {}
  self.description = Label(self, "", true)
  self.input = TextBox(self, "", "Answer")
  self.input.textview.assistant_prompt_view = parent
  self.input.textview.request_panel = self
  self.error_label = Label(self, "")
  self.error_label.foreground_color = style.syntax and style.syntax.keyword or style.accent
  self.submit_button = Button(self, "Submit")
  self.submit_button:set_icon(">")
  self.close_button = Button(self, "")
  self.close_button:set_icon("C")
  self.close_button:set_tooltip("Dismiss request")
  self.submit_button.on_click = function() self:submit() end
  self.close_button.on_click = function() self:dismiss() end
  self.list.on_row_click = function(_, index)
    self:select(index)
    core.set_active_view(self)
  end
  self:hide()
end

---Show a request without invoking its submission callback.
---@param title string
---@param options table Choices, validation, body, and submit/cancel callbacks
function RequestPanel:enter(title, options)
  for _, checkbox in ipairs(self.checkboxes) do checkbox:destroy() end
  self.checkboxes = {}
  self.options = options
  self.title:set_label(title)
  self.body:set_label(options.body or "")
  self.error_label:set_label("")
  self.input:set_text("")
  self.input:set_password_mode(options.secret == true)
  self.choices = options.suggest and options.suggest("") or {}
  for _, item in ipairs(options.checkboxes or {}) do
    local checkbox = CheckBox(self, item.label)
    checkbox.value = item.value
    checkbox.request_panel = self
    checkbox.assistant_prompt_view = self.assistant_prompt_view
    checkbox:set_checked(item.checked == true)
    self.checkboxes[#self.checkboxes + 1] = checkbox
  end
  self.list:clear()
  for _, choice in ipairs(self.choices) do self.list:add_row({ style.text, choice.text }, choice) end
  self.allow_text = options.allow_text == true or #self.choices == 0
  if self.allow_text then self.input:show() else self.input:hide() end
  if #self.choices > 0 then self.list:show() else self.list:hide() end
  self:select(#self.choices > 0 and 1 or nil)
  if options.default_text ~= nil and self.allow_text then
    self.input:set_text(tostring(options.default_text))
    if options.default_text ~= "" then self.list:set_selected(nil) end
  end
  if options.default_value ~= nil then
    for index, choice in ipairs(self.choices) do
      if choice.value == options.default_value then self:select(index); break end
    end
  end
  self.scroll.y, self.scroll.to.y = 0, 0
  self:show()
  self:focus()
  self:schedule_update()
end

---Select an option; approval still requires Submit.
---@param index integer|nil
function RequestPanel:select(index)
  if index then self.input:set_text("") end
  self.list:set_selected(index)
  local choice = index and self.choices[index]
  self.description:set_label(choice and choice.info or "")
  local row = index and self.list.rows[index]
  if row then
    local top = self.list.scroll.to.y
    local bottom = row.y + row.h - self.list.size.y
    self.list.scroll.to.y = math.max(0, row.y < top and row.y or math.max(top, bottom))
    self.list.scroll.y = self.list.scroll.to.y
    self.list:set_visible_rows()
  end
  self:schedule_update()
end

function RequestPanel:focus()
  if self.allow_text and (#self.choices == 0 or self.options.focus_text) then
    self:swap_active_child(self.input)
  else
    core.set_active_view(self)
  end
end

function RequestPanel:dismiss()
  self:hide()
  if self.options and self.options.cancel then self.options.cancel(true) end
  core.set_active_view(self.assistant_prompt_view.prompt)
end

function RequestPanel:move_selection(delta)
  if core.active_view ~= self and core.active_view ~= self.input.textview and #self.checkboxes > 0 then
    self:toggle_input(delta)
    return
  end
  if #self.choices == 0 then return end
  local index = math.max(1, math.min(#self.choices, (self.list:get_selected() or 1) + delta))
  self:select(index)
  core.set_active_view(self)
end

function RequestPanel:toggle_input(direction)
  if #self.checkboxes > 0 then
    local index = 0
    for i, checkbox in ipairs(self.checkboxes) do if core.active_view == checkbox then index = i end end
    index = (index + (direction or 1)) % (#self.checkboxes + 1)
    core.set_active_view(index == 0 and self or self.checkboxes[index])
    return
  end
  if not self.allow_text then
    if #self.choices > 0 then
      self:select(((self.list:get_selected() or 1) - 1 + (direction or 1)) % #self.choices + 1)
    end
    return
  end
  if core.active_view == self.input.textview and #self.choices > 0 then
    core.set_active_view(self)
  else
    self:swap_active_child(self.input)
  end
end

function RequestPanel:on_text_input(text)
  if not self.allow_text then return end
  self:swap_active_child(self.input)
  self.input.textview:on_text_input(text)
end

---Validate and submit the current choice or free-form answer.
---@return boolean submitted
function RequestPanel:submit()
  if not self:is_visible() or not self.options then return false end
  local text = self.allow_text and self.input:get_text():match("^%s*(.-)%s*$") or ""
  local choice = text == "" and self.choices[self.list:get_selected() or 0] or nil
  local selected = {}
  for _, checkbox in ipairs(self.checkboxes) do
    if checkbox:is_checked() then selected[#selected + 1] = checkbox.value end
  end
  if choice then text = choice.text end
  if self.options.validate and not self.options.validate(text, choice, selected) then
    self.error_label:set_label("Choose an option or enter an answer.")
    self:schedule_update()
    return false
  end
  local callback = self.options.submit
  self:hide()
  core.set_active_view(self.assistant_prompt_view.prompt)
  callback(text, choice, selected)
  return true
end

---Invalidate callbacks when a turn is cancelled or a request is resolved elsewhere.
function RequestPanel:clear()
  self.options = nil
  self:hide()
  if core.active_view == self or core.active_view == self.input.textview
    or core.active_view and core.active_view.request_panel == self then
    core.set_active_view(self.assistant_prompt_view.prompt)
  end
end

function RequestPanel:get_scrollable_size()
  return math.max(self.size.y, self.content_height or 0)
end

function RequestPanel:preferred_height()
  self:layout()
  return self.content_height
end

function RequestPanel:layout()
  local p, width = style.padding.x, math.max(20, self.size.x - style.padding.x * 2)
  local y, gap = style.padding.y, style.padding.y / 2
  self.title:set_position(p, y)
  self.title:set_size(math.max(10, width - self.close_button:get_width() - p))
  self.close_button:set_position(self.size.x - p - self.close_button:get_width(), y)
  y = y + math.max(self.title:get_height(), self.close_button:get_height()) + gap
  if (self.body.original_label or "") ~= "" then
    self.body:show()
    self.body:set_position(p, y)
    self.body:set_size(width)
    self.body:wrap_text()
    local _, height = self.body:get_content_size()
    self.body:set_size(nil, math.min(height, 80 * SCALE))
    y = y + self.body:get_height() + gap
  else self.body:hide() end
  for _, checkbox in ipairs(self.checkboxes) do
    checkbox:set_position(p, y)
    if checkbox.set_wrap_width then checkbox:set_wrap_width(width) else checkbox:set_size(width) end
    y = y + checkbox:get_height() + gap
  end
  if self.list:is_visible() then
    self.list:set_position(p, y)
    local row = self.list.rows[math.min(3, #self.choices)]
    self.list:set_size(width, row.y + row.h + 2 * SCALE)
    y = y + self.list:get_height() + gap
  end
  if (self.description.original_label or "") ~= "" then
    self.description:show()
    self.description:set_position(p, y)
    self.description:set_size(width)
    self.description:wrap_text()
    local _, height = self.description:get_content_size()
    self.description:set_size(nil, math.min(height, 48 * SCALE))
    y = y + self.description:get_height() + gap
  else self.description:hide() end
  if self.input:is_visible() then
    self.input:set_position(p, y)
    self.input:set_size(width)
    y = y + self.input:get_height() + gap
  end
  self.error_label:set_position(p, y)
  self.error_label:set_size(width)
  if self.error_label.label ~= "" then y = y + self.error_label:get_height() + gap end
  self.submit_button:set_position(p, y)
  self.content_height = y + self.submit_button:get_height() + style.padding.y
end

function RequestPanel:update()
  if not self:is_visible() then return false end
  self:layout()
  return RequestPanel.super.update(self)
end

command.add(function()
  local view = core.active_view
  local panel = view and view.request_panel
  return panel and panel:is_visible() and (view == panel or view == panel.input.textview
    or view.is and view:is(CheckBox)), panel
end, {
  ["assistant-request:previous"] = function(panel) panel:move_selection(-1) end,
  ["assistant-request:next"] = function(panel) panel:move_selection(1) end,
  ["assistant-request:submit"] = function(panel) panel:submit() end,
  ["assistant-request:dismiss"] = function(panel) panel:dismiss() end,
  ["assistant-request:toggle-input"] = function(panel) panel:toggle_input() end,
  ["assistant-request:previous-input"] = function(panel) panel:toggle_input(-1) end
})

command.add(function()
  local view = core.active_view
  return view and view.is and view:is(CheckBox) and view.request_panel and view.request_panel:is_visible(), view
end, {
  ["assistant-request:toggle-check"] = function(checkbox) checkbox:set_checked(not checkbox:is_checked()) end
})

command.add(function()
  local panel = core.active_view
  return panel and panel.is and panel:is(RequestPanel) and panel:is_visible(), panel
end, {
  ["assistant-request:first"] = function(panel) panel:select(#panel.choices > 0 and 1 or nil) end,
  ["assistant-request:last"] = function(panel) panel:select(#panel.choices > 0 and #panel.choices or nil) end
})

keymap.add {
  ["space"] = "assistant-request:toggle-check",
  ["up"] = "assistant-request:previous",
  ["down"] = "assistant-request:next",
  ["return"] = "assistant-request:submit",
  ["enter"] = "assistant-request:submit",
  ["escape"] = "assistant-request:dismiss",
  ["tab"] = "assistant-request:toggle-input",
  ["shift+tab"] = "assistant-request:previous-input",
  ["home"] = "assistant-request:first",
  ["end"] = "assistant-request:last"
}

return RequestPanel
