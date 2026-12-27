#!/usr/bin/env bash
# Starts Qdrant. First converts the memory store if Qdrant 1.17 or older wrote it.
# Runs in the qdrant container: qdrant-start.sh <folder with the 1.17 program> [command]
# With a command it runs that instead of Qdrant.
#
# Up to 1.17 Qdrant kept entries in RocksDB. 1.18 dropped RocksDB and says nothing when
# it meets it: a store of 5942 entries came up with 40, status green. 1.17 is the last
# version that converts, so it runs here first, on a copy. The qdrant-converter service
# in docker-compose.yml brings the program and its libraries: newer images lack one.
#
# The old store stays, unchanged, in before-1.18-<time> next to the new one. An
# interruption at any point is safe: the next start begins again, or finishes.
set -euo pipefail

converter=$1
shift
# The official image starts ./entrypoint.sh; others can have just the program.
qdrant=./qdrant
[ -x "$qdrant" ] || qdrant=qdrant

# install.sh shows the lines with this mark.
say() { printf '%s\n' "$*" | sed 's/^/[qdrant-start] /' >&2; }
die() {
	say "$*"
	exit 1
}

# The folder Qdrant is about to use: from the environment, else from the last of its
# config files that names one, else its own default.
store=${QDRANT__STORAGE__STORAGE_PATH:-}
if [ -z "$store" ]; then
	configs=(config/config.yaml "config/${RUN_MODE:-development}.yaml" config/local.yaml)
	for arg in "$@"; do [[ $arg != *.y*ml ]] || configs+=("${arg#*=}"); done
	store=$(sed -nE "s/^ +storage_path: *[\"']?([^\"'#]*[^\"'# ]).*/\1/p" "${configs[@]}" 2>/dev/null | tail -1) || true
fi
store=$(realpath -m "${store:-./storage}")
collections=$store/collections
work=$store/.converting # may be half done
new=$store/.converted   # complete
found=                  # a RocksDB file, for as long as the store is in the old format

# Docker starts a failed container again at once, and each try copies the store. Not so for
# install.sh, which runs `true` in place of Qdrant and waits for the answer.
pause=60
[ "$*" != true ] || pause=0

failed() {
	local running same=
	# Nothing may write to the copy when it is removed.
	running=$(jobs -p)
	# shellcheck disable=SC2086  # one word for each
	if [ -n "$running" ]; then { kill -KILL $running && wait; } 2>/dev/null || true; fi
	# On these words install.sh starts the old Qdrant again, and an old Qdrant writes over a
	# converted store. So only while the old store is certainly in its place.
	if [ -n "$found" ] && [ -e "$collections" ]; then
		same=" The memory store was not changed."
		rm -rf "$work" "$new" || true
	fi
	say "Qdrant was not started; the lines above say why.$same"
	sleep "$pause" &
	wait $!
}
trap failed EXIT
trap 'pause=0; exit 130' INT TERM

# For what can take long: bash acts on a signal only when no foreground command runs.
run() {
	"$@" &
	wait $!
}

# RocksDB keeps a file named CURRENT in its folder. 1.18 and later never make one.
rocksdb_files() { find -L "$1" -path '*/segments/*' -name CURRENT "${@:2}"; }

# Runs 1.17 on the copy until it has loaded every collection. Loading converts it.
run_converter() {
	local pid port=${QDRANT__SERVICE__HTTP_PORT:-6333}
	# With settings of its own: some of the user's make it start without loading the
	# store. On loopback and with a password nobody knows, so that nothing else gets at
	# the copy, also where the container shares the host's network.
	(
		cd "$work/run"
		exec env -i "QDRANT__STORAGE__STORAGE_PATH=$work/store" "QDRANT__STORAGE__SNAPSHOTS_PATH=$work/run/snapshots" \
			QDRANT__SERVICE__HOST=127.0.0.1 "QDRANT__SERVICE__HTTP_PORT=$port" QDRANT__SERVICE__ENABLE_CORS=false \
			"QDRANT__SERVICE__API_KEY=$(head -c 32 /dev/urandom | base64)" QDRANT__TELEMETRY_DISABLED=true \
			"${qdrant117[@]}"
	) &
	pid=$!
	until (: <"/dev/tcp/127.0.0.1/$port") 2>/dev/null; do
		kill -0 "$pid" 2>/dev/null || return 1
		sleep 0.2
	done
	# Everything is loaded now. A signal that comes just before Qdrant listens for signals is
	# lost, hence the repeating, or ends it at once (143). And 1.17 sometimes aborts while it
	# stops (134, "pthread lock: Invalid argument"): one thread still closes RocksDB when the
	# program has already ended. Both are fine: like after a crash, the next start replays what
	# was not saved yet from the write log.
	while kill -TERM "$pid" 2>/dev/null; do sleep 0.5; done
	wait "$pid" || [[ $? =~ ^(134|143)$ ]]
}

convert() {
	local copy=$work/store/collections qdrant117 need free files file kept
	say "Qdrant 1.17 or older wrote this memory store. Converting a copy of it."
	[ -x "$converter/qdrant" ] || die "The program that converts is missing. 'docker compose up -d' brings it; if it stays away, 'docker compose logs qdrant-converter' says why."
	# With the libraries it was built for.
	qdrant117=("$(find "$converter" -maxdepth 1 -name 'ld-linux-*' -print -quit)" --library-path "$converter" "$converter/qdrant")
	"${qdrant117[@]}" --version >/dev/null || die "Qdrant 1.17 does not run here. If that stays so after another 'docker compose up -d', this machine cannot convert the store: 'Crossing v1.33.0' in README.md has the way round."
	# Half as much again as the store: in a Windows folder the search indexes that 1.17 makes
	# add a third to it. Elsewhere they take next to nothing.
	need=$(du -skL "$collections" | cut -f1)
	need=$((need * 3 / 2))
	free=$(df -k --output=avail "$store" | tail -1)
	((free > need)) || die "The conversion needs $((need / 1024 + 1)) MB of disk space, and $((free / 1024)) MB are free."
	mkdir -p "$work/store" "$work/run"
	run cp -rL --sparse=always "$collections" "$copy"
	# The search indexes are made again from the entries: a power cut or an interrupted
	# conversion can break one, and 1.17 does not start with a broken index. It makes them
	# in RocksDB, and converts those on its next start. Hence the second run.
	find "$copy" -path '*/segments/*/payload_index/*' -prune ! -name config.json -exec rm -rf {} +
	# Opening a RocksDB folder writes its CURRENT anew. One that keeps this date was not
	# opened, so not converted.
	rocksdb_files "$copy" -exec touch -d 2000-01-01 {} +
	run_converter
	run_converter
	files=$(cd "$copy" && rocksdb_files . ! -newermt 2000-01-02 | cut -d/ -f2 | sort -u)
	[ -z "$files" ] || die "Qdrant 1.17 did not open everything in these folders of 'collections', in the folder of the memory store (server/data/qdrant, unless you moved it):
$files
If it says above that it skipped one, no Qdrant showed what is in it: move it out of there and start again."
	files=$(grep -rl --include=config.json rocks_db "$copy" || [ $? -eq 1 ])
	[ -z "$files" ] || die "Qdrant 1.17 left an index in the old format."
	# It leaves its emptied RocksDB files behind.
	files=$(rocksdb_files "$copy")
	while IFS= read -r file; do
		[ -z "$file" ] || rm -f "${file%/*}"/{CURRENT,IDENTITY,LOCK,LOG*,MANIFEST-*,OPTIONS-*,*.log,*.sst}
	done <<<"$files"
	# On disk before the renames are, or a power cut could leave them pointing at nothing.
	run sync -f "$copy"
	mv "$copy" "$new"
	kept=before-1.18-$(date -u +%Y%m%dT%H%M%SZ)
	mv "$collections" "$store/$kept"
	found=
	mv "$new" "$collections"
	rm -rf "$work" || true
	say "Converted. The old store is $kept, in the same folder. Keep it until you have seen that your memories are there."
}

# One at a time: while install.sh converts in a container of its own, something else can run
# `docker compose up -d`. The lock is on the folder, and ends with this script. 1 means that
# another has it; anything else, that this file system has no locks.
mkdir -p "$store"
exec 9<"$store"
locked=0
flock -n 9 2>/dev/null || locked=$?
if [ "$locked" -eq 1 ]; then
	say "Another start is working on this memory store. Waiting for it."
	run flock 9
fi

# Stopped between the last two renames.
if [ -d "$new" ] && [ ! -e "$collections" ]; then mv "$new" "$collections"; fi

[ ! -d "$collections" ] || found=$(rocksdb_files "$collections" -print -quit)
# What an earlier start left. A new copy must not land inside it; nothing else minds it.
rm -rf "$work" "$new" || [ -z "$found" ]
if [ -n "$found" ]; then
	[[ "$("$qdrant" --version)" =~ ([0-9]+)\.([0-9]+)\.[0-9] ]] || die "This Qdrant does not tell its version, so it is not clear whether it can read this store."
	if ((BASH_REMATCH[1] * 1000 + BASH_REMATCH[2] >= 1018)); then convert; else found=; fi
fi
# After an error in a calculation bash leaves the whole `if` above and goes on here.
[ -z "$found" ] || die "The conversion did not finish."
exec 9<&-
[ $# -eq 0 ] || exec "$@"
[ ! -x ./entrypoint.sh ] || exec ./entrypoint.sh
exec "$qdrant"
