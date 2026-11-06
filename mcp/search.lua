local M = {}

local function words(text)
  local result = {}
  text = tostring(text or ""):gsub("(%l)(%u)", "%1 %2"):lower()
  for word in text:gmatch("[%w\128-\255]+") do result[word] = true end
  return result
end

local function schema_text(schema, parts, depth)
  if type(schema) ~= "table" or depth > 16 then return end
  if type(schema.description) == "string" then parts[#parts + 1] = schema.description end
  for key, value in pairs(type(schema.properties) == "table" and schema.properties or {}) do
    parts[#parts + 1] = tostring(key)
    schema_text(value, parts, depth + 1)
  end
  schema_text(schema.items, parts, depth + 1)
  for _, key in ipairs({ "oneOf", "anyOf", "allOf" }) do
    for _, value in ipairs(type(schema[key]) == "table" and schema[key] or {}) do schema_text(value, parts, depth + 1) end
  end
end

-- Weight names above descriptions; query coverage wins before relevance scores.
function M.rank(entries, query, limit)
  local terms, matches = words(query), {}
  for _, entry in ipairs(entries) do
    local parts = { type(entry.description) == "string" and entry.description or "" }
    schema_text(entry.input_schema, parts, 0)
    local names, text, server = words(entry.name), words(table.concat(parts, " ")), words(entry.server_description)
    local covered, score = 0, 0
    for term in pairs(terms) do
      local weight = (names[term] and 4 or 0) + (text[term] and 2 or 0) + (server[term] and 1 or 0)
      if weight > 0 then covered, score = covered + 1, score + weight end
    end
    if entry.name:lower() == query:lower() then score = score + 100 end
    if covered > 0 then matches[#matches + 1] = { entry = entry, covered = covered, score = score } end
  end
  table.sort(matches, function(a, b)
    if a.covered ~= b.covered then return a.covered > b.covered end
    if a.score ~= b.score then return a.score > b.score end
    return a.entry.name < b.entry.name
  end)
  local result = {}
  for i = 1, math.min(limit, #matches) do result[i] = matches[i].entry end
  return result
end

return M
