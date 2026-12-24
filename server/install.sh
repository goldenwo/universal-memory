#!/usr/bin/env bash
# install.sh — universal-memory server interactive installer.
# Usage: ./install.sh                 (interactive)
#        ./install.sh --verify        (post-install sanity check only)
#        ./install.sh --upgrade       (upgrade to the version compose resolves)
#        ./install.sh --upgrade 1.8.1 (upgrade to a specific published version)
#        ./install.sh --yes           (non-interactive, accept all defaults)
#        ./install.sh -y              (alias for --yes)
#        UM_NONINTERACTIVE=1 ./install.sh  (read all values from env, no prompts)
#
# --verify and --upgrade are sole-argument modes: each exits early and refuses
# to be combined with --yes. --upgrade pre-flights the new image in a throwaway
# container BEFORE swapping the running one, and auto-rolls-back to the exact
# image that was running if the new container never reports healthy.
#
# Exits non-zero on any error. Prints what it does. Never installs Docker
# for you — if Docker is missing it points at the upstream install docs
# and exits.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# _UM_REPO_ROOT can be set externally (e.g. by tests running from a temp dir).
REPO_ROOT="${_UM_REPO_ROOT:-$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null || dirname "$SCRIPT_DIR")}"
ENV_FILE="$SCRIPT_DIR/.env"
ENV_EXAMPLE="$SCRIPT_DIR/.env.example"
COMPOSE_FILE="$SCRIPT_DIR/docker-compose.yml"
BUILD_OVERRIDE_FILE="$SCRIPT_DIR/docker-compose.build.yml"
# Host-specific overrides (gitignored, never shipped). Self-hosters need to
# pin things the base file cannot know: an alternate qdrant image for their
# CPU, extra port bindings (e.g. a tailnet IP alongside loopback), bind-mount
# paths outside the repo. Without this seam operators fall back to hand-rolled
# `docker run`, which is how a v1.8.0 upgrade lost its port bindings and left
# a server running-but-unreachable. Applied LAST so host config wins.
#
# The name is load-bearing: `docker-compose.override.yml` is compose's OWN
# auto-load convention, so a BARE `docker compose ...` run from this directory
# picks it up with no flags. That is what makes every recovery command this
# script prints safe to copy-paste — on a host whose override exists precisely
# because the base config does not work there (the Pi's crash-looping qdrant
# image), a printed `-f docker-compose.yml` command would rebuild the stack
# from the base file alone and take the host down in a new way.
#
# An explicit -f SUPPRESSES compose's auto-load, so _compose() — which always
# passes -f — must keep appending it by hand.
LOCAL_OVERRIDE_FILE="$SCRIPT_DIR/docker-compose.override.yml"
# Pre-rename name, kept only to warn that a leftover file is now inert.
LEGACY_LOCAL_OVERRIDE_FILE="$SCRIPT_DIR/docker-compose.local.yml"

# Human-facing command prefix. Recovery instructions must reproduce the SAME
# file set _compose() uses; the reliable way to do that in a copy-pasteable
# one-liner is a bare `docker compose` scoped to this directory, letting the
# auto-load convention above do the work. Paths in a printed command go through
# %q, so one with a space (a Windows user name, say) can still be pasted.
_UM_SCRIPT_DIR_Q=$(printf '%q' "$SCRIPT_DIR")
_compose_hint() { printf 'cd %s && docker compose %s' "$_UM_SCRIPT_DIR_Q" "$*"; }

# v1.0 W1.4 — image-mode detection. Default is pull-from-GHCR (fast, ~20s
# first-run). Set UM_BUILD_LOCAL=1 in the calling environment to build
# from local source instead (~2-5 min cold-build on slow hardware).
#
# The two docker-compose files compose: docker-compose.yml is the base
# (pull mode); docker-compose.build.yml overrides `image:` with a
# `build:` directive when stacked on top via `-f` chaining.
#
# This wrapper centralizes the file selection so every `docker compose`
# call below honors the same mode without each site repeating the logic.
# The host dir compose mounts at /var/lib/mem0 (mem0 history + um-counters.db).
# Created here, as the installing user, before any `compose up`: a dir Docker
# creates is root-owned, the container could not write it, and the server would
# fall back to /tmp and forget its counters on every restart.
_um_ensure_history_dir() {
	local _d="${UM_HISTORY_DIR:-./data/mem0-history}"
	case "$_d" in /*) ;; *) _d="$SCRIPT_DIR/${_d#./}" ;; esac
	mkdir -p "$_d" 2>/dev/null || warn "Could not create $_d — mem0 history and the capture counters will reset on restart until it exists and the container user can write it."
}

_compose() {
	local _files=(-f "$COMPOSE_FILE")
	[ "${UM_BUILD_LOCAL:-0}" = "1" ] && _files+=(-f "$BUILD_OVERRIDE_FILE")
	[ -f "$LOCAL_OVERRIDE_FILE" ] && _files+=(-f "$LOCAL_OVERRIDE_FILE")
	docker compose "${_files[@]}" "$@"
}

info()  { printf '\033[1;34m[install]\033[0m %s\n' "$*"; }
ok()    { printf '\033[1;32m[install]\033[0m %s\n' "$*"; }
warn()  { printf '\033[1;33m[install]\033[0m %s\n' "$*"; }
fail()  { printf '\033[1;31m[install]\033[0m %s\n' "$*" >&2; exit 1; }

# The host-override seam was briefly named docker-compose.local.yml. Compose
# does not auto-load that name and _compose() no longer passes it, so a
# leftover file is silently ignored — which is precisely the failure mode this
# seam exists to prevent, and it would only be discovered when the stack came
# back up wrong. Say so on every run until it is renamed.
if [ -f "$LEGACY_LOCAL_OVERRIDE_FILE" ] && [ ! -f "$LOCAL_OVERRIDE_FILE" ]; then
	warn "$LEGACY_LOCAL_OVERRIDE_FILE is NO LONGER APPLIED (renamed seam)."
	warn "  Rename it so docker compose auto-loads it:"
	warn "    mv '$LEGACY_LOCAL_OVERRIDE_FILE' '$LOCAL_OVERRIDE_FILE'"
fi

# ─── Temp file cleanup ───────────────────────────────────────────────────────
# Script-level cleanup guarantees we never leak secrets (API keys) in /tmp,
# even on SIGINT (Ctrl-C), SIGTERM, or errexit. Works across bash 3.2 / 4.x /
# Git Bash. To register a temp file, assign its path to _UM_TMP_KEYFILE (the
# only secret-bearing temp file in the script today). If more arrive later,
# extend to an array.
_UM_TMP_KEYFILE=""
_um_cleanup() {
	if [ -n "${_UM_TMP_KEYFILE:-}" ]; then
		rm -f "$_UM_TMP_KEYFILE" 2>/dev/null || true
		_UM_TMP_KEYFILE=""
	fi
}
trap _um_cleanup EXIT
# A signal ends the run (the EXIT trap still cleans up). A trap that only
# cleaned up let the interrupted command fail and the run carry on from there:
# Ctrl-C at a prompt was reported as stdin ending, with a --yes way out.
trap 'exit 130' INT TERM

# ─── Shared helpers for the sole-argument modes (--verify / --upgrade) ───────
# Both modes probe an already-running install, so both need the same two
# things first: the values the operator put in server/.env (which they may
# never have exported into their shell), and the port those values resolve to.
# Factored here so the two modes can never drift apart on either — a --upgrade
# that health-checked a different port than --verify would be its own outage.

# Normalize one .env value ($1) the way compose's own .env parser does, and print
# it. Without this, shapes compose accepts happily break callers:
# MEM0_MCP_PORT="6335" yields the literal `"6335"` and a health URL that can
# never answer, which then reads as "the server is down". Leading whitespace is
# dropped (compose trims it before every value). Then a quoted value is its
# contents up to the closing quote (a # inside quotes is data, and an inline
# comment may follow); an unquoted one ends at a whitespace-separated # comment,
# trailing whitespace dropped — so `KEY= # c` is the literal `# c`, as in
# compose. One rule for every .env reader in this script.
_um_env_value() {
	local _uev_out
	_um_env_value_into _uev_out "$1"
	printf '%s' "$_uev_out"
}

# As _um_env_value, but assigns the result to the variable named $1 instead of
# printing it: no subshell, for the per-line loop in _um_load_env_file. The
# target must not be named _uevi_v (this function's own local would take it).
_um_env_value_into() {
	local _uevi_v="${2%$'\r'}"                 # CRLF-authored .env
	_uevi_v="${_uevi_v#"${_uevi_v%%[![:space:]]*}"}"
	case "$_uevi_v" in
		\"*) _uevi_v="${_uevi_v#\"}"; _uevi_v="${_uevi_v%%\"*}" ;;
		\'*) _uevi_v="${_uevi_v#\'}"; _uevi_v="${_uevi_v%%\'*}" ;;
		*)   _uevi_v="${_uevi_v%%[[:space:]]#*}"
		     _uevi_v="${_uevi_v%"${_uevi_v##*[![:space:]]}"}" ;;
	esac
	printf -v "$1" '%s' "$_uevi_v"
}

# The value KEY ($1) has in .env file $2 (default $ENV_FILE), as compose reads
# it: the key may be indented, prefixed with `export`, or followed by spaces
# before the `=`; the LAST line for the key wins (compose takes the last
# occurrence of a duplicated key); the value is normalized by _um_env_value.
# Prints nothing when the file or the key is absent. Always returns 0, so
# `$(...)` under `set -e` is safe.
_um_env_file_value() {
	local _f="${2:-$ENV_FILE}" _raw=""
	[ -f "$_f" ] || return 0
	_raw=$(grep -E "^[[:space:]]*(export[[:space:]]+)?$1[[:space:]]*=" "$_f" 2>/dev/null \
		| tail -1 | cut -d= -f2- || true)
	_um_env_value "$_raw"
}

# For each KEY given: when the environment does not set it, take the value .env
# has, so a re-run keeps what an earlier run or the operator put there.
_um_keep_from_env_file() {
	local _kf_k _kf_v
	for _kf_k in "$@"; do
		[ -z "${!_kf_k:-}" ] || continue
		_kf_v=$(_um_env_file_value "$_kf_k")
		if [ -n "$_kf_v" ]; then printf -v "$_kf_k" '%s' "$_kf_v"; export "${_kf_k?}"; fi
	done
}

# Does embedding, summarizing or fact extraction run on provider $1? Unset means
# openai, as the server reads it.
_um_uses() {
	case " ${UM_EMBEDDING_PROVIDER:-openai} ${UM_SUMMARIZER_PROVIDER:-openai} ${UM_FACTS_PROVIDER:-openai} " in
		*" $1 "*) return 0 ;;
	esac
	return 1
}

# Load .env WITHOUT clobbering vars the caller explicitly exported (tests pass
# UM_VAULT_DIR / MEM0_MCP_PORT directly, and an explicit export must win over
# the file). Malformed lines are skipped with a warning rather than aborting.
# A later line for a key this loop already exported overwrites it: compose takes
# the last occurrence of a duplicated key, and so must every check built on this.
_um_load_env_file() {
	[ -f "$ENV_FILE" ] || return 0
	local _um_loaded=' ' _line
	while IFS= read -r _line || [ -n "$_line" ]; do
		# Split at the first '=' only: `IFS='=' read k v` dropped one trailing
		# '=' from the value, so a base64 value ending in '=' lost it (#400).
		_k="${_line%%=*}"
		if [ "$_k" = "$_line" ]; then _v=""; else _v="${_line#*=}"; fi
		# Key syntax compose accepts: leading whitespace, an `export ` prefix, and
		# whitespace before the `=` (`KEY = v`) are not part of the name.
		_k="${_k#"${_k%%[![:space:]]*}"}"
		[[ "$_k" =~ ^export[[:space:]]+(.*)$ ]] && _k="${BASH_REMATCH[1]}"
		_k="${_k%"${_k##*[![:space:]]}"}"
		# Skip comments and blank lines
		[[ "$_k" =~ ^# ]] && continue
		[ -z "$_k" ] && continue
		# C2: Validate key is a valid shell identifier; skip malformed lines with a warning.
		if ! [[ "$_k" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
			warn "Skipping malformed .env line: '$_k' is not a valid variable name"
			continue
		fi
		_um_env_value_into _v "$_v"
		# Only export if not already set in the environment, or set by this loop.
		if [ -z "${!_k+x}" ] || [[ "$_um_loaded" == *" $_k "* ]]; then
			export "$_k=$_v"
			_um_loaded+="$_k "
		fi
	done < "$ENV_FILE"
}

# The HOST-side port the server is published on. MEM0_MCP_PORT is the host half
# of docker-compose.yml's `ports:` mapping (the container always listens on
# 6335 — pinned in the compose `environment:` block). It is a bare number in
# every install.sh-written .env, but compose also accepts a full host binding
# in that same variable (e.g. "127.0.0.1:6335", or "0.0.0.0:6337" as
# self-hosted deployments run it), so take the last colon-separated field to
# get the port out of either shape. Never hardcode a port at a call site.
#
# This is a best-effort derivation from config. When a container is actually
# running, `docker compose port` is authoritative — a host override file can
# REPLACE the published ports entirely, and this function cannot see that.
_um_port() {
	local _p="${MEM0_MCP_PORT:-6335}"
	printf '%s' "${_p##*:}"
}

# Ask compose where memory-server is ACTUALLY published on the host right
# now. Output shapes seen in the wild: `0.0.0.0:6337`, `127.0.0.1:6337` — take
# the field after the LAST colon so this stays correct even against an IPv6
# bind address (which carries colons of its own; a first-colon split would
# slice into the address, not the port). Empty when compose can't answer:
# not installed, the service isn't running, or nothing parseable came back.
# Always returns 0 (empty stdout on the not-found path) — callers assign its
# stdout directly, and a non-zero return here would trip `set -e` at the call
# site even though "compose has no answer" is an expected, handled case.
_um_compose_port() {
	local _out
	_out=$(_compose port memory-server 6335 2>/dev/null | head -1 || true)
	_out="${_out##*:}"
	[[ "$_out" =~ ^[0-9]+$ ]] && printf '%s' "$_out"
	return 0
}

# The port to actually probe. The live compose mapping is authoritative and
# _um_port() is config-derived guesswork — a host override file can REPLACE
# the `ports:` list entirely (the seam docs recommend e.g.
# `127.0.0.1:6337:6335`), remapping the host side away from whatever
# MEM0_MCP_PORT says. Falls back to _um_port() when compose can't answer
# (plugin-only installs, compose not running, service down).
#
# #184: --verify used to call _um_port() directly and never consult compose,
# so a remapped install probed the wrong port and reported a healthy server
# as down. --upgrade's health poll already resolved the port this way; this
# is the shared helper both now call, so they can never drift back apart.
_resolved_host_port() {
	local _p
	_p="$(_um_compose_port)"
	[ -n "$_p" ] && printf '%s' "$_p" || _um_port
}

# Bounded health poll of URL $1, $2 attempts 2s apart, no sleep after the last.
# Exit: 0 healthy, 1 exhausted, 2 crash-looping. The install path and --upgrade
# both wait on it.
#
# It watches container STATE as well as the clock, because the two failure
# modes want opposite treatment and a timer alone cannot tell them apart:
#   • Repeatedly dying ⇒ waiting out the ceiling changes nothing. Say so now
#     (--upgrade then rolls back).
#   • Running but not answering ⇒ possibly just a slow boot on slow hardware.
#     Keep waiting; a clock-only check would call this a failure and, under
#     --upgrade, roll back a perfectly good upgrade.
#
# The signal is RestartCount, not the instantaneous Restarting flag, and it
# tolerates the first two deaths. `depends_on` does not wait for readiness, so
# a memory-server that starts before qdrant is accepting connections can
# legitimately die once and come up fine on the retry — treating that first
# exit as a crash-loop would fail a start that was about to succeed. Only deaths
# from here on count: `up -d` leaves a container alone when nothing about it
# changed, with the count it has from a time when it could not reach qdrant.
# Docker's restart backoff is short early on, so a genuine crash-loop still
# trips this within seconds. Only one that such a container was in before runs
# into the clock instead: by then its backoff is a minute.
_um_poll_health() {
	local _url="$1" _attempts="$2" _i _cid _restarts _before=""
	for _i in $(seq 1 "$_attempts"); do
		if curl -sf --max-time 3 "$_url" >/dev/null 2>&1; then
			return 0
		fi
		_cid=$(_compose ps -q memory-server 2>/dev/null | head -1 || true)
		if [ -n "$_cid" ]; then
			_restarts=$(docker inspect -f '{{.RestartCount}}' "$_cid" 2>/dev/null || true)
			if [[ "$_restarts" =~ ^[0-9]+$ ]]; then
				_before=${_before:-$_restarts}
				if [ "$((_restarts - _before))" -ge 3 ]; then return 2; fi
			fi
		fi
		if [ "$_i" -lt "$_attempts" ]; then sleep 2; fi
	done
	return 1
}
# Test seam (same convention as _UM_REPO_ROOT): number of 2s health-poll
# attempts. Not an operator knob — the default is the contract. 90 × 2s is
# 180s, because a cold start on slow hardware (ARM Pi, constrained CI) can
# exceed 90s. A crash-loop is detected by container STATE, not by this clock,
# so a generous ceiling costs nothing on the failure path.
_UM_POLL_ATTEMPTS="${_UM_HEALTH_POLL_ATTEMPTS:-90}"

# #400 — would the image compose is about to start refuse this configuration?
# Runs the image's own boot checks (bin/check-env.mjs: validateBootEnv, the list
# the server runs before it starts) in a one-off container of the memory-server
# service, so it sees exactly the environment the server would get (.env, the
# shell's overrides, compose's pins), without its ports or its dependencies.
# A refusal is found while any running server is still serving, instead of by
# a server that crash-loops after the start or the swap. Leaves the output in
# _UM_ENVCHECK_OUT. Exit: 0 accepted, 1 refused (the check printed its FATAL
# line), 3 the image predates bin/check-env.mjs, anything else the check could
# not run. Compose itself exits 1 when it fails before the check answers (a
# pull that fails, say), so a 1 without the FATAL line is reported as 2.
_um_check_env_in_image() {
	local _rc=0
	# The one-off container bind-mounts the history dir like the server does; a
	# source dir Docker creates is root-owned (see _um_ensure_history_dir).
	_um_ensure_history_dir
	# compose run reads stdin. Both callers have closed theirs by now: from a piped
	# deploy script (ssh host 'bash -s' < deploy.sh) it is the rest of the script.
	_UM_ENVCHECK_OUT=$(_compose run --rm --no-deps -T --entrypoint sh memory-server \
		-c '[ -f bin/check-env.mjs ] || exit 3; exec node bin/check-env.mjs' 2>&1) || _rc=$?
	if [ "$_rc" -eq 1 ] && ! printf '%s\n' "$_UM_ENVCHECK_OUT" | grep -q '^\[check-env\] FATAL'; then
		_rc=2
	fi
	return "$_rc"
}

# The part of _um_check_env_in_image's output ($1) worth showing: the check's own
# lines (its FATAL line), else — compose or docker failed before the check ran —
# the last 20 lines, without the image-pull progress that precedes them.
_um_envcheck_reason() {
	if printf '%s\n' "$1" | grep -q '\[check-env\]'; then
		printf '%s\n' "$1" | grep '\[check-env\]'
	else
		printf '%s\n' "$1" | tail -20
	fi
}

# Qdrant's password, QDRANT__SERVICE__API_KEY in .env. Without one, a web page
# open in a browser on this machine can get at the memories through Qdrant's port.
# Not publishing the port would not be enough: a native Linux engine lets the host,
# and so its browser, reach the container's own address.
#
# Server images up to 1.32.2 cannot sign in with one and do not start against a
# Qdrant that wants it. So .env gets one only when the image that starts now, and
# the next time, can use it. Nothing here ever takes it out.

# The image compose starts the service $1 from.
_um_service_image() {
	_compose config 2>/dev/null | awk -v service="  $1:" '
		$0 == service      { f = 1; next }
		/^  [a-zA-Z]/      { f = 0 }
		f && /^    image:/ { gsub(/^"|"$/, "", $2); print $2; exit }
	' || true
}

# Fetches the images of Qdrant and its converter. Before anything is stopped: a download that
# fails later leaves less to go back to. Only when missing: an override file may name an image
# that was built here. On failure returns 1, with the image's name in _UM_MISSING_IMAGE.
_um_fetch_qdrant_images() {
	local service
	for service in qdrant qdrant-converter; do
		_UM_MISSING_IMAGE=$(_um_service_image "$service")
		if [ -n "$_UM_MISSING_IMAGE" ] && ! docker image inspect "$_UM_MISSING_IMAGE" >/dev/null 2>&1; then
			_compose pull "$service" 2>&1 | sed 's/^/[compose] /' || return 1
		fi
	done
}

# Passes its input on, and shows the lines of bin/qdrant-start.sh on file 3 as they come. It
# outlives a Ctrl-C, so that compose can write until its container has stopped.
_um_show_convert() {
	local line
	trap '' INT TERM
	while IFS= read -r line; do
		if [[ "$line" == "[qdrant-start]"* ]]; then printf '[qdrant]%s\n' "${line#*]}" >&3; fi
		printf '%s\n' "$line"
	done
}

# A memory store that Qdrant 1.17 or older wrote is converted when the new qdrant container
# starts (bin/qdrant-start.sh). This has it done before any container is replaced: the health
# polls allow 3 minutes and a slow disk can need more, and if it fails, the old Qdrant is still
# there. The script is named here because an override file can give that container another
# entrypoint. `true` is what it runs after the conversion, in place of Qdrant. The two slashes
# are for Git Bash, which puts its own folder in front of a path with one.
# Returns 1 if it failed and the old Qdrant runs, 2 if it failed and none does.
_um_convert_store() {
	local id about="" cid="" running="" image="" entrypoint="" top="" out rc=0
	# Also a stopped one: an interrupted run leaves it so. Not one that `compose run` made.
	for id in $(_compose ps -aq qdrant 2>/dev/null || true); do
		about=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.oneoff"}} {{.State.Running}} {{.Config.Image}} {{.Config.Entrypoint}}' "$id" 2>/dev/null || true)
		if [[ "$about" == "False "* ]]; then cid=$id; read -r _ running image entrypoint <<<"$about"; fi
	done
	# Nothing to do if it is a container like the one that comes. The image does not tell that
	# alone: one from an override file stays while the rest of the container changes.
	if [ -n "$cid" ] && [ "$image" = "$(_um_service_image qdrant)" ] && [[ "$entrypoint" == *qdrant-start.sh* ]]; then
		if top=$(docker top "$cid" 2>/dev/null) && [[ "$top" != *qdrant-start.sh* ]]; then return 0; fi
		cid=""   # Not started yet: it is still converting, or cannot. There is no older one.
	fi
	trap 'printf "\n%s\n" "Interrupted while the memory store was being checked. No memories are lost, but Qdrant may be stopped now. To finish, run this again. Do not start Qdrant in another way before that." >&2; exit 130' INT TERM

	# First only read the script, while the old Qdrant still runs: can the new container start
	# at all? Then stop the old one, because the store must not change while it is copied.
	if ! out=$(_compose run --rm -T --entrypoint bash qdrant -n //qdrant-start.sh 2>&1 && _compose stop qdrant 2>&1); then
		trap 'exit 130' INT TERM
		printf '%s\n' "$out" | tail -n 50 | sed 's/^/[qdrant] /' >&2
		if [ -n "$cid" ] && [ "$running" = true ] && docker start "$cid" >/dev/null 2>&1; then return 1; fi
		return 2
	fi
	{
		out=$(_compose run --rm -T --entrypoint bash qdrant //qdrant-start.sh //qdrant-converter true 2>&1 | _um_show_convert)
	} 3>&1 || rc=$?
	trap 'exit 130' INT TERM
	# An older Qdrant shows a converted store as empty and writes over it. So after a conversion
	# its container goes, before anything can start it, and after a failure it only comes back
	# when the store is certainly still the old one.
	if [ "$rc" -eq 0 ]; then
		[ -z "$cid" ] || docker rm "$cid" >/dev/null 2>&1 || true
		return 0
	fi
	printf '%s\n' "$out" | tail -n 50 | sed 's/^/[qdrant] /' >&2
	if [ -n "$cid" ] && [[ "$out" == *"The memory store was not changed"* ]] && docker start "$cid" >/dev/null 2>&1; then return 1; fi
	return 2
}

# Will the next start run the image this run starts? Not when the version came with
# this command (--upgrade <version>, UM_VERSION=x install.sh): a plain
# `docker compose up -d` goes back to what .env says. A local build counts as yes:
# whoever makes one has to ask for it on every start anyway.
_um_next_start_is_same_image() {
	[ "$(_um_service_image memory-server)" = "$(unset UM_IMAGE UM_VERSION; _um_service_image memory-server)" ]
}

# Can the image _um_check_env_in_image just ran sign in with a password? $1 is what
# that returned. 0 yes, 1 no, 2 not known: the check could not run.
_um_image_takes_qdrant_key() {
	case "$1" in 0|3) ;; *) return 2 ;; esac
	[[ "$_UM_ENVCHECK_OUT" == *'[check-env] signs in to Qdrant'* ]] || return 1
}

# Makes a password for the next `compose up`, in the environment only: compose
# reads that before .env. Returns 1 when the machine gives no random bytes.
_um_new_qdrant_key() {
	local _key
	_key=$(od -An -N32 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n') || true
	[[ "$_key" =~ ^[0-9a-f]{64}$ ]] || return 1
	export QDRANT__SERVICE__API_KEY="$_key"
}

# Adds the password made above to .env, for every start after this one.
_um_save_qdrant_key() {
	local _nl=""
	[ -z "$(tail -c1 "$ENV_FILE")" ] || _nl=$'\n'
	printf '%sQDRANT__SERVICE__API_KEY=%s\n' "$_nl" "$QDRANT__SERVICE__API_KEY" >> "$ENV_FILE"
}

_UM_NO_QDRANT_KEY="Qdrant has no password, so a web page open on this machine can get at your memories. README.md, \"Qdrant gets a password\", says how to set one."

# #320 — a non-loopback Qdrant publish opens the whole vector store to the LAN
# and to any overlay network the host is on: to everyone when it has no password,
# and with the password sent unencrypted when it has one. The server's bearer
# auth on /api/* says nothing about the store underneath — GET /api/stats can
# 401 while the store answers 200 to anyone who asks. docker-compose.yml's
# default is loopback-only; the override is a bare host:port string with no
# validation, and dropping the host prefix (UM_QDRANT_PORT=6336, or
# 0.0.0.0:6336) is silent everywhere else. Prints the offending value when
# the resolved UM_QDRANT_PORT carries no loopback host, nothing otherwise.
# Resolution order mirrors compose: the environment, then server/.env. Every
# caller WARNS and continues — an operator who publishes behind a firewall on
# purpose still sees the line once, where the decision is made.
_um_qdrant_nonloopback() {
	local _v="${UM_QDRANT_PORT:-}"
	if [ -z "$_v" ]; then
		_v=$(_um_env_file_value UM_QDRANT_PORT)
	fi
	[ -n "$_v" ] || return 0
	case "$_v" in
		127.0.0.1:*|localhost:*|\[::1\]:*) return 0 ;;
	esac
	printf '%s' "$_v"
}
_um_qdrant_warning_lines() {
	printf '%s\n' \
		"UM_QDRANT_PORT=$1 publishes Qdrant on every interface (a bare port, or a 0.0.0.0 host)." \
		"  The server's bearer token does NOT protect the store underneath. Without a Qdrant password" \
		"  anyone on the LAN or an overlay network can read and change every memory; with one, the" \
		"  password crosses that network unencrypted. Keep a loopback prefix, e.g." \
		"  UM_QDRANT_PORT=127.0.0.1:${1##*:}, or drop the publish with a docker-compose.override.yml (#320)."
}

# ─── Version reporting across the three updatable surfaces ───────────────────
# The server container, the `um` CLI, and the Claude Code plugin update through
# three different mechanisms with no shared release trigger, so they drift
# independently. A host once ran a current server while its CLI sat a full
# release behind — which silently made that release's capture-freshness cron
# uninstallable, because the script it needed did not exist in that tree.
# Nothing surfaced the gap. These helpers let --verify surface it.

# Extract a top-level "version" from a JSON file. Empty when absent/unreadable.
# grep+sed rather than jq: jq is not a dependency anywhere else in this script.
_um_json_version() {
	[ -f "$1" ] || return 0
	grep -oE '"version"[[:space:]]*:[[:space:]]*"[^"]+"' "$1" 2>/dev/null \
		| head -1 \
		| sed -E 's/.*"version"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/' \
		|| true
}

# Version of the server the running container was built from. Prefers the OCI
# label the release workflow stamps, which stays accurate even when the image
# is tagged `latest`; falls back to the image tag for locally-built images.
_um_server_version() {
	local _cid _img _ver
	_cid=$(_compose ps -q memory-server 2>/dev/null | head -1 || true)
	[ -n "$_cid" ] || return 0
	_ver=$(docker inspect -f '{{index .Config.Labels "org.opencontainers.image.version"}}' "$_cid" 2>/dev/null || true)
	if [ -z "$_ver" ] || [ "$_ver" = "<no value>" ]; then
		_img=$(docker inspect -f '{{.Config.Image}}' "$_cid" 2>/dev/null || true)
		_ver="${_img##*:}"
		# A bare repo with no tag leaves the whole ref behind — not a version.
		case "$_ver" in */*) _ver="" ;; esac
	fi
	printf '%s' "$_ver"
}

# True when $1 is a strictly lower dotted-numeric version than $2. Anything
# non-numeric (`latest`, a digest, empty) returns false — an unknown version is
# never reported as skew, because a false skew warning trains operators to
# ignore the real one.
_um_ver_lt() {
	local _a="$1" _b="$2" _i _x _y
	[[ "$_a" =~ ^[0-9]+(\.[0-9]+)*$ ]] || return 1
	[[ "$_b" =~ ^[0-9]+(\.[0-9]+)*$ ]] || return 1
	local IFS=.
	local _A=() _B=()
	read -ra _A <<< "$_a"
	read -ra _B <<< "$_b"
	for _i in 0 1 2; do
		_x="${_A[$_i]:-0}"
		_y="${_B[$_i]:-0}"
		[ "$_x" -lt "$_y" ] && return 0
		[ "$_x" -gt "$_y" ] && return 1
	done
	return 1
}

# I3: `timeout` (GNU coreutils / BSD) is optional. Probe once; call sites use
# ${_TIMEOUT_CMD:+$_TIMEOUT_CMD <secs>} so its absence degrades to no timeout
# rather than a hard failure. (`A && B` never trips errexit when A fails.)
_TIMEOUT_CMD=""
command -v timeout >/dev/null 2>&1 && _TIMEOUT_CMD="timeout"

# ─── --verify mode ───────────────────────────────────────────────────────────
if [ "${1:-}" = "--verify" ]; then
  _vpass() { printf '\033[1;32m[verify]\033[0m %-30s \xe2\x9c\x85  %s\n' "$1" "${2:-}"; }
  _vfail() { printf '\033[1;31m[verify]\033[0m %-30s \xe2\x9d\x8c  %s\n' "$1" "${2:-}" >&2; }
  # Informational / advisory lines. Deliberately distinct glyphs: a version
  # readout is not a passed check, and version skew is a warning an operator
  # should act on without it failing an otherwise-healthy server verify.
  _vinfo() { printf '\033[1;34m[verify]\033[0m %-30s \xe2\x84\xb9   %s\n' "$1" "${2:-}"; }
  _vwarn() { printf '\033[1;33m[verify]\033[0m %-30s \xe2\x9a\xa0   %s\n' "$1" "${2:-}"; }
  _verify_fail=0

  # M2: Guard against unset HOME when neither HOME nor CLAUDE_PLUGINS_DIR is available.
  if [ -z "${HOME:-}" ] && [ -z "${CLAUDE_PLUGINS_DIR:-}" ]; then
    fail "Neither HOME nor CLAUDE_PLUGINS_DIR is set — cannot determine plugin directory"
  fi

  # Load .env so UM_VAULT_DIR etc. are available even if not already set in env.
  _um_load_env_file

  # #320: advisory, never a failed check — see _um_qdrant_nonloopback.
  _qbad="$(_um_qdrant_nonloopback)"
  if [ -n "$_qbad" ]; then
    _vwarn "qdrant-publish" "UM_QDRANT_PORT=$_qbad publishes Qdrant on every interface, open to the whole network unless it has a password; keep a 127.0.0.1: prefix (#320)"
  fi
  [ -n "$(_um_env_file_value QDRANT__SERVICE__API_KEY)" ] || _vwarn "qdrant-password" "$_UM_NO_QDRANT_KEY"

  _PORT="$(_resolved_host_port)"
  _PLUGINS_ROOT="${CLAUDE_PLUGINS_DIR:-$HOME/.claude/plugins}"
  # Claude Code loads plugins only from its marketplace cache, one directory per
  # version; take the newest. A copy at $_PLUGINS_ROOT/universal-memory (what
  # older installers wrote) is never loaded, so it does not count.
  _OLD_PLUGIN_COPY="$_PLUGINS_ROOT/universal-memory"
  _PLUGIN_DIR=""
  for _d in "$_PLUGINS_ROOT"/cache/universal-memory/universal-memory/*/; do
    [ -f "${_d}.claude-plugin/plugin.json" ] || continue
    _d="${_d%/}"
    if [ -z "$_PLUGIN_DIR" ] || _um_ver_lt "${_PLUGIN_DIR##*/}" "${_d##*/}"; then _PLUGIN_DIR="$_d"; fi
  done
  _VAULT="${UM_VAULT_DIR:-$HOME/.um/vault}"

  echo ""
  echo "[verify] Running post-install checks..."
  echo ""

  # ── docker-up ──────────────────────────────────────────────────────────────
  # _vfail uses the base compose file only — read-only `ps` doesn't care
  # about the build override (image-mode detection is a build-time concern).
  _docker_ps_out=$(${_TIMEOUT_CMD:+$_TIMEOUT_CMD 10} docker compose -f "$COMPOSE_FILE" ps 2>/dev/null || true)
  if echo "$_docker_ps_out" | grep -qiE 'memory-server.*(Up|running)'; then
    _vpass "docker-up" "containers are Up"
  else
    _vfail "docker-up" "memory-server container not Up. Run: $(_compose_hint 'up -d')"
    _verify_fail=1
  fi

  # ── server-health ──────────────────────────────────────────────────────────
  if curl -sf --max-time 5 "http://localhost:$_PORT/health" >/dev/null 2>&1; then
    _vpass "server-health" "HTTP 200 at http://localhost:$_PORT/health"
  else
    _vfail "server-health" "server not responding. Check: docker compose logs memory-server"
    _verify_fail=1
  fi

  # ── plugin-registered ─────────────────────────────────────────────────────
  _install_cmds="claude plugin marketplace add goldenwo/universal-memory && claude plugin install universal-memory@universal-memory"
  if [ -n "$_PLUGIN_DIR" ]; then
    _vpass "plugin-registered" "$_PLUGIN_DIR"
  elif [ -e "$_OLD_PLUGIN_COPY" ]; then
    _vfail "plugin-registered" "only an old copy at $_OLD_PLUGIN_COPY, which Claude Code does not load. Install it: $_install_cmds"
    _verify_fail=1
  else
    _vfail "plugin-registered" "plugin not installed (no marketplace copy under $_PLUGINS_ROOT/cache). Install it: $_install_cmds"
    _verify_fail=1
  fi

  # ── env-vars ──────────────────────────────────────────────────────────────
  _ev_ok=1
  _ev_msg=""
  [ -n "${UM_VAULT_DIR:-}" ] || { _ev_ok=0; _ev_msg="UM_VAULT_DIR missing"; }
  # A key for each provider in use; ollama needs none.
  _ev_keys=""
  _ev_need() { # <provider> <key names> <value found>
    _um_uses "$1" || return 0
    _ev_keys+=", ${2%%/*}"
    [ -n "$3" ] || { _ev_ok=0; _ev_msg="${_ev_msg:+$_ev_msg, }$2 missing"; }
  }
  _ev_need openai    "UM_OPENAI_API_KEY/OPENAI_API_KEY"       "${UM_OPENAI_API_KEY:-${OPENAI_API_KEY:-}}"
  _ev_need anthropic "UM_ANTHROPIC_API_KEY/ANTHROPIC_API_KEY" "${UM_ANTHROPIC_API_KEY:-${ANTHROPIC_API_KEY:-}}"
  _ev_need google    "UM_GOOGLE_API_KEY/GOOGLE_API_KEY/GEMINI_API_KEY" "${UM_GOOGLE_API_KEY:-${GOOGLE_API_KEY:-${GEMINI_API_KEY:-}}}"
  if [ "$_ev_ok" = "1" ]; then
    _vpass "env-vars" "UM_VAULT_DIR$_ev_keys"
  else
    _vfail "env-vars" "$_ev_msg. Add the missing value(s) to server/.env or re-run install.sh."
    _verify_fail=1
  fi

  # ── vault-dir ─────────────────────────────────────────────────────────────
  if [ -d "$_VAULT" ] && [ -w "$_VAULT" ]; then
    _vpass "vault-dir" "$_VAULT"
  else
    _vfail "vault-dir" "$_VAULT missing or not writable. Run: mkdir -p $_VAULT"
    _verify_fail=1
  fi

  # ── pyyaml ────────────────────────────────────────────────────────────────
  # From / so a yaml.py in the working directory is not imported (and run).
  if (cd / && python3 -c 'import yaml') 2>/dev/null; then
    _vpass "pyyaml" ""
  else
    _vfail "pyyaml" "pyyaml not found. Install it: sudo apt install python3-yaml (Debian/Ubuntu), or pip install pyyaml"
    _verify_fail=1
  fi

  # ── hook-smoke ────────────────────────────────────────────────────────────
  # v2 contract (#159): stop.sh reads hook-metadata JSON on stdin ({session_id,
  # transcript_path, cwd, ...}) and POSTs each new transcript message to
  # /api/append-turn — it no longer writes local vault captures. Smoke =
  # synthetic 1-message transcript + metadata JSON, run under an isolated
  # scratch HOME (cursor + hook.log stay out of the real ~/.um), endpoint
  # pinned to the same server the server-health check probed, real token file
  # honored. Pass = the hook's own log records a 2xx POST.
  # #267 note: the scratch HOME isolates hook.log but NOT the server — an
  # ANOMALOUS verify fire (e.g. an unreadable transcript path) now
  # self-reports one TRUE signal.capture_anomaly row to the real server,
  # which um-alert surfaces for 7 days. That row reflects a real broken
  # verify and deserves the alarm; if deliberately re-testing, clean up with
  # the in-container node + better-sqlite3 DELETE idiom (#267 spec D4/§14).
  _HOOK_SCRIPT="$REPO_ROOT/plugins/claude-code/universal-memory/hooks/stop.sh"
  _SMOKE_HOME=$(mktemp -d 2>/dev/null || echo "")
  # The cleanup step below, also run on exit: a signal ends the run before it.
  # Set only here, once this run has made its own dir, and one rm, so a second
  # TERM cannot stop it halfway.
  # shellcheck disable=SC2329  # invoked indirectly by the trap below
  _verify_cleanup() {
    rm -rf ${_SMOKE_HOME:+"$_SMOKE_HOME"} "$_VAULT/captures/install-verify" 2>/dev/null || true
  }
  trap '_um_cleanup; _verify_cleanup' EXIT

  # Same interpreter probe as the hooks' um_find_python: bare python3/python
  # on Windows are often Store app-execution-alias stubs; only a candidate
  # that actually runs counts.
  _VERIFY_PY=""
  for _c in py python3 python; do
    if command -v "$_c" >/dev/null 2>&1 && "$_c" -c '' >/dev/null 2>&1; then
      _VERIFY_PY="$_c"
      break
    fi
  done

  if [ ! -f "$_HOOK_SCRIPT" ]; then
    _vfail "hook-smoke" "stop.sh not found at $_HOOK_SCRIPT"
    _verify_fail=1
  elif [ -z "$_SMOKE_HOME" ] || [ -z "$_VERIFY_PY" ]; then
    _vfail "hook-smoke" "cannot stage smoke (mktemp or python missing)"
    _verify_fail=1
  else
    _SMOKE_TRANSCRIPT="$_SMOKE_HOME/transcript.jsonl"
    printf '%s\n' '{"type":"user","message":{"role":"user","content":"verify smoke transcript"},"timestamp":"2026-01-01T00:00:00Z"}' > "$_SMOKE_TRANSCRIPT"
    # #294: the smoke cwd is a REAL marker-bearing dir nested under the smoke
    # HOME, not the old relative string "install-verify" — the root-naming
    # guard realpaths a relative cwd against the operator's invocation dir
    # and would land this synthetic turn in their REAL project (with the
    # hardcoded cleanup below silently no-op'ing). A `.git` AT the dir makes
    # both the old algorithm (basename of the cwd) and the new one (basename
    # of the nearest marker dir) name it `install-verify`, and nesting under
    # $_SMOKE_HOME reuses the existing rm -rf cleanup.
    _SMOKE_CWD="$_SMOKE_HOME/install-verify"
    # A failed mkdir must surface as ITSELF (review catch): the guard fails
    # closed on a markerless dir (SKIP, no misattribution), but the smoke
    # would then fail with "Check server/token." — a wrong lead.
    mkdir -p "$_SMOKE_CWD/.git" 2>/dev/null || \
      _vfail "hook-smoke" "could not stage the smoke cwd (mkdir $_SMOKE_CWD/.git failed) — the failure below is local, not server/token"
    # Metadata built via json.dumps so the temp paths survive spaces/backslashes.
    _SMOKE_META=$(UM_VERIFY_TRANSCRIPT="$_SMOKE_TRANSCRIPT" UM_VERIFY_CWD="$_SMOKE_CWD" "$_VERIFY_PY" -c '
import json, os
print(json.dumps({
    "session_id": "install-verify",
    "transcript_path": os.environ["UM_VERIFY_TRANSCRIPT"],
    "cwd": os.environ["UM_VERIFY_CWD"],
    "stop_hook_active": False,
}))' 2>/dev/null) || true
    _SMOKE_TOKEN_FILE="${UM_TOKEN_FILE:-$HOME/.um/auth-token}"
    printf '%s' "$_SMOKE_META" | \
      env HOME="$_SMOKE_HOME" UM_SERVER_URL="http://localhost:$_PORT" \
          UM_TOKEN_FILE="$_SMOKE_TOKEN_FILE" \
          ${_TIMEOUT_CMD:+$_TIMEOUT_CMD 60} bash "$_HOOK_SCRIPT" >/dev/null 2>&1 || true
    _SMOKE_LOG=$(cat "$_SMOKE_HOME/.um/hook.log" 2>/dev/null || true)
    if printf '%s' "$_SMOKE_LOG" | grep -q 'posted http=2'; then
      _vpass "hook-smoke" "stop.sh posted a smoke turn to /api/append-turn"
    elif printf '%s' "$_SMOKE_LOG" | grep -q 'skip=writes-disabled'; then
      # A read-only server (this script run directly, or an install made
      # before installer/install.sh turned capture on) — captures are this arc's whole point,
      # so verify fails, but with the flag-naming prescription (not "check
      # your token").
      _vfail "hook-smoke" "captures require UM_MCP_WRITE_ENABLED=true + UM_MOUNT_MODE=rw in server/.env, then: docker compose up -d (from server/)"
      _verify_fail=1
    else
      _vfail "hook-smoke" "stop.sh did not post (hook.log: ${_SMOKE_LOG:-empty}). Check server/token."
      _verify_fail=1
    fi
  fi

  # ── session-end-dry-run ───────────────────────────────────────────────────
  # v2: session-end.sh reads metadata JSON and detaches a POST /api/checkpoint
  # (server-side LLM synthesis). Verify must NOT trigger a real checkpoint —
  # the dry-run feeds empty stdin, which the hook contract handles by logging
  # skip=empty-stdin and exiting 0 (parse, lib sourcing, and log plumbing all
  # exercised; nothing written server-side).
  _SESSION_END="$REPO_ROOT/plugins/claude-code/universal-memory/hooks/session-end.sh"
  if [ ! -f "$_SESSION_END" ]; then
    _vfail "session-end-dry-run" "session-end.sh not found at $_SESSION_END"
    _verify_fail=1
  elif [ -z "$_SMOKE_HOME" ]; then
    # No scratch HOME ⇒ fail outright — falling back to the real ~/.um/hook.log
    # could false-pass on a stale line (and would drop a stray line in it).
    _vfail "session-end-dry-run" "cannot stage dry-run (mktemp failed)"
    _verify_fail=1
  else
    if env HOME="$_SMOKE_HOME" ${_TIMEOUT_CMD:+$_TIMEOUT_CMD 30} bash "$_SESSION_END" </dev/null >/dev/null 2>&1 \
       && grep -q 'session-end skip=empty-stdin' "$_SMOKE_HOME/.um/hook.log" 2>/dev/null; then
      _vpass "session-end-dry-run" "exited 0, logged skip=empty-stdin (no checkpoint posted)"
    else
      _vfail "session-end-dry-run" "session-end.sh dry-run failed. Check env vars and logs."
      _verify_fail=1
    fi
  fi

  # ── cleanup ───────────────────────────────────────────────────────────────
  # The POSTed smoke turn also lands server-side in the vault raw capture for
  # the install-verify project — remove it like the pre-#159 verify did. The
  # counters row + any already-indexed point are accepted best-effort residue.
  _verify_cleanup
  _vpass "cleanup" "removed smoke scratch dir + vault captures/install-verify"

  # ── versions ──────────────────────────────────────────────────────────────
  # Three surfaces update through three different mechanisms — the server
  # container (install.sh --upgrade / compose pull), the `um` CLI (re-run
  # installer/install-cli.sh), and the Claude Code plugin (claude plugin
  # update). Nothing keeps them in step, and until now nothing reported the
  # drift either. Informational by default: an out-of-date CLI is a real
  # problem but not a reason to fail a server verify.
  echo ""
  _SERVER_VER=$(_um_server_version)
  _CLI_VER=$(_um_json_version "$HOME/.local/.claude-plugin/plugin.json")
  _PLUGIN_SRC_VER=$(_um_json_version "$REPO_ROOT/plugins/claude-code/universal-memory/.claude-plugin/plugin.json")
  _PLUGIN_INST_VER=$(_um_json_version "$_PLUGIN_DIR/.claude-plugin/plugin.json")

  _vinfo "version-server"      "${_SERVER_VER:-unknown (is the container running?)}"
  _vinfo "version-cli"         "${_CLI_VER:-not installed}${_CLI_VER:+   (um --version)}"
  _vinfo "version-plugin"      "${_PLUGIN_INST_VER:-not installed}${_PLUGIN_INST_VER:+   (installed)}"
  _vinfo "version-source-tree" "${_PLUGIN_SRC_VER:-unknown}"

  # Skew 1: the client half is NEWER than the server. This is the shape that
  # produces silent capture death — the plugin's routes 404 against a server
  # that predates them, which surfaces only as skip=server-too-old in
  # ~/.um/hook.log and a session-start banner.
  if [ -n "$_SERVER_VER" ]; then
    if [ -n "$_PLUGIN_INST_VER" ] && _um_ver_lt "$_SERVER_VER" "$_PLUGIN_INST_VER"; then
      _vwarn "version-skew" "plugin $_PLUGIN_INST_VER is NEWER than server $_SERVER_VER — upgrade the server first: bash server/install.sh --upgrade"
    fi
    # Skew 2: the server predates the API-always capture contract. The plugin
    # genuinely cannot capture against it, so this one fails the verify.
    if [ -n "$_PLUGIN_INST_VER" ] && _um_ver_lt "$_SERVER_VER" "1.7.0"; then
      _vfail "version-floor" "server $_SERVER_VER predates the /api capture contract (needs >= 1.7.0). The plugin cannot capture against it."
      _verify_fail=1
    fi
  fi

  # Skew 3: the CLI is behind the source tree it was installed from. This is
  # the case that hid for a full release cycle: the server was current, the
  # CLI was not, and the newer release's scripts simply were not on disk.
  if [ -n "$_CLI_VER" ] && [ -n "$_PLUGIN_SRC_VER" ] && _um_ver_lt "$_CLI_VER" "$_PLUGIN_SRC_VER"; then
    _vwarn "version-skew" "um CLI $_CLI_VER is BEHIND this source tree ($_PLUGIN_SRC_VER) — scripts added since $_CLI_VER are missing. Refresh: bash installer/install-cli.sh --no-path"
  fi

  # ── codex-hooks ───────────────────────────────────────────────────────────
  # Only when Codex on THIS machine has the plugin. Codex runs a plugin's hooks
  # only while the user's approval matches, and from 0.164 that approval covers
  # every file in the plugin, so each update leaves them unapproved: nothing is
  # captured from Codex and nothing says so. Advisory by design: Codex is an
  # optional surface, so this never sets _verify_fail, and the helper turns a
  # failing or missing check into "unknown" so it cannot abort this script.
  # It reads Codex's files and runs no codex command.
  _CODEX_HOME_DIR="${CODEX_HOME:-${HOME:+$HOME/.codex}}"
  _CODEX_HOOKS_LIB="$REPO_ROOT/installer/lib/codex-hook-approval.sh"
  if [ -n "$_CODEX_HOME_DIR" ] && [ -d "$_CODEX_HOME_DIR/plugins/cache/universal-memory/universal-memory" ] \
     && [ -f "$_CODEX_HOOKS_LIB" ]; then
    # shellcheck source=../installer/lib/codex-hook-approval.sh
    source "$_CODEX_HOOKS_LIB"
    um_codex_hook_approval "$_CODEX_HOME_DIR" "${_VERIFY_PY:-}"
    case "$UM_CODEX_HOOKS_STATE" in
      approved) _vpass "codex-hooks" "$UM_CODEX_HOOKS_MESSAGE" ;;
      never-approved|needs-approval) _vwarn "codex-hooks" "$UM_CODEX_HOOKS_MESSAGE" ;;
      not-installed) ;;
      *) _vinfo "codex-hooks" "$UM_CODEX_HOOKS_MESSAGE" ;;
    esac
  fi

  echo ""
  if [ "$_verify_fail" -eq 0 ]; then
    echo "All checks passed. Restart Claude Code to activate hooks."
    exit 0
  else
    echo "One or more checks failed. See diagnostics above." >&2
    exit 1
  fi
fi

# ─── --upgrade mode ──────────────────────────────────────────────────────────
# Upgrade a running install, with a net. The v1.8.0 incident is the design
# brief: a published arm64 image whose node_modules/mem0ai had been emptied by
# a partial `npm prune` was pulled, swapped into the running stack, and
# crash-looped in production. Recovery took a hand-written rollback script,
# which itself had a bug — it rebuilt the container's `-p` port bindings from
# `docker inspect` of a container already in `Restarting` state, which reports
# none, so the server came back UNREACHABLE. Both bugs are fixed elsewhere; the
# lesson that the upgrade procedure belongs in the product is fixed here.
#
# The ORDER is the whole feature:
#   record → pull → PRE-FLIGHT → swap → health-verify → auto-rollback
#
#   • Pre-flight runs the NEW image in a throwaway container while the OLD one
#     is still serving, so a broken image is caught before it can cause an
#     outage rather than after.
#   • Every container operation goes through `_compose` — compose owns ports,
#     mounts, network and env. Hand-rolling `docker run` is precisely what
#     turned the incident's recovery into a second outage.
if [ "${1:-}" = "--upgrade" ]; then
	# Nothing here may read the caller's stdin: from a deploy script piped to a
	# shell (ssh host 'bash -s' < deploy.sh) it is the rest of that script, and
	# compose reads it whenever it has a question and no terminal. Compose
	# v5.0.0's `up -d` asked whether to recreate a changed named volume and took
	# `echo N` from such a script, which went on to run `EXT-LINE-RAN`.
	exec </dev/null
	_uinfo() { printf '\033[1;34m[upgrade]\033[0m %s\n' "$*"; }
	_uok()   { printf '\033[1;32m[upgrade]\033[0m %s\n' "$*"; }
	_uwarn() { printf '\033[1;33m[upgrade]\033[0m %s\n' "$*"; }
	_ufail() { printf '\033[1;31m[upgrade]\033[0m %s\n' "$*" >&2; exit 1; }

	# ── Argument contract ─────────────────────────────────────────────────────
	# Sole-argument mode, optionally carrying a version: `--upgrade` or
	# `--upgrade 1.8.1`. Anything else is rejected rather than silently
	# ignored — same precedent as --verify.
	_UPG_VERSION="${2:-}"
	[ "$#" -le 2 ] || _ufail "--upgrade takes at most one argument (a version). Got: $*"
	case "$_UPG_VERSION" in
		-*) _ufail "--upgrade must be the sole argument; do not combine with $_UPG_VERSION." ;;
	esac
	if [ -n "$_UPG_VERSION" ] && ! [[ "$_UPG_VERSION" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
		_ufail "Invalid version '$_UPG_VERSION'. Expected a published image tag, e.g. 1.8.1 or latest."
	fi
	# Operators reach for the git tag (v1.8.1); GHCR publishes bare semver
	# (1.8.1). Translate rather than let the registry answer "manifest unknown".
	if [[ "$_UPG_VERSION" =~ ^v[0-9] ]]; then
		_UPG_VERSION="${_UPG_VERSION#v}"
		_uinfo "Reading that as version '$_UPG_VERSION' (published tags are bare semver)."
	fi

	_um_load_env_file
	# #320: the swap re-publishes whatever UM_QDRANT_PORT says; say it out loud.
	_qbad="$(_um_qdrant_nonloopback)"
	if [ -n "$_qbad" ]; then
		while IFS= read -r _l; do _uwarn "$_l"; done < <(_um_qdrant_warning_lines "$_qbad")
	fi
	# Provisional; step 1 replaces it with what compose reports for the
	# actually-running container (a host override can republish the port).
	_UPG_HEALTH="http://localhost:$(_um_port)/health"
	# Protective tag for the rollback image (BLOCKER-1). See step 1.
	_UPG_ROLLBACK_TAG_NAME="um-rollback:previous"

	# UM_IMAGE beats UM_VERSION in docker-compose.yml's `image:` line, so a
	# pinned UM_IMAGE would silently ignore the version that was asked for.
	# Upgrading to something other than what the operator typed is the exact
	# class of surprise this mode exists to prevent.
	if [ -n "$_UPG_VERSION" ] && [ -n "${UM_IMAGE:-}" ]; then
		_ufail "UM_IMAGE is set ($UM_IMAGE) and takes precedence over the version you asked for ($_UPG_VERSION).
  Unset UM_IMAGE (or edit it in $ENV_FILE) and re-run, or point UM_IMAGE at the image you want."
	fi
	[ -n "$_UPG_VERSION" ] && export UM_VERSION="$_UPG_VERSION"

	command -v docker >/dev/null 2>&1 || _ufail "Docker not found. Install Docker Engine first: https://docs.docker.com/engine/install/"
	docker compose version >/dev/null 2>&1 || _ufail "Docker Compose v2 not found. Update Docker Desktop or install the compose plugin."
	docker info >/dev/null 2>&1 || _ufail "Docker daemon not reachable. Start Docker Desktop (or the docker service) and re-run."
	[ -f "$COMPOSE_FILE" ] || _ufail "Not finding $COMPOSE_FILE — run this from the repo's server/ directory or via ./install.sh."


	echo ""
	echo "[upgrade] Upgrading the universal-memory server."

	# ── Step 1/5: record the rollback target ─────────────────────────────────
	echo ""
	echo "[upgrade] Step 1/5 — recording the running image (rollback target)..."
	_UPG_CID=$(_compose ps -q memory-server 2>/dev/null | head -1 || true)
	if [ -z "$_UPG_CID" ]; then
		_ufail "No running memory-server container found — nothing to upgrade, and no image to roll back to.
  If the stack is stopped:  $(_compose_hint 'up -d')
  If this is a new install: bash installer/install.sh --server (from the checkout)"
	fi
	# Record the image ID (sha256), NOT .Config.Image (the tag). On the common
	# latest→latest upgrade the tag is byte-identical before and after the
	# pull, so "roll back to the tag" would restore the very image being rolled
	# back FROM. The ID pins the exact bits now serving.
	_UPG_ROLLBACK_ID=$(docker inspect -f '{{.Image}}' "$_UPG_CID" 2>/dev/null || true)
	_UPG_ROLLBACK_TAG=$(docker inspect -f '{{.Config.Image}}' "$_UPG_CID" 2>/dev/null || true)
	if [ -z "$_UPG_ROLLBACK_ID" ]; then
		_ufail "Could not determine the image behind container $_UPG_CID — refusing to upgrade with no rollback target.
  Check: docker inspect $_UPG_CID"
	fi

	# ...but an ID alone is not a durable handle. On the containerd image store
	# (the default since Docker Engine 29) `docker build -t <tag>` DELETES the
	# image the tag used to point at — even while a container is running from
	# it. Under UM_BUILD_LOCAL, step 2 rebuilds exactly the tag this container
	# came from, so by rollback time the recorded ID would no longer exist and
	# `UM_IMAGE=sha256:<id>` would be read as repo "sha256" / tag "<id>",
	# sending compose to a registry for an image that was never pushed.
	# A tag of our own is a reference that keeps the image alive, and it makes
	# the recovery commands printed below durable and readable.
	_UPG_ROLLBACK_REF="$_UPG_ROLLBACK_ID"
	if docker tag "$_UPG_ROLLBACK_ID" "$_UPG_ROLLBACK_TAG_NAME" >/dev/null 2>&1; then
		_UPG_ROLLBACK_REF="$_UPG_ROLLBACK_TAG_NAME"
	else
		_uwarn "Could not tag the running image as $_UPG_ROLLBACK_TAG_NAME — rolling back by ID instead."
		_uwarn "  If step 2 rebuilds this tag locally, that ID may not survive; consider upgrading with the stack stopped."
	fi
	_uok "Rollback target: ${_UPG_ROLLBACK_TAG:-<untagged>} ($_UPG_ROLLBACK_ID)"
	[ "$_UPG_ROLLBACK_REF" = "$_UPG_ROLLBACK_TAG_NAME" ] && _uinfo "Pinned as $_UPG_ROLLBACK_TAG_NAME so a local rebuild cannot destroy it."

	# Ask compose where the running service is actually published. A host
	# override file can REPLACE the `ports:` list (`!override`), which config
	# alone cannot be assumed to reflect at every call site — and a health URL
	# pointing at an unbound port fails every poll, which this script would
	# otherwise report as "the server is DOWN" and roll back a healthy upgrade.
	# The container listens on 6335 by contract (compose `environment:` pin).
	# Shared with --verify (#184) via _um_compose_port so the two modes can
	# never resolve this differently.
	_UPG_PORT="$(_um_compose_port)"
	if [ -n "$_UPG_PORT" ]; then
		# Connect over loopback regardless of the reported bind address: a
		# 0.0.0.0 binding is reachable there, and 0.0.0.0 is not a valid
		# destination on every platform.
		_UPG_HEALTH="http://localhost:$_UPG_PORT/health"
	else
		_uwarn "compose could not report a published port; falling back to MEM0_MCP_PORT."
	fi
	_uinfo "Health endpoint: $_UPG_HEALTH"

	# Ctrl-C after the swap has started but before the verdict leaves the stack
	# on an unverified image with no rollback having run. Exiting silently
	# there is the one path that can strand an operator without instructions.
	_UPG_SWAPPED=0
	# shellcheck disable=SC2329  # invoked indirectly by the trap below
	_upg_on_interrupt() {
		echo "" >&2
		if [ "${_UPG_SWAPPED:-0}" = "1" ]; then
			printf '\033[1;31m[upgrade]\033[0m %s\n' "Interrupted AFTER the swap started — the stack may be running the new, unverified image." >&2
			printf '\033[1;31m[upgrade]\033[0m %s\n' "  Roll back:  cd $_UM_SCRIPT_DIR_Q && UM_IMAGE=$_UPG_ROLLBACK_REF docker compose up -d" >&2
			if [ -n "$(_um_env_file_value QDRANT__SERVICE__API_KEY)" ]; then
				printf '\033[1;31m[upgrade]\033[0m %s\n' "    If that is 1.32.2 or older, first delete the QDRANT__SERVICE__API_KEY line from $ENV_FILE." >&2
			fi
			printf '\033[1;31m[upgrade]\033[0m %s\n' "  Or verify:  curl $_UPG_HEALTH" >&2
		else
			printf '\033[1;32m[upgrade]\033[0m %s\n' "Interrupted before the swap — your running server is untouched." >&2
		fi
		exit 130
	}
	trap _upg_on_interrupt INT TERM

	# ── Step 2/5: resolve + fetch the target image ───────────────────────────
	echo ""
	echo "[upgrade] Step 2/5 — resolving and fetching the target image..."
	# Resolve the target from compose's OWN normalized config, so a customized
	# compose file — or the UM_BUILD_LOCAL override stack — is honored.
	# Pre-flighting a different image than the one compose goes on to deploy
	# would defeat the entire point of pre-flighting.
	#
	# Deliberately NOT `config --images memory-server`: that also emits the
	# images of everything the service `depends_on` (qdrant), in unspecified
	# order, so taking the first line can hand back qdrant's image instead.
	# Match the service by NAME and take its `image:` key.
	_UPG_IMAGE=$(_um_service_image memory-server)
	if [ -z "$_UPG_IMAGE" ]; then
		# Fallback: mirror the default in docker-compose.yml's memory-server
		# `image:` line. Pinned against drift by install.test.sh (T26).
		_UPG_IMAGE="${UM_IMAGE:-ghcr.io/goldenwo/universal-memory-server:${UM_VERSION:-latest}}"
	fi
	_uinfo "Target image: $_UPG_IMAGE"
	if [ "${UM_BUILD_LOCAL:-0}" = "1" ]; then
		_uinfo "UM_BUILD_LOCAL=1 — building from local source instead of pulling."
		_compose build memory-server 2>&1 | sed 's/^/[compose] /' \
			|| _ufail "Build failed. The running server was NOT touched and is still serving."
	else
		_compose pull memory-server 2>&1 | sed 's/^/[compose] /' \
			|| _ufail "Pull failed. The running server was NOT touched and is still serving.
  Confirm the tag exists: $_UPG_IMAGE"
	fi
	_um_fetch_qdrant_images \
		|| _ufail "Could not fetch $_UM_MISSING_IMAGE. The running server was NOT touched and is still serving."

	# ── Step 3/5: PRE-FLIGHT (the load-bearing step) ─────────────────────────
	echo ""
	echo "[upgrade] Step 3/5 — pre-flighting the new image (running server still up)..."
	# Import the two things whose absence produced the v1.8.0 crash-loop:
	# mem0ai/oss (the dependency the partial prune deleted) and the server's own
	# lib/stats.mjs, which transitively pulls in logger + obs-fallback +
	# capture-events, so a broader slice of the app is proven loadable than a
	# single dependency probe would. Throwaway container: --rm, no ports, no
	# volumes, no env — it cannot reach the running stack or the vault.
	_UPG_PREFLIGHT_RC=0
	_UPG_PREFLIGHT_OUT=$(${_TIMEOUT_CMD:+$_TIMEOUT_CMD 120} docker run --rm --entrypoint node "$_UPG_IMAGE" \
		--input-type=module -e "await import('mem0ai/oss'); await import('./lib/stats.mjs');" 2>&1) || _UPG_PREFLIGHT_RC=$?
	if [ "$_UPG_PREFLIGHT_RC" -ne 0 ]; then
		printf '%s\n' "$_UPG_PREFLIGHT_OUT" | sed 's/^/[preflight] /' >&2
		_ufail "Pre-flight FAILED (exit $_UPG_PREFLIGHT_RC) — $_UPG_IMAGE cannot load its own dependencies.

  NOTHING WAS SWAPPED. Your running server is untouched and still serving.

  Do not deploy this tag. Upgrade to a known-good version instead:
    bash server/install.sh --upgrade <version>
  If this tag is a fresh release, its image build is broken — please report it."
	fi
	_uok "Pre-flight passed — the new image loads mem0ai/oss and lib/stats.mjs."
	# #400: the image above loads, but would it boot with THIS configuration? A
	# value the new image refuses (a malformed checked knob, an unpriced model
	# pin) used to show only after the swap, as a crash-loop and an auto-rollback.
	_UPG_ENVCHECK_RC=0
	_um_check_env_in_image || _UPG_ENVCHECK_RC=$?
	case "$_UPG_ENVCHECK_RC" in
		0) _uok "Pre-flight passed — the new image accepts this configuration." ;;
		1)
			_um_envcheck_reason "$_UM_ENVCHECK_OUT" | sed 's/^/[preflight] /' >&2
			_ufail "Pre-flight FAILED — $_UPG_IMAGE would refuse to boot with this configuration (the FATAL line above says why).

  NOTHING WAS SWAPPED. Your running server is untouched and still serving.

  Fix $ENV_FILE and re-run: bash server/install.sh --upgrade${_UPG_VERSION:+ $_UPG_VERSION}" ;;
		3) _uinfo "$_UPG_IMAGE predates the config check (bin/check-env.mjs); skipping it." ;;
		*)
			_um_envcheck_reason "$_UM_ENVCHECK_OUT" | sed 's/^/[preflight] /' >&2
			_uwarn "Could not run the config check (exit $_UPG_ENVCHECK_RC); going on — the health check after the swap still guards it." ;;
	esac

	# Qdrant's password. A new one stays out of .env until the new server is healthy,
	# so a rollback, a Ctrl-C or a lost connection has nothing to undo.
	_UPG_NEW_QDRANT_KEY=0
	_UPG_NO_KEY_WHY="$_UM_NO_QDRANT_KEY"
	_UPG_TAKES_KEY=0
	_um_image_takes_qdrant_key "$_UPG_ENVCHECK_RC" || _UPG_TAKES_KEY=$?
	if [ -n "$(_um_env_file_value QDRANT__SERVICE__API_KEY)" ]; then
		[ "$_UPG_TAKES_KEY" -ne 1 ] || _ufail "Pre-flight FAILED — $_UPG_IMAGE cannot sign in to Qdrant with the password in $ENV_FILE, so it would not start.

  NOTHING WAS SWAPPED. Your running server is untouched and still serving.

  To run this version, delete the QDRANT__SERVICE__API_KEY line from $ENV_FILE and re-run: bash server/install.sh --upgrade${_UPG_VERSION:+ $_UPG_VERSION}"
	elif [ "$_UPG_TAKES_KEY" -eq 0 ]; then
		if ! _um_next_start_is_same_image; then
			_UPG_PIN="UM_VERSION=${UM_VERSION:-}"
			[ -z "${UM_IMAGE:-}" ] || _UPG_PIN="UM_IMAGE=$UM_IMAGE"
			_UPG_NO_KEY_WHY="Qdrant has no password yet: the next plain 'docker compose up -d' may start an older version, which cannot use one. To get one, add $_UPG_PIN to $ENV_FILE and run --upgrade again."
		elif _um_new_qdrant_key; then
			_UPG_NEW_QDRANT_KEY=1
		fi
	fi

	# ── Step 4/5: swap ───────────────────────────────────────────────────────
	echo ""
	echo "[upgrade] Step 4/5 — swapping the container (compose owns ports/mounts/network)..."
	_um_ensure_history_dir
	_uinfo "Checking the memory store. If the new Qdrant needs it converted, that takes seconds, on a slow disk minutes."
	_UPG_CONVERT_RC=0
	_um_convert_store || _UPG_CONVERT_RC=$?
	case "$_UPG_CONVERT_RC" in
		0) ;;
		1) _ufail "The new Qdrant could not be prepared; the lines above say why.
  NOTHING WAS SWAPPED. The store was not changed, and your server and the Qdrant it had are running." ;;
		*) _ufail "The new Qdrant could not be prepared; the lines above say why.
  The server was not swapped, but no Qdrant is running, so it cannot reach the memories. None are lost.
  Do not start Qdrant in another way. Fix the cause and re-run: bash server/install.sh --upgrade${_UPG_VERSION:+ $_UPG_VERSION}" ;;
	esac
	_UPG_SWAPPED=1
	_UPG_SWAP_RC=0
	trap _upg_on_interrupt INT TERM
	_compose up -d 2>&1 | sed 's/^/[compose] /' || _UPG_SWAP_RC=$?

	# ── Step 5/5: health-verify, else auto-rollback ──────────────────────────
	echo ""
	echo "[upgrade] Step 5/5 — waiting for $_UPG_HEALTH (up to $((_UM_POLL_ATTEMPTS * 2))s)..."
	_UPG_HEALTHY=0
	_UPG_WHY=""
	if [ "$_UPG_SWAP_RC" -ne 0 ]; then
		_UPG_WHY="compose up -d failed (exit $_UPG_SWAP_RC)."
	else
		_UPG_POLL_RC=0
		_um_poll_health "$_UPG_HEALTH" "$_UM_POLL_ATTEMPTS" || _UPG_POLL_RC=$?
		case "$_UPG_POLL_RC" in
			0)
				# A 200 on the port only proves SOMETHING is listening there —
				# a stale container from a half-finished migration answers just
				# as well, and would let a failed swap report success. Confirm
				# the container compose is running is built from the image we
				# actually pre-flighted.
				_UPG_NEW_CID=$(_compose ps -q memory-server 2>/dev/null | head -1 || true)
				_UPG_RUNNING_ID=$(docker inspect -f '{{.Image}}' "$_UPG_NEW_CID" 2>/dev/null || true)
				_UPG_TARGET_ID=$(docker image inspect -f '{{.Id}}' "$_UPG_IMAGE" 2>/dev/null || true)
				if [ -z "$_UPG_TARGET_ID" ] || [ -z "$_UPG_RUNNING_ID" ]; then
					_uwarn "Could not confirm which image is serving; treating health as authoritative."
					_UPG_HEALTHY=1
				elif [ "$_UPG_RUNNING_ID" = "$_UPG_TARGET_ID" ]; then
					_UPG_HEALTHY=1
				else
					_UPG_WHY="$_UPG_HEALTH answered, but the running container is $_UPG_RUNNING_ID, not the upgraded image ($_UPG_TARGET_ID) — the swap did not take."
				fi
				;;
			2)  _UPG_WHY="The new container is CRASH-LOOPING (docker reports it restarting). Not waiting out the clock." ;;
			*)  _UPG_WHY="The new container never reported healthy at $_UPG_HEALTH within $((_UM_POLL_ATTEMPTS * 2))s." ;;
		esac
	fi

	if [ "$_UPG_HEALTHY" != "1" ]; then
		_uwarn "$_UPG_WHY"
		echo ""
		echo "[upgrade] --- container logs (last 50 lines each) ---"
		_compose logs --tail 50 2>&1 | sed 's/^/[logs] /' || true
		echo ""
		echo "[upgrade] AUTO-ROLLBACK — restoring the image that was running..."
		_uwarn "Restoring ${_UPG_ROLLBACK_TAG:-previous image} as $_UPG_ROLLBACK_REF"
		_uwarn "Only the server goes back. Qdrant keeps the version of this checkout, so do not start an older"
		_uwarn "checkout before reading 'Crossing v1.33.0' in README.md: it can overwrite memories."
		# Shell env beats .env for compose interpolation, so exporting UM_IMAGE
		# overrides the `image:` line for this recreate. Exported (not an
		# inline VAR=x prefix) because assignment-prefixes on shell FUNCTIONS
		# have shell/mode-dependent persistence — not something a rollback path
		# should be betting on.
		export UM_IMAGE="$_UPG_ROLLBACK_REF"
		# Back to the password in .env, or to none: a new one is only in this shell.
		unset QDRANT__SERVICE__API_KEY
		_UPG_RB_RC=0
		_compose up -d 2>&1 | sed 's/^/[compose] /' || _UPG_RB_RC=$?
		# A failed compose up says nothing about what is running: it can stop before
		# it touches the container, leaving the old one serving. It started nothing
		# to wait for, so one probe answers that.
		_UPG_RB_ATTEMPTS="$_UM_POLL_ATTEMPTS"
		[ "$_UPG_RB_RC" -eq 0 ] || _UPG_RB_ATTEMPTS=1
		_UPG_RB_POLL_RC=0
		_um_poll_health "$_UPG_HEALTH" "$_UPG_RB_ATTEMPTS" || _UPG_RB_POLL_RC=$?
		if [ "$_UPG_RB_RC" -eq 0 ] && [ "$_UPG_RB_POLL_RC" -eq 0 ]; then
			echo ""
			_uok "ROLLBACK SUCCEEDED — ${_UPG_ROLLBACK_TAG:-the previous image} is running and healthy at $_UPG_HEALTH."
			_uwarn "The upgrade to $_UPG_IMAGE did NOT take. Check the logs above before retrying."
			# The rollback is only in effect for THIS container. .env still
			# resolves to the version that just failed, and on a moving tag the
			# bad image is still what `latest` points at locally — so the next
			# plain `up -d` would quietly re-apply it.
			_uwarn "Rollback is NOT durable yet. To keep it across the next '$(_compose_hint 'up -d')':"
			_uwarn "  add UM_IMAGE=$_UPG_ROLLBACK_REF (or a known-good UM_VERSION) to $ENV_FILE"
			exit 1
		fi
		_UPG_RB_RECOVER="  Recover manually:
    cd $_UM_SCRIPT_DIR_Q && UM_IMAGE=$_UPG_ROLLBACK_REF docker compose up -d
    curl $_UPG_HEALTH
  Then check: $(_compose_hint 'logs')"
		if [ -n "$(_um_env_file_value QDRANT__SERVICE__API_KEY)" ]; then
			_UPG_RB_RECOVER="$_UPG_RB_RECOVER
  If that image is 1.32.2 or older, first delete the QDRANT__SERVICE__API_KEY line from $ENV_FILE: it cannot use one."
		fi
		echo ""
		if [ "$_UPG_RB_POLL_RC" -eq 0 ]; then
			_ufail "ROLLBACK FAILED — compose up -d failed (exit $_UPG_RB_RC), but the server still answers at $_UPG_HEALTH. Which image it is running is not confirmed.
$_UPG_RB_RECOVER"
		fi
		_ufail "ROLLBACK FAILED — the server is DOWN and needs a hand.
$_UPG_RB_RECOVER"
	fi

	# The upgrade stands: from here on Ctrl-C has nothing to roll back.
	trap 'exit 130' INT TERM
	if [ "$_UPG_NEW_QDRANT_KEY" = 1 ]; then
		if _um_save_qdrant_key; then
			_uok "Qdrant now has a password: QDRANT__SERVICE__API_KEY in $ENV_FILE."
		else
			_uwarn "Could not write $ENV_FILE, so Qdrant's new password lasts only until the next 'docker compose up -d'."
		fi
	elif [ -z "$(_um_env_file_value QDRANT__SERVICE__API_KEY)" ]; then
		_uwarn "$_UPG_NO_KEY_WHY"
	fi

	# ── Post-success: refresh the um CLI ─────────────────────────────────────
	# The `um` CLI (um-alert, um-search, um-state, ...) is a COPY of this repo's
	# scripts under ~/.local/share/um. It has no self-update path, so it stays
	# at whatever version was installed until someone re-runs the installer by
	# hand. That is how a host came to run a current server with a CLI a full
	# release behind — and why that release's capture-freshness cron could not
	# be installed: um-alert.sh did not exist in that tree, with nothing
	# anywhere reporting the gap.
	#
	# --upgrade already has the source tree and has just verified the server, so
	# it is the one moment where refreshing the CLI is both safe and obvious.
	# STRICTLY best-effort: the server upgrade has ALREADY SUCCEEDED here, and
	# nothing below may fail it, roll it back, or change its exit code.
	_UPG_CLI_DIR="${UM_CLI_DIR:-$HOME/.local/share/um/cli}"
	_UPG_CLI_INSTALLER="$REPO_ROOT/installer/install-cli.sh"
	if [ -d "$_UPG_CLI_DIR" ]; then
		echo ""
		echo "[upgrade] Refreshing the um CLI so it matches the server..."
		if [ ! -f "$_UPG_CLI_INSTALLER" ]; then
			# Tarball or partial tree: the CLI is installed but its installer is
			# not here to re-run. Say so loudly — a silently stale CLI is the
			# exact failure this step exists to end.
			_uwarn "CLI is installed at $_UPG_CLI_DIR, but $_UPG_CLI_INSTALLER is missing."
			_uwarn "  Your CLI is now OLDER than your server. From a full source tree, run:"
			_uwarn "    bash installer/install-cli.sh --no-path"
		# --no-path is load-bearing. install-cli.sh rewrites the whole shell rc
		# marker block from the CURRENT environment, and --upgrade runs in
		# whatever environment the operator happened to start it from — so
		# refreshing without it would rewrite their profile's UM_SUMMARIZER,
		# UM_SERVER_URL and paths from the upgrade's environment. An upgrade
		# must not touch shell profiles.
		elif bash "$_UPG_CLI_INSTALLER" --yes --no-path 2>&1 | sed 's/^/[cli] /'; then
			_UPG_CLI_VER=$(_um_json_version "$HOME/.local/.claude-plugin/plugin.json")
			_uok "um CLI refreshed${_UPG_CLI_VER:+ to $_UPG_CLI_VER}."
		else
			_uwarn "CLI refresh FAILED. The server upgrade is fine and still healthy — only the CLI is stale."
			_uwarn "  Re-run it yourself:  bash $(printf '%q' "$_UPG_CLI_INSTALLER") --no-path"
		fi
	fi

	# ── Success ──────────────────────────────────────────────────────────────
	_UPG_HEALTH_BODY=$(curl -sf --max-time 5 "$_UPG_HEALTH" 2>/dev/null || true)
	echo ""
	# Quoted delimiter + printf for the dynamic lines: the health body is a
	# server-controlled string, and an unquoted heredoc would run any `$(...)`
	# or backticks inside it as shell.
	cat <<'EOF'
╔═════════════════════════════════════════════════════════════════════╗
EOF
	printf '║ Upgrade complete — server healthy at %s\n' "$_UPG_HEALTH"
	printf '║\n'
	printf '║   now:    %s\n' "$_UPG_IMAGE"
	printf '║   was:    %s (%s)\n' "${_UPG_ROLLBACK_TAG:-<untagged>}" "$_UPG_ROLLBACK_ID"
	printf '║   health: %s\n' "${_UPG_HEALTH_BODY:-<no body>}"
	cat <<'EOF'
║
║ What changed: see the GitHub release notes for this version
║
║ The server is only one of three surfaces. If you use the Claude Code
║ plugin, update it too:  claude plugin update universal-memory
║ Update order: server first, then `claude plugin update universal-memory`, then the CLI
║
EOF
	printf '║ To revert to the previous image:\n'
	if [ -n "$(_um_env_file_value QDRANT__SERVICE__API_KEY)" ]; then
		printf '║   (if that is 1.32.2 or older, first delete the QDRANT__SERVICE__API_KEY line\n'
		printf '║   from server/.env: it cannot use a Qdrant password and would not start)\n'
	fi
	printf '║   cd %s && UM_IMAGE=%s docker compose up -d\n' "$_UM_SCRIPT_DIR_Q" "$_UPG_ROLLBACK_REF"
	cat <<'EOF'
╚═════════════════════════════════════════════════════════════════════╝
EOF
	if [ -n "$_UPG_VERSION" ]; then
		echo ""
		info "This version was pinned for this run only. To make it stick across"
		info "a plain '$(_compose_hint 'up -d')', add UM_VERSION=$_UPG_VERSION to $ENV_FILE."
	fi
	exit 0
fi

# ─── CLI arg parsing (--yes / -y) ────────────────────────────────────────────
# --yes/-y is a user-facing shortcut for "run non-interactively with sensible
# defaults." It implies UM_NONINTERACTIVE=1 but is friendlier:
#   - default vault dir to $HOME/.um/vault if UM_VAULT_DIR unset
#   - use env OPENAI_API_KEY if present; if absent AND no `claude` CLI,
#     proceed with a warning (UM_SUMMARIZER=openai) instead of failing
#   - accept "copy" for plugin install without asking
#   - append to shell profile without confirmation
# --verify is already handled above (early exit); do not re-parse it here.
for _arg in "$@"; do
	case "$_arg" in
		--yes|-y)
			UM_YES=1
			UM_NONINTERACTIVE=1
			;;
		--skip-docker)
			UM_SKIP_DOCKER=1
			;;
		--verify)
			# Handled above; reaching here means the user combined flags.
			# Honor the --verify early-exit behavior by rejecting the combo.
			fail "--verify must be the sole argument; do not combine with --yes."
			;;
		--upgrade)
			# Same as --verify: handled above as a sole-argument early-exit
			# mode, so reaching here means it was passed after another flag.
			fail "--upgrade must be the sole argument; do not combine with --yes."
			;;
	esac
done

# When --yes is set, backfill any missing required vars with defaults so the
# UM_NONINTERACTIVE strict-check below does not `:?` abort. This is the one
# place where `--yes` diverges from `UM_NONINTERACTIVE=1`: it tolerates a
# missing OPENAI_API_KEY and falls back to an empty string (no summaries).
if [ "${UM_YES:-0}" = "1" ]; then
	: "${UM_VAULT_DIR:=$HOME/.um/vault}"
	# Allow OPENAI_API_KEY to be empty — we handle the fallback path below.
	: "${OPENAI_API_KEY:=}"
	# MEM0_USER_ID: if absent, use a safe default namespace. Users can override
	# later by editing server/.env.
	: "${MEM0_USER_ID:=default}"
	: "${MEM0_MCP_PORT:=6335}"
	: "${UM_SUMMARY_ENABLED:=true}"
	: "${UM_TEMPORAL_DECAY:=false}"
	# UM_OPENAI_API_KEY falls back to OPENAI_API_KEY (which may itself be empty).
	: "${UM_OPENAI_API_KEY:=$OPENAI_API_KEY}"
	export UM_VAULT_DIR OPENAI_API_KEY MEM0_USER_ID MEM0_MCP_PORT \
		UM_SUMMARY_ENABLED UM_TEMPORAL_DECAY UM_OPENAI_API_KEY
fi

# ─── Prereq checks ───────────────────────────────────────────────────────────
if [ "${UM_SKIP_DOCKER:-0}" -eq 1 ]; then
	info "Skipping docker stack (--skip-docker set)."
else
	command -v docker >/dev/null 2>&1 || fail "Docker not found. Install Docker Engine first: https://docs.docker.com/engine/install/"
	docker compose version >/dev/null 2>&1 || fail "Docker Compose v2 not found. Update Docker Desktop or install the compose plugin."
	docker info >/dev/null 2>&1 || fail "Docker daemon not reachable. Start Docker Desktop (or the docker service) and re-run."
fi

[ -f "$ENV_EXAMPLE" ] || fail "Not finding $ENV_EXAMPLE — are you running this from the repo's server/ directory or via ./install.sh?"
[ -f "$COMPOSE_FILE" ] || fail "Not finding $COMPOSE_FILE."

ok "Docker is running and server files are present."

# ─── pyyaml availability ─────────────────────────────────────────────────────
# Shell hooks (Phase C) use python3 + pyyaml to parse session frontmatter.
# Flag missing pyyaml now so users don't hit cryptic errors at hook time.
# From /: python3 -c puts the working directory first on sys.path, so a
# yaml.py left in it would run as the user.
(cd / && python3 -c 'import yaml') 2>/dev/null || {
	fail "pyyaml is not available. Install it: sudo apt install python3-yaml (Debian/Ubuntu; pip refuses on 24.04), or pip install pyyaml (macOS / venv)"
}
ok "pyyaml is available."

# ─── v0.6: was-existing-install probe (spec §4.2 — delta summary gating) ────
# Captured BEFORE any .env writes so the end-of-run post-install delta summary
# (Part C) can tell upgrading users ("fresh .env existed at start") apart from
# first-time users ("no .env at start"). Must stay above the token block —
# token generation doesn't touch .env, but the subsequent .env writer does.
UM_WAS_EXISTING_INSTALL=0
if [ -f "$ENV_FILE" ]; then
	UM_WAS_EXISTING_INSTALL=1
fi

# ─── v0.6: UM_AUTH_TOKEN preservation + generation (spec §4.2) ───────────────
# On re-run, read UM_AUTH_TOKEN out of existing .env and reuse it so already-
# running remote clients (Claude.ai tunnel, Custom GPT, Codex plugin on
# different boxes) don't have their cached token silently invalidated by a
# fresh install. Only generate a new 64-char hex token on true first run
# (no pre-existing value in env OR in .env). It is mirrored to ~/.um/auth-token
# after the last prompt (see the note there).
#
# This block is placed BEFORE the prompt/collection loop so that the
# resulting UM_AUTH_TOKEN is already in the environment by the time the
# .env-write block runs. It's idempotent: running install.sh N times
# against the same .env produces the same token across all N runs.
#
# Direct-invocation callers (server/install.sh without installer/install.sh
# in front) get the same preservation — this is the single source of truth
# for the token lifecycle. installer/install.sh's check_prereqs mirrors the
# "is a token already available" test below to decide whether openssl is a
# prerequisite; change them together.
#
# The .env token, when there is one, wins over the environment (#400, operator
# ruling): .env is what the server reads, and the installer's marker block
# exports UM_AUTH_TOKEN from ~/.um/auth-token into every login shell, so a
# shell opened before a rotation still holds the rotated-away token. A re-run
# from it used to write that token back and recreate the server, and clients
# holding the new one got 401. A differing export is reported (never printed)
# and not used; rotation is an edit to .env (server/README.md). An export is the
# token only when .env has none: a pre-generated token for a first install.
if [ -f "$ENV_FILE" ]; then
	# Read as compose (and so the server) reads it: the last line's bare value.
	# Reusing the first line of a token rotated by appending one, or keeping
	# its quotes and inline comment, would change the bearer token every client
	# holds. Empty when .env lacks the key (the v0.5 → v0.6 upgrade case), which
	# lets the generation branch handle the fresh-token path downstream.
	_UM_AT_EXISTING=$(_um_env_file_value UM_AUTH_TOKEN)
	if [ -n "$_UM_AT_EXISTING" ]; then
		if [ -n "${UM_AUTH_TOKEN:-}" ] && [ "$UM_AUTH_TOKEN" != "$_UM_AT_EXISTING" ]; then
			warn "UM_AUTH_TOKEN in this shell differs from the one in $ENV_FILE — keeping the .env token."
			warn "  A shell opened before a token rotation still exports the old one; a new shell picks up the current token."
			warn "  To rotate it, edit .env: server/README.md, \"Advanced: rotating UM_AUTH_TOKEN\"."
		fi
		UM_AUTH_TOKEN="$_UM_AT_EXISTING"
		info "Reusing existing UM_AUTH_TOKEN from .env."
	fi
	unset _UM_AT_EXISTING
fi
if [ -z "${UM_AUTH_TOKEN:-}" ]; then
	command -v openssl >/dev/null 2>&1 \
		|| fail "openssl not found in PATH. UM_AUTH_TOKEN cannot be generated. Install openssl (apt/brew/choco) or export a pre-generated UM_AUTH_TOKEN."
	UM_AUTH_TOKEN=$(openssl rand -hex 32)
	info "Generated new UM_AUTH_TOKEN."
fi
export UM_AUTH_TOKEN

# ─── Collect required values ─────────────────────────────────────────────────
# _um_read [-s] [-w] <var> <way out>: every prompt reads its answer into <var>
# here (-s hides it; -w keeps the whole line, as a value needs, where a choice
# is trimmed like a bare read). A piped install (`curl ... | bash` with no
# --yes) has no terminal, so its stdin is already at its end, and a bare read
# then ended the run under set -e with only the question on screen; with no
# answer this fails with <way out> instead. An answer on a last line with no
# newline still counts. <way out> is read on every call, so a call without one
# fails the first time it runs, not only at EOF.
# <var> is emptied first: a read that cannot read at all (stdin open write-only,
# as nohup leaves it) assigns nothing, and the 401 re-entry then took the
# rejected key it still held for an answer and validated it again forever.
# Stdin ending is never an answer, not even the prompt's default: a cut-off script
# must not finish an install on defaults (the operator's call, #407), and --yes is
# how a run says so.
# With a .env in place, --yes alone is not a safe way out: it takes the
# namespace, port, vault and keys from the environment or the defaults (the
# TEOF --yes case pins which). --upgrade is named only for an install that was
# there before this run; one this run is creating has no stack yet.
# With no .env yet, the same goes for answers this run was given: a --yes re-run
# reads none of them. _UM_ANSWERED holds their names for this message.
_UM_ANSWERED=''
_um_read() {
	local _um_hide='' _um_keep_note='' _um_ifs="$IFS"
	while :; do
		case "$1" in
			-s) _um_hide=-s; shift ;;
			-w) _um_ifs=''; shift ;;
			*) break ;;
		esac
	done
	local _um_way_out="$2"
	printf -v "$1" '%s' ''
	IFS=$_um_ifs read -r ${_um_hide:+"$_um_hide"} "$1" || [ -n "${!1}" ] || {
		if [ -f "$ENV_FILE" ]; then
			_um_keep_note=" But --yes rewrites most of the settings in $ENV_FILE from your environment or the defaults (MEM0_USER_ID, MEM0_MCP_PORT, UM_VAULT_DIR and the API keys among them): export the ones to keep first."
			if [ "$UM_WAS_EXISTING_INSTALL" = "1" ]; then
				_um_keep_note+=" To upgrade this install instead, run: bash $(printf '%q' "$SCRIPT_DIR/install.sh") --upgrade"
			fi
		elif [ -n "$_UM_ANSWERED" ]; then
			_um_keep_note=" The answers you already gave are not kept either: export$_UM_ANSWERED first to keep them."
		fi
		echo >&2
		fail "No answer to that prompt: stdin ended. $_um_way_out (From curl, pass flags as: curl ... | bash -s -- --yes)$_um_keep_note"
	}
}

prompt() {
	# $1=var name, $2=description, $3=default (optional), $4=secret (1=silent input)
	local var="$1" desc="$2" default="${3:-}" secret="${4:-0}"
	local current="${!var:-}"

	if [ -n "$current" ]; then
		ok "$var already set in environment — using it."
		return
	fi

	# --yes answers every prompt after this one too; only a value with no
	# default has to come from the environment.
	local way_out="Re-run with --yes to take the defaults (export $var first to choose your own)."
	[ -n "$default" ] || way_out="Export $var and re-run with --yes."
	local val=""
	while [ -z "$val" ]; do
		if [ "$secret" = "1" ]; then
			printf '%s%s: ' "$desc" "${default:+ [default: $default]}" >&2
			_um_read -w -s val "$way_out"
			echo >&2
		else
			printf '%s%s: ' "$desc" "${default:+ [default: $default]}" >&2
			_um_read -w val "$way_out"
		fi
		[ -z "$val" ] && [ -n "$default" ] && val="$default"
		if [ -z "$val" ]; then
			warn "Required. Please enter a value."
		fi
	done
	# A default taken here is the one --yes takes, so only a typed answer can be lost.
	[ "$val" = "$default" ] || _UM_ANSWERED+=" $var"
	# $var is always a hardcoded literal from this script — never user input.
	# Indirect expansion ("${!var:-}") and this eval are safe here.
	eval "$var=\$val"
	eval "export $var"
}

# ─── Model providers ─────────────────────────────────────────────────────────
# The container's configuration is .env, so whatever the wizard or the caller
# exported has to be written there. _UM_PROVIDER_VARS names the settings the
# writer adds to its fixed list, and the carry-over of other keys then skips: the
# provider of each surface, what the chosen ones need, and COMPOSE_PROFILES when
# the Ollama relay is in it or was. An export wins over .env, except for
# COMPOSE_PROFILES. A provider nobody chose adds nothing (Claude Code users export
# ANTHROPIC_API_KEY, Ollama users OLLAMA_HOST). The key names are the server's
# (`requires` in lib/provider/*.mjs; test/lint/installer-key-names.test.mjs).
_UM_PROVIDER_VARS=(UM_EMBEDDING_PROVIDER UM_SUMMARIZER_PROVIDER UM_FACTS_PROVIDER)
_um_keep_from_env_file "${_UM_PROVIDER_VARS[@]}"
if _um_uses anthropic; then _UM_PROVIDER_VARS+=(UM_ANTHROPIC_API_KEY ANTHROPIC_API_KEY); fi
if _um_uses google; then _UM_PROVIDER_VARS+=(UM_GOOGLE_API_KEY GOOGLE_API_KEY GEMINI_API_KEY); fi
# Again, now for the keys: [O]verwrite has no backup to carry them over from.
_um_keep_from_env_file "${_UM_PROVIDER_VARS[@]}"
# A model only when exported: one in .env may be the old provider's, and the
# carry-over decides about it.
_UM_PROVIDER_VARS+=(UM_EMBEDDING_MODEL UM_SUMMARIZER_MODEL UM_FACTS_MODEL)

# Vectors of one embedding model do not fit those of another, and the server
# refuses to start on a mix (initMemoryWithGuard in mem0-mcp-http.mjs).
if [ -f "$ENV_FILE" ]; then
	_um_embed_before=$(_um_env_file_value UM_EMBEDDING_PROVIDER); _um_embed_before="${_um_embed_before:-openai}"
	if [ "$_um_embed_before" != "${UM_EMBEDDING_PROVIDER:-openai}" ]; then
		warn "Embeddings change from $_um_embed_before to ${UM_EMBEDDING_PROVIDER:-openai}. If this install already holds memories, the server will not start until they are reindexed; its log gives the command."
		_um_embed_model=$(_um_env_file_value UM_EMBEDDING_MODEL)
		warn "  To leave embeddings as they were, run this again with UM_EMBEDDING_PROVIDER=$_um_embed_before${_um_embed_model:+ UM_EMBEDDING_MODEL=$_um_embed_model}."
	fi
fi

# Set OLLAMA_HOST to the address the container uses for the Ollama at $1, which
# is an address as seen from this machine: a URL, or Ollama's own syntax (no
# scheme, port 11434 unless given, 0.0.0.0 for every interface). Another
# machine's address is the same from both. This machine's own has to name the
# host instead, because localhost in there is the container.
_um_ollama_for_container() {
	local _u="${1%/}"
	case "$_u" in ::|::1) _u="[$_u]" ;; :*) _u="localhost$_u" ;; esac
	case "$_u" in
		*://*) ;;
		*) [[ "$_u" =~ :[0-9]+$ ]] || _u="$_u:11434"
		   _u="http://$_u" ;;
	esac
	OLLAMA_HOST="$_u"
	local _re='^(https?://)(localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1?\]|host\.docker\.internal)(:[0-9]+)?(/.*)?$'
	[[ "$_u" =~ $_re ]] || return 0
	OLLAMA_HOST="${BASH_REMATCH[1]}host.docker.internal${BASH_REMATCH[3]}${BASH_REMATCH[4]}"
}

_um_relay=0
if _um_uses ollama; then
	_um_ollama_before=$(_um_env_file_value OLLAMA_HOST)
	# The address already in .env is the container's. Read the same way, so that a
	# localhost in there (the old .env.example's default) becomes one that works.
	_um_ollama_for_container "${OLLAMA_HOST:-${_um_ollama_before:-http://localhost:11434}}"
	# Docker Desktop answers host.docker.internal and reaches a program that
	# listens only on 127.0.0.1. A native Linux engine does neither, and that is
	# where Ollama listens by default, so there compose runs a relay
	# (docker-compose.yml, ollama-relay-host).
	if [[ "$OLLAMA_HOST" == *://host.docker.internal* ]] && [ "$(uname -s)" = "Linux" ]; then
		_um_engine=$(docker info --format '{{.OperatingSystem}}' 2>/dev/null || true)
		if [ "$_um_engine" != "Docker Desktop" ]; then _um_relay=1; fi
		# Only --skip-docker gets this far without it.
		if [ -z "$_um_engine" ]; then
			warn "Docker did not answer, so this takes it for a native Linux engine. If it is Docker Desktop, run this installer again once it is up."
		fi
	fi
	if [ -n "$_um_ollama_before" ] && [ "$_um_ollama_before" != "$OLLAMA_HOST" ]; then
		info "Ollama address changed: was $_um_ollama_before, now $OLLAMA_HOST."
	fi
	_UM_PROVIDER_VARS+=(OLLAMA_HOST)
fi
# ollama-relay in COMPOSE_PROFILES is this installer's to add and to take out
# again; the operator's own profiles in .env stay. One exported in the shell is
# left out of it: it may be there for another compose project.
_um_had_relay=0 _um_profiles=""
while IFS= read -r _p; do
	case "$_p" in
		'') ;;
		ollama-relay) _um_had_relay=1 ;;
		*) _um_profiles+="$_p," ;;
	esac
done < <(_um_env_file_value COMPOSE_PROFILES | tr -s '[:space:],' '\n'; echo)
if [ "$_um_relay" = 1 ]; then _um_profiles+="ollama-relay"; fi
if [ "$_um_relay" = 1 ] || [ "$_um_had_relay" = 1 ]; then
	# Exported for the compose calls below: the shell's value would beat .env's.
	export COMPOSE_PROFILES="${_um_profiles%,}"
	_UM_PROVIDER_VARS+=(COMPOSE_PROFILES)
fi
# Nothing runs on OpenAI: no key to ask for, and one already in .env stays.
if ! _um_uses openai; then
	_um_keep_from_env_file OPENAI_API_KEY UM_OPENAI_API_KEY
	: "${OPENAI_API_KEY:=}"
fi

if [ "${UM_NONINTERACTIVE:-0}" = "1" ]; then
	# --yes mode pre-populates defaults (including empty OPENAI_API_KEY) above.
	# Only the stricter UM_NONINTERACTIVE=1 (without --yes) requires a real key.
	if [ "${UM_YES:-0}" != "1" ]; then
		if _um_uses openai; then : "${OPENAI_API_KEY:?UM_NONINTERACTIVE=1 but OPENAI_API_KEY is not set}"; fi
		: "${MEM0_USER_ID:?UM_NONINTERACTIVE=1 but MEM0_USER_ID is not set}"
	fi
	MEM0_MCP_PORT="${MEM0_MCP_PORT:-6335}"
	UM_VAULT_DIR="${UM_VAULT_DIR:-$HOME/.um/vault}"
	UM_SUMMARY_ENABLED="${UM_SUMMARY_ENABLED:-true}"
	# UM_OPENAI_API_KEY: fall back to OPENAI_API_KEY if not explicitly set
	UM_OPENAI_API_KEY="${UM_OPENAI_API_KEY:-$OPENAI_API_KEY}"
	UM_TEMPORAL_DECAY="${UM_TEMPORAL_DECAY:-false}"
	ok "Non-interactive mode — using env values."
else
	info "Collecting configuration (press Enter to accept a shown default)."
	# $var names below are hardcoded literals from this script — never user input.
	# Indirect expansion ("${!var:-}") and the eval inside prompt() are safe.
	if _um_uses openai; then prompt OPENAI_API_KEY "OpenAI API key (input hidden)" "" 1; fi
	prompt MEM0_USER_ID   "Memory namespace / user ID (any string; identifies this memory store)" "default" 0
	prompt MEM0_MCP_PORT  "HTTP port to expose" "6335" 0

	prompt UM_VAULT_DIR       "Vault directory for session summaries" "${UM_VAULT_DIR:-$HOME/.um/vault}" 0
	# Not asked: a first-time reader cannot judge these, and each has a safe
	# default. Export them (or edit server/.env) to change them.
	# UM_OPENAI_API_KEY (the client-side preview's key) defaults to the key above.
	UM_OPENAI_API_KEY="${UM_OPENAI_API_KEY:-$OPENAI_API_KEY}"
	UM_SUMMARY_ENABLED="${UM_SUMMARY_ENABLED:-true}"
	UM_TEMPORAL_DECAY="${UM_TEMPORAL_DECAY:-false}"
	export UM_OPENAI_API_KEY UM_SUMMARY_ENABLED UM_TEMPORAL_DECAY
fi

# Basic sanity
[[ "$OPENAI_API_KEY" == sk-* ]] || ! _um_uses openai || warn "OPENAI_API_KEY does not start with 'sk-' — continuing anyway."
[[ "$MEM0_MCP_PORT" =~ ^[0-9]+$ ]] || fail "MEM0_MCP_PORT must be a number. Got: $MEM0_MCP_PORT"
[[ "$OPENAI_API_KEY" =~ [[:space:]] ]] && fail "OPENAI_API_KEY contains whitespace — refusing to write to .env."
[[ "$UM_OPENAI_API_KEY" =~ [[:space:]] ]] && fail "UM_OPENAI_API_KEY contains whitespace — refusing to write to .env."
for _k in "${_UM_PROVIDER_VARS[@]}"; do
	if [[ "${!_k:-}" =~ [[:space:]] ]]; then fail "$_k contains whitespace — refusing to write to .env."; fi
done
[[ "$MEM0_USER_ID" =~ [[:space:]] ]] && fail "MEM0_USER_ID contains whitespace — refusing to write to .env."
[[ "$UM_VAULT_DIR" =~ [[:space:]] ]] && fail "UM_VAULT_DIR contains whitespace — refusing to write to .env."
[[ "$UM_SUMMARY_ENABLED" =~ ^(true|false)$ ]] || fail "UM_SUMMARY_ENABLED must be 'true' or 'false'. Got: $UM_SUMMARY_ENABLED"
[[ "$UM_TEMPORAL_DECAY" =~ ^(true|false)$ ]] || fail "UM_TEMPORAL_DECAY must be 'true' or 'false'. Got: $UM_TEMPORAL_DECAY"

# installer/install.sh (_um_capture_default, and wizard_summarize in
# wizard-lib.sh) relies on this .env path, this key-by-key merge and the values
# validated below: it exports both switches or neither so no half comes from
# .env. Change them together.
#
# A re-run keeps the capture switches already in .env when the environment does
# not set them. The .env writer below emits ${UM_MOUNT_MODE:-ro} and
# ${UM_MCP_WRITE_ENABLED:-false}, so without this a re-run of a capture-on
# install silently turned capture back off.
_um_keep_from_env_file UM_MOUNT_MODE UM_MCP_WRITE_ENABLED

# ─── v0.5 env-override validation ────────────────────────────────────────────
# UM_MOUNT_MODE / UM_MCP_WRITE_ENABLED / UM_CONTAINER_USER are advanced env
# overrides. Validate format + consistency to catch common footguns early.
if [ -n "${UM_MOUNT_MODE:-}" ]; then
	[[ "$UM_MOUNT_MODE" =~ ^(ro|rw)$ ]] || fail "UM_MOUNT_MODE must be 'ro' or 'rw'. Got: $UM_MOUNT_MODE"
fi
if [ -n "${UM_MCP_WRITE_ENABLED:-}" ]; then
	[[ "$UM_MCP_WRITE_ENABLED" =~ ^(true|false|1|0)$ ]] || fail "UM_MCP_WRITE_ENABLED must be 'true'/'false'/'1'/'0'. Got: $UM_MCP_WRITE_ENABLED"
fi
# Consistency: rw mount without writes-enabled is attack surface with no feature
# benefit (container can scribble on the vault from a non-MCP path, but the MCP
# write tool surface is still gated off). Fail fast with a clear message.
_mount_mode_effective="${UM_MOUNT_MODE:-ro}"
_writes_effective="${UM_MCP_WRITE_ENABLED:-false}"
if [ "$_mount_mode_effective" = "rw" ] \
	&& [ "$_writes_effective" != "true" ] && [ "$_writes_effective" != "1" ]; then
	fail "UM_MOUNT_MODE=rw requires UM_MCP_WRITE_ENABLED=true. A rw mount without MCP writes is attack surface with no feature benefit — either enable writes explicitly, or leave mount as ro."
fi
# A fresh Linux install pins the container to the host user. The image runs as
# `node` (uid 1000) and the vault is created by whoever runs this script, so any
# other uid gets EACCES on /vault the moment writes are turned on (Ubuntu cloud
# images give 1000 to `ubuntu`; the next user is 1001). Fresh installs only: a
# re-run keeps the identity that already wrote the vault. macOS Docker Desktop
# maps bind-mount ownership itself, and root is refused below, so both keep node.
if [ -z "${UM_CONTAINER_USER:-}" ] && [ "$UM_WAS_EXISTING_INSTALL" = "0" ] \
	&& [ "$(uname -s)" = "Linux" ]; then
	_host_uid=$(id -u); _host_gid=$(id -g)
	if [ "$_host_uid" != "1000" ] && [ "$_host_uid" != "0" ] && [ "$_host_gid" != "0" ]; then
		UM_CONTAINER_USER="$_host_uid:$_host_gid"
		info "Container user pinned to $UM_CONTAINER_USER (your uid is not the image's 1000), so the server can write your vault."
	fi
fi
# UM_CONTAINER_USER: pins the container UID:GID to match the host user for rw-
# mount installs (avoids cross-user EACCES on vault writes). Accept either the
# literal 'node' (Dockerfile default, UID 1000 in node:alpine) or a numeric
# uid:gid pair. Reject root (0:0) — any shell with UM_CONTAINER_USER=0:0 +
# UM_MOUNT_MODE=rw gets root inside the container writing to the host vault.
if [ -n "${UM_CONTAINER_USER:-}" ]; then
	if [[ "$UM_CONTAINER_USER" != "node" ]] \
		&& ! [[ "$UM_CONTAINER_USER" =~ ^[1-9][0-9]*:[1-9][0-9]*$ ]]; then
		fail "UM_CONTAINER_USER must be 'node' or a numeric <uid>:<gid> pair with both >0. Got: $UM_CONTAINER_USER. Root (0:0) is rejected — combined with UM_MOUNT_MODE=rw it gets root inside the container writing to the host vault. Use \"\$(id -u):\$(id -g)\" for CI / rw-mount installs."
	fi
fi

# v0.6 (#30) — UM_CONTAINER_USER change warning across re-runs.
# Files in the vault were written with whatever UID:GID was active LAST time
# install.sh ran. Switching the container user without chown-ing the vault
# causes EACCES on subsequent writes. Detect the change and surface it so
# users don't silently produce a broken install.
_PRIOR_CONTAINER_USER=""
if [ -f "$ENV_FILE" ]; then
	# Trailing `|| true` masks the pipeline's exit code: grep returns 1 when
	# UM_CONTAINER_USER isn't yet in .env (which is the common case for re-runs
	# of installs that never set the override), and `set -o pipefail` would
	# otherwise propagate that 1 → `set -e` would kill the script silently.
	_PRIOR_CONTAINER_USER=$(_um_env_file_value UM_CONTAINER_USER)
fi
# A re-run with no UM_CONTAINER_USER in the environment keeps the value already
# in .env: the .env writer emits the key only when it is set, so a pinned
# install would otherwise lose its pin on every re-run and fall back to `node`.
if [ -z "${UM_CONTAINER_USER:-}" ] && [ -n "$_PRIOR_CONTAINER_USER" ]; then
	UM_CONTAINER_USER="$_PRIOR_CONTAINER_USER"
fi
if [ -n "${UM_CONTAINER_USER:-}" ] && [ -n "$_PRIOR_CONTAINER_USER" ] \
	&& [ "$UM_CONTAINER_USER" != "$_PRIOR_CONTAINER_USER" ]; then
	warn "UM_CONTAINER_USER changed: was '$_PRIOR_CONTAINER_USER', now '$UM_CONTAINER_USER'."
	warn "  Existing vault files were written with the old UID:GID. Switching"
	warn "  without chown-ing the vault will cause EACCES on subsequent writes."
	warn "  Recommended: chown -R <new-uid>:<new-gid> $UM_VAULT_DIR"
	if [ "${NONINTERACTIVE_STRICT:-0}" = "1" ]; then
		fail "NONINTERACTIVE_STRICT=1 — refusing to proceed with UM_CONTAINER_USER change."
	fi
	if [ "${UM_NONINTERACTIVE:-0}" != "1" ]; then
		printf 'Continue with new UM_CONTAINER_USER? [y/N] ' >&2
		_um_read _ans "To switch, export UM_CONTAINER_USER=$UM_CONTAINER_USER and re-run with --yes; to keep $_PRIOR_CONTAINER_USER, export UM_CONTAINER_USER=$_PRIOR_CONTAINER_USER and re-run with --yes."
		case "$_ans" in [yY]*) ;; *) fail "Aborted by user." ;; esac
	fi
fi

# ─── P0-3: API key validation ────────────────────────────────────────────────
# Only probe when the key is freshly entered (not pre-existing in env) and
# validation is not explicitly skipped.
_validate_openai_key() {
	local key="$1"
	info "Validating OpenAI API key (GET /v1/models, 5s timeout)..."
	local http_status
	# C3: Write the auth header to a temp file so the key never appears in ps output.
	# Path is registered in script-level _UM_TMP_KEYFILE so the EXIT trap above
	# cleans it up on any exit path, Ctrl-C included (a signal exits 130).
	_UM_TMP_KEYFILE=$(mktemp)
	chmod 600 "$_UM_TMP_KEYFILE"
	printf 'header = "Authorization: Bearer %s"\n' "$key" > "$_UM_TMP_KEYFILE"
	http_status=$(curl -sfo /dev/null -w "%{http_code}" --max-time 5 \
		--config "$_UM_TMP_KEYFILE" \
		https://api.openai.com/v1/models 2>/dev/null || echo "000")
	_um_cleanup
	case "$http_status" in
		200) ok "OpenAI API key validated." ;;
		401) return 1 ;;  # caller handles retry or fail
		429) warn "OpenAI key rate-limited (429); validation skipped, will retry at runtime." ;;
		000) warn "Could not reach OpenAI (network issue); skipping validation." ;;
		*)   warn "Unexpected HTTP $http_status from OpenAI; continuing." ;;
	esac
	return 0
}

if [ "${UM_SKIP_KEY_VALIDATION:-0}" = "1" ]; then
	info "UM_SKIP_KEY_VALIDATION=1 — skipping OpenAI key probe."
elif _um_uses openai; then
	# Validate UM_OPENAI_API_KEY (used by hooks). Loop on 401 in interactive mode.
	_key_to_validate="${UM_OPENAI_API_KEY:-}"
	if [ -n "$_key_to_validate" ]; then
		_key_as_given="$_key_to_validate"
		while true; do
			if _validate_openai_key "$_key_to_validate"; then
				break
			fi
			# 401 path
			if [ "${UM_NONINTERACTIVE:-0}" = "1" ]; then
				fail "OpenAI API rejected this key (401). Set UM_OPENAI_API_KEY to a valid key and retry."
			fi
			warn "OpenAI API rejected this key (401). Please re-enter."
			# The way out below asks for a valid key, so this one is not worth keeping.
			_UM_ANSWERED=${_UM_ANSWERED/ OPENAI_API_KEY/}
			printf 'UM_OPENAI_API_KEY (input hidden): ' >&2
			_um_read -w -s _key_to_validate "Export a valid UM_OPENAI_API_KEY and re-run with --yes."
			echo >&2
			[ -z "$_key_to_validate" ] && fail "Empty key — aborting."
			[[ "$_key_to_validate" =~ [[:space:]] ]] && fail "UM_OPENAI_API_KEY contains whitespace — refusing to write to .env."
		done
		UM_OPENAI_API_KEY="$_key_to_validate"
		export UM_OPENAI_API_KEY
		# A re-entered key replaces the rejected one wherever that one was copied. An
		# OPENAI_API_KEY set apart from UM_OPENAI_API_KEY is not ours to replace.
		[ "${OPENAI_API_KEY:-}" != "$_key_as_given" ] || OPENAI_API_KEY="$_key_to_validate"
	fi
fi

# Create vault directory (idempotent)
mkdir -p "$UM_VAULT_DIR" || fail "Could not create vault directory: $UM_VAULT_DIR"
ok "Vault directory ready: $UM_VAULT_DIR"

info "Collected: user=$MEM0_USER_ID port=$MEM0_MCP_PORT  (API key hidden)"

# ─── Write .env ──────────────────────────────────────────────────────────────
if [ -f "$ENV_FILE" ]; then
	if [ "${UM_NONINTERACTIVE:-0}" = "1" ]; then
		BACKUP="$ENV_FILE.bak.$(date +%s)-$$"
		cp "$ENV_FILE" "$BACKUP"
		ok "Existing .env backed up to $(basename "$BACKUP")."
	else
		printf '%s exists. [O]verwrite, [B]ackup-then-overwrite, or [A]bort? [B] ' "$ENV_FILE" >&2
		_um_read CHOICE "Re-run with --yes to back up $ENV_FILE and overwrite it."
		CHOICE="${CHOICE:-B}"
		case "$CHOICE" in
			[Oo]*) ;;
			[Aa]*) fail "Aborted by user." ;;
			*)
				BACKUP="$ENV_FILE.bak.$(date +%s)-$$"
				cp "$ENV_FILE" "$BACKUP"
				ok "Backed up to $(basename "$BACKUP")."
				;;
		esac
	fi
fi

# Write .env safely — do NOT use heredoc expansion on values. If a key ever
# contains $, `, or \ they would be interpolated by the shell and the written
# file would be wrong. Use printf with %s to pass values literally.
{
	printf '# Generated by install.sh on %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	printf 'OPENAI_API_KEY=%s\n' "$OPENAI_API_KEY"
	printf 'MEM0_USER_ID=%s\n'   "$MEM0_USER_ID"
	printf 'MEM0_MCP_PORT=%s\n'  "$MEM0_MCP_PORT"
	printf 'UM_VAULT_DIR=%s\n'          "$UM_VAULT_DIR"
	# UM_MOUNT_MODE defaults to "ro" (safe — container cannot modify host vault).
	# Honor env override in NONINTERACTIVE mode so CI / automated installs can
	# opt into rw when they need to exercise vault-write code paths (Task 7/8/T10).
	printf 'UM_MOUNT_MODE=%s\n'         "${UM_MOUNT_MODE:-ro}"
	printf 'UM_SUMMARY_ENABLED=%s\n'    "$UM_SUMMARY_ENABLED"
	printf 'UM_OPENAI_API_KEY=%s\n'     "$UM_OPENAI_API_KEY"
	# The chosen providers and what they need. Unset ones stay out of the file:
	# the server's default for each surface is openai.
	for _k in "${_UM_PROVIDER_VARS[@]}"; do
		if [ -n "${!_k:-}" ]; then printf '%s=%s\n' "$_k" "${!_k}"; fi
	done
	printf 'UM_TEMPORAL_DECAY=%s\n'     "$UM_TEMPORAL_DECAY"
	# UM_TEMPORAL_QUERY defaults to false (read-path temporal windows gated off).
	# NOT prompted, so it uses the ${VAR:-default} form like UM_MOUNT_MODE above —
	# a bare "$VAR" would be unbound under set -u in interactive mode and abort
	# the install before .env is written.
	printf 'UM_TEMPORAL_QUERY=%s\n'     "${UM_TEMPORAL_QUERY:-false}"
	# UM_MCP_WRITE_ENABLED defaults to false (safe — MCP write tools gated off).
	# Honor env override so CI / automated installs can enable the write-tool
	# surface for end-to-end MCP coverage (smoke T10-G/H/I).
	printf 'UM_MCP_WRITE_ENABLED=%s\n'  "${UM_MCP_WRITE_ENABLED:-false}"
	# UM_CONTAINER_USER (#30): only emit when explicitly set so unset installs
	# stay silent. Persisted so the next install run can detect a change.
	if [ -n "${UM_CONTAINER_USER:-}" ]; then
		printf 'UM_CONTAINER_USER=%s\n'  "$UM_CONTAINER_USER"
	fi
	# --- bearer auth (v0.6+) ---
	# UM_AUTH_TOKEN is generated or preserved by the block above. Emitting
	# the same value the server will read at boot keeps .env + ~/.um/auth-token
	# in sync across re-runs (spec §4.2 token-preservation contract).
	printf 'UM_AUTH_TOKEN=%s\n'         "$UM_AUTH_TOKEN"
} > "$ENV_FILE"

chmod 600 "$ENV_FILE" 2>/dev/null || true  # best-effort; no-op on Windows
ok ".env written."

# ─── v0.6: new-keys-merged on re-run (spec §4.2, round-8 fix) ────────────────
# The v0.5-era writer above rewrites a fixed set of keys on every run. v0.6
# adds 13 new env keys for bearer auth, rate-limit, metrics/openapi auth,
# logging, request limits, bridge, and upstream retry. They are NOT in the
# v0.5 writer output. This block appends any v0.6 key that's missing from
# the freshly-written .env, defaulting to safe values. User-tuned values
# that were present in the PREVIOUS .env must be preserved — we snapshot
# those from the backup (.env.bak.*) created before the rewrite, or from
# the environment (if the user exported them before running install).
#
# Why a snapshot step: the v0.5 writer's rewrite drops anything not in its
# fixed list. Without snapshot, a user who hand-edited UM_RATE_LIMIT_RPM=120
# into .env would silently lose their value on re-run. Snapshot-then-append
# preserves it.
#
# bash 3.2 compat: uses parallel arrays (macOS default bash is 3.2 and does
# not support `declare -A` associative arrays). Keys and defaults are
# index-aligned across the two arrays.
v06_keys=(
	UM_ALLOW_LOOPBACK_NOAUTH
	UM_RATE_LIMIT_RPM
	UM_RATE_LIMIT_BURST
	UM_RATE_LIMIT_MAX_IPS
	UM_METRICS_LOOPBACK_ONLY
	UM_METRICS_AUTH_REQUIRED
	UM_OPENAPI_AUTH_REQUIRED
	UM_LOG_LEVEL
	UM_HTTP_MAX_REQUEST_BYTES
	UM_LOCK_LOW_DISK_THRESHOLD
	UM_UPSTREAM_RETRY_MAX
	UM_BRIDGE_MAX_PER_RUN
	UM_BRIDGE_JITTER_SEC
)
v06_defaults=(
	true        # UM_ALLOW_LOOPBACK_NOAUTH
	60          # UM_RATE_LIMIT_RPM
	10          # UM_RATE_LIMIT_BURST
	10000       # UM_RATE_LIMIT_MAX_IPS
	true        # UM_METRICS_LOOPBACK_ONLY
	true        # UM_METRICS_AUTH_REQUIRED
	true        # UM_OPENAPI_AUTH_REQUIRED
	info        # UM_LOG_LEVEL
	2097152     # UM_HTTP_MAX_REQUEST_BYTES (2 MB)
	104857600   # UM_LOCK_LOW_DISK_THRESHOLD (100 MB)
	3           # UM_UPSTREAM_RETRY_MAX
	50          # UM_BRIDGE_MAX_PER_RUN
	600         # UM_BRIDGE_JITTER_SEC
)

# Parallel-array drift guard — v06_keys and v06_defaults must be same length.
# If a future editor adds one without the other, every subsequent default
# silently mis-aligns. Fail loud here instead.
if [ "${#v06_keys[@]}" -ne "${#v06_defaults[@]}" ]; then
	fail "internal: v06_keys (${#v06_keys[@]}) and v06_defaults (${#v06_defaults[@]}) length mismatch — edit both arrays together"
fi

# Locate the backup (if we just made one) so we can recover user-tuned values.
# BACKUP may be unset if the .env path was a pure fresh install — that's fine,
# the snapshot simply finds nothing and we fall through to defaults.
_um_read_backup_value() {
	# $1=key; stdout=value or empty. Reads the backup as compose reads .env
	# (_um_env_file_value: the last line for the key, bare value). Quotes and
	# comments are not part of the value: the server refuses a malformed
	# protection knob at boot, so '120" # tuned' must come back as 120. Two
	# repairs on top, both for the v0.6 knobs only (numbers, booleans, a log
	# level — none of which can hold a quote): everything from a stray quote
	# on is dropped, because an earlier version of this reader wrote
	# `"120" # tuned` back as `120" # tuned`, and `"20"# tuned` as `20"# tuned`
	# (no space before the #, so compose reads all of it); and a value that
	# starts with '#' (compose's reading of `KEY= # c`) is no value, so the
	# default applies instead of writing a knob the server would refuse.
	#
	# MUST ALWAYS return 0: this function is called via $(...) under
	# `set -euo pipefail`, and a non-zero return would abort the whole install
	# on every key that isn't in the backup (most keys on a fresh .env path).
	local k="$1" _val=""
	[ -z "${BACKUP:-}" ] && return 0
	_val=$(_um_env_file_value "$k" "$BACKUP")
	_val="${_val%%[\"\']*}"
	case "$_val" in \#*) _val="" ;; esac
	printf '%s' "$_val"
	return 0
}

added_keys=()
preserved_keys=()
{
	# One header+body pass so the dated comment only appears if we actually
	# add at least one key. Buffered via a subshell-emitted string so the
	# header is withheld when added_keys ends up empty.
	_um_append_buffer=""
	for i in "${!v06_keys[@]}"; do
		key="${v06_keys[$i]}"
		default="${v06_defaults[$i]}"

		# If writer above happened to already emit this key, skip. (Currently
		# the writer doesn't emit any v0.6 key — belt-and-suspenders for future
		# writer expansions that might add some v0.6 keys inline.)
		if grep -qE "^${key}=" "$ENV_FILE"; then
			continue
		fi

		# Preserve user-tuned value from prior .env (via backup) if present.
		# Falls back to shell env, then to the v0.6 safe default.
		_um_existing=$(_um_read_backup_value "$key")
		if [ -n "$_um_existing" ]; then
			_um_val="$_um_existing"
			preserved_keys+=("$key")
		elif [ -n "${!key:-}" ]; then
			_um_val="${!key}"
			preserved_keys+=("$key")
		else
			_um_val="$default"
			added_keys+=("$key")
		fi
		_um_append_buffer+="${key}=${_um_val}"$'\n'
	done
	unset _um_existing _um_val

	if [ -n "$_um_append_buffer" ]; then
		{
			printf '\n'
			printf '# --- Added by v0.6 migration on %s ---\n' "$(date -u +%Y-%m-%d)"
			printf '%s' "$_um_append_buffer"
		} >> "$ENV_FILE"
	fi
	unset _um_append_buffer
}

if [ "${#added_keys[@]}" -gt 0 ]; then
	info "[install] added ${#added_keys[@]} new env keys to .env (safe defaults applied)"
fi
if [ "${#preserved_keys[@]}" -gt 0 ]; then
	info "[install] preserved ${#preserved_keys[@]} user-tuned v0.6 env keys from prior .env"
fi

# ─── Keys this installer does not manage (#400) ──────────────────────────────
# The writer above emits a fixed list and the v0.6 block its own keys; anything
# else an operator put in .env (UM_CAPTURE_LEDGER_RETENTION_DAYS=400 on the Pi,
# a pinned UM_VERSION, a model pin) used to be dropped by every re-run — the
# retention silently fell back to the 30-day prune. Each such key is carried
# over from the backup as its LAST line, verbatim, so compose reads the same
# value (operator ruling, #400). Comments and lines compose would not read as a
# key are not carried. No backup ([O]verwrite, or a first install), nothing kept.
# A quoted value that spans lines (compose allows it) is not carried: its first
# line alone is an unclosed quote compose refuses, so the re-run names it instead.
kept_keys=()
_um_kept_skipped=()
if [ -n "${BACKUP:-}" ] && [ -f "$BACKUP" ]; then
	_um_kept_buffer=""
	# Distinct keys in order of first appearance; each carries its last line.
	_um_kept_keys_in_order=$(sed -nE 's/^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=.*/\2/p' "$BACKUP" \
		| awk '!seen[$0]++')
	for _k in $_um_kept_keys_in_order; do
		grep -qE "^[[:space:]]*(export[[:space:]]+)?${_k}[[:space:]]*=" "$ENV_FILE" && continue
		# A model pinned for the provider a surface used before does not exist at
		# the one it uses now.
		case "$_k" in
			UM_EMBEDDING_MODEL|UM_SUMMARIZER_MODEL|UM_FACTS_MODEL)
				_p="${_k%_MODEL}_PROVIDER"
				_v=$(_um_env_file_value "$_p" "$BACKUP"); _v="${_v:-openai}"
				if [ "${!_p:-openai}" != "$_v" ]; then
					_last=$(_um_env_file_value "$_k" "$BACKUP")
					[ -z "$_last" ] || warn "Not carried over: $_k=$_last was a model of $_v, and $_p is now ${!_p:-openai}. Its default model is used."
					continue
				fi ;;
			# Not in the new file because ollama-relay was all it held, and the
			# "Model providers" part above took that out.
			COMPOSE_PROFILES) [ "$_um_had_relay" = 0 ] || continue ;;
		esac
		_last=$(grep -E "^[[:space:]]*(export[[:space:]]+)?${_k}[[:space:]]*=" "$BACKUP" | tail -1)
		_last="${_last%$'\r'}"
		_v="${_last#*=}"; _v="${_v#"${_v%%[![:space:]]*}"}"
		case "$_v" in
			\"*) [[ "${_v#\"}" == *\"* ]] || { _um_kept_skipped+=("$_k"); continue; } ;;
			\'*) [[ "${_v#\'}" == *\'* ]] || { _um_kept_skipped+=("$_k"); continue; } ;;
		esac
		_um_kept_buffer+="$_last"$'\n'
		kept_keys+=("$_k")
	done
	if [ "${#_um_kept_skipped[@]}" -gt 0 ]; then
		warn "Not carried over (a quoted value spanning lines): ${_um_kept_skipped[*]} — copy them from $BACKUP by hand."
	fi
	if [ -n "$_um_kept_buffer" ]; then
		{
			printf '\n'
			printf '# --- Kept from the previous .env (keys this installer does not manage) ---\n'
			printf '%s' "$_um_kept_buffer"
		} >> "$ENV_FILE"
		info "Re-run kept ${#kept_keys[@]} settings this installer does not manage, from the previous .env: ${kept_keys[*]}"
	fi
	unset _um_kept_buffer _um_kept_keys_in_order _k _last _v _p
fi

# ─── Plugin install (v0.5: delegated to standalone scripts) ──────────────────
# In v0.5+, plugin installs are handled by installer/install-plugin-cc.sh and
# installer/install-plugin-codex.sh.  server/install.sh no longer does it
# inline.  Use installer/install.sh --plugin-cc / --plugin-codex, or
# installer/install.sh --all, to install plugins alongside the server.
# installer/install.sh sets UM_INSTALLING_PLUGIN_CC=1 when it installs the
# plugin right after this script; advising the same commands then is noise.
if [ "${UM_INSTALLING_PLUGIN_CC:-0}" != "1" ]; then
	info "Claude Code plugin (Claude Code loads plugins only from its marketplace):"
	info "  claude plugin marketplace add goldenwo/universal-memory"
	info "  claude plugin install universal-memory@universal-memory"
	info "  then run /um-setup inside Claude Code."
fi

# ─── P0-2: Shell profile export ──────────────────────────────────────────────
_UM_MARKER_START="# --- universal-memory (auto-added by install.sh) ---"
_UM_MARKER_END="# --- end universal-memory ---"

# Detect summarizer default — prefer claude CLI (zero-cost) if available.
# Probed BEFORE writing the profile so the detected value is the one written.
# An exported UM_SUMMARIZER wins: installer/install.sh exports the value it
# chose so install-cli.sh, which rewrites the same rc block afterwards from the
# environment, writes the same one (it used to overwrite this choice with openai).
# The message says what the value does, not where it came from: usually the
# dispatcher picked it, and "from the environment" read as if the user had.
_um_openai_note="requires UM_OPENAI_API_KEY"
_um_uses openai || _um_openai_note="for um-preview only, which needs an OpenAI key or the claude CLI; the server summarizes with the provider you chose"
if [ -n "${UM_SUMMARIZER:-}" ]; then
	_um_summarizer_default="$UM_SUMMARIZER"
	case "$UM_SUMMARIZER" in
		claude-agent-sdk) info "Summaries: UM_SUMMARIZER=claude-agent-sdk (zero-cost, uses your existing Claude subscription)" ;;
		openai)           info "Summaries: UM_SUMMARIZER=openai ($_um_openai_note)" ;;
		*)                info "Summaries: UM_SUMMARIZER=$UM_SUMMARIZER" ;;
	esac
elif command -v claude >/dev/null 2>&1; then
	_um_summarizer_default="claude-agent-sdk"
	info "Claude CLI detected — defaulting UM_SUMMARIZER=claude-agent-sdk (zero-cost, uses your existing Claude subscription)"
else
	_um_summarizer_default="openai"
	info "Claude CLI not detected — defaulting UM_SUMMARIZER=openai ($_um_openai_note)"
	# B3: In --yes mode with no key AND no claude CLI, the user will have no
	# working summarizer. Don't fail (the install is otherwise useful — raw
	# captures still work), but warn loudly so they know summaries are off
	# until they set UM_OPENAI_API_KEY or install the claude CLI.
	if [ "${UM_YES:-0}" = "1" ] && _um_uses openai && [ -z "${UM_OPENAI_API_KEY:-}" ] && [ -z "${OPENAI_API_KEY:-}" ]; then
		warn "No OPENAI_API_KEY and no claude CLI detected — summaries will be skipped."
		warn "To enable: set UM_OPENAI_API_KEY in your shell, or install the claude CLI, then re-run install.sh."
	fi
fi

_detect_profile() {
	local shell_name
	shell_name=$(basename "${SHELL:-bash}")
	case "$shell_name" in
		zsh)  echo "$HOME/.zshrc" ;;
		bash) echo "$HOME/.bashrc" ;;
		*)    echo "" ;;
	esac
}

# Shared marker-block writer — canonical superset of managed vars.
# Sourced from installer/lib/marker-block.sh so install.sh and install-cli.sh
# write the identical block. Whichever installer runs last is authoritative.
# Resolve via REPO_ROOT (already computed above) so this works both in the
# real checkout and when install.sh is copied to a temp dir by the test harness.
# Falls back to script-dir-relative path in case tests pass a minimal REPO_ROOT
# that doesn't include installer/lib/ (e.g. T15 fake-repo scenario).
# shellcheck source=../installer/lib/marker-block.sh
_UM_MARKER_LIB="$REPO_ROOT/installer/lib/marker-block.sh"
if [ ! -f "$_UM_MARKER_LIB" ]; then
  _UM_MARKER_LIB="$(dirname "${BASH_SOURCE[0]}")/../installer/lib/marker-block.sh"
fi
# shellcheck source=../installer/lib/marker-block.sh
source "$_UM_MARKER_LIB"
unset _UM_MARKER_LIB

# Strip any existing marker block from the profile. Idempotent: no-op if absent.
# Uses a sed script that deletes lines from the start marker through the end
# marker inclusive. We anchor on literal marker strings (no regex specials).
_strip_marker_block() {
	local profile="$1"
	# Quick exit if no block present
	grep -qF "$_UM_MARKER_START" "$profile" 2>/dev/null || return 0
	# sed -i with .bak backup for portability (GNU sed and BSD/macOS sed agree
	# when a backup suffix is supplied). The .bak file is removed after.
	# Marker strings contain no sed metacharacters (no /, \, &, etc.), but
	# if that ever changes, switch to a different delimiter here.
	sed -i.bak "\|$_UM_MARKER_START|,\|$_UM_MARKER_END|d" "$profile"
	rm -f "$profile.bak" 2>/dev/null || true
}

# The profile block carries no API key (installer/lib/marker-block.sh): a
# 0644 rc file is no place for a secret. The key lives in server/.env (0600)
# only; um-preview, the one client-side consumer, reads UM_OPENAI_API_KEY or
# OPENAI_API_KEY from the user's own environment.
_append_to_profile() {
	local profile="$1"
	local summarizer="$2"      # auto-detected summarizer default

	_um_uses openai && info "Your OpenAI key stays in server/.env; it is not written to your shell profile (um-preview reads UM_OPENAI_API_KEY or OPENAI_API_KEY from your environment)."

	if [ -z "$profile" ]; then
		warn "Unknown shell; cannot update your shell profile automatically. Add manually:"
		warn "  export UM_SUMMARIZER='$summarizer'"
		return
	fi

	# Case 1: marker block already exists → env-sourced contract: always strip and
	# rewrite with the caller's current environment. The rewrite is also the
	# migration for blocks written by older installers: their
	# `export UM_OPENAI_API_KEY=...` line is not written back.
	if grep -qF "$_UM_MARKER_START" "$profile" 2>/dev/null; then
		ok "Managed block found in $profile — rewriting with current environment (env-sourced contract)."
		_strip_marker_block "$profile"
		_write_marker_block "$profile" "$summarizer"
		ok "Managed block refreshed in $profile."
		info "Reload your shell or run: source $(printf '%q' "$profile")"
		return
	fi

	# Case 2: no block yet — prompt, then write it. A user's own
	# `export UM_OPENAI_API_KEY=...` elsewhere in the profile is theirs: it is
	# left exactly as it is, and the block (which sets no key) cannot clash with it.
	if [ "${UM_NONINTERACTIVE:-0}" != "1" ]; then
		printf 'Add universal-memory settings (UM_SUMMARIZER, UM_SERVER_URL, um on PATH) to %s? [Y/n] ' "$profile" >&2
		_um_read _ans "Re-run with --yes to add the settings to $profile."
		_ans="${_ans:-Y}"
		[[ "$_ans" =~ ^[Nn] ]] && { info "Shell profile update skipped — add export UM_SUMMARIZER='$summarizer' manually if you want it."; return; }
	fi

	_write_marker_block "$profile" "$summarizer"

	ok "universal-memory settings (UM_SUMMARIZER, UM_SERVER_URL, um on PATH) added to $profile"
	info "Reload your shell or run: source $(printf '%q' "$profile")"
}

_SHELL_PROFILE=$(_detect_profile)
info "Updating shell profile${_SHELL_PROFILE:+ ($_SHELL_PROFILE)}..."
_append_to_profile "$_SHELL_PROFILE" "$_um_summarizer_default"

# Mirror to ~/.um/auth-token (chmod 600). Parent dir gets 700. Best-effort
# on Windows NTFS where chmod is a no-op — equivalent protection comes from
# ACL inheritance off ~/.um. Written only now that the last prompt has been
# answered: every login shell exports this file, and it may hold a token this
# run did not make (installer/install.sh --remote writes one for a remote server),
# so a run that stops at a prompt must leave it as it found it.
if [ -n "${HOME:-}" ]; then
	mkdir -p "$HOME/.um"
	chmod 700 "$HOME/.um" 2>/dev/null || true
	printf '%s' "$UM_AUTH_TOKEN" > "$HOME/.um/auth-token"
	chmod 600 "$HOME/.um/auth-token" 2>/dev/null || true
fi

# ─── #320: non-loopback Qdrant publish warning ──────────────────────────────
# Runs after .env is written so the check sees exactly what compose will read
# (environment first, then the file), and before the stack starts so the
# warning lands next to the decision it is about.
_qbad="$(_um_qdrant_nonloopback)"
if [ -n "$_qbad" ]; then
	while IFS= read -r _l; do warn "$_l"; done < <(_um_qdrant_warning_lines "$_qbad")
fi

# ─── Start stack ─────────────────────────────────────────────────────────────
# The last prompt is behind us, so nothing from here on reads the caller's stdin.
# Run through `ssh host 'bash -s'`, it is the rest of the deploy script, and
# compose reads it whenever it has a question (--upgrade's note has the measured
# case). On a terminal too, compose's question now gets no answer, as under --upgrade.
exec </dev/null
if [ "${UM_SKIP_DOCKER:-0}" -eq 1 ]; then
	info "Skipping docker stack start (--skip-docker set)."
else
	if [ "${UM_BUILD_LOCAL:-0}" = "1" ]; then
		info "Building images from local source (UM_BUILD_LOCAL=1)..."
	else
		info "Pulling images from GHCR (set UM_BUILD_LOCAL=1 to build from source)..."
	fi
	_um_ensure_history_dir

	# #400: would the image compose is about to start boot with this
	# configuration? Asked while any running server is still serving; the check
	# pulls or builds the image exactly as `up` would. A malformed checked knob
	# (#399) used to surface as 180s of silent health polling.
	info "Checking the configuration against the server image (nothing is started yet)."
	info "  A first run pulls or builds the image here, which can take a few minutes."
	_UM_ENVCHECK_RC=0
	_um_check_env_in_image || _UM_ENVCHECK_RC=$?
	case "$_UM_ENVCHECK_RC" in
		0) ok "The server image accepts this configuration." ;;
		1)
			_um_envcheck_reason "$_UM_ENVCHECK_OUT" >&2
			fail "The server would refuse to boot with this configuration (the FATAL line above says why).
  It was NOT started, and a server already running is untouched.
  Fix $ENV_FILE${BACKUP:+ (the previous one is $BACKUP)} and re-run." ;;
		3) info "This server image predates the config check (bin/check-env.mjs); skipping it." ;;
		*)
			_um_envcheck_reason "$_UM_ENVCHECK_OUT" >&2
			warn "Could not run the config check (exit $_UM_ENVCHECK_RC); starting anyway — the health check below still guards it." ;;
	esac

	_UM_TAKES_KEY=0
	_um_image_takes_qdrant_key "$_UM_ENVCHECK_RC" || _UM_TAKES_KEY=$?
	if [ -n "$(_um_env_file_value QDRANT__SERVICE__API_KEY)" ]; then
		[ "$_UM_TAKES_KEY" -ne 1 ] || fail "This server version cannot sign in to Qdrant with the password in $ENV_FILE, so it would not start.
  It was NOT started, and a server already running is untouched.
  To run this version, delete the QDRANT__SERVICE__API_KEY line from $ENV_FILE and re-run."
	elif [ "$_UM_TAKES_KEY" -eq 0 ] && _um_next_start_is_same_image && _um_new_qdrant_key; then
		if _um_save_qdrant_key; then
			ok "Qdrant has a password: QDRANT__SERVICE__API_KEY in $ENV_FILE."
		else
			unset QDRANT__SERVICE__API_KEY
		fi
	fi

	_um_fetch_qdrant_images \
		|| fail "Could not fetch $_UM_MISSING_IMAGE. Nothing was started, and a server already running is untouched."
	info "Checking the memory store. If the new Qdrant needs it converted, that takes seconds, on a slow disk minutes."
	_UM_CONVERT_RC=0
	_um_convert_store || _UM_CONVERT_RC=$?
	case "$_UM_CONVERT_RC" in
		0) ;;
		1) fail "The new Qdrant could not be prepared; the lines above say why.
  The store was not changed, and the Qdrant you had is running." ;;
		*) fail "The new Qdrant could not be prepared; the lines above say why. No Qdrant is running now. No memories are lost.
  Do not start one in another way. Fix the cause and re-run." ;;
	esac

	# `up` brings the relay back where its profile is on. On its own it would leave
	# an old one running when the profile was turned off, or when only
	# bin/ollama-relay.mjs changed, which is mounted.
	_compose --profile ollama-relay rm -sf ollama-relay-host ollama-relay >/dev/null 2>&1 \
		|| warn "Could not remove the Ollama relay containers of an earlier run. To do it by hand: $(_compose_hint '--profile ollama-relay rm -sf ollama-relay-host ollama-relay')"
	_compose up -d 2>&1 | sed 's/^/[compose] /'

	# ─── Poll /health until ready ─────────────────────────────────────────────────
	# _um_port(), not raw $MEM0_MCP_PORT: the variable is the HOST side of the
	# compose mapping and may carry a full binding (127.0.0.1:6337).
	ENDPOINT="http://localhost:$(_um_port)/health"
	info "Waiting for $ENDPOINT (up to $((_UM_POLL_ATTEMPTS * 2))s)..."
	_UM_POLL_RC=0
	_um_poll_health "$ENDPOINT" "$_UM_POLL_ATTEMPTS" || _UM_POLL_RC=$?
	if [ "$_UM_POLL_RC" -ne 0 ]; then
		if [ "$_UM_POLL_RC" -eq 2 ]; then
			warn "The server is CRASH-LOOPING (docker reports it restarting); not waiting out the clock."
		else
			warn "Server did not become healthy within $((_UM_POLL_ATTEMPTS * 2))s."
		fi
		echo ""
		echo "[install] --- container logs (last 50 lines each) ---"
		_compose logs --tail 50 2>&1 | sed 's/^/[logs] /' || true
		if _um_uses ollama; then
			warn "This install uses Ollama. The container looks for it at $OLLAMA_HOST (OLLAMA_HOST in $ENV_FILE); check that Ollama is running."
			warn "If Ollama is still downloading a model for this first start, the server comes up by itself once that is done."
			if [ "$_um_relay" = 1 ]; then warn "The connection to Ollama has a log of its own: $(_compose_hint 'logs ollama-relay-host ollama-relay')"; fi
		fi
		warn "Check logs with: $(_compose_hint 'logs')"
		exit 1
	fi
fi

if [ "${UM_SKIP_DOCKER:-0}" -ne 1 ]; then
	HEALTH=$(curl -sf "$ENDPOINT")
	ok "Server is healthy: $HEALTH"
	[ -n "$(_um_env_file_value QDRANT__SERVICE__API_KEY)" ] || warn "$_UM_NO_QDRANT_KEY"
fi

# ─── v0.6 → v0.5 post-install delta summary (spec §4.2, round-8 fix) ────────
# When upgrading an existing install, surface the v0.5 → v0.6 changes users
# need to know about: bearer auth, new env keys, loopback behavior, and tunnel
# token rotation. Suppressed on fresh installs (no prior .env) and under
# UM_QUIET=1. Uses only POSIX tests so non-interactive + --yes paths also see
# it when coming from a v0.5 .env.
#
# Set UM_WAS_EXISTING_INSTALL=1 earlier (before token+env blocks) so the gate
# reflects state at script-entry, not post-write.
if [ "${UM_WAS_EXISTING_INSTALL:-0}" = "1" ] && [ -z "${UM_QUIET:-}" ]; then
	_added_count="${#added_keys[@]}"
	cat <<EOM

[install] v0.5 → v0.6 changes applied:
  • Bearer auth enabled — token written to ~/.um/auth-token (chmod 600)
  • ${_added_count} new env keys added to .env (safe defaults applied)
  • Loopback bypass active by default; tunnel-fronted clients require token
  -> Tunnel users: rotate token in Claude.ai/Custom GPT connector settings
  -> Manual token rotation: see server/README.md "Advanced: writes-enabled install"
EOM
	unset _added_count
fi

# ─── Success banner ──────────────────────────────────────────────────────────
if [ "${UM_INSTALLING_PLUGIN_CC:-0}" = "1" ]; then
	_plugin_step="║   2. Claude Code: the plugin installs next; then run /um-setup in Claude Code
║      (it reads ~/.um/auth-token)."
else
	_plugin_step="║   2. Claude Code: claude plugin marketplace add goldenwo/universal-memory
║                   claude plugin install universal-memory@universal-memory
║      then run /um-setup in Claude Code (it reads ~/.um/auth-token)."
fi
_profile_hint=""
if [ -n "$_SHELL_PROFILE" ]; then
	_profile_hint="  Shell profile updated: source $(printf '%q' "$_SHELL_PROFILE") (or open a new terminal)"
else
	_profile_hint="  Add to your shell profile:  export UM_SUMMARIZER='$_um_summarizer_default'"
fi

cat <<EOF

╔═════════════════════════════════════════════════════════════════════╗
║ universal-memory server is running at http://localhost:$(_um_port)
║
║ Next steps:
║   1. Verify the install:    bash server/install.sh --verify
$_plugin_step
║   3. Upgrade later:         bash server/install.sh --upgrade
║   4. Stop the stack:        cd $_UM_SCRIPT_DIR_Q && docker compose down
║   5. Restart later:         cd $_UM_SCRIPT_DIR_Q && docker compose up -d
║
║ Data persists at: server/data/qdrant/
║ Edit configuration: server/.env
║
║ Shell:
║   $_profile_hint
╚═════════════════════════════════════════════════════════════════════╝
EOF
