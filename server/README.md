# Memory server

Self-hostable backend for the universal-memory system. Packaged as a single Docker Compose stack.

**Status:** v0.1 — Docker Compose + vector memory server, smoke-tested. No graph memory yet (Kuzu deferred to v0.2), no synthesis-pass cron.

## What it runs

- **Qdrant** — vector store for fast semantic recall.
- **mem0 HTTP server** — exposes `/api/search`, `/api/add`, `/api/list`, `DELETE /api/:id`, and `/mcp` (JSON-RPC) endpoints. Wraps mem0 OSS with warm in-process Memory instance.
- **Cron jobs** — workspace consolidation, cross-project compile pass, ADR topic compilation.

## Prerequisites

- Docker Engine 20.10+ with Docker Compose v2
- An OpenAI API key (for embeddings + extraction LLM), or another provider: the wizard (`installer/install.sh`) offers Anthropic, Google and a local Ollama, which needs no key. An Ollama on this machine can stay on its default `127.0.0.1` address (with a hand-written `.env` on Linux, see `COMPOSE_PROFILES` in `.env.example`).
- ~1 GB free disk for the Qdrant collection (grows with memory volume)

## Run it

```bash
./install.sh                        # interactive wizard — prompts for API key, writes .env, brings up stack, polls /health
bash test/smoke.sh                  # optional end-to-end round-trip test
```

For advanced / CI use, run the wizard non-interactively:

```bash
UM_NONINTERACTIVE=1 OPENAI_API_KEY=sk-... MEM0_USER_ID=your-id ./install.sh
```

Or skip the wizard entirely and drive things by hand:

```bash
cp .env.example .env    # then edit .env: set OPENAI_API_KEY, MEM0_USER_ID
docker compose up -d
```

With a server newer than v1.32.2, also
[give Qdrant a password](../README.md#crossing-v1322-qdrant-gets-a-password).
The wizard does that for you.

To stop and remove: `docker compose down` (data persists in `./data/qdrant`).
To fully reset: `docker compose down && rm -rf ./data/qdrant`.

## Data

Qdrant data lives at `./data/qdrant/`. Back this up periodically, or rely on the re-ingestion pipeline (run over source markdown) as the recovery path.

## Endpoints

See [../docs/architecture.md](../docs/architecture.md) for the full protocol. Summary:

- `POST /api/search` — `{query, limit}` → top-K atomic facts
- `POST /api/add` — `{text}` → mem0 extraction pipeline stores atomic facts
- `GET /api/list` — all memories for the configured userId
- `DELETE /api/:id` — remove a specific memory
- `POST /mcp` — JSON-RPC for MCP clients (Claude Code, Claude Desktop)
- `GET /health` — liveness + memory count

`/api/checkpoint` digests a project's pending capture backlog in bounded chunks
(≤3 per call by default) rather than re-reading the whole history every time. A
call that leaves `backlog_remaining: true` in the response has more to digest —
repeated calls (or simply the next session-end) drain any backlog progressively
until it catches up. The five `UM_CHECKPOINT_*` tuning knobs are documented in
[.env.example](.env.example).

## Vendor connectors (Claude.ai / ChatGPT) — OAuth

Claude.ai and ChatGPT MCP connectors require MCP-spec OAuth (they do not accept a
static bearer token). UM embeds a single-operator OAuth 2.1 authorization server,
shipped off by default behind `UM_OAUTH_ENABLED`. To connect those vendors over a
public tunnel, see **[../docs/oauth.md](../docs/oauth.md)**. Local Claude Code and
the CLI keep using the bearer token and are unaffected.

## Configuration

See [.env.example](.env.example) for all knobs.

## Advanced: writes-enabled install (v0.5+)

Run directly, this script defaults to a read-only vault mount (`UM_MOUNT_MODE=ro`)
with the MCP write tools gated off (`UM_MCP_WRITE_ENABLED=false`).
`installer/install.sh` turns both on for a new install (see "Capture defaults"
below).

To opt into the MCP write surface (`memory_add`, `memory_delete`,
`memory_append_turn`, `memory_checkpoint`, `memory_capture`, `memory_forget`,
`memory_supersede`), pass the env overrides
to install.sh. Both MUST be set together — `install.sh` rejects `UM_MOUNT_MODE=rw`
without `UM_MCP_WRITE_ENABLED=true`:

```bash
UM_NONINTERACTIVE=1 \
  OPENAI_API_KEY=sk-... \
  MEM0_USER_ID=your-id \
  UM_VAULT_DIR=/path/to/your/vault \
  UM_MOUNT_MODE=rw \
  UM_MCP_WRITE_ENABLED=true \
  UM_CONTAINER_USER="$(id -u):$(id -g)" \
  ./install.sh
```

`UM_CONTAINER_USER` pins the container UID:GID to match the host user so the
files the server writes into the mounted vault are owned by you on the host
— without it, the container runs as `node` (UID 1000) and the vault ends up
with files the host user can't cleanly overwrite/delete.

**Pin it ONCE on the first `docker compose up`** and don't change the value
mid-lifecycle. Changing the UID while the vault already has content causes
mixed ownership that blocks later overwrites with EACCES. If you must change
it, stop the stack, `chown -R <new-uid>:<new-gid> <vault-dir>`, then bring
the stack back up.

`UM_CONTAINER_USER` accepts the literal `node` (default) or a numeric
`<uid>:<gid>` pair with both values > 0. `install.sh` rejects root (`0:0`)
and any zero in either half — combined with `UM_MOUNT_MODE=rw` that would
get root inside the container writing to the host vault.

### Capture defaults: on through installer/install.sh, off here (#29, #377, #384)

The wizard does not prompt for `UM_MCP_WRITE_ENABLED` / `UM_MOUNT_MODE`.
`installer/install.sh` (the wizard, `--yes` and flag installs) turns capture
on for a fresh install: it hands this script `UM_MCP_WRITE_ENABLED=true` and
`UM_MOUNT_MODE=rw`, since a server that refuses every capture is not what
anyone installing asked for. An explicit `UM_MCP_WRITE_ENABLED=false` keeps
it read-only, and a re-run keeps whatever `server/.env` already says.

Run directly, `server/install.sh` still defaults to `ro` mounts and
writes-disabled; writes-enabled deployments then need the explicit
`UM_NONINTERACTIVE=1 UM_MCP_WRITE_ENABLED=true UM_MOUNT_MODE=rw` env
combo above.

This is a defense-in-depth pairing with the v0.6 entrypoint guard
(`server/entrypoint.sh`, #28), which refuses to start when
`UM_MCP_WRITE_ENABLED=true` AND `UM_MOUNT_MODE=rw` AND the container
runs as root.

## Advanced: rotating UM_AUTH_TOKEN (v0.6+)

`install.sh` generates `UM_AUTH_TOKEN` once and writes it to both `.env`
and `~/.um/auth-token`. To rotate the token (e.g., suspected leak,
periodic schedule):

```bash
NEW_TOKEN=$(openssl rand -hex 32)
sed -i "s/^UM_AUTH_TOKEN=.*/UM_AUTH_TOKEN=${NEW_TOKEN}/" .env
echo "$NEW_TOKEN" > ~/.um/auth-token && chmod 600 ~/.um/auth-token
docker compose restart   # or: systemctl --user restart um-server
```

After restart, **re-source your shell rc** (`source ~/.bashrc`) so any
running CLIs that already exported the old token pick up the new one. A
re-run of `install.sh` keeps the token in `.env`, even from a shell that still
exports the old one (it says so).
Connectors (Claude.ai, ChatGPT Desktop, Custom GPT) need their bearer
header updated manually.

macOS users: `sed -i ''` (BSD sed needs the empty-string arg). Windows
Git Bash: GNU sed, the recipe above works as-is.

## Upgrade

```bash
bash install.sh --upgrade            # or: --upgrade <version>
```

It pulls the new image, checks that it loads and that it accepts your
configuration, swaps it in, and rolls back on its own if the new server does
not come up healthy. A re-run of `install.sh` that backs up `.env` (the
default answer, and always when non-interactive) keeps your settings,
including keys it does not manage, and its token; `[O]verwrite` drops tuned
values and keys it does not manage.

After a `git pull` this also starts the Qdrant version of the new checkout.
Crossing v1.32.2 converts the memory store for good: read
[this section](../README.md#crossing-v1322-the-memory-store-is-converted) first.
It also [gives Qdrant a password](../README.md#crossing-v1322-qdrant-gets-a-password),
which you add yourself if you upgrade by hand.

To upgrade by hand, check the configuration against the new image before you
swap it in:

```bash
docker compose pull memory-server
docker compose run --rm --no-deps -T --entrypoint node memory-server bin/check-env.mjs
docker compose up -d
```

The middle command runs the new image's boot checks against your `.env`
without starting it. If it prints a `FATAL` line, the new server would refuse
to boot: fix `.env` first, and the running server keeps serving meanwhile. An
image from before the check existed answers `Cannot find module`.

## Alternative: bare install (no Docker)

See [systemd/README.md](systemd/README.md) — TBD.
