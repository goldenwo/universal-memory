#!/usr/bin/env bash
# install.test.sh — unit/integration tests for install.sh helpers
# Run: bash server/install.test.sh
#
# Uses PATH-override pattern: fake binaries (docker, curl, python3) are placed
# in a temp dir ahead of real PATH so tests run offline with no side-effects.
# Each test gets an isolated copy of install.sh + required server files so the
# real server/.env is never touched.
#
# Tests exercise:
#   - Fresh-install path (no plugin, no profile entry, new env)
#   - Re-install path (plugin already exists; profile entry present)
#   - Non-interactive path (UM_NONINTERACTIVE=1)
#   - --verify path on a healthy install

set -euo pipefail

# Pre-push hooks (and similar git-invoked contexts) export GIT_DIR/GIT_WORK_TREE
# pointing at the parent repo's .git, which makes `git rev-parse --show-toplevel`
# resolve to the parent worktree root rather than THIS worktree's root —
# breaking PLUGIN_SRC path (gets server/plugins/... instead of plugins/...).
# Unset so git computes paths from CWD only. Caught by v0.7 FIN gate.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null || dirname "$SCRIPT_DIR")"
INSTALL_SH="$SCRIPT_DIR/install.sh"
PLUGIN_SRC="$REPO_ROOT/plugins/claude-code/universal-memory"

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

assert_file_absent() {
  local name="$1" file="$2"
  if [ -e "$file" ]; then fail_test "$name" "file exists: $file"; else pass "$name"; fi
}

assert_exit_zero() {
  local name="$1" code="$2"
  if [ "$code" -eq 0 ]; then pass "$name"; else fail_test "$name" "exit code $code (expected 0)"; fi
}

assert_exit_nonzero() {
  local name="$1" code="$2"
  if [ "$code" -ne 0 ]; then pass "$name"; else fail_test "$name" "exit code 0 (expected non-zero)"; fi
}

# ─── Temp root ───────────────────────────────────────────────────────────────
TMPROOT=$(mktemp -d)
trap 'rm -rf "$TMPROOT"' EXIT

# ─── Helpers ─────────────────────────────────────────────────────────────────

# make_fakebin <dest_dir> <openai_http_status>
# Creates docker/curl/python3 fakes that work offline.
make_fakebin() {
  local dest="$1"
  local openai_status="${2:-200}"
  mkdir -p "$dest"

  # fake docker — matches regardless of -f flag position
  cat > "$dest/docker" <<'FAKE'
#!/usr/bin/env bash
args="$*"
if [[ "$args" == *"compose version"* ]]; then echo "Docker Compose version v2.27.0"; exit 0; fi
if [[ "$args" == "info"* ]] || [[ "$args" == *" info"* ]]; then echo "{}"; exit 0; fi
if [[ "$args" == *"ps"* ]]; then
  echo "NAME            STATUS"
  echo "memory-server   Up 2 hours"
  exit 0
fi
exit 0
FAKE
  chmod +x "$dest/docker"

  # fake curl — handles: OpenAI probe (with -w for http_code), health endpoint, other calls
  cat > "$dest/curl" <<FAKE
#!/usr/bin/env bash
args="\$*"
if [[ "\$args" == *"openai.com"* ]]; then
  if [[ "\$args" == *"-w"* ]]; then printf '${openai_status}'; fi
  exit 0
fi
if [[ "\$args" == *"/health"* ]]; then
  printf '{"status":"ok"}'
  exit 0
fi
# v2 hook wire contract (#159): the hooks call /api/* with
# -w '\n__UM_HTTP_CODE__%{http_code}' and parse the sentinel out of stdout.
# A healthy fake server answers 200 in that shape.
if [[ "\$args" == *"/api/"* ]]; then
  printf '{"ok":true}\n__UM_HTTP_CODE__200'
  exit 0
fi
exit 0
FAKE
  chmod +x "$dest/curl"

  # fake python3 — succeeds for 'import yaml'
  cat > "$dest/python3" <<'FAKE'
#!/usr/bin/env bash
[[ "$*" == *"import yaml"* ]] && exit 0
exec /usr/bin/python3 "$@" 2>/dev/null || exit 0
FAKE
  chmod +x "$dest/python3"
}

# make_isolated_server <dest_dir>
# Copies install.sh + required server files to an isolated dir so the real
# server/.env is never touched by tests.
make_isolated_server() {
  local dest="$1"
  mkdir -p "$dest"
  cp "$INSTALL_SH" "$dest/install.sh"
  cp "$SCRIPT_DIR/.env.example" "$dest/.env.example" 2>/dev/null || true
  cp "$SCRIPT_DIR/docker-compose.yml" "$dest/docker-compose.yml" 2>/dev/null || true
  echo "$dest/install.sh"
}

# run_install <fakebin_dir> <isolated_sh> [env_var=val ...]
# Run the isolated install.sh with fake PATH injected and REPO_ROOT pinned.
run_install() {
  local fakebin="$1" isolated_sh="$2"; shift 2
  env PATH="$fakebin:$PATH" _UM_REPO_ROOT="$REPO_ROOT" "$@" bash "$isolated_sh" 2>&1
}

# ─── T1: Fresh install — plugin copy, profile append ─────────────────────────
echo ""
echo "=== T1: Fresh install (no plugin, no profile entry) ==="
T1="$TMPROOT/t1"
mkdir -p "$T1/vault" "$T1/plugins" "$T1/home"
touch "$T1/home/.bashrc"
make_fakebin "$T1/bin" 200
T1_SH=$(make_isolated_server "$T1/server")

T1_EXIT=0
T1_OUT=$(run_install "$T1/bin" "$T1_SH" \
  UM_NONINTERACTIVE=1 \
  OPENAI_API_KEY=sk-testkey12345 \
  MEM0_USER_ID=testuser \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T1/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  UM_SUMMARY_ENABLED=true \
  UM_TEMPORAL_DECAY=false \
  CLAUDE_PLUGINS_DIR="$T1/plugins" \
  UM_SKIP_KEY_VALIDATION=1 \
  SHELL=/bin/bash \
  HOME="$T1/home") || T1_EXIT=$?

assert_exit_zero "T1: install exits 0" "$T1_EXIT"
assert_file_exists "T1: vault dir created" "$T1/vault"
# The key goes to server/.env (positive control: it was collected) and never
# into the 0644 shell profile.
assert_contains "T1: key written to server/.env" "$(cat "$T1/server/.env")" "UM_OPENAI_API_KEY=sk-testkey12345"
assert_not_contains "T1: no UM_OPENAI_API_KEY line in profile" "$(cat "$T1/home/.bashrc")" "UM_OPENAI_API_KEY"
assert_not_contains "T1: key value not in profile" "$(cat "$T1/home/.bashrc")" "sk-testkey12345"
assert_contains "T1: marker block present in profile" "$(cat "$T1/home/.bashrc")" "universal-memory (auto-added"
assert_contains "T1: says the key stays out of the profile" "$T1_OUT" "not written to your shell profile"
assert_not_contains "T1: no message claims the key was added to the profile" "$T1_OUT" "UM_OPENAI_API_KEY and UM_SUMMARIZER appended"
assert_contains "T1: banner names the plugin install + /um-setup" "$T1_OUT" "then run /um-setup in Claude Code"
assert_contains "T1: banner says source profile" "$T1_OUT" "source"

# ─── T1b: canonical-superset vars in managed block ───────────────────────────
# Verifies that the shared marker-block helper writes the managed vars plus
# the PATH guard — and NOT the API key (older blocks exported UM_OPENAI_API_KEY).
echo ""
echo "=== T1b: canonical-superset managed block contains all required vars, no key ==="
T1B_BASHRC="$(cat "$T1/home/.bashrc")"
assert_not_contains "T1b: UM_OPENAI_API_KEY NOT in block" "$T1B_BASHRC" "UM_OPENAI_API_KEY"
assert_contains "T1b: UM_SUMMARIZER in block"       "$T1B_BASHRC" "UM_SUMMARIZER"
assert_contains "T1b: UM_SERVER_URL in block"       "$T1B_BASHRC" "UM_SERVER_URL"
assert_contains "T1b: UM_LIB_DIR in block"          "$T1B_BASHRC" "UM_LIB_DIR"
assert_contains "T1b: UM_CLI_DIR in block"          "$T1B_BASHRC" "UM_CLI_DIR"
assert_contains "T1b: PATH guard in block"          "$T1B_BASHRC" '.local/bin'
assert_contains "T1b: block start marker"           "$T1B_BASHRC" "universal-memory (auto-added"
assert_contains "T1b: block end marker"             "$T1B_BASHRC" "end universal-memory"

# ─── T1c: old install-cli.sh block (empty key line) → install.sh later (real key) ─
# Regression for CRIT-1 / plan RH6: an older install-cli.sh wrote a marker
# block with an empty UM_OPENAI_API_KEY line. A subsequent server install.sh
# with a real key in env MUST still rewrite the block unconditionally — it must
# not warn-and-return because of the stored line. The rewrite now drops the key
# line altogether: the real key goes to server/.env, never to the profile.
echo ""
echo "=== T1c: old install-cli block then install.sh — block rewritten, no key in it ==="
T1C="$TMPROOT/t1c"
mkdir -p "$T1C/vault" "$T1C/plugins" "$T1C/home"
make_fakebin "$T1C/bin" 200
T1C_SH=$(make_isolated_server "$T1C/server")

# Simulate what an older install-cli.sh wrote: marker block with empty UM_OPENAI_API_KEY
printf '\n# --- universal-memory (auto-added by install.sh) ---\nexport UM_OPENAI_API_KEY=%s\nexport UM_SUMMARIZER=%sopenai%s\n# --- end universal-memory ---\n' \
  "''" "'" "'" >> "$T1C/home/.bashrc"

T1C_EXIT=0
run_install "$T1C/bin" "$T1C_SH" \
  UM_NONINTERACTIVE=1 \
  OPENAI_API_KEY=sk-real-key999 \
  MEM0_USER_ID=testuser \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T1C/vault" \
  UM_OPENAI_API_KEY=sk-real-key999 \
  UM_SUMMARY_ENABLED=true \
  UM_TEMPORAL_DECAY=false \
  CLAUDE_PLUGINS_DIR="$T1C/plugins" \
  UM_SKIP_KEY_VALIDATION=1 \
  SHELL=/bin/bash \
  HOME="$T1C/home" >/dev/null || T1C_EXIT=$?

assert_exit_zero "T1c: server install exits 0 after cli install" "$T1C_EXIT"
assert_contains "T1c: real key lands in server/.env" "$(cat "$T1C/server/.env")" "UM_OPENAI_API_KEY=sk-real-key999"
assert_not_contains "T1c: real key NOT in profile" "$(cat "$T1C/home/.bashrc")" "sk-real-key999"
assert_not_contains "T1c: old empty key line dropped by the rewrite" "$(cat "$T1C/home/.bashrc")" "UM_OPENAI_API_KEY"
assert_contains "T1c: block rewritten (UM_SERVER_URL now present)" "$(cat "$T1C/home/.bashrc")" "export UM_SERVER_URL="
# Exactly one block (no duplicates after rewrite)
T1C_START_COUNT=$(grep -cF "# --- universal-memory (auto-added by install.sh) ---" "$T1C/home/.bashrc")
assert_eq "T1c: exactly one marker-start line" "$T1C_START_COUNT" "1"

# ─── T1d: unknown shell → manual-add hint prints no key line ─────────────────
# The installer cannot pick a profile for an unknown shell, so it prints what
# to add by hand. That hint used to include `export UM_OPENAI_API_KEY=...`.
echo ""
echo "=== T1d: unknown shell — manual-add hint has no key line ==="
T1D="$TMPROOT/t1d"
mkdir -p "$T1D/vault" "$T1D/plugins" "$T1D/home"
make_fakebin "$T1D/bin" 200
T1D_SH=$(make_isolated_server "$T1D/server")

T1D_EXIT=0
T1D_OUT=$(run_install "$T1D/bin" "$T1D_SH" \
  UM_NONINTERACTIVE=1 \
  OPENAI_API_KEY=sk-testkey12345 \
  MEM0_USER_ID=testuser \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T1D/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  UM_SUMMARY_ENABLED=true \
  UM_TEMPORAL_DECAY=false \
  CLAUDE_PLUGINS_DIR="$T1D/plugins" \
  UM_SKIP_KEY_VALIDATION=1 \
  SHELL=/usr/bin/fish \
  HOME="$T1D/home") || T1D_EXIT=$?

assert_exit_zero "T1d: install exits 0 with an unknown shell" "$T1D_EXIT"
assert_contains "T1d: manual-add hint shown" "$T1D_OUT" "Add manually"
assert_contains "T1d: hint still names UM_SUMMARIZER" "$T1D_OUT" "export UM_SUMMARIZER="
assert_not_contains "T1d: hint prints no key export line" "$T1D_OUT" "export UM_OPENAI_API_KEY"
assert_not_contains "T1d: key value never printed" "$T1D_OUT" "sk-testkey12345"
if [ ! -e "$T1D/home/.bashrc" ] && [ ! -e "$T1D/home/.zshrc" ]; then
  pass "T1d: no profile written for an unknown shell"
else
  fail_test "T1d: no profile written for an unknown shell" "a profile file was created"
fi

# ─── T2: Re-install — same version plugin already installed ───────────────────
echo ""
echo "=== T2: Re-install (plugin same version, profile entry already present) ==="
T2="$TMPROOT/t2"
mkdir -p "$T2/vault" "$T2/plugins" "$T2/home"
touch "$T2/home/.bashrc"
make_fakebin "$T2/bin" 200
T2_SH=$(make_isolated_server "$T2/server")

# Pre-install: copy plugin once
cp -r "$PLUGIN_SRC" "$T2/plugins/universal-memory"

# Pre-populate profile with an older install's block, which still exported the key
printf '\n# --- universal-memory (auto-added by install.sh) ---\nexport UM_OPENAI_API_KEY='"'"'sk-testkey12345'"'"'\n# --- end universal-memory ---\n' >> "$T2/home/.bashrc"

T2_EXIT=0
T2_OUT=$(run_install "$T2/bin" "$T2_SH" \
  UM_NONINTERACTIVE=1 \
  OPENAI_API_KEY=sk-testkey12345 \
  MEM0_USER_ID=testuser \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T2/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  UM_SUMMARY_ENABLED=true \
  UM_TEMPORAL_DECAY=false \
  CLAUDE_PLUGINS_DIR="$T2/plugins" \
  UM_SKIP_KEY_VALIDATION=1 \
  SHELL=/bin/bash \
  HOME="$T2/home") || T2_EXIT=$?

assert_exit_zero "T2: re-install exits 0" "$T2_EXIT"
assert_contains "T2: profile block rewritten with current env" "$T2_OUT" "Managed block found in"
# Migration: the rewrite drops the old block's key line.
assert_not_contains "T2: old block's UM_OPENAI_API_KEY line removed" "$(cat "$T2/home/.bashrc")" "UM_OPENAI_API_KEY"
assert_not_contains "T2: old block's key value removed" "$(cat "$T2/home/.bashrc")" "sk-testkey12345"
T2_START_COUNT=$(grep -cF "# --- universal-memory (auto-added by install.sh) ---" "$T2/home/.bashrc")
assert_eq "T2: exactly one marker-start line" "$T2_START_COUNT" "1"

# ─── T3: Non-interactive mode ─────────────────────────────────────────────────
echo ""
echo "=== T3: Non-interactive mode (UM_NONINTERACTIVE=1) ==="
T3="$TMPROOT/t3"
mkdir -p "$T3/vault" "$T3/plugins" "$T3/home"
touch "$T3/home/.bashrc"
make_fakebin "$T3/bin" 200
T3_SH=$(make_isolated_server "$T3/server")

T3_EXIT=0
T3_OUT=$(run_install "$T3/bin" "$T3_SH" \
  UM_NONINTERACTIVE=1 \
  OPENAI_API_KEY=sk-testkey12345 \
  MEM0_USER_ID=testuser \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T3/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  UM_SUMMARY_ENABLED=true \
  UM_TEMPORAL_DECAY=false \
  CLAUDE_PLUGINS_DIR="$T3/plugins" \
  UM_SKIP_KEY_VALIDATION=1 \
  SHELL=/bin/bash \
  HOME="$T3/home") || T3_EXIT=$?

assert_exit_zero "T3: non-interactive exits 0" "$T3_EXIT"
assert_contains "T3: non-interactive mode message" "$T3_OUT" "Non-interactive mode"
assert_contains "T3: profile updated non-interactively" "$(cat "$T3/home/.bashrc")" "universal-memory (auto-added"
assert_not_contains "T3: non-interactive update writes no key" "$(cat "$T3/home/.bashrc")" "UM_OPENAI_API_KEY"

# ─── T4: Bad API key → fail in non-interactive mode ──────────────────────────
echo ""
echo "=== T4: Bad API key (401) fails in UM_NONINTERACTIVE mode ==="
T4="$TMPROOT/t4"
mkdir -p "$T4/vault" "$T4/plugins" "$T4/home"
touch "$T4/home/.bashrc"
make_fakebin "$T4/bin" 401  # simulate 401
T4_SH=$(make_isolated_server "$T4/server")

T4_EXIT=0
T4_OUT=$(run_install "$T4/bin" "$T4_SH" \
  UM_NONINTERACTIVE=1 \
  OPENAI_API_KEY=sk-badkey \
  MEM0_USER_ID=testuser \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T4/vault" \
  UM_OPENAI_API_KEY=sk-badkey \
  UM_SUMMARY_ENABLED=true \
  UM_TEMPORAL_DECAY=false \
  CLAUDE_PLUGINS_DIR="$T4/plugins" \
  SHELL=/bin/bash \
  HOME="$T4/home") || T4_EXIT=$?

assert_exit_nonzero "T4: non-interactive fails on 401" "$T4_EXIT"
assert_contains "T4: 401 error message shown" "$T4_OUT" "401"

# ─── T5: Key validation skipped when UM_SKIP_KEY_VALIDATION=1 ────────────────
echo ""
echo "=== T5: Key validation skipped via UM_SKIP_KEY_VALIDATION=1 ==="
T5="$TMPROOT/t5"
mkdir -p "$T5/vault" "$T5/plugins" "$T5/home"
touch "$T5/home/.bashrc"
make_fakebin "$T5/bin" 401  # would fail if validation ran
T5_SH=$(make_isolated_server "$T5/server")

T5_EXIT=0
T5_OUT=$(run_install "$T5/bin" "$T5_SH" \
  UM_NONINTERACTIVE=1 \
  OPENAI_API_KEY=sk-testkey12345 \
  MEM0_USER_ID=testuser \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T5/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  UM_SUMMARY_ENABLED=true \
  UM_TEMPORAL_DECAY=false \
  CLAUDE_PLUGINS_DIR="$T5/plugins" \
  UM_SKIP_KEY_VALIDATION=1 \
  SHELL=/bin/bash \
  HOME="$T5/home") || T5_EXIT=$?

assert_exit_zero "T5: install succeeds when validation skipped" "$T5_EXIT"
assert_contains "T5: skip-validation message shown" "$T5_OUT" "UM_SKIP_KEY_VALIDATION=1"

# ─── T6: --verify on a healthy install ───────────────────────────────────────
echo ""
echo "=== T6: --verify on a healthy install ==="
T6="$TMPROOT/t6"
mkdir -p "$T6/vault" "$T6/plugins" "$T6/home"
touch "$T6/home/.bashrc"
make_fakebin "$T6/bin" 200
T6_SH=$(make_isolated_server "$T6/server")

# Pre-install plugin
mkdir -p "$T6/plugins/cache/universal-memory/universal-memory" && cp -r "$PLUGIN_SRC" "$T6/plugins/cache/universal-memory/universal-memory/1.8.1"

T6_EXIT=0
T6_OUT=$(env PATH="$T6/bin:$PATH" \
  _UM_REPO_ROOT="$REPO_ROOT" \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T6/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  CLAUDE_PLUGINS_DIR="$T6/plugins" \
  HOME="$T6/home" \
  bash "$T6_SH" --verify 2>&1) || T6_EXIT=$?

assert_exit_zero "T6: --verify exits 0 on healthy install" "$T6_EXIT"
assert_contains "T6: docker-up check passes" "$T6_OUT" "docker-up"
assert_contains "T6: plugin-registered check passes" "$T6_OUT" "plugin-registered"
assert_contains "T6: hook-smoke check passes" "$T6_OUT" "hook-smoke"
assert_contains "T6: session-end-dry-run check passes" "$T6_OUT" "session-end-dry-run"
assert_contains "T6: cleanup passes" "$T6_OUT" "cleanup"
assert_contains "T6: all checks passed message" "$T6_OUT" "All checks passed"
assert_not_contains "T6: no codex-hooks line when Codex has no universal-memory plugin" "$T6_OUT" "codex-hooks"

# ─── T6c: --verify reports Codex's hook approval, as advice ──────────────────
# Codex 0.164+ ties its approval to the plugin's files, so an update leaves the
# hooks unapproved and nothing says so. A Codex home on the server's machine
# whose stored content hash no longer matches the installed plugin must show as
# a codex-hooks warning and must not fail the verify (Codex is optional).
echo ""
echo "=== T6c: --verify warns when Codex needs the hooks approved again ==="
T6C="$TMPROOT/t6c"
mkdir -p "$T6C/vault" "$T6C/plugins" "$T6C/home" "$T6C/codex/plugins/cache/universal-memory/universal-memory/1.8.1/hooks"
touch "$T6C/home/.bashrc"
make_fakebin "$T6C/bin" 200
T6C_SH=$(make_isolated_server "$T6C/server")
mkdir -p "$T6C/plugins/cache/universal-memory/universal-memory" && cp -r "$PLUGIN_SRC" "$T6C/plugins/cache/universal-memory/universal-memory/1.8.1"
printf '{}\n' > "$T6C/codex/plugins/cache/universal-memory/universal-memory/1.8.1/hooks/hooks.json"
for _t6c_event in session_start user_prompt_submit stop session_end; do
  printf '[hooks.state."universal-memory@universal-memory:hooks/hooks.json:%s:0:0"]\ntrusted_hash = "sha256:decl"\ntrusted_content_hash = "sha256:an-earlier-version"\n\n' "$_t6c_event"
done > "$T6C/codex/config.toml"

T6C_EXIT=0
T6C_OUT=$(env PATH="$T6C/bin:$PATH" \
  _UM_REPO_ROOT="$REPO_ROOT" \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T6C/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  CLAUDE_PLUGINS_DIR="$T6C/plugins" \
  HOME="$T6C/home" \
  CODEX_HOME="$T6C/codex" \
  bash "$T6C_SH" --verify 2>&1) || T6C_EXIT=$?

assert_exit_zero "T6c: --verify still exits 0" "$T6C_EXIT"
assert_contains "T6c: prints a codex-hooks line" "$T6C_OUT" "codex-hooks"
assert_contains "T6c: says to trust the hooks again" "$T6C_OUT" "trust them again"
assert_contains "T6c: all checks passed message" "$T6C_OUT" "All checks passed"

# ─── T6d: a failing approval check cannot abort or fail the verify ───────────
# install.sh runs under `set -euo pipefail`. A `py` ahead on PATH works for
# everything else and exits 1 for the approval check: the verify must finish,
# pass, and say it could not tell.
echo ""
echo "=== T6d: --verify survives a failing Codex approval check ==="
T6D_REAL_PY=""
for _t6d_c in python3 python; do
  if command -v "$_t6d_c" >/dev/null 2>&1 && "$_t6d_c" -c '' >/dev/null 2>&1; then
    T6D_REAL_PY=$(command -v "$_t6d_c")
    break
  fi
done
if [ -z "$T6D_REAL_PY" ]; then
  pass "T6d: skipped (no python3 or python to stand behind the failing py)"
else
  T6D="$TMPROOT/t6d"
  mkdir -p "$T6D/vault" "$T6D/plugins" "$T6D/home"
  touch "$T6D/home/.bashrc"
  make_fakebin "$T6D/bin" 200
  T6D_SH=$(make_isolated_server "$T6D/server")
  mkdir -p "$T6D/plugins/cache/universal-memory/universal-memory" && cp -r "$PLUGIN_SRC" "$T6D/plugins/cache/universal-memory/universal-memory/1.8.1"
  cat > "$T6D/bin/py" <<FAKEPY
#!/usr/bin/env bash
case "\$*" in *codex_hook_approval.py*) echo "Traceback (most recent call last):" >&2; exit 1 ;; esac
exec "$T6D_REAL_PY" "\$@"
FAKEPY
  chmod +x "$T6D/bin/py"

  T6D_EXIT=0
  T6D_OUT=$(env PATH="$T6D/bin:$PATH" \
    _UM_REPO_ROOT="$REPO_ROOT" \
    MEM0_MCP_PORT=6335 \
    UM_VAULT_DIR="$T6D/vault" \
    UM_OPENAI_API_KEY=sk-testkey12345 \
    CLAUDE_PLUGINS_DIR="$T6D/plugins" \
    HOME="$T6D/home" \
    CODEX_HOME="$T6C/codex" \
    bash "$T6D_SH" --verify 2>&1) || T6D_EXIT=$?

  assert_exit_zero "T6d: --verify exits 0" "$T6D_EXIT"
  assert_contains "T6d: the codex-hooks line says it could not tell" "$T6D_OUT" "Could not tell"
  assert_not_contains "T6d: and does not claim a state" "$T6D_OUT" "trust them again"
  assert_contains "T6d: all checks passed message" "$T6D_OUT" "All checks passed"
fi

# ─── T6b: --verify fails with flag-naming hint when server has writes disabled ─
echo ""
echo "=== T6b: --verify names UM_MCP_WRITE_ENABLED when writes are disabled ==="
T6B="$TMPROOT/t6b"
mkdir -p "$T6B/vault" "$T6B/plugins" "$T6B/home"
touch "$T6B/home/.bashrc"
make_fakebin "$T6B/bin" 200
T6B_SH=$(make_isolated_server "$T6B/server")
mkdir -p "$T6B/plugins/cache/universal-memory/universal-memory" && cp -r "$PLUGIN_SRC" "$T6B/plugins/cache/universal-memory/universal-memory/1.8.1"

# Stock read-only server: /api/* answers 403 (writes disabled); /health still 200.
cat > "$T6B/bin/curl" <<'FAKE'
#!/usr/bin/env bash
args="$*"
if [[ "$args" == *"/health"* ]]; then
  printf '{"status":"ok"}'
  exit 0
fi
if [[ "$args" == *"/api/"* ]]; then
  printf '{"error":"WRITES_DISABLED"}\n__UM_HTTP_CODE__403'
  exit 0
fi
exit 0
FAKE
chmod +x "$T6B/bin/curl"

T6B_EXIT=0
T6B_OUT=$(env PATH="$T6B/bin:$PATH" \
  _UM_REPO_ROOT="$REPO_ROOT" \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T6B/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  CLAUDE_PLUGINS_DIR="$T6B/plugins" \
  HOME="$T6B/home" \
  bash "$T6B_SH" --verify 2>&1) || T6B_EXIT=$?

assert_exit_nonzero "T6b: --verify exits non-zero when writes disabled" "$T6B_EXIT"
assert_contains "T6b: hint names the write flags" "$T6B_OUT" "UM_MCP_WRITE_ENABLED=true + UM_MOUNT_MODE=rw"
assert_not_contains "T6b: no wrong token prescription" "$T6B_OUT" "Check server/token."

# ─── T7: --verify fails when plugin missing ───────────────────────────────────
echo ""
echo "=== T7: --verify fails when plugin not installed ==="
T7="$TMPROOT/t7"
mkdir -p "$T7/vault" "$T7/plugins" "$T7/home"
make_fakebin "$T7/bin" 200
T7_SH=$(make_isolated_server "$T7/server")

T7_EXIT=0
T7_OUT=$(env PATH="$T7/bin:$PATH" \
  _UM_REPO_ROOT="$REPO_ROOT" \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T7/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  CLAUDE_PLUGINS_DIR="$T7/plugins" \
  HOME="$T7/home" \
  bash "$T7_SH" --verify 2>&1) || T7_EXIT=$?

assert_exit_nonzero "T7: --verify exits non-zero when plugin missing" "$T7_EXIT"
assert_contains "T7: plugin-registered failure shown" "$T7_OUT" "plugin-registered"

# ─── T8: user's own UM_OPENAI_API_KEY export → left untouched, block still added ─
# The user's own export outside the marker block is theirs. The installer used
# to skip the whole block when it saw one ("different value" warning); now the
# block carries no key, so it is written as usual and the user's line stays
# exactly as it was.
echo ""
echo "=== T8: Profile already has the user's own UM_OPENAI_API_KEY export ==="
T8="$TMPROOT/t8"
mkdir -p "$T8/vault" "$T8/plugins" "$T8/home"
make_fakebin "$T8/bin" 200
T8_SH=$(make_isolated_server "$T8/server")

# Write a profile with the user's own (different) key export
printf 'export UM_OPENAI_API_KEY=sk-different-key\n' > "$T8/home/.bashrc"

T8_EXIT=0
T8_OUT=$(run_install "$T8/bin" "$T8_SH" \
  UM_NONINTERACTIVE=1 \
  OPENAI_API_KEY=sk-testkey12345 \
  MEM0_USER_ID=testuser \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T8/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  UM_SUMMARY_ENABLED=true \
  UM_TEMPORAL_DECAY=false \
  CLAUDE_PLUGINS_DIR="$T8/plugins" \
  UM_SKIP_KEY_VALIDATION=1 \
  SHELL=/bin/bash \
  HOME="$T8/home") || T8_EXIT=$?

assert_exit_zero "T8: install exits 0 with the user's own key export present" "$T8_EXIT"
assert_not_contains "T8: no conflict warning (the block sets no key)" "$T8_OUT" "different value"
# The user's line is untouched: still the first line, verbatim, and the only key line.
assert_eq "T8: user's own export kept verbatim as line 1" "$(head -n1 "$T8/home/.bashrc")" "export UM_OPENAI_API_KEY=sk-different-key"
assert_eq "T8: user's line is the only UM_OPENAI_API_KEY line" "$(grep -c 'UM_OPENAI_API_KEY' "$T8/home/.bashrc")" "1"
# The installer's key is not appended anywhere in the profile.
assert_not_contains "T8: installer's key not written to profile" "$(cat "$T8/home/.bashrc")" "sk-testkey12345"
# The block itself is still written (it used to be skipped here).
assert_contains "T8: marker block written alongside the user's export" "$(cat "$T8/home/.bashrc")" "universal-memory (auto-added"

# ─── T9: C1 — stale symlink at plugin target is replaced, not corrupted ───────
echo ""
echo "=== T9: C1 — stale symlink replaced (not written into symlink target) ==="
T9="$TMPROOT/t9"
mkdir -p "$T9/vault" "$T9/plugins" "$T9/home" "$T9/elsewhere"
touch "$T9/home/.bashrc"
make_fakebin "$T9/bin" 200
T9_SH=$(make_isolated_server "$T9/server")

# Create a stale symlink pointing at $T9/elsewhere (not the plugin src)
ln -s "$T9/elsewhere" "$T9/plugins/universal-memory"

T9_EXIT=0
run_install "$T9/bin" "$T9_SH" \
  UM_NONINTERACTIVE=1 \
  OPENAI_API_KEY=sk-testkey12345 \
  MEM0_USER_ID=testuser \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T9/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  UM_SUMMARY_ENABLED=true \
  UM_TEMPORAL_DECAY=false \
  CLAUDE_PLUGINS_DIR="$T9/plugins" \
  UM_SKIP_KEY_VALIDATION=1 \
  SHELL=/bin/bash \
  HOME="$T9/home" >/dev/null || T9_EXIT=$?

assert_exit_zero "T9: install exits 0 over stale symlink" "$T9_EXIT"
# v0.5 contract: server/install.sh no longer handles plugin copy (delegated
# to installer/install-plugin-cc.sh post-commit 881f229), so the plugin
# symlink at $T9/plugins/universal-memory is untouched by this script. The
# invariant we still enforce here is that install.sh did not write anything
# into the stale symlink's target directory ($T9/elsewhere) — i.e. no code
# path in server-only install accidentally traverses a plugin-dir symlink.
# The stale-symlink replacement behavior moved to install-plugin-cc.sh and
# is tracked as an install-plugin-cc.test.sh coverage gap for v0.6.
T9_ELSEWHERE_COUNT=$(find "$T9/elsewhere" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')
assert_eq "T9: stale symlink target not corrupted by server install" "$T9_ELSEWHERE_COUNT" "0"

# ─── T10: C2 — malformed .env line does not crash --verify ────────────────────
echo ""
echo "=== T10: C2 — malformed .env key is skipped, --verify continues ==="
T10="$TMPROOT/t10"
mkdir -p "$T10/vault" "$T10/plugins" "$T10/home"
make_fakebin "$T10/bin" 200
T10_SH=$(make_isolated_server "$T10/server")

# Pre-install plugin so plugin-registered passes
mkdir -p "$T10/plugins/cache/universal-memory/universal-memory" && cp -r "$PLUGIN_SRC" "$T10/plugins/cache/universal-memory/universal-memory/1.8.1"

# Write a .env file with one malformed line (key with a space)
{
  printf 'UM_VAULT_DIR=%s\n' "$T10/vault"
  printf 'INVALID KEY=should-be-skipped\n'
  printf 'UM_OPENAI_API_KEY=sk-testkey12345\n'
} > "$T10/server/.env"

T10_EXIT=0
T10_OUT=$(env PATH="$T10/bin:$PATH" \
  _UM_REPO_ROOT="$REPO_ROOT" \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T10/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  CLAUDE_PLUGINS_DIR="$T10/plugins" \
  HOME="$T10/home" \
  bash "$T10_SH" --verify 2>&1) || T10_EXIT=$?

assert_exit_zero "T10: --verify exits 0 despite malformed .env line" "$T10_EXIT"
assert_contains "T10: malformed key warning shown" "$T10_OUT" "malformed .env line"
assert_contains "T10: all checks still pass" "$T10_OUT" "All checks passed"

# ─── T15: --link install must not modify the plugin source tree ──────────────
# Historical bug: an install-time rubric copy resolved through the symlink and
# wrote into the repo source tree. The copy mechanism is retired (rubric.md
# ships in-plugin), but the invariant stays: link-mode installs leave the
# source tree's file set untouched.
echo ""
echo "=== T15: symlink mode does not create rubric.md in the repo source tree ==="
T15="$TMPROOT/t15"
mkdir -p "$T15/vault" "$T15/plugins" "$T15/home"
touch "$T15/home/.bashrc"
make_fakebin "$T15/bin" 200

# We must NOT modify the real repo, so copy the plugin source into an
# isolated location and point _UM_REPO_ROOT at a fake repo root whose
# plugins/claude-code/universal-memory mirrors the real one. We also need
# rubric.md rides along inside the plugin tree copy below.
T15_REPO="$T15/repo"
mkdir -p "$T15_REPO/plugins/claude-code" "$T15_REPO/installer/lib"
cp -r "$PLUGIN_SRC" "$T15_REPO/plugins/claude-code/universal-memory"
cp "$REPO_ROOT/installer/lib/marker-block.sh" "$T15_REPO/installer/lib/marker-block.sh"
T15_SRC_PLUGIN="$T15_REPO/plugins/claude-code/universal-memory"
# Snapshot the source-tree file set BEFORE install — the assertion below is
# that a --link install leaves it byte-for-byte identical in membership.
T15_TREE_BEFORE=$(cd "$T15_SRC_PLUGIN" && find . -type f | sort)

# Copy install.sh + helpers into isolated server dir, but REPO_ROOT points
# at the fake repo so symlink resolution ends up at $T15_SRC_PLUGIN.
T15_SH=$(make_isolated_server "$T15/server")

T15_EXIT=0
# Feed 'l' to select link at the copy/link/skip prompt, then 'N' to decline
# the profile append prompt (orthogonal to this test).
printf 'l\nN\n' | env PATH="$T15/bin:$PATH" \
  _UM_REPO_ROOT="$T15_REPO" \
  OPENAI_API_KEY=sk-testkey12345 \
  MEM0_USER_ID=testuser \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T15/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  UM_SUMMARY_ENABLED=true \
  UM_TEMPORAL_DECAY=false \
  CLAUDE_PLUGINS_DIR="$T15/plugins" \
  UM_SKIP_KEY_VALIDATION=1 \
  SHELL=/bin/bash \
  HOME="$T15/home" \
  bash "$T15_SH" >/dev/null 2>&1 || T15_EXIT=$?

assert_exit_zero "T15: install exits 0 in link mode" "$T15_EXIT"

# Core invariant: the repo source tree must NEVER contain rubric.md after
# a --link install, regardless of whether ln -s creates a real symlink
# (Unix / Windows Developer Mode) or silently falls back to a plain copy
# (Windows Git Bash emulates ln -s differently on different versions).
# Before the fix, the symlink-success branch wrote rubric.md into $target,
# which resolved through the symlink into $T15_SRC_PLUGIN. After the fix,
# The rubric now SHIPS at plugins/claude-code/universal-memory/rubric.md
# (canonical in-plugin location; the _copy_rubric_to_target mechanism is
# retired), so its presence in the source tree is correct. The invariant this
# test guards is unchanged in spirit: a --link install must not CREATE or
# REMOVE anything in the plugin source tree (the original bug wrote through
# the symlink into the repo). Assert by file-set snapshot diff.
T15_TREE_AFTER=$(cd "$T15_SRC_PLUGIN" && find . -type f | sort)
if [ "$T15_TREE_BEFORE" = "$T15_TREE_AFTER" ]; then
  pass "T15: plugin source tree file set unchanged after --link"
else
  fail_test "T15: plugin source tree file set unchanged after --link" \
    "file-set diff: $(diff <(echo "$T15_TREE_BEFORE") <(echo "$T15_TREE_AFTER") | head -5 | tr '\n' ' ')"
fi

# ─── T16: UM_SUMMARIZER auto-detect — claude absent → openai ────────────────
# A4: when `claude` CLI is not in PATH, install.sh writes UM_SUMMARIZER=openai
# to the profile's marker block — and still no UM_OPENAI_API_KEY with it: the
# openai summarizer reads the key from the user's own environment.
echo ""
echo "=== T16: UM_SUMMARIZER=openai written when claude CLI absent ==="
T16="$TMPROOT/t16"
mkdir -p "$T16/vault" "$T16/plugins" "$T16/home"
touch "$T16/home/.bashrc"
# make_fakebin deliberately does NOT include a fake `claude` → PATH has no claude.
make_fakebin "$T16/bin" 200
T16_SH=$(make_isolated_server "$T16/server")

T16_EXIT=0
# Build a PATH that contains ONLY our fakebin (so real `claude` on the host
# cannot leak in and flip the detection branch). Include a minimal set of
# coreutils paths so `bash`, `python3`, `mkdir`, etc. still resolve.
T16_PATH="$T16/bin:/usr/bin:/bin"
T16_OUT=$(env -i PATH="$T16_PATH" \
  _UM_REPO_ROOT="$REPO_ROOT" \
  UM_NONINTERACTIVE=1 \
  OPENAI_API_KEY=sk-testkey12345 \
  MEM0_USER_ID=testuser \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T16/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  UM_SUMMARY_ENABLED=true \
  UM_TEMPORAL_DECAY=false \
  CLAUDE_PLUGINS_DIR="$T16/plugins" \
  UM_SKIP_KEY_VALIDATION=1 \
  SHELL=/bin/bash \
  HOME="$T16/home" \
  bash "$T16_SH" 2>&1) || T16_EXIT=$?

assert_exit_zero "T16: install exits 0 with claude absent" "$T16_EXIT"
assert_contains "T16: detection message for claude absent" "$T16_OUT" "Claude CLI not detected"
assert_contains "T16: UM_SUMMARIZER=openai in profile" "$(cat "$T16/home/.bashrc")" "export UM_SUMMARIZER='openai'"
assert_not_contains "T16: UM_OPENAI_API_KEY NOT in profile with the openai summarizer" "$(cat "$T16/home/.bashrc")" "UM_OPENAI_API_KEY"
assert_contains "T16: UM_SUMMARIZER inside marker block" "$(cat "$T16/home/.bashrc")" "universal-memory (auto-added"

# ─── T17: UM_SUMMARIZER auto-detect — claude present → claude-agent-sdk ─────
# A4: when a `claude` CLI is in PATH, install.sh writes UM_SUMMARIZER=claude-agent-sdk.
echo ""
echo "=== T17: UM_SUMMARIZER=claude-agent-sdk written when claude CLI present ==="
T17="$TMPROOT/t17"
mkdir -p "$T17/vault" "$T17/plugins" "$T17/home"
touch "$T17/home/.bashrc"
make_fakebin "$T17/bin" 200
# Add a fake `claude` to the fakebin so `command -v claude` succeeds.
cat > "$T17/bin/claude" <<'FAKE'
#!/usr/bin/env bash
# fake claude CLI for T17 — detection-only, never invoked during install.
exit 0
FAKE
chmod +x "$T17/bin/claude"
T17_SH=$(make_isolated_server "$T17/server")

T17_EXIT=0
# Pin PATH to fakebin + minimal coreutils so detection sees our fake claude.
T17_PATH="$T17/bin:/usr/bin:/bin"
T17_OUT=$(env -i PATH="$T17_PATH" \
  _UM_REPO_ROOT="$REPO_ROOT" \
  UM_NONINTERACTIVE=1 \
  OPENAI_API_KEY=sk-testkey12345 \
  MEM0_USER_ID=testuser \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T17/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  UM_SUMMARY_ENABLED=true \
  UM_TEMPORAL_DECAY=false \
  CLAUDE_PLUGINS_DIR="$T17/plugins" \
  UM_SKIP_KEY_VALIDATION=1 \
  SHELL=/bin/bash \
  HOME="$T17/home" \
  bash "$T17_SH" 2>&1) || T17_EXIT=$?

assert_exit_zero "T17: install exits 0 with fake claude in PATH" "$T17_EXIT"
assert_contains "T17: detection message for claude present" "$T17_OUT" "Claude CLI detected"
assert_contains "T17: UM_SUMMARIZER=claude-agent-sdk in profile" "$(cat "$T17/home/.bashrc")" "export UM_SUMMARIZER='claude-agent-sdk'"
# An exported UM_SUMMARIZER (installer/install.sh exports the one it picked)
# wins over detection, and the message says what it does, not "from the
# environment", which read as if the user had set it.
T17_EXIT=0
T17_OUT=$(env -i PATH="$T17_PATH" _UM_REPO_ROOT="$REPO_ROOT" UM_NONINTERACTIVE=1 \
  OPENAI_API_KEY=sk-testkey12345 UM_OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T17/vault" UM_SUMMARY_ENABLED=true UM_TEMPORAL_DECAY=false CLAUDE_PLUGINS_DIR="$T17/plugins" \
  UM_SKIP_KEY_VALIDATION=1 SHELL=/bin/bash HOME="$T17/home" UM_SUMMARIZER=openai \
  bash "$T17_SH" 2>&1) || T17_EXIT=$?
assert_exit_zero "T17: install exits 0 with UM_SUMMARIZER exported" "$T17_EXIT"
assert_contains "T17: exported value named by what it does" "$T17_OUT" "Summaries: UM_SUMMARIZER=openai (requires UM_OPENAI_API_KEY)"
assert_not_contains "T17: no 'from the environment' wording" "$T17_OUT" "from the environment"
assert_contains "T17: exported value beats detection in profile" "$(cat "$T17/home/.bashrc")" "export UM_SUMMARIZER='openai'"
# claude-agent-sdk is what the dispatcher exports whenever `claude` is on PATH
# (the agent path), so its wording is pinned too.
T17_OUT=$(env -i PATH="$T17_PATH" _UM_REPO_ROOT="$REPO_ROOT" UM_NONINTERACTIVE=1 \
  OPENAI_API_KEY=sk-testkey12345 UM_OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T17/vault" UM_SUMMARY_ENABLED=true UM_TEMPORAL_DECAY=false CLAUDE_PLUGINS_DIR="$T17/plugins" \
  UM_SKIP_KEY_VALIDATION=1 SHELL=/bin/bash HOME="$T17/home" UM_SUMMARIZER=claude-agent-sdk \
  bash "$T17_SH" 2>&1) || true
assert_contains "T17: exported claude-agent-sdk named by what it does" "$T17_OUT" "Summaries: UM_SUMMARIZER=claude-agent-sdk (zero-cost, uses your existing Claude subscription)"

# ─── T18: v0.2.0-alpha → v0.2.1 re-install backfills UM_SUMMARIZER ──────────
# Cross-cutting review C1: a user upgrading from v0.2.0-alpha has a marker
# block that pre-dates UM_SUMMARIZER. Re-running install.sh must backfill
# the missing var, not silently skip it. The fix declaratively rewrites
# the whole managed block on every run. That legacy block held only the key,
# and the same rewrite drops it (the block no longer carries the key).
echo ""
echo "=== T18: re-install backfills UM_SUMMARIZER into legacy marker block ==="
T18="$TMPROOT/t18"
mkdir -p "$T18/vault" "$T18/plugins" "$T18/home"
make_fakebin "$T18/bin" 200
# Add a fake `claude` so install.sh auto-detects claude-agent-sdk.
cat > "$T18/bin/claude" <<'FAKE'
#!/usr/bin/env bash
exit 0
FAKE
chmod +x "$T18/bin/claude"
T18_SH=$(make_isolated_server "$T18/server")

# Pre-populate profile with a legacy v0.2.0-alpha marker block containing
# ONLY UM_OPENAI_API_KEY (no UM_SUMMARIZER) — this is what an existing
# alpha user's .bashrc looks like before they upgrade.
{
  # shellcheck disable=SC2016  # literal $PATH is the point — this writes a PATH-guard line into the fake rc file
  printf 'export PATH=/usr/local/bin:$PATH\n'
  printf '\n'
  printf '# --- universal-memory (auto-added by install.sh) ---\n'
  printf "export UM_OPENAI_API_KEY='sk-testkey12345'\n"
  printf '# --- end universal-memory ---\n'
  printf '\n'
  printf '# user-added content below\n'
  printf 'alias ll="ls -la"\n'
} > "$T18/home/.bashrc"

T18_EXIT=0
# Pin PATH so detection sees our fake claude.
T18_PATH="$T18/bin:/usr/bin:/bin"
env -i PATH="$T18_PATH" \
  _UM_REPO_ROOT="$REPO_ROOT" \
  UM_NONINTERACTIVE=1 \
  OPENAI_API_KEY=sk-testkey12345 \
  MEM0_USER_ID=testuser \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T18/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  UM_SUMMARY_ENABLED=true \
  UM_TEMPORAL_DECAY=false \
  CLAUDE_PLUGINS_DIR="$T18/plugins" \
  UM_SKIP_KEY_VALIDATION=1 \
  SHELL=/bin/bash \
  HOME="$T18/home" \
  bash "$T18_SH" >/dev/null 2>&1 || T18_EXIT=$?

assert_exit_zero "T18: upgrade re-install exits 0" "$T18_EXIT"
T18_BASHRC=$(cat "$T18/home/.bashrc")
# Block was refreshed: the summarizer is backfilled and the legacy key line is gone.
assert_not_contains "T18: legacy UM_OPENAI_API_KEY line removed by the upgrade" "$T18_BASHRC" "UM_OPENAI_API_KEY"
assert_not_contains "T18: legacy key value removed by the upgrade" "$T18_BASHRC" "sk-testkey12345"
assert_contains "T18: UM_SUMMARIZER backfilled after upgrade" "$T18_BASHRC" "export UM_SUMMARIZER='claude-agent-sdk'"
# Exactly one marker block (no duplicates).
T18_START_COUNT=$(grep -cF "# --- universal-memory (auto-added by install.sh) ---" "$T18/home/.bashrc")
T18_END_COUNT=$(grep -cF "# --- end universal-memory ---" "$T18/home/.bashrc")
assert_eq "T18: exactly one marker-start line" "$T18_START_COUNT" "1"
assert_eq "T18: exactly one marker-end line" "$T18_END_COUNT" "1"
# User-added content (outside the block) survives the rewrite.
assert_contains "T18: user-added PATH line preserved" "$T18_BASHRC" "export PATH=/usr/local/bin:\$PATH"
assert_contains "T18: user-added alias preserved" "$T18_BASHRC" 'alias ll="ls -la"'
# Running install a THIRD time must remain idempotent — no duplicate blocks.
T18B_EXIT=0
env -i PATH="$T18_PATH" \
  _UM_REPO_ROOT="$REPO_ROOT" \
  UM_NONINTERACTIVE=1 \
  OPENAI_API_KEY=sk-testkey12345 \
  MEM0_USER_ID=testuser \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T18/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  UM_SUMMARY_ENABLED=true \
  UM_TEMPORAL_DECAY=false \
  CLAUDE_PLUGINS_DIR="$T18/plugins" \
  UM_SKIP_KEY_VALIDATION=1 \
  SHELL=/bin/bash \
  HOME="$T18/home" \
  bash "$T18_SH" >/dev/null 2>&1 || T18B_EXIT=$?
assert_exit_zero "T18: third run (idempotency) exits 0" "$T18B_EXIT"
T18_START_COUNT2=$(grep -cF "# --- universal-memory (auto-added by install.sh) ---" "$T18/home/.bashrc")
T18_END_COUNT2=$(grep -cF "# --- end universal-memory ---" "$T18/home/.bashrc")
assert_eq "T18: still exactly one marker-start after third run" "$T18_START_COUNT2" "1"
assert_eq "T18: still exactly one marker-end after third run" "$T18_END_COUNT2" "1"
# Regression: v0.4.0-alpha marker-block.sh prepended '\n' on every run without
# stripping the preceding blank line from prior runs → unbounded bashrc growth.
# Run a fourth time and assert no line-count growth between runs 3 and 4.
T18_LINES_3=$(wc -l < "$T18/home/.bashrc")
T18C_EXIT=0
env -i PATH="$T18_PATH" \
  _UM_REPO_ROOT="$REPO_ROOT" \
  UM_NONINTERACTIVE=1 \
  OPENAI_API_KEY=sk-testkey12345 \
  MEM0_USER_ID=testuser \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T18/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  UM_SUMMARY_ENABLED=true \
  UM_TEMPORAL_DECAY=false \
  CLAUDE_PLUGINS_DIR="$T18/plugins" \
  UM_SKIP_KEY_VALIDATION=1 \
  SHELL=/bin/bash \
  HOME="$T18/home" \
  bash "$T18_SH" >/dev/null 2>&1 || T18C_EXIT=$?
assert_exit_zero "T18: fourth run (idempotency) exits 0" "$T18C_EXIT"
T18_LINES_4=$(wc -l < "$T18/home/.bashrc")
assert_eq "T18: bashrc line count stable between run 3 and run 4" "$T18_LINES_4" "$T18_LINES_3"

# ─── T12b: --yes with NO key and NO claude CLI — proceeds with warning ─────────
# B3: when OPENAI_API_KEY is absent and `claude` is not on PATH, --yes must
# still complete (exit 0), warn the user that summaries are disabled, and
# write UM_SUMMARIZER=openai as the fallback default so a later key-set can
# re-enable summaries without re-running install.sh.
echo ""
echo "=== T12b: --yes without key still completes with warning ==="
T12B="$TMPROOT/t12b"
mkdir -p "$T12B/vault" "$T12B/plugins" "$T12B/home" "$T12B/empty-bin"
touch "$T12B/home/.bashrc"
# Pin PATH to empty-bin + minimal sys so `claude` is NOT findable.
# We still need fake tools (docker, python3, curl), so populate empty-bin
# with the standard fakebin — make_fakebin does NOT install a fake `claude`.
make_fakebin "$T12B/empty-bin" 200
# Belt-and-suspenders: ensure no `claude` snuck in.
rm -f "$T12B/empty-bin/claude"
T12B_SH=$(make_isolated_server "$T12B/server")

T12B_EXIT=0
# env -i scrubs inherited env (no host PATH, no host OPENAI_API_KEY leakage).
T12B_OUT=$(env -i PATH="$T12B/empty-bin:/usr/bin:/bin" \
  _UM_REPO_ROOT="$REPO_ROOT" \
  MEM0_USER_ID=testuser \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T12B/vault" \
  UM_SUMMARY_ENABLED=true \
  UM_TEMPORAL_DECAY=false \
  CLAUDE_PLUGINS_DIR="$T12B/plugins" \
  UM_SKIP_KEY_VALIDATION=1 \
  SHELL=/bin/bash \
  HOME="$T12B/home" \
  bash "$T12B_SH" --yes 2>&1) || T12B_EXIT=$?

assert_exit_zero "T12b: --yes without key exits 0" "$T12B_EXIT"
assert_contains "T12b: warning about skipped summaries" "$T12B_OUT" "summaries will be skipped"
if grep -q "UM_SUMMARIZER='openai'" "$T12B/home/.bashrc" 2>/dev/null \
   || grep -q "UM_SUMMARIZER=openai" "$T12B/home/.bashrc" 2>/dev/null; then
  pass "T12b: UM_SUMMARIZER=openai written (no claude CLI)"
else
  fail_test "T12b: .bashrc missing UM_SUMMARIZER=openai" ".bashrc content: $(cat "$T12B/home/.bashrc" 2>/dev/null)"
fi

# ─── --upgrade harness ────────────────────────────────────────────────────────
# The upgrade tests assert on what install.sh ACTUALLY DID to the stack, not
# just on what it printed — "pre-flight failed but it swapped anyway" and
# "rolled back to the wrong image ref" are both silent-in-stdout failures.
# So this fake docker records every invocation, plus the UM_IMAGE / UM_VERSION
# it saw, to $FAKE_DOCKER_LOG. No real container is ever touched.
#
# Knobs (env, read at invocation time):
#   FAKE_DOCKER_LOG    file to append invocations to
#   FAKE_PREFLIGHT_RC  non-zero ⇒ `docker run` (the pre-flight) fails
#   FAKE_NO_CONTAINER  1 ⇒ `compose ps -q` returns nothing (stack is down)
#   FAKE_RESTART_COUNT  RestartCount of the memory-server container at first
#   FAKE_NEW_RESTARTS  how much it rises from one look to the next
#   FAKE_OLD_ID        image ID reported for the running container
#   FAKE_OLD_TAG       image tag reported for the running container
#   FAKE_READ_STDIN    1 ⇒ every call reads its stdin, as compose's prompts do
#   FAKE_UP_RC         non-zero ⇒ every `compose up -d` fails
#   FAKE_UP_SLEEP      seconds every `compose up -d` takes
#   FAKE_SIGNS_IN      1 ⇒ the target image can sign in to Qdrant with a password
#   FAKE_UP_KEYS       file to append the Qdrant password each `compose up -d` would use to:
#                      "<the shell's, or unset> <the one in .env, or none>"
#   FAKE_QDRANT_MISSING  1 ⇒ the images of qdrant and its converter are not on this machine yet
#   FAKE_QDRANT_PULL_RC  non-zero ⇒ `compose pull qdrant` fails
#   FAKE_CONVERTER_PULL_RC  non-zero ⇒ `compose pull qdrant-converter` fails
#   FAKE_QDRANT_TAG    image tag reported for the qdrant container (default: an older one)
#   FAKE_QDRANT_ENTRYPOINT  its entrypoint (default: the image's own)
#   FAKE_QDRANT_STOPPED  1 ⇒ that container is there, but stopped
#   FAKE_QDRANT_RUNS   what runs in it (default: Qdrant)
#   FAKE_QDRANT_CHECK_RC  non-zero ⇒ the new qdrant's container cannot start
#   FAKE_CONVERT_RC    exit code of the new qdrant's container, which converts the store
#   FAKE_CONVERT_SAYS  its last line
#   FAKE_CONVERT_SLEEP seconds it takes
make_fake_docker_upgrade() {
  local dest="$1"
  mkdir -p "$dest"
  cat > "$dest/docker" <<'FAKE'
#!/usr/bin/env bash
args="$*"
if [ -n "${FAKE_DOCKER_LOG:-}" ]; then
  printf 'ARGS=%s UM_IMAGE=%s UM_VERSION=%s\n' \
    "$args" "${UM_IMAGE:-}" "${UM_VERSION:-}" >> "$FAKE_DOCKER_LOG"
fi
if [ "${FAKE_READ_STDIN:-0}" = "1" ]; then cat > /dev/null; fi
case "$args" in
  *"compose version"*) echo "Docker Compose version v2.27.0"; exit 0 ;;
  info|*" info"*)      echo "{}"; exit 0 ;;
esac
_env="${args#*-f }"; _env="${_env%%docker-compose.yml*}.env"
if [[ "$args" == *" up -d"* ]] && [ -n "${FAKE_UP_KEYS:-}" ]; then
  _in_file=$(sed -n 's/^QDRANT__SERVICE__API_KEY=//p' "$_env")
  echo "${QDRANT__SERVICE__API_KEY-unset} ${_in_file:-none}" >> "$FAKE_UP_KEYS"
fi
if [[ "$args" == *" up -d"* ]] && [ -n "${FAKE_UP_SLEEP:-}" ]; then sleep "$FAKE_UP_SLEEP"; fi
if [[ "$args" == *" up -d"* ]] && [ "${FAKE_UP_RC:-0}" != "0" ]; then
  echo "Error response from daemon: driver failed programming external connectivity" >&2
  exit "$FAKE_UP_RC"
fi
# Pre-start config check (#400): `compose ... run --rm --no-deps -T ... memory-server ...`.
# FAKE_ENVCHECK_RC=1 models the target image refusing the configuration.
if [[ "$args" == compose*" run "*"memory-server"* ]]; then
  # FAKE_RUN_SAW_DIR: record whether FAKE_HISTORY_DIR existed when the check ran.
  if [ -n "${FAKE_RUN_SAW_DIR:-}" ]; then
    if [ -d "${FAKE_HISTORY_DIR:-}" ]; then echo yes; else echo no; fi > "$FAKE_RUN_SAW_DIR"
  fi
  if [ "${FAKE_ENVCHECK_RC:-0}" = "1" ]; then
    echo '[check-env] FATAL: UM_RATE_LIMIT_BURST must be a whole number >= 1 (default 10), got "10.5"' >&2
  fi
  if [ "${FAKE_SIGNS_IN:-0}" = "1" ]; then echo '[check-env] signs in to Qdrant with QDRANT__SERVICE__API_KEY'; fi
  exit "${FAKE_ENVCHECK_RC:-0}"
fi
# The new qdrant's container: tried without touching the store, then run once to convert it.
if [[ "$args" == compose*" run "*" bash qdrant -n //qdrant-start.sh" ]]; then
  if [ "${FAKE_QDRANT_CHECK_RC:-0}" != "0" ]; then echo "Error response from daemon: mount denied" >&2; fi
  exit "${FAKE_QDRANT_CHECK_RC:-0}"
fi
if [[ "$args" == compose*" run "*" bash qdrant //qdrant-start.sh //qdrant-converter true" ]]; then
  echo " Container universal-memory-qdrant-converter-1  Exited"
  echo "[qdrant-start] Converting a copy of it."
  if [ -n "${FAKE_CONVERT_SLEEP:-}" ]; then sleep "$FAKE_CONVERT_SLEEP"; fi
  echo "what Qdrant 1.17 says"
  echo "[qdrant-start] ${FAKE_CONVERT_SAYS:-Converted. The old store is before-1.18-X}"
  exit "${FAKE_CONVERT_RC:-0}"
fi
if [[ "$args" == "top 9d2a47c0ffee" ]]; then
  if [ "${FAKE_QDRANT_STOPPED:-0}" = "1" ]; then echo "container is not running" >&2; exit 1; fi
  printf 'UID PID CMD\nroot 1 %s\n' "${FAKE_QDRANT_RUNS:-./qdrant}"
  exit 0
fi
# Pre-flight: `docker run --rm --entrypoint node <image> ...`
if [[ "$args" == run* ]]; then
  if [ "${FAKE_PREFLIGHT_RC:-0}" != "0" ]; then
    echo "node:internal/modules/esm/resolve:283" >&2
    echo "Error [ERR_MODULE_NOT_FOUND]: Cannot find package 'mem0ai' imported from /app/" >&2
    exit "${FAKE_PREFLIGHT_RC}"
  fi
  exit 0
fi
if [[ "$args" == *"config"* ]]; then
  # Mimic `docker compose config` normalized YAML. qdrant is emitted FIRST on
  # purpose: memory-server `depends_on` it, and a resolver that just takes the
  # first image it sees picks up qdrant instead of the server. That is a real
  # trap — `config --images memory-server` emits dependency images too, in
  # unspecified order, which is how the first implementation of this resolver
  # was caught pre-flighting qdrant.
  echo "name: universal-memory"
  echo "services:"
  echo "  qdrant:"
  echo "    image: qdrant/qdrant:v1.19.2"
  echo "    restart: unless-stopped"
  echo "  qdrant-converter:"
  echo "    image: qdrant/qdrant:v1.17.1"
  echo "  memory-server:"
  if [ -n "${UM_IMAGE:-}" ]; then
    echo "    image: $UM_IMAGE"
  else
    # Like compose, take it from .env when the shell has none.
    _ver="${UM_VERSION:-$(sed -n 's/^UM_VERSION=//p' "$_env" 2>/dev/null)}"
    echo "    image: ghcr.io/goldenwo/universal-memory-server:${_ver:-latest}"
  fi
  echo "    restart: unless-stopped"
  exit 0
fi
if [[ "$args" == *" pull qdrant" ]]; then exit "${FAKE_QDRANT_PULL_RC:-0}"; fi
if [[ "$args" == *" pull qdrant-converter" ]]; then exit "${FAKE_CONVERTER_PULL_RC:-0}"; fi
if [[ "$args" == "image inspect qdrant/"* ]] && [ "${FAKE_QDRANT_MISSING:-0}" = "1" ]; then exit 1; fi
if [[ "$args" == *"image inspect"* ]]; then
  # Resolving the TARGET image's ID for the post-swap identity check.
  echo "${FAKE_TARGET_ID:-sha256:newimage}"
  exit 0
fi
if [[ "$args" == *"inspect"* ]]; then
  if [[ "$args" == *".RestartCount"* ]]; then
    _n=$(cat "$0.restarts" 2>/dev/null || echo "${FAKE_RESTART_COUNT:-0}")
    echo "$((_n + ${FAKE_NEW_RESTARTS:-0}))" > "$0.restarts"; echo "$_n"
    exit 0
  fi
  if [[ "$args" == *".Config.Image"* ]]; then
    if [[ "$args" == *" 9d2a47c0ffee" ]]; then
      if [ "${FAKE_QDRANT_STOPPED:-0}" = "1" ]; then _running=false; else _running=true; fi
      echo "False $_running ${FAKE_QDRANT_TAG:-qdrant/qdrant:v1.13.0} ${FAKE_QDRANT_ENTRYPOINT:-[./entrypoint.sh]}"; exit 0
    fi
    if [[ "$args" == *" 0ne0ff" ]]; then echo "True true qdrant/qdrant:v1.19.2 [bash]"; exit 0; fi
    echo "${FAKE_OLD_TAG:-ghcr.io/goldenwo/universal-memory-server:1.8.0}"
    exit 0
  fi
  # `inspect -f {{.Image}} <cid>` is asked twice with identical argv: once
  # before the swap (the rollback target) and once after (what is actually
  # serving). Model the timeline by call count so the post-swap identity check
  # has something real to compare.
  _n_file="${FAKE_DOCKER_LOG:-/tmp/fake-docker}.imgcalls"
  _n=$(cat "$_n_file" 2>/dev/null || echo 0)
  _n=$((_n + 1))
  echo "$_n" > "$_n_file"
  if [ "$_n" -le 1 ]; then
    echo "${FAKE_OLD_ID:-sha256:0ldc0ffee}"
  else
    echo "${FAKE_RUNNING_ID:-${FAKE_TARGET_ID:-sha256:newimage}}"
  fi
  exit 0
fi
if [[ "$args" == *" port memory-server"* ]]; then
  [ "${FAKE_NO_PORT:-0}" = "1" ] && exit 1
  echo "${FAKE_PORT_OUT:-127.0.0.1:6335}"
  exit 0
fi
if [[ "$args" == *"ps -aq qdrant" ]]; then
  # The second is one that `compose run` made.
  printf '%s\n' 9d2a47c0ffee 0ne0ff
  exit 0
fi
if [[ "$args" == *"ps -q"* ]]; then
  [ "${FAKE_NO_CONTAINER:-0}" = "1" ] && exit 0
  echo "c0ffee1234ab"
  exit 0
fi
if [[ "$args" == *"logs"* ]]; then
  echo "memory-server | Error [ERR_MODULE_NOT_FOUND]: Cannot find package 'mem0ai'"
  exit 0
fi
exit 0
FAKE
  chmod +x "$dest/docker"
}

# make_fake_docker_portmap <dest_dir>
# Same baseline behavior as make_fakebin's docker fake (compose version, info,
# a memory-server container reported Up) plus an answer for
# `compose port memory-server 6335`, so --verify's port resolution (#184) can
# be exercised directly:
#   - FAKE_PORT_OUT="<host>:<port>" models compose reporting a (possibly
#     remapped) published port, e.g. "0.0.0.0:6337".
#   - FAKE_NO_PORT=1 models the command itself failing (compose plugin
#     absent, or not runnable) — distinct from it succeeding with nothing to
#     report.
#   - Neither set models compose succeeding with empty output (service
#     defined but not currently up).
# All three "can't answer" shapes must fall back to MEM0_MCP_PORT.
make_fake_docker_portmap() {
  local dest="$1"
  mkdir -p "$dest"
  cat > "$dest/docker" <<'FAKE'
#!/usr/bin/env bash
args="$*"
if [[ "$args" == *"compose version"* ]]; then echo "Docker Compose version v2.27.0"; exit 0; fi
if [[ "$args" == "info"* ]] || [[ "$args" == *" info"* ]]; then echo "{}"; exit 0; fi
if [[ "$args" == *"port memory-server"* ]]; then
  [ "${FAKE_NO_PORT:-0}" = "1" ] && exit 1
  echo "${FAKE_PORT_OUT:-}"
  exit 0
fi
if [[ "$args" == *"ps"* ]]; then
  echo "NAME            STATUS"
  echo "memory-server   Up 2 hours"
  exit 0
fi
exit 0
FAKE
  chmod +x "$dest/docker"
}

# make_fake_curl_portcheck <dest_dir> <good_port>
# Like make_fakebin's curl, except /health answers 200 ONLY when the probed
# URL carries <good_port> — every other port fails exactly like nothing is
# bound there. Proves --verify (and hook-smoke, which shares the same
# resolved port) actually dials the port compose reports rather than merely
# printing text that mentions it (#184).
make_fake_curl_portcheck() {
  local dest="$1" good_port="$2"
  mkdir -p "$dest"
  cat > "$dest/curl" <<FAKE
#!/usr/bin/env bash
args="\$*"
if [[ "\$args" == *"openai.com"* ]]; then
  if [[ "\$args" == *"-w"* ]]; then printf '200'; fi
  exit 0
fi
if [[ "\$args" == *"/health"* ]]; then
  if [[ "\$args" == *":${good_port}/health"* ]]; then
    printf '{"status":"ok"}'
    exit 0
  fi
  exit 7
fi
if [[ "\$args" == *"/api/"* ]]; then
  printf '{"ok":true}\n__UM_HTTP_CODE__200'
  exit 0
fi
exit 0
FAKE
  chmod +x "$dest/curl"
}

# Fake curl whose /health answer is conditioned on UM_IMAGE being exported.
# That models the incident exactly: the NEW image is unhealthy, and the health
# check only starts passing once install.sh has exported the recorded rollback
# image and recreated the container.
make_fake_curl_unhealthy_until_rollback() {
  cat > "$1/curl" <<'FAKE'
#!/usr/bin/env bash
args="$*"
if [[ "$args" == *"/health"* ]]; then
  # UM_IMAGE is only exported by install.sh's rollback path.
  if [ -n "${UM_IMAGE:-}" ]; then printf '{"ok":true,"memories":42}'; exit 0; fi
  exit 7
fi
exit 0
FAKE
  chmod +x "$1/curl"
}

# run_upgrade <fakebin> <isolated_sh> <log> [extra env...] -- [args...]
# Scrubs the environment (env -i) so a host UM_IMAGE/UM_VERSION can't leak in.
run_upgrade() {
  local fakebin="$1" isolated_sh="$2" log="$3"; shift 3
  local envs=() ; while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
  [ "${1:-}" = "--" ] && shift
  env -i PATH="$fakebin:/usr/bin:/bin" \
    _UM_REPO_ROOT="$REPO_ROOT" \
    HOME="$(dirname "$isolated_sh")" \
    FAKE_DOCKER_LOG="$log" \
    _UM_HEALTH_POLL_ATTEMPTS=1 \
    MEM0_MCP_PORT=6335 \
    ${envs[@]+"${envs[@]}"} \
    bash "$isolated_sh" "$@" 2>&1
}

# ─── T20: --upgrade happy path — pull → preflight → up -d → health ───────────
echo ""
echo "=== T20: --upgrade happy path (pull, pre-flight, swap, health OK) ==="
T20="$TMPROOT/t20"
mkdir -p "$T20/server"
make_fakebin "$T20/bin" 200
make_fake_docker_upgrade "$T20/bin"
T20_SH=$(make_isolated_server "$T20/server")
T20_LOG="$T20/docker.log"

T20_EXIT=0
T20_OUT=$(run_upgrade "$T20/bin" "$T20_SH" "$T20_LOG" -- --upgrade) || T20_EXIT=$?

assert_exit_zero "T20: --upgrade exits 0 on a healthy upgrade" "$T20_EXIT"
assert_contains "T20: records the rollback target first" "$T20_OUT" "Rollback target:"
# Resolve the SERVER's image, not the image of a service it depends_on.
assert_contains "T20: resolves the memory-server image" "$T20_OUT" "Target image: ghcr.io/goldenwo/universal-memory-server:latest"
assert_not_contains "T20: does not mistake qdrant for the target" "$T20_OUT" "Target image: qdrant"
assert_contains "T20: pre-flight ran and passed" "$T20_OUT" "Pre-flight passed"
assert_contains "T20: reports completion" "$T20_OUT" "Upgrade complete"
assert_contains "T20: prints the manual revert command" "$T20_OUT" "UM_IMAGE=um-rollback:previous"
# The revert command must be copy-pasteable into the same file set _compose
# uses — a bare `docker compose` scoped to server/, not an explicit -f that
# would suppress the host's docker-compose.override.yml.
assert_not_contains "T20: revert command carries no -f" "$T20_OUT" "docker compose -f"
assert_contains "T20: points at the release notes" "$T20_OUT" "GitHub release notes"
T20_LOGTXT=$(cat "$T20_LOG")
assert_contains "T20: pulled the image" "$T20_LOGTXT" "pull memory-server"
# An override may name a qdrant image that was built on this machine: no registry has it.
assert_not_contains "T20: leaves a qdrant image that is already here alone" "$T20_LOGTXT" "pull qdrant"
assert_contains "T20: pre-flighted via docker run" "$T20_LOGTXT" "--entrypoint node"
assert_contains "T20: swapped via compose up -d" "$T20_LOGTXT" "up -d"
# Order is the contract: the pre-flight must precede the swap.
T20_PREFLIGHT_LINE=$(grep -n -- "--entrypoint node" "$T20_LOG" | head -1 | cut -d: -f1)
T20_UP_LINE=$(grep -n -- "up -d" "$T20_LOG" | head -1 | cut -d: -f1)
if [ "$T20_PREFLIGHT_LINE" -lt "$T20_UP_LINE" ]; then
  pass "T20: pre-flight runs BEFORE the swap"
else
  fail_test "T20: pre-flight runs BEFORE the swap" "preflight@$T20_PREFLIGHT_LINE up@$T20_UP_LINE"
fi

# ─── T21: pre-flight failure ⇒ no swap, non-zero, running server untouched ───
echo ""
echo "=== T21: --upgrade aborts on pre-flight failure without swapping ==="
T21="$TMPROOT/t21"
mkdir -p "$T21/server"
make_fakebin "$T21/bin" 200
make_fake_docker_upgrade "$T21/bin"
T21_SH=$(make_isolated_server "$T21/server")
T21_LOG="$T21/docker.log"

T21_EXIT=0
T21_OUT=$(run_upgrade "$T21/bin" "$T21_SH" "$T21_LOG" FAKE_PREFLIGHT_RC=1 -- --upgrade) || T21_EXIT=$?

assert_exit_nonzero "T21: exits non-zero when pre-flight fails" "$T21_EXIT"
assert_contains "T21: says pre-flight failed" "$T21_OUT" "Pre-flight FAILED"
assert_contains "T21: states nothing was swapped" "$T21_OUT" "NOTHING WAS SWAPPED"
assert_contains "T21: surfaces the underlying node error" "$T21_OUT" "ERR_MODULE_NOT_FOUND"
T21_LOGTXT=$(cat "$T21_LOG")
# THE load-bearing assertion: the running container was never touched.
assert_not_contains "T21: never ran compose up -d" "$T21_LOGTXT" "up -d"

# ─── T21b: a new qdrant image is fetched before the swap, not by it ──────────
echo ""
echo "=== T21b: --upgrade fetches missing qdrant images before it touches the stack ==="
T21B="$TMPROOT/t21b"
mkdir -p "$T21B/server"
make_fakebin "$T21B/bin" 200
make_fake_docker_upgrade "$T21B/bin"
T21B_SH=$(make_isolated_server "$T21B/server")
T21B_EXIT=0
T21B_OUT=$(run_upgrade "$T21B/bin" "$T21B_SH" "$T21B/docker.log" FAKE_QDRANT_MISSING=1 -- --upgrade) || T21B_EXIT=$?
assert_exit_zero "T21b: exits 0" "$T21B_EXIT"
T21B_UP_LINE=$(grep -n -- " up -d" "$T21B/docker.log" | head -1 | cut -d: -f1 || true)
for T21B_SERVICE in qdrant qdrant-converter; do
  T21B_PULL_LINE=$(grep -n -- " pull $T21B_SERVICE UM_IMAGE" "$T21B/docker.log" | head -1 | cut -d: -f1 || true)
  if [ "${T21B_PULL_LINE:-999999}" -lt "${T21B_UP_LINE:-0}" ]; then
    pass "T21b: $T21B_SERVICE is fetched BEFORE the swap"
  else
    fail_test "T21b: $T21B_SERVICE is fetched BEFORE the swap" "pull@${T21B_PULL_LINE:-none} up@${T21B_UP_LINE:-none}"
  fi
done
for T21B_CASE in FAKE_QDRANT_PULL_RC:v1.19.2 FAKE_CONVERTER_PULL_RC:v1.17.1; do
  rm -f "$T21B/docker.log" "$T21B/docker.log.imgcalls"
  T21B_EXIT=0
  T21B_OUT=$(run_upgrade "$T21B/bin" "$T21B_SH" "$T21B/docker.log" FAKE_QDRANT_MISSING=1 "${T21B_CASE%%:*}=1" -- --upgrade) || T21B_EXIT=$?
  assert_exit_nonzero "T21b: a failed download of ${T21B_CASE#*:} exits non-zero" "$T21B_EXIT"
  assert_contains "T21b: names ${T21B_CASE#*:} as the image it could not fetch" "$T21B_OUT" "Could not fetch qdrant/qdrant:${T21B_CASE#*:}"
  assert_contains "T21b: says the running server was not touched (${T21B_CASE#*:})" "$T21B_OUT" "NOT touched"
  assert_not_contains "T21b: compose up never ran (${T21B_CASE#*:})" "$(cat "$T21B/docker.log")" " up -d"
  assert_not_contains "T21b: the old qdrant is not stopped (${T21B_CASE#*:})" "$(cat "$T21B/docker.log")" " stop qdrant"
done

# ─── T21c: the memory store is converted before anything is replaced ─────────
echo ""
echo "=== T21c: --upgrade has the memory store converted before the swap ==="
T21C="$TMPROOT/t21c"
mkdir -p "$T21C/server"
make_fakebin "$T21C/bin" 200
make_fake_docker_upgrade "$T21C/bin"
T21C_SH=$(make_isolated_server "$T21C/server")
T21C_LOG="$T21C/docker.log"
_t21c() { # [VAR=value ...] : an upgrade; sets T21C_EXIT and T21C_OUT
  rm -f "$T21C_LOG" "$T21C_LOG.imgcalls"
  T21C_EXIT=0
  T21C_OUT=$(run_upgrade "$T21C/bin" "$T21C_SH" "$T21C_LOG" "$@" -- --upgrade) || T21C_EXIT=$?
}
_t21c_at() { grep -nE -- "$1" "$T21C_LOG" | head -1 | cut -d: -f1; }
_t21c
assert_exit_zero "T21c: exits 0" "$T21C_EXIT"
assert_contains "T21c: says that it converted, and where the old store is" "$T21C_OUT" "The old store is before-1.18-X"
T21C_ORDER="$(_t21c_at ' bash qdrant -n //qdrant-start.sh ') $(_t21c_at ' stop qdrant ') $(_t21c_at ' //qdrant-converter true ') $(_t21c_at '^ARGS=rm 9d2a47c0ffee ') $(_t21c_at ' up -d')"
if [[ "$T21C_ORDER" =~ ^[0-9]+(\ [0-9]+){4}$ ]] && [ "$T21C_ORDER" = "$(tr ' ' '\n' <<<"$T21C_ORDER" | sort -n | paste -sd' ' -)" ]; then
  pass "T21c: tries the new qdrant, stops the old one, converts, removes the old one, then swaps"
else
  fail_test "T21c: tries the new qdrant, stops the old one, converts, removes the old one, then swaps" "try/stop/convert/remove/up at: $T21C_ORDER"
fi
T21C_NEW=(FAKE_QDRANT_TAG=qdrant/qdrant:v1.19.2 "FAKE_QDRANT_ENTRYPOINT=[bash /qdrant-start.sh /qdrant-converter]")
_t21c "${T21C_NEW[@]}"
assert_exit_zero "T21c: same qdrant: exits 0" "$T21C_EXIT"
assert_not_contains "T21c: same qdrant: it is not stopped for this" "$(cat "$T21C_LOG")" " stop qdrant"
# After `docker compose up -d` by hand: the new container is there, but Qdrant is not yet.
for T21C_CASE in "FAKE_QDRANT_RUNS=bash /qdrant-start.sh /qdrant-converter" FAKE_QDRANT_STOPPED=1; do
  _t21c "${T21C_NEW[@]}" "$T21C_CASE"
  assert_contains "T21c: same qdrant, not started yet (${T21C_CASE%%=*}): the store is converted first" "$(cat "$T21C_LOG")" " //qdrant-converter true "
  _t21c "${T21C_NEW[@]}" "$T21C_CASE" FAKE_CONVERT_RC=1 FAKE_CONVERT_SAYS="The memory store was not changed."
  assert_contains "T21c: same qdrant, not started yet (${T21C_CASE%%=*}): a failure does not claim that one runs" "$T21C_OUT" "no Qdrant is running"
done
# An image of the user's own stays, but the container around it is new.
_t21c FAKE_QDRANT_TAG=qdrant/qdrant:v1.19.2
assert_contains "T21c: same image, other entrypoint: the store is converted first" "$(cat "$T21C_LOG")" " //qdrant-converter true "
_t21c FAKE_QDRANT_TAG=qdrant/qdrant:v1.19.2 FAKE_QDRANT_CHECK_RC=125
assert_contains "T21c: same image, but it cannot start the new way: nothing was swapped" "$T21C_OUT" "NOTHING WAS SWAPPED"
assert_not_contains "T21c: same image, but it cannot start the new way: the old qdrant is not stopped" "$(cat "$T21C_LOG")" " stop qdrant"
for T21C_CASE in FAKE_QDRANT_STOPPED=0 FAKE_QDRANT_STOPPED=1; do # an interrupted run leaves it stopped
  _t21c "$T21C_CASE" FAKE_CONVERT_RC=1 FAKE_CONVERT_SAYS="Qdrant was not started; the lines above say why. The memory store was not changed."
  assert_exit_nonzero "T21c: a failed conversion exits non-zero ($T21C_CASE)" "$T21C_EXIT"
  assert_contains "T21c: a failed conversion starts the old qdrant again ($T21C_CASE)" "$(cat "$T21C_LOG")" "ARGS=start 9d2a47c0ffee"
  assert_not_contains "T21c: a failed conversion swaps nothing ($T21C_CASE)" "$(cat "$T21C_LOG")" " up -d"
  assert_contains "T21c: a failed conversion says so ($T21C_CASE)" "$T21C_OUT" "NOTHING WAS SWAPPED"
  assert_contains "T21c: a failed conversion shows what 1.17 said, in its place ($T21C_CASE)" "$T21C_OUT" "[qdrant] what Qdrant 1.17 says
[qdrant] [qdrant-start] Qdrant was not started"
  assert_not_contains "T21c: a failed conversion does not remove the old qdrant ($T21C_CASE)" "$(cat "$T21C_LOG")" "ARGS=rm "
done
# Not known whether the store is still the old one: an old qdrant could write over it.
_t21c FAKE_CONVERT_RC=1 FAKE_CONVERT_SAYS="Converted. The old store is before-1.18-X"
assert_exit_nonzero "T21c: any other failure exits non-zero" "$T21C_EXIT"
assert_not_contains "T21c: any other failure does not start the old qdrant" "$(cat "$T21C_LOG")" "ARGS=start"
assert_contains "T21c: any other failure says that no qdrant runs" "$T21C_OUT" "no Qdrant is running"
# The new container cannot start at all: known before the old one is stopped.
_t21c FAKE_QDRANT_CHECK_RC=125
assert_exit_nonzero "T21c: a new qdrant that cannot start: exits non-zero" "$T21C_EXIT"
assert_not_contains "T21c: a new qdrant that cannot start: the old one is not stopped" "$(cat "$T21C_LOG")" " stop qdrant"
assert_contains "T21c: a new qdrant that cannot start: the reason is shown" "$T21C_OUT" "[qdrant] Error response from daemon: mount denied"
assert_contains "T21c: a new qdrant that cannot start: nothing was swapped" "$T21C_OUT" "NOTHING WAS SWAPPED"
_t21c FAKE_QDRANT_CHECK_RC=125 FAKE_QDRANT_STOPPED=1
assert_not_contains "T21c: the same, with the old one stopped before: it stays so" "$(cat "$T21C_LOG")" "ARGS=start"
assert_contains "T21c: the same, with the old one stopped before: says that no qdrant runs" "$T21C_OUT" "no Qdrant is running"

# ─── T22: unhealthy after swap ⇒ auto-rollback to the ORIGINAL image ─────────
echo ""
echo "=== T22: --upgrade auto-rolls-back when the new container is unhealthy ==="
T22="$TMPROOT/t22"
mkdir -p "$T22/server"
make_fakebin "$T22/bin" 200
make_fake_docker_upgrade "$T22/bin"
make_fake_curl_unhealthy_until_rollback "$T22/bin"
T22_SH=$(make_isolated_server "$T22/server")
T22_LOG="$T22/docker.log"

T22_EXIT=0
T22_OUT=$(run_upgrade "$T22/bin" "$T22_SH" "$T22_LOG" FAKE_OLD_ID=sha256:deadbeef -- --upgrade) || T22_EXIT=$?

assert_exit_nonzero "T22: exits non-zero when the upgrade did not take" "$T22_EXIT"
assert_contains "T22: announces the auto-rollback" "$T22_OUT" "AUTO-ROLLBACK"
assert_contains "T22: dumps container logs for diagnosis" "$T22_OUT" "ERR_MODULE_NOT_FOUND"
assert_contains "T22: reports the rollback outcome" "$T22_OUT" "ROLLBACK SUCCEEDED"
assert_contains "T22: names the image it restored" "$T22_OUT" "sha256:deadbeef"
assert_contains "T22: says qdrant did not go back" "$T22_OUT" "Qdrant keeps the version of this checkout"
assert_contains "T22: shows every container's log, qdrant's included" "$(cat "$T22_LOG")" "logs --tail 50 UM_IMAGE="
# LOAD-BEARING 1: the protective tag is applied to the ORIGINAL image ID, not
# to its tag — on a latest→latest upgrade the tag now points at the bad image.
if grep -q "ARGS=tag sha256:deadbeef um-rollback:previous" "$T22_LOG"; then
  pass "T22: protective tag applied to the ORIGINAL recorded image ID"
else
  fail_test "T22: protective tag applied to the ORIGINAL recorded image ID" \
    "docker log: $(cat "$T22_LOG")"
fi
# LOAD-BEARING 2: the rollback recreate goes through that durable tag, not the
# raw ID — under UM_BUILD_LOCAL the ID can be destroyed by step 2's rebuild
# (containerd image store), and `UM_IMAGE=sha256:<id>` would then be parsed as
# repo "sha256" / tag "<id>" and sent to a registry that never had it.
if grep -- "up -d" "$T22_LOG" | grep -q "UM_IMAGE=um-rollback:previous"; then
  pass "T22: rollback up -d used the durable rollback tag"
else
  fail_test "T22: rollback up -d used the durable rollback tag" \
    "docker log: $(cat "$T22_LOG")"
fi
# The printed manual recovery must also be durable and override-safe.
assert_contains "T22: manual recovery uses the durable tag" "$T22_OUT" "UM_IMAGE=um-rollback:previous"
assert_contains "T22: rollback durability is called out" "$T22_OUT" "Rollback is NOT durable yet"

# ─── T23: --upgrade refuses to be combined with --yes (either order) ─────────
echo ""
echo "=== T23: --upgrade rejects being combined with --yes ==="
T23="$TMPROOT/t23"
mkdir -p "$T23/server"
make_fakebin "$T23/bin" 200
make_fake_docker_upgrade "$T23/bin"
T23_SH=$(make_isolated_server "$T23/server")
T23_LOG="$T23/docker.log"

T23A_EXIT=0
T23A_OUT=$(run_upgrade "$T23/bin" "$T23_SH" "$T23_LOG" -- --upgrade --yes) || T23A_EXIT=$?
assert_exit_nonzero "T23: '--upgrade --yes' exits non-zero" "$T23A_EXIT"
assert_contains "T23: '--upgrade --yes' names the sole-argument rule" "$T23A_OUT" "sole argument"

T23B_EXIT=0
T23B_OUT=$(run_upgrade "$T23/bin" "$T23_SH" "$T23_LOG" -- --yes --upgrade) || T23B_EXIT=$?
assert_exit_nonzero "T23: '--yes --upgrade' exits non-zero" "$T23B_EXIT"
assert_contains "T23: '--yes --upgrade' names the sole-argument rule" "$T23B_OUT" "sole argument"

# Extra args are rejected too, rather than silently ignored.
T23C_EXIT=0
T23C_OUT=$(run_upgrade "$T23/bin" "$T23_SH" "$T23_LOG" -- --upgrade 1.8.1 extra) || T23C_EXIT=$?
assert_exit_nonzero "T23: trailing junk argument is rejected" "$T23C_EXIT"
assert_contains "T23: names the at-most-one-argument rule" "$T23C_OUT" "at most one argument"

# ─── T24: --upgrade <version> passes UM_VERSION through to compose ──────────
echo ""
echo "=== T24: --upgrade 1.8.1 resolves the pinned version ==="
T24="$TMPROOT/t24"
mkdir -p "$T24/server"
make_fakebin "$T24/bin" 200
make_fake_docker_upgrade "$T24/bin"
T24_SH=$(make_isolated_server "$T24/server")
T24_LOG="$T24/docker.log"

T24_EXIT=0
T24_OUT=$(run_upgrade "$T24/bin" "$T24_SH" "$T24_LOG" -- --upgrade 1.8.1) || T24_EXIT=$?

assert_exit_zero "T24: --upgrade 1.8.1 exits 0" "$T24_EXIT"
assert_contains "T24: resolves the pinned tag" "$T24_OUT" "Target image: ghcr.io/goldenwo/universal-memory-server:1.8.1"
assert_contains "T24: hints how to make the pin durable" "$T24_OUT" "UM_VERSION=1.8.1"
assert_contains "T24: UM_VERSION reached the docker invocations" "$(cat "$T24_LOG")" "UM_VERSION=1.8.1"

# Operators type the git tag (v1.8.1); published image tags are bare semver.
T24B_LOG="$T24/docker-v.log"
T24B_EXIT=0
T24B_OUT=$(run_upgrade "$T24/bin" "$T24_SH" "$T24B_LOG" -- --upgrade v1.8.1) || T24B_EXIT=$?
assert_exit_zero "T24: --upgrade v1.8.1 exits 0" "$T24B_EXIT"
assert_contains "T24: strips the leading v from a git-style tag" "$T24B_OUT" "Target image: ghcr.io/goldenwo/universal-memory-server:1.8.1"

# A pinned UM_IMAGE would silently win over the requested version — refuse.
T24C_LOG="$T24/docker-img.log"
T24C_EXIT=0
T24C_OUT=$(run_upgrade "$T24/bin" "$T24_SH" "$T24C_LOG" UM_IMAGE=ghcr.io/other/img:9 -- --upgrade 1.8.1) || T24C_EXIT=$?
assert_exit_nonzero "T24: refuses --upgrade <version> when UM_IMAGE is pinned" "$T24C_EXIT"
assert_contains "T24: explains the UM_IMAGE precedence" "$T24C_OUT" "takes precedence"

# ─── T25: --upgrade with no running container aborts (no rollback target) ────
echo ""
echo "=== T25: --upgrade refuses when nothing is running ==="
T25="$TMPROOT/t25"
mkdir -p "$T25/server"
make_fakebin "$T25/bin" 200
make_fake_docker_upgrade "$T25/bin"
T25_SH=$(make_isolated_server "$T25/server")
T25_LOG="$T25/docker.log"

T25_EXIT=0
T25_OUT=$(run_upgrade "$T25/bin" "$T25_SH" "$T25_LOG" FAKE_NO_CONTAINER=1 -- --upgrade) || T25_EXIT=$?

assert_exit_nonzero "T25: exits non-zero with no running container" "$T25_EXIT"
assert_contains "T25: explains there is no rollback target" "$T25_OUT" "no image to roll back to"
assert_not_contains "T25: pulled nothing" "$(cat "$T25_LOG")" "pull memory-server"

# ─── T29: crash-loop is detected by STATE, not by waiting out the clock ──────
# A clock-only check cannot tell "dead" from "booting slowly", so it has to
# pick one and be wrong half the time. Watching container state lets the
# ceiling stay generous (180s, matching the install path's ARM-Pi rationale)
# while a container docker reports as restarting rolls back immediately.
echo ""
echo "=== T29: --upgrade rolls back immediately on a crash-looping container ==="
T29="$TMPROOT/t29"
mkdir -p "$T29/server"
make_fakebin "$T29/bin" 200
make_fake_docker_upgrade "$T29/bin"
make_fake_curl_unhealthy_until_rollback "$T29/bin"
T29_SH=$(make_isolated_server "$T29/server")
T29_LOG="$T29/docker.log"

T29_EXIT=0
# Poll ceiling left at the REAL default: if state were not consulted, this
# test would hang for 180s instead of failing fast.
T29_OUT=$(env -i PATH="$T29/bin:/usr/bin:/bin" \
  _UM_REPO_ROOT="$REPO_ROOT" HOME="$T29/server" \
  FAKE_DOCKER_LOG="$T29_LOG" FAKE_NEW_RESTARTS=3 \
  MEM0_MCP_PORT=6335 \
  bash "$T29_SH" --upgrade 2>&1) || T29_EXIT=$?

assert_exit_nonzero "T29: exits non-zero on a crash-looping container" "$T29_EXIT"
assert_contains "T29: names the crash-loop" "$T29_OUT" "CRASH-LOOPING"
assert_contains "T29: says it is not waiting out the clock" "$T29_OUT" "Not waiting out the clock"
assert_contains "T29: still rolled back" "$T29_OUT" "ROLLBACK SUCCEEDED"

# ─── T29b: ONE transient death is not a crash-loop ───────────────────────────
# `depends_on` does not wait for readiness, so a server that starts before
# qdrant is accepting connections can die once and come up fine. Rolling that
# back would abort an upgrade that was about to succeed — the false-failure
# this whole state check exists to avoid, just with a different trigger.
echo ""
echo "=== T29b: a single restart is tolerated, not treated as a crash-loop ==="
T29B="$TMPROOT/t29b"
mkdir -p "$T29B/server"
make_fakebin "$T29B/bin" 200
make_fake_docker_upgrade "$T29B/bin"
T29B_SH=$(make_isolated_server "$T29B/server")
T29B_LOG="$T29B/docker.log"

# Model the real timeline: the first two probes find nothing listening (the server
# died once on a not-yet-ready qdrant), and the third succeeds. If the tolerance
# were absent, the restart seen on the second would end the upgrade before that.
cat > "$T29B/bin/curl" <<'FAKE'
#!/usr/bin/env bash
args="$*"
if [[ "$args" == *"/health"* ]]; then
  n_file="$(dirname "$0")/health-calls"
  n=$(cat "$n_file" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$n_file"
  if [ "$n" -le 2 ]; then exit 7; fi
  printf '{"ok":true,"memories":42}'
  exit 0
fi
exit 0
FAKE
chmod +x "$T29B/bin/curl"
# The second is a container that `up -d` left as it was: it had died before, while qdrant was away.
for T29B_CASE in FAKE_NEW_RESTARTS=1 FAKE_RESTART_COUNT=5; do
  rm -f "$T29B/bin/health-calls" "$T29B/bin/docker.restarts"
  T29B_EXIT=0
  T29B_OUT=$(run_upgrade "$T29B/bin" "$T29B_SH" "$T29B_LOG" \
    "$T29B_CASE" _UM_HEALTH_POLL_ATTEMPTS=3 -- --upgrade) || T29B_EXIT=$?
  assert_exit_zero "T29b: $T29B_CASE + healthy ⇒ upgrade succeeds" "$T29B_EXIT"
  assert_contains "T29b: $T29B_CASE: reports completion" "$T29B_OUT" "Upgrade complete"
  assert_not_contains "T29b: $T29B_CASE: no crash-loop verdict" "$T29B_OUT" "CRASH-LOOPING"
  assert_not_contains "T29b: $T29B_CASE: no rollback" "$T29B_OUT" "AUTO-ROLLBACK"
done

# ─── T29c: legacy override filename is called out, never silently ignored ────
echo ""
echo "=== T29c: leftover docker-compose.local.yml warns that it is inert ==="
T29C="$TMPROOT/t29c"
mkdir -p "$T29C/server"
make_fakebin "$T29C/bin" 200
make_fake_docker_upgrade "$T29C/bin"
T29C_SH=$(make_isolated_server "$T29C/server")
printf 'services:\n  memory-server:\n    ports: !override\n      - "127.0.0.1:6399:6335"\n' \
  > "$T29C/server/docker-compose.local.yml"
T29C_LOG="$T29C/docker.log"

T29C_EXIT=0
T29C_OUT=$(run_upgrade "$T29C/bin" "$T29C_SH" "$T29C_LOG" -- --upgrade) || T29C_EXIT=$?
assert_exit_zero "T29c: still runs" "$T29C_EXIT"
assert_contains "T29c: warns the legacy file is inert" "$T29C_OUT" "NO LONGER APPLIED"
assert_contains "T29c: gives the rename command" "$T29C_OUT" "docker-compose.override.yml"
rm -f "$T29C/server/docker-compose.local.yml"

# ─── T29d: a rollback whose compose up failed is checked before it says DOWN ─
# compose up can fail before it touches the container (a daemon error, a port
# conflict), so the old one is still serving. The rollback's compose up then fails
# the same way, and the run told its operator the server was DOWN without asking.
echo ""
echo "=== T29d: compose up fails during the rollback, and the server still answers ==="
T29D="$TMPROOT/t29d"
mkdir -p "$T29D/server"
make_fakebin "$T29D/bin" 200
make_fake_docker_upgrade "$T29D/bin"
T29D_SH=$(make_isolated_server "$T29D/server")
T29D_EXIT=0
T29D_OUT=$(run_upgrade "$T29D/bin" "$T29D_SH" "$T29D/docker.log" FAKE_UP_RC=1 -- --upgrade) || T29D_EXIT=$?
assert_exit_nonzero "T29d: exits non-zero" "$T29D_EXIT"
assert_eq "T29d: both the swap and the rollback tried compose up" "$(grep -c -- ' up -d' "$T29D/docker.log")" "2"
assert_contains "T29d: says the rollback's compose up failed" "$T29D_OUT" "ROLLBACK FAILED — compose up -d failed (exit 1)"
assert_contains "T29d: says the server still answers" "$T29D_OUT" "still answers at http://localhost:6335/health"
assert_not_contains "T29d: does not call the server DOWN" "$T29D_OUT" "DOWN"
assert_not_contains "T29d: does not claim the rollback worked" "$T29D_OUT" "ROLLBACK SUCCEEDED"
assert_contains "T29d: prints the recovery command" "$T29D_OUT" "UM_IMAGE=um-rollback:previous docker compose up -d"

echo ""
echo "=== T29e: compose up fails during the rollback, and nothing answers ==="
T29E="$TMPROOT/t29e"
mkdir -p "$T29E/server"
make_fakebin "$T29E/bin" 200
make_fake_docker_upgrade "$T29E/bin"
cat > "$T29E/bin/curl" <<'FAKE'
#!/usr/bin/env bash
if [[ "$*" == *"/health"* ]]; then echo probe >> "$(dirname "$0")/health-probes"; exit 7; fi
exit 0
FAKE
chmod +x "$T29E/bin/curl"
T29E_SH=$(make_isolated_server "$T29E/server")
T29E_EXIT=0
# A ceiling of 5: a failed compose up starts nothing, so there is nothing to wait
# for, and this outage should not spend its first minutes on a timer.
T29E_OUT=$(run_upgrade "$T29E/bin" "$T29E_SH" "$T29E/docker.log" FAKE_UP_RC=1 _UM_HEALTH_POLL_ATTEMPTS=5 -- --upgrade) || T29E_EXIT=$?
assert_exit_nonzero "T29e: exits non-zero" "$T29E_EXIT"
assert_contains "T29e: says the server is DOWN" "$T29E_OUT" "ROLLBACK FAILED — the server is DOWN"
assert_contains "T29e: warns against an older checkout, which can overwrite memories" "$T29E_OUT" "do not start an older"
assert_eq "T29e: asked the server once before saying so" "$(wc -l < "$T29E/bin/health-probes" 2>/dev/null | tr -d ' ')" "1"
assert_contains "T29e: prints the recovery command" "$T29E_OUT" "UM_IMAGE=um-rollback:previous docker compose up -d"

# ─── T30: health URL comes from compose, not from MEM0_MCP_PORT ──────────────
# A host override can REPLACE the published ports, so a URL derived from
# MEM0_MCP_PORT alone can point at an unbound port — every poll then fails and
# a healthy upgrade gets reported as "the server is DOWN" and rolled back.
echo ""
echo "=== T30: --upgrade resolves the health port from compose ==="
T30="$TMPROOT/t30"
mkdir -p "$T30/server"
make_fakebin "$T30/bin" 200
make_fake_docker_upgrade "$T30/bin"
T30_SH=$(make_isolated_server "$T30/server")
T30_LOG="$T30/docker.log"

T30_EXIT=0
# MEM0_MCP_PORT says 6335; compose reports the container published on 6337.
T30_OUT=$(run_upgrade "$T30/bin" "$T30_SH" "$T30_LOG" FAKE_PORT_OUT=0.0.0.0:6337 -- --upgrade) || T30_EXIT=$?

assert_exit_zero "T30: --upgrade exits 0" "$T30_EXIT"
assert_contains "T30: health URL uses the published port" "$T30_OUT" "http://localhost:6337/health"
assert_not_contains "T30: does not use the .env port" "$T30_OUT" "http://localhost:6335/health"
# A 0.0.0.0 bind is probed over loopback, which is reachable everywhere.
assert_not_contains "T30: never dials 0.0.0.0" "$T30_OUT" "http://0.0.0.0"

# Falls back to MEM0_MCP_PORT when compose cannot answer.
T30B_LOG="$T30/nofallback.log"
T30B_EXIT=0
T30B_OUT=$(run_upgrade "$T30/bin" "$T30_SH" "$T30B_LOG" FAKE_NO_PORT=1 -- --upgrade) || T30B_EXIT=$?
assert_exit_zero "T30: still succeeds when compose cannot report a port" "$T30B_EXIT"
assert_contains "T30: falls back to MEM0_MCP_PORT" "$T30B_OUT" "http://localhost:6335/health"

# ─── T31: a 200 from the port is not proof the new image is serving ──────────
# Anything bound to that port satisfies the poll. On a half-migrated host a
# stale container answers, and a failed swap would report "Upgrade complete".
echo ""
echo "=== T31: --upgrade rejects a healthy port served by the wrong image ==="
T31="$TMPROOT/t31"
mkdir -p "$T31/server"
make_fakebin "$T31/bin" 200
make_fake_docker_upgrade "$T31/bin"
T31_SH=$(make_isolated_server "$T31/server")
T31_LOG="$T31/docker.log"

T31_EXIT=0
# /health answers 200 throughout, but the container serving it is not the
# image we just pre-flighted and swapped in.
T31_OUT=$(run_upgrade "$T31/bin" "$T31_SH" "$T31_LOG" \
  FAKE_RUNNING_ID=sha256:stalecontainer FAKE_TARGET_ID=sha256:newimage -- --upgrade) || T31_EXIT=$?

assert_exit_nonzero "T31: exits non-zero when the wrong image is serving" "$T31_EXIT"
assert_not_contains "T31: does NOT claim success" "$T31_OUT" "Upgrade complete"
assert_contains "T31: says the swap did not take" "$T31_OUT" "the swap did not take"
assert_contains "T31: names the image actually running" "$T31_OUT" "sha256:stalecontainer"
assert_contains "T31: rolled back" "$T31_OUT" "AUTO-ROLLBACK"

# ─── T27: _compose() file selection — override is appended LAST ──────────────
# _compose() is the single point that decides which compose files every docker
# invocation in this script sees. An explicit -f suppresses compose's own
# auto-load of docker-compose.override.yml, so _compose MUST re-add it by hand
# — and LAST, or the host's overrides lose to the base file they exist to
# correct. Asserted through a real run: the fake docker records the argv.
echo ""
echo "=== T27: _compose() appends docker-compose.override.yml last when present ==="
T27="$TMPROOT/t27"
mkdir -p "$T27/server"
make_fakebin "$T27/bin" 200
make_fake_docker_upgrade "$T27/bin"
T27_SH=$(make_isolated_server "$T27/server")

# (a) no override file present ⇒ never referenced
T27A_LOG="$T27/no-override.log"
run_upgrade "$T27/bin" "$T27_SH" "$T27A_LOG" -- --upgrade >/dev/null 2>&1 || true
assert_not_contains "T27: override not referenced when absent" "$(cat "$T27A_LOG")" "docker-compose.override.yml"
assert_contains "T27: base compose file always passed" "$(cat "$T27A_LOG")" "docker-compose.yml"

# (b) override file present ⇒ appended, and LAST
printf 'services:\n  memory-server:\n    ports: !override\n      - "127.0.0.1:6399:6335"\n' \
  > "$T27/server/docker-compose.override.yml"
T27B_LOG="$T27/with-override.log"
run_upgrade "$T27/bin" "$T27_SH" "$T27B_LOG" -- --upgrade >/dev/null 2>&1 || true
T27B_UP=$(grep -- "up -d" "$T27B_LOG" | head -1)
assert_contains "T27: override passed when present" "$T27B_UP" "docker-compose.override.yml"
# Order check: the override's -f must come after the base file's.
T27_BASE_POS=$(awk '{print index($0, "docker-compose.yml")}' <<< "$T27B_UP")
T27_OVR_POS=$(awk '{print index($0, "docker-compose.override.yml")}' <<< "$T27B_UP")
if [ "$T27_OVR_POS" -gt "$T27_BASE_POS" ] && [ "$T27_OVR_POS" -gt 0 ]; then
  pass "T27: override -f appears AFTER the base -f"
else
  fail_test "T27: override -f appears AFTER the base -f" "argv: $T27B_UP"
fi

# (c) build mode ⇒ base, build override, then host override last
T27C_LOG="$T27/build-mode.log"
run_upgrade "$T27/bin" "$T27_SH" "$T27C_LOG" UM_BUILD_LOCAL=1 -- --upgrade >/dev/null 2>&1 || true
T27C_UP=$(grep -- "up -d" "$T27C_LOG" | head -1)
T27C_BUILD_POS=$(awk '{print index($0, "docker-compose.build.yml")}' <<< "$T27C_UP")
T27C_OVR_POS=$(awk '{print index($0, "docker-compose.override.yml")}' <<< "$T27C_UP")
if [ "$T27C_BUILD_POS" -gt 0 ] && [ "$T27C_OVR_POS" -gt "$T27C_BUILD_POS" ]; then
  pass "T27: host override still wins over the build override"
else
  fail_test "T27: host override still wins over the build override" "argv: $T27C_UP"
fi
rm -f "$T27/server/docker-compose.override.yml"

# ─── T28: .env values are normalized the way compose's parser does ───────────
# A quoted MEM0_MCP_PORT used to reach the health URL verbatim
# (http://localhost:"6335"/health), which can never answer — and --upgrade
# reads that as "the server is DOWN" and rolls back a healthy upgrade.
echo ""
echo "=== T28: --verify tolerates quoted / commented / CRLF .env values ==="
T28="$TMPROOT/t28"
mkdir -p "$T28/vault" "$T28/plugins" "$T28/home"
make_fakebin "$T28/bin" 200
T28_SH=$(make_isolated_server "$T28/server")
mkdir -p "$T28/plugins/cache/universal-memory/universal-memory" && cp -r "$PLUGIN_SRC" "$T28/plugins/cache/universal-memory/universal-memory/1.8.1"
{
  printf 'MEM0_MCP_PORT="6335"\r\n'
  printf 'UM_VAULT_DIR=%s   # inline comment\n' "$T28/vault"
  printf "UM_OPENAI_API_KEY='sk-testkey12345'\n"
} > "$T28/server/.env"

T28_EXIT=0
T28_OUT=$(env PATH="$T28/bin:$PATH" \
  _UM_REPO_ROOT="$REPO_ROOT" \
  CLAUDE_PLUGINS_DIR="$T28/plugins" \
  HOME="$T28/home" \
  bash "$T28_SH" --verify 2>&1) || T28_EXIT=$?

assert_exit_zero "T28: --verify exits 0 with quoted/commented/CRLF values" "$T28_EXIT"
# The health line proves the port was unquoted before the URL was built.
assert_contains "T28: port unquoted in health URL" "$T28_OUT" "http://localhost:6335/health"
assert_not_contains "T28: no quote leaked into the URL" "$T28_OUT" 'localhost:"6335"'
# The vault check proves the inline comment was stripped from the path.
assert_contains "T28: inline comment stripped from vault path" "$T28_OUT" "vault-dir"
assert_not_contains "T28: vault path has no comment residue" "$T28_OUT" "# inline comment"

# T28b: a quoted value WITH an inline comment. The loader's quoted branch used to
# need the value to end in a quote, so `"6335" # host port` kept its quotes.
echo ""
echo "=== T28b: --verify tolerates a quoted value with an inline comment ==="
T28B="$TMPROOT/t28b"
mkdir -p "$T28B/vault" "$T28B/plugins" "$T28B/home"
make_fakebin "$T28B/bin" 200
T28B_SH=$(make_isolated_server "$T28B/server")
mkdir -p "$T28B/plugins/cache/universal-memory/universal-memory" && cp -r "$PLUGIN_SRC" "$T28B/plugins/cache/universal-memory/universal-memory/1.8.1"
{
  printf 'MEM0_MCP_PORT="6335" # host port\n'
  printf 'UM_VAULT_DIR= "%s"\n' "$T28B/vault"
  printf "UM_OPENAI_API_KEY='sk-testkey12345' # key\n"
} > "$T28B/server/.env"

T28B_EXIT=0
T28B_OUT=$(env PATH="$T28B/bin:$PATH" \
  _UM_REPO_ROOT="$REPO_ROOT" \
  CLAUDE_PLUGINS_DIR="$T28B/plugins" \
  HOME="$T28B/home" \
  bash "$T28B_SH" --verify 2>&1) || T28B_EXIT=$?

assert_exit_zero "T28b: --verify exits 0 with a quoted, commented value" "$T28B_EXIT"
assert_contains "T28b: port unquoted in health URL" "$T28B_OUT" "http://localhost:6335/health"
assert_not_contains "T28b: no quote leaked into the URL" "$T28B_OUT" 'localhost:"6335"'
# The vault line is ` "<path>"`: compose trims the space and unquotes it.
assert_contains "T28b: quoted vault path after a space found" "$T28B_OUT" "vault-dir"
assert_not_contains "T28b: no quote leaked into the vault path" "$T28B_OUT" " \"$T28B/vault"

# T28c: an unquoted value after leading whitespace. Compose trims it
# (`MEM0_MCP_PORT= 6335` publishes 6335), so the loader must too.
echo ""
echo "=== T28c: --verify tolerates leading whitespace before an unquoted value ==="
T28C="$TMPROOT/t28c"
mkdir -p "$T28C/vault" "$T28C/plugins" "$T28C/home"
make_fakebin "$T28C/bin" 200
T28C_SH=$(make_isolated_server "$T28C/server")
mkdir -p "$T28C/plugins/cache/universal-memory/universal-memory" && cp -r "$PLUGIN_SRC" "$T28C/plugins/cache/universal-memory/universal-memory/1.8.1"
{
  printf 'MEM0_MCP_PORT= 6335\n'
  printf 'UM_VAULT_DIR=\t%s\n' "$T28C/vault"
  printf "UM_OPENAI_API_KEY=sk-testkey12345\n"
} > "$T28C/server/.env"

T28C_EXIT=0
T28C_OUT=$(env PATH="$T28C/bin:$PATH" \
  _UM_REPO_ROOT="$REPO_ROOT" \
  CLAUDE_PLUGINS_DIR="$T28C/plugins" \
  HOME="$T28C/home" \
  bash "$T28C_SH" --verify 2>&1) || T28C_EXIT=$?

assert_exit_zero "T28c: --verify exits 0 with leading whitespace" "$T28C_EXIT"
assert_contains "T28c: port trimmed in health URL" "$T28C_OUT" "http://localhost:6335/health"
assert_contains "T28c: vault path trimmed" "$T28C_OUT" "vault-dir"

# T28d: a value ending in '=' keeps it. The loader split lines with
# `IFS='=' read k v`, which drops one trailing '=' from the value — a base64
# value, or this vault path, lost its last character (#400).
echo ""
echo "=== T28d: --verify keeps a trailing '=' in a value ==="
T28D="$TMPROOT/t28d"
mkdir -p "$T28D/vault=" "$T28D/plugins" "$T28D/home"
make_fakebin "$T28D/bin" 200
T28D_SH=$(make_isolated_server "$T28D/server")
mkdir -p "$T28D/plugins/cache/universal-memory/universal-memory" && cp -r "$PLUGIN_SRC" "$T28D/plugins/cache/universal-memory/universal-memory/1.8.1"
{
  printf 'MEM0_MCP_PORT=6335\n'
  printf 'UM_VAULT_DIR=%s\n' "$T28D/vault="
  printf "UM_OPENAI_API_KEY=sk-testkey12345\n"
} > "$T28D/server/.env"

T28D_EXIT=0
T28D_OUT=$(env PATH="$T28D/bin:$PATH" \
  _UM_REPO_ROOT="$REPO_ROOT" \
  CLAUDE_PLUGINS_DIR="$T28D/plugins" \
  HOME="$T28D/home" \
  bash "$T28D_SH" --verify 2>&1) || T28D_EXIT=$?

assert_exit_zero "T28d: --verify exits 0 with a value ending in '='" "$T28D_EXIT"
assert_contains "T28d: the vault path keeps its trailing '='" "$T28D_OUT" "$T28D/vault="

# ─── T32: --upgrade refreshes the um CLI after a healthy server upgrade ──────
# The CLI is a copy of the repo's scripts with no self-update path, so it stays
# at whatever version was installed until someone re-runs the installer. That
# is how a host ran a current server with a CLI a full release behind, making
# that release's capture-freshness cron uninstallable.
echo ""
echo "=== T32: --upgrade refreshes the um CLI ==="
T32="$TMPROOT/t32"
mkdir -p "$T32/server" "$T32/home/.local/share/um/cli" "$T32/repo/installer"
make_fakebin "$T32/bin" 200
make_fake_docker_upgrade "$T32/bin"
T32_SH=$(make_isolated_server "$T32/server")
# Fake source tree whose install-cli.sh records how it was invoked.
cat > "$T32/repo/installer/install-cli.sh" <<'FAKE'
#!/usr/bin/env bash
printf 'CLI-INSTALLER-RAN args=%s\n' "$*" >> "$UM_CLI_INSTALL_LOG"
echo "um installed"
exit 0
FAKE
chmod +x "$T32/repo/installer/install-cli.sh"
T32_LOG="$T32/docker.log"
T32_CLI_LOG="$T32/cli-installer.log"

T32_EXIT=0
T32_OUT=$(env -i PATH="$T32/bin:/usr/bin:/bin" \
  _UM_REPO_ROOT="$T32/repo" HOME="$T32/home" \
  FAKE_DOCKER_LOG="$T32_LOG" UM_CLI_INSTALL_LOG="$T32_CLI_LOG" \
  _UM_HEALTH_POLL_ATTEMPTS=1 MEM0_MCP_PORT=6335 \
  bash "$T32_SH" --upgrade 2>&1) || T32_EXIT=$?

assert_exit_zero "T32: upgrade exits 0" "$T32_EXIT"
assert_contains "T32: announces the CLI refresh" "$T32_OUT" "Refreshing the um CLI"
assert_file_exists "T32: CLI installer was invoked" "$T32_CLI_LOG"
# --no-path is load-bearing: install-cli.sh rewrites the whole shell rc marker
# block from the CURRENT environment — so a refresh without it would rewrite the
# operator's profile from whatever environment the upgrade ran in.
assert_contains "T32: refresh passes --no-path (never touches shell profiles)" \
  "$(cat "$T32_CLI_LOG" 2>/dev/null)" "--no-path"
assert_contains "T32: refresh is non-interactive" \
  "$(cat "$T32_CLI_LOG" 2>/dev/null)" "--yes"
assert_contains "T32: states the three-surface update order" "$T32_OUT" "Update order: server first"

# ─── T32b: CLI not installed on this host ⇒ refresh is skipped silently ──────
echo ""
echo "=== T32b: no CLI installed ⇒ no refresh attempted ==="
T32B="$TMPROOT/t32b"
mkdir -p "$T32B/server" "$T32B/home" "$T32B/repo/installer"
make_fakebin "$T32B/bin" 200
make_fake_docker_upgrade "$T32B/bin"
T32B_SH=$(make_isolated_server "$T32B/server")
cp "$T32/repo/installer/install-cli.sh" "$T32B/repo/installer/install-cli.sh"
T32B_CLI_LOG="$T32B/cli-installer.log"

T32B_EXIT=0
T32B_OUT=$(env -i PATH="$T32B/bin:/usr/bin:/bin" \
  _UM_REPO_ROOT="$T32B/repo" HOME="$T32B/home" \
  FAKE_DOCKER_LOG="$T32B/docker.log" UM_CLI_INSTALL_LOG="$T32B_CLI_LOG" \
  _UM_HEALTH_POLL_ATTEMPTS=1 MEM0_MCP_PORT=6335 \
  bash "$T32B_SH" --upgrade 2>&1) || T32B_EXIT=$?

assert_exit_zero "T32b: upgrade still exits 0" "$T32B_EXIT"
assert_not_contains "T32b: no refresh announced" "$T32B_OUT" "Refreshing the um CLI"
if [ -f "$T32B_CLI_LOG" ]; then
  fail_test "T32b: CLI installer not invoked when CLI absent" "installer ran anyway"
else
  pass "T32b: CLI installer not invoked when CLI absent"
fi

# ─── T32c: a failing/missing CLI refresh never fails the server upgrade ──────
# The server upgrade has already succeeded and been health-verified by this
# point. A stale CLI is a real problem, but turning it into a failed exit code
# would invite an operator to roll back a perfectly good server.
echo ""
echo "=== T32c: CLI refresh failure does not fail or roll back the upgrade ==="
T32C="$TMPROOT/t32c"
mkdir -p "$T32C/server" "$T32C/home/.local/share/um/cli" "$T32C/repo/installer"
make_fakebin "$T32C/bin" 200
make_fake_docker_upgrade "$T32C/bin"
T32C_SH=$(make_isolated_server "$T32C/server")
cat > "$T32C/repo/installer/install-cli.sh" <<'FAKE'
#!/usr/bin/env bash
echo "install-cli: python3 not found" >&2
exit 1
FAKE
chmod +x "$T32C/repo/installer/install-cli.sh"
T32C_LOG="$T32C/docker.log"

T32C_EXIT=0
T32C_OUT=$(env -i PATH="$T32C/bin:/usr/bin:/bin" \
  _UM_REPO_ROOT="$T32C/repo" HOME="$T32C/home" \
  FAKE_DOCKER_LOG="$T32C_LOG" \
  _UM_HEALTH_POLL_ATTEMPTS=1 MEM0_MCP_PORT=6335 \
  bash "$T32C_SH" --upgrade 2>&1) || T32C_EXIT=$?

assert_exit_zero "T32c: failing CLI refresh still exits 0" "$T32C_EXIT"
assert_contains "T32c: reports the refresh failure" "$T32C_OUT" "CLI refresh FAILED"
assert_contains "T32c: gives the manual command" "$T32C_OUT" "install-cli.sh --no-path"
assert_contains "T32c: server upgrade still reported complete" "$T32C_OUT" "Upgrade complete"
assert_not_contains "T32c: no rollback triggered" "$T32C_OUT" "AUTO-ROLLBACK"

# ─── T32d: installer missing entirely (tarball / partial tree) ───────────────
echo ""
echo "=== T32d: CLI installed but installer absent ⇒ actionable warning ==="
T32D="$TMPROOT/t32d"
mkdir -p "$T32D/server" "$T32D/home/.local/share/um/cli" "$T32D/repo"
make_fakebin "$T32D/bin" 200
make_fake_docker_upgrade "$T32D/bin"
T32D_SH=$(make_isolated_server "$T32D/server")

T32D_EXIT=0
T32D_OUT=$(env -i PATH="$T32D/bin:/usr/bin:/bin" \
  _UM_REPO_ROOT="$T32D/repo" HOME="$T32D/home" \
  FAKE_DOCKER_LOG="$T32D/docker.log" \
  _UM_HEALTH_POLL_ATTEMPTS=1 MEM0_MCP_PORT=6335 \
  bash "$T32D_SH" --upgrade 2>&1) || T32D_EXIT=$?

assert_exit_zero "T32d: still exits 0 on a partial tree" "$T32D_EXIT"
assert_contains "T32d: names the missing installer" "$T32D_OUT" "install-cli.sh is missing"
assert_contains "T32d: warns the CLI is now older" "$T32D_OUT" "OLDER than your server"

# ─── T33: --verify reports all three versions and flags skew ────────────────
echo ""
echo "=== T33: --verify reports server / CLI / plugin versions ==="
T33="$TMPROOT/t33"
mkdir -p "$T33/vault" "$T33/plugins" "$T33/home/.local/.claude-plugin" "$T33/repo/plugins/claude-code"
make_fakebin "$T33/bin" 200
T33_SH=$(make_isolated_server "$T33/server")
mkdir -p "$T33/plugins/cache/universal-memory/universal-memory" && cp -r "$PLUGIN_SRC" "$T33/plugins/cache/universal-memory/universal-memory/1.8.1"
# The fake repo carries the REAL plugin tree (hooks and all) so the other
# verify checks behave normally and any exit code is attributable to versions.
cp -r "$PLUGIN_SRC" "$T33/repo/plugins/claude-code/universal-memory"
# Installed CLI marker: a full release behind the source tree — the exact skew
# that hid for a release cycle.
printf '{"name":"universal-memory","version":"1.6.0"}\n' > "$T33/home/.local/.claude-plugin/plugin.json"
printf '{"name":"universal-memory","version":"1.8.1"}\n' > "$T33/repo/plugins/claude-code/universal-memory/.claude-plugin/plugin.json"
# Installed plugin: NEWER than the server we will report (1.7.0).
printf '{"name":"universal-memory","version":"1.8.1"}\n' > "$T33/plugins/cache/universal-memory/universal-memory/1.8.1/.claude-plugin/plugin.json"
# Fake docker that reports a running server carrying an OCI version label.
cat > "$T33/bin/docker" <<'FAKE'
#!/usr/bin/env bash
args="$*"
if [[ "$args" == *"compose version"* ]]; then echo "Docker Compose version v2.27.0"; exit 0; fi
if [[ "$args" == info* ]] || [[ "$args" == *" info"* ]]; then echo "{}"; exit 0; fi
if [[ "$args" == *"ps -q"* ]]; then echo "c0ffee1234ab"; exit 0; fi
if [[ "$args" == *"org.opencontainers.image.version"* ]]; then echo "${FAKE_SERVER_VER:-1.7.0}"; exit 0; fi
if [[ "$args" == *"ps"* ]]; then echo "NAME            STATUS"; echo "memory-server   Up 2 hours"; exit 0; fi
exit 0
FAKE
chmod +x "$T33/bin/docker"

T33_EXIT=0
T33_OUT=$(env PATH="$T33/bin:$PATH" \
  _UM_REPO_ROOT="$T33/repo" \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T33/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  CLAUDE_PLUGINS_DIR="$T33/plugins" \
  HOME="$T33/home" \
  bash "$T33_SH" --verify 2>&1) || T33_EXIT=$?

# Both skews here are ADVISORY. A stale CLI or a newer plugin is worth saying
# out loud, but failing an otherwise-healthy server verify over it would train
# operators to ignore the exit code. Only the hard floor (T33c) fails.
assert_exit_zero "T33: advisory skew does NOT fail verify" "$T33_EXIT"
assert_contains "T33: reports server version"      "$T33_OUT" "version-server"
assert_contains "T33: server version value"        "$T33_OUT" "1.7.0"
assert_contains "T33: reports CLI version"         "$T33_OUT" "version-cli"
assert_contains "T33: CLI version value"           "$T33_OUT" "1.6.0"
assert_contains "T33: reports plugin version"      "$T33_OUT" "version-plugin"
assert_contains "T33: reports source tree version" "$T33_OUT" "version-source-tree"
# Skew A: installed plugin (1.8.1) newer than server (1.7.0).
assert_contains "T33: flags plugin-newer-than-server skew" "$T33_OUT" "is NEWER than server"
# Skew B: CLI (1.6.0) behind the source tree (1.8.1) — the release-cycle gap.
assert_contains "T33: flags CLI-behind-source skew" "$T33_OUT" "BEHIND this source tree"
assert_contains "T33: gives the CLI refresh command" "$T33_OUT" "install-cli.sh --no-path"

# ─── T33b: matched versions produce no skew warnings ────────────────────────
echo ""
echo "=== T33b: no skew warnings when all three match ==="
T33B="$TMPROOT/t33b"
mkdir -p "$T33B/vault" "$T33B/plugins" "$T33B/home/.local/.claude-plugin" "$T33B/repo/plugins/claude-code"
cp -r "$T33/bin" "$T33B/bin"
T33B_SH=$(make_isolated_server "$T33B/server")
mkdir -p "$T33B/plugins/cache/universal-memory/universal-memory" && cp -r "$PLUGIN_SRC" "$T33B/plugins/cache/universal-memory/universal-memory/1.8.1"
cp -r "$PLUGIN_SRC" "$T33B/repo/plugins/claude-code/universal-memory"
printf '{"name":"universal-memory","version":"1.8.1"}\n' > "$T33B/home/.local/.claude-plugin/plugin.json"
printf '{"name":"universal-memory","version":"1.8.1"}\n' > "$T33B/repo/plugins/claude-code/universal-memory/.claude-plugin/plugin.json"
printf '{"name":"universal-memory","version":"1.8.1"}\n' > "$T33B/plugins/cache/universal-memory/universal-memory/1.8.1/.claude-plugin/plugin.json"

T33B_EXIT=0
T33B_OUT=$(env PATH="$T33B/bin:$PATH" \
  _UM_REPO_ROOT="$T33B/repo" \
  FAKE_SERVER_VER=1.8.1 \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T33B/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  CLAUDE_PLUGINS_DIR="$T33B/plugins" \
  HOME="$T33B/home" \
  bash "$T33B_SH" --verify 2>&1) || T33B_EXIT=$?

assert_exit_zero "T33b: --verify passes with matched versions" "$T33B_EXIT"
assert_not_contains "T33b: no skew warning" "$T33B_OUT" "version-skew"
assert_contains "T33b: all checks still pass" "$T33B_OUT" "All checks passed"

# ─── T33c: a server below the capture-contract floor FAILS verify ───────────
# Unlike the advisory skews, the plugin genuinely cannot capture against a
# pre-1.7 server — every capture 404s. That is worth a non-zero exit.
echo ""
echo "=== T33c: server below the 1.7.0 capture floor fails verify ==="
T33C="$TMPROOT/t33c"
mkdir -p "$T33C/vault" "$T33C/plugins" "$T33C/home/.local/.claude-plugin" "$T33C/repo/plugins/claude-code"
cp -r "$T33/bin" "$T33C/bin"
T33C_SH=$(make_isolated_server "$T33C/server")
mkdir -p "$T33C/plugins/cache/universal-memory/universal-memory" && cp -r "$PLUGIN_SRC" "$T33C/plugins/cache/universal-memory/universal-memory/1.8.1"
cp -r "$PLUGIN_SRC" "$T33C/repo/plugins/claude-code/universal-memory"
printf '{"name":"universal-memory","version":"1.8.1"}\n' > "$T33C/plugins/cache/universal-memory/universal-memory/1.8.1/.claude-plugin/plugin.json"
printf '{"name":"universal-memory","version":"1.8.1"}\n' > "$T33C/repo/plugins/claude-code/universal-memory/.claude-plugin/plugin.json"

T33C_EXIT=0
T33C_OUT=$(env PATH="$T33C/bin:$PATH" \
  _UM_REPO_ROOT="$T33C/repo" \
  FAKE_SERVER_VER=1.6.0 \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T33C/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  CLAUDE_PLUGINS_DIR="$T33C/plugins" \
  HOME="$T33C/home" \
  bash "$T33C_SH" --verify 2>&1) || T33C_EXIT=$?

assert_exit_nonzero "T33c: --verify fails below the capture floor" "$T33C_EXIT"
assert_contains "T33c: names the floor" "$T33C_OUT" "version-floor"
assert_contains "T33c: explains the consequence" "$T33C_OUT" "cannot capture against it"

# ─── T26: drift gate — --upgrade's fallback image ref tracks the compose file ─
# --upgrade resolves the target image from `docker compose config`, but falls
# back to a hardcoded mirror of docker-compose.yml's memory-server `image:`
# line when compose can't answer. If that line is ever edited (new registry,
# renamed image) the mirror silently goes stale and the fallback would
# pre-flight — and name in its error messages — an image nobody deploys.
echo ""
echo "=== T26: --upgrade fallback image ref matches docker-compose.yml ==="
# Every service on the server's image (the Ollama relay runs it too) names the same ref.
T26_COMPOSE_REF=$(grep -E '^\s+image:\s+\$\{UM_IMAGE' "$SCRIPT_DIR/docker-compose.yml" | sed 's/^[[:space:]]*image:[[:space:]]*//' | sort -u)
T26_INSTALL_REF=$(grep -oE '\$\{UM_IMAGE:-ghcr\.io[^}]*\}[^"]*' "$INSTALL_SH" | head -1)
if [ -n "$T26_COMPOSE_REF" ] && [ "$T26_INSTALL_REF" = "$T26_COMPOSE_REF" ]; then
  pass "T26: install.sh fallback ref matches docker-compose.yml image line"
else
  fail_test "T26: install.sh fallback ref matches docker-compose.yml image line" \
    "compose='$T26_COMPOSE_REF' install.sh='$T26_INSTALL_REF'"
fi

# ─── T34: --verify resolves the remapped host port from compose (#184) ──────
# A compose host override can remap the published port away from
# MEM0_MCP_PORT (the seam docs recommend e.g. 127.0.0.1:6337:6335). Before
# this fix, --verify probed MEM0_MCP_PORT raw (via _um_port()) and never
# consulted compose, so a remapped-but-healthy server was reported down —
# server-health AND hook-smoke both false-negative, since hook-smoke shares
# the same resolved port. Nothing is bound on 6335 here; only the
# compose-reported 6337 answers, recreating the remap incident exactly.
echo ""
echo "=== T34: --verify resolves the remapped host port from compose ==="
T34="$TMPROOT/t34"
mkdir -p "$T34/vault" "$T34/plugins" "$T34/home"
touch "$T34/home/.bashrc"
make_fakebin "$T34/bin" 200
make_fake_docker_portmap "$T34/bin"
make_fake_curl_portcheck "$T34/bin" 6337
T34_SH=$(make_isolated_server "$T34/server")
mkdir -p "$T34/plugins/cache/universal-memory/universal-memory" && cp -r "$PLUGIN_SRC" "$T34/plugins/cache/universal-memory/universal-memory/1.8.1"

T34_EXIT=0
T34_OUT=$(env PATH="$T34/bin:$PATH" \
  _UM_REPO_ROOT="$REPO_ROOT" \
  MEM0_MCP_PORT=6335 \
  FAKE_PORT_OUT=0.0.0.0:6337 \
  UM_VAULT_DIR="$T34/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  CLAUDE_PLUGINS_DIR="$T34/plugins" \
  HOME="$T34/home" \
  bash "$T34_SH" --verify 2>&1) || T34_EXIT=$?

assert_exit_zero "T34: --verify exits 0 against the remapped port" "$T34_EXIT"
assert_contains "T34: server-health probes the compose-reported port" "$T34_OUT" "http://localhost:6337/health"
assert_not_contains "T34: server-health does not probe the .env port" "$T34_OUT" "http://localhost:6335/health"
assert_contains "T34: hook-smoke passes too (shares the resolved port)" "$T34_OUT" "posted a smoke turn"
assert_contains "T34: all checks passed" "$T34_OUT" "All checks passed"

# ─── T35: --verify falls back to MEM0_MCP_PORT when compose can't answer ────
# Two distinct "can't answer" shapes, both of which must fall back:
#   T35  — the compose call itself fails outright (plugin absent / not
#          runnable), modeled here as a non-zero exit.
#   T35b — compose runs fine but reports nothing (service defined, not
#          currently up): success exit, empty stdout.
echo ""
echo "=== T35: --verify falls back to MEM0_MCP_PORT when compose exits non-zero ==="
T35="$TMPROOT/t35"
mkdir -p "$T35/vault" "$T35/plugins" "$T35/home"
touch "$T35/home/.bashrc"
make_fakebin "$T35/bin" 200
make_fake_docker_portmap "$T35/bin"
make_fake_curl_portcheck "$T35/bin" 6335
T35_SH=$(make_isolated_server "$T35/server")
mkdir -p "$T35/plugins/cache/universal-memory/universal-memory" && cp -r "$PLUGIN_SRC" "$T35/plugins/cache/universal-memory/universal-memory/1.8.1"

T35_EXIT=0
T35_OUT=$(env PATH="$T35/bin:$PATH" \
  _UM_REPO_ROOT="$REPO_ROOT" \
  MEM0_MCP_PORT=6335 \
  FAKE_NO_PORT=1 \
  UM_VAULT_DIR="$T35/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  CLAUDE_PLUGINS_DIR="$T35/plugins" \
  HOME="$T35/home" \
  bash "$T35_SH" --verify 2>&1) || T35_EXIT=$?

assert_exit_zero "T35: --verify exits 0 via the MEM0_MCP_PORT fallback" "$T35_EXIT"
assert_contains "T35: server-health falls back to the .env port" "$T35_OUT" "http://localhost:6335/health"
assert_contains "T35: all checks passed" "$T35_OUT" "All checks passed"

echo ""
echo "=== T35b: --verify falls back to MEM0_MCP_PORT when compose reports nothing ==="
T35B_EXIT=0
T35B_OUT=$(env PATH="$T35/bin:$PATH" \
  _UM_REPO_ROOT="$REPO_ROOT" \
  MEM0_MCP_PORT=6335 \
  FAKE_PORT_OUT="" \
  UM_VAULT_DIR="$T35/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  CLAUDE_PLUGINS_DIR="$T35/plugins" \
  HOME="$T35/home" \
  bash "$T35_SH" --verify 2>&1) || T35B_EXIT=$?

assert_exit_zero "T35b: --verify exits 0 when compose reports empty" "$T35B_EXIT"
assert_contains "T35b: server-health falls back to the .env port" "$T35B_OUT" "http://localhost:6335/health"

# ─── T36: --verify keeps the pre-existing default-port behavior unchanged ───
# No compose port-mapping support at all (make_fakebin's stock docker fake,
# same shape every other pre-#184 --verify test already used) — this is the
# ordinary case of an install with no host-port override. Paired with the
# strict port-checking curl fake (rather than make_fakebin's port-agnostic
# one) so this genuinely pins the resolved port at 6335, not merely that
# "verify passed".
echo ""
echo "=== T36: --verify keeps resolving the plain default port when compose is silent ==="
T36="$TMPROOT/t36"
mkdir -p "$T36/vault" "$T36/plugins" "$T36/home"
touch "$T36/home/.bashrc"
make_fakebin "$T36/bin" 200
make_fake_curl_portcheck "$T36/bin" 6335
T36_SH=$(make_isolated_server "$T36/server")
mkdir -p "$T36/plugins/cache/universal-memory/universal-memory" && cp -r "$PLUGIN_SRC" "$T36/plugins/cache/universal-memory/universal-memory/1.8.1"

T36_EXIT=0
T36_OUT=$(env PATH="$T36/bin:$PATH" \
  _UM_REPO_ROOT="$REPO_ROOT" \
  MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T36/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  CLAUDE_PLUGINS_DIR="$T36/plugins" \
  HOME="$T36/home" \
  bash "$T36_SH" --verify 2>&1) || T36_EXIT=$?

assert_exit_zero "T36: --verify still exits 0 on the default port" "$T36_EXIT"
assert_contains "T36: server-health still probes the default port" "$T36_OUT" "http://localhost:6335/health"
assert_contains "T36: all checks passed" "$T36_OUT" "All checks passed"


# ─── TQ (#320): a non-loopback UM_QDRANT_PORT is warned about, never silent ───
# Qdrant in this stack runs with no API key of its own; the server's bearer
# auth does not protect the store underneath. The compose default is loopback-
# only, but the override is a bare host:port string with no validation, and
# dropping the host prefix (a bare port, or 0.0.0.0) publishes an
# unauthenticated read+write path on every interface. The installer warns at
# the moment the value is used (fresh install, --verify, --upgrade); it never
# fails, because an operator may publish behind a firewall on purpose.
echo ""
echo "=== TQ1: fresh install with UM_QDRANT_PORT=0.0.0.0:6336 warns, exits 0 ==="
TQ1="$TMPROOT/tq1"
mkdir -p "$TQ1/vault" "$TQ1/plugins" "$TQ1/home"
touch "$TQ1/home/.bashrc"
make_fakebin "$TQ1/bin" 200
TQ1_SH=$(make_isolated_server "$TQ1/server")
TQ1_EXIT=0
TQ1_OUT=$(run_install "$TQ1/bin" "$TQ1_SH" \
  UM_NONINTERACTIVE=1 \
  OPENAI_API_KEY=sk-testkey12345 \
  MEM0_USER_ID=testuser \
  MEM0_MCP_PORT=6335 \
  UM_QDRANT_PORT=0.0.0.0:6336 \
  UM_VAULT_DIR="$TQ1/vault" \
  UM_OPENAI_API_KEY=sk-testkey12345 \
  UM_SUMMARY_ENABLED=true \
  UM_TEMPORAL_DECAY=false \
  CLAUDE_PLUGINS_DIR="$TQ1/plugins" \
  UM_SKIP_KEY_VALIDATION=1 \
  SHELL=/bin/bash \
  HOME="$TQ1/home") || TQ1_EXIT=$?
assert_exit_zero "TQ1: install still exits 0 (warn, never fail)" "$TQ1_EXIT"
assert_contains "TQ1: names the value and the exposure" "$TQ1_OUT" "UM_QDRANT_PORT=0.0.0.0:6336 publishes Qdrant on every interface"
assert_contains "TQ1: says the bearer token does not cover the store" "$TQ1_OUT" "bearer token does NOT protect the store"
assert_contains "TQ1: shows the loopback shape to use" "$TQ1_OUT" "127.0.0.1:"

echo ""
echo "=== TQ2: fresh install with a bare port UM_QDRANT_PORT=6336 warns too ==="
TQ2="$TMPROOT/tq2"
mkdir -p "$TQ2/vault" "$TQ2/plugins" "$TQ2/home"
touch "$TQ2/home/.bashrc"
make_fakebin "$TQ2/bin" 200
TQ2_SH=$(make_isolated_server "$TQ2/server")
TQ2_OUT=$(run_install "$TQ2/bin" "$TQ2_SH" \
  UM_NONINTERACTIVE=1 OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 \
  UM_QDRANT_PORT=6336 UM_VAULT_DIR="$TQ2/vault" UM_OPENAI_API_KEY=sk-testkey12345 \
  UM_SUMMARY_ENABLED=true UM_TEMPORAL_DECAY=false CLAUDE_PLUGINS_DIR="$TQ2/plugins" \
  UM_SKIP_KEY_VALIDATION=1 SHELL=/bin/bash HOME="$TQ2/home") || true
assert_contains "TQ2: a bare port is every-interface in docker" "$TQ2_OUT" "UM_QDRANT_PORT=6336 publishes Qdrant on every interface"

echo ""
echo "=== TQ3: fresh install with UM_QDRANT_PORT=127.0.0.1:6336 is silent ==="
TQ3="$TMPROOT/tq3"
mkdir -p "$TQ3/vault" "$TQ3/plugins" "$TQ3/home"
touch "$TQ3/home/.bashrc"
make_fakebin "$TQ3/bin" 200
TQ3_SH=$(make_isolated_server "$TQ3/server")
TQ3_OUT=$(run_install "$TQ3/bin" "$TQ3_SH" \
  UM_NONINTERACTIVE=1 OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 \
  UM_QDRANT_PORT=127.0.0.1:6336 UM_VAULT_DIR="$TQ3/vault" UM_OPENAI_API_KEY=sk-testkey12345 \
  UM_SUMMARY_ENABLED=true UM_TEMPORAL_DECAY=false CLAUDE_PLUGINS_DIR="$TQ3/plugins" \
  UM_SKIP_KEY_VALIDATION=1 SHELL=/bin/bash HOME="$TQ3/home") || true
if [[ "$TQ3_OUT" == *"publishes Qdrant"* ]]; then
  fail_test "TQ3: loopback publish must not warn" "$TQ3_OUT"
else
  pass "TQ3: loopback publish is silent"
fi

echo ""
echo "=== TQ4: --verify reads the value from server/.env (bare port) and warns ==="
TQ4="$TMPROOT/tq4"
mkdir -p "$TQ4/vault" "$TQ4/plugins" "$TQ4/home"
touch "$TQ4/home/.bashrc"
make_fakebin "$TQ4/bin" 200
TQ4_SH=$(make_isolated_server "$TQ4/server")
mkdir -p "$TQ4/plugins/cache/universal-memory/universal-memory" && cp -r "$PLUGIN_SRC" "$TQ4/plugins/cache/universal-memory/universal-memory/1.8.1"
printf 'UM_QDRANT_PORT=6336\n' > "$TQ4/server/.env"
TQ4_EXIT=0
TQ4_OUT=$(env PATH="$TQ4/bin:$PATH" _UM_REPO_ROOT="$REPO_ROOT" MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$TQ4/vault" UM_OPENAI_API_KEY=sk-testkey12345 CLAUDE_PLUGINS_DIR="$TQ4/plugins" \
  HOME="$TQ4/home" bash "$TQ4_SH" --verify 2>&1) || TQ4_EXIT=$?
assert_exit_zero "TQ4: --verify still exits 0 (advisory)" "$TQ4_EXIT"
assert_contains "TQ4: --verify carries a qdrant-publish advisory" "$TQ4_OUT" "qdrant-publish"
assert_contains "TQ4: names the value" "$TQ4_OUT" "UM_QDRANT_PORT=6336 publishes Qdrant on every interface"

echo ""
echo "=== TQ5: --verify with a quoted IPv6 loopback in .env is silent ==="
TQ5="$TMPROOT/tq5"
mkdir -p "$TQ5/vault" "$TQ5/plugins" "$TQ5/home"
touch "$TQ5/home/.bashrc"
make_fakebin "$TQ5/bin" 200
TQ5_SH=$(make_isolated_server "$TQ5/server")
mkdir -p "$TQ5/plugins/cache/universal-memory/universal-memory" && cp -r "$PLUGIN_SRC" "$TQ5/plugins/cache/universal-memory/universal-memory/1.8.1"
printf 'UM_QDRANT_PORT="[::1]:6333"\n' > "$TQ5/server/.env"
TQ5_OUT=$(env PATH="$TQ5/bin:$PATH" _UM_REPO_ROOT="$REPO_ROOT" MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$TQ5/vault" UM_OPENAI_API_KEY=sk-testkey12345 CLAUDE_PLUGINS_DIR="$TQ5/plugins" \
  HOME="$TQ5/home" bash "$TQ5_SH" --verify 2>&1) || true
if [[ "$TQ5_OUT" == *"qdrant-publish"* ]]; then
  fail_test "TQ5: IPv6 loopback must not warn" "$TQ5_OUT"
else
  pass "TQ5: IPv6 loopback is silent"
fi

# TQ6: a duplicated key. Compose takes the LAST line, so a loopback line followed
# by 0.0.0.0 publishes Qdrant on every interface; the warning must see the same.
echo ""
echo "=== TQ6: --verify with a duplicated UM_QDRANT_PORT reads the last line, as compose does ==="
TQ6="$TMPROOT/tq6"
mkdir -p "$TQ6/vault" "$TQ6/plugins" "$TQ6/home"
touch "$TQ6/home/.bashrc"
make_fakebin "$TQ6/bin" 200
TQ6_SH=$(make_isolated_server "$TQ6/server")
mkdir -p "$TQ6/plugins/cache/universal-memory/universal-memory" && cp -r "$PLUGIN_SRC" "$TQ6/plugins/cache/universal-memory/universal-memory/1.8.1"
printf 'UM_QDRANT_PORT=127.0.0.1:6336\nUM_QDRANT_PORT=0.0.0.0:6336\n' > "$TQ6/server/.env"
TQ6_EXIT=0
TQ6_OUT=$(env PATH="$TQ6/bin:$PATH" _UM_REPO_ROOT="$REPO_ROOT" MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$TQ6/vault" UM_OPENAI_API_KEY=sk-testkey12345 CLAUDE_PLUGINS_DIR="$TQ6/plugins" \
  HOME="$TQ6/home" bash "$TQ6_SH" --verify 2>&1) || TQ6_EXIT=$?
assert_exit_zero "TQ6: --verify still exits 0 (advisory)" "$TQ6_EXIT"
assert_contains "TQ6: warns on the last line's value" "$TQ6_OUT" "UM_QDRANT_PORT=0.0.0.0:6336 publishes Qdrant on every interface"

# TQ7: key syntax compose accepts — `export KEY=`, an indented key, `KEY = v`. An
# `export`-prefixed non-loopback publish must still warn, and no line compose
# accepts may be reported as a malformed .env line.
echo ""
echo "=== TQ7: --verify reads export-prefixed, indented and spaced keys, as compose does ==="
TQ7="$TMPROOT/tq7"
mkdir -p "$TQ7/vault" "$TQ7/plugins" "$TQ7/home"
touch "$TQ7/home/.bashrc"
make_fakebin "$TQ7/bin" 200
TQ7_SH=$(make_isolated_server "$TQ7/server")
mkdir -p "$TQ7/plugins/cache/universal-memory/universal-memory" && cp -r "$PLUGIN_SRC" "$TQ7/plugins/cache/universal-memory/universal-memory/1.8.1"
{
  printf 'export UM_QDRANT_PORT=0.0.0.0:6336\n'
  printf '  MEM0_MCP_PORT = 6337\n'
  printf 'export UM_VAULT_DIR=%s\n' "$TQ7/vault"
} > "$TQ7/server/.env"
TQ7_EXIT=0
TQ7_OUT=$(env PATH="$TQ7/bin:$PATH" _UM_REPO_ROOT="$REPO_ROOT" \
  UM_OPENAI_API_KEY=sk-testkey12345 CLAUDE_PLUGINS_DIR="$TQ7/plugins" \
  HOME="$TQ7/home" bash "$TQ7_SH" --verify 2>&1) || TQ7_EXIT=$?
assert_exit_zero "TQ7: --verify exits 0" "$TQ7_EXIT"
assert_contains "TQ7: an export-prefixed publish warns" "$TQ7_OUT" "UM_QDRANT_PORT=0.0.0.0:6336 publishes Qdrant on every interface"
assert_contains "TQ7: an indented, spaced port is read" "$TQ7_OUT" "http://localhost:6337/health"
assert_not_contains "TQ7: no compose-valid line is called malformed" "$TQ7_OUT" "Skipping malformed .env line"

# ─── TVC: --verify finds a marketplace-installed plugin ──────────────────────
# The README installs the plugin with `claude plugin install`, which puts it in
# ~/.claude/plugins/cache/universal-memory/universal-memory/<version>/. --verify
# looked only at the legacy copy (~/.claude/plugins/universal-memory), so after
# following the README it reported "plugin-registered ❌ … Re-run install.sh"
# and "version-plugin not installed". Found by the 2026-10-14 clean-room install.
echo ""
echo "=== TVC: --verify reads the marketplace plugin cache ==="
T="$TMPROOT/tvc"
mkdir -p "$T/vault" "$T/home"; touch "$T/home/.bashrc"
make_fakebin "$T/bin" 200; make_isolated_server "$T/server" >/dev/null
for v in 1.9.0 1.27.0 1.26.1; do
  mkdir -p "$T/plugins/cache/universal-memory/universal-memory/$v/.claude-plugin"
  printf '{"name":"universal-memory","version":"%s"}\n' "$v" > "$T/plugins/cache/universal-memory/universal-memory/$v/.claude-plugin/plugin.json"
done
TVC_OUT=$(env PATH="$T/bin:$PATH" _UM_REPO_ROOT="$REPO_ROOT" MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T/vault" UM_OPENAI_API_KEY=sk-testkey12345 CLAUDE_PLUGINS_DIR="$T/plugins" \
  HOME="$T/home" bash "$T/server/install.sh" --verify 2>&1) || true
assert_contains "TVC: plugin-registered passes on the cache" "$(echo "$TVC_OUT" | grep plugin-registered)" "✅"
assert_contains "TVC: the newest cached version is reported" "$(echo "$TVC_OUT" | grep version-plugin)" "1.27.0"
assert_not_contains "TVC: no dead docs/ pointer" "$TVC_OUT" "docs/claude-code-plugin.md"
# ─── TCU: a fresh Linux install pins the container user to the host user ─────
# The container runs as `node` (uid 1000) unless UM_CONTAINER_USER is set, and
# the vault is created by the host user. For any other uid (Ubuntu cloud images
# reserve 1000 for `ubuntu`, so a second user is 1001), turning writes on fails
# every capture with EACCES on /vault. Found by the 2026-10-14 clean-room
# install. Fake `id`/`uname` fix the identity so the test reads the same on any
# runner.
_make_identity() {
  local dest="$1" uid="$2" gid="$3" os="${4:-Linux}"
  cat > "$dest/id" <<FAKE
#!/usr/bin/env bash
case "\$1" in -u) echo $uid ;; -g) echo $gid ;; -un) echo alex ;; *) echo "uid=$uid gid=$gid" ;; esac
FAKE
  printf '#!/usr/bin/env bash\necho %s\n' "$os" > "$dest/uname"
  chmod +x "$dest/id" "$dest/uname"
}
_tcu_install() {
  local t="$1"
  run_install "$t/bin" "$t/server/install.sh" \
    UM_NONINTERACTIVE=1 OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 \
    UM_VAULT_DIR="$t/vault" UM_OPENAI_API_KEY=sk-testkey12345 UM_SUMMARY_ENABLED=true \
    UM_TEMPORAL_DECAY=false CLAUDE_PLUGINS_DIR="$t/plugins" UM_SKIP_KEY_VALIDATION=1 \
    SHELL=/bin/bash HOME="$t/home"
}
echo ""
echo "=== TCU: container user pinned on fresh Linux installs ==="
for case in "tcu1:1001:1001:Linux:fresh:1001:1001" "tcu2:1000:1000:Linux:fresh:" \
            "tcu3:501:20:Darwin:fresh:" "tcu4:1001:1001:Linux:rerun:" \
            "tcu5:1001:1001:Linux:rerun-pinned:1001:1001"; do
  IFS=: read -r name uid gid os kind want_u want_g <<< "$case"
  T="$TMPROOT/$name"
  mkdir -p "$T/vault" "$T/plugins" "$T/home"; touch "$T/home/.bashrc"
  make_fakebin "$T/bin" 200; _make_identity "$T/bin" "$uid" "$gid" "$os"
  make_isolated_server "$T/server" >/dev/null
  [ "$kind" = rerun ] && printf 'MEM0_USER_ID=testuser\n' > "$T/server/.env"
  # A re-run of a pinned install keeps its pin (the .env writer drops unset keys).
  [ "$kind" = rerun-pinned ] && printf 'MEM0_USER_ID=testuser\nUM_CONTAINER_USER=1001:1001\n' > "$T/server/.env"
  TCU_OUT=$(_tcu_install "$T") || true
  TCU_LINE=$(grep -E '^UM_CONTAINER_USER=' "$T/server/.env" 2>/dev/null || true)
  if [ -n "$want_u" ]; then
    assert_eq "TCU $name ($os uid $uid, $kind): pinned to the host user" "$TCU_LINE" "UM_CONTAINER_USER=$want_u:$want_g"
  else
    assert_eq "TCU $name ($os uid $uid, $kind): left unset" "$TCU_LINE" ""
  fi
done

# ─── TNS: the namespace prompt has a default ─────────────────────────────────
# Interactive installs asked for "Memory namespace / user ID" with no default
# and looped on Enter ("Required. Please enter a value."), so a first-time
# reader had to invent an answer. --yes already used `default`; Enter now does.
echo ""
echo "=== TNS: interactive namespace prompt accepts Enter ==="
T="$TMPROOT/tns"
mkdir -p "$T/vault" "$T/plugins" "$T/home"; touch "$T/home/.bashrc"
make_fakebin "$T/bin" 200; make_isolated_server "$T/server" >/dev/null
TNS_OUT=$(printf '\n%.0s' $(seq 1 40) | env PATH="$T/bin:$PATH" _UM_REPO_ROOT="$REPO_ROOT" \
  OPENAI_API_KEY=sk-testkey12345 UM_OPENAI_API_KEY=sk-testkey12345 UM_VAULT_DIR="$T/vault" \
  CLAUDE_PLUGINS_DIR="$T/plugins" UM_SKIP_KEY_VALIDATION=1 SHELL=/bin/bash HOME="$T/home" \
  bash "$T/server/install.sh" 2>&1) || true
assert_not_contains "TNS: no required-value loop" "$TNS_OUT" "Required. Please enter a value."
assert_eq "TNS: Enter picks the default namespace" "$(grep -E '^MEM0_USER_ID=' "$T/server/.env" 2>/dev/null)" "MEM0_USER_ID=default"

# ─── TCAP: a re-run keeps the capture switches already in .env ───────────────
# The .env writer emits UM_MOUNT_MODE=${UM_MOUNT_MODE:-ro} and
# UM_MCP_WRITE_ENABLED=${UM_MCP_WRITE_ENABLED:-false}, so re-running the
# installer without those exported silently turned a capture-on install back
# off. Control: a fresh install with neither exported still writes ro/false.
echo ""
echo "=== TCAP: re-run keeps capture on; fresh default stays off ==="
for case in "tcap1:rerun:rw:true" "tcap2:fresh:ro:false"; do
  IFS=: read -r name kind want_m want_w <<< "$case"
  T="$TMPROOT/$name"
  mkdir -p "$T/vault" "$T/plugins" "$T/home"; touch "$T/home/.bashrc"
  make_fakebin "$T/bin" 200; make_isolated_server "$T/server" >/dev/null
  [ "$kind" = rerun ] && printf 'MEM0_USER_ID=testuser\nUM_MOUNT_MODE=rw\nUM_MCP_WRITE_ENABLED=true\n' > "$T/server/.env"
  run_install "$T/bin" "$T/server/install.sh" \
    UM_NONINTERACTIVE=1 OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 \
    UM_VAULT_DIR="$T/vault" UM_OPENAI_API_KEY=sk-testkey12345 UM_SUMMARY_ENABLED=true \
    UM_TEMPORAL_DECAY=false CLAUDE_PLUGINS_DIR="$T/plugins" UM_SKIP_KEY_VALIDATION=1 \
    SHELL=/bin/bash HOME="$T/home" >/dev/null || true
  assert_eq "TCAP $name ($kind): UM_MOUNT_MODE" "$(grep -E '^UM_MOUNT_MODE=' "$T/server/.env" | tail -1)" "UM_MOUNT_MODE=$want_m"
  assert_eq "TCAP $name ($kind): UM_MCP_WRITE_ENABLED" "$(grep -E '^UM_MCP_WRITE_ENABLED=' "$T/server/.env" | tail -1)" "UM_MCP_WRITE_ENABLED=$want_w"
done
# ...but an exported pair beats .env: installer/install.sh exports one on a
# re-run when the user asks (the README agent fix for a 403 is a re-run with
# UM_MCP_WRITE_ENABLED=true), and a merge that let .env win would leave it off.
for case in "tcap3:ro:false:rw:true" "tcap4:rw:true:ro:false"; do
  IFS=: read -r name env_m env_w want_m want_w <<< "$case"
  T="$TMPROOT/$name"
  mkdir -p "$T/vault" "$T/plugins" "$T/home"; touch "$T/home/.bashrc"
  make_fakebin "$T/bin" 200; make_isolated_server "$T/server" >/dev/null
  printf 'MEM0_USER_ID=testuser\nUM_MOUNT_MODE=%s\nUM_MCP_WRITE_ENABLED=%s\n' "$env_m" "$env_w" > "$T/server/.env"
  run_install "$T/bin" "$T/server/install.sh" \
    UM_NONINTERACTIVE=1 OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 \
    UM_VAULT_DIR="$T/vault" UM_OPENAI_API_KEY=sk-testkey12345 UM_SUMMARY_ENABLED=true \
    UM_TEMPORAL_DECAY=false CLAUDE_PLUGINS_DIR="$T/plugins" UM_SKIP_KEY_VALIDATION=1 \
    UM_MOUNT_MODE="$want_m" UM_MCP_WRITE_ENABLED="$want_w" \
    SHELL=/bin/bash HOME="$T/home" >/dev/null || true
  assert_eq "TCAP $name (export beats .env): UM_MOUNT_MODE" "$(grep -E '^UM_MOUNT_MODE=' "$T/server/.env" | tail -1)" "UM_MOUNT_MODE=$want_m"
  assert_eq "TCAP $name (export beats .env): UM_MCP_WRITE_ENABLED" "$(grep -E '^UM_MCP_WRITE_ENABLED=' "$T/server/.env" | tail -1)" "UM_MCP_WRITE_ENABLED=$want_w"
done
# TCAP5: the kept switches and container user are read the way compose reads them:
# a quoted value or an inline comment (both fine under compose) must not abort the
# re-run's validation or leak into the rewritten .env.
T="$TMPROOT/tcap5"
mkdir -p "$T/vault" "$T/plugins" "$T/home"; touch "$T/home/.bashrc"
make_fakebin "$T/bin" 200; make_isolated_server "$T/server" >/dev/null
printf 'MEM0_USER_ID=testuser\nUM_MOUNT_MODE=rw # capture on\nUM_MCP_WRITE_ENABLED="true"\nUM_CONTAINER_USER="1001:1001"\n' > "$T/server/.env"
run_install "$T/bin" "$T/server/install.sh" \
  UM_NONINTERACTIVE=1 OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T/vault" UM_OPENAI_API_KEY=sk-testkey12345 UM_SUMMARY_ENABLED=true \
  UM_TEMPORAL_DECAY=false CLAUDE_PLUGINS_DIR="$T/plugins" UM_SKIP_KEY_VALIDATION=1 \
  SHELL=/bin/bash HOME="$T/home" >/dev/null || true
assert_eq "TCAP tcap5 (quoted/commented): UM_MOUNT_MODE" "$(grep -E '^UM_MOUNT_MODE=' "$T/server/.env" | tail -1)" "UM_MOUNT_MODE=rw"
assert_eq "TCAP tcap5 (quoted/commented): UM_MCP_WRITE_ENABLED" "$(grep -E '^UM_MCP_WRITE_ENABLED=' "$T/server/.env" | tail -1)" "UM_MCP_WRITE_ENABLED=true"
assert_eq "TCAP tcap5 (quoted/commented): UM_CONTAINER_USER" "$(grep -E '^UM_CONTAINER_USER=' "$T/server/.env" | tail -1)" "UM_CONTAINER_USER=1001:1001"
# TCAP6: the same, written with key syntax compose accepts (indented, export, spaced).
T="$TMPROOT/tcap6"
mkdir -p "$T/vault" "$T/plugins" "$T/home"; touch "$T/home/.bashrc"
make_fakebin "$T/bin" 200; make_isolated_server "$T/server" >/dev/null
printf 'MEM0_USER_ID=testuser\n  UM_MOUNT_MODE=rw\nexport UM_MCP_WRITE_ENABLED=true\nUM_CONTAINER_USER = 1001:1001\n' > "$T/server/.env"
run_install "$T/bin" "$T/server/install.sh" \
  UM_NONINTERACTIVE=1 OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T/vault" UM_OPENAI_API_KEY=sk-testkey12345 UM_SUMMARY_ENABLED=true \
  UM_TEMPORAL_DECAY=false CLAUDE_PLUGINS_DIR="$T/plugins" UM_SKIP_KEY_VALIDATION=1 \
  SHELL=/bin/bash HOME="$T/home" >/dev/null || true
assert_eq "TCAP tcap6 (key syntax): UM_MOUNT_MODE" "$(grep -E '^UM_MOUNT_MODE=' "$T/server/.env" | tail -1)" "UM_MOUNT_MODE=rw"
assert_eq "TCAP tcap6 (key syntax): UM_MCP_WRITE_ENABLED" "$(grep -E '^UM_MCP_WRITE_ENABLED=' "$T/server/.env" | tail -1)" "UM_MCP_WRITE_ENABLED=true"
assert_eq "TCAP tcap6 (key syntax): UM_CONTAINER_USER" "$(grep -E '^UM_CONTAINER_USER=' "$T/server/.env" | tail -1)" "UM_CONTAINER_USER=1001:1001"
# ─── TTXT: a first-time interactive install asks only what a reader can answer ─
# The 2026-10-14 clean-room install was asked "Enable session-summary pipeline
# (true/false)", "Enable temporal decay weighting (true/false)" and a second
# hidden "OpenAI API key for UM hooks", was told plugins install via
# `install.sh --plugin-cc` (a copy Claude Code never loads), saw a
# "New in v1.1" banner on v1.27.0, and was told to restart Claude Code for a
# plugin nothing had installed. The defaults stay and env overrides still work.
echo ""
echo "=== TTXT: interactive install prompts and messages ==="
T="$TMPROOT/ttxt"
mkdir -p "$T/vault" "$T/plugins" "$T/home"; touch "$T/home/.bashrc"
make_fakebin "$T/bin" 200; make_isolated_server "$T/server" >/dev/null
TTXT_OUT=$(printf '\n%.0s' $(seq 1 40) | env PATH="$T/bin:$PATH" _UM_REPO_ROOT="$REPO_ROOT" \
  OPENAI_API_KEY=sk-testkey12345 UM_VAULT_DIR="$T/vault" CLAUDE_PLUGINS_DIR="$T/plugins" \
  UM_SKIP_KEY_VALIDATION=1 SHELL=/bin/bash HOME="$T/home" bash "$T/server/install.sh" 2>&1) || true
for gone in "session-summary pipeline" "temporal decay weighting" "for UM hooks" "New in v1.1" "--plugin-cc"; do
  assert_not_contains "TTXT: no '$gone'" "$TTXT_OUT" "$gone"
done
assert_contains "TTXT: names the marketplace install" "$TTXT_OUT" "claude plugin marketplace add goldenwo/universal-memory"
assert_contains "TTXT: next step is /um-setup" "$TTXT_OUT" "/um-setup"
assert_eq "TTXT: summary pipeline default kept" "$(grep -E '^UM_SUMMARY_ENABLED=' "$T/server/.env")" "UM_SUMMARY_ENABLED=true"
assert_eq "TTXT: temporal decay default kept" "$(grep -E '^UM_TEMPORAL_DECAY=' "$T/server/.env")" "UM_TEMPORAL_DECAY=false"
# ─── TVL: a copy under ~/.claude/plugins alone is not an installed plugin ────
# Claude Code loads plugins only from its marketplace; the old installer's copy
# at ~/.claude/plugins/universal-memory is never read (`claude plugin list` says
# "No plugins installed"), so --verify must not report it as registered.
echo ""
echo "=== TVL: --verify fails a legacy-only plugin copy ==="
T="$TMPROOT/tvl"
mkdir -p "$T/vault" "$T/home" "$T/plugins"; touch "$T/home/.bashrc"
make_fakebin "$T/bin" 200; make_isolated_server "$T/server" >/dev/null
cp -r "$PLUGIN_SRC" "$T/plugins/universal-memory"
TVL_OUT=$(env PATH="$T/bin:$PATH" _UM_REPO_ROOT="$REPO_ROOT" MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T/vault" UM_OPENAI_API_KEY=sk-testkey12345 CLAUDE_PLUGINS_DIR="$T/plugins" \
  HOME="$T/home" bash "$T/server/install.sh" --verify 2>&1) || true
assert_contains "TVL: plugin-registered fails" "$(echo "$TVL_OUT" | grep plugin-registered)" "❌"
assert_contains "TVL: says the old copy is not loaded" "$(echo "$TVL_OUT" | grep plugin-registered)" "does not load"
# ─── THD: the installer creates the history dir before the stack starts ──────
# compose mounts ${UM_HISTORY_DIR:-./data/mem0-history} at /var/lib/mem0. A host
# path Docker creates is root-owned, so the server (node or the host user) could
# not write it and would fall back to /tmp. The fake docker records whether the
# dir already existed when `compose up` ran.
echo ""
echo "=== THD: data/mem0-history exists before compose up ==="
T="$TMPROOT/thd"
mkdir -p "$T/vault" "$T/plugins" "$T/home"; touch "$T/home/.bashrc"
make_fakebin "$T/bin" 200; make_isolated_server "$T/server" >/dev/null
cat > "$T/bin/docker" <<FAKE
#!/usr/bin/env bash
args="\$*"
if [[ "\$args" == *"compose version"* ]]; then echo "Docker Compose version v2.27.0"; exit 0; fi
if [[ "\$args" == *" up "* || "\$args" == *" up" ]]; then [ -d "$T/server/data/mem0-history" ] && echo yes > "$T/up-saw-dir" || echo no > "$T/up-saw-dir"; fi
exit 0
FAKE
chmod +x "$T/bin/docker"
run_install "$T/bin" "$T/server/install.sh" \
  UM_NONINTERACTIVE=1 OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T/vault" UM_OPENAI_API_KEY=sk-testkey12345 UM_SUMMARY_ENABLED=true \
  UM_TEMPORAL_DECAY=false CLAUDE_PLUGINS_DIR="$T/plugins" UM_SKIP_KEY_VALIDATION=1 \
  SHELL=/bin/bash HOME="$T/home" >/dev/null || true
assert_eq "THD: compose up ran with the history dir already there" "$(cat "$T/up-saw-dir" 2>/dev/null)" "yes"

# ─── TPI: no "install the plugin" advice when the wizard installs it next ────
# installer/install.sh sets UM_INSTALLING_PLUGIN_CC=1 when its next delegate is
# install-plugin-cc.sh. The 2026-10-14 clean room #2 printed the two
# `claude plugin` commands (twice) seconds before the wizard ran them itself.
echo ""
echo "=== TPI: plugin advice only when nothing else installs the plugin ==="
for case in "tpi1:1" "tpi2:"; do
  IFS=: read -r name flag <<< "$case"
  T="$TMPROOT/$name"
  mkdir -p "$T/vault" "$T/plugins" "$T/home"; touch "$T/home/.bashrc"
  make_fakebin "$T/bin" 200; make_isolated_server "$T/server" >/dev/null
  TPI_OUT=$(run_install "$T/bin" "$T/server/install.sh" \
    UM_NONINTERACTIVE=1 OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 \
    UM_VAULT_DIR="$T/vault" UM_OPENAI_API_KEY=sk-testkey12345 CLAUDE_PLUGINS_DIR="$T/plugins" \
    UM_SKIP_KEY_VALIDATION=1 SHELL=/bin/bash HOME="$T/home" ${flag:+UM_INSTALLING_PLUGIN_CC=1}) || true
  if [ -n "$flag" ]; then
    assert_not_contains "TPI $name: no marketplace commands when the wizard installs the plugin" "$TPI_OUT" "claude plugin marketplace add"
    assert_contains "TPI $name: still points at /um-setup" "$TPI_OUT" "/um-setup"
  else
    assert_contains "TPI $name: names the marketplace commands otherwise" "$TPI_OUT" "claude plugin marketplace add goldenwo/universal-memory"
  fi
done

# ─── TCE: the target image checks the configuration before it starts (#400) ──
# A malformed checked knob refuses boot (#399), and the install path used to find
# out only by polling /health for 180 s, with no reason printed. The installer
# now runs the image's own boot checks (bin/check-env.mjs, through compose so it
# sees the server's exact environment) before `up -d`: a refusal stops the
# install with the FATAL line and the running server untouched.
#
# make_fake_docker_envcheck <dest_dir>: records every invocation to
# $FAKE_DOCKER_LOG and answers
#   FAKE_ENVCHECK_RC    the check's exit: 0 accepted, 1 refused (prints a FATAL
#                       line), 3 the image has no bin/check-env.mjs, other: docker
#                       itself failed
#   FAKE_RESTART_COUNT  RestartCount of the memory-server container at first
#   FAKE_NEW_RESTARTS   how much it rises from one look to the next
#   FAKE_RUN_STDIN      file the check appends its stdin to (compose run reads it)
#   FAKE_UP_STDIN       file `up -d`, and every docker call after it, appends its
#                       stdin to (compose reads it when it has a question)
#   FAKE_OLD_QDRANT     1: an older qdrant runs, and the images of the new one are missing
#   FAKE_PULL_RC        exit code of `compose pull`
#   FAKE_CONVERT_RC     exit code of the new qdrant's container, which converts the store
#   FAKE_CONVERT_SAYS   its last line
make_fake_docker_envcheck() {
  local dest="$1"
  mkdir -p "$dest"
  cat > "$dest/docker" <<'FAKE'
#!/usr/bin/env bash
args="$*"
[ -n "${FAKE_DOCKER_LOG:-}" ] && printf 'ARGS=%s\n' "$args" >> "$FAKE_DOCKER_LOG"
if [ -n "${FAKE_UP_STDIN:-}" ] && { [[ "$args" == *" up -d"* ]] || [ -e "$FAKE_UP_STDIN" ]; }; then
  cat >> "$FAKE_UP_STDIN"
fi
case "$args" in
  *"compose version"*) echo "Docker Compose version v2.27.0"; exit 0 ;;
  info|*" info"*)      echo "{}"; exit 0 ;;
esac
if [[ "$args" == compose*" run "*"memory-server"* ]]; then
  if [ -n "${FAKE_RUN_STDIN:-}" ]; then cat >> "$FAKE_RUN_STDIN"; fi
  case "${FAKE_ENVCHECK_RC:-0}" in
    0) echo "[check-env] ok: the server accepts this environment" ;;
    1) echo '[check-env] FATAL: UM_RATE_LIMIT_BURST must be a whole number >= 1 (default 10), got "10.5"' >&2 ;;
    3) ;;
    # Compose's own exit 1, before the check ran: not a refusal.
    pullfail) echo "Error response from daemon: manifest unknown" >&2; exit 1 ;;
    *) echo "Error response from daemon: no such network" >&2 ;;
  esac
  exit "${FAKE_ENVCHECK_RC:-0}"
fi
if [ "${FAKE_OLD_QDRANT:-0}" = "1" ]; then
  case "$args" in
    *" config") printf '  %s:\n    image: %s\n' qdrant qdrant/qdrant:v1.19.2 qdrant-converter qdrant/qdrant:v1.17.1; exit 0 ;;
    "image inspect "*) exit 1 ;;
    *" pull "*) exit "${FAKE_PULL_RC:-0}" ;;
    *".Config.Image"*) echo "False true qdrant/qdrant:v1.17.1 [./entrypoint.sh]"; exit 0 ;;
    *"ps -aq qdrant") echo "c0ffee1234ab"; exit 0 ;;
    *" run "*" //qdrant-converter true") echo "[qdrant-start] ${FAKE_CONVERT_SAYS:-Converted.}"; exit "${FAKE_CONVERT_RC:-0}" ;;
  esac
fi
if [[ "$args" == *"ps -q"* ]]; then echo "c0ffee1234ab"; exit 0; fi
if [[ "$args" == *".RestartCount"* ]]; then
    _n=$(cat "$0.restarts" 2>/dev/null || echo "${FAKE_RESTART_COUNT:-0}")
    echo "$((_n + ${FAKE_NEW_RESTARTS:-0}))" > "$0.restarts"; echo "$_n"
    exit 0
fi
if [[ "$args" == *" logs "* ]]; then
  echo 'memory-server-1  | [mem0-mcp] FATAL: Qdrant unreachable after 30 attempts: connect ECONNREFUSED'
  exit 0
fi
if [[ "$args" == *"ps"* ]]; then echo "NAME            STATUS"; echo "memory-server   Up 2 hours"; exit 0; fi
exit 0
FAKE
  chmod +x "$dest/docker"
}

# _ce_setup <dir>: a fresh install tree with make_fakebin's fakes and the docker above.
_ce_setup() {
  mkdir -p "$1/vault" "$1/plugins" "$1/home"; touch "$1/home/.bashrc"
  make_fakebin "$1/bin" 200; make_fake_docker_envcheck "$1/bin"
  make_isolated_server "$1/server" >/dev/null
}
# _ce_install <dir> [VAR=value ...]: a non-interactive install from <dir>.
_ce_install() {
  local t="$1"; shift
  run_install "$t/bin" "$t/server/install.sh" \
    UM_NONINTERACTIVE=1 OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 \
    UM_VAULT_DIR="$t/vault" UM_OPENAI_API_KEY=sk-testkey12345 UM_SUMMARY_ENABLED=true \
    UM_TEMPORAL_DECAY=false CLAUDE_PLUGINS_DIR="$t/plugins" UM_SKIP_KEY_VALIDATION=1 \
    SHELL=/bin/bash HOME="$t/home" FAKE_DOCKER_LOG="$t/docker.log" "$@"
}
# _ce_line <log> <pattern>: line number of the first log line containing <pattern>, or 0.
_ce_line() { local n; n=$(grep -nF -- "$2" "$1" 2>/dev/null | head -1 | cut -d: -f1); echo "${n:-0}"; }

echo ""
echo "=== TCE1: the image refuses the configuration ⇒ not started, reason shown ==="
T="$TMPROOT/tce1"; _ce_setup "$T"
TCE1_EXIT=0
TCE1_OUT=$(_ce_install "$T" FAKE_ENVCHECK_RC=1) || TCE1_EXIT=$?
assert_exit_nonzero "TCE1: install exits non-zero" "$TCE1_EXIT"
assert_contains "TCE1: the image's FATAL line is shown" "$TCE1_OUT" 'FATAL: UM_RATE_LIMIT_BURST must be'
assert_contains "TCE1: says the server was not started" "$TCE1_OUT" "NOT started"
assert_eq "TCE1: compose up never ran" "$(_ce_line "$T/docker.log" " up -d")" "0"

echo ""
echo "=== TCE2: the image accepts it ⇒ the check runs, then the stack starts ==="
T="$TMPROOT/tce2"; _ce_setup "$T"
TCE2_EXIT=0
TCE2_OUT=$(_ce_install "$T") || TCE2_EXIT=$?
assert_exit_zero "TCE2: install exits 0" "$TCE2_EXIT"
TCE2_RUN=$(_ce_line "$T/docker.log" "run --rm --no-deps -T --entrypoint sh memory-server")
TCE2_UP=$(_ce_line "$T/docker.log" " up -d")
if [ "$TCE2_RUN" -gt 0 ] && [ "$TCE2_UP" -gt "$TCE2_RUN" ]; then
  pass "TCE2: the check runs in the service's container, before compose up"
else
  fail_test "TCE2: the check runs in the service's container, before compose up" "check@$TCE2_RUN up@$TCE2_UP; log: $(cat "$T/docker.log")"
fi

echo ""
echo "=== TCE3: an image without the check, or docker failing to run it ⇒ install goes on ==="
for case in "3:predates the config check" "125:Could not run the config check" \
            "pullfail:Could not run the config check"; do
  rc="${case%%:*}"; want="${case#*:}"
  T="$TMPROOT/tce3-$rc"; _ce_setup "$T"
  TCE3_EXIT=0
  TCE3_OUT=$(_ce_install "$T" FAKE_ENVCHECK_RC="$rc") || TCE3_EXIT=$?
  assert_exit_zero "TCE3 rc=$rc: install exits 0" "$TCE3_EXIT"
  assert_contains "TCE3 rc=$rc: says so" "$TCE3_OUT" "$want"
  if [ "$(_ce_line "$T/docker.log" " up -d")" -gt 0 ]; then pass "TCE3 rc=$rc: the stack starts"; else fail_test "TCE3 rc=$rc: the stack starts" "no up -d"; fi
done

echo ""
echo "=== TCE3b: a new qdrant: fetch its images, stop the old one, convert, start ==="
T="$TMPROOT/tce3b"; _ce_setup "$T"
TCE3B_EXIT=0
TCE3B_OUT=$(_ce_install "$T" FAKE_OLD_QDRANT=1) || TCE3B_EXIT=$?
assert_exit_zero "TCE3b: install exits 0" "$TCE3B_EXIT"
assert_contains "TCE3b: says that it converted" "$TCE3B_OUT" "[qdrant] Converted."
assert_eq "TCE3b: in this order" \
  "$(grep -oE 'pull qdrant(-converter)?$|qdrant -n //qdrant-start.sh$|stop qdrant$|//qdrant-converter true$|^ARGS=rm c0ffee1234ab$|up -d' "$T/docker.log" | paste -sd, -)" \
  "pull qdrant,pull qdrant-converter,qdrant -n //qdrant-start.sh,stop qdrant,//qdrant-converter true,ARGS=rm c0ffee1234ab,up -d"
T="$TMPROOT/tce3b-pull"; _ce_setup "$T"
TCE3B_EXIT=0
TCE3B_OUT=$(_ce_install "$T" FAKE_OLD_QDRANT=1 FAKE_PULL_RC=1) || TCE3B_EXIT=$?
assert_exit_nonzero "TCE3b: a failed download exits non-zero" "$TCE3B_EXIT"
assert_contains "TCE3b: a failed download names the image" "$TCE3B_OUT" "Could not fetch qdrant/qdrant:v1.19.2"
assert_eq "TCE3b: a failed download stops nothing" "$(_ce_line "$T/docker.log" " stop qdrant")" "0"
T="$TMPROOT/tce3b-fail"; _ce_setup "$T"
TCE3B_EXIT=0
TCE3B_OUT=$(_ce_install "$T" FAKE_OLD_QDRANT=1 FAKE_CONVERT_RC=1 \
  FAKE_CONVERT_SAYS="The conversion failed; the lines above say why. The memory store was not changed.") || TCE3B_EXIT=$?
assert_exit_nonzero "TCE3b: a failed conversion exits non-zero" "$TCE3B_EXIT"
assert_contains "TCE3b: a failed conversion starts the old qdrant again" "$(cat "$T/docker.log")" "ARGS=start c0ffee1234ab"
assert_eq "TCE3b: a failed conversion starts nothing new" "$(_ce_line "$T/docker.log" " up -d")" "0"

# The install path's health poll used the clock alone: a crash-looping server
# cost 180 s and ended with no reason. It now shares --upgrade's poll, which
# watches RestartCount, and prints the server's last log lines on failure.
echo ""
echo "=== TCE4: a crash-looping server is reported at once, with its logs ==="
T="$TMPROOT/tce4"; _ce_setup "$T"
cat > "$T/bin/curl" <<'FAKE'
#!/usr/bin/env bash
[[ "$*" == *"/health"* ]] && exit 7
exit 0
FAKE
chmod +x "$T/bin/curl"
TCE4_EXIT=0
TCE4_START=$(date +%s)
TCE4_OUT=$(_ce_install "$T" FAKE_NEW_RESTARTS=3 _UM_HEALTH_POLL_ATTEMPTS=5) || TCE4_EXIT=$?
TCE4_SECS=$(( $(date +%s) - TCE4_START ))
assert_exit_nonzero "TCE4: install exits non-zero" "$TCE4_EXIT"
assert_contains "TCE4: names the crash loop" "$TCE4_OUT" "CRASH-LOOPING"
assert_contains "TCE4: shows the server's log" "$TCE4_OUT" "Qdrant unreachable after 30 attempts"
assert_eq "TCE4: asks for every container's log, qdrant's included" "$(grep -cE 'logs --tail 50$' "$T/docker.log")" "1"
if [ "$TCE4_SECS" -lt 30 ]; then pass "TCE4: does not wait out the clock"; else fail_test "TCE4: does not wait out the clock" "took ${TCE4_SECS}s"; fi

echo ""
echo "=== TCE5: --upgrade: the new image refuses the configuration ⇒ nothing swapped ==="
TCE5="$TMPROOT/tce5"
mkdir -p "$TCE5/server"
make_fakebin "$TCE5/bin" 200
make_fake_docker_upgrade "$TCE5/bin"
TCE5_SH=$(make_isolated_server "$TCE5/server")
TCE5_EXIT=0
TCE5_OUT=$(run_upgrade "$TCE5/bin" "$TCE5_SH" "$TCE5/docker.log" FAKE_ENVCHECK_RC=1 -- --upgrade) || TCE5_EXIT=$?
assert_exit_nonzero "TCE5: --upgrade exits non-zero" "$TCE5_EXIT"
assert_contains "TCE5: the image's FATAL line is shown" "$TCE5_OUT" 'FATAL: UM_RATE_LIMIT_BURST must be'
assert_contains "TCE5: says nothing was swapped" "$TCE5_OUT" "NOTHING WAS SWAPPED"
assert_eq "TCE5: compose up never ran" "$(_ce_line "$TCE5/docker.log" " up -d")" "0"

echo ""
echo "=== TCE6: --upgrade checks the configuration after the pull, before the swap ==="
TCE6="$TMPROOT/tce6"
mkdir -p "$TCE6/server"
make_fakebin "$TCE6/bin" 200
make_fake_docker_upgrade "$TCE6/bin"
TCE6_SH=$(make_isolated_server "$TCE6/server")
TCE6_EXIT=0
TCE6_OUT=$(run_upgrade "$TCE6/bin" "$TCE6_SH" "$TCE6/docker.log" -- --upgrade) || TCE6_EXIT=$?
assert_exit_zero "TCE6: --upgrade exits 0" "$TCE6_EXIT"
TCE6_PULL=$(_ce_line "$TCE6/docker.log" "pull memory-server")
TCE6_RUN=$(_ce_line "$TCE6/docker.log" "run --rm --no-deps -T --entrypoint sh memory-server")
TCE6_UP=$(_ce_line "$TCE6/docker.log" " up -d")
if [ "$TCE6_PULL" -gt 0 ] && [ "$TCE6_RUN" -gt "$TCE6_PULL" ] && [ "$TCE6_UP" -gt "$TCE6_RUN" ]; then
  pass "TCE6: pull, then the check, then the swap"
else
  fail_test "TCE6: pull, then the check, then the swap" "pull@$TCE6_PULL check@$TCE6_RUN up@$TCE6_UP"
fi

# The check's one-off container bind-mounts the history dir like the server.
# Run before the swap made it, Docker created a missing dir root-owned and the
# server fell back to /tmp, losing its counters on every restart (THD's bug, via
# a new door). An install from before 1.27.1 has no history dir yet.
echo ""
echo "=== TCE7: --upgrade's check runs with the history dir already there ==="
TCE7="$TMPROOT/tce7"
mkdir -p "$TCE7/server"
make_fakebin "$TCE7/bin" 200
make_fake_docker_upgrade "$TCE7/bin"
TCE7_SH=$(make_isolated_server "$TCE7/server")
TCE7_EXIT=0
TCE7_OUT=$(run_upgrade "$TCE7/bin" "$TCE7_SH" "$TCE7/docker.log" \
  FAKE_RUN_SAW_DIR="$TCE7/run-saw-dir" FAKE_HISTORY_DIR="$TCE7/server/data/mem0-history" -- --upgrade) || TCE7_EXIT=$?
assert_exit_zero "TCE7: --upgrade exits 0" "$TCE7_EXIT"
assert_eq "TCE7: the history dir existed when the check ran" "$(cat "$TCE7/run-saw-dir" 2>/dev/null)" "yes"

# A deploy script piped to a shell (ssh host 'bash -s' < deploy.sh) hands
# install.sh that script as stdin. compose run reads stdin, so the check took
# the rest of the deploy script (#403). --upgrade closes its stdin outright
# (TCE9); an install closes it once its prompts are over (TCE10, TCE11).
echo ""
echo "=== TCE8: an install's config check reads none of the caller's stdin ==="
T="$TMPROOT/tce8"; _ce_setup "$T"
TCE8_EXIT=0
_ce_install "$T" FAKE_RUN_STDIN="$T/run-stdin" <<< 'echo LEFT-FOR-THE-CALLER' > "$T/install.out" || TCE8_EXIT=$?
assert_exit_zero "TCE8: install exits 0" "$TCE8_EXIT"
assert_eq "TCE8: the check read none of the caller's stdin" "$(wc -c < "$T/run-stdin" 2>/dev/null | tr -d ' ')" "0"

# compose up -d asks before it recreates a named volume whose configuration
# changed (a host override can declare one), and with no terminal it reads the
# answer from stdin: compose v5.0.0 took `echo N` from a deploy script piped to
# `bash -s`, which then ran `EXT-LINE-RAN`. Compose's prompts are not a fixed
# list, so --upgrade hands no command the caller's stdin, and here every docker
# call reads whatever it is handed.
echo ""
echo "=== TCE9: --upgrade leaves the caller's stdin unread ==="
TCE9="$TMPROOT/tce9"
mkdir -p "$TCE9/server"
make_fakebin "$TCE9/bin" 200
make_fake_docker_upgrade "$TCE9/bin"
TCE9_SH=$(make_isolated_server "$TCE9/server")
TCE9_EXIT=0
{
  run_upgrade "$TCE9/bin" "$TCE9_SH" "$TCE9/docker.log" FAKE_READ_STDIN=1 -- --upgrade \
    > "$TCE9/upgrade.out" || TCE9_EXIT=$?
  cat > "$TCE9/left"
} <<< 'echo LEFT-FOR-THE-CALLER'
assert_exit_zero "TCE9: --upgrade exits 0" "$TCE9_EXIT"
assert_eq "TCE9: the caller's stdin is left for the caller" "$(cat "$TCE9/left")" "echo LEFT-FOR-THE-CALLER"

# The install path has the same door once its prompts are over: a deploy script
# running `bash server/install.sh --yes` through `ssh host 'bash -s'` handed
# compose up -d the rest of itself.
echo ""
echo "=== TCE10: --yes leaves the caller's stdin unread ==="
T="$TMPROOT/tce10"; _ce_setup "$T"
TCE10_EXIT=0
{
  _ce_install "$T" FAKE_UP_STDIN="$T/up-stdin" > "$T/install.out" || TCE10_EXIT=$?
  cat > "$T/left"
} <<< 'echo LEFT-FOR-THE-CALLER'
assert_exit_zero "TCE10: install exits 0" "$TCE10_EXIT"
assert_file_exists "TCE10: compose up -d ran and read its stdin" "$T/up-stdin"
assert_eq "TCE10: compose up -d got none of the caller's stdin" "$(cat "$T/up-stdin" 2>/dev/null)" ""
assert_eq "TCE10: the caller's stdin is left for the caller" "$(cat "$T/left")" "echo LEFT-FOR-THE-CALLER"

# Without --yes the prompts still read stdin, up to the last one (the shell
# profile); only what follows them is the caller's.
echo ""
echo "=== TCE11: the prompts read their answers, and the rest stays unread ==="
T="$TMPROOT/tce11"; _ce_setup "$T"
TCE11_EXIT=0
{
  run_install "$T/bin" "$T/server/install.sh" OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID= MEM0_MCP_PORT=6335 \
    UM_VAULT_DIR="$T/vault" CLAUDE_PLUGINS_DIR="$T/plugins" UM_SKIP_KEY_VALIDATION=1 SHELL=/bin/bash \
    HOME="$T/home" FAKE_UP_STDIN="$T/up-stdin" > "$T/install.out" || TCE11_EXIT=$?
  cat > "$T/left"
} <<'ANSWERS'
myns
n
echo LEFT-FOR-THE-CALLER
ANSWERS
assert_exit_zero "TCE11: install exits 0" "$TCE11_EXIT"
assert_eq "TCE11: the first prompt read its answer" "$(grep -E '^MEM0_USER_ID=' "$T/server/.env")" "MEM0_USER_ID=myns"
assert_contains "TCE11: the last prompt read its answer" "$(cat "$T/install.out")" "Shell profile update skipped"
assert_eq "TCE11: compose up -d got none of the caller's stdin" "$(cat "$T/up-stdin" 2>/dev/null)" ""
assert_eq "TCE11: the caller's stdin is left for the caller" "$(cat "$T/left")" "echo LEFT-FOR-THE-CALLER"

# ─── TEOF: a prompt with nothing on stdin says what to do instead ────────────
# `curl ... | bash` with no flags installs everything without --yes, so
# server/install.sh asks its questions with stdin already at its end. A bare
# `read` then failed under set -e: exit 1, the question on screen, no reason.
# Each prompt now fails with a way out; an answer on a last line with no newline
# still counts.
echo ""
echo "=== TEOF: a prompt with no answer on stdin fails with a way out ==="
# _teof_setup <dir> <openai_status>: a fresh install tree.
_teof_setup() {
  mkdir -p "$1/vault" "$1/plugins" "$1/home"; touch "$1/home/.bashrc"
  make_fakebin "$1/bin" "$2"; make_isolated_server "$1/server" >/dev/null
}
# _teof_run <dir> [VAR=value ...]: an interactive install from <dir>, on the caller's stdin.
_teof_run() {
  local t="$1"; shift
  run_install "$t/bin" "$t/server/install.sh" \
    CLAUDE_PLUGINS_DIR="$t/plugins" SHELL=/bin/bash HOME="$t/home" "$@"
}
# _teof_check <case> <way out> <dir> [VAR=value ...]: the install, with stdin at
# its end, fails with the shared reason and <way out>. TEOF_OUT keeps its output.
# --unreadable: stdin is open write-only instead (read fails with EBADF).
_teof_check() {
  local unreadable=0; if [ "$1" = "--unreadable" ]; then unreadable=1; shift; fi
  local name="$1" want="$2" t="$3"; shift 3
  local rc=0
  if [ "$unreadable" = "1" ]; then
    TEOF_OUT=$(_teof_run "$t" "$@" 0>/dev/null) || rc=$?
  else
    TEOF_OUT=$(_teof_run "$t" "$@" </dev/null) || rc=$?
  fi
  assert_exit_nonzero "TEOF $name: exits non-zero" "$rc"
  assert_contains "TEOF $name: says stdin ended" "$TEOF_OUT" "No answer to that prompt: stdin ended"
  assert_contains "TEOF $name: names the way out" "$TEOF_OUT" "$want"
  assert_contains "TEOF $name: says where a piped install takes --yes" "$TEOF_OUT" "| bash -s -- --yes"
}
# A --yes re-run takes most settings from the environment or the defaults, so
# with a .env in place every way out says what --yes would rewrite in it.
TEOF_ENV_WARNING="--yes rewrites most of the settings in"
TEOF_ANSWERS_LOST="The answers you already gave are not kept either"

# Every way out ends in --yes: a re-run that answers only this prompt stops at
# the next one.
T="$TMPROOT/teof-key"; _teof_setup "$T" 200
_teof_check "hidden key prompt" "Export OPENAI_API_KEY and re-run with --yes." "$T" OPENAI_API_KEY=
assert_not_contains "TEOF hidden key prompt: a first install has no .env to warn about" \
  "$TEOF_OUT" "$TEOF_ENV_WARNING"
assert_not_contains "TEOF hidden key prompt: no answers given, none to lose" "$TEOF_OUT" "$TEOF_ANSWERS_LOST"
# ~/.um/auth-token mirrors the token in .env. A run that stops at a prompt has
# not installed anything, and the shell block reads this file at every login.
assert_file_absent "TEOF hidden key prompt: writes no ~/.um/auth-token" "$T/home/.um/auth-token"

# An existing install's namespace, port and vault went back to default, 6335
# and ~/.um/vault when its operator took the way out as given.
T="$TMPROOT/teof-existing"; _teof_setup "$T" 200
printf 'MEM0_USER_ID=myns\nMEM0_MCP_PORT=6337\nUM_VAULT_DIR=%s\n' "$T/vault" > "$T/server/.env"
_teof_check "existing install" "Export OPENAI_API_KEY and re-run with --yes." "$T" OPENAI_API_KEY=
assert_contains "TEOF existing install: says what --yes rewrites" "$TEOF_OUT" \
  "$TEOF_ENV_WARNING $T/server/.env from your environment or the defaults (MEM0_USER_ID, MEM0_MCP_PORT, UM_VAULT_DIR and the API keys among them)"
assert_contains "TEOF existing install: names the upgrade" "$TEOF_OUT" "/install.sh --upgrade"

# The upgrade command is printed shell-quoted, for a checkout whose path has a
# space (a Windows user name, say).
T="$TMPROOT/teof existing spaced"; _teof_setup "$T" 200
printf 'MEM0_USER_ID=myns\n' > "$T/server/.env"
_teof_check "existing install, spaced path" "Export OPENAI_API_KEY and re-run with --yes." "$T" OPENAI_API_KEY=
assert_contains "TEOF existing install, spaced path: the upgrade command quotes the path" "$TEOF_OUT" \
  "run: bash $(printf '%q' "$T/server/install.sh") --upgrade"

T="$TMPROOT/teof-ns"; _teof_setup "$T" 200
_teof_check "plain prompt" "Re-run with --yes to take the defaults (export MEM0_USER_ID first to choose your own)." "$T" \
  OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID=
assert_not_contains "TEOF plain prompt: no answers given, none to lose" "$TEOF_OUT" "$TEOF_ANSWERS_LOST"

# Piped answers that run out: a --yes re-run reads none of them, and would put the
# environment's value or the default in their place without a word. So the stop
# names what would be lost. Only names: a key must never reach the screen.
T="$TMPROOT/teof-partial"; _teof_setup "$T" 200
TEOF_RC=0
TEOF_OUT=$(printf 'sk-PIPED-KEY\nmy-piped-ns\n' | _teof_run "$T" OPENAI_API_KEY= MEM0_USER_ID= MEM0_MCP_PORT= \
  UM_VAULT_DIR="$T/vault" UM_SKIP_KEY_VALIDATION=1) || TEOF_RC=$?
assert_exit_nonzero "TEOF partial answers: exits non-zero" "$TEOF_RC"
assert_contains "TEOF partial answers: stops at the first prompt with no answer" "$TEOF_OUT" \
  "export MEM0_MCP_PORT first to choose your own"
assert_contains "TEOF partial answers: names the answers it would lose" "$TEOF_OUT" \
  "$TEOF_ANSWERS_LOST: export OPENAI_API_KEY MEM0_USER_ID first to keep them."
assert_not_contains "TEOF partial answers: never prints the key" "$TEOF_OUT" "sk-PIPED-KEY"
assert_file_absent "TEOF partial answers: writes no .env" "$T/server/.env"

# A default taken at a prompt is the default --yes takes, so it is not lost.
T="$TMPROOT/teof-partial-default"; _teof_setup "$T" 200
TEOF_RC=0
TEOF_OUT=$(printf '\n' | _teof_run "$T" OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID= MEM0_MCP_PORT= \
  UM_VAULT_DIR="$T/vault" UM_SKIP_KEY_VALIDATION=1) || TEOF_RC=$?
assert_exit_nonzero "TEOF a default taken: exits non-zero" "$TEOF_RC"
assert_contains "TEOF a default taken: stops at the next prompt" "$TEOF_OUT" \
  "export MEM0_MCP_PORT first to choose your own"
assert_not_contains "TEOF a default taken: not an answer to lose" "$TEOF_OUT" "$TEOF_ANSWERS_LOST"

# With a .env in place, the warning about what --yes rewrites already says this.
T="$TMPROOT/teof-partial-env"; _teof_setup "$T" 200
printf 'MEM0_USER_ID=before\n' > "$T/server/.env"
TEOF_RC=0
TEOF_OUT=$(printf 'my-piped-ns\n' | _teof_run "$T" OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID= MEM0_MCP_PORT= \
  UM_VAULT_DIR="$T/vault" UM_SKIP_KEY_VALIDATION=1) || TEOF_RC=$?
assert_exit_nonzero "TEOF partial answers over a .env: exits non-zero" "$TEOF_RC"
assert_contains "TEOF partial answers over a .env: warns what --yes rewrites" "$TEOF_OUT" "$TEOF_ENV_WARNING"
assert_not_contains "TEOF partial answers over a .env: does not say it twice" "$TEOF_OUT" "$TEOF_ANSWERS_LOST"

# The rejected key is not an answer worth keeping: this way out asks for a valid one.
T="$TMPROOT/teof-partial-401"; _teof_setup "$T" 401
TEOF_RC=0
TEOF_OUT=$(printf 'sk-badkey\nmy-piped-ns\n6335\n' | _teof_run "$T" OPENAI_API_KEY= MEM0_USER_ID= MEM0_MCP_PORT= \
  UM_VAULT_DIR="$T/vault") || TEOF_RC=$?
assert_exit_nonzero "TEOF partial answers, key rejected: exits non-zero" "$TEOF_RC"
assert_contains "TEOF partial answers, key rejected: asks for a valid key" "$TEOF_OUT" \
  "Export a valid UM_OPENAI_API_KEY and re-run with --yes."
assert_contains "TEOF partial answers, key rejected: names the answer it would lose" "$TEOF_OUT" \
  "$TEOF_ANSWERS_LOST: export MEM0_USER_ID first to keep them."

T="$TMPROOT/teof-cu"; _teof_setup "$T" 200
printf 'UM_CONTAINER_USER=1001:1001\n' > "$T/server/.env"
_teof_check "container user change" "to keep 1001:1001, export UM_CONTAINER_USER=1001:1001 and re-run with --yes." "$T" \
  OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 UM_VAULT_DIR="$T/vault" \
  UM_CONTAINER_USER=1002:1002 UM_SKIP_KEY_VALIDATION=1

T="$TMPROOT/teof-401"; _teof_setup "$T" 401
_teof_check "rejected key" "Export a valid UM_OPENAI_API_KEY and re-run with --yes." "$T" \
  OPENAI_API_KEY=sk-badkey MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 UM_VAULT_DIR="$T/vault"

T="$TMPROOT/teof-env"; _teof_setup "$T" 200
printf 'MEM0_USER_ID=testuser\n' > "$T/server/.env"
_teof_check "existing .env" "Re-run with --yes to back up" "$T" \
  OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 UM_VAULT_DIR="$T/vault" \
  UM_SKIP_KEY_VALIDATION=1

T="$TMPROOT/teof-profile"; _teof_setup "$T" 200
_teof_check "shell profile" "Re-run with --yes to add the settings to $T/home/.bashrc." "$T" \
  OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 UM_VAULT_DIR="$T/vault" \
  UM_SKIP_KEY_VALIDATION=1
# The .env this run wrote is one a --yes re-run rewrites too, but this run
# started no stack, so there is nothing for --upgrade to upgrade.
assert_contains "TEOF shell profile: warns about the .env this run wrote" "$TEOF_OUT" "$TEOF_ENV_WARNING"
assert_not_contains "TEOF shell profile: a first install is not sent to --upgrade" "$TEOF_OUT" "--upgrade"
# This is the last prompt, and .env holds the token by now. The file still waits:
# the run has not got past its prompts, and a re-run writes it from .env.
assert_file_absent "TEOF shell profile: writes no ~/.um/auth-token" "$T/home/.um/auth-token"
TEOF_RC=0
_teof_run "$T" UM_NONINTERACTIVE=1 OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T/vault" UM_SKIP_KEY_VALIDATION=1 </dev/null > "$T/rerun.out" || TEOF_RC=$?
assert_exit_zero "TEOF shell profile: a re-run finishes the install" "$TEOF_RC"
TEOF_TOKEN=$(grep -E '^UM_AUTH_TOKEN=' "$T/server/.env" | cut -d= -f2-)
if [ -n "$TEOF_TOKEN" ]; then pass "TEOF shell profile: .env holds a token"; else fail_test "TEOF shell profile: .env holds a token" "none"; fi
assert_eq "TEOF shell profile: the re-run writes ~/.um/auth-token from .env" \
  "$(cat "$T/home/.um/auth-token" 2>/dev/null)" "$TEOF_TOKEN"

# A prompt it stops at leaves an existing token file as it was.
T="$TMPROOT/teof-token-kept"; _teof_setup "$T" 200
mkdir -p "$T/home/.um"; printf 'tok-before' > "$T/home/.um/auth-token"
_teof_check "existing token file" "Export OPENAI_API_KEY and re-run with --yes." "$T" OPENAI_API_KEY=
assert_eq "TEOF existing token file: a stop at a prompt leaves it alone" "$(cat "$T/home/.um/auth-token")" "tok-before"

T="$TMPROOT/teof-last"; _teof_setup "$T" 200
printf 'myns' | _teof_run "$T" OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID= MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T/vault" UM_SKIP_KEY_VALIDATION=1 >/dev/null 2>&1 || true
assert_eq "TEOF: a last answer with no newline counts" \
  "$(grep -E '^MEM0_USER_ID=' "$T/server/.env" 2>/dev/null)" "MEM0_USER_ID=myns"

# _teof_curl_rejects_first <dir>: this curl rejects the first key and accepts any
# after it, so a regression in the 401 loop ends instead of hanging. Each probe
# is a line in <dir>/bin/openai-probes.
_teof_curl_rejects_first() {
  mv "$1/bin/curl" "$1/bin/curl-401"
  cat > "$1/bin/curl" <<'FAKE'
#!/usr/bin/env bash
d=$(dirname "$0")
if [[ "$*" == *"openai.com"* ]]; then
  echo probe >> "$d/openai-probes"
  if [ "$(wc -l < "$d/openai-probes")" -gt 1 ]; then
    if [[ "$*" == *"-w"* ]]; then printf 200; fi
    exit 0
  fi
fi
exec "$d/curl-401" "$@"
FAKE
  chmod +x "$1/bin/curl"
}

# A stdin that cannot be read at all (nohup from a terminal reopens fd 0
# write-only) fails read without assigning: the rejected key stayed in place and
# the 401 loop validated it again forever, and an answer with no earlier value
# died on `unbound variable`.
T="$TMPROOT/teof-ebadf-401"; _teof_setup "$T" 401; _teof_curl_rejects_first "$T"
_teof_check --unreadable "unreadable stdin at the rejected key" \
  "Export a valid UM_OPENAI_API_KEY and re-run with --yes." "$T" \
  OPENAI_API_KEY=sk-badkey MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 UM_VAULT_DIR="$T/vault"
assert_eq "TEOF unreadable stdin at the rejected key: validated it once" \
  "$(wc -l < "$T/bin/openai-probes" 2>/dev/null | tr -d ' ')" "1"

T="$TMPROOT/teof-ebadf-env"; _teof_setup "$T" 200
printf 'MEM0_USER_ID=testuser\n' > "$T/server/.env"
_teof_check --unreadable "unreadable stdin at the existing .env" "Re-run with --yes to back up" "$T" \
  OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 UM_VAULT_DIR="$T/vault" \
  UM_SKIP_KEY_VALIDATION=1

# A key with whitespace around it is refused, not trimmed: the hidden prompt
# reads the whole line.
T="$TMPROOT/teof-ws"; _teof_setup "$T" 200
TEOF_RC=0
TEOF_OUT=$(printf 'sk-testkey12345 \n' | _teof_run "$T" OPENAI_API_KEY= MEM0_USER_ID=testuser \
  MEM0_MCP_PORT=6335 UM_VAULT_DIR="$T/vault" UM_SKIP_KEY_VALIDATION=1) || TEOF_RC=$?
assert_exit_nonzero "TEOF key with a trailing space: exits non-zero" "$TEOF_RC"
assert_contains "TEOF key with a trailing space: refused, not trimmed" "$TEOF_OUT" \
  "OPENAI_API_KEY contains whitespace"

# The same goes for a key re-entered after a 401: the whitespace check runs before
# the probe, so the new key missed it and went into .env.
T="$TMPROOT/teof-ws-401"; _teof_setup "$T" 401; _teof_curl_rejects_first "$T"
TEOF_RC=0
TEOF_OUT=$(printf 'sk-testkey12345 \n' | _teof_run "$T" OPENAI_API_KEY=sk-badkey MEM0_USER_ID=testuser \
  MEM0_MCP_PORT=6335 UM_VAULT_DIR="$T/vault") || TEOF_RC=$?
assert_exit_nonzero "TEOF re-entered key with a trailing space: exits non-zero" "$TEOF_RC"
assert_contains "TEOF re-entered key with a trailing space: refused, not trimmed" "$TEOF_OUT" \
  "UM_OPENAI_API_KEY contains whitespace"
assert_eq "TEOF re-entered key with a trailing space: not sent to OpenAI" \
  "$(wc -l < "$T/bin/openai-probes" | tr -d ' ')" "1"
assert_file_absent "TEOF re-entered key with a trailing space: .env not written" "$T/server/.env"

# A re-entered key replaces the rejected one wherever that one was copied. An
# OPENAI_API_KEY set apart from UM_OPENAI_API_KEY is not ours to replace. Both runs
# stop at the shell profile prompt, after .env is written.
T="$TMPROOT/teof-reenter"; _teof_setup "$T" 401; _teof_curl_rejects_first "$T"
printf 'sk-good-key\n' | _teof_run "$T" OPENAI_API_KEY=sk-badkey MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T/vault" >/dev/null 2>&1 || true
assert_eq "TEOF re-entered key: UM_OPENAI_API_KEY is the new key" \
  "$(grep -E '^UM_OPENAI_API_KEY=' "$T/server/.env" 2>/dev/null)" "UM_OPENAI_API_KEY=sk-good-key"
assert_eq "TEOF re-entered key: the rejected key is not left in OPENAI_API_KEY" \
  "$(grep -E '^OPENAI_API_KEY=' "$T/server/.env" 2>/dev/null)" "OPENAI_API_KEY=sk-good-key"

T="$TMPROOT/teof-reenter-apart"; _teof_setup "$T" 401; _teof_curl_rejects_first "$T"
printf 'sk-good-key\n' | _teof_run "$T" OPENAI_API_KEY=sk-other-tools UM_OPENAI_API_KEY=sk-badkey \
  MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 UM_VAULT_DIR="$T/vault" >/dev/null 2>&1 || true
assert_eq "TEOF re-entered key, set apart: UM_OPENAI_API_KEY is the new key" \
  "$(grep -E '^UM_OPENAI_API_KEY=' "$T/server/.env" 2>/dev/null)" "UM_OPENAI_API_KEY=sk-good-key"
assert_eq "TEOF re-entered key, set apart: OPENAI_API_KEY stays as it was" \
  "$(grep -E '^OPENAI_API_KEY=' "$T/server/.env" 2>/dev/null)" "OPENAI_API_KEY=sk-other-tools"

# What the existing-install warning describes: a --yes re-run over a .env keeps
# its token and takes the namespace, port, vault and key from the environment
# or the defaults. If --yes ever keeps them, the warning goes with this case.
T="$TMPROOT/teof-yes-rewrites"; _teof_setup "$T" 200
printf 'OPENAI_API_KEY=sk-kept\nMEM0_USER_ID=myns\nMEM0_MCP_PORT=6337\nUM_VAULT_DIR=%s\nUM_AUTH_TOKEN=tok-kept\n' \
  "$T/vault" > "$T/server/.env"
TEOF_RC=0
env -i PATH="$T/bin:/usr/bin:/bin" _UM_REPO_ROOT="$REPO_ROOT" CLAUDE_PLUGINS_DIR="$T/plugins" \
  SHELL=/bin/bash HOME="$T/home" UM_SKIP_KEY_VALIDATION=1 \
  bash "$T/server/install.sh" --yes </dev/null > "$T/install.out" 2>&1 || TEOF_RC=$?
assert_exit_zero "TEOF --yes over a .env: exits 0" "$TEOF_RC"
assert_eq "TEOF --yes over a .env: rewrites the settings it was warned about" \
  "$(grep -E '^(OPENAI_API_KEY|MEM0_USER_ID|MEM0_MCP_PORT|UM_VAULT_DIR|UM_AUTH_TOKEN)=' "$T/server/.env" | tr '\n' ' ')" \
  "OPENAI_API_KEY= MEM0_USER_ID=default MEM0_MCP_PORT=6335 UM_VAULT_DIR=$T/home/.um/vault UM_AUTH_TOKEN=tok-kept "

# _teof_signal <dir> <path> <text> [VAR=value ...] [-- <install.sh args>]: the
# install from <dir>, with stdin a fifo this shell holds open and never writes
# to, gets TERM once <path> (a file, or a directory searched whole) contains
# <text>. Sets TEOF_SEEN (1 if <text> showed up in time), TEOF_RC and TEOF_OUT.
# TERM because a background job ignores SIGINT; a fifo because a helper
# process holding a pipe would be one more pid to find and kill. The wait is
# bounded: an install that shrugs TERM off (the bug the first case pins) would
# otherwise read the fifo forever, so the fifo is closed and then KILL sent.
_teof_signal() {
  local t="$1" path="$2" text="$3" pid; shift 3
  local vars=() args=()
  while [ $# -gt 0 ]; do
    if [ "$1" = "--" ]; then shift; args=("$@"); break; fi
    vars+=("$1"); shift
  done
  mkfifo "$t/hold"
  env PATH="$t/bin:$PATH" _UM_REPO_ROOT="$REPO_ROOT" CLAUDE_PLUGINS_DIR="$t/plugins" SHELL=/bin/bash \
    HOME="$t/home" ${vars[@]+"${vars[@]}"} bash "$t/server/install.sh" ${args[@]+"${args[@]}"} \
    < "$t/hold" > "$t/install.out" 2>&1 &
  pid=$!
  exec 4> "$t/hold"
  TEOF_SEEN=0
  for _ in $(seq 1 200); do
    if grep -rqF "$text" "$path" 2>/dev/null; then TEOF_SEEN=1; break; fi
    sleep 0.1
  done
  kill -TERM "$pid" 2>/dev/null || true
  for _ in $(seq 1 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  exec 4>&-
  if kill -0 "$pid" 2>/dev/null; then sleep 2; kill -KILL "$pid" 2>/dev/null || true; fi
  TEOF_RC=0; wait "$pid" || TEOF_RC=$?
  TEOF_OUT=$(cat "$t/install.out")
}

# A signal at a prompt stops the install. The INT/TERM trap only cleaned up, so
# the interrupted read failed like an empty stdin and the run blamed stdin and
# offered --yes.
T="$TMPROOT/teof-signal"; _teof_setup "$T" 200
_teof_signal "$T" "$T/install.out" "OpenAI API key (input hidden)" OPENAI_API_KEY=
assert_eq "TEOF signal at a prompt: reached the prompt first" "$TEOF_SEEN" "1"
assert_eq "TEOF signal at a prompt: exits 130" "$TEOF_RC" "130"
assert_not_contains "TEOF signal at a prompt: does not blame stdin" "$TEOF_OUT" "stdin ended"

# _teof_log_mktemp <dir>: a mktemp in <dir>/bin that writes each path it makes
# to <dir>/bin/made. On macOS CI the files did not land in a TMPDIR a case set,
# so the cases follow the paths themselves. _teof_made_left <dir> prints the
# ones still there.
_teof_log_mktemp() {
  cat > "$1/bin/mktemp" <<'FAKE'
#!/usr/bin/env bash
p=$(/usr/bin/mktemp "$@") || exit
echo "$p" >> "$(dirname "$0")/made"
echo "$p"
FAKE
  chmod +x "$1/bin/mktemp"
}
_teof_made_left() {
  local p left=''
  while IFS= read -r p; do if [ -e "$p" ]; then left+="$p "; fi; done < "$1/bin/made"
  printf '%s' "$left"
}

# The EXIT trap is what removes the key file when a signal ends the run. This
# curl holds the key probe open long enough for the signal to land during it.
# It removes nothing else: _SMOKE_HOME is --verify's scratch dir, and one in the
# caller's environment is not this run's.
T="$TMPROOT/teof-signal-key"; _teof_setup "$T" 200; mkdir -p "$T/not-ours"; _teof_log_mktemp "$T"
mv "$T/bin/curl" "$T/bin/curl-200"
cat > "$T/bin/curl" <<'FAKE'
#!/usr/bin/env bash
if [[ "$*" == *"openai.com"* ]]; then echo probing >> "$(dirname "$0")/probing"; sleep 3; fi
exec "$(dirname "$0")/curl-200" "$@"
FAKE
chmod +x "$T/bin/curl"
_teof_signal "$T" "$T/bin/probing" "probing" OPENAI_API_KEY=sk-testkey12345 \
  MEM0_USER_ID=testuser MEM0_MCP_PORT=6335 UM_VAULT_DIR="$T/vault" _SMOKE_HOME="$T/not-ours"
assert_eq "TEOF signal during the key probe: the probe was under way first" "$TEOF_SEEN" "1"
assert_eq "TEOF signal during the key probe: exits 130" "$TEOF_RC" "130"
assert_file_exists "TEOF signal during the key probe: a key file was made" "$T/bin/made"
assert_eq "TEOF signal during the key probe: leaves no key file" "$(_teof_made_left "$T")" ""
assert_file_exists "TEOF signal during the key probe: an inherited _SMOKE_HOME survives" "$T/not-ours"

# --verify stages a smoke HOME in a temp dir, and its smoke turn lands in the
# vault's captures/install-verify; both go at the end of the run, and at a
# signal too. This py stands in for the first interpreter --verify probes once
# the dir exists, and holds the run there.
T="$TMPROOT/teof-signal-verify"; _teof_setup "$T" 200; _teof_log_mktemp "$T"
mkdir -p "$T/vault/captures/install-verify"; touch "$T/vault/captures/install-verify/turn.md"
mkdir -p "$T/plugins/cache/universal-memory/universal-memory"
cp -r "$PLUGIN_SRC" "$T/plugins/cache/universal-memory/universal-memory/1.8.1"
cat > "$T/bin/py" <<'FAKE'
#!/usr/bin/env bash
d=$(dirname "$0")
if [ -f "$d/made" ]; then
  while IFS= read -r p; do if [ -d "$p" ]; then echo staged >> "$d/py-ran"; fi; done < "$d/made"
fi
sleep 3
exit 1
FAKE
chmod +x "$T/bin/py"
_teof_signal "$T" "$T/bin/py-ran" "staged" MEM0_MCP_PORT=6335 \
  UM_VAULT_DIR="$T/vault" UM_OPENAI_API_KEY=sk-testkey12345 -- --verify
assert_eq "TEOF signal during --verify: the smoke dir was staged first" "$TEOF_SEEN" "1"
assert_eq "TEOF signal during --verify: exits 130" "$TEOF_RC" "130"
assert_eq "TEOF signal during --verify: leaves no smoke dir" "$(_teof_made_left "$T")" ""
assert_eq "TEOF signal during --verify: leaves no smoke capture in the vault" \
  "$(ls -A "$T/vault/captures" 2>/dev/null)" ""

# ─── TQ: a recovery command prints its paths so a shell can take them back ───
# A checkout or home whose path has a space (a Windows user name, say) printed
# `cd /c/Users/First Last/server && docker compose up -d`, which does not run.
# Each case runs the printed command as someone pasting it would, with docker,
# source and bash as functions here: they do nothing, and no PATH can get round
# a function, so no real stack is reached.
echo ""
echo "=== TQ: recovery commands still run when the path has a space ==="
# _tq_paste <case> <the line has> <the command starts with> <text> <want>: <want>
# is what the command reached: the directory docker ran in, or the path that
# source or bash was given.
_tq_paste() {
  local name="$1" has="$2" from="$3" text="$4" want="$5" line got
  line=$(printf '%s\n' "$text" | grep -F -- "$has" | head -1 || true)
  got=$(
    docker() { printf '%s' "$PWD"; }
    source() { printf '%s' "$1"; }
    bash() { printf '%s' "$1"; }
    eval "$from${line#*"$from"}" 2>/dev/null
  ) || true
  assert_eq "TQ $name: reaches $want" "$got" "$want"
}
# The vault's path may not hold whitespace, so it stays out of the spaced dir.
TQ_VAULT="$TMPROOT/tq-vault"

T="$TMPROOT/tq spaced"; _ce_setup "$T"
TQ_EXIT=0
TQ_OUT=$(_ce_install "$T" UM_VAULT_DIR="$TQ_VAULT") || TQ_EXIT=$?
assert_exit_zero "TQ install: exits 0" "$TQ_EXIT"
_tq_paste "banner's stop" "Stop the stack:" "cd " "$TQ_OUT" "$T/server"
_tq_paste "banner's restart" "Restart later:" "cd " "$TQ_OUT" "$T/server"
_tq_paste "first profile write" "Reload your shell" "source " "$TQ_OUT" "$T/home/.bashrc"
assert_contains "TQ banner's profile line: the path is quoted" "$TQ_OUT" \
  "Shell profile updated: source $TMPROOT/tq\\ spaced/home/.bashrc (or open"
TQ_EXIT=0
TQ_OUT=$(_ce_install "$T" UM_VAULT_DIR="$TQ_VAULT") || TQ_EXIT=$?
assert_exit_zero "TQ re-run: exits 0" "$TQ_EXIT"
_tq_paste "profile rewrite" "Reload your shell" "source " "$TQ_OUT" "$T/home/.bashrc"

T="$TMPROOT/tq spaced crash"; _ce_setup "$T"
cat > "$T/bin/curl" <<'FAKE'
#!/usr/bin/env bash
[[ "$*" == *"/health"* ]] && exit 7
exit 0
FAKE
chmod +x "$T/bin/curl"
TQ_OUT=$(_ce_install "$T" UM_VAULT_DIR="$TQ_VAULT" FAKE_NEW_RESTARTS=3 _UM_HEALTH_POLL_ATTEMPTS=2) || true
_tq_paste "install's logs hint" "Check logs with:" "cd " "$TQ_OUT" "$T/server"

# _tq_upgrade_setup <dir>: a --upgrade tree; TQ_SH is its install.sh.
_tq_upgrade_setup() {
  mkdir -p "$1/server" "$1/home"
  make_fakebin "$1/bin" 200
  make_fake_docker_upgrade "$1/bin"
  TQ_SH=$(make_isolated_server "$1/server")
}
T="$TMPROOT/tq spaced upgrade"; _tq_upgrade_setup "$T"
TQ_EXIT=0
TQ_OUT=$(run_upgrade "$T/bin" "$TQ_SH" "$T/docker.log" -- --upgrade) || TQ_EXIT=$?
assert_exit_zero "TQ --upgrade: exits 0" "$TQ_EXIT"
_tq_paste "--upgrade's revert" "UM_IMAGE=um-rollback:previous docker compose up -d" "cd " "$TQ_OUT" "$T/server"

T="$TMPROOT/tq spaced rollback"; _tq_upgrade_setup "$T"
TQ_OUT=$(run_upgrade "$T/bin" "$TQ_SH" "$T/docker.log" FAKE_UP_RC=1 -- --upgrade) || true
_tq_paste "failed rollback's recovery" "UM_IMAGE=um-rollback:previous docker compose up -d" "cd " "$TQ_OUT" "$T/server"
_tq_paste "failed rollback's logs hint" "Then check:" "cd " "$TQ_OUT" "$T/server"

T="$TMPROOT/tq spaced signal"; _tq_upgrade_setup "$T"
_teof_signal "$T" "$T/docker.log" " up -d" FAKE_DOCKER_LOG="$T/docker.log" FAKE_UP_SLEEP=3 MEM0_MCP_PORT=6335 \
  _UM_HEALTH_POLL_ATTEMPTS=1 -- --upgrade
assert_eq "TQ signal during the swap: the swap was under way first" "$TEOF_SEEN" "1"
assert_eq "TQ signal during the swap: exits 130" "$TEOF_RC" "130"
_tq_paste "signal's roll back" "Roll back:" "cd " "$TEOF_OUT" "$T/server"

T="$TMPROOT/tq spaced cli"; _tq_upgrade_setup "$T"
mkdir -p "$T/home/.local/share/um/cli" "$T/repo/installer"
printf '#!/usr/bin/env bash\nexit 1\n' > "$T/repo/installer/install-cli.sh"
TQ_OUT=$(env -i PATH="$T/bin:/usr/bin:/bin" _UM_REPO_ROOT="$T/repo" HOME="$T/home" FAKE_DOCKER_LOG="$T/docker.log" \
  _UM_HEALTH_POLL_ATTEMPTS=1 MEM0_MCP_PORT=6335 bash "$TQ_SH" --upgrade 2>&1) || true
_tq_paste "CLI refresh" "Re-run it yourself:" "bash " "$TQ_OUT" "$T/repo/installer/install-cli.sh"

# ─── TK: Qdrant's password (QDRANT__SERVICE__API_KEY in .env) ────────────────
# Without one, a web page open on the same machine can delete or overwrite memories
# through Qdrant's port. A server image up to 1.32.2 cannot send one and would not
# start. So .env gets it only when the image a plain start runs says it can, only
# once that server is healthy, and nothing ever takes it out.
echo ""
echo "=== TK: the Qdrant password is made for an image that can use it, once that one is healthy ==="
# _tk_setup <dir>: an --upgrade tree whose .env ends without a newline; TK_SH is its install.sh.
_tk_setup() {
  mkdir -p "$1/server"
  make_fakebin "$1/bin" 200
  make_fake_docker_upgrade "$1/bin"
  TK_SH=$(make_isolated_server "$1/server")
  printf '# mine\nMEM0_USER_ID=u\nUM_AUTH_TOKEN="a#b"' > "$1/server/.env"
}
_tk_key() { sed -n 's/^QDRANT__SERVICE__API_KEY=//p' "$1/server/.env"; }
_tk_upgrade() { # <dir> [env...] [-- version]
  local d="$1" envs=(); shift
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
  [ "$#" -eq 0 ] || shift
  rm -f "$d/docker.log.imgcalls" "$d/keys"
  TK_EXIT=0
  TK_OUT=$(run_upgrade "$d/bin" "$d/server/install.sh" "$d/docker.log" FAKE_UP_KEYS="$d/keys" \
    ${envs[@]+"${envs[@]}"} -- --upgrade "$@") || TK_EXIT=$?
}

T="$TMPROOT/tk1"; _tk_setup "$T"
TK_OLD_ENV=$(cat "$T/server/.env")
_tk_upgrade "$T" FAKE_SIGNS_IN=1
TK_KEY=$(_tk_key "$T")
assert_exit_zero "TK1: --upgrade exits 0" "$TK_EXIT"
if [[ "$TK_KEY" =~ ^[0-9a-f]{64}$ ]]; then pass "TK1: .env has a 64-digit password"; else fail_test "TK1: .env has a 64-digit password" "got '$TK_KEY'"; fi
assert_eq "TK1: the rest of .env is as it was" "$(grep -v '^QDRANT__' "$T/server/.env")" "$TK_OLD_ENV"
assert_eq "TK1: the containers start with it, before .env has it" "$(cat "$T/keys")" "$TK_KEY none"
assert_not_contains "TK1: the password is not printed" "$TK_OUT" "$TK_KEY"
assert_contains "TK1: the revert command comes with what it needs first" "$TK_OUT" "first delete the QDRANT__SERVICE__API_KEY line"

_tk_upgrade "$T" FAKE_SIGNS_IN=1
assert_eq "TK2: the next upgrade keeps the password" "$(_tk_key "$T")" "$TK_KEY"
assert_not_contains "TK2: and does not call it new" "$TK_OUT" "Qdrant now has a password"
assert_contains "TK2: the revert command still comes with what it needs first" "$TK_OUT" "first delete the QDRANT__SERVICE__API_KEY line"

assert_eq "TK2: and starts with it" "$(cat "$T/keys")" "$TK_KEY $TK_KEY"

_tk_upgrade "$T" FAKE_ENVCHECK_RC=125
assert_eq "TK3: a check that could not run leaves the password alone" "$(cat "$T/keys")" "$TK_KEY $TK_KEY"

TK_SUM=$(cksum < "$T/server/.env")
for TK_ENV in FAKE_ENVCHECK_RC=0 FAKE_ENVCHECK_RC=3; do # 3: from before the check
  _tk_upgrade "$T" "$TK_ENV" -- 1.32.2
  assert_eq "TK4 ($TK_ENV): a version that cannot use it is refused before the swap" "$TK_EXIT $([ -e "$T/keys" ] && echo started)" "1 "
  assert_contains "TK4 ($TK_ENV): says how to go there" "$TK_OUT" "delete the QDRANT__SERVICE__API_KEY line"
  assert_eq "TK4 ($TK_ENV): .env is not touched" "$(cksum < "$T/server/.env")" "$TK_SUM"
done

T="$TMPROOT/tk5"; _tk_setup "$T"
TK_SUM=$(cksum < "$T/server/.env")
for TK_ENV in FAKE_SIGNS_IN=0 FAKE_ENVCHECK_RC=3 FAKE_ENVCHECK_RC=125; do
  _tk_upgrade "$T" "$TK_ENV"
  assert_eq "TK5 ($TK_ENV): not known to use one, so none is made" "$TK_EXIT $(cat "$T/keys") $(cksum < "$T/server/.env")" "0 unset none $TK_SUM"
  assert_contains "TK5 ($TK_ENV): and it says so" "$TK_OUT" "Qdrant has no password"
done

# No random bytes: no password, and nobody is told there is one.
printf '#!/bin/sh\necho " ab cd"\nexit 1\n' > "$T/bin/od"; chmod +x "$T/bin/od"
_tk_upgrade "$T" FAKE_SIGNS_IN=1
assert_eq "TK5: no random bytes, no password" "$TK_EXIT $(cat "$T/keys") $(cksum < "$T/server/.env")" "0 unset none $TK_SUM"
assert_contains "TK5: no random bytes: says so" "$TK_OUT" "Qdrant has no password"
rm "$T/bin/od"

# A version given for this run only: the next plain start may be an image that cannot.
_tk_upgrade "$T" FAKE_SIGNS_IN=1 -- 1.33.0
assert_eq "TK5: --upgrade <version> with no pin in .env makes none" "$TK_EXIT $(cat "$T/keys") $(cksum < "$T/server/.env")" "0 unset none $TK_SUM"
assert_contains "TK5: and says what to do" "$TK_OUT" "add UM_VERSION=1.33.0 to"
_tk_upgrade "$T" FAKE_SIGNS_IN=1 UM_IMAGE=registry.test/um:1.33.0
assert_eq "TK5: nor does an image given for this run only" "$TK_EXIT $(cat "$T/keys") $(cksum < "$T/server/.env")" "0 unset none $TK_SUM"
assert_contains "TK5: and says what to do about that" "$TK_OUT" "add UM_IMAGE=registry.test/um:1.33.0 to"
printf '\nUM_VERSION=1.33.0\n' >> "$T/server/.env"
_tk_upgrade "$T" FAKE_SIGNS_IN=1 -- 1.33.0
if [[ "$(_tk_key "$T")" =~ ^[0-9a-f]{64}$ ]]; then pass "TK5: with the pin it makes one"; else fail_test "TK5: with the pin it makes one" "got '$(_tk_key "$T")'"; fi
if [ "$(_tk_key "$T")" != "$TK_KEY" ]; then pass "TK5: not the one TK1 got"; else fail_test "TK5: not the one TK1 got" "$TK_KEY twice"; fi

# A new image that never gets healthy: the old one must come back without the password.
T="$TMPROOT/tk6"; _tk_setup "$T"
TK_SUM=$(cksum < "$T/server/.env")
make_fake_curl_unhealthy_until_rollback "$T/bin"
_tk_upgrade "$T" FAKE_SIGNS_IN=1
assert_contains "TK6: the rollback succeeds" "$TK_OUT" "ROLLBACK SUCCEEDED"
assert_eq "TK6: the new image had one, the old one starts without" "$(sed 's/^[0-9a-f]\{64\} /KEY /' "$T/keys")" "KEY none
unset none"
assert_eq "TK6: .env is not touched" "$(cksum < "$T/server/.env")" "$TK_SUM"
assert_not_contains "TK6: nobody is told there is a password" "$TK_OUT" "Qdrant now has a password"

# With one from before, the way back needs it too; and it says what an old image would need.
printf '\nQDRANT__SERVICE__API_KEY=mine\n' >> "$T/server/.env"
_tk_upgrade "$T" FAKE_SIGNS_IN=1
assert_eq "TK7: a rollback leaves a password that was there to .env" "$(cat "$T/keys")" "mine mine
unset mine"
_tk_upgrade "$T" FAKE_SIGNS_IN=1 FAKE_UP_RC=1
assert_contains "TK7: a failed rollback says what an old image needs" "$TK_OUT" "first delete the QDRANT__SERVICE__API_KEY line"

T="$TMPROOT/tk8"; _tk_setup "$T"; mkdir -p "$T/home"
TK_SUM=$(cksum < "$T/server/.env")
_teof_signal "$T" "$T/docker.log" " up -d" FAKE_DOCKER_LOG="$T/docker.log" FAKE_UP_SLEEP=3 FAKE_SIGNS_IN=1 \
  FAKE_UP_KEYS="$T/keys" MEM0_MCP_PORT=6335 _UM_HEALTH_POLL_ATTEMPTS=1 -- --upgrade
assert_eq "TK8: interrupted during the swap" "$TEOF_SEEN $TEOF_RC" "1 130"
assert_contains "TK8: interrupted during the swap: says how to go back" "$TEOF_OUT" "Roll back:"
assert_eq "TK8: the roll back command it prints works: .env is not touched" "$(cksum < "$T/server/.env")" "$TK_SUM"

# During the conversion Qdrant is stopped, so "your running server is untouched" would be wrong.
# This waits for a line of the script, which must not be held back until the end.
T="$TMPROOT/tk8c"; _tk_setup "$T"; mkdir -p "$T/home"
_teof_signal "$T" "$T/install.out" "[qdrant] Converting a copy of it." FAKE_DOCKER_LOG="$T/docker.log" FAKE_CONVERT_SLEEP=3 \
  MEM0_MCP_PORT=6335 _UM_HEALTH_POLL_ATTEMPTS=1 -- --upgrade
assert_eq "TK8: interrupted during the conversion" "$TEOF_SEEN $TEOF_RC" "1 130"
assert_contains "TK8: interrupted during the conversion: says what to do" "$TEOF_OUT" "To finish, run this again."
assert_not_contains "TK8: interrupted during the conversion: does not say untouched" "$TEOF_OUT" "untouched"
assert_eq "TK8: interrupted during the conversion: nothing is swapped" "$(_ce_line "$T/docker.log" " up -d")" "0"

# Once the password is saved the upgrade stands, so a signal offers no way back.
T="$TMPROOT/tk8b"; _tk_setup "$T"
mkdir -p "$T/home/.local/share/um/cli" "$T/repo/installer"
printf 'sleep 3\n' > "$T/repo/installer/install-cli.sh"
_teof_signal "$T" "$T/install.out" "Refreshing the um CLI" FAKE_DOCKER_LOG="$T/docker.log" FAKE_SIGNS_IN=1 \
  _UM_REPO_ROOT="$T/repo" MEM0_MCP_PORT=6335 _UM_HEALTH_POLL_ATTEMPTS=1 -- --upgrade
assert_eq "TK8: interrupted after the upgrade" "$TEOF_SEEN $TEOF_RC" "1 130"
if [ -n "$(_tk_key "$T")" ]; then pass "TK8: .env keeps the password"; else fail_test "TK8: .env keeps the password" "it has none"; fi
assert_not_contains "TK8: and no roll back is offered" "$TEOF_OUT" "Roll back:"

# A fresh install, then a re-run, which writes .env anew.
T="$TMPROOT/tk9"; mkdir -p "$T/vault" "$T/plugins" "$T/home"; touch "$T/home/.bashrc"
make_fakebin "$T/bin" 200; make_fake_docker_upgrade "$T/bin"; TK_SH=$(make_isolated_server "$T/server")
_tk_install() {
  TK_EXIT=0
  TK_OUT=$(run_install "$T/bin" "$TK_SH" UM_NONINTERACTIVE=1 OPENAI_API_KEY=sk-testkey12345 MEM0_USER_ID=testuser \
    MEM0_MCP_PORT=6335 UM_VAULT_DIR="$T/vault" UM_OPENAI_API_KEY=sk-testkey12345 UM_SUMMARY_ENABLED=true \
    UM_TEMPORAL_DECAY=false CLAUDE_PLUGINS_DIR="$T/plugins" UM_SKIP_KEY_VALIDATION=1 SHELL=/bin/bash \
    HOME="$T/home" FAKE_UP_KEYS="$T/keys" "$@") || TK_EXIT=$?
}
_tk_install FAKE_SIGNS_IN=1
TK_KEY=$(_tk_key "$T")
assert_exit_zero "TK9: a fresh install exits 0" "$TK_EXIT"
if [[ "$TK_KEY" =~ ^[0-9a-f]{64}$ ]]; then pass "TK9: it has a password"; else fail_test "TK9: it has a password" "got '$TK_KEY'"; fi
_tk_install FAKE_SIGNS_IN=1
assert_eq "TK9: a re-run keeps it" "$(_tk_key "$T")" "$TK_KEY"
assert_eq "TK9: both starts used it" "$(cut -d' ' -f2 "$T/keys" | sort -u)" "$TK_KEY"
rm "$T/keys"
_tk_install
assert_eq "TK9: a re-run on an image that cannot use it is refused before the start" "$TK_EXIT $([ -e "$T/keys" ] && echo started) $(_tk_key "$T")" "1  $TK_KEY"
rm "$T/server/.env"
_tk_install FAKE_SIGNS_IN=1 UM_VERSION=1.33.0
assert_eq "TK9: a version for this run only: none is made" "$TK_EXIT $(cat "$T/keys")" "0 unset none"
assert_contains "TK9: and it says so" "$TK_OUT" "Qdrant has no password"

TK_OUT=$(env PATH="$T/bin:$PATH" _UM_REPO_ROOT="$REPO_ROOT" HOME="$T/home" CLAUDE_PLUGINS_DIR="$T/plugins" bash "$TK_SH" --verify 2>&1) || true
assert_contains "TK10: --verify says when there is none" "$TK_OUT" "qdrant-password"
printf 'QDRANT__SERVICE__API_KEY=mine\n' >> "$T/server/.env"
TK_OUT=$(env PATH="$T/bin:$PATH" _UM_REPO_ROOT="$REPO_ROOT" HOME="$T/home" CLAUDE_PLUGINS_DIR="$T/plugins" bash "$TK_SH" --verify 2>&1) || true
assert_not_contains "TK10: and nothing when there is one" "$TK_OUT" "qdrant-password"

# ─── TPV: the chosen model providers reach the container ─────────────────────
# The container's configuration is server/.env plus the few values compose pins.
# The .env writer listed none of the provider settings the wizard exports, so a
# "Local-only (Ollama)" install ran on openai; the interactive path also insisted
# on an OpenAI key first. And http://localhost:11434, the address the wizard
# probes from this machine, is the container itself once it is in .env.
#
# _tpv_setup <dir> [os] [docker engine's OS]: a fresh tree with fake uname, a
# docker that logs its calls to <dir>/docker.log, and a curl that logs to
# <dir>/curl.log. The defaults are a native Linux engine.
_tpv_setup() {
  mkdir -p "$1/vault" "$1/plugins" "$1/home" "$1/real"; touch "$1/home/.bashrc" "$1/curl.log"
  make_fakebin "$1/bin" 200; make_fake_docker_envcheck "$1/real"; mv "$1/bin/curl" "$1/real/curl"
  _make_identity "$1/bin" 1000 1000 "${2:-Linux}"
  cat > "$1/bin/docker" <<FAKE
#!/usr/bin/env bash
if [[ "\$*" == *OperatingSystem* ]]; then echo "${3:-Ubuntu 24.04.2 LTS}"; exit 0; fi
if [[ "\$*" == *" rm -sf "* ]] && [ -n "\${FAKE_RM_RC:-}" ]; then exit "\$FAKE_RM_RC"; fi
exec "$1/real/docker" "\$@"
FAKE
  cat > "$1/bin/curl" <<FAKE
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$1/curl.log"
[ -z "\${FAKE_HEALTH_DOWN:-}" ] || [[ "\$*" != */health* ]] || exit 7
exec "$1/real/curl" "\$@"
FAKE
  chmod +x "$1/bin/docker" "$1/bin/curl"
  make_isolated_server "$1/server" >/dev/null
}
# _tpv_run <dir> [VAR=value ...] [-- <install.sh args>]: an install with nothing
# from this shell's environment, so a provider or key set here cannot help.
_tpv_run() {
  local t="$1" vars=(); shift
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do vars+=("$1"); shift; done
  [ $# -gt 0 ] && shift
  env -i PATH="$t/bin:/usr/bin:/bin" _UM_REPO_ROOT="$REPO_ROOT" HOME="$t/home" SHELL=/bin/bash \
    CLAUDE_PLUGINS_DIR="$t/plugins" FAKE_DOCKER_LOG="$t/docker.log" MEM0_USER_ID=testuser \
    MEM0_MCP_PORT=6335 UM_VAULT_DIR="$t/vault" ${vars[@]+"${vars[@]}"} bash "$t/server/install.sh" "$@" 2>&1
}
# _tpv_env <dir> <key|key...>: those settings as compose reads them from .env
# (the last line for a key), in the order asked for, on one line.
_tpv_env() {
  local k out=""
  for k in $(echo "$2" | tr '|' ' '); do
    out+="$(grep -E "^$k=" "$1/server/.env" 2>/dev/null | tail -1) "
  done
  printf '%s' "$out"
}
TPV_KEYS="UM_EMBEDDING_PROVIDER|UM_SUMMARIZER_PROVIDER|UM_FACTS_PROVIDER|OLLAMA_HOST|COMPOSE_PROFILES"
TPV_OLLAMA="UM_EMBEDDING_PROVIDER=ollama UM_SUMMARIZER_PROVIDER=ollama UM_FACTS_PROVIDER=ollama"

echo ""
echo "=== TPV1: the wizard's Ollama choice lands in .env and survives a re-run ==="
T="$TMPROOT/tpv1"; _tpv_setup "$T"
TPV_WANT="$TPV_OLLAMA OLLAMA_HOST=http://host.docker.internal:11434 COMPOSE_PROFILES=ollama-relay "
# What installer/wizard-lib.sh exports for choice 3, on the interactive path it
# runs. The only answer fed is the shell-profile one: an OpenAI key prompt finds
# stdin at its end and fails the install.
TPV_RC=0
# shellcheck disable=SC2086  # the three assignments are separate words
TPV_OUT=$(printf 'Y\n' | _tpv_run "$T" $TPV_OLLAMA OLLAMA_HOST=http://localhost:11434) || TPV_RC=$?
assert_exit_zero "TPV1: an interactive Ollama install finishes" "$TPV_RC"
assert_not_contains "TPV1: no OpenAI key asked for" "$TPV_OUT" "OpenAI API key"
assert_not_contains "TPV1: no warning about an OpenAI key" "$TPV_OUT" "OPENAI_API_KEY does not start"
assert_contains "TPV1: says what um-preview would need a key for" "$TPV_OUT" "for um-preview only"
assert_eq "TPV1: providers and an address the container can use are in .env" "$(_tpv_env "$T" "$TPV_KEYS")" "$TPV_WANT"
# Re-runs with nothing exported: --yes, then answering [B]ackup and [O]verwrite.
TPV_RC=0; _tpv_run "$T" -- --yes </dev/null > "$T/rerun.out" || TPV_RC=$?
assert_exit_zero "TPV1 re-run --yes: finishes" "$TPV_RC"
assert_eq "TPV1 re-run --yes: keeps them" "$(_tpv_env "$T" "$TPV_KEYS")" "$TPV_WANT"
assert_not_contains "TPV1 re-run --yes: does not say summaries are off" "$(cat "$T/rerun.out")" "summaries will be skipped"
for answer in B O; do
  TPV_RC=0; printf '%s\n' "$answer" | _tpv_run "$T" > "$T/rerun.out" || TPV_RC=$?
  assert_exit_zero "TPV1 re-run [$answer]: finishes without asking for a key" "$TPV_RC"
  assert_eq "TPV1 re-run [$answer]: keeps them" "$(_tpv_env "$T" "$TPV_KEYS")" "$TPV_WANT"
done
assert_eq "TPV1: each setting is written once" \
  "$(grep -cE "^($TPV_KEYS)=" "$T/server/.env")" "5"

echo ""
echo "=== TPV2: the Ollama address is the one the container reaches ==="
# <given>|<written>|<relay: yes or no>. Ollama's own OLLAMA_HOST syntax has no
# scheme and uses 0.0.0.0 for "every interface"; the server needs a URL.
for case in \
  "|http://host.docker.internal:11434|yes" \
  "http://localhost:11434/|http://host.docker.internal:11434|yes" \
  "http://127.0.0.1:11500|http://host.docker.internal:11500|yes" \
  "http://[::1]:11434|http://host.docker.internal:11434|yes" \
  "0.0.0.0|http://host.docker.internal:11434|yes" \
  "0.0.0.0:11500|http://host.docker.internal:11500|yes" \
  "http://host.docker.internal:11434|http://host.docker.internal:11434|yes" \
  ":11500|http://host.docker.internal:11500|yes" \
  "::1|http://host.docker.internal:11434|yes" \
  "::|http://host.docker.internal:11434|yes" \
  "[::]:11500|http://host.docker.internal:11500|yes" \
  "gpu-box|http://gpu-box:11434|no" \
  "http://gpu-box:11434|http://gpu-box:11434|no" \
  "https://ollama.example.com|https://ollama.example.com|no" \
  "http://localhost.example.com:11434|http://localhost.example.com:11434|no"; do
  IFS='|' read -r given want relay <<< "$case"
  T="$TMPROOT/tpv2"; rm -rf "$T"; _tpv_setup "$T"
  # shellcheck disable=SC2086
  _tpv_run "$T" $TPV_OLLAMA OLLAMA_HOST="$given" -- --yes </dev/null >/dev/null || true
  [ "$relay" = yes ] && want="$want COMPOSE_PROFILES=ollama-relay"
  assert_eq "TPV2: '${given:-unset}'" "$(_tpv_env "$T" "OLLAMA_HOST|COMPOSE_PROFILES" | sed 's/ *$//')" "OLLAMA_HOST=$want"
done

echo ""
echo "=== TPV3: only a native Linux engine gets the relay ==="
for case in "Darwin|Docker Desktop" "MINGW64_NT-10.0-26100|Docker Desktop" "Linux|Docker Desktop"; do
  IFS='|' read -r os engine <<< "$case"
  T="$TMPROOT/tpv3"; rm -rf "$T"; _tpv_setup "$T" "$os" "$engine"
  # shellcheck disable=SC2086
  _tpv_run "$T" $TPV_OLLAMA OLLAMA_HOST=http://localhost:11434 -- --yes </dev/null >/dev/null || true
  assert_eq "TPV3: $os, $engine" "$(_tpv_env "$T" "OLLAMA_HOST|COMPOSE_PROFILES")" "OLLAMA_HOST=http://host.docker.internal:11434  "
done
# --skip-docker goes on without a running docker. The native engine is the guess,
# and it is said, because on Docker Desktop for Linux the relay would be wrong.
for docker in answers silent; do
  T="$TMPROOT/tpv3-$docker"; _tpv_setup "$T"
  [ "$docker" = answers ] || printf '#!/bin/sh\nexit 1\n' > "$T/bin/docker"
  # shellcheck disable=SC2086
  TPV_OUT=$(_tpv_run "$T" $TPV_OLLAMA -- --yes --skip-docker </dev/null) || true
  assert_eq "TPV3: --skip-docker, docker $docker: relay" "$(_tpv_env "$T" COMPOSE_PROFILES)" "COMPOSE_PROFILES=ollama-relay "
  assert_eq "TPV3: --skip-docker, docker $docker: says it guessed" \
    "$(grep -q 'Docker did not answer' <<< "$TPV_OUT" && echo yes || echo no)" "$([ "$docker" = silent ] && echo yes || echo no)"
done

echo ""
echo "=== TPV4: one provider per surface: the choices and their keys ==="
TPV_MIX="UM_EMBEDDING_PROVIDER=google UM_SUMMARIZER_PROVIDER=anthropic UM_FACTS_PROVIDER=openai"
TPV_MIX_KEYS="UM_EMBEDDING_PROVIDER|UM_SUMMARIZER_PROVIDER|UM_FACTS_PROVIDER|OPENAI_API_KEY|ANTHROPIC_API_KEY|GOOGLE_API_KEY"
TPV_WANT="$TPV_MIX OPENAI_API_KEY=sk-mix ANTHROPIC_API_KEY=sk-ant-mix GOOGLE_API_KEY=AIzaMix "
T="$TMPROOT/tpv4"; _tpv_setup "$T"
TPV_RC=0
# shellcheck disable=SC2086
TPV_OUT=$(_tpv_run "$T" $TPV_MIX OPENAI_API_KEY=sk-mix ANTHROPIC_API_KEY=sk-ant-mix GOOGLE_API_KEY=AIzaMix \
  -- --yes </dev/null) || TPV_RC=$?
assert_exit_zero "TPV4: install finishes" "$TPV_RC"
assert_eq "TPV4: choices and keys are in .env" "$(_tpv_env "$T" "$TPV_MIX_KEYS")" "$TPV_WANT"
assert_not_contains "TPV4: the Anthropic key is not printed" "$TPV_OUT" "sk-ant-mix"
assert_not_contains "TPV4: the Google key is not printed" "$TPV_OUT" "AIzaMix"
# --yes takes the OpenAI key from the environment (the TEOF --yes case), the rest from .env.
_tpv_run "$T" OPENAI_API_KEY=sk-mix -- --yes </dev/null > "$T/rerun.out" || true
assert_eq "TPV4 re-run: keeps them" "$(_tpv_env "$T" "$TPV_MIX_KEYS")" "$TPV_WANT"
_tpv_run "$T" OPENAI_API_KEY=sk-mix ANTHROPIC_API_KEY=sk-ant-new -- --yes </dev/null > "$T/rerun.out" || true
assert_contains "TPV4 re-run: a new key replaces the old one" "$(_tpv_env "$T" "$TPV_MIX_KEYS")" "ANTHROPIC_API_KEY=sk-ant-new"
# The UM_ names the server prefers count too.
T="$TMPROOT/tpv4b"; _tpv_setup "$T"
_tpv_run "$T" UM_EMBEDDING_PROVIDER=google UM_SUMMARIZER_PROVIDER=anthropic UM_FACTS_PROVIDER=anthropic \
  UM_ANTHROPIC_API_KEY=sk-ant-um GEMINI_API_KEY=AIzaGem -- --yes </dev/null >/dev/null || true
assert_eq "TPV4: UM_ANTHROPIC_API_KEY and GEMINI_API_KEY are written under their own names" \
  "$(_tpv_env "$T" "UM_ANTHROPIC_API_KEY|GEMINI_API_KEY")" "UM_ANTHROPIC_API_KEY=sk-ant-um GEMINI_API_KEY=AIzaGem "
# [O]verwrite makes no backup to carry keys over from, and nothing asks for these.
for answer in B O; do
  TPV_RC=0; printf '%s\n' "$answer" | _tpv_run "$T" > "$T/rerun.out" || TPV_RC=$?
  assert_exit_zero "TPV4 re-run [$answer]: finishes" "$TPV_RC"
  assert_eq "TPV4 re-run [$answer]: a kept provider keeps its key" \
    "$(_tpv_env "$T" "UM_EMBEDDING_PROVIDER|UM_FACTS_PROVIDER|UM_ANTHROPIC_API_KEY|GEMINI_API_KEY")" \
    "UM_EMBEDDING_PROVIDER=google UM_FACTS_PROVIDER=anthropic UM_ANTHROPIC_API_KEY=sk-ant-um GEMINI_API_KEY=AIzaGem "
done

echo ""
echo "=== TPV5: settings of a provider nobody chose stay out of .env ==="
# Claude Code users often export ANTHROPIC_API_KEY, and Ollama users OLLAMA_HOST.
T="$TMPROOT/tpv5"; _tpv_setup "$T"
_tpv_run "$T" OPENAI_API_KEY=sk-testkey12345 ANTHROPIC_API_KEY=sk-ant-ambient GEMINI_API_KEY=AIzaAmbient \
  OLLAMA_HOST=0.0.0.0 -- --yes </dev/null >/dev/null || true
assert_contains "TPV5 control: the install wrote .env" "$(cat "$T/server/.env" 2>/dev/null)" "OPENAI_API_KEY=sk-testkey12345"
for key in ANTHROPIC_API_KEY GEMINI_API_KEY OLLAMA_HOST COMPOSE_PROFILES; do
  assert_not_contains "TPV5: no $key" "$(cat "$T/server/.env")" "$key"
done

echo ""
echo "=== TPV6: an Ollama install leaves OpenAI alone ==="
# A key already in .env stays there, and an exported one is not sent to OpenAI:
# the wizard calls this choice offline.
T="$TMPROOT/tpv6"; _tpv_setup "$T"
printf 'MEM0_USER_ID=testuser\nOPENAI_API_KEY=sk-kept\nUM_OPENAI_API_KEY=sk-kept-um\n' > "$T/server/.env"
# shellcheck disable=SC2086
_tpv_run "$T" $TPV_OLLAMA -- --yes </dev/null >/dev/null || true
assert_eq "TPV6: the keys in .env survive the switch" "$(_tpv_env "$T" "OPENAI_API_KEY|UM_OPENAI_API_KEY")" \
  "OPENAI_API_KEY=sk-kept UM_OPENAI_API_KEY=sk-kept-um "
# shellcheck disable=SC2086
_tpv_run "$T" $TPV_OLLAMA OPENAI_API_KEY=sk-ambient -- --yes </dev/null >/dev/null || true
assert_not_contains "TPV6: OpenAI is not contacted" "$(cat "$T/curl.log")" "openai.com"
T="$TMPROOT/tpv6b"; _tpv_setup "$T"
_tpv_run "$T" OPENAI_API_KEY=sk-testkey12345 -- --yes </dev/null >/dev/null || true
assert_contains "TPV6 control: an OpenAI install does validate its key" "$(cat "$T/curl.log")" "openai.com"
# The strict non-interactive mode needs an OpenAI key only for OpenAI.
T="$TMPROOT/tpv6c"; _tpv_setup "$T"
TPV_RC=0
# shellcheck disable=SC2086
_tpv_run "$T" $TPV_OLLAMA UM_NONINTERACTIVE=1 </dev/null >/dev/null || TPV_RC=$?
assert_exit_zero "TPV6: UM_NONINTERACTIVE=1 with Ollama needs no OpenAI key" "$TPV_RC"

echo ""
echo "=== TPV7: switching providers ==="
# Profiles the operator added are kept, and the relay is added once.
T="$TMPROOT/tpv7"; _tpv_setup "$T"
printf 'MEM0_USER_ID=testuser\nCOMPOSE_PROFILES=mine\nUM_EMBEDDING_MODEL=text-embedding-3-small\nUM_FACTS_PROVIDER=ollama\nUM_FACTS_MODEL=qwen3\n' > "$T/server/.env"
for run in first second; do
  # shellcheck disable=SC2086
  _tpv_run "$T" $TPV_OLLAMA OLLAMA_HOST=http://localhost:11434 -- --yes </dev/null > "$T/$run.out" || true
  assert_eq "TPV7 ($run run): the relay joins the operator's profile" "$(_tpv_env "$T" COMPOSE_PROFILES)" "COMPOSE_PROFILES=mine,ollama-relay "
done
# A model pinned for the old provider does not exist at the new one.
assert_eq "TPV7: the old provider's model pin is dropped, the unchanged surface's is kept" \
  "$(_tpv_env "$T" "UM_EMBEDDING_MODEL|UM_FACTS_MODEL")" " UM_FACTS_MODEL=qwen3 "
assert_contains "TPV7: says which pin it dropped" "$(cat "$T/first.out")" "UM_EMBEDDING_MODEL=text-embedding-3-small"
# Back to OpenAI: the choice wins over .env.
TPV_OPENAI="UM_EMBEDDING_PROVIDER=openai UM_SUMMARIZER_PROVIDER=openai UM_FACTS_PROVIDER=openai"
# shellcheck disable=SC2086
_tpv_run "$T" $TPV_OPENAI OPENAI_API_KEY=sk-testkey12345 -- --yes </dev/null >/dev/null || true
assert_eq "TPV7: back to OpenAI" "$(_tpv_env "$T" "UM_EMBEDDING_PROVIDER|UM_SUMMARIZER_PROVIDER|UM_FACTS_PROVIDER")" "$TPV_OPENAI "
# The relay goes when it is not needed: ollama-relay leaves COMPOSE_PROFILES and
# the operator's own profiles stay. Every run removes its two containers before
# `up`, which brings them back where the profile is on. `up` alone (with
# --remove-orphans too) leaves them running when the profile was turned off, and
# leaves them on the old bin/ollama-relay.mjs when only that file changed.
# <case>|<profiles before>|<exports>|<engine>|<profiles after>
TPV_OPENAI_RUN="$TPV_OPENAI OPENAI_API_KEY=sk-testkey12345"
for case in \
  "still on this machine|ollama-relay,mine||Ubuntu 24.04.2 LTS|COMPOSE_PROFILES=mine,ollama-relay" \
  "Ollama moved to another machine|ollama-relay|OLLAMA_HOST=http://gpu-box:11434|Ubuntu 24.04.2 LTS|" \
  "Ollama moved, own profile|mine,ollama-relay|OLLAMA_HOST=http://gpu-box:11434|Ubuntu 24.04.2 LTS|COMPOSE_PROFILES=mine" \
  "back to OpenAI|ollama-relay|$TPV_OPENAI_RUN|Ubuntu 24.04.2 LTS|" \
  "back to OpenAI, own profiles|a,ollama-relay,b|$TPV_OPENAI_RUN|Ubuntu 24.04.2 LTS|COMPOSE_PROFILES=a,b" \
  "now on Docker Desktop|ollama-relay||Docker Desktop|" \
  "back to OpenAI, spaces|\"ollama-relay, a\"|$TPV_OPENAI_RUN|Ubuntu 24.04.2 LTS|COMPOSE_PROFILES=a" \
  "back to OpenAI, listed twice|ollama-relay,ollama-relay|$TPV_OPENAI_RUN|Ubuntu 24.04.2 LTS|" \
  "added, spaces|\"a, b\"||Ubuntu 24.04.2 LTS|COMPOSE_PROFILES=a,b,ollama-relay" \
  "still on this machine, spaces|\"a, ollama-relay\"||Ubuntu 24.04.2 LTS|COMPOSE_PROFILES=a,ollama-relay" \
  "another project's profile in the shell|mine|COMPOSE_PROFILES=debug|Ubuntu 24.04.2 LTS|COMPOSE_PROFILES=mine,ollama-relay" \
  "not in .env|mine|$TPV_OPENAI_RUN|Ubuntu 24.04.2 LTS|COMPOSE_PROFILES=mine" \
  "not in .env, spaces|\"a, b\"|$TPV_OPENAI_RUN|Ubuntu 24.04.2 LTS|COMPOSE_PROFILES=\"a, b\""; do
  IFS='|' read -r name before exports engine after <<< "$case"
  T="$TMPROOT/tpv7r"; rm -rf "$T"; _tpv_setup "$T" Linux "$engine"
  # shellcheck disable=SC2086
  printf '%s\n' MEM0_USER_ID=testuser $TPV_OLLAMA OLLAMA_HOST=http://host.docker.internal:11434 "COMPOSE_PROFILES=$before" > "$T/server/.env"
  TPV_RC=0
  # shellcheck disable=SC2086
  _tpv_run "$T" $exports -- --yes </dev/null > "$T/out" || TPV_RC=$?
  assert_exit_zero "TPV7 relay, $name: the re-run finishes" "$TPV_RC"
  assert_eq "TPV7 relay, $name: profiles" "$(_tpv_env "$T" COMPOSE_PROFILES)" "$after "
  assert_eq "TPV7 relay, $name: old containers removed, then the stack started" \
    "$(grep -oE ' rm -sf ollama-relay-host ollama-relay$| up -d$' "$T/docker.log" | tr '\n' ';')" " rm -sf ollama-relay-host ollama-relay; up -d;"
done
# An address edited into .env by hand is kept. One that names the container
# itself cannot work there, so it is read as this machine, like an exported one.
for case in \
  "http://172.17.0.1:11434|OLLAMA_HOST=http://172.17.0.1:11434 " \
  "http://127.0.0.1:11500|OLLAMA_HOST=http://host.docker.internal:11500 COMPOSE_PROFILES=ollama-relay"; do
  IFS='|' read -r given want <<< "$case"
  T="$TMPROOT/tpv7b"; rm -rf "$T"; _tpv_setup "$T"
  printf '%s\n' MEM0_USER_ID=testuser UM_FACTS_PROVIDER=ollama "OLLAMA_HOST=$given" > "$T/server/.env"
  _tpv_run "$T" OPENAI_API_KEY=sk-testkey12345 -- --yes </dev/null >/dev/null || true
  assert_eq "TPV7: $given in .env" "$(_tpv_env "$T" "OLLAMA_HOST|COMPOSE_PROFILES")" "$want "
done
# Other embeddings do not fit the memories already stored, and the server then
# refuses to start until they are reindexed. Said before that happens.
# <provider in .env>|<exports>|<said: yes or no>; no .env at all for "none".
for case in "|UM_EMBEDDING_PROVIDER=google|yes" "ollama|UM_EMBEDDING_PROVIDER=openai|yes" \
            "|UM_EMBEDDING_PROVIDER=openai|no" "google||no" "openai|UM_FACTS_PROVIDER=google|no" \
            "none|UM_EMBEDDING_PROVIDER=google|no"; do
  IFS='|' read -r before exports want <<< "$case"
  T="$TMPROOT/tpv7e"; rm -rf "$T"; _tpv_setup "$T"
  [ "$before" = none ] || printf '%s\n' MEM0_USER_ID=testuser "UM_EMBEDDING_PROVIDER=$before" > "$T/server/.env"
  # shellcheck disable=SC2086
  TPV_OUT=$(_tpv_run "$T" $exports OPENAI_API_KEY=sk-testkey12345 GOOGLE_API_KEY=AIzaX -- --yes </dev/null) || true
  assert_contains "TPV7 embeddings control: '$before' + '$exports' installs" "$TPV_OUT" "Server is healthy"
  assert_eq "TPV7 embeddings: '$before' + '$exports' warns about a reindex" \
    "$(grep -q 'will not start until they are reindexed' <<< "$TPV_OUT" && echo yes || echo no)" "$want"
done
assert_contains "TPV7 embeddings: names the way back" \
  "$(T="$TMPROOT/tpv7f"; _tpv_setup "$T"; echo UM_EMBEDDING_PROVIDER=ollama > "$T/server/.env"
     _tpv_run "$T" UM_EMBEDDING_PROVIDER=openai OPENAI_API_KEY=sk-testkey12345 -- --yes </dev/null || true)" \
  "with UM_EMBEDDING_PROVIDER=ollama."
# The way back has to bring the pinned model too: the switch drops it from .env,
# and the old provider's default model does not fit the stored memories either.
T="$TMPROOT/tpv7g"; _tpv_setup "$T"
printf '%s\n' MEM0_USER_ID=testuser UM_EMBEDDING_PROVIDER=ollama UM_EMBEDDING_MODEL=mxbai-embed-large > "$T/server/.env"
TPV_OUT=$(_tpv_run "$T" UM_EMBEDDING_PROVIDER=openai OPENAI_API_KEY=sk-testkey12345 -- --yes </dev/null) || true
assert_eq "TPV7 embeddings control: the switch drops the pin" "$(_tpv_env "$T" "UM_EMBEDDING_PROVIDER|UM_EMBEDDING_MODEL")" "UM_EMBEDDING_PROVIDER=openai  "
TPV_BACK=$(sed -n 's/.*run this again with \(UM_EMBEDDING_PROVIDER=.*\)\./\1/p' <<< "$TPV_OUT")
assert_eq "TPV7 embeddings: the way back names the model" "$TPV_BACK" "UM_EMBEDDING_PROVIDER=ollama UM_EMBEDDING_MODEL=mxbai-embed-large"
# shellcheck disable=SC2086
_tpv_run "$T" $TPV_BACK OPENAI_API_KEY=sk-testkey12345 -- --yes </dev/null >/dev/null || true
assert_eq "TPV7 embeddings: and it works" "$(_tpv_env "$T" "UM_EMBEDDING_PROVIDER|UM_EMBEDDING_MODEL")" \
  "UM_EMBEDDING_PROVIDER=ollama UM_EMBEDDING_MODEL=mxbai-embed-large "

# The documented manual setup copies .env.example, whose defaults are for OpenAI
# and whose OLLAMA_HOST used to be http://localhost:11434: never a choice, and
# never right inside the container.
for example in old new; do
  T="$TMPROOT/tpv7c-$example"; _tpv_setup "$T"
  cp "$SCRIPT_DIR/.env.example" "$T/server/.env"
  if [ "$example" = old ]; then
    sed 's|^OLLAMA_HOST=.*|OLLAMA_HOST=http://localhost:11434|' "$SCRIPT_DIR/.env.example" > "$T/server/.env"
  fi
  assert_contains "TPV7 control: the $example example pins an OpenAI model" "$(_tpv_env "$T" UM_FACTS_MODEL)" "gpt-"
  # shellcheck disable=SC2086
  _tpv_run "$T" $TPV_OLLAMA -- --yes </dev/null >/dev/null || true
  assert_eq "TPV7: choosing Ollama over a copied .env.example ($example)" "$(_tpv_env "$T" "$TPV_KEYS|UM_EMBEDDING_MODEL|UM_FACTS_MODEL")" \
    "$TPV_OLLAMA OLLAMA_HOST=http://host.docker.internal:11434 COMPOSE_PROFILES=ollama-relay   "
done

echo ""
echo "=== TPV8: a provider setting with whitespace is refused ==="
T="$TMPROOT/tpv8"; _tpv_setup "$T"
TPV_RC=0
# shellcheck disable=SC2086
TPV_OUT=$(_tpv_run "$T" $TPV_OLLAMA OLLAMA_HOST="http://gpu box:11434" -- --yes </dev/null) || TPV_RC=$?
assert_exit_nonzero "TPV8: exits non-zero" "$TPV_RC"
assert_contains "TPV8: names the setting" "$TPV_OUT" "OLLAMA_HOST contains whitespace"
assert_file_absent "TPV8: writes no .env" "$T/server/.env"

echo ""
echo "=== TPV9: --verify wants the keys of the chosen providers only ==="
for case in "ollama|ollama||✅" "openai|anthropic|OPENAI_API_KEY=sk-x|ANTHROPIC_API_KEY missing" \
            "openai|openai||OPENAI_API_KEY missing" "google|anthropic|GEMINI_API_KEY=AIzaX,UM_ANTHROPIC_API_KEY=sk-ant-x|✅  UM_VAULT_DIR, UM_ANTHROPIC_API_KEY, UM_GOOGLE_API_KEY"; do
  IFS='|' read -r embed facts keys want <<< "$case"
  T="$TMPROOT/tpv9"; rm -rf "$T"; _tpv_setup "$T"
  printf 'MEM0_USER_ID=testuser\nUM_VAULT_DIR=%s\nUM_EMBEDDING_PROVIDER=%s\nUM_SUMMARIZER_PROVIDER=%s\nUM_FACTS_PROVIDER=%s\n%s\n' \
    "$T/vault" "$embed" "$embed" "$facts" "$(echo "$keys" | tr ',' '\n')" > "$T/server/.env"
  TPV_LINE=$(_tpv_run "$T" -- --verify </dev/null | grep "env-vars" || true)
  assert_contains "TPV9: $embed + $facts, keys '${keys:-none}'" "$TPV_LINE" "$want"
  if [ "$embed" = ollama ]; then assert_not_contains "TPV9: no key is listed for Ollama" "$TPV_LINE" "API_KEY"; fi
done

echo ""
echo "=== TPV10: what the run says about Ollama ==="
T="$TMPROOT/tpv10"; _tpv_setup "$T"
printf '%s\n' MEM0_USER_ID=testuser UM_FACTS_PROVIDER=ollama OLLAMA_HOST=http://gpu-box:11434 > "$T/server/.env"
TPV_OUT=$(_tpv_run "$T" OPENAI_API_KEY=sk-testkey12345 OLLAMA_HOST=localhost -- --yes </dev/null) || true
assert_contains "TPV10: a changed address is named, old and new" "$TPV_OUT" \
  "was http://gpu-box:11434, now http://host.docker.internal:11434"
TPV_RC=0
TPV_OUT=$(_tpv_run "$T" OPENAI_API_KEY=sk-testkey12345 FAKE_HEALTH_DOWN=1 _UM_HEALTH_POLL_ATTEMPTS=1 -- --yes </dev/null) || TPV_RC=$?
assert_exit_nonzero "TPV10: a server that does not come up fails the install" "$TPV_RC"
assert_contains "TPV10: and the message names the Ollama address" "$TPV_OUT" \
  "The container looks for it at http://host.docker.internal:11434"
assert_contains "TPV10: and the relay's log" "$TPV_OUT" "docker compose logs ollama-relay-host ollama-relay"
assert_contains "TPV10: and that a first start downloads models" "$TPV_OUT" "If Ollama is still downloading"
assert_not_contains "TPV10: an address that did not change is not announced" "$TPV_OUT" "Ollama address changed"
T="$TMPROOT/tpv10b"; _tpv_setup "$T"
TPV_RC=0
TPV_OUT=$(_tpv_run "$T" OPENAI_API_KEY=sk-testkey12345 FAKE_RM_RC=1 -- --yes </dev/null) || TPV_RC=$?
assert_exit_zero "TPV10: a relay that cannot be removed does not fail the install" "$TPV_RC"
assert_contains "TPV10: but is reported, with the command" "$TPV_OUT" \
  "docker compose --profile ollama-relay rm -sf ollama-relay-host ollama-relay"

# ─── TPTY: a hidden prompt hides what is typed, on a real terminal ───────────
# read -s only does anything on a terminal, and every other case here feeds
# stdin from a pipe, so nothing noticed if a key prompt lost it. These cases run
# the install on a pty and type the answers at the prompts: a terminal echoes
# what is typed, so an answer shows up in what the terminal printed unless the
# prompt turned echo off.
# Windows' Python has no pty module; CI's Linux and macOS runners run these, and
# there a missing module fails the case instead of skipping it.
echo ""
echo "=== TPTY: the key prompts hide what is typed on a terminal ==="
cat > "$TMPROOT/pty-drive.py" <<'PY'
# pty-drive.py <transcript> <prompt> <answer> [<prompt> <answer>...] -- <command...>
# Runs <command> on a new terminal, types each <answer> once its <prompt> has been
# printed, writes all the terminal printed to <transcript>, and exits with the
# command's status (125 if a prompt never came, 124 if the command hung).
import os, pty, select, signal, sys, termios, time

args = sys.argv[1:]
sep = args.index('--')
transcript, pairs, command = args[0], args[1:sep], args[sep + 1:]
steps = list(zip(pairs[::2], pairs[1::2]))

pid, fd = pty.fork()
if pid == 0:
    os.execvp(command[0], command)


def echo_on():
    try:
        return bool(termios.tcgetattr(fd)[3] & termios.ECHO)
    except termios.error:
        return True


def settle():
    # A hidden prompt prints, then turns echo off. Typing in that gap would echo
    # for a reason that has nothing to do with the prompt, so give it the chance.
    end = time.time() + 2
    while echo_on() and time.time() < end:
        time.sleep(0.05)


def save():
    with open(transcript, 'wb') as out:
        out.write(seen)


seen = b''
searched = 0
deadline = time.time() + 120
while True:
    if time.time() > deadline:
        os.kill(pid, signal.SIGKILL)
        save()
        sys.exit(124)
    ready, _, _ = select.select([fd], [], [], 0.2)
    if ready:
        try:
            chunk = os.read(fd, 4096)
        except OSError:  # Linux: EIO once the command's side has closed
            break
        if not chunk:
            break
        seen += chunk
    if steps:
        at = seen.find(steps[0][0].encode(), searched)
        if at >= 0:
            searched = at + len(steps[0][0])
            settle()
            os.write(fd, steps.pop(0)[1].encode() + b'\n')

_, status = os.waitpid(pid, 0)
save()
if steps:
    sys.stderr.write('prompt never came: %s\n' % steps[0][0])
    sys.exit(125)
sys.exit(os.WEXITSTATUS(status) if os.WIFEXITED(status) else 128 + os.WTERMSIG(status))
PY
# _tpty_run <dir>: the install from <dir> on a terminal. This curl rejects the
# first key, so both hidden prompts come up: the key, then its re-entry. Sets
# TPTY_RC and TPTY_SEEN (all the terminal printed).
_tpty_run() {
  local t="$1"
  TPTY_RC=0
  python3 "$TMPROOT/pty-drive.py" "$t/transcript" \
    "OpenAI API key (input hidden)" "sk-HIDDEN-FIRST" \
    "Memory namespace" "VISIBLE-NS" \
    "UM_OPENAI_API_KEY (input hidden)" "sk-HIDDEN-SECOND" \
    "[Y/n]" "n" \
    -- env PATH="$t/bin:$PATH" _UM_REPO_ROOT="$REPO_ROOT" OPENAI_API_KEY= UM_OPENAI_API_KEY= MEM0_USER_ID= \
    MEM0_MCP_PORT=6335 UM_VAULT_DIR="$t/vault" CLAUDE_PLUGINS_DIR="$t/plugins" SHELL=/bin/bash HOME="$t/home" \
    bash "$t/server/install.sh" </dev/null > "$t/drive.out" 2>&1 || TPTY_RC=$?
  TPTY_SEEN=$(cat "$t/transcript" 2>/dev/null || true)
}
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    echo "  SKIP: TPTY (no pty for Windows' Python; CI's Linux and macOS runners run it)"
    ;;
  *)
    T="$TMPROOT/tpty"; _teof_setup "$T" 401; _teof_curl_rejects_first "$T"
    _tpty_run "$T"
    assert_exit_zero "TPTY: the install finishes" "$TPTY_RC"
    if [ "$TPTY_RC" -ne 0 ]; then cat "$T/drive.out"; printf '%s\n' "$TPTY_SEEN" | tail -20; fi
    assert_eq "TPTY: the re-entered key reached .env" "$(grep -E '^UM_OPENAI_API_KEY=' "$T/server/.env")" "UM_OPENAI_API_KEY=sk-HIDDEN-SECOND"
    # Without this the two below could pass on a terminal that echoes nothing.
    assert_contains "TPTY: a plain prompt's answer shows" "$TPTY_SEEN" "VISIBLE-NS"
    assert_not_contains "TPTY: the key prompt hides what is typed" "$TPTY_SEEN" "sk-HIDDEN-FIRST"
    assert_not_contains "TPTY: the 401 re-entry hides what is typed" "$TPTY_SEEN" "sk-HIDDEN-SECOND"

    # The same run with -s taken out of _um_read: the cases above must be able to
    # fail. If this sed stops matching, this case says so.
    T="$TMPROOT/tpty-control"; _teof_setup "$T" 401; _teof_curl_rejects_first "$T"
    sed 's/read -r \${_um_hide:+"\$_um_hide"}/read -r/' "$INSTALL_SH" > "$T/server/install.sh"
    if cmp -s "$INSTALL_SH" "$T/server/install.sh"; then
      fail_test "TPTY control: takes -s out of _um_read" "the sed no longer matches install.sh"
    else
      _tpty_run "$T"
      assert_contains "TPTY control: without -s the key shows" "$TPTY_SEEN" "sk-HIDDEN-FIRST"
      assert_contains "TPTY control: without -s the re-entered key shows" "$TPTY_SEEN" "sk-HIDDEN-SECOND"
    fi
    ;;
esac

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
