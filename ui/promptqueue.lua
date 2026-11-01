local core = require "core"
local common = require "core.common"
local style = require "core.style"
local Widget = require "widget"
local Label = require "widget.label"
local ListBox = require "widget.listbox"
local Button = require "widget.button"
local CheckBox = require "widget.checkbox"

---@class assistant.ui.PromptQueue : widget
local PromptQueue = Widget:extend()

function PromptQueue:new(parent)
  PromptQueue.super.new(self, parent)
  self.border.width = 0
  self.title = Label(self, "Queued prompts")
  self.list = ListBox(self)
  self.list.border.width = 0
  self.list.on_row_click = function(_, index)
    self.list:set_selected(index)
    self.list:set_tooltip(parent.prompt_queue[index])
    core.set_active_view(parent.prompt)
  end
  self.toggle = CheckBox(self, "Pause")
  self.toggle.on_checked = function() parent:toggle_prompt_queue() end
  self.edit = Button(self, "")
  self.edit:set_icon("<")
  self.edit:set_tooltip("Restore selected prompt for editing")
  self.edit.on_click = function() parent:edit_queued_prompt(self.list:get_selected()) end
  self.remove = Button(self, "")
  self.remove:set_icon("C")
  self.remove:set_tooltip("Remove selected queued prompt")
  self.remove.on_click = function() parent:remove_queued_prompt(self.list:get_selected()) end
  self:hide()
end

function PromptQueue:refresh()
  local parent = self.parent
  if #parent.prompt_queue == 0 then self:hide(); return end
  self:show()
  self.title:set_label(parent.prompt_queue_paused and "Queued prompts (paused)" or "Queued prompts")
  self.toggle:set_checked(parent.prompt_queue_paused)
  self.toggle:set_tooltip(parent.prompt_queue_paused and "Resume queued prompts" or "Pause queued prompts")
  if self.revision == parent.prompt_queue_revision then return end
  self.revision = parent.prompt_queue_revision
  local selected = self.list:get_selected() or 1
  self.list:clear()
  for index, text in ipairs(parent.prompt_queue) do
    local preview = text:gsub("%s+", " ")
    if #preview > 240 then
      local last = 240
      while common.is_utf8_cont(preview, last + 1) do last = last - 1 end
      preview = preview:sub(1, last) .. "..."
    end
    self.list:add_row({ style.text, string.format("%d. %s", index, preview) })
  end
  self.list:set_selected(math.min(selected, #parent.prompt_queue))
  self.list:set_tooltip(parent.prompt_queue[self.list:get_selected()])
end

function PromptQueue:preferred_height()
  local row = self.list.rows[math.min(3, #self.parent.prompt_queue)]
  return math.max(self.title:get_height(), self.toggle:get_height(), self.edit:get_height())
    + (row and row.y + row.h or 0) + style.padding.y * 3
end

function PromptQueue:update()
  if not self:is_visible() then return false end
  local p = style.padding.x
  local header_height = math.max(self.title:get_height(), self.toggle:get_height(), self.edit:get_height())
  self.title:set_position(p, style.padding.y + (header_height - self.title:get_height()) / 2)
  local right = self.size.x - p
  for _, button in ipairs({ self.remove, self.edit, self.toggle }) do
    right = right - button:get_width()
    button:set_position(right, style.padding.y + (header_height - button:get_height()) / 2)
    right = right - p / 2
  end
  self.title:set_size(math.max(0, right - p))
  local y = style.padding.y * 2 + header_height
  self.list:set_position(p, y)
  self.list:set_size(math.max(20, self.size.x - p * 2), math.max(0, self.size.y - y - style.padding.y))
  return PromptQueue.super.update(self)
end

return PromptQueue
