#!/usr/bin/env bash
# cop-session-start.sh — GitHub Copilot's sessionStart, served by the existing
# session-start.sh and user-prompt-submit.sh (#410).
#
# Copilot fires sessionStart once per session (again with source "resume" on
# --resume), carrying the first prompt as initialPrompt; in interactive mode
# it fires only once the first prompt is typed (CLI 1.0.83 and VS Code
# 1.145.2, measured 2026-12-02). The output of userPromptSubmitted is dropped
# by Copilot, so this one hook does both jobs the two Claude Code hooks do:
# the project's state of play and routing rubric (session-start.sh), then the
# first-prompt memory search (user-prompt-submit.sh). The inner hooks are not
# changed and do not learn Copilot's input: lib/copilot.sh translates in front
# of them and behind them.
#
# stdin:  Copilot's sessionStart JSON (sessionId, cwd, source, initialPrompt).
# stdout: ONE line. {"additionalContext":"…"} when there is something to
#         inject, else {}. Copilot hands the model ONLY a top-level
#         additionalContext; the hookSpecificOutput form the inner hooks print
#         is dropped silently with the hook recorded as successful.
#
# Two guarantees, both pinned by cop-hooks.test.sh:
#   - ALWAYS exit 0 with one line of JSON, whatever the inner hooks do.
#   - ONE log line of its own per run (`cop-session-start ok sid=<id>`, with
#     ` search=skip-unreachable` appended when the server could not be
#     reached, or `cop-session-start skip=<reason>`). The inner hooks log under their own
#     names, the same lines Claude Code writes on the same machine; this line
#     is what tells the hosts apart in ~/.um/hook.log.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UM_HOOK_NAME="cop-session-start"
# shellcheck source=lib/um-api.sh
source "$SCRIPT_DIR/lib/um-api.sh"
# shellcheck source=lib/copilot.sh
source "$SCRIPT_DIR/lib/copilot.sh"

OUT='{}'
PROBE_FILE=""
# The probe hand-off file (below) goes on every exit, a signal included.
trap '[ -z "$PROBE_FILE" ] || rm -f "$PROBE_FILE" 2>/dev/null; printf "%s\n" "$OUT"; exit 0' EXIT
trap 'exit 0' HUP INT TERM

RAW=$(cat)
# A pattern match, not ${RAW//[[:space:]]/}: the input carries the user's whole
# first prompt, and bash's substitution is quadratic in its length.
case "$RAW" in
  *[![:space:]]*) ;;
  *) um_log "skip=empty-stdin"; exit 0 ;;
esac

PY=$(um_find_python) || { um_log "skip=no-python"; exit 0; }

TRANSLATE_RC=0
TRANSLATED=$(printf '%s' "$RAW" | um_cop_to_claude) || TRANSLATE_RC=$?
case "$TRANSLATE_RC" in
  0) ;;
  2) um_log "skip=no-workspace"; exit 0 ;;
  *) um_log "skip=bad-stdin"; exit 0 ;;
esac

# stderr is dropped: the inner hooks print an operator banner there, and the
# same warning is already inside the injected context.
# session-start.sh writes its write-path probe result to UM_PROBE_RESULT_FILE.
PROBE_FILE=$(mktemp 2>/dev/null) || PROBE_FILE=""
STATE_OUT=$(printf '%s' "$TRANSLATED" | UM_PROBE_RESULT_FILE="$PROBE_FILE" bash "$SCRIPT_DIR/session-start.sh" 2>/dev/null) || true
PROBE_CODE=""
if [ -n "$PROBE_FILE" ]; then
  PROBE_CODE=$(cat "$PROBE_FILE" 2>/dev/null) || PROBE_CODE=""
  rm -f "$PROBE_FILE" 2>/dev/null || true
  PROBE_FILE=""
fi

# Only with a prompt. user-prompt-submit.sh falls back to its raw stdin when
# it finds no prompt field, so a promptless input would itself be sent to
# /api/search as the query, local paths included. Not when the probe could
# not connect (000): the search cannot succeed either, and Copilot holds the
# first prompt for this hook, so it would only add its 10 s limit. The
# unreachable banner is already in STATE_OUT.
SEARCH_OUT=""
SEARCH_NOTE=""
if [ "$PROBE_CODE" = "000" ]; then
  SEARCH_NOTE=" search=skip-unreachable"
elif um_cop_has_prompt "$TRANSLATED"; then
  SEARCH_OUT=$(printf '%s' "$TRANSLATED" | bash "$SCRIPT_DIR/user-prompt-submit.sh" 2>/dev/null) || true
fi

INJECT=$(printf '%s\n%s\n' "$STATE_OUT" "$SEARCH_OUT" | um_cop_inject) || INJECT=""
[ -z "$INJECT" ] || OUT="$INJECT"

um_log "ok sid=$(um_cop_sid "$TRANSLATED")$SEARCH_NOTE"
exit 0
