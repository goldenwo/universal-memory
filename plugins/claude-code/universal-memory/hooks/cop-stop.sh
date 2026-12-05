#!/usr/bin/env bash
# cop-stop.sh — GitHub Copilot's agentStop, served by the existing stop.sh
# (#410).
#
# Copilot fires agentStop once per turn and names
# $COPILOT_HOME/session-state/<id>/events.jsonl, which already holds the turn,
# reply included, at that moment (CLI 1.0.83, measured 2026-12-02). A resumed
# session appends to the same file. lib/copilot.sh translates the hook input;
# stop.sh does the capture (cursor, cap, truncation, error handling and the
# anomaly self-report are shared with the other hosts) and reads events.jsonl
# as its fourth dialect.
#
# stdin:  Copilot's agentStop JSON (sessionId, cwd, transcriptPath,
#         stopReason, stop_hook_active).
# stdout: exactly {}. This plugin never asks Copilot to continue.
#
# The same two guarantees as cop-session-start.sh: always exit 0 with one line
# of JSON, and one log line of its own per run (`cop-stop ok sid=<id>` or
# `cop-stop skip=<reason>`, with ` signal=<result>` when the skip was reported).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UM_HOOK_NAME="cop-stop"
# shellcheck source=lib/um-api.sh
source "$SCRIPT_DIR/lib/um-api.sh"
# shellcheck source=lib/copilot.sh
source "$SCRIPT_DIR/lib/copilot.sh"

trap 'printf "{}\n"; exit 0' EXIT
trap 'exit 0' HUP INT TERM

# These skips end the run before stop.sh starts, so stop.sh's anomaly
# self-report (#267) never sees them; the three reports stop.sh makes for the
# same condition are made from here, with the same reason and no project.
# no-workspace is not: stop.sh treats a stop outside any project as an
# ordinary skip.
RAW=$(cat)
case "$RAW" in
  *[![:space:]]*) ;;
  *) um_log "skip=empty-stdin signal=$(um_signal_anomaly empty-stdin)"; exit 0 ;;
esac

PY=$(um_find_python) || { um_log "skip=no-python signal=$(um_signal_anomaly no-python)"; exit 0; }

TRANSLATE_RC=0
TRANSLATED=$(printf '%s' "$RAW" | um_cop_to_claude) || TRANSLATE_RC=$?
case "$TRANSLATE_RC" in
  0) ;;
  2) um_log "skip=no-workspace"; exit 0 ;;
  *) um_log "skip=bad-stdin signal=$(um_signal_anomaly bad-stdin)"; exit 0 ;;
esac

printf '%s' "$TRANSLATED" | bash "$SCRIPT_DIR/stop.sh" >/dev/null 2>&1 || true

um_log "ok sid=$(um_cop_sid "$TRANSLATED")"
exit 0
