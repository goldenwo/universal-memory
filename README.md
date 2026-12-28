<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/logo-lockup-dark.svg">
    <img src="assets/brand/logo-lockup-light.svg" alt="um — universal memory" width="300">
  </picture>

  <p>
    Self-hosted memory that follows you across every AI — Claude Code, claude.ai, ChatGPT, your own bots.<br>
    <em>Automatic capture in Claude Code and your bots. Automatic recall everywhere. The vault is yours.</em>
  </p>

  <p>
    <a href="https://github.com/goldenwo/universal-memory/actions/workflows/smoke.yml"><img src="https://github.com/goldenwo/universal-memory/actions/workflows/smoke.yml/badge.svg" alt="smoke"></a>
    <img src="https://img.shields.io/github/v/release/goldenwo/universal-memory?color=5b5bd6" alt="release">
    <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-57606a" alt="license: MIT"></a>
    <img src="https://img.shields.io/badge/platform-docker%20·%20arm64%20·%20amd64-57606a" alt="platform: docker · arm64 · amd64">
  </p>
</div>

| 🧠 One vault, every surface | 🔄 Sessions that resume | 🔒 Yours, on your hardware |
|---|---|---|
| A fact captured in Claude Code is recalled in claude.ai on your phone. MCP, REST, OAuth connectors, mem0-compatible API (opt-in flag). | Every session ends with a synthesized state-of-play; the next one starts already knowing where you left off. | Runs on anything from a Raspberry Pi up. Markdown vault + local vector store. No cloud account, no telemetry. |

```bash
git clone https://github.com/goldenwo/universal-memory
cd universal-memory
bash installer/install.sh
```

One wizard, and you're capturing memories in minutes.

**You'll need:** Docker (with Compose) · an OpenAI API key · python3 with PyYAML (`sudo apt install python3-yaml` on Debian/Ubuntu) · Claude Code, for the plugin · Linux, macOS, or Windows via WSL2.

---

## See it work

![Animated: session 1 ends mid-refactor at 6:14 PM; a state-of-play is synthesized; session 2 opens the next morning with the briefing — focus, in-flight work, next steps — injected before the user types anything](assets/brand/proof-continuity-animated.svg)

You finish a Claude Code session mid-refactor. The next morning you open a fresh session in the same repo and — before you type anything — Claude already knows the current focus, what's in flight, and the decisions from yesterday. No re-briefing, no scrolling back. That's a synthesized `state.md`, written at the end of every session and injected at the start of the next one.

### By the numbers

Every figure is measured by UM's own evals and regenerable by a documented command. (Numbers for the engines UM builds on live in [their repos](#built-on-proven-foundations), not here.)

| | Measured |
|---|---|
| **Recall latency** | p50 **211 ms** end-to-end against UM's API — on a Raspberry Pi 5 running the production instance |
| **Extraction fidelity** | precision **1.00**, recall **0.98–1.00** (audited: zero information loss), noise abstention **7/8** openai · **8/8** anthropic — on UM's 40-row benchmark |
| **Duplicate writes** | **100%** of identical re-writes merged, **0** false merges, **0** store growth on full rewrite |
| **Checkpoint cost** | **$0.000155** median per session state-of-play synthesis |

---

## How it works

![Animated: a fact captured at the end of a Claude Code session travels into the vault — a markdown file tree — and is recalled moments later by a question asked on a phone](assets/brand/one-vault-animated.svg)

Captures flow in from Claude Code's session hooks, mem0-compatible bots, or the `um` CLI. The server extracts facts, dedups them, and routes them into lanes — facts land in a local Qdrant index, while authored knowledge (ADRs, session summaries, documents) lives as markdown files you can keep under git. Any surface — MCP, REST, or an OAuth connector — reads and writes that one vault.

### Built on proven foundations

**mem0 inside, by default** — every UM server embeds [mem0 OSS](https://github.com/mem0ai/mem0) as its vector-memory engine (version-pinned and contract-tested, so upgrades are deliberate, never silent). UM layers session continuity, lanes, dedup + supersession, and its own evaluated extraction pipeline on top of it.

---

## Quickstart

### 1. Start the memory server

The one-command wizard asks for your OpenAI API key and vault directory and writes `server/.env`. It starts the Docker stack with capture on and saves the server's access token to `~/.um/auth-token`. It also installs the `um` CLI, and the Claude Code plugin when it finds Claude Code:

```bash
git clone https://github.com/goldenwo/universal-memory
cd universal-memory
bash installer/install.sh
```

Prefer to wire it yourself? Use Docker Compose directly:

```bash
cd universal-memory/server
cp .env.example .env         # set OPENAI_API_KEY and UM_VAULT_DIR (see below)
mkdir -p data/mem0-history   # history + capture counters; must be yours, not Docker's
docker compose up -d
```

In `.env`, also set:
- `UM_AUTH_TOKEN` to a long random string (`openssl rand -hex 32`), and save the same value to `~/.um/auth-token`. Requests to `/api` and `/mcp` need it.
- `UM_MCP_WRITE_ENABLED=true` and `UM_MOUNT_MODE=rw`, to accept captures. Both default to off.
- `UM_CONTAINER_USER=<uid>:<gid>`, your own user (`id -u` and `id -g`), on Linux when your uid isn't 1000. The container must be able to write your vault.
- `QDRANT__SERVICE__API_KEY` to another long random string: [Qdrant's password](#crossing-v1322-qdrant-gets-a-password). Only with a server newer than v1.32.2, because older ones do not start with it.

Verify it started:

```bash
curl http://localhost:6335/health
# {"ok":true,"memories":0}
```


### 2. First Claude Code session

The wizard already did this if it found Claude Code. Otherwise, install the plugin from this repo's marketplace:

```bash
claude plugin marketplace add goldenwo/universal-memory
claude plugin install universal-memory@universal-memory
```

Then run `/um-setup` inside Claude Code once. Accept `http://localhost:6335`. On the machine that runs the server, it uses the token the installer saved in `~/.um/auth-token`. It checks the server with a health probe and an authenticated write probe before saving anything.

Open a session. The Stop hook streams turns to the server, and the SessionEnd hook triggers a server-side summary. Nothing else is required.

**Pointing at a remote server?** Install the plugin the same way, then run `/um-setup` with your server's URL and its token (the server's `~/.um/auth-token`). The hooks are thin HTTP clients, local and remote alike. The server must accept captures: `installer/install.sh` turns that on for a new install, but a server wired by hand, or installed with `--yes` by v1.28.1 or earlier, needs `UM_MCP_WRITE_ENABLED=true` and `UM_MOUNT_MODE=rw` in `server/.env` (a re-run keeps what `server/.env` says). Server must be ≥ v1.7.0.

### 3. Second session — continuity works

At the start of the next session, the SessionStart hook detects the unprocessed captures, writes a fresh `state.md`, and injects it as context before your first message. Run `/um-checkpoint` any time mid-session to refresh `state.md` on demand.

### Codex CLI

Codex installs the same plugin, hooks included, from the same marketplace. `bash installer/install.sh --plugin-codex` runs these two commands for you (a full `--yes` install does too when it finds Codex):

```bash
codex plugin marketplace add goldenwo/universal-memory
codex plugin add universal-memory@universal-memory
```

Then start `codex` once. It lists the four universal-memory hooks as new: choose **Trust all and continue**, or review them one by one. Codex runs none of them until you do, and `codex exec` never asks. Codex 0.164 and later asks again after each universal-memory update, because its approval covers every file in the installed plugin: trust them again in `codex` (or the Codex app's hook review), or nothing is captured from that machine, `codex exec` runs included. The installer's closing line says whether Codex currently has them approved, and so does `bash server/install.sh --verify` when Codex is on the server's machine. The hooks read the same server settings as Claude Code (`~/.um/endpoint` and `~/.um/auth-token`); on a machine that does not run the server, write them with `bash installer/install.sh --remote <url>`. On Windows, see [Codex on Windows](plugins/claude-code/universal-memory/README.md#codex-on-windows).

### Antigravity

Antigravity's CLI loads the same plugin folder, through two hooks of its own. From a checkout of this repository:

```bash
bash installer/install.sh --plugin-antigravity
```

That hands the plugin folder to Antigravity (`agy plugin validate`, then `agy plugin uninstall universal-memory`, then `agy plugin install`) and checks that `agy plugin list --json` now shows it; a full `--yes` install does the same when it finds Antigravity. There is nothing to trust afterwards. From the next conversation, the project's state and the memories that match your first prompt are injected when the conversation starts, and each turn is captured as it ends.

What to know:

- **The hooks need the server's address saved in `~/.um/endpoint`.** `bash installer/install.sh --remote <url>` saves it (and the token); a server installed on the same machine does not, so there run `bash installer/install.sh --remote http://localhost:6335 --plugin-antigravity` once. Without the file, turns are still captured to `http://localhost:6335`, but no state and no memories are injected. The installer says so when the file is missing.
- **Tested on the Antigravity CLI (agy 1.5.3) on Windows only.** macOS and Linux, and the Antigravity app and IDE, are untested. On Windows the hooks need Git for Windows, as they do under Codex.
- **The end-of-session summary arrives late.** Antigravity has no session-end event, so `state.md` is refreshed by the server's idle sweep: it runs hourly and takes sessions that have been idle for six hours. Turns are captured at once.
- **`/um-setup`, `/um-checkpoint` and `/um-preview` do not exist there.** The two skills load as `/universal-memory:create-adr` and `/universal-memory:create-remember`.
- **A failing hook is silent in the session.** Antigravity records it only in `~/.gemini/antigravity-cli/cli.log`; the hooks' own record is `~/.um/hook.log`, in the lines that start `agy-session-start` and `agy-stop`.
- **After a universal-memory update, run the command again.** Antigravity keeps its own copy of the plugin. To remove it: `agy plugin uninstall universal-memory`.

The hooks need no MCP server. To give the model the memory tools as well, add the server to `.agents/mcp_config.json` in the project folder; Antigravity then asks before each tool call until you choose to always allow it:

```json
{
  "mcpServers": {
    "universal-memory": {
      "serverUrl": "http://<your-server>:6335/mcp",
      "headers": { "Authorization": "Bearer <UM_AUTH_TOKEN>" }
    }
  }
}
```

### GitHub Copilot CLI

Copilot's CLI loads the same plugin folder, through three hooks of its own. From a checkout of this repository:

```bash
bash installer/install.sh --plugin-copilot
```

That runs these two commands for you (a full `--yes` install does too when it finds Copilot), and checks that `copilot plugin list` shows the plugin:

```bash
copilot plugin marketplace add goldenwo/universal-memory
copilot plugin install universal-memory@universal-memory
```

There is nothing to approve afterwards. From the next session, the project's state and the memories that match your first prompt are injected when you send that prompt, each turn is captured as it ends, and a checkpoint is asked for when the session ends.

What to know:

- **The hooks need the server's address saved in `~/.um/endpoint`.** `bash installer/install.sh --remote <url>` saves it (and the token); a server installed on the same machine does not, so there run `bash installer/install.sh --remote http://localhost:6335 --plugin-copilot` once. Without the file, turns are still captured to `http://localhost:6335`, but no state and no memories are injected. The installer says so when the file is missing.
- **Tested on the Copilot CLI (1.0.83 and 1.0.121) on Windows only.** macOS and Linux are untested. On Windows the hooks need Git for Windows, as they do under Codex.
- **VS Code's agent mode picks up a plugin installed by the CLI, with nothing more to set up.** Tried with one chat on VS Code 1.150.0 on Windows: the state was injected and the turn was captured, once. The end-of-session checkpoint is not confirmed there, and macOS and Linux are untested.
- **Nothing happens until your first prompt.** Copilot starts its session then, so opening `copilot` and quitting without typing injects and captures nothing.
- **The end-of-session checkpoint is best-effort.** On `/exit`, Copilot gives the hook about a second and a half and then stops it, often before the checkpoint is sent. Every turn is already captured by then; when the checkpoint is lost, `state.md` is refreshed by the server's idle sweep (hourly, for sessions idle six hours or more). `copilot -p` runs it to the end.
- **Another plugin can replace the injected context.** On Copilot CLI 1.0.83, when more than one plugin injects context at session start, only the last one reaches the model.
- **The first reply comes a few seconds later.** On Windows, each hook starts PowerShell and Git Bash before it reaches the server.
- **A failing hook is silent in the session.** Copilot records it in the session's `events.jsonl` (under `~/.copilot/session-state/`) as a `hook.end` record with `success: false`; the hooks' own record is `~/.um/hook.log`, in the lines that start `cop-session-start`, `cop-stop` and `cop-session-end`.
- **`/um-setup`, `/um-checkpoint` and `/um-preview` were not tried under Copilot.** Copilot reports the two skills installed.
- **After a universal-memory update, run the command again.** It updates the marketplace and installs the new version. To remove the plugin: `copilot plugin uninstall universal-memory`.

The hooks need no MCP server. To give the model the memory tools as well:

```bash
copilot mcp add --transport http universal-memory http://<your-server>:6335/mcp --header "Authorization: Bearer <UM_AUTH_TOKEN>"
```

### Install with an AI agent

Paste this into Claude Code, or any coding agent that can run a shell:

> Install universal-memory by following the "Install with an AI agent" section of https://github.com/goldenwo/universal-memory/blob/main/README.md. My OpenAI API key is in the `OPENAI_API_KEY` environment variable. Don't print it, and don't ask me to paste it.

**For the agent:**

1. **Check the prerequisites.** Run `docker info` (the Docker daemon must be running, not just installed), `docker compose version`, `git --version`, `curl --version`, `openssl version`, `(cd / && python3 -c 'import yaml')` (from `/`, so no `yaml.py` in the current directory gets imported) and `claude --version`.
   - If one is missing, give the user the command to install it (on Debian/Ubuntu, `sudo apt install python3-yaml`) rather than running `sudo` yourself.
   - Without `claude`, step 2 still installs the server and the `um` CLI, but no plugin. In step 3, the `plugin-registered` line fails and every other line must pass. Stop there and tell the user to install Claude Code, then run `bash installer/install.sh --plugin-cc --yes` from the clone, then step 4.
   - Install as a regular user, not root: the server container runs unprivileged and can't write a vault that root creates.
   - `OPENAI_API_KEY` must already be set. Never echo it, write it into the chat, or put it on a command line. `server/.env` and `~/.um/auth-token` hold the key and the server's access token: never print, `cat` or `grep` them. None of the fixes below needs to read them.
2. **Install, non-interactively.** If `~/.um/endpoint` exists, or `UM_SERVER_URL` is set, and names a server other than `localhost`, this machine already uses a remote server: stop and ask the user before installing a local one. Then look for an existing install with `docker compose ls --all --filter 'name=^universal-memory$'`. If it lists one, the first path in its CONFIG FILES column, minus its trailing `server/docker-compose.yml` (`server\docker-compose.yml` on Windows), is that install's checkout. Use it wherever this section says `~/universal-memory`: run `git pull` and then `bash server/install.sh --upgrade` in it (see [Upgrading](#upgrading)), and go on to step 3. Otherwise:
   ```bash
   git clone https://github.com/goldenwo/universal-memory ~/universal-memory
   cd ~/universal-memory
   bash installer/install.sh --yes
   ```
   Clone to `~/universal-memory`, not the current directory: the clone becomes the server's home, holding `server/.env` and the memory store. If `~/universal-memory` already exists, run `git pull` in it instead of cloning. If `~/universal-memory/server/.env` exists too and this run did not create it, it is an install whose containers were removed: stop and report, because the installer would reset settings in it that you can't see.

   The install can take several minutes (image pulls, a slow first start), so give the command a timeout of at least 10 minutes. If it timed out or was killed, wait until that run has exited, then run the same installer command once more, even though `server/.env` may now exist: a re-run keeps it. If that fails too, stop and report.

   This writes `server/.env`, starts the Docker stack with capture on, and saves the access token to `~/.um/auth-token`. It also installs the `um` CLI, and registers the Claude Code plugin when `claude` is on `PATH`.
3. **Verify.** From `~/universal-memory`, `bash server/install.sh --verify` must end with "All checks passed", with no `version-skew` line. For a failing line, use the table below.
4. **Point the plugin at the server.** Run the setup script from the clone. It reads the saved token and writes `~/.um/endpoint`, which the plugin reads. The endpoint is the URL on step 3's `server-health` line, minus `/health`; it is `http://localhost:6335` unless an existing install uses another port:
   ```bash
   bash ~/universal-memory/plugins/claude-code/universal-memory/hooks/um-setup.sh --endpoint http://localhost:6335 </dev/null
   ```
5. **Tell the user to restart Claude Code.** Step 4 did what `/um-setup` does, so they don't need to run it. Capture and the session-start briefing begin with the next session. The `um` command works in a new terminal, which picks up the `PATH` change the installer made.

If a step fails, find its message below and apply that fix, not the hint printed next to it (some hints point into `server/.env`). If the fix doesn't clear it, stop and report. The `installer/install.sh --server` re-runs below are only for a server step 2 installed in this run. For an existing install found in step 2, stop and report instead: a re-run would reset settings in `server/.env` that you can't see, such as its vault directory and port. (The `--plugin-cc` re-run never touches `server/.env`.)

| Message | Fix |
|---|---|
| `required tools not found` | Install what it names. |
| `--yes mode requires API key(s)` | `OPENAI_API_KEY` isn't set in your shell. Stop and ask the user to export it in the shell that starts you, then restart you. Don't search files for it. |
| `captures require UM_MCP_WRITE_ENABLED=true` (step 3) or `writes are DISABLED (HTTP 403)` (step 4) | From `~/universal-memory`, run `UM_MCP_WRITE_ENABLED=true bash installer/install.sh --server --yes`. |
| `stop.sh did not post` (step 3) or `rejected the token (HTTP 401)` (step 4) | From `~/universal-memory`, run `env -u UM_AUTH_TOKEN bash installer/install.sh --server --yes`. It copies the server's token to `~/.um/auth-token` again. |
| `No running memory-server container found` (step 2 upgrade) | The install exists but is stopped. From its `server/` directory, run `docker compose up -d`, then run step 2's upgrade again. |
| `plugin-registered` (step 3) | With `claude` installed, run `bash installer/install.sh --plugin-cc --yes` from `~/universal-memory`. Without it, see step 1. |
| `version-skew` (step 3) | From `~/universal-memory`, run the command the line names (`bash server/install.sh --upgrade` or `bash installer/install-cli.sh --no-path`). |
| Anything else | Stop, report the message to the user, and change nothing. |

### Install the `um` CLI

For shell scripting, cron jobs, or power-user flows, install the CLI on its own and point it at any reachable UM server:

```bash
cd universal-memory
bash installer/install-cli.sh
```

See [installer/install-cli.md](installer/install-cli.md) for the subcommand reference.

---

## Surfaces

The same vault is reachable from every surface below. Capture is automatic where the surface has a hook pipeline (Claude Code, Codex CLI, Antigravity CLI, GitHub Copilot CLI, mem0-compatible bots); elsewhere you say "remember" and the connector's tools do the write.

| Surface | Capture | Recall | Setup |
|---|---|---|---|
| **Claude Code** | Automatic (session hooks) | Automatic (`state.md` injected at session start) | One command |
| **Codex CLI** | Automatic (the same session hooks) | Automatic (`state.md` injected at session start) | One command, then trust the hooks (Codex 0.164+ asks again after each update) |
| **Antigravity CLI** | Automatic (the same hook scripts; the end-of-session summary follows within hours) | Automatic (`state.md` injected at the first prompt) | One command (tested on Windows only) |
| **GitHub Copilot CLI** | Automatic (the same hook scripts; the end-of-session checkpoint is best-effort) | Automatic (`state.md` injected at the first prompt) | One command (tested on Windows only) |
| **claude.ai** (web + mobile) | Say "remember" | On demand, via MCP tools | OAuth connector |
| **ChatGPT** (Desktop / Custom GPT) | Say "remember" | On demand, via MCP or REST | Connector + tunnel |
| **Claude Desktop** | Say "remember" | On demand, via MCP tools | Local config, no tunnel |
| **`um` CLI** | `um capture` | `um state` / `um search` | One command |
| **mem0-compatible clients** (e.g. Discord bots) | Automatic (client-driven) | Automatic | Point `baseUrl` at UM — opt-in flag `UM_MEM0_COMPAT_ENABLED=true` |

Requests to `/api` and `/mcp` must carry `Authorization: Bearer <UM_AUTH_TOKEN>` (or come through the OAuth connector flow); the installer saves the server's token to `~/.um/auth-token`. That includes requests from the same machine: Docker's port forwarding makes them arrive as remote ones.

---

## What you get

- **Session continuity** — a `state.md` per project is injected at the start of every session: current focus, in-flight work, recent decisions, next actions, with no manual setup.
- **Cross-surface access** — any MCP client (Claude Code, claude.ai connector, Claude Desktop) reads and writes the same store via 11 MCP tools (the 4 read tools always; the write tools when `UM_MCP_WRITE_ENABLED=true`, which `installer/install.sh` sets for a new install). Read responses return compact snippets by default; opt into full bodies with `full: true`.
- **Cross-environment capture** — capture is not Claude Code-only. The Codex CLI runs the same session hooks, the Antigravity CLI and the GitHub Copilot CLI run the same scripts from hooks of their own, and claude.ai and ChatGPT Desktop feed conversation turns into the same pipeline via `memory_append_turn` and trigger summaries with `memory_checkpoint`.
- **Command-line toolkit** — an 8-subcommand `um` CLI (`search`, `state`, `recent`, `list`, `capture`, `tail`, `forget`, `supersede`) for shell scripts and cron, composable with grep / awk / jq. Installs standalone against any reachable UM server.
- **Authored knowledge that lasts** — ADRs, character sheets, hypotheses, goals, and strategies live as plain markdown with frontmatter versioning; superseded documents stay auditable. `/adr "<title>"` writes and registers a decision in one step; `/remember <text>` saves a casual fact with no file or git repo required.
- **Markdown as source of truth** — no vendor lock-in. Swap the vector store, LLM provider, or plugin format and your knowledge survives as readable files under git.
- **Upstream bridges** — one-way ingest from external memory stores. `um-bridge-claude-mem` mirrors your claude-mem history into the UM vault as searchable markdown.

## Who this is for

Anyone who uses AI across multiple sessions and wants continuity — not a coder-only tool.

- A novelist tracking character sheets, plot decisions, and chapter notes across weeks of writing.
- A researcher logging hypotheses, experiment outcomes, and literature notes across tools.
- A person tracking life goals, learning plans, and personal decisions.
- A team capturing architecture decisions, quarterly strategies, and meeting outcomes.
- A developer who wants session state and ADRs to follow them across machines and surfaces.

---

## Works with what you already use

No rip-and-replace. universal-memory is built to sit alongside — or underneath — the memory tools you already run, so adopting it adds a layer instead of forcing a migration:

- **Already on mem0?** Any mem0 Platform client adopts UM without code changes: set `UM_MEM0_COMPAT_ENABLED=true`, point the client's `baseUrl` at your server, use your `UM_AUTH_TOKEN` as the API key. Your bot keeps its SDK; your memories move onto your hardware — and gain session continuity, dedup + supersession, and document versioning on the way.
- **Already on [claude-mem](https://github.com/thedotmack/claude-mem)?** Keep running it. The `um-bridge-claude-mem` bridge mirrors its session history into the UM vault as searchable markdown, so claude.ai, Claude Desktop, and every other surface can see what claude-mem captured in Claude Code.
- **Obsidian, or any markdown editor** — the vault is plain markdown with frontmatter. Open it as an Obsidian vault, edit files by hand, keep it under git: the same notes a human reads and edits are what agents query at conversation speed over MCP. Human edits and agent writes share one source of truth.
- **Everything else** — REST, MCP, and the `um` CLI mean anything that speaks HTTP can read and write the vault: cron jobs, shell pipelines, your own bots.

---

## MCP tool surface

11 tools total — 4 read tools visible to any MCP client by default; 7 write tools visible only when `UM_MCP_WRITE_ENABLED=true`. Read tools return compact snippets by default; pass `full: true` for full bodies.

| Tool | Type | What it does |
|---|---|---|
| `memory_search` | read | Semantic search over indexed documents |
| `memory_list` | read | List all indexed memories |
| `memory_state` | read | Load `state.md` for a project |
| `memory_recent` | read | Recent authored docs for a project (mtime-sorted) |
| `memory_add` | write | Add a fact to the index |
| `memory_capture` | write | Write a new authored document to the vault |
| `memory_checkpoint` | write | Trigger session summary + state refresh |
| `memory_forget` | write | Deprecate a document by ID |
| `memory_supersede` | write | Replace a document; preserves audit chain |
| `memory_append_turn` | write | Append a conversation turn to the raw-capture pipeline |
| `memory_delete` | write | Remove a memory from the index |

---

## Repository layout

```
universal-memory/
├── server/       Self-hostable backend (Qdrant + mem0 + MCP/REST endpoints)
├── installer/    Install wizards (server, CLI, plugins)
├── cli/          `um` command-line toolkit source
├── plugins/      Per-surface connectors (Claude Code, Codex, Antigravity and GitHub Copilot share one; OpenClaw, ChatGPT Custom GPT)
└── examples/     Integration examples and deferred-example notes
```

---

## Upgrading

universal-memory is three separately-updated surfaces — the **server**, the **Claude Code plugin**, and the **`um` CLI** — and they update through three different mechanisms. The server is below; do it first, because the plugin will not talk to a server older than itself. **Coming from v1.33.0 or older, the upgrade converts your memory store and keeps the old one: [what to know](#crossing-v1330-the-memory-store-is-converted).**

```bash
git pull                        # compose and installer changes come with the repo, not the image
cd server
./install.sh --upgrade          # to whatever your compose config resolves
./install.sh --upgrade 1.12.0   # to a specific published version
```

`--upgrade` **pre-flights the new image in a throwaway container before it touches the running one**, and auto-rolls-back to the exact image that was running if the new container never reports healthy. That matters because a bad image can otherwise take down a working server: v1.8.0's arm64 image shipped with a dependency missing, and operators who pulled and swapped it got a crash-looping server in production. Pre-flighting catches that while the old container is still serving.

Steps, in order: record the running image → pull → pre-flight → swap → health-verify → auto-rollback on failure. It exits non-zero if the upgrade did not take, and prints the manual revert command either way.

The other two surfaces: `claude plugin marketplace update universal-memory` and then `claude plugin update universal-memory@universal-memory` for the plugin (then restart Claude Code), on a Codex host `bash installer/install.sh --plugin-codex` from this checkout (it upgrades the marketplace, installs the new version and says whether Codex needs the hooks trusted again; by hand that is `codex plugin marketplace upgrade universal-memory` and then `codex plugin add universal-memory@universal-memory`, after which, on Codex 0.164 and later, you start `codex` once and trust the hooks again, because they do not run until you do), on an Antigravity host `bash installer/install.sh --plugin-antigravity` again (Antigravity keeps its own copy of the plugin), on a GitHub Copilot host `bash installer/install.sh --plugin-copilot` again (by hand: `copilot plugin marketplace update universal-memory`, then `copilot plugin install universal-memory@universal-memory`), and `bash installer/install-cli.sh --no-path` for the `um` CLI — `--upgrade` does the latter for you when a CLI is installed. `bash server/install.sh --verify` reports all three versions and flags skew.

<details>
<summary><b>Driving compose yourself, and host-specific overrides</b></summary>

The equivalent of `--upgrade`, minus the pre-flight and rollback net:

```bash
cd server
UM_VERSION=1.12.0 docker compose pull && UM_VERSION=1.12.0 docker compose up -d
curl http://localhost:6335/health   # or your MEM0_MCP_PORT
```

Run compose commands from `server/` and without `-f`, so a host-specific `server/docker-compose.override.yml` is picked up (compose auto-loads that name; an explicit `-f` suppresses it). If `UM_IMAGE` is set in your `.env` it overrides `UM_VERSION` entirely — unset it, or edit `UM_IMAGE` instead of passing a version. (`--upgrade` refuses that combination rather than upgrading to something you did not ask for.)

Set `UM_VERSION` in `server/.env` to make a pin durable across plain `docker compose up -d`.

Anything the shipped compose file cannot know — an alternate qdrant image for your CPU, an extra port binding on a tailnet IP, bind paths outside the repo — goes in `server/docker-compose.override.yml`. It is gitignored, auto-loaded by a bare `docker compose`, and applied last so it wins. `install.sh` passes it explicitly on every call, so `--upgrade` and `--verify` see the same stack you do.

</details>

universal-memory is in active 1.x development and may ship breaking changes between minor versions. Before updating a production install, review the GitHub release notes for the versions you are crossing, and pin a release tag rather than tracking `latest`. Your data is three host directories: the vault (`UM_VAULT_DIR`), the vector index (`server/data/qdrant`), and mem0's history plus the capture counters (`server/data/mem0-history`). Snapshot all three before crossing versions; the vault is plain markdown, so keeping it under git is enough. Copy the vector index only while the whole stack is stopped (`docker compose stop`). The counters/ledger SQLite file (`um-counters.db`) runs in WAL mode, so copy it with the server stopped (or via sqlite's `.backup`) — a mid-write file copy of the `.db` alone misses the `-wal` sibling.

Published images: `ghcr.io/goldenwo/universal-memory-server` — semver tags (`X.Y.Z`, `X.Y`) and `latest` for stable releases.

### Crossing v1.33.0: the memory store is converted

After v1.33.0 the compose file runs Qdrant 1.19.2, which no longer reads the format older versions stored memories in. So the first start after an update makes a converted copy of the memory store and uses that. There is nothing for you to do. It takes seconds, on a slow disk minutes, and can be interrupted: the next start begins again. (If `install.sh` was cut off, that means running it again.) `--upgrade` says how it went; after a plain `docker compose up -d`, `docker compose logs qdrant` does.

- **The old store is kept**, unchanged, as `server/data/qdrant/before-1.18-<time>`, or in the folder your override file mounts there instead. Delete it (with sudo on Linux) once you have seen that your memories are there; until then the store takes at least twice the space. An install that began with v1.33.0 needs no conversion and gets no such folder. If the disk is too full for the copy, Qdrant does not start, says so in its log, and the store stays as it was.
- **On Windows, search could stop finding memories.** In v1.32.2 and older, Qdrant lost the search vectors of a store in a Windows folder, at the latest when it was restarted; the memories themselves are safe. The server notices this when it starts and makes the vectors again from the texts, with your embedding provider; that usually costs a cent or less. `docker compose logs memory-server` tells you if it happened.
- **Going back to v1.33.0** works as it is.
- **Never start v1.32.2 or an older checkout on a converted store:** its Qdrant shows the store as empty, without an error, and writes over your memories. If it happened, stop the stack and start the newer checkout again: it shows every memory that was not written over.

  To go back that far, the store from before has to be in place. It is the kept one, but only if this install never ran v1.33.0: that version had already converted the store, without keeping the old one, so only a copy you made before it leads back. To put the kept one in place, in `server/` (with sudo on Linux; if there are several, take the oldest):

  ```bash
  docker compose down
  mv data/qdrant/collections data/qdrant/collections-new
  mv data/qdrant/before-1.18-<time> data/qdrant/collections
  ```

  It has nothing that was saved after the update; that is in `collections-new`. After a reindex made since the update it does not work, because the server then looks for the new collection.

  `--upgrade <older version>` and the automatic rollback are safe without this: they change only the server.
- **Your own Qdrant image in `docker-compose.override.yml` stays as it is.** The store is converted only if that image is 1.18 or later. Below 1.16.0 it has a security hole (CVE-2026-25628); from 1.22 it has no shell and cannot start here.
- **Your own `entrypoint` for Qdrant in that file turns the conversion off** when you start with plain `docker compose`; `install.sh` still does it. Remove it before you update, or an old store can come up almost empty.
- **On a Raspberry Pi 5 with 16 KB memory pages** the conversion cannot run, because Qdrant 1.17 does not start there. The store stays as it was. Copy it to another computer, start this stack on it once, and copy it back.

### Crossing v1.32.2: Qdrant gets a password

Qdrant had none, so a web page open on the machine that runs the server could get at the memories through its port. `--upgrade` and `install.sh` now make a password and put it in `server/.env` as `QDRANT__SERVICE__API_KEY`, for Qdrant and the server alike.

- **If you upgraded to a version you named** (`--upgrade <version>`), also put `UM_VERSION=<version>` in `server/.env` and run `--upgrade` again. Until then a plain `docker compose up -d` may start an older version, so no password is made.
- **If you drive compose yourself**, add it once `docker compose up -d` starts a server newer than 1.32.2. In `server/`:

  ```bash
  printf '\nQDRANT__SERVICE__API_KEY=%s\n' "$(openssl rand -hex 32)" >> .env
  docker compose up -d
  ```
- **v1.32.2 and older cannot use a password and do not start with one.** Before you go back to one, delete the line from `.env`. `--upgrade <older version>` stops and tells you when that is needed.
- **Your own tools that talk to Qdrant directly** now have to send it, as the header `api-key`.

---

## If something breaks

- `bash server/install.sh --verify` — reports all three surface versions and flags skew; the fastest first check.
- `bash installer/install-plugin-codex.sh --check` — on a machine with Codex, says whether Codex still has the hooks approved (it stops running them after each update until you trust them again). The same answer appears as `codex-hooks` in `--verify`. If it still warns right after you trusted them, Codex has changed how it checks: open an issue.
- On Antigravity a failing hook shows nothing in the session: look for `jsonhook__universal-memory` in `~/.gemini/antigravity-cli/cli.log`, and for the `agy-session-start` and `agy-stop` lines in `~/.um/hook.log`.
- On GitHub Copilot a failing hook shows nothing in the session either: look for `hook.end` records with `success: false` in the session's `events.jsonl` under `~/.copilot/session-state/`, and for the `cop-` lines in `~/.um/hook.log`.
- `curl http://localhost:6335/health` — the server's liveness answer (`{"ok":true,...}`).
- `docker compose logs -f` from `server/` — the server logs structured JSON; errors are self-describing.
- Still stuck? [Open an issue](https://github.com/goldenwo/universal-memory/issues) with the log lines and your `--verify` output.

---

## Outbound calls & privacy

The server sends your text only to the model provider you configure. That is OpenAI by default, for embeddings, fact extraction and summaries. If you set another one (Anthropic, Google or Ollama) for any of these, that work goes there instead.

With the OAuth connectors turned on, the server makes two more kinds of call, neither of which carries memories: it reads the connecting app's public client details from that app's site (for example `chatgpt.com`), and it asks GitHub who you are if you set up GitHub sign-in.

No telemetry, no analytics, no other phone-home. mem0 and Qdrant, which run inside the stack, report usage to their makers by default; universal-memory turns both off. Releases up to 1.32.0 left them on: mem0's reports held an install id, memory ids and counts, not memory text. Upgrading turns both off. To stop mem0's without upgrading, set `MEM0_TELEMETRY=false` in `server/.env` and run `docker compose up -d` from `server/`.

---

## Support, security & license

- Questions and bug reports → [GitHub issues](https://github.com/goldenwo/universal-memory/issues).
- Found a vulnerability? Report it privately via [GitHub security advisories](https://github.com/goldenwo/universal-memory/security/advisories/new) — please do not open a public issue.
- License: MIT — see [LICENSE](LICENSE).
