# AGENTS.md

Guidance for coding agents working on the Pragtical Assistant plugin.

## Local Knowledge

Read `LOCAL_AGENT.md` when present for machine-specific setup, local testing
permissions, and observations. This file and the `local-tests/` directory are
local working material: do not stage or commit them. Keep them excluded through
`.git/info/exclude` rather than adding machine-specific notes to tracked files.

## Project Overview

This repository contains a Pragtical plugin for AI-assisted coding
conversations. The plugin integrates AI providers into the editor, renders
conversation history with `core.markdownview`, edits prompts through a
Markdown-highlighted `core.docview`, uses the Widget library for interface
controls, and communicates with providers through pluggable communication
backends.

Current provider support includes HTTP chat providers such as Ollama,
llama.cpp server, LM Studio, Kimi, and OpenAI, Codex through its persistent
app-server JSONL interface, generic ACP agents, and GitHub Copilot through its
ACP interface. Treat HTTP/OpenAI-compatible agents and ACP/app-server agents as
different adapter families.

## Important Files

- `init.lua` wires plugin configuration, commands, keymaps, agents, and
  backend registration.
- `agent.lua` defines the shared agent/provider interface.
- `backend/init.lua` defines the communication backend base.
- `backend/http.lua` is the HTTP transport backend.
- `backend/appserver.lua` is the persistent Codex app-server backend.
- `backend/cli.lua` is the one-shot process backend kept for CLI-style agents.
- `conversation.lua` stores ordered messages, project instructions, memories,
  and project-local session persistence.
- `promptview.lua` defines the Widget-based assistant view with a top
  transcript `MarkdownView` and bottom prompt `DocView`.
- `tools.lua` is the tool facade and registration entrypoint.
- `tool/` contains individual tool implementations and the shared tool
  abstraction in `tool/init.lua`.
- `tool_router.lua` selects tools for collaboration modes and routes tool
  permission checks.
- `agent/ollama.lua`, `agent/llamacpp.lua`, `agent/lms.lua`,
  `agent/openai.lua`, `agent/kimi.lua`, `agent/codex.lua`, `agent/acp.lua`, and
  `agent/copilot.lua` define provider defaults.
- `tests/` contains Pragtical tests run with `pragtical test tests`.
- `live_tests/` contains manual/live provider conversation checks. These may
  write raw request/response artifacts and should not be treated as sanitized
  fixtures.

## Pragtical Integration

The minimum supported editor is Pragtical 3.15.0 with its bundled Widget
library and project-aware `core.storage` API. Do not add feature checks or
fallback persistence. Bump the manifest minimum only when explicitly requested.
Use native floating views and the global menu without older-editor
fallbacks. Keep `core.request_update` optional
and use existing redraw behavior when it is unavailable. Do not make later
editor APIs mandatory without updating the minimum and verifying tagged APIs.

Use Pragtical APIs instead of ad hoc UI or networking:

- Use `core.http.request` and `core.http.sse` for HTTP calls.
- Use `require "core.json"` for API JSON and saved session files.
- Use `core.markdownview` for transcript rendering.
- Use `core.docview` with a memory-backed `.md` document for prompt editing.
- Use the Widget library for labels, buttons, dialogs, and other interface
  controls. For reference or local development, clone
  `https://github.com/pragtical/widget`.
- Widget-based views already extend `core.view`; prefer `Widget:extend()` for
  interface-heavy views.
- When embedding non-widget views such as `MarkdownView` or `DocView`, assign
  their rectangles and forward draw/update/input explicitly.
- Use `core.command`, `core.keymap`, and `core.config` following existing plugin
  patterns.
- Use `core.add_thread` or `core.add_background_thread` for asynchronous work.

For upstream Pragtical examples, clone
`https://github.com/pragtical/pragtical` and inspect
`data/plugins/settings.lua` and `data/plugins/projectsearch.lua` in that
checkout. For SCM and LSP integration patterns, clone
`https://github.com/pragtical/scm` and inspect `ui/`, and clone
`https://github.com/pragtical/lsp` and inspect `ui/`.

## Context And Persistence

Every new conversation must begin with a system prompt that instructs the model
to act as a coding assistant for the current project.

The assistant should read the current project root `AGENTS.md` when present and
include it in the conversation context. Assistant memories are project-local and
stored in:

```text
.pragtical/assistant/memories/
```

Conversation sessions are project-local serialized Lua data stored in:

```text
.pragtical/assistant/sessions/
```

Runtime environment context is sent as a separate provider-only context message
and should remain separate from the main system role message.

Keep the generated base system prompt stable. AGENTS.md is separate user-role
context; append explicit replacement/removal notices when it changes. Append
plugin guidance changes as developer messages where supported, otherwise as
contextual user messages. Persist last-sent instruction state, hide updates from
the transcript, and never treat them as user tasks or approval grants. At a
checkpoint retain the latest instruction message per source within its fixed
cutoff; later updates must not replace those retained messages. Legacy generated
prompts may be migrated once only when their saved fragment hashes still match.

Do not persist secrets or transient HTTP/process handles in saved sessions.
Automatic persistence during active turns uses `Conversation:save_delta()`.
`session_journal.lua` writes numbered segments under
`.pragtical/assistant/sessions/<id>.pending/data/`. Each contains only newly
appended messages and edits; call `conversation:touch(entry)` after modifying
a saved message in place. Publish the next alternating metadata head only
after its segment succeeds. Metadata-only saves need no segment. Replay only
complete revisions matching the base generation. Never rewrite prior segments
or persist runtime journal bookkeeping in messages.

Full `Conversation:save()` consolidates on explicit and workspace saves. The
next delta also consolidates after 512 segments or 32 MiB of segment data,
or if the saved message order is invalidated. Save once per completed tool
batch, including any delivered queued input. Do not reintroduce full session
saves on each tool call/result or duplicate backend save-after-done calls.

`session_history.lua` keeps small bases inline and stores large bases as a
version 2 manifest plus immutable segments in `<id>.history/`. Bound segment
structure as well as message count to stay below core.storage's literal limit.
Publish new segments before the manifest and prune superseded files only
after success. Restore history before replaying the journal, and never
replace a missing segment with an empty history. Index rebuilds use the
manifest count and journal metadata without reading history segments.

All session writers and deletion share the per-session `.lua.writing` directory
guard. Compare the loaded `.lua.version` counter under that guard and reserve
the next value before writing either a segment or a full session. This counter
tracks write attempts, not committed journal revisions. Do not reset it during
consolidation. Never open the base alone if journal segments lack valid metadata.

Rendered transcript updates must stay incremental for appended messages,
streaming commits, and finalized activity; avoid `Conversation:to_markdown()` or
full MarkdownView reparses on normal activity/tool events. Provider payload
construction must avoid scanning every byte of clean large strings repeatedly:
keep `sanitize_text` fast paths, sanitize provider payloads once per request,
and encode JSON strings without pattern scans when escaping is unnecessary.
Raw provider logs and live-test artifacts may contain prompts, paths, provider
payloads, and generated code; treat them as local debug artifacts unless they
have been reviewed and sanitized. Provider-specific authentication belongs in
`config.plugins.assistant.agents.<name>` or `assistant.configure_agent(name,
options)`. Do not send API keys to local providers like Ollama unless that
agent configuration explicitly opts into API key authentication.

## Backend Model

Agents and communication backends are separate layers. Agents define provider
defaults and request/response behavior. Backends define how communication
happens.

`backend/init.lua` is the shared communication backend base, similar in spirit
to `backend/init.lua` from a `https://github.com/pragtical/scm` clone.
`backend/http.lua` handles URL-based providers.
`backend/appserver.lua` starts `codex app-server` as a persistent JSONL
JSON-RPC process, initializes the client, starts or resumes Codex threads,
starts turns, streams `item/agentMessage/delta`, and persists Codex thread ids
on conversations. `backend/acp.lua` manages ACP transports, sessions, model and
mode config, permission requests, tool activity, and client-side file/terminal
requests. `backend/cli.lua` starts one-shot subprocesses for agents that
explicitly provide a command builder. Process/stdin backends should follow
`server.lua` from a `https://github.com/pragtical/lsp` clone and the upstream
Pragtical `docs/api/process.lua` reference from a
`https://github.com/pragtical/pragtical` clone, especially for partial writes,
framed reads, stderr draining, cancellation, and process cleanup.

### Provider Implementation Constraints

Native Anthropic Messages requests use API version 2026-10-21. Omit temperature,
top_p, and top_k from conversation, title, and compaction requests. Conversation
requests use top-level automatic prompt caching with `cache_retention` set to
`none`, `short`, or `long` (`short` by default). Gate it to the official Messages
endpoint unless the agent enables `capabilities.automatic_prompt_caching`.
Never inherit these controls in DeepSeek, title, or compaction requests. Keep caching out of
saved content blocks and preserve cumulative cache-read/write usage counters.
Discover models through /v1/models with bounded pagination and use advertised
thinking, effort, image-input, and token-limit capabilities. `agent/anthropic_models.lua`
owns capability selection and conservative offline defaults; do not replace
server capabilities with guesses from a model name.

Some models cannot disable thinking, and Sonnet 5.5 uses between_tools instead
of disabled. Auxiliary requests must use a supported mode and sufficient output
headroom without mutating conversation reasoning. Preserve signed/omitted and
redacted thinking, citations, server-tool blocks, and initial streamed content.
Keep server-side tools separate from client tool execution. Resume pause_turn
with the original content and respect cancellation. Usage counters are
cumulative, not additive between message_start and message_delta.

DeepSeek's Anthropic adapter uses the separate /models endpoint at the API root,
not /anthropic/v1/models. Normalize documented effort aliases to low/high/max,
disable thinking explicitly for titles and compaction, and enable vision only
for models advertising it. DeepSeek's final message_delta usage is authoritative.
Consult the official references when changing these rules:
https://platform.claude.com/docs/en/api/migration-2026-10-21
https://platform.claude.com/docs/en/api/models/list
https://api-docs.deepseek.com/api/create-message/

Codex app-server must use one persistent JSONL reader for replies, idle updates,
approvals, and background turns. Session/RPC orchestration lives in
`backend/appserver_session.lua`. Unsupported client requests must receive an
explicit response rather than leaving the provider waiting indefinitely.
Compaction must resume the thread when necessary and wait for completion or
failure, not merely the immediate RPC acknowledgement. Keep structured plan
snapshots separate from assistant text.

Read Codex's effective thread model and reasoning during preparation. The model
catalog describes supported choices; its recommended defaults do not replace
the user's configured Codex defaults. Apply explicit plugin overrides, but do
not let inherited global reasoning or collaboration presets override the
effective thread setting. Older settings servers may retain local selections
for subsequent turns when `thread/settings/update` is unavailable.

Supply plugin memories and custom system instructions as Codex developer
context, without replacing Codex's own prompt or duplicating its AGENTS.md
loading. Preserve structured approval decisions, their exact scope, and proposed
rules. Reject stale callbacks after resolution, turn completion, or disconnect.
Mandatory human-command checkpoints must offer only one-time decisions.

ACP restoration uses `session/load` only when supported. Replayed history must
not become a new answer; missing or unsupported sessions instead receive the
prior transcript as context. Client-side terminals retain bounded output and
their actual exit status. Killing a command keeps its terminal available until
release; cancellation and shutdown stop managed terminal processes.

Process-backend `close()` is permanent and idempotent: reject later requests,
detach event callbacks, stop owned processes/transports, and invalidate pending
startup/read/write work. Keep `cancel()` reusable for a later turn. Stopped TCP
transports must not reconnect when read or polled again. Embedded conversation
documents need explicit `Doc:on_close()` calls because they are not in
`core.docs`; otherwise document-tracking plugins can retain the whole view.

Title requests should disable thinking through provider-specific controls where
supported, without changing conversation or compaction reasoning settings.
Models requiring reasoning need compatible lower-effort settings and additional
output headroom. Custom OpenAI aliases can specify
`model_metadata.title_reasoning_effort`. Kimi K3 models preserve reasoning
history and cannot disable thinking, so titles use Low effort with output
headroom; K2.6 titles disable thinking. Omit sampling parameters fixed by Kimi.

## Conversation Workflow Invariants

Tool results are output data, not workflow instructions. Implementation-mode
guidance should encourage completing edits and verification without forcing
another provider request after every answer.

Execute each explicit tool call through normal permission and cancellation
checks. Do not suppress calls or reuse their results based on matching names
and arguments, and do not cap model/tool continuation rounds. Polling, retries,
and changing external state require fresh results. Provider prompt caching is
separate from tool execution and must remain intact.

Never compact completed tool results, omit historical tool arguments, or replace
tool exchanges with file snapshots or summaries. Preserve their provider-facing
payloads across later turns to avoid needless prompt-cache invalidation. UI
activity previews and per-call output limits are separate from provider-history
rewrites. Conversation checkpoint compaction remains a separate operation.
Plan updates stay in chronological tool history; assistant_plan is UI state,
not a mutable system message. Capture unfinished plans once in the checkpoint
when compacting, never regenerate an early plan message on each request.

HTTP and Anthropic queued prompts are delivered in order between tool batches,
followed by a provider-only continuation instruction. Do not interrupt running
tools or approvals. Native Codex steering retains queued input until server
acknowledgement; reserved input cannot be edited or removed while pending.
Queue delivery must wait for pending questions, permissions, and backend work.

Local compaction includes tool results even when hidden in the transcript and
summarizes the previous checkpoint plus new context. Retain up to three recent
user requests verbatim within a 12 KB budget, always keeping the latest intact.
Size/context rejections during checkpoint creation use temporary section
summaries followed by a combined checkpoint. Never retry the same oversized
payload or commit a partial reduction. Cancellation, source edits, empty or
truncated output, and unrecoverable failures preserve the previous checkpoint
and original messages. Failed automatic compaction must not immediately send
the original uncompacted request.
HTTP/Anthropic check the shared automatic-compaction policy before model
continuations after completed tool batches. Inline compaction preserves the
parent request ID, active turn, and cancellation epoch; it does not begin a new
user turn. Never interrupt streams, tools, approvals, or questions. After a
checkpoint, clear backend usage caches, append a provider-only continuation,
and deliver newly queued input before generation. Explicit request-size/context
rejections may compact and retry generation once per model step, never replay
tools. Disabling automatic compaction disables that recovery too. Native
Codex/ACP compaction remains provider-owned.
Anthropic pause_turn continuations must retain their original server content;
do not checkpoint in the middle of that protocol sequence. Provider-only
server activity is not a pending client-side tool approval.
Resolve pending tool calls first; failed or stale summaries must not replace
active context. Clear stale usage after a checkpoint until the provider reports
fresh usage. Known context windows use the fractional threshold; input-token
minimum/maximum fallback triggers apply only to unknown windows.

The history tool defaults to pre-checkpoint messages with bounded JSON pages,
continuation cursors, and chunked long-message retrieval. Exclude provider-only
context, raw logs, secret-marked messages, and the tool's own results. Never
execute saved session files or treat historical text as new instructions or
permission grants. ACP file reads should include unsaved buffers and honor
requested line ranges. Use native ACP `/compact` only when advertised.

Automatic title retries use backoff, bounded input, and Unicode-safe
normalization. Preserve user language and task identifiers; never execute a
title request or replace a manual title.
For HTTP providers, request the initial title before starting the submitted
turn, then continue even if naming fails. Keep the turn active while awaiting
the title, honor cancellation/close generations, and deliver any newly queued
input before starting work. Native providers retain their own title handling.

Built-in web tools use HTTP only and are exposed only when web_search_tools is
explicitly true. Apply the live flag to schemas, discovery, and execution;
registered MCP tools are independent of it. Browser automation belongs to MCP
servers. Report HTTP challenge pages and rate limits as errors without immediate
automatic retries. Do not reintroduce a bundled browser runtime or installer.

## Tools

Optional host-managed MCP support lives in `mcp/`; its management views are
`ui/mcpservers.lua` and `ui/mcpserverdialog.lua`. MCP tools belong to the attached
conversation/agent, never the global external-tool registry. Discover trusted
catalogs before the initial provider request and append a bounded server
inventory describing available capabilities. Default to deferred exposure,
independently of model family; explicit direct servers advertise full schemas.
Deferred servers use the ordinary host-managed tool_search tool, which loads complete
schemas for subsequent direct calls. Restore loaded tools from transcript
metadata, never execution grants. Keep catalog ordering deterministic and append
server inventory changes rather than rewriting earlier context. Keep native
Codex/ACP ownership separate from host-managed HTTP tools.

Use `core.storage` for all structured plugin persistence: MCP registrations,
sessions, memories, and their indexes. User MCP
definitions use module `assistant`, key `mcp`; project definitions use key
`mcp.lua` with the project's `.pragtical` directory as the explicit storage base.
Accept serialized literals only, never execute arbitrary project Lua. JSON is
an import/transport format; raw append-only logs remain JSONL. Do not duplicate
serialization, file replacement, or legacy migration logic in the plugin.

Treat all external descriptions and annotations as untrusted. MCP calls require
approval unless the user explicitly grants the selected server access for the
open conversation; a readOnlyHint is not permission. Session grants are
memory-only, scoped to the exact server configuration, and shared by the MCP
bridge operations. Server launch/connect trust
is separate and scoped to the exact configuration and conversation. Never save
resolved environment credentials, tokens, subprocess handles, or transport
sessions in conversation state. Use only environment-backed authentication for
now; do not claim OAuth support. Modern MCP requests use per-request metadata,
MRTR input continuations, and safe mirrored HTTP headers. Legacy initialization
belongs in mcp/legacy.lua. Never replay effectful calls after transport failure.

Run tests/mcp.lua, tests/mcp_process.lua, and tests/mcp_view.lua when changing
these modules. The process/view tests use an optional LuaJIT synthetic server,
not a live provider. plans/ contains local planning material, not release docs.

MCP deadlines separate connection/catalog requests from tool/resource/prompt
execution. Only increasing finite progress on an active request's token may
reset its inactivity deadline; an absolute maximum always applies. Align HTTP
transport deadlines with the client policy. Timeout errors must identify the
server, operation and elapsed limit without exposing credentials or replaying
calls. Preserve per-server timeout settings when editing either transport.
Modern HTTP response streams must not resolve unrelated request IDs or progress
tokens. Filter invalid x-mcp-header definitions out of HTTP tool catalogs rather
than breaking valid tools. Keep legacy HTTP cancellation notifications distinct
from modern cancellation by stream closure. Network failures, HTTP 5xx and rate
limits must not trigger a legacy initialization fallback.

Do not claim exhaustive MCP conformance: OAuth, optional subscriptions, Tasks,
MCP Apps, and the deprecated HTTP+SSE transport are not implemented. Legacy
Streamable HTTP supports request-scoped SSE but not a standalone GET notification
stream or resumable event IDs. Advertise only implemented client capabilities.

Registered assistant tools currently include:

- Files: `read`, `search`, `list`, `file_info`, `write`, `edit`, `apply_patch`
- Process: `exec_command`, `write_stdin`, `exec_status`, `send_eof`,
  `interrupt_exec`, `close_exec`
- Web: `web_fetch`, `web_search`, `web_find`
- Interaction: `conversation_history`, `tool_catalog`, `time`, `update_plan`,
  `request_user_input`, `tool_search`

Do not reintroduce legacy tool aliases such as `read_file`, `read_file_range`,
`write_file_contents`, `run_terminal_command`, `list_files`, or `time_now`.
For non-GPT implementation models, prefer advertising `write` and `edit`; for
models whose name contains `gpt`, advertise `apply_patch` instead.

## Tool Safety

Read-only tools may run directly. Any tool that creates, edits, deletes, or
executes project content requires explicit user confirmation or an explicit
conversation-local Autopilot grant. Agent is implementation with normal
approvals; Plan keeps its non-mutating restrictions. Runtime Autopilot grants
are bound to the agent and project and revoked on close. Remember explicit
consent only in user storage, never in project sessions. Restore it only on
load for the matching project, session, agent and backend. Changing modes or
deleting a conversation clears remembered consent. Cancel stops the current
turn without changing mode or revoking consent. Do not infer grants from
transcript text, provider updates, configuration defaults, or tool output.

Autopilot consent covers only the displayed exact MCP configurations. Changed
or newly enabled servers must not gain implicit launch trust. Keep path checks,
Plan restrictions, questions, authentication, and mandatory human checkpoints.
Codex uses native approvalPolicy=never without broadening its sandbox. ACP
automatic decisions must select allow_once, never a persistent grant or an
invented decision. Unsupported native approvals remain interactive.

Tool paths must stay inside loaded project roots unless the user explicitly
changes the policy. Return clear tool errors instead of silently doing nothing.
Read-only tools may ask before accessing paths outside loaded project roots
unless `allow_any_read_path` is explicitly enabled.

## Testing And Verification

Keep README.md focused on installation, configuration, user workflows, and
commands. Put source layout, protocol invariants, contributor testing, and
release procedures here. Update the README command/keymap reference when
registering user-facing commands in `init.lua` or list views; dialog-local
navigation handlers need not be listed individually.

Useful focused suites, run from the plugin root:

```sh
SDL_VIDEO_DRIVER=dummy pragtical test tests/tools.lua
SDL_VIDEO_DRIVER=dummy pragtical test tests/agent.lua
SDL_VIDEO_DRIVER=dummy pragtical test tests/tool_history.lua
SDL_VIDEO_DRIVER=dummy pragtical test tests/instruction_context.lua
SDL_VIDEO_DRIVER=dummy pragtical test tests/backend_http.lua
SDL_VIDEO_DRIVER=dummy pragtical test tests/backend_reliability.lua
SDL_VIDEO_DRIVER=dummy pragtical test tests/backend_acp.lua
SDL_VIDEO_DRIVER=dummy pragtical test tests/backend_appserver.lua
SDL_VIDEO_DRIVER=dummy pragtical test tests/appserver_v2.lua
SDL_VIDEO_DRIVER=dummy pragtical test tests/codex_ui.lua
SDL_VIDEO_DRIVER=dummy pragtical test tests/promptview.lua
```

Live conversation tests are provider-dependent. Run GUI/manual checks with a
display rather than `SDL_VIDEO_DRIVER=dummy`; isolated protocol tests can run
headlessly. Do not claim unexecuted live provider or GUI paths were verified.

Before finishing behavior changes:

- Run a Lua syntax/load check for edited files where possible.
- Run `pragtical test tests` from this plugin root when tests are added.
- Use `SDL_VIDEO_DRIVER=dummy pragtical test tests` in headless environments.
- Manually verify that a conversation view opens, the transcript renders
  markdown, the prompt editor highlights Markdown syntax, prompt submission
  appends user text, provider output streams into the transcript, session
  save/resume works, and cancellation stops pending requests.

Keep edits scoped and preserve Lua annotations when changing public plugin
interfaces.

## Rules When Performing a GIT Commit

- When creating commits, follow standard Git message lengths: keep the subject
  short, preferably 50 characters or less, and wrap body lines at 72 characters.
  For multi-line commit messages, write the message to a temporary file and use
  `git commit -F <file>` instead of repeated `-m` arguments, so wrapping can be
  checked before committing.
