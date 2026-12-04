local context = require "plugins.assistant.tool_context"
local Tool = require "plugins.assistant.tool"
local ImageView = require "core.imageview"

---Filesystem inspection and read-only project tools.
---@class assistant.tool.file
local filetools = {}

---Return a provider-facing denial result for file mutation tools.
---@return string
local function file_mutation_denied_result()
  return table.concat({
    "user denied tool execution",
    "",
    "Do not retry this file change through exec_command, shell redirection,",
    "heredoc, tee, cat, or another shell-based file write. Ask the user how",
    "to proceed, or use the approved file editing tool only if permission is",
    "granted."
  }, "\n")
end

---Read approval.
---@param key string
---@return fun(arguments: table): boolean
local function read_approval(key)
  return function(arguments)
    return context.read_path_requires_approval(arguments, key)
  end
end

---Return the latest user-visible prompt text for the active tool call.
---@return string|nil text
local function active_user_prompt()
  local conversation = context.active_conversation()
  if not (conversation and conversation.messages) then return nil end
  for index = #conversation.messages, 1, -1 do
    local message = conversation.messages[index]
    if message
      and message.role == "user"
      and not (message.meta and message.meta.provider_only)
      and type(message.message) == "string"
      and message.message ~= ""
    then
      return message.message
    end
  end
  return nil
end

---Return an exact replacement target from a natural-language user request.
---@param prompt string|nil
---@return string|nil target_text
local function exact_replacement_target(prompt)
  if type(prompt) ~= "string" then return nil end
  local patterns = {
    "[Ff]rom%s+`([^`]+)`%s+to%s+`([^`]+)`",
    "[Ff]rom%s+([^%s]+)%s+to%s+([^%s]+)"
  }
  for _, pattern in ipairs(patterns) do
    local old = prompt:match(pattern)
    if old and old ~= "" then return old end
  end
  return nil
end

---Return whether a search query is too broad for an exact replacement target.
---@param target_text string|nil Exact old value from the user prompt.
---@param query string|nil Search query requested by the model.
---@return boolean broad
local function broad_exact_replacement_query(target_text, query)
  if type(target_text) ~= "string" or type(query) ~= "string" then return false end
  target_text = target_text:match("^%s*(.-)%s*$") or ""
  query = query:match("^%s*(.-)%s*$") or ""
  if target_text == "" or query == "" or query == target_text then return false end
  if query:find(target_text, 1, true) then return false end
  local lower_target = target_text:lower()
  local lower_query = query:lower()
  if lower_query:find(lower_target, 1, true) then return false end
  if not lower_target:find(lower_query, 1, true) then return false end

  local basename = target_text:match("[/\\]([^/\\]+)$")
  if basename and lower_query == basename:lower() then return false end

  return true
end

---Return compact status suffix.
---@param status any
---@return string
local function status_suffix(value)
  return Tool.status_suffix(value)
end

---Return whether an activity is still waiting to run or actively running.
---@param value any
---@return boolean
local function pending_activity(value)
  return value == nil or value == "" or value == "requested" or value == "running"
end

---Return a compact target from common file arguments.
---@param call table|nil
---@return string
local function target(call)
  local args = call and call.arguments or {}
  return tostring(args.path or args.directory or args.text or args.pattern or "")
end

---Return a one-line compact file activity.
---@param label string
---@return fun(call: table|nil, status: string|nil): string
local function compact_file_activity(label)
  return function(call, status_value, _, activity_context)
    local args = call and call.arguments or {}
    local value = target(call)
    local rendered = args.directory
      and Tool.relative_path_or_ticked(value, activity_context, "target")
      or Tool.file_link_or_ticked(value, activity_context, "target")
    return "**" .. label .. "**: " .. rendered .. status_suffix(status_value)
  end
end

---Return compact search activity with directory, query, and search mode.
---@param call table|nil
---@param status_value string|nil
---@param _ any
---@param activity_context table|nil
---@return string
local function compact_search_activity(call, status_value, _, activity_context)
  local args = call and call.arguments or {}
  local directory = tostring(args.directory or "")
  local rendered = Tool.relative_path_or_ticked(directory, activity_context, "target")
  local text = context.optional_text(args.text) or ""
  local search_type = context.optional_text(args.search_type) or "plain"
  local details = ""
  if text ~= "" then
    details = " for `" .. text .. "`"
  end
  return "**Searching**: " .. rendered .. details .. " (" .. search_type .. ")" .. status_suffix(status_value)
end

---Return compact mutation activity.
---@param call table|nil
---@param status_value string|nil
---@param result any
---@return string
local function compact_write_activity(call, status_value, result, activity_context)
  local args = call and call.arguments or {}
  local value = target(call)
  local exists = false
  local absolute = context.assert_project_path(args.path or value)
  if absolute then exists = system.get_file_info(absolute) ~= nil end
  local result_text = Tool.result_text(result)
  local pending = pending_activity(status_value)
  local label = (result_text:find("^created:", 1, false) or (pending and not exists))
    and "Adding"
    or "Writing"
  local line = "**" .. label .. "**: " .. Tool.file_link_or_ticked(value, activity_context, "file") .. status_suffix(status_value)
  if not pending then return line end
  local content = tostring(args.content or "")
  if content == "" then return line end
  local chunks = {}
  for text_line in (content:gsub("\r\n", "\n"):gsub("\r", "\n") .. "\n"):gmatch("(.-)\n") do
    table.insert(chunks, "+" .. text_line)
  end
  local diff = table.concat(chunks, "\n")
  if #diff > 12000 then diff = diff:sub(1, 12000) .. "\n\n... truncated for transcript ..." end
  return line .. "\n\n" .. Tool.fenced(diff, "diff")
end

---Return edits normalized to a list of replacement tables.
---@param args table
---@return table[]
local function edit_list(args)
  args = type(args) == "table" and args or {}
  local edits = args.edits
  if type(edits) ~= "table" and (args.oldText ~= nil or args.newText ~= nil) then
    edits = { { oldText = args.oldText, newText = args.newText } }
  elseif type(edits) == "table" and (edits.oldText or edits.newText) then
    edits = { edits }
  end
  return type(edits) == "table" and edits or {}
end

---Return a readable diff preview for exact edit replacements.
---@param args table
---@return string|nil
local function edit_diff(args)
  local function normalize(text)
    return tostring(text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  end
  local chunks = {}
  for index, edit in ipairs(edit_list(args)) do
    if type(edit) == "table" then
      if #chunks > 0 then table.insert(chunks, "") end
      table.insert(chunks, "@@ edit " .. tostring(index) .. " @@")
      for line in (normalize(edit.oldText) .. "\n"):gmatch("(.-)\n") do
        table.insert(chunks, "-" .. line)
      end
      for line in (normalize(edit.newText) .. "\n"):gmatch("(.-)\n") do
        table.insert(chunks, "+" .. line)
      end
    end
  end
  if #chunks == 0 then return nil end
  local text = table.concat(chunks, "\n")
  if #text > 12000 then text = text:sub(1, 12000) .. "\n\n... truncated for transcript ..." end
  return Tool.fenced(text, "diff")
end

---Return compact edit activity with replacement diff preview.
---@param call table|nil
---@param status_value string|nil
---@return string
local function compact_edit_activity(call, status_value, _, activity_context)
  local args = call and call.arguments or {}
  local value = target(call)
  local line = "**Editing**: " .. Tool.file_link_or_ticked(value, activity_context, "file") .. status_suffix(status_value)
  local diff = pending_activity(status_value) and edit_diff(args) or nil
  return diff and (line .. "\n\n" .. diff) or line
end

---Return verbose read activity with a small result preview.
---@param call table|nil
---@param status_value string|nil
---@param result any
---@return string
local function read_activity_markdown(call, status_value, result, activity_context)
  local args = call and call.arguments or {}
  local lines = {
    "Inspecting project",
    "",
    "Tool: `read`"
  }
  if args.path then table.insert(lines, "Path: " .. Tool.file_link_or_ticked(args.path, activity_context)) end
  if status_value then table.insert(lines, "Status: " .. tostring(status_value)) end
  local text = Tool.result_text(result)
  if text ~= "" then
    table.insert(lines, "")
    table.insert(lines, Tool.fenced(Tool.first_lines(text, 3), "text"))
  end
  return table.concat(lines, "\n")
end

local READ_MAX_LINES = 2000
local READ_MAX_BYTES = 50 * 1024
local IMAGE_MAX_DIMENSION = 1024

local BASE64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

---Base64 encode binary data.
---@param data string
---@return string
local function base64_encode(data)
  data = tostring(data or "")
  local out = {}
  for i = 1, #data, 3 do
    local a = data:byte(i) or 0
    local b = data:byte(i + 1) or 0
    local c = data:byte(i + 2) or 0
    local triple = a * 65536 + b * 256 + c
    out[#out + 1] = BASE64_ALPHABET:sub(math.floor(triple / 262144) % 64 + 1, math.floor(triple / 262144) % 64 + 1)
    out[#out + 1] = BASE64_ALPHABET:sub(math.floor(triple / 4096) % 64 + 1, math.floor(triple / 4096) % 64 + 1)
    out[#out + 1] = i + 1 <= #data
      and BASE64_ALPHABET:sub(math.floor(triple / 64) % 64 + 1, math.floor(triple / 64) % 64 + 1)
      or "="
    out[#out + 1] = i + 2 <= #data
      and BASE64_ALPHABET:sub(triple % 64 + 1, triple % 64 + 1)
      or "="
    if i % (3 * 4096) == 1 then context.yield_ui() end
  end
  context.yield_ui()
  return table.concat(out)
end

local function detect_line_ending(text)
  local crlf = text:find("\r\n", 1, true)
  local lf = text:find("\n", 1, true)
  if not lf then return "\n" end
  if crlf and crlf <= lf then return "\r\n" end
  return "\n"
end

local function normalize_to_lf(text)
  return tostring(text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
end

local function restore_line_endings(text, ending)
  text = tostring(text or "")
  if ending == "\r\n" then return text:gsub("\n", "\r\n") end
  return text
end

local function strip_bom(text)
  text = tostring(text or "")
  if text:sub(1, 3) == "\239\187\191" then
    return "\239\187\191", text:sub(4)
  end
  return "", text
end

local FUZZY_REPLACEMENTS = {
  ["\226\128\152"] = "'",
  ["\226\128\153"] = "'",
  ["\226\128\156"] = '"',
  ["\226\128\157"] = '"',
  ["\226\128\147"] = "-",
  ["\226\128\148"] = "-",
  ["\194\160"] = " "
}

local function next_utf8_char(text, index)
  local utf8api = _G.utf8extra
  local pattern = utf8api and utf8api.charpattern
  if pattern then
    local char = text:sub(index):match("^" .. pattern)
    if char and char ~= "" then return index + #char, char end
  end
  return index + 1, text:sub(index, index)
end

local function append_fuzzy_char(out, map, text, index)
  local next_index, char = next_utf8_char(text, index)
  table.insert(out, FUZZY_REPLACEMENTS[char] or char)
  if map then table.insert(map, { start = index, finish = next_index - 1 }) end
  return next_index
end

local function normalize_for_fuzzy_match(text, with_map)
  text = normalize_to_lf(text)
  local out = {}
  local map = with_map and {} or nil
  local line_start = 1
  local line_count = 0
  while line_start <= #text do
    local newline = text:find("\n", line_start, true)
    local line_finish = newline and (newline - 1) or #text
    local line = text:sub(line_start, line_finish)
    local trimmed = line:gsub("%s+$", "")
    local limit = line_start + #trimmed - 1
    local index = line_start
    while index <= limit do
      if with_map then
        index = append_fuzzy_char(out, map, text, index)
      else
        index = append_fuzzy_char(out, nil, text, index)
      end
    end
    if newline and newline < #text then
      table.insert(out, "\n")
      if with_map then table.insert(map, { start = newline, finish = newline }) end
    end
    line_count = line_count + 1
    if line_count % 200 == 0 then context.yield_ui() end
    if not newline then break end
    line_start = newline + 1
  end
  return table.concat(out), map
end

local function fuzzy_original_range(map, index, length)
  local first = map and map[index]
  local last = map and map[index + length - 1]
  if not first or not last then return nil end
  return first.start, last.finish - first.start + 1
end

local function count_occurrences(text, needle)
  if needle == "" then return 0 end
  local count = 0
  local index = 1
  local steps = 0
  while true do
    local found = text:find(needle, index, true)
    if not found then break end
    count = count + 1
    index = found + #needle
    steps = steps + 1
    if steps % 200 == 0 then context.yield_ui() end
  end
  return count
end

local function find_edit_match(content, old_text)
  local index = content:find(old_text, 1, true)
  if index then
    return {
      content = content,
      index = index,
      length = #old_text,
      occurrences = count_occurrences(content, old_text)
    }
  end
  local fuzzy_content, fuzzy_map = normalize_for_fuzzy_match(content, true)
  local fuzzy_old = normalize_for_fuzzy_match(old_text)
  index = fuzzy_content:find(fuzzy_old, 1, true)
  if not index then return nil end
  local original_index, original_length = fuzzy_original_range(fuzzy_map, index, #fuzzy_old)
  if not original_index then return nil end
  return {
    content = content,
    index = original_index,
    length = original_length,
    occurrences = count_occurrences(fuzzy_content, fuzzy_old)
  }
end

local function unified_diff(path, old_text, new_text, matches)
  if old_text == new_text then return "" end
  local old_lines = context.split_lines(old_text)
  local new_lines = context.split_lines(new_text)
  local function newlines(text, first, last)
    local count, position = 0, first
    while true do
      position = text:find("\n", position, true)
      if not position or position > last then return count end
      count, position = count + 1, position + 1
      if count % 200 == 0 then context.yield_ui() end
    end
  end
  -- Exact replacement offsets give stable anchors without comparing the whole
  -- unchanged middle of a file or allocating a quadratic line-diff matrix.
  local ranges, old_line, new_line, position = {}, 1, 1, 1
  for _, match in ipairs(matches) do
    local gap = newlines(old_text, position, match.index - 1)
    old_line, new_line = old_line + gap, new_line + gap
    local old_end = old_line + newlines(old_text, match.index, match.index + match.length - 1)
    local new_end = new_line + newlines(match.new_text, 1, #match.new_text)
    local first_old, first_new = old_line, new_line
    while first_old <= old_end and first_new <= new_end
      and old_lines[first_old] == new_lines[first_new] do
      first_old, first_new = first_old + 1, first_new + 1
    end
    local last_old, last_new = old_end, new_end
    while last_old >= first_old and last_new >= first_new
      and old_lines[last_old] == new_lines[last_new] do
      last_old, last_new = last_old - 1, last_new - 1
    end
    if first_old <= last_old or first_new <= last_new then
      local range = {
        old_start = math.max(1, first_old - 3),
        new_start = math.max(1, first_new - 3),
        old_end = math.min(#old_lines, last_old + 3),
        new_end = math.min(#new_lines, last_new + 3)
      }
      local previous = ranges[#ranges]
      if previous and range.old_start <= previous.old_end + 1 then
        previous.old_end = math.max(previous.old_end, range.old_end)
        previous.new_end = math.max(previous.new_end, range.new_end)
      else ranges[#ranges + 1] = range end
    end
    old_line, new_line, position = old_end, new_end, match.index + match.length
  end
  local out = { "--- " .. path, "+++ " .. path }
  local function emit(prefix, lines, first, last)
    for index = first, last do
      out[#out + 1] = prefix .. lines[index]
      if index % 200 == 0 then context.yield_ui() end
    end
  end
  for _, range in ipairs(ranges) do
    local first_old, first_new = range.old_start, range.new_start
    local last_old, last_new = range.old_end, range.new_end
    while first_old <= last_old and first_new <= last_new
      and old_lines[first_old] == new_lines[first_new] do
      first_old, first_new = first_old + 1, first_new + 1
    end
    while last_old >= first_old and last_new >= first_new
      and old_lines[last_old] == new_lines[last_new] do
      last_old, last_new = last_old - 1, last_new - 1
    end
    out[#out + 1] = string.format("@@ -%d,%d +%d,%d @@",
      range.old_start, range.old_end - range.old_start + 1,
      range.new_start, range.new_end - range.new_start + 1)
    emit(" ", old_lines, range.old_start, first_old - 1)
    emit("-", old_lines, first_old, last_old)
    emit("+", new_lines, first_new, last_new)
    emit(" ", old_lines, last_old + 1, range.old_end)
  end
  return table.concat(out, "\n")
end

local function truncate_read_output(text, start_line, total_lines, user_limit)
  local lines = context.split_lines(text)
  local out = {}
  local bytes = 0
  local truncated = false
  local max_lines = user_limit or READ_MAX_LINES
  for index, line in ipairs(lines) do
    local line_bytes = #line + (index > 1 and 1 or 0)
    if #out >= max_lines or bytes + line_bytes > READ_MAX_BYTES then
      truncated = true
      break
    end
    table.insert(out, line)
    bytes = bytes + line_bytes
    if index % 200 == 0 then context.yield_ui() end
  end
  local output = table.concat(out, "\n")
  if text:sub(-1) == "\n" and not truncated then output = output .. "\n" end
  local end_line = start_line + #out - 1
  if truncated or start_line + #out - 1 < total_lines then
    local next_offset = math.max(start_line, end_line + 1)
    output = output .. string.format(
      "\n\n[Showing lines %d-%d of %d. Use offset=%d to continue.]",
      start_line,
      math.max(start_line, end_line),
      total_lines,
      next_offset
    )
  end
  return output
end

---Return scaled image dimensions within the configured maximum.
---@param width integer
---@param height integer
---@return integer width
---@return integer height
local function scaled_image_size(width, height)
  width = tonumber(width) or 0
  height = tonumber(height) or 0
  local max_dimension = math.max(width, height)
  if max_dimension <= IMAGE_MAX_DIMENSION then return width, height end
  local scale = IMAGE_MAX_DIMENSION / max_dimension
  return math.max(1, math.floor(width * scale + 0.5)), math.max(1, math.floor(height * scale + 0.5))
end

---Read an image file and return provider-ready attachment metadata.
---@param absolute string
---@return table|string result
local function read_image_file(absolute)
  local image, load_err = canvas.load_image(absolute)
  if not image then
    return "Could not read image file " .. absolute .. ": " .. tostring(load_err or "image load failed")
  end
  context.yield_ui()
  local original_width, original_height = image:get_size()
  local sent_width, sent_height = scaled_image_size(original_width, original_height)
  local normalized = image
  if sent_width ~= original_width or sent_height ~= original_height then
    normalized = image:scaled(sent_width, sent_height, "nearest")
    context.yield_ui()
  end
  local temp_path = string.format(
    "%s%sassistant-read-image-%08x.png",
    os.getenv("TMPDIR") or "/tmp",
    PATHSEP,
    math.random(0, 0xffffffff)
  )
  local saved, save_err = normalized:save_image(temp_path)
  if not saved then
    return "Could not normalize image file " .. absolute .. ": " .. tostring(save_err or "image save failed")
  end
  local png_data, read_err = context.read_file(temp_path)
  os.remove(temp_path)
  if not png_data then
    return "Could not read normalized image file " .. absolute .. ": " .. tostring(read_err or "temporary image read failed")
  end
  local encoded = base64_encode(png_data)
  local text = string.format(
    "Read image file %s [image/png] original %dx%d, sent %dx%d.",
    absolute,
    original_width,
    original_height,
    sent_width,
    sent_height
  )
  return {
    text = text,
    attachments = {
      {
        type = "image",
        mime_type = "image/png",
        data = encoded,
        path = absolute,
        original_width = original_width,
        original_height = original_height,
        width = sent_width,
        height = sent_height
      }
    }
  }
end

---Handle matches.
---@param line string
---@param text string
---@param search_type "plain"|"regex"|"luapattern"|string
---@return boolean
local function matches(line, text, search_type)
  if search_type == "regex" and regex then
    return regex.match(text, line) ~= nil
  elseif search_type == "luapattern" then
    return line:find(text) ~= nil
  end
  return line:find(text, 1, true) ~= nil
end

---Handle scan file.
---@param path string
---@param text string
---@param search_type string
---@param out string[]
---@return boolean?
local function scan_file(path, text, search_type, out)
  local data = context.read_file(path)
  if not data then return end
  if context.looks_binary(data) then return true end
  local line_no = 1
  for line in (data .. "\n"):gmatch("(.-)\n") do
    if matches(line, text, search_type) then
      local limited_line = context.limit_text(line, 2000)
      table.insert(out, string.format("%s:%d:%s", path, line_no, limited_line))
      if #out >= 200 then return false end
    end
    line_no = line_no + 1
    if line_no % 200 == 0 then context.yield_ui() end
  end
  return true
end

---Handle scan dir.
---@param path string
---@param text string
---@param search_type string
---@param out string[]
---@param state table?
---@return boolean
local function scan_dir(path, text, search_type, out, state)
  state = state or { count = 0 }
  for _, name in ipairs(system.list_dir(path) or {}) do
    if name ~= ".git" and name ~= ".pragtical" then
      local child = path .. PATHSEP .. name
      local info = system.get_file_info(child)
      state.count = state.count + 1
      if state.count % 50 == 0 then context.yield_ui() end
      if info and info.type == "dir" then
        if scan_dir(child, text, search_type, out, state) == false then return false end
      elseif info and info.type == "file" then
        if scan_file(child, text, search_type, out) == false then return false end
      end
    end
  end
  return true
end

local threaded_file_tool_id = 0

local function next_threaded_file_tool_id()
  threaded_file_tool_id = threaded_file_tool_id + 1
  return threaded_file_tool_id
end

local function thread_available()
  return type(thread) == "table"
    and type(thread.create) == "function"
    and type(thread.get_channel) == "function"
end

local function threaded_search_coordinator(tool_id, root, text, search_type, pathsep, workers, max_results)
  local function worker_find_in_file(tool_id, worker_id, text, search_type, max_results)
    local jobs = thread.get_channel("assistant_search_jobs_" .. tool_id .. "_" .. worker_id)
    local results = thread.get_channel("assistant_search_results_" .. tool_id .. "_" .. worker_id)
    local stop = thread.get_channel("assistant_search_stop_" .. tool_id)

    local function line_matches(line)
      if search_type == "regex" and regex then
        return regex.match(text, line) ~= nil
      elseif search_type == "luapattern" then
        return line:find(text) ~= nil
      end
      return line:find(text, 1, true) ~= nil
    end

    local function looks_binary(data)
      if type(data) ~= "string" then return false end
      if data:find("%z") then return true end
      local limit = math.min(#data, 8192)
      if limit == 0 then return false end
      local controls = 0
      for i = 1, limit do
        local byte = data:byte(i)
        if byte < 0x20 and byte ~= 0x09 and byte ~= 0x0a and byte ~= 0x0c and byte ~= 0x0d then
          controls = controls + 1
        end
      end
      return controls / limit > 0.05
    end

    local path = jobs:wait()
    while path ~= "{{stop}}" do
      if stop:first() == "stop" then break end
      local out = {}
      local handle = io.open(path, "rb")
      if handle then
        local data = handle:read("*a")
        handle:close()
        if data and not looks_binary(data) then
          local line_no = 1
          for line in (data .. "\n"):gmatch("(.-)\n") do
            if line_matches(line) then
              local limited_line = line
              if #limited_line > 2000 then
                limited_line = limited_line:sub(1, 2000) .. "...[truncated]"
              end
              table.insert(out, string.format("%s:%d:%s", path, line_no, limited_line))
              if #out >= max_results then break end
            end
            line_no = line_no + 1
          end
        end
      end
      results:push(#out > 0 and out or true)
      jobs:pop()
      path = jobs:wait()
    end
    results:push("finished")
  end

  local status = thread.get_channel("assistant_search_status_" .. tool_id)
  local stop = thread.get_channel("assistant_search_stop_" .. tool_id)
  local jobs = {}
  local worker_threads = {}
  for worker_id = 1, workers do
    jobs[worker_id] = thread.get_channel("assistant_search_jobs_" .. tool_id .. "_" .. worker_id)
    worker_threads[worker_id] = thread.create(
      "assearchw" .. tool_id .. "_" .. worker_id,
      worker_find_in_file,
      tool_id,
      worker_id,
      text,
      search_type,
      max_results
    )
  end

  local directories = { root }
  local current_worker = 1
  local scanned = 0
  while #directories > 0 and stop:first() ~= "stop" do
    local directory = table.remove(directories, 1)
    for _, name in ipairs(system.list_dir(directory) or {}) do
      if name ~= ".git" and name ~= ".pragtical" then
        local child = directory .. pathsep .. name
        local info = system.get_file_info(child)
        scanned = scanned + 1
        if info and info.type == "dir" then
          table.insert(directories, child)
        elseif info and info.type == "file" then
          jobs[current_worker]:push(child)
          current_worker = current_worker + 1
          if current_worker > workers then current_worker = 1 end
        end
      end
    end
    if scanned % 200 == 0 then
      status:clear()
      status:push(scanned)
    end
  end

  for worker_id = 1, workers do
    jobs[worker_id]:push("{{stop}}")
  end
  for _, worker in ipairs(worker_threads) do
    if worker then worker:wait() end
  end
  status:clear()
  status:push("finished")
end

local function drain_threaded_search_results(tool_id, workers, out, max_results)
  if #out >= max_results then return false, true end
  local found = false
  for worker_id = 1, workers do
    local channel = thread.get_channel("assistant_search_results_" .. tool_id .. "_" .. worker_id)
    local value = channel:first()
    while value do
      channel:pop()
      if type(value) == "table" then
        for _, line in ipairs(value) do
          if #out >= max_results then return true, true end
          table.insert(out, line)
          if #out >= max_results then return true, true end
        end
      end
      found = true
      value = channel:first()
    end
  end
  return found, false
end

local function threaded_scan_dir(path, text, search_type, out)
  if not thread_available() then return scan_dir(path, text, search_type, out) end
  local tool_id = next_threaded_file_tool_id()
  local workers = math.max(1, math.min(8, math.ceil((thread.get_cpu_count() or 2) / 2)))
  local max_results = 200
  local coordinator = thread.create(
    "assearch" .. tool_id,
    threaded_search_coordinator,
    tool_id,
    path,
    text,
    search_type,
    PATHSEP,
    workers,
    max_results
  )
  if not coordinator then return scan_dir(path, text, search_type, out) end
  local status = thread.get_channel("assistant_search_status_" .. tool_id)
  local stop = thread.get_channel("assistant_search_stop_" .. tool_id)
  local done = false
  while not done do
    local _, full = drain_threaded_search_results(tool_id, workers, out, max_results)
    if full then
      stop:push("stop")
      done = true
    end
    local value = status:first()
    if value == "finished" then
      status:pop()
      done = true
    elseif value ~= nil then
      status:pop()
    end
    context.yield_ui()
  end
  while drain_threaded_search_results(tool_id, workers, out, max_results) do
    context.yield_ui()
  end
  coordinator:wait()
  stop:clear()
  return #out < max_results
end

---List dir.
---@param path string
---@param recursive boolean
---@param pattern string?
---@param out string[]
---@param state table?
---@return boolean
local function list_dir(path, recursive, pattern, out, state)
  state = state or { count = 0, max = 500, bytes = 0, output_limit = context.OUTPUT_LIMIT }
  context.yield_ui()
  local names = system.list_dir(path) or {}
  context.yield_ui()
  for _, name in ipairs(names) do
    if name ~= ".git" and name ~= ".pragtical" then
      local child = path .. PATHSEP .. name
      local info = system.get_file_info(child)
      state.count = state.count + 1
      if state.count % 20 == 0 then context.yield_ui() end
      if not pattern or child:find(pattern, 1, true) or name:find(pattern, 1, true) then
        table.insert(out, child)
        state.bytes = (state.bytes or 0) + #child + 1
        if #out >= state.max then return false end
        if state.bytes >= (state.output_limit or context.OUTPUT_LIMIT) then
          state.truncated = "output limit"
          return false
        end
      end
      if recursive and info and info.type == "dir" then
        if list_dir(child, recursive, pattern, out, state) == false then return false end
      end
    end
  end
  return true
end

local function threaded_list_worker(tool_id, root, recursive, pattern, max_results, output_limit, pathsep)
  if pattern == false then pattern = nil end
  local output = thread.get_channel("assistant_list_results_" .. tool_id)
  local directories = { root }
  local count = 0
  local bytes = 0
  local batch = {}
  while #directories > 0 do
    local directory = table.remove(directories, 1)
    for _, name in ipairs(system.list_dir(directory) or {}) do
      if name ~= ".git" and name ~= ".pragtical" then
        local child = directory .. pathsep .. name
        local info = system.get_file_info(child)
        if not pattern or child:find(pattern, 1, true) or name:find(pattern, 1, true) then
          table.insert(batch, child)
          count = count + 1
          bytes = bytes + #child + 1
          if #batch >= 200 then
            output:push(batch)
            batch = {}
          end
          if count >= max_results or bytes >= output_limit then
            output:push(batch)
            output:push(bytes >= output_limit and "output_limit" or "max_results")
            return
          end
        end
        if recursive and info and info.type == "dir" then
          table.insert(directories, child)
        end
      end
    end
  end
  if #batch > 0 then output:push(batch) end
  output:push("finished")
end

local function threaded_list_dir(path, recursive, pattern, out, state)
  if not thread_available() then return list_dir(path, recursive, pattern, out, state) end
  local tool_id = next_threaded_file_tool_id()
  local worker = thread.create(
    "aslist" .. tool_id,
    threaded_list_worker,
    tool_id,
    path,
    recursive,
    pattern or false,
    state.max,
    state.output_limit,
    PATHSEP
  )
  if not worker then return list_dir(path, recursive, pattern, out, state) end
  local output = thread.get_channel("assistant_list_results_" .. tool_id)
  local done = false
  while not done do
    local value = output:first()
    if type(value) == "table" then
      for _, item in ipairs(value) do
        table.insert(out, item)
      end
      output:pop()
    elseif value == "output_limit" then
      state.truncated = "output limit"
      output:pop()
      done = true
    elseif value == "max_results" or value == "finished" then
      output:pop()
      done = true
    end
    context.yield_ui()
  end
  worker:wait()
  output:clear()
  return state.truncated == nil
end

---Search for text in files below a project directory.
---@param directory string
---@param text string?
---@param search_type "plain"|"regex"|"luapattern"|string?
---@return string result
function filetools.search(directory, text, search_type)
  local path, err = context.assert_read_path(directory)
  if not path then return err end
  local info = system.get_file_info(path)
  if not info or info.type ~= "dir" then return "not a directory: " .. path end
  text = context.optional_text(text)
  if not text or text == "" then
    return "missing search text"
  end
  search_type = search_type or "plain"
  local narrowed_note
  if search_type == "plain" then
    local replacement_target = exact_replacement_target(active_user_prompt())
    if broad_exact_replacement_query(replacement_target, text) then
      narrowed_note = string.format(
        "Search query `%s` was narrowed to the exact old value `%s` from the user's replacement request.",
        tostring(text),
        tostring(replacement_target)
      )
      text = replacement_target
    end
  end
  local results = {}
  threaded_scan_dir(path, text or "", search_type, results)
  if #results == 0 then
    if narrowed_note then
      return narrowed_note .. "\nNo results for the exact old value."
    end
    return "No results."
  end
  local output = table.concat(results, "\n")
  if narrowed_note then
    output = narrowed_note .. "\n" .. output
  end
  return output
end

---List files and directories in a project directory.
---@param directory string
---@param recursive boolean|string?
---@param max_results number?
---@param pattern string?
---@return string result
function filetools.list(directory, recursive, max_results, pattern)
  local path, err = context.assert_read_path(directory)
  if not path then return err end
  local info = system.get_file_info(path)
  if not info or info.type ~= "dir" then return "not a directory: " .. path end
  local results = {}
  local state = {
    count = 0,
    max = tonumber(max_results) or 500,
    bytes = 0,
    output_limit = context.OUTPUT_LIMIT
  }
  threaded_list_dir(path, recursive == true or recursive == "true", context.optional_text(pattern), results, state)
  table.sort(results)
  if #results == 0 then return "No files." end
  local output = table.concat(results, "\n")
  if state.truncated then
    return context.limited(output, state.output_limit) .. string.format(
      "\n... stopped after reaching the %d byte tool output limit; narrow the directory, pattern, or max_results for more ...",
      state.output_limit
    )
  end
  return context.limited(output)
end

---Read a project file with optional 1-based offset and line limit.
---@param path string
---@param offset number|string|nil
---@param limit number|string|nil
---@return string result
function filetools.read(path, offset, limit)
  local absolute, err = context.assert_read_path(path)
  if not absolute then return err end
  context.yield_ui()
  local is_image = ImageView.is_supported(absolute)
  if is_image then
    return read_image_file(absolute)
  end
  local data, read_err = context.read_file(absolute)
  if not data then return read_err or "" end
  context.yield_ui()
  local normalized = normalize_to_lf(data)
  local all_lines = context.split_lines(normalized)
  local total_lines = #all_lines
  local start_line = math.max(1, tonumber(offset) or 1)
  if start_line > math.max(total_lines, 1) then
    return string.format("Offset %d is beyond end of file (%d lines total)", start_line, total_lines)
  end
  local requested_limit = tonumber(limit)
  local end_line = requested_limit and math.min(total_lines, start_line + math.max(0, requested_limit) - 1) or total_lines
  local selected = {}
  for index = start_line, end_line do
    table.insert(selected, all_lines[index] or "")
    if (index - start_line + 1) % 200 == 0 then context.yield_ui() end
  end
  local selected_text = table.concat(selected, "\n")
  if normalized:sub(-1) == "\n" and end_line == total_lines then selected_text = selected_text .. "\n" end
  return truncate_read_output(selected_text, start_line, total_lines, requested_limit)
end

---Write a complete project file after confirmation.
---@param path string
---@param content string
---@return boolean ok
---@return string result
function filetools.write_file(path, content)
  if context.contains_omitted_tool_argument({ path = path, content = content }) then
    return false, "refusing to write file from compacted historical placeholder content"
  end
  local absolute, err = context.assert_write_path(path, content or "")
  if not absolute then return false, err end
  local existed = system.get_file_info(absolute) ~= nil
  context.yield_ui()
  local current = context.read_file(absolute) or ""
  context.yield_ui()
  if not context.confirm("write", absolute, content or "") then
    return false, "user denied file write"
  end
  local text = tostring(content or "")
  context.yield_ui()
  local ok, write_err = context.write_file(absolute, text)
  if not ok then return false, write_err end
  context.yield_ui()
  local action = existed and "replaced" or "created"
  return true, context.edit_summary(action, absolute, current, text)
end

---Edit a project file with exact text replacements.
---@param path string
---@param edits table
---@param oldText string|nil
---@param newText string|nil
---@return boolean ok
---@return string result
function filetools.edit(path, edits, oldText, newText)
  if type(edits) ~= "table" and (oldText ~= nil or newText ~= nil) then
    edits = { { oldText = oldText, newText = newText } }
  end
  if context.contains_omitted_tool_argument({ path = path, edits = edits }) then
    return false, "refusing to edit file from compacted historical placeholder content"
  end
  if type(edits) ~= "table" then
    return false, "edit tool input is invalid. edits must contain at least one replacement."
  end
  if edits.oldText or edits.newText then edits = { edits } end
  if #edits == 0 then
    return false, "edit tool input is invalid. edits must contain at least one replacement."
  end
  local absolute, err = context.assert_write_path(path, "Edit file")
  if not absolute then return false, err end
  context.yield_ui()
  local raw, read_err = context.read_file(absolute)
  if not raw then return false, read_err or ("could not read file: " .. tostring(path)) end
  context.yield_ui()
  local bom, without_bom = strip_bom(raw)
  local ending = detect_line_ending(without_bom)
  local content = normalize_to_lf(without_bom)
  local base_content = content
  local matches = {}
  for index, edit in ipairs(edits) do
    if index % 20 == 0 then context.yield_ui() end
    if type(edit) ~= "table" then
      return false, string.format("edits[%d] must be an object.", index)
    end
    local old_text = normalize_to_lf(tostring(edit.oldText or ""))
    local new_text = normalize_to_lf(tostring(edit.newText or ""))
    if old_text == "" then
      return false, string.format("edits[%d].oldText must not be empty in %s.", index, tostring(path))
    end
    local match = find_edit_match(base_content, old_text)
    if not match then
      return false, string.format("Could not find edits[%d] in %s. The oldText must match exactly including all whitespace and newlines.", index, tostring(path))
    end
    if match.occurrences > 1 then
      return false, string.format("Found %d occurrences of edits[%d] in %s. Each oldText must be unique. Please provide more context to make it unique.", match.occurrences, index, tostring(path))
    end
    table.insert(matches, {
      edit_index = index,
      index = match.index,
      length = match.length,
      new_text = new_text
    })
  end
  table.sort(matches, function(a, b) return a.index < b.index end)
  context.yield_ui()
  for index = 2, #matches do
    if index % 100 == 0 then context.yield_ui() end
    local previous = matches[index - 1]
    local current = matches[index]
    if previous.index + previous.length > current.index then
      return false, string.format("edits[%d] and edits[%d] overlap in %s. Merge them into one edit or target disjoint regions.", previous.edit_index, current.edit_index, tostring(path))
    end
  end
  local new_content = base_content
  for index = #matches, 1, -1 do
    if index % 100 == 0 then context.yield_ui() end
    local match = matches[index]
    new_content = new_content:sub(1, match.index - 1) .. match.new_text .. new_content:sub(match.index + match.length)
  end
  if new_content == base_content then
    return false, string.format("No changes made to %s. The replacements produced identical content.", tostring(path))
  end
  local final = bom .. restore_line_endings(new_content, ending)
  context.yield_ui()
  local diff = unified_diff(context.project_relative(absolute), base_content, new_content, matches)
  if not context.confirm("edit", absolute, diff) then
    return false, "user denied file edit"
  end
  context.yield_ui()
  local ok, write_err = context.write_file(absolute, final)
  if not ok then return false, write_err end
  context.yield_ui()
  return true, table.concat({
    string.format("Successfully replaced %d block(s) in %s.", #edits, tostring(path)),
    diff
  }, "\n")
end

---Return metadata and a content hash for a project path.
---@param path string
---@return string result
function filetools.file_info(path)
  local absolute, err = context.assert_read_path(path)
  if not absolute then return err end
  local info = system.get_file_info(absolute)
  if not info then return "not found: " .. absolute end
  local data = info.type == "file" and context.read_file(absolute) or nil
  return string.format(
    "path: %s\ntype: %s\nsize: %s\nmodified: %s\nhash: %s",
    absolute,
    tostring(info.type),
    tostring(info.size or ""),
    tostring(info.modified or ""),
    data and context.hash_text(data) or ""
  )
end

filetools.tools = {
  Tool:new({
    name = "read",
    callback = filetools.read,
    activity_label = function() return "Inspecting project" end,
    activity_markdown = read_activity_markdown,
    compact_activity_markdown = compact_file_activity("Reading"),
    description = "Read the contents of a file. Supports text files and images (jpg, jpeg, png, gif, webp, bmp, svg, and other Pragtical-supported image formats). Images are sent as attachments. For text files, output is truncated to 2000 lines or 50KB (whichever is hit first). Use offset/limit for large files. When you need the full file, continue with offset until complete.",
    read_only = true,
    requires_approval = read_approval("path"),
    params = {
      { name = "path", description = "Path to the file to read (relative or absolute)", type = "string" },
      { name = "offset", description = "Line number to start reading from (1-indexed)", type = "number", required = false },
      { name = "limit", description = "Maximum number of lines to read", type = "number", required = false }
    }
  }),
  Tool:new({
    name = "search",
    callback = filetools.search,
    activity_label = function() return "Inspecting project" end,
    compact_activity_markdown = compact_search_activity,
    description = "Search for text in a project directory. For exact replacement tasks, search the complete old value from the user first and do not broaden to substrings unless explicitly asked.",
    read_only = true,
    requires_approval = read_approval("directory"),
    params = {
      { name = "directory", description = "Directory to search.", type = "string" },
      { name = "text", description = "Search query. Interpreted as literal text, a Lua pattern, or a regular expression according to search_type.", type = "string" },
      { name = "search_type", description = "How to interpret text: plain for literal substring search, luapattern for Lua patterns, regex for regular expressions. Default: plain.", type = "string", enum = { "plain", "regex", "luapattern" }, required = false }
    }
  }),
  Tool:new({
    name = "list",
    callback = filetools.list,
    activity_label = function() return "Inspecting project" end,
    compact_activity_markdown = compact_file_activity("Inspecting project"),
    description = "List files and directories inside a project directory.",
    read_only = true,
    requires_approval = read_approval("directory"),
    params = {
      { name = "directory", description = "Directory to list.", type = "string" },
      { name = "recursive", description = "Whether to recurse into subdirectories. Default: false.", type = "boolean", required = false },
      { name = "max_results", description = "Maximum number of paths to return. Default: 500.", type = "number", required = false },
      { name = "pattern", description = "Optional plain text path filter. Omit this field when no filter is needed; do not send None/null.", type = "string", required = false }
    }
  }),
  Tool:new({
    name = "file_info",
    callback = filetools.file_info,
    activity_label = function() return "Inspecting project" end,
    compact_activity_markdown = compact_file_activity("Inspecting project"),
    description = "Get project file metadata and content hash.",
    read_only = true,
    requires_approval = read_approval("path"),
    params = {
      { name = "path", description = "File or directory path to inspect.", type = "string" }
    }
  }),
  Tool:new({
    name = "write",
    callback = filetools.write_file,
    denied_result = file_mutation_denied_result,
    activity_label = function() return "Editing files" end,
    compact_activity_markdown = compact_write_activity,
    description = "Write content to a file. Creates the file if it doesn't exist, overwrites if it does. Automatically creates parent directories.",
    params = {
      { name = "path", description = "Path to the file to write (relative or absolute)", type = "string" },
      { name = "content", description = "Content to write to the file", type = "string" }
    }
  }),
  Tool:new({
    name = "edit",
    callback = filetools.edit,
    denied_result = file_mutation_denied_result,
    activity_label = function() return "Editing files" end,
    compact_activity_markdown = compact_edit_activity,
    description = "Edit a single file using exact text replacement. Every edits[].oldText must match a unique, non-overlapping region of the original file. If two changes affect the same block or nearby lines, merge them into one edit instead of emitting overlapping edits. Do not include large unchanged regions just to connect distant changes. After an overlap or ambiguity error, revise the conflicting blocks using unique, disjoint context; do not retry the unchanged batch. Group independent replacements for the same verified documentation update in one call.",
    params = {
      { name = "path", description = "Path to the file to edit (relative or absolute)", type = "string" },
      {
        name = "edits",
        description = "One or more targeted replacements. Each edit is matched against the original file, not incrementally. Do not include overlapping or nested edits. If two changes touch the same block or nearby lines, merge them into one edit instead.",
        schema = {
          type = "array",
          items = {
            type = "object",
            additionalProperties = false,
            required = { "oldText", "newText" },
            properties = {
              oldText = {
                type = "string",
                description = "Exact text for one targeted replacement. It must be unique in the original file and must not overlap with any other edits[].oldText in the same call."
              },
              newText = {
                type = "string",
                description = "Replacement text for this targeted edit."
              }
            }
          }
        }
      },
      { name = "oldText", description = "Legacy single-edit exact text to replace. Prefer edits[].oldText.", type = "string", required = false },
      { name = "newText", description = "Legacy single-edit replacement text. Prefer edits[].newText.", type = "string", required = false }
    }
  })
}

return filetools
