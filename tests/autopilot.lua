local test = require "core.test"
dofile("tests/helper.inc")
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local permission = require "plugins.assistant.permission"
local Conversation = require "plugins.assistant.conversation"
local Ollama = require "plugins.assistant.agent.ollama"
local Codex = require "plugins.assistant.agent.codex"
local Copilot = require "plugins.assistant.agent.copilot"
local AcpBackend = require "plugins.assistant.backend.acp"
local PromptView = require "plugins.assistant.promptview"
local settings = require "plugins.assistant.mcp.config"
local context = require "plugins.assistant.tool_context"

test.describe("conversation Autopilot", function()
  local root, views, old_active, old_load
  test.before_each(function()
    root = assistant_test_temp_path("autopilot")
    common.mkdirp(root)
    views, old_active, old_load = {}, core.active_view, settings.load
  end)
  test.after_each(function()
    for _, view in ipairs(views) do view:try_close(function() end) end
    core.set_active_view(old_active)
    settings.load = old_load
    common.rm(root, true)
  end)
  local function view_for(agent, conversation)
    agent = agent or Ollama()
    if not conversation then
      conversation = Conversation(agent, root)
      conversation.save = function() return true end
    end
    local view = PromptView { agent = agent, conversation = conversation,
      backend = { cancel = function() end, close = function() end } }
    views[#views + 1] = view
    return view, agent, conversation
  end
  local function accept(view)
    test.equal(view.interaction_current.request.id, "autopilot-consent")
    view.interaction_current.options.submit("", { value = "enable" })
  end

  test.it("remembers explicit consent on reopen and forgets it on mode changes or deletion", function()
    local agent = Ollama()
    local c = Conversation(agent, root)
    local view = view_for(agent, c)
    view:set_collaboration_mode("__assistant_autopilot")
    accept(view)
    view:try_close(function() end)
    test.equal(permission.autopilot(agent, c), false)

    local restored = PromptView.from_state({ id = c.id, project_dir = root })
    views[#views + 1] = restored
    test.equal(restored.mode_select:get_selected_data(), "__assistant_autopilot")
    test.equal(permission.autopilot(restored.agent, restored.conversation), true)
    restored:set_collaboration_mode("implementation")
    restored:try_close(function() end)

    local reopened, next_agent, next_c = view_for(Ollama(), assert(Conversation.load(c.id, root)))
    test.equal(permission.autopilot(next_agent, next_c), false)
    reopened:set_collaboration_mode("__assistant_autopilot")
    accept(reopened)
    reopened:try_close(function() end)
    test.ok(Conversation.delete(c.id, root))
    local replacement = Conversation(agent, root)
    replacement.id = c.id
    test.ok(replacement:save())
    local _, other, loaded = view_for(Ollama(), assert(Conversation.load(c.id, root)))
    test.equal(permission.autopilot(other, loaded), false)
  end)

  test.it("limits restored consent to the saved session, project, agent and exact server identity", function()
    local agent = Ollama()
    local c = Conversation(agent, root)
    c.collaboration_mode = "implementation"
    test.ok(c:save())
    permission.grant_autopilot(c, agent, { docs = "original" })
    test.ok(permission.remember_autopilot(c, agent))
    permission.revoke_autopilot(c)
    local loaded = assert(Conversation.load(c.id, root))
    permission.restore_autopilot(loaded, agent)
    test.equal(permission.autopilot_server(agent, loaded, "docs", "original"), true)
    test.equal(permission.autopilot_server(agent, loaded, "docs", "changed"), false)
    test.equal(permission.autopilot_server(agent, loaded, "new", "original"), false)
    local copy = Conversation.from_state(c:to_state())
    permission.restore_autopilot(copy, agent)
    test.equal(permission.autopilot(agent, copy), false)
    local different = assert(Conversation.load(c.id, root))
    local other = Codex()
    permission.restore_autopilot(different, other)
    test.equal(permission.autopilot(other, different), false)
    different.collaboration_mode = "plan"
    permission.restore_autopilot(different, agent)
    different.collaboration_mode = "implementation"
    test.equal(permission.autopilot(agent, different), false)
    different.created_at = "replacement"
    permission.restore_autopilot(different, agent)
    test.equal(permission.autopilot(agent, different), false)
    different.created_at = c.created_at
    different.project_dir = root .. PATHSEP .. "copy"
    common.mkdirp(different.project_dir)
    permission.restore_autopilot(different, agent)
    test.equal(permission.autopilot(agent, different), false)
    test.ok(Conversation.delete(c.id, root))
  end)

  test.it("binds grants to the agent and project, not serialized state", function()
    local agent = Ollama()
    local conversation = Conversation(agent, root)
    local snapshot = { docs = "exact-config" }
    permission.grant_autopilot(conversation, agent, snapshot)
    snapshot.docs = "changed"
    test.equal(permission.autopilot(agent, conversation), true)
    test.equal(permission.autopilot_server(agent, conversation, "docs", "exact-config"), true)
    test.equal(permission.autopilot_server(agent, conversation, "docs", "changed"), false)
    test.equal(permission.autopilot(Ollama(), conversation), false)
    test.equal(permission.autopilot(agent, Conversation.from_state(conversation:to_state())), false)
    conversation.collaboration_mode = "plan"
    test.equal(permission.autopilot(agent, conversation), false)
    conversation.collaboration_mode = "implementation"
    conversation.project_dir = root .. "/other"
    test.equal(permission.autopilot(agent, conversation), false)
    conversation.project_dir = root
    permission.revoke_autopilot(conversation)
    test.equal(permission.autopilot(agent, conversation), false)
  end)

  test.it("requires consent, preserves Autopilot on cancel, and revokes on mode change", function()
    local view, agent, conversation = view_for()
    test.equal(view.mode_select:get_selected_data(), "implementation")
    view:set_collaboration_mode("__assistant_autopilot")
    test.equal(permission.autopilot(agent, conversation), false)
    accept(view)
    test.equal(permission.autopilot(agent, conversation), true)
    test.equal(view.mode_select:get_selected_data(), "__assistant_autopilot")
    test.equal(conversation.collaboration_mode, "implementation")
    test.ok(agent:get_mode_instructions(conversation):find("Permission mode: Autopilot", 1, true))
    view:set_collaboration_mode("plan")
    test.equal(permission.autopilot(agent, conversation), false)
    view:set_collaboration_mode("__assistant_autopilot")
    accept(view)
    view:cancel()
    test.equal(permission.autopilot(agent, conversation), true)
    test.equal(view.mode_select:get_selected_data(), "__assistant_autopilot")
    test.equal(conversation.collaboration_mode, "implementation")
    view:set_collaboration_mode("implementation")
    test.equal(permission.autopilot(agent, conversation), false)
  end)

  test.it("preserves Agent and Plan modes when cancelling", function()
    local view, agent, conversation = view_for()
    for _, mode in ipairs({ "implementation", "plan" }) do
      view:set_collaboration_mode(mode)
      view:cancel()
      test.equal(conversation.collaboration_mode, mode)
      test.equal(view.mode_select:get_selected_data(), mode)
      test.equal(permission.autopilot(agent, conversation), false)
    end
  end)

  test.it("does not turn preauthorization into filesystem path escalation", function()
    local agent = Ollama()
    local conversation = Conversation(agent, root)
    permission.grant_autopilot(conversation, agent)
    local confirm = permission.tool_confirmation(agent, conversation)
    test.equal(confirm("write"), true)
    test.equal(confirm("write_path"), false)
    test.equal(confirm("read_path"), false)
    local path, err = context.with_active_conversation(conversation, function()
      return context.assert_write_path(root .. "/outside-loaded-roots.txt")
    end, { confirm = confirm })
    test.equal(path, nil)
    test.ok(err:find("outside loaded project roots", 1, true))
    permission.revoke_autopilot(conversation)
    test.equal(confirm("write"), false)
  end)

  test.it("rejects busy enables, denied consent, and stale callbacks", function()
    local view, agent, conversation = view_for()
    view.active_prompt_turn = true
    view:set_collaboration_mode("__assistant_autopilot")
    test.equal(view.interaction_current, nil)
    view.active_prompt_turn = false
    view:set_collaboration_mode("__assistant_autopilot")
    local stale = view.interaction_current.options.submit
    view:set_collaboration_mode("plan")
    stale("", { value = "enable" })
    test.equal(permission.autopilot(agent, conversation), false)
    view:set_collaboration_mode("__assistant_autopilot")
    view.interaction_current.options.submit("", { value = "deny" })
    test.equal(permission.autopilot(agent, conversation), false)
    test.equal(view.pending_local_ui_request, nil)
  end)

  test.it("cancels active work on downgrade and clears consent on close", function()
    local view, agent, conversation = view_for(Codex())
    local cancelled = 0
    view.backend.cancel = function() cancelled = cancelled + 1 end
    view:set_collaboration_mode("__assistant_autopilot")
    accept(view)
    view.active_prompt_turn = true
    view:set_collaboration_mode("plan")
    test.equal(cancelled, 1)
    test.equal(permission.autopilot(agent, conversation), false)
    view:set_collaboration_mode("__assistant_autopilot")
    accept(view)
    view:try_close(function() end)
    test.equal(permission.autopilot(agent, conversation), false)
  end)

  test.it("does not broaden Codex sandbox or mutate configured approvals", function()
    local agent = Codex()
    local conversation = Conversation(agent, root)
    local policy = agent.approval_policy
    permission.grant_autopilot(conversation, agent)
    test.equal(permission.approval_policy(agent, conversation), "never")
    test.equal(agent:appserver_sandbox(), "workspace-write")
    test.equal(agent.approval_policy, policy)
    permission.revoke_autopilot(conversation)
    test.equal(permission.approval_policy(agent, conversation), policy)
  end)

  test.it("ACP chooses only an explicit allow_once and retains other checkpoints", function()
    local agent, backend = Copilot(), AcpBackend()
    local conversation = Conversation(agent, root)
    conversation.save = function() end
    permission.grant_autopilot(conversation, agent)
    local state = { pending_requests = {}, response = "", messages = {} }
    local replies, prompts = {}, 0
    backend.respond = function(_, id, result) replies[id] = result; return true end
    local function request(id, options)
      backend:handle_client_request(agent, conversation, { id = id, method = "session/request_permission",
        params = { toolCall = { title = "Run test" }, options = options } }, state,
        function(_, _, _, meta) if meta and meta.event == "approval_request" then prompts = prompts + 1 end end)
    end
    request(1, { { kind = "allow_always", optionId = "forever" }, { kind = "allow_once", optionId = "once" } })
    test.equal(replies[1].outcome.optionId, "once")
    test.equal(prompts, 0)
    test.equal(next(backend.pending_requests), nil)
    request(2, { { kind = "allow_always", optionId = "forever" } })
    test.equal(replies[2], nil)
    test.equal(prompts, 1)
    permission.revoke_autopilot(conversation)
    request(3, { { kind = "allow_once", optionId = "once" } })
    test.equal(replies[3], nil)
    test.equal(prompts, 2)
    backend:close()
  end)

  test.it("ACP preauthorizes local actions but never in Plan mode", function()
    local agent, backend = Copilot(), AcpBackend()
    local conversation = Conversation(agent, root)
    conversation.save = function() end
    permission.grant_autopilot(conversation, agent)
    local state, ran, prompted = { pending_requests = {} }, 0, 0
    backend.respond = function() return true end
    local function action(id)
      backend:request_local_action(agent, conversation, { id = id }, state,
        function() prompted = prompted + 1 end, "Test action", function() ran = ran + 1; return {} end)
    end
    action(1)
    test.equal(ran, 1)
    test.equal(prompted, 0)
    conversation.collaboration_mode = "plan"
    action(2)
    test.equal(ran, 1)
    test.equal(prompted, 1)
    backend:close()
  end)
end)
