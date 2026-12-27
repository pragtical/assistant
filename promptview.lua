local core = require "core"
local command = require "core.command"
local config = require "core.config"
local ContextMenu = require "core.contextmenu"
local keymap = require "core.keymap"
local style = require "core.style"
local Widget = require "widget"
local Button = require "widget.button"
local Label = require "widget.label"
local Line = require "widget.line"
local MessageBox = require "widget.messagebox"
local SelectBox = require "widget.selectbox"
local Doc = require "core.doc"
local DocView = require "core.docview"
local MarkdownView = require "core.markdownview"
local Conversation = require "plugins.assistant.conversation"
local Backend = require "plugins.assistant.backend"
local tools = require "plugins.assistant.tools"
local process_tools = require "plugins.assistant.tool.process"
local agent_config = require "plugins.assistant.agent_config"
local ModelDialog = require "plugins.assistant.ui.modeldialog"
local RequestPanel = require "plugins.assistant.ui.requestpanel"
local PromptQueue = require "plugins.assistant.ui.promptqueue"
local Ollama = require "plugins.assistant.agent.ollama"
local HttpBackend = rawget(_G, "net") and require "plugins.assistant.backend.http" or nil
local permission = require "plugins.assistant.permission"
local mcp_config = require "plugins.assistant.mcp.config"
local compaction = require "plugins.assistant.backend.compaction"

local ok_linewrapping, LineWrapping = pcall(require, "plugins.linewrapping")
if not ok_linewrapping then LineWrapping = nil end

---Main assistant conversation UI.
---
---`PromptView` embeds a rendered transcript, raw transcript view, prompt
---editor, toolbar controls, backend turn dispatch, and pending approval/input
---dialogs.
---@class assistant.PromptView : widget
---@field agent assistant.Agent
---@field backend assistant.Backend
---@field conversation assistant.Conversation
---@field prompt_doc core.doc
---@field prompt_view core.docview
---@field transcript_view core.markdownview
---@field raw_transcript_view core.docview
---@field pending_tool_call_request table|nil
---@field pending_user_input_request table|nil
---@field pending_approval_request table|nil
local PromptView = Widget:extend()

local STREAMING_TRANSCRIPT_REFRESH_INTERVAL = 0.05
local SCROLL_BOTTOM_TOLERANCE = 2
local registered_agent_classes = {}
local registered_backend_classes = {}

PromptView.context = "session"
PromptView.transcript_menu = ContextMenu()
PromptView.raw_transcript_menu = ContextMenu()

---Register an agent class available to restored prompt views.
---@param name string
---@param agent assistant.AgentClass
function PromptView.register_agent(name, agent)
  registered_agent_classes[name] = agent
end

---Remove a registered prompt-view agent class.
---@param name string
function PromptView.unregister_agent(name)
  registered_agent_classes[name] = nil
end

---Register a backend class available to restored prompt views.
---@param name string
---@param backend assistant.BackendClass
function PromptView.register_backend(name, backend)
  registered_backend_classes[name] = backend
end

---Remove a registered prompt-view backend class.
---@param name string
function PromptView.unregister_backend(name)
  registered_backend_classes[name] = nil
end

---Return the text.
local function get_text(doc)
  local text = doc:get_text(1, 1, math.huge, math.huge):gsub("%s+$", "")
  return text
end

---Set the doc text.
local function set_doc_text(doc, text)
  text = text or ""
  local line, col = #doc.lines, #doc.lines[#doc.lines]
  if line > 1 or col > 1 then
    doc:remove(1, 1, line, col)
  end
  if text ~= "" then
    doc:insert(1, 1, text)
  end
  doc:reset_syntax()
  doc:set_selection(#doc.lines, #doc.lines[#doc.lines])
  doc:clear_undo_redo()
  doc:clean()
end

---Handle contains.
local function contains(view, x, y)
  return x >= view.position.x
    and y >= view.position.y
    and x <= view.position.x + view.size.x
    and y <= view.position.y + view.size.y
end

local docview_get_scrollable_size = DocView.get_scrollable_size

---Prevent an embedded DocView from inheriting global scroll-past-end behavior.
---@param view core.docview
local function disable_child_scroll_past_end(view)
  function view:get_scrollable_size()
    local size = docview_get_scrollable_size(self)
    if config.scroll_past_end then
      local _, _, _, h_scroll = self.h_scrollbar:get_track_rect()
      local extra = self.size.y - self:get_line_height() - style.padding.y * 2 - h_scroll
      size = size - math.max(0, extra)
    end
    return size
  end
end

---Update raw transcript line wrapping when the plugin is available.
---@param view assistant.PromptView
local function update_raw_transcript_wrapping(view)
  if not LineWrapping or not view.raw_transcript then return end
  local conf = config.plugins.assistant or {}
  if not conf.raw_markdown_line_wrapping then
    view.raw_transcript.wrapping_enabled = false
    LineWrapping.reconstruct_breaks(view.raw_transcript, view.raw_transcript:get_font(), math.huge)
    return
  end
  view.raw_transcript.wrapping_enabled = true
  view.raw_transcript.scroll.to.x = 0
  view.raw_transcript.scroll.x = 0
  if view.raw_transcript.size.x > 0 then
    LineWrapping.update_docview_breaks(view.raw_transcript)
  end
end

---Handle view is at bottom.
local function view_is_at_bottom(view)
  local max_scroll = math.max(0, view:get_scrollable_size() - view.size.y)
  local y = view.scroll.to.y or view.scroll.y or 0
  return max_scroll <= 0 or y >= max_scroll - SCROLL_BOTTOM_TOLERANCE
end

---Handle scroll view to bottom.
local function scroll_view_to_bottom(view)
  if view.ensure_layout then view:ensure_layout() end
  local max_scroll = math.max(0, view:get_scrollable_size() - view.size.y)
  view.scroll.to.y = max_scroll
  view.scroll.y = max_scroll
  return max_scroll
end

local function current_scroll_y(view)
  return view.scroll.to.y or view.scroll.y or 0
end

local function has_transient_stale_layout(view)
  return view
    and (
      view.partial_commit_stale_frame == core.frame_start
      or view.append_stale_frame == core.frame_start
    )
end

local function scroll_max(view)
  return math.max(0, view:get_scrollable_size() - view.size.y)
end

local function scroll_target_is_at_bottom(view)
  local max_scroll = scroll_max(view)
  local y = view.scroll.to.y or view.scroll.y or 0
  return max_scroll <= 0 or y >= max_scroll - SCROLL_BOTTOM_TOLERANCE
end

local function restore_scroll_position(view, y)
  if not (view and y) then return end
  view.scroll.y = y
  view.scroll.to.y = y
end

local function find_message_index(messages, target)
  if not (target and messages) then return nil end
  for index = #messages, 1, -1 do
    if messages[index] == target then return index end
  end
  return nil
end

---Return whether streamed output should keep following the bottom.
function PromptView:should_follow_streaming_transcript()
  local at_bottom = view_is_at_bottom(self.transcript)
  if self.streaming_transcript_manual_scroll then
    return false
  end
  if self.streaming_transcript_follow_bottom == nil then
    self.streaming_transcript_follow_bottom = at_bottom
  elseif self.streaming_transcript_follow_bottom
    and self.streaming_transcript_last_scroll_y
    and current_scroll_y(self.transcript) < self.streaming_transcript_last_scroll_y - 2
  then
    self.streaming_transcript_follow_bottom = false
  elseif not self.streaming_transcript_follow_bottom and at_bottom then
    self.streaming_transcript_follow_bottom = true
  end
  return self.streaming_transcript_follow_bottom
end

---Scroll the streamed transcript to bottom and remember the automatic position.
---@param already_deferred? boolean
function PromptView:scroll_streaming_transcript_to_bottom(already_deferred)
  local transcript = self.transcript
  if has_transient_stale_layout(transcript) and not already_deferred then
    local generation = self.submit_generation
    core.add_thread(function()
      coroutine.yield(0)
      if self.transcript == transcript
        and self.submit_generation == generation
        and self.streaming_transcript_follow_bottom ~= false
        and not self.streaming_transcript_manual_scroll
      then
        self:scroll_streaming_transcript_to_bottom(true)
      end
    end)
    return
  end
  self.streaming_transcript_last_scroll_y = scroll_view_to_bottom(self.transcript)
  self.last_auto_transcript_scroll_target = self.streaming_transcript_last_scroll_y
  self.last_auto_transcript_scroll_max = self.streaming_transcript_last_scroll_y
end

---Scroll the transcript after any pending parse/layout work settles.
function PromptView:scroll_streaming_transcript_to_bottom_when_ready()
  local transcript = self.transcript
  if not transcript then return end

  local generation = self.submit_generation
  local deferred_for_stale_layout = false
  local function still_current()
    return self.transcript == transcript and self.submit_generation == generation
  end

  local function scroll_when_ready()
    if not still_current() then return end
    if transcript.parsing and transcript.when_ready then
      transcript:when_ready(scroll_when_ready)
      return
    end
    if transcript.layouting and transcript.when_ready then
      transcript:when_ready(scroll_when_ready)
      return
    end
    if transcript.ensure_layout then
      transcript:ensure_layout()
    end
    if has_transient_stale_layout(transcript) then
      if not deferred_for_stale_layout then
        deferred_for_stale_layout = true
        core.add_thread(function()
          coroutine.yield(0)
          scroll_when_ready()
        end)
        return
      end
    end
    if transcript.layouting and transcript.when_ready then
      transcript:when_ready(scroll_when_ready)
      return
    end
    if still_current() then
      if self.streaming_transcript_follow_bottom == false then
        return
      end
      if self.streaming_transcript_manual_scroll then return end
      self:scroll_streaming_transcript_to_bottom()
    end
  end

  if transcript.when_ready then
    scroll_when_ready()
  else
    if self.transcript == transcript and self.submit_generation == generation then
      if self.streaming_transcript_follow_bottom == false then return end
      if self.streaming_transcript_manual_scroll then return end
      self:scroll_streaming_transcript_to_bottom()
    end
  end
end

---Run a rendered transcript mutation while preserving the user's scroll intent.
---
---The rule is intentionally simple:
---* If the transcript was at bottom before rendering, keep following bottom.
---* If it was not at bottom, restore the same scroll position after rendering.
---@param callback function
---@param options? table
---@return boolean was_at_bottom
function PromptView:with_transcript_scroll_policy(callback, options)
  local transcript = self.transcript
  if self.transcript_mode ~= "rendered" or not transcript then
    return false, callback()
  end

  options = options or {}
  local max_scroll = scroll_max(transcript)
  local current_y = current_scroll_y(transcript)
  local at_bottom = max_scroll <= 0 or current_y >= max_scroll - SCROLL_BOTTOM_TOLERANCE
  local last_max = self.last_auto_transcript_scroll_max
  local max_changed = last_max and math.abs(max_scroll - last_max) > SCROLL_BOTTOM_TOLERANCE
  if not at_bottom
    and self.streaming_transcript_follow_bottom == true
    and not self.streaming_transcript_manual_scroll
    and self.streaming_transcript_last_scroll_y
    and current_y < self.streaming_transcript_last_scroll_y - SCROLL_BOTTOM_TOLERANCE
    and not max_changed
  then
    self.streaming_transcript_follow_bottom = false
    self.streaming_transcript_manual_scroll = true
  end
  local was_at_bottom = at_bottom
    or (
      self.streaming_transcript_follow_bottom == true
      and not self.streaming_transcript_manual_scroll
    )
  local preserved_scroll_y = was_at_bottom and nil or current_y
  local result = callback()

  if was_at_bottom then
    self.streaming_transcript_follow_bottom = true
    self.streaming_transcript_manual_scroll = nil
    if options.scroll ~= false then
      self:scroll_streaming_transcript_to_bottom_when_ready()
    end
  else
    self.streaming_transcript_follow_bottom = false
    restore_scroll_position(transcript, preserved_scroll_y)
  end

  return was_at_bottom, result
end

---Return whether the rendered transcript is manually scrolled away from bottom.
---@return boolean
function PromptView:is_transcript_manually_scrolled()
  return self.transcript_mode == "rendered"
    and self.transcript ~= nil
    and self.streaming_transcript_manual_scroll == true
    and not view_is_at_bottom(self.transcript)
end

---Apply a deferred full transcript update once the user returns to the bottom.
function PromptView:flush_deferred_transcript_update()
  if not self.deferred_transcript_update then return end
  if self.streaming_transcript_manual_scroll then return end
  if self.transcript and not view_is_at_bottom(self.transcript) then return end
  self.deferred_transcript_update = nil
  self.transcript_snapshot = nil
  self.force_transcript_set = true
  self.pending_transcript_snapshot = nil
  self:refresh()
end

---Keep the viewport at the end while follow mode is active.
function PromptView:update_transcript_follow_state()
  local transcript = self.transcript
  if self.transcript_mode ~= "rendered" or not transcript then return end
  local max_scroll = math.max(0, transcript:get_scrollable_size() - transcript.size.y)
  local target = current_scroll_y(transcript)
  if self.streaming_transcript_follow_bottom == true
    and not self.streaming_transcript_manual_scroll
    and not self.deferred_transcript_update
  then
    local last_target = self.last_auto_transcript_scroll_target
    local last_max = self.last_auto_transcript_scroll_max
    local max_changed = last_max and math.abs(max_scroll - last_max) > SCROLL_BOTTOM_TOLERANCE
    if last_target
      and target < last_target - SCROLL_BOTTOM_TOLERANCE
      and target < max_scroll - SCROLL_BOTTOM_TOLERANCE
      and not max_changed
    then
      self.streaming_transcript_follow_bottom = false
      self.streaming_transcript_manual_scroll = true
    else
      transcript.scroll.to.y = max_scroll
      transcript.scroll.y = max_scroll
      self.streaming_transcript_last_scroll_y = max_scroll
    end
  end
  self.last_auto_transcript_scroll_target = current_scroll_y(transcript)
  self.last_auto_transcript_scroll_max = max_scroll
end

---Handle widget width.
local function widget_width(widget)
  return widget:get_size().x + widget.border.width * 2
end

---Handle widget height.
local function widget_height(widget)
  return widget:get_size().y + widget.border.width * 2
end

---Handle configure icon button.
local function configure_icon_button(button, icon)
  button:set_icon(icon)
  button.padding.x = button.padding.x / 2
  button.padding.y = button.padding.y / 5
end

---Handle mode id.
local function mode_id(mode)
  return type(mode) == "table" and (mode.id or mode.name or mode.mode) or mode
end

---Normalize normalized mode id.
local function normalized_mode_id(mode)
  mode = tostring(mode or ""):lower()
  if mode == "implementation" then return "default" end
  return mode
end

---Handle mode matches.
local function mode_matches(row_data, selected)
  return row_data == selected
    or normalized_mode_id(row_data) == normalized_mode_id(selected)
end

---Handle mode label.
local function mode_label(mode)
  if type(mode) == "table" then
    return mode.label or mode.displayName or mode.title or mode.name or mode.id or ""
  end
  return tostring(mode or "")
end

---Return whether only the zoom modifier is pressed.
local function zoom_modifier_pressed()
  local ctrl_key = PLATFORM == "Mac OS X" and "cmd" or "ctrl"
  if not keymap.modkeys[ctrl_key] then return false end
  for key, status in pairs(keymap.modkeys) do
    if key ~= ctrl_key and status then return false end
  end
  return true
end

local ACTIVE_STATUSES = {
  loading = true,
  starting = true,
  running = true,
  working = true,
  reasoning = true,
  searching = true,
  responding = true,
  ["waiting for input"] = true,
  ["waiting for approval"] = true,
  ["waiting for tool approval"] = true,
  ["calling tool"] = true,
  compacting = true,
  ["generating title"] = true,
  ["running command"] = true,
  ["editing files"] = true
}

local STATUS_LABELS = {
  loading = "Loading",
  starting = "Starting",
  running = "Working",
  working = "Working",
  reasoning = "Reasoning",
  searching = "Searching",
  responding = "Responding",
  ["waiting for input"] = "Waiting for input",
  ["waiting for approval"] = "Waiting for approval",
  ["waiting for tool approval"] = "Waiting for tool approval",
  ["calling tool"] = "Calling tool",
  compacting = "Compacting",
  ["generating title"] = "Generating title",
  ["tool denied"] = "Tool denied",
  ready = "Ready",
  idle = "Idle",
  cancelled = "Cancelled",
  error = "Error",
  ["running command"] = "Running command",
  ["editing files"] = "Editing files"
}

---Handle animated status label.
local function animated_status_label(status)
  status = status or "idle"
  local label = STATUS_LABELS[status] or tostring(status):gsub("^%l", string.upper)
  local active = ACTIVE_STATUSES[status]
    or tostring(status):find("^running command:", 1, false) ~= nil
  if active then
    local dots = (math.floor(system.get_time() * 2) % 4)
    return label .. string.rep(".", dots), true
  end
  return label, false
end

---Handle make agent.
local function make_agent(name)
  local cls = registered_agent_classes[name or "ollama"]
    or registered_agent_classes.ollama
    or Ollama
  local agent = cls()
  return tools.register_agent_tools(agent_config.apply(agent, config.plugins.assistant or {}))
end

---Handle make backend.
local function make_backend(name)
  local cls = registered_backend_classes[name or "http"]
    or registered_backend_classes.http
    or HttpBackend
  if not cls then
    cls = registered_backend_classes.appserver
      or registered_backend_classes.acp
      or registered_backend_classes.cli
  end
  return cls()
end

---Return the model label with reasoning effort when it should be visible.
---@param agent assistant.Agent
---@return string label
local function model_reasoning_label(agent)
  local model = tostring(agent and agent.model or "")
  local effort = agent and agent.display_reasoning_effort and agent:display_reasoning_effort()
  if model ~= "" and effort and effort ~= "none" then
    return string.format("%s (%s)", model, effort)
  end
  return model
end

---Create a new instance.
---@param options table
function PromptView:new(options)
  PromptView.super.new(self, nil, false)
  self.type_name = "plugins.assistant.promptview"
  self.defer_draw = false
  self.border.width = 0
  self.agent = options and options.agent or make_agent(options and options.agent_name)
  self.backend = options and options.backend or make_backend(self.agent.backend)
  self.conversation = options and options.conversation or Conversation(self.agent)
  permission.revoke_autopilot(self.conversation)
  if self.agent:normalize_collaboration_mode(self.conversation.collaboration_mode) == "autopilot" then
    self.conversation.collaboration_mode = self.agent:build_collaboration_mode("implementation")
  else
    permission.restore_autopilot(self.conversation, self.agent)
  end
  if self.conversation.reasoning_effort ~= nil then
    self.agent.reasoning_effort = self.conversation.reasoning_effort
  end
  self.name = self.conversation.title or "Assistant"
  self.pending_assistant = nil
  self.pending_user_input_request = nil
  self.pending_approval_request = nil
  self.pending_tool_call_request = nil
  self.pending_implement_plan_request = nil
  self.interaction_queue = {}
  self.submit_generation = 0
  self.prompt_queue = {}
  self.prompt_queue_revision = 0
  self.prompt_queue_paused = false
  self.active_prompt_turn = false
  self.streaming_activity_partial_message = nil
  self.streaming_activity_base_markdown = nil
  self.streaming_activity_heading_committed = nil
  self.deferred_transcript_update = nil
  self.last_auto_transcript_scroll_target = nil
  self.last_auto_transcript_scroll_max = nil
  self.focused_child = nil
  self.transcript_mode = "rendered"
  self.scroll_transcript_to_bottom_once = true
  self.transcript_markdown_text = self.conversation:to_markdown()
  self.transcript_snapshot = self:make_transcript_snapshot()

  self.title = Label(self, self:get_name())
  self.status = Label(self, "")
  self.mode_select = SelectBox(self, "Mode")
  self.activity = Label(self, "")
  self.insert_file_button = Button(self)
  configure_icon_button(self.insert_file_button, "D")
  self.insert_project_file_button = Button(self)
  configure_icon_button(self.insert_project_file_button, "L")
  self.send_button = Button(self)
  configure_icon_button(self.send_button, ">")
  self.model_button = Button(self)
  configure_icon_button(self.model_button, "K")
  self.configure_button = Button(self)
  configure_icon_button(self.configure_button, "P")
  self.cancel_button = Button(self)
  configure_icon_button(self.cancel_button, "!")
  self.compact_button = Button(self)
  configure_icon_button(self.compact_button, "N")
  self.clear_button = Button(self)
  configure_icon_button(self.clear_button, "C")
  self.line = Line(self, 2, style.padding.x)
  self.request_panel = RequestPanel(self)
  self.queue_panel = PromptQueue(self)

  self.transcript = MarkdownView({
    text = self.transcript_markdown_text,
    title = self:get_name(),
    virtualized = true
  })
  -- Conversation output is updated frequently while streaming; disabling the
  -- inherited animated scroll transition on this instance avoids drift between
  -- the visible scroll position and the target position used by autoscroll.
  self.transcript.update = function(transcript)
    if transcript.linked_doc and transcript.linked_doc:get_change_id() ~= transcript.last_doc_change_id then
      transcript:refresh_from_doc()
    end
    if transcript.current_scale ~= SCALE then
      transcript:on_scale_change(SCALE, transcript.current_scale)
      transcript.current_scale = SCALE
    end
    if
      not transcript.scrollable
      and transcript.scroll.x == transcript.scroll.to.x
      and transcript.scroll.y == transcript.scroll.to.y
    then
      return
    end
    transcript:clamp_scroll_position()
    transcript.scroll.x = transcript.scroll.to.x
    transcript.scroll.y = transcript.scroll.to.y
    transcript:update_scrollbar()
  end
  -- Keep measured virtual blocks cached across appends. Clearing the cache
  -- makes blocks above the viewport fall back to estimated heights and shifts
  -- visible older content when new streamed or tool output is appended.
  local transcript_invalidate_layout = self.transcript.invalidate_layout
  if transcript_invalidate_layout then
    self.transcript._virtual_cache_blocks = self.transcript.blocks
    self.transcript.invalidate_layout = function(transcript)
      local cache = transcript.virtual_block_cache
      local same_blocks = transcript._virtual_cache_blocks == transcript.blocks
      transcript_invalidate_layout(transcript)
      if same_blocks and cache then
        transcript.virtual_block_cache = cache
      end
      transcript._virtual_cache_blocks = transcript.blocks
    end
  end
  self.raw_transcript_doc = Doc("Assistant Conversation.md", nil, true)
  set_doc_text(self.raw_transcript_doc, self.transcript_markdown_text)
  self.raw_transcript = DocView(self.raw_transcript_doc)
  disable_child_scroll_past_end(self.raw_transcript)
  if LineWrapping then
    local conf = config.plugins.assistant or {}
    self.raw_transcript.wrapping_enabled = conf.raw_markdown_line_wrapping ~= false
  end

  self.prompt_doc = Doc("Assistant Prompt.md", nil, true)
  self.prompt = DocView(self.prompt_doc)
  disable_child_scroll_past_end(self.prompt)
  self.prompt.assistant_prompt_view = self
  self.transcript.assistant_prompt_view = self
  self.raw_transcript.assistant_prompt_view = self
  -- Embedded views share the conversation's lifetime for owned floating popups.
  self.prompt.parent = self
  self.transcript.parent = self
  self.raw_transcript.parent = self
  local prompt_view = self
  local function get_prompt_view_name()
    return prompt_view:get_name()
  end
  self.prompt.get_name = get_prompt_view_name
  self.transcript.get_name = get_prompt_view_name
  self.raw_transcript.get_name = get_prompt_view_name
  self:sync_child_view_titles()

  self:reset_collaboration_modes(self.agent:get_collaboration_modes())
  if not self.conversation.collaboration_mode then
    self.conversation.collaboration_mode = self.mode_select:get_selected_data()
  end
  local this = self
  ---Handle on change.
  function self.mode_select:on_change()
    this:set_collaboration_mode(this.mode_select:get_selected_data())
  end

  local buttons = {
    {
      widget = self.insert_file_button,
      tooltip = "Insert file or directory",
      command = "assistant-conversation:insert-file"
    },
    {
      widget = self.insert_project_file_button,
      tooltip = "Insert project file",
      command = "assistant-conversation:insert-project-file"
    },
    {
      widget = self.send_button,
      tooltip = "Send prompt",
      command = "assistant-conversation:send"
    },
    {
      widget = self.model_button,
      tooltip = "Select model",
      command = "assistant-conversation:select-model"
    },
    {
      widget = self.configure_button,
      tooltip = "Configure current agent",
      command = "assistant-conversation:configure-agent"
    },
    {
      widget = self.cancel_button,
      tooltip = "Cancel active request",
      command = "assistant-conversation:cancel"
    },
    {
      widget = self.compact_button,
      tooltip = "Compact conversation",
      command = "assistant-conversation:compact"
    },
    {
      widget = self.clear_button,
      tooltip = "Clear prompt",
      command = "assistant-conversation:clear-prompt"
    }
  }
  for _, item in ipairs(buttons) do
    item.widget:set_tooltip(item.tooltip, item.command)
    item.widget.on_click = function(_, pressed)
      if pressed == "left" then
        command.perform(item.command)
      end
    end
  end

  self:set_size(600, 500)
  self:show()
  require("plugins.assistant.mcp").attach(self.conversation, self.agent,
    function(request, title, spec) self:enter_interaction("local_ui", request, title, spec); self:refresh_controls() end,
    function(id) self:clear_interactions(id); self:refresh_controls() end)
  self:prepare_backend()
  self:refresh_collaboration_modes()
end

local interaction_fields = {
  question = "pending_user_input_request", approval = "pending_approval_request",
  tool = "pending_tool_call_request", plan = "pending_implement_plan_request",
  local_ui = "pending_local_ui_request"
}

---Show the next queued request without resolving anything automatically.
function PromptView:activate_interaction()
  if self.interaction_current or #self.interaction_queue == 0 then return end
  local entry = table.remove(self.interaction_queue, 1)
  self.interaction_current = entry
  self[interaction_fields[entry.kind]] = entry.request
  self.request_panel:enter(entry.title, entry.options)
  self:refresh_controls()
end

---Present questions and approvals in the conversation instead of CommandView.
---@param kind string
---@param request table
---@param title string
---@param options table
function PromptView:enter_interaction(kind, request, title, options)
  local current = self.interaction_current
  local entry = current and current.request == request and current or nil
  if not entry then
    for _, queued in ipairs(self.interaction_queue) do
      if queued.request == request then entry = queued; break end
    end
  end
  local fresh = not entry
  entry = entry or { kind = kind, request = request, revision = 0 }
  entry.revision = entry.revision + 1
  entry.title = title
  local revision, callback = entry.revision, options.submit
  local spec = {}
  for key, value in pairs(options) do spec[key] = value end
  spec.body = options.body or request.body or ""
  if kind == "local_ui" then
    spec.cancel = function(...)
      if options.cancel then options.cancel(...) end
      if self.interaction_current == entry and entry.revision == revision then
        self.pending_local_ui_request = nil
        self:clear_interactions(entry.request.id)
      end
    end
  end
  spec.submit = function(text, choice, selected)
    if self.interaction_current ~= entry or entry.revision ~= revision then return end
    self.request_panel:hide()
    core.set_active_view(self.prompt)
    callback(text, choice, selected)
    if self.interaction_current == entry and entry.revision == revision then
      self.interaction_current = nil
      self.request_panel:clear()
      self:activate_interaction()
    end
    self:refresh_controls()
  end
  entry.options = spec
  if entry == current then
    self[interaction_fields[kind]] = request
    self.request_panel:enter(title, spec)
  elseif fresh then
    table.insert(self.interaction_queue, entry)
    if current then self[interaction_fields[current.kind]] = current.request end
    self:activate_interaction()
  end
end

---Remove an interaction resolved by the provider or cancelled by the user.
---@param id string|nil Nil removes every pending interaction
function PromptView:clear_interactions(id)
  local function matches(entry)
    return not id or tostring(entry.request.id) == tostring(id)
  end
  for index = #self.interaction_queue, 1, -1 do
    if matches(self.interaction_queue[index]) then table.remove(self.interaction_queue, index) end
  end
  if self.interaction_current and matches(self.interaction_current) then
    self.interaction_current = nil
    self.request_panel:clear()
    self:activate_interaction()
  end
end

---Return the name.
---@return string
function PromptView:get_name()
  return self.conversation and self.conversation.title or "Assistant"
end

---Sync the conversation title reported by embedded child views.
function PromptView:sync_child_view_titles()
  local title = self:get_name()
  self.name = title
  if self.title then
    self.title:set_label(title)
  end
  if self.transcript then
    self.transcript.title = title
  end
end

---Return the state.
---@return table
function PromptView:get_state()
  if not self.conversation then return nil end
  self.conversation:save()
  return {
    id = self.conversation.id,
    project_dir = self.conversation.project_dir,
    prompt_queue = { table.unpack(self.prompt_queue) },
    prompt_draft = get_text(self.prompt_doc)
  }
end

---Handle from state.
---@param state table
---@return assistant.PromptView|nil
function PromptView.from_state(state)
  if not (state and state.id and state.project_dir) then return nil end
  local conversation = Conversation.load(state.id, state.project_dir)
  if not conversation then return nil end
  local agent = make_agent(conversation.agent)
  agent.model = conversation.model or agent.model
  agent.reasoning_effort = conversation.reasoning_effort
  conversation.backend = agent.backend
  local view = PromptView({
    conversation = conversation,
    agent = agent,
    backend = make_backend(agent.backend)
  })
  for _, text in ipairs(type(state.prompt_queue) == "table" and state.prompt_queue or {}) do
    if type(text) == "string" and text:find("%S") then table.insert(view.prompt_queue, text) end
  end
  view.prompt_queue_paused = #view.prompt_queue > 0
  view.prompt_queue_revision = view.prompt_queue_revision + 1
  if type(state.prompt_draft) == "string" then set_doc_text(view.prompt_doc, state.prompt_draft) end
  view:refresh_controls()
  return view
end

---Handle try close.
function PromptView:try_close(do_close)
  if self.closed then do_close(); return end
  self.closed = true
  permission.revoke_autopilot(self.conversation)
  self.autopilot_confirmation = nil
  require("plugins.assistant.mcp").detach(self.conversation)
  self.submit_generation = self.submit_generation + 1
  self:clear_interactions()
  if self.conversation and self.conversation._dirty
    and self.conversation.save_delta
  then
    local save = self.conversation._has_saved_session
    if not save then
      for _, message in ipairs(self.conversation.messages or {}) do
        if message.role ~= "system" and not (message.meta and message.meta.provider_only) then
          save = true
          break
        end
      end
    end
    if save then self.conversation:save_delta() end
  end
  process_tools.close_conversation_sessions(self.conversation)
  if self.backend and self.backend.close then
    self.backend:close()
  elseif self.backend and self.backend.cancel then
    self.backend:cancel()
  end
  -- Embedded documents are not in core.docs, so the editor cannot close them.
  self.prompt_doc:on_close()
  self.raw_transcript_doc:on_close()
  self.request_panel.input.textview.doc:on_close()
  core.collect_garbage = true
  PromptView.super.try_close(self, do_close)
end

---Return the display status.
function PromptView:get_display_status()
  local status = self.conversation.status or "idle"
  if status == "idle" and self.agent.loading and self.agent:loading() then
    status = "loading"
  elseif status == "idle" and self.backend and self.backend.ready and self.backend:ready() then
    status = "ready"
  end
  return status
end

---Return the transcript view.
function PromptView:get_transcript_view()
  return self.transcript_mode == "raw" and self.raw_transcript or self.transcript
end

---Handle reset collaboration modes.
function PromptView:reset_collaboration_modes(modes)
  modes = modes or {}
  self.agent.collaboration_modes_by_id = {}
  local old_on_change = self.mode_select.on_change
  self.mode_select.on_change = function() end
  self.mode_select.list:clear()
  self.mode_select:set_label("Mode")
  for _, mode in ipairs(modes) do
    local id = mode_id(mode)
    local semantic = self.agent:normalize_collaboration_mode(id)
    if id and id ~= "" and semantic ~= "autopilot" then
      self.agent.collaboration_modes_by_id[id] = mode
      self.mode_select:add_option(semantic == "implementation" and "Agent" or mode_label(mode), id)
    end
  end
  if self.agent.backend == "http" or self.agent.backend == "anthropic"
    or self.agent.backend == "appserver" or self.agent.backend == "acp" then
    self.mode_select:add_option("Autopilot", "__assistant_autopilot")
  end
  local wanted = permission.autopilot(self.agent, self.conversation)
    and "__assistant_autopilot" or self.conversation.collaboration_mode
  local selected = 1
  for idx = 2, #self.mode_select.list.rows do
    if mode_matches(self.mode_select.list:get_row_data(idx), wanted) then
      selected = idx - 1
      break
    end
  end
  if #self.mode_select.list.rows > 1 then
    self.mode_select:set_selected(selected)
  else
    self.mode_select:set_selected(0)
  end
  self.mode_select.on_change = old_on_change
end

---Set the collaboration mode.
function PromptView:set_collaboration_mode(mode)
  if not mode or mode == "" then return end
  self.autopilot_confirmation = nil
  self:clear_interactions("autopilot-consent")
  if self.pending_local_ui_request and self.pending_local_ui_request.id == "autopilot-consent" then
    self.pending_local_ui_request = nil
  end
  if mode == "__assistant_autopilot" or self.agent:normalize_collaboration_mode(mode) == "autopilot" then
    self:reset_collaboration_modes(self.agent:get_collaboration_modes())
    if self:has_active_prompt_turn() then
      core.warn("Assistant: finish or cancel the current turn before enabling Autopilot")
      return
    end
    local servers, errors = {}, {}
    if (self.agent.backend == "http" or self.agent.backend == "anthropic")
      and ((config.plugins.assistant or {}).mcp or {}).enabled ~= false then
      servers, errors = mcp_config.load(self.conversation.project_dir)
    end
    if #errors > 0 then
      core.warn("Assistant: fix MCP configuration errors before enabling Autopilot")
      return
    end
    local snapshot, lines = {}, {}
    if self.agent.backend == "http" or self.agent.backend == "anthropic" then
      for id, definition in pairs(servers) do
        if definition.spec.enabled ~= false then
          snapshot[id] = mcp_config.identity(definition.spec)
          lines[#lines + 1] = id .. ": " .. snapshot[id]
        end
      end
    end
    table.sort(lines)
    local request = { id = "autopilot-consent" }
    local agent, project, generation = self.agent, self.conversation.project_dir, self.submit_generation
    self.autopilot_confirmation = request
    self:enter_interaction("local_ui", request, "Enable Autopilot?", {
      body = "Preauthorize tool calls for this conversation, including commands, writes, deletions, and network access. "
        .. "Commands and MCP servers run with your account access; this is not a sandbox. File-tool path checks and native provider restrictions remain. "
        .. "Questions, authentication, and mandatory human checkpoints still require you. "
        .. "This device remembers consent when you reopen this conversation. Change mode to revoke. Cancel stops only the current turn."
        .. (#lines > 0 and "\n\nAlso trust these exact MCP configurations:\n" .. table.concat(lines, "\n") or ""),
      suggest = function() return {
        { text = "Keep approvals", value = "deny" }, { text = "Enable Autopilot", value = "enable" }
      } end,
      validate = function(_, choice) return choice ~= nil end,
      cancel = function() self.autopilot_confirmation = nil end,
      submit = function(_, choice)
        if self.closed or self.autopilot_confirmation ~= request then return end
        self.autopilot_confirmation = nil
        self.pending_local_ui_request = nil
        local enable = choice and choice.value == "enable" and self.agent == agent
          and self.conversation.project_dir == project and self.submit_generation == generation
        if enable then
          local implementation = "implementation"
          for id in pairs(self.agent.collaboration_modes_by_id or {}) do
            if self.agent:normalize_collaboration_mode(id) == "implementation" then implementation = id; break end
          end
          self.conversation.collaboration_mode = implementation
          permission.grant_autopilot(self.conversation, self.agent, snapshot)
        end
        self:reset_collaboration_modes(self.agent:get_collaboration_modes())
        self.conversation:touch()
        local saved = self.conversation:save_delta()
        if enable and self.conversation._has_saved_session
          and (not saved or not permission.remember_autopilot(self.conversation, agent)) then
          core.warn("Assistant: could not remember Autopilot for this conversation")
        end
        self:refresh()
      end
    })
    return
  end
  if permission.autopilot(self.agent, self.conversation) and self:has_active_prompt_turn() then
    self:cancel()
  end
  permission.revoke_autopilot(self.conversation)
  permission.forget_autopilot(self.conversation.id, self.conversation.project_dir)
  self.conversation.collaboration_mode = mode
  local old_on_change = self.mode_select.on_change
  self.mode_select.on_change = function() end
  for idx = 2, #self.mode_select.list.rows do
    if mode_matches(self.mode_select.list:get_row_data(idx), mode) then
      self.mode_select:set_selected(idx - 1)
      break
    end
  end
  self.mode_select.on_change = old_on_change
  self.conversation:touch()
  self.conversation:save_delta()
  self:refresh()
end

---Handle cycle collaboration mode.
function PromptView:cycle_collaboration_mode()
  if not self.mode_select:is_visible() then return false end
  local count = math.max(0, #self.mode_select.list.rows - 1)
  if count <= 1 then return false end
  local selected = self.mode_select:get_selected()
  local next_selected = selected + 1
  if next_selected > count then next_selected = 1 end
  self.mode_select:set_selected(next_selected)
  return true
end

---Handle refresh collaboration modes.
function PromptView:refresh_collaboration_modes()
  if not self.agent:has_capability("collaboration_modes") then return end
  if not (self.backend and self.backend.list_collaboration_modes) then return end
  self.backend:list_collaboration_modes(self.agent, function(ok, err, modes)
    if self.closed then return end
    if not ok then
      core.warn("Assistant: could not list collaboration modes: %s", err or "unknown error")
      return
    end
    self:reset_collaboration_modes(modes)
    self:refresh()
  end)
end

---Handle sync raw transcript.
function PromptView:sync_raw_transcript()
  local markdown = self:get_conversation_markdown()
  local previous = get_text(self.raw_transcript_doc)
  if previous ~= ""
    and markdown:sub(1, #previous) == previous
    and markdown ~= previous
  then
    self.raw_transcript_doc:insert(
      #self.raw_transcript_doc.lines,
      #self.raw_transcript_doc.lines[#self.raw_transcript_doc.lines],
      markdown:sub(#previous + 1)
    )
    self.raw_transcript_doc:clean()
    update_raw_transcript_wrapping(self)
    return
  end
  set_doc_text(self.raw_transcript_doc, markdown)
  update_raw_transcript_wrapping(self)
end

---Handle view raw markdown.
function PromptView:view_raw_markdown()
  local follow_bottom = view_is_at_bottom(self.transcript)
  self:sync_raw_transcript()
  self.transcript_mode = "raw"
  self.focused_child = self.raw_transcript
  update_raw_transcript_wrapping(self)
  if follow_bottom then
    scroll_view_to_bottom(self.raw_transcript)
  end
  core.set_active_view(self.raw_transcript)
  core.redraw = true
end

---Handle view rendered markdown.
function PromptView:view_rendered_markdown()
  self.transcript:set_text(get_text(self.raw_transcript_doc))
  self.transcript_markdown_text = self.transcript.text or get_text(self.raw_transcript_doc)
  self.transcript_mode = "rendered"
  self.focused_child = self.transcript
  core.set_active_view(self.transcript)
  core.redraw = true
end

---Update transcript.
function PromptView:update_transcript(markdown)
  markdown = markdown or ""
  local previous = self.transcript_markdown_text or ""
  if markdown == previous then
    self.force_transcript_set = nil
    self.deferred_transcript_update = nil
    if self.pending_transcript_snapshot then
      self.transcript_snapshot = self.pending_transcript_snapshot
      self.pending_transcript_snapshot = nil
    end
    return
  end

  local appended = false
  local force_set = self.force_transcript_set
  self.force_transcript_set = nil
  if force_set then
    if self:is_transcript_manually_scrolled() then
      self.force_transcript_set = true
      self.pending_transcript_snapshot = nil
      self.deferred_transcript_update = true
      return
    end
    self.deferred_transcript_update = nil
  end
  self:with_transcript_scroll_policy(function()
    if not force_set
      and self.transcript_mode == "rendered"
      and self.transcript.append_text
      and previous ~= ""
      and markdown:sub(1, #previous) == previous
    then
      self.transcript:append_text(markdown:sub(#previous + 1))
      appended = true
    end

    if not appended and self.transcript_mode == "rendered" then
      self.transcript:set_text(markdown)
    end
  end)
  self.transcript_markdown_text = markdown
  if self.pending_transcript_snapshot then
    self.transcript_snapshot = self.pending_transcript_snapshot
    self.pending_transcript_snapshot = nil
  end
end

---Update the rendered transcript while an assistant response is streaming.
---@return boolean handled
function PromptView:update_streaming_transcript()
  if self.transcript_mode ~= "rendered"
    or not (self.transcript and self.transcript.set_partial_text)
    or not self.pending_assistant
  then
    return false
  end

  local now = system.get_time()
  self.pending_streaming_transcript_text = self.pending_assistant.message or ""
  local force_sentence_flush = self.pending_streaming_transcript_text:find("[%.%!%?]%s*$") ~= nil
  if self.last_streaming_transcript_refresh
    and now - self.last_streaming_transcript_refresh < STREAMING_TRANSCRIPT_REFRESH_INTERVAL
    and not force_sentence_flush
  then
    if core.request_update then
      core.request_update(self.last_streaming_transcript_refresh
        + STREAMING_TRANSCRIPT_REFRESH_INTERVAL - now)
    end
    return true
  end

  self:flush_streaming_transcript()
  return true
end

---Append the assistant heading before temporary streamed text.
---@return boolean appended
function PromptView:ensure_streaming_assistant_heading()
  if self.streaming_assistant_heading_committed
    or not self.pending_assistant
    or self.transcript_mode ~= "rendered"
    or not (self.transcript and self.transcript.append_text)
  then
    return false
  end

  local previous = self.transcript_markdown_text or ""
  local prefix = self:get_transcript_delta_before(self.pending_assistant)
  local base = previous .. prefix
  local heading = "## Assistant\n\n"
  local markdown = (base ~= "" and "\n\n" or "") .. heading
  self.streaming_assistant_base_markdown = base
  self.transcript:append_text(prefix .. markdown)
  self.transcript_markdown_text = base .. markdown
  -- The rendered view now contains a temporary assistant heading, but the
  -- streamed body is held by MarkdownView as partial text rather than in
  -- transcript_markdown_text. Do not cache a normal conversation snapshot here:
  -- it would claim the cached markdown already contains the pending assistant
  -- body and later incremental refreshes could append only a tail fragment.
  self.transcript_snapshot = nil
  self.force_transcript_set = true
  self.pending_transcript_snapshot = nil
  self.streaming_assistant_heading_committed = true
  return true
end

---Flushes buffered streamed assistant text to the rendered transcript.
function PromptView:flush_streaming_transcript()
  if self.transcript_mode ~= "rendered"
    or not (self.transcript and self.transcript.set_partial_text)
    or not self.pending_streaming_transcript_text
  then
    return
  end

  local follow_bottom = self:with_transcript_scroll_policy(function()
    self:ensure_streaming_assistant_heading()
    self.transcript:set_partial_text(self.pending_streaming_transcript_text)
  end, { scroll = false })
  self.pending_streaming_transcript_text = nil
  self.last_streaming_transcript_refresh = system.get_time()
  if follow_bottom then
    self:scroll_streaming_transcript_to_bottom()
  end
end

local function reasoning_activity_text(message)
  if not (message and message.role == "activity") then return nil end
  local reasoning = tostring(message.message or ""):match("^Reasoning%s*\n\n(.*)$")
  reasoning = reasoning and (reasoning:match("^%s*(.-)%s*$") or "") or nil
  return reasoning ~= "" and reasoning or nil
end

---Render streamed reasoning activity body as temporary MarkdownView partial text.
---@return boolean handled
function PromptView:update_streaming_activity_transcript()
  if self.transcript_mode ~= "rendered"
    or not (self.transcript and self.transcript.set_partial_text)
    or not (self.transcript and self.transcript.append_text)
  then
    return false
  end

  local message = self.conversation and self.conversation:last()
  local reasoning = reasoning_activity_text(message)
  if not reasoning then return false end

  local follow_bottom
  if self.streaming_activity_partial_message ~= message then
    if self.streaming_activity_partial_message then
      self:commit_streaming_activity_transcript()
    end
    follow_bottom = self:with_transcript_scroll_policy(function()
      local previous = self.transcript_markdown_text or ""
      local prefix = self:get_transcript_delta_before(message)
      local base = previous .. prefix
      local heading = (base ~= "" and "\n\n" or "") .. "## Reasoning\n\n"
      self.streaming_activity_base_markdown = base
      self.streaming_activity_partial_message = message
      self.streaming_activity_heading_committed = true
      self.transcript:append_text(prefix .. heading)
      self.transcript_markdown_text = base .. heading
      self.transcript_snapshot = nil
      self.force_transcript_set = true
      self.pending_transcript_snapshot = nil
      self.transcript:set_partial_text(reasoning)
    end, { scroll = false })
  else
    follow_bottom = self:with_transcript_scroll_policy(function()
      self.transcript:set_partial_text(reasoning)
    end, { scroll = false })
  end
  if follow_bottom then
    self:scroll_streaming_transcript_to_bottom_when_ready()
  end
  return true
end

---Commit streamed reasoning activity partial text before normal transcript updates.
function PromptView:commit_streaming_activity_transcript()
  if not self.streaming_activity_partial_message then return end
  local message = self.streaming_activity_partial_message
  local reasoning = reasoning_activity_text(message)
  local rendered = self.conversation and self.conversation:message_to_markdown(message)
  local previous = self.streaming_activity_base_markdown or ""
  local appended = rendered
    and ((previous ~= "" and "\n\n" or "") .. rendered)
    or ((previous ~= "" and "\n\n" or "") .. "## Reasoning\n\n" .. tostring(reasoning or ""))
  local final_markdown = previous .. appended

  local follow_bottom = self:with_transcript_scroll_policy(function()
    if self.transcript and self.transcript.commit_partial_text then
      if self.streaming_activity_heading_committed then
        self.transcript:commit_partial_text(tostring(reasoning or ""))
      else
        self.transcript:commit_partial_text(appended)
      end
    elseif self.transcript and self.transcript.set_text then
      self.transcript:set_text(final_markdown)
    end
  end, { scroll = false })
  self.transcript_markdown_text = final_markdown
  local index = find_message_index(self.conversation and self.conversation.messages, message)
  self.transcript_snapshot = index and self:make_transcript_snapshot(index) or nil
  self.pending_transcript_snapshot = nil
  if not self.deferred_transcript_update then
    self.force_transcript_set = nil
  end
  self.streaming_activity_partial_message = nil
  self.streaming_activity_base_markdown = nil
  self.streaming_activity_heading_committed = nil
  self.streaming_transcript_follow_bottom = nil
  self.streaming_transcript_last_scroll_y = nil
  if follow_bottom then self:scroll_streaming_transcript_to_bottom_when_ready() end
end

---Commit a completed assistant response to the rendered transcript.
---@param assistant_message table
function PromptView:commit_streaming_transcript(assistant_message)
  if self.transcript_mode ~= "rendered"
    or not (self.transcript and self.transcript.commit_partial_text)
  then
    return
  end

  local markdown = self.conversation and self.conversation:message_to_markdown(assistant_message)
  if not markdown then
    return
  end

  local previous = self.transcript_markdown_text or ""
  local appended_markdown
  local commit_body
  if self.streaming_assistant_heading_committed then
    previous = self.streaming_assistant_base_markdown or ""
    appended_markdown = (previous ~= "" and "\n\n" or "") .. markdown
    local heading = "## Assistant\n\n"
    if markdown:sub(1, #heading) == heading then
      commit_body = markdown:sub(#heading + 1)
    else
      commit_body = markdown
    end
  else
    local prefix = self:get_transcript_delta_before(assistant_message)
    appended_markdown = prefix .. ((previous ~= "" or prefix ~= "") and "\n\n" or "") .. markdown
  end
  local final_markdown = previous .. appended_markdown
  local follow_bottom = self:with_transcript_scroll_policy(function()
    if self.streaming_assistant_heading_committed then
      self.transcript:commit_partial_text(commit_body)
    else
      self.transcript:commit_partial_text(appended_markdown)
    end
  end, { scroll = false })
  self.transcript_markdown_text = final_markdown
  local index = find_message_index(self.conversation and self.conversation.messages, assistant_message)
  self.transcript_snapshot = index and self:make_transcript_snapshot(index) or nil
  self.pending_transcript_snapshot = nil
  if not self.deferred_transcript_update then
    self.force_transcript_set = nil
  end
  self.pending_streaming_transcript_text = nil
  self.streaming_transcript_follow_bottom = nil
  self.streaming_transcript_last_scroll_y = nil
  self.streaming_assistant_heading_committed = nil
  self.streaming_assistant_base_markdown = nil
  self.streaming_activity_partial_message = nil
  self.streaming_activity_base_markdown = nil
  self.streaming_activity_heading_committed = nil
  self.last_streaming_transcript_refresh = nil
  if follow_bottom then
    self:scroll_streaming_transcript_to_bottom_when_ready()
  end
end

---Refresh toolbar, status, and mode controls without rebuilding transcript text.
function PromptView:refresh_controls()
  self:sync_child_view_titles()
  local status = self:get_display_status()
  local parts = {
    self.agent.display_name or self.agent.name,
    model_reasoning_label(self.agent)
  }
  if self.agent:has_capability("reports_usage") then
    local left = self.conversation:context_left()
    if left then
      table.insert(parts, string.format("%d context left", left))
    else
      local used = self.conversation:context_used()
      if used then table.insert(parts, string.format("%d context used", used)) end
    end
    local cost = self.conversation.usage and self.conversation.usage.cost
    if type(cost) == "table" and tonumber(cost.amount) and type(cost.currency) == "string" then
      table.insert(parts, string.format("%.4g %s", cost.amount, cost.currency))
    end
  end
  local queued = #(self.prompt_queue or {})
  if queued > 0 then
    table.insert(parts, string.format("%d queued%s", queued, self.prompt_queue_paused and " (paused)" or ""))
  end
  self.queue_panel:refresh()
  self.status:set_label(table.concat(parts, " / "))
  local activity, active = animated_status_label(status)
  self.activity:set_label(activity)
  if self.agent:has_capability("compact") or self.agent:has_capability("local_compact") then
    self.compact_button:show()
  else
    self.compact_button:hide()
  end
  if self.agent:has_capability("collaboration_modes") then
    self.mode_select:show()
  else
    self.mode_select:hide()
  end
  core.redraw = true
  self.activity_active = active
end

---Handle make transcript snapshot.
---@param up_to_index integer|nil
function PromptView:make_transcript_snapshot(up_to_index)
  local messages = self.conversation and self.conversation.messages or {}
  local count = math.min(up_to_index or #messages, #messages)
  local last = count > 0 and messages[count] or nil
  return {
    title = self.conversation and self.conversation.title,
    count = count,
    last = last,
    last_role = last and last.role,
    last_message = last and last.message or nil,
    last_markdown = self.conversation and last and self.conversation:message_to_markdown(last) or nil
  }
end

---Return the append-ready markdown between the transcript snapshot and a target message.
---@param target table|nil
---@return string delta
function PromptView:get_transcript_delta_before(target)
  local conversation = self.conversation
  if not conversation then return "" end
  local messages = conversation.messages or {}
  local index = find_message_index(messages, target)
  if not index then return "" end
  local snapshot = self.transcript_snapshot
  if not snapshot or snapshot.title ~= conversation.title or snapshot.count >= index - 1 then return "" end
  if snapshot.count > 0 then
    local anchor = messages[snapshot.count]
    if anchor ~= snapshot.last or anchor.role ~= snapshot.last_role then return "" end
    if anchor.message ~= snapshot.last_message then return "" end
    if anchor.role == "activity"
      and conversation:message_to_markdown(anchor) ~= snapshot.last_markdown
    then
      return ""
    end
  end
  local parts = {}
  for message_index = snapshot.count + 1, index - 1 do
    local markdown = conversation:message_to_markdown(messages[message_index])
    if markdown then parts[#parts + 1] = markdown end
  end
  if #parts == 0 then return "" end
  return ((self.transcript_markdown_text or "") ~= "" and "\n\n" or "") .. table.concat(parts, "\n\n")
end

---Return the conversation markdown.
function PromptView:get_conversation_markdown()
  local conversation = self.conversation
  if not conversation then return "" end
  if self.deferred_transcript_update then
    self.force_transcript_set = true
    local markdown = conversation:to_markdown()
    self.pending_transcript_snapshot = self:make_transcript_snapshot()
    return markdown
  end
  local cached = self.transcript_markdown_text
  local snapshot = self.transcript_snapshot
  local messages = conversation.messages or {}
  local count = #messages
  if cached and snapshot and snapshot.title == conversation.title then
    if count == snapshot.count then
      local last = messages[count]
      if last and last == snapshot.last and last.role == snapshot.last_role then
        local message_changed = last.message ~= snapshot.last_message
        local current_markdown = snapshot.last_markdown
        if message_changed or last.role == "activity" then
          current_markdown = conversation:message_to_markdown(last)
        end
        if not message_changed and current_markdown == snapshot.last_markdown then
          return cached
        end
        if last.role == "assistant"
          and type(last.message) == "string"
          and type(snapshot.last_message) == "string"
          and last.message:sub(1, #snapshot.last_message) == snapshot.last_message
          and type(current_markdown) == "string"
          and type(snapshot.last_markdown) == "string"
          and current_markdown:sub(1, #snapshot.last_markdown) == snapshot.last_markdown
        then
          local delta = current_markdown:sub(#snapshot.last_markdown + 1)
          if delta ~= "" then
            self.pending_transcript_snapshot = self:make_transcript_snapshot()
            return cached .. delta
          end
          return cached
        end
        local old_markdown = snapshot.last_markdown
        if old_markdown == current_markdown then
          self.pending_transcript_snapshot = self:make_transcript_snapshot()
          return cached
        end
        if type(old_markdown) == "string" and old_markdown ~= ""
          and #cached >= #old_markdown
          and cached:sub(-#old_markdown) == old_markdown
        then
          local updated = cached:sub(1, #cached - #old_markdown) .. (current_markdown or "")
          self.force_transcript_set = true
          self.pending_transcript_snapshot = self:make_transcript_snapshot()
          return updated
        end
        self.force_transcript_set = true
        local markdown = conversation:to_markdown()
        self.pending_transcript_snapshot = self:make_transcript_snapshot()
        return markdown
      end
    elseif count > snapshot.count and cached ~= conversation:empty_markdown() then
      local anchor_ok = snapshot.count == 0
        or (messages[snapshot.count] == snapshot.last
          and snapshot.last.role == snapshot.last_role)
      if anchor_ok then
        local old_last_changed = false
        if snapshot.count > 0 then
          local anchor = messages[snapshot.count]
          old_last_changed = anchor.message ~= snapshot.last_message
          if not old_last_changed and anchor.role == "activity" then
            old_last_changed = conversation:message_to_markdown(anchor) ~= snapshot.last_markdown
          end
        end
        if not old_last_changed then
          local parts = {}
          for index = snapshot.count + 1, count do
            local markdown = conversation:message_to_markdown(messages[index])
            if markdown then parts[#parts + 1] = markdown end
          end
          self.pending_transcript_snapshot = self:make_transcript_snapshot()
          if #parts == 0 then
            return cached
          end
          local delta = table.concat(parts, "\n\n")
          if cached ~= "" then delta = "\n\n" .. delta end
          return cached .. delta
        end
      end
    end
  end
  self.force_transcript_set = true
  local markdown = conversation:to_markdown()
  self.pending_transcript_snapshot = self:make_transcript_snapshot()
  return markdown
end

---Handle refresh.
function PromptView:refresh()
  if self.closed then return end
  self:sync_child_view_titles()
  local transcript_view = self:get_transcript_view()
  local follow_bottom = view_is_at_bottom(transcript_view)
  local defer_update = self.deferred_transcript_update
    and self:is_transcript_manually_scrolled()
  if not defer_update then
    self:update_transcript(self:get_conversation_markdown())
  end
  if self.transcript_mode == "raw" then
    self:sync_raw_transcript()
  end
  if follow_bottom and not (
    transcript_view == self.transcript and self.streaming_transcript_manual_scroll
  ) then
    if transcript_view == self.transcript then
      if not self.streaming_transcript_manual_scroll then
        self:scroll_streaming_transcript_to_bottom_when_ready()
      end
    else
      scroll_view_to_bottom(transcript_view)
    end
  end
  self:refresh_controls()
end

---Handle prepare backend.
function PromptView:prepare_backend()
  if self.backend and self.backend.query then
    self.backend.on_event = function(ok, err, response, meta)
      if self.closed then return end
      if not ok then core.warn("Assistant: %s", err or "Provider event failed"); return end
      if meta and meta.event == "async_answer" then self:queue_prompt(response); self:drain_prompt_queue(); return end
      if meta and meta.event == "user_input_request" then self:handle_user_input_request(meta.request)
      elseif meta and meta.event == "approval_request" then self:handle_approval_request(meta.request) end
      if meta and meta.event == "config_update" then
        self:reset_collaboration_modes(self.agent:get_collaboration_modes())
        local dialog = self.session_config_dialog
        if dialog and dialog:is_visible() then
          local selected = dialog.options[dialog.index or 1]
          dialog.options = self.agent.session_config_options or self.agent.acp_config_options or {}
          dialog:populate(selected and selected.id)
        end
      end
      self:refresh()
    end
  end
  if not (self.backend and self.backend.prepare) then return end
  self.backend:prepare(self.agent, self.conversation, function(ok, err)
    if self.closed then return end
    if not ok and err and err ~= "codex app-server is busy" then
      core.warn("Assistant: could not prepare %s backend: %s",
        self.agent.display_name or self.agent.name,
        err
      )
    end
    self:refresh()
  end)
  self:refresh()
end

---Return whether active prompt turn is available.
function PromptView:has_active_prompt_turn()
  return self.active_prompt_turn == true
    or (self.agent and self.agent.loading and self.agent:loading())
    or self.pending_user_input_request ~= nil
    or self.pending_approval_request ~= nil
    or self.pending_tool_call_request ~= nil
    or self.pending_implement_plan_request ~= nil
    or self.interaction_current ~= nil
    or #self.interaction_queue > 0
    or (self.backend and self.backend.active == true)
    or (self.conversation
      and self.conversation.has_unresolved_tool_calls
      and self.conversation:has_unresolved_tool_calls())
end

---Handle queue prompt.
function PromptView:queue_prompt(text)
  text = tostring(text or "")
  if not text:find("%S") then return false end
  table.insert(self.prompt_queue, text)
  self.prompt_queue_revision = self.prompt_queue_revision + 1
  self:refresh_controls()
  return true
end

---Restore queued input without discarding a draft already in the editor.
function PromptView:edit_queued_prompt(index)
  index = index or #self.prompt_queue
  if self.queue_steering and index <= self.queue_steering.count then return false end
  local text = self.prompt_queue[index]
  if not text then return false end
  if get_text(self.prompt_doc):find("%S") then
    core.warn("Assistant: prompt editor is not empty; queued prompt was kept.")
    return false
  end
  table.remove(self.prompt_queue, index)
  self.prompt_queue_revision = self.prompt_queue_revision + 1
  self.prompt_queue_paused = #self.prompt_queue > 0
  self.prompt_history = nil
  set_doc_text(self.prompt_doc, text)
  core.set_active_view(self.prompt)
  self:refresh_controls()
  return true
end

function PromptView:remove_queued_prompt(index)
  if self.queue_steering and index and index <= self.queue_steering.count then return false end
  if not index or not self.prompt_queue[index] then return false end
  table.remove(self.prompt_queue, index)
  self.prompt_queue_revision = self.prompt_queue_revision + 1
  if #self.prompt_queue == 0 then self.prompt_queue_paused = false end
  self:refresh_controls()
  return true
end

function PromptView:toggle_prompt_queue()
  if #self.prompt_queue == 0 then return false end
  self.prompt_queue_paused = not self.prompt_queue_paused
  self:refresh_controls()
  if not self.prompt_queue_paused then self:drain_prompt_queue() end
end

---Handle drain prompt queue.
function PromptView:drain_prompt_queue()
  if self:has_active_prompt_turn() then return self:steer_prompt_queue() end
  if self.closed or self.prompt_queue_paused or self.prompt_queue_scheduled
    or #self.prompt_queue == 0 or self:has_active_prompt_turn()
  then return false end
  self.prompt_queue_scheduled = true
  local generation = self.submit_generation
  -- Let terminal callbacks and transport cleanup finish before starting a turn.
  core.add_thread(function()
    coroutine.yield(0)
    self.prompt_queue_scheduled = false
    if self.closed or self.prompt_queue_paused or generation ~= self.submit_generation
      or self:has_active_prompt_turn() then return end
    local text = table.remove(self.prompt_queue, 1)
    if not text then return end
    self.prompt_queue_revision = self.prompt_queue_revision + 1
    self:dispatch_prompt_turn(text)
  end)
  return true
end

---Keep reserved prompts queued until the provider acknowledges native steering.
function PromptView:steer_prompt_queue()
  if self.closed or self.prompt_queue_paused or #self.prompt_queue == 0
    or self.queue_steering or self.queue_steering_blocked == self.submit_generation
    or not (self.backend and self.backend.steer)
  then return false end
  local texts = { table.unpack(self.prompt_queue) }
  local pending = { count = #texts, generation = self.submit_generation }
  self.queue_steering = pending
  local started = self.backend:steer(self.agent, self.conversation, texts, function(ok)
    if self.queue_steering ~= pending then return end
    if pending.generation ~= self.submit_generation or self.closed then
      self.queue_steering = nil
      return
    end
    if ok then
      self:deliver_queued_prompts(pending.count, true)
    else
      self.queue_steering_blocked = self.submit_generation
    end
    if self.queue_steering == pending then self.queue_steering = nil end
    self:refresh_controls()
  end)
  if not started and self.queue_steering == pending then self.queue_steering = nil end
  return started == true
end

---Admit queued input only after the backend has recorded a complete tool batch.
function PromptView:deliver_queued_prompts(count, acknowledged)
  if self.closed or (self.prompt_queue_paused and not acknowledged) or #self.prompt_queue == 0
    or self.conversation:has_unresolved_tool_calls()
  then return false end
  count = math.min(count or #self.prompt_queue, #self.prompt_queue)
  for index = 1, count do
    local text = self.prompt_queue[index]
    self.conversation:add("user", text, { autosave = false })
  end
  self.conversation:add("user", Backend.QUEUED_CONTINUATION,
    { autosave = false, meta = { provider_only = true, queued_continuation = true } })
  for _ = 1, count do table.remove(self.prompt_queue, 1) end
  self.prompt_queue_revision = self.prompt_queue_revision + 1
  self.conversation:save_delta()
  self:refresh()
  return true
end

---Browse sent prompts while preserving the draft and edits to recalled input.
---@param direction integer Negative for older, positive for newer
---@return boolean changed
function PromptView:navigate_prompt_history(direction)
  local history = self.prompt_history
  if not history then
    if direction > 0 then return false end
    local entries = {}
    for _, message in ipairs(self.conversation.messages or {}) do
      local meta = message.meta or {}
      if message.role == "user" and not meta.provider_only and not meta.contextual
        and type(message.message) == "string" and message.message:find("%S") then
        entries[#entries + 1] = message.message
      end
    end
    if #entries == 0 then return false end
    history = { entries = entries, index = #entries + 1,
      draft = self.prompt_doc:get_text(1, 1, math.huge, math.huge) }
    self.prompt_history = history
  end
  if history.index <= #history.entries then
    history.entries[history.index] = self.prompt_doc:get_text(1, 1, math.huge, math.huge)
  end
  history.index = math.max(1, math.min(#history.entries + 1, history.index + direction))
  if history.index > #history.entries then
    set_doc_text(self.prompt_doc, history.draft)
    self.prompt_history = nil
  else
    set_doc_text(self.prompt_doc, history.entries[history.index])
  end
  return true
end

---Submit the current selection or prompt.
function PromptView:submit()
  local text = get_text(self.prompt_doc)
  if not text:find("%S") then return end
  self.prompt_history = nil
  set_doc_text(self.prompt_doc, "")
  if self:has_active_prompt_turn() or #self.prompt_queue > 0 then
    self:queue_prompt(text)
    self:drain_prompt_queue()
    return
  end
  self:dispatch_prompt_turn(text)
end

---Handle dispatch prompt turn.
---@param text string
function PromptView:dispatch_prompt_turn(text)
  text = tostring(text or "")
  if text == "" then return end
  require("plugins.assistant.mcp").sync(self.conversation, self.agent,
    function(request, title, spec) self:enter_interaction("local_ui", request, title, spec); self:refresh_controls() end,
    function(id) self:clear_interactions(id); self:refresh_controls() end)
  self.submit_generation = (self.submit_generation or 0) + 1
  local generation = self.submit_generation
  self.active_prompt_turn = true
  self.streaming_transcript_manual_scroll = nil
  self.conversation:add("user", text, { autosave = false })
  self:refresh()
  if self.transcript then
    self.streaming_transcript_follow_bottom = true
    self.streaming_transcript_manual_scroll = nil
    self.streaming_transcript_last_scroll_y = nil
    self.last_auto_transcript_scroll_target = nil
    self.last_auto_transcript_scroll_max = nil
    self:scroll_streaming_transcript_to_bottom_when_ready()
  end

  ---Handle should auto compact.
  local function should_auto_compact()
    return self.backend and self.backend.local_compact
      and compaction.should_auto(self.agent, self.conversation)
  end

  ---Handle ensure pending assistant.
  local function ensure_pending_assistant()
    if not self.pending_assistant then
      self.pending_assistant = self.conversation:add("assistant", "", { autosave = false })
    end
    return self.pending_assistant
  end
  ---Merge a partial assistant response that may be either accumulated text or a delta.
  ---@param current string
  ---@param incoming string
  ---@return string
  local function merge_partial_response(current, incoming)
    current = tostring(current or "")
    incoming = tostring(incoming or "")
    if current == "" or incoming == "" then
      return incoming ~= "" and incoming or current
    end
    if incoming:sub(1, #current) == current then
      return incoming
    end
    if current:sub(-#incoming) == incoming then
      return current
    end
    return current .. incoming
  end
  ---Handle finalize pending assistant.
  local function finalize_pending_assistant(force)
    if self.streaming_activity_partial_message then
      self:commit_streaming_activity_transcript()
    end
    local pending = self.pending_assistant
    if pending then
      if force or pending.message == "" then
        self.conversation:remove(pending)
        if self.streaming_assistant_heading_committed then
          self.transcript_snapshot = nil
          self.force_transcript_set = true
        end
      else
        self:commit_streaming_transcript(pending)
      end
    end
    self.pending_assistant = nil
    self.pending_assistant_stream_kind = nil
    self.pending_assistant_stream_id = nil
    self.pending_streaming_transcript_text = nil
    self.streaming_transcript_follow_bottom = nil
    self.streaming_transcript_last_scroll_y = nil
    self.streaming_assistant_heading_committed = nil
    self.streaming_assistant_base_markdown = nil
    self.streaming_activity_partial_message = nil
    self.streaming_activity_base_markdown = nil
    self.streaming_activity_heading_committed = nil
    self.last_streaming_transcript_refresh = nil
    if self.transcript and self.transcript.clear_partial_text then
      self.transcript:clear_partial_text()
    end
  end

  ---Commit the current partial assistant before a different backend stream starts.
  local function commit_pending_assistant_for_stream_switch()
    if not self.pending_assistant then return end
    if self.pending_assistant.message == "" then
      self.conversation:remove(self.pending_assistant)
      if self.streaming_assistant_heading_committed then
        self.transcript_snapshot = nil
        self.force_transcript_set = true
      end
    else
      self:commit_streaming_transcript(self.pending_assistant)
    end
    self.pending_assistant = nil
    self.pending_assistant_stream_kind = nil
    self.pending_assistant_stream_id = nil
    self.pending_streaming_transcript_text = nil
    self.streaming_assistant_heading_committed = nil
    self.streaming_assistant_base_markdown = nil
    if self.transcript and self.transcript.clear_partial_text then
      self.transcript:clear_partial_text()
    end
  end

  ---Return whether a cumulative backend stream moved to a different item.
  ---@param meta table|nil
  ---@return boolean
  local function stream_identity_changed(meta)
    if not (meta and meta.stream_kind) then return false end
    if not self.pending_assistant then return false end
    if self.pending_assistant_stream_kind == nil and self.pending_assistant.message ~= "" then
      return true
    end
    return self.pending_assistant_stream_kind ~= meta.stream_kind
      or self.pending_assistant_stream_id ~= meta.stream_id
  end

  ---Finish a streamed response that transitions into a user-facing request.
  ---@param handler function
  ---@param request table
  local function handle_request_transition(handler, request)
    local follow_bottom = (
      self.streaming_transcript_follow_bottom == true
      and not self.streaming_transcript_manual_scroll
    )
      or self:should_follow_streaming_transcript()
    finalize_pending_assistant()
    handler(request)
    self:refresh()
    if follow_bottom then
      self.streaming_transcript_follow_bottom = true
      self.streaming_transcript_manual_scroll = nil
      self:scroll_streaming_transcript_to_bottom_when_ready()
    end
  end

  ---Handle response.
  local function handle_response(ok, err, response, meta)
    if generation ~= self.submit_generation then return end
    if ok and meta and (meta.event == "title_update" or meta.event == "commands_update") then
      self.name = self.conversation.title
      self:refresh()
      return
    end
    if ok and meta and meta.event == "tool_batch_complete" then
      finalize_pending_assistant()
      if not self:deliver_queued_prompts() then
        self.conversation:save_delta()
      end
      return
    end
    if ok and meta and meta.event == "context_compaction" then
      finalize_pending_assistant()
      if meta.status == "completed" then self:deliver_queued_prompts() end
      self:refresh()
      return
    end
    if ok and meta and meta.event == "user_input_request" and meta.request then
      handle_request_transition(function(request)
        self:handle_user_input_request(request)
      end, meta.request)
      return
    end
    if ok and meta and meta.event == "approval_request" and meta.request then
      handle_request_transition(function(request)
        self:handle_approval_request(request)
      end, meta.request)
      return
    end
    if ok and meta and meta.event == "tool_call_request" and meta.request then
      handle_request_transition(function(request)
        self:handle_tool_call_request(request)
      end, meta.request)
      return
    end
    if ok and meta and meta.event == "implement_plan_request" and meta.request then
      finalize_pending_assistant()
      self.active_prompt_turn = false
      self:handle_implement_plan_request(meta.request)
      self:refresh()
      return
    end
    if ok and meta and meta.event == "finalize_pending_assistant" then
      finalize_pending_assistant()
      self:refresh()
      return
    end
    if ok and meta and meta.event == "discard_pending_assistant" then
      finalize_pending_assistant(true)
      self:refresh()
      return
    end
    if ok and meta and meta.event == "request_resolved" then
      local request_id = meta.request_id and tostring(meta.request_id) or nil
      if self.pending_user_input_request
        and (not request_id or tostring(self.pending_user_input_request.id) == request_id)
      then
        self.pending_user_input_request = nil
      end
      if self.pending_approval_request
        and (not request_id or tostring(self.pending_approval_request.id) == request_id)
      then
        self.pending_approval_request = nil
      end
      if self.pending_tool_call_request
        and (not request_id or tostring(self.pending_tool_call_request.id) == request_id)
      then
        self.pending_tool_call_request = nil
      end
      self:clear_interactions(request_id)
      self:refresh()
      return
    end
    if ok and meta and meta.event == "config_update" then
      self:reset_collaboration_modes(self.agent:get_collaboration_modes())
      self:refresh()
      return
    end
    if ok and meta and meta.event == "activity_update" then
      if meta.force_transcript then
        self:commit_streaming_activity_transcript()
        self:refresh()
      elseif meta.partial and self:update_streaming_activity_transcript() then
        self:refresh_controls()
      elseif self.pending_assistant or self.pending_streaming_transcript_text then
        self:refresh_controls()
      else
        self:commit_streaming_activity_transcript()
        self:refresh()
      end
      return
    end
    self:commit_streaming_activity_transcript()
    if ok then
      if meta and meta.done and (response == nil or response == "") and not self.pending_assistant then
        self.conversation:save_delta()
        self.active_prompt_turn = false
        self:ensure_conversation_title()
        self:refresh()
        self:drain_prompt_queue()
        return
      end
      if stream_identity_changed(meta) then
        commit_pending_assistant_for_stream_switch()
      end
      ensure_pending_assistant()
      if meta and meta.stream_kind then
        self.pending_assistant_stream_kind = meta.stream_kind
        self.pending_assistant_stream_id = meta.stream_id
      end
      if meta and meta.partial and not meta.done then
        if meta.cumulative then
          self.pending_assistant.message = response or ""
        else
          self.pending_assistant.message = merge_partial_response(self.pending_assistant.message, response)
        end
      else
        self.pending_assistant.message = response or ""
      end
      if meta and meta.usage then
        self.conversation:set_usage(meta.usage)
      end
      if meta
        and type(meta.provider_reasoning_content) == "string"
        and meta.provider_reasoning_content ~= ""
      then
        self.pending_assistant.meta = self.pending_assistant.meta or {}
        self.pending_assistant.meta.provider_reasoning_content = meta.provider_reasoning_content
      end
      if meta and type(meta.provider_content) == "table" then
        self.pending_assistant.meta = self.pending_assistant.meta or {}
        self.pending_assistant.meta.provider_content = meta.provider_content
      end
      self.conversation:touch(self.pending_assistant)
      if meta and meta.done then
        self:commit_streaming_transcript(self.pending_assistant)
        self.pending_assistant = nil
        self.pending_assistant_stream_kind = nil
        self.pending_assistant_stream_id = nil
        self.conversation:save_delta()
        self.active_prompt_turn = false
        self:ensure_conversation_title()
      elseif self:update_streaming_transcript() then
        return
      end
    else
      if err == "request cancelled" then
        self.prompt_queue_paused = #self.prompt_queue > 0
        finalize_pending_assistant()
        self.active_prompt_turn = false
        self:refresh()
        return
      end
      finalize_pending_assistant()
      self.conversation:add("error", err or "request failed", { autosave = false })
      self.conversation:save_delta()
      self.prompt_queue_paused = #self.prompt_queue > 0
      self.active_prompt_turn = false
    end
    self:refresh()
    if (not ok) or (meta and meta.done) then
      self:drain_prompt_queue()
    end
  end
  ---Handle send after optional compaction.
  local function send_after_optional_compaction()
    if generation ~= self.submit_generation then return end
    self.backend:send(self.agent, self.conversation, handle_response)
  end
  local queue_revision_before_title = self.prompt_queue_revision
  local function start_turn()
    if self.closed or generation ~= self.submit_generation then return end
    if self.prompt_queue_revision ~= queue_revision_before_title then self:deliver_queued_prompts() end
    if should_auto_compact() then
      self.conversation._assistant_compaction_trigger = "auto"
      self.backend:local_compact(self.agent, self.conversation, function(ok, err)
        if generation ~= self.submit_generation then return end
        self.conversation._assistant_compaction_trigger = nil
        if not ok then
          handle_response(false, "Automatic compaction failed: " .. tostring(err or "unknown error"))
          return
        end
        self:deliver_queued_prompts()
        self:refresh()
        send_after_optional_compaction()
      end)
      self:refresh()
      return
    end
    send_after_optional_compaction()
  end
  if not self:ensure_conversation_title({ before_turn = true, on_done = start_turn }) then
    start_turn()
  end
end

---Handle implement plan request.
---@param request table
function PromptView:handle_implement_plan_request(request)
  request = request or {}
  self.pending_implement_plan_request = request
  local function latest_plan_markdown()
    for i = #self.conversation.messages, 1, -1 do
      local msg = self.conversation.messages[i]
      if msg.role == "assistant" and not (msg.meta and (
        msg.meta.activity
        or msg.meta.implement_plan_declined
        or msg.meta.local_compaction_notice
        or msg.meta.plan_memory_saved
        or msg.meta.plan_update
        or msg.meta.tool_result
        or msg.meta.user_input_prompt
      )) then
        local text = tostring(msg.message or ""):match("^%s*(.-)%s*$")
        if text ~= "" then return text end
      end
    end
    return nil
  end

  local function plan_memory_title()
    local title = tostring(self.conversation.title or ""):gsub("%s+", " "):match("^%s*(.-)%s*$")
    if title == "" or title == "Assistant Session" then title = "Assistant Plan" end
    if #title > 72 then title = title:sub(1, 69) .. "..." end
    return "Plan: " .. title
  end

  local function ask_implement()
    self:set_collaboration_mode("implementation")
    self:dispatch_prompt_turn(request.prompt
      or "Implement the approved plan now. Use the plan from the conversation above as the implementation specification.")
  end

  local content = latest_plan_markdown()
  local function save_plan()
    if not content then
      core.error("Assistant: no plan was found to save")
      return false
    end
    local memory = Conversation.add_memory(self.conversation.project_dir, plan_memory_title(), content)
    if memory then
      self.conversation.memories = Conversation.list_memories(self.conversation.project_dir)
      self.conversation:add("assistant", "Plan saved to memory: " .. memory.title, {
        meta = { plan_memory_saved = true }
      })
      return true
    end
    core.error("Assistant: could not save plan memory")
    return false
  end

  local suggestions = {
    {
      text = "Implement Plan",
      action = "implement",
      info = "Switch to Implementation mode and start implementing."
    },
    {
      text = "Save to Memory",
      action = "save",
      info = "Save the latest plan as a project memory."
    },
    {
      text = "Both",
      action = "both",
      info = "Save the plan as memory, then start implementing."
    },
    {
      text = "Cancel",
      action = "cancel",
      info = "Leave the plan unchanged."
    }
  }

  self:enter_interaction("plan", request, "Plan action", {
    show_suggestions = true,
    typeahead = true,
    suggest = function()
      return suggestions
    end,
    validate = function(text, suggestion)
      return suggestion ~= nil or suggestion_matches_text(suggestions, text) ~= nil
    end,
    submit = function(text, suggestion)
      suggestion = suggestion or suggestion_matches_text(suggestions, text)
      local active_request = self.pending_implement_plan_request
      self.pending_implement_plan_request = nil
      if not active_request then
        self:refresh()
        return
      end
      request = active_request
      local action = suggestion and suggestion.action or "cancel"
      if action == "implement" then
        ask_implement()
      elseif action == "save" then
        save_plan()
        self:refresh()
      elseif action == "both" then
        save_plan()
        ask_implement()
      else
        self.conversation:add("assistant", "Plan implementation was not started.", {
          meta = { implement_plan_declined = true }
        })
        self:refresh()
      end
    end,
    cancel = function(explicit)
      if not explicit then return end
      self.pending_implement_plan_request = self.pending_implement_plan_request or request
      core.warn("Assistant: plan action is still pending; run assistant-conversation:respond-to-request to answer it.")
      self:refresh()
    end
  })
end

---Name the initial prompt before starting work; idle retries also cover restored sessions.
---@param options table|nil before_turn allows the submitted turn, on_done resumes it.
---@return boolean requested
function PromptView:ensure_conversation_title(options)
  options = options or {}
  local conf = config.plugins.assistant or {}
  if self.closed or conf.generate_conversation_titles == false or self.title_request_pending
    or not (self.conversation and self.conversation.title == "Assistant Session")
    or (self.title_retry_at and system.get_time() < self.title_retry_at)
    or not (self.backend and self.backend.generate_conversation_title)
    or self.backend.generate_conversation_title == Backend.generate_conversation_title
    or (self:has_active_prompt_turn() and not (options.before_turn and not self.backend.active)) then return false end
  local prompt
  for _, message in ipairs(self.conversation.messages or {}) do
    local meta = message.meta or {}
    if message.role == "user" and not meta.provider_only and not meta.contextual
      and type(message.message) == "string" and message.message:find("%S") then
      prompt = message.message
      break
    end
  end
  if not prompt then return false end
  local conversation = self.conversation
  local request = {}
  self.title_request_pending = request
  if options.before_turn then
    conversation:set_status("generating title", { autosave = false })
    self:refresh_controls()
  end
  self.backend:generate_conversation_title(self.agent, conversation, prompt, function(ok, err, title)
    if self.title_request_pending ~= request then return end
    self.title_request_pending = nil
    if self.closed or self.conversation ~= conversation then return end
    if conversation.title ~= "Assistant Session" then
      if options.on_done then options.on_done() end
      return
    end
    title = type(title) == "string" and title:match("^%s*(.-)%s*$") or ""
    if not ok or title == "" or title == "Assistant Session" then
      self.title_failures = (self.title_failures or 0) + 1
      local delay = math.min(300, 30 * 2 ^ math.min(4, self.title_failures - 1))
      self.title_retry_at = system.get_time() + delay
      if core.request_update then core.request_update(delay) end
      if err ~= "request cancelled" and (self.title_failures == 1 or conf.debug) then
        core.warn("Assistant: could not generate conversation title: %s; retrying in %ds",
          err or "unknown error", delay)
      end
      if options.on_done then options.on_done() end
      return
    end
    self.title_retry_at, self.title_failures = nil, nil
    self:rename_conversation(title)
    if options.on_done then options.on_done() end
  end)
  return true
end

---Handle suggestion matches text.
local function suggestion_matches_text(suggestions, text)
  text = tostring(text or "")
  for _, suggestion in ipairs(suggestions or {}) do
    if suggestion.text == text then return suggestion end
  end
end

---Handle user input question markdown.
local function user_input_question_markdown(question)
  local parts = { "### Question" }
  local header = question and question.header or nil
  local text = question and question.question or nil
  if header and header ~= "" then
    table.insert(parts, "")
    table.insert(parts, "**" .. tostring(header) .. "**")
  end
  if text and text ~= "" then
    table.insert(parts, "")
    table.insert(parts, tostring(text))
  elseif not (header and header ~= "") then
    table.insert(parts, "")
    table.insert(parts, "Assistant question")
  end
  return table.concat(parts, "\n")
end

---Normalize normalized user input options.
local function normalized_user_input_options(options)
  local result = {}
  if type(options) ~= "table" then return result end
  for _, option in ipairs(options) do
    if type(option) == "table" then
      table.insert(result, {
        label = tostring(option.label or option.value or ""),
        value = tostring(option.value or option.label or ""),
        description = option.description
      })
    else
      table.insert(result, {
        label = tostring(option),
        value = tostring(option)
      })
    end
  end
  return result
end

---Handle user input request.
---@param request table
function PromptView:handle_user_input_request(request)
  if not (self.backend and self.backend.resolve_user_input) then
    core.warn("Assistant: current backend cannot resolve assistant input requests")
    return
  end
  self.pending_user_input_request = request
  if request.elicitation then
    require("plugins.assistant.ui.acpinteraction").elicit(self, request)
    return
  end
  local questions = request.questions or {}
  local answers = {}

  ---Handle finish.
  local function finish(ok)
    local active_request = self.pending_user_input_request
    self.pending_user_input_request = nil
    if not active_request then
      self:refresh()
      return
    end
    self.backend:resolve_user_input(
      self.agent,
      self.conversation,
      active_request,
      ok,
      ok and answers or {},
      function(success, err)
        if not success then
          core.error("Assistant: could not answer assistant input request: %s", err or "unknown error")
        end
        self:refresh()
      end
    )
    self:refresh()
  end

  ---Handle ask.
  local function ask(index)
    local question = questions[index]
    if not question then
      finish(true)
      return
    end
    request.displayed_question_indexes = request.displayed_question_indexes or {}
    if not request.displayed_question_indexes[index] then
      request.displayed_question_indexes[index] = true
      self.conversation:add("assistant", user_input_question_markdown(question), {
        meta = { user_input_prompt = true },
        autosave = false
      })
      self:refresh()
    end
    local suggestions = {}
    for _, option in ipairs(normalized_user_input_options(question.options)) do
      table.insert(suggestions, {
        text = option.label or option.value or "",
        option = option,
        info = option.description
      })
    end
    self:enter_interaction("question", request, "Answer", {
      body = question.question or question.header or "",
      allow_text = question.allow_other == true or #suggestions == 0,
      secret = question.is_secret == true,
      show_suggestions = #suggestions > 0,
      typeahead = #suggestions > 0,
      suggest = function()
        return suggestions
      end,
      validate = function(text, suggestion)
        if suggestion then return true end
        if question.allow_other or #suggestions == 0 then
          return tostring(text or "") ~= ""
        end
        return suggestion_matches_text(suggestions, text) ~= nil
      end,
      submit = function(text, suggestion)
        suggestion = suggestion or suggestion_matches_text(suggestions, text)
        if suggestion and suggestion.option then
          answers[question.id] = suggestion.option.value or suggestion.option.label or suggestion.text
        else
          answers[question.id] = tostring(text or "")
        end
        ask(index + 1)
    end,
    cancel = function(explicit)
      if explicit then
        core.warn("Assistant: input request is still pending; run assistant-conversation:respond-to-request to answer it.")
        self:refresh()
      end
    end
  })
  end

  ask(1)
end

---Handle approval request.
---@param request table
function PromptView:handle_approval_request(request)
  if not (self.backend and self.backend.resolve_approval) then
    core.warn("Assistant: current backend cannot resolve approval requests")
    return
  end
  self.pending_approval_request = request
  local choices = {}
  for _, option in ipairs(request.options or {}) do
    if option.decision then
      table.insert(choices, { text = option.label or option.decision, decision = option.decision, info = option.description })
    end
  end
  if #choices == 0 then
    choices = { { text = "Allow", decision = "accept" }, { text = "Deny", decision = "decline" } }
  end
  self:enter_interaction("approval", request, request.title or "Assistant Approval", {
    body = request.body or request.description,
    suggest = function() return choices end,
    validate = function(_, choice) return choice ~= nil end,
    submit = function(_, choice)
      self.pending_approval_request = nil
      self.backend:resolve_approval(
        self.agent,
        self.conversation,
        request,
        choice and choice.decision or "decline",
        function(ok, err)
          if not ok then
            core.error("Assistant: could not answer approval request: %s", err or "unknown error")
          end
          self:refresh()
        end
      )
      self:refresh()
    end,
  })
end

---Handle tool call request.
---@param request table
function PromptView:handle_tool_call_request(request)
  if not (self.backend and self.backend.resolve_tool_call) then
    core.warn("Assistant: current backend cannot resolve tool calls")
    return
  end
  self.pending_tool_call_request = request
  local suggestions = {}
  if type(request.options) == "table" then
    for _, option in ipairs(request.options) do
      if type(option) == "table" then
        table.insert(suggestions, {
          text = option.label or option.text or option.decision,
          decision = option.decision or option.value,
          info = option.description or option.info
        })
      end
    end
  end
  if #suggestions == 0 then
    suggestions = {
      { text = "Allow", decision = "allow", info = "Execute the requested tool." },
      { text = "Deny", decision = "deny", info = "Return a denial result to the assistant." }
    }
  end
  self:enter_interaction("tool", request, "Approve tool", {
    show_suggestions = true,
    typeahead = true,
    suggest = function()
      return suggestions
    end,
    validate = function(text, suggestion)
      return suggestion ~= nil or suggestion_matches_text(suggestions, text) ~= nil
    end,
    submit = function(text, suggestion)
      suggestion = suggestion or suggestion_matches_text(suggestions, text)
      local active_request = self.pending_tool_call_request
      self.pending_tool_call_request = nil
      if not active_request then
        self:refresh()
        return
      end
      self.backend:resolve_tool_call(
        self.agent,
        self.conversation,
        active_request,
        suggestion and suggestion.decision or "deny",
        function(ok, err)
          if not ok then
            core.error("Assistant: could not answer tool call request: %s", err or "unknown error")
          end
          self:refresh()
        end
      )
      self:refresh()
    end,
    cancel = function(explicit)
      if not explicit then return end
      self.pending_tool_call_request = self.pending_tool_call_request or request
      core.warn("Assistant: tool request is still pending; run assistant-conversation:respond-to-request to answer it.")
      self:refresh()
    end
  })
end

---Handle respond to pending request.
function PromptView:respond_to_pending_request()
  if self.interaction_current then
    self.request_panel:show()
    self.request_panel:focus()
    self.request_panel:schedule_update()
    self:refresh_controls()
    return true
  end
  if self.pending_tool_call_request then
    self:handle_tool_call_request(self.pending_tool_call_request)
    return true
  end
  if self.pending_user_input_request then
    self:handle_user_input_request(self.pending_user_input_request)
    return true
  end
  if self.pending_approval_request then
    self:handle_approval_request(self.pending_approval_request)
    return true
  end
  if self.pending_implement_plan_request then
    self:handle_implement_plan_request(self.pending_implement_plan_request)
    return true
  end
  core.warn("Assistant: no pending request to answer")
  return false
end

---Cancel the active operation.
function PromptView:cancel()
  self.autopilot_confirmation = nil
  self.queue_steering = nil
  self.prompt_queue_paused = #self.prompt_queue > 0
  self.submit_generation = (self.submit_generation or 0) + 1
  self:clear_interactions()
  if self.backend then self.backend:cancel() end
  if self.backend and self.backend.finish_request then self.backend:finish_request() end
  if self.agent and self.agent.set_loading then self.agent:set_loading(false) end
  self.conversation:set_status("cancelled", { autosave = false })
  self.pending_assistant = nil
  self.active_prompt_turn = false
  self.pending_user_input_request = nil
  self.pending_approval_request = nil
  self.pending_tool_call_request = nil
  self.pending_implement_plan_request = nil
  self.pending_local_ui_request = nil
  if self.conversation and self.conversation.drop_unresolved_tool_calls then
    self.conversation:drop_unresolved_tool_calls({ autosave = false })
  end
  if self.conversation and self.conversation.save_delta then
    self.conversation:save_delta()
  end
  self.pending_streaming_transcript_text = nil
  self.streaming_transcript_follow_bottom = nil
  self.streaming_transcript_last_scroll_y = nil
  self.streaming_assistant_heading_committed = nil
  self.streaming_assistant_base_markdown = nil
  self.last_streaming_transcript_refresh = nil
  if self.transcript and self.transcript.clear_partial_text then
    self.transcript:clear_partial_text()
  end
  self:refresh()
end

---Handle save conversation.
function PromptView:save_conversation()
  if self.conversation:save() then
    core.log("Assistant: saved conversation %s", self.conversation.id)
  end
end

---Handle view raw responses.
function PromptView:view_raw_responses()
  local text = self.conversation:raw_responses_text()
  if text == "" then
    text = "No raw responses have been recorded for this conversation.\n"
  end
  local filename = string.format(
    "%s Raw Responses.jsonl",
    self.conversation.title or "Assistant Session"
  )
  local doc = Doc(filename, Conversation.raw_responses_path(self.conversation.project_dir, self.conversation.id), true)
  set_doc_text(doc, text)
  doc:reset_syntax()
  core.root_view:open_doc(doc)
end

---Handle clear prompt.
function PromptView:clear_prompt()
  self.prompt_history = nil
  set_doc_text(self.prompt_doc, "")
end

---Handle rename conversation.
function PromptView:rename_conversation(title)
  title = tostring(title or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if title == "" then return end

  ---Handle apply local.
  local function apply_local()
    self.conversation.title = title
    self.name = title
    self.conversation:touch()
    self.conversation:save_delta()
    self:refresh()
  end

  if self.agent:has_capability("rename_conversation")
    and self.backend
    and self.backend.rename_conversation
    and self.conversation.codex_thread_id
    and self.conversation.codex_thread_id ~= ""
  then
    self.backend:rename_conversation(self.agent, self.conversation, title, function(ok, err)
      if ok then
        apply_local()
      else
        core.error("Assistant: could not rename provider conversation: %s", err or "unknown error")
      end
    end)
    self:refresh()
    return
  end

  apply_local()
end

---Compact compact.
function PromptView:compact()
  if self.backend and self.backend.available_commands then
    for _, cmd in ipairs(self.backend.available_commands) do
      if cmd.name == "compact" then self:dispatch_prompt_turn("/compact"); return end
    end
  end
  local native_compact = self.agent
    and self.agent:has_capability("compact")
    and self.backend
    and self.backend.compact
  local local_compact = self.agent
    and self.agent:has_capability("local_compact")
    and self.backend
    and self.backend.local_compact
  if not (native_compact or local_compact) then
    core.warn("Assistant: current agent does not support conversation compaction")
    return
  end
  local compact = native_compact and self.backend.compact or self.backend.local_compact
  compact(self.backend, self.agent, self.conversation, function(ok, err)
    if ok then
      core.log("Assistant: compacted conversation %s", self.conversation.id)
    else
      core.error("Assistant: could not compact conversation: %s", err or "unknown error")
    end
    self:refresh()
  end)
  self:refresh()
end

---Configure the current agent.
function PromptView:configure_agent()
  local agent_name = self.agent and self.agent.name
  if not agent_name then return end
  
  local agent_config = require "plugins.assistant.agent_config"
  local spec = agent_config.get_agent_spec(agent_name)
  if not spec then
    core.warn("Assistant: no configuration spec available for %s", agent_name)
    return
  end
  
  local settings = package.loaded["plugins.settings"]
  if settings and settings.show_config then
    settings.show_config(
      string.format("Configure %s", self.agent.display_name or agent_name),
      spec,
      "assistant"
    )
  else
    core.warn("Assistant: settings plugin not available")
  end
end

---Handle active conversation view.
function PromptView.active_conversation_view()
  local view = core.active_view
  if view and view.assistant_prompt_view then
    view = view.assistant_prompt_view
  end
  if view and view.is and view:is(PromptView) then
    return view
  end
end

---Handle active predicate.
function PromptView.active_predicate()
  local view = PromptView.active_conversation_view()
  return view ~= nil, view
end

---Compact predicate.
function PromptView.compact_predicate()
  local view = PromptView.active_conversation_view()
  local native_compact = view
    and view.agent
    and view.agent:has_capability("compact")
    and view.backend
    and view.backend.compact
  local local_compact = view
    and view.agent
    and view.agent:has_capability("local_compact")
    and view.backend
    and view.backend.local_compact
  if view and view.backend then
    for _, cmd in ipairs(view.backend.available_commands or {}) do
      if cmd.name == "compact" then native_compact = true end
    end
  end
  return view
    and (native_compact or local_compact)
    and not view:has_active_prompt_turn(),
    view
end

---Open model dialog.
function PromptView:open_model_dialog()
  if self.backend and self.backend.session_config then self:open_session_settings(); return end
  self.agent:set_loading(true)
  self:refresh()
  self.backend:list_models(self.agent, function(ok, err, models)
    if self.closed then return end
    self.agent:set_loading(false)
    self:refresh()
    if not ok then
      core.error("Assistant: could not list models: %s", err or "unknown error")
      return
    end
    if not models or #models == 0 then
      core.warn("Assistant: no models reported by %s", self.agent.display_name or self.agent.name)
      return
    end
    local reasoning_options = self.agent.reasoning_options and function(model) return self.agent:reasoning_options(model) end
    local dialog = ModelDialog(models, self.agent.model, self.agent:display_reasoning_effort(), reasoning_options)
    self.model_dialog = dialog
    dialog.on_submit = function(_, model, reasoning_effort)
      self.agent.model = model
      self.agent.reasoning_effort = reasoning_effort
      self.agent.reasoning_effort_inherited = false
      if self.agent.configure_provider then self.agent:configure_provider({}) end
      self.conversation.model = model
      self.conversation.reasoning_effort = reasoning_effort
      self.conversation:touch()
      self.conversation:save_delta()
      self:refresh()
    end
    dialog:show()
  end)
end

---Show all server-provided ACP session selectors, not only models.
function PromptView:open_session_settings()
  if not self.backend.session_config then return end
  self.backend:session_config(self.agent, self.conversation, function(ok, err, options)
    if self.closed then return end
    if not ok then core.error("Assistant: %s", err); return end
    if #options == 0 then core.warn("Assistant: agent did not report session settings"); return end
    self:refresh()
    local Dialog = require "plugins.assistant.ui.acpconfigdialog"
    self.session_config_dialog = Dialog(options, function(id, value, done)
      self.backend:set_session_config(self.agent, self.conversation, id, value, function(success, problem)
        self.collaboration_modes = nil
        self:refresh()
        done(success, problem, self.agent.session_config_options or self.agent.acp_config_options or {})
      end)
    end)
    self.session_config_dialog:show()
  end)
end

function PromptView:show_agent_commands(prefix)
  return require("plugins.assistant.ui.acpinteraction").commands(self, prefix, function(text)
    set_doc_text(self.prompt_doc, text)
    core.set_active_view(self.prompt)
  end)
end

function PromptView:slash_command_prefix()
  if core.active_view ~= self.prompt or self.interaction_current then return nil end
  return get_text(self.prompt_doc):match("^/([%w_-]*)$")
end

---Update update.
function PromptView:update()
  if not PromptView.super.update(self) then return end
  if self.provider_queue_refresh and self.interaction_current
    and self.interaction_current.request.id == "codex-provider-queue"
    and not self.backend.active and self.provider_queue_revision ~= (self.backend.queue_revision or 0) then
    self.provider_queue_refresh()
  end
  self:ensure_conversation_title()
  self:drain_prompt_queue()
  local pos = self:get_position()
  local size = self:get_size()
  local padding = style.padding.x
  local toolbar_y = style.padding.y
  local left = padding
  local right = size.x - padding
  self.title:set_label(self:get_name())
  self.mode_select:update_size_position()

  local button_gap = math.max(style.padding.x / 2, 6 * SCALE)
  local mode_select_h = self.mode_select:is_visible() and widget_height(self.mode_select) or 0
  if mode_select_h > 0 then
    self.model_button:set_size(nil, mode_select_h)
    self.configure_button:set_size(nil, mode_select_h)
    self.cancel_button:set_size(nil, mode_select_h)
    self.compact_button:set_size(nil, mode_select_h)
  end
  local button_h = math.max(
    widget_height(self.model_button),
    widget_height(self.configure_button),
    widget_height(self.cancel_button),
    self.compact_button:is_visible() and widget_height(self.compact_button) or 0,
    mode_select_h
  )
  local title_h = widget_height(self.title)
  local toolbar_h = math.max(button_h, title_h)
  local title_y = toolbar_y + math.max(0, (toolbar_h - title_h) / 2)
  local button_y = toolbar_y + math.max(0, (toolbar_h - button_h) / 2)

  local x = right
  if self.compact_button:is_visible() then
    x = x - widget_width(self.compact_button)
    self.compact_button:set_position(x, button_y)
    x = x - button_gap
  end
  x = x - widget_width(self.cancel_button)
  self.cancel_button:set_position(x, button_y)
  x = x - button_gap - widget_width(self.model_button)
  self.model_button:set_position(x, button_y)
  x = x - button_gap - widget_width(self.configure_button)
  self.configure_button:set_position(x, button_y)

  self.title:set_position(left, title_y)
  local title_width = self.title:get_content_size()
  self.title:set_size(title_width, title_h)
  local status_x = self.title:get_right() + padding
  self.status:set_position(status_x, title_y)
  if self.mode_select:is_visible() then
    local available = x - status_x - padding
    local mode_w = math.min(220 * SCALE, math.max(110 * SCALE, available * 0.45))
    self.mode_select:set_size(mode_w)
    self.mode_select:update_size_position()
    local mode_x = x - mode_w - button_gap
    self.mode_select:set_position(mode_x, button_y)
    self.title:set_size(math.min(title_width, math.max(0, mode_x - left - padding)), title_h)
    status_x = self.title:get_right() + padding
    self.status:set_position(status_x, title_y)
    self.status:set_size(math.max(0, mode_x - status_x - padding), title_h)
  else
    self.title:set_size(math.min(title_width, math.max(0, x - left - padding)), title_h)
    status_x = self.title:get_right() + padding
    self.status:set_position(status_x, title_y)
    self.status:set_size(math.max(0, x - status_x - padding), title_h)
  end

  self.line:set_position(0, toolbar_y + toolbar_h + style.padding.y)
  self.line:set_size(size.x, nil)
  local prompt_height = (config.plugins.assistant and config.plugins.assistant.prompt_height) or 140
  if self.request_panel:is_visible() then
    prompt_height = math.min(prompt_height, math.max(36 * SCALE, size.y * 0.16))
  end
  local activity_height = math.max(
    widget_height(self.activity),
    widget_height(self.insert_file_button),
    widget_height(self.insert_project_file_button),
    widget_height(self.send_button),
    widget_height(self.clear_button),
    style.padding.y * 2
  )
  local top = self.line:get_bottom() + style.padding.y
  local bottom_padding = style.padding.y
  local bottom = size.y - bottom_padding
  local prompt_y = bottom - prompt_height
  local activity_y = prompt_y - activity_height - style.padding.y
  local transcript_bottom = activity_y - style.padding.y
  if self.queue_panel:is_visible() then
    local height = math.min(self.queue_panel:preferred_height(), math.max(0, (transcript_bottom - top) * 0.3))
    self.queue_panel:set_position(0, transcript_bottom - height)
    self.queue_panel:set_size(size.x, height)
    self.queue_panel:update()
    transcript_bottom = transcript_bottom - height - style.padding.y
  end
  if self.request_panel:is_visible() then
    local available = math.max(0, transcript_bottom - top)
    self.request_panel:set_size(size.x)
    local height = math.min(self.request_panel:preferred_height(), math.max(0, available - 60 * SCALE))
    self.request_panel:set_position(0, transcript_bottom - height)
    self.request_panel:set_size(size.x, height)
    self.request_panel:update()
    transcript_bottom = transcript_bottom - height - style.padding.y
  end
  local transcript_height = math.max(0, transcript_bottom - top)

  self.transcript.position.x = pos.x
  self.transcript.position.y = pos.y + top
  self.transcript.size.x = math.max(10, size.x)
  self.transcript.size.y = transcript_height
  self.raw_transcript.position.x = self.transcript.position.x
  self.raw_transcript.position.y = self.transcript.position.y
  self.raw_transcript.size.x = self.transcript.size.x
  self.raw_transcript.size.y = self.transcript.size.y
  if self.transcript_mode == "raw" then
    update_raw_transcript_wrapping(self)
  end

  local clear_x = right - widget_width(self.clear_button)
  local clear_y = activity_y + math.max(0, (activity_height - widget_height(self.clear_button)) / 2)
  self.clear_button:set_position(clear_x, clear_y)

  local send_x = clear_x - button_gap - widget_width(self.send_button)
  local send_y = activity_y + math.max(0, (activity_height - widget_height(self.send_button)) / 2)
  self.send_button:set_position(send_x, send_y)

  local project_file_x = send_x - button_gap - widget_width(self.insert_project_file_button)
  local project_file_y = activity_y + math.max(0, (activity_height - widget_height(self.insert_project_file_button)) / 2)
  self.insert_project_file_button:set_position(project_file_x, project_file_y)

  local file_x = project_file_x - button_gap - widget_width(self.insert_file_button)
  local file_y = activity_y + math.max(0, (activity_height - widget_height(self.insert_file_button)) / 2)
  self.insert_file_button:set_position(file_x, file_y)

  self.activity:set_position(left, activity_y + math.max(0, (activity_height - widget_height(self.activity)) / 2))
  self.activity:set_size(math.max(10, file_x - left - padding), widget_height(self.activity))

  self.prompt.position.x = pos.x
  self.prompt.position.y = pos.y + prompt_y
  self.prompt.size.x = math.max(10, size.x)
  self.prompt.size.y = prompt_height

  local activity, active = animated_status_label(self:get_display_status())
  if self.activity.label ~= activity then
    self.activity:set_label(activity)
    core.redraw = true
  end
  if active then
    if core.request_update then
      local now = system.get_time()
      core.request_update(.5 - now % .5)
    else
      core.redraw = true
    end
  end
  if self.pending_streaming_transcript_text then
    local last = self.last_streaming_transcript_refresh or 0
    local remaining = last + STREAMING_TRANSCRIPT_REFRESH_INTERVAL - system.get_time()
    if remaining <= 0 then
      self:flush_streaming_transcript()
    elseif core.request_update then
      core.request_update(remaining)
    end
  end
  self:get_transcript_view():update()
  if self.transcript_mode == "rendered" and self.transcript
    and self.streaming_transcript_manual_scroll
    and view_is_at_bottom(self.transcript)
  then
    self.streaming_transcript_follow_bottom = true
    self.streaming_transcript_manual_scroll = nil
  end
  if self.scroll_transcript_to_bottom_once then
    scroll_view_to_bottom(self:get_transcript_view())
    self.scroll_transcript_to_bottom_once = false
  end
  self:flush_deferred_transcript_update()
  self:update_transcript_follow_state()
  self.prompt:update()
  self.mode_select:update()
end

---Draw the view contents.
function PromptView:draw()
  if PromptView.super.draw(self) then
    self:get_transcript_view():draw()
    self.prompt:draw()
  end
end

---Handle on text input.
function PromptView:on_text_input(text)
  self.prompt:on_text_input(text)
  return true
end

---Handle on ime text editing.
function PromptView:on_ime_text_editing(...)
  self.prompt:on_ime_text_editing(...)
  return true
end

---Handle on mouse pressed.
function PromptView:on_mouse_pressed(button, x, y, clicks)
  if self.request_panel:is_visible() and self.request_panel:mouse_on_top(x, y) then
    return PromptView.super.on_mouse_pressed(self, button, x, y, clicks)
  end
  if self.mode_select:is_visible() and self.mode_select:mouse_on_top(x, y) then
    return PromptView.super.on_mouse_pressed(self, button, x, y, clicks)
  end
  local transcript_view = self:get_transcript_view()
  if contains(self.prompt, x, y) then
    self.focused_child = self.prompt
    core.set_active_view(self.prompt)
    if self.prompt:on_mouse_pressed(button, x, y, clicks) then
      return true
    end
    return
  elseif contains(transcript_view, x, y) then
    self.focused_child = transcript_view
    core.set_active_view(transcript_view)
    if button == "right" then
      local menu = self.transcript_mode == "raw" and PromptView.raw_transcript_menu or PromptView.transcript_menu
      local handled = menu:on_mouse_pressed(button, x, y, clicks)
      if handled then return true end
    end
    if transcript_view:on_mouse_pressed(button, x, y, clicks) then
      return true
    end
    if self.transcript_mode ~= "raw" then
      return true
    end
    return
  end
  if PromptView.super.on_mouse_pressed(self, button, x, y, clicks) then
    return true
  end
end

---Handle on mouse released.
function PromptView:on_mouse_released(button, x, y)
  PromptView.super.on_mouse_released(self, button, x, y)
  self.prompt:on_mouse_released(button, x, y)
  self:get_transcript_view():on_mouse_released(button, x, y)
end

---Handle on mouse moved.
function PromptView:on_mouse_moved(x, y, dx, dy)
  local transcript_view = self:get_transcript_view()
  local processed = PromptView.super.on_mouse_moved(self, x, y, dx, dy)
  if contains(self.prompt, x, y) or self.prompt:scrollbar_dragging() then
    self.prompt:on_mouse_moved(x, y, dx, dy)
    self.cursor = self.prompt.cursor or "arrow"
  else
    self.prompt:on_mouse_left()
  end
  if contains(transcript_view, x, y) or transcript_view:scrollbar_dragging() then
    transcript_view:on_mouse_moved(x, y, dx, dy)
    if contains(transcript_view, x, y)
      and transcript_view.get_link_at
      and transcript_view:get_link_at(x, y)
    then
      transcript_view.cursor = "hand"
    end
    self.cursor = transcript_view.cursor or "arrow"
  else
    transcript_view:on_mouse_left()
  end
  if not (contains(self.prompt, x, y) or contains(transcript_view, x, y)) then
    self.cursor = "arrow"
  end
  if self.prompt:scrollbar_dragging() or transcript_view:scrollbar_dragging() then
    if transcript_view == self.transcript and transcript_view:scrollbar_dragging() then
      if view_is_at_bottom(transcript_view) then
        self.streaming_transcript_follow_bottom = true
        self.streaming_transcript_manual_scroll = nil
      else
        self.streaming_transcript_follow_bottom = false
        self.streaming_transcript_manual_scroll = true
      end
      self:flush_deferred_transcript_update()
    end
    return true
  end
  return processed
end

---Handle on mouse left.
function PromptView:on_mouse_left()
  PromptView.super.on_mouse_left(self)
  self.prompt:on_mouse_left()
  self.transcript:on_mouse_left()
  self.raw_transcript:on_mouse_left()
  self.cursor = "arrow"
end

---Handle on mouse wheel.
function PromptView:on_mouse_wheel(y, x)
  if zoom_modifier_pressed() then return false end
  local mx = core.root_view and core.root_view.mouse and core.root_view.mouse.x or 0
  local my = core.root_view and core.root_view.mouse and core.root_view.mouse.y or 0
  local transcript_view = self:get_transcript_view()
  if keymap.modkeys["shift"] then
    x = y
    y = 0
  end
  if contains(self.prompt, mx, my) then
    if y and y ~= 0 then
      self.prompt.scroll.to.y = self.prompt.scroll.to.y + y * -config.mouse_wheel_scroll
    end
    if x and x ~= 0 then
      self.prompt.scroll.to.x = self.prompt.scroll.to.x + x * -config.mouse_wheel_scroll
    end
    return true
  end
  if contains(transcript_view, mx, my) then
    if y and y ~= 0 then
      transcript_view.scroll.to.y = transcript_view.scroll.to.y + y * -config.mouse_wheel_scroll
      if transcript_view == self.transcript and scroll_target_is_at_bottom(transcript_view) then
        self.streaming_transcript_follow_bottom = true
        self.streaming_transcript_manual_scroll = nil
      elseif transcript_view == self.transcript then
        self.streaming_transcript_follow_bottom = false
        self.streaming_transcript_manual_scroll = true
      end
      if transcript_view == self.transcript then
        self:flush_deferred_transcript_update()
      end
    end
    if x and x ~= 0 then
      transcript_view.scroll.to.x = transcript_view.scroll.to.x + x * -config.mouse_wheel_scroll
    end
    return true
  end
  return PromptView.super.on_mouse_wheel(self, y, x)
end

---Handle on scale change.
function PromptView:on_scale_change(...)
  PromptView.super.on_scale_change(self, ...)
  self.prompt:on_scale_change(...)
  self.transcript:on_scale_change(...)
  self.raw_transcript:on_scale_change(...)
end

---Handle on touch pressed.
function PromptView:on_touch_pressed(...)
  PromptView.super.on_touch_pressed(self, ...)
  self.prompt:on_touch_pressed(...)
  self:get_transcript_view():on_touch_pressed(...)
end

---Handle on touch released.
function PromptView:on_touch_released(...)
  PromptView.super.on_touch_released(self, ...)
  self.prompt:on_touch_released(...)
  self:get_transcript_view():on_touch_released(...)
end

---Handle on touch moved.
function PromptView:on_touch_moved(...)
  PromptView.super.on_touch_moved(self, ...)
  self.prompt:on_touch_moved(...)
  local transcript_view = self:get_transcript_view()
  transcript_view:on_touch_moved(...)
  if transcript_view == self.transcript then
    if scroll_target_is_at_bottom(transcript_view) then
      self.streaming_transcript_follow_bottom = true
      self.streaming_transcript_manual_scroll = nil
    else
      self.streaming_transcript_follow_bottom = false
      self.streaming_transcript_manual_scroll = true
    end
    self:flush_deferred_transcript_update()
  end
end

PromptView.transcript_menu:register(
  function()
    local view = PromptView.active_conversation_view()
    if not view then return nil end
    return view.focused_child == view.transcript and view or nil
  end, {
    { text = "View Raw Markdown", command = "assistant-conversation:view-raw-markdown" },
    { text = "View Raw Responses", command = "assistant-conversation:view-raw-responses" }
  }
)

PromptView.raw_transcript_menu:register(
  function()
    local view = PromptView.active_conversation_view()
    if not view then return nil end
    return view.focused_child == view.raw_transcript and view or nil
  end, {
    { text = "View Rendered", command = "assistant-conversation:view-rendered-markdown" },
    { text = "View Raw Responses", command = "assistant-conversation:view-raw-responses" }
  }
)

return PromptView
