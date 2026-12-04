#!/usr/bin/env bash
# hooks/lib/copilot.test.sh — unit tests for copilot.sh, the GitHub Copilot
# hook translation (#410).
#
# Run: bash copilot.test.sh
# All tests must pass (exit 0 = pass, non-zero = fail).
#
# Scenarios (payload shapes: Copilot CLI 1.0.83, measured 2026-12-02):
#   C1. sessionStart and agentStop inputs map to the Claude-shaped fields;
#       Windows backslash paths pass through unchanged; nothing else is copied.
#   C2. Input that is not a JSON object ⇒ rc 1, empty output.
#   C3. cwd missing, blank or not a string ⇒ rc 2, empty output (no hook may
#       fall back to the plugin-root working directory Copilot runs it in).
#   C4. initialPrompt absent, empty, blank or not a string ⇒ no prompt key;
#       stop_hook_active copied only when true; reason copied.
#   C5. um_cop_inject joins the context of several hook outputs into ONE
#       top-level additionalContext (the only form Copilot hands the model);
#       nothing to inject ⇒ {}.
#   C6. um_cop_sid / um_cop_has_prompt read the translated line.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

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

# shellcheck source=um-api.sh
source "$SCRIPT_DIR/um-api.sh"
# shellcheck source=copilot.sh
source "$SCRIPT_DIR/copilot.sh"

PYBIN=$(um_find_python) || { echo "SKIP: no working python interpreter" >&2; exit 1; }

# field <json> <key> — one field of a JSON object, '<absent>' when missing.
field() {
  printf '%s' "$1" | "$PYBIN" -c '
import json, sys
sys.stdout.reconfigure(newline=chr(10))
d = json.loads(sys.stdin.buffer.read().decode("utf-8"))
v = d.get(sys.argv[1], "<absent>")
sys.stdout.write(v if isinstance(v, str) else json.dumps(v))' "$2"
}

# keys <json> — the object keys, sorted, comma-joined.
keys() {
  printf '%s' "$1" | "$PYBIN" -c '
import json, sys
print(",".join(sorted(json.loads(sys.stdin.buffer.read().decode("utf-8")))), end="")'
}

# translate <json> — sets OUT and RC.
translate() {
  RC=0
  OUT=$(printf '%s' "$1" | um_cop_to_claude) || RC=$?
}

# inject <line>... — sets OUT.
inject() {
  OUT=$(printf '%s\n' "$@" | um_cop_inject)
}

# ctx <text> — a Claude-shaped hook output carrying <text> as context.
ctx() {
  "$PYBIN" -c '
import json, sys
print(json.dumps({"hookSpecificOutput": {"hookEventName": "SessionStart", "additionalContext": sys.argv[1]}}), end="")' "$1"
}

SID="4cacfbac-7a12-4c7b-9833-bb80c41b7f83"

echo "=== C1: full inputs ==="
translate "{\"sessionId\":\"$SID\",\"timestamp\":1796262607414,\"cwd\":\"C:\\\\Projects\\\\example-project\",\"source\":\"new\",\"initialPrompt\":\"fix the loader\"}"
assert_eq "C1: rc 0" "$RC" "0"
assert_eq "C1: session_id" "$(field "$OUT" session_id)" "$SID"
assert_eq "C1: a backslash cwd survives" "$(field "$OUT" cwd)" 'C:\Projects\example-project'
assert_eq "C1: prompt" "$(field "$OUT" prompt)" "fix the loader"
assert_eq "C1: sessionStart gives exactly three fields" "$(keys "$OUT")" "cwd,prompt,session_id"
assert_eq "C1: one line" "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" "1"
translate "{\"sessionId\":\"$SID\",\"timestamp\":1796262615742,\"cwd\":\"C:\\\\Projects\\\\example-project\",\"transcriptPath\":\"C:\\\\Users\\\\someone\\\\.copilot\\\\session-state\\\\$SID\\\\events.jsonl\",\"stopReason\":\"end_turn\",\"stop_hook_active\":false}"
assert_eq "C1: agentStop rc 0" "$RC" "0"
assert_eq "C1: transcript_path" "$(field "$OUT" transcript_path)" "C:\\Users\\someone\\.copilot\\session-state\\$SID\\events.jsonl"
assert_eq "C1: agentStop gives exactly three fields" "$(keys "$OUT")" "cwd,session_id,transcript_path"
translate "{\"sessionId\":\"$SID\",\"timestamp\":1796262638385,\"cwd\":\"/home/u/p\",\"reason\":\"user_exit\"}"
assert_eq "C1: sessionEnd reason" "$(field "$OUT" reason)" "user_exit"
assert_eq "C1: sessionEnd gives exactly three fields" "$(keys "$OUT")" "cwd,reason,session_id"

echo "=== C2: not a JSON object ==="
for bad in 'not json at all' '["a","b"]' '"just a string"' '{"sessionId":'; do
  translate "$bad"
  assert_eq "C2: rc 1 for: $bad" "$RC" "1"
  assert_eq "C2: empty output for: $bad" "$OUT" ""
done

echo "=== C3: no cwd ==="
for bad in '{"sessionId":"s1"}' '{"sessionId":"s1","cwd":""}' '{"sessionId":"s1","cwd":"   "}' \
           '{"sessionId":"s1","cwd":["/home/u/p"]}' '{"sessionId":"s1","cwd":7}'; do
  translate "$bad"
  assert_eq "C3: rc 2 for: $bad" "$RC" "2"
  assert_eq "C3: empty output for: $bad" "$OUT" ""
done

echo "=== C4: optional fields ==="
for p in '' ',"initialPrompt":""' ',"initialPrompt":"   \n\t "' ',"initialPrompt":null' ',"initialPrompt":["x"]' ',"initialPrompt":5'; do
  translate "{\"sessionId\":\"s1\",\"cwd\":\"/home/u/p\"$p}"
  assert_eq "C4: no prompt key for: ${p:-<absent>}" "$(field "$OUT" prompt)" "<absent>"
  if um_cop_has_prompt "$OUT"; then fail "C4: has_prompt false for: ${p:-<absent>}" "said true"
  else pass "C4: has_prompt false for: ${p:-<absent>}"; fi
done
translate '{"sessionId":"s1","cwd":"/home/u/p","stop_hook_active":true}'
assert_eq "C4: stop_hook_active true is copied" "$(field "$OUT" stop_hook_active)" "true"
for v in false '"true"' 1 null; do
  translate "{\"sessionId\":\"s1\",\"cwd\":\"/home/u/p\",\"stop_hook_active\":$v}"
  assert_eq "C4: stop_hook_active $v is not copied" "$(field "$OUT" stop_hook_active)" "<absent>"
done
# shellcheck disable=SC2016  # the id is literal text, never expanded
translate '{"sessionId":"../odd id;$(x)","cwd":"/home/u/p","prompt":"smuggled","transcript_path":"/smuggled","session_id":"smuggled","hook_event_name":"x"}'
# shellcheck disable=SC2016
assert_eq "C4: an odd sessionId passes through (the inner hooks validate it)" "$(field "$OUT" session_id)" '../odd id;$(x)'
assert_eq "C4: snake_case lookalikes are not copied" "$(keys "$OUT")" "cwd,session_id"
translate '{"cwd":"/home/u/p"}'
assert_eq "C4: a missing sessionId becomes an empty session_id" "$(field "$OUT" session_id)" ""

echo "=== C5: inject ==="
inject "$(ctx 'state of play')" "$(ctx 'memory hits')"
assert_eq "C5: two contexts join with one blank line" "$(field "$OUT" additionalContext)" "state of play

memory hits"
assert_eq "C5: only a top-level additionalContext" "$(keys "$OUT")" "additionalContext"
assert_eq "C5: one line of output" "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" "1"
inject '{}' "$(ctx 'only this')"
assert_eq "C5: an empty output is skipped" "$(field "$OUT" additionalContext)" "only this"
inject "$(ctx '   ')" "$(ctx 'only this')"
assert_eq "C5: blank context is skipped" "$(field "$OUT" additionalContext)" "only this"
inject '{}' ''
assert_eq "C5: nothing to inject gives {}" "$OUT" "{}"
inject 'not json' '["x"]' '{"hookSpecificOutput":"x"}' '{"hookSpecificOutput":{"additionalContext":7}}' '{"additionalContext":"top-level is not read"}'
assert_eq "C5: unusable outputs give {}" "$OUT" "{}"
OUT=$(printf '' | um_cop_inject)
assert_eq "C5: empty stdin gives {}" "$OUT" "{}"
TRICKY='quote " backslash \ tab	end
second line — café ✓'
inject "$(ctx "$TRICKY")"
assert_eq "C5: quotes, backslashes, newlines and non-ASCII survive" "$(field "$OUT" additionalContext)" "$TRICKY"
case "$OUT" in *$'\r'*) fail "C5: no carriage return in the output" "found one" ;; *) pass "C5: no carriage return in the output" ;; esac

echo "=== C6: sid and prompt probes ==="
translate "{\"sessionId\":\"$SID\",\"cwd\":\"/home/u/p\",\"initialPrompt\":\"say \\\", \\\"prompt\\\": \\\" hi\"}"
assert_eq "C6: sid" "$(um_cop_sid "$OUT")" "$SID"
if um_cop_has_prompt "$OUT"; then pass "C6: has_prompt true"; else fail "C6: has_prompt true" "said false"; fi
translate '{"sessionId":"s1","cwd":"/home/u/say \", \"prompt\": \" x"}'
if um_cop_has_prompt "$OUT"; then fail "C6: a cwd that mentions prompt is not a prompt" "said true"
else pass "C6: a cwd that mentions prompt is not a prompt"; fi
translate '{"sessionId":"odd id","cwd":"/home/u/p"}'
assert_eq "C6: an unsafe sid is reported as unknown" "$(um_cop_sid "$OUT")" "unknown"
assert_eq "C6: no translation, unknown sid" "$(um_cop_sid "")" "unknown"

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
