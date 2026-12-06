# CC hook input fixtures

Pinned input contracts for the plugin's Stop / SessionEnd / SessionStart hook rewrite
(#159). Every hook test in this directory's siblings asserts against these files, so
they must track what Claude Code actually sends — not what a hook wishes it sent.

- **Capture date:** 2026-07-17
- **Claude Code version:** 2.1.193 (`claude --version` on the capture box, Windows 11)
- **Transcript-line schema observed at:** CC 2.1.161–2.1.193 session transcripts under
  `~/.claude/projects/<sanitized-cwd>/*.jsonl`

## The contract in one line

Claude Code sends hooks a **small JSON metadata object on stdin** — NOT the transcript.
The transcript is a JSONL file at the metadata's `transcript_path`. (The pre-#159
`stop.sh` did `TRANSCRIPT=$(cat)` and therefore never captured anything.)

## Files and provenance

| File | Provenance |
| --- | --- |
| `stop-stdin.json` | **Reconstructed** from the official hooks docs (code.claude.com/docs/en/hooks, Stop input example + field table, fetched 2026-07-17) cross-checked against the fields the dev-box v2 hook (`~/.claude/scripts/mem0-hook-stop.sh`) consumes live. No verbatim stdin capture existed on this box (`~/.um/hook.log` records outcomes only). |
| `session-end-stdin.json` | **Reconstructed** from the official hooks docs SessionEnd example (same fetch). Field set kept exactly as documented. |
| `transcript-sample.jsonl` | **Structurally verbatim, content scrubbed.** Each line mirrors a real line shape found in real transcripts on this box (main-session `*.jsonl` plus a `subagents/agent-*.jsonl` for the sidechain shape); key names, types, and nesting are preserved exactly; prose, IDs, paths, and usage numbers were replaced with innocuous equivalents. |
| `rollout-sample.jsonl` | **Codex CLI rollout, structurally verbatim, content scrubbed** (2026-09-07, codex-cli 0.153.4). Each line mirrors a real record shape from a native `codex exec` rollout on this box: `session_meta`, a developer-role `response_item/message` (hook context), the user-role first-turn injection (three blocks: `<recommended_plugins>`, `# AGENTS.md instructions for …`, `<environment_context>`), user/assistant messages with `input_text`/`output_text` blocks, `reasoning`, `function_call(_output)`, `event_msg` (`task_started`, `agent_message`, `task_complete`), `turn_context`. Eligible lines: 4, 7, 10, 12 (line 12 mixes a `<system-reminder>` block with real text). Exercised by stop.test.sh S29/S30. |
| `agy-transcript-sample.jsonl` | **Antigravity CLI transcript, written by hand to the measured shapes** (2026-11-09, agy 1.5.3, Windows 11; a real `transcript_full.jsonl` was the shape reference only, and no line of it is copied). Record keys: `step_index`, `source`, `type`, `status`, `created_at`, `content`, plus `thinking`, `tool_calls` and token counts on model records. Lines: 1 user turn with all three wrapper blocks; 2–3 injected system messages; 4 a reply that also has `tool_calls`; 5 a tool-only planner step; 6 a tool result (`GENERIC`); 7 a reply after tools; 8 a user turn invoking a skill, whose `<SKILL>` block inside `<ADDITIONAL_METADATA>` holds a `</USER_REQUEST>` line; 9 a planner record with empty content; 10 a user turn with a typed `</USER_REQUEST>` line; 11 a record whose `content` is not a string; 12 a reply whose `status` is not `DONE`. Eligible lines: 1, 4, 7, 8, 10, 12. Exercised by stop.test.sh S32–S34 and agy-hooks.test.sh. |
| `agy-session-start-stdin.json`, `agy-stop-stdin.json` | **Antigravity hook input, written by hand to the measured field set** (same run): `conversationId`, `workspacePaths`, `transcriptPath`, `lastUserInput` (SessionStart only). Other fields Antigravity may send are not pinned here because nothing reads them. The entry scripts `agy-session-start.sh` and `agy-stop.sh` translate these into the Claude-shaped input above; the tests rewrite the two path fields to temp folders. |
| `copilot-events-sample.jsonl` | **GitHub Copilot `events.jsonl`, written by hand to the measured shapes** (2026-12-02, Copilot CLI 1.0.83 and VS Code 1.145.2, Windows 11; the probe's saved sessions and the CLI's `schemas/session-events.schema.json` were the shape reference only, and no line of them is copied). Record keys: `type` (dotted), `data`, `id`, `timestamp`, `parentId`. Lines: 1 `session.start`; 2–3 sessionStart `hook.start`/`hook.end`, whose output holds an injected marker; 4 a typed `user.message` whose `transformedContent` holds Copilot's wrappers; 5 `system.message`; 6 `assistant.turn_start`; 7 a `commentary`-phase reply with `toolRequests`; 8–9 `tool.execution_*`; 10 a `final_answer` reply with `reasoningText`; 11 `assistant.turn_end`; 12–13 agentStop hook records; 14 `session.resume`; 15 the resumed typed prompt; 16 a `user.message` with `source` (hidden skill text); 17 an autopilot continuation; 18 a sub-agent reply (`parentToolCallId`); 19 a blank reply with a tool request; 20 a `model.message`; 21 a reply with no `phase` (the loopback-stub shape); 22 `assistant.turn_end`; 23 a reply with no `phase` that carries `toolRequests` (commentary before a tool call, not an answer); 24–25 a sub-agent's prompt and final reply forwarded into the parent journal, marked only by the record's `agentId` (the CLI 1.0.121 shape, from its schema); 26 a `user.message` with `agentAuthored`; 27 a replayed reply with the record's `checkpoint`. Eligible lines: 4, 10, 15, 21. Exercised by stop.test.sh S37–S40 and cop-hooks.test.sh. |

## stop-stdin.json fields

Common fields: `session_id`, `transcript_path` (absolute path to the session JSONL;
Windows-shaped on this box), `cwd`, `permission_mode`, `hook_event_name: "Stop"`.
Stop-specific: `stop_hook_active` (true when the hook fires as a result of a previous
stop-hook continuation — hooks must exit early on it to avoid loops),
`last_assistant_message`, and (CC >= 2.1.145, when the task registry is reachable)
`background_tasks` / `session_crons` arrays (empty here; see docs for element shape).

## session-end-stdin.json fields

Common fields as above (docs' SessionEnd example omits `permission_mode`) plus
`reason` — one of `"clear"`, `"resume"`, `"logout"`, `"prompt_input_exit"`,
`"bypass_permissions_disabled"`, `"other"`.

## transcript-sample.jsonl — line-by-line

| # | Shape | Capture-relevance |
| --- | --- | --- |
| 1 | `type:"queue-operation"` (enqueue) | skip — not user/assistant |
| 2 | `type:"user"`, `message.content` = **string** | keep |
| 3 | `type:"user"`, `isMeta:true`, content = blocks array `[{type:"text"}]` (skill injection) | skip — `isMeta` |
| 4 | `type:"user"`, string content starting `<system-reminder>` | skip — reminder content |
| 5 | `type:"assistant"`, content = `[{type:"thinking"}]` only | keep-but-empty (no text blocks) |
| 6 | `type:"assistant"`, content = `[text, tool_use]`, `stop_reason:"tool_use"` | keep (text block only) |
| 7 | `type:"user"`, content = `[{type:"tool_result"}]`, envelope has `toolUseResult` + `sourceToolAssistantUUID` | skip — no text blocks |
| 8 | `type:"assistant"`, content = `[text]` (normal answer) | keep |
| 9 | `type:"user"`, `isSidechain:true`, `agentId`, `parentUuid:null` (subagent-transcript shape) | skip — `isSidechain` |
| 10 | `type:"system"`, `subtype:"api_error"` | skip — not user/assistant |
| 11 | `type:"assistant"`, `model:"<synthetic>"`, `isApiErrorMessage:true` (client-synthesized API-error line) | structurally kept by naive type filters — tests should decide |
| 12 | `type:"user"`, content = blocks array `[{type:"text"}]` (non-meta) | keep |
| 13 | `type:"user"`, content = blocks array `[system-reminder text block, real text block]` | keep the REAL block only — reminder filtering is per-block, not on the joined text (T3 review IMPORTANT-1) |

Envelope fields on user/assistant lines (all observed live): `parentUuid`,
`isSidechain`, `promptId` (user lines), `type`, `message`, `uuid`, `timestamp`,
`permissionMode`/`promptSource` (user prompts), `requestId` (assistant lines),
`userType`, `entrypoint`, `cwd`, `sessionId`, `version`, `gitBranch`. Assistant
`message` carries the full API message (`id`, `model`, `content[]`, `stop_reason`,
`usage{...}`). Other top-level `type` values seen in real transcripts and NOT
sampled here: `attachment`, `last-prompt`, `pr-link`, `mode` — hooks must skip
unknown types rather than enumerate them. `type:"summary"` lines were not observed
in any transcript on this box at capture time.

## What the hooks consume (minimum contract)

From stdin: `transcript_path` (Stop + SessionEnd), `session_id`, `hook_event_name`,
`reason` (SessionEnd), `stop_hook_active` (Stop). From the transcript: `type`
(user/assistant only), `isSidechain`, `isMeta`, `message.role`,
`message.content` as string OR blocks array (text blocks only), skipping
`<system-reminder>`-prefixed text. This matches the working dev-box v2 parser.

## Scrubbing notes

All conversational content, UUIDs, message/request/tool-use IDs, usernames, and
project paths are fabricated placeholders; structure (keys, value types, nesting,
block ordering) is preserved from the real lines. Session IDs match
`^[A-Za-z0-9._-]+$`. No credentials, e-mail addresses, or personal content remain.
