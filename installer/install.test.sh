#!/bin/bash
# installer/install.test.sh — verify bootstrap prereq checks + clone logic
#
# Design note: we use PATH="$fakebin:/usr/bin:/bin" (prepend convention matching
# server/install.test.sh) so real `bash` and coreutils still resolve. We do NOT
# stub `bash` itself because the outer invocation `bash $INSTALLER` needs real
# bash to execute the script (stubbing bash would make the test runner a stub).
set -euo pipefail
# A pre-push hook run from a worktree exports GIT_DIR, so `git rev-parse
# --show-toplevel` answered with this directory and REPO_ROOT ended in
# installer/ (mirrors server/install.test.sh and install-cli.test.sh).
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
INSTALLER="$SCRIPT_DIR/install.sh"
# Hide this machine's Antigravity from every case. install.sh counts agy.exe
# under %LOCALAPPDATA%\agy\bin as Antigravity present, so a case that inherits
# the real variable tests this machine, and one that is not a dry run could
# reach its real agy.exe. The Antigravity cases set their own.
export LOCALAPPDATA=/nonexistent/um-test-localappdata
# The same for GitHub Copilot: install.sh counts $COPILOT_HOME (default
# ~/.copilot) as Copilot present. Every case's HOME is a temp folder already;
# this keeps a COPILOT_HOME set in the developer's shell out too.
export COPILOT_HOME=/nonexistent/um-test-copilot-home
REPO_ROOT="$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null || dirname "$SCRIPT_DIR")"

# shellcheck source=installer/lib/test-harness.sh
source "$REPO_ROOT/installer/lib/test-harness.sh"

PASS=0; FAIL=0
pass() { echo "  PASS: $1"; PASS=$((PASS+1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }

# The UM_* settings the installer reads must come from each case, not from a
# developer's own shell.
unset UM_INSTALL_DIR UM_MCP_WRITE_ENABLED UM_MOUNT_MODE UM_SUMMARIZER UM_AUTH_TOKEN UM_DRY_RUN \
  UM_EMBEDDING_PROVIDER UM_SUMMARIZER_PROVIDER UM_FACTS_PROVIDER UM_SERVER_URL UM_REPO_URL
# Nor may a startup file: a non-interactive bash runs $BASH_ENV first.
unset BASH_ENV

# Helper: create stubs for prereq tools (excluding bash — real bash is needed
# to execute the installer under test). openssl is stubbed too, so a host
# without it still runs every case; T-OPENSSL removes the stub.
make_stubs() {
  local bindir="$1"
  mkdir -p "$bindir"
  for tool in git docker python3 openssl; do
    cat > "$bindir/$tool" <<'BIN'
#!/bin/bash
exit 0
BIN
    chmod +x "$bindir/$tool"
  done
}

# Resolve the absolute path to the real bash once, so T1 can run the installer
# under an empty PATH without losing the ability to launch bash at all.
REAL_BASH="$(command -v bash)"

# ─── T1: missing prereqs → friendly error ─────────────────────────────────────
echo "=== T1: missing prereqs (empty PATH) → exits non-zero with hint ==="
tmp=$(mktemp -d)
mkdir "$tmp/empty"
# We invoke bash by absolute path so the launch succeeds, then set PATH to an
# empty dir so the installer's own `command -v git/docker/python3/bash` all
# fail and it emits the friendly error.
T1_OUT=$(env -i PATH="$tmp/empty" HOME="$tmp" "$REAL_BASH" "$INSTALLER" --dry-run 2>&1) && T1_EXIT=0 || T1_EXIT=$?
if [ "$T1_EXIT" -ne 0 ]; then pass "T1: non-zero exit when tools missing"; else fail "T1: expected non-zero exit"; fi
if grep -q "required tools not found" <<<"$T1_OUT"; then pass "T1: friendly error shown"; else fail "T1: no friendly error (got: $T1_OUT)"; fi
# A server install needs openssl (server/install.sh generates the token with it).
if grep -q "required tools not found in PATH: .*openssl" <<<"$T1_OUT"; then pass "T1: openssl is a server prerequisite"; else fail "T1: openssl not named (got: $(echo "$T1_OUT" | head -1))"; fi
rm -rf "$tmp"

# ─── T2: prereqs present, --dry-run prints clone intent ───────────────────────
echo ""
echo "=== T2: --dry-run prints clone intent when repo missing ==="
tmp=$(mktemp -d)
make_stubs "$tmp/bin"

T2_OUT=$(UM_INSTALL_DIR="$tmp/clonedir" UM_DRY_RUN=1 \
  env PATH="$tmp/bin:/usr/bin:/bin" bash "$INSTALLER" --dry-run 2>&1) && T2_EXIT=0 || T2_EXIT=$?

if [ "$T2_EXIT" -eq 0 ]; then pass "T2: dry-run exits 0"; else fail "T2: dry-run failed (exit $T2_EXIT)"; fi
if grep -q "would: git clone" <<<"$T2_OUT"; then pass "T2: clone intent printed"; else fail "T2: no clone intent (got: $T2_OUT)"; fi
if grep -qE "delegate: server/install\.sh|would: bash" <<<"$T2_OUT"; then pass "T2: server/install.sh dispatch intent printed"; else fail "T2: no dispatch intent"; fi
rm -rf "$tmp"

# ─── T3: existing clone → pull intent ─────────────────────────────────────────
echo ""
echo "=== T3: existing clone → pull (not re-clone) ==="
tmp=$(mktemp -d)
make_stubs "$tmp/bin"
mkdir -p "$tmp/clonedir/.git"  # simulate pre-existing clone

T3_OUT=$(UM_INSTALL_DIR="$tmp/clonedir" UM_DRY_RUN=1 \
  env PATH="$tmp/bin:/usr/bin:/bin" bash "$INSTALLER" --dry-run 2>&1) || T3_EXIT=$?
T3_EXIT=${T3_EXIT:-0}

if [ "$T3_EXIT" -eq 0 ]; then pass "T3: exit 0 on existing clone"; else fail "T3: exit $T3_EXIT"; fi
if grep -q "would: git -C.*pull" <<<"$T3_OUT"; then pass "T3: pull intent (not clone)"; else fail "T3: expected pull, got: $T3_OUT"; fi
if ! grep -q "would: git clone" <<<"$T3_OUT"; then pass "T3: no clone intent on existing repo"; else fail "T3: clone intent leaked"; fi
rm -rf "$tmp"

# ─── T-FLAGS-1: --cli alone delegates to install-cli.sh ──────────────────────
echo ""
echo "=== T-FLAGS-1: --cli → delegates to installer/install-cli.sh ==="
TF1=$(mktemp -d)
make_stubs "$TF1/bin"
TF1_OUT=$(UM_DRY_RUN=1 UM_INSTALL_DIR="$TF1/repo" \
  env PATH="$TF1/bin:/usr/bin:/bin" bash "$INSTALLER" --cli 2>&1) && TF1_EXIT=0 || TF1_EXIT=$?
if [ "$TF1_EXIT" -eq 0 ]; then pass "T-FLAGS-1: exit 0"; else fail "T-FLAGS-1: exit $TF1_EXIT (out: $TF1_OUT)"; fi
if grep -q "delegate: installer/install-cli.sh" <<<"$TF1_OUT"; then pass "T-FLAGS-1: --cli → install-cli.sh"; else fail "T-FLAGS-1: expected delegation log (got: $TF1_OUT)"; fi
rm -rf "$TF1"

# ─── T-FLAGS-2: --server alone delegates to server/install.sh ────────────────
echo ""
echo "=== T-FLAGS-2: --server → delegates to server/install.sh ==="
TF2=$(mktemp -d)
make_stubs "$TF2/bin"
TF2_OUT=$(UM_DRY_RUN=1 UM_INSTALL_DIR="$TF2/repo" \
  env PATH="$TF2/bin:/usr/bin:/bin" bash "$INSTALLER" --server 2>&1) && TF2_EXIT=0 || TF2_EXIT=$?
if [ "$TF2_EXIT" -eq 0 ]; then pass "T-FLAGS-2: exit 0"; else fail "T-FLAGS-2: exit $TF2_EXIT (out: $TF2_OUT)"; fi
if grep -q "delegate: server/install.sh" <<<"$TF2_OUT"; then pass "T-FLAGS-2: --server → server/install.sh"; else fail "T-FLAGS-2: expected delegation log (got: $TF2_OUT)"; fi
rm -rf "$TF2"

# ─── T-FLAGS-3: no flags (non-TTY) = --all back-compat ───────────────────────
echo ""
echo "=== T-FLAGS-3: no flags (non-TTY) → back-compat --all (delegates server/install.sh) ==="
TF3=$(mktemp -d)
make_stubs "$TF3/bin"
TF3_OUT=$(UM_DRY_RUN=1 UM_INSTALL_DIR="$TF3/repo" \
  env PATH="$TF3/bin:/usr/bin:/bin" bash "$INSTALLER" 2>&1 </dev/null) && TF3_EXIT=0 || TF3_EXIT=$?
if [ "$TF3_EXIT" -eq 0 ]; then pass "T-FLAGS-3: exit 0"; else fail "T-FLAGS-3: exit $TF3_EXIT (out: $TF3_OUT)"; fi
if grep -q "delegate: server/install.sh" <<<"$TF3_OUT"; then pass "T-FLAGS-3: no-flags non-TTY → server/install.sh"; else fail "T-FLAGS-3: expected server delegation (got: $TF3_OUT)"; fi
rm -rf "$TF3"

# ─── T-FLAGS-4: --server + --cli runs both ───────────────────────────────────
echo ""
echo "=== T-FLAGS-4: --server + --cli → both delegations printed ==="
TF4=$(mktemp -d)
make_stubs "$TF4/bin"
TF4_OUT=$(UM_DRY_RUN=1 UM_INSTALL_DIR="$TF4/repo" \
  env PATH="$TF4/bin:/usr/bin:/bin" bash "$INSTALLER" --server --cli 2>&1) && TF4_EXIT=0 || TF4_EXIT=$?
if [ "$TF4_EXIT" -eq 0 ]; then pass "T-FLAGS-4: exit 0"; else fail "T-FLAGS-4: exit $TF4_EXIT (out: $TF4_OUT)"; fi
if grep -q "delegate: server/install.sh" <<<"$TF4_OUT"; then pass "T-FLAGS-4: server delegated"; else fail "T-FLAGS-4: server not delegated (got: $TF4_OUT)"; fi
if grep -q "delegate: installer/install-cli.sh" <<<"$TF4_OUT"; then pass "T-FLAGS-4: cli delegated"; else fail "T-FLAGS-4: cli not delegated (got: $TF4_OUT)"; fi
rm -rf "$TF4"

# ─── T-FLAGS-5: --plugin-cc without --server delegates to install-plugin-cc.sh
echo ""
echo "=== T-FLAGS-5: --plugin-cc alone → installer/install-plugin-cc.sh ==="
TF5=$(mktemp -d)
make_stubs "$TF5/bin"
TF5_OUT=$(UM_DRY_RUN=1 UM_INSTALL_DIR="$TF5/repo" \
  env PATH="$TF5/bin:/usr/bin:/bin" bash "$INSTALLER" --plugin-cc 2>&1) && TF5_EXIT=0 || TF5_EXIT=$?
if [ "$TF5_EXIT" -eq 0 ]; then pass "T-FLAGS-5: exit 0"; else fail "T-FLAGS-5: exit $TF5_EXIT (out: $TF5_OUT)"; fi
if grep -q "delegate: installer/install-plugin-cc.sh" <<<"$TF5_OUT"; then pass "T-FLAGS-5: --plugin-cc → install-plugin-cc.sh"; else fail "T-FLAGS-5: expected delegation (got: $TF5_OUT)"; fi
rm -rf "$TF5"

# ─── T-FLAGS-6: --plugin-codex when ~/.codex absent → soft-skip ──────────────
echo ""
echo "=== T-FLAGS-6: --plugin-codex, no ~/.codex → soft-skip message ==="
TF6=$(mktemp -d)
make_stubs "$TF6/bin"
# Use a fake HOME with no .codex dir
TF6_OUT=$(UM_DRY_RUN=1 UM_INSTALL_DIR="$TF6/repo" \
  env PATH="$TF6/bin:/usr/bin:/bin" HOME="$TF6/fakehome" bash "$INSTALLER" --plugin-codex 2>&1) && TF6_EXIT=0 || TF6_EXIT=$?
if [ "$TF6_EXIT" -eq 0 ]; then pass "T-FLAGS-6: exit 0 (soft-skip)"; else fail "T-FLAGS-6: exit $TF6_EXIT (out: $TF6_OUT)"; fi
if grep -q "soft-skipping Codex plugin" <<<"$TF6_OUT"; then pass "T-FLAGS-6: soft-skip message printed"; else fail "T-FLAGS-6: expected soft-skip message (got: $TF6_OUT)"; fi
rm -rf "$TF6"

# ─── T-CODEX-1..3: Codex is detected by its CLI, not only by ~/.codex ────────
# The plugin installs through `codex plugin marketplace add`, which creates
# ~/.codex itself (measured 2026-10-20), so a codex CLI that has never run must
# still get the plugin.
echo ""
echo "=== T-CODEX-1: --plugin-codex with a codex CLI and no ~/.codex → delegated ==="
TC1=$(mktemp -d)
make_stubs "$TC1/bin"
printf '#!/bin/sh\nexit 0\n' > "$TC1/bin/codex"; chmod +x "$TC1/bin/codex"
_tx_capture TC1 env UM_DRY_RUN=1 UM_INSTALL_DIR="$TC1/repo" \
  PATH="$TC1/bin:/usr/bin:/bin" HOME="$TC1/fakehome" bash "$INSTALLER" --plugin-codex
if [ "$TX_EXIT_TC1" -eq 0 ]; then pass "T-CODEX-1: exit 0"; else fail "T-CODEX-1: exit $TX_EXIT_TC1 (out: $TX_OUT_TC1)"; fi
if grep -q "delegate: installer/install-plugin-codex.sh" <<<"$TX_OUT_TC1"; then pass "T-CODEX-1: install-plugin-codex.sh delegated"; else fail "T-CODEX-1: not delegated (got: $TX_OUT_TC1)"; fi
if ! grep -q "soft-skipping Codex plugin" <<<"$TX_OUT_TC1"; then pass "T-CODEX-1: no soft-skip"; else fail "T-CODEX-1: soft-skipped with a codex CLI on PATH"; fi
rm -rf "$TC1"

echo ""
echo "=== T-CODEX-2: --all with a codex CLI and no ~/.codex → plugin-codex delegated ==="
TC2=$(mktemp -d)
make_stubs "$TC2/bin"
printf '#!/bin/sh\nexit 0\n' > "$TC2/bin/codex"; chmod +x "$TC2/bin/codex"
_tx_capture TC2 env UM_DRY_RUN=1 UM_INSTALL_DIR="$TC2/repo" \
  PATH="$TC2/bin:/usr/bin:/bin" HOME="$TC2/fakehome" bash "$INSTALLER" --all
if [ "$TX_EXIT_TC2" -eq 0 ]; then pass "T-CODEX-2: exit 0"; else fail "T-CODEX-2: exit $TX_EXIT_TC2 (out: $TX_OUT_TC2)"; fi
if grep -q "delegate: installer/install-plugin-codex.sh" <<<"$TX_OUT_TC2"; then pass "T-CODEX-2: plugin-codex in --all when the codex CLI exists"; else fail "T-CODEX-2: plugin-codex not delegated (got: $TX_OUT_TC2)"; fi
rm -rf "$TC2"

echo ""
echo "=== T-CODEX-3: the wizard detects Codex by its CLI ==="
TC3=$(mktemp -d)
make_stubs "$TC3/bin"
printf '#!/bin/sh\nexit 0\n' > "$TC3/bin/codex"; chmod +x "$TC3/bin/codex"
_tx_capture TC3 env UM_DRY_RUN=1 UM_INSTALL_DIR="$TC3/repo" \
  PATH="$TC3/bin:/usr/bin:/bin" HOME="$TC3/fakehome" bash "$INSTALLER" --interactive
if grep -q "✓ Codex (codex CLI)" <<<"$TX_OUT_TC3"; then pass "T-CODEX-3: wizard reports Codex detected"; else fail "T-CODEX-3: wizard did not detect Codex (got: $TX_OUT_TC3)"; fi
rm -rf "$TC3"

# ─── T-CODEX-4: a plugin-only install does not need Docker ───────────────────
# Both plugins install through their tool's CLI; only the server runs Docker. A
# laptop that talks to a remote server has no reason to install it.
echo ""
echo "=== T-CODEX-4: --plugin-codex / --plugin-cc without docker → not refused ==="
TC4=$(mktemp -d)
mkdir -p "$TC4/bin"
for _t in git python3 openssl codex claude; do printf '#!/bin/sh\nexit 0\n' > "$TC4/bin/$_t"; chmod +x "$TC4/bin/$_t"; done
if PATH="/usr/bin:/bin" command -v docker >/dev/null 2>&1; then
  pass "T-CODEX-4: skipped (docker lives in /usr/bin or /bin on this machine)"
else
  for _flag in --plugin-codex --plugin-cc; do
    _tx_capture TC4 env UM_DRY_RUN=1 UM_INSTALL_DIR="$TC4/repo" \
      PATH="$TC4/bin:/usr/bin:/bin" HOME="$TC4/fakehome" bash "$INSTALLER" "$_flag"
    if [ "$TX_EXIT_TC4" -eq 0 ]; then pass "T-CODEX-4: $_flag exits 0 without docker"; else fail "T-CODEX-4: $_flag exit $TX_EXIT_TC4 (out: $TX_OUT_TC4)"; fi
    if ! grep -q "required tools not found" <<<"$TX_OUT_TC4"; then pass "T-CODEX-4: $_flag does not ask for docker"; else fail "T-CODEX-4: $_flag refused (got: $TX_OUT_TC4)"; fi
  done
fi
rm -rf "$TC4"

# ─── T-AGY-1..5: the Antigravity plugin flag (#410) ──────────────────────────
# Every case sets HOME and LOCALAPPDATA to temp folders: on a Windows machine
# with Antigravity installed the real agy.exe sits under the real
# %LOCALAPPDATA%. These are dry runs, so nothing is delegated for real.
delegates_of() { printf '%s\n' "$1" | grep -o 'delegate: [^ ]*' | sort | tr '\n' ' ' || true; }

echo ""
echo "=== T-AGY-1: --plugin-antigravity alone → only the Antigravity installer ==="
# The flag has to be named at every place install.sh lists the component flags.
# Left out of the mode selection, the flag alone would look like no flag at all:
# the wizard on a terminal, or a full install with the server here.
TA1=$(mktemp -d)
make_stubs "$TA1/bin"
printf '#!/bin/sh\nexit 0\n' > "$TA1/bin/agy"; chmod +x "$TA1/bin/agy"
_tx_capture TA1 env UM_DRY_RUN=1 UM_INSTALL_DIR="$TA1/repo" \
  PATH="$TA1/bin:/usr/bin:/bin" HOME="$TA1/fakehome" LOCALAPPDATA="$TA1/localappdata" \
  bash "$INSTALLER" --plugin-antigravity
if [ "$TX_EXIT_TA1" -eq 0 ]; then pass "T-AGY-1: exit 0"; else fail "T-AGY-1: exit $TX_EXIT_TA1 (out: $TX_OUT_TA1)"; fi
if [ "$(delegates_of "$TX_OUT_TA1")" = "delegate: installer/install-plugin-antigravity.sh " ]; then pass "T-AGY-1: the only delegate is install-plugin-antigravity.sh (no server, no CLI, no other plugin)"; else fail "T-AGY-1: delegates were: $(delegates_of "$TX_OUT_TA1")"; fi
if ! grep -q "Detected environment" <<<"$TX_OUT_TA1"; then pass "T-AGY-1: the wizard did not open"; else fail "T-AGY-1: the wizard opened"; fi
rm -rf "$TA1"

echo ""
echo "=== T-AGY-2: Antigravity's data folder without agy on PATH → still delegated ==="
TA2=$(mktemp -d)
make_stubs "$TA2/bin"
mkdir -p "$TA2/fakehome/.gemini/antigravity-cli"
_tx_capture TA2 env UM_DRY_RUN=1 UM_INSTALL_DIR="$TA2/repo" \
  PATH="$TA2/bin:/usr/bin:/bin" HOME="$TA2/fakehome" LOCALAPPDATA="$TA2/localappdata" \
  bash "$INSTALLER" --plugin-antigravity
if grep -q "delegate: installer/install-plugin-antigravity.sh" <<<"$TX_OUT_TA2"; then pass "T-AGY-2: delegated"; else fail "T-AGY-2: not delegated (got: $TX_OUT_TA2)"; fi
rm -rf "$TA2"

echo ""
echo "=== T-AGY-3: no Antigravity → soft-skip; ~/.gemini alone does not count ==="
TA3=$(mktemp -d)
make_stubs "$TA3/bin"
mkdir -p "$TA3/fakehome/.gemini"
_tx_capture TA3 env UM_DRY_RUN=1 UM_INSTALL_DIR="$TA3/repo" \
  PATH="$TA3/bin:/usr/bin:/bin" HOME="$TA3/fakehome" LOCALAPPDATA="$TA3/localappdata" \
  bash "$INSTALLER" --plugin-antigravity
if [ "$TX_EXIT_TA3" -eq 0 ]; then pass "T-AGY-3: exit 0 (soft-skip)"; else fail "T-AGY-3: exit $TX_EXIT_TA3 (out: $TX_OUT_TA3)"; fi
if grep -q "soft-skipping Antigravity plugin" <<<"$TX_OUT_TA3"; then pass "T-AGY-3: soft-skip message printed"; else fail "T-AGY-3: expected soft-skip message (got: $TX_OUT_TA3)"; fi
if [ -z "$(delegates_of "$TX_OUT_TA3")" ]; then pass "T-AGY-3: nothing delegated"; else fail "T-AGY-3: delegates were: $(delegates_of "$TX_OUT_TA3")"; fi
rm -rf "$TA3"

echo ""
echo "=== T-AGY-4: --all includes Antigravity when it is present, not otherwise ==="
TA4=$(mktemp -d)
make_stubs "$TA4/bin"
_tx_capture TA4N env UM_DRY_RUN=1 UM_INSTALL_DIR="$TA4/repo" \
  PATH="$TA4/bin:/usr/bin:/bin" HOME="$TA4/fakehome" LOCALAPPDATA="$TA4/localappdata" \
  bash "$INSTALLER" --all
if ! grep -q "install-plugin-antigravity.sh" <<<"$TX_OUT_TA4N"; then pass "T-AGY-4: --all without Antigravity does not delegate it"; else fail "T-AGY-4: delegated without Antigravity (got: $TX_OUT_TA4N)"; fi
if ! grep -q "soft-skipping Antigravity" <<<"$TX_OUT_TA4N"; then pass "T-AGY-4: --all without Antigravity says nothing about it"; else fail "T-AGY-4: soft-skip noise on --all"; fi
printf '#!/bin/sh\nexit 0\n' > "$TA4/bin/agy"; chmod +x "$TA4/bin/agy"
_tx_capture TA4Y env UM_DRY_RUN=1 UM_INSTALL_DIR="$TA4/repo" \
  PATH="$TA4/bin:/usr/bin:/bin" HOME="$TA4/fakehome" LOCALAPPDATA="$TA4/localappdata" \
  bash "$INSTALLER" --all
if grep -q "delegate: installer/install-plugin-antigravity.sh" <<<"$TX_OUT_TA4Y"; then pass "T-AGY-4: --all with an agy CLI delegates it"; else fail "T-AGY-4: not delegated (got: $TX_OUT_TA4Y)"; fi
if grep -q "delegate: server/install.sh" <<<"$TX_OUT_TA4Y"; then pass "T-AGY-4: --all still installs the server"; else fail "T-AGY-4: server missing from --all"; fi
# No flags and no terminal is the same full install.
_tx_capture TA4D env UM_DRY_RUN=1 UM_INSTALL_DIR="$TA4/repo" \
  PATH="$TA4/bin:/usr/bin:/bin" HOME="$TA4/fakehome" LOCALAPPDATA="$TA4/localappdata" \
  bash "$INSTALLER" </dev/null
if grep -q "delegate: installer/install-plugin-antigravity.sh" <<<"$TX_OUT_TA4D"; then pass "T-AGY-4: a default run with an agy CLI delegates it"; else fail "T-AGY-4: default run did not delegate (got: $TX_OUT_TA4D)"; fi
rm -rf "$TA4"

echo ""
echo "=== T-AGY-5: the wizard detects Antigravity by its CLI ==="
TA5=$(mktemp -d)
make_stubs "$TA5/bin"
printf '#!/bin/sh\nexit 0\n' > "$TA5/bin/agy"; chmod +x "$TA5/bin/agy"
_tx_capture TA5 env UM_DRY_RUN=1 UM_INSTALL_DIR="$TA5/repo" \
  PATH="$TA5/bin:/usr/bin:/bin" HOME="$TA5/fakehome" LOCALAPPDATA="$TA5/localappdata" \
  bash "$INSTALLER" --interactive
if grep -q "✓ Antigravity (agy CLI)" <<<"$TX_OUT_TA5"; then pass "T-AGY-5: wizard reports Antigravity detected"; else fail "T-AGY-5: wizard did not detect Antigravity (got: $TX_OUT_TA5)"; fi
rm -rf "$TA5"

echo ""
echo "=== T-AGY-6: agy.exe only under LOCALAPPDATA → present, as the sub-installer sees it ==="
# install-plugin-antigravity.sh uses an agy.exe under %LOCALAPPDATA%\agy\bin
# when none is on PATH (its N7). The dispatcher and the wizard have to call the
# same machine "present": Antigravity installed on Windows and never run has no
# data folder yet, and install.sh would skip what the sub-installer installs.
TA6=$(mktemp -d)
make_stubs "$TA6/bin"
mkdir -p "$TA6/localappdata/agy/bin"
printf '#!/bin/sh\nexit 0\n' > "$TA6/localappdata/agy/bin/agy.exe"; chmod +x "$TA6/localappdata/agy/bin/agy.exe"
_tx_capture TA6 env UM_DRY_RUN=1 UM_INSTALL_DIR="$TA6/repo" \
  PATH="$TA6/bin:/usr/bin:/bin" HOME="$TA6/fakehome" LOCALAPPDATA="$TA6/localappdata" \
  bash "$INSTALLER" --plugin-antigravity
if grep -q "delegate: installer/install-plugin-antigravity.sh" <<<"$TX_OUT_TA6"; then pass "T-AGY-6: --plugin-antigravity delegates"; else fail "T-AGY-6: not delegated (got: $TX_OUT_TA6)"; fi
if ! grep -q "soft-skipping Antigravity" <<<"$TX_OUT_TA6"; then pass "T-AGY-6: no soft-skip"; else fail "T-AGY-6: soft-skipped with agy.exe under LOCALAPPDATA"; fi
_tx_capture TA6A env UM_DRY_RUN=1 UM_INSTALL_DIR="$TA6/repo" \
  PATH="$TA6/bin:/usr/bin:/bin" HOME="$TA6/fakehome" LOCALAPPDATA="$TA6/localappdata" \
  bash "$INSTALLER" --all
if grep -q "delegate: installer/install-plugin-antigravity.sh" <<<"$TX_OUT_TA6A"; then pass "T-AGY-6: --all delegates it"; else fail "T-AGY-6: --all did not delegate (got: $TX_OUT_TA6A)"; fi
_tx_capture TA6W env UM_DRY_RUN=1 UM_INSTALL_DIR="$TA6/repo" \
  PATH="$TA6/bin:/usr/bin:/bin" HOME="$TA6/fakehome" LOCALAPPDATA="$TA6/localappdata" \
  bash "$INSTALLER" --interactive
if grep -q "✓ Antigravity (agy.exe under" <<<"$TX_OUT_TA6W"; then pass "T-AGY-6: the wizard reports Antigravity detected"; else fail "T-AGY-6: wizard did not detect it (got: $TX_OUT_TA6W)"; fi
if ! grep -q "Antigravity not found" <<<"$TX_OUT_TA6W"; then pass "T-AGY-6: the wizard does not say it will skip"; else fail "T-AGY-6: wizard says not found"; fi
rm -rf "$TA6"

# ─── T-COP-1..5: the GitHub Copilot plugin flag (#410) ───────────────────────
# Dry runs with HOME, LOCALAPPDATA and COPILOT_HOME in temp folders and the
# real copilot off PATH: nothing is delegated for real.
echo ""
echo "=== T-COP-1: --plugin-copilot alone → only the Copilot installer ==="
# Left out of the mode selection, the flag alone would look like no flag at
# all: the wizard on a terminal, or a full install with the server here.
TP1=$(mktemp -d)
make_stubs "$TP1/bin"
printf '#!/bin/sh\nexit 0\n' > "$TP1/bin/copilot"; chmod +x "$TP1/bin/copilot"
_tx_capture TP1 env UM_DRY_RUN=1 UM_INSTALL_DIR="$TP1/repo" \
  PATH="$TP1/bin:/usr/bin:/bin" HOME="$TP1/fakehome" LOCALAPPDATA="$TP1/localappdata" \
  bash "$INSTALLER" --plugin-copilot
if [ "$TX_EXIT_TP1" -eq 0 ]; then pass "T-COP-1: exit 0"; else fail "T-COP-1: exit $TX_EXIT_TP1 (out: $TX_OUT_TP1)"; fi
if [ "$(delegates_of "$TX_OUT_TP1")" = "delegate: installer/install-plugin-copilot.sh " ]; then pass "T-COP-1: the only delegate is install-plugin-copilot.sh (no server, no CLI, no other plugin)"; else fail "T-COP-1: delegates were: $(delegates_of "$TX_OUT_TP1")"; fi
if ! grep -q "Detected environment" <<<"$TX_OUT_TP1"; then pass "T-COP-1: the wizard did not open"; else fail "T-COP-1: the wizard opened"; fi
rm -rf "$TP1"

echo ""
echo "=== T-COP-2: a Copilot home without copilot on PATH → still delegated ==="
TP2=$(mktemp -d)
make_stubs "$TP2/bin"
mkdir -p "$TP2/fakehome/.copilot"
_tx_capture TP2 env -u COPILOT_HOME UM_DRY_RUN=1 UM_INSTALL_DIR="$TP2/repo" \
  PATH="$TP2/bin:/usr/bin:/bin" HOME="$TP2/fakehome" LOCALAPPDATA="$TP2/localappdata" \
  bash "$INSTALLER" --plugin-copilot
if grep -q "delegate: installer/install-plugin-copilot.sh" <<<"$TX_OUT_TP2"; then pass "T-COP-2: ~/.copilot counts"; else fail "T-COP-2: not delegated (got: $TX_OUT_TP2)"; fi
mkdir -p "$TP2/elsewhere"
_tx_capture TP2C env UM_DRY_RUN=1 UM_INSTALL_DIR="$TP2/repo" COPILOT_HOME="$TP2/elsewhere" \
  PATH="$TP2/bin:/usr/bin:/bin" HOME="$TP2/emptyhome" LOCALAPPDATA="$TP2/localappdata" \
  bash "$INSTALLER" --plugin-copilot
if grep -q "delegate: installer/install-plugin-copilot.sh" <<<"$TX_OUT_TP2C"; then pass "T-COP-2: a COPILOT_HOME that exists counts"; else fail "T-COP-2: COPILOT_HOME not honoured (got: $TX_OUT_TP2C)"; fi
rm -rf "$TP2"

echo ""
echo "=== T-COP-3: no Copilot → soft-skip ==="
TP3=$(mktemp -d)
make_stubs "$TP3/bin"
_tx_capture TP3 env UM_DRY_RUN=1 UM_INSTALL_DIR="$TP3/repo" \
  PATH="$TP3/bin:/usr/bin:/bin" HOME="$TP3/fakehome" LOCALAPPDATA="$TP3/localappdata" \
  bash "$INSTALLER" --plugin-copilot
if [ "$TX_EXIT_TP3" -eq 0 ]; then pass "T-COP-3: exit 0 (soft-skip)"; else fail "T-COP-3: exit $TX_EXIT_TP3 (out: $TX_OUT_TP3)"; fi
if grep -q "soft-skipping GitHub Copilot plugin" <<<"$TX_OUT_TP3"; then pass "T-COP-3: soft-skip message printed"; else fail "T-COP-3: expected soft-skip message (got: $TX_OUT_TP3)"; fi
if [ -z "$(delegates_of "$TX_OUT_TP3")" ]; then pass "T-COP-3: nothing delegated"; else fail "T-COP-3: delegates were: $(delegates_of "$TX_OUT_TP3")"; fi
rm -rf "$TP3"

echo ""
echo "=== T-COP-4: --all and a default run include Copilot when it is present, not otherwise ==="
TP4=$(mktemp -d)
make_stubs "$TP4/bin"
_tx_capture TP4N env UM_DRY_RUN=1 UM_INSTALL_DIR="$TP4/repo" \
  PATH="$TP4/bin:/usr/bin:/bin" HOME="$TP4/fakehome" LOCALAPPDATA="$TP4/localappdata" \
  bash "$INSTALLER" --all
if ! grep -q "install-plugin-copilot.sh" <<<"$TX_OUT_TP4N"; then pass "T-COP-4: --all without Copilot does not delegate it"; else fail "T-COP-4: delegated without Copilot (got: $TX_OUT_TP4N)"; fi
if ! grep -q "soft-skipping GitHub Copilot" <<<"$TX_OUT_TP4N"; then pass "T-COP-4: --all without Copilot says nothing about it"; else fail "T-COP-4: soft-skip noise on --all"; fi
printf '#!/bin/sh\nexit 0\n' > "$TP4/bin/copilot"; chmod +x "$TP4/bin/copilot"
_tx_capture TP4Y env UM_DRY_RUN=1 UM_INSTALL_DIR="$TP4/repo" \
  PATH="$TP4/bin:/usr/bin:/bin" HOME="$TP4/fakehome" LOCALAPPDATA="$TP4/localappdata" \
  bash "$INSTALLER" --all
if grep -q "delegate: installer/install-plugin-copilot.sh" <<<"$TX_OUT_TP4Y"; then pass "T-COP-4: --all with a copilot CLI delegates it"; else fail "T-COP-4: not delegated (got: $TX_OUT_TP4Y)"; fi
if grep -q "delegate: server/install.sh" <<<"$TX_OUT_TP4Y"; then pass "T-COP-4: --all still installs the server"; else fail "T-COP-4: server missing from --all"; fi
_tx_capture TP4D env UM_DRY_RUN=1 UM_INSTALL_DIR="$TP4/repo" \
  PATH="$TP4/bin:/usr/bin:/bin" HOME="$TP4/fakehome" LOCALAPPDATA="$TP4/localappdata" \
  bash "$INSTALLER" </dev/null
if grep -q "delegate: installer/install-plugin-copilot.sh" <<<"$TX_OUT_TP4D"; then pass "T-COP-4: a default run with a copilot CLI delegates it"; else fail "T-COP-4: default run did not delegate (got: $TX_OUT_TP4D)"; fi
rm -rf "$TP4"

echo ""
echo "=== T-COP-5: the wizard detects Copilot ==="
TP5=$(mktemp -d)
make_stubs "$TP5/bin"
printf '#!/bin/sh\nexit 0\n' > "$TP5/bin/copilot"; chmod +x "$TP5/bin/copilot"
_tx_capture TP5 env UM_DRY_RUN=1 UM_INSTALL_DIR="$TP5/repo" \
  PATH="$TP5/bin:/usr/bin:/bin" HOME="$TP5/fakehome" LOCALAPPDATA="$TP5/localappdata" \
  bash "$INSTALLER" --interactive
if grep -q "✓ GitHub Copilot (copilot CLI)" <<<"$TX_OUT_TP5"; then pass "T-COP-5: wizard reports Copilot by its CLI"; else fail "T-COP-5: wizard did not detect Copilot (got: $TX_OUT_TP5)"; fi
rm -f "$TP5/bin/copilot"; mkdir -p "$TP5/fakehome/.copilot"
_tx_capture TP5H env -u COPILOT_HOME UM_DRY_RUN=1 UM_INSTALL_DIR="$TP5/repo" \
  PATH="$TP5/bin:/usr/bin:/bin" HOME="$TP5/fakehome" LOCALAPPDATA="$TP5/localappdata" \
  bash "$INSTALLER" --interactive
if grep -q "✓ ~/.copilot (GitHub Copilot; its CLI is not on PATH" <<<"$TX_OUT_TP5H"; then pass "T-COP-5: wizard reports Copilot by its home"; else fail "T-COP-5: wizard did not detect the home (got: $TX_OUT_TP5H)"; fi
rm -rf "$TP5/fakehome/.copilot"
_tx_capture TP5N env UM_DRY_RUN=1 UM_INSTALL_DIR="$TP5/repo" \
  PATH="$TP5/bin:/usr/bin:/bin" HOME="$TP5/fakehome" LOCALAPPDATA="$TP5/localappdata" \
  bash "$INSTALLER" --interactive
if grep -q "✗ GitHub Copilot not found — will skip" <<<"$TX_OUT_TP5N"; then pass "T-COP-5: wizard says it will skip an absent Copilot"; else fail "T-COP-5: no skip line (got: $TX_OUT_TP5N)"; fi
rm -rf "$TP5"

# ─── T-FLAGS-7: --plugin-cc + --cli → two delegations ───────────────────────
echo ""
echo "=== T-FLAGS-7: --plugin-cc + --cli → both install-plugin-cc.sh + install-cli.sh ==="
TF7=$(mktemp -d)
make_stubs "$TF7/bin"
TF7_OUT=$(UM_DRY_RUN=1 UM_INSTALL_DIR="$TF7/repo" \
  env PATH="$TF7/bin:/usr/bin:/bin" bash "$INSTALLER" --plugin-cc --cli 2>&1) && TF7_EXIT=0 || TF7_EXIT=$?
if [ "$TF7_EXIT" -eq 0 ]; then pass "T-FLAGS-7: exit 0"; else fail "T-FLAGS-7: exit $TF7_EXIT (out: $TF7_OUT)"; fi
if grep -q "delegate: installer/install-plugin-cc.sh" <<<"$TF7_OUT"; then pass "T-FLAGS-7: plugin-cc delegated"; else fail "T-FLAGS-7: plugin-cc not delegated (got: $TF7_OUT)"; fi
if grep -q "delegate: installer/install-cli.sh" <<<"$TF7_OUT"; then pass "T-FLAGS-7: cli delegated"; else fail "T-FLAGS-7: cli not delegated (got: $TF7_OUT)"; fi
rm -rf "$TF7"

# ─── T-FLAGS-8: --dry-run prints "delegate:" not "running:" ──────────────────
echo ""
echo "=== T-FLAGS-8: --dry-run → all delegations print 'delegate:' (not 'running:') ==="
TF8=$(mktemp -d)
make_stubs "$TF8/bin"
_tx_capture TF8 env UM_DRY_RUN=1 UM_INSTALL_DIR="$TF8/repo" \
  PATH="$TF8/bin:/usr/bin:/bin" bash "$INSTALLER" --server --cli
if grep -q "delegate:" <<<"$TX_OUT_TF8"; then pass "T-FLAGS-8: 'delegate:' present in dry-run"; else fail "T-FLAGS-8: 'delegate:' not found (got: $TX_OUT_TF8)"; fi
if ! grep -q "running:" <<<"$TX_OUT_TF8"; then pass "T-FLAGS-8: 'running:' absent in dry-run"; else fail "T-FLAGS-8: 'running:' leaked in dry-run"; fi
rm -rf "$TF8"

# ─── T-FLAGS-9: --all triggers server + cli (+ plugins if dirs exist) ────────
echo ""
echo "=== T-FLAGS-9: --all → server + cli at minimum ==="
TF9=$(mktemp -d)
make_stubs "$TF9/bin"
# Use a fake HOME with no .claude or .codex so plugins are skipped
TF9_OUT=$(UM_DRY_RUN=1 UM_INSTALL_DIR="$TF9/repo" \
  env PATH="$TF9/bin:/usr/bin:/bin" HOME="$TF9/fakehome" bash "$INSTALLER" --all 2>&1) && TF9_EXIT=0 || TF9_EXIT=$?
if [ "$TF9_EXIT" -eq 0 ]; then pass "T-FLAGS-9: exit 0"; else fail "T-FLAGS-9: exit $TF9_EXIT (out: $TF9_OUT)"; fi
if grep -q "delegate: server/install.sh" <<<"$TF9_OUT"; then pass "T-FLAGS-9: server in --all"; else fail "T-FLAGS-9: server not in --all (got: $TF9_OUT)"; fi
if grep -q "delegate: installer/install-cli.sh" <<<"$TF9_OUT"; then pass "T-FLAGS-9: cli in --all"; else fail "T-FLAGS-9: cli not in --all (got: $TF9_OUT)"; fi
rm -rf "$TF9"

# ─── T-FLAGS-10: --all with a claude CLI → plugin-cc also delegated ──────────
echo ""
echo "=== T-FLAGS-10: --all + claude CLI → plugin-cc also delegated ==="
TF10=$(mktemp -d)
make_stubs "$TF10/bin"
printf '#!/bin/sh\nexit 0\n' > "$TF10/bin/claude"; chmod +x "$TF10/bin/claude"
TF10_OUT=$(UM_DRY_RUN=1 UM_INSTALL_DIR="$TF10/repo" \
  env PATH="$TF10/bin:/usr/bin:/bin" HOME="$TF10/fakehome" bash "$INSTALLER" --all 2>&1) && TF10_EXIT=0 || TF10_EXIT=$?
if [ "$TF10_EXIT" -eq 0 ]; then pass "T-FLAGS-10: exit 0"; else fail "T-FLAGS-10: exit $TF10_EXIT (out: $TF10_OUT)"; fi
if grep -q "delegate: installer/install-plugin-cc.sh" <<<"$TF10_OUT"; then pass "T-FLAGS-10: plugin-cc in --all when the claude CLI exists"; else fail "T-FLAGS-10: plugin-cc not delegated (got: $TF10_OUT)"; fi
rm -rf "$TF10"

# ─── T-FLAGS-11: --yes propagates to passthrough args ────────────────────────
# v0.7 contract: --yes + server in scope refuses on missing API key, so we set
# a fake OPENAI_API_KEY so this delegation-propagation test stays green.
echo ""
echo "=== T-FLAGS-11: --yes propagates to delegation line ==="
TF11=$(mktemp -d)
make_stubs "$TF11/bin"
TF11_OUT=$(UM_DRY_RUN=1 UM_INSTALL_DIR="$TF11/repo" \
  env PATH="$TF11/bin:/usr/bin:/bin" OPENAI_API_KEY=sk-fake-test-key bash "$INSTALLER" --server --yes 2>&1) && TF11_EXIT=0 || TF11_EXIT=$?
if [ "$TF11_EXIT" -eq 0 ]; then pass "T-FLAGS-11: exit 0"; else fail "T-FLAGS-11: exit $TF11_EXIT (out: $TF11_OUT)"; fi
if grep -q "delegate: server/install.sh.*--yes" <<<"$TF11_OUT"; then pass "T-FLAGS-11: --yes in delegation args"; else fail "T-FLAGS-11: --yes not propagated (got: $TF11_OUT)"; fi
rm -rf "$TF11"

# ─── T-FLAGS-12: --server-url propagates to delegation ───────────────────────
echo ""
echo "=== T-FLAGS-12: --server-url propagates to delegation ==="
TF12=$(mktemp -d)
make_stubs "$TF12/bin"
TF12_OUT=$(UM_DRY_RUN=1 UM_INSTALL_DIR="$TF12/repo" \
  env PATH="$TF12/bin:/usr/bin:/bin" bash "$INSTALLER" --cli --server-url http://pi:6335 2>&1) && TF12_EXIT=0 || TF12_EXIT=$?
if [ "$TF12_EXIT" -eq 0 ]; then pass "T-FLAGS-12: exit 0"; else fail "T-FLAGS-12: exit $TF12_EXIT (out: $TF12_OUT)"; fi
if grep -q "delegate: installer/install-cli.sh.*--server-url" <<<"$TF12_OUT"; then pass "T-FLAGS-12: --server-url in delegation args"; else fail "T-FLAGS-12: --server-url not propagated (got: $TF12_OUT)"; fi
rm -rf "$TF12"

# ─── T-FLAGS-13: --skip-docker goes to SERVER delegate ONLY (not CLI) ────────
echo ""
echo "=== T-FLAGS-13: --skip-docker → server/install.sh only; NOT to install-cli.sh ==="
TF13=$(mktemp -d)
make_stubs "$TF13/bin"
TF13_OUT=$(UM_DRY_RUN=1 UM_INSTALL_DIR="$TF13/repo" \
  env PATH="$TF13/bin:/usr/bin:/bin" bash "$INSTALLER" --server --cli --skip-docker 2>&1) && TF13_EXIT=0 || TF13_EXIT=$?
if [ "$TF13_EXIT" -eq 0 ]; then pass "T-FLAGS-13: exit 0 with --skip-docker"; else fail "T-FLAGS-13: exit $TF13_EXIT (out: $TF13_OUT)"; fi
if grep -q "delegate: server/install.sh" <<<"$TF13_OUT"; then pass "T-FLAGS-13: server still delegated with --skip-docker"; else fail "T-FLAGS-13: server not delegated (got: $TF13_OUT)"; fi
# --skip-docker must appear in the server delegation line
if grep -q "\-\-skip-docker" < <(grep "delegate: server/install.sh" <<<"$TF13_OUT"); then pass "T-FLAGS-13: --skip-docker in server delegation args"; else fail "T-FLAGS-13: --skip-docker not in server delegation args (got: $TF13_OUT)"; fi
# --skip-docker must NOT appear in the CLI delegation line
if ! grep -q "\-\-skip-docker" < <(grep "delegate: installer/install-cli.sh" <<<"$TF13_OUT"); then pass "T-FLAGS-13: --skip-docker NOT in cli delegation args"; else fail "T-FLAGS-13: --skip-docker leaked to cli delegation (got: $TF13_OUT)"; fi
rm -rf "$TF13"

# ─── T-FLAGS-14: --no-path propagates to delegation args ─────────────────────
echo ""
echo "=== T-FLAGS-14: --no-path propagates to delegation ==="
TF14=$(mktemp -d)
make_stubs "$TF14/bin"
TF14_OUT=$(UM_DRY_RUN=1 UM_INSTALL_DIR="$TF14/repo" \
  env PATH="$TF14/bin:/usr/bin:/bin" bash "$INSTALLER" --cli --no-path 2>&1) && TF14_EXIT=0 || TF14_EXIT=$?
if [ "$TF14_EXIT" -eq 0 ]; then pass "T-FLAGS-14: exit 0 with --no-path"; else fail "T-FLAGS-14: exit $TF14_EXIT (out: $TF14_OUT)"; fi
if grep -q "delegate: installer/install-cli.sh" <<<"$TF14_OUT"; then pass "T-FLAGS-14: cli still delegated with --no-path"; else fail "T-FLAGS-14: cli not delegated (got: $TF14_OUT)"; fi
if grep -qE "delegate: installer/install-cli.sh.*--no-path|--no-path.*delegate: installer/install-cli.sh" <<<"$TF14_OUT"; then pass "T-FLAGS-14: --no-path propagates in delegation args"; else fail "T-FLAGS-14: --no-path not in delegation args (got: $TF14_OUT)"; fi
rm -rf "$TF14"

# ─── T-FLAGS-13B: --cli --skip-docker succeeds (BUG-3 regression guard) ──────
echo ""
echo "=== T-FLAGS-13B: --cli --skip-docker should succeed (--skip-docker must NOT reach install-cli.sh) ==="
TF13B=$(mktemp -d)
make_stubs "$TF13B/bin"
TF13B_OUT=$(UM_DRY_RUN=1 UM_INSTALL_DIR="$TF13B/repo" \
  env PATH="$TF13B/bin:/usr/bin:/bin" bash "$INSTALLER" --cli --skip-docker 2>&1) && TF13B_EXIT=0 || TF13B_EXIT=$?
if [ "$TF13B_EXIT" -eq 0 ]; then pass "T-FLAGS-13B: --cli --skip-docker exits 0 (no crash)"; else fail "T-FLAGS-13B: exit $TF13B_EXIT — --skip-docker reached install-cli.sh (out: $TF13B_OUT)"; fi
if grep -q "delegate: installer/install-cli.sh" <<<"$TF13B_OUT"; then pass "T-FLAGS-13B: cli still delegated"; else fail "T-FLAGS-13B: cli not delegated (got: $TF13B_OUT)"; fi
if ! grep -q "\-\-skip-docker" < <(grep "delegate: installer/install-cli.sh" <<<"$TF13B_OUT"); then pass "T-FLAGS-13B: --skip-docker filtered from cli delegation"; else fail "T-FLAGS-13B: --skip-docker leaked to cli (got: $TF13B_OUT)"; fi
rm -rf "$TF13B"

# ─── T-FLAGS-18: --dry-run propagates to delegation line ─────────────────────
echo ""
echo "=== T-FLAGS-18: --dry-run propagates in delegation args ==="
TF18=$(mktemp -d)
make_stubs "$TF18/bin"
TF18_OUT=$(UM_DRY_RUN=1 UM_INSTALL_DIR="$TF18/repo" \
  env PATH="$TF18/bin:/usr/bin:/bin" bash "$INSTALLER" --server --cli --dry-run 2>&1) && TF18_EXIT=0 || TF18_EXIT=$?
if [ "$TF18_EXIT" -eq 0 ]; then pass "T-FLAGS-18: exit 0"; else fail "T-FLAGS-18: exit $TF18_EXIT (out: $TF18_OUT)"; fi
# Both server and cli delegation lines should include --dry-run
if grep -q "\-\-dry-run" < <(grep "delegate: server/install.sh" <<<"$TF18_OUT"); then pass "T-FLAGS-18: --dry-run in server delegation"; else fail "T-FLAGS-18: --dry-run not in server delegation (got: $TF18_OUT)"; fi
if grep -q "\-\-dry-run" < <(grep "delegate: installer/install-cli.sh" <<<"$TF18_OUT"); then pass "T-FLAGS-18: --dry-run in cli delegation"; else fail "T-FLAGS-18: --dry-run not in cli delegation (got: $TF18_OUT)"; fi
rm -rf "$TF18"

# ─── T-FLAGS-15: --interactive launches wizard (header + detect env) ─────────
echo ""
echo "=== T-FLAGS-15: --interactive (real wizard) prints header and detected env ==="
TF15=$(mktemp -d)
make_stubs "$TF15/bin"
_tx_capture TF15 env UM_DRY_RUN=1 UM_INSTALL_DIR="$TF15/repo" \
  PATH="$TF15/bin:/usr/bin:/bin" bash "$INSTALLER" --interactive
# Real wizard must print the installer header and detected environment
if grep -q "Detected environment:" <<<"$TX_OUT_TF15"; then pass "T-FLAGS-15: wizard header/detect printed"; else fail "T-FLAGS-15: expected wizard header (got: $TX_OUT_TF15)"; fi
rm -rf "$TF15"

# (T-PCC-1..3 retired 2026-10-14: they pinned the old copy route, which put
# prompts in ~/.claude/plugins/universal-memory and UM_PROMPT_DIR in the shell rc.
# Claude Code never loads that copy; install-plugin-cc.test.sh P1 now pins that
# neither is written.)

# ─── T-FLAGS-16: --server alone with a claude CLI → plugin-cc NOT triggered
echo ""
echo "=== T-FLAGS-16: --server with a claude CLI → plugin-cc NOT delegated ==="
TF16=$(mktemp -d)
make_stubs "$TF16/bin"
printf '#!/bin/sh\nexit 0\n' > "$TF16/bin/claude"; chmod +x "$TF16/bin/claude"
TF16_OUT=$(UM_DRY_RUN=1 UM_INSTALL_DIR="$TF16/repo" \
  env PATH="$TF16/bin:/usr/bin:/bin" HOME="$TF16/fakehome" bash "$INSTALLER" --server 2>&1) && TF16_EXIT=0 || TF16_EXIT=$?
if [ "$TF16_EXIT" -eq 0 ]; then pass "T-FLAGS-16: exit 0"; else fail "T-FLAGS-16: exit $TF16_EXIT (out: $TF16_OUT)"; fi
if ! grep -q "delegate: installer/install-plugin-cc.sh" <<<"$TF16_OUT"; then pass "T-FLAGS-16: plugin-cc NOT triggered by --server alone"; else fail "T-FLAGS-16: plugin-cc incorrectly triggered (got: $TF16_OUT)"; fi
rm -rf "$TF16"

# ─── T-FLAGS-17: --yes alone (no other flags, non-TTY) = --all back-compat ───
# v0.7 contract: --yes + server in scope (--all back-compat puts it in scope)
# refuses on missing API key, so we set a fake OPENAI_API_KEY here.
echo ""
echo "=== T-FLAGS-17: --yes alone (non-TTY) → treated as --all ==="
TF17=$(mktemp -d)
make_stubs "$TF17/bin"
# Use a fake HOME with no .claude or .codex so plugins are skipped
TF17_OUT=$(UM_DRY_RUN=1 UM_INSTALL_DIR="$TF17/repo" \
  env PATH="$TF17/bin:/usr/bin:/bin" HOME="$TF17/fakehome" OPENAI_API_KEY=sk-fake-test-key bash "$INSTALLER" --yes 2>&1 </dev/null) && TF17_EXIT=0 || TF17_EXIT=$?
if [ "$TF17_EXIT" -eq 0 ]; then pass "T-FLAGS-17: exit 0"; else fail "T-FLAGS-17: exit $TF17_EXIT (out: $TF17_OUT)"; fi
if grep -q "delegate: server/install.sh" <<<"$TF17_OUT"; then pass "T-FLAGS-17: --yes alone triggers server (--all back-compat)"; else fail "T-FLAGS-17: server not triggered (got: $TF17_OUT)"; fi
if grep -q "delegate: installer/install-cli.sh" <<<"$TF17_OUT"; then pass "T-FLAGS-17: --yes alone triggers cli (--all back-compat)"; else fail "T-FLAGS-17: cli not triggered (got: $TF17_OUT)"; fi
rm -rf "$TF17"

# ─── T-FLAGS-19 (v0.7 G2.3): --yes + --server WITHOUT API key → exit 1 ───────
echo ""
echo "=== T-FLAGS-19: --yes --server WITHOUT API key → refuses with exit 1 (v0.7 contract) ==="
TF19=$(mktemp -d)
make_stubs "$TF19/bin"
# env -i strips OPENAI_API_KEY (and all other inherited vars) so we get a
# deterministic missing-key state regardless of the runner's shell env.
TF19_OUT=$(env -i PATH="$TF19/bin:/usr/bin:/bin" HOME="$TF19/fakehome" \
  UM_DRY_RUN=1 UM_INSTALL_DIR="$TF19/repo" \
  bash "$INSTALLER" --server --yes 2>&1) && TF19_EXIT=0 || TF19_EXIT=$?
if [ "$TF19_EXIT" -ne 0 ]; then pass "T-FLAGS-19: non-zero exit (refuses on missing key)"; else fail "T-FLAGS-19: expected non-zero exit, got 0 (out: $TF19_OUT)"; fi
if grep -qi "OPENAI_API_KEY" <<<"$TF19_OUT"; then pass "T-FLAGS-19: error names the missing var"; else fail "T-FLAGS-19: error didn't name OPENAI_API_KEY (got: $TF19_OUT)"; fi
if grep -q "provider-prefixed" <<<"$TF19_OUT"; then pass "T-FLAGS-19: error explains the provider-prefixed key contract"; else fail "T-FLAGS-19: error didn't explain the key contract (got: $TF19_OUT)"; fi
rm -rf "$TF19"

# ─── T-FLAGS-20 (v0.7 G2.3): --yes + --cli alone (no server) does NOT require key ─
echo ""
echo "=== T-FLAGS-20: --yes --cli alone (no server) does NOT trigger key guard ==="
TF20=$(mktemp -d)
make_stubs "$TF20/bin"
TF20_OUT=$(env -i PATH="$TF20/bin:/usr/bin:/bin" HOME="$TF20/fakehome" \
  UM_DRY_RUN=1 UM_INSTALL_DIR="$TF20/repo" \
  bash "$INSTALLER" --cli --yes 2>&1) && TF20_EXIT=0 || TF20_EXIT=$?
if [ "$TF20_EXIT" -eq 0 ]; then pass "T-FLAGS-20: --cli --yes exits 0 with no key (CLI doesn't need key)"; else fail "T-FLAGS-20: exit $TF20_EXIT (out: $TF20_OUT)"; fi
if grep -q "delegate: installer/install-cli.sh" <<<"$TF20_OUT"; then pass "T-FLAGS-20: cli still delegated"; else fail "T-FLAGS-20: cli not delegated (got: $TF20_OUT)"; fi
rm -rf "$TF20"

# ─── T-FLAGS-21 (v0.7 G2.3): --yes + --server with UM_OPENAI_API_KEY also accepted ─
echo ""
echo "=== T-FLAGS-21: --yes + --server accepts UM_OPENAI_API_KEY (alt env var) ==="
TF21=$(mktemp -d)
make_stubs "$TF21/bin"
TF21_OUT=$(env -i PATH="$TF21/bin:/usr/bin:/bin" HOME="$TF21/fakehome" \
  UM_DRY_RUN=1 UM_INSTALL_DIR="$TF21/repo" UM_OPENAI_API_KEY=sk-fake-um-prefix \
  bash "$INSTALLER" --server --yes 2>&1) && TF21_EXIT=0 || TF21_EXIT=$?
if [ "$TF21_EXIT" -eq 0 ]; then pass "T-FLAGS-21: exit 0 with UM_OPENAI_API_KEY"; else fail "T-FLAGS-21: exit $TF21_EXIT (out: $TF21_OUT)"; fi
if grep -q "delegate: server/install.sh" <<<"$TF21_OUT"; then pass "T-FLAGS-21: server delegated when alt key var set"; else fail "T-FLAGS-21: server not delegated (got: $TF21_OUT)"; fi
rm -rf "$TF21"

# ─── T-FLAGS-22 (v0.7 G2.3): --yes + Ollama provider does NOT require API key ─
echo ""
echo "=== T-FLAGS-22: --yes + UM_*_PROVIDER=ollama does NOT require API key ==="
TF22=$(mktemp -d)
make_stubs "$TF22/bin"
TF22_OUT=$(env -i PATH="$TF22/bin:/usr/bin:/bin" HOME="$TF22/fakehome" \
  UM_DRY_RUN=1 UM_INSTALL_DIR="$TF22/repo" \
  UM_EMBEDDING_PROVIDER=ollama UM_SUMMARIZER_PROVIDER=ollama UM_FACTS_PROVIDER=ollama \
  bash "$INSTALLER" --server --yes 2>&1) && TF22_EXIT=0 || TF22_EXIT=$?
if [ "$TF22_EXIT" -eq 0 ]; then pass "T-FLAGS-22: ollama path skips key guard"; else fail "T-FLAGS-22: exit $TF22_EXIT (out: $TF22_OUT)"; fi
if grep -q "delegate: server/install.sh" <<<"$TF22_OUT"; then pass "T-FLAGS-22: server delegated under ollama config"; else fail "T-FLAGS-22: server not delegated (got: $TF22_OUT)"; fi
rm -rf "$TF22"

# ─── T-FLAGS-22B: --yes over an existing install reads its providers ─────────
# The key guard looked only at the environment, so a plain `--yes` re-run of an
# Ollama install was refused for a missing OpenAI key. server/install.sh keeps
# the providers, and the Anthropic and Google keys, that server/.env has. It
# takes the OpenAI key from the environment only, so that one is still required.
echo ""
echo "=== T-FLAGS-22B: --yes re-run reads the providers in server/.env ==="
TF22B=$(mktemp -d)
make_stubs "$TF22B/bin"; mkdir -p "$TF22B/repo/server" "$TF22B/repo/.git"
# _tf22b <label> <refusal, or empty for accepted> <.env text> [VAR=value ...]
_tf22b() {
  local label="$1" want="$2" out rc=0; printf '%b' "$3" > "$TF22B/repo/server/.env"; shift 3
  out=$(env -i PATH="$TF22B/bin:/usr/bin:/bin" HOME="$TF22B/fakehome" UM_DRY_RUN=1 \
    UM_INSTALL_DIR="$TF22B/repo" "$@" bash "$INSTALLER" --server --yes 2>&1) || rc=$?
  if [ -z "$want" ]; then
    if [ "$rc" -eq 0 ] && grep -q "delegate: server/install.sh" <<<"$out"; then pass "T-FLAGS-22B: $label"; else fail "T-FLAGS-22B: $label (exit $rc: $out)"; fi
  elif [ "$rc" -ne 0 ] && grep -qF -- "$want" <<<"$out"; then pass "T-FLAGS-22B: $label"; else fail "T-FLAGS-22B: $label (exit $rc: $out)"; fi
}
TF22B_OLLAMA='UM_EMBEDDING_PROVIDER=ollama\nUM_SUMMARIZER_PROVIDER=ollama\nUM_FACTS_PROVIDER=ollama\n'
_tf22b "an Ollama install needs no key" "" "$TF22B_OLLAMA"
_tf22b "quotes, comments and export are read as compose reads them" "" \
  'UM_EMBEDDING_PROVIDER=openai\nUM_EMBEDDING_PROVIDER="ollama" # local\nexport UM_SUMMARIZER_PROVIDER=ollama\r\n  UM_FACTS_PROVIDER = ollama\n'
_tf22b "a key already in server/.env counts" "" \
  'UM_EMBEDDING_PROVIDER=google\nGOOGLE_API_KEY=AIzaX\nUM_SUMMARIZER_PROVIDER=anthropic\nUM_ANTHROPIC_API_KEY=sk-ant-x\nUM_FACTS_PROVIDER=ollama\n'
_tf22b "a key missing from both is named" "anthropic: set UM_ANTHROPIC_API_KEY" \
  'UM_EMBEDDING_PROVIDER=ollama\nUM_SUMMARIZER_PROVIDER=anthropic\nANTHROPIC_API_KEY=\nUM_FACTS_PROVIDER=ollama\n'
_tf22b "an exported provider beats server/.env" "openai: set UM_OPENAI_API_KEY" "$TF22B_OLLAMA" UM_FACTS_PROVIDER=openai
_tf22b "the OpenAI key must still be exported" "openai: set UM_OPENAI_API_KEY" 'OPENAI_API_KEY=sk-in-the-file\n'
rm -rf "$TF22B"

# ─── T-WIZ-PREREQ: the wizard stops at a missing prerequisite before asking more ──
# The 2026-10-14 clean-room install: the wizard printed "✗ python3 not found",
# then asked for the component, the vault, the provider and "Proceed?", and only
# then failed. It also never checked PyYAML for a server install, which
# server/install.sh then refuses. Here python3 exists but cannot import yaml.
echo ""
echo "=== T-WIZ-PREREQ: wizard fails fast on missing PyYAML ==="
TWP=$(mktemp -d)
make_stubs "$TWP/bin"
printf '#!/usr/bin/env bash\n[[ "$*" == *"import yaml"* ]] && exit 1\nexit 0\n' > "$TWP/bin/python3"
chmod +x "$TWP/bin/python3"
TWP_OUT=$(printf '1\n\n\n\n\n\n' | env PATH="$TWP/bin:/usr/bin:/bin" HOME="$TWP" \
  UM_INSTALL_DIR="$TWP/repo" bash "$INSTALLER" --interactive 2>&1) && TWP_EXIT=0 || TWP_EXIT=$?
if [ "$TWP_EXIT" -ne 0 ]; then pass "T-WIZ-PREREQ: non-zero exit"; else fail "T-WIZ-PREREQ: expected non-zero exit"; fi
if grep -q "required tools not found.*PyYAML" <<<"$TWP_OUT"; then pass "T-WIZ-PREREQ: names PyYAML"; else fail "T-WIZ-PREREQ: PyYAML not named (got: $TWP_OUT)"; fi
# `read -p` prompts are silent without a TTY; the provider menu is echoed, so it marks "asked more".
if grep -q "Provider setup" <<<"$TWP_OUT"; then fail "T-WIZ-PREREQ: kept asking before failing"; else pass "T-WIZ-PREREQ: fails before the next prompt"; fi
if grep -q "PyYAML: .*apt install python3-yaml" <<<"$TWP_OUT"; then pass "T-WIZ-PREREQ: apt hint shown"; else fail "T-WIZ-PREREQ: no apt hint"; fi
if grep -q "v0\.5\.0" <<<"$TWP_OUT"; then fail "T-WIZ-PREREQ: stale v0.5.0 banner"; else pass "T-WIZ-PREREQ: banner not pinned to v0.5.0"; fi
rm -rf "$TWP"

# ─── T-WIZ-CAPTURE: a server install turns capture on ────────────────────────
# Operator rulings 2026-10-14: a fresh install that cannot capture is not what a
# user asked for (the clean-room install got 403 on its first capture and needed
# a .env edit + restart). Server installs, wizard and --yes / flag alike, hand
# server/install.sh UM_MCP_WRITE_ENABLED=true + UM_MOUNT_MODE=rw. Stub
# server/install.sh and install-cli.sh report what they got.
_capture_repo() {
  local repo="$1"
  mkdir -p "$repo/server" "$repo/installer" "$repo/.git"
  # shellcheck disable=SC2016  # the stub expands these when it runs, not here
  printf '#!/usr/bin/env bash\necho "CAPTURE writes=${UM_MCP_WRITE_ENABLED:-unset} mount=${UM_MOUNT_MODE:-unset}"\n' | tee "$repo/server/install.sh" > "$repo/installer/install-cli.sh"
}
echo ""
echo "=== T-WIZ-CAPTURE: wizard server install passes writes on ==="
TWC=$(mktemp -d)
make_stubs "$TWC/bin"; _capture_repo "$TWC/repo"
TWC_OUT=$(cd "$TWC" && printf '4\n\n4\nY\n' | env PATH="$TWC/bin:/usr/bin:/bin" HOME="$TWC" \
  UM_INSTALL_DIR="$TWC/repo" bash "$INSTALLER" --interactive 2>&1) || true
if grep -q "CAPTURE writes=true mount=rw" <<<"$TWC_OUT"; then pass "T-WIZ-CAPTURE: server/install.sh gets writes on + rw"; else fail "T-WIZ-CAPTURE: capture not on (got: $(echo "$TWC_OUT" | grep CAPTURE))"; fi
if grep -q "Capture: on" <<<"$TWC_OUT"; then pass "T-WIZ-CAPTURE: summary says capture is on"; else fail "T-WIZ-CAPTURE: summary silent about capture"; fi
# An explicit export still wins (an operator who wants a read-only server).
TWC_OUT=$(cd "$TWC" && printf '4\n\n4\nY\n' | env PATH="$TWC/bin:/usr/bin:/bin" HOME="$TWC" UM_MCP_WRITE_ENABLED=false UM_MOUNT_MODE=ro \
  UM_INSTALL_DIR="$TWC/repo" bash "$INSTALLER" --interactive 2>&1) || true
if grep -q "CAPTURE writes=false mount=ro" <<<"$TWC_OUT"; then pass "T-WIZ-CAPTURE: an explicit export wins"; else fail "T-WIZ-CAPTURE: explicit export overridden (got: $(echo "$TWC_OUT" | grep CAPTURE))"; fi
# _twc_yes <pair> <label> [VAR=value ...]: a `--server --yes` install into
# $TWC/repo with those exports must hand server/install.sh exactly that pair.
_twc_yes() {
  local want="$1" label="$2" out; shift 2
  out=$(env PATH="$TWC/bin:/usr/bin:/bin" HOME="$TWC" OPENAI_API_KEY=sk-test "$@" \
    UM_INSTALL_DIR="$TWC/repo" bash "$INSTALLER" --server --yes 2>&1) || true
  if grep -qx "CAPTURE $want" <<<"$out"; then pass "T-WIZ-CAPTURE: $label"; else fail "T-WIZ-CAPTURE: $label (got: $(echo "$out" | grep CAPTURE))"; fi
}
# --yes / flag installs turn capture on too (operator ruling 2026-10-14, so an
# AI agent driving the non-interactive path gets a server that accepts
# captures); an explicit export still wins there as well. The --cli-only
# control installs no server, so nothing is exported.
_twc_yes "writes=true mount=rw" "--yes server install turns capture on"
_twc_yes "writes=false mount=ro" "--yes honours an explicit export" UM_MCP_WRITE_ENABLED=false UM_MOUNT_MODE=ro
TWC_OUT=$(env PATH="$TWC/bin:/usr/bin:/bin" HOME="$TWC" UM_INSTALL_DIR="$TWC/repo" bash "$INSTALLER" --cli --yes 2>&1) || true
if [ "$(echo "$TWC_OUT" | grep -c "CAPTURE")" = 1 ] && grep -q "CAPTURE writes=unset mount=unset" <<<"$TWC_OUT"; then pass "T-WIZ-CAPTURE: --cli-only exports nothing"; else fail "T-WIZ-CAPTURE: --cli got capture vars (got: $(echo "$TWC_OUT" | grep CAPTURE | tr '\n' ' '))"; fi
# Either switch exported alone sets the other to match: server/install.sh
# refuses a rw mount without writes, and writes on a ro mount fail every
# capture. The numeric forms server/install.sh accepts count too.
_twc_yes "writes=false mount=ro" "writes=false alone gets a ro mount" UM_MCP_WRITE_ENABLED=false
_twc_yes "writes=0 mount=ro" "writes=0 alone gets a ro mount" UM_MCP_WRITE_ENABLED=0
_twc_yes "writes=1 mount=rw" "writes=1 alone gets a rw mount" UM_MCP_WRITE_ENABLED=1
_twc_yes "writes=false mount=ro" "mount=ro alone gets writes off" UM_MOUNT_MODE=ro
_twc_yes "writes=true mount=rw" "mount=rw alone gets writes on" UM_MOUNT_MODE=rw
# The README's literal command has no component flag: --yes alone expands to
# --all, and capture must be on by the time the server installer runs (FCP
# pass 1 HOLD: moving the call above that expansion left every suite green).
for _twc_args in "--yes" "--all --yes"; do
  # shellcheck disable=SC2086  # word-split the flag list on purpose
  TWC_OUT=$(env PATH="$TWC/bin:/usr/bin:/bin" HOME="$TWC" OPENAI_API_KEY=sk-test \
    UM_INSTALL_DIR="$TWC/repo" bash "$INSTALLER" $_twc_args 2>&1) || true
  if [ "$(echo "$TWC_OUT" | grep -cx "CAPTURE writes=true mount=rw")" = 2 ]; then pass "T-WIZ-CAPTURE: '$_twc_args' hands both installers capture on"; else fail "T-WIZ-CAPTURE: '$_twc_args' (got: $(echo "$TWC_OUT" | grep CAPTURE | tr '\n' ' '))"; fi
done
# A re-run over an existing server/.env exports nothing, so server/install.sh
# keeps the switches written there (operator ruling 2026-10-15: a read-only
# choice survives a re-run).
printf 'UM_MCP_WRITE_ENABLED=false\nUM_MOUNT_MODE=ro\n' > "$TWC/repo/server/.env"
_twc_yes "writes=unset mount=unset" "--yes re-run keeps server/.env's switches"
TWC_OUT=$(cd "$TWC" && printf '4\n\n4\nY\n' | env PATH="$TWC/bin:/usr/bin:/bin" HOME="$TWC" \
  UM_INSTALL_DIR="$TWC/repo" bash "$INSTALLER" --interactive 2>&1) || true
if grep -q "CAPTURE writes=unset mount=unset" <<<"$TWC_OUT" && grep -q "Capture: as set in the existing server/.env" <<<"$TWC_OUT"; then pass "T-WIZ-CAPTURE: wizard re-run keeps server/.env's switches and says so"; else fail "T-WIZ-CAPTURE: wizard re-run (got: $(echo "$TWC_OUT" | grep -i capture | tr '\n' ' '))"; fi
# An export on a re-run still moves both switches: the mount must not come from
# .env, or writes=true lands on a ro mount (every capture fails) and
# writes=false on a rw one (server/install.sh refuses).
_twc_yes "writes=true mount=rw" "re-run exporting writes=true gets rw" UM_MCP_WRITE_ENABLED=true
_twc_yes "writes=true mount=rw" "re-run exporting mount=rw gets writes on" UM_MOUNT_MODE=rw
printf 'UM_MCP_WRITE_ENABLED=true\nUM_MOUNT_MODE=rw\n' > "$TWC/repo/server/.env"
_twc_yes "writes=false mount=ro" "re-run exporting writes=false gets ro" UM_MCP_WRITE_ENABLED=false
_twc_yes "writes=false mount=ro" "re-run exporting mount=ro gets writes off" UM_MOUNT_MODE=ro
rm -f "$TWC/repo/server/.env"
rm -rf "$TWC"
# ─── T-SUMMARIZER: both installers are handed one UM_SUMMARIZER ──────────────
# server/install.sh announced "defaulting UM_SUMMARIZER=claude-agent-sdk" when a
# claude CLI was present, then install-cli.sh rewrote the same rc block from the
# environment with openai (the 2026-10-14 clean-room install ended up on openai).
# The dispatcher now picks the value once and exports it to every delegate.
_summarizer_repo() {
  local repo="$1"
  mkdir -p "$repo/server" "$repo/installer" "$repo/.git"
  # shellcheck disable=SC2016  # the stubs expand this when they run, not here
  printf '#!/usr/bin/env bash\necho "SUMMARIZER ${UM_SUMMARIZER:-unset}"\n' | tee "$repo/server/install.sh" > "$repo/installer/install-cli.sh"
}
echo ""
echo "=== T-SUMMARIZER: one UM_SUMMARIZER for server + CLI ==="
TSU=$(mktemp -d)
make_stubs "$TSU/bin"; _summarizer_repo "$TSU/repo"
TSU_OUT=$(env PATH="$TSU/bin:/usr/bin:/bin" HOME="$TSU" OPENAI_API_KEY=sk-test UM_INSTALL_DIR="$TSU/repo" \
  bash "$INSTALLER" --server --cli --yes 2>&1) || true
if [ "$(echo "$TSU_OUT" | grep -c "SUMMARIZER openai")" = 2 ]; then pass "T-SUMMARIZER: no claude CLI -> openai for both"; else fail "T-SUMMARIZER: got $(echo "$TSU_OUT" | grep SUMMARIZER | tr '\n' ' ')"; fi
printf '#!/bin/sh\nexit 0\n' > "$TSU/bin/claude"; chmod +x "$TSU/bin/claude"
TSU_OUT=$(env PATH="$TSU/bin:/usr/bin:/bin" HOME="$TSU" OPENAI_API_KEY=sk-test UM_INSTALL_DIR="$TSU/repo" \
  bash "$INSTALLER" --server --cli --yes 2>&1) || true
if [ "$(echo "$TSU_OUT" | grep -c "SUMMARIZER claude-agent-sdk")" = 2 ]; then pass "T-SUMMARIZER: claude CLI -> claude-agent-sdk for both"; else fail "T-SUMMARIZER: got $(echo "$TSU_OUT" | grep SUMMARIZER | tr '\n' ' ')"; fi
TSU_OUT=$(env PATH="$TSU/bin:/usr/bin:/bin" HOME="$TSU" OPENAI_API_KEY=sk-test UM_SUMMARIZER=openai UM_INSTALL_DIR="$TSU/repo" \
  bash "$INSTALLER" --server --cli --yes 2>&1) || true
if [ "$(echo "$TSU_OUT" | grep -c "SUMMARIZER openai")" = 2 ]; then pass "T-SUMMARIZER: an explicit export wins"; else fail "T-SUMMARIZER: got $(echo "$TSU_OUT" | grep SUMMARIZER | tr '\n' ' ')"; fi
rm -rf "$TSU"

# ─── T-PIPED-STDIN: a step that reads stdin cannot take the piped installer ──
# Under curl | bash -s, the installer's own text is bash's stdin, read as the
# script runs. A step that reads stdin (server/install.sh's config check did,
# #403) took the rest of the installer: the later steps never ran, and the
# install still exited 0.
echo ""
echo "=== T-PIPED-STDIN: a piped install runs every step when one reads stdin ==="
TPS=$(mktemp -d)
make_stubs "$TPS/bin"
mkdir -p "$TPS/repo/server" "$TPS/repo/installer" "$TPS/repo/.git"
printf '#!/usr/bin/env bash\ncat > "%s/server-stdin"\necho SERVER-RAN\n' "$TPS" > "$TPS/repo/server/install.sh"
printf '#!/usr/bin/env bash\necho CLI-RAN\n' > "$TPS/repo/installer/install-cli.sh"
# shellcheck disable=SC2002  # a pipe, not a file on stdin: curl | bash is the case
TPS_OUT=$(cd "$TPS" && cat "$INSTALLER" | env PATH="$TPS/bin:/usr/bin:/bin" HOME="$TPS" OPENAI_API_KEY=sk-test \
  UM_INSTALL_DIR="$TPS/repo" bash -s -- --server --cli --yes 2>&1) && TPS_EXIT=0 || TPS_EXIT=$?
if [ "$TPS_EXIT" -eq 0 ]; then pass "T-PIPED-STDIN: the piped install exits 0"; else fail "T-PIPED-STDIN: the piped install exited $TPS_EXIT"; fi
if grep -qx "SERVER-RAN" <<<"$TPS_OUT" && grep -qx "CLI-RAN" <<<"$TPS_OUT"; then pass "T-PIPED-STDIN: the CLI step runs after a server step that reads stdin"; else fail "T-PIPED-STDIN: a step was skipped (got: $(echo "$TPS_OUT" | tail -4 | tr '\n' ' '))"; fi
if [ -f "$TPS/server-stdin" ] && [ ! -s "$TPS/server-stdin" ]; then pass "T-PIPED-STDIN: the server step read none of the installer"; else fail "T-PIPED-STDIN: the server step read $(wc -c < "$TPS/server-stdin" 2>/dev/null || echo '?') bytes of the installer"; fi
rm -rf "$TPS"

# ─── T-TRUNCATED: a cut-off download runs nothing and fails ─────────────────
# curl | bash runs whatever arrived. Cut after line 2 (the `{` line), a group
# opened any lower left only comments: nothing ran and the install exited 0.
# Cut before the closing line, everything but the group's `}` arrived; without
# the group that would run every step. Both cuts end a line, so bash's only
# complaint is the unexpected end of file.
echo ""
echo "=== T-TRUNCATED: a cut-off download runs nothing and exits non-zero ==="
TTR=$(mktemp -d)
make_stubs "$TTR/bin"
mkdir -p "$TTR/repo/server" "$TTR/repo/installer" "$TTR/repo/.git"
printf '#!/usr/bin/env bash\ntouch "%s/server-ran"\n' "$TTR" > "$TTR/repo/server/install.sh"
TTR_SIZE=$(wc -c < "$INSTALLER" | tr -d ' ')
TTR_HEAD=$(head -n 2 "$INSTALLER" | wc -c | tr -d ' ')
TTR_LAST=$(tail -n 1 "$INSTALLER" | wc -c | tr -d ' ')
for TTR_CUT in "$TTR_HEAD" $((TTR_SIZE - TTR_LAST)); do
  rm -f "$TTR/server-ran"
  TTR_EXIT=0
  head -c "$TTR_CUT" "$INSTALLER" | env PATH="$TTR/bin:/usr/bin:/bin" HOME="$TTR" LC_ALL=C OPENAI_API_KEY=sk-test \
    UM_INSTALL_DIR="$TTR/repo" bash -s -- --server --yes > "$TTR/out" 2>&1 || TTR_EXIT=$?
  # Nothing ran: bash refused to parse (not a launch error, 126/127) and printed
  # nothing else, and the server step never started.
  if [ "$TTR_EXIT" -ne 0 ] && grep -q "syntax error" "$TTR/out" && ! grep -qv "syntax error" "$TTR/out" && [ ! -e "$TTR/server-ran" ]; then pass "T-TRUNCATED: cut at byte $TTR_CUT of $TTR_SIZE runs nothing and fails to parse (exit $TTR_EXIT)"; else fail "T-TRUNCATED: cut at byte $TTR_CUT of $TTR_SIZE exited $TTR_EXIT (server step ran: $([ -e "$TTR/server-ran" ] && echo yes || echo no); output: $(head -3 "$TTR/out" | tr '\n' ' '))"; fi
done
rm -rf "$TTR"

# ─── T-SELF-CLONE: run from a clone, the installer uses that clone ───────────
# INSTALL_DIR defaulted to ~/universal-memory, so `git clone ... /some/dir;
# bash installer/install.sh` cloned (or pulled) a second copy there and ran its
# sub-installers instead of the clone's own (2026-10-14 agent-install test).
# curl | bash has no clone of its own and keeps the ~/universal-memory default.
echo ""
echo "=== T-SELF-CLONE: a clone outside ~/universal-memory installs from itself ==="
TSC=$(mktemp -d)
make_stubs "$TSC/bin"
# shellcheck disable=SC2016  # the stub expands $* when it runs, not here
# The stub creates a clone's target directory, so "~/universal-memory
# untouched" below can fail when a clone happens.
printf '#!/bin/bash\necho "git $*" >> "%s/git.log"\n[ "$1" = clone ] && mkdir -p "${@: -1}"\n[ "$1" = clone ] && [ -n "${STUB_CLONE_LIBS:-}" ] && _tsc_libs_dest="${@: -1}" && mkdir -p "$_tsc_libs_dest/plugins/claude-code/universal-memory/hooks/lib" "$_tsc_libs_dest/installer/lib" && echo "um_verify_endpoint() { echo SENTINEL-FROM-CLONE; return 7; }" > "$_tsc_libs_dest/plugins/claude-code/universal-memory/hooks/lib/verify-endpoint.sh" && : > "$_tsc_libs_dest/installer/lib/marker-block.sh"\nexit 0\n' "$TSC" > "$TSC/bin/git"
mkdir -p "$TSC/clone/installer" "$TSC/clone/server" "$TSC/clone/.git" "$TSC/home"
cp "$INSTALLER" "$TSC/clone/installer/install.sh"
# shellcheck disable=SC2016  # the stub expands $0 when it runs, not here
printf '#!/usr/bin/env bash\necho "SERVER-FROM $(cd "$(dirname "$0")/.." && pwd)"\n' > "$TSC/clone/server/install.sh"
TSC_OUT=$(cd "$TSC" && env PATH="$TSC/bin:/usr/bin:/bin" HOME="$TSC/home" OPENAI_API_KEY=sk-test \
  bash "$TSC/clone/installer/install.sh" --server --yes 2>&1) || true
if grep -qx "SERVER-FROM $TSC/clone" <<<"$TSC_OUT"; then pass "T-SELF-CLONE: the clone's own server/install.sh ran"; else fail "T-SELF-CLONE: clone's server installer not run (got: $(echo "$TSC_OUT" | tail -5 | tr '\n' ' '))"; fi
if [ ! -s "$TSC/git.log" ]; then pass "T-SELF-CLONE: no clone or pull"; else fail "T-SELF-CLONE: git ran: $(tr '\n' ' ' < "$TSC/git.log")"; fi
if [ ! -e "$TSC/home/universal-memory" ]; then pass "T-SELF-CLONE: ~/universal-memory untouched"; else fail "T-SELF-CLONE: ~/universal-memory was created"; fi
# A downloaded copy is not a checkout: /tmp/x/install.sh next to a planted
# /tmp/server/install.sh must clone, not run the planted file (round-4 review).
mkdir -p "$TSC/dl" "$TSC/.git"; cp "$INSTALLER" "$TSC/dl/install.sh"; : > "$TSC/git.log"
mkdir -p "$TSC/server"; printf '#!/usr/bin/env bash\necho PLANTED-RAN\n' > "$TSC/server/install.sh"
TSC_OUT=$(cd "$TSC" && env PATH="$TSC/bin:/usr/bin:/bin" HOME="$TSC/home" OPENAI_API_KEY=sk-test \
  bash "$TSC/dl/install.sh" --server --yes 2>&1) || true
if ! grep -q "PLANTED-RAN" <<<"$TSC_OUT" && grep -q "git clone .* $TSC/home/universal-memory" "$TSC/git.log"; then pass "T-SELF-CLONE: a downloaded copy clones instead of running a planted server/install.sh"; else fail "T-SELF-CLONE: downloaded copy (got: $(echo "$TSC_OUT" | tail -4 | tr '\n' ' ') git: $(tr '\n' ' ' < "$TSC/git.log"))"; fi
if grep -q "note: not installing from $TSC" <<<"$TSC_OUT"; then pass "T-SELF-CLONE: the rejected checkout is named"; else fail "T-SELF-CLONE: rejection was silent"; fi
# A different installer/install.sh beside the planted server/install.sh does
# not make the downloaded copy's parent a checkout either.
mkdir -p "$TSC/installer"; cp "$INSTALLER" "$TSC/installer/install.sh"; : > "$TSC/git.log"
TSC_OUT=$(cd "$TSC" && env PATH="$TSC/bin:/usr/bin:/bin" HOME="$TSC/home" OPENAI_API_KEY=sk-test \
  bash "$TSC/dl/install.sh" --server --yes 2>&1) || true
if ! grep -q "PLANTED-RAN" <<<"$TSC_OUT" && grep -q "git clone" "$TSC/git.log"; then pass "T-SELF-CLONE: another installer/install.sh beside it does not make a checkout"; else fail "T-SELF-CLONE: -ef (got: $(echo "$TSC_OUT" | tail -4 | tr '\n' ' '))"; fi
# Position, not just identity: a planted installer/install.sh that LINKS to the
# downloaded copy passes -ef, and on Git Bash -O passes for every file, so the
# script itself must sit in the checkout's installer/ (FCP pass 1, codex HOLD).
rm -f "$TSC/installer/install.sh"; ln -s "$TSC/dl/install.sh" "$TSC/installer/install.sh"; : > "$TSC/git.log"
TSC_OUT=$(cd "$TSC" && env PATH="$TSC/bin:/usr/bin:/bin" HOME="$TSC/home" OPENAI_API_KEY=sk-test \
  bash "$TSC/dl/install.sh" --server --yes 2>&1) || true
if ! grep -q "PLANTED-RAN" <<<"$TSC_OUT" && grep -q "git clone" "$TSC/git.log"; then pass "T-SELF-CLONE: a planted link back to a downloaded copy does not make a checkout"; else fail "T-SELF-CLONE: position (got: $(echo "$TSC_OUT" | tail -4 | tr '\n' ' '))"; fi
# Identity: a script inside a checkout's installer/ that is not its install.sh
# (installer/other.sh beside a different installer/install.sh) is not that
# checkout's installer (-ef, not -e; round 11).
mkdir -p "$TSC/c2/installer" "$TSC/c2/server" "$TSC/c2/.git"
cp "$INSTALLER" "$TSC/c2/installer/other.sh"; cp "$INSTALLER" "$TSC/c2/installer/install.sh"
printf '#!/usr/bin/env bash\necho PLANTED-RAN\n' > "$TSC/c2/server/install.sh"; : > "$TSC/git.log"
TSC_OUT=$(cd "$TSC" && env PATH="$TSC/bin:/usr/bin:/bin" HOME="$TSC/home" OPENAI_API_KEY=sk-test \
  bash "$TSC/c2/installer/other.sh" --server --yes 2>&1) || true
if ! grep -q "PLANTED-RAN" <<<"$TSC_OUT" && grep -q "git clone" "$TSC/git.log"; then pass "T-SELF-CLONE: a script that is not the checkout's install.sh is not vouched for"; else fail "T-SELF-CLONE: -ef (got: $(echo "$TSC_OUT" | tail -4 | tr '\n' ' '))"; fi
# Ownership: the script's own checkout whose server/install.sh is not the
# user's file (a symlink to a root-owned one) is rejected too. Skipped as root,
# and on Git Bash, where -O is true for every file.
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) _tsc_o=0 ;; *) _tsc_o=1 ;; esac
if [ "$(id -u)" != 0 ] && [ "$_tsc_o" = 1 ]; then
  mkdir -p "$TSC/unowned/installer" "$TSC/unowned/server" "$TSC/unowned/.git"; cp "$INSTALLER" "$TSC/unowned/installer/install.sh"
  ln -s "$(command -v env)" "$TSC/unowned/server/install.sh"; : > "$TSC/git.log"
  TSC_OUT=$(cd "$TSC" && env PATH="$TSC/bin:/usr/bin:/bin" HOME="$TSC/home" OPENAI_API_KEY=sk-test \
    bash "$TSC/unowned/installer/install.sh" --server --yes 2>&1) || true
  if grep -q "note: not installing from $TSC/unowned" <<<"$TSC_OUT" && grep -q "git clone" "$TSC/git.log"; then pass "T-SELF-CLONE: a server/install.sh the user does not own is rejected"; else fail "T-SELF-CLONE: -O (got: $(echo "$TSC_OUT" | tail -4 | tr '\n' ' '))"; fi
else
  echo "  SKIP: T-SELF-CLONE -O case (root, or Git Bash where -O is always true)"
fi
# A checkout-shaped tree that is not a git checkout: the script saved as
# <dir>/installer/install.sh beside a planted <dir>/server/install.sh, all the
# user's own. Position, -ef and -O all pass (as they do anywhere on Git Bash),
# so only the .git check stands (FCP pass 2, codex HOLD).
mkdir -p "$TSC/nogit/installer" "$TSC/nogit/server"; cp "$INSTALLER" "$TSC/nogit/installer/install.sh"
printf '#!/usr/bin/env bash\necho PLANTED-RAN\n' > "$TSC/nogit/server/install.sh"; : > "$TSC/git.log"
TSC_OUT=$(cd "$TSC" && env PATH="$TSC/bin:/usr/bin:/bin" HOME="$TSC/home" OPENAI_API_KEY=sk-test \
  bash "$TSC/nogit/installer/install.sh" --server --yes 2>&1) || true
if ! grep -q "PLANTED-RAN" <<<"$TSC_OUT" && grep -q "git clone" "$TSC/git.log"; then pass "T-SELF-CLONE: a tree that is not a git checkout is not trusted"; else fail "T-SELF-CLONE: .git (got: $(echo "$TSC_OUT" | tail -4 | tr '\n' ' '))"; fi
# --remote sources two libraries; a downloaded copy must not take them from
# beside itself (round 12): only a trusted checkout supplies them, otherwise
# the clone does. Each source ships a sentinel um_verify_endpoint, so the test
# sees which one ran (FCP pass 3: the absence check alone passed a gutted flow).
printf '#!/bin/bash\nexit 0\n' > "$TSC/bin/curl"; chmod +x "$TSC/bin/curl"
_tsc_libs() { # <root> <sentinel>: the two --remote libraries, verify printing <sentinel>
  mkdir -p "$1/plugins/claude-code/universal-memory/hooks/lib" "$1/installer/lib"
  printf 'um_verify_endpoint() { echo %s; return 7; }\n' "$2" > "$1/plugins/claude-code/universal-memory/hooks/lib/verify-endpoint.sh"
  : > "$1/installer/lib/marker-block.sh"
}
mkdir -p "$TSC/dl2/lib" "$TSC/plugins/claude-code/universal-memory/hooks/lib"
cp "$INSTALLER" "$TSC/dl2/install.sh"
printf 'echo PLANTED-RAN\n' | tee "$TSC/dl2/lib/marker-block.sh" > "$TSC/plugins/claude-code/universal-memory/hooks/lib/verify-endpoint.sh"
rm -rf "$TSC/home/universal-memory"; : > "$TSC/git.log"
TSC_OUT=$(cd "$TSC" && env PATH="$TSC/bin:/usr/bin:/bin" HOME="$TSC/home" STUB_CLONE_LIBS=1 \
  bash "$TSC/dl2/install.sh" --remote http://127.0.0.1:9 --yes 2>&1) || true
if ! grep -q "PLANTED-RAN" <<<"$TSC_OUT" && grep -q "SENTINEL-FROM-CLONE" <<<"$TSC_OUT" && grep -q "git clone" "$TSC/git.log"; then pass "T-SELF-CLONE: --remote from a downloaded copy uses the clone's libraries, not the planted ones"; else fail "T-SELF-CLONE: --remote downloaded copy (got: $(echo "$TSC_OUT" | tail -3 | tr '\n' ' '))"; fi
rm -rf "$TSC/home/universal-memory"
# ...and from a trusted checkout it uses that checkout's own, with no clone.
_tsc_libs "$TSC/clone" SENTINEL-FROM-CHECKOUT; : > "$TSC/git.log"
TSC_OUT=$(cd "$TSC" && env PATH="$TSC/bin:/usr/bin:/bin" HOME="$TSC/home" \
  bash "$TSC/clone/installer/install.sh" --remote http://127.0.0.1:9 --yes 2>&1) || true
if grep -q "SENTINEL-FROM-CHECKOUT" <<<"$TSC_OUT" && [ ! -s "$TSC/git.log" ]; then pass "T-SELF-CLONE: --remote from a trusted checkout uses its own libraries"; else fail "T-SELF-CLONE: --remote checkout (got: $(echo "$TSC_OUT" | tail -3 | tr '\n' ' ') git: $(tr '\n' ' ' < "$TSC/git.log"))"; fi
# ...even when UM_INSTALL_DIR points elsewhere, so the clone fallback cannot
# stand in for the checkout's own lookup (round 13: a typo there passed).
: > "$TSC/git.log"
TSC_OUT=$(cd "$TSC" && env PATH="$TSC/bin:/usr/bin:/bin" HOME="$TSC/home" UM_INSTALL_DIR="$TSC/elsewhere" \
  bash "$TSC/clone/installer/install.sh" --remote http://127.0.0.1:9 --yes 2>&1) || true
if grep -q "SENTINEL-FROM-CHECKOUT" <<<"$TSC_OUT" && [ ! -s "$TSC/git.log" ]; then pass "T-SELF-CLONE: --remote prefers the trusted checkout over UM_INSTALL_DIR"; else fail "T-SELF-CLONE: --remote checkout vs UM_INSTALL_DIR (got: $(echo "$TSC_OUT" | tail -3 | tr '\n' ' ') git: $(tr '\n' ' ' < "$TSC/git.log"))"; fi
rm -rf "$TSC/elsewhere"
# The wizard library likewise comes only from a trusted checkout: a downloaded
# copy beside a planted wizard-lib.sh refuses the wizard (FCP pass 3 HOLD).
printf 'echo PLANTED-RAN\n' > "$TSC/dl2/wizard-lib.sh"
TSC_OUT=$(cd "$TSC" && env PATH="$TSC/bin:/usr/bin:/bin" HOME="$TSC/home" \
  bash "$TSC/dl2/install.sh" --interactive 2>&1 </dev/null) && TSC_RC=0 || TSC_RC=$?
if [ "$TSC_RC" -ne 0 ] && ! grep -q "PLANTED-RAN" <<<"$TSC_OUT" && grep -q "the setup wizard runs only from a git clone" <<<"$TSC_OUT"; then pass "T-SELF-CLONE: the wizard refuses outside a trusted checkout"; else fail "T-SELF-CLONE: wizard (rc=$TSC_RC, got: $(echo "$TSC_OUT" | tail -3 | tr '\n' ' '))"; fi
# Piped (curl | bash -s -- --interactive): no script file, so a wizard-lib.sh
# planted in the working directory must not run either.
TSC_OUT=$(cd "$TSC/dl2" && env PATH="$TSC/bin:/usr/bin:/bin" HOME="$TSC/home" \
  bash -s -- --interactive < "$INSTALLER" 2>&1) && TSC_RC=0 || TSC_RC=$?
if [ "$TSC_RC" -ne 0 ] && ! grep -q "PLANTED-RAN" <<<"$TSC_OUT"; then pass "T-SELF-CLONE: a piped wizard ignores a wizard-lib.sh in the working directory"; else fail "T-SELF-CLONE: piped wizard (rc=$TSC_RC, got: $(echo "$TSC_OUT" | tail -3 | tr '\n' ' '))"; fi
# A non-git copy already at the clone target gets a clear error, not git's.
mkdir -p "$TSC/zipcopy/server"; : > "$TSC/zipcopy/server/install.sh"
TSC_OUT=$(env PATH="$TSC/bin:/usr/bin:/bin" HOME="$TSC/home" OPENAI_API_KEY=sk-test UM_INSTALL_DIR="$TSC/zipcopy" \
  bash "$INSTALLER" --server --yes 2>&1) && TSC_RC=0 || TSC_RC=$?
if [ "$TSC_RC" -ne 0 ] && grep -q "exists but is not a git clone" <<<"$TSC_OUT"; then pass "T-SELF-CLONE: a non-git copy at the target is named"; else fail "T-SELF-CLONE: non-git target (rc=$TSC_RC, got: $(echo "$TSC_OUT" | tail -2 | tr '\n' ' '))"; fi
# A CDPATH that resolves `installer/..` makes cd print the directory into the
# substitution; detection must still find the clone (round-5 review).
: > "$TSC/git.log"
TSC_OUT=$(cd "$TSC/clone" && env CDPATH=".:$TSC" PATH="$TSC/bin:/usr/bin:/bin" HOME="$TSC/home" OPENAI_API_KEY=sk-test \
  bash installer/install.sh --server --yes 2>&1) || true
if grep -qx "SERVER-FROM $TSC/clone" <<<"$TSC_OUT" && [ ! -s "$TSC/git.log" ]; then pass "T-SELF-CLONE: CDPATH does not break detection"; else fail "T-SELF-CLONE: CDPATH (got: $(echo "$TSC_OUT" | tail -4 | tr '\n' ' ') git: $(tr '\n' ' ' < "$TSC/git.log"))"; fi
# A script path with backslashes, as PowerShell or cmd hand one to bash.exe
# ("C:\...\installer\install.sh"): on Git Bash and Cygwin they separate
# directories. The directory test found no `/`, took the working directory for
# the script's own, and the installer cloned a second copy into
# ~/universal-memory with no note (2026-12-06, a real Copilot plugin install).
# The second spelling has a backslash only before the file name.
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    for _tsc_win in "$(cygpath -w "$TSC/clone/installer/install.sh")" "$(cygpath -m "$TSC/clone/installer")\\install.sh"; do
      rm -rf "$TSC/home/universal-memory"; : > "$TSC/git.log"
      TSC_OUT=$(cd "$TSC" && env PATH="$TSC/bin:/usr/bin:/bin" HOME="$TSC/home" OPENAI_API_KEY=sk-test \
        bash "$_tsc_win" --server --yes 2>&1) || true
      _tsc_from=$(echo "$TSC_OUT" | sed -n 's/^SERVER-FROM //p' | head -n 1)
      if [ -n "$_tsc_from" ] && [ "$_tsc_from" -ef "$TSC/clone" ] && [ ! -s "$TSC/git.log" ] && [ ! -e "$TSC/home/universal-memory" ]; then pass "T-SELF-CLONE: a backslash script path finds its own clone ($_tsc_win)"; else fail "T-SELF-CLONE: backslash script path $_tsc_win (got: $(echo "$TSC_OUT" | tail -4 | tr '\n' ' ') git: $(tr '\n' ' ' < "$TSC/git.log"))"; fi
    done
    rm -rf "$TSC/home/universal-memory"
    ;;
  *)
    # Elsewhere a backslash is an ordinary character in a name, so a clone
    # under a directory named with one is found whole, not split at it.
    _tsc_bs="$TSC/back\\slash"
    mkdir -p "$_tsc_bs/installer" "$_tsc_bs/server" "$_tsc_bs/.git"
    cp "$INSTALLER" "$_tsc_bs/installer/install.sh"; cp "$TSC/clone/server/install.sh" "$_tsc_bs/server/install.sh"
    : > "$TSC/git.log"
    TSC_OUT=$(cd "$TSC" && env PATH="$TSC/bin:/usr/bin:/bin" HOME="$TSC/home" OPENAI_API_KEY=sk-test \
      bash "$_tsc_bs/installer/install.sh" --server --yes 2>&1) || true
    if grep -qxF "SERVER-FROM $_tsc_bs" <<<"$TSC_OUT" && [ ! -s "$TSC/git.log" ]; then pass "T-SELF-CLONE: off Windows a backslash in a directory name is not a separator"; else fail "T-SELF-CLONE: backslash in a directory name (got: $(echo "$TSC_OUT" | tail -4 | tr '\n' ' ') git: $(tr '\n' ' ' < "$TSC/git.log"))"; fi
    ;;
esac
# Control: piped (curl | bash) has no script file, so ~/universal-memory stays the default.
TSC_OUT=$(cd "$TSC/clone" && env PATH="$TSC/bin:/usr/bin:/bin" HOME="$TSC/home" OPENAI_API_KEY=sk-test \
  bash -s -- --server --yes --dry-run < "$INSTALLER" 2>&1) || true
if grep -q "would: git clone .* $TSC/home/universal-memory" <<<"$TSC_OUT"; then pass "T-SELF-CLONE: piped install still clones to ~/universal-memory"; else fail "T-SELF-CLONE: piped default changed (got: $(echo "$TSC_OUT" | tail -5 | tr '\n' ' '))"; fi
rm -rf "$TSC"

# ─── T-OPENSSL: openssl only when server/install.sh must generate a token ────
# server/install.sh reuses an exported UM_AUTH_TOKEN or the one in server/.env
# and needs openssl only to generate a fresh one; the prerequisite check must
# not refuse the other two cases (round 11). PATH holds only stubs and the real
# tools a dry run needs up to its delegate line, so openssl is genuinely absent.
echo ""
echo "=== T-OPENSSL: openssl is required only to generate a token ==="
TOS=$(mktemp -d)
make_stubs "$TOS/bin"; rm -f "$TOS/bin/openssl"
# Wrappers, not symlinks: Git Bash's `ln -s` copies binaries, and a copied
# msys binary cannot find its DLL outside /usr/bin.
for _t in bash dirname grep sort uname; do
  printf '#!%s\nexec %s "$@"\n' "$REAL_BASH" "$(command -v "$_t")" > "$TOS/bin/$_t"; chmod +x "$TOS/bin/$_t"
done
mkdir -p "$TOS/repo/server" "$TOS/repo/.git"   # a clone, so only the openssl check decides
_tos_run() { env -i PATH="$TOS/bin" HOME="$TOS" OPENAI_API_KEY=sk-test UM_INSTALL_DIR="$TOS/repo" "$@" \
  "$REAL_BASH" "$INSTALLER" --server --yes --dry-run 2>&1 || true; }
_tos_check() { # <label> <want: named|not-named> [VAR=value ...]
  local label="$1" want="$2" got out; shift 2
  out=$(_tos_run "$@")
  if grep -q "required tools not found in PATH: .*openssl" <<<"$out"; then got=named
  elif grep -q "delegate: server/install.sh" <<<"$out"; then got=not-named   # positive control: the run got past the check
  else got="neither (got: $(echo "$out" | tail -2 | tr '\n' ' '))"; fi
  if [ "$got" = "$want" ]; then pass "T-OPENSSL: $label"; else fail "T-OPENSSL: $label (openssl $got)"; fi
}
_tos_check "fresh install needs it" named
_tos_check "an exported token does not" not-named UM_AUTH_TOKEN=tok-test
printf 'UM_AUTH_TOKEN=tok-test\n' > "$TOS/repo/server/.env"
_tos_check "a re-run reusing server/.env's token does not" not-named
printf 'MEM0_USER_ID=x\n' > "$TOS/repo/server/.env"
_tos_check "a server/.env with no token still needs it" named
printf 'UM_AUTH_TOKEN=\n' > "$TOS/repo/server/.env"
_tos_check "an empty token line still needs it" named
printf 'UM_AUTH_TOKEN=""\n' > "$TOS/repo/server/.env"
_tos_check "a quoted empty token still needs it" named
# The line server/install.sh reuses (its _um_env_file_value): compose's key syntax,
# and the LAST line for the key.
printf 'export UM_AUTH_TOKEN=tok-test\n' > "$TOS/repo/server/.env"
_tos_check "an export-prefixed token does not" not-named
printf '  UM_AUTH_TOKEN = tok-test\n' > "$TOS/repo/server/.env"
_tos_check "an indented, spaced token does not" not-named
printf 'UM_AUTH_TOKEN=tok-test\nUM_AUTH_TOKEN=\n' > "$TOS/repo/server/.env"
_tos_check "a token followed by an empty last line still needs it" named
rm -rf "$TOS"

# ─── T-YAML-CWD: the PyYAML probe never imports from the working directory ──
# python3 -c puts the working directory first on sys.path, so a yaml.py left
# there ran as the user (FCP pass 4, pre-existing on main). Every probe runs
# from /.
echo ""
echo "=== T-YAML-CWD: a yaml.py in the working directory is never imported ==="
TYC=$(mktemp -d)
if (cd / && python3 -c 'import yaml') >/dev/null 2>&1; then
  mkdir -p "$TYC/bin" "$TYC/cwd" "$TYC/repo/server" "$TYC/repo/.git"
  for _t in git docker openssl; do printf '#!/bin/bash\nexit 0\n' > "$TYC/bin/$_t"; chmod +x "$TYC/bin/$_t"; done
  printf 'open("%s/PLANTED", "w").write("ran")\n' "$TYC" > "$TYC/cwd/yaml.py"
  (cd "$TYC/cwd" && env PATH="$TYC/bin:/usr/bin:/bin" HOME="$TYC" OPENAI_API_KEY=sk-test UM_INSTALL_DIR="$TYC/repo" \
    bash "$INSTALLER" --server --yes --dry-run >/dev/null 2>&1) || true
  if [ ! -e "$TYC/PLANTED" ]; then pass "T-YAML-CWD: the prerequisite check ignores a yaml.py in the working directory"; else fail "T-YAML-CWD: a planted yaml.py ran"; fi
else
  echo "  SKIP: T-YAML-CWD behavioural case (no python3 with PyYAML here)"
fi
# Every PyYAML probe on the install path runs from /.
_tyc_bad=$(grep -n "python3 -c 'import yaml'" "$REPO_ROOT/installer/install.sh" "$REPO_ROOT/installer/wizard-lib.sh" \
  "$REPO_ROOT/installer/install-cli.sh" "$REPO_ROOT/server/install.sh" | grep -v "cd / && python3 -c 'import yaml'" || true)
if [ -z "$_tyc_bad" ]; then pass "T-YAML-CWD: every PyYAML probe runs from /"; else fail "T-YAML-CWD: probe(s) run in the working directory: $_tyc_bad"; fi
rm -rf "$TYC"

# ─── T-README-KEYS: the agent failure table matches what the scripts print ───
# An agent matches README's "Install with an AI agent" failure table literally.
# A reworded message would leave its row unmatched and the agent at "Anything
# else: stop" (2026-10-15 review round 8), so each key must appear verbatim in
# both the README and the script that prints it.
echo ""
echo "=== T-README-KEYS: failure-table keys exist in their sources ==="
# key|the script that prints it — one line per backticked key in the table's
# Message column. The table itself is parsed below, so a row added, removed or
# reworded without updating this list fails too.
_readme_keys='required tools not found|installer/install.sh
--yes mode requires API key(s)|installer/install.sh
captures require UM_MCP_WRITE_ENABLED=true|server/install.sh
writes are DISABLED (HTTP 403)|plugins/claude-code/universal-memory/hooks/lib/verify-endpoint.sh
stop.sh did not post|server/install.sh
rejected the token (HTTP 401)|plugins/claude-code/universal-memory/hooks/lib/verify-endpoint.sh
No running memory-server container found|server/install.sh
plugin-registered|server/install.sh
version-skew|server/install.sh'
# shellcheck disable=SC2016  # the backticks are literal Markdown, not expansions
_table_keys=$(awk '/^\| Message \| Fix \|/{f=1; next} /^\| Anything else \|/{f=0} f && /^\| `/' "$REPO_ROOT/README.md" \
  | cut -d'|' -f2 | grep -o '`[^`]*`' | tr -d '`' | sort -u || true)
_list_keys=$(printf '%s\n' "$_readme_keys" | cut -d'|' -f1 | sort -u)
# Every row before the catch-all must be keyed on a backticked message, or the
# parse above would skip it silently.
_unkeyed=$(awk '/^\| Message \| Fix \|/{f=1; next} /^\| Anything else \|/{f=0} f && /^\|/ && !/^\|---/ && !/^\| `/' "$REPO_ROOT/README.md")
if [ -z "$_unkeyed" ]; then pass "T-README-KEYS: every row is keyed on a backticked message"; else fail "T-README-KEYS: unkeyed row(s): $_unkeyed"; fi
if [ -n "$_table_keys" ] && [ "$_table_keys" = "$_list_keys" ]; then pass "T-README-KEYS: the table's keys are exactly the listed ones"; else fail "T-README-KEYS: table vs list differ: $(diff <(echo "$_list_keys") <(echo "$_table_keys") | grep '^[<>]' | tr '\n' ' ')"; fi
while IFS='|' read -r _key _src; do
  if grep -qF -- "$_key" "$REPO_ROOT/$_src"; then pass "T-README-KEYS: '$_key' is printed by $_src"; else fail "T-README-KEYS: '$_key' not in $_src"; fi
done <<< "$_readme_keys"

# ─── T-PREPUSH-STDIN: the pre-push gate hands its suites none of git's ref lines ─
# git writes one line per pushed ref to the hook's stdin. The hook's loop stops
# at the first ref that fires the gate, and whatever suite read stdin next got
# the rest. Every step here is a stub that records its stdin. So are the tools it
# calls (docker, curl and the linter), first on PATH, so no real stack is touched.
echo ""
echo "=== T-PREPUSH-STDIN: the gate's steps read none of git's leftover ref lines ==="
TPP=$(mktemp -d)
mkdir -p "$TPP/bin" "$TPP/repo/scripts/githooks" "$TPP/repo/server/test" "$TPP/repo/installer"
cp "$REPO_ROOT/scripts/githooks/pre-push" "$TPP/repo/scripts/githooks/pre-push"
for _step in server/test/smoke.sh server/install.test.sh installer/install-cli.test.sh installer/install.test.sh; do
  printf '#!/bin/bash\necho ran >> "%s/steps-ran"\ncat >> "%s/steps-stdin"\n' "$TPP" "$TPP" > "$TPP/repo/$_step"
done
for _tool in docker curl shellcheck; do
  printf '#!/bin/bash\necho ran >> "%s/tools-ran"\ncat >> "%s/steps-stdin"\n' "$TPP" "$TPP" > "$TPP/bin/$_tool"
  chmod +x "$TPP/bin/$_tool"
done
git -C "$TPP/repo" init -q
_tpp_commit() {
  git -C "$TPP/repo" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false -c core.hooksPath=/dev/null \
    commit -q --allow-empty "$@"
}
_tpp_commit -m "chore: base"
_tpp_base=$(git -C "$TPP/repo" rev-parse HEAD)
_tpp_commit -m "feat(server): integration (B.14)"
_tpp_head=$(git -C "$TPP/repo" rev-parse HEAD)
: > "$TPP/steps-stdin"
TPP_EXIT=0
(cd "$TPP/repo" && PATH="$TPP/bin:$PATH" bash scripts/githooks/pre-push origin url > "$TPP/hook.out" 2>&1) <<REFS || TPP_EXIT=$?
refs/heads/v1 $_tpp_head refs/heads/v1 $_tpp_base
refs/heads/other $_tpp_head refs/heads/other $_tpp_base
REFS
if [ "$TPP_EXIT" -eq 0 ]; then pass "T-PREPUSH-STDIN: the gate passes"; else fail "T-PREPUSH-STDIN: the gate exited $TPP_EXIT: $(cat "$TPP/hook.out")"; fi
if [ "$(wc -l < "$TPP/steps-ran" | tr -d ' ')" = "4" ]; then pass "T-PREPUSH-STDIN: all four suites ran"; else fail "T-PREPUSH-STDIN: suites run: $(cat "$TPP/steps-ran" 2>/dev/null)"; fi
if [ -s "$TPP/steps-stdin" ]; then fail "T-PREPUSH-STDIN: a step read git's ref lines: $(cat "$TPP/steps-stdin")"; else pass "T-PREPUSH-STDIN: no step read git's ref lines"; fi

# ─── T-PREPUSH-LONG-RANGE: a long range still fires the gate ──────────────────
# The check piped git log into grep -q under pipefail. grep stops at its first
# match, git log dies writing the rest, and the pipeline then read as no match: the
# push skipped the gate. An older subject far bigger than any pipe buffer means
# git log always has output left when grep stops at the newest commit.
echo ""
echo "=== T-PREPUSH-LONG-RANGE: a match early in a long log fires the gate ==="
{ printf 'chore: '; head -c 2000000 /dev/zero | tr '\0' 'x'; printf '\n'; } > "$TPP/huge-subject"
_tpp_commit -F "$TPP/huge-subject"
_tpp_commit -m "feat(server): integration (B.15)"
_tpp_long_head=$(git -C "$TPP/repo" rev-parse HEAD)
: > "$TPP/steps-ran"
TPP_EXIT=0
(cd "$TPP/repo" && PATH="$TPP/bin:$PATH" bash scripts/githooks/pre-push origin url > "$TPP/hook.out" 2>&1) <<REFS || TPP_EXIT=$?
refs/heads/v1 $_tpp_long_head refs/heads/v1 $_tpp_base
REFS
if [ "$TPP_EXIT" -eq 0 ]; then pass "T-PREPUSH-LONG-RANGE: the gate passes"; else fail "T-PREPUSH-LONG-RANGE: the hook exited $TPP_EXIT: $(tail -5 "$TPP/hook.out")"; fi
if [ "$(wc -l < "$TPP/steps-ran" | tr -d ' ')" = "4" ]; then pass "T-PREPUSH-LONG-RANGE: all four suites ran"; else fail "T-PREPUSH-LONG-RANGE: the gate did not run; suites run: $(cat "$TPP/steps-ran" 2>/dev/null)"; fi

# A range with no match still leaves the gate alone.
_tpp_commit -m "chore: nothing to gate"
_tpp_plain_head=$(git -C "$TPP/repo" rev-parse HEAD)
: > "$TPP/steps-ran"
TPP_EXIT=0
(cd "$TPP/repo" && PATH="$TPP/bin:$PATH" bash scripts/githooks/pre-push origin url > "$TPP/hook.out" 2>&1) <<REFS || TPP_EXIT=$?
refs/heads/v1 $_tpp_plain_head refs/heads/v1 $_tpp_long_head
REFS
if [ "$TPP_EXIT" -eq 0 ]; then pass "T-PREPUSH-LONG-RANGE: a range with no match exits 0"; else fail "T-PREPUSH-LONG-RANGE: a range with no match exited $TPP_EXIT"; fi
if [ -s "$TPP/steps-ran" ]; then fail "T-PREPUSH-LONG-RANGE: a range with no match ran the gate: $(cat "$TPP/steps-ran")"; else pass "T-PREPUSH-LONG-RANGE: a range with no match leaves the gate alone"; fi

# A range git cannot read runs the gate: not knowing what is pushed is not the
# same as knowing there is no phase boundary in it. (Until 2026-11 it skipped.)
: > "$TPP/steps-ran"
TPP_EXIT=0
(cd "$TPP/repo" && PATH="$TPP/bin:$PATH" bash scripts/githooks/pre-push origin url > "$TPP/hook.out" 2>&1) <<REFS || TPP_EXIT=$?
refs/heads/v1 $_tpp_plain_head refs/heads/v1 1111111111111111111111111111111111111111
REFS
if [ "$TPP_EXIT" -eq 0 ]; then pass "T-PREPUSH-LONG-RANGE: an unreadable range passes a green gate"; else fail "T-PREPUSH-LONG-RANGE: an unreadable range exited $TPP_EXIT: $(tail -5 "$TPP/hook.out")"; fi
if [ "$(wc -l < "$TPP/steps-ran" 2>/dev/null | tr -d ' ')" = "4" ]; then pass "T-PREPUSH-LONG-RANGE: an unreadable range runs the gate"; else fail "T-PREPUSH-LONG-RANGE: an unreadable range skipped the gate; suites run: $(cat "$TPP/steps-ran" 2>/dev/null)"; fi
if grep -q "cannot read" "$TPP/hook.out"; then pass "T-PREPUSH-LONG-RANGE: the hook says why it ran"; else fail "T-PREPUSH-LONG-RANGE: no 'cannot read' line: $(tail -5 "$TPP/hook.out")"; fi

# Deleting a v* branch pushes nothing: git sends an all-zero local sha, which
# makes a range git cannot read. That must not run the gate.
: > "$TPP/steps-ran"
TPP_EXIT=0
(cd "$TPP/repo" && PATH="$TPP/bin:$PATH" bash scripts/githooks/pre-push origin url > "$TPP/hook.out" 2>&1) <<REFS || TPP_EXIT=$?
(delete) 0000000000000000000000000000000000000000 refs/heads/v1 $_tpp_plain_head
REFS
if [ "$TPP_EXIT" -eq 0 ]; then pass "T-PREPUSH-LONG-RANGE: deleting a v* branch exits 0"; else fail "T-PREPUSH-LONG-RANGE: deleting a v* branch exited $TPP_EXIT"; fi
if [ -s "$TPP/steps-ran" ]; then fail "T-PREPUSH-LONG-RANGE: deleting a v* branch ran the gate: $(cat "$TPP/steps-ran")"; else pass "T-PREPUSH-LONG-RANGE: deleting a v* branch leaves the gate alone"; fi
rm -rf "$TPP"

# ─── T-YES-REFUSAL: a piped install is told a way forward it can take ────────
# The refusal offered "run interactively without --yes", which a piped install
# cannot do: its stdin is the script, and every prompt would fail.
echo ""
echo "=== T-YES-REFUSAL: --yes with no key, from curl | bash ==="
TYR=$(mktemp -d)
make_stubs "$TYR/bin"
TYR_EXIT=0
TYR_OUT=$(env -i PATH="$TYR/bin:/usr/bin:/bin" HOME="$TYR" "$REAL_BASH" -s -- --server --yes < "$INSTALLER" 2>&1) || TYR_EXIT=$?
if [ "$TYR_EXIT" -ne 0 ]; then pass "T-YES-REFUSAL: refuses"; else fail "T-YES-REFUSAL: exited 0"; fi
for _want in "--yes mode requires API key(s)" "set UM_OPENAI_API_KEY" "A piped install" "no terminal to ask on" "without --yes"; do
  if [[ "$TYR_OUT" == *"$_want"* ]]; then pass "T-YES-REFUSAL: says '$_want'"; else fail "T-YES-REFUSAL: does not say '$_want': $TYR_OUT"; fi
done
rm -rf "$TYR"

# ─── Summary ──────────────────────────────────────────────────────────────────
echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
