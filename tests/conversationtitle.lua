local test = require "core.test"
dofile("tests/helper.inc")
local config = require "core.config"
local common = require "core.common"
local http = require "core.http"
local Conversation = require "plugins.assistant.conversation"
local PromptView = require "plugins.assistant.promptview"
local Backend = require "plugins.assistant.backend"
local HttpBackend = require "plugins.assistant.backend.http"
local AnthropicBackend = require "plugins.assistant.backend.anthropic"
local Ollama = require "plugins.assistant.agent.ollama"
local Anthropic = require "plugins.assistant.agent.anthropic"
local OpenAI = require "plugins.assistant.agent.openai"

local function make_view(context, with_prompt)
  local agent = Ollama()
  local conversation = Conversation(agent, context.project)
  if with_prompt ~= false then
    conversation:add("user", "Build a Tetris game", { autosave = false })
  end
  local requests = {}
  local backend = {
    send = function(_, _, _, callback)
      context.send_count = (context.send_count or 0) + 1
      context.send_callback = callback
    end,
    cancel = function() end,
    generate_conversation_title = function(_, _, _, prompt, callback)
      requests[#requests + 1] = { prompt = prompt, callback = callback }
    end
  }
  local view = PromptView({ agent = agent, conversation = conversation, backend = backend })
  context.view = view
  return view, requests
end

test.describe("assistant missing conversation titles", function()
  test.before_each(function(context)
    context.generate_titles = config.plugins.assistant.generate_conversation_titles
    context.post = http.post
    config.plugins.assistant.generate_conversation_titles = true
    context.project = assistant_test_temp_path("conversation-title")
    common.mkdirp(context.project)
  end)
  test.after_each(function(context)
    if context.view then context.view.closed = true end
    config.plugins.assistant.generate_conversation_titles = context.generate_titles
    http.post = context.post
    common.rm(context.project, true)
  end)

  test.test("titles an existing untitled conversation on update without another user prompt", function(context)
    local view, requests = make_view(context)
    view.conversation:set_status("cancelled", { autosave = false })
    view:update()
    test.equal(#requests, 1)
    test.equal(requests[1].prompt, "Build a Tetris game")
    local count = #view.conversation.messages
    requests[1].callback(true, nil, "Tetris Game")
    test.equal(view.conversation.title, "Tetris Game")
    test.equal(view.name, "Tetris Game")
    test.equal(#view.conversation.messages, count)
    test.equal(Conversation.load(view.conversation.id, context.project).title, "Tetris Game")
  end)

  test.test("generates a title after cancelling the initial turn", function(context)
    local view, requests = make_view(context, false)
    view:dispatch_prompt_turn("Build a Tetris game")
    test.equal(view:ensure_conversation_title(), false)
    view:cancel()
    test.equal(#requests, 1)
    requests[1].callback(true, nil, "Interrupted Tetris Work")
    test.equal(view.conversation.title, "Interrupted Tetris Work")
    test.equal(context.send_count, nil)
  end)

  test.test("generates a missing title after a provider error", function(context)
    local view, requests = make_view(context, false)
    view:dispatch_prompt_turn("Build a Tetris game")
    requests[1].callback(false, "Title service unavailable")
    context.send_callback(false, "HTTP 500")
    view:update()
    test.equal(#requests, 1)
    test.equal(requests[1].prompt, "Build a Tetris game")
  end)

  test.test("generates the first-prompt title before starting the main request", function(context)
    local view, requests = make_view(context, false)
    view:dispatch_prompt_turn("Build a Tetris game")
    test.equal(#requests, 1)
    test.equal(context.send_count, nil)
    test.equal(view.active_prompt_turn, true)
    requests[1].callback(true, nil, "Build Tetris")
    test.equal(view.conversation.title, "Build Tetris")
    test.equal(context.send_count, 1)
    requests[1].callback(true, nil, "Duplicate")
    test.equal(context.send_count, 1)
  end)

  test.test("continues without a title after failure, but never after cancellation", function(context)
    local view, requests = make_view(context, false)
    view:dispatch_prompt_turn("Build a Tetris game")
    requests[1].callback(false, "HTTP 503")
    test.equal(context.send_count, 1)
    test.not_nil(view.title_retry_at)
    view:cancel()
    context.send_count = nil
    view.title_retry_at = nil
    view:dispatch_prompt_turn("Try again")
    test.equal(#requests, 2)
    view:cancel()
    requests[2].callback(false, "request cancelled")
    test.equal(context.send_count, nil)
  end)

  test.test("preserves manual titles and queued input while naming the initial prompt", function(context)
    local view, requests = make_view(context, false)
    view:dispatch_prompt_turn("Build a Tetris game")
    view:queue_prompt("Use SDL3 instead")
    view:rename_conversation("My game")
    requests[1].callback(true, nil, "Generated title")
    test.equal(view.conversation.title, "My game")
    test.equal(context.send_count, 1)
    test.equal(#view.prompt_queue, 0)
    test.ok(view.conversation:to_markdown():find("Use SDL3 instead", 1, true))
  end)

  test.test("does not duplicate an in-flight request or overwrite a manual title", function(context)
    local view, requests = make_view(context)
    view:ensure_conversation_title()
    view:ensure_conversation_title()
    test.equal(#requests, 1)
    view:rename_conversation("My title")
    requests[1].callback(true, nil, "Generated title")
    test.equal(view.conversation.title, "My title")
    test.equal(view:ensure_conversation_title(), false)
  end)

  test.test("backs off failed or empty title requests and retries later", function(context)
    local view, requests = make_view(context)
    view:ensure_conversation_title()
    requests[1].callback(false, "HTTP 429")
    test.equal(view:ensure_conversation_title(), false)
    test.equal(#requests, 1)
    view.title_retry_at = 0
    view:ensure_conversation_title()
    test.equal(#requests, 2)
    requests[2].callback(true, nil, "  ")
    test.equal(view:ensure_conversation_title(), false)
    view.title_retry_at = 0
    view:ensure_conversation_title()
    requests[3].callback(true, nil, "Tetris Game")
    test.equal(view.conversation.title, "Tetris Game")
  end)

  test.test("respects disabled titles and waits for pending permissions", function(context)
    local view, requests = make_view(context)
    config.plugins.assistant.generate_conversation_titles = false
    test.equal(view:ensure_conversation_title(), false)
    config.plugins.assistant.generate_conversation_titles = true
    view.pending_approval_request = { id = "permission" }
    test.equal(view:ensure_conversation_title(), false)
    view.pending_approval_request = nil
    view.backend.active = true
    test.equal(view:ensure_conversation_title(), false)
    view.backend.active = false
    test.equal(view:ensure_conversation_title(), true)
    test.equal(#requests, 1)
  end)

  test.test("ignores provider-only context when selecting the first prompt", function(context)
    local view, requests = make_view(context, false)
    view.conversation:add("user", "Runtime context", { meta = { provider_only = true }, autosave = false })
    test.equal(view:ensure_conversation_title(), false)
    view.conversation:add("user", "First real prompt", { autosave = false })
    view.conversation:add("user", "Second real prompt", { autosave = false })
    view:ensure_conversation_title()
    test.equal(requests[1].prompt, "First real prompt")
  end)

  test.test("does not request titles for unsupported backends or apply results after closing", function(context)
    local view, requests = make_view(context)
    local backend = view.backend
    view.backend = Backend()
    test.equal(view:ensure_conversation_title(), false)
    view.backend = backend
    view:ensure_conversation_title()
    view.closed = true
    requests[1].callback(true, nil, "Too late")
    test.equal(view.conversation.title, "Assistant Session")
  end)

  test.test("bounds title prompts at UTF-8 boundaries for every HTTP adapter", function()
    local glyph = "\230\188\162"
    local prompt = string.rep("a", 959) .. glyph .. string.rep("b", 500)
    for _, agent in ipairs({ Ollama(), OpenAI(), Anthropic() }) do
      test.equal(agent:get_title_prompt(prompt), string.rep("a", 959))
      local encoded = require("core.json").encode(agent:build_title_payload(prompt))
      test.equal(encoded:find(string.rep("b", 500), 1, true), nil)
      test.equal(encoded:find("user's language", 1, true) ~= nil, true)
      test.equal(encoded:find("Do not answer or carry out the request", 1, true) ~= nil, true)
    end
  end)

  test.test("accepts structured titles and truncates Unicode by characters", function()
    local agent = Ollama()
    local response
    agent.parse_response = function() return response end
    response = '{"title":"  Fix ABC-123 login issue.  "}'
    test.equal(agent:parse_title_response({}), "Fix ABC-123 login issue")
    local glyph = "\230\188\162"
    response = string.rep(glyph, 100)
    test.equal(agent:parse_title_response({}), string.rep(glyph, 80))
    response = '{"title":null}'
    test.equal(agent:parse_title_response({}), nil)
    response = '{broken json'
    test.equal(agent:parse_title_response({}), nil)
  end)

  for _, provider in ipairs({
    { name = "HTTP", backend = HttpBackend, agent = Ollama,
      result = { choices = { { message = { content = "Recovered title" } } } } },
    { name = "Anthropic", backend = AnthropicBackend, agent = Anthropic,
      result = { content = { { type = "text", text = "Recovered title" } } } }
  }) do
    test.test(provider.name .. " title requests recover from old cancellations but honor new ones", function(context)
      local options
      http.post = function(_, _, _, request) options = request end
      local backend, agent = provider.backend(), provider.agent()
      local conversation = Conversation(agent, context.project)
      local ok_value, error_value, title_value
      local function callback(ok, err, title) ok_value, error_value, title_value = ok, err, title end
      backend:cancel()
      backend:generate_conversation_title(agent, conversation, "Build a game", callback)
      test.equal(backend.cancelled, true)
      test.equal(options.is_cancelled(), false)
      backend:cancel()
      test.equal(options.is_cancelled(), true)
      options.on_done(true, nil, provider.result, { status = 200 })
      test.equal(ok_value, false)
      test.equal(error_value, "request cancelled")
      test.equal(title_value, nil)
      backend:generate_conversation_title(agent, conversation, "Build a game", callback)
      test.equal(options.is_cancelled(), false)
      options.on_done(true, nil, provider.result, { status = 200 })
      test.equal(ok_value, true)
      test.equal(title_value, "Recovered title")
    end)
  end
end)
