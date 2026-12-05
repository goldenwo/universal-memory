#!/usr/bin/env bash
# hooks/cop-hooks-json.test.sh — guards for the GitHub Copilot manifest
# (.github/plugin/plugin.json) and the hooks file it names,
# hooks/copilot-hooks.json (#410). Claude Code, Codex and Antigravity read
# neither file.
#
# Run: bash cop-hooks-json.test.sh
#
# Why these pins exist: Copilot CLI 1.0.83 prefers .github/plugin/plugin.json
# over the other manifests, and the manifest's hooks field replaces its
# auto-loading of hooks/hooks.json (measured 2026-12-03). Codex reads
# .claude-plugin/plugin.json and, when THAT manifest has a hooks field, uses it
# instead of hooks/hooks.json, so the field must never move there: every UM
# hook would stop under Codex. Copilot runs the powershell command as
# powershell.exe -nop -nol -c "<command>" with ${CLAUDE_PLUGIN_ROOT}
# substituted first; a wrong quote fails silently, with the session carrying on
# without memory.
#
#   M1. The Copilot manifest is named universal-memory, tracks the Claude Code
#       manifest's version, names ./hooks/copilot-hooks.json and bundles no
#       MCP server.
#   M2. Exactly sessionStart, agentStop and sessionEnd, one command handler
#       each, with timeoutSec 60, 120 and 30.
#   M3. Each bash and powershell command is the one pinned form for the same
#       script, and that script exists.
#   M4. No command, as parsed, holds a control character.
#   M5. .claude-plugin/plugin.json has no hooks field, and hooks/hooks.json
#       still passes its own suite.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ROOT="$SCRIPT_DIR/.."
COP_MANIFEST="$PLUGIN_ROOT/.github/plugin/plugin.json"
CC_MANIFEST="$PLUGIN_ROOT/.claude-plugin/plugin.json"
COP_HOOKS="$SCRIPT_DIR/copilot-hooks.json"
SEP=$'\x1f'

PASS=0
FAIL=0
FAILURES=()

pass() { PASS=$((PASS + 1)); printf '  PASS: %s\n' "$1"; }
fail() {
  FAIL=$((FAIL + 1))
  FAILURES+=("$1")
  printf '  FAIL: %s — %s\n' "$1" "${2:-}"
}

assert_eq() {
  local name="$1" got="$2" want="$3"
  if [ "$got" = "$want" ]; then pass "$name"
  else fail "$name" "got='$got', want='$want'"; fi
}

PYBIN=""
for _c in py python3 python; do
  if command -v "$_c" >/dev/null 2>&1 && "$_c" -c '' >/dev/null 2>&1; then
    PYBIN="$_c"; break
  fi
done
if [ -z "$PYBIN" ]; then
  echo "SKIP: no working python interpreter — these tests need one" >&2
  exit 1
fi

native_path() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"
  else printf '%s' "$1"; fi
}

# key_of <file> <key>: the JSON value of a top-level key, or <absent>.
key_of() {
  "$PYBIN" -c '
import json, sys
sys.stdout.reconfigure(newline=chr(10))
with open(sys.argv[1], encoding="utf-8") as fh:
    d = json.load(fh)
print(json.dumps(d[sys.argv[2]]) if sys.argv[2] in d else "<absent>", end="")
' "$(native_path "$1")" "$2" 2>&1
}

echo "=== M1: the Copilot manifest ==="
if [ -f "$COP_MANIFEST" ]; then
  pass "M1: .github/plugin/plugin.json exists"
  assert_eq "M1: name" "$(key_of "$COP_MANIFEST" name)" '"universal-memory"'
  assert_eq "M1: version tracks .claude-plugin/plugin.json" \
    "$(key_of "$COP_MANIFEST" version)" "$(key_of "$CC_MANIFEST" version)"
  assert_eq "M1: hooks names the Copilot hooks file" \
    "$(key_of "$COP_MANIFEST" hooks)" '"./hooks/copilot-hooks.json"'
  assert_eq "M1: no bundled MCP server" "$(key_of "$COP_MANIFEST" mcpServers)" "<absent>"
else
  fail "M1: .github/plugin/plugin.json exists" "not found"
fi

# One line per handler: event SEP index SEP type SEP timeoutSec SEP flags SEP
# bash SEP powershell. flags is "control" when either command, as parsed, holds
# a character below 0x20 or 0x7f; the commands are printed with those made
# visible so a failure message can show them.
ROWS=$("$PYBIN" -c '
import json, sys
sys.stdout.reconfigure(newline=chr(10))
sep = chr(0x1f)
with open(sys.argv[1], encoding="utf-8") as fh:
    d = json.load(fh)
if d.get("version") != 1:
    print("bad-version" + sep + str(d.get("version")))
for event, handlers in d["hooks"].items():
    for i, h in enumerate(handlers):
        cmds = [h.get("bash", ""), h.get("powershell", "")]
        bad = any(ord(c) < 0x20 or ord(c) == 0x7f for c in "".join(cmds))
        shown = ["".join(c if ord(c) >= 0x20 and ord(c) != 0x7f else "<%02x>" % ord(c) for c in s) for s in cmds]
        print(sep.join([event, str(i), str(h.get("type")), str(h.get("timeoutSec")),
                        "control" if bad else "clean"] + shown))
' "$(native_path "$COP_HOOKS")" 2>&1) || { fail "copilot-hooks.json parses" "$ROWS"; ROWS=""; }

echo "=== M2: shape ==="
assert_eq "M2: version is 1" "$(printf '%s\n' "$ROWS" | grep -c '^bad-version')" "0"
assert_eq "M2: three handlers in all" "$(printf '%s\n' "$ROWS" | grep -c .)" "3"
assert_eq "M2: the events are sessionStart, agentStop and sessionEnd, handler 0 each" \
  "$(printf '%s\n' "$ROWS" | cut -d"$SEP" -f1,2 | tr "$SEP" ':' | sort | tr '\n' ' ')" \
  "agentStop:0 sessionEnd:0 sessionStart:0 "

while IFS="$SEP" read -r event _ type timeout flags bash_cmd ps_cmd; do
  [ -n "$event" ] || continue
  case "$event" in
    sessionStart) script="cop-session-start.sh"; want_timeout="60" ;;
    agentStop)    script="cop-stop.sh";          want_timeout="120" ;;
    sessionEnd)   script="cop-session-end.sh";   want_timeout="30" ;;
    *)            continue ;;
  esac
  echo "=== $event ==="
  assert_eq "M2: $event is a command handler" "$type" "command"
  assert_eq "M2: $event timeoutSec" "$timeout" "$want_timeout"
  assert_eq "M4: $event commands have no control character" "$flags" "clean"
  # shellcheck disable=SC2016  # ${CLAUDE_PLUGIN_ROOT} is literal: Copilot substitutes it.
  assert_eq "M3: $event bash command is the pinned form" "$bash_cmd" \
    'bash "${CLAUDE_PLUGIN_ROOT}/hooks/'"$script"'"'
  # shellcheck disable=SC2016
  assert_eq "M3: $event powershell command is the pinned form" "$ps_cmd" \
    'cmd --% /d /c call "${CLAUDE_PLUGIN_ROOT}/hooks/run-hook.cmd " '"$script"
  if [ -f "$SCRIPT_DIR/$script" ]; then pass "M3: $event script exists"
  else fail "M3: $event script exists" "not found: hooks/$script"; fi
done <<< "$ROWS"

if [ -f "$SCRIPT_DIR/run-hook.cmd" ]; then pass "M3: run-hook.cmd exists"
else fail "M3: run-hook.cmd exists" "not found"; fi

echo "=== M4 control: a single backslash before r is caught ==="
# The check must be able to fail: parse the mistake and see it flagged.
BAD=$("$PYBIN" -c '
import json
cmd = json.loads(chr(34) + "hooks" + chr(92) + "run-hook.cmd x.sh" + chr(34))
print("control" if any(ord(c) < 0x20 for c in cmd) else "clean", end="")')
assert_eq "M4: one backslash before r parses to a control character" "$BAD" "control"

echo "=== M5: the other hosts' files ==="
assert_eq "M5: .claude-plugin/plugin.json has no hooks field (Codex would use it)" \
  "$(key_of "$CC_MANIFEST" hooks)" "<absent>"
if bash "$SCRIPT_DIR/hooks-json.test.sh" >/dev/null 2>&1; then pass "M5: hooks-json.test.sh passes"
else fail "M5: hooks-json.test.sh passes" "it failed; run it for the detail"; fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
if [ "$FAIL" -gt 0 ]; then
  echo "Failed tests:"
  for f in "${FAILURES[@]}"; do
    echo "  - $f"
  done
  exit 1
fi
exit 0
