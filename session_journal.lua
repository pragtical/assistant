local storage = require "core.storage"
local History = require "plugins.assistant.session_history"

-- Only the alternating heads are rewritten. A segment becomes visible when
-- its head is saved, so an interrupted write leaves the previous head usable.
local Journal = {}
local MAX_SEGMENTS = 512
local MAX_BYTES = 32 * 1024 * 1024
local HEADS = { "journal.lua", "journal-2.lua" }
local METADATA = {
  "title", "agent", "backend", "model", "reasoning_effort", "collaboration_mode",
  "local_compaction", "assistant_plan", "codex_thread_id", "acp_session_id",
  "options", "usage", "approved_command_prefixes", "approved_tools", "status",
  "updated_at", "project_instructions_loaded", "memories_loaded",
  "context_snapshot", "instruction_context", "environment_context"
}

local function segment_key(number)
  return string.format("segment-%06d.lua", number)
end

function Journal.has_head(directory, journal)
  if journal.revision == 0 then return true end
  local key = HEADS[(journal.revision - 1) % 2 + 1]
  return system.get_file_info(directory .. PATHSEP .. "data" .. PATHSEP .. key) ~= nil
end

function Journal.new(state)
  local messages = state.messages or {}
  return {
    generation = state.journal_generation, base_count = #messages,
    count = #messages, anchor = messages[#messages], edits = {},
    revision = 0, segments = 0, bytes = 0
  }
end

function Journal.changed(journal, messages, entry)
  -- Streamed messages are normally at the end, beyond the saved prefix.
  for i = #messages, 1, -1 do
    if messages[i] == entry then
      if i <= journal.count then journal.edits[i] = entry end
      return
    end
  end
end

function Journal.needs_full_save(journal, messages)
  if not journal or journal.count > #messages
    or (journal.count > 0 and messages[journal.count] ~= journal.anchor)
    or journal.segments >= MAX_SEGMENTS or journal.bytes >= MAX_BYTES
    or #messages - journal.count > History.MAX_MESSAGES
  then return true end
  local appended = {}
  for i = journal.count + 1, #messages do appended[#appended + 1] = messages[i] end
  return not History.fits({ appended, journal.edits })
end

function Journal.save(directory, journal, state)
  local messages = state.messages
  local metadata = {}
  for _, key in ipairs(METADATA) do metadata[key] = state[key] end
  if not History.fits(metadata) then return false end
  local head = {
    version = 2, generation = journal.generation, base_count = journal.base_count,
    revision = journal.revision + 1, segments = journal.segments,
    bytes = journal.bytes, metadata = metadata
  }
  if #messages > journal.count or next(journal.edits) then
    local appended = {}
    for i = journal.count + 1, #messages do appended[#appended + 1] = messages[i] end
    head.segments = head.segments + 1
    local key = segment_key(head.segments)
    local segment = {
      generation = journal.generation, number = head.segments, start = journal.count,
      messages = appended, edits = journal.edits
    }
    if not storage.save("data", key, segment, directory) then return false end
    local info = system.get_file_info(directory .. PATHSEP .. "data" .. PATHSEP .. key)
    if not info then return false end
    head.bytes = head.bytes + info.size
  end
  local slot = journal.revision % 2 + 1
  if not storage.save("data", HEADS[slot], head, directory) then return false end
  journal.revision, journal.segments, journal.bytes = head.revision, head.segments, head.bytes
  journal.count, journal.anchor, journal.edits = #messages, messages[#messages], {}
  return true
end

local function read_head(directory, slot, state, journal)
  local head = storage.load("data", HEADS[slot], directory)
  if type(head) ~= "table" or type(head.metadata) ~= "table" then return nil end
  if head.base_count ~= journal.base_count or head.generation ~= journal.generation then
    return nil, "different base"
  end
  if head.version == 1 and slot == 1 and type(head.messages) == "table"
    and tostring(head.metadata.updated_at or "") >= tostring(state.updated_at or "")
  then
    -- An existing single-file journal is the unsaved suffix on the next write.
    head.revision, head.segments, head.bytes = 1, 0, 0
    return head
  end
  if head.version ~= 2 or type(head.revision) ~= "number" or head.revision < 1
    or (head.revision - 1) % 2 + 1 ~= slot
    or type(head.segments) ~= "number" or head.segments % 1 ~= 0
    or head.segments < 0 or head.segments > MAX_SEGMENTS
    or type(head.bytes) ~= "number" or head.bytes < 0
  then return nil end
  return head
end

local function replay(directory, head, messages)
  local count = #messages
  local changes = {}
  for number = 1, head.segments do
    local segment = storage.load("data", segment_key(number), directory)
    if type(segment) ~= "table" or segment.generation ~= head.generation
      or segment.number ~= number or segment.start ~= count
      or type(segment.messages) ~= "table" or type(segment.edits) ~= "table"
    then return false end
    for index, message in pairs(segment.edits) do
      if type(index) ~= "number" or index % 1 ~= 0 or index < 1 or index > count
        or type(message) ~= "table" then return false end
      changes[index] = message
    end
    for _, message in ipairs(segment.messages) do
      if type(message) ~= "table" then return false end
      count = count + 1
      changes[count] = message
    end
  end
  -- Don't partially patch the base if a newer segment was incomplete.
  for index, message in pairs(changes) do messages[index] = message end
  return true
end

function Journal.restore(directory, state, metadata_only)
  local journal = Journal.new(state)
  if metadata_only and type(state.history) == "table" then journal.base_count = state.history.count end
  if not system.get_file_info(directory) then return journal end
  local heads, different_base = {}, false
  for slot = 1, #HEADS do
    local head, reason = read_head(directory, slot, state, journal)
    if reason == "different base" then different_base = true end
    if head then heads[#heads + 1] = head end
  end
  table.sort(heads, function(a, b) return a.revision > b.revision end)
  for _, head in ipairs(heads) do
    if metadata_only or replay(directory, head, state.messages) then
      for _, key in ipairs(METADATA) do state[key] = head.metadata[key] end
      journal.revision, journal.segments, journal.bytes = head.revision, head.segments, head.bytes
      if not metadata_only then
        journal.count, journal.anchor = #state.messages, state.messages[#state.messages]
        if head.version == 1 then
          for _, message in ipairs(head.messages) do
            state.messages[#state.messages + 1] = message
          end
        end
      end
      return journal
    end
  end
  -- If both revisions reference a damaged segment, reopening the base alone
  -- would silently discard pending messages on the next workspace save.
  if #heads > 0 then return nil, "incomplete session journal" end
  if not different_base then
    for _, key in ipairs(storage.keys("data", directory)) do
      if key:match("^segment%-%d+%.lua$") or key == HEADS[1] or key == HEADS[2] then
        return nil, "missing or invalid session journal metadata"
      end
    end
  end
  return journal
end

return Journal
