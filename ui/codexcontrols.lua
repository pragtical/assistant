local core = require "core"
local json = require "core.json"

local M = {}

local function input_text(input)
  local text, editable = {}, true
  for _, part in ipairs(input or {}) do
    if part.type == "text" then text[#text + 1] = part.text or "" else text[#text + 1] = "[attachment]"; editable = false end
  end
  return table.concat(text, "\n"), editable
end

function M.queue(view)
  local request = { id = "codex-provider-queue" }
  local items, show, fetch, fetching = {}, nil, nil, false
  local function panel(title, choices, submit, extra)
    local options = extra or {}
    options.suggest = function() return choices end
    options.validate = options.validate or function(_, choice) return choice ~= nil end
    options.submit = submit
    view:enter_interaction("local_ui", request, title, options)
  end
  local function run(method, params, acknowledged)
    view.backend:provider_queue(view.agent, view.conversation, method, params, function(ok, err)
      if not ok then core.error("Assistant: provider queue: %s", err or "request failed"); show(); return end
      if acknowledged then acknowledged() end
      fetch()
    end)
  end
  fetch = function()
    if fetching or view.closed then return end
    fetching, items = true, {}
    local cursors = {}
    local function page(cursor)
      view.backend:provider_queue(view.agent, view.conversation, "list", { cursor = cursor, limit = 100 }, function(ok, err, result)
        if view.closed then return end
        if not ok then
          fetching = false
          panel("Provider Queue Unavailable", { { text = "Close" } }, function() end,
            { body = (err or "Unsupported app-server method") .. "\nLocal prompt queuing remains available." })
          return
        end
        for _, item in ipairs(result.data or {}) do items[#items + 1] = item end
        local next_cursor = result.nextCursor
        if next_cursor and next_cursor ~= json.null then
          if cursors[next_cursor] or #items > 5000 then fetching = false; core.error("Assistant: invalid or oversized provider queue"); return end
          cursors[next_cursor] = true; page(next_cursor); return
        end
        fetching = false
        view.provider_queue_revision = view.backend.queue_revision or 0
        show()
      end)
    end
    page()
  end
  show = function()
    if view.closed then return end
    local choices = {}
    for index, item in ipairs(items) do
      local text = input_text(item.input)
      choices[#choices + 1] = { text = text:gsub("%s+", " "):sub(1, 160), item = item, index = index, info = text }
    end
    choices[#choices + 1] = { text = "Add prompt", add = true }
    choices[#choices + 1] = { text = "Refresh", refresh = true }
    panel("Codex Provider Queue", choices, function(_, choice)
      if choice.refresh then fetch(); return end
      if choice.add then
        local draft = view.prompt_doc:get_text(1, 1, math.huge, math.huge)
        panel("Queue Prompt", {}, function(text)
          local id = view.conversation.id .. ":" .. tostring(system.get_time())
          run("add", { input = { { type = "text", text = text } }, clientUserMessageId = id }, function()
            if view.prompt_doc:get_text(1, 1, math.huge, math.huge) == draft and draft:match("^%s*(.-)%s*$") == text then view:clear_prompt() end
          end)
        end, { allow_text = true, default_text = draft,
          validate = function(text) return text:find("%S") ~= nil end })
        return
      end
      local item, index = choice.item, choice.index
      local text, editable = input_text(item.input)
      local actions = { { text = "Start", action = "start" }, { text = "Back", action = "back" } }
      if editable then actions[#actions + 1] = { text = "Edit", action = "edit" } end
      if index > 1 then actions[#actions + 1] = { text = "Move up", action = "up" } end
      if index < #items then actions[#actions + 1] = { text = "Move down", action = "down" } end
      actions[#actions + 1] = { text = "Delete", action = "delete" }
      panel("Queued Prompt", actions, function(_, action)
        if action.action == "back" then show()
        elseif action.action == "start" then
          if view.backend.active then core.warn("Assistant: wait for the active turn before starting queued work"); show(); return end
          view.backend.start_queued_id = item.id
          view.backend.start_queued_client_id = item.clientUserMessageId
          view:dispatch_prompt_turn(text)
        elseif action.action == "edit" then
          panel("Edit Queued Prompt", {}, function(value)
            run("update", { queuedSubmissionId = item.id, input = { { type = "text", text = value } } })
          end, { allow_text = true, default_text = text, validate = function(value) return value:find("%S") ~= nil end })
        elseif action.action == "delete" then
          panel("Delete Queued Prompt?", { { text = "Cancel" }, { text = "Delete", delete = true } }, function(_, confirm)
            if confirm.delete then run("delete", { queuedSubmissionId = item.id }) else show() end
          end, { body = text })
        else
          local other = action.action == "up" and index - 1 or index + 1
          items[index], items[other] = items[other], items[index]
          local ids = {}
          for _, queued in ipairs(items) do ids[#ids + 1] = queued.id end
          run("reorder", { queuedSubmissionIds = ids })
        end
      end, { body = text })
    end)
  end
  view.provider_queue_refresh = fetch
  fetch()
end

function M.limits(view)
  local request = { id = "codex-account-limits" }
  local read
  read = function()
    view.backend:read_account_limits(view.agent, view.conversation, function(ok, err, result)
      if view.closed then return end
      local lines = {}
      if not ok then lines[1] = err or "Account usage is unavailable"
      else
        local limits = result.rateLimitsByLimitId
        if type(limits) ~= "table" then limits = { account = result.rateLimits } end
        for id, limit in pairs(limits) do
          if type(limit) == "table" then
            lines[#lines + 1] = tostring(limit.limitName or id)
            for _, key in ipairs({ "primary", "secondary" }) do
              local window = limit[key]
              if type(window) == "table" and tonumber(window.usedPercent) then
                lines[#lines + 1] = string.format("%s: %.1f%% used%s", key, window.usedPercent,
                  tonumber(window.resetsAt) and (", resets " .. os.date("%Y-%m-%d %H:%M", window.resetsAt)) or "")
              end
            end
          end
        end
        if #lines == 0 then lines[1] = "No rate-limit information reported" end
      end
      view:enter_interaction("local_ui", request, "Codex Account Limits", {
        body = table.concat(lines, "\n"), suggest = function() return { { text = "Refresh", refresh = true }, { text = "Close" } } end,
        submit = function(_, choice) if choice and choice.refresh then read() end end
      })
    end)
  end
  read()
end

return M
