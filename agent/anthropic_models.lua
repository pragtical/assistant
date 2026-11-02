local config = require "core.config"

local models = {}
local order = { "low", "medium", "high", "xhigh", "max" }

---@param model string
---@param provider string
---@return integer context
---@return integer output
function models.default_limits(model, provider)
  if provider == "deepseek" then return 1048576, 393216 end
  local modern = model:match("^claude%-%w+%-5") or model:match("^claude%-mythos")
    or model:match("^claude%-opus%-4[.-][678]") or model:match("^claude%-sonnet%-4[.-]6")
  return modern and 1000000 or 200000, modern and 128000 or 8192
end

local function entry_for(agent, model)
  if agent.messages_provider == "deepseek" then
    if model:match("^claude%-opus") then model = "deepseek-v4-pro"
    elseif model:match("^claude") or model == "deepseek-v4-flash" or model == "deepseek-v4-flash-vision-exp" then
      model = "deepseek-flash"
    end
  end
  return agent.messages_models and agent.messages_models[model]
end

local function supported(value)
  return type(value) == "table" and value.supported == true
end

---Use server capabilities when available; retain conservative offline defaults.
---@param agent assistant.agent.Anthropic
---@param model string|nil
---@return table
function models.capabilities(agent, model)
  model = model or agent.model or ""
  local entry = entry_for(agent, model)
  if entry and type(entry.capabilities) == "table" then return entry.capabilities end
  local adaptive = model:match("^claude%-%w+%-5") or model:match("^claude%-mythos")
    or model:match("^claude%-opus%-4%.[678]") or model:match("^claude%-opus%-4%-[678]")
    or model:match("^claude%-sonnet%-4[.-]6")
  local mandatory = model:match("^claude%-opus%-5[.-]5") or model:match("^claude%-fable")
    or model:match("^claude%-mythos")
  local between = model:match("^claude%-sonnet%-5[.-]5") ~= nil
  local manual = model:match("^claude%-%w+%-4") or model:match("^claude%-3%-7")
  return {
    thinking = { supported = not not (adaptive or manual), types = {
      adaptive = { supported = not not adaptive }, enabled = { supported = not not manual },
      disabled = { supported = model:match("^claude%-") ~= nil and not mandatory and not between },
      between_tools = { supported = between }
    } },
    effort = { supported = not not adaptive, low = { supported = true }, medium = { supported = true },
      high = { supported = true }, xhigh = { supported = not not model:match("^claude%-%w+%-5") },
      max = { supported = not not adaptive } }, image_input = { supported = true }
  }
end

---@param agent assistant.agent.Anthropic
---@param result table|nil
---@return string[]
function models.remember(agent, result)
  if type(result) ~= "table" then return {} end
  agent.messages_models = agent.messages_models or {}
  local names = {}
  for _, entry in ipairs(type(result.data) == "table" and result.data or { result }) do
    if type(entry) == "table" and type(entry.id) == "string" and entry.lifecycle ~= "retired" then
      agent.messages_models[entry.id] = entry
      names[#names + 1] = entry.id
    end
  end
  models.select(agent)
  return names
end

---@param agent assistant.agent.Anthropic
function models.select(agent)
  local overrides = agent.messages_metadata_overrides or {}
  local context, output = models.default_limits(agent.model, agent.messages_provider)
  agent.model_metadata.context_window = overrides.context_window or context
  agent.model_metadata.max_output_tokens = overrides.max_output_tokens or output
  local entry = entry_for(agent, agent.model)
  if entry then
    context = tonumber(entry.max_input_tokens or entry.context_window)
    output = tonumber(entry.max_tokens or entry.max_output_tokens)
    if context and context > 0 then agent.model_metadata.context_window = context end
    if output and output > 0 then agent.model_metadata.max_output_tokens = output end
  end
  if not agent.messages_context_explicit then agent.options.context = agent.model_metadata.context_window end
end

---@param agent assistant.agent.Anthropic
---@param model string|nil
---@return table[]
function models.reasoning_options(agent, model)
  local result = {}
  if agent.messages_provider == "deepseek" then
    return { { label = "None", value = "none" }, { label = "Low", value = "low" },
      { label = "High", value = "high" }, { label = "Max", value = "max" } }
  end
  local caps = models.capabilities(agent, model)
  local thinking = caps.thinking or {}
  local types = thinking.types or {}
  if supported(types.disabled) or supported(types.between_tools) then
    result[#result + 1] = { label = "None", value = "none" }
  end
  if supported(caps.effort) then
    for _, value in ipairs(order) do
      if supported(caps.effort[value]) then
        result[#result + 1] = { label = value:sub(1, 1):upper() .. value:sub(2), value = value }
      end
    end
  elseif supported(thinking) then
    for _, value in ipairs({ "low", "medium", "high" }) do
      result[#result + 1] = { label = value:sub(1, 1):upper() .. value:sub(2), value = value }
    end
  end
  if #result == 0 then result[1] = { label = "Default", value = "" } end
  return result
end

---@param agent assistant.agent.Anthropic
---@param payload table
---@param purpose "conversation"|"title"|"compact"
---@return table
function models.configure_request(agent, payload, purpose)
  if agent.messages_provider == "deepseek" then return payload end
  -- Sampling fields are rejected by Anthropic API version 2026-10-21.
  payload.temperature, payload.top_p, payload.top_k = nil, nil, nil
  payload.thinking, payload.output_config = nil, nil
  local caps = models.capabilities(agent)
  local thinking, effort_caps = caps.thinking or {}, caps.effort or {}
  local types = thinking.types or {}
  local conf = config.plugins.assistant or {}
  local effort = agent.reasoning_effort or conf.reasoning_effort
  local auxiliary = purpose == "title" or purpose == "compact"
  if auxiliary then effort = "none" end
  if effort == "none" then
    if supported(types.disabled) then payload.thinking = { type = "disabled" }
    elseif supported(types.between_tools) then payload.thinking = { type = "between_tools" }
    elseif supported(types.adaptive) then
      payload.thinking = { type = "adaptive", display = "omitted" }
      if supported(effort_caps) then
        for _, level in ipairs(order) do
          if supported(effort_caps[level]) then payload.output_config = { effort = level }; break end
        end
      end
      payload.max_tokens = math.max(payload.max_tokens, purpose == "title" and 4096 or 8192)
    elseif auxiliary then
      payload.max_tokens = math.max(payload.max_tokens, purpose == "title" and 4096 or 8192)
    end
  elseif supported(thinking) then
    if supported(types.adaptive) then
      payload.thinking = { type = "adaptive", display = conf.reasoning_activity_messages and "summarized" or "omitted" }
      if supported(effort_caps) and supported(effort_caps[effort]) then payload.output_config = { effort = effort } end
    elseif supported(types.enabled) then
      local budget = ({ low = 1024, medium = 4096, high = 8192, xhigh = 16384, max = 32768 })[effort]
      if budget and payload.max_tokens >= 2048 then
        payload.thinking = { type = "enabled", budget_tokens = math.min(budget, math.floor(payload.max_tokens / 2)) }
      end
    end
  end
  local limit = tonumber(agent.model_metadata.max_output_tokens)
  if limit and limit > 0 then payload.max_tokens = math.min(payload.max_tokens, limit) end
  return payload
end

---@param agent assistant.agent.Anthropic
---@return boolean
function models.vision(agent)
  if agent.messages_provider == "deepseek" then
    local entry = entry_for(agent, agent.model)
    if entry and type(entry.input_modalities) == "table" then
      for _, kind in ipairs(entry.input_modalities) do if kind == "image" then return true end end
      return false
    end
    return agent.model == "deepseek-flash" or agent.model == "deepseek-v4-flash"
      or agent.model == "deepseek-v4-flash-vision-exp"
      or agent.model:match("^claude") ~= nil and agent.model:match("^claude%-opus") == nil
  end
  return supported(models.capabilities(agent).image_input)
end

return models
