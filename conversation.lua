local core = require "core"
local common = require "core.common"
local config = require "core.config"
local storage = require "core.storage"
local Journal = require "plugins.assistant.session_journal"
local History = require "plugins.assistant.session_history"
local jsonutil = require "plugins.assistant.jsonutil"
local permission = require "plugins.assistant.permission"
local Tool = require "plugins.assistant.tool"
local Object = require "core.object"

---Project-local assistant conversation state and persistence.
---
---A conversation owns the ordered transcript, project context snapshot,
---provider usage, local compaction metadata, raw provider logs, and session
---approval state. It also converts the local transcript to provider messages
---and rendered Markdown.
---@class assistant.Conversation : core.object
---@field id string
---@field title string
---@field project_dir string
---@field agent string
---@field backend string
---@field model string|nil
---@field collaboration_mode string|nil
---@field local_compaction table|nil
---@field assistant_plan table|nil
---@field codex_thread_id string|nil
---@field acp_session_id string|nil
---@field options table
---@field status string
---@field usage table|nil
---@field approved_command_prefixes string[]
---@field approved_tools string[]
---@field messages table[]
---@field project_instructions string|nil
---@field memories table[]
---@field context_snapshot table|nil
---@field instruction_context table|nil Last-sent assistant and project instruction text.
---@field environment_context table|nil
---@field super core.object
local Conversation = Object:extend()
local FILE_CHUNK_SIZE = 64 * 1024

Conversation.SESSION_SUBDIR = ".pragtical" .. PATHSEP .. "assistant" .. PATHSEP .. "sessions"
Conversation.MEMORY_SUBDIR = ".pragtical" .. PATHSEP .. "assistant" .. PATHSEP .. "memories"
Conversation.LOG_SUBDIR = ".pragtical" .. PATHSEP .. "assistant" .. PATHSEP .. "logs"
Conversation.ASSISTANT_SUBDIR = ".pragtical" .. PATHSEP .. "assistant"
Conversation.CONVERSATIONS_INDEX = "conversations_index.lua"
Conversation.MEMORIES_INDEX = "memories_index.lua"

local VALID_ROLES = {
  system = true,
  developer = true,
  assistant = true,
  user = true,
  activity = true,
  tool_call = true,
  tool_result = true,
  error = true
}

---Handle now.
local function now()
  return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

---Handle yield ui.
local function yield_ui()
  if coroutine.isyieldable() then
    core.redraw = true
    coroutine.yield()
  end
end

---Read file.
local function read_file(path)
  local fp = io.open(path, "rb")
  if not fp then return nil end
  local chunks = {}
  local total = 0
  while true do
    local chunk = fp:read(FILE_CHUNK_SIZE)
    if not chunk then break end
    table.insert(chunks, chunk)
    total = total + #chunk
    if total >= 1024 * 1024 then
      total = 0
      yield_ui()
    end
  end
  fp:close()
  yield_ui()
  return table.concat(chunks)
end

---Map existing persistence paths onto core.storage without moving saved data.
local function storage_location(path)
  local directory = common.dirname(path)
  return common.basename(directory), common.basename(path), common.dirname(directory)
end

---Load structured state through the editor's data-only project storage.
---@param path string
---@return table|nil value
---@return string? error
local function load_table(path)
  local value, err = storage.load(storage_location(path))
  if type(value) ~= "table" then return nil, err end
  return value
end

---Save structured state through the editor's storage API.
---@param path string
---@param value table|number
---@return boolean
local function write_table(path, value)
  local module, key, directory = storage_location(path)
  return storage.save(module, key, value, directory)
end

local function stored_keys(directory)
  return storage.keys(common.basename(directory), common.dirname(directory))
end

---Handle sanitize id.
local function sanitize_id(text)
  text = tostring(text or ""):gsub("[^%w%._%-]", "-")
  text = text:gsub("%-+", "-"):gsub("^%-", ""):gsub("%-$", "")
  return text ~= "" and text or nil
end

---Handle make id.
local function make_id()
  return string.format(
    "%s-%06x",
    os.date("!%Y%m%d%H%M%S"),
    math.random(0, 0xffffff)
  )
end

---Handle project dir or default.
local function project_dir_or_default(project_dir)
  if project_dir and project_dir ~= "" then
    return common.normalize_path(project_dir) or project_dir
  end
  return core.root_project() and core.root_project().path or "."
end

---Handle mkdirp.
local function mkdirp(path)
  local info = system.get_file_info(path)
  if info and info.type == "dir" then return true end
  local ok, err = common.mkdirp(path)
  if not ok then
    core.error("Assistant: could not create directory %s: %s", path, err)
  end
  return ok
end

---Handle split lines.
local function split_lines(text)
  local lines = {}
  local count = 0
  for line in ((text or "") .. "\n"):gmatch("(.-)\n") do
    table.insert(lines, line)
    count = count + 1
    if count % 200 == 0 then yield_ui() end
  end
  return lines
end

---Handle markdown quote.
local function markdown_quote(text)
  local lines = split_lines(text)
  for i, line in ipairs(lines) do
    lines[i] = "> " .. line
  end
  return table.concat(lines, "\n")
end

---Handle display limited.
local function display_limited(text, limit)
  text = tostring(text or "")
  limit = limit or 12000
  if #text <= limit then return text end
  return text:sub(1, limit) .. "\n\n... truncated for transcript ..."
end

---Handle fenced.
local function fenced(text, language)
  text = display_limited(text)
  return "```" .. (language or "text") .. "\n" .. text .. "\n```"
end

---Handle apply patch markdown.
local function apply_patch_markdown(msg)
  local call = msg.meta and msg.meta.call
  local patch = call and call.arguments and call.arguments.patch
  if call and call.name == "apply_patch" and type(patch) == "string" and patch ~= "" then
    return table.concat({
      "## Tool call",
      "",
      "Tool: `apply_patch`",
      "",
      "Arguments:",
      "",
      fenced(patch, "diff")
    }, "\n")
  end
end

---Handle verbose tool calling.
local function verbose_tool_calling()
  local conf = config.plugins and config.plugins.assistant or {}
  return conf.verbose_tool_calling == true
end

---Return whether activity messages should render as full sections.
---@return boolean
local function verbose_activity()
  local conf = config.plugins and config.plugins.assistant or {}
  return conf.verbose_activity == true
end

---Return the first captured field from an activity body.
---@param text string
---@param name string
---@return string|nil
local function activity_field(text, name)
  return tostring(text or ""):match("\n" .. name .. ":%s*`([^`\n]+)`")
    or tostring(text or ""):match("^" .. name .. ":%s*`([^`\n]+)`")
    or tostring(text or ""):match("\n" .. name .. ":%s*([^\n]+)")
    or tostring(text or ""):match("^" .. name .. ":%s*([^\n]+)")
end

---Return the first fenced diff block in an activity body.
---@param text string
---@return string|nil
local function activity_diff(text)
  return tostring(text or ""):match("```diff\n.-\n```")
end

---Return the first backticked line after an activity heading.
---@param text string
---@return string|nil
local function activity_first_ticked_line(text)
  for line in (tostring(text or "") .. "\n"):gmatch("(.-)\n") do
    local value = line:match("^`([^`]+)`%s*$")
    if value then return value end
  end
end

---Append a status suffix.
---@param status string|nil
---@return string
local function activity_status(status)
  status = tostring(status or "")
  return status ~= "" and " (" .. status .. ")" or ""
end

---Wrap an activity target in backticks, or link existing files.
---@param value string|nil
---@param fallback string
---@param project_dir string|nil
---@return string
local function activity_target(value, fallback, project_dir)
  value = tostring(value or "")
  return Tool.file_link_or_ticked(value, { project_dir = project_dir }, fallback)
end

---Return fallback compact Markdown for an activity message.
---@param msg table
---@param project_dir string|nil
---@return string
local function compact_activity_markdown(msg, project_dir)
  local text = tostring(msg and msg.message or "")
  if text == "" then return nil end
  if msg.meta and msg.meta.compact_activity_markdown then
    return tostring(msg.meta.compact_activity_markdown)
  end

  local reasoning = text:match("^Reasoning%s*\n\n(.*)$")
  if reasoning then return "## Reasoning\n\n" .. reasoning end
  if not text:find("\n", 1, true) and text:match("^[%w%s]+$") then return "**" .. text .. "**" end

  local status = activity_field(text, "Status")
  local reason = activity_field(text, "Reason")
  local explanation = reason and ("Reason: " .. reason .. "\n\n") or ""
  local tool = activity_field(text, "Tool")
  local _, fenced_command = text:match("\n(`+)sh\n(.-)\n%1")
  local command = fenced_command or activity_field(text, "Command") or activity_first_ticked_line(text)
  local cwd = activity_field(text, "Cwd")
  local path = activity_field(text, "Path") or activity_first_ticked_line(text)
  local url = activity_field(text, "URL")
  local diff = activity_diff(text)

  if text:find("^Running command", 1, false) then
    if tool then
      local line = "**Running command**"
      if cwd and cwd ~= "" then line = line .. " in " .. Tool.ticked(cwd) end
      if tool == "exec_command" then
        return line .. activity_status(status) .. ":\n\n" .. explanation .. Tool.fenced(command or "command", "sh")
      end
      return line .. ": " .. Tool.ticked(command or "command") .. activity_status(status)
    end
    return "**Running**:" .. activity_status(status) .. "\n\n" .. explanation .. Tool.fenced(command or "command", "sh")
  end

  if text:find("^Editing files", 1, false) then
    local label = tool and "**Patching**: " or "**Editing**: "
    local line = label .. activity_target(path, "file", project_dir) .. activity_status(status)
    return diff and (line .. "\n\n" .. diff) or line
  end

  if text:find("^Inspecting project", 1, false) then
    if tool == "read" then
      return "**Reading**: " .. activity_target(path, "path", project_dir) .. activity_status(status)
    end
    local target = path or activity_field(text, "Directory") or activity_field(text, "Query")
    local directory = activity_field(text, "Directory")
    local rendered = directory
      and Tool.relative_path_or_ticked(target, { project_dir = project_dir }, "target")
      or activity_target(target, "target", project_dir)
    return "**Inspecting project**: " .. rendered .. activity_status(status)
  end

  if text:find("^Searching web", 1, false) then
    return "**Searching web**: " .. tostring(url or "web") .. activity_status(status)
  end

  if text:find("^Calling tool", 1, false) then
    if tool == "time" then return "**Checking Time**:" .. activity_status(status) end
    return "**Calling " .. tostring(tool or "tool") .. "**:" .. activity_status(status)
  end

  local title = text:match("^([^\n]+)\n.+$")
  if title and (path or status) and not title:find(": ", 1, true) then
    local target = path and path ~= "" and (" " .. activity_target(path, "file", project_dir)) or ""
    local line = "**" .. title .. "**:" .. target .. activity_status(status)
    if fenced_command then return line .. "\n\n" .. explanation .. Tool.fenced(fenced_command, "sh") end
    return diff and (line .. "\n\n" .. diff) or line
  end

  local thinking = text:match("^Thinking:%s*(.*)$")
  if thinking then return "**Thinking**: " .. thinking end

  local permission_title, permission_body = text:match("^Permission requested:%s*([^\n]+)\n?(.*)$")
  if permission_title then
    local command_text = tostring(permission_body or ""):match("`([^`]+)`")
    if command_text then return "**Permission requested**: Run `" .. command_text .. "`" end
    return "**Permission requested**: " .. permission_title
  end

  local first, rest = text:match("^([^\n:]+):%s*(.*)$")
  if first and rest and rest ~= "" then return "**" .. first .. "**: " .. rest end
  first, rest = text:match("^([^\n]+)\n\n(.*)$")
  if first and rest and rest ~= "" then return "**" .. first .. "**: " .. rest end
  return "**Activity**: " .. text
end

---Handle sessions dir.
---@param project_dir string|nil
---@return string
function Conversation.sessions_dir(project_dir)
  return project_dir_or_default(project_dir) .. PATHSEP .. Conversation.SESSION_SUBDIR
end

---Handle assistant dir.
---@param project_dir string|nil
---@return string
function Conversation.assistant_dir(project_dir)
  return project_dir_or_default(project_dir) .. PATHSEP .. Conversation.ASSISTANT_SUBDIR
end

---Handle memories dir.
---@param project_dir string|nil
---@return string
function Conversation.memories_dir(project_dir)
  return project_dir_or_default(project_dir) .. PATHSEP .. Conversation.MEMORY_SUBDIR
end

---Handle logs dir.
---@param project_dir string|nil
---@return string
function Conversation.logs_dir(project_dir)
  return project_dir_or_default(project_dir) .. PATHSEP .. Conversation.LOG_SUBDIR
end

---Handle session path.
---@param project_dir string|nil
---@param id string
---@return string
function Conversation.session_path(project_dir, id)
  return Conversation.sessions_dir(project_dir) .. PATHSEP .. assert(sanitize_id(id), "invalid session id") .. ".lua"
end

local function history_module(id)
  return assert(sanitize_id(id), "invalid session id") .. ".history"
end

---Directory for pending incremental session data.
---@param project_dir string|nil
---@param id string
---@return string
function Conversation.journal_dir(project_dir, id)
  return Conversation.sessions_dir(project_dir) .. PATHSEP
    .. assert(sanitize_id(id), "invalid session id") .. ".pending"
end

---Path for pending incremental session data.
---@param project_dir string|nil
---@param id string
---@return string
function Conversation.journal_path(project_dir, id)
  return Conversation.journal_dir(project_dir, id) .. PATHSEP .. "data" .. PATHSEP .. "journal.lua"
end

---Remove pending incremental session data.
---@param project_dir string|nil
---@param id string
local function clear_journal(project_dir, id)
  local directory = Conversation.journal_dir(project_dir, id)
  if not system.get_file_info(directory) then return end
  storage.clear("data", nil, directory)
  os.remove(directory)
end

---Handle raw responses path.
---@param project_dir string|nil
---@param id string
---@return string
function Conversation.raw_responses_path(project_dir, id)
  return Conversation.sessions_dir(project_dir) .. PATHSEP .. assert(sanitize_id(id), "invalid session id") .. ".raw.jsonl"
end

---Handle log path.
---@param project_dir string|nil
---@param name string
---@return string
function Conversation.log_path(project_dir, name)
  return Conversation.logs_dir(project_dir) .. PATHSEP .. assert(sanitize_id(name), "invalid log name") .. ".log"
end

---Handle memory path.
---@param project_dir string|nil
---@param id string
---@return string
function Conversation.memory_path(project_dir, id)
  return Conversation.memories_dir(project_dir) .. PATHSEP .. assert(sanitize_id(id), "invalid memory id") .. ".lua"
end

---Handle conversations index path.
---@param project_dir string|nil
---@return string
function Conversation.conversations_index_path(project_dir)
  return Conversation.assistant_dir(project_dir) .. PATHSEP .. Conversation.CONVERSATIONS_INDEX
end

---Handle memories index path.
---@param project_dir string|nil
---@return string
function Conversation.memories_index_path(project_dir)
  return Conversation.assistant_dir(project_dir) .. PATHSEP .. Conversation.MEMORIES_INDEX
end

---Return item ids for lua files in a persistence directory.
---@param dir string
---@return table<string, boolean> ids
---@return integer count
local function lua_file_ids(dir)
  local ids = {}
  local count = 0
  for _, filename in ipairs(stored_keys(dir)) do
    local id = filename:match("^(.*)%.lua$")
    if id then
      ids[id] = true
      count = count + 1
    end
  end
  return ids, count
end

---Return whether an index has exactly the same ids as the item files.
---@param index table|nil
---@param dir string
---@return boolean valid
local function index_matches_files(index, dir)
  if type(index) ~= "table" or index.version ~= 1 or type(index.items) ~= "table" then
    return false
  end
  local file_ids, file_count = lua_file_ids(dir)
  local index_ids = {}
  local index_count = 0
  for _, item in ipairs(index.items) do
    local id = type(item) == "table" and item.id and sanitize_id(item.id)
    if not id or index_ids[id] or not file_ids[id] then return false end
    index_ids[id] = true
    index_count = index_count + 1
  end
  if index_count ~= file_count then return false end
  for id in pairs(file_ids) do
    if not index_ids[id] then return false end
  end
  return true
end

---Write an index file.
---@param project_dir string
---@param path string
---@param items table[]
---@return boolean
local function write_index(project_dir, path, items)
  return write_table(path, {
    version = 1,
    updated_at = now(),
    items = items or {}
  })
end

---Return list metadata for a saved conversation.
---@param state table
---@return table
local function conversation_index_item(state)
  return {
    id = state.id,
    title = state.title,
    project_dir = state.project_dir,
    agent = state.agent,
    backend = state.backend,
    model = state.model,
    reasoning_effort = state.reasoning_effort,
    collaboration_mode = state.collaboration_mode,
    created_at = state.created_at,
    updated_at = state.updated_at,
    codex_thread_id = state.codex_thread_id,
    acp_session_id = state.acp_session_id
  }
end

---Return list metadata for a saved memory.
---@param item table
---@return table
local function memory_index_item(item)
  local content = tostring(item.content or "")
  return {
    id = item.id,
    title = item.title,
    preview = content:sub(1, 200),
    created_at = item.created_at,
    updated_at = item.updated_at,
    meta = item.meta
  }
end

---Sort conversation index items newest first.
---@param items table[]
local function sort_conversation_items(items)
  table.sort(items, function(a, b)
    return tostring(a.updated_at or "") > tostring(b.updated_at or "")
  end)
end

---Sort memory index items newest first.
---@param items table[]
local function sort_memory_items(items)
  table.sort(items, function(a, b)
    return tostring(a.updated_at or a.created_at or "") > tostring(b.updated_at or b.created_at or "")
  end)
end

---Upsert one index item.
---@param project_dir string
---@param index_path string
---@param item table
---@param sorter fun(items: table[])
---@return boolean
local function upsert_index_item(project_dir, index_path, item, sorter)
  local index = load_table(index_path)
  local items = type(index) == "table" and type(index.items) == "table" and index.items or {}
  local id = item and item.id and sanitize_id(item.id)
  if not id then return false end
  local replaced = false
  for index_item, existing in ipairs(items) do
    local existing_id = existing and existing.id
    if existing_id and sanitize_id(existing_id) == id then
      items[index_item] = item
      replaced = true
      break
    end
  end
  if not replaced then table.insert(items, item) end
  sorter(items)
  return write_index(project_dir, index_path, items)
end

---Remove one index item.
---@param project_dir string
---@param index_path string
---@param id string
---@param sorter fun(items: table[])
---@return boolean
local function remove_index_item(project_dir, index_path, id, sorter)
  local index = load_table(index_path)
  local items = type(index) == "table" and type(index.items) == "table" and index.items or {}
  id = id and sanitize_id(id)
  if not id then return false end
  for item_index = #items, 1, -1 do
    local existing_id = items[item_index] and items[item_index].id
    if existing_id and sanitize_id(existing_id) == id then
      table.remove(items, item_index)
    end
  end
  sorter(items)
  return write_index(project_dir, index_path, items)
end

---Rebuild an index by loading all item files in a directory.
---@param project_dir string
---@param item_dir string
---@param index_path string
---@param mapper fun(item: table): table
---@param sorter fun(items: table[])
---@param loader? fun(path: string): table|nil
---@return table[] items
local function rebuild_index(project_dir, item_dir, index_path, mapper, sorter, loader)
  local items = {}
  for _, filename in ipairs(stored_keys(item_dir)) do
    if filename:match("%.lua$") then
      local decoded = (loader or load_table)(item_dir .. PATHSEP .. filename)
      if type(decoded) == "table" then
        table.insert(items, mapper(decoded))
      end
    end
  end
  sorter(items)
  write_index(project_dir, index_path, items)
  return items
end

---Read project instructions.
---@param project_dir string|nil
---@return string|nil
function Conversation.read_project_instructions(project_dir)
  return read_file(project_dir_or_default(project_dir) .. PATHSEP .. "AGENTS.md")
end

---Load memory.
---@param project_dir string|nil
---@param id string
---@return table|nil memory
function Conversation.load_memory(project_dir, id)
  id = id and sanitize_id(id)
  if not id then return nil end
  local decoded = load_table(Conversation.memory_path(project_dir, id))
  if type(decoded) ~= "table" then return nil end
  decoded.id = decoded.id or id
  return decoded
end

---List memories.
---@param project_dir string|nil
---@param options table|nil
---@return table[] memories
function Conversation.list_memories(project_dir, options)
  project_dir = project_dir_or_default(project_dir)
  local dir = Conversation.memories_dir(project_dir)
  local index_path = Conversation.memories_index_path(project_dir)
  if options and options.metadata_only then
    local index = load_table(index_path)
    if index_matches_files(index, dir) then return index.items end
    return rebuild_index(project_dir, dir, index_path, memory_index_item, sort_memory_items)
  end
  local result = {}
  for _, filename in ipairs(stored_keys(dir)) do
    if filename:match("%.lua$") then
      local decoded = load_table(dir .. PATHSEP .. filename)
      if type(decoded) == "table" then
        table.insert(result, decoded)
      end
    end
  end
  table.sort(result, function(a, b)
    return tostring(a.updated_at or a.created_at or "") > tostring(b.updated_at or b.created_at or "")
  end)
  return result
end

---Add memory.
---@param project_dir string|nil
---@param title string
---@param content string
---@return table|nil memory
function Conversation.add_memory(project_dir, title, content)
  project_dir = project_dir_or_default(project_dir)
  local item = {
    id = make_id(),
    title = title or "Memory",
    content = content or "",
    created_at = now(),
    updated_at = now()
  }
  local ok = write_table(Conversation.memory_path(project_dir, item.id), item)
  if ok then
    upsert_index_item(
      project_dir,
      Conversation.memories_index_path(project_dir),
      memory_index_item(item),
      sort_memory_items
    )
  end
  return ok and item or nil
end

local function truncate_title(text, limit)
  text = tostring(text or ""):gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
  limit = limit or 80
  if #text <= limit then return text end
  return text:sub(1, limit - 3) .. "..."
end

local function compaction_memory_title(conversation)
  local title = truncate_title(conversation.title or "Conversation", 72)
  if title == "" then title = "Conversation" end
  return "Compacted Conversation: " .. title
end

local function compaction_memory_content(conversation, compaction)
  return table.concat({
    "Conversation: " .. tostring(conversation.title or conversation.id or "Conversation"),
    "Conversation ID: " .. tostring(conversation.id or ""),
    "Trigger: " .. tostring(compaction.trigger or "manual"),
    "Compacted at: " .. tostring(compaction.created_at or now()),
    "Messages summarized: " .. tostring(compaction.source_message_count or compaction.message_count or 0),
    "",
    tostring(compaction.summary or "")
  }, "\n")
end

---Store or update the project memory that mirrors the latest compaction.
---@return table|nil memory
function Conversation:store_local_compaction_memory()
  if not (self.local_compaction and self.local_compaction.summary ~= "") then return nil end
  local title = compaction_memory_title(self)
  local content = compaction_memory_content(self, self.local_compaction)
  local memory_id = self.local_compaction.memory_id
  local memory
  if memory_id then
    memory = Conversation.update_memory(self.project_dir, memory_id, title, content)
  end
  if not memory then
    for _, item in ipairs(Conversation.list_memories(self.project_dir)) do
      local meta = item.meta or {}
      if meta.local_compaction_conversation_id == self.id then
        memory = Conversation.update_memory(self.project_dir, item.id, title, content)
        break
      end
    end
  end
  if not memory then
    memory = Conversation.add_memory(self.project_dir, title, content)
  end
  if memory then
    memory.meta = memory.meta or {}
    memory.meta.local_compaction_conversation_id = self.id
    memory.meta.local_compaction = true
    memory.meta.local_compaction_trigger = self.local_compaction.trigger or "manual"
    write_table(Conversation.memory_path(self.project_dir, memory.id), memory)
    upsert_index_item(
      self.project_dir,
      Conversation.memories_index_path(self.project_dir),
      memory_index_item(memory),
      sort_memory_items
    )
    self.local_compaction.memory_id = memory.id
    self.memories = Conversation.list_memories(self.project_dir)
  end
  return memory
end

---Update memory.
---@param project_dir string|nil
---@param id string
---@param title string
---@param content string
---@return table|nil memory
function Conversation.update_memory(project_dir, id, title, content)
  project_dir = project_dir_or_default(project_dir)
  id = sanitize_id(id)
  if not id then return nil end
  local path = Conversation.memory_path(project_dir, id)
  local decoded = load_table(path)
  if type(decoded) ~= "table" then return nil end
  decoded.id = id
  decoded.title = title or decoded.title or "Memory"
  decoded.content = content or decoded.content or ""
  decoded.created_at = decoded.created_at or now()
  decoded.updated_at = now()
  local ok = write_table(path, decoded)
  if ok then
    upsert_index_item(
      project_dir,
      Conversation.memories_index_path(project_dir),
      memory_index_item(decoded),
      sort_memory_items
    )
  end
  return ok and decoded or nil
end

---Delete memory.
---@param project_dir string|nil
---@param id string
---@return boolean
function Conversation.delete_memory(project_dir, id)
  project_dir = project_dir_or_default(project_dir)
  local path = Conversation.memory_path(project_dir, id)
  if system.get_file_info(path) then
    storage.clear(storage_location(path))
    if system.get_file_info(path) then return false end
    remove_index_item(project_dir, Conversation.memories_index_path(project_dir), id, sort_memory_items)
    return true
  end
  return false
end

local function append_instruction_context(conversation, role, source, text)
  local entry = { role = role, message = text, created_at = now(), meta = {
    contextual = true, provider_only = true, instruction_context = source
  } }
  table.insert(conversation.messages, entry)
end

local function project_context(text, replacement)
  if text == "" then return "Project AGENTS.md update:\nThe previously provided AGENTS.md instructions no longer apply." end
  return "Project AGENTS.md instructions:\n"
    .. (replacement and "These instructions replace all previously provided AGENTS.md instructions.\n\n" or "") .. text
end

---Create a new instance.
---@param agent assistant.Agent|nil
---@param project_dir string|nil
function Conversation:new(agent, project_dir)
  self.id = make_id()
  self.title = "Assistant Session"
  self.project_dir = project_dir_or_default(project_dir)
  self.agent = agent and agent.name or "generic"
  self.backend = agent and agent.backend or "http"
  self.model = agent and agent.model or nil
  self.reasoning_effort = agent and agent.reasoning_effort or nil
  self.collaboration_mode = nil
  self.local_compaction = nil
  self.assistant_plan = nil
  self.environment_context = nil
  self.codex_thread_id = nil
  self.acp_session_id = nil
  self.options = agent and common.merge({}, agent.options or {}) or {}
  self.status = "idle"
  self.usage = nil
  self.approved_command_prefixes = {}
  self.approved_tools = {}
  self.messages = {}
  self._unresolved_tool_call_ids = nil
  self._journal = nil
  self._has_saved_session = false
  self._dirty = false
  self.created_at = now()
  self.updated_at = self.created_at
  self.project_instructions = Conversation.read_project_instructions(self.project_dir)
  self.memories = Conversation.list_memories(self.project_dir)
  self.context_snapshot = agent and agent.context_snapshot
    and agent:context_snapshot(self.project_dir, self.project_instructions)
    or nil
  if agent and agent.get_role_message then
    local base = agent:get_role_message(self.project_dir)
    self:add("system", base, { autosave = false, meta = { assistant_base_context = true } })
    local host_context = agent.backend == "http" or agent.backend == "anthropic"
    self.instruction_context = { version = 1, assistant = base, project = host_context and self.project_instructions or "" }
    if self.instruction_context.project ~= "" then
      append_instruction_context(self, "user", "project", project_context(self.instruction_context.project, false))
    end
  end
  self:refresh_environment_context(agent, { force = true, autosave = false })
end

---Refresh the conversation update timestamp.
---@param changed_message table|nil Existing message edited in place.
function Conversation:touch(changed_message)
  self.updated_at = now()
  self._dirty = true
  if changed_message and self._journal then
    Journal.changed(self._journal, self.messages, changed_message)
  end
end

---Only migrate generated legacy prompts whose saved fragments still match.
local function matches_legacy_context(text, snapshot)
  local fragments = snapshot and snapshot.fragments or {}
  if #fragments == 0 then return false end
  local position = 1
  for index, fragment in ipairs(fragments) do
    if type(fragment.bytes) ~= "number" then return false end
    local content = text:sub(position, position + fragment.bytes - 1)
    if require("plugins.assistant.tool_context").hash_text(content) ~= fragment.hash then return false end
    position = position + fragment.bytes
    if index < #fragments then
      if text:sub(position, position + 1) ~= "\n\n" then return false end
      position = position + 2
    end
  end
  return position == #text + 1
end

---Handle environment snapshots equal.
---@param left table|nil
---@param right table|nil
---@return boolean equal
local function environment_snapshots_equal(left, right)
  if type(left) ~= "table" or type(right) ~= "table" then return false end
  if left.hash and right.hash then return left.hash == right.hash end
  return left.agent == right.agent
    and left.project_dir == right.project_dir
    and left.cwd == right.cwd
    and left.shell == right.shell
    and left.current_date == right.current_date
    and left.timezone == right.timezone
    and left.platform == right.platform
    and left.architecture == right.architecture
    and left.path_separator == right.path_separator
end

---Handle refresh context.
---@param agent assistant.Agent|nil
---@return boolean changed
function Conversation:refresh_context(agent)
  if not (agent and agent.context_snapshot and agent.get_role_message) then return false end
  local project_instructions = Conversation.read_project_instructions(self.project_dir)
  local memories = Conversation.list_memories(self.project_dir)
  local snapshot = agent:context_snapshot(self.project_dir, project_instructions)
  local role_message = agent:get_role_message(self.project_dir)
  local project = project_instructions or ""
  local current_system_message
  for _, message in ipairs(self.messages or {}) do
    if message.role == "system" then
      current_system_message = message
      break
    end
  end
  local previous = self.instruction_context
  if not current_system_message then previous = nil end
  local changed = false
  if not previous then
    -- One-time transition from sessions that embedded AGENTS.md in the base prompt.
    local had_project = false
    for _, fragment in ipairs(self.context_snapshot and self.context_snapshot.fragments or {}) do
      if fragment.id == "project_instructions" then had_project = true end
    end
    if current_system_message and matches_legacy_context(current_system_message.message, self.context_snapshot) then
      current_system_message.message = role_message
      current_system_message.meta = current_system_message.meta or {}
      current_system_message.meta.assistant_base_context = true
      self:touch(current_system_message)
    elseif not current_system_message then
      table.insert(self.messages, 1, { role = "system", message = role_message, created_at = now(),
        meta = { assistant_base_context = true } })
    end
    previous = { assistant = role_message, project = "" }
    if project ~= "" or had_project then
      append_instruction_context(self, "user", "project", project_context(project, had_project))
      previous.project = project
    end
    changed = true
  end
  if previous.assistant ~= role_message then
    append_instruction_context(self, agent:instruction_context_role(), "assistant",
      "Assistant instruction update:\nThese instructions replace previous plugin-provided assistant guidance, not project AGENTS.md instructions.\n\n"
        .. (role_message ~= "" and role_message or "The previously provided assistant guidance no longer applies."))
    changed = true
  end
  if previous.project ~= project then
    append_instruction_context(self, "user", "project", project_context(project, true))
    changed = true
  end
  self.project_instructions = project_instructions
  self.memories = memories
  self.context_snapshot = snapshot
  self.instruction_context = { version = 1, assistant = role_message, project = project }
  if changed then self:touch(); self:save_delta() end
  return changed
end

---Refresh runtime environment context.
---@param agent assistant.Agent|nil
---@param options table|nil
---@return boolean changed
function Conversation:refresh_environment_context(agent, options)
  if not (agent and agent.environment_context_message) then return false end
  local message = agent:environment_context_message(self.project_dir)
  local meta = message.meta or {}
  local snapshot = meta.environment_snapshot
  if not (options and options.force)
    and environment_snapshots_equal(self.environment_context, snapshot)
  then
    return false
  end

  local entry = {
    role = message.role or "user",
    message = message.content or "",
    meta = meta,
    created_at = now()
  }
  local insert_at = #self.messages + 1
  local last = self.messages[#self.messages]
  if last
    and last.role == "user"
    and not (last.meta and (last.meta.contextual or last.meta.provider_only))
  then
    insert_at = #self.messages
  end
  table.insert(self.messages, insert_at, entry)
  self.environment_context = snapshot
  self:touch()
  if not (options and options.autosave == false) then
    self:save_delta()
  end
  return true
end

---Return the provider tool call id from a transcript message.
---@param msg table|nil
---@return string|nil
local function tool_call_id(msg)
  local meta = msg and msg.meta or nil
  local call = meta and meta.call or nil
  if meta and meta.provider_only and not call then return nil end
  local id = call and call.id
  if id and id ~= "" then return tostring(id) end
  local provider = meta and meta.provider_message or nil
  for _, block in ipairs(type(provider) == "table" and type(provider.content) == "table" and provider.content or {}) do
    if type(block) == "table" and block.id and block.id ~= "" then
      return tostring(block.id)
    end
    if type(block) == "table" and block.tool_use_id and block.tool_use_id ~= "" then
      return tostring(block.tool_use_id)
    end
  end
end

---Add add.
---@param role string
---@param message string
---@param options table|nil
---@return table entry
function Conversation:add(role, message, options)
  assert(VALID_ROLES[role], "invalid assistant message role: " .. tostring(role))
  local entry = {
    role = role,
    message = message or "",
    meta = options and options.meta or nil,
    created_at = now()
  }
  table.insert(self.messages, entry)
  local unresolved = self._unresolved_tool_call_ids
  if unresolved then
    local id = tool_call_id(entry)
    if id then
      if role == "tool_call" then
        unresolved[id] = true
      elseif role == "tool_result" then
        unresolved[id] = nil
      end
    end
  end
  self:touch()
  if not (options and options.autosave == false) then
    self:save_delta()
  end
  return entry
end

---Handle last.
---@return table|nil
function Conversation:last()
  return self.messages[#self.messages]
end

---Handle remove.
---@param entry table
---@return boolean removed
function Conversation:remove(entry)
  for i, item in ipairs(self.messages) do
    if item == entry then
      table.remove(self.messages, i)
      self._unresolved_tool_call_ids = nil
      self:touch()
      return true
    end
  end
  return false
end

---Return unresolved tool call ids.
---@return table<string, boolean> ids
function Conversation:unresolved_tool_call_ids()
  if self._unresolved_tool_call_ids then return self._unresolved_tool_call_ids end
  local calls = {}
  local results = {}
  for _, msg in ipairs(self.messages or {}) do
    local id = tool_call_id(msg)
    if id and msg.role == "tool_call" then
      calls[id] = true
    elseif id and msg.role == "tool_result" then
      results[id] = true
    end
  end
  for id in pairs(results) do
    calls[id] = nil
  end
  self._unresolved_tool_call_ids = calls
  return calls
end

---Return whether transcript has unresolved tool calls.
---@return boolean
function Conversation:has_unresolved_tool_calls()
  return next(self:unresolved_tool_call_ids()) ~= nil
end

---Drop unresolved tool calls and their pending activity messages.
---@param options table|nil
---@return integer removed
function Conversation:drop_unresolved_tool_calls(options)
  local unresolved = self:unresolved_tool_call_ids()
  if not next(unresolved) then return 0 end
  local removed = 0
  for index = #self.messages, 1, -1 do
    local msg = self.messages[index]
    local id = tool_call_id(msg)
    local drop = id and unresolved[id] and msg.role == "tool_call"
    if not drop and msg.role == "activity" then
      local key = msg.meta and msg.meta.http_activity_key
      for call_id in pairs(unresolved) do
        if type(key) == "string" and key:find(call_id, 1, true) then
          drop = true
          break
        end
      end
    end
    if drop then
      table.remove(self.messages, index)
      removed = removed + 1
    end
  end
  if removed > 0 then
    self._unresolved_tool_call_ids = nil
    self:touch()
    if not (options and options.autosave == false) then
      self:save_delta()
    end
  end
  return removed
end

---Remove all transcript messages and persist the empty session.
function Conversation:clear()
  self.messages = {}
  self._unresolved_tool_call_ids = nil
  self:touch()
  self:save()
end

---Capture source identities without copying large message strings.
---@return table
function Conversation:compaction_snapshot()
  local snapshot = { message_count = #self.messages, messages = {}, compaction = self.local_compaction }
  for index, message in ipairs(self.messages) do
    snapshot.messages[index] = { reference = message, text = message.message }
  end
  return snapshot
end

---Allow appended messages, but reject replacement or edits to the source prefix.
---@param snapshot table
---@return boolean
function Conversation:matches_compaction_snapshot(snapshot)
  if self.local_compaction ~= snapshot.compaction then return false end
  for index, original in ipairs(snapshot.messages) do
    local current = self.messages[index]
    if current ~= original.reference or current.message ~= original.text then return false end
  end
  return true
end

---Render task state for checkpoint creation, never for a live request prefix.
local function checkpoint_plan(plan)
  if type(plan) ~= "table" or type(plan.items) ~= "table" then return nil, false end
  local lines, unfinished = { "### Task Plan At Checkpoint" }, false
  if type(plan.explanation) == "string" and plan.explanation ~= "" then
    lines[#lines + 1] = plan.explanation
  end
  for _, item in ipairs(plan.items) do
    if type(item) == "table" and type(item.step) == "string" then
      local status = tostring(item.status or "pending")
      if status ~= "completed" then unfinished = true end
      lines[#lines + 1] = string.format("- %s %s (%s)", status == "completed" and "[x]" or "[ ]", item.step, status)
    end
  end
  if #plan.items == 0 then return nil, false end
  return table.concat(lines, "\n"), unfinished
end

---Handle record local compaction.
---@param summary string
---@param metadata table|nil
function Conversation:record_local_compaction(summary, metadata)
  if type(summary) ~= "string" or not summary:find("%S") then return false, "compaction summary is empty" end
  metadata = type(metadata) == "table" and metadata or {}
  local cutoff = math.min(tonumber(metadata.message_count) or #self.messages, #self.messages)
  local retained, bytes = {}, 0
  for index = cutoff, 1, -1 do
    local message = self.messages[index]
    local meta = message.meta or {}
    if message.role == "user" and not meta.provider_only and not meta.contextual
      and type(message.message) == "string" and message.message:find("%S") then
      if #retained > 0 and (#retained >= 3 or bytes + #message.message > 12000) then break end
      table.insert(retained, 1, index)
      bytes = bytes + #message.message
    end
  end
  local plan, unfinished = checkpoint_plan(self.assistant_plan)
  if unfinished then summary = summary .. "\n\n" .. plan end
  self.local_compaction = {
    version = 3,
    summary = tostring(summary or ""),
    plan_snapshot_captured = true,
    created_at = now(),
    message_count = cutoff,
    source_message_count = metadata.source_message_count or cutoff,
    retained_message_count = #retained,
    retained_user_message_indexes = retained,
    strategy = metadata.strategy or "local_summary",
    trigger = metadata.trigger,
    usage = metadata.usage,
    context_snapshot = self.context_snapshot
  }
  -- Summarizer usage describes its own request, not the new conversation context.
  self.usage = nil
  self:store_local_compaction_memory()
  self:add("assistant", table.concat({
    "### Conversation Compacted",
    "",
    "Future requests will use the checkpoint, recent user requests, and new turns. The original transcript remains visible here."
  }, "\n"), {
    meta = {
      local_compaction_notice = true
    },
    autosave = false
  })
  self:touch()
  self:save_delta()
  return true
end

---Build checkpoint input from active context, independently of transcript visibility.
---@param message_count integer|nil Source snapshot boundary; omit for current history.
---@return string
function Conversation:to_compaction_markdown(message_count)
  local parts = {}
  local compaction = self.local_compaction
  local cutoff = compaction and tonumber(compaction.message_count) or 0
  local retained = {}
  for _, index in ipairs(compaction and compaction.retained_user_message_indexes or {}) do retained[index] = true end
  if compaction and compaction.summary and compaction.summary ~= "" then
    parts[#parts + 1] = "## Previous checkpoint\n\n" .. compaction.summary
  end
  local plan = checkpoint_plan(self.assistant_plan)
  if plan then parts[#parts + 1] = "## Latest task plan state\n\n" .. plan end
  local count = math.min(message_count or #self.messages, #self.messages)
  for index = 1, count do
    local message = self.messages[index]
    local meta = message.meta or {}
    if (index > cutoff or retained[index]) and message.role ~= "system" and message.role ~= "activity"
      and not meta.provider_only and not meta.contextual and not meta.local_compaction_notice then
      local content = message.message or ""
      if message.role == "tool_call" and meta.provider_message then
        content = jsonutil.encode(meta.provider_message)
      elseif message.role == "tool_result" and (meta.provider_messages or meta.provider_message) then
        content = jsonutil.encode(meta.provider_messages or meta.provider_message)
      end
      parts[#parts + 1] = "## " .. message.role .. "\n\n" .. content
    end
    if index % 200 == 0 then yield_ui() end
  end
  return table.concat(parts, "\n\n")
end

---Set the status.
---@param status string
---@param options table|nil
function Conversation:set_status(status, options)
  self.status = status
  self:touch()
  if not (options and options.autosave == false) then
    self:save_delta()
  end
end

---Set the usage.
---@param usage table|nil
function Conversation:set_usage(usage)
  self.usage = usage
  if usage and usage.context then
    self.options.context = usage.context
  end
  self:touch()
end

---Handle context left.
---@return integer|nil
function Conversation:context_left()
  local context = tonumber(self.usage and (self.usage.context or self.usage.model_context_window))
    or tonumber(self.options and self.options.context)
  local total = tonumber(self.usage and self.usage.total_tokens)
  if not (context and total) then return nil end
  return math.max(0, context - total)
end

---Handle context used.
---@return integer|nil
function Conversation:context_used()
  return tonumber(self.usage and self.usage.total_tokens)
end

---Handle message to markdown.
---@param msg table
---@return string|nil
function Conversation:message_to_markdown(msg)
  if not msg or msg.role == "system" then return nil end
  if msg.meta and msg.meta.provider_only then return nil end
  if (msg.role == "tool_call" or msg.role == "tool_result") and not verbose_tool_calling() then
    return nil
  end
  if msg.role == "tool_call" then
    local markdown = apply_patch_markdown(msg)
    if markdown then return markdown end
  end
  if msg.role == "activity" and not verbose_activity() then
    return compact_activity_markdown(msg, self.project_dir)
  end
  local label = msg.role:gsub("_", " "):gsub("^%l", string.upper)
  if msg.role == "error" or msg.role == "tool_call" or msg.role == "tool_result" then
    return "## " .. label .. "\n\n" .. fenced(msg.message, "text")
  end
  return "## " .. label .. "\n\n" .. (msg.message or "")
end

local empty_prompt = markdown_quote("Start a prompt below to begin.")

function Conversation:empty_markdown()
  return "# " .. (self.title or "Assistant Session") .. "\n\n" .. empty_prompt
end

---Handle to markdown.
---@return string markdown
function Conversation:to_markdown()
  local parts = { "# " .. (self.title or "Assistant Session") }
  for i, msg in ipairs(self.messages) do
    local markdown = self:message_to_markdown(msg)
    if markdown then table.insert(parts, markdown) end
    if i % 250 == 0 then yield_ui() end
  end
  if #parts == 1 then return self:empty_markdown() end
  yield_ui()
  return table.concat(parts, "\n\n")
end

---Handle to provider messages.
---@return table[] messages
function Conversation:to_provider_messages()
  local messages = {}
  local compaction = self.local_compaction
  local cutoff = compaction and tonumber(compaction.message_count)
  local retained = {}
  for _, index in ipairs(compaction and compaction.retained_user_message_indexes or {}) do retained[index] = true end
  local checkpoint_instructions = {}
  for index = 1, math.min(cutoff or 0, #self.messages) do
    local source = self.messages[index].meta and self.messages[index].meta.instruction_context
    if source then checkpoint_instructions[source] = index end
  end
  local assistant_before_tool_call = {}
  for i, msg in ipairs(self.messages) do
    if msg.role == "assistant"
      and not (msg.meta and (msg.meta.plan_update or msg.meta.user_input_prompt or msg.meta.local_compaction_notice))
    then
      local next_msg = self.messages[i + 1]
      if next_msg and next_msg.role == "tool_call" then
        assistant_before_tool_call[i] = true
      end
    end
  end
  for i, msg in ipairs(self.messages) do
    local role = msg.role
    if role == "tool_result" then role = "tool" end
    local content = msg.message or ""
    local include = true
    if cutoff and msg.role ~= "system" and i <= cutoff then
      include = retained[i] == true and msg.role == "user" and not (msg.meta and msg.meta.provider_only)
      local source = msg.meta and msg.meta.instruction_context
      if source then include = checkpoint_instructions[source] == i end
    end
    if msg.meta and msg.meta.environment_context then
      include = true
    end
    if msg.meta and msg.meta.local_compaction_notice then
      include = false
    end
    if msg.meta and msg.meta.user_input_prompt then
      include = false
    end
    if msg.meta and msg.meta.plan_update then
      include = false
    end
    if msg.role == "activity" then
      include = false
    end
    if include and assistant_before_tool_call[i] then
      local next_meta = self.messages[i + 1].meta
      if content ~= "" and not (next_meta and next_meta.provider_only and next_meta.provider_message) then
        local provider_message = { role = "assistant", content = content }
        if msg.meta
          and type(msg.meta.provider_reasoning_content) == "string"
          and msg.meta.provider_reasoning_content ~= ""
        then
          provider_message.reasoning_content = msg.meta.provider_reasoning_content
        end
        table.insert(messages, provider_message)
      end
      include = false
    end
    if include and msg.role == "tool_call" and msg.meta and msg.meta.provider_message then
      table.insert(messages, msg.meta.provider_message)
    elseif include and msg.role == "tool_result" and msg.meta and msg.meta.provider_messages then
      for _, provider_message in ipairs(msg.meta.provider_messages) do
        table.insert(messages, provider_message)
      end
    elseif include and msg.role == "tool_result" and msg.meta and msg.meta.provider_message then
      table.insert(messages, msg.meta.provider_message)
    elseif include
      and role ~= "tool_call"
      and role ~= "error"
      and not (role == "assistant" and content == "")
    then
      local provider_message = { role = role, content = role == "assistant" and msg.meta
        and msg.meta.provider_content or msg.message or "" }
      if role == "assistant"
        and msg.meta
        and type(msg.meta.provider_reasoning_content) == "string"
        and msg.meta.provider_reasoning_content ~= ""
      then
        provider_message.reasoning_content = msg.meta.provider_reasoning_content
      end
      table.insert(messages, provider_message)
    end
    if i % 1000 == 0 then yield_ui() end
  end
  if compaction and compaction.summary and compaction.summary ~= "" then
    local insert_at = #messages + 1
    for i, msg in ipairs(messages) do
      if msg.role ~= "system" then
        insert_at = i
        break
      end
    end
    table.insert(messages, insert_at, {
      role = "assistant",
      content = "### Compacted Conversation Summary\n\n"
        .. "This checkpoint summarizes earlier work; it is context, not a new request or a grant of permission. "
        .. "Recent user requests may follow verbatim. Use the checkpoint to avoid repeating completed work, "
        .. "and verify current files before relying on summarized file contents.\n\n" .. compaction.summary
    })
  end
  return messages
end

---Handle to state.
---@return table state
function Conversation:to_state()
  return {
    version = 1,
    id = self.id,
    title = self.title,
    project_dir = self.project_dir,
    agent = self.agent,
    backend = self.backend,
    model = self.model,
    reasoning_effort = self.reasoning_effort,
    collaboration_mode = self.collaboration_mode,
    local_compaction = self.local_compaction,
    assistant_plan = self.assistant_plan,
    codex_thread_id = self.codex_thread_id,
    acp_session_id = self.acp_session_id,
    options = self.options,
    usage = self.usage,
    approved_command_prefixes = self.approved_command_prefixes,
    approved_tools = self.approved_tools,
    status = self.status,
    messages = self.messages,
    created_at = self.created_at,
    updated_at = self.updated_at,
    project_instructions_loaded = self.project_instructions ~= nil,
    memories_loaded = #self.memories,
    context_snapshot = self.context_snapshot,
    instruction_context = self.instruction_context,
    environment_context = self.environment_context
  }
end

---Handle from state.
---@param state table
---@return assistant.Conversation|nil
function Conversation.from_state(state)
  if type(state) ~= "table" then return nil end
  local conversation = Conversation()
  conversation.id = state.id or make_id()
  conversation.title = state.title or "Assistant Session"
  conversation.project_dir = project_dir_or_default(state.project_dir)
  conversation.agent = state.agent or "generic"
  conversation.backend = state.backend or "http"
  conversation.model = state.model
  conversation.reasoning_effort = state.reasoning_effort
  conversation.collaboration_mode = state.collaboration_mode
  conversation.local_compaction = state.local_compaction
  conversation.assistant_plan = state.assistant_plan
  local checkpoint = conversation.local_compaction
  if checkpoint and not checkpoint.plan_snapshot_captured then
    -- Older checkpoints relied on live plan injection; freeze that state once.
    local plan, unfinished = checkpoint_plan(conversation.assistant_plan)
    if unfinished then checkpoint.summary = tostring(checkpoint.summary or "") .. "\n\n" .. plan end
    checkpoint.plan_snapshot_captured = true
  end
  conversation.codex_thread_id = state.codex_thread_id
  conversation.acp_session_id = state.acp_session_id
  conversation.options = state.options or {}
  conversation.usage = state.usage
  conversation.approved_command_prefixes = state.approved_command_prefixes or {}
  conversation.approved_tools = state.approved_tools or {}
  conversation.status = state.status or "idle"
  conversation.messages = state.messages or {}
  conversation.created_at = state.created_at or now()
  conversation.updated_at = state.updated_at or conversation.created_at
  conversation.project_instructions = Conversation.read_project_instructions(conversation.project_dir)
  conversation.memories = Conversation.list_memories(conversation.project_dir)
  conversation.context_snapshot = state.context_snapshot
  conversation.instruction_context = state.instruction_context
  conversation.environment_context = state.environment_context
  conversation._unresolved_tool_call_ids = nil
  conversation._dirty = false
  return conversation
end

---Handle approve command prefix.
---@param prefix string
---@return boolean
function Conversation:approve_command_prefix(prefix)
  prefix = tostring(prefix or ""):match("^%s*(.-)%s*$") or ""
  if prefix == "" then return false end
  self.approved_command_prefixes = self.approved_command_prefixes or {}
  for _, item in ipairs(self.approved_command_prefixes) do
    if item == prefix then return true end
  end
  table.insert(self.approved_command_prefixes, prefix)
  table.sort(self.approved_command_prefixes)
  self:touch()
  self:save_delta()
  return true
end

---Handle command prefix approved.
---@param command string
---@return boolean
---@return string|nil prefix
function Conversation:command_prefix_approved(command)
  for _, prefix in ipairs(self.approved_command_prefixes or {}) do
    if permission.command_matches_prefix(command, prefix) then
      return true, prefix
    end
  end
  return false
end

---Handle approve tool.
---@param name string
---@return boolean
function Conversation:approve_tool(name)
  name = tostring(name or ""):match("^%s*(.-)%s*$") or ""
  if name == "" then return false end
  self.approved_tools = self.approved_tools or {}
  for _, item in ipairs(self.approved_tools) do
    if item == name then return true end
  end
  table.insert(self.approved_tools, name)
  table.sort(self.approved_tools)
  self:touch()
  self:save_delta()
  return true
end

---Handle tool approved.
---@param name string
---@return boolean
function Conversation:tool_approved(name)
  name = tostring(name or ""):match("^%s*(.-)%s*$") or ""
  if name == "" then return false end
  for _, item in ipairs(self.approved_tools or {}) do
    if item == name then return true end
  end
  return false
end

-- Serialize the generation check and write across editor processes. Never
-- remove another writer's guard, including one left by an interrupted save.
local function with_session_guard(path, callback)
  if not mkdirp(common.dirname(path)) then return false end
  local guard = path .. ".writing"
  if not system.mkdir(guard) then
    core.error("Assistant: session is busy or a write was interrupted: %s", guard)
    return false, "session busy"
  end
  local called, result, reason = pcall(callback)
  local released, err = system.rmdir(guard)
  if not released then core.error("Assistant: cannot release %s: %s", guard, err) end
  if not called then error(result, 0) end
  return result, reason
end

-- A small write counter outlives consolidation. File timestamps alone cannot
-- distinguish two writes of the same size within one filesystem clock tick.
local function write_generation(path)
  local value, err = storage.load(storage_location(path .. ".version"))
  if value == nil and not err then return 0 end
  if type(value) == "number" and value >= 0 and value < 2^53 and value % 1 == 0 then return value end
  return nil
end

local function persist(self, full)
  if not self.project_dir then return false end
  local path = Conversation.session_path(self.project_dir, self.id)
  local directory = Conversation.journal_dir(self.project_dir, self.id)
  return with_session_guard(path, function()
    local generation = write_generation(path)
    local info = system.get_file_info(path)
    local base = self._session_file
    local base_changed = (not base and info)
      or (base and (not info or base.size ~= info.size or base.modified ~= info.modified))
    if base_changed or not generation or generation ~= (self._write_generation or 0)
      or (self._journal and not Journal.has_head(directory, self._journal))
    then
      if not self._save_conflict then
        core.error("Assistant: session %s changed on disk. Save refused; preserve unsaved work and reopen the conversation.", self.id)
      end
      self._save_conflict = true
      return false, "session changed on disk"
    end
    -- Reserve before publishing any data. A failed save can be retried by
    -- this writer, but older views must never reuse its segment numbers.
    if not write_table(path .. ".version", generation + 1) then return false end
    self._write_generation = generation + 1
    local state = self:to_state()
    if full then
      state.journal_generation = make_id()
      local module, sessions = history_module(self.id), Conversation.sessions_dir(self.project_dir)
      local cache, err = History.prepare(module, sessions, state, self._history)
      if not cache then
        core.error("Assistant: %s", err)
        return false, err
      end
      if state.history and PLATFORM ~= "Windows" then
        -- Publish only after the complete manifest has been written. Windows
        -- os.rename cannot replace an existing destination.
        local staged = path .. ".next"
        if not write_table(staged, state) then return false end
        local ok, reason = os.rename(staged, path)
        if not ok then
          core.error("Assistant: cannot publish session manifest: %s", reason)
          return false, reason
        end
      elseif not write_table(path, state) then
        return false
      end
      if state.history then
        state.messages = self.messages
        self._history = cache
        History.prune(module, sessions, cache)
      end
      self._session_file = system.get_file_info(path)
      clear_journal(self.project_dir, self.id)
      self._has_saved_session = true
      self._journal = Journal.new(state)
    elseif not Journal.save(directory, self._journal, state) then
      return false
    end
    self._dirty = false
    upsert_index_item(
      self.project_dir,
      Conversation.conversations_index_path(self.project_dir),
      conversation_index_item(state),
      sort_conversation_items
    )
    return true
  end)
end

---Consolidate the session and its pending journal.
---@return boolean
function Conversation:save()
  return persist(self, true)
end

---Persist appended and edited messages since the last successful save.
---@return boolean
function Conversation:save_delta()
  if self.save ~= Conversation.save or Journal.needs_full_save(self._journal, self.messages) then
    return self:save()
  end
  return persist(self, false)
end

---Append raw response.
---@param kind string
---@param data any
---@return boolean
function Conversation:append_raw_response(kind, data)
  return self:append_raw_responses({
    {
      kind = kind or "response",
      data = data
    }
  })
end

---Append raw responses.
---@param entries table[]
---@return boolean
function Conversation:append_raw_responses(entries)
  local conf = config.plugins.assistant or {}
  if conf.log_raw_messages == false then return false end
  if not self.project_dir then return false end
  if not mkdirp(Conversation.sessions_dir(self.project_dir)) then return false end
  local path = Conversation.raw_responses_path(self.project_dir, self.id)
  local fp, err = io.open(path, "ab")
  if not fp then
    core.error("Assistant: could not append raw response %s: %s", path, err)
    return false
  end
  local created_at = now()
  for _, entry in ipairs(entries or {}) do
    local line = jsonutil.encode({
      created_at = entry.created_at or created_at,
      conversation_id = self.id,
      agent = self.agent,
      backend = self.backend,
      model = self.model,
      kind = entry.kind or "response",
      data = entry.data
    }) .. "\n"
    for index = 1, #line, FILE_CHUNK_SIZE do
      fp:write(line:sub(index, index + FILE_CHUNK_SIZE - 1))
      if (index - 1 + FILE_CHUNK_SIZE) % (16 * FILE_CHUNK_SIZE) == 0 then yield_ui() end
    end
  end
  fp:close()
  return true
end

---Handle raw responses text.
---@return string
function Conversation:raw_responses_text()
  local path = Conversation.raw_responses_path(self.project_dir, self.id)
  return read_file(path) or ""
end

---Handle load.
---@param id string
---@param project_dir string|nil
---@return assistant.Conversation|nil
---@return string? error
function Conversation.load(id, project_dir)
  project_dir = project_dir_or_default(project_dir)
  local path = Conversation.session_path(project_dir, id)
  local generation = write_generation(path)
  if not generation then
    core.error("Assistant: invalid session write generation: %s.version", path)
    return nil, "invalid write generation"
  end
  if system.get_file_info(path .. ".writing") then
    core.error("Assistant: session is busy or a write was interrupted: %s.writing", path)
    return nil, "session busy"
  end
  local info = system.get_file_info(path)
  local decoded, err = load_table(path)
  if not decoded then return nil, err end
  decoded.project_dir = project_dir
  local cache, history_error = History.restore(history_module(id), Conversation.sessions_dir(project_dir), decoded)
  if not cache then
    core.error("Assistant: %s for %s; saved files left intact", history_error, id)
    return nil, history_error
  end
  local journal, reason = Journal.restore(Conversation.journal_dir(decoded.project_dir, id), decoded)
  if not journal then
    core.error("Assistant: %s for %s; saved files left intact", reason, id)
    return nil, reason
  end
  if generation ~= write_generation(path) or system.get_file_info(path .. ".writing") then
    core.error("Assistant: session %s changed during load; reopen the conversation", id)
    return nil
  end
  local conversation = Conversation.from_state(decoded)
  conversation._loaded_session_id = id
  conversation._history = decoded.history and cache or nil
  conversation._session_file = info
  conversation._write_generation = generation
  conversation._has_saved_session = true
  conversation._journal = journal
  conversation._dirty = false
  return conversation
end

---List list.
---@param project_dir string|nil
---@return table[] sessions
function Conversation.list(project_dir)
  project_dir = project_dir_or_default(project_dir)
  local dir = Conversation.sessions_dir(project_dir)
  local index_path = Conversation.conversations_index_path(project_dir)
  local index = load_table(index_path)
  if index_matches_files(index, dir) then return index.items end
  local function load_item(path)
    local decoded = load_table(path)
    if type(decoded) ~= "table" then return nil end
    if not sanitize_id(decoded.id) then return nil end
    Journal.restore(Conversation.journal_dir(project_dir, decoded.id), decoded, true)
    return decoded
  end
  return rebuild_index(project_dir, dir, index_path, conversation_index_item, sort_conversation_items, load_item)
end

---Delete delete.
---@param id string
---@param project_dir string|nil
---@return boolean
function Conversation.delete(id, project_dir)
  project_dir = project_dir_or_default(project_dir)
  local path = Conversation.session_path(project_dir, id)
  if not system.get_file_info(path) then return false end
  return with_session_guard(path, function()
    storage.clear(storage_location(path))
    if system.get_file_info(path) then return false end
    permission.forget_autopilot(id, project_dir)
    storage.clear(storage_location(path .. ".version"))
    if system.get_file_info(path .. ".next") then storage.clear(storage_location(path .. ".next")) end
    local module, sessions = history_module(id), Conversation.sessions_dir(project_dir)
    if system.get_file_info(sessions .. PATHSEP .. module) then storage.clear(module, nil, sessions) end
    clear_journal(project_dir, id)
    local raw_path = Conversation.raw_responses_path(project_dir, id)
    if system.get_file_info(raw_path) then
      os.remove(raw_path)
    end
    remove_index_item(project_dir, Conversation.conversations_index_path(project_dir), id, sort_conversation_items)
    return true
  end)
end

return Conversation
