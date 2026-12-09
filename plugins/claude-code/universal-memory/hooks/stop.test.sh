#!/usr/bin/env bash
# hooks/stop.test.sh — tests for stop.sh v2 (#159 T3: transcript delta cursor
# → one POST per message to /api/append-turn).
#
# Run: bash stop.test.sh
# All tests must pass (exit 0 = pass, non-zero = fail).
#
# Scenarios (spec docs/plans/2026-07-16-cc-plugin-remote-spec.md §5):
#   S1.  Happy path — fixture stdin + fixture transcript ⇒ one POST per eligible
#        message with exact {project, content, role, timestamp} bodies; cursor
#        advances to the transcript's full line count.
#   S2.  A2 happy half — second fire on the same transcript ⇒ ZERO new POSTs.
#   S3.  A2 failure half — 5xx on POST #2 of 3 ⇒ cursor at last-acked (#1);
#        next fire against a healthy server sends exactly #2 and #3.
#   S4.  Delta-cap — >6 new eligible messages ⇒ exactly 6 POSTs +
#        skip=delta-capped; next fire sends the remainder.
#   S5.  Truncation — content >8192 bytes ⇒ POSTed content ≤8192 bytes,
#        skip=truncated logged, POST still made.
#   S6.  403 ⇒ no cursor advance, skip=writes-disabled logged, G7 stderr, exit 0.
#   S7.  Unreachable (curl transport failure) ⇒ error=http-000, G7 stderr, exit 0.
#   S8.  Skip rules — isMeta / isSidechain / system-reminder / tool_result /
#        thinking-only / type:system / synthetic isApiErrorMessage lines are
#        never POSTed (fixture lines 1,3,4,5,7,9,10,11).
#   S9.  Invalid session_id ⇒ skip=bad-session-id, no POSTs, no cursor file.
#   S10. Cursor age sweep — >7d-old cursor removed; fresh cursor kept;
#        invalid-named old file left alone (glob guard).
#   S11. stop_hook_active=true ⇒ exit 0, zero POSTs, skip=stop-hook-active.
#   S13. Project sanitization — cwd basename with invalid chars ⇒ [^A-Za-z0-9._-]
#        mapped to '-' client-side (server hard-fails unsanitized slugs).
#   S14. 401 (rotated token) ⇒ error=auth, no cursor advance, exit 0.
#   S15. 400 (input rejected) ⇒ error=input-invalid, no cursor advance, exit 0.
#   S16. No-cursor fallback window is 12 messages (spec: "last 6 exchanges"):
#        14 eligible ⇒ fire1 sends 6 + skip=delta-capped; fire2 the next 6.
#   S17. JSON-escaping round-trip — quotes/backslash/tab/newline survive
#        byte-exact through the POSTed body.
#   S18. Multibyte truncation — content straddling 8192 bytes stays valid
#        UTF-8 and ≤8192 bytes.
#   S19. Missing transcript file ⇒ skip=no-transcript + ONE anomaly
#        self-report POST (#267; body carries reason + sanitized project).
#
# #267 additions (S2 and S19 were MIGRATED to per-URL counts — an anomalous
# fire now emits exactly one /api/capture-anomaly POST and zero append-turns):
#   S21. empty-delta split: cursor==total ⇒ stalled; grew-all-filtered ⇒
#        filtered (cursor still advances, END semantics unchanged);
#        zero-byte ⇒ stalled; replaced-shorter ⇒ stalled + cursor rewind;
#        injected isMeta turn + thinking/tool_use-only reply ⇒ nontext
#        (benign, no signal); unknown block type or no injected record ⇒
#        still filtered.
#   S22. Benign guards (stop-hook-active, bad-session-id) post NOTHING.
#   S23. signal= token map per HTTP code (404⇒server-too-old, 429⇒http-429,
#        000⇒http-000, 403⇒writes-disabled, 401⇒auth, 400⇒input-invalid,
#        5xx⇒http-<code>, 2xx⇒sent) — codes-file invariant: an anomalous
#        fire's signal POST is always global call index 1.
#   S24. no-python still reports (helper is pure bash+curl; pre-project site
#        omits the project field; exit 0 under the hook's real set -u).
#   S26. empty-stdin + bad-stdin self-report, exit 0 under set -u.
#   S27. SHAPE tripwire: EMPTY arm stubbed out of a tree-copy ⇒ still exit 0
#        with the conservative stalled default (never an unbound-var crash).
#   S28. Hostile cwd basename ($, space, backtick) ⇒ well-formed signal body
#        carrying the SANITIZED slug (the sanitize-at-assignment hoist).

#   S29. Codex CLI rollout (2026-09-07): the SAME hook captures a Codex session
#        — response_item/message user+assistant records ⇒ POSTs with the same
#        bodies; developer-role hook context, Codex's <recommended_plugins>
#        advert, reasoning / function_call items, event_msg duplicates and a
#        <system-reminder> block are never POSTed; cursor lands on the last line.
#   S30. Second fire on the unchanged rollout ⇒ zero new append-turn POSTs.
#   S31. 429 then 200 on an append POST ⇒ um-api.sh retries once, nothing lost.
#   S32. Antigravity CLI transcript (2026-11-09): the SAME hook captures an
#        Antigravity session — the user's text out of its <USER_REQUEST>
#        wrapper, text replies, created_at as timestamp; injected system
#        messages, tool steps, tool results and an invoked skill's body are
#        never POSTed.
#   S33. Second fire on the unchanged Antigravity transcript ⇒ zero new POSTs.
#   S34. A delta of only tool records ⇒ skip=empty-delta-filtered + a signal.
#   S35. Wrapper edge shapes: no wrapper, an unknown trailer, a closing tag at
#        the end of the content.
#   S36. Unknown Antigravity wrapper shapes fail toward less text.
#   S37. GitHub Copilot events.jsonl (CLI 1.0.83, 2026-12-02): the SAME hook
#        captures a Copilot session — typed user.message content and final
#        assistant.message replies, record timestamps; hook.* records (UM's own
#        injection), system.message, tool.*, model.*, transformedContent,
#        commentary-phase and sub-agent replies, skill and autopilot user
#        messages are never POSTed.
#   S38. Second fire on the unchanged Copilot transcript ⇒ zero new POSTs.
#   S39. A cursor after the first turn (a resumed session appends to the same
#        file) ⇒ only the resumed turn is sent.
#   S40. A Copilot delta of only hook.* and tool.* records ⇒
#        skip=empty-delta-filtered + a signal.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STOP="$SCRIPT_DIR/stop.sh"
FIXTURES="$SCRIPT_DIR/fixtures"

# ---------------------------------------------------------------------------
# Test harness (house style: inline helpers)
# ---------------------------------------------------------------------------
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

assert_file_exists() {
  local name="$1" path="$2"
  if [ -f "$path" ]; then pass "$name"
  else fail "$name" "file not found: $path"; fi
}

assert_file_missing() {
  local name="$1" path="$2"
  if [ ! -f "$path" ]; then pass "$name"
  else fail "$name" "file should not exist: $path"; fi
}

# ---------------------------------------------------------------------------
# Environment probes + isolation setup
# ---------------------------------------------------------------------------
TMPDIR_ROOT=$(mktemp -d)
trap 'rm -rf "$TMPDIR_ROOT"' EXIT

# Resolve the same interpreter the hook will (py → python3 → python). Needed
# to build stdin JSON / synthetic transcripts with correct escaping.
PYBIN=""
for _c in py python3 python; do
  if command -v "$_c" >/dev/null 2>&1 && "$_c" -c '' >/dev/null 2>&1; then
    PYBIN="$_c"; break
  fi
done
if [ -z "$PYBIN" ]; then
  echo "SKIP: no working python interpreter — stop.sh tests need one" >&2
  exit 1
fi

# Convert a bash path to the platform-native shape (what Claude Code actually
# puts in transcript_path on Windows). No-op on Linux CI.
native_path() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"
  else printf '%s' "$1"; fi
}

# make_dir_link <target_dir> <link> — a link to a directory: a symlink, or on
# Windows, where Git Bash's `ln -s` copies instead, a junction (no privilege
# needed). rc 1 where neither can be made.
make_dir_link() {
  local target="$1" link="$2"
  if ln -s "$target" "$link" 2>/dev/null && [ -L "$link" ]; then return 0; fi
  rm -rf "$link"
  command -v cygpath >/dev/null 2>&1 || return 1
  cmd //c mklink //J "$(cygpath -w "$link")" "$(cygpath -w "$target")" >/dev/null 2>&1 || return 1
  [ -d "$link" ]
}

MOCK_BIN="$TMPDIR_ROOT/mock_bin"
CAP_DIR="$TMPDIR_ROOT/captured"
mkdir -p "$MOCK_BIN" "$CAP_DIR"

# Mock curl: captures the URL and -d body of every call to $CAP_DIR/url_N +
# $CAP_DIR/body_N, then answers with the HTTP code from line N of
# $CAP_DIR/codes (default 200). Code 000 simulates a transport failure
# (exit 7, no output). Counter at $CAP_DIR/count.
cat > "$MOCK_BIN/curl" <<MOCK_EOF
#!/usr/bin/env bash
CAP_DIR="$CAP_DIR"
MOCK_EOF
cat >> "$MOCK_BIN/curl" <<'MOCK_EOF'
count=$(cat "$CAP_DIR/count" 2>/dev/null || echo 0)
count=$((count + 1))
echo "$count" > "$CAP_DIR/count"

url=""; body=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-d" ]; then body="$arg"; fi
  case "$arg" in
    http://*|https://*) url="$arg" ;;
  esac
  prev="$arg"
done
printf '%s' "$url"  > "$CAP_DIR/url_$count"
printf '%s' "$body" > "$CAP_DIR/body_$count"

code=$(sed -n "${count}p" "$CAP_DIR/codes" 2>/dev/null)
[ -n "$code" ] || code=200
if [ "$code" = "000" ]; then
  exit 7
fi
printf '{"ok":true}\n__UM_HTTP_CODE__%s' "$code"
case "$code" in
  2[0-9][0-9]) exit 0 ;;
  *) exit 0 ;;  # real curl exits 0 on HTTP errors without -f
esac
MOCK_EOF
chmod +x "$MOCK_BIN/curl"

# reset_calls [codes...] — clear captured calls and set the per-call HTTP
# code sequence (one code per line; calls past the list get 200).
reset_calls() {
  rm -f "$CAP_DIR"/url_* "$CAP_DIR"/body_* "$CAP_DIR/count" "$CAP_DIR/codes"
  local c
  for c in "$@"; do echo "$c" >> "$CAP_DIR/codes"; done
}

call_count() { cat "$CAP_DIR/count" 2>/dev/null || echo 0; }

# #267 per-URL counters (continuity.sh append_post_count precedent): the
# global call_count() can no longer distinguish capture traffic from the
# anomaly self-report POSTs — anomalous fires now emit exactly one
# /api/capture-anomaly POST and zero /api/append-turn POSTs.
# CONTRACT NOTE: continuity.sh's same-named helper additionally excludes
# '{}' G7-probe bodies; stop.sh never posts probes, so this suite's version
# deliberately has no body filter — do not copy assertions between the two
# suites without accounting for that difference.
_url_post_count() {
  local needle="$1" n=0 f
  for f in "$CAP_DIR"/url_*; do
    [ -f "$f" ] || continue
    case "$(cat "$f")" in *"$needle"*) n=$((n+1)) ;; esac
  done
  printf '%s' "$n"
}
append_post_count() { _url_post_count "/api/append-turn"; }
signal_post_count() { _url_post_count "/api/capture-anomaly"; }

# fresh_home <name> → prints a new isolated HOME path
fresh_home() {
  local d="$TMPDIR_ROOT/home_$1"
  mkdir -p "$d"
  printf '%s' "$d"
}

# make_stdin <session_id> <transcript_path(native)> <cwd(native)> [stop_hook_active]
make_stdin() {
  "$PYBIN" -c '
import json, sys
print(json.dumps({
    "session_id": sys.argv[1],
    "transcript_path": sys.argv[2],
    "cwd": sys.argv[3],
    "permission_mode": "default",
    "hook_event_name": "Stop",
    "stop_hook_active": sys.argv[4] == "true",
}))' "$1" "$2" "$3" "${4:-false}"
}

# run_stop <home> <stdin_json> — run stop.sh isolated; mock curl first on
# PATH, deterministic endpoint, no token file. stdout+stderr → $RUN_OUT,
# exit code → $RUN_EXIT.
run_stop() {
  local home="$1" stdin_json="$2"
  RUN_EXIT=0
  RUN_OUT=$(HOME="$home" PATH="$MOCK_BIN:$PATH" \
    UM_SERVER_URL="http://mock.example:6335" \
    UM_TOKEN_FILE="$home/.um/auth-token" \
    bash "$STOP" <<< "$stdin_json" 2>&1) || RUN_EXIT=$?
}

# body_field <n> <field> — extract a field from captured body N as text.
body_field() {
  "$PYBIN" -c '
import json, sys
# C8: Windows python writes LF as CRLF on a pipe; emit the field byte-exact so a
# multi-line content assert compares the body, not the platform newline.
sys.stdout.reconfigure(newline=chr(10))
with open(sys.argv[1], encoding="utf-8") as fh:
    b = json.load(fh)
v = b.get(sys.argv[2])
sys.stdout.write("" if v is None else str(v))' "$CAP_DIR/body_$1" "$2"
}

# write_transcript <path> <n_eligible> [content_prefix] — synthesize a
# transcript with n alternating user/assistant eligible messages (one JSONL
# line each, no filler lines).
write_transcript() {
  "$PYBIN" -c '
import json, sys
path, n = sys.argv[1], int(sys.argv[2])
prefix = sys.argv[3] if len(sys.argv) > 3 else "msg"
with open(path, "w", encoding="utf-8") as fh:
    for i in range(1, n + 1):
        role = "user" if i % 2 == 1 else "assistant"
        e = {
            "parentUuid": None, "isSidechain": False, "type": role,
            "message": {"role": role, "content": f"{prefix}-{i} content"},
            "uuid": f"u-{i}", "timestamp": f"2026-07-17T14:{i:02d}:00.000Z",
            "sessionId": "s", "version": "2.1.193", "cwd": "/tmp/p",
        }
        fh.write(json.dumps(e) + "\n")' "$1" "$2" "${3:-msg}"
}

FIXTURE_TRANSCRIPT="$FIXTURES/transcript-sample.jsonl"
SID="e5f1a2b3-0000-4000-8000-000000000001"

# ===========================================================================
# S1: Happy path — fixture transcript ⇒ 4 POSTs with exact bodies + cursor
# ===========================================================================
echo "=== S1: happy path (fixture transcript) ==="
H=$(fresh_home s1)
TP="$TMPDIR_ROOT/s1-transcript.jsonl"
cp "$FIXTURE_TRANSCRIPT" "$TP"
CWD_N="$TMPDIR_ROOT/example-project"; mkdir -p "$CWD_N/.git"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")

reset_calls
run_stop "$H" "$STDIN"

assert_eq "S1: exit 0" "$RUN_EXIT" "0"
assert_eq "S1: exactly 5 POSTs (fixture eligible lines 2,6,8,12,13)" "$(call_count)" "5"
assert_contains "S1: POSTs target /api/append-turn" "$(cat "$CAP_DIR/url_1" 2>/dev/null)" "http://mock.example:6335/api/append-turn"

assert_eq "S1: body1 role=user"       "$(body_field 1 role)" "user"
assert_eq "S1: body1 project"         "$(body_field 1 project)" "example-project"
assert_eq "S1: body1 content"         "$(body_field 1 content)" "Please review the config loader and fix the failing test in server/test."
assert_eq "S1: body1 timestamp"       "$(body_field 1 timestamp)" "2026-07-17T14:00:00.100Z"
assert_eq "S1: body2 role=assistant"  "$(body_field 2 role)" "assistant"
assert_eq "S1: body2 content (text block only, no tool_use)" "$(body_field 2 content)" "Let me read the config loader first."
assert_eq "S1: body3 role=assistant"  "$(body_field 3 role)" "assistant"
assert_contains "S1: body3 content"   "$(body_field 3 content)" "The config loader does not handle a missing file."
assert_eq "S1: body4 role=user"       "$(body_field 4 role)" "user"
assert_eq "S1: body4 content (blocks-array user text)" "$(body_field 4 content)" "Great, now also add a unit test for the missing-file guard."
assert_eq "S1: body5 keeps ONLY the real block of a mixed reminder+text line" \
  "$(body_field 5 content)" "Also bump the CHANGELOG for the guard fix."

CURSOR_FILE="$H/.um/state/stop-cursor-$SID"
assert_file_exists "S1: cursor file created" "$CURSOR_FILE"
assert_eq "S1: cursor at transcript end (13 lines)" "$(cat "$CURSOR_FILE" 2>/dev/null)" "13"
assert_contains "S1: hook.log records posted" "$(cat "$H/.um/hook.log" 2>/dev/null)" "posted http=200 n=5"

# ===========================================================================
# S2: A2 happy half — second fire, same transcript ⇒ zero new POSTs
# ===========================================================================
echo "=== S2: A2 happy half (no dup across fires) ==="
# #267 migration (round-3 audit): a second fire on an unchanged transcript
# IS an empty-delta fire (cursor == total), so it now self-reports exactly
# one /api/capture-anomaly POST — and still ZERO append-turn POSTs (the
# no-dup contract this test pins).
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S2: exit 0" "$RUN_EXIT" "0"
assert_eq "S2: zero append-turn POSTs on unchanged transcript" "$(append_post_count)" "0"
assert_eq "S2: exactly one anomaly self-report" "$(signal_post_count)" "1"
# Total re-pinned (review catch — dropping it would let a stray POST to a
# THIRD endpoint pass): the signal POST is the fire's ONLY wire traffic.
assert_eq "S2: total wire traffic is exactly the one signal POST" "$(call_count)" "1"
assert_eq "S2: cursor unchanged" "$(cat "$CURSOR_FILE" 2>/dev/null)" "13"
assert_contains "S2: split reason + signal token logged" "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=empty-delta-stalled signal=sent"

# ===========================================================================
# S3: A2 failure half — 5xx on POST #2 of 3 ⇒ resend exactly the remainder
# ===========================================================================
echo "=== S3: A2 failure half (mid-delta 5xx) ==="
H=$(fresh_home s3)
TP="$TMPDIR_ROOT/s3-transcript.jsonl"
write_transcript "$TP" 3 "s3"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
CURSOR_FILE="$H/.um/state/stop-cursor-$SID"
mkdir -p "$H/.um/state"
printf '0' > "$CURSOR_FILE"   # delta mode from the start of the file

reset_calls 200 500
run_stop "$H" "$STDIN"
assert_eq "S3: exit 0 despite mid-delta failure" "$RUN_EXIT" "0"
assert_eq "S3: stops on first failure (2 calls, not 3)" "$(call_count)" "2"
assert_eq "S3: cursor at last-acked message (#1 = line 1)" "$(cat "$CURSOR_FILE" 2>/dev/null)" "1"
assert_contains "S3: hook.log records error=http-500" "$(cat "$H/.um/hook.log" 2>/dev/null)" "error=http-500"

# next fire, healthy server ⇒ exactly #2 and #3, no dup of #1
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S3: retry fire exit 0" "$RUN_EXIT" "0"
assert_eq "S3: retry sends exactly the 2 unacked messages" "$(call_count)" "2"
assert_eq "S3: retry body1 = message #2" "$(body_field 1 content)" "s3-2 content"
assert_eq "S3: retry body2 = message #3" "$(body_field 2 content)" "s3-3 content"
assert_eq "S3: cursor at transcript end after retry" "$(cat "$CURSOR_FILE" 2>/dev/null)" "3"

# ===========================================================================
# S3b: a last line still being written (no newline, not yet JSON) is not
# counted into the cursor, so the next fire reads it whole. A host can append
# while the stop hook reads (Copilot runs hooks while the user keeps typing).
# ===========================================================================
echo "=== S3b: half-written last line is read on the next fire ==="
H=$(fresh_home s3b)
FULL="$TMPDIR_ROOT/s3b-full.jsonl"
TP="$TMPDIR_ROOT/s3b-transcript.jsonl"
write_transcript "$FULL" 4 "s3b"
{ head -n 2 "$FULL"; sed -n 3p "$FULL" | head -c 40; } > "$TP"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
CURSOR_FILE="$H/.um/state/stop-cursor-$SID"
mkdir -p "$H/.um/state"
printf '0' > "$CURSOR_FILE"
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S3b: the two whole lines are sent" "$(call_count)" "2"
assert_eq "S3b: cursor stops before the half-written line" "$(cat "$CURSOR_FILE" 2>/dev/null)" "2"
cp "$FULL" "$TP"
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S3b: next fire sends the finished line and the one after" "$(call_count)" "2"
assert_eq "S3b: body1 = the once half-written message" "$(body_field 1 content)" "s3b-3 content"
assert_eq "S3b: cursor at transcript end" "$(cat "$CURSOR_FILE" 2>/dev/null)" "4"

# S3c: a whole last record with no trailing newline still counts (only a line
# that is not yet JSON is held back).
echo "=== S3c: whole last record without a newline is read ==="
H=$(fresh_home s3c)
write_transcript "$FULL" 2 "s3c"
printf '%s' "$(cat "$FULL")" > "$TP"
CURSOR_FILE="$H/.um/state/stop-cursor-$SID"
mkdir -p "$H/.um/state"
printf '0' > "$CURSOR_FILE"
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S3c: both records sent" "$(call_count)" "2"
assert_eq "S3c: cursor at transcript end" "$(cat "$CURSOR_FILE" 2>/dev/null)" "2"

# ===========================================================================
# S4: Delta-cap — 8 new eligible messages ⇒ 6 POSTs + remainder next fire
# ===========================================================================
echo "=== S4: delta-cap (max 6 per fire) ==="
H=$(fresh_home s4)
TP="$TMPDIR_ROOT/s4-transcript.jsonl"
write_transcript "$TP" 8 "s4"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
CURSOR_FILE="$H/.um/state/stop-cursor-$SID"
mkdir -p "$H/.um/state"
printf '0' > "$CURSOR_FILE"

reset_calls
run_stop "$H" "$STDIN"
assert_eq "S4: exit 0" "$RUN_EXIT" "0"
assert_eq "S4: exactly 6 POSTs" "$(call_count)" "6"
assert_eq "S4: oldest-first (body1 = msg 1)" "$(body_field 1 content)" "s4-1 content"
assert_eq "S4: body6 = msg 6" "$(body_field 6 content)" "s4-6 content"
assert_contains "S4: skip=delta-capped logged with dropped count" "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=delta-capped dropped=2"
assert_eq "S4: cursor at last acked (line 6), not transcript end" "$(cat "$CURSOR_FILE" 2>/dev/null)" "6"

reset_calls
run_stop "$H" "$STDIN"
assert_eq "S4: next fire sends the 2-remainder" "$(call_count)" "2"
assert_eq "S4: remainder body1 = msg 7" "$(body_field 1 content)" "s4-7 content"
assert_eq "S4: remainder body2 = msg 8" "$(body_field 2 content)" "s4-8 content"
assert_eq "S4: cursor at transcript end" "$(cat "$CURSOR_FILE" 2>/dev/null)" "8"

# ===========================================================================
# S5: Truncation — >8192-byte content POSTed at ≤8192 bytes + skip=truncated
# ===========================================================================
echo "=== S5: truncation (>8192 bytes) ==="
H=$(fresh_home s5)
TP="$TMPDIR_ROOT/s5-transcript.jsonl"
"$PYBIN" -c '
import json, sys
e = {"isSidechain": False, "type": "user",
     "message": {"role": "user", "content": "X" * 9000},
     "timestamp": "2026-07-17T14:00:00.000Z"}
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    fh.write(json.dumps(e) + "\n")' "$TP"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")

reset_calls
run_stop "$H" "$STDIN"
assert_eq "S5: exit 0" "$RUN_EXIT" "0"
assert_eq "S5: still POSTs the truncated message" "$(call_count)" "1"
S5_LEN=$("$PYBIN" -c '
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    b = json.load(fh)
print(len(b["content"].encode("utf-8")))' "$CAP_DIR/body_1")
if [ "$S5_LEN" -le 8192 ] && [ "$S5_LEN" -gt 8000 ]; then
  pass "S5: content truncated to ≤8192 bytes (got $S5_LEN)"
else
  fail "S5: content truncated to ≤8192 bytes" "got $S5_LEN"
fi
assert_contains "S5: skip=truncated logged" "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=truncated"

# ===========================================================================
# S6: 403 ⇒ no cursor advance, skip=writes-disabled, G7 stderr, exit 0
# ===========================================================================
echo "=== S6: 403 writes-disabled ==="
H=$(fresh_home s6)
TP="$TMPDIR_ROOT/s6-transcript.jsonl"
write_transcript "$TP" 2 "s6"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
CURSOR_FILE="$H/.um/state/stop-cursor-$SID"
mkdir -p "$H/.um/state"
printf '0' > "$CURSOR_FILE"

reset_calls 403
run_stop "$H" "$STDIN"
assert_eq "S6: exit 0" "$RUN_EXIT" "0"
assert_eq "S6: stops after the 403 (1 call)" "$(call_count)" "1"
assert_eq "S6: cursor NOT advanced" "$(cat "$CURSOR_FILE" 2>/dev/null)" "0"
assert_contains "S6: skip=writes-disabled logged" "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=writes-disabled"
assert_contains "S6: G7 writes-disabled message on stderr" "$RUN_OUT" "captures are OFF"

# ===========================================================================
# S7: Unreachable ⇒ error=http-000, G7 stderr, exit 0
# ===========================================================================
echo "=== S7: unreachable (transport failure) ==="
H=$(fresh_home s7)
TP="$TMPDIR_ROOT/s7-transcript.jsonl"
write_transcript "$TP" 1 "s7"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
CURSOR_FILE="$H/.um/state/stop-cursor-$SID"
mkdir -p "$H/.um/state"
printf '0' > "$CURSOR_FILE"

reset_calls 000
run_stop "$H" "$STDIN"
assert_eq "S7: exit 0" "$RUN_EXIT" "0"
assert_eq "S7: cursor NOT advanced" "$(cat "$CURSOR_FILE" 2>/dev/null)" "0"
assert_contains "S7: error=http-000 logged" "$(cat "$H/.um/hook.log" 2>/dev/null)" "error=http-000"
assert_contains "S7: G7 unreachable message on stderr" "$RUN_OUT" "server unreachable at"

# ===========================================================================
# S8: Skip rules — ineligible fixture lines never POSTed
# ===========================================================================
echo "=== S8: skip rules (fixture ineligible lines) ==="
H=$(fresh_home s8)
TP="$TMPDIR_ROOT/s8-transcript.jsonl"
cp "$FIXTURE_TRANSCRIPT" "$TP"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")

reset_calls
run_stop "$H" "$STDIN"
S8_ALL=$(cat "$CAP_DIR"/body_* 2>/dev/null)
assert_eq "S8: exactly 5 POSTs (nothing ineligible leaks)" "$(call_count)" "5"
assert_not_contains "S8: isMeta skill injection skipped (line 3)" "$S8_ALL" "Injected skill body text"
assert_not_contains "S8: system-reminder content skipped (line 4)" "$S8_ALL" "injected reminder about context state"
assert_not_contains "S8: thinking-only assistant skipped (line 5)" "$S8_ALL" "Scrubbed thinking text"
assert_not_contains "S8: tool_result user line skipped (line 7)" "$S8_ALL" "loadConfig"
assert_not_contains "S8: isSidechain skipped (line 9)" "$S8_ALL" "Subagent task prompt text"
assert_not_contains "S8: synthetic api-error assistant skipped (line 11)" "$S8_ALL" "API Error: 529"
assert_not_contains "S8: reminder block of mixed line dropped (line 13)" "$S8_ALL" "Mixed-line reminder block"
assert_contains "S8: real block of mixed line kept (line 13)" "$S8_ALL" "Also bump the CHANGELOG"

# ===========================================================================
# S9: Invalid session_id ⇒ skip=bad-session-id, no POSTs, no path use
# ===========================================================================
echo "=== S9: invalid session_id ==="
H=$(fresh_home s9)
TP="$TMPDIR_ROOT/s9-transcript.jsonl"
write_transcript "$TP" 1 "s9"
STDIN=$(make_stdin "../../evil path" "$(native_path "$TP")" "$(native_path "$CWD_N")")

reset_calls
run_stop "$H" "$STDIN"
assert_eq "S9: exit 0" "$RUN_EXIT" "0"
assert_eq "S9: zero POSTs" "$(call_count)" "0"
S9_CURSORS=$(find "$H/.um/state" -type f 2>/dev/null | wc -l | tr -d ' ')
assert_eq "S9: no cursor file written anywhere" "$S9_CURSORS" "0"
assert_contains "S9: skip=bad-session-id logged" "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=bad-session-id"

# ===========================================================================
# S10: Cursor age sweep — old removed, fresh kept, invalid-named left alone
# ===========================================================================
echo "=== S10: cursor age sweep (>7d) ==="
H=$(fresh_home s10)
mkdir -p "$H/.um/state"
OLD_TS=$(( $(date +%s) - 8 * 86400 ))
OLD_CURSOR="$H/.um/state/stop-cursor-old-session-1234"
FRESH_CURSOR="$H/.um/state/stop-cursor-fresh-session-5678"
INVALID_OLD="$H/.um/state/stop-cursor-bad name!"
printf '5' > "$OLD_CURSOR";   touch -d "@$OLD_TS" "$OLD_CURSOR"
printf '5' > "$FRESH_CURSOR"
printf '5' > "$INVALID_OLD";  touch -d "@$OLD_TS" "$INVALID_OLD"

TP="$TMPDIR_ROOT/s10-transcript.jsonl"
write_transcript "$TP" 1 "s10"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
reset_calls
run_stop "$H" "$STDIN"

assert_file_missing "S10: >7d-old cursor swept" "$OLD_CURSOR"
assert_file_exists  "S10: fresh cursor kept" "$FRESH_CURSOR"
assert_file_exists  "S10: invalid-named old file untouched (glob guard)" "$INVALID_OLD"

# S10b: the sweep's cost does not grow with the number of cursor files: one
# find for the whole directory, not one per file (~40 ms a spawn on Windows,
# and every host's sessions add cursor files to the same directory).
echo "=== S10b: cursor age sweep is one find, whatever the file count ==="
H=$(fresh_home s10b)
mkdir -p "$H/.um/state"
for i in 1 2 3 4 5 6 7 8; do
  printf '5' > "$H/.um/state/stop-cursor-old-$i";   touch -d "@$OLD_TS" "$H/.um/state/stop-cursor-old-$i"
  printf '5' > "$H/.um/state/stop-cursor-fresh-$i"
done
FIND_BIN="$TMPDIR_ROOT/s10b-find-bin"
mkdir -p "$FIND_BIN"
REAL_FIND=$(command -v find)
printf '#!/usr/bin/env bash\necho x >> "%s/find-calls"\nexec "%s" "$@"\n' "$TMPDIR_ROOT" "$REAL_FIND" > "$FIND_BIN/find"
chmod +x "$FIND_BIN/find"
rm -f "$TMPDIR_ROOT/find-calls"
TP="$TMPDIR_ROOT/s10b-transcript.jsonl"
write_transcript "$TP" 1 "s10b"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
reset_calls
RUN_EXIT=0
RUN_OUT=$(HOME="$H" PATH="$FIND_BIN:$MOCK_BIN:$PATH" \
  UM_SERVER_URL="http://mock.example:6335" \
  UM_TOKEN_FILE="$H/.um/auth-token" \
  bash "$STOP" <<< "$STDIN" 2>&1) || RUN_EXIT=$?
S10B_FINDS=$(wc -l < "$TMPDIR_ROOT/find-calls" 2>/dev/null | tr -d ' ')
assert_eq "S10b: exit 0" "$RUN_EXIT" "0"
assert_eq "S10b: one find for 16 cursor files" "${S10B_FINDS:-0}" "1"
S10B_LEFT=$(find "$H/.um/state" -name 'stop-cursor-old-*' | wc -l | tr -d ' ')
assert_eq "S10b: every >7d-old cursor swept" "$S10B_LEFT" "0"
S10B_KEPT=$(find "$H/.um/state" -name 'stop-cursor-fresh-*' | wc -l | tr -d ' ')
assert_eq "S10b: every fresh cursor kept" "$S10B_KEPT" "8"

# S10c: the sweep still runs when ~/.um/state is itself a link to a directory
# (a symlink, or a junction on Windows). find does not follow a link named as
# its start folder unless the path ends in a slash, so the one-find sweep saw
# an empty directory there and old cursors were never removed.
echo "=== S10c: cursor age sweep when ~/.um/state is a link ==="
H=$(fresh_home s10c)
mkdir -p "$H/.um" "$H/state-real"
if make_dir_link "$H/state-real" "$H/.um/state"; then
  printf '5' > "$H/state-real/stop-cursor-old-linked";   touch -d "@$OLD_TS" "$H/state-real/stop-cursor-old-linked"
  printf '5' > "$H/state-real/stop-cursor-fresh-linked"
  TP="$TMPDIR_ROOT/s10c-transcript.jsonl"
  write_transcript "$TP" 1 "s10c"
  STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
  reset_calls
  run_stop "$H" "$STDIN"
  assert_eq "S10c: exit 0" "$RUN_EXIT" "0"
  assert_file_missing "S10c: >7d-old cursor swept through the link" "$H/state-real/stop-cursor-old-linked"
  assert_file_exists  "S10c: fresh cursor kept" "$H/state-real/stop-cursor-fresh-linked"
  assert_file_exists  "S10c: this session's cursor written through the link" "$H/state-real/stop-cursor-$SID"
else
  fail "S10c: a directory link could be made" "neither ln -s nor a junction worked"
fi

# ===========================================================================
# S11: stop_hook_active=true ⇒ exit 0, zero POSTs
# ===========================================================================
echo "=== S11: stop_hook_active loop guard ==="
H=$(fresh_home s11)
TP="$TMPDIR_ROOT/s11-transcript.jsonl"
write_transcript "$TP" 2 "s11"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")" "true")

reset_calls
run_stop "$H" "$STDIN"
assert_eq "S11: exit 0" "$RUN_EXIT" "0"
assert_eq "S11: zero POSTs when stop_hook_active" "$(call_count)" "0"
assert_contains "S11: skip=stop-hook-active logged" "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=stop-hook-active"

# ===========================================================================
# S13: Project sanitization — invalid cwd-basename chars mapped to '-'
# ===========================================================================
echo "=== S13: project sanitization ==="
H=$(fresh_home s13)
TP="$TMPDIR_ROOT/s13-transcript.jsonl"
write_transcript "$TP" 1 "s13"
CWD_SPACE="$TMPDIR_ROOT/my project"; mkdir -p "$CWD_SPACE/.git"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_SPACE")")

reset_calls
run_stop "$H" "$STDIN"
assert_eq "S13: exit 0" "$RUN_EXIT" "0"
assert_eq "S13: one POST" "$(call_count)" "1"
assert_eq "S13: project slug sanitized ('my project' -> 'my-project')" \
  "$(body_field 1 project)" "my-project"

# ===========================================================================
# S14: 401 (rotated/invalid token) ⇒ error=auth, no cursor advance
# ===========================================================================
echo "=== S14: 401 auth failure ==="
H=$(fresh_home s14)
TP="$TMPDIR_ROOT/s14-transcript.jsonl"
write_transcript "$TP" 2 "s14"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
CURSOR_FILE="$H/.um/state/stop-cursor-$SID"
mkdir -p "$H/.um/state"
printf '0' > "$CURSOR_FILE"

reset_calls 401
run_stop "$H" "$STDIN"
assert_eq "S14: exit 0" "$RUN_EXIT" "0"
assert_eq "S14: stops after the 401 (1 call)" "$(call_count)" "1"
assert_eq "S14: cursor NOT advanced" "$(cat "$CURSOR_FILE" 2>/dev/null)" "0"
assert_contains "S14: error=auth logged" "$(cat "$H/.um/hook.log" 2>/dev/null)" "error=auth"
assert_not_contains "S14: NOT misfiled as server-too-old" "$(cat "$H/.um/hook.log" 2>/dev/null)" "server-too-old"

# ===========================================================================
# S15: 400 (input rejected) ⇒ error=input-invalid, no cursor advance
# ===========================================================================
echo "=== S15: 400 input-invalid ==="
H=$(fresh_home s15)
TP="$TMPDIR_ROOT/s15-transcript.jsonl"
write_transcript "$TP" 2 "s15"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
CURSOR_FILE="$H/.um/state/stop-cursor-$SID"
mkdir -p "$H/.um/state"
printf '0' > "$CURSOR_FILE"

reset_calls 400
run_stop "$H" "$STDIN"
assert_eq "S15: exit 0" "$RUN_EXIT" "0"
assert_eq "S15: cursor NOT advanced" "$(cat "$CURSOR_FILE" 2>/dev/null)" "0"
assert_contains "S15: error=input-invalid logged" "$(cat "$H/.um/hook.log" 2>/dev/null)" "error=input-invalid"
assert_not_contains "S15: NOT misfiled as server-too-old" "$(cat "$H/.um/hook.log" 2>/dev/null)" "server-too-old"

# ===========================================================================
# S16: No-cursor fallback window = 12 messages ("last 6 exchanges"); the
# 6/fire cap + cursor carry the remainder across fires
# ===========================================================================
echo "=== S16: no-cursor 12-message window + cap carry ==="
H=$(fresh_home s16)
TP="$TMPDIR_ROOT/s16-transcript.jsonl"
write_transcript "$TP" 14 "s16"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
CURSOR_FILE="$H/.um/state/stop-cursor-$SID"

reset_calls
run_stop "$H" "$STDIN"
assert_eq "S16: fire1 exit 0" "$RUN_EXIT" "0"
assert_eq "S16: fire1 sends 6 (cap), window starts at msg 3 of 14" "$(call_count)" "6"
assert_eq "S16: fire1 body1 = msg 3 (12-message window, not 6)" "$(body_field 1 content)" "s16-3 content"
assert_eq "S16: fire1 body6 = msg 8" "$(body_field 6 content)" "s16-8 content"
assert_contains "S16: fire1 skip=delta-capped dropped=6" "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=delta-capped dropped=6"
assert_eq "S16: fire1 cursor at last acked (line 8)" "$(cat "$CURSOR_FILE" 2>/dev/null)" "8"

reset_calls
run_stop "$H" "$STDIN"
assert_eq "S16: fire2 sends the next 6" "$(call_count)" "6"
assert_eq "S16: fire2 body1 = msg 9" "$(body_field 1 content)" "s16-9 content"
assert_eq "S16: fire2 body6 = msg 14" "$(body_field 6 content)" "s16-14 content"
assert_eq "S16: fire2 cursor at transcript end" "$(cat "$CURSOR_FILE" 2>/dev/null)" "14"

# ===========================================================================
# S17: JSON-escaping round-trip — quotes/backslash/tab/newline byte-exact
# ===========================================================================
echo "=== S17: JSON-escaping round-trip ==="
H=$(fresh_home s17)
TP="$TMPDIR_ROOT/s17-transcript.jsonl"
# shellcheck disable=SC2016,SC1112  # literal $HOME + unicode quote are the payload
"$PYBIN" -c '
import json, sys
tricky = "He said: \"use C:\\temp\\x\"\n\tthen `rm -rf` -- $HOME and a smart’quote"
e = {"isSidechain": False, "type": "user",
     "message": {"role": "user", "content": tricky},
     "timestamp": "2026-07-17T14:00:00.000Z"}
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    fh.write(json.dumps(e) + "\n")' "$TP"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")

reset_calls
run_stop "$H" "$STDIN"
assert_eq "S17: one POST" "$(call_count)" "1"
# shellcheck disable=SC2016,SC1112  # literal $HOME + unicode quote are the payload
S17_OK=$("$PYBIN" -c '
import json, sys
tricky = "He said: \"use C:\\temp\\x\"\n\tthen `rm -rf` -- $HOME and a smart’quote"
with open(sys.argv[1], encoding="utf-8") as fh:
    b = json.load(fh)
print("exact" if b["content"] == tricky.strip() else "MISMATCH:" + repr(b["content"]))' \
  "$CAP_DIR/body_1")
assert_eq "S17: quotes/backslash/tab/newline round-trip byte-exact" "$S17_OK" "exact"

# ===========================================================================
# S18: Multibyte truncation — valid UTF-8, ≤8192 bytes, no split char
# ===========================================================================
echo "=== S18: multibyte truncation at the 8192 boundary ==="
H=$(fresh_home s18)
TP="$TMPDIR_ROOT/s18-transcript.jsonl"
"$PYBIN" -c '
import json, sys
e = {"isSidechain": False, "type": "assistant",
     "message": {"role": "assistant", "content": "日" * 3000},
     "timestamp": "2026-07-17T14:00:00.000Z"}
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    fh.write(json.dumps(e) + "\n")' "$TP"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")

reset_calls
run_stop "$H" "$STDIN"
assert_eq "S18: one POST" "$(call_count)" "1"
S18_CHECK=$("$PYBIN" -c '
import json, sys
with open(sys.argv[1], "rb") as fh:
    raw = fh.read()
b = json.loads(raw.decode("utf-8"))          # json.loads fails on invalid UTF-8
c = b["content"]
nbytes = len(c.encode("utf-8"))
ok = nbytes <= 8192 and nbytes >= 8190 and set(c) == {"日"}
print("ok" if ok else f"BAD:bytes={nbytes}")' "$CAP_DIR/body_1")
assert_eq "S18: truncated content is whole-char UTF-8 within 8192 bytes" "$S18_CHECK" "ok"
assert_contains "S18: skip=truncated logged" "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=truncated"

# ===========================================================================
# S19: Missing transcript file ⇒ skip=no-transcript, zero POSTs
# ===========================================================================
echo "=== S19: missing transcript ==="
H=$(fresh_home s19)
STDIN=$(make_stdin "$SID" "$(native_path "$TMPDIR_ROOT/does-not-exist.jsonl")" "$(native_path "$CWD_N")")

# #267 migration (round-3 audit): no-transcript is an anomalous class and
# now self-reports — one signal POST with the exact body (reason + the
# sanitized project slug), zero append-turn POSTs.
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S19: exit 0" "$RUN_EXIT" "0"
assert_eq "S19: zero append-turn POSTs" "$(append_post_count)" "0"
assert_eq "S19: one anomaly self-report" "$(signal_post_count)" "1"
assert_eq "S19: total wire traffic is exactly the one signal POST" "$(call_count)" "1"
assert_contains "S19: signal POST targets /api/capture-anomaly" "$(cat "$CAP_DIR/url_1" 2>/dev/null)" "http://mock.example:6335/api/capture-anomaly"
assert_eq "S19: body reason" "$(body_field 1 reason)" "no-transcript"
assert_eq "S19: body project (post-project site carries the slug)" "$(body_field 1 project)" "example-project"
assert_contains "S19: skip + signal token logged" "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=no-transcript signal=sent"

# ===========================================================================
# G1 (#186 follow-up): cwd == $HOME ⇒ turns captured under the catch-all
# 'desktop' project (general chats carry real content); UM_HOME_PROJECT=
# (explicit empty) reverts to skipping.
# ===========================================================================
echo "=== G1 (#186): home cwd routes turns to the desktop catch-all ==="
H=$(fresh_home g1)
TP="$TMPDIR_ROOT/g1.jsonl"; write_transcript "$TP" 4
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$H")")

reset_calls
run_stop "$H" "$STDIN"
assert_eq "G1: exit 0" "$RUN_EXIT" "0"
assert_eq "G1: four POSTs (one per message)" "$(call_count)" "4"
assert_eq "G1: turns land under the desktop catch-all" "$(body_field 1 project)" "desktop"

H=$(fresh_home g1b)
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$H")")
reset_calls
RUN_EXIT=0
RUN_OUT=$(HOME="$H" PATH="$MOCK_BIN:$PATH" \
  UM_SERVER_URL="http://mock.example:6335" \
  UM_TOKEN_FILE="$H/.um/auth-token" \
  UM_HOME_PROJECT="" \
  bash "$STOP" <<< "$STDIN" 2>&1) || RUN_EXIT=$?
assert_eq "G1b: zero POSTs with UM_HOME_PROJECT= (opt-out)" "$(call_count)" "0"
assert_contains "G1b: skip=home-cwd logged" \
  "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=home-cwd"

# ===========================================================================
# G2 (#186): marker-less cwd ⇒ skip=non-project-cwd, ZERO POSTs.
# ===========================================================================
echo "=== G2 (#186): marker-less cwd skips ==="
H=$(fresh_home g2)
CWD_BARE="$TMPDIR_ROOT/scratch-bare"; mkdir -p "$CWD_BARE"
TP="$TMPDIR_ROOT/g2.jsonl"; write_transcript "$TP" 4
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_BARE")")

reset_calls
run_stop "$H" "$STDIN"
assert_eq "G2: exit 0" "$RUN_EXIT" "0"
assert_eq "G2: zero POSTs" "$(call_count)" "0"
assert_contains "G2: skip=non-project-cwd logged" \
  "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=non-project-cwd"

# ===========================================================================
# G3 (#186; pin REWRITTEN by #294 D1/D6): subdir of a project ⇒ marker
# walk-up qualifies it and the slug is the ROOT basename. The pre-#294 pin
# asserted the subdir basename ("dir") — the behavior that minted misrouted
# junk layers; this rewrite is the deliberate pin-revisit spec D6 requires.
# Also pins D7 on this suite's success line: `project=` appended LAST after
# the existing `n=` field.
# ===========================================================================
echo "=== G3 (#294): project subdir posts the ROOT basename ==="
H=$(fresh_home g3)
CWD_SUB="$CWD_N/nested/dir"; mkdir -p "$CWD_SUB"
TP="$TMPDIR_ROOT/g3.jsonl"; write_transcript "$TP" 2
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_SUB")")

reset_calls
run_stop "$H" "$STDIN"
assert_eq "G3: exit 0" "$RUN_EXIT" "0"
assert_eq "G3: two POSTs (one per message)" "$(call_count)" "2"
assert_eq "G3: slug is the marker-root basename (not the subdir)" \
  "$(body_field 1 project)" "example-project"
assert_contains "G3: success line carries the slug appended last (D7)" \
  "$(cat "$H/.um/hook.log" 2>/dev/null)" "posted http=200 n=2 project=example-project"

# ===========================================================================
# G10-mirror (#294 D1): interior non-git marker vs the .git root — .git
# dominates on the write path too (mirrors session-end.test.sh G10).
# ===========================================================================
echo "=== G10 (#294): .git root beats an interior package.json ==="
H=$(fresh_home g10)
CWD_INTERIOR="$CWD_N/server"; mkdir -p "$CWD_INTERIOR"
touch "$CWD_INTERIOR/package.json"
TP="$TMPDIR_ROOT/g10.jsonl"; write_transcript "$TP" 2
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_INTERIOR")")

reset_calls
run_stop "$H" "$STDIN"
assert_eq "G10: exit 0" "$RUN_EXIT" "0"
assert_eq "G10: .git root's name wins over the interior marker" \
  "$(body_field 1 project)" "example-project"

# ===========================================================================
# G11-mirror (#294 D1 rule 2 + D4 delta 2): marker-only project under the
# synthetic $HOME ⇒ boundary exit returns the remembered marker dir
# (mirrors session-end.test.sh G11 — hermetic + the branch with no other
# CI coverage on the write path).
# ===========================================================================
echo "=== G11 (#294): marker-only project under \$HOME names the marker dir ==="
H=$(fresh_home g11)
CWD_MARKER_SUB="$H/dev/marker-proj/sub"; mkdir -p "$CWD_MARKER_SUB"
touch "$H/dev/marker-proj/package.json"
# Second marker level (review catch): nearest-wins discriminated on the
# write path too — farthest-wins would return dev.
touch "$H/dev/package.json"
TP="$TMPDIR_ROOT/g11.jsonl"; write_transcript "$TP" 2
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_MARKER_SUB")")

reset_calls
run_stop "$H" "$STDIN"
assert_eq "G11: exit 0" "$RUN_EXIT" "0"
assert_eq "G11: slug is the nearest marker dir, not SKIP and not the subdir" \
  "$(body_field 1 project)" "marker-proj"

# ===========================================================================
# G17-mirror (tool-config cwd): the write path for turns — the incident's
# first symptom (mirrors session-end.test.sh G17, which carries the full
# matrix). A cwd inside ~/.claude is tool internals: the plugin cache's
# package.json minted the project "6.3.0" on 2026-10-08. CLAUDE_PROJECT_DIR
# names the session when usable; without it the fire SKIPs as
# tool-config-cwd, a benign class (no capture-anomaly signal). The tool env
# vars are scrubbed first so a Claude Code or Codex parent cannot leak in.
# ===========================================================================
run_stop_cfg() {
  local home="$1" stdin_json="$2"; shift 2
  RUN_EXIT=0
  RUN_OUT=$(env -u CLAUDE_PROJECT_DIR -u CLAUDE_CONFIG_DIR -u CODEX_HOME \
    HOME="$home" PATH="$MOCK_BIN:$PATH" \
    UM_SERVER_URL="http://mock.example:6335" \
    UM_TOKEN_FILE="$home/.um/auth-token" \
    "$@" bash "$STOP" <<< "$stdin_json" 2>&1) || RUN_EXIT=$?
}
G17_REPO="$TMPDIR_ROOT/g17-session-repo"; mkdir -p "$G17_REPO/.git"

echo "=== G17a: plugin-cache cwd + CLAUDE_PROJECT_DIR captures under the session's repo ==="
H=$(fresh_home g17a)
G17_PLUG="$H/.claude/plugins/cache/x/plug/6.3.0"; mkdir -p "$G17_PLUG"
touch "$G17_PLUG/package.json"
TP="$TMPDIR_ROOT/g17a.jsonl"; write_transcript "$TP" 2
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$G17_PLUG")")
reset_calls
run_stop_cfg "$H" "$STDIN" CLAUDE_PROJECT_DIR="$(native_path "$G17_REPO")"
assert_eq "G17a: exit 0" "$RUN_EXIT" "0"
assert_eq "G17a: two POSTs (one per message)" "$(call_count)" "2"
assert_eq "G17a: turns land under CLAUDE_PROJECT_DIR's repo, not the plugin version dir" \
  "$(body_field 1 project)" "g17-session-repo"

echo "=== G17b: plugin-cache cwd without CLAUDE_PROJECT_DIR skips ==="
H=$(fresh_home g17b)
G17_PLUG="$H/.claude/plugins/cache/x/plug/6.3.0"; mkdir -p "$G17_PLUG"
touch "$G17_PLUG/package.json"
TP="$TMPDIR_ROOT/g17b.jsonl"; write_transcript "$TP" 2
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$G17_PLUG")")
reset_calls
run_stop_cfg "$H" "$STDIN"
assert_eq "G17b: exit 0" "$RUN_EXIT" "0"
assert_eq "G17b: zero POSTs (no turns, no anomaly signal)" "$(call_count)" "0"
assert_contains "G17b: skip=tool-config-cwd logged" \
  "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=tool-config-cwd"

# G18a-mirror: the worktree rule takes precedence over the config-dir rule
# (mirrors session-end.test.sh G18). A Codex app worktree kept under
# $CODEX_HOME/worktrees/<id>/<repo> captures under its MAIN checkout (#328);
# Codex sets no CLAUDE_PROJECT_DIR, so without the precedence it would SKIP.
echo "=== G18a: a ~/.codex worktree of a main outside the config dir captures under the main ==="
H=$(fresh_home g18a)
G18_WT="$H/.codex/worktrees/abc/myrepo"
mkdir -p "$TMPDIR_ROOT/main-repo/.git/worktrees/myrepo" "$G18_WT"
G18_TARGET=$(native_path "$TMPDIR_ROOT/main-repo/.git/worktrees/myrepo")
printf 'gitdir: %s\n' "${G18_TARGET//\\//}" > "$G18_WT/.git"
TP="$TMPDIR_ROOT/g18a.jsonl"; write_transcript "$TP" 2
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$G18_WT")")
reset_calls
run_stop_cfg "$H" "$STDIN"
assert_eq "G18a: exit 0" "$RUN_EXIT" "0"
assert_eq "G18a: two POSTs (one per message)" "$(call_count)" "2"
assert_eq "G18a: turns land under the main checkout" "$(body_field 1 project)" "main-repo"

# ===========================================================================
# #267 S21: the empty-delta split — four fixture shapes (spec D10)
# ===========================================================================
echo "=== S21: empty-delta split (stalled/filtered/zero-byte/replaced) ==="

# (a) cursor == total ⇒ stalled; cursor unchanged by END
H=$(fresh_home s21a)
TP="$TMPDIR_ROOT/s21a.jsonl"
write_transcript "$TP" 4 "s21a"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
mkdir -p "$H/.um/state"; printf '4' > "$H/.um/state/stop-cursor-$SID"
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S21a: exit 0" "$RUN_EXIT" "0"
assert_eq "S21a: one signal POST, zero append-turns" "$(signal_post_count)/$(append_post_count)" "1/0"
assert_eq "S21a: reason empty-delta-stalled" "$(body_field 1 reason)" "empty-delta-stalled"
assert_eq "S21a: cursor holds at 4" "$(cat "$H/.um/state/stop-cursor-$SID")" "4"

# (b) file grew but every new line filters away ⇒ filtered; cursor advances
H=$(fresh_home s21b)
TP="$TMPDIR_ROOT/s21b.jsonl"
write_transcript "$TP" 2 "s21b"
"$PYBIN" -c '
import json, sys
with open(sys.argv[1], "a", encoding="utf-8") as fh:
    for i in (3, 4):
        fh.write(json.dumps({"type": "user", "isMeta": True,
                             "message": {"role": "user", "content": "meta"},
                             "uuid": "m%d" % i}) + "\n")' "$TP"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
mkdir -p "$H/.um/state"; printf '2' > "$H/.um/state/stop-cursor-$SID"
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S21b: one signal POST" "$(signal_post_count)" "1"
assert_eq "S21b: reason empty-delta-filtered (grew, all ineligible)" "$(body_field 1 reason)" "empty-delta-filtered"
assert_eq "S21b: cursor advances past ineligible tail (END semantics unchanged)" "$(cat "$H/.um/state/stop-cursor-$SID")" "4"
assert_contains "S21b: log" "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=empty-delta-filtered signal=sent"

# (c) zero-byte transcript, no cursor ⇒ stalled
H=$(fresh_home s21c)
TP="$TMPDIR_ROOT/s21c.jsonl"; : > "$TP"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S21c: one signal POST" "$(signal_post_count)" "1"
assert_eq "S21c: reason empty-delta-stalled (zero-byte = never grew)" "$(body_field 1 reason)" "empty-delta-stalled"

# (d) transcript REPLACED by a shorter file (cursor > total) ⇒ stalled + rewind
H=$(fresh_home s21d)
TP="$TMPDIR_ROOT/s21d.jsonl"
write_transcript "$TP" 3 "s21d"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
mkdir -p "$H/.um/state"; printf '40' > "$H/.um/state/stop-cursor-$SID"
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S21d: one signal POST" "$(signal_post_count)" "1"
assert_eq "S21d: reason empty-delta-stalled (replaced-shorter folds into stalled)" "$(body_field 1 reason)" "empty-delta-stalled"
assert_eq "S21d: cursor REWINDS to the new total (correct baseline for the new file)" "$(cat "$H/.um/state/stop-cursor-$SID")" "3"

# (e)-(g) the nontext split (2026-10-21 measurement: 12 of 12 filtered fires
# in a week were this shape). A turn opened by an injected isMeta record (a
# background agent's hand-back) whose reply is only thinking/tool_use blocks
# has nothing to capture: benign, logged, NO signal. The two mutations keep
# the alarm: an unknown block type (format drift) and no injected record
# (the user input itself went unrecognized).
# write_nontext_turn <path> <benign|unknown-block|no-injected> — 2 eligible
# messages, then one such turn appended (lines 3..9, or 3..8 without the
# injected record).
write_nontext_turn() {
  write_transcript "$1" 2 "s21-nontext"
  "$PYBIN" -c '
import json, sys
path, variant = sys.argv[1], sys.argv[2]
def asst(*blocks): return {"type": "assistant", "message": {"role": "assistant", "content": list(blocks)}}
def tool_result(tid): return {"type": "user", "message": {"role": "user", "content": [
    {"type": "tool_result", "tool_use_id": tid, "content": "ok"}]}}
recs = []
if variant != "no-injected":
    recs.append({"type": "user", "isMeta": True, "message": {"role": "user", "content":
        "Another Claude session sent a message: <agent-message from=\"a1\">[Subagent hand-back] report</agent-message>"}})
recs.append({"type": "attachment", "attachment": {"type": "output_style"}})
recs.append(asst({"type": "thinking", "thinking": "", "signature": "sig"}))
recs.append(asst({"type": "tool_use", "id": "t1", "name": "Bash", "input": {"command": "ls"}}))
recs.append(tool_result("t1"))
last = ({"type": "output_text", "text": "Drifted reply text"} if variant == "unknown-block"
        else {"type": "tool_use", "id": "t2", "name": "mcp__ccd_turn__wrap_up", "input": {"recap": "r"}})
recs.append(asst(last))
recs.append(tool_result("t2"))
with open(path, "a", encoding="utf-8") as fh:
    for r in recs: fh.write(json.dumps(r) + "\n")' "$1" "$2"
}

H=$(fresh_home s21e)
TP="$TMPDIR_ROOT/s21e.jsonl"
write_nontext_turn "$TP" benign
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
mkdir -p "$H/.um/state"; printf '2' > "$H/.um/state/stop-cursor-$SID"
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S21e: exit 0" "$RUN_EXIT" "0"
assert_eq "S21e: zero wire traffic (no turns, no anomaly signal)" "$(call_count)" "0"
assert_contains "S21e: benign split logged" "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=empty-delta-nontext"
assert_not_contains "S21e: no signal= field on a benign line" "$(cat "$H/.um/hook.log" 2>/dev/null)" "signal="
assert_eq "S21e: cursor advances past the turn (END semantics unchanged)" "$(cat "$H/.um/state/stop-cursor-$SID")" "9"

H=$(fresh_home s21f)
TP="$TMPDIR_ROOT/s21f.jsonl"
write_nontext_turn "$TP" unknown-block
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
mkdir -p "$H/.um/state"; printf '2' > "$H/.um/state/stop-cursor-$SID"
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S21f: unknown block type still signals" "$(signal_post_count)/$(append_post_count)" "1/0"
assert_eq "S21f: reason empty-delta-filtered" "$(body_field 1 reason)" "empty-delta-filtered"

H=$(fresh_home s21g)
TP="$TMPDIR_ROOT/s21g.jsonl"
write_nontext_turn "$TP" no-injected
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
mkdir -p "$H/.um/state"; printf '2' > "$H/.um/state/stop-cursor-$SID"
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S21g: tool-only turn with no injected record still signals" "$(signal_post_count)/$(append_post_count)" "1/0"
assert_eq "S21g: reason empty-delta-filtered" "$(body_field 1 reason)" "empty-delta-filtered"

# ===========================================================================
# #267 S22: benign guards self-report NOTHING
# ===========================================================================
echo "=== S22: benign guards post no signal ==="
H=$(fresh_home s22)
STDIN=$(make_stdin "$SID" "$(native_path "$TMPDIR_ROOT/na.jsonl")" "$(native_path "$CWD_N")" "true")
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S22: stop-hook-active posts nothing" "$(call_count)" "0"
STDIN=$(make_stdin "bad session!!" "$(native_path "$TMPDIR_ROOT/na.jsonl")" "$(native_path "$CWD_N")")
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S22: bad-session-id posts nothing" "$(call_count)" "0"

# ===========================================================================
# #267 S23: signal= token map per HTTP code (single-fire anomalous cases put
# the signal POST at global index 1 — the codes-file invariant)
# ===========================================================================
echo "=== S23: signal token map ==="
H=$(fresh_home s23)
STDIN=$(make_stdin "$SID" "$(native_path "$TMPDIR_ROOT/absent-s23.jsonl")" "$(native_path "$CWD_N")")
for pair in "404:server-too-old" "429:http-429" "000:http-000" "403:writes-disabled" "401:auth" "400:input-invalid" "500:http-500"; do
  code="${pair%%:*}"; tok="${pair#*:}"
  # 2026-09-10: um-api.sh retries a 429 once, so the exhausted case needs two.
  if [ "$code" = "429" ]; then reset_calls 429 429; else reset_calls "$code"; fi
  run_stop "$H" "$STDIN"
  if grep -q "skip=no-transcript signal=$tok" "$H/.um/hook.log" 2>/dev/null; then
    pass "S23: $code => signal=$tok"
  else
    fail "S23: $code => signal=$tok" "log: $(tail -1 "$H/.um/hook.log" 2>/dev/null)"
  fi
done
reset_calls
run_stop "$H" "$STDIN"
if grep -q "skip=no-transcript signal=sent" "$H/.um/hook.log" 2>/dev/null; then
  pass "S23: 200 => signal=sent"
else
  fail "S23: 200 => signal=sent" "log: $(tail -1 "$H/.um/hook.log" 2>/dev/null)"
fi

# ===========================================================================
# #267 S24: the no-python class still reports (helper is pure bash+curl)
# ===========================================================================
echo "=== S24: no-python still self-reports ==="
NOPY_BIN="$TMPDIR_ROOT/nopy_bin"
mkdir -p "$NOPY_BIN"
for stub in py python3 python; do
  printf '#!/bin/bash\nexit 1\n' > "$NOPY_BIN/$stub"
  chmod +x "$NOPY_BIN/$stub"
done
H=$(fresh_home s24)
STDIN=$(make_stdin "$SID" "$(native_path "$TMPDIR_ROOT/na24.jsonl")" "$(native_path "$CWD_N")")
reset_calls
RUN_EXIT=0
RUN_OUT=$(HOME="$H" PATH="$NOPY_BIN:$MOCK_BIN:$PATH" \
  UM_SERVER_URL="http://mock.example:6335" \
  UM_TOKEN_FILE="$H/.um/auth-token" \
  bash "$STOP" <<< "$STDIN" 2>&1) || RUN_EXIT=$?
assert_eq "S24: exit 0 under set -u (pre-project site, no PROJECT arg)" "$RUN_EXIT" "0"
assert_eq "S24: one signal POST" "$(signal_post_count)" "1"
assert_eq "S24: reason no-python" "$(body_field 1 reason)" "no-python"
S24_PROJ=$("$PYBIN" -c '
import json, sys
b = json.load(open(sys.argv[1], encoding="utf-8"))
print("omitted" if "project" not in b else "present")' "$CAP_DIR/body_1")
assert_eq "S24: project field OMITTED (pre-project class)" "$S24_PROJ" "omitted"
assert_contains "S24: log" "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=no-python signal=sent"

# ===========================================================================
# #267 S26: the other two pre-project sites under the real set -u
# ===========================================================================
echo "=== S26: empty-stdin + bad-stdin self-report, exit 0 under set -u ==="
H=$(fresh_home s26a)
reset_calls
run_stop "$H" ""
assert_eq "S26: empty-stdin exit 0" "$RUN_EXIT" "0"
assert_eq "S26: empty-stdin one signal POST" "$(signal_post_count)" "1"
assert_eq "S26: empty-stdin reason" "$(body_field 1 reason)" "empty-stdin"
assert_contains "S26: empty-stdin log" "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=empty-stdin signal=sent"

H=$(fresh_home s26b)
reset_calls
run_stop "$H" "this is {{ not json"
assert_eq "S26: bad-stdin exit 0" "$RUN_EXIT" "0"
assert_eq "S26: bad-stdin one signal POST" "$(signal_post_count)" "1"
assert_eq "S26: bad-stdin reason" "$(body_field 1 reason)" "bad-stdin"
assert_contains "S26: bad-stdin log" "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=bad-stdin signal=sent"

# ===========================================================================
# #267 S27: SHAPE tripwire — EMPTY arm stubbed out of a COPY, still exit 0
# and the conservative stalled default (spec D10: set-u-safe tripwire)
# ===========================================================================
echo "=== S27: SHAPE tripwire under set -u ==="
# Copy the WHOLE hooks tree so the stubbed copy still resolves lib/um-api.sh
# relative to itself (stop.sh sources via its own dirname).
STUB_TREE="$TMPDIR_ROOT/stub_hooks"
rm -rf "$STUB_TREE"; mkdir -p "$STUB_TREE"
cp -r "$SCRIPT_DIR/lib" "$STUB_TREE/lib"
STOP_STUBBED="$STUB_TREE/stop.sh"
sed 's/print("EMPTY\\t%s" % shape)/pass/' "$STOP" > "$STOP_STUBBED"
if cmp -s "$STOP" "$STOP_STUBBED"; then
  fail "S27: stub sed matched nothing — the EMPTY emission line moved; update this test" ""
else
  H=$(fresh_home s27)
  TP="$TMPDIR_ROOT/s27.jsonl"
  write_transcript "$TP" 2 "s27"
  STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
  mkdir -p "$H/.um/state"; printf '2' > "$H/.um/state/stop-cursor-$SID"
  reset_calls
  RUN_EXIT=0
  RUN_OUT=$(HOME="$H" PATH="$MOCK_BIN:$PATH" \
    UM_SERVER_URL="http://mock.example:6335" \
    UM_TOKEN_FILE="$H/.um/auth-token" \
    bash "$STOP_STUBBED" <<< "$STDIN" 2>&1) || RUN_EXIT=$?
  assert_eq "S27: exit 0 (tripwire must not crash the hook under set -u)" "$RUN_EXIT" "0"
  assert_contains "S27: conservative stalled default logged" "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=empty-delta-stalled"
fi

# ===========================================================================
# #267 S28: hostile cwd basename ($ + space + backtick — NTFS-legal) yields a
# well-formed signal body carrying the SANITIZED slug (the hoist, spec D11)
# ===========================================================================
echo "=== S28: hostile basename sanitized before interpolation ==="
H=$(fresh_home s28)
HOSTILE_DIR="$TMPDIR_ROOT/pro\$j \`x"
mkdir -p "$HOSTILE_DIR/.git"
STDIN=$(make_stdin "$SID" "$(native_path "$TMPDIR_ROOT/absent-s28.jsonl")" "$(native_path "$HOSTILE_DIR")")
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S28: exit 0" "$RUN_EXIT" "0"
assert_eq "S28: one signal POST" "$(signal_post_count)" "1"
assert_eq "S28: body parses and reason survives" "$(body_field 1 reason)" "no-transcript"
S28_PROJ=$(body_field 1 project)
case "$S28_PROJ" in
  *'$'*|*'`'*|*' '*)
    fail "S28: project NOT sanitized: '$S28_PROJ'" ""
    ;;
  pro-j*)
    pass "S28: project sanitized to '$S28_PROJ'"
    ;;
  *)
    fail "S28: unexpected project value: '$S28_PROJ'" ""
    ;;
esac

# ===========================================================================
# S29: Codex CLI rollout — the same hook, the same wire contract
# ===========================================================================
# Codex passes its rollout JSONL as transcript_path. Turns are
# response_item/message records with input_text / output_text blocks; hook
# context rides in developer-role items; Codex's own plugin advert is a
# user-role block starting with <recommended_plugins>; reasoning,
# function_call(_output), event_msg (agent_message duplicates the assistant
# item; task_complete carries last_agent_message) and turn_context lines are
# not conversation. Before this scenario every Codex fire logged
# skip=empty-delta-filtered (hook.log, 2026-09-07).
echo "=== S29: Codex rollout capture ==="
H=$(fresh_home s29)
TP="$TMPDIR_ROOT/s29-rollout.jsonl"
cp "$FIXTURES/rollout-sample.jsonl" "$TP"
CWD_N="$TMPDIR_ROOT/example-project"; mkdir -p "$CWD_N/.git"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")

reset_calls
run_stop "$H" "$STDIN"

assert_eq "S29: exit 0" "$RUN_EXIT" "0"
assert_eq "S29: exactly 4 append-turn POSTs (fixture lines 4,7,10,12; line 3 = the three injected blocks, all skipped)" "$(append_post_count)" "4"
assert_eq "S29: no anomaly self-report on a healthy rollout fire" "$(signal_post_count)" "0"
assert_eq "S29: body1 role=user"       "$(body_field 1 role)" "user"
assert_eq "S29: body1 project"         "$(body_field 1 project)" "example-project"
assert_eq "S29: body1 content (input_text block)" "$(body_field 1 content)" "Please review the config loader and fix the failing test in server/test."
assert_eq "S29: body1 timestamp (rollout line timestamp)" "$(body_field 1 timestamp)" "2026-09-08T01:25:10.000Z"
assert_eq "S29: body2 role=assistant"  "$(body_field 2 role)" "assistant"
assert_eq "S29: body2 content (output_text; reasoning + function_call items skipped)" "$(body_field 2 content)" "Let me read the config loader first."
assert_eq "S29: body3 joins the two output_text blocks of one message" "$(body_field 3 content)" "The config loader does not handle a missing file.
I added a guard and a regression test."
assert_eq "S29: body4 keeps ONLY the real block of a reminder+text user message"   "$(body_field 4 content)" "Great, now also add a unit test for the missing-file guard."

CURSOR_FILE="$H/.um/state/stop-cursor-$SID"
assert_file_exists "S29: cursor file created" "$CURSOR_FILE"
assert_eq "S29: cursor at rollout end (14 lines)" "$(cat "$CURSOR_FILE" 2>/dev/null)" "14"
assert_contains "S29: hook.log records posted" "$(cat "$H/.um/hook.log" 2>/dev/null)" "posted http=200 n=4"

# ===========================================================================
# S30: second fire on the unchanged rollout ⇒ zero new append-turn POSTs
# ===========================================================================
echo "=== S30: Codex rollout no-dup across fires ==="
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S30: exit 0" "$RUN_EXIT" "0"
assert_eq "S30: zero append-turn POSTs on unchanged rollout" "$(append_post_count)" "0"
assert_eq "S30: cursor unchanged" "$(cat "$CURSOR_FILE" 2>/dev/null)" "14"

# ===========================================================================
# S31: 429 then 200 on an append POST ⇒ retried by um-api.sh, no message lost
# ===========================================================================
echo "=== S31: 429 retry on append-turn ==="
H=$(fresh_home s31)
TP="$TMPDIR_ROOT/s31-transcript.jsonl"
write_transcript "$TP" 3 "s31"
CWD_N="$TMPDIR_ROOT/example-project"; mkdir -p "$CWD_N/.git"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
reset_calls 429
run_stop "$H" "$STDIN"
assert_eq "S31: exit 0" "$RUN_EXIT" "0"
assert_eq "S31: 4 wire calls for 3 messages (one retry)" "$(append_post_count)" "4"
assert_eq "S31: the retry re-sends the SAME message" "$(body_field 2 content)" "$(body_field 1 content)"
assert_eq "S31: message 2 follows" "$(body_field 3 content)" "s31-2 content"
assert_eq "S31: zero anomaly signals" "$(signal_post_count)" "0"
assert_eq "S31: cursor at transcript end" "$(cat "$H/.um/state/stop-cursor-$SID" 2>/dev/null)" "3"
assert_contains "S31: posted n=3" "$(cat "$H/.um/hook.log" 2>/dev/null)" "posted http=200 n=3"

# ===========================================================================
# S32: Antigravity CLI transcript — the same hook, the same wire contract
# ===========================================================================
# Antigravity passes transcript_full.jsonl. A record carries step_index,
# source, type, status, created_at and content (measured on agy 1.5.3,
# 2026-11-09). What the user typed sits inside a <USER_REQUEST> wrapper,
# followed by client-added metadata; a reply is a PLANNER_RESPONSE with text.
# Injected system messages, tool-only planner steps and tool results (GENERIC:
# an MCP memory search result lands there in full) are not conversation.
echo "=== S32: Antigravity transcript capture ==="
H=$(fresh_home s32)
TP="$TMPDIR_ROOT/s32-agy.jsonl"
cp "$FIXTURES/agy-transcript-sample.jsonl" "$TP"
CWD_N="$TMPDIR_ROOT/example-project"; mkdir -p "$CWD_N/.git"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")

reset_calls
run_stop "$H" "$STDIN"

assert_eq "S32: exit 0" "$RUN_EXIT" "0"
assert_eq "S32: exactly 6 append-turn POSTs (fixture lines 1,4,7,8,10,12)" "$(append_post_count)" "6"
assert_eq "S32: no anomaly self-report on a healthy fire" "$(signal_post_count)" "0"
assert_eq "S32: body1 role=user" "$(body_field 1 role)" "user"
assert_eq "S32: body1 project" "$(body_field 1 project)" "example-project"
assert_eq "S32: body1 content (no wrapper, no metadata, no settings block)" "$(body_field 1 content)" "Please review the config loader and fix the failing test in server/test."
assert_eq "S32: body1 timestamp is created_at" "$(body_field 1 timestamp)" "2026-11-09T19:02:11Z"
assert_eq "S32: body2 role=assistant" "$(body_field 2 role)" "assistant"
assert_eq "S32: body2 content (a reply that also carries tool_calls)" "$(body_field 2 content)" "Let me read the config loader first."
assert_eq "S32: body2 timestamp" "$(body_field 2 timestamp)" "2026-11-09T19:02:15Z"
assert_eq "S32: body3 content (text reply after tools)" "$(body_field 3 content)" "The config loader does not handle a missing file.
I added a guard and a regression test."
assert_eq "S32: body4 role=user" "$(body_field 4 role)" "user"
assert_eq "S32: body4 content stops at the first closing tag; the skill body is not the user's words" \
  "$(body_field 4 content)" "/universal-memory:create-remember the loader guard shipped"
assert_eq "S32: body5 keeps a closing tag the user typed" "$(body_field 5 content)" "Why does the wrapper end with
</USER_REQUEST>
in your transcript format?"
assert_eq "S32: body6 role=assistant" "$(body_field 6 role)" "assistant"
assert_eq "S32: body6 a record whose status is not DONE is captured like any other" \
  "$(body_field 6 content)" "The client adds that wrapper around what you type."
S32_ALL=$(cat "$CAP_DIR"/body_* 2>/dev/null)
for marker in SKILL-BODY-MARKER SKILL-TAIL-MARKER INJECTED-STATE-MARKER INJECTED-SECOND-MARKER \
              TOOL-RESULT-MARKER THINKING-MARKER NONSTRING-MARKER ADDITIONAL_METADATA USER_SETTINGS_CHANGE; do
  assert_not_contains "S32: $marker reaches no POST body" "$S32_ALL" "$marker"
done

CURSOR_FILE="$H/.um/state/stop-cursor-$SID"
assert_file_exists "S32: cursor file created" "$CURSOR_FILE"
assert_eq "S32: cursor at transcript end (12 lines)" "$(cat "$CURSOR_FILE" 2>/dev/null)" "12"
assert_contains "S32: hook.log records posted" "$(cat "$H/.um/hook.log" 2>/dev/null)" "posted http=200 n=6"

# ===========================================================================
# S33: second fire on the unchanged Antigravity transcript
# ===========================================================================
echo "=== S33: Antigravity no-dup across fires ==="
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S33: exit 0" "$RUN_EXIT" "0"
assert_eq "S33: zero append-turn POSTs on the unchanged transcript" "$(append_post_count)" "0"
assert_eq "S33: exactly one anomaly self-report" "$(signal_post_count)" "1"
assert_eq "S33: cursor unchanged" "$(cat "$CURSOR_FILE" 2>/dev/null)" "12"
assert_contains "S33: stalled reason logged" "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=empty-delta-stalled signal=sent"

# ===========================================================================
# S34: a delta holding only tool records ⇒ filtered, with a signal
# ===========================================================================
# Reaching this needs another plugin to continue a stop, so it should be rare.
# The alarm is intended: an unknown record shape must not pass silently.
echo "=== S34: Antigravity tool-only delta ==="
printf '%s\n' \
  '{"step_index":12,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-11-09T19:05:00Z","content":"","tool_calls":[{"name":"view_file","args":{"path":"README.md"}}]}' \
  '{"step_index":13,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-11-09T19:05:01Z","content":"TOOL-RESULT-MARKER file contents"}' >> "$TP"
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S34: exit 0" "$RUN_EXIT" "0"
assert_eq "S34: zero append-turn POSTs" "$(append_post_count)" "0"
assert_eq "S34: exactly one anomaly self-report" "$(signal_post_count)" "1"
assert_contains "S34: filtered reason logged" "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=empty-delta-filtered signal=sent"
assert_eq "S34: cursor advances past the tool records" "$(cat "$CURSOR_FILE" 2>/dev/null)" "14"

# ===========================================================================
# S35: Antigravity user text with no wrapper, and a wrapper that never closes
# ===========================================================================
echo "=== S35: Antigravity wrapper edge shapes ==="
H=$(fresh_home s35)
TP="$TMPDIR_ROOT/s35-agy.jsonl"
printf '%s\n' \
  '{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-11-09T20:00:00Z","content":"plain text with no wrapper"}' \
  '{"step_index":1,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-11-09T20:00:05Z","content":"<USER_REQUEST>\nopened and closed\n</USER_REQUEST>\nUNKNOWN-TRAILER-MARKER a block this parser has never seen"}' \
  '{"step_index":2,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-11-09T20:00:09Z","content":"<USER_REQUEST>\nopened and closed at the end\n</USER_REQUEST>\n"}' > "$TP"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S35: 3 append-turn POSTs" "$(append_post_count)" "3"
assert_eq "S35: no wrapper keeps the whole content" "$(body_field 1 content)" "plain text with no wrapper"
assert_eq "S35: an unknown trailer is cut at the first closing tag" "$(body_field 2 content)" "opened and closed"
assert_eq "S35: a closing tag at the end of the content" "$(body_field 3 content)" "opened and closed at the end"

# ===========================================================================
# S36: wrapper shapes that were never measured must fail toward LESS text
# ===========================================================================
# Only one wrapper shape was ever seen. If Antigravity changes it, the parser
# must not start storing client metadata or an invoked skill's file as the
# user's words: every case below carries a LEAK-MARKER that must reach no body.
echo "=== S36: Antigravity unknown wrapper shapes do not leak ==="
H=$(fresh_home s36)
TP="$TMPDIR_ROOT/s36-agy.jsonl"
printf '%s\n' \
  '{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-11-09T21:00:00Z","content":"\n<USER_REQUEST>\na blank line came first\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\n<SKILL>\nLEAK-MARKER-1\n</SKILL>\n</ADDITIONAL_METADATA>"}' \
  '{"step_index":1,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-11-09T21:00:01Z","content":"<USER_REQUEST>\nan unknown block follows\n</USER_REQUEST>\n<NEW_BLOCK>\nLEAK-MARKER-2\n</NEW_BLOCK>\n<ADDITIONAL_METADATA>\n<SKILL>\nLEAK-MARKER-3\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\n</SKILL>\n</ADDITIONAL_METADATA>"}' \
  '{"step_index":2,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-11-09T21:00:02Z","content":"<USER_REQUEST>\nthe metadata tag grew an attribute\n</USER_REQUEST>\n<ADDITIONAL_METADATA version=\"2\">\n<SKILL>\nLEAK-MARKER-4\n</USER_REQUEST>\n</SKILL>\n</ADDITIONAL_METADATA>"}' \
  '{"step_index":3,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-11-09T21:00:03Z","content":"no wrapper at all\n<ADDITIONAL_METADATA>\nLEAK-MARKER-5\n</ADDITIONAL_METADATA>"}' \
  '{"step_index":4,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-11-09T21:00:04Z","content":"<USER_REQUEST>\nthe wrapper never closes\n<ADDITIONAL_METADATA>\nLEAK-MARKER-6\n</ADDITIONAL_METADATA>"}' \
  '{"step_index":5,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-11-09T21:00:05Z","content":"<USER_REQUEST>\nhow do I write\n<Component>\nin JSX?\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nLEAK-MARKER-7\n</ADDITIONAL_METADATA>"}' > "$TP"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S36: 6 append-turn POSTs" "$(append_post_count)" "6"
assert_eq "S36: a blank line before the wrapper" "$(body_field 1 content)" "a blank line came first"
assert_eq "S36: an unknown block after the closing tag" "$(body_field 2 content)" "an unknown block follows"
assert_eq "S36: a metadata tag with an attribute" "$(body_field 3 content)" "the metadata tag grew an attribute"
assert_eq "S36: no wrapper, text ends where a client block starts" "$(body_field 4 content)" "no wrapper at all"
assert_eq "S36: a wrapper that never closes" "$(body_field 5 content)" "the wrapper never closes"
assert_eq "S36: a mixed-case tag the user typed is kept" "$(body_field 6 content)" "how do I write
<Component>
in JSX?"
assert_not_contains "S36: no LEAK-MARKER reaches any POST body" "$(cat "$CAP_DIR"/body_* 2>/dev/null)" "LEAK-MARKER"

# ===========================================================================
# S37: GitHub Copilot transcript — the same hook, the same wire contract
# ===========================================================================
# Copilot's agentStop names $COPILOT_HOME/session-state/<id>/events.jsonl, one
# {type, data, id, timestamp, parentId} record per line (CLI 1.0.83, measured
# 2026-12-02). hook.end records carry every hook's output, so UM's own
# session-start injection is in the file and must never be captured.
echo "=== S37: Copilot transcript capture ==="
H=$(fresh_home s37)
TP="$TMPDIR_ROOT/s37-events.jsonl"
cp "$FIXTURES/copilot-events-sample.jsonl" "$TP"
CWD_N="$TMPDIR_ROOT/example-project"; mkdir -p "$CWD_N/.git"
STDIN=$(make_stdin "$SID" "$(native_path "$TP")" "$(native_path "$CWD_N")")

reset_calls
run_stop "$H" "$STDIN"

assert_eq "S37: exit 0" "$RUN_EXIT" "0"
assert_eq "S37: exactly 4 append-turn POSTs (fixture lines 4,10,15,21)" "$(append_post_count)" "4"
assert_eq "S37: no anomaly self-report on a healthy fire" "$(signal_post_count)" "0"
assert_eq "S37: body1 role=user" "$(body_field 1 role)" "user"
assert_eq "S37: body1 project" "$(body_field 1 project)" "example-project"
assert_eq "S37: body1 content is what was typed, not transformedContent" "$(body_field 1 content)" "Please review the config loader and fix the failing test in server/test."
assert_eq "S37: body1 timestamp is the record's" "$(body_field 1 timestamp)" "2026-12-02T23:30:25.375Z"
assert_eq "S37: body2 role=assistant" "$(body_field 2 role)" "assistant"
assert_eq "S37: body2 is the final reply" "$(body_field 2 content)" "The config loader does not handle a missing file.
I added a guard and a regression test."
assert_eq "S37: body2 timestamp" "$(body_field 2 timestamp)" "2026-12-02T23:30:31.253Z"
assert_eq "S37: body3 the turn after the resume" "$(body_field 3 content)" "Great, now also add a unit test for the missing-file guard."
assert_eq "S37: body4 a reply with no phase (the stub-backend shape) is captured" "$(body_field 4 content)" "Added the test."
assert_eq "S37: body4 role=assistant" "$(body_field 4 role)" "assistant"
S37_ALL=$(cat "$CAP_DIR"/body_* 2>/dev/null)
for marker in INJECTED-STATE-MARKER TRANSFORMED-MARKER SYSTEM-PROMPT-MARKER COMMENTARY-MARKER \
              TOOL-RESULT-MARKER REASONING-MARKER SKILL-MARKER AUTOPILOT-MARKER SUBAGENT-MARKER \
              MODEL-MARKER NOPHASE-TOOL-MARKER AGENTID-USER-MARKER AGENTID-REPLY-MARKER \
              AGENT-AUTHORED-MARKER CHECKPOINT-MARKER current_datetime; do
  assert_not_contains "S37: $marker reaches no POST body" "$S37_ALL" "$marker"
done

CURSOR_FILE="$H/.um/state/stop-cursor-$SID"
assert_file_exists "S37: cursor file created" "$CURSOR_FILE"
assert_eq "S37: cursor at transcript end (27 lines)" "$(cat "$CURSOR_FILE" 2>/dev/null)" "27"
assert_contains "S37: hook.log records posted" "$(cat "$H/.um/hook.log" 2>/dev/null)" "posted http=200 n=4"

# ===========================================================================
# S38: second fire on the unchanged Copilot transcript
# ===========================================================================
echo "=== S38: Copilot no-dup across fires ==="
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S38: exit 0" "$RUN_EXIT" "0"
assert_eq "S38: zero append-turn POSTs on the unchanged transcript" "$(append_post_count)" "0"
assert_eq "S38: exactly one anomaly self-report" "$(signal_post_count)" "1"
assert_eq "S38: cursor unchanged" "$(cat "$CURSOR_FILE" 2>/dev/null)" "27"
assert_contains "S38: stalled reason logged" "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=empty-delta-stalled signal=sent"

# ===========================================================================
# S39: a resumed session appends to the same file; only the new turn is sent
# ===========================================================================
echo "=== S39: Copilot resume sends only the new turn ==="
H=$(fresh_home s39)
mkdir -p "$H/.um/state"
printf '13' > "$H/.um/state/stop-cursor-$SID"
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S39: exit 0" "$RUN_EXIT" "0"
assert_eq "S39: 2 append-turn POSTs (fixture lines 15,21)" "$(append_post_count)" "2"
assert_eq "S39: body1 the resumed prompt" "$(body_field 1 content)" "Great, now also add a unit test for the missing-file guard."
assert_eq "S39: body2 the resumed reply" "$(body_field 2 content)" "Added the test."
assert_eq "S39: cursor at transcript end" "$(cat "$H/.um/state/stop-cursor-$SID" 2>/dev/null)" "27"

# ===========================================================================
# S40: a delta of only hook.* and tool.* records ⇒ filtered, with a signal
# ===========================================================================
# The alarm is intended: a turn whose new records hold no typed prompt and no
# final reply is a record shape this parser has not seen.
echo "=== S40: Copilot hook/tool-only delta ==="
printf '%s\n' \
  '{"type":"hook.start","data":{"hookInvocationId":"h9","hookType":"agentStop"},"id":"e23","timestamp":"2026-12-02T23:31:00.000Z","parentId":"e22"}' \
  '{"type":"tool.execution_complete","data":{"toolCallId":"t9","success":true,"result":{"content":"TOOL-RESULT-MARKER more"}},"id":"e24","timestamp":"2026-12-02T23:31:01.000Z","parentId":"e23"}' \
  '{"type":"hook.end","data":{"hookInvocationId":"h9","hookType":"agentStop","success":true,"output":{"additionalContext":"INJECTED-STATE-MARKER again"}},"id":"e25","timestamp":"2026-12-02T23:31:02.000Z","parentId":"e24"}' >> "$TP"
reset_calls
run_stop "$H" "$STDIN"
assert_eq "S40: exit 0" "$RUN_EXIT" "0"
assert_eq "S40: zero append-turn POSTs" "$(append_post_count)" "0"
assert_eq "S40: exactly one anomaly self-report" "$(signal_post_count)" "1"
assert_contains "S40: filtered reason logged" "$(cat "$H/.um/hook.log" 2>/dev/null)" "skip=empty-delta-filtered signal=sent"
assert_eq "S40: cursor advances past the records" "$(cat "$H/.um/state/stop-cursor-$SID" 2>/dev/null)" "30"

# ===========================================================================
# Summary
# ===========================================================================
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
