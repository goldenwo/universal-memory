#!/usr/bin/env bash
# hooks/lib/copilot.sh — translation between GitHub Copilot's hook shapes and
# the Claude-shaped ones the existing hooks read and write (#410).
#
# Sourced (NOT executed) by cop-session-start.sh, cop-stop.sh and
# cop-session-end.sh, after um-api.sh (which provides um_find_python and the
# UTF-8 exports). The existing hooks do not learn a second input format: these
# functions sit in front of them and behind them. A sibling of lib/agy.sh;
# a third translating host should pull the shared helpers out of both.
# Defines:
#
#   um_cop_to_claude   — stdin: Copilot hook JSON (camelCase events).
#                        stdout: ONE line, the Claude-shaped object.
#                        rc 1 = not a JSON object, rc 2 = no cwd,
#                        rc 3 = no python.
#   um_cop_inject      — stdin: the stdout of one or more existing hooks, one
#                        JSON object per line. stdout: ONE line,
#                        {"additionalContext": "..."}, or {} when nothing is
#                        to inject.
#   um_cop_sid         — the session id of a translated line, for a log line.
#   um_cop_has_prompt  — rc 0 iff a translated line carries a prompt.
#
# Field map (Copilot CLI 1.0.83 and VS Code 1.145.2, measured 2026-12-02; a
# real CLI 1.0.121 session ran through it unchanged 2026-12-05):
#   sessionId          → session_id
#   cwd                → cwd (required: the hook's own working directory is the
#                        plugin root, so no inner hook may fall back to it)
#   transcriptPath     → transcript_path (agentStop)
#   initialPrompt      → prompt, only when it is a string with non-blank text
#   stop_hook_active   → stop_hook_active, only when true (agentStop already
#                        sends this one in snake_case)
# Nothing else is copied: sessionEnd's reason, for one, is read by no hook.

_um_cop_python() {
  if [ -n "${PY:-}" ]; then printf '%s\n' "$PY"; return 0; fi
  um_find_python
}

um_cop_to_claude() {
  local py
  py=$(_um_cop_python) || return 3
  "$py" -c '
import json, sys
# Windows python writes LF as CRLF on a pipe; emit LF at the source.
sys.stdout.reconfigure(newline="\n")
try:
    d = json.loads(sys.stdin.buffer.read().decode("utf-8"))
except Exception:
    sys.exit(1)
if not isinstance(d, dict):
    sys.exit(1)
cwd = d.get("cwd")
if not (isinstance(cwd, str) and cwd.strip()):
    sys.exit(2)
sid = d.get("sessionId")
# Key order is fixed and json.dumps escapes every quote inside a value, so
# um_cop_sid and um_cop_has_prompt below can read this line without python.
out = {"session_id": sid if isinstance(sid, str) else "", "cwd": cwd}
tp = d.get("transcriptPath")
if isinstance(tp, str) and tp:
    out["transcript_path"] = tp
prompt = d.get("initialPrompt")
if isinstance(prompt, str) and prompt.strip():
    out["prompt"] = prompt
if d.get("stop_hook_active") is True:
    out["stop_hook_active"] = True
print(json.dumps(out))
' 2>/dev/null
}

um_cop_inject() {
  local py
  py=$(_um_cop_python) || { printf '{}\n'; return 0; }
  "$py" -c '
import json, sys
sys.stdout.reconfigure(newline="\n")
parts = []
for raw in sys.stdin.buffer.read().decode("utf-8", errors="replace").splitlines():
    try:
        text = json.loads(raw)["hookSpecificOutput"]["additionalContext"]
    except Exception:
        continue
    if isinstance(text, str) and text.strip():
        parts.append(text.strip())
# Copilot hands the model ONLY a top-level additionalContext; the
# hookSpecificOutput form the inner hooks print is dropped silently
# (CLI 1.0.83, measured against a real backend 2026-12-02; the same on 1.0.121,
# 2026-12-05).
print(json.dumps({"additionalContext": "\n\n".join(parts)}) if parts else "{}")
' 2>/dev/null || printf '{}\n'
}

# um_cop_sid <translated-line>
# Prints the session id when it is safe to put in a log line, else "unknown".
um_cop_sid() {
  if [[ "${1:-}" =~ ^\{\"session_id\":\ \"([A-Za-z0-9._-]+)\" ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  else
    printf 'unknown\n'
  fi
}

# um_cop_has_prompt <translated-line>
# A quote inside a JSON value is always escaped, so an unescaped `, "prompt": "`
# can only be the key um_cop_to_claude wrote.
um_cop_has_prompt() {
  [[ "${1:-}" == *', "prompt": "'* ]]
}
