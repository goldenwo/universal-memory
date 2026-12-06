#!/usr/bin/env bash
# install-plugin-copilot.test.sh — tests for installer/install-plugin-copilot.sh
#
# The installer registers this repository as a GitHub Copilot marketplace and
# installs universal-memory from it. A fake `copilot` on PATH records every
# call; no network, no real Copilot home. The fake answers `plugin marketplace
# list` and `plugin list` with the lines Copilot CLI 1.0.83 prints (measured
# 2026-12-03 against an isolated COPILOT_HOME).
#
# Every case sets PATH, HOME, COPILOT_HOME and LOCALAPPDATA to temp folders, so
# the real `copilot` and ~/.copilot are out of reach.
#
# Run: bash installer/install-plugin-copilot.test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null || dirname "$SCRIPT_DIR")"

# shellcheck source=installer/lib/test-harness.sh
source "$REPO_ROOT/installer/lib/test-harness.sh"
PLUGIN_COPILOT_SH="$SCRIPT_DIR/install-plugin-copilot.sh"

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
  if [ "$got" = "$want" ]; then pass "$name"; else fail_test "$name" "got [$got], want [$want]"; fi
}
assert_contains() {
  local name="$1" haystack="$2" needle="$3"
  if [[ "$haystack" == *"$needle"* ]]; then pass "$name"; else fail_test "$name" "expected to contain '$needle'"; fi
}
assert_not_contains() {
  local name="$1" haystack="$2" needle="$3"
  if [[ "$haystack" != *"$needle"* ]]; then pass "$name"; else fail_test "$name" "should NOT contain '$needle'"; fi
}
assert_absent() {
  local name="$1" file="$2"
  if [ ! -e "$file" ] && [ ! -L "$file" ]; then pass "$name"; else fail_test "$name" "unexpectedly present: $file"; fi
}
assert_exit_zero() {
  local name="$1" code="$2"
  if [ "$code" -eq 0 ]; then pass "$name"; else fail_test "$name" "exit code $code (expected 0)"; fi
}
assert_exit_nonzero() {
  local name="$1" code="$2"
  if [ "$code" -ne 0 ]; then pass "$name"; else fail_test "$name" "exit 0 (expected non-zero)"; fi
}

TMPROOT=$(mktemp -d)
trap 'rm -rf "$TMPROOT"' EXIT

# make_fakecopilot <dir> — a fake `copilot` that appends
# "<argv>|COPILOT_HOME=<value>" to <dir>/copilot.calls. State lives in
# <dir>/state: a file `mkt` holding the registered marketplace's listing
# ("GitHub: owner/repo" or "Local: <path>") and a file `installed`.
# Exit codes per step: UM_TEST_COP_<STEP>_RC (MKT_ADD, MKT_UPDATE, MKT_REMOVE,
# MKT_LIST, INSTALL, UNINSTALL, LIST), default 0. UM_TEST_COP_READ_STDIN=1
# makes every call read stdin to its end first.
make_fakecopilot() {
  local dest="$1"
  mkdir -p "$dest/state"
  cat > "$dest/copilot" <<FAKE
#!/usr/bin/env bash
printf '%s|COPILOT_HOME=%s\n' "\$*" "\${COPILOT_HOME:-}" >> "$dest/copilot.calls"
[ "\${UM_TEST_COP_READ_STDIN:-0}" = 1 ] && cat >/dev/null
st="$dest/state"
case "\$*" in
  "plugin marketplace list")
    rc="\${UM_TEST_COP_MKT_LIST_RC:-0}"; [ "\$rc" -eq 0 ] || exit "\$rc"
    echo "Included with GitHub Copilot:"
    echo "  ◆ copilot-plugins (GitHub: github/copilot-plugins)"
    echo "  ◆ awesome-copilot (GitHub: github/awesome-copilot)"
    if [ -f "\$st/mkt" ]; then
      echo ""
      echo "Registered marketplaces:"
      echo "  • universal-memory (\$(cat "\$st/mkt"))"
    fi
    exit 0 ;;
  "plugin marketplace add "*)
    rc="\${UM_TEST_COP_MKT_ADD_RC:-0}"; [ "\$rc" -eq 0 ] || exit "\$rc"
    if [ -f "\$st/mkt" ]; then echo "Marketplace already registered" >&2; exit 1; fi
    src="\$4"
    if [ -d "\$src" ]; then printf 'Local: %s' "\$src" > "\$st/mkt"; else printf 'GitHub: %s' "\$src" > "\$st/mkt"; fi
    exit 0 ;;
  "plugin marketplace update universal-memory") exit "\${UM_TEST_COP_MKT_UPDATE_RC:-0}" ;;
  "plugin marketplace remove universal-memory")
    rc="\${UM_TEST_COP_MKT_REMOVE_RC:-0}"; [ "\$rc" -eq 0 ] || exit "\$rc"
    rm -f "\$st/mkt"; exit 0 ;;
  "plugin uninstall universal-memory")
    rc="\${UM_TEST_COP_UNINSTALL_RC:-0}"; [ "\$rc" -eq 0 ] || exit "\$rc"
    rm -f "\$st/installed"; exit 0 ;;
  "plugin install universal-memory@universal-memory")
    rc="\${UM_TEST_COP_INSTALL_RC:-0}"; [ "\$rc" -eq 0 ] || exit "\$rc"
    : > "\$st/installed"; echo "Installed 2 skills"; exit 0 ;;
  "plugin list")
    rc="\${UM_TEST_COP_LIST_RC:-0}"; [ "\$rc" -eq 0 ] || exit "\$rc"
    if [ -n "\${UM_TEST_COP_LIST_TEXT:-}" ]; then
      printf '%s\n' "\$UM_TEST_COP_LIST_TEXT"
    elif [ "\${UM_TEST_COP_LIST_OTHER_FORMAT:-0}" = 1 ]; then
      echo "PLUGIN            VERSION  STATE"
      echo "universal-memory  1.31.1   on"
    elif [ -f "\$st/installed" ] && [ "\${UM_TEST_COP_LIST_HIDES:-0}" != 1 ]; then
      echo "Installed plugins:"
      echo "  • universal-memory@universal-memory (v1.31.1) (enabled)"
    else
      echo "No plugins installed."
    fi
    exit 0 ;;
esac
exit 0
FAKE
  chmod +x "$dest/copilot"
}

# calls_of <dir> — the recorded argv lines, without the COPILOT_HOME field.
calls_of() { cut -d'|' -f1 "$1/copilot.calls" 2>/dev/null || true; }

# new_case <name> — a temp HOME (with ~/.um/endpoint), COPILOT_HOME and
# LOCALAPPDATA; sets T.
new_case() {
  T="$TMPROOT/$1"
  mkdir -p "$T/home/.um" "$T/copilothome" "$T/localappdata" "$T/bin"
  printf 'http://127.0.0.1:6335\n' > "$T/home/.um/endpoint"
}

# make_checkout <dir> — a folder shaped like a checkout of this repository.
make_checkout() { mkdir -p "$1/.claude-plugin"; printf '{"name":"universal-memory"}\n' > "$1/.claude-plugin/marketplace.json"; }

# in_dir <dir> <command...> — run a command from another working directory.
# shellcheck disable=SC2317,SC2329  # invoked indirectly through _tx_capture
in_dir() { (cd "$1" && shift && "$@"); }

# run_cop [env_var=val ...] — the installer with the fake first on PATH.
# shellcheck disable=SC2317,SC2329  # invoked indirectly through _tx_capture
run_cop() {
  env PATH="$T/bin:/usr/bin:/bin" HOME="$T/home" COPILOT_HOME="$T/copilothome" LOCALAPPDATA="$T/localappdata" \
    "$@" bash "$PLUGIN_COPILOT_SH" --yes 2>&1
}
copilot_on_system_path() { PATH="/usr/bin:/bin" command -v copilot >/dev/null 2>&1; }

# Where a local folder source is shown to Copilot.
native() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi; }

# ─── N1: fresh host ──────────────────────────────────────────────────────────
echo ""
echo "=== N1: fresh host: marketplace add, install, list ==="
new_case n1; make_fakecopilot "$T/bin"
_tx_capture N1 run_cop
_dump_on_fail N1
assert_exit_zero "N1: exits 0" "$TX_EXIT_N1"
assert_eq "N1: list marketplaces, add, install, list plugins — in that order" "$(calls_of "$T/bin")" \
"plugin marketplace list
plugin marketplace add goldenwo/universal-memory
plugin install universal-memory@universal-memory
plugin list"
assert_contains "N1: says it is installed, with the version" "$TX_OUT_N1" "universal-memory@universal-memory (v1.31.1)"
assert_not_contains "N1: no endpoint warning when ~/.um/endpoint exists" "$TX_OUT_N1" "No server address is saved yet"
assert_absent "N1: no ~/.copilot under HOME" "$T/home/.copilot"

# ─── N2: re-run takes the upgrade path ───────────────────────────────────────
# A repeat `marketplace add` fails "already registered", so a re-run updates
# the marketplace and installs again (measured 2026-12-03).
echo ""
echo "=== N2: re-run: marketplace update, then install ==="
new_case n2; make_fakecopilot "$T/bin"
_tx_capture N2a run_cop
: > "$T/bin/copilot.calls"
_tx_capture N2 run_cop
_dump_on_fail N2
assert_exit_zero "N2: exits 0" "$TX_EXIT_N2"
assert_eq "N2: list, update, install, list" "$(calls_of "$T/bin")" \
"plugin marketplace list
plugin marketplace update universal-memory
plugin install universal-memory@universal-memory
plugin list"

# ─── N2B: a different source is registered — switch it ───────────────────────
echo ""
echo "=== N2B: another source registered: uninstall, remove, add, install ==="
new_case n2b; make_fakecopilot "$T/bin"
printf 'Local: C:\\somewhere\\else' > "$T/bin/state/mkt"; : > "$T/bin/state/installed"
_tx_capture N2B run_cop
_dump_on_fail N2B
assert_exit_zero "N2B: exits 0" "$TX_EXIT_N2B"
assert_eq "N2B: the switch, in order" "$(calls_of "$T/bin")" \
"plugin marketplace list
plugin uninstall universal-memory
plugin marketplace remove universal-memory
plugin marketplace add goldenwo/universal-memory
plugin install universal-memory@universal-memory
plugin list"
assert_contains "N2B: says which source it replaced" "$TX_OUT_N2B" 'C:\somewhere\else'

# ─── N2D: the same GitHub repository written as a URL is not a switch ────────
echo ""
echo "=== N2D: source given as a GitHub URL, registered as owner/repo: update, no switch ==="
for url in https://github.com/goldenwo/universal-memory https://github.com/goldenwo/universal-memory.git; do
  new_case n2d; make_fakecopilot "$T/bin"
  printf 'GitHub: goldenwo/universal-memory' > "$T/bin/state/mkt"; : > "$T/bin/state/installed"
  _tx_capture N2D run_cop UM_PLUGIN_MARKETPLACE="$url"
  _dump_on_fail N2D
  assert_exit_zero "N2D: $url exits 0" "$TX_EXIT_N2D"
  assert_eq "N2D: $url updates, never removes" "$(calls_of "$T/bin")" \
"plugin marketplace list
plugin marketplace update universal-memory
plugin install universal-memory@universal-memory
plugin list"
  rm -rf "$T"
done

# ─── N2C: a failing marketplace update only warns ────────────────────────────
echo ""
echo "=== N2C: marketplace update fails: warn, install from the copy on disk ==="
new_case n2c; make_fakecopilot "$T/bin"
printf 'GitHub: goldenwo/universal-memory' > "$T/bin/state/mkt"
_tx_capture N2C run_cop UM_TEST_COP_MKT_UPDATE_RC=1
assert_exit_zero "N2C: exits 0" "$TX_EXIT_N2C"
assert_contains "N2C: warns about the update" "$TX_OUT_N2C" "copilot plugin marketplace update universal-memory failed"
assert_contains "N2C: install still runs" "$(calls_of "$T/bin")" "plugin install universal-memory@universal-memory"

# ─── N3: a failing marketplace add ───────────────────────────────────────────
echo ""
echo "=== N3: marketplace add fails ==="
new_case n3; make_fakecopilot "$T/bin"
_tx_capture N3 run_cop UM_TEST_COP_MKT_ADD_RC=1
assert_exit_nonzero "N3: non-zero exit" "$TX_EXIT_N3"
assert_contains "N3: gives the command to re-run" "$TX_OUT_N3" "copilot plugin marketplace add goldenwo/universal-memory"
assert_not_contains "N3: no install after a failed add" "$(calls_of "$T/bin")" "plugin install"

# ─── N3B: a failing marketplace remove (source switch) ───────────────────────
echo ""
echo "=== N3B: marketplace remove fails during a source switch ==="
new_case n3b; make_fakecopilot "$T/bin"
printf 'GitHub: someone/fork' > "$T/bin/state/mkt"
_tx_capture N3B run_cop UM_TEST_COP_MKT_REMOVE_RC=1
assert_exit_nonzero "N3B: non-zero exit" "$TX_EXIT_N3B"
assert_contains "N3B: gives the command to re-run" "$TX_OUT_N3B" "copilot plugin marketplace remove universal-memory"
assert_not_contains "N3B: no add after a failed remove" "$(calls_of "$T/bin")" "plugin marketplace add"

# ─── N3C-N3E: a marketplace list that fails; an add that fails mid-switch ─────
echo ""
echo "=== N3C: marketplace list fails, universal-memory already registered: install anyway ==="
new_case n3c; make_fakecopilot "$T/bin"
printf 'GitHub: goldenwo/universal-memory' > "$T/bin/state/mkt"; : > "$T/bin/state/installed"
_tx_capture N3C run_cop UM_TEST_COP_MKT_LIST_RC=1
_dump_on_fail N3C
assert_exit_zero "N3C: exits 0" "$TX_EXIT_N3C"
assert_contains "N3C: the install still ran" "$(calls_of "$T/bin")" "plugin install universal-memory@universal-memory"
assert_not_contains "N3C: never removes on an unread list" "$(calls_of "$T/bin")" "plugin marketplace remove"
assert_contains "N3C: the add was still tried" "$(calls_of "$T/bin")" "plugin marketplace add goldenwo/universal-memory"
assert_contains "N3C: says the list failed" "$TX_OUT_N3C" "copilot plugin marketplace list failed"
echo ""
echo "=== N3D: marketplace list fails, nothing registered: add, install ==="
new_case n3d; make_fakecopilot "$T/bin"
_tx_capture N3D run_cop UM_TEST_COP_MKT_LIST_RC=1
_dump_on_fail N3D
assert_exit_zero "N3D: exits 0" "$TX_EXIT_N3D"
assert_eq "N3D: add, install, list" "$(calls_of "$T/bin")" \
"plugin marketplace list
plugin marketplace add goldenwo/universal-memory
plugin install universal-memory@universal-memory
plugin list"
echo ""
echo "=== N3E: add fails after a switch removed the old source: says how to put it back ==="
new_case n3e; make_fakecopilot "$T/bin"
printf 'GitHub: someone/fork' > "$T/bin/state/mkt"
_tx_capture N3E run_cop UM_TEST_COP_MKT_ADD_RC=1
assert_exit_nonzero "N3E: non-zero exit" "$TX_EXIT_N3E"
assert_contains "N3E: names the removed source and how to restore it" "$TX_OUT_N3E" "copilot plugin marketplace add someone/fork"

# ─── N4: a failing install ───────────────────────────────────────────────────
echo ""
echo "=== N4: plugin install fails ==="
new_case n4; make_fakecopilot "$T/bin"
_tx_capture N4 run_cop UM_TEST_COP_INSTALL_RC=1
assert_exit_nonzero "N4: non-zero exit" "$TX_EXIT_N4"
assert_contains "N4: gives the command to re-run" "$TX_OUT_N4" "copilot plugin install universal-memory@universal-memory"
assert_not_contains "N4: no success claim" "$TX_OUT_N4" "GitHub Copilot plugin installed"

# ─── N4B: install says yes, the list says no ─────────────────────────────────
echo ""
echo "=== N4B: plugin list does not show it after a successful install ==="
new_case n4b; make_fakecopilot "$T/bin"
_tx_capture N4B run_cop UM_TEST_COP_LIST_HIDES=1
assert_exit_nonzero "N4B: non-zero exit" "$TX_EXIT_N4B"
assert_contains "N4B: says the list does not show it" "$TX_OUT_N4B" "does not show universal-memory"

# ─── N4C/N4D: a list this script cannot read is said, not failed ─────────────
# install.sh runs under set -e: a false failure here stops the rest of the
# install, so only a list that answers "not installed" fails.
echo ""
echo "=== N4C: plugin list itself fails after a successful install ==="
new_case n4c; make_fakecopilot "$T/bin"
_tx_capture N4C run_cop UM_TEST_COP_LIST_RC=1
_dump_on_fail N4C
assert_exit_zero "N4C: exits 0" "$TX_EXIT_N4C"
assert_contains "N4C: says it could not confirm" "$TX_OUT_N4C" "Could not confirm it"
assert_not_contains "N4C: does not claim the list hides it" "$TX_OUT_N4C" "does not show universal-memory"
echo ""
echo "=== N4D: plugin list prints a format this script does not know ==="
new_case n4d; make_fakecopilot "$T/bin"
_tx_capture N4D run_cop UM_TEST_COP_LIST_OTHER_FORMAT=1
_dump_on_fail N4D
assert_exit_zero "N4D: exits 0" "$TX_EXIT_N4D"
assert_contains "N4D: says it could not confirm" "$TX_OUT_N4D" "Could not confirm it"
echo ""
echo "=== N4E: only other plugins listed: a failure ==="
new_case n4e; make_fakecopilot "$T/bin"
_tx_capture N4E run_cop UM_TEST_COP_LIST_TEXT="Installed plugins:
  • other-plugin@awesome-copilot (v2.0.0) (enabled)"
assert_exit_nonzero "N4E: non-zero exit" "$TX_EXIT_N4E"
assert_contains "N4E: says the list does not show it" "$TX_OUT_N4E" "does not show universal-memory"
echo ""
echo "=== N4F: our entry in a shape this script does not know: unknown, not a failure ==="
new_case n4f; make_fakecopilot "$T/bin"
_tx_capture N4F run_cop UM_TEST_COP_LIST_TEXT="Installed plugins:
  • universal-memory@universal-memory@1.31.1 (enabled)"
_dump_on_fail N4F
assert_exit_zero "N4F: exits 0" "$TX_EXIT_N4F"
assert_contains "N4F: says it could not confirm" "$TX_OUT_N4F" "Could not confirm it"
echo ""
echo "=== N4G: an address in a header is not a plugin entry ==="
new_case n4g; make_fakecopilot "$T/bin"
_tx_capture N4G run_cop UM_TEST_COP_LIST_TEXT="Signed in as me@example.com (personal)"
_dump_on_fail N4G
assert_exit_zero "N4G: exits 0" "$TX_EXIT_N4G"
assert_contains "N4G: says it could not confirm" "$TX_OUT_N4G" "Could not confirm it"
echo ""
echo "=== N4H: the plugin is listed but disabled: said, with the enable command ==="
new_case n4h; make_fakecopilot "$T/bin"
_tx_capture N4H run_cop UM_TEST_COP_LIST_TEXT="Installed plugins:
  • universal-memory@universal-memory (v1.31.1) (disabled)"
_dump_on_fail N4H
assert_exit_zero "N4H: exits 0" "$TX_EXIT_N4H"
assert_contains "N4H: gives the enable command" "$TX_OUT_N4H" "copilot plugin enable universal-memory@universal-memory"
assert_not_contains "N4H: does not say it takes effect" "$TX_OUT_N4H" "It takes effect in the next copilot session"
assert_not_contains "N4H: never enables it itself" "$(calls_of "$T/bin")" "plugin enable"
# The bullet is UTF-8 bytes; a Latin-1 locale reads its first byte as a letter.
# (Has teeth where the locale exists; elsewhere it runs as C and passes.)
new_case n4i; make_fakecopilot "$T/bin"
_tx_capture N4I run_cop LC_ALL=en_US.ISO-8859-1 UM_TEST_COP_LIST_TEXT="Installed plugins:
  • universal-memory@universal-memory (v1.31.1) (disabled)"
_dump_on_fail N4I
assert_exit_zero "N4I: Latin-1 locale exits 0" "$TX_EXIT_N4I"
assert_contains "N4I: Latin-1 locale still reads the entry" "$TX_OUT_N4I" "copilot plugin enable universal-memory@universal-memory"

# ─── N5: Copilot absent ──────────────────────────────────────────────────────
echo ""
echo "=== N5: no copilot and no Copilot home: skip ==="
new_case n5; rmdir "$T/copilothome"
if copilot_on_system_path; then
  pass "N5: skipped (a copilot CLI lives in /usr/bin or /bin on this machine)"
else
  _tx_capture N5 run_cop
  assert_exit_zero "N5: exits 0" "$TX_EXIT_N5"
  assert_contains "N5: one info line" "$TX_OUT_N5" "GitHub Copilot CLI not detected"
  assert_absent "N5: no Copilot home created" "$T/copilothome"
fi

# ─── N6: Copilot home present, CLI missing ───────────────────────────────────
echo ""
echo "=== N6: Copilot home present, copilot CLI missing ==="
new_case n6
if copilot_on_system_path; then
  pass "N6: skipped (a copilot CLI lives in /usr/bin or /bin on this machine)"
else
  _tx_capture N6 run_cop
  assert_exit_zero "N6: exits 0" "$TX_EXIT_N6"
  assert_contains "N6: names marketplace add" "$TX_OUT_N6" "copilot plugin marketplace add goldenwo/universal-memory"
  assert_contains "N6: names plugin install" "$TX_OUT_N6" "copilot plugin install universal-memory@universal-memory"
fi

# ─── N7: a local folder as the marketplace ───────────────────────────────────
echo ""
echo "=== N7: UM_PLUGIN_MARKETPLACE is a local folder ==="
new_case n7; make_fakecopilot "$T/bin"; make_checkout "$T/checkout"
SRC_N7=$(native "$T/checkout")
_tx_capture N7 run_cop UM_PLUGIN_MARKETPLACE="$T/checkout"
_dump_on_fail N7
assert_exit_zero "N7: exits 0" "$TX_EXIT_N7"
assert_eq "N7: the folder (native form) is the source; no update for a live folder" "$(calls_of "$T/bin")" \
"plugin marketplace list
plugin marketplace add $SRC_N7
plugin install universal-memory@universal-memory
plugin list"
: > "$T/bin/copilot.calls"
_tx_capture N7B run_cop UM_PLUGIN_MARKETPLACE="$T/checkout"
assert_eq "N7: a re-run on the same folder neither updates nor switches" "$(calls_of "$T/bin")" \
"plugin marketplace list
plugin install universal-memory@universal-memory
plugin list"

# ─── N7C: a relative folder is handed over, and compared, as absolute ────────
echo ""
echo "=== N7C: UM_PLUGIN_MARKETPLACE is a relative folder ==="
new_case n7c; make_fakecopilot "$T/bin"; make_checkout "$T/checkout"
SRC_N7C=$(native "$T/checkout")
_tx_capture N7C in_dir "$T" run_cop UM_PLUGIN_MARKETPLACE=checkout
_dump_on_fail N7C
assert_exit_zero "N7C: exits 0" "$TX_EXIT_N7C"
assert_contains "N7C: the absolute folder is the source" "$(calls_of "$T/bin")" "plugin marketplace add $SRC_N7C"
: > "$T/bin/copilot.calls"
_tx_capture N7D in_dir "$T" run_cop UM_PLUGIN_MARKETPLACE=checkout
assert_eq "N7C: a re-run from the same folder neither updates nor switches" "$(calls_of "$T/bin")" \
"plugin marketplace list
plugin install universal-memory@universal-memory
plugin list"
# An exported CDPATH makes cd print its target and may take it elsewhere.
new_case n7e; make_fakecopilot "$T/bin"; make_checkout "$T/checkout"; make_checkout "$T/elsewhere/checkout"
SRC_N7E=$(native "$T/checkout")
_tx_capture N7E in_dir "$T" run_cop CDPATH="$T/elsewhere:." UM_PLUGIN_MARKETPLACE=checkout
_dump_on_fail N7E
assert_exit_zero "N7E: exits 0 with CDPATH exported" "$TX_EXIT_N7E"
assert_eq "N7E: the folder tested is the folder added, on one line" "$(calls_of "$T/bin" | grep '^plugin marketplace add')" "plugin marketplace add $SRC_N7E"

# ─── N7F/N7G: only an explicit, real checkout is ever a local source ─────────
# The default goldenwo/universal-memory is a GitHub repository even when a folder
# of that name sits in the directory the installer is run from: a planted one
# would otherwise get its hooks run in every Copilot session.
echo ""
echo "=== N7F: a goldenwo/universal-memory folder in the working directory is ignored ==="
new_case n7f; make_fakecopilot "$T/bin"; make_checkout "$T/goldenwo/universal-memory"
printf 'GitHub: goldenwo/universal-memory' > "$T/bin/state/mkt"; : > "$T/bin/state/installed"
_tx_capture N7F in_dir "$T" run_cop
_dump_on_fail N7F
assert_exit_zero "N7F: exits 0" "$TX_EXIT_N7F"
assert_eq "N7F: the GitHub marketplace is updated, never switched" "$(calls_of "$T/bin")" \
"plugin marketplace list
plugin marketplace update universal-memory
plugin install universal-memory@universal-memory
plugin list"
echo ""
echo "=== N7G: an explicit folder that is not a checkout: refused before any change ==="
new_case n7g; make_fakecopilot "$T/bin"; mkdir -p "$T/notacheckout"
printf 'GitHub: goldenwo/universal-memory' > "$T/bin/state/mkt"; : > "$T/bin/state/installed"
_tx_capture N7G run_cop UM_PLUGIN_MARKETPLACE="$T/notacheckout"
assert_exit_nonzero "N7G: non-zero exit" "$TX_EXIT_N7G"
assert_contains "N7G: says why" "$TX_OUT_N7G" ".claude-plugin/marketplace.json"
assert_eq "N7G: copilot was never called" "$(calls_of "$T/bin")" ""
echo ""
echo "=== N7H: cygpath fails on a local folder: refused before any change ==="
new_case n7h; make_fakecopilot "$T/bin"; make_checkout "$T/checkout"
printf '#!/usr/bin/env bash\nexit 1\n' > "$T/bin/cygpath"; chmod +x "$T/bin/cygpath"
_tx_capture N7H run_cop UM_PLUGIN_MARKETPLACE="$T/checkout"
assert_exit_nonzero "N7H: non-zero exit" "$TX_EXIT_N7H"
assert_contains "N7H: says why" "$TX_OUT_N7H" "cygpath could not convert"
assert_eq "N7H: copilot was never called" "$(calls_of "$T/bin")" ""

# ─── N8: a copilot that reads stdin returns at once ──────────────────────────
echo ""
echo "=== N8: every copilot call reads /dev/null ==="
new_case n8; make_fakecopilot "$T/bin"
# Through a pipe that never closes: a call reading the installer's stdin would
# wait for ever; timeout(1) ends it at 20 s. macOS has no timeout: there a perl
# alarm that survives exec does the same (POSIX keeps it; MSYS does not, which
# is why timeout comes first).
if command -v timeout >/dev/null 2>&1; then
  N8_LIMIT=(timeout 20)
else
  N8_LIMIT=(perl -e 'alarm shift; exec @ARGV' 20)
fi
# shellcheck disable=SC2016  # $1, $2 and ${@:3} expand in the inner bash
_tx_capture N8 bash -c 'sleep 60 | "${@:3}" env PATH="$1/bin:/usr/bin:/bin" HOME="$1/home" COPILOT_HOME="$1/copilothome" LOCALAPPDATA="$1/localappdata" UM_TEST_COP_READ_STDIN=1 bash "$2" --yes' _ "$T" "$PLUGIN_COPILOT_SH" "${N8_LIMIT[@]}"
assert_exit_zero "N8: exits 0, not killed by the timeout" "$TX_EXIT_N8"

# ─── N9: no ~/.um/endpoint ───────────────────────────────────────────────────
echo ""
echo "=== N9: no ~/.um/endpoint: warn, install anyway ==="
new_case n9; make_fakecopilot "$T/bin"; rm -f "$T/home/.um/endpoint"
_tx_capture N9 run_cop
assert_exit_zero "N9: exits 0" "$TX_EXIT_N9"
assert_contains "N9: the warning" "$TX_OUT_N9" "No server address is saved yet (~/.um/endpoint is missing)"
assert_contains "N9: the install still ran" "$(calls_of "$T/bin")" "plugin install universal-memory@universal-memory"

# ─── N9B: HOME unset, COPILOT_HOME set: the install completes ────────────────
echo ""
echo "=== N9B: HOME unset with COPILOT_HOME set ==="
new_case n9b; make_fakecopilot "$T/bin"
_tx_capture N9B env -u HOME PATH="$T/bin:/usr/bin:/bin" COPILOT_HOME="$T/copilothome" LOCALAPPDATA="$T/localappdata" bash "$PLUGIN_COPILOT_SH" --yes
_dump_on_fail N9B
assert_exit_zero "N9B: exits 0" "$TX_EXIT_N9B"
assert_not_contains "N9B: no unbound-variable error" "$TX_OUT_N9B" "unbound variable"

# ─── N10: the caller's COPILOT_HOME reaches copilot unchanged ────────────────
echo ""
echo "=== N10: COPILOT_HOME passed through ==="
new_case n10; make_fakecopilot "$T/bin"
_tx_capture N10 run_cop
homes=$(cut -d"|" -f2 "$T/bin/copilot.calls" 2>/dev/null | sort -u || true)
assert_eq "N10: every call saw the caller's COPILOT_HOME" "$homes" "COPILOT_HOME=$T/copilothome"
new_case n10b; make_fakecopilot "$T/bin"
_tx_capture N10B env -u COPILOT_HOME PATH="$T/bin:/usr/bin:/bin" HOME="$T/home" LOCALAPPDATA="$T/localappdata" bash "$PLUGIN_COPILOT_SH" --yes
homes=$(cut -d"|" -f2 "$T/bin/copilot.calls" 2>/dev/null | sort -u || true)
assert_eq "N10: unset stays unset (the installer never sets it)" "$homes" "COPILOT_HOME="

echo ""
echo "Results: $PASS passed, $FAIL failed"
if [ "$FAIL" -gt 0 ]; then
  echo "Failed tests:"
  for f in "${FAILURES[@]}"; do echo "  - $f"; done
  exit 1
fi
exit 0
