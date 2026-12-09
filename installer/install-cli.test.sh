#!/usr/bin/env bash
# installer/install-cli.test.sh — unit tests for install-cli.sh
# Run: bash installer/install-cli.test.sh
#
# Tests use a sandboxed $HOME=$(mktemp -d) per test so no real user env is touched.
# Pattern matches server/install.test.sh for PASS/FAIL conventions.

set -uo pipefail

# Pre-push hook context exports GIT_DIR/GIT_WORK_TREE pointing at the parent
# repo's .git, which makes `git rev-parse --show-toplevel` resolve incorrectly
# from worktree subdirs. Unset so git computes paths from CWD only.
# Caught by v0.7 FIN gate (mirrors server/install.test.sh fix).
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null || dirname "$SCRIPT_DIR")"

# shellcheck source=installer/lib/test-harness.sh
source "$REPO_ROOT/installer/lib/test-harness.sh"
INSTALL_CLI="$SCRIPT_DIR/install-cli.sh"

# ─── Test harness ─────────────────────────────────────────────────────────────
PASS=0
FAIL=0
FAILURES=()

pass() { PASS=$((PASS + 1)); printf '  PASS: %s\n' "$1"; }
fail_test() {
  FAIL=$((FAIL + 1))
  FAILURES+=("$1")
  printf '  FAIL: %s — %s\n' "$1" "${2:-}"
}

assert_eq() {
  local name="$1" got="$2" want="$3"
  if [ "$got" = "$want" ]; then pass "$name"; else fail_test "$name" "got='$got', want='$want'"; fi
}

assert_contains() {
  local name="$1" haystack="$2" needle="$3"
  if [[ "$haystack" == *"$needle"* ]]; then pass "$name"; else fail_test "$name" "expected to contain '$needle'"; fi
}

assert_not_contains() {
  local name="$1" haystack="$2" needle="$3"
  if [[ "$haystack" != *"$needle"* ]]; then pass "$name"; else fail_test "$name" "should NOT contain '$needle'"; fi
}

assert_file_exists() {
  local name="$1" file="$2"
  if [ -e "$file" ]; then pass "$name"; else fail_test "$name" "file not found: $file"; fi
}

assert_exit_zero() {
  local name="$1" code="$2"
  if [ "$code" -eq 0 ]; then pass "$name"; else fail_test "$name" "exit code $code (expected 0)"; fi
}

assert_exit_nonzero() {
  local name="$1" code="$2"
  if [ "$code" -ne 0 ]; then pass "$name"; else fail_test "$name" "exit code 0 (expected non-zero)"; fi
}

# ─── Temp root ────────────────────────────────────────────────────────────────
TMPROOT=$(mktemp -d)
trap 'rm -rf "$TMPROOT"' EXIT
# Portable mktemp subdirectory: mktemp -d -p is GNU-only; macOS requires TMPDIR=.
mktemp_in_t() { mktemp -d "$1/${2:-tmp.XXXXXX}"; }

# make_fakepython3 <dest_dir>
# Creates a fake python3 that succeeds for 'import yaml'.
make_fakepython3() {
  local dest="$1"
  mkdir -p "$dest"
  cat > "$dest/python3" <<'FAKE'
#!/usr/bin/env bash
[[ "$*" == *"import yaml"* ]] && exit 0
exec /usr/bin/python3 "$@" 2>/dev/null || exit 0
FAKE
  chmod +x "$dest/python3"
}

# make_nopython3 <dest_dir>
# Creates a dir WITHOUT python3 (for testing missing-python3 path).
make_nopython3() {
  local dest="$1"
  mkdir -p "$dest"
  # Intentionally no python3
}

# ─── T1: fresh env → install creates block + um --version works ───────────────
echo ""
echo "=== T1: fresh env → install creates block + um --version works ==="
T1="$TMPROOT/t1"
T1_HOME="$T1/home"
mkdir -p "$T1_HOME"
touch "$T1_HOME/.bashrc"
make_fakepython3 "$T1/bin"

# A key in the installer's env must not reach the profile (the old block
# picked it up from the env). Set one so the no-key assertion is not vacuous.
_tx_capture T1 env PATH="$T1/bin:$PATH" HOME="$T1_HOME" \
  UM_OPENAI_API_KEY=sk-cli-env-key OPENAI_API_KEY=sk-cli-env-key \
  bash "$INSTALL_CLI" --yes
_dump_on_fail T1

assert_exit_zero "T1: install exits 0" "$TX_EXIT_T1"
assert_file_exists "T1: LIB_DIR created" "$T1_HOME/.local/share/um/lib"
assert_file_exists "T1: CLI_DIR created" "$T1_HOME/.local/share/um/cli"
assert_file_exists "T1: um dispatcher in CLI_DIR" "$T1_HOME/.local/share/um/cli/um"
assert_file_exists "T1: um dispatcher in BIN_DIR" "$T1_HOME/.local/bin/um"
assert_file_exists "T1: um-tunnel in CLI_DIR" "$T1_HOME/.local/share/um/cli/um-tunnel"
assert_file_exists "T1: plugin.json installed" "$T1_HOME/.local/.claude-plugin/plugin.json"
assert_contains "T1: marker block in bashrc" "$(cat "$T1_HOME/.bashrc")" "universal-memory (auto-added"
assert_contains "T1: UM_SERVER_URL in bashrc" "$(cat "$T1_HOME/.bashrc")" "UM_SERVER_URL"
assert_contains "T1: UM_LIB_DIR in bashrc" "$(cat "$T1_HOME/.bashrc")" "UM_LIB_DIR"
assert_contains "T1: UM_CLI_DIR in bashrc" "$(cat "$T1_HOME/.bashrc")" "UM_CLI_DIR"
assert_contains "T1: PATH guard in bashrc" "$(cat "$T1_HOME/.bashrc")" ".local/bin"
assert_not_contains "T1: no UM_OPENAI_API_KEY line in bashrc" "$(cat "$T1_HOME/.bashrc")" "UM_OPENAI_API_KEY"
assert_not_contains "T1: env key value not written to bashrc" "$(cat "$T1_HOME/.bashrc")" "sk-cli-env-key"

# um --version: symlink points at CLI_DIR/um; PLUGIN_DIR = CLI_DIR/.. = DATA_DIR
# which has .claude-plugin/plugin.json installed above.
# Match a semver core (N.N.N) anywhere in the output — version-naming-agnostic
# (passes for 0.x-alpha, 1.0.0, 1.1.0-rc.1, etc.). Stronger than substring check.
T1_VER_EXIT=0
T1_VER=$(env PATH="$T1_HOME/.local/bin:$PATH" HOME="$T1_HOME" UM_LIB_DIR="$T1_HOME/.local/share/um/lib" um --version 2>&1) || T1_VER_EXIT=$?
assert_exit_zero "T1: um --version exits 0" "$T1_VER_EXIT"
if [[ "$T1_VER" =~ [0-9]+\.[0-9]+\.[0-9]+ ]]; then
  pass "T1: um --version prints a semver"
else
  fail_test "T1: um --version prints a semver" "expected N.N.N pattern, got: '${T1_VER:0:200}'"
fi

# ─── T2: block from an older server install still holds a key → CLI install drops it ─
# Migration: older installers exported UM_OPENAI_API_KEY in the block. The
# rewrite every install does must leave no key line behind.
echo ""
echo "=== T2: older block with a key line → CLI install rewrites it without the key ==="
T2="$TMPROOT/t2"
T2_HOME="$T2/home"
mkdir -p "$T2_HOME"
touch "$T2_HOME/.bashrc"
make_fakepython3 "$T2/bin"

# Pre-populate bashrc with an old server-style block containing a key
cat >> "$T2_HOME/.bashrc" <<'EOF'

# --- universal-memory (auto-added by install.sh) ---
export UM_OPENAI_API_KEY='sk-from-server'
export UM_SUMMARIZER='openai'
# --- end universal-memory ---
EOF

_BASH_BIN2="$(command -v bash)"
# Run CLI install under a clean env (env-sourced contract)
_tx_capture T2 env -i PATH="$T2/bin:/usr/bin:/bin" HOME="$T2_HOME" SHELL="$_BASH_BIN2" \
  "$_BASH_BIN2" "$INSTALL_CLI" --yes
_dump_on_fail T2

assert_exit_zero "T2: install exits 0" "$TX_EXIT_T2"

T2_BASHRC="$(cat "$T2_HOME/.bashrc")"
# Block should now be present (overwritten by CLI install)
assert_contains "T2: marker block present after CLI install" "$T2_BASHRC" "universal-memory (auto-added"
# The old key is gone, and so is the line that held it
assert_not_contains "T2: old server key NOT in rewritten block" "$T2_BASHRC" "sk-from-server"
assert_not_contains "T2: no UM_OPENAI_API_KEY line left after rewrite" "$T2_BASHRC" "UM_OPENAI_API_KEY"
assert_contains "T2: rewritten block still has UM_SUMMARIZER" "$T2_BASHRC" "export UM_SUMMARIZER='openai'"
# Exactly one block (no duplicates)
T2_START_COUNT=$(grep -cF "# --- universal-memory (auto-added by install.sh) ---" "$T2_HOME/.bashrc")
assert_eq "T2: exactly one marker-start line" "$T2_START_COUNT" "1"

# ─── T3: CLI install ran first; server install (empty env) overwrites to default ─
echo ""
echo "=== T3: CLI block first → server install (empty env) overwrites to default ==="
T3="$TMPROOT/t3"
T3_HOME="$T3/home"
mkdir -p "$T3_HOME" "$T3/plugins"
touch "$T3_HOME/.bashrc"
make_fakepython3 "$T3/bin"

# Locate bash for env -i invocations (env -i strips PATH, need explicit path)
_BASH_BIN="$(command -v bash)"

# Use a valid writable path for UM_LIB_DIR (can't use /custom — no write permission)
T3_CUSTOM_LIB="$T3/custom-lib"
mkdir -p "$T3_CUSTOM_LIB"

# Step 1: run CLI install with UM_LIB_DIR pointing at a custom writable path
_tx_capture T3step1 env -i PATH="$T3/bin:/usr/bin:/bin" HOME="$T3_HOME" SHELL="$_BASH_BIN" \
  UM_LIB_DIR="$T3_CUSTOM_LIB" \
  "$_BASH_BIN" "$INSTALL_CLI" --yes
_dump_on_fail T3step1

# Verify CLI install wrote the custom path into the block
T3_BASHRC_AFTER_CLI="$(cat "$T3_HOME/.bashrc")"
assert_contains "T3: CLI block contains custom lib path" "$T3_BASHRC_AFTER_CLI" "$T3_CUSTOM_LIB"

# Step 2: emulate server install by directly calling _write_marker_block with empty env
# (UM_LIB_DIR unset → defaults to ~/.local/share/um/lib)
T3_PROFILE_TMP="$T3_HOME/.bashrc"
env -i HOME="$T3_HOME" "$_BASH_BIN" -c "
  source '$REPO_ROOT/installer/lib/marker-block.sh'
  _write_marker_block '$T3_PROFILE_TMP' ''
"

T3_BASHRC_AFTER_SERVER="$(cat "$T3_HOME/.bashrc")"
# Old custom lib path should be gone — replaced by default
assert_not_contains "T3: custom lib path NOT in block after server overwrite" "$T3_BASHRC_AFTER_SERVER" "$T3_CUSTOM_LIB"
assert_contains "T3: default lib dir in block after server overwrite" "$T3_BASHRC_AFTER_SERVER" ".local/share/um/lib"
# Exactly one block
T3_START_COUNT=$(grep -cF "# --- universal-memory (auto-added by install.sh) ---" "$T3_HOME/.bashrc")
assert_eq "T3: exactly one marker-start line" "$T3_START_COUNT" "1"

# ─── T4: missing python3 → fails fast with install instructions ──────────────
echo ""
echo "=== T4: missing python3 → fails fast with install instructions ==="
T4="$TMPROOT/t4"
T4_HOME="$T4/home"
mkdir -p "$T4_HOME"
make_nopython3 "$T4/empty-bin"

_tx_capture T4 env -i PATH="$T4/empty-bin:/usr/bin:/bin" HOME="$T4_HOME" SHELL=/bin/bash \
  bash "$INSTALL_CLI" --yes

# python3 is present on the host but PATH is minimal — if host python3 is found
# on PATH above, the test may not trigger. So we only check IF exit was non-zero.
# On a host where /usr/bin/python3 exists, this test is skipped gracefully.
if ! command -v python3 >/dev/null 2>&1; then
  # python3 truly absent on host
  assert_exit_nonzero "T4: fails without python3" "$TX_EXIT_T4"
  assert_contains "T4: error message has install hint" "$TX_OUT_T4" "python3 is required"
else
  # python3 found on host PATH — test the yaml-missing path instead
  # Create a python3 wrapper that fails 'import yaml'
  mkdir -p "$T4/noyaml-bin"
  cat > "$T4/noyaml-bin/python3" <<'FAKE'
#!/usr/bin/env bash
if [[ "$*" == *"import yaml"* ]]; then exit 1; fi
exec /usr/bin/python3 "$@" 2>/dev/null
FAKE
  chmod +x "$T4/noyaml-bin/python3"
  T4B_EXIT=0
  T4B_OUT=$(env PATH="$T4/noyaml-bin:$PATH" HOME="$T4_HOME" \
    bash "$INSTALL_CLI" --yes 2>&1) || T4B_EXIT=$?
  assert_exit_nonzero "T4: fails without pyyaml" "$T4B_EXIT"
  assert_contains "T4: error message has pyyaml hint" "$T4B_OUT" "yaml module is required"
fi

# ─── T5: PATH guard written even when .local/bin not yet in PATH ──────────────
echo ""
echo "=== T5: PATH guard written to shell rc even when .local/bin absent from PATH ==="
T5="$TMPROOT/t5"
T5_HOME="$T5/home"
mkdir -p "$T5_HOME"
touch "$T5_HOME/.bashrc"
make_fakepython3 "$T5/bin"

_BASH_BIN5="$(command -v bash)"
# Explicitly omit $HOME/.local/bin from PATH to verify guard is always written
_tx_capture T5 env -i PATH="$T5/bin:/usr/bin:/bin" HOME="$T5_HOME" SHELL="$_BASH_BIN5" \
  "$_BASH_BIN5" "$INSTALL_CLI" --yes
_dump_on_fail T5

assert_exit_zero "T5: install exits 0" "$TX_EXIT_T5"
T5_BASHRC="$(cat "$T5_HOME/.bashrc")"
# PATH guard must be in the block regardless of caller's PATH
# Searching for the LITERAL string `case ":$PATH:"` in the rc file — single
# quotes are intentional so $PATH is not expanded by THIS shell.
# shellcheck disable=SC2016
assert_contains "T5: PATH guard present in bashrc" "$T5_BASHRC" 'case ":$PATH:"'
assert_contains "T5: PATH guard adds .local/bin" "$T5_BASHRC" ".local/bin"

# ─── T6: SHELL unset — no crash under set -u ─────────────────────────────────
# CRIT-2: when SHELL is unset (cron, systemd-run, minimal containers), the
# previous ${SHELL##*/} triggered "unbound variable" under set -u and aborted
# the script before reaching any warn/fallback path.
# Fix: _sh="${SHELL:-}" ensures an empty string, not an error.
#
# Note: bash always re-exports SHELL=<self> in child processes, so we cannot
# test the "script runs with SHELL truly unset" scenario by launching a child
# bash process.  Instead we verify two things:
#   (a) The helper snippet itself does not crash under set -u when SHELL is unset
#       (inline evaluation — SHELL genuinely absent in THIS shell's env).
#   (b) The fix (_sh="${SHELL:-}") is present in the installer source.
echo ""
echo "=== T6: SHELL unset — rc-detection snippet does not crash under set -u ==="

# (a) Run the shell-detection snippet with SHELL genuinely unset in this process.
T6_SNIPPET_EXIT=0
T6_SNIPPET_OUT=$(bash -c '
  set -euo pipefail
  unset SHELL
  _sh="${SHELL:-}"
  rc="/nonexistent/.bashrc"
  [ -f "$rc" ] || [ "${_sh##*/}" = "bash" ] || echo "continue_ok"
' 2>&1) || T6_SNIPPET_EXIT=$?
assert_exit_zero "T6: snippet exits 0 with SHELL unset" "$T6_SNIPPET_EXIT"
assert_contains "T6: continue path fires safely" "$T6_SNIPPET_OUT" "continue_ok"

# (b) Verify that the fix is present in the source — _sh="${SHELL:-}" must appear.
# Searching for the literal pattern `_sh="${SHELL:-}"` in install-cli.sh —
# single quotes are intentional so ${SHELL:-} is grepped as a literal string.
# shellcheck disable=SC2016
T6_SRC_FIX=$(grep -c '_sh="${SHELL:-}"' "$INSTALL_CLI" || true)
assert_eq "T6: _sh safe-default present in install-cli.sh" "$T6_SRC_FIX" "1"

# ─── T7: single-quote in UM_LIB_DIR does not break the written rc file ────────
# CRIT-5: path values containing a single-quote (e.g. /home/bob's data) must be
# escaped as '\'', otherwise the written export line is invalid bash.
# The fix adds _marker_escape_sq() to marker-block.sh.
echo ""
echo "=== T7: single-quote in value does not corrupt written rc file ==="
T7="$TMPROOT/t7"
T7_HOME="$T7/home"
# Path with a literal single-quote — valid on Linux, must be escaped in rc.
T7_SQ_LIB="$T7_HOME/.local/share/it's-um/lib"
mkdir -p "$T7_HOME" "$T7_SQ_LIB"
touch "$T7_HOME/.bashrc"
make_fakepython3 "$T7/bin"
_BASH_BIN7="$(command -v bash)"

_tx_capture T7 env PATH="$T7/bin:$PATH" HOME="$T7_HOME" \
  UM_LIB_DIR="$T7_SQ_LIB" \
  "$_BASH_BIN7" "$INSTALL_CLI" --yes
_dump_on_fail T7

assert_exit_zero "T7: install exits 0 with single-quote in UM_LIB_DIR" "$TX_EXIT_T7"

# The written rc file must source cleanly and UM_LIB_DIR must round-trip correctly.
T7_SOURCE_OUT=$(bash -c "source '$T7_HOME/.bashrc'; printf '%s' \"\$UM_LIB_DIR\"" 2>&1)
T7_SOURCE_EXIT=$?
assert_exit_zero "T7: rc file sources cleanly after single-quote value written" "$T7_SOURCE_EXIT"
assert_eq "T7: UM_LIB_DIR round-trips through rc correctly" "$T7_SOURCE_OUT" "$T7_SQ_LIB"

# ─── T7b: the library folder is a link to a folder ───────────────────────────
# A symlink, or a junction on Windows. find does not follow a link named as
# its start folder unless the path ends in a slash, so the count of copied
# libraries read 0 there and a good install was reported as a failed copy.
echo ""
echo "=== T7b: UM_LIB_DIR is a link to a folder ==="
T7B="$TMPROOT/t7b"
T7B_HOME="$T7B/home"
mkdir -p "$T7B_HOME" "$T7B/lib-real"
touch "$T7B_HOME/.bashrc"
make_fakepython3 "$T7B/bin"
if make_dir_link "$T7B/lib-real" "$T7B/lib-link"; then
  _tx_capture T7B env PATH="$T7B/bin:$PATH" HOME="$T7B_HOME" UM_LIB_DIR="$T7B/lib-link" \
    bash "$INSTALL_CLI" --yes
  _dump_on_fail T7B
  assert_exit_zero "T7b: install exits 0" "$TX_EXIT_T7B"
  assert_not_contains "T7b: no false copy failure" "$TX_OUT_T7B" "library copy failed"
  assert_file_exists "T7b: libraries landed in the linked folder" "$T7B/lib-real/um-api.sh"
else
  fail_test "T7b: a directory link could be made" "neither ln -s nor a junction worked"
fi

# ─── T8: re-running installer is idempotent (no bashrc growth, no duplicate blocks) ─
# Regression: in v0.4.0-alpha, marker-block.sh prepended a leading '\n' on every
# run but awk didn't strip the preceding blank line from prior runs → unbounded
# bashrc growth (1 extra blank line per re-run). Fix: awk buffers blank lines and
# discards the buffer when it sees the marker-start sentinel.
T8=$(mktemp_in_t "$TMPROOT" "t8.XXXXXX")
T8_HOME="$T8/home"
T8_LIB="$T8_HOME/.local/share/um/lib"
mkdir -p "$T8_HOME" "$T8_LIB"

# Seed bashrc with non-trivial pre-existing content
cat > "$T8_HOME/.bashrc" <<'BASHRC_T8'
export EDITOR=vim
export PATH="$HOME/.local/bin:$PATH"
alias ll='ls -la'
BASHRC_T8

# T8_LINES_BEFORE was measured here but not used in any assertion; removed.
make_fakepython3 "$T8/bin"
_BASH_BIN8="$(command -v bash)"

# Run installer 3 times
for _ in 1 2 3; do
  env PATH="$T8/bin:$PATH" HOME="$T8_HOME" UM_LIB_DIR="$T8_LIB" \
    "$_BASH_BIN8" "$INSTALL_CLI" --yes >/dev/null 2>&1
done

T8_LINES_AFTER=$(wc -l < "$T8_HOME/.bashrc")
T8_MARKER_COUNT=$(grep -cE '^# --- universal-memory \(auto-added' "$T8_HOME/.bashrc" 2>/dev/null || echo 0)

# After N runs, we expect exactly 1 marker block and a stable line count.
# Acceptable delta after the first run: up to ~12 lines (the managed block + 1
# separator blank). Key invariant: after run #2 and #3, size MUST NOT grow.
assert_eq "T8: exactly one marker block after 3 re-runs" "$T8_MARKER_COUNT" "1"

# Run once more and check the size doesn't grow between run-3 and run-4.
env PATH="$T8/bin:$PATH" HOME="$T8_HOME" UM_LIB_DIR="$T8_LIB" \
  "$_BASH_BIN8" "$INSTALL_CLI" --yes >/dev/null 2>&1
T8_LINES_AFTER_4=$(wc -l < "$T8_HOME/.bashrc")
assert_eq "T8: bashrc line count stable between run 3 and run 4" "$T8_LINES_AFTER_4" "$T8_LINES_AFTER"

# ─── T9: --no-path leaves .bashrc clean ───────────────────────────────────────
T9=$(mktemp_in_t "$TMPROOT" "t9.XXXXXX")
T9_HOME="$T9/home"
T9_LIB="$T9_HOME/.local/share/um/lib"
mkdir -p "$T9_HOME" "$T9_LIB"
make_fakepython3 "$T9/bin"
# .bashrc must exist so installer would normally write to it
touch "$T9_HOME/.bashrc"
_BASH_BIN9="$(which bash)"
env PATH="$T9/bin:$PATH" HOME="$T9_HOME" UM_LIB_DIR="$T9_LIB" \
  "$_BASH_BIN9" "$INSTALL_CLI" --no-path --yes >/dev/null 2>&1 || true

if grep -qE "UM_PROMPT_DIR|UM_SERVER_URL" "$T9_HOME/.bashrc" 2>/dev/null; then
  fail_test "T9: --no-path: .bashrc modified despite --no-path flag" \
    "$(grep -E 'UM_PROMPT_DIR|UM_SERVER_URL' "$T9_HOME/.bashrc" | head -2)"
else
  pass "T9: --no-path: .bashrc clean"
fi

# ─── T10: unknown flag → exit 2 (round-9 fix: was silently continuing) ────────
echo ""
echo "=== T10: unknown flag fails with exit 2 ==="
T10=$(mktemp_in_t "$TMPROOT" "t10.XXXXXX")
T10_HOME="$T10/home"
mkdir -p "$T10_HOME"
make_fakepython3 "$T10/bin"
touch "$T10_HOME/.bashrc"
_BASH_BIN10="$(which bash)"
_tx_capture T10 env PATH="$T10/bin:$PATH" HOME="$T10_HOME" \
  "$_BASH_BIN10" "$INSTALL_CLI" --yes --typoFlag
assert_exit_nonzero "T10: unknown flag exits non-zero" "$TX_EXIT_T10"
assert_contains "T10: unknown flag error message" "$TX_OUT_T10" "unknown flag"

# ─── T11: --um-install-dir with no value → fails (round-9 fix: was silently empty) ──
echo ""
echo "=== T11: --um-install-dir requires a value ==="
T11=$(mktemp_in_t "$TMPROOT" "t11.XXXXXX")
T11_HOME="$T11/home"
mkdir -p "$T11_HOME"
make_fakepython3 "$T11/bin"
touch "$T11_HOME/.bashrc"
_BASH_BIN11="$(which bash)"
_tx_capture T11 env PATH="$T11/bin:$PATH" HOME="$T11_HOME" \
  "$_BASH_BIN11" "$INSTALL_CLI" --yes --um-install-dir
assert_exit_nonzero "T11: --um-install-dir with no value exits non-zero" "$TX_EXIT_T11"

# ─── T12: the installed dispatcher reaches its subcommands ───────────────────
# The dispatcher is copied into ~/.local/bin, but its subcommands live in CLI_DIR,
# and the .sh subcommands source lib/um-curl-wrap.sh from their own directory.
# Before the fix, every `um <sub>` failed with "subcommand script missing" and,
# once found, with "lib/um-curl-wrap.sh: No such file or directory". Run with a
# shell env that sources nothing (no UM_CLI_DIR / UM_LIB_DIR), as cron or a
# script does. `--help` needs no server, so this is the subcommand's own usage.
echo ""
echo "=== T12: installed um reaches every subcommand ==="
T12_ENV=(env -u UM_CLI_DIR -u UM_LIB_DIR PATH="$T1_HOME/.local/bin:$PATH" HOME="$T1_HOME")
for sub in search state recent list tail; do
  T12_OUT=$("${T12_ENV[@]}" um "$sub" --help 2>&1) || true
  assert_not_contains "T12: um $sub finds its script" "$T12_OUT" "subcommand script missing"
  assert_not_contains "T12: um $sub finds its lib" "$T12_OUT" "No such file or directory"
  assert_contains "T12: um $sub prints its own usage" "$T12_OUT" "um $sub"
done
for sub in forget supersede; do
  T12_OUT=$("${T12_ENV[@]}" um "$sub" --help 2>&1) || true
  assert_not_contains "T12: um $sub finds its binary" "$T12_OUT" "pre-existing binary missing"
done

# ─── T13: the installed CLI's HTTP subcommands run the real curl ─────────────
# The four read subcommands passed `-f` together with `--fail-with-body`, which
# curl 8.x (Ubuntu 24.04's 8.5, Debian's 8.14) rejects as a usage error before
# any request is sent. The per-script tests stub curl, so only a real binary
# catches it. Port 9 (discard) on loopback is closed: a valid invocation fails
# to connect, and the wrapper must say it could not reach the server.
echo ""
echo "=== T13: real curl, closed port: connection error, not a usage error ==="
for sub in search state recent list; do
  case "$sub" in search) arg=probe ;; state) arg=t13 ;; *) arg="" ;; esac
  T13_OUT=$(env -u UM_CLI_DIR -u UM_LIB_DIR UM_SERVER_URL=http://127.0.0.1:9 \
    PATH="$T1_HOME/.local/bin:$PATH" HOME="$T1_HOME" um "$sub" ${arg:+"$arg"} 2>&1) || true
  assert_not_contains "T13: um $sub passes curl valid flags" "$T13_OUT" "curl --help"
  assert_contains "T13: um $sub reports an unreachable server" "$T13_OUT" "could not reach server"
done

# T13b: curl's error text must not reach the status line. Git Bash's curl 8.17
# writes the -w status ("\n000") before its own "curl: (7) ..." error, with no
# newline between them, so a wrapper that reads 2>&1 sees "000curl: (7) ..."
# and reports "server error" instead. Linux and macOS curl write the error
# first, so T13 passes there; this stub writes them in the Git Bash order on
# every platform.
T13B_BIN=$(mktemp_in_t "$TMPROOT" "t13b.XXXXXX")
cat > "$T13B_BIN/curl" <<'STUB'
#!/usr/bin/env bash
printf '\n000'
printf 'curl: (7) Failed to connect to 127.0.0.1 port 9 after 0 ms: Could not connect to server\n' >&2
exit 7
STUB
chmod +x "$T13B_BIN/curl"
for sub in search state recent list; do
  case "$sub" in search) arg=probe ;; state) arg=t13 ;; *) arg="" ;; esac
  T13B_OUT=$(env -u UM_CLI_DIR -u UM_LIB_DIR UM_SERVER_URL=http://127.0.0.1:9 \
    PATH="$T13B_BIN:$T1_HOME/.local/bin:$PATH" HOME="$T1_HOME" um "$sub" ${arg:+"$arg"} 2>&1) || true
  assert_contains "T13b: um $sub reports an unreachable server when curl's error follows the status" "$T13B_OUT" "could not reach server"
done

# ─── T14: the read subcommands work without jq ───────────────────────────────
# `um state`, `um list` and `um recent` exited "jq is required" on a fresh
# Ubuntu (2026-10-14 clean room #2): jq is not a prerequisite, python3 is. The
# installed lib/um-json.sh uses jq when present and python otherwise. Here the
# dispatch runs with a PATH holding only python3, so jq is really absent, and
# its output must equal jq's on the same input wherever jq exists.
echo ""
echo "=== T14: um-json helper without jq ==="
T14_LIB="$T1_HOME/.local/share/um/cli/lib/um-json.sh"
assert_file_exists "T14: um-json.sh installed with the CLI" "$T14_LIB"
T14_BIN=$(mktemp_in_t "$TMPROOT" "t14.XXXXXX")
T14_PY=$(command -v python3 || command -v python)
# A wrapper, not `ln -s`: Git Bash's ln -s copies the file, and a copied
# Windows Python launcher can no longer find its install.
printf '#!/bin/sh\nexec "%s" "$@"\n' "$T14_PY" > "$T14_BIN/python3"
chmod +x "$T14_BIN/python3"
T14_RESULTS='{"ok":true,"results":[{"id":"a","title":"Café ✓","score":0.5,"metadata":{"k":[1,2],"n":null}},{"id":"b","title":"x"}]}'
T14_STATE='{"ok":true,"project":"p","state":{"frontmatter":{"a":1},"body":"# S\nline two"},"valid_from":"2026-10-14T00:00:00Z"}'
T14_NULL='{"ok":true,"project":"p","state":null,"valid_from":null}'
# shellcheck source=/dev/null  # the installed copy of bin/lib/um-json.sh
_t14() { ( PATH="$T14_BIN"; source "$T14_LIB"; printf '%s' "$2" | "$1" ${3:+"$3"} ); }
T14_R=$(_t14 _um_json_results "$T14_RESULTS")
assert_eq "T14: results without jq → one compact object per line" "$T14_R" "$(printf '%s\n%s' '{"id":"a","title":"Café ✓","score":0.5,"metadata":{"k":[1,2],"n":null}}' '{"id":"b","title":"x"}')"
assert_eq "T14: state text without jq → the body" "$(_t14 _um_json_state "$T14_STATE" text)" "$(printf '# S\nline two')"
assert_eq "T14: state json without jq" "$(_t14 _um_json_state "$T14_STATE" json)" '{"project":"p","body":"# S\nline two","valid_from":"2026-10-14T00:00:00Z"}'
assert_eq "T14: null state text without jq → nothing" "$(_t14 _um_json_state "$T14_NULL" text)" ""
assert_eq "T14: null state json without jq" "$(_t14 _um_json_state "$T14_NULL" json)" '{"project":"p","body":"","valid_from":null}'
if command -v jq >/dev/null 2>&1; then
  # The reference only: a native Windows jq.exe writes CRLF to a pipe. The
  # helper's own output above is held to LF exactly.
  _t14_jq() { jq "$@" | tr -d '\r'; }
  assert_eq "T14: results match jq" "$T14_R" "$(printf '%s' "$T14_RESULTS" | _t14_jq -c '.results // [] | .[]')"
  assert_eq "T14: state json matches jq" "$(_t14 _um_json_state "$T14_STATE" json)" "$(printf '%s' "$T14_STATE" | _t14_jq -c '{project: .project, body: (.state.body // ""), valid_from: .valid_from}')"
  assert_eq "T14: state text matches jq" "$(_t14 _um_json_state "$T14_STATE" text)" "$(printf '%s' "$T14_STATE" | _t14_jq -r '.state.body // empty')"
fi

# ─── Summary ──────────────────────────────────────────────────────────────────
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
