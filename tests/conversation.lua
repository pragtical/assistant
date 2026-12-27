local test = require "core.test"
dofile("tests/helper.inc")
local common = require "core.common"
local config = require "core.config"
local jsonutil = require "plugins.assistant.jsonutil"
local Conversation = require "plugins.assistant.conversation"
local Ollama = require "plugins.assistant.agent.ollama"
local storage = require "core.storage"

local root = assistant_test_temp_path("conversation")

local function mkdirp(path)
  local info = system.get_file_info(path)
  if info and info.type == "dir" then return end
  common.mkdirp(path)
end

local function write(path, text)
  local fp = assert(io.open(path, "wb"))
  fp:write(text)
  fp:close()
end

local function write_table(path, value)
  write(path, "return " .. common.serialize(value, {
    pretty = true,
    sort = true
  }))
end

test.describe("assistant conversation", function()
  local old_log_raw_messages
  local old_verbose_tool_calling
  local old_verbose_activity

  test.before_each(function()
    old_log_raw_messages = config.plugins.assistant.log_raw_messages
    old_verbose_tool_calling = config.plugins.assistant.verbose_tool_calling
    old_verbose_activity = config.plugins.assistant.verbose_activity
    config.plugins.assistant.log_raw_messages = true
    config.plugins.assistant.verbose_tool_calling = false
    config.plugins.assistant.verbose_activity = false
    common.rm(root, true)
    mkdirp(root)
  end)

  test.after_each(function()
    config.plugins.assistant.log_raw_messages = old_log_raw_messages
    config.plugins.assistant.verbose_tool_calling = old_verbose_tool_calling
    config.plugins.assistant.verbose_activity = old_verbose_activity
  end)

  test.it("starts with coding assistant project context", function()
    write(root .. PATHSEP .. "AGENTS.md", "Use local project rules.")
    Conversation.add_memory(root, "Rule", "Prefer small patches.")

    local agent = Ollama()
    local conversation = Conversation(agent, root)

    test.equal(conversation.messages[1].role, "system")
    test.equal(conversation.messages[2].role, "user")
    test.equal(conversation.messages[2].meta.instruction_context, "project")
    test.equal(conversation.messages[2].meta.provider_only, true)
    test.equal(conversation.messages[1].message:find("coding assistant", 1, true) ~= nil, true)
    test.equal(conversation.messages[1].message:find("Runtime environment:", 1, true), nil)
    test.equal(conversation.messages[3].message:find("Runtime environment:", 1, true) ~= nil, true)
    test.equal(conversation.messages[3].message:find(" - cwd: " .. root, 1, true) ~= nil, true)
    test.equal(conversation.messages[2].message:find("Use local project rules.", 1, true) ~= nil, true)
    test.equal(conversation.messages[1].message:find("Use local project rules.", 1, true), nil)
    test.equal(conversation.messages[1].message:find("Prefer small patches.", 1, true), nil)
    test.equal(#conversation.memories, 1)
    test.not_nil(conversation.context_snapshot)
    test.not_nil(conversation.environment_context)
    test.equal(conversation.context_snapshot.fragments[1].id, "base")
  end)

  test.it("uses editor storage for sessions, memories, indexes and deletion", function()
    local load, save, keys, clear = storage.load, storage.save, storage.keys, storage.clear
    local calls = { load = 0, save = 0, keys = 0, clear = 0 }
    storage.load = function(...) calls.load = calls.load + 1; return load(...) end
    storage.save = function(...) calls.save = calls.save + 1; return save(...) end
    storage.keys = function(...) calls.keys = calls.keys + 1; return keys(...) end
    storage.clear = function(...) calls.clear = calls.clear + 1; return clear(...) end
    local ok, err = pcall(function()
      local memory = assert(Conversation.add_memory(root, "Synthetic", "Stored through core"))
      local conversation = Conversation(Ollama(), root)
      test.equal(conversation:save(), true)
      test.not_nil(Conversation.load(conversation.id, root))
      test.equal(#Conversation.list(root), 1)
      test.equal(Conversation.delete_memory(root, memory.id), true)
      test.equal(Conversation.delete(conversation.id, root), true)
      for _, count in pairs(calls) do test.ok(count > 0) end
      test.equal(calls.clear, 3) -- memory, session, and its write generation
      test.equal(system.get_file_info(Conversation.session_path(root, conversation.id) .. ".version"), nil)
    end)
    storage.load, storage.save, storage.keys, storage.clear = load, save, keys, clear
    if not ok then error(err) end
  end)

  test.it("rejects executable session files and propagates failed storage writes", function()
    mkdirp(Conversation.sessions_dir(root))
    write(Conversation.session_path(root, "unsafe"), "return (function() while true do end end)()")
    test.equal(Conversation.load("unsafe", root), nil)
    local save = storage.save
    storage.save = function() return false end
    local ok, err = pcall(function()
      test.equal(Conversation(Ollama(), root):save(), false)
      test.equal(Conversation.add_memory(root, "Synthetic", "Not written"), nil)
    end)
    storage.save = save
    if not ok then error(err) end
  end)

  test.it("returns the storage error when a saved session cannot be read", function()
    mkdirp(Conversation.sessions_dir(root))
    write(Conversation.session_path(root, "broken"), 'return "unterminated')
    local conversation, err = Conversation.load("broken", root)
    test.equal(conversation, nil)
    test.equal(err, "unterminated storage string")
  end)

  test.it("restores sessions larger than 16 MB without truncation", function()
    local conversation = Conversation(Ollama(), root)
    local text = string.rep("x", 17 * 1024 * 1024) .. "END_OF_LARGE_SESSION"
    conversation:add("assistant", text, { autosave = false })
    test.equal(conversation:save(), true)
    test.ok(system.get_file_info(Conversation.session_path(root, conversation.id)).size < 1024 * 1024)
    local loaded = Conversation.load(conversation.id, root)
    test.not_nil(loaded)
    test.equal(loaded.messages[#loaded.messages].message, text)
    -- Index rebuilds only need the manifest.
    storage.clear("assistant", Conversation.CONVERSATIONS_INDEX, root .. PATHSEP .. ".pragtical")
    test.equal(Conversation.list(root)[1].id, conversation.id)
  end)

  local function segmented()
    local c = Conversation(Ollama(), root)
    for i = 1, 600 do
      c:add("assistant", "message " .. i, { autosave = false, meta = { nested = { value = i } } })
    end
    test.ok(c:save())
    return c, Conversation.sessions_dir(root), c.id .. ".history"
  end

  test.it("reuses unchanged segments, consolidates edits and deletes the history", function()
    local c, sessions, module = segmented()
    local first = storage.load("sessions", c.id .. ".lua", Conversation.assistant_dir(root))
    test.equal(first.messages, nil)
    test.equal(first.history.count, #c.messages)
    test.equal(#first.history.segments, 3)
    local loaded = assert(Conversation.load(c.id, root))
    loaded.messages[50].message = "journal edit"
    loaded:touch(loaded.messages[50])
    loaded:add("user", "new request", { autosave = false })
    loaded.title = "updated in journal"
    test.ok(loaded:save_delta())
    storage.clear("assistant", Conversation.CONVERSATIONS_INDEX, root .. PATHSEP .. ".pragtical")
    test.equal(Conversation.list(root)[1].title, loaded.title)
    loaded = assert(Conversation.load(c.id, root))
    test.equal(loaded.messages[50].message, "journal edit")
    test.equal(loaded:last().message, "new request")
    loaded.messages[550].meta.nested.value = 999
    test.ok(loaded:save())
    local second = storage.load("sessions", c.id .. ".lua", Conversation.assistant_dir(root))
    test.ok(second.history.segments[1] ~= first.history.segments[1])
    test.equal(second.history.segments[2], first.history.segments[2])
    test.equal(#storage.keys(module, sessions), 3)
    local saved = assert(Conversation.load(c.id, root))
    test.equal(saved.messages[50].message, "journal edit")
    test.equal(saved.messages[550].meta.nested.value, 999)
    test.equal(saved:last().message, "new request")
    test.ok(Conversation.delete(c.id, root))
    test.equal(system.get_file_info(sessions .. PATHSEP .. module), nil)
  end)

  test.it("does not publish partial segments or silently load missing history", function()
    local c, sessions, module = segmented()
    c.messages[10].message = "uncommitted"
    c.messages[300].message = "uncommitted"
    local save = storage.save
    storage.save = function(name, key, ...)
      if name == module and key:match("^000002%-") then return false end
      return save(name, key, ...)
    end
    local ok = c:save()
    storage.save = save
    test.equal(ok, false)
    local restored = assert(Conversation.load(c.id, root))
    test.ok(restored.messages[10].message ~= "uncommitted")
    test.ok(c:save())
    test.equal(#storage.keys(module, sessions), 3)
    storage.clear(module, c._history[2].key, sessions)
    local broken, reason = Conversation.load(c.id, root)
    test.equal(broken, nil)
    test.equal(reason, "missing or invalid history segment 2")
  end)

  test.it("splits structurally dense messages before hitting the storage token limit", function()
    local c = Conversation(Ollama(), root)
    test.ok(c:save())
    local items = {}
    for i = 1, 1000 do items[i] = "value" end
    for i = 1, 180 do
      c:add("assistant", tostring(i), { autosave = false, meta = { items = items } })
    end
    test.ok(c:save_delta())
    test.ok(#c._history > 1)
    local loaded = assert(Conversation.load(c.id, root))
    test.equal(#loaded.messages, #c.messages)
    test.equal(loaded:last().meta.items[1000], "value")
  end)

  test.it("updates memory content without changing its id", function()
    local item = Conversation.add_memory(root, "Old Rule", "Prefer old patches.")
    test.equal(system.get_file_info(Conversation.memory_path(root, item.id)) ~= nil, true)
    test.equal(Conversation.memory_path(root, item.id):match("%.lua$") ~= nil, true)

    local updated = Conversation.update_memory(root, item.id, "New Rule", "Prefer focused patches.")
    local memories = Conversation.list_memories(root)

    test.equal(updated.id, item.id)
    test.equal(updated.title, "New Rule")
    test.equal(updated.content, "Prefer focused patches.")
    test.equal(memories[1].id, item.id)
    test.equal(memories[1].title, "New Rule")
    test.equal(memories[1].content, "Prefer focused patches.")
  end)

  test.it("maintains a metadata index for memories", function()
    local item = Conversation.add_memory(root, "Indexed Rule", "Prefer indexed list reads.")
    local index = assert(loadfile(Conversation.memories_index_path(root), "t", {}))()

    test.equal(index.version, 1)
    test.equal(#index.items, 1)
    test.equal(index.items[1].id, item.id)
    test.equal(index.items[1].title, "Indexed Rule")
    test.equal(index.items[1].preview, "Prefer indexed list reads.")
    test.equal(index.items[1].content, nil)

    local updated = Conversation.update_memory(root, item.id, "Indexed Rule Updated", "Updated content.")
    local metadata = Conversation.list_memories(root, { metadata_only = true })
    local full = Conversation.list_memories(root)

    test.equal(updated.id, item.id)
    test.equal(metadata[1].title, "Indexed Rule Updated")
    test.equal(metadata[1].preview, "Updated content.")
    test.equal(metadata[1].content, nil)
    test.equal(full[1].content, "Updated content.")

    test.equal(Conversation.delete_memory(root, item.id), true)
    metadata = Conversation.list_memories(root, { metadata_only = true })
    test.equal(#metadata, 0)
  end)

  test.it("rebuilds a stale memories index from memory files", function()
    local first = Conversation.add_memory(root, "First", "one")
    local second = {
      id = "manual-memory",
      title = "Manual",
      content = "two",
      created_at = "2099-01-01T00:00:00Z",
      updated_at = "2099-01-01T00:00:00Z"
    }
    write_table(Conversation.memory_path(root, second.id), second)

    local metadata = Conversation.list_memories(root, { metadata_only = true })

    test.equal(#metadata, 2)
    test.equal(metadata[1].id, second.id)
    test.equal(metadata[1].preview, "two")
    test.equal(metadata[2].id, first.id)
  end)

  test.it("sends hidden environment context to providers before user prompts", function()
    local agent = Ollama()
    local conversation = Conversation(agent, root)
    conversation:add("user", "hello", { autosave = false })

    local markdown = conversation:to_markdown()
    local messages = conversation:to_provider_messages()

    test.equal(markdown:find("Runtime environment:", 1, true), nil)
    test.equal(messages[1].role, "system")
    test.equal(messages[2].role, "user")
    test.equal(messages[2].content:find("Runtime environment:", 1, true) ~= nil, true)
    test.equal(messages[3].role, "user")
    test.equal(messages[3].content, "hello")
  end)

  test.it("does not duplicate unchanged environment context", function()
    local agent = Ollama()
    local conversation = Conversation(agent, root)
    local count = #conversation.messages

    test.equal(conversation:refresh_environment_context(agent), false)
    test.equal(#conversation.messages, count)
  end)

  test.it("appends changed environment context before the active user prompt", function()
    local agent = Ollama()
    local first_snapshot = agent.environment_context_snapshot
    local calls = 0
    agent.environment_context_snapshot = function(this, project_dir)
      calls = calls + 1
      local snapshot = first_snapshot(this, project_dir)
      if calls > 1 then
        snapshot.current_date = "2099-01-01"
        snapshot.hash = snapshot.hash .. ":changed"
      end
      return snapshot
    end
    local conversation = Conversation(agent, root)
    conversation:add("user", "hello", { autosave = false })

    test.equal(conversation:refresh_environment_context(agent), true)

    local messages = conversation:to_provider_messages()
    test.equal(messages[#messages - 1].content:find("2099-01-01", 1, true) ~= nil, true)
    test.equal(messages[#messages].content, "hello")
    test.equal(conversation.environment_context.current_date, "2099-01-01")
  end)

  test.it("refreshes project context when AGENTS.md changes before provider requests", function()
    write(root .. PATHSEP .. "AGENTS.md", "Initial rule.")
    local agent = Ollama()
    local conversation = Conversation(agent, root)
    local first_snapshot = conversation.context_snapshot
    local before = {}
    for i, message in ipairs(agent:build_payload(conversation).messages) do before[i] = jsonutil.encode(message) end

    write(root .. PATHSEP .. "AGENTS.md", "Updated rule.")
    local payload = agent:build_payload(conversation)

    for i, encoded in ipairs(before) do test.equal(jsonutil.encode(payload.messages[i]), encoded) end
    test.equal(payload.messages[#payload.messages].content:find("Updated rule.", 1, true) ~= nil, true)
    test.equal(payload.messages[#payload.messages].content:find("replace all previously", 1, true) ~= nil, true)
    test.equal(conversation.messages[1].message:find("Updated rule.", 1, true), nil)
    test.equal(conversation:to_markdown():find("Updated rule.", 1, true), nil)
    test.equal(conversation.context_snapshot.fragments[3].hash ~= first_snapshot.fragments[3].hash, true)
  end)

  test.it("does not refresh unchanged project context", function()
    write(root .. PATHSEP .. "AGENTS.md", "Stable rule.")
    local agent = Ollama()
    local conversation = Conversation(agent, root)
    local updated_at = conversation.updated_at

    test.equal(conversation:refresh_context(agent), false)
    test.equal(conversation.updated_at, updated_at)
  end)

  test.it("appends removal and restoration notices without changing earlier instruction messages", function()
    write(root .. PATHSEP .. "AGENTS.md", "Initial rule")
    local agent, conversation = Ollama(), nil
    conversation = Conversation(agent, root)
    local initial = jsonutil.encode(conversation.messages)
    os.remove(root .. PATHSEP .. "AGENTS.md")
    test.equal(conversation:refresh_context(agent), true)
    local removal = conversation.messages[#conversation.messages]
    test.ok(removal.message:find("no longer apply", 1, true))
    test.equal(removal.meta.instruction_context, "project")
    local count = #conversation.messages
    test.equal(conversation:refresh_context(agent), false)
    test.equal(#conversation.messages, count)
    local loaded = Conversation.load(conversation.id, root)
    test.equal(loaded:refresh_context(agent), false)
    write(root .. PATHSEP .. "AGENTS.md", "Restored rule")
    test.equal(loaded:refresh_context(agent), true)
    test.ok(loaded.messages[#loaded.messages].message:find("Restored rule", 1, true))
    test.equal(loaded.messages[count].message, removal.message)
    test.equal(loaded.instruction_context.project, "Restored rule")
    test.ok(initial:find("Initial rule", 1, true))
    test.ok(loaded.messages[2].message:find("Initial rule", 1, true))
  end)

  test.it("migrates generated legacy context once and preserves manually changed system messages", function()
    write(root .. PATHSEP .. "AGENTS.md", "Old rule")
    local agent = Ollama()
    local legacy = Conversation(agent, root)
    legacy.messages = { { role = "system", message = agent:get_role_message(root, "Old rule") } }
    legacy.instruction_context = nil
    write(root .. PATHSEP .. "AGENTS.md", "New rule")
    test.equal(legacy:refresh_context(agent), true)
    test.equal(legacy.messages[1].message:find("Old rule", 1, true), nil)
    test.equal(legacy.messages[1].meta.assistant_base_context, true)
    test.ok(legacy.messages[2].message:find("New rule", 1, true))
    local saved = jsonutil.encode(legacy:to_provider_messages())
    test.equal(Conversation.load(legacy.id, root):refresh_context(agent), false)
    test.equal(jsonutil.encode(legacy:to_provider_messages()), saved)
    legacy.instruction_context = nil
    legacy.messages[1].message = "CUSTOM SYSTEM INSTRUCTION"
    test.equal(legacy:refresh_context(agent), true)
    test.equal(legacy.messages[1].message, "CUSTOM SYSTEM INSTRUCTION")
  end)

  test.it("reestablishes separated instruction context after clearing a conversation", function()
    write(root .. PATHSEP .. "AGENTS.md", "Current rule")
    local agent = Ollama()
    local conversation = Conversation(agent, root)
    conversation:clear()
    test.equal(conversation:refresh_context(agent), true)
    test.equal(conversation.messages[1].role, "system")
    test.ok(conversation.messages[2].message:find("Current rule", 1, true))
    test.equal(conversation:refresh_context(agent), false)
  end)

  test.it("saves, lists, loads, and deletes project-local sessions", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "hello")
    conversation.title = "Saved Session"
    test.equal(conversation:save(), true)
    test.equal(system.get_file_info(Conversation.session_path(root, conversation.id)) ~= nil, true)
    test.equal(Conversation.session_path(root, conversation.id):match("%.lua$") ~= nil, true)
    local index = assert(loadfile(Conversation.conversations_index_path(root), "t", {}))()
    test.equal(index.version, 1)
    test.equal(#index.items, 1)
    test.equal(index.items[1].id, conversation.id)
    test.equal(index.items[1].title, "Saved Session")
    test.equal(index.items[1].messages, nil)

    local list = Conversation.list(root)
    test.equal(#list, 1)
    test.equal(list[1].title, "Saved Session")
    test.equal(list[1].messages, nil)

    local loaded = Conversation.load(conversation.id, root)
    test.not_nil(loaded)
    test.equal(loaded.messages[3].message, "hello")
    test.not_nil(loaded.environment_context)

    conversation.collaboration_mode = "plan"
    conversation:approve_command_prefix("make test")
    conversation:approve_tool("apply_patch")
    conversation:save()
    loaded = Conversation.load(conversation.id, root)
    test.equal(loaded.collaboration_mode, "plan")
    test.not_nil(loaded.context_snapshot)
    test.equal(loaded:command_prefix_approved("make test VERBOSE=1"), true)
    test.equal(loaded:tool_approved("apply_patch"), true)
    test.equal(loaded:tool_approved("exec_command"), false)

    test.equal(Conversation.delete(conversation.id, root), true)
    test.equal(#Conversation.list(root), 0)
    index = assert(loadfile(Conversation.conversations_index_path(root), "t", {}))()
    test.equal(#index.items, 0)
  end)

  test.it("persists appended messages through an incremental journal", function()
    local conversation = Conversation(Ollama(), root)
    conversation.title = "Journal Test"
    conversation:add("user", "first", { autosave = false })
    conversation:add("assistant", "first answer", { autosave = false })
    test.equal(conversation:save(), true)
    local path = Conversation.session_path(root, conversation.id)
    local before = assert(system.get_file_info(path))

    conversation:add("user", "second", { autosave = false })
    conversation:add("assistant", "second answer", { autosave = false })
    conversation.title = "Journal Updated"
    conversation:set_usage({ total_tokens = 42 })
    conversation:touch()
    test.equal(conversation:save_delta(), true)

    local after = assert(system.get_file_info(path))
    test.equal(after.size, before.size)
    test.not_nil(system.get_file_info(Conversation.journal_path(root, conversation.id)))

    local loaded = Conversation.load(conversation.id, root)
    test.not_nil(loaded)
    test.equal(#loaded.messages, #conversation.messages)
    test.equal(loaded.messages[#loaded.messages].message, "second answer")
    test.equal(loaded.title, "Journal Updated")
    test.equal(loaded.usage.total_tokens, 42)
    test.equal(jsonutil.encode(loaded:to_provider_messages()), jsonutil.encode(conversation:to_provider_messages()))

    local listed
    for _, item in ipairs(Conversation.list(root)) do
      if item.id == conversation.id then listed = item end
    end
    test.equal(listed.title, "Journal Updated")

    conversation.usage = nil
    conversation:touch()
    test.equal(conversation:save_delta(), true)
    loaded = Conversation.load(conversation.id, root)
    test.equal(loaded.usage, nil)

    test.equal(conversation:save(), true)
    test.equal(system.get_file_info(Conversation.journal_path(root, conversation.id)), nil)
    loaded = Conversation.load(conversation.id, root)
    test.equal(#loaded.messages, #conversation.messages)
    test.equal(loaded.title, "Journal Updated")
  end)

  test.it("writes only new messages and changed entries after resume", function()
    local conversation = Conversation(Ollama(), root)
    local id = conversation.id
    local dir = Conversation.journal_dir(root, id)
    conversation:add("user", "start", { autosave = false })
    test.ok(conversation:save())
    local base = #conversation.messages
    conversation:add("activity", "pending")
    conversation:add("tool_result", "output")
    local loaded = Conversation.load(id, root)
    local activity = loaded.messages[base + 1]
    activity.message = "finished"
    loaded:touch(activity)
    loaded:add("assistant", "reply")
    local first = storage.load("data", "segment-000001.lua", dir)
    local last = storage.load("data", "segment-000003.lua", dir)
    test.equal(#first.messages, 1)
    test.equal(first.messages[1].message, "pending")
    test.equal(last.start, base + 2)
    test.equal(#last.messages, 1)
    test.equal(last.messages[1].message, "reply")
    test.equal(last.edits[base + 1].message, "finished")

    loaded.title = "Metadata only"
    loaded:touch()
    test.ok(loaded:save_delta())
    test.equal(storage.load("data", "segment-000004.lua", dir), nil)
    os.remove(Conversation.conversations_index_path(root))
    test.equal(Conversation.list(root)[1].title, "Metadata only")
    local resumed = Conversation.load(id, root)
    test.equal(resumed.title, "Metadata only")
    test.equal(jsonutil.encode(resumed.messages), jsonutil.encode(loaded.messages))
    test.ok(resumed:save())
    test.equal(system.get_file_info(dir), nil)
    test.equal(jsonutil.encode(Conversation.load(id, root).messages), jsonutil.encode(loaded.messages))
  end)

  test.it("rejects competing saves without mixing messages from two views", function()
    local first = Conversation(Ollama(), root)
    first:add("user", "base")
    local second = Conversation.load(first.id, root)
    first:add("user", "question A")
    first:add("assistant", "answer A")
    second:add("user", "question B", { autosave = false })
    local ok, reason = second:save_delta()
    test.equal(ok, false)
    test.equal(reason, "session changed on disk")
    test.equal(second:save(), false)
    test.equal(second._dirty, true)
    test.equal(second:last().message, "question B")
    local loaded = Conversation.load(first.id, root)
    test.equal(jsonutil.encode(loaded.messages), jsonutil.encode(first.messages))
    first:add("user", "next")
    test.equal(Conversation.load(first.id, root):last().message, "next")
  end)

  test.it("rejects a stale writer after consolidation even with the same base length", function()
    local first = Conversation(Ollama(), root)
    first:add("user", "base")
    local stale = Conversation.load(first.id, root)
    first.title = "Fresh title"
    test.ok(first:save())
    stale:add("user", "stale", { autosave = false })
    test.equal(stale:save_delta(), false)
    test.equal(stale:save(), false)
    test.equal(system.get_file_info(Conversation.journal_dir(root, first.id)), nil)
    local loaded = Conversation.load(first.id, root)
    test.equal(loaded.title, "Fresh title")
    test.equal(loaded:last().message, "base")
    test.ok(Conversation.delete(first.id, root))
    test.equal(loaded:save(), false)
    test.equal(Conversation.load(first.id, root), nil)
  end)

  test.it("does not overwrite another writer's guard and releases its own on error", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "base")
    local guard = Conversation.session_path(root, conversation.id) .. ".writing"
    test.ok(system.mkdir(guard))
    test.equal(conversation:save_delta(), false)
    test.equal(Conversation.delete(conversation.id, root), false)
    test.ok(system.rmdir(guard))

    local save = storage.save
    storage.save = function() error("test storage failure") end
    local called = pcall(conversation.save_delta, conversation)
    storage.save = save
    test.equal(called, false)
    test.equal(system.get_file_info(guard), nil)
    test.ok(conversation:save_delta())
  end)

  test.it("refuses to reopen orphaned segments or overwrite them from an open view", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "base")
    conversation:add("assistant", "first")
    conversation:add("user", "second")
    local dir = Conversation.journal_dir(root, conversation.id)
    storage.clear("data", "journal.lua", dir)
    storage.clear("data", "journal-2.lua", dir)
    local loaded, reason = Conversation.load(conversation.id, root)
    test.equal(loaded, nil)
    test.equal(reason, "missing or invalid session journal metadata")
    test.equal(conversation:save_delta(), false)
    test.equal(conversation:save(), false)
    test.not_nil(storage.load("data", "segment-000001.lua", dir))
    test.not_nil(storage.load("data", "segment-000002.lua", dir))
  end)

  test.it("does not publish a segment when its head write fails", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "original")
    conversation:add("assistant", "committed")
    conversation:add("user", "pending", { autosave = false })
    local save = storage.save
    storage.save = function(module, key, ...)
      if module == "data" and key == "journal-2.lua" then return false end
      return save(module, key, ...)
    end
    local ok, saved = pcall(conversation.save_delta, conversation)
    storage.save = save
    test.ok(ok)
    test.equal(saved, false)
    test.equal(Conversation.load(conversation.id, root):last().message, "committed")
    test.ok(conversation:save_delta())
    local resumed = Conversation.load(conversation.id, root)
    test.equal(#resumed.messages, #conversation.messages)
    test.equal(resumed:last().message, "pending")
  end)

  test.it("falls back to the last complete revision after an incomplete segment", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "original")
    conversation.title = "Old title"
    conversation:add("assistant", "committed")
    conversation.title = "New title"
    conversation:add("user", "missing")
    storage.clear("data", "segment-000002.lua", Conversation.journal_dir(root, conversation.id))
    local resumed = Conversation.load(conversation.id, root)
    test.equal(resumed.title, "Old title")
    test.equal(resumed:last().message, "committed")
    resumed:add("user", "replacement")
    test.equal(Conversation.load(conversation.id, root):last().message, "replacement")
  end)

  test.it("does not resume a truncated history when both revisions are incomplete", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "original")
    conversation:add("assistant", "first")
    conversation:add("user", "second")
    local dir = Conversation.journal_dir(root, conversation.id)
    storage.clear("data", "segment-000001.lua", dir)
    test.equal(Conversation.load(conversation.id, root), nil)
    test.not_nil(storage.load("data", "segment-000002.lua", dir))
  end)

  test.it("consolidates when the segment or byte budget is exhausted", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "start")
    for key, limit in pairs({ segments = 512, bytes = 32 * 1024 * 1024 }) do
      conversation:add("assistant", "pending")
      conversation._journal[key] = limit
      conversation:add("user", "next")
      test.equal(system.get_file_info(Conversation.journal_dir(root, conversation.id)), nil)
      local loaded = Conversation.load(conversation.id, root)
      test.equal(#loaded.messages, #conversation.messages)
      test.equal(loaded:last().message, "next")
    end
  end)

  test.it("preserves existing single-file journals when appending new segments", function()
    local conversation = Conversation(Ollama(), root)
    local id = conversation.id
    local dir = Conversation.journal_dir(root, id)
    conversation:add("user", "start", { autosave = false })
    test.ok(storage.save("sessions", id .. ".lua", conversation:to_state(), Conversation.assistant_dir(root)))
    local metadata = conversation:to_state()
    metadata.messages = nil
    metadata.title = "Existing journal"
    test.ok(storage.save("data", "journal.lua", {
      version = 1, base_count = #conversation.messages, metadata = metadata,
      messages = { { role = "assistant", message = "prior answer" } }
    }, dir))
    local resumed = Conversation.load(id, root)
    test.equal(resumed.title, metadata.title)
    test.equal(resumed:last().message, "prior answer")
    resumed:add("user", "next")
    local reloaded = Conversation.load(id, root)
    test.equal(#reloaded.messages, #conversation.messages + 2)
    test.equal(reloaded.messages[#reloaded.messages - 1].message, "prior answer")
    test.equal(reloaded:last().message, "next")
  end)

  test.it("persists in-place activity edits on both sides of the journal boundary", function()
    local conversation = Conversation(Ollama(), root)
    local first = conversation:add("activity", "running", { autosave = false })
    conversation:add("user", "prompt", { autosave = false })
    conversation:save()
    local last = conversation:add("activity", "pending", { autosave = false })
    last.message = "finished"
    conversation:touch(last)
    conversation:save_delta()
    test.not_nil(system.get_file_info(Conversation.journal_path(root, conversation.id)))
    test.equal(Conversation.load(conversation.id, root):last().message, "finished")
    first.message = "complete"
    conversation:touch(first)
    conversation:save_delta()
    test.not_nil(system.get_file_info(Conversation.journal_path(root, conversation.id)))
    local loaded = Conversation.load(conversation.id, root)
    test.equal(loaded.messages[#loaded.messages - 2].message, "complete")
    test.equal(loaded:last().message, "finished")
  end)

  test.it("yields while appending a large raw response", function()
    local conversation = Conversation(Ollama(), root)
    local data = string.rep("a", 1024 * 1024 + 1)
    local writer = coroutine.create(function()
      return conversation:append_raw_response("event", data)
    end)
    test.ok(coroutine.resume(writer))
    test.equal(coroutine.status(writer), "suspended")
    while coroutine.status(writer) ~= "dead" do test.ok(coroutine.resume(writer)) end
    test.ok(conversation:raw_responses_text():find(data, 1, true))
  end)

  test.it("removes pending journal data when deleting a session", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "hello", { autosave = false })
    conversation:save()
    conversation:add("assistant", "world", { autosave = false })
    test.equal(conversation:save_delta(), true)
    test.not_nil(system.get_file_info(Conversation.journal_path(root, conversation.id)))

    test.equal(Conversation.delete(conversation.id, root), true)
    test.equal(system.get_file_info(Conversation.session_path(root, conversation.id)), nil)
    test.equal(system.get_file_info(Conversation.journal_dir(root, conversation.id)), nil)
    test.equal(#Conversation.list(root), 0)
  end)

  test.it("falls back to a full save when the saved prefix changes", function()
    local conversation = Conversation(Ollama(), root)
    local first = conversation:add("user", "first", { autosave = false })
    conversation:add("assistant", "answer", { autosave = false })
    conversation:save()
    conversation:add("user", "second", { autosave = false })
    test.equal(conversation:save_delta(), true)
    test.not_nil(system.get_file_info(Conversation.journal_path(root, conversation.id)))

    conversation:remove(first)
    conversation:add("user", "replacement", { autosave = false })
    test.equal(conversation:save_delta(), true)
    test.equal(system.get_file_info(Conversation.journal_path(root, conversation.id)), nil)
    local loaded = Conversation.load(conversation.id, root)
    test.equal(#loaded.messages, #conversation.messages)
    test.equal(loaded.messages[#loaded.messages].message, "replacement")
    for _, message in ipairs(loaded.messages) do
      test.ok(message.message ~= "first")
    end
  end)

  test.it("ignores a pending journal whose base no longer matches", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "first", { autosave = false })
    conversation:save()
    local main_count = #conversation.messages
    conversation:add("assistant", "second", { autosave = false })
    test.equal(conversation:save_delta(), true)

    local journal_path = Conversation.journal_path(root, conversation.id)
    local journal = assert(loadfile(journal_path, "t", {})())
    journal.base_count = main_count - 1
    write_table(journal_path, journal)

    local loaded = Conversation.load(conversation.id, root)
    test.not_nil(loaded)
    test.equal(#loaded.messages, main_count)
    test.equal(loaded.messages[main_count].message, "first")
  end)

  test.it("rebuilds a stale conversations index from session files", function()
    local conversation = Conversation(Ollama(), root)
    conversation.title = "First"
    conversation:save()
    local second = {
      version = 1,
      id = "manual-session",
      title = "Manual",
      project_dir = root,
      agent = "ollama",
      backend = "http",
      model = "manual-model",
      messages = {},
      created_at = "2099-01-01T00:00:00Z",
      updated_at = "2099-01-01T00:00:00Z"
    }
    write_table(Conversation.session_path(root, second.id), second)

    local list = Conversation.list(root)

    test.equal(#list, 2)
    test.equal(list[1].id, second.id)
    test.equal(list[1].title, "Manual")
    test.equal(list[1].messages, nil)
    test.equal(list[2].id, conversation.id)
  end)

  test.it("stores raw responses beside the session", function()
    local conversation = Conversation(Ollama(), root)
    test.equal(conversation:append_raw_response("event", { text = "raw" }), true)

    local text = conversation:raw_responses_text()
    test.equal(text:find('"kind":"event"', 1, true) ~= nil, true)
    test.equal(text:find('"text":"raw"', 1, true) ~= nil, true)

    conversation:save()
    test.equal(system.get_file_info(Conversation.raw_responses_path(root, conversation.id)) ~= nil, true)
    test.equal(Conversation.delete(conversation.id, root), true)
    test.equal(system.get_file_info(Conversation.raw_responses_path(root, conversation.id)), nil)
  end)

  test.it("renders apply_patch tool calls as diffs instead of raw JSON", function()
    config.plugins.assistant.verbose_tool_calling = true
    local conversation = Conversation(Ollama(), root)
    conversation:add("tool_call", "Tool: apply_patch", {
      autosave = false,
      meta = {
        call = {
          name = "apply_patch",
          arguments = {
            patch = "*** Begin Patch\n*** Add File: main.c\n+int main() {}\n*** End Patch"
          }
        }
      }
    })

    local markdown = conversation:message_to_markdown(conversation.messages[#conversation.messages])
    test.equal(markdown:find("```diff", 1, true) ~= nil, true)
    test.equal(markdown:find("*** Add File: main.c", 1, true) ~= nil, true)
    test.equal(markdown:find("+int main() {}", 1, true) ~= nil, true)
    test.equal(markdown:find('"patch"', 1, true), nil)
  end)

  test.it("only stores raw responses when logging is explicitly enabled", function()
    local conversation = Conversation(Ollama(), root)

    config.plugins.assistant.log_raw_messages = nil
    test.equal(conversation:append_raw_response("event", { text = "raw" }), false)
    config.plugins.assistant.log_raw_messages = false
    test.equal(conversation:append_raw_response("event", { text = "raw" }), false)
    test.equal(conversation:raw_responses_text(), "")
    test.equal(system.get_file_info(Conversation.raw_responses_path(root, conversation.id)), nil)
  end)

  test.it("renders non-system messages as markdown", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "Question")
    conversation:add("assistant", "Answer")

    local md = conversation:to_markdown()
    test.equal(md:find("## User", 1, true) ~= nil, true)
    test.equal(md:find("## Assistant", 1, true) ~= nil, true)
  end)

  test.it("renders activity messages but keeps them out of provider context", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "Question", { autosave = false })
    conversation:add("activity", "Thinking: checking files", { autosave = false })

    local md = conversation:to_markdown()
    local messages = conversation:to_provider_messages()

    test.equal(md:find("## Activity", 1, true), nil)
    test.equal(md:find("**Thinking**: checking files", 1, true) ~= nil, true)
    test.equal(messages[#messages].role, "user")
  end)

  test.it("renders verbose activity messages when configured", function()
    config.plugins.assistant.verbose_activity = true
    local conversation = Conversation(Ollama(), root)
    conversation:add("activity", "Thinking: checking files", { autosave = false })

    local md = conversation:to_markdown()
    test.equal(md:find("## Activity", 1, true) ~= nil, true)
    test.equal(md:find("Thinking: checking files", 1, true) ~= nil, true)
  end)

  test.it("renders reasoning activity as a reasoning section", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("activity", "Reasoning\n\nThe directory is empty.", { autosave = false })

    local md = conversation:to_markdown()
    test.equal(md:find("## Reasoning\n\nThe directory is empty.", 1, true) ~= nil, true)
  end)

  test.it("renders apply_patch tool calls with diff fences", function()
    config.plugins.assistant.verbose_tool_calling = true
    local conversation = Conversation(Ollama(), root)
    conversation:add("tool_call", "Tool: apply_patch\nArguments:\n{}", {
      meta = {
        call = {
          name = "apply_patch",
          arguments = {
            patch = "--- a/main.c\n+++ b/main.c\n@@ -1 +1 @@\n-old\n+new"
          }
        }
      },
      autosave = false
    })

    local md = conversation:to_markdown()

    test.equal(md:find("```diff", 1, true) ~= nil, true)
    test.equal(md:find("--- a/main.c", 1, true) ~= nil, true)
    test.equal(md:find("+new", 1, true) ~= nil, true)
  end)

  test.it("hides tool sections from markdown unless verbose tool calling is enabled", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("tool_call", "Tool: apply_patch\nArguments:\n{}", {
      meta = {
        call = {
          name = "apply_patch",
          arguments = {
            patch = "--- a/main.c\n+++ b/main.c\n@@ -1 +1 @@\n-old\n+new"
          }
        }
      },
      autosave = false
    })
    conversation:add("tool_result", "Tool: apply_patch\nStatus: ok\nResult:\napplied", {
      autosave = false
    })
    conversation:add("activity", "Editing files", { autosave = false })

    local md = conversation:to_markdown()
    test.equal(md:find("## Tool call", 1, true), nil)
    test.equal(md:find("## Tool result", 1, true), nil)
    test.equal(md:find("## Activity", 1, true), nil)
    test.equal(md:find("**Editing files**", 1, true) ~= nil, true)

    config.plugins.assistant.verbose_tool_calling = true
    md = conversation:to_markdown()
    test.equal(md:find("## Tool call", 1, true) ~= nil, true)
    test.equal(md:find("## Tool result", 1, true) ~= nil, true)
    test.equal(md:find("```diff", 1, true) ~= nil, true)
  end)

  test.it("removes pending message entries", function()
    local conversation = Conversation(Ollama(), root)
    local entry = conversation:add("assistant", "", { autosave = false })

    test.equal(conversation:remove(entry), true)
    test.equal(conversation:last().role, "user")
    test.equal(conversation:last().meta.environment_context, true)
  end)

  test.it("does not send empty assistant placeholders to providers", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "Question", { autosave = false })
    conversation:add("assistant", "", { autosave = false })

    local messages = conversation:to_provider_messages()
    test.equal(messages[#messages].role, "user")
    test.equal(messages[#messages].content, "Question")
  end)

  test.it("sends assistant text before tool calls to providers", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "Implement it", { autosave = false })
    conversation:add("assistant", "I need to create the missing files.", { autosave = false })
    conversation:add("tool_call", "Tool: apply_patch", {
      meta = {
        provider_message = {
          role = "assistant",
          tool_calls = {
            {
              id = "call_patch",
              type = "function",
              ["function"] = {
                name = "apply_patch",
                arguments = "{\"patch\":\"*** Begin Patch\\n*** Add File: a.txt\\n+x\\n*** End Patch\"}"
              }
            }
          }
        }
      },
      autosave = false
    })
    conversation:add("tool_result", "applied patch to 1 file(s)", {
      meta = {
        provider_message = {
          role = "tool",
          tool_call_id = "call_patch",
          content = "applied patch to 1 file(s)"
        }
      },
      autosave = false
    })

    local messages = conversation:to_provider_messages()
    test.equal(messages[#messages - 2].role, "assistant")
    test.equal(messages[#messages - 2].content, "I need to create the missing files.")
    test.equal(messages[#messages - 1].role, "assistant")
    test.equal(type(messages[#messages - 1].tool_calls), "table")
    test.equal(messages[#messages].role, "tool")
  end)

  test.it("omits plan update messages between tool calls and results", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "Implement it", { autosave = false })
    conversation:add("tool_call", "Tool: update_plan", {
      meta = {
        provider_message = {
          role = "assistant",
          tool_calls = {
            {
              id = "call_plan",
              type = "function",
              ["function"] = {
                name = "update_plan",
                arguments = "{\"plan\":[{\"step\":\"Patch\",\"status\":\"completed\"}]}"
              }
            }
          }
        }
      },
      autosave = false
    })
    conversation:add("assistant", "### Plan Updated\n\n- [x] Patch", {
      meta = { plan_update = true },
      autosave = false
    })
    conversation:add("tool_result", "Tool: update_plan\nStatus: ok\nResult:\nplan updated", {
      meta = {
        provider_message = {
          role = "tool",
          tool_call_id = "call_plan",
          content = "plan updated"
        }
      },
      autosave = false
    })

    local messages = conversation:to_provider_messages()
    test.equal(messages[#messages - 1].role, "assistant")
    test.equal(type(messages[#messages - 1].tool_calls), "table")
    test.equal(messages[#messages].role, "tool")
    test.equal(messages[#messages].tool_call_id, "call_plan")
  end)

  test.it("does not send empty assistant placeholders before tool calls", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "Implement it", { autosave = false })
    conversation:add("assistant", "", { autosave = false })
    conversation:add("tool_call", "Tool: read", {
      meta = {
        provider_message = {
          role = "assistant",
          tool_calls = {
            {
              id = "call_read",
              type = "function",
              ["function"] = {
                name = "read",
                arguments = "{\"path\":\"main.c\"}"
              }
            }
          }
        }
      },
      autosave = false
    })

    local messages = conversation:to_provider_messages()
    test.equal(messages[#messages].role, "assistant")
    test.equal(type(messages[#messages].tool_calls), "table")
  end)

  test.it("does not send local error messages to providers", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "Question", { autosave = false })
    conversation:add("error", "HTTP 400", { autosave = false })

    local messages = conversation:to_provider_messages()
    test.equal(messages[#messages].role, "user")
    test.equal(messages[#messages].content, "Question")
  end)

  test.it("shows user input prompts locally without sending them to providers", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "Question", { autosave = false })
    conversation:add("assistant", "### Question\n\nProceed?", {
      meta = { user_input_prompt = true },
      autosave = false
    })

    local markdown = conversation:to_markdown()
    local messages = conversation:to_provider_messages()
    test.equal(markdown:find("Proceed?", 1, true) ~= nil, true)
    test.equal(messages[#messages].role, "user")
    test.equal(messages[#messages].content, "Question")
  end)

  test.it("keeps transcript while sending compact summary plus new turns", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "Old question", { autosave = false })
    conversation:add("assistant", "Old answer", { autosave = false })
    conversation:record_local_compaction("Old conversation summarized.")
    conversation:add("user", "New question", { autosave = false })

    local messages = conversation:to_provider_messages()
    test.equal(#conversation.messages, 6)
    test.equal(conversation.messages[5].message:find("### Conversation Compacted", 1, true) ~= nil, true)
    test.equal(conversation:to_markdown():find("Old question", 1, true) ~= nil, true)
    test.equal(messages[1].role, "system")
    test.equal(messages[2].role, "assistant")
    test.equal(messages[2].content:find("### Compacted Conversation Summary", 1, true) ~= nil, true)
    test.equal(messages[2].content:find("Old conversation summarized", 1, true) ~= nil, true)
    test.equal(messages[3].role, "user")
    test.equal(messages[3].content:find("Runtime environment:", 1, true) ~= nil, true)
    test.equal(messages[4].role, "user")
    test.equal(messages[4].content, "Old question")
    test.equal(messages[5].content, "New question")
  end)

  test.it("captures unfinished plans once in the checkpoint instead of the system prefix", function()
    local conversation = Conversation(Ollama(), root)
    conversation.assistant_plan = {
      explanation = "Ship the feature.",
      items = {
        { status = "completed", step = "Inspect code" },
        { status = "in_progress", step = "Patch backend" },
        { status = "pending", step = "Run tests" }
      }
    }
    conversation:add("user", "Old question", { autosave = false })
    conversation:add("assistant", "### Plan Updated\n\n- [x] Inspect code\n- [ ] **Patch backend** _(in progress)_\n- [ ] Run tests", {
      meta = { plan_update = true },
      autosave = false
    })
    conversation:record_local_compaction("Old conversation summarized.")
    conversation:add("user", "Continue", { autosave = false })

    local messages = conversation:to_provider_messages()
    test.equal(messages[2].role, "assistant")
    test.equal(messages[2].content:find("Task Plan At Checkpoint", 1, true) ~= nil, true)
    test.equal(messages[2].content:find("- [x] Inspect code", 1, true) ~= nil, true)
    test.equal(messages[2].content:find("- [ ] Patch backend (in_progress)", 1, true) ~= nil, true)
    test.equal(messages[2].content:find("- [ ] Run tests (pending)", 1, true) ~= nil, true)
    local checkpoint = messages[2].content
    conversation.assistant_plan.items[2].status = "completed"
    conversation.assistant_plan.items[3].status = "completed"
    test.equal(conversation:to_provider_messages()[2].content, checkpoint)
    local loaded = Conversation.load(conversation.id, root)
    test.equal(loaded:to_provider_messages()[2].content, checkpoint)
    test.equal(loaded.assistant_plan.items[2].status, "in_progress")
  end)

  test.it("does not inject mutable UI plan state into provider context", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "Continue", { autosave = false })
    local before = require("plugins.assistant.jsonutil").encode(conversation:to_provider_messages())
    conversation.assistant_plan = {
      items = {
        { status = "in_progress", step = "Inspect code" },
        { status = "pending", step = "Run tests" }
      }
    }
    test.equal(require("plugins.assistant.jsonutil").encode(conversation:to_provider_messages()), before)
    conversation.assistant_plan.items[1].status = "completed"
    conversation.assistant_plan.items[2].status = "completed"
    test.equal(require("plugins.assistant.jsonutil").encode(conversation:to_provider_messages()), before)
  end)

  test.it("captures unfinished plan state from an older checkpoint only once on resume", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "Finish this", { autosave = false })
    conversation.assistant_plan = { items = { { step = "Verify the backend", status = "pending" } } }
    conversation:record_local_compaction("Earlier work")
    conversation.local_compaction.plan_snapshot_captured = nil
    conversation.local_compaction.summary = "Earlier work"
    conversation:save()
    local loaded = Conversation.load(conversation.id, root)
    local summary = loaded.local_compaction.summary
    test.ok(summary:find("Verify the backend (pending)", 1, true))
    test.equal(loaded:to_provider_messages()[2].role, "assistant")
    loaded.assistant_plan.items[1].status = "completed"
    loaded:save()
    local resumed = Conversation.load(conversation.id, root)
    test.equal(resumed.local_compaction.summary, summary)
    test.equal(resumed.assistant_plan.items[1].status, "completed")
  end)

  test.it("persists local compaction metadata", function()
    local conversation = Conversation(Ollama(), root)
    conversation:add("user", "Old question", { autosave = false })
    conversation:record_local_compaction("Persisted summary.")

    local loaded = Conversation.load(conversation.id, root)
    test.not_nil(loaded)
    test.equal(loaded.local_compaction.summary, "Persisted summary.")
    test.equal(loaded.local_compaction.message_count, 3)
    test.equal(loaded.local_compaction.version, 3)
    test.equal(loaded.local_compaction.strategy, "local_summary")
    test.not_nil(loaded.local_compaction.context_snapshot)
  end)

  test.it("stores local compaction summaries as memories", function()
    local conversation = Conversation(Ollama(), root)
    conversation.title = "Tetris Sound Effects"
    conversation:add("user", "Old question", { autosave = false })
    conversation:record_local_compaction("Persisted summary.", { trigger = "manual" })

    local memories = Conversation.list_memories(root)
    test.equal(#memories, 1)
    test.equal(memories[1].title, "Compacted Conversation: Tetris Sound Effects")
    test.equal(memories[1].content:find("Trigger: manual", 1, true) ~= nil, true)
    test.equal(memories[1].content:find("Persisted summary.", 1, true) ~= nil, true)
    test.equal(memories[1].meta.local_compaction, true)
    test.equal(memories[1].meta.local_compaction_conversation_id, conversation.id)
    test.equal(memories[1].meta.local_compaction_trigger, "manual")
    test.equal(conversation.local_compaction.memory_id, memories[1].id)

    conversation:record_local_compaction("Updated summary.", { trigger = "auto" })

    memories = Conversation.list_memories(root)
    test.equal(#memories, 1)
    test.equal(memories[1].content:find("Trigger: auto", 1, true) ~= nil, true)
    test.equal(memories[1].content:find("Updated summary.", 1, true) ~= nil, true)
    test.equal(memories[1].meta.local_compaction_trigger, "auto")
    test.equal(conversation.local_compaction.memory_id, memories[1].id)
  end)

  test.it("tracks context left from provider usage", function()
    local conversation = Conversation(Ollama(), root)
    conversation.options.context = 100
    conversation:set_usage({ total_tokens = 25 })

    test.equal(conversation:context_left(), 75)
  end)

  test.it("prefers context reported by provider usage", function()
    local conversation = Conversation(Ollama(), root)
    conversation.options.context = 100
    conversation:set_usage({ total_tokens = 25, context = 1000 })

    test.equal(conversation:context_left(), 975)
    test.equal(conversation.options.context, 1000)
  end)

  test.it("keeps explicit agent context for new conversations", function()
    local agent = Ollama({
      options = { context = 100 },
      model_metadata = { context_window = 1000 }
    })
    local conversation = Conversation(agent, root)
    conversation:set_usage({ total_tokens = 25 })

    test.equal(conversation.options.context, 100)
    test.equal(conversation:context_left(), 75)
  end)

  test.it("uses agent model metadata context when context is not explicit", function()
    local agent = Ollama({
      model_metadata = { context_window = 1000 }
    })
    local conversation = Conversation(agent, root)
    conversation:set_usage({ total_tokens = 25 })

    test.equal(conversation.options.context, 1000)
    test.equal(conversation:context_left(), 975)
  end)
end)
