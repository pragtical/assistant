local jsonutil = require "plugins.assistant.jsonutil"
local M = {}

---Convert MCP content without automatically following links or running HTML.
function M.result(server, result)
  local output = { server = server, structuredContent = result.structuredContent,
    isError = result.isError == true, content = {}, attachments = {} }
  for _, block in ipairs(result.content or result.contents or {}) do
    if block.type == "image" and type(block.data) == "string"
      and (block.mimeType == "image/png" or block.mimeType == "image/jpeg" or block.mimeType == "image/webp") then
      output.attachments[#output.attachments + 1] = { type = "image", data = block.data, mime_type = block.mimeType }
      output.content[#output.content + 1] = { type = "text", text = "Image returned by MCP server " .. server }
    elseif block.type == "text" or block.type == "resource_link" then output.content[#output.content + 1] = block
    elseif block.type == "resource" and type(block.resource) == "table" then
      local resource = block.resource
      output.content[#output.content + 1] = { type = "resource", resource = {
        uri = resource.uri, mimeType = resource.mimeType, text = resource.text,
        binary = resource.blob and "Binary resource omitted" or nil } }
    elseif block.uri then
      output.content[#output.content + 1] = { uri = block.uri, mimeType = block.mimeType,
        text = block.text, binary = block.blob and "Binary resource omitted" or nil }
    else output.content[#output.content + 1] = { type = "text", text = "Unsupported MCP content: " .. tostring(block.type) } end
  end
  if result.messages then
    output.messages = {}
    for _, message in ipairs(result.messages) do
      local converted = M.result(server, { content = { message.content } })
      output.messages[#output.messages + 1] = { role = message.role, content = converted.content }
      for _, attachment in ipairs(converted.attachments) do
        output.attachments[#output.attachments + 1] = attachment
      end
    end
  end
  if result.description then output.description = result.description end
  -- Shared provider and transcript adapters consume text, not MCP content blocks.
  output.text = jsonutil.encode({ server = output.server, isError = output.isError,
    content = output.content, structuredContent = output.structuredContent,
    messages = output.messages, description = output.description }, { literal_strings = true })
  return output
end

return M
