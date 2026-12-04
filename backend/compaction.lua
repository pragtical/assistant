local jsonutil = require "plugins.assistant.jsonutil"
local config = require "core.config"

local compaction = {}

function compaction.enabled(agent)
  return (config.plugins.assistant or {}).auto_compact ~= false and agent:has_capability("local_compact")
end

---Use provider-reported usage, never the summarizer's usage or a guessed count.
function compaction.should_auto(agent, conversation)
  local conf = config.plugins.assistant or {}
  if not compaction.enabled(agent) then return false end
  local usage = conversation.usage
  local total = tonumber(usage and usage.total_tokens)
  if not total then return false end
  local function positive(value)
    local number = tonumber(value)
    return number and number > 0 and number or nil
  end
  local context = positive(usage and usage.context)
    or positive(usage and usage.model_context_window)
    or positive(conversation.options and conversation.options.context)
    or positive(agent.model_metadata and agent.model_metadata.context_window)
  if context then
    if total / context < (tonumber(conf.auto_compact_threshold) or 0.85) then return false end
  else
    local minimum = tonumber(conf.auto_compact_min_input_tokens) or 0
    local maximum = tonumber(conf.auto_compact_max_input_tokens) or 200000
    if maximum <= 0 or total < maximum or total < minimum then return false end
  end
  local cutoff = tonumber(conversation.local_compaction and conversation.local_compaction.message_count) or 0
  return #conversation.messages - cutoff >= (tonumber(conf.auto_compact_min_new_messages) or 4)
end

---Checkpoint a paused workflow without ending or replacing its parent request.
function compaction.continue(backend, agent, conversation, callback, done, is_cancelled)
  conversation:set_status("compacting", { autosave = false })
  callback(true, nil, nil, { event = "context_compaction", status = "started" })
  if is_cancelled() then done(false, "request cancelled"); return end
  backend:local_compact(agent, conversation, function(ok, err)
    if is_cancelled() then done(false, "request cancelled"); return end
    if not ok then done(false, "Automatic compaction failed: " .. tostring(err or "unknown error")); return end
    conversation:add("user", backend.COMPACTION_CONTINUATION, {
      autosave = false, meta = { provider_only = true, compaction_continuation = true }
    })
    callback(true, nil, nil, { event = "context_compaction", status = "completed" })
    if is_cancelled() then done(false, "request cancelled"); return end
    done(true)
  end, { inline = true, trigger = "auto" })
end

function compaction.is_size_error(result, info)
  local status = tonumber(info and info.status)
  if status == 413 then return true end
  if status ~= 400 and status ~= 422 then return false end
  local err = type(result) == "table" and result.error or result
  if type(err) == "table" then
    if err.code == "context_length_exceeded" then return true end
    err = err.message
  end
  if type(err) ~= "string" then return false end
  err = err:lower()
  return err:find("maximum context length", 1, true) ~= nil
    or err:find("exceeded max context length", 1, true) ~= nil
    or err:find("prompt too long", 1, true) ~= nil
    or err:find("prompt is too large", 1, true) ~= nil
    or err:find("exceeds the context window", 1, true) ~= nil
end

-- Split on a nearby line when possible, otherwise on a UTF-8 boundary. Every
-- source byte belongs to exactly one side, including a single oversized result.
local function split(text)
  local middle = math.floor(#text / 2)
  local line = text:find("\n", middle, true)
  if line and line <= math.floor(#text * 0.75) then middle = line end
  while middle > 0 do
    local byte = text:byte(middle + 1)
    if not byte or byte < 128 or byte >= 192 then break end
    middle = middle - 1
  end
  return text:sub(1, middle), text:sub(middle + 1)
end

---Summarize oversized inputs through temporary sections, committing nothing.
---Only explicit size/context rejections are retried, with strictly less input.
---@param agent assistant.Agent
---@param conversation assistant.Conversation
---@param url string
---@param options table HTTP callbacks plus log_prefix and snapshot
function compaction.post(agent, conversation, url, options)
  local http = require "core.http"
  local finished = false
  local function finish(...)
    if finished then return end
    finished = true
    options.on_done(...)
  end
  local function current()
    if options.is_cancelled() then finish(false, "request cancelled"); return false end
    if not conversation:matches_compaction_snapshot(options.snapshot) then
      finish(false, "conversation changed during compaction; history was preserved")
      return false
    end
    return not finished
  end
  local summarize
  summarize = function(text, depth, done)
    if not current() then return end
    local payload = agent:build_compact_payload(conversation, text)
    conversation:append_raw_response(options.log_prefix .. "-request", payload)
    local replied = false
    http.post(url, "application/json", nil, {
      headers = options.headers, body = jsonutil.encode(payload), timeout = options.timeout,
      is_cancelled = options.is_cancelled,
      on_done = function(ok, err, result, info)
        if replied or finished then return end
        replied = true
        if not current() then return end
        if compaction.is_size_error(result, info) and #text > 1024 and depth < 32 then
          conversation:append_raw_response(options.log_prefix .. "-error", result)
          local left, right = split(text)
          summarize(left, depth + 1, function(earlier)
            summarize(right, depth + 1, function(later)
              local combined = "## Earlier section summary\n\n" .. earlier
                .. "\n\n## Later section summary\n\n" .. later
              if #combined >= #text then
                finish(false, "section summaries did not reduce the oversized compaction input; history was preserved")
                return
              end
              summarize(combined, depth + 1, done)
            end)
          end)
          return
        end
        local response_error = agent:parse_response_error(result)
        if not ok or (tonumber(info and info.status) or 0) >= 400 or response_error then
          finish(ok, err, result, info)
          return
        end
        local summary = agent:parse_response(result)
        if type(summary) ~= "string" or not summary:find("%S") then
          local choice = type(result) == "table" and result.choices and result.choices[1]
          local reason = choice and choice.finish_reason
            or type(result) == "table" and (result.stop_reason or result.done_reason or result.status)
          local reasoning = agent.parse_reasoning_content and agent:parse_reasoning_content(result)
          finish(false, string.format(
            "compaction returned an empty summary (finish reason: %s; reasoning present: %s; history preserved)",
            tostring(reason or "not reported"), tostring(type(reasoning) == "string" and reasoning ~= "")), result, info)
          return
        end
        conversation:append_raw_response(options.log_prefix .. "-response", result)
        done(summary, result, info)
      end
    })
  end
  summarize(conversation:to_compaction_markdown(options.snapshot.message_count), 0,
    function(_, result, info) finish(true, nil, result, info) end)
end

return compaction
