#!/usr/bin/env bash
# stop.sh v2 — per-message capture to POST /api/append-turn (#159 T3,
# spec docs/plans/2026-07-16-cc-plugin-remote-spec.md §5).
#
# Claude Code passes Stop hooks a small metadata JSON on stdin
# ({session_id, transcript_path, cwd, stop_hook_active, ...}) — NOT the
# transcript. The transcript is a JSONL file at transcript_path. (The pre-#159
# version did TRANSCRIPT=$(cat) and therefore never captured anything.)
#
# Behavior (all pinned by spec §5):
#   - Four transcript dialects, ONE parser: Claude Code's transcript JSONL,
#     Codex CLI's rollout JSONL (transcript_path is the rollout under Codex;
#     its response_item/message records map to the same role/text tuple —
#     2026-09-07, S29/S30), Antigravity CLI's transcript_full.jsonl
#     (2026-11-09, S32-S36; reached through agy-stop.sh, which translates
#     Antigravity's hook input) and GitHub Copilot's events.jsonl
#     (2026-12-02, S37-S40; reached through cop-stop.sh). Everything after
#     the parser is shared.
#   - Delta cursor at ~/.um/state/stop-cursor-<session_id> (raw transcript
#     line number already captured). session_id validated ^[A-Za-z0-9._-]+$
#     before ANY path use. Cursor absent/unreadable ⇒ bounded trailing window
#     (last 6 eligible messages) + cursor rewrite.
#   - ONE POST PER MESSAGE: {project, content, role, timestamp} built with
#     python json.dumps (transcript text is untrusted — never shell-interpolated
#     into JSON). role = that message's own role.
#   - Cursor advances to message N's line ONLY AFTER its POST returns 2xx;
#     first non-2xx stops the loop — the next fire resends exactly the
#     unacked remainder (at-least-once; doAppendTurn has no dedup, so this
#     ordering is the only safe one).
#   - Max 6 POSTs per fire (skip=delta-capped, remainder carries via cursor).
#   - Content >8192 bytes (server MAX_CONTENT_BYTES, 413 on overflow) is
#     truncated client-side, multibyte-safe (skip=truncated logged).
#   - Log reasons: skip=writes-disabled (403) / skip=server-too-old
#     (404/other non-403 4xx) / error=http-<code> (5xx, 000=unreachable).
#   - #267 anomaly self-report: the six measured-zero anomalous reasons
#     (empty-stdin, no-python, bad-stdin, no-transcript, nothing-extracted,
#     and the empty-delta split below) POST one signal.capture_anomaly row
#     via um_signal_anomaly and append ` signal=<token>` to their log line
#     (first token stays skip=<reason> — frequency-analysis contract).
#     Benign guards and the transport-error family do NOT self-report.
#   - #267 empty-delta SPLIT: skip=empty-delta is REPLACED by
#     skip=empty-delta-stalled (file did not grow past the cursor; includes
#     zero-byte and replaced-shorter, which also rewinds the cursor via END)
#     vs skip=empty-delta-filtered (new lines existed, none survived the
#     eligibility filters — the format-drift family, the 2026-07-16 class).
#     Pass 2 ALWAYS emits an EMPTY record when the delta is empty; the bash
#     ${SHAPE:-stalled} default is a set-u-safe tripwire, not a path.
#   - Nontext split (2026-10-21): a filtered delta that is exactly an injected
#     isMeta turn (a background agent's hand-back) answered only with
#     thinking/tool_use blocks logs skip=empty-delta-nontext and does NOT
#     self-report. Measured as 12 of 12 filtered fires in a week, all benign,
#     with every typed prompt in the vault. Any other filtered shape still
#     signals.
#   - Age sweep: cursor files >7 days old are removed in the same pass.
#   - Fail-open: never exits non-zero — CC session integrity beats capture.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UM_HOOK_NAME="stop"
# shellcheck source=lib/um-api.sh
source "$SCRIPT_DIR/lib/um-api.sh"

# Per-fire POST cap, no-cursor fallback window ("last 6 exchanges" = 12
# messages, spec §5), and server content-byte cap (append-turn.mjs).
UM_STOP_CAP=6
UM_STOP_WINDOW=12
UM_STOP_MAXBYTES=8192

# ---------------------------------------------------------------------------
# stdin = hook metadata JSON, NOT the transcript.
# ---------------------------------------------------------------------------
HOOK_INPUT=$(cat)
# #267: the anomalous classes below self-report (measured-zero benign base
# rate — any occurrence is signal). PRE-PROJECT sites pass NO project arg:
# $PROJECT is unbound here under set -u, and the helper reads "${2:-}".
if [ -z "$HOOK_INPUT" ]; then um_log "skip=empty-stdin signal=$(um_signal_anomaly empty-stdin)"; exit 0; fi

PY=$(um_find_python) || { um_log "skip=no-python signal=$(um_signal_anomaly no-python)"; exit 0; }

# ---------------------------------------------------------------------------
# Pass 1: extract metadata fields. One field per line (session_id is
# regex-validated IN python so a newline-smuggling value can't shift fields).
# #186/#294: the project slug runs through the non-project guard
# (lib/project_guard.py — home-check + marker walk-up on the FULL cwd, with
# the $CLAUDE_CWD/pwd fallback guarded too; #294: the slug names the project
# ROOT the walk finds — naming rule: the D1 algorithm comment inside
# guard(), the canonical statement). A skip prints the SKIP sentinel as the ONLY output line,
# preserving the `case "$META" in SKIP:*)` contract.
# ---------------------------------------------------------------------------
UM_GUARD_LIB="$SCRIPT_DIR/lib"
if command -v cygpath >/dev/null 2>&1; then UM_GUARD_LIB=$(cygpath -w "$UM_GUARD_LIB"); fi
META=$(printf '%s' "$HOOK_INPUT" | \
  UM_GUARD_LIB="$UM_GUARD_LIB" UM_GUARD_FALLBACK="${CLAUDE_CWD:-$(pwd)}" "$PY" -c '
import json, os, re, sys
sys.path.insert(0, os.environ["UM_GUARD_LIB"])
from project_guard import guard
try:
    meta = json.load(sys.stdin)
except Exception:
    print("SKIP:bad-stdin"); sys.exit(0)
sid = meta.get("session_id") or ""
if not re.fullmatch(r"[A-Za-z0-9._-]+", sid):
    print("SKIP:bad-session-id"); sys.exit(0)
cwd = meta.get("cwd") or ""
fallback = os.environ.get("UM_GUARD_FALLBACK", "")
res = guard(cwd, fallback)
if res.startswith("SKIP:"):
    shown = (cwd or fallback or "<none>").replace("\n", " ").replace("\r", " ")
    print(f"{res} cwd={shown}"); sys.exit(0)
print(sid)
print("true" if meta.get("stop_hook_active") else "false")
print(meta.get("transcript_path") or "")
print(res)
' 2>/dev/null)

case "$META" in
  # #267: bad-stdin is anomalous and self-reports (the empty-META arm — the
  # pass-1 interpreter died — shares the reason and the body); every OTHER
  # SKIP sentinel (bad-session-id, the non-project guards) is a benign class
  # and stays exactly as before. Exact match — benign sentinels carry
  # suffixes.
  SKIP:bad-stdin|'') um_log "skip=bad-stdin signal=$(um_signal_anomaly bad-stdin)"; exit 0 ;;
  SKIP:*) um_log "skip=${META#SKIP:}"; exit 0 ;;
esac

SESSION_ID=$(printf '%s\n' "$META" | sed -n '1p')
STOP_ACTIVE=$(printf '%s\n' "$META" | sed -n '2p')
TRANSCRIPT_PATH=$(printf '%s\n' "$META" | sed -n '3p')
PROJECT=$(printf '%s\n' "$META" | sed -n '4p')
# Sanitize the derived project slug AT ASSIGNMENT (#267 hoist — this used to
# sit below the no-transcript guard, but that site now interpolates $PROJECT
# into the self-report JSON, and the guard's slug is a directory basename
# (#294: an ANCESTOR dir's, the project root) that may legally carry
# quotes/spaces/backticks). The server hard-fails non-[A-Za-z0-9._-]
# projects (400), which would otherwise loop as permanent per-fire errors
# (T3 review IMPORTANT-2 / spec §5 amendment). Empty stays empty, so the
# guard-failed check below is unaffected.
PROJECT="${PROJECT//[^A-Za-z0-9._-]/-}"

# Loop guard: a fire caused by a previous stop-hook continuation must exit
# early (fixtures/README.md field contract) — otherwise hook loops.
if [ "$STOP_ACTIVE" = "true" ]; then um_log "skip=stop-hook-active"; exit 0; fi

# Defense-in-depth: re-validate before path use even though python already did.
if ! [[ "$SESSION_ID" =~ ^[A-Za-z0-9._-]+$ ]]; then
  um_log "skip=bad-session-id"; exit 0
fi
if [ -z "$TRANSCRIPT_PATH" ]; then um_log "skip=no-transcript signal=$(um_signal_anomaly no-transcript "$PROJECT")"; exit 0; fi
# #186: no unguarded fallback — the guard already resolved meta.cwd →
# $CLAUDE_CWD → pwd and emits a SKIP sentinel for every non-project outcome.
# An empty slug here means the guard step itself broke: fail closed.
# (Benign-unmeasured class — deliberately NOT self-reported, #267 D11.)
if [ -z "$PROJECT" ]; then um_log "skip=guard-failed"; exit 0; fi

# ---------------------------------------------------------------------------
# Cursor state dir + age sweep (>7d) in the same pass. The sweep applies the
# same session-id character guard to each candidate before deletion.
# ---------------------------------------------------------------------------
STATE_DIR="$HOME/.um/state"
mkdir -p "$STATE_DIR" 2>/dev/null || true
# One find for the directory, not one per file: a spawn is ~40 ms on Windows
# and every host's sessions leave a cursor here (#438 review R7). The slash
# after the folder is load-bearing: find does not follow a link named as its
# start folder without it, so a linked ~/.um/state was never swept.
while IFS= read -r -d '' f; do
  sid_part="${f##*/stop-cursor-}"
  [[ "$sid_part" =~ ^[A-Za-z0-9._-]+$ ]] || continue
  rm -f "$f" 2>/dev/null || true
done < <(find "$STATE_DIR/" -maxdepth 1 -type f -name 'stop-cursor-*' -mtime +7 -print0 2>/dev/null)

CURSOR_FILE="$STATE_DIR/stop-cursor-$SESSION_ID"
CURSOR=""
if [ -f "$CURSOR_FILE" ]; then
  CURSOR=$(cat "$CURSOR_FILE" 2>/dev/null) || CURSOR=""
  # Non-numeric = unreadable ⇒ trailing-window fallback rewrites it.
  [[ "$CURSOR" =~ ^[0-9]+$ ]] || CURSOR=""
fi

# ---------------------------------------------------------------------------
# Pass 2: parse the transcript and emit a tab-separated manifest. All JSON
# bodies come from json.dumps (single-line, control chars escaped — safe to
# read with IFS=tab). Records:
#   SKIP\t<reason>                       — nothing to do
#   BASELINE\t<line>                     — window fallback: pre-window lines
#                                          are being skipped by decision, so
#                                          the cursor baseline is written
#                                          immediately (not an ack claim)
#   MSG\t<line>\t<truncated 0|1>\t<json> — one POST body per record
#   CAPPED\t<dropped>                    — messages beyond the per-fire cap
#   EMPTY\t<stalled|filtered|nontext>    — #267: ALWAYS emitted when the
#                                          delta is empty; stalled = the file
#                                          did not grow past the cursor
#                                          (zero-byte and replaced-shorter
#                                          included), filtered = new lines
#                                          existed but none survived the
#                                          eligibility filters, nontext = the
#                                          benign filtered shape (see
#                                          nontext_turn)
#   END\t<total-lines>                   — cursor target on full clean success
# ---------------------------------------------------------------------------
# Pass-2 stderr goes to a per-fire diagnostic file (see the nothing-extracted
# note below) — but ONLY if it is writable: a failed redirect would abort the
# substitution and mint a FALSE nothing-extracted alarm on read-only homes.
PASS2_ERR="$STATE_DIR/stop-pass2.err"
: > "$PASS2_ERR" 2>/dev/null || PASS2_ERR=/dev/null
MANIFEST=$(UM_STOP_TRANSCRIPT="$TRANSCRIPT_PATH" UM_STOP_CURSOR="$CURSOR" \
  UM_STOP_PROJECT="$PROJECT" UM_STOP_CAP="$UM_STOP_CAP" \
  UM_STOP_WINDOW="$UM_STOP_WINDOW" \
  UM_STOP_MAXBYTES="$UM_STOP_MAXBYTES" "$PY" -c '
import json, os, sys

# Windows python translates \n to \r\n on pipes; emit clean LF at the source
# (the C8 spirit) so no manifest field can carry a stray \r into the read
# loop. The bash-side strip below stays as a belt.
sys.stdout.reconfigure(newline="\n")

path = os.environ["UM_STOP_TRANSCRIPT"]
cursor = os.environ.get("UM_STOP_CURSOR", "")
project = os.environ["UM_STOP_PROJECT"]
cap = int(os.environ["UM_STOP_CAP"])
window = int(os.environ["UM_STOP_WINDOW"])
maxb = int(os.environ["UM_STOP_MAXBYTES"])

try:
    fh = open(path, encoding="utf-8", errors="replace")
except OSError:
    print("SKIP\tno-transcript"); sys.exit(0)

# isascii() guard (review catch): str.isdigit() is True for Unicode digits
# where int() raises — bash pre-validates ^[0-9]+$, but this block must not
# depend on that distant guard.
cursor_n = int(cursor) if cursor.isascii() and cursor.isdigit() else None

# Nontext split (2026-10-21): the one MEASURED benign shape of a filtered
# delta. A turn opened by an injected isMeta user record (a background
# agent`s hand-back) and answered only with thinking/tool_use blocks has
# nothing to capture. Benign iff every user/assistant record past the cursor
# is a known non-text kind (the injected record, tool_result-only or
# reminder-only user content, a thinking/tool_use-only reply) AND both an
# injected record and such a reply are present. Anything else (an unknown
# block type, image-only input, no injected record, a Codex rollout) stays
# filtered and signals: that is the format-drift family the alarm is for.
NONTEXT_REPLY_BLOCKS = ("thinking", "tool_use")

def is_reminder(text):
    return text.strip().startswith("<system-reminder>")

def nontext_turn(records):
    injected = replied = False
    for e in records:
        t = e.get("type")
        if t not in ("user", "assistant"):
            continue
        if e.get("isSidechain") or e.get("isApiErrorMessage"):
            return False
        c = (e.get("message") or {}).get("content")
        blocks = c if isinstance(c, list) and c and all(isinstance(b, dict) for b in c) else None
        if t == "user":
            if e.get("isMeta"):
                injected = True
            elif isinstance(c, str) and is_reminder(c):
                pass
            elif blocks and all(b.get("type") == "tool_result"
                                or (b.get("type") == "text" and is_reminder(b.get("text") or ""))
                                for b in blocks):
                pass
            else:
                return False
        elif e.get("isMeta") or not blocks or not all(
                b.get("type") in NONTEXT_REPLY_BLOCKS for b in blocks):
            return False
        else:
            replied = True
    return injected and replied

# Antigravity wraps what the user typed in a <USER_REQUEST> block and appends
# client-added blocks after it (<ADDITIONAL_METADATA>, <USER_SETTINGS_CHANGE>).
# A skill the user invokes is embedded whole inside the metadata block
# (measured 2026-11-09), so reading too far would store a skill`s file as the
# user`s words and recall it into later sessions. Only one wrapper shape was
# ever measured; every rule here is written so that a shape nobody has seen
# yields LESS text, never more (S32, S35, S36):
#   - the text starts after the first <USER_REQUEST> line, wherever it is;
#   - it ends at the FIRST closing tag that is followed by a client block or
#     by the end of the content, never the last one. A closing tag followed by
#     prose is something the user typed;
#   - with no such tag it ends at the first closing tag, and with none at all,
#     or with no wrapper, at the first client block.
# A client block is a line opening an ALL-CAPITALS tag. A mixed-case tag
# (<Component>) is the user`s own text.
def agy_block_open(line):
    s = line.strip()
    if not s.startswith("<") or s.startswith("</"):
        return False
    name = s[1:].split(">")[0].split(" ")[0]
    return bool(name) and all(c.isupper() or c == "_" for c in name)

def agy_user_text(content):
    lines = content.split("\n")
    start = next((i for i, l in enumerate(lines)
                  if l.strip().lstrip("﻿") == "<USER_REQUEST>"), None)
    body = lines if start is None else lines[start + 1:]
    if start is not None:
        closes = [i for i, l in enumerate(body) if l.strip() == "</USER_REQUEST>"]
        for i in closes:
            rest = [r for r in body[i + 1:] if r.strip()]
            if not rest or agy_block_open(rest[0]):
                return "\n".join(body[:i]).strip()
        if closes:
            return "\n".join(body[:closes[0]]).strip()
    end = next((i for i, l in enumerate(body) if agy_block_open(l)), len(body))
    return "\n".join(body[:end]).strip()

msgs = []   # (lineno, role, text, timestamp)
tail = []   # records past the cursor, for nontext_turn
total = 0
with fh:
    for lineno, raw in enumerate(fh, 1):
        total = lineno
        terminated = raw.endswith("\n")
        raw = raw.strip()
        if not raw:
            continue
        try:
            e = json.loads(raw)
        except json.JSONDecodeError:
            # Only the last line can lack its newline. Not yet JSON there means
            # the host is still writing it: leave it out of END so the next
            # fire reads it whole (#438 review R7).
            if not terminated:
                total = lineno - 1
                break
            continue
        if cursor_n is not None and lineno > cursor_n:
            tail.append(e)
        # GitHub Copilot: transcript_path is events.jsonl, one
        # {type, data, id, timestamp, parentId} record per line, with a
        # dotted type (CLI 1.0.83 and 1.0.121, VS Code 1.145.2; measured
        # 2026-12-02 and 2026-12-05).
        # Only two kinds are conversation: what the user typed
        # (user.message data.content; transformedContent holds Copilot`s own
        # wrappers) and a final reply (assistant.message). Everything else is
        # not: hook.end holds every hook`s output, the state this plugin
        # injected included; tool.* holds tool results; system.message is the
        # system prompt. Within the two kinds, shapes that are not the user`s
        # words or the final answer are dropped: any record from a sub-agent
        # (agentId on the record; the older CLI marked replies with
        # data.parentToolCallId) or from a replay checkpoint; a user.message
        # with a source (hidden skill text, an inter-agent prompt), written by
        # an agent (agentAuthored) or from autopilot; and a reply in a phase
        # other than final_answer. A
        # reply with no phase (the shape a non-GitHub backend was seen to
        # send) counts only when it requests no tool: one that does is
        # commentary before the tool call. A record TYPE nobody has measured
        # yields less text (only the two kinds above are read). A new FIELD on
        # those two kinds does not: the markers above are a deny-list, so a new
        # marker a later CLI adds passes until it is measured and listed here.
        t = e.get("type")
        if isinstance(t, str) and "." in t:
            d = e.get("data")
            if not isinstance(d, dict) or not isinstance(d.get("content"), str):
                continue
            if e.get("agentId") or e.get("checkpoint"):
                continue
            if t == "user.message":
                if d.get("source") or d.get("isAutopilotContinuation") or d.get("agentAuthored"):
                    continue
                role = "user"
            elif t == "assistant.message":
                if d.get("parentToolCallId") or d.get("phase") not in (None, "final_answer"):
                    continue
                if d.get("phase") is None and d.get("toolRequests"):
                    continue
                role = "assistant"
            else:
                continue
            text = d["content"].strip()
            if text:
                msgs.append((lineno, role, text, e.get("timestamp")))
            continue
        if e.get("isSidechain") or e.get("isMeta"):
            continue
        # Client-synthesized API-error lines pass naive type filters
        # (fixture line 11: model "<synthetic>", isApiErrorMessage) — not
        # conversation; skip. Spec §5 is silent, so conservative-skip.
        if e.get("isApiErrorMessage"):
            continue
        # Antigravity CLI: transcript_path is transcript_full.jsonl, whose
        # records carry step_index and source (agy 1.5.3, measured
        # 2026-11-09; S32-S35). A user turn is USER_INPUT from USER_EXPLICIT;
        # a reply is a PLANNER_RESPONSE from MODEL with text. Everything else
        # is not conversation: SYSTEM_MESSAGE holds what hooks injected (the
        # state this plugin put there), GENERIC holds tool results (an MCP
        # memory search result in full, which would feed the vault its own
        # output), and a planner step with no text is a tool call. status is
        # not read: every measured record was DONE.
        if "step_index" in e and "source" in e:
            c = e.get("content")
            if not isinstance(c, str):
                continue
            kind = (e.get("type"), e.get("source"))
            if kind == ("USER_INPUT", "USER_EXPLICIT"):
                role, text = "user", agy_user_text(c)
            elif kind == ("PLANNER_RESPONSE", "MODEL"):
                role, text = "assistant", c.strip()
            else:
                continue
            if text:
                msgs.append((lineno, role, text, e.get("created_at")))
            continue
        # Codex CLI rollout: under Codex, transcript_path is the session
        # rollout JSONL (2026-09-07). A turn is a response_item whose payload
        # is a message item with input_text / output_text blocks. Hook context
        # arrives in developer-role items (dropped by role); the first user
        # turn also carries Codex-injected blocks (plugin advert, AGENTS.md
        # instructions, environment) — dropped by prefix, the real prompt
        # block of the same message survives. Every other record kind (session_meta,
        # reasoning, function_call*, event_msg — whose agent_message
        # duplicates the assistant item — turn_context, ...) is not
        # conversation. Mapped to the same (lineno, role, text, timestamp)
        # tuple as a Claude line so the cursor / cap / window logic below is
        # one shared path (stop.test.sh S29/S30).
        if e.get("type") == "response_item":
            CODEX_INJECTED_PREFIXES = ("<system-reminder>", "<recommended_plugins>",
                                       "<environment_context>", "<user_instructions>",
                                       "# AGENTS.md instructions for ")
            p = e.get("payload") or {}
            role = p.get("role")
            if p.get("type") != "message" or role not in ("user", "assistant"):
                continue
            parts = []
            for b in p.get("content") or []:
                if not (isinstance(b, dict) and b.get("type") in ("input_text", "output_text")
                        and b.get("text")):
                    continue
                head = b["text"].strip()
                # Injected, not typed: Claude-style reminders plus the blocks
                # Codex prepends to the first user turn (plugin advert,
                # AGENTS.md instructions — 18 KB on this box — and the
                # environment block; <user_instructions> is the pre-0.150
                # AGENTS.md wrapper). Measured on a real rollout 2026-09-10.
                if head.startswith(CODEX_INJECTED_PREFIXES):
                    continue
                parts.append(b["text"])
            text = chr(10).join(parts).strip()
            if text:
                msgs.append((lineno, role, text, e.get("timestamp")))
            continue
        t = e.get("type")
        if t not in ("user", "assistant"):
            continue
        m = e.get("message") or {}
        if m.get("model") == "<synthetic>":
            continue
        role = m.get("role", t)
        if role not in ("user", "assistant"):
            continue
        c = m.get("content")
        if isinstance(c, str):
            # Plain-string reminder content is reminder-only — skip whole.
            text = c.strip()
            if text.startswith("<system-reminder>"):
                continue
        elif isinstance(c, list):
            # Filter at the BLOCK level: a reminder block can precede the
            # user`s real text block in one message — dropping on the JOINED
            # text would lose the real content (T3 review IMPORTANT-1).
            parts = []
            for b in c:
                if not (isinstance(b, dict) and b.get("type") == "text"
                        and b.get("text")):
                    continue
                if b["text"].strip().startswith("<system-reminder>"):
                    continue
                parts.append(b["text"])
            text = "\n".join(parts).strip()
        else:
            continue
        if not text:
            continue
        msgs.append((lineno, role, text, e.get("timestamp")))

if cursor_n is not None:
    delta = [m for m in msgs if m[0] > cursor_n]
else:
    # Cursor absent/unreadable: bounded trailing window (spec §5, "last 6
    # exchanges" = 12 messages) — older messages are dropped by decision, so
    # the baseline is safe to write before any ack. The per-fire cap +
    # cursor carry the window remainder across fires.
    delta = msgs[-window:]
    if delta:
        print("BASELINE\t%d" % (delta[0][0] - 1))

# #267: classify the empty delta — the shape rule is exhaustive over the
# cursor/total orderings (spec D10). Emitted UNCONDITIONALLY whenever the
# delta is empty, so the bash-side default can only ever be a tripwire.
if not delta:
    if cursor_n is not None:
        if total <= cursor_n:
            shape = "stalled"
        else:
            shape = "nontext" if nontext_turn(tail) else "filtered"
    else:
        shape = "filtered" if total > 0 else "stalled"
    print("EMPTY\t%s" % shape)

dropped = 0
if len(delta) > cap:
    dropped = len(delta) - cap
    delta = delta[:cap]

for lineno, role, text, ts in delta:
    enc = text.encode("utf-8")
    truncated = 0
    if len(enc) > maxb:
        text = enc[:maxb].decode("utf-8", "ignore")
        truncated = 1
    body = {"project": project, "content": text, "role": role}
    if ts:
        body["timestamp"] = ts
    print("MSG\t%d\t%d\t%s" % (lineno, truncated, json.dumps(body)))
if dropped:
    print("CAPPED\t%d" % dropped)
print("END\t%d" % total)
' 2>"$PASS2_ERR")

# Diagnostic residue for the nothing-extracted alarm (review catch): an
# empty MANIFEST means the pass-2 interpreter DIED, and #267 turns that
# into a 7-day alarm — the traceback that explains it must exist somewhere.
# Overwritten per fire; empty on healthy fires.
if [ -z "$MANIFEST" ]; then um_log "skip=nothing-extracted signal=$(um_signal_anomaly nothing-extracted "$PROJECT")"; exit 0; fi

# Belt for the CRLF-to-pipe class (primary fix: the reconfigure at the top
# of pass 2): $() strips only the TRAILING \r\n pair, so an interior
# manifest line's final field would otherwise carry a stray \r into the
# read loop (#267 caught this via the EMPTY shape token; it also corrupted
# BASELINE/END cursor writes latently). json.dumps never emits a raw \r —
# the strip can only remove the newline artifact, never content.
MANIFEST="${MANIFEST//$'\r'/}"

# ---------------------------------------------------------------------------
# POST loop. um_api_post is called OUTSIDE command substitution (it sets
# UM_API_HTTP_CODE) with stdin detached (curl must not eat the manifest).
# ---------------------------------------------------------------------------
ENDPOINT=$(um_api_endpoint 2>/dev/null)
SENT=0
FAILED=0
CAPPED=0
LAST_CODE=""
# #267: initialized BEFORE the loop, read via ${SHAPE:-stalled} — the
# tripwire case is exactly the case where the EMPTY arm never ran, and a
# bare $SHAPE would be an unbound-variable crash under set -u, violating
# the fail-open contract this file opens with.
SHAPE=""

while IFS=$'\t' read -r kind f1 f2 f3; do
  case "$kind" in
    SKIP)
      # #267: pass-2's no-transcript (open failed) is anomalous and
      # self-reports; any other SKIP record stays as-is.
      if [ "$f1" = "no-transcript" ]; then
        um_log "skip=no-transcript signal=$(um_signal_anomaly no-transcript "$PROJECT")"
      else
        um_log "skip=$f1"
      fi
      exit 0
      ;;
    EMPTY)
      SHAPE="$f1"
      ;;
    BASELINE)
      printf '%s' "$f1" > "$CURSOR_FILE" 2>/dev/null || true
      ;;
    MSG)
      [ "$FAILED" = 1 ] && continue
      if [ "$f2" = "1" ]; then um_log "skip=truncated line=$f1"; fi
      if um_api_post '/api/append-turn' "$f3" </dev/null >/dev/null 2>&1; then
        printf '%s' "$f1" > "$CURSOR_FILE" 2>/dev/null || true
        SENT=$((SENT + 1))
        LAST_CODE="$UM_API_HTTP_CODE"
      else
        FAILED=1
        case "$UM_API_HTTP_CODE" in
          403)
            um_log "skip=writes-disabled"
            um_g7_message writes-disabled >&2
            ;;
          000)
            um_log "error=http-000"
            um_g7_message unreachable "$ENDPOINT" >&2
            ;;
          # 400/401 carved out of server-too-old (spec §5 T3-review
          # amendment): "upgrade your server" is the wrong prescription for
          # rejected input or a rotated token.
          400)
            um_log "error=input-invalid"
            ;;
          401)
            um_log "error=auth"
            ;;
          4[0-9][0-9])
            um_log "skip=server-too-old http=$UM_API_HTTP_CODE"
            ;;
          *)
            um_log "error=http-$UM_API_HTTP_CODE"
            ;;
        esac
      fi
      ;;
    CAPPED)
      CAPPED=1
      um_log "skip=delta-capped dropped=$f1"
      ;;
    END)
      # Advance past trailing ineligible lines only on a clean, uncapped
      # fire; otherwise the cursor stays at the last-acked message line.
      if [ "$FAILED" = 0 ] && [ "$CAPPED" = 0 ]; then
        printf '%s' "$f1" > "$CURSOR_FILE" 2>/dev/null || true
      fi
      ;;
  esac
done <<< "$MANIFEST"

if [ "$SENT" -gt 0 ]; then
  # #294 D7: resolved slug appended as the LAST field (see session-end.sh's
  # twin comment; naming rule: project_guard.py guard()).
  um_log "posted http=${LAST_CODE:-000} n=$SENT project=$PROJECT"
elif [ "$FAILED" = 0 ]; then
  # SENT=0 && FAILED=0 ⟺ zero MSG records ⟺ empty delta ⟺ EMPTY record
  # present (pass 2 emits it unconditionally) — the :-stalled default is a
  # tripwire for a pass-2 bug, pinned conservative (a frozen file's shape).
  # ONE expansion feeds both the log token and the wire reason (the
  # one-vocabulary contract must not be driftable between them).
  EMPTY_REASON="empty-delta-${SHAPE:-stalled}"
  case "$EMPTY_REASON" in
    # Benign class (nontext split above): logged, never self-reported.
    empty-delta-nontext) um_log "skip=$EMPTY_REASON" ;;
    *) um_log "skip=$EMPTY_REASON signal=$(um_signal_anomaly "$EMPTY_REASON" "$PROJECT")" ;;
  esac
fi

exit 0
