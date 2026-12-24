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

say() { echo "[qdrant-start] $*" >&2; }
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

# RocksDB keeps a file named CURRENT in its folder. 1.18 and later never make one.
rocksdb_files() { find -L "$1" -path '*/segments/*' -name CURRENT "${@:2}"; }

# Runs 1.17 on the copy until it has loaded every collection. Loading converts it.
run_converter() {
	local pid port=${QDRANT__SERVICE__HTTP_PORT:-6333}
	# With settings of its own: some of the user's make it start without loading the
	# store. On loopback, so that nothing else writes to the copy.
	(
		cd "$work/run"
		exec env -i "QDRANT__STORAGE__STORAGE_PATH=$work/store" "QDRANT__STORAGE__SNAPSHOTS_PATH=$work/run/snapshots" \
			QDRANT__SERVICE__HOST=127.0.0.1 "QDRANT__SERVICE__HTTP_PORT=$port" QDRANT__TELEMETRY_DISABLED=true \
			"${qdrant117[@]}"
	) &
	pid=$!
	until (: <"/dev/tcp/127.0.0.1/$port") 2>/dev/null; do
		kill -0 "$pid" 2>/dev/null || return 1
		sleep 0.2
	done
	# Everything is loaded now. A signal that comes just before Qdrant listens for signals is
	# lost, hence the repeating, or ends it at once (143). That is fine too: like after a
	# crash, the next start replays what was not saved yet from the write log.
	while kill -TERM "$pid" 2>/dev/null; do sleep 0.5; done
	wait "$pid" || [ $? -eq 143 ]
}

convert() {
	local copy=$work/store/collections qdrant117 need free files file kept
	say "Qdrant 1.17 or older wrote this memory store. Converting a copy of it."
	# Docker starts a failed container again at once, and each try copies the store.
	trap 'rm -rf "$work"; say "The conversion failed; the lines above say why. The memory store was not changed."; sleep "$pause" & wait $!' EXIT
	trap 'pause=0; exit 130' INT TERM
	[ -x "$converter/qdrant" ] || die "$converter has no program. Start the stack with a plain 'docker compose up -d'."
	# With the libraries it was built for.
	qdrant117=("$(find "$converter" -name 'ld-linux-*' -print -quit)" --library-path "$converter" "$converter/qdrant")
	"${qdrant117[@]}" --version >/dev/null || die "Qdrant 1.17 does not run on this machine, and nothing else can convert the store."
	need=$(du -skL "$collections" | cut -f1)
	free=$(df -k --output=avail "$store" | tail -1)
	((free > need)) || die "The copy needs $((need / 1024 + 1)) MB of disk space, and $((free / 1024)) MB are free."
	mkdir -p "$work/store" "$work/run"
	cp -rL --sparse=always "$collections" "$copy"
	# The search indexes are made again from the entries: a power cut or an interrupted
	# conversion can break one, and 1.17 does not start with a broken index. It makes them
	# in RocksDB, and converts those on its next start. Hence the second run.
	find "$copy" -path '*/payload_index/*' -prune ! -name config.json -exec rm -rf {} +
	# Opening a RocksDB folder writes its CURRENT anew. One that keeps this date was not
	# opened, so not converted.
	rocksdb_files "$copy" -exec touch -d 2000-01-01 {} +
	run_converter
	run_converter
	files=$(rocksdb_files "$copy" ! -newermt 2000-01-02)
	[ -z "$files" ] || die "Qdrant 1.17 did not open every part of the store."
	! grep -rq --include=config.json rocks_db "$copy" || die "Qdrant 1.17 left an index in the old format."
	# It leaves its emptied RocksDB files behind.
	files=$(rocksdb_files "$copy")
	while IFS= read -r file; do
		rm -f "${file%/*}"/{CURRENT,IDENTITY,LOCK,LOG*,MANIFEST-*,OPTIONS-*,*.log,*.sst}
	done <<<"$files"
	# On disk before the renames are, or a power cut could leave them pointing at nothing.
	sync
	mv "$copy" "$new"
	trap - EXIT
	kept=before-1.18-$(date -u +%Y%m%dT%H%M%SZ)
	mv "$collections" "$store/$kept"
	mv "$new" "$collections"
	rm -rf "$work"
	say "Converted. The old store is $kept, in the same folder. Keep it until you have seen that your memories are there."
}

# With a command this is install.sh, which waits for the answer.
pause=60
[ $# -eq 0 ] || pause=0

# One at a time: while install.sh converts in a container of its own, something else can run
# `docker compose up -d`. The lock is on the folder, and ends with this script. 1 means that
# another has it; anything else, that this file system has no locks.
mkdir -p "$store"
exec 9<"$store"
locked=0
flock -n 9 2>/dev/null || locked=$?
if [ "$locked" -eq 1 ]; then
	say "Another start is working on this memory store. Waiting for it."
	flock 9
fi

# Stopped between the last two renames.
if [ -d "$new" ] && [ ! -e "$collections" ]; then mv "$new" "$collections"; fi
rm -rf "$work" "$new"

found=
[ ! -d "$collections" ] || found=$(rocksdb_files "$collections" -print -quit)
if [ -n "$found" ]; then
	[[ "$("$qdrant" --version)" =~ ([0-9]+)\.([0-9]+)\.[0-9] ]] || die "This Qdrant does not tell its version, so it is not clear whether it can read this store."
	if ((BASH_REMATCH[1] * 1000 + BASH_REMATCH[2] >= 1018)); then convert; fi
fi
exec 9<&-
[ $# -eq 0 ] || exec "$@"
[ ! -x ./entrypoint.sh ] || exec ./entrypoint.sh
exec "$qdrant"
