local audit = {}

-- Share a time budget across all message and argument hashes in one request.
-- Checking only between messages can block the UI on a single large result.
function audit.new_hash()
  local deadline = system.get_time() + 0.004
  return function(text)
    local hash = 2166136261
    for start = 1, #text, 65536 do
      for index = start, math.min(start + 65535, #text) do
        hash = (hash * 16777619 + text:byte(index)) % 4294967296
      end
      if coroutine.isyieldable() and system.get_time() >= deadline then
        coroutine.yield()
        deadline = system.get_time() + 0.004
      end
    end
    return string.format("%08x", hash)
  end
end

-- Stop as soon as the normalized preview is known. A trailing space might
-- still be trimmed, so only count it when followed by another character.
function audit.preview(text, limit)
  local preview = ""
  for start = 1, math.min(#text, limit or #text), 512 do
    preview = (preview .. text:sub(start, start + 511)):gsub("%s+", " "):gsub("^ ", "")
    if #preview > 221 or (#preview == 221 and preview:sub(-1) ~= " ") then
      return preview:sub(1, 220) .. "..."
    end
  end
  return (preview:gsub(" $", ""))
end

return audit
