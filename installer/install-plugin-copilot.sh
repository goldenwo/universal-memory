#!/usr/bin/env bash
# install-plugin-copilot.sh — GitHub Copilot CLI plugin installer (#410)
#
# Copilot installs plugins from a marketplace, and this repository's marketplace
# (.claude-plugin/marketplace.json) serves the same plugin folder Claude Code
# gets. Copilot reads that folder's .github/plugin/plugin.json, whose hooks are
# hooks/copilot-hooks.json. This runs the two commands the README gives:
#   copilot plugin marketplace add goldenwo/universal-memory
#   copilot plugin install universal-memory@universal-memory
# and moves an existing install forward. Copilot CLI 1.0.83, measured
# 2026-12-03 against an isolated COPILOT_HOME:
#   - a repeat `marketplace add` fails ("already registered") whatever the
#     source, so the registered marketplaces are read first;
#   - an upgrade is `marketplace update` then `install` again (install is
#     repeatable);
#   - a local-folder marketplace is loaded live and has nothing to update;
#   - switching source takes `plugin uninstall`, `marketplace remove`, `add`.
# Nothing is asked of the user afterwards: Copilot runs a plugin's hooks with
# no approval step.
#
# Every copilot call reads /dev/null, not this script's stdin: under the
# installer's dispatcher stdin may be a pipe that never closes.
#
# Usage:
#   bash installer/install-plugin-copilot.sh [--yes]
#
# Environment overrides:
#   UM_PLUGIN_MARKETPLACE  Marketplace source (default goldenwo/universal-memory;
#                          a local checkout folder works too, loaded live; it
#                          must hold .claude-plugin/marketplace.json)
#   COPILOT_HOME           Copilot's home (default ~/.copilot), as Copilot reads
#                          it. Passed through; never set here.

set -euo pipefail

info()  { printf '\033[1;34m[install-plugin-copilot]\033[0m %s\n' "$*"; }
ok()    { printf '\033[1;32m[install-plugin-copilot]\033[0m %s\n' "$*"; }
warn()  { printf '\033[1;33m[install-plugin-copilot]\033[0m %s\n' "$*"; }
fail()  { printf '\033[1;31m[install-plugin-copilot]\033[0m %s\n' "$*" >&2; exit 1; }

# --yes is accepted for the dispatcher's sake; nothing here prompts.
# --server-url is accepted and ignored: the hooks read ~/.um/endpoint.
while [[ $# -gt 0 ]]; do
  case "$1" in
    --server-url) shift ;;
    *) : ;;
  esac
  shift
done

if [ -z "${HOME:-}" ] && [ -z "${COPILOT_HOME:-}" ]; then
  fail "HOME is not set — cannot locate Copilot's home (~/.copilot)"
fi

_PLUGIN="universal-memory@universal-memory"
_MARKETPLACE="${UM_PLUGIN_MARKETPLACE:-goldenwo/universal-memory}"
_COPILOT_HOME="${COPILOT_HOME:-$HOME/.copilot}"

# A local folder is handed to copilot (a Windows program on Windows) as an
# absolute path in its native form; Copilot lists it back that way. Only an
# explicit UM_PLUGIN_MARKETPLACE can be one: the default names the GitHub
# repository even when a folder of that name sits in the working directory,
# and Copilot runs a plugin's hooks with no approval step.
_SOURCE="$_MARKETPLACE"
_LOCAL=0
if [ -n "${UM_PLUGIN_MARKETPLACE:-}" ] && [ -d "$_MARKETPLACE" ]; then
  if [ ! -f "$_MARKETPLACE/.claude-plugin/marketplace.json" ]; then
    fail "UM_PLUGIN_MARKETPLACE=$_MARKETPLACE is a folder without .claude-plugin/marketplace.json, so not a universal-memory checkout. Nothing was changed."
  fi
  _LOCAL=1
  # CDPATH= : an exported CDPATH makes cd print its target and may send it elsewhere.
  _SOURCE=$(CDPATH='' cd -- "$_MARKETPLACE" && pwd) \
    || fail "Cannot enter UM_PLUGIN_MARKETPLACE=$_MARKETPLACE. Nothing was changed."
  if command -v cygpath >/dev/null 2>&1; then
    _SOURCE=$(cygpath -w "$_SOURCE") || fail "cygpath could not convert $_SOURCE. Nothing was changed."
  fi
fi

_print_commands() {
  warn "  copilot plugin marketplace add $_SOURCE"
  warn "  copilot plugin install $_PLUGIN"
}

# _norm <source> — a source as compared: no "Kind: " prefix, a GitHub URL as
# owner/repo, forward slashes, no trailing slash or .git, lower case.
_norm() {
  printf '%s' "$1" | sed -E -e 's/^[A-Za-z]+: //' -e 's#^https?://github\.com/##' -e 's#\\#/#g' -e 's#/*$##' -e 's#\.git$##' \
    | tr '[:upper:]' '[:lower:]'
}

if ! command -v copilot >/dev/null 2>&1; then
  if [ -d "$_COPILOT_HOME" ]; then
    warn "GitHub Copilot's CLI (copilot) is not on PATH. Install it (npm install -g @github/copilot), then run:"
    _print_commands
  else
    info "GitHub Copilot CLI not detected (no copilot on PATH, no $_COPILOT_HOME) — skipping the Copilot plugin install."
  fi
  exit 0
fi

info "Registering the plugin with GitHub Copilot (marketplace: $_SOURCE)..."

# The registered universal-memory marketplace, as listed: "GitHub: owner/repo"
# or "Local: <path>"; empty when there is none. When the list itself fails, what
# is registered is unknown: the add is tried, and a failed add (most likely
# "already registered") only warns, so the install below decides. Nothing is
# ever removed on an unread list.
_listed=""
_mkt_known=1
if _mkt_out=$(copilot plugin marketplace list </dev/null 2>/dev/null); then
  _listed=$(printf '%s\n' "$_mkt_out" | sed -n 's/^[[:space:]]*[^[:space:]]* universal-memory (\(.*\))[[:space:]]*$/\1/p' | head -1)
else
  _mkt_known=0
  warn "copilot plugin marketplace list failed; trying the add, then the install."
fi

if [ "$_mkt_known" -eq 0 ]; then
  copilot plugin marketplace add "$_SOURCE" </dev/null >/dev/null \
    || warn "copilot plugin marketplace add $_SOURCE failed (it may already be registered); installing from what Copilot has."
elif [ -z "$_listed" ]; then
  copilot plugin marketplace add "$_SOURCE" </dev/null >/dev/null \
    || fail "copilot plugin marketplace add $_SOURCE failed. Run it again by hand to see why, then: copilot plugin install $_PLUGIN"
elif [ "$(_norm "$_listed")" = "$(_norm "$_SOURCE")" ]; then
  # A local folder is read live; only a Git marketplace has a newer revision.
  if [ "$_LOCAL" -eq 0 ]; then
    copilot plugin marketplace update universal-memory </dev/null >/dev/null \
      || warn "copilot plugin marketplace update universal-memory failed — installing from the copy already on disk"
  fi
else
  info "Copilot has universal-memory registered from $_listed; switching it to $_SOURCE."
  # Not installed is fine here: the remove below is what must work.
  copilot plugin uninstall universal-memory </dev/null >/dev/null 2>&1 || true
  copilot plugin marketplace remove universal-memory </dev/null >/dev/null \
    || fail "copilot plugin marketplace remove universal-memory failed. To finish by hand: copilot plugin marketplace remove universal-memory, then copilot plugin marketplace add $_SOURCE, then copilot plugin install $_PLUGIN"
  copilot plugin marketplace add "$_SOURCE" </dev/null >/dev/null \
    || fail "copilot plugin marketplace add $_SOURCE failed, after the old one was removed. Run it again by hand to see why, then: copilot plugin install $_PLUGIN. To put back what was there instead: copilot plugin marketplace add $(printf '%s' "$_listed" | sed -E 's/^[A-Za-z]+: //'), then copilot plugin install $_PLUGIN"
fi

copilot plugin install "$_PLUGIN" </dev/null >/dev/null \
  || fail "copilot plugin install $_PLUGIN failed. Run it again by hand to see why."

# What `copilot plugin list` says, in three states (as install-plugin-antigravity.sh):
#   yes      a "  • universal-memory@universal-memory (vX) (enabled)" entry
#   no       universal-memory appears nowhere, and the list says "No plugins
#            installed." or holds other "  • name@marketplace (" entries: the
#            install said yes and the list says no, which is a failure
#   unknown  the call failed or printed something else. Said, not failed: as far
#            as anyone knows the plugin is installed, and install.sh stops on a
#            failure here.
_listed="unknown"
_installed=""
_entry_re='^[[:space:]]*[^[:space:][:alnum:]]+ [^[:space:]@]+@[^[:space:]]+ \('
# The bullet is UTF-8 bytes; read as bytes (LC_ALL=C) each is neither space nor
# alphanumeric, whatever the locale. In Latin-1 its first byte is a letter.
if _list_out=$(copilot plugin list </dev/null 2>/dev/null); then
  _installed=$(printf '%s\n' "$_list_out" | LC_ALL=C grep -E "^[[:space:]]*[^[:space:][:alnum:]]+ $_PLUGIN \(" | head -1 \
    | LC_ALL=C sed -E 's/^[[:space:]]*[^[:space:][:alnum:]]+ //' || true)
  if [ -n "$_installed" ]; then
    _listed="yes"
  elif ! printf '%s\n' "$_list_out" | grep -qF "$_PLUGIN" \
    && printf '%s\n' "$_list_out" | LC_ALL=C grep -qE -e '^[[:space:]]*No plugins installed' -e "$_entry_re"; then
    _listed="no"
  fi
fi
if [ "$_listed" = "no" ]; then
  warn "copilot plugin install reported success, but \`copilot plugin list\` does not show universal-memory. To see what Copilot has, and to try again:"
  warn "  copilot plugin list"
  warn "  copilot plugin install $_PLUGIN"
  exit 1
fi
if [ "$_listed" = "yes" ] && [[ "$_installed" == *"(disabled)"* ]]; then
  # Left as it is: the user may have turned it off on purpose.
  ok "GitHub Copilot plugin installed: $_installed."
  warn "It is disabled, so its hooks do not run. To turn it on:"
  warn "  copilot plugin enable $_PLUGIN"
else
  if [ "$_listed" = "yes" ]; then
    ok "GitHub Copilot plugin installed: $_installed."
  else
    ok "GitHub Copilot plugin installed."
    warn "Could not confirm it: \`copilot plugin list\` gave no answer this script recognises. \`copilot plugin list\` shows what Copilot has."
  fi
  ok "It takes effect in the next copilot session; there is nothing to approve."
fi

# HOME may be unset when COPILOT_HOME is set; the address then cannot be checked.
if [ -n "${HOME:-}" ] && [ ! -s "$HOME/.um/endpoint" ]; then
  warn "No server address is saved yet (~/.um/endpoint is missing). Turns will be sent to http://localhost:6335, but no project state or memory will be injected until one is saved. Save it with:"
  warn "  bash installer/install.sh --remote <server URL>     (http://localhost:6335 for a server on this machine)"
fi
