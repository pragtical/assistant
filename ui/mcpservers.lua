local core = require "core"
local command = require "core.command"
local keymap = require "core.keymap"
local config = require "core.config"
local Doc = require "core.doc"
local DocView = require "core.docview"
local style = require "core.style"
local Widget = require "widget"
local Label = require "widget.label"
local ListBox = require "widget.listbox"
local Button = require "widget.button"
local MessageBox = require "widget.messagebox"
local ServerDialog = require "plugins.assistant.ui.mcpserverdialog"
local settings = require "plugins.assistant.mcp.config"
local Client = require "plugins.assistant.mcp.client"
local catalog = require "plugins.assistant.mcp.catalog"

local Servers = Widget:extend()

local function contains(view, x, y)
  return x >= view.position.x and y >= view.position.y
    and x < view.position.x + view.size.x and y < view.position.y + view.size.y
end

function Servers:new(project)
  Servers.super.new(self, nil, false)
  self.project = project or core.root_project() and core.root_project().path
  self.name = "Assistant MCP Servers"
  self.mcpservers = self
  self.border.width = 0
  self.scrollable = true
  self.heading = Label(self, "MCP Servers")
  self.list = ListBox(self)
  self.list.mcpservers = self
  for _, name in ipairs({ "Server", "Scope", "Transport", "Enabled" }) do self.list:add_column(name) end
  self.status = Label(self, "", true)
  self.buttons = {}
  local function button(text, icon, action)
    local value = Button(self, text); value:set_icon(icon); value.on_click = action
    self.buttons[#self.buttons + 1] = value
  end
  button("Add", "+", function() self:edit() end)
  button("Edit", "<", function() local entry = self:selected(); if entry then self:edit(entry) end end)
  button("Enable / Disable", ">", function() self:toggle() end)
  button("Test Connection", "?", function() self:test_connection() end)
  button("Remove", "C", function() self:remove() end)
  self.import_label = Label(self, "Paste MCP Configuration (JSON)")
  self.import_container = Widget(self)
  self.import_doc = Doc("file.json", nil, true)
  self.import_text = DocView(self.import_doc)
  self.import_text.parent = self.import_container
  self.import_text.disable_save = true
  self.import_text.get_name = function() return self:get_name() end
  self.import_button = Button(self, "Review Import")
  self.import_button:set_icon(">")
  self.import_button.on_click = function() self:import() end
  self:refresh()
  self:show()
end

function Servers:get_name() return self.name end

function Servers:refresh()
  local entries, errors = settings.load(self.project)
  self.list:clear()
  local names = {}
  for name in pairs(entries) do names[#names + 1] = name end
  table.sort(names)
  for _, name in ipairs(names) do
    local entry = entries[name]
    self.list:add_row({ style.text, name, ListBox.COLEND, entry.scope, ListBox.COLEND,
      entry.spec.transport, ListBox.COLEND, entry.spec.enabled == false and "No" or "Yes" }, entry)
  end
  if #names > 0 then self.list:set_selected(1) end
  self.status:set_label(table.concat(errors, "\n"))
end

function Servers:selected()
  local row = self.list:get_selected()
  return row and self.list:get_row_data(row)
end

function Servers:edit(entry)
  if entry and entry.scope == "settings" then self.status:set_label("This server is managed by your Lua settings."); return end
  self.dialog = ServerDialog(self.project, entry, function() self:refresh() end)
  self.dialog:show()
end

function Servers:toggle()
  local entry = self:selected()
  if not entry or entry.scope == "settings" then return end
  entry.spec.enabled = entry.spec.enabled == false
  local ok, err = settings.save(entry.id, entry.spec, entry.scope == "project" and self.project or nil)
  if ok then self:refresh() else self.status:set_label(tostring(err)) end
end

function Servers:remove()
  local entry = self:selected()
  if not entry or entry.scope == "settings" then return end
  MessageBox.warning("Remove MCP Server", "Remove " .. entry.id .. "?", function(_, option)
    if option ~= 1 or self.closed then return end
    local ok, err = settings.save(entry.id, nil, entry.scope == "project" and self.project or nil)
    if ok then self:refresh() else self.status:set_label(tostring(err)) end
  end)
end

function Servers:test_connection()
  local entry = self:selected()
  if not entry or self.testing then return end
  MessageBox.warning("Test MCP Connection", "Connect to " .. entry.id .. "? Local servers run with your account access. No tools will be executed.", function(_, option)
    if option ~= 1 or self.closed or self.testing then return end
    self.testing = true
    self.status:set_label("Connecting to " .. entry.id .. "...")
    core.add_thread(function()
      local options, problem = settings.resolve(entry.spec, self.project)
      local client, err
      if options then
        options.server_id = entry.id
        client, err = Client.new(options)
      end
      self.test_client = client
      local count
      if client then
        local connected, failure = client:connect(function() return self.closed end)
        if connected then
          local tools, list_error = catalog.list(client, "tools/list", "tools", function() return self.closed end)
          if tools then count = #tools else err = list_error end
        else err = failure end
        client:close()
      end
      self.test_client, self.testing = nil, false
      if not self.closed then self.status:set_label(count and ("Connected: " .. count .. " tools") or tostring(problem or err)) end
    end)
  end)
end

function Servers:import()
  local definitions, err = settings.import(self.import_doc:get_text(1, 1, math.huge, math.huge))
  if not definitions then self.status:set_label(tostring(err)); return end
  local names = {}
  for id in pairs(definitions) do names[#names + 1] = id end
  table.sort(names)
  MessageBox.warning("Import MCP Servers", "Save these user-level servers without launching them?\n" .. table.concat(names, ", "), function(_, option)
    if option ~= 1 or self.closed then return end
    local existing = settings.load(self.project)
    for _, id in ipairs(names) do
      if existing[id] then self.status:set_label("Import conflicts with existing server: " .. id); return end
    end
    for _, id in ipairs(names) do
      local ok, problem = settings.save(id, definitions[id])
      if not ok then self.status:set_label(tostring(problem)); return end
    end
    self:refresh()
  end)
end

function Servers:update()
  local p, gap, width = style.padding.x, style.padding.y, math.max(120, self.size.x - style.padding.x * 2)
  self.heading:set_position(p, gap)
  self.list:set_position(p, self.heading:get_bottom() + gap)
  self.list:set_size(width, math.max(140, math.min(320 * SCALE, self.size.y * 0.45)))
  local x, y = p, self.list:get_bottom() + gap
  for _, button in ipairs(self.buttons) do
    if x + button:get_width() > width then x, y = p, y + button:get_height() + gap end
    button:set_position(x, y); x = button:get_right() + gap
  end
  self.status:set_position(p, y + self.buttons[1]:get_height() + gap)
  self.status:set_size(width); self.status:wrap_text()
  self.import_label:set_position(p, self.status:get_bottom() + gap)
  self.import_container:set_position(p, self.import_label:get_bottom() + gap / 2)
  self.import_container:set_size(width, 200 * SCALE)
  self.import_button:set_position(p, self.import_container:get_bottom() + gap)
  if not Servers.super.update(self) then return false end
  local container = self.import_container
  self.import_text.position.x = container.position.x + container.border.width
  self.import_text.position.y = container.position.y + container.border.width
  self.import_text.size.x = container.size.x
  self.import_text.size.y = container.size.y
  self.import_text:update()
  return true
end

function Servers:draw()
  if Servers.super.draw(self) then
    core.push_clip_rect(self.position.x, self.position.y, self.size.x, self.size.y)
    self.import_text:draw()
    core.pop_clip_rect()
  end
end

function Servers:on_mouse_pressed(button, x, y, clicks)
  if contains(self.import_text, x, y) and contains(self, x, y) then
    self.focused_child = self.import_text
    core.set_active_view(self.import_text)
    self.import_text:on_mouse_pressed(button, x, y, clicks)
    return true
  end
  self.focused_child = nil
  return Servers.super.on_mouse_pressed(self, button, x, y, clicks)
end

function Servers:on_text_input(text)
  if self.focused_child == self.import_text then
    self.import_text:on_text_input(text)
    return true
  end
  return Servers.super.on_text_input(self, text)
end

function Servers:on_ime_text_editing(...)
  if self.focused_child == self.import_text then return self.import_text:on_ime_text_editing(...) end
  return Servers.super.on_ime_text_editing(self, ...)
end

function Servers:on_mouse_released(...)
  Servers.super.on_mouse_released(self, ...)
  self.import_text:on_mouse_released(...)
end

function Servers:on_mouse_moved(x, y, dx, dy)
  local handled = Servers.super.on_mouse_moved(self, x, y, dx, dy)
  local editor = self.import_text
  if contains(editor, x, y) or editor.mouse_selecting or editor:scrollbar_dragging() then
    editor:on_mouse_moved(x, y, dx, dy)
    self.cursor = editor.cursor
    return true
  end
  editor:on_mouse_left()
  self.cursor = "arrow"
  return handled
end

function Servers:on_mouse_left()
  Servers.super.on_mouse_left(self)
  self.import_text:on_mouse_left()
  self.cursor = "arrow"
end

function Servers:on_mouse_wheel(y, x)
  local mouse = core.root_view.mouse
  if contains(self.import_text, mouse.x, mouse.y) and contains(self, mouse.x, mouse.y) then
    if keymap.modkeys[PLATFORM == "Mac OS X" and "cmd" or "ctrl"] then return false end
    if keymap.modkeys.shift then x, y = y, 0 end
    self.import_text.scroll.to.y = self.import_text.scroll.to.y - (y or 0) * config.mouse_wheel_scroll
    self.import_text.scroll.to.x = self.import_text.scroll.to.x - (x or 0) * config.mouse_wheel_scroll
    return true
  end
  return Servers.super.on_mouse_wheel(self, y, x)
end

function Servers:on_scale_change(...)
  Servers.super.on_scale_change(self, ...)
  self.import_text:on_scale_change(...)
end

function Servers:on_touch_moved(x, y, ...)
  if contains(self.import_text, x, y) and contains(self, x, y) then
    return self.import_text:on_touch_moved(x, y, ...)
  end
  return Servers.super.on_touch_moved(self, x, y, ...)
end

function Servers:try_close(close)
  if self.closed then close(); return end
  self.closed = true
  if self.test_client then self.test_client:close() end
  if self.dialog then self.dialog:on_close(); self.dialog = nil end
  self.import_doc:on_close()
  Servers.super.try_close(self, close)
end

command.add(function()
  local view = core.active_view
  return view and view.mcpservers and not view.mcpservers.closed, view and view.mcpservers
end, {
  ["assistant-mcp:previous"] = function(view) view.list:set_selected(math.max(1, (view.list:get_selected() or 1) - 1)) end,
  ["assistant-mcp:next"] = function(view) view.list:set_selected(math.min(#view.list.rows, (view.list:get_selected() or 0) + 1)) end,
  ["assistant-mcp:edit"] = function(view) local entry = view:selected(); if entry then view:edit(entry) end end,
  ["assistant-mcp:add"] = function(view) view:edit() end,
  ["assistant-mcp:remove"] = function(view) view:remove() end,
  ["assistant-mcp:test"] = function(view) view:test_connection() end
})
keymap.add { ["up"] = "assistant-mcp:previous", ["down"] = "assistant-mcp:next",
  ["return"] = "assistant-mcp:edit", ["enter"] = "assistant-mcp:edit",
  ["ctrl+n"] = "assistant-mcp:add", ["delete"] = "assistant-mcp:remove", ["ctrl+r"] = "assistant-mcp:test" }

return Servers
