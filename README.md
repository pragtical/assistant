# Pragtical Assistant

**Warning: still work in progress.**

Pragtical Assistant brings AI-assisted coding conversations into the editor,
with project context, guarded tools, and local conversation history.

Requires Pragtical 3.15.0 or newer with its bundled Widget library and
project-aware `core.storage`.

## Features

- Markdown conversations and a Markdown-highlighted prompt editor.
- Ollama, llama.cpp server, LM Studio, OpenAI, Anthropic, DeepSeek, Kimi,
  Codex app-server, and ACP agents including GitHub Copilot.
- Streaming responses, Agent, Plan, and Autopilot modes, and inline questions
  and permissions with keyboard and mouse controls.
- Project-local sessions and memories, generated titles, context compaction,
  and access to earlier conversation history after compaction.
- Prompt queueing, sent-prompt history, and file/project-path insertion.
- HTTP web search and page reading; browser automation through MCP servers.

## Tools

Available tools depend on the provider, model, and collaboration mode:

- Files: `read`, `search`, `list`, `file_info`, `write`, `edit`, `apply_patch`
- Process: `exec_command`, `write_stdin`, `exec_status`, `send_eof`,
  `interrupt_exec`, `close_exec`
- Web: `web_fetch`, `web_search`, `web_find`
- Interaction: `conversation_history`, `tool_catalog`, `time`, `update_plan`,
  `request_user_input`

## Conversation Modes

Choose a mode in the conversation toolbar:

- **Agent** implements tasks with the normal tool approval prompts.
- **Plan** explores without changing project files, then proposes a plan.
- **Autopilot** implements tasks without routine approval prompts after you
  explicitly enable it for that conversation. Its confirmation also lists
  the host-managed MCP server configurations being trusted.

Autopilot can run commands, edit or delete files, and use network tools with
your account access. It is not a sandbox. File-tool path checks still apply;
Codex keeps its configured sandbox and may refuse restricted actions. ACP
permissions are approved only when an explicit one-time allow is offered.
New or changed MCP configurations are not trusted automatically. Questions,
authentication, and mandatory human checkpoints still need your input.

Cancel stops the current turn without changing the selected mode or revoking
Autopilot. Your local Pragtical profile remembers consent when you reopen
the same conversation with the same project, agent, and backend. Copying a
session to another project or profile does not transfer that consent.
Select another mode or delete the conversation to forget it. Changing away
during a turn cancels that turn; already-running commands or external effects
cannot be undone.

## Project Context

Conversations include project instructions from `AGENTS.md`, project-local
memories, and current environment information. Saved conversations and memories
are stored under `.pragtical/assistant/sessions/` and
`.pragtical/assistant/memories/` respectively.
Sessions, memories, and their indexes use `core.storage`. **Raw Message Logging**
(`log_raw_messages`) is off by default. Enable it for troubleshooting with
**View Raw Responses**. The per-session JSONL logs can be large and may
contain sensitive prompts, file contents, and tool output.

Back up the entire sessions directory together. Large conversations store
messages in a matching `<id>.history/` directory. The `<id>.lua` file alone
does not contain those messages, and `<id>.pending/` may hold recent changes.

If another view has saved the same conversation, the older view cannot
overwrite it. Preserve any unsaved text before closing that view, then reopen
the conversation. If an interrupted save leaves a `.lua.writing` directory,
first close all editor instances using the project and back up the sessions
directory. Remove only the empty guard directory. If journal metadata is
missing, keep the `.pending` directory intact and restore the matching session
and journal together from a backup.

HTTP conversations pick up edits or removal of `AGENTS.md` as hidden instruction
updates without rewriting earlier messages. Unchanged instructions are not
resent after each request or when resuming a session.

Optional raw and protocol logs help troubleshoot provider issues. These can
contain prompts, paths, and generated code; review them before sharing.

## Configuration

Open Tools > Assistant > Configure Assistant, or run `assistant:configure`.
Agent Settings contains provider-specific model, endpoint, command,
authentication, and reasoning options.

The plugin is configured through `config.plugins.assistant`. Common options:

- `agent`: default provider (`ollama`, `llamacpp`, `lms`, `openai`, `codex`,
  `acp`, `copilot`, `anthropic`, `deepseek`, `deepseek_anthropic`, or `kimi`)
- `agents`: per-agent settings, also configurable with
  `assistant.configure_agent(name, options)`
- `stream`: streaming responses (enabled by default)
- `reasoning_effort`: global reasoning preference; provider options may differ
- `send_max_tokens`, `send_max_tokens_amount`: output limits
- `auto_compact`: conversation checkpoint compaction
- `verbose_tool_calling`, `verbose_activity`: detailed transcript output
- `reasoning_activity_messages`: show reasoning activity when available (off by default).
  This controls display only. Chat providers' `reasoning_content` is saved
  and replayed with the corresponding assistant messages and tool calls.
- `generate_conversation_titles`: automatic conversation titles
- `confirm_writes`, `allow_any_read_path`: tool permissions
- `web_search_url`, `web_search_query_param`, `web_timeout_ms`,
  `web_allow_hosts`: HTTP web settings

Settings can also be configured from user init code:

```lua
local assistant = require "plugins.assistant"

assistant.configure_agent("ollama", {
  base_url = "http://127.0.0.1:11434",
  model = "glm-5.1:cloud",
  keep_alive = "-1"
})

assistant.configure_agent("acp", {
  command = "some-acp-agent",
  transport = "stdio"
})

assistant.configure_agent("kimi", {
  model = "kimi-k3.1-pro",
  api_key_env = "MOONSHOT_API_KEY",
  reasoning_effort = "low"
})
```

Local providers do not receive API keys unless explicitly configured to use
API key authentication. Kimi uses `https://api.moonshot.ai`; set
`MOONSHOT_API_KEY` or enter its key in Agent Settings > Kimi. Kimi memberships
and Kimi Code authentication are separate from this API integration. K3 models
accept Low, High, or Max reasoning effort and cannot disable thinking.

Anthropic uses API version 2026-10-21 and discovers available models and
capabilities from the provider. Model selection shows supported reasoning
choices. Sampling settings such as temperature and top-p are not sent to native
Anthropic requests because that API version no longer accepts them.

Anthropic conversation prompt caching defaults to five minutes. Agent Settings >
Anthropic > Cache Retention offers Off, Short (5 minutes), and Long (1 hour).
One-hour retention has higher cache-write costs. Titles and conversation-summary
requests do not opt into caching. This uses Anthropic's automatic caching without
changing conversation history; actual cache hits depend on the provider's minimum
prefix length and cache lifetime. See [Anthropic prompt caching](https://platform.claude.com/docs/en/build-with-claude/prompt-caching).

Caching is enabled by default only for the official Anthropic Messages endpoint,
not DeepSeek. For another endpoint that explicitly supports automatic Anthropic
caching, configure its Anthropic agent with
`capabilities = { automatic_prompt_caching = true }`. Set `cache_retention` to
`"none"`, `"short"` (default), or `"long"` through configuration or Agent Settings.

DeepSeek Anthropic uses DeepSeek's own model catalog. Flash supports image
inputs; Pro does not. Its None, Low, High, and Max reasoning choices are separate
from native Anthropic's model-specific thinking modes.

## MCP Servers

Open Tools > Assistant > MCP Servers, or run `assistant:mcp-servers`, to add,
edit, enable, test, or remove servers. Local servers use an executable and a
separate argument list, never a shell command. Remote servers use a Streamable
HTTP endpoint. Install a local server's required runtime separately; Assistant
does not download or execute imported packages automatically.

Each server's Add/Edit dialog includes tool inactivity, tool absolute, and
connection/discovery timeouts. Defaults are 120, 600, and 30 seconds respectively;
the initial compatibility probe is capped at five seconds. Progress can extend
the inactivity timeout but never the absolute limit. Servers that do not report
progress must complete within the inactivity timeout. Increase these limits for
slow tools; calls are never automatically replayed after a timeout.

The corresponding JSON server settings are `timeout`, `max_timeout`,
`connection_timeout` (all in seconds), and `reset_timeout_on_progress` (default
`true`). These control MCP requests, independently of timeout arguments accepted
by individual tools. Existing `timeout` settings remain the tool inactivity limit.
Commands are resolved using the editor's PATH, which may differ from a login
terminal when Pragtical is launched from the desktop. Use an absolute executable
path for servers installed outside that PATH.

Managed user definitions use Pragtical's `core.storage` (`assistant` namespace,
`mcp` key). Project definitions use the same API with project storage and key
`mcp.lua`, producing `.pragtical/assistant/mcp.lua`. The manager offers a scope
selector. Lua settings can also supply `config.plugins.assistant.mcp.servers`.
Conflicting names are reported instead of silently replacing user definitions.
Disable all host-managed MCP tools with `config.plugins.assistant.mcp.enabled`.

Credentials use `env_from_env` or `headers_from_env` mappings from variable/header
names to environment variable names. For Authorization, the environment variable
must contain the complete header value, including `Bearer` when required.
Literal credentials are not accepted in imported JSON. OAuth sign-in is not
implemented yet; use an environment-backed credential for protected endpoints.

HTTP and Anthropic agents automatically discover MCP tools after server trust,
before sending the first model request. Servers default to deferred exposure:
the model receives their names, tool counts, and short descriptions of what they
offer, then uses `tool_search` to load the relevant full schemas. Summaries use
your Server Description, server instructions, or examples from the tool catalog.
Resources, templates, and
prompts remain available through the MCP discovery tools.

Choose Direct in the server's Tool Exposure field (or set `exposure = "direct"`)
to advertise all its tool schemas immediately. The standard `tool_search(query, limit?)` tool finds
capabilities across names, descriptions, schema fields, and server descriptions,
then loads matching schemas for direct calls. It works through ordinary tool
calling, without model-native search support. Loaded tools are restored when a
conversation resumes. Disable a server to prevent automatic connection and
model tool use.
Direct tools use names such as `mcp__docs__search`; the `mcp_call_tool` dispatcher
remains available for explicit discovery workflows. Choose Allow
for a single call, or Allow for session to approve all operations on that call's MCP
server for the open conversation. This includes writes and code execution;
other servers remain unapproved. Session grants are not saved and expire when
the conversation closes or the server configuration changes. Each conversation
must separately trust a server before it starts or connects. Local processes
run with the editor user's access, not a sandbox.
Closing the conversation closes its server connections and processes.

The client supports modern 2026-07-28 MCP and initialization-based servers,
over stdio or Streamable HTTP. Deprecated HTTP+SSE endpoints are not supported.
Codex and ACP/Copilot continue to use their providers' native MCP configuration;
Assistant does not duplicate or modify those provider-managed servers.

## Web Access

Built-in `web_search`, `web_fetch`, and `web_find` are disabled by default.
Enable Web Search Tools in Assistant settings, or set
`config.plugins.assistant.web_search_tools = true`, to expose them to agents.
They use HTTP and require no browser runtime. Configure Web Search URL for a
search page or JSON endpoint. This toggle does not affect MCP tools.
For browser automation, rendered pages, or interactive verification, register
a browser-capable MCP server through Tools > Assistant > MCP Servers.

## Prompt Queue And Titles

Prompts submitted during a running turn wait in a FIFO queue. The queue panel
offers pause/resume, restore-to-editor, and remove controls. Restoring a prompt
never overwrites a nonempty draft and pauses remaining queued work.

HTTP and Anthropic deliver queued prompts after the current tool batch.
Codex uses native turn steering when available; rejected input stays queued.
ACP and CLI deliver queued prompts after the current turn. Running tools and
pending approvals are not interrupted.

Stopping a turn or receiving an error preserves queued prompts and pauses
automatic sending. Restored editor sessions also keep pending prompts paused.
Resume the queue explicitly when ready.

Supported HTTP providers generate a title from the initial prompt before
starting the main task. A failed title request does not prevent the task from
starting. Missing titles also retry when idle, including after interruption,
failure, or reopening. Manual titles are never replaced; native provider title
handling remains provider-owned.

## Context Compaction

Compaction summarizes older context while retaining recent requests. Original
history remains visible and saved; tool-capable agents can use
`conversation_history` to retrieve earlier messages after compaction. This does
not grant access to other conversations, private provider context, or raw logs.
Failed local compaction leaves the active context unchanged.
If the provider rejects a checkpoint prompt as too large, the assistant
summarizes smaller sections and combines them into one checkpoint. Original
history is unchanged. Failed automatic compaction stops the pending turn
instead of sending the same uncompacted context.

Automatic local compaction defaults to 85% of a known context window, controlled
by `auto_compact_threshold`. For a 1,000,000-token window, that is approximately
850,000 tokens used, subject to the minimum new-message setting.
HTTP and Anthropic workflows also check before the next model continuation
after a completed tool batch. They pause, checkpoint, and resume the same task
without another user prompt. Running tools, approvals, questions, and streamed
responses are not interrupted. Usage is provider-reported, so the threshold is
checked at safe boundaries rather than enforced at an exact token count.

If a model request is rejected for size/context overflow before generation,
automatic compaction can recover it once at that step without rerunning tools.
Disabling `auto_compact` disables this recovery as well. Codex and ACP native
compaction remain provider-managed.

When usage is reported but the window is unknown,
`auto_compact_max_input_tokens` is the fallback trigger (default 200,000), subject
to `auto_compact_min_input_tokens`. These token settings do not override a known
window's threshold. Set the maximum to 0 to disable the unknown-window trigger.
Without reported usage, compaction remains manual.

## Provider Sessions And Settings

Agent Session Settings exposes the provider's model, reasoning, mode, and other
supported settings. New Codex conversations use Codex's configured reasoning
default unless an explicit Codex override is set in the plugin.

Provider Sessions lists remote history and restores conversations. Deletion
requires confirmation and provider support; the open provider session cannot be
deleted. Codex also supports archive/unarchive. Permanent Codex deletion includes
descendant threads. Provider deletion does not remove local conversation files,
and deleting a local conversation does not delete provider history.

Provider Queue manages Codex's experimental server queue: add, edit, reorder,
delete, and start. Codex may start queued work automatically when idle. Local
queuing remains available if server queuing is unsupported. Account Limits shows
Codex's reported usage windows.

ACP Agent Commands lists advertised slash commands; Tab completes a prefix
without sending it. This picker is not currently available for Codex.

Provider questions, forms, and permissions appear inline. Forms are for
non-sensitive information only; use external authentication pages for
credentials. External URLs require consent before opening the system browser.
ACP file writes and terminal creation require approval; cancellation stops
managed terminal processes. Unsupported optional features report clear errors.

Provider errors preserve conversation history. Inspect file changes and tool
results before retrying an interrupted operation.

## Commands And Keymaps

Commands are available through Pragtical's command palette. Many also appear in
Tools > Assistant. Provider-specific commands depend on the active backend and
its capabilities.

### Main Commands

- `assistant:configure`
- `assistant:mcp-servers`
- `assistant:new-conversation`
- `assistant:select-agent-new-conversation`
- `assistant:list-conversations`
- `assistant:list-models`
- `assistant:resume-conversation`
- `assistant:delete-conversation`
- `assistant:add-memory`
- `assistant:list-memories`
- `assistant:delete-memory`

### Conversation Commands

- `assistant-conversation:send`
- `assistant-conversation:cancel`
- `assistant-conversation:save`
- `assistant-conversation:rename`
- `assistant-conversation:select-model`
- `assistant-conversation:configure-agent`
- `assistant-conversation:insert-file`
- `assistant-conversation:insert-project-file`
- `assistant-conversation:clear-prompt`
- `assistant-conversation:cycle-mode`
- `assistant-conversation:compact`
- `assistant-conversation:previous-prompt`
- `assistant-conversation:next-prompt`
- `assistant-conversation:edit-queued-prompt`
- `assistant-conversation:toggle-prompt-queue`
- `assistant-conversation:remove-queued-prompt`
- `assistant-conversation:view-raw-responses`
- `assistant-conversation:view-raw-markdown`
- `assistant-conversation:view-rendered-markdown`
- `assistant-conversation:respond-to-request`

### Provider Commands

- `assistant-conversation:session-settings`: provider session configuration
- `assistant-conversation:agent-commands`: advertised ACP slash commands
- `assistant-conversation:complete-agent-command`: complete a slash prefix
- `assistant-conversation:provider-sessions`: remote history and deletion
- `assistant-conversation:provider-queue`: experimental Codex server queue
- `assistant-conversation:account-limits`: Codex usage windows

### List Commands

These commands apply while the corresponding list is active:

- `assistant-conversations:open`, `assistant-conversations:refresh`
- `assistant-conversations:delete`, `assistant-conversations:delete-all`
- `assistant-memories:open`, `assistant-memories:refresh`
- `assistant-memories:add`, `assistant-memories:delete`,
  `assistant-memories:delete-all`

### Default Keymaps

- `ctrl+alt+a`: new conversation
- `ctrl+shift+alt+a`: choose an agent for a new conversation
- `ctrl+enter` / `ctrl+return`: send prompt or submit the focused request
- `ctrl+m`: select model
- `ctrl+alt+u`: insert a file or directory path
- `ctrl+shift+u`: insert a project file path
- `ctrl+up` / `ctrl+down`: browse sent prompts, returning to the draft at the end
- `ctrl+alt+up`: restore the latest queued prompt for editing
- `ctrl+backspace`: clear prompt
- `tab`: complete an advertised agent command or advance through request inputs
- `shift+tab`: previous request input, or cycle collaboration mode
- `escape`: dismiss a focused request, or cancel the active turn
- `ctrl+alt+enter` / `ctrl+alt+return`: respond to a pending request

The prompt toolbar also provides file and project-file pickers. Inserted paths
are project-relative when possible; directories include a trailing separator.

## Development

See [AGENTS.md](AGENTS.md) for the source layout, backend implementation
constraints, and testing instructions.
