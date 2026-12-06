#!/usr/bin/env bash
# hooks/cop-hooks.test.sh — tests for the GitHub Copilot entry scripts
# cop-session-start.sh, cop-stop.sh and cop-session-end.sh (#410).
#
# Run: bash cop-hooks.test.sh
# All tests must pass (exit 0 = pass, non-zero = fail).
#
# Payload shapes: Copilot CLI 1.0.83, measured 2026-12-02 (camelCase events).
#
# Scenarios:
#   H1.  Session start, healthy server: ONE line with a top-level
#        additionalContext holding the state body, the routing rubric and the
#        first-prompt search hits (the hookSpecificOutput form is dropped by
#        Copilot, so it must not be what we print).
#   H2.  Server unreachable: still one line, with the captures-OFF banner.
#   H3.  No endpoint configured: rubric only, no network call.
#   H4.  Empty stdin, bad JSON, no cwd: {} + one skip= line. cop-stop.sh
#        reports empty-stdin and bad-stdin as anomalies (as agy-stop.sh does);
#        the others make no network call.
#   H4b. Stop with no python: still reports.
#   H5.  A prompt shorter than five characters: state and rubric, no search.
#   H6.  No usable initialPrompt (absent, empty, blank): NO call to
#        /api/search. The search hook falls back to its raw stdin when it finds
#        no prompt, so without the guard the hook input would be the query.
#   H7.  The same session fired twice (a resume): the search runs once.
#   H8.  The search call fails: the state is still injected.
#   H9.  An inner hook that exits 1, or is killed: each entry script still
#        exits 0 and prints one line of valid JSON.
#   H10. Stop: the translated input reaches stop.sh (one POST per turn of the
#        fixture events.jsonl), stdout is exactly {}, exit 0 even on a 500.
#   H11. Session end: one /api/checkpoint POST in accepted mode for the
#        project of cwd; stdout {}; own log line.
#   H12. Session end returns quickly against a server that answers at once
#        (Copilot gives an interactive /exit about 1.5 s in all, PowerShell
#        and cmd start-up included).
#   P1.  Each bash command in copilot-hooks.json, run with bash -c from a
#        plugin root holding a space, substituted and literal: stdin reaches
#        the script byte-exact. (The powershell commands are run-hook.test.ps1's
#        cases 14c and 17.)
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FIXTURES="$SCRIPT_DIR/fixtures"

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

assert_contains() {
  local name="$1" haystack="$2" needle="$3"
  if [[ "$haystack" == *"$needle"* ]]; then pass "$name"
  else fail "$name" "expected to contain '$needle', got '${haystack:0:200}'"; fi
}

assert_not_contains() {
  local name="$1" haystack="$2" needle="$3"
  if [[ "$haystack" != *"$needle"* ]]; then pass "$name"
  else fail "$name" "expected NOT to contain '$needle'"; fi
}

TMPDIR_ROOT=$(mktemp -d)
trap 'rm -rf "$TMPDIR_ROOT"' EXIT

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

MOCK_BIN="$TMPDIR_ROOT/mock_bin"
CAP_DIR="$TMPDIR_ROOT/captured"
mkdir -p "$MOCK_BIN" "$CAP_DIR"

# Mock curl. Records the URL and -d body of every call, then answers by URL:
#   /api/state/…        the canned state response
#   /api/search         the canned search response
#   /api/append-turn    400 for the {} write-path probe (what a healthy server
#                       answers), else the code in $CAP_DIR/post_code (200)
#   /api/checkpoint     202, the accepted-mode answer
# $CAP_DIR/mode: "unreachable" fails every call; "search-down" fails only the
# search.
cat > "$MOCK_BIN/curl" <<MOCK_EOF
#!/usr/bin/env bash
CAP_DIR="$CAP_DIR"
MOCK_EOF
cat >> "$MOCK_BIN/curl" <<'MOCK_EOF'
count=$(cat "$CAP_DIR/count" 2>/dev/null || echo 0)
count=$((count + 1))
echo "$count" > "$CAP_DIR/count"
url=""; body=""; prev=""
for arg in "$@"; do
  if [ "$prev" = "-d" ]; then body="$arg"; fi
  case "$arg" in http://*|https://*) url="$arg" ;; esac
  prev="$arg"
done
printf '%s' "$url"  > "$CAP_DIR/url_$count"
printf '%s' "$body" > "$CAP_DIR/body_$count"
mode=$(cat "$CAP_DIR/mode" 2>/dev/null || echo ok)
if [ "$mode" = "unreachable" ]; then exit 7; fi
if [ "$mode" = "slow" ]; then sleep 3; exit 7; fi
case "$url" in
  */api/search)
    if [ "$mode" = "search-down" ]; then exit 7; fi
    cat "$CAP_DIR/search.json"; printf '\n__UM_HTTP_CODE__200' ;;
  */api/state/*)
    cat "$CAP_DIR/state.json"; printf '\n__UM_HTTP_CODE__200' ;;
  */api/append-turn)
    if [ "$body" = "{}" ]; then
      printf '{"error":{"code":"INPUT_INVALID","message":"probe"}}\n__UM_HTTP_CODE__400'
    else
      code=$(cat "$CAP_DIR/post_code" 2>/dev/null || echo 200)
      printf '{"ok":true}\n__UM_HTTP_CODE__%s' "$code"
    fi ;;
  */api/checkpoint)
    printf '\n__UM_HTTP_CODE__202' ;;
  *) printf '{"ok":true}\n__UM_HTTP_CODE__200' ;;
esac
exit 0
MOCK_EOF
chmod +x "$MOCK_BIN/curl"

"$PYBIN" -c '
import json, sys
from datetime import datetime, timezone
vf = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
body = "# State of play\n\n## Current focus\nSTATE-BODY-MARKER the loader guard is in review."
with open(sys.argv[1], "w", encoding="utf-8", newline="\n") as fh:
    json.dump({"ok": True, "project": "example-project", "valid_from": vf,
               "state": {"frontmatter": {"valid_from": vf}, "body": body, "valid_from": vf}}, fh)
with open(sys.argv[2], "w", encoding="utf-8", newline="\n") as fh:
    json.dump({"results": [{"id": "fact-loader-guard", "title": "Loader guard",
                            "snippet": "Loader guard -- SEARCH-HIT-MARKER it returns defaults",
                            "score": 0.91}]}, fh)
' "$(native_path "$CAP_DIR/state.json")" "$(native_path "$CAP_DIR/search.json")"

reset_calls() {
  rm -f "$CAP_DIR"/url_* "$CAP_DIR"/body_* "$CAP_DIR/count" "$CAP_DIR/mode" "$CAP_DIR/post_code"
  [ -z "${1:-}" ] || printf '%s' "$1" > "$CAP_DIR/mode"
}
call_count() { cat "$CAP_DIR/count" 2>/dev/null || echo 0; }
url_count() {
  local needle="$1" n=0 f
  for f in "$CAP_DIR"/url_*; do
    [ -f "$f" ] || continue
    case "$(cat "$f")" in *"$needle"*) n=$((n+1)) ;; esac
  done
  printf '%s' "$n"
}
# append_count — real turn POSTs, not the {} probe.
append_count() {
  local n=0 f
  for f in "$CAP_DIR"/url_*; do
    [ -f "$f" ] || continue
    case "$(cat "$f")" in */api/append-turn)
      [ "$(cat "${f/url_/body_}")" = "{}" ] || n=$((n+1)) ;;
    esac
  done
  printf '%s' "$n"
}
# body_of <url-needle> — the body of the first call whose URL contains it.
body_of() {
  local f
  for f in "$CAP_DIR"/url_*; do
    [ -f "$f" ] || continue
    case "$(cat "$f")" in *"$1"*) cat "${f/url_/body_}"; return 0 ;; esac
  done
  printf '<no such request>'
}

# search_query — the "query" field of the one /api/search request body.
search_query() {
  local f
  for f in "$CAP_DIR"/url_*; do
    [ -f "$f" ] || continue
    case "$(cat "$f")" in */api/search)
      "$PYBIN" -c '
import json, sys
sys.stdout.reconfigure(newline=chr(10))
with open(sys.argv[1], encoding="utf-8") as fh:
    sys.stdout.write(json.load(fh).get("query", "<no query field>"))' "$(native_path "${f/url_/body_}")"
      return 0 ;;
    esac
  done
  printf '<no search request>'
}

fresh_home() {
  local d="$TMPDIR_ROOT/home_$1"
  mkdir -p "$d"
  printf '%s' "$d"
}

WORKSPACE="$TMPDIR_ROOT/example-project"
mkdir -p "$WORKSPACE/.git"

# cop_stdin <fixture> [transcript(native)] [initialPrompt | --no-prompt]
# The fixture with cwd (and transcriptPath, when given) pointed at this run's
# temp folders.
cop_stdin() {
  "$PYBIN" -c '
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    d = json.load(fh)
d["cwd"] = sys.argv[2]
if len(sys.argv) > 3 and sys.argv[3]:
    d["transcriptPath"] = sys.argv[3]
if len(sys.argv) > 4:
    if sys.argv[4] == "--no-prompt":
        d.pop("initialPrompt", None)
    else:
        d["initialPrompt"] = sys.argv[4]
print(json.dumps(d), end="")' "$(native_path "$1")" "$(native_path "$WORKSPACE")" "${@:2}"
}

# run_entry <script> <home> <stdin> [configured=1] — stdout → $RUN_OUT, exit
# code → $RUN_EXIT. configured=0 runs with no endpoint at all.
run_entry() {
  local script="$1" home="$2" stdin_json="$3" configured="${4:-1}"
  RUN_EXIT=0
  if [ "$configured" = 1 ]; then
    RUN_OUT=$(env -u CLAUDE_CWD -u UM_ENDPOINT -u UM_COMPOSE_DIR HOME="$home" PATH="$MOCK_BIN:$PATH" \
      UM_SERVER_URL="http://mock.example:6335" UM_TOKEN_FILE="$home/.um/auth-token" \
      bash "$script" <<< "$stdin_json" 2>/dev/null) || RUN_EXIT=$?
  else
    RUN_OUT=$(env -u CLAUDE_CWD -u UM_ENDPOINT -u UM_SERVER_URL -u UM_COMPOSE_DIR HOME="$home" \
      PATH="$MOCK_BIN:$PATH" UM_TOKEN_FILE="$home/.um/auth-token" \
      bash "$script" <<< "$stdin_json" 2>/dev/null) || RUN_EXIT=$?
  fi
}

# injected <json> — the injected text; '<none>' for {}; '<bad>' when stdout is
# not ONE line holding only a top-level additionalContext string.
injected() {
  printf '%s' "$1" | "$PYBIN" -c '
import json, sys
sys.stdout.reconfigure(newline=chr(10))
raw = sys.stdin.buffer.read().decode("utf-8")
try:
    assert "\n" not in raw.strip() and "\r" not in raw
    d = json.loads(raw)
    if d == {}:
        sys.stdout.write("<none>")
    else:
        assert list(d) == ["additionalContext"] and isinstance(d["additionalContext"], str)
        sys.stdout.write(d["additionalContext"])
except Exception:
    sys.stdout.write("<bad>")'
}

SS="$SCRIPT_DIR/cop-session-start.sh"
ST="$SCRIPT_DIR/cop-stop.sh"
SE="$SCRIPT_DIR/cop-session-end.sh"
SS_FIX="$FIXTURES/copilot-session-start-stdin.json"
ST_FIX="$FIXTURES/copilot-agent-stop-stdin.json"
SE_FIX="$FIXTURES/copilot-session-end-stdin.json"
SID="4cacfbac-7a12-4c7b-9833-bb80c41b7f83"
NO_TRANSCRIPT="$(native_path "$TMPDIR_ROOT/none.jsonl")"

echo "=== H1: session start, healthy server ==="
H=$(fresh_home h1)
reset_calls
run_entry "$SS" "$H" "$(cop_stdin "$SS_FIX")"
MSG=$(injected "$RUN_OUT")
LOG=$(cat "$H/.um/hook.log" 2>/dev/null)
assert_eq "H1: exit 0" "$RUN_EXIT" "0"
assert_contains "H1: the state body is injected" "$MSG" "STATE-BODY-MARKER"
assert_contains "H1: the rubric is injected" "$MSG" "Memory routing"
assert_contains "H1: the search section is injected" "$MSG" "Relevant from your memory"
assert_contains "H1: the search hit is injected" "$MSG" "SEARCH-HIT-MARKER"
assert_not_contains "H1: no hookSpecificOutput (Copilot drops it)" "$RUN_OUT" "hookSpecificOutput"
assert_eq "H1: one state fetch" "$(url_count /api/state/example-project)" "1"
assert_eq "H1: one search" "$(url_count /api/search)" "1"
assert_eq "H1: the search query is exactly the prompt, nothing of the hook input around it" \
  "$(search_query)" "What did we decide about the config loader guard?"
assert_contains "H1: own log line" "$LOG" "cop-session-start ok sid=$SID"
assert_contains "H1: the inner state line" "$LOG" "session-start state project=example-project"
assert_contains "H1: the inner search line" "$LOG" "user-prompt-submit search rc=0 results=1 injected=1"

echo "=== H2: server unreachable ==="
H=$(fresh_home h2)
reset_calls unreachable
run_entry "$SS" "$H" "$(cop_stdin "$SS_FIX")"
MSG=$(injected "$RUN_OUT")
assert_eq "H2: exit 0" "$RUN_EXIT" "0"
assert_contains "H2: the captures-OFF banner is injected" "$MSG" "captures are OFF"
assert_contains "H2: the rubric is injected" "$MSG" "Memory routing"
assert_not_contains "H2: no state body" "$MSG" "STATE-BODY-MARKER"
# The probe found no server, so the search cannot succeed either: it would
# only hold the first prompt for its 10 s limit.
assert_eq "H2: no search call after an unreachable probe" "$(url_count /api/search)" "0"
LOG=$(cat "$H/.um/hook.log" 2>/dev/null || true)
assert_contains "H2: own log line says why" "$LOG" "cop-session-start ok sid=$SID search=skip-unreachable"

echo "=== H2b: stopped by a signal mid-run, the probe hand-off file is removed ==="
# Copilot stops a hook at its timeout; the entry script's own temp file must
# not be left behind.
H=$(fresh_home h2b)
reset_calls slow
H2B_TMP="$TMPDIR_ROOT/h2b-tmp"
mkdir -p "$H2B_TMP"
printf '%s' "$(cop_stdin "$SS_FIX")" > "$TMPDIR_ROOT/h2b-stdin"
env -u CLAUDE_CWD -u UM_ENDPOINT -u UM_COMPOSE_DIR HOME="$H" PATH="$MOCK_BIN:$PATH" TMPDIR="$H2B_TMP" \
  UM_SERVER_URL="http://mock.example:6335" UM_TOKEN_FILE="$H/.um/auth-token" \
  bash "$SS" < "$TMPDIR_ROOT/h2b-stdin" > "$TMPDIR_ROOT/h2b-out" 2>/dev/null &
H2B_PID=$!
for _ in $(seq 1 100); do
  [ -n "$(ls -A "$H2B_TMP" 2>/dev/null)" ] && break
  sleep 0.1
done
assert_contains "H2b: the hand-off file exists while the hook runs" "$(ls -A "$H2B_TMP")" "tmp"
kill -TERM "$H2B_PID" 2>/dev/null || true
H2B_RC=0
wait "$H2B_PID" || H2B_RC=$?
assert_eq "H2b: exit 0 after TERM" "$H2B_RC" "0"
assert_eq "H2b: one line of JSON after TERM" "$(cat "$TMPDIR_ROOT/h2b-out")" "{}"
assert_eq "H2b: no temp file left behind" "$(ls -A "$H2B_TMP")" ""

echo "=== H3: no endpoint configured ==="
H=$(fresh_home h3)
reset_calls
run_entry "$SS" "$H" "$(cop_stdin "$SS_FIX")" 0
MSG=$(injected "$RUN_OUT")
assert_eq "H3: exit 0" "$RUN_EXIT" "0"
assert_contains "H3: the rubric is injected" "$MSG" "Memory routing"
assert_not_contains "H3: no state body" "$MSG" "STATE-BODY-MARKER"
assert_eq "H3: no network call" "$(call_count)" "0"

echo "=== H4: unusable input ==="
H=$(fresh_home h4)
for script in "$SS" "$ST" "$SE"; do
  name=$(basename "$script" .sh)
  for case_ in "empty-stdin|" "empty-stdin|   	  " "bad-stdin|this is not json" "bad-stdin|[1,2]" \
               'no-workspace|{"sessionId":"s1"}' 'no-workspace|{"sessionId":"s1","cwd":"  "}'; do
    reason="${case_%%|*}"; input="${case_#*|}"
    rm -f "$H/.um/hook.log"
    reset_calls
    run_entry "$script" "$H" "$input"
    # A here-string adds a newline, so "empty" stdin is one blank line.
    assert_eq "H4: $name $reason exit 0" "$RUN_EXIT" "0"
    assert_eq "H4: $name $reason prints {}" "$RUN_OUT" "{}"
    assert_eq "H4: $name $reason logs one skip line" "$(grep -c "$name skip=$reason" "$H/.um/hook.log" 2>/dev/null)" "1"
    if [ "$name" = "cop-stop" ] && [ "$reason" != "no-workspace" ]; then
      assert_eq "H4: $name $reason sends one anomaly report" "$(url_count /api/capture-anomaly)" "1"
      assert_eq "H4: $name $reason makes no other call" "$(call_count)" "1"
      assert_eq "H4: $name $reason names the reason and no project" "$(cat "$CAP_DIR/body_1" 2>/dev/null)" "{\"reason\":\"$reason\"}"
    else
      assert_eq "H4: $name $reason makes no network call" "$(call_count)" "0"
    fi
  done
done

echo "=== H4b: stop with no python ==="
NOPY_BIN="$TMPDIR_ROOT/nopy_bin"
mkdir -p "$NOPY_BIN"
for stub in py python3 python; do
  printf '#!/bin/bash\nexit 1\n' > "$NOPY_BIN/$stub"
  chmod +x "$NOPY_BIN/$stub"
done
H=$(fresh_home h4b)
reset_calls
H4B_STDIN=$(cop_stdin "$ST_FIX" "$NO_TRANSCRIPT")
RUN_EXIT=0
RUN_OUT=$(env -u CLAUDE_CWD -u UM_ENDPOINT -u UM_COMPOSE_DIR HOME="$H" PATH="$NOPY_BIN:$MOCK_BIN:$PATH" \
  UM_SERVER_URL="http://mock.example:6335" UM_TOKEN_FILE="$H/.um/auth-token" \
  bash "$ST" <<< "$H4B_STDIN" 2>/dev/null) || RUN_EXIT=$?
assert_eq "H4b: exit 0" "$RUN_EXIT" "0"
assert_eq "H4b: prints {}" "$RUN_OUT" "{}"
assert_eq "H4b: sends one anomaly report" "$(url_count /api/capture-anomaly)" "1"
assert_eq "H4b: names the reason and no project" "$(cat "$CAP_DIR/body_1" 2>/dev/null)" '{"reason":"no-python"}'
assert_contains "H4b: logs that the report was sent" "$(cat "$H/.um/hook.log" 2>/dev/null)" "cop-stop skip=no-python signal=sent"

echo "=== H5: a prompt too short to search ==="
H=$(fresh_home h5)
reset_calls
run_entry "$SS" "$H" "$(cop_stdin "$SS_FIX" "" "hey")"
MSG=$(injected "$RUN_OUT")
assert_contains "H5: the state body is injected" "$MSG" "STATE-BODY-MARKER"
assert_eq "H5: no search call" "$(url_count /api/search)" "0"

echo "=== H6: no usable prompt ==="
for p in --no-prompt "" "   "; do
  H=$(fresh_home "h6_$RANDOM")
  reset_calls
  run_entry "$SS" "$H" "$(cop_stdin "$SS_FIX" "" "$p")"
  MSG=$(injected "$RUN_OUT")
  assert_contains "H6: state injected for prompt '${p}'" "$MSG" "STATE-BODY-MARKER"
  assert_eq "H6: NO call to /api/search for prompt '${p}'" "$(url_count /api/search)" "0"
  assert_eq "H6: the state fetch still ran for prompt '${p}'" "$(url_count /api/state/)" "1"
done

echo "=== H7: the same session fired twice (resume) ==="
H=$(fresh_home h7)
reset_calls
STDIN=$(cop_stdin "$SS_FIX")
run_entry "$SS" "$H" "$STDIN"
run_entry "$SS" "$H" "${STDIN/\"source\": \"new\"/\"source\": \"resume\"}"
MSG=$(injected "$RUN_OUT")
assert_eq "H7: the search ran once across two fires" "$(url_count /api/search)" "1"
assert_contains "H7: the second fire still injects the state" "$MSG" "STATE-BODY-MARKER"
assert_not_contains "H7: the second fire injects no search section" "$MSG" "Relevant from your memory"

echo "=== H8: the search call fails ==="
H=$(fresh_home h8)
reset_calls search-down
run_entry "$SS" "$H" "$(cop_stdin "$SS_FIX")"
MSG=$(injected "$RUN_OUT")
assert_eq "H8: exit 0" "$RUN_EXIT" "0"
assert_eq "H8: the search was attempted" "$(url_count /api/search)" "1"
assert_contains "H8: the state body is still injected" "$MSG" "STATE-BODY-MARKER"
assert_not_contains "H8: no search section" "$MSG" "Relevant from your memory"

echo "=== H9: an inner hook that fails ==="
# shellcheck disable=SC2016  # $$ is expanded by the stub, not here
for how in "exit 1" 'kill -9 $$'; do
  TREE="$TMPDIR_ROOT/tree_$RANDOM"
  mkdir -p "$TREE"
  cp -R "$PLUGIN_ROOT/hooks" "$TREE/hooks"
  cp "$PLUGIN_ROOT/rubric.md" "$TREE/rubric.md" 2>/dev/null || true
  for inner in session-start.sh user-prompt-submit.sh stop.sh session-end.sh; do
    printf '#!/usr/bin/env bash\ncat >/dev/null\nprintf "partial-not-json"\n%s\n' "$how" > "$TREE/hooks/$inner"
  done
  H=$(fresh_home "h9_$RANDOM")
  reset_calls
  run_entry "$TREE/hooks/cop-session-start.sh" "$H" "$(cop_stdin "$SS_FIX")"
  assert_eq "H9: session start exits 0 when the inner hooks '$how'" "$RUN_EXIT" "0"
  assert_eq "H9: session start prints {} when the inner hooks '$how'" "$RUN_OUT" "{}"
  run_entry "$TREE/hooks/cop-stop.sh" "$H" "$(cop_stdin "$ST_FIX" "$NO_TRANSCRIPT")"
  assert_eq "H9: stop exits 0 when stop.sh '$how'" "$RUN_EXIT" "0"
  assert_eq "H9: stop prints {} when stop.sh '$how'" "$RUN_OUT" "{}"
  run_entry "$TREE/hooks/cop-session-end.sh" "$H" "$(cop_stdin "$SE_FIX")"
  assert_eq "H9: session end exits 0 when session-end.sh '$how'" "$RUN_EXIT" "0"
  assert_eq "H9: session end prints {} when session-end.sh '$how'" "$RUN_OUT" "{}"
done

echo "=== H10: stop ==="
H=$(fresh_home h10)
TP="$TMPDIR_ROOT/h10-events.jsonl"
cp "$FIXTURES/copilot-events-sample.jsonl" "$TP"
reset_calls
run_entry "$ST" "$H" "$(cop_stdin "$ST_FIX" "$(native_path "$TP")")"
LOG=$(cat "$H/.um/hook.log" 2>/dev/null)
assert_eq "H10: exit 0" "$RUN_EXIT" "0"
assert_eq "H10: stdout is exactly {}" "$RUN_OUT" "{}"
assert_eq "H10: one POST per turn of the fixture transcript" "$(append_count)" "4"
assert_contains "H10: the turns carry the cwd's project" "$(cat "$CAP_DIR/body_1" 2>/dev/null)" '"project": "example-project"'
assert_not_contains "H10: UM's own injection is not captured" "$(cat "$CAP_DIR"/body_* 2>/dev/null)" "INJECTED-STATE-MARKER"
assert_contains "H10: own log line" "$LOG" "cop-stop ok sid=$SID"
assert_contains "H10: the inner posted line" "$LOG" "stop posted http=200 n=4 project=example-project"
assert_eq "H10: the cursor file is named for the session" "$(cat "$H/.um/state/stop-cursor-$SID" 2>/dev/null)" "27"

H=$(fresh_home h10b)
reset_calls
printf '500' > "$CAP_DIR/post_code"
run_entry "$ST" "$H" "$(cop_stdin "$ST_FIX" "$(native_path "$TP")")"
assert_eq "H10: exit 0 when the server answers 500" "$RUN_EXIT" "0"
assert_eq "H10: stdout is {} when the server answers 500" "$RUN_OUT" "{}"
assert_contains "H10: the failure is in the log" "$(cat "$H/.um/hook.log" 2>/dev/null)" "stop error=http-500"

echo "=== H11: session end ==="
H=$(fresh_home h11)
reset_calls
run_entry "$SE" "$H" "$(cop_stdin "$SE_FIX")"
LOG=$(cat "$H/.um/hook.log" 2>/dev/null)
assert_eq "H11: exit 0" "$RUN_EXIT" "0"
assert_eq "H11: stdout is exactly {}" "$RUN_OUT" "{}"
assert_eq "H11: one checkpoint request" "$(url_count /api/checkpoint)" "1"
assert_eq "H11: accepted mode, the cwd's project" "$(body_of /api/checkpoint)" '{"project":"example-project","mode":"accepted"}'
assert_contains "H11: own log line" "$LOG" "cop-session-end ok sid=$SID"
assert_contains "H11: the inner accepted line" "$LOG" "session-end accepted project=example-project"

echo "=== H12: session end returns quickly ==="
H=$(fresh_home h12)
reset_calls
STDIN=$(cop_stdin "$SE_FIX")
T0=$("$PYBIN" -c 'import time; print(int(time.time()*1000))')
run_entry "$SE" "$H" "$STDIN"
T1=$("$PYBIN" -c 'import time; print(int(time.time()*1000))')
MS=$((T1 - T0))
echo "  (session end took ${MS} ms in this shell)"
if [ "$MS" -lt 1500 ]; then pass "H12: session end under 1.5 s against an immediate 202"
else fail "H12: session end under 1.5 s against an immediate 202" "${MS} ms"; fi

echo "=== P1: the bash commands in copilot-hooks.json ==="
# Copilot runs a hook's bash field with bash -c from the plugin root. It puts
# the root in place of ${CLAUDE_PLUGIN_ROOT} first (measured on Windows); the
# literal form, expanded by bash from the environment, is run too. The root
# holds a space. Stub entry scripts record their stdin and print a marker.
P1_ROOT="$TMPDIR_ROOT/cop plugin root"
mkdir -p "$P1_ROOT/hooks"
for s in cop-session-start.sh cop-stop.sh cop-session-end.sh; do
  printf '#!/usr/bin/env bash\ncat > "%s/stdin-%s"\nprintf "stub-%s"\n' "$TMPDIR_ROOT" "$s" "$s" > "$P1_ROOT/hooks/$s"
done
P1_ROWS=$("$PYBIN" -c '
import json, sys
sys.stdout.reconfigure(newline=chr(10))
with open(sys.argv[1], encoding="utf-8") as fh:
    for event, handlers in json.load(fh)["hooks"].items():
        print(event + chr(0x1f) + handlers[0]["bash"])
' "$(native_path "$SCRIPT_DIR/copilot-hooks.json")")
assert_eq "P1: three bash commands" "$(printf '%s\n' "$P1_ROWS" | grep -c .)" "3"
P1_PAYLOAD="$FIXTURES/copilot-session-start-stdin.json"
while IFS=$'\x1f' read -r event cmd; do
  [ -n "$event" ] || continue
  s=${cmd##*/hooks/}; s=${s%\"}
  for form in substituted literal; do
    rm -f "$TMPDIR_ROOT/stdin-$s"
    run_cmd=$cmd
    [ "$form" = literal ] || run_cmd=${cmd//\$\{CLAUDE_PLUGIN_ROOT\}/$P1_ROOT}
    out=$(cd "$P1_ROOT" && CLAUDE_PLUGIN_ROOT="$P1_ROOT" bash -c "$run_cmd" < "$P1_PAYLOAD")
    rc=$?
    if [ "$rc" = 0 ] && [ "$out" = "stub-$s" ] && cmp -s "$P1_PAYLOAD" "$TMPDIR_ROOT/stdin-$s"; then
      pass "P1: $event ($form): exit 0, stdin byte-exact, stdout back"
    else
      fail "P1: $event ($form): exit 0, stdin byte-exact, stdout back" "rc=$rc out='$out'"
    fi
  done
done <<< "$P1_ROWS"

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
