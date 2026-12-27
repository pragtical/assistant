local storage = require "core.storage"

local History = {}
History.MAX_MESSAGES = 256
local TARGET_BYTES = 4 * 1024 * 1024
-- Each serialized field costs at most seven storage tokens, including
-- delimiters. Leave room for the wrapper and for the Lua compiler.
local MAX_FIELDS = 48000

-- Measure structure, not string contents. A large string is one literal;
-- keep a single oversized message intact in its own segment.
local function measure(value, budget, depth)
  if type(value) == "string" then return #value end
  if type(value) ~= "table" then return 0 end
  if depth > 120 then return nil end
  local bytes = 0
  for key, item in pairs(value) do
    budget.fields = budget.fields + 1
    if budget.fields > MAX_FIELDS or type(key) == "table" then return nil end
    local size = measure(item, budget, depth + 1)
    if not size then return nil end
    bytes = bytes + size
  end
  return bytes
end

function History.fits(value)
  return measure(value, { fields = 0 }, 0) ~= nil
end

-- Snapshot tables only. Strings (including tool output) are immutable and
-- shared. A full save must also detect in-place edits not marked in the journal.
local function snapshot(value)
  if type(value) ~= "table" then return value end
  local copy = {}
  for k, v in pairs(value) do copy[k] = snapshot(v) end
  return copy
end

local function same(a, b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  for k, v in pairs(a) do if not same(v, b[k]) then return false end end
  for k in pairs(b) do if a[k] == nil then return false end end
  return true
end

local function partition(messages)
  local groups, group = {}, {}
  local fields, bytes = 0, 0
  for _, message in ipairs(messages) do
    local budget = { fields = 1 }
    local size = measure(message, budget, 0)
    if not size then return nil, "message exceeds session storage complexity limit" end
    if #group > 0 and (#group >= History.MAX_MESSAGES or fields + budget.fields > MAX_FIELDS
      or bytes + size > TARGET_BYTES) then
      groups[#groups + 1] = group
      group, fields, bytes = {}, 0, 0
    end
    group[#group + 1] = message
    fields, bytes = fields + budget.fields, bytes + size
  end
  if #group > 0 then groups[#groups + 1] = group end
  return groups, nil, bytes
end

-- Write new immutable segments before publishing the session manifest.
-- Previous files remain available until the manifest write succeeds.
function History.prepare(module, directory, state, previous)
  local groups, err, last_bytes = partition(state.messages)
  if not groups then return nil, err end
  if #groups < 2 and not previous and last_bytes <= TARGET_BYTES and History.fits(state) then
    return {}
  end
  local segments, cache = {}, {}
  local count = 0
  local prefix = directory .. PATHSEP .. module .. PATHSEP
  for number, group in ipairs(groups) do
    local old = previous and previous[number]
    if old and old.start == count and same(group, old.messages)
      and system.get_file_info(prefix .. old.key)
    then
      cache[number] = old
    else
      local key = string.format("%06d-%s.lua", number, state.journal_generation)
      if system.get_file_info(prefix .. key) then
        return nil, "history segment already exists: " .. key
      end
      local segment = { key = key, start = count, messages = snapshot(group) }
      if not storage.save(module, key, segment, directory) then
        return nil, "could not save history segment " .. number
      end
      cache[number] = segment
    end
    segments[number] = cache[number].key
    count = count + #group
  end
  state.version, state.messages = 2, nil
  state.history = { count = count, segments = segments }
  if not History.fits(state) then return nil, "session metadata exceeds storage complexity limit" end
  return cache
end

function History.restore(module, directory, state)
  if state.version ~= 2 and state.history == nil then
    state.messages = state.messages or {}
    return {}
  end
  local manifest = state.history
  if state.version ~= 2 or state.messages ~= nil or type(manifest) ~= "table"
    or type(manifest.segments) ~= "table" or type(manifest.count) ~= "number"
  then return nil, "invalid session history manifest" end
  local messages, cache = {}, {}
  for number, key in ipairs(manifest.segments) do
    if type(key) ~= "string" or not key:match("^%d+%-%d+%-%x+%.lua$") then
      return nil, "invalid session history key"
    end
    local segment = storage.load(module, key, directory)
    if type(segment) ~= "table" or segment.key ~= key or segment.start ~= #messages
      or type(segment.messages) ~= "table" or #segment.messages == 0 or #segment.messages > History.MAX_MESSAGES
    then return nil, "missing or invalid history segment " .. number end
    cache[number] = segment
    for _, message in ipairs(segment.messages) do
      if type(message) ~= "table" then return nil, "invalid history message" end
      messages[#messages + 1] = snapshot(message)
    end
  end
  if #messages ~= manifest.count then return nil, "incomplete session history" end
  state.messages = messages
  return cache
end

function History.prune(module, directory, cache)
  local keep = {}
  for _, segment in ipairs(cache) do keep[segment.key] = true end
  for _, key in ipairs(storage.keys(module, directory)) do
    if not keep[key] and key:match("^%d+%-%d+%-%x+%.lua$") then
      storage.clear(module, key, directory)
    end
  end
end

return History
