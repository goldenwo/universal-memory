#!/usr/bin/env bash
# cop-session-end.sh — GitHub Copilot's sessionEnd, served by the existing
# session-end.sh (#410).
#
# Best-effort by design. In `copilot -p` the hook runs to completion; on an
# interactive /exit Copilot gives it about 1.5 s and then kills it and its
# children; in VS Code the camelCase sessionEnd never fired (CLI 1.0.83 and
# VS Code 1.145.2, measured 2026-12-02). session-end.sh asks for an
# accepted-mode checkpoint, which the server answers with a 202 at once, so
# the hook is as short as it can be and nothing is detached (a detached child
# dies with the tree). When the checkpoint is lost, the per-turn capture still
# has every turn and the server's idle sweep writes the summary later.
#
# stdin:  Copilot's sessionEnd JSON (sessionId, cwd, reason).
# stdout: exactly {}.
#
# The same two guarantees as cop-session-start.sh: always exit 0 with one line
# of JSON, and one log line of its own per run (`cop-session-end ok sid=<id>`
# or `cop-session-end skip=<reason>`). No anomaly report, like session-end.sh.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UM_HOOK_NAME="cop-session-end"
# shellcheck source=lib/um-api.sh
source "$SCRIPT_DIR/lib/um-api.sh"
# shellcheck source=lib/copilot.sh
source "$SCRIPT_DIR/lib/copilot.sh"

trap 'printf "{}\n"; exit 0' EXIT
trap 'exit 0' HUP INT TERM

RAW=$(cat)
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

printf '%s' "$TRANSLATED" | bash "$SCRIPT_DIR/session-end.sh" >/dev/null 2>&1 || true

um_log "ok sid=$(um_cop_sid "$TRANSLATED")"
exit 0
