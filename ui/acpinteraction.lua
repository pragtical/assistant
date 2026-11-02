local core = require "core"
local jsonutil = require "plugins.assistant.jsonutil"
local Elicitation = require "plugins.assistant.backend.acp_elicitation"

local M = {}

function M.open_url(url)
  local platform = PLATFORM:lower()
  local argv = platform:find("windows", 1, true) and { "rundll32.exe", "url.dll,FileProtocolHandler", url }
    or platform:find("mac", 1, true) and { "open", url } or { "xdg-open", url }
  -- Pass the destination as an argument, never through shell interpolation.
  local proc, err = process.start(argv, { stdin = process.REDIRECT_DISCARD,
    stdout = process.REDIRECT_DISCARD, stderr = process.REDIRECT_DISCARD })
  if not proc then error(err or "could not start system URL handler") end
  core.add_thread(function()
    while proc:running() do coroutine.yield(0.1) end
  end)
end

function M.elicit(view, request)
  local params, answers = request.elicitation, {}
  local function finish(action)
    view.pending_user_input_request = nil
    view:clear_interactions(request.id)
    view.backend:resolve_user_input(view.agent, view.conversation, request, action, answers, function(ok, err)
      if not ok then core.error("Assistant: %s", err) end
      view:refresh()
    end)
  end
  local function panel(title, body, choices, submit, extra)
    local options = extra or {}
    options.body = (view.agent.display_name or view.agent.name) .. "\n" .. body
    options.suggest = function() return choices end
    options.submit = submit
    options.cancel = function() finish(false) end
    view:enter_interaction("question", request, title, options)
  end
  if params.mode == "url" then
    panel("Open External Interaction", tostring(params.message or "") .. "\n\n"
      .. tostring(Elicitation.url(params.url)) .. "\n" .. params.url, {
        { text = "Open in browser", action = true }, { text = "Decline", action = "decline" },
        { text = "Cancel", action = false }
      }, function(_, choice)
        if not choice then return end
        if choice.action == true then
          local ok, err = pcall(M.open_url, params.url)
          if not ok then core.error("Assistant: could not open URL: %s", err); finish(false); return end
        end
        finish(choice.action)
      end, { validate = function(_, choice) return choice ~= nil end })
    return
  end
  local ask
  ask = function(index)
    local field = request.fields[index]
    if not field then
      panel("Review Answers", tostring(params.message or "") .. "\n" .. jsonutil.encode(answers), {
        { text = "Send answers", action = true }, { text = "Edit answers", action = "edit" },
        { text = "Decline", action = "decline" }, { text = "Cancel", action = false }
      }, function(_, choice)
        if choice.action == "edit" then ask(1) else finish(choice.action) end
      end, { validate = function(_, choice) return choice ~= nil end })
      return
    end
    local p, choices = field.schema, {}
    local checkboxes
    if p.type == "boolean" then
      choices = { { text = "Yes", value = true }, { text = "No", value = false } }
    elseif p.enum then
      for i, value in ipairs(p.enum) do
        choices[#choices + 1] = { text = p.enumNames and p.enumNames[i] or tostring(value), value = value }
      end
    elseif p.oneOf then
      for _, option in ipairs(p.oneOf) do choices[#choices + 1] = { text = option.title or tostring(option.const), value = option.const } end
    elseif p.type == "array" then
      checkboxes = {}
      local defaults = answers[field.id] or p.default or {}
      local function append(value, label)
        local checked = false
        for _, default in ipairs(defaults) do if default == value then checked = true end end
        checkboxes[#checkboxes + 1] = { label = label or tostring(value), value = value, checked = checked }
      end
      for _, value in ipairs(p.items.enum or {}) do append(value) end
      for _, option in ipairs(p.items.anyOf or {}) do append(option.const, option.title) end
      choices = { { text = "Continue", array = true } }
    end
    local default = answers[field.id]
    if default == nil then default = p.default end
    if type(default) == "table" then default = jsonutil.encode(default) end
    local parsed
    local allow_text = not checkboxes and (#choices == 0 or not field.required)
    if #choices == 0 then choices[1] = { text = "Continue", input = true } end
    if not field.required then choices[#choices + 1] = { text = "Skip", skip = true } end
    choices[#choices + 1] = { text = "Decline", control = "decline" }
    choices[#choices + 1] = { text = "Cancel", control = false }
    local description = p.description or ""
    if index == 1 then description = (params.message or "") .. "\n\n" .. description end
    panel((p.title or field.id) .. (field.required and " *" or ""), description,
      choices, function(_, choice)
        if choice and choice.control ~= nil then finish(choice.control); return end
        answers[field.id] = parsed
        ask(index + 1)
      end, { allow_text = allow_text, checkboxes = checkboxes,
        default_text = default ~= nil and tostring(default) or nil, default_value = default,
        focus_text = allow_text,
        validate = function(text, choice, selected)
          if choice and choice.control ~= nil then return true end
          if choice and choice.skip then parsed = nil; return true end
          if choice and choice.input then text = "" end
          local err
          parsed, err = Elicitation.value(field, text or "", checkboxes and selected or choice and choice.value)
          return err == nil
        end })
  end
  ask(1)
end

function M.commands(view, prefix, set_text)
  local choices = {}
  for _, cmd in ipairs(view.backend.available_commands or {}) do
    if not prefix or cmd.name:sub(1, #prefix) == prefix then
      choices[#choices + 1] = { text = "/" .. cmd.name, name = cmd.name,
        info = (cmd.description or "") .. (cmd.input and (" " .. (cmd.input.hint or "")) or "") }
    end
  end
  if #choices == 0 then return false end
  view:enter_interaction("local_ui", { id = "acp-commands" }, "Agent Commands", {
    suggest = function() return choices end,
    validate = function(_, choice) return choice ~= nil end,
    submit = function(_, choice) set_text("/" .. choice.name .. " ") end
  })
  return true
end

function M.sessions(view, open)
  local cursor, sessions, seen = nil, {}, {}
  local request = { id = "acp-sessions" }
  local show, fetch
  fetch = function()
    view.backend:list_sessions(view.agent, view.conversation, cursor, function(ok, err, result)
      if view.closed then return end
      if not ok then core.error("Assistant: %s", err); return end
      for _, session in ipairs(result.sessions or {}) do
        if not seen[session.sessionId] then sessions[#sessions + 1] = session; seen[session.sessionId] = true end
      end
      local next_cursor = result.nextCursor
      if next_cursor == cursor then next_cursor = nil end
      cursor = type(next_cursor) == "string" and next_cursor ~= require("core.json").null and next_cursor or nil
      show()
    end)
  end
  show = function()
    local choices = {}
    for _, session in ipairs(sessions) do
      choices[#choices + 1] = { text = session.title or session.sessionId, session = session,
        info = (session.updatedAt or "") .. " " .. (session.cwd or "") }
    end
    if cursor then choices[#choices + 1] = { text = "Load more", more = true } end
    if view.backend.archive_session then
      choices[#choices + 1] = { text = view.backend.browse_archived and "Show active threads" or "Show archived threads", toggle_archived = true }
    end
    if #choices == 0 then choices[1] = { text = "Refresh", more = true } end
    view:enter_interaction("local_ui", request, "Provider Sessions", {
      suggest = function() return choices end,
      validate = function(_, choice) return choice ~= nil end,
      submit = function(_, choice)
        if choice.toggle_archived then
          view.backend.browse_archived = not view.backend.browse_archived
          cursor, sessions, seen = nil, {}, {}; fetch(); return
        end
        if choice.more then fetch(); return end
        local session = choice.session
        local actions = { { text = "Back", action = "back" } }
        if view.backend.restore_session and (not view.backend.server_capabilities or view.backend.server_capabilities.loadSession) then
          table.insert(actions, 1, { text = "Open", action = "open" })
        end
        local open_id = view.conversation.codex_thread_id or view.backend.active_session_id
        if view.backend.archive_session and session.sessionId ~= open_id then
          actions[#actions + 1] = { text = session.archived and "Unarchive" or "Archive", action = "archive" }
        end
        if view.agent:has_capability("delete_conversation") and session.sessionId ~= open_id then
          actions[#actions + 1] = { text = "Delete from provider", action = "delete" }
        end
        view:enter_interaction("local_ui", request, session.title or session.sessionId, {
          body = session.sessionId,
          suggest = function() return actions end,
          validate = function(_, action) return action ~= nil end,
          submit = function(_, action)
            if action.action == "back" then show()
            elseif action.action == "open" then open(session)
            elseif action.action == "archive" then
              view.backend:archive_session(view.agent, view.conversation, session.sessionId, session.archived, function(ok, err)
                if not ok then core.error("Assistant: %s", err) end
                cursor, sessions, seen = nil, {}, {}; fetch()
              end)
            else
              view:enter_interaction("local_ui", request, "Delete Provider Session?", {
                body = (session.title or session.sessionId) .. (session.delete_warning and ("\n\n" .. session.delete_warning) or ""),
                suggest = function() return { { text = "Cancel" }, { text = "Delete", delete = true } } end,
                submit = function(_, confirm)
                  if not confirm or not confirm.delete then show(); return end
                  view.backend:delete_session(view.agent, view.conversation, session.sessionId, function(ok, err)
                    if not ok then core.error("Assistant: %s", err) end
                    cursor, sessions, seen = nil, {}, {}
                    fetch()
                  end)
                end
              })
            end
          end
        })
      end
    })
  end
  fetch()
end

return M
