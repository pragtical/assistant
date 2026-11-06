local common = require "core.common"
local Agent = require "plugins.assistant.agent"

---Kimi Open Platform, using the shared Chat Completions HTTP backend.
---@class assistant.agent.Kimi : assistant.Agent
local Kimi = Agent:extend()

local function is_k3(model)
  return model == "kimi-k3" or model:match("^kimi%-k3[%.%-]") ~= nil
end

function Kimi:new(options)
  options = options or {}
  options.name = options.name or "kimi"
  options.display_name = options.display_name or "Kimi"
  options.backend = options.backend or "http"
  options.base_url = options.base_url or "https://api.moonshot.ai"
  options.endpoint = options.endpoint or "/v1/chat/completions"
  options.models_endpoint = options.models_endpoint or "/v1/models"
  options.model = options.model or "kimi-k3.1-pro"
  options.api_key_env = options.api_key_env or "MOONSHOT_API_KEY"
  self.context_override = options.options and options.options.context
    or options.model_metadata and options.model_metadata.context_window
  options.model_metadata = common.merge({
    preferred_timeout_ms = 600000,
    context_window = is_k3(options.model) and 1048576 or 262144,
    default_max_tokens = 131072,
    stream_tool_calls = true,
    parallel_tool_calls = false,
    reports_usage = true
  }, options.model_metadata)
  options.capabilities = common.merge({
    reports_usage = true, collaboration_modes = true, stream_responses = true,
    tool_calling = true, local_compact = true, vision = true,
    keep_reasoning_content = true, require_assistant_reasoning_content = true
  }, options.capabilities)
  self.super.new(self, options)
end

---Keep model-family limits in sync when the model picker switches families.
function Kimi:sync_context(conversation)
  if self.context_override then return end
  local previous = self.model_metadata.context_window
  local context = is_k3(self.model) and 1048576 or 262144
  self.model_metadata.context_window = context
  if self.options.context == previous then self.options.context = context end
  if conversation and conversation.options and conversation.options.context == previous then
    conversation.options.context = context
  end
end

function Kimi:configure_provider(_)
  self:sync_context()
end

---K3 requires reasoning; normalize shared UI levels without sending invalid values.
function Kimi:k3_effort()
  if self.reasoning_effort_inherited then return nil end
  local effort = self.reasoning_effort
  if effort == "none" then return "low" end
  if effort == "medium" then return "high" end
  if effort == "low" or effort == "high" or effort == "max" then return effort end
end

function Kimi:display_reasoning_effort()
  if is_k3(self.model) then return self:k3_effort() or "max" end
  if self.model:match("^kimi%-k2%.[56]") and self:configured_reasoning_effort() == "none" then
    return "none"
  end
  return "on"
end

---Kimi fixes sampling parameters; never forward generic UI sampling values.
function Kimi:prepare_payload(payload, title)
  payload.temperature, payload.top_p = nil, nil
  payload.reasoning_effort, payload.thinking = nil, nil
  if is_k3(self.model) then
    payload.reasoning_effort = title and "low" or self:k3_effort()
  elseif self.model:match("^kimi%-k2%.[56]") then
    local disabled = title or self:configured_reasoning_effort() == "none"
    payload.thinking = disabled and { type = "disabled" } or { type = "enabled", keep = "all" }
  end
  if title then
    payload.max_tokens = nil
    payload[self:generation_budget_field()] = payload.thinking and payload.thinking.type == "disabled" and 256 or 8192
  end
  return payload
end

function Kimi:build_payload(conversation)
  self:sync_context(conversation)
  local payload = self:prepare_payload(Kimi.super.build_payload(self, conversation))
  payload.prompt_cache_key = conversation.id
  return payload
end

function Kimi:generation_budget_field()
  return is_k3(self.model) and "max_completion_tokens" or "max_tokens"
end

---@param conversation assistant.Conversation
---@param source string|nil Optional checkpoint section.
---@return table
function Kimi:build_compact_payload(conversation, source)
  self:sync_context(conversation)
  return self:prepare_payload(Kimi.super.build_compact_payload(self, conversation, source))
end

function Kimi:build_title_payload(prompt)
  return self:prepare_payload(Kimi.super.build_title_payload(self, prompt), true)
end

---Preserved Thinking requires reasoning alongside assistant text and tool calls.
function Kimi:should_persist_reasoning_content()
  return true
end

return Kimi
