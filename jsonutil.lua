local core_json = require "core.json"

---JSON encoder helpers for assistant session/provider payloads.
---
---Object keys are sorted recursively for stable provider request prefixes.
---Encoding yields cooperatively and supports an explicit empty-array marker.
---@class assistant.jsonutil
local jsonutil = {}
jsonutil.empty_array = setmetatable({}, { __jsonutil_empty_array = true })

-- Provider payloads can be multi-megabyte; each cooperative yield in a
-- background thread costs ~2 ms, so yield less often for large payloads.
local YIELD_EVERY = 1024

local escapes = {
  [34] = '\\"', [92] = "\\\\", [8] = "\\b", [12] = "\\f",
  [10] = "\\n", [13] = "\\r", [9] = "\\t"
}
for byte = 0, 31 do
  escapes[byte] = escapes[byte] or string.format("\\u%04x", byte)
end

-- Bound the number of fragments held for escape-heavy tool output. This
-- keeps the final non-yielding table.concat small even on long histories.
local function flush_parts(state)
  if #state.parts < 4096 then return end
  state.chunks = state.chunks or {}
  state.chunks[#state.chunks + 1] = table.concat(state.parts)
  state.parts = {}
end

local function maybe_yield(state)
  state.count = (state.count or 0) + 1
  if state.count % (state.yield_every or YIELD_EVERY) == 0 and coroutine.isyieldable() then
    flush_parts(state)
    coroutine.yield()
    state.deadline = nil
  end
end

-- A single tool result can outweigh thousands of ordinary JSON fields.
-- Keep the byte scan cheap and check the clock outside its inner loop.
local function encode_raw_string(value, state)
  local start = 1
  local parts = state.parts
  parts[#parts + 1] = '"'
  for first = 1, #value, 32768 do
    local last = math.min(first + 32767, #value)
    for index = first, last do
      local byte = value:byte(index)
      if byte < 32 or byte == 34 or byte == 92 then
        if index > start then
          parts[#parts + 1] = value:sub(start, index - 1)
        end
        parts[#parts + 1] = escapes[byte]
        start = index + 1
      end
    end
    state.bytes = state.bytes + last - first + 1
    if state.bytes >= 32768 then
      flush_parts(state)
      parts = state.parts
      state.bytes = 0
      if coroutine.isyieldable() then
        local now = system.get_time()
        if not state.deadline then
          state.deadline = now + 0.004
        elseif now >= state.deadline then
          coroutine.yield()
          state.deadline = system.get_time() + 0.004
        end
      end
    end
  end
  if start <= #value then parts[#parts + 1] = value:sub(start) end
  parts[#parts + 1] = '"'
end

local function encode_string(value, state)
  local literal = state.literal_strings
  local parts = state.parts
  local flag = core_json.number_flag
  if not literal and value == core_json.null then
    parts[#parts + 1] = "null"
  elseif not literal and type(flag) == "string"
    and #value > #flag
    and value:sub(1, #flag) == flag
  then
    parts[#parts + 1] = value:sub(#flag + 1)
  else
    encode_raw_string(value, state)
  end
end

local encode_value

---Return whether empty array marker.
local function is_empty_array_marker(value)
  local mt = getmetatable(value)
  return mt and mt.__jsonutil_empty_array == true
end

---Handle encode table.
local function encode_table(value, state, stack)
  if is_empty_array_marker(value) then state.parts[#state.parts + 1] = "[]"; return end
  if stack[value] then error("circular reference") end
  stack[value] = true
  if rawget(value, 1) ~= nil or next(value) == nil then
    local count = 0
    for key in pairs(value) do
      if type(key) ~= "number" then
        error("invalid table: mixed or invalid key types")
      end
      count = count + 1
      maybe_yield(state)
    end
    if count ~= #value then error("invalid table: sparse array") end
    state.parts[#state.parts + 1] = count > 0 and "[" or "{}"
    for i, item in ipairs(value) do
      if i > 1 then state.parts[#state.parts + 1] = "," end
      encode_value(item, state, stack)
    end
    if count > 0 then state.parts[#state.parts + 1] = "]" end
    stack[value] = nil
    return
  end
  local keys = {}
  for key in pairs(value) do
    if type(key) ~= "string" then
      error("invalid table: mixed or invalid key types")
    end
    keys[#keys + 1] = key
    maybe_yield(state)
  end
  table.sort(keys)
  state.parts[#state.parts + 1] = "{"
  for i, key in ipairs(keys) do
    if i > 1 then state.parts[#state.parts + 1] = "," end
    encode_string(key, state)
    state.parts[#state.parts + 1] = ":"
    encode_value(value[key], state, stack)
  end
  state.parts[#state.parts + 1] = "}"
  stack[value] = nil
end

encode_value = function(value, state, stack)
  maybe_yield(state)
  local kind = type(value)
  local parts = state.parts
  if kind == "nil" then
    parts[#parts + 1] = "null"
  elseif kind == "string" then
    encode_string(value, state)
  elseif kind == "number" then
    if value ~= value or value <= -math.huge or value >= math.huge then
      error("unexpected number value '" .. tostring(value) .. "'")
    end
    parts[#parts + 1] = string.format("%.14g", value)
  elseif kind == "boolean" then
    parts[#parts + 1] = tostring(value)
  elseif kind == "table" then
    encode_table(value, state, stack)
  else
    error("unexpected type '" .. kind .. "'")
  end
end

---Encode ordered JSON; literal_strings disables Pragtical sentinel interpretation.
---@param value any
---@param options table|boolean|nil
---@return string
function jsonutil.encode(value, options)
  local opts = type(options) == "table" and options or {}
  local state = {
    yield_every = opts.yield_every, literal_strings = opts.literal_strings,
    bytes = 0, parts = {}
  }
  -- Assemble once instead of copying the full history at every nesting level.
  encode_value(value, state, {})
  local encoded = table.concat(state.parts)
  if state.chunks then
    state.chunks[#state.chunks + 1] = encoded
    encoded = table.concat(state.chunks)
  end
  if options == true or opts.prettify then return core_json.prettify(encoded) end
  return encoded
end

return jsonutil
