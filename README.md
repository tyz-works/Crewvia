# Crewvia

**Crewvia** is a portable, task-driven multi-agent system built on top of Claude Code CLI.
Agents are dynamically assigned names, collaborate on kanban-style task cards, and integrate
with [Taskvia](https://taskvia.vercel.app) for approval flows and knowledge logging.
No mux required — it works standalone or with any terminal multiplexer (tmux, herdr, Rex or herdr-core).

---

## Table of Contents

1. [Overview](#overview)
2. [Prerequisites](#prerequisites)
3. [Setup](#setup)
4. [Starting Agents](#starting-agents)
5. [Taskvia Integration](#taskvia-integration)
6. [Customizing worker-names.yaml](#customizing-worker-namesyaml)
7. [Autonomous Improvement System](#autonomous-improvement-system)
8. [Architecture](#architecture)
9. [Directory Structure](#directory-structure)

---

## Overview

Crewvia follows a two-role model:

| Role | Description |
|------|-------------|
| **Director** | Decomposes tasks, creates cards, assigns Workers, manages kanban column transitions (Backlog → In Progress → Done) |
| **Worker** | Executes assigned cards, requests approval for risky tool calls via PreToolUse hooks, posts knowledge logs to Taskvia |

Key design principles:

- **Task-first** — Agents are card executors; the task card is the unit of work
- **Name continuity** — Workers with the same skill set inherit the same name across sessions (e.g., all `[ops, bash]` Workers are called "Kai"), enabling knowledge accumulation
- **Taskvia-optional** — The system runs in standalone mode when `TASKVIA_TOKEN` is not set
- **mux-optional** — tmux/herdr/Rex/herdr-core is supported but not required; any terminal works

---

## Prerequisites

Make sure the following are installed before setting up Crewvia:

| Tool | Purpose | Install |
|------|---------|---------|
| **Claude Code CLI** | Runs the AI agents | [docs.anthropic.com](https://docs.anthropic.com/en/docs/claude-code) |
| **Python 3.12+** | Runs `scripts/*.py` (queue/registry I/O, dispatcher, watchdog, tests) | See below |
| **git 2.36+** | `scripts/git-helpers.sh` uses `git worktree list --porcelain -z`, a 2.36+ flag | See below |
| **jq** | JSON parsing in hooks/scripts | `brew install jq` / `apt install jq` |
| **curl** | HTTP requests to Taskvia API | Usually pre-installed |

**Ubuntu 22.04** ships Python 3.10 and git 2.34 by default, both below the minimums above. Add the
upstream PPAs before installing:

```bash
# Python 3.12 (deadsnakes)
sudo add-apt-repository ppa:deadsnakes/ppa
sudo apt update
sudo apt install python3.12 python3.12-venv python3.12-dev
python3.12 -m ensurepip --upgrade
# dist-packages for the system python3 (3.10) can shadow 3.12's site-packages and make
# `pip install` falsely report "already satisfied" — use --ignore-installed --user:
python3.12 -m pip install --user --ignore-installed pyyaml pytest

# git (git-core PPA)
sudo add-apt-repository ppa:git-core/ppa
sudo apt update
sudo apt install git
```

This does **not** touch `/usr/bin/python3` (stays on the OS-default 3.10 that `apt` depends on) —
crewvia resolves `python3` to 3.12 only inside its own process tree via a PATH shim
(`scripts/bin/python3`). See `knowledge/python312-runtime-migration.md` for the full story
(what broke running crewvia on a pre-3.12/pre-2.36 host, and how to revert).

Optional but recommended (one of the following for parallel agent execution):

- **tmux** — for running multiple agents in split panes
- **herdr** — agent-oriented terminal multiplexer (alternative to tmux)
  - Install: `curl -fsSL https://herdr.dev/install.sh | sh` / `brew install herdr` / `mise use herdr`
- **Rex** — [Rex](https://www.superlogical.com/rex/docs/) terminal workspace (alternative to tmux / herdr). Needs the `rex` CLI on `PATH`; only `rex` with API revision 9 is accepted (`rex version` prints `api: revision 9 (supports 0 to 9)`; verified with `0.0.1793390926-g3b2dce`). See [Running with Rex](#running-with-rex-alternative-to-tmux--herdr)
- **herdr-core (`hc`)** — [herdr-core](https://herdr.dev) terminal manager, a newer/lighter alternative to tmux / herdr / Rex. Needs the `hc` CLI on `PATH`; only protocol generation `1` is accepted (verified with `hc 0.1.18`). See [Running with hc](#running-with-hc-herdr-core-alternative-to-tmux--herdr--rex)

Optional, only if you use the `codex-review` skill (automated PR review via Codex CLI, see
[Skills reference](#skills-reference)):

- **codex** — OpenAI Codex CLI, invoked by `scripts/kai-review.sh` as
  `codex exec --output-schema ...` (diff piped via stdin; see `knowledge/codex-reviewer.md`).
  In the crewvia context, `codex` resolves through a PATH shim (`scripts/bin/codex`, same
  mechanism as `scripts/bin/python3` above) that requires **nvm** (`$NVM_DIR`, default
  `~/.nvm`) with `codex` installed into the Node version `nvm alias default` points at — a
  login shell's own `~/.bashrc`-sourced nvm init never reaches daemon-spawned processes.
  Without a working nvm + codex, `codex-review` tasks fail with `CODEX FAILURE: exit=127`
  and fall back to `needs-director` (not `codex command not found` — `scripts/bin` being on
  `PATH` makes that check always succeed in this context). See `knowledge/codex-reviewer.md`
  for setup and usage.

---

## Setup

### 1. Clone the repository

```bash
git clone https://github.com/tyz-works/crewvia.git
cd crewvia
```

### 2. Set environment variables

Crewvia uses the following environment variables. Add them to your shell profile
(e.g., `~/.zshrc`, `~/.bashrc`) or set them per-session:

| Variable | Required | Description |
|----------|----------|-------------|
| `CREWVIA_TASKVIA` | Optional | Taskvia mode: `enabled`, `disabled`, or `ask` (default). Overrides config and flags |
| `TASKVIA_URL` | Optional | Taskvia WebUI URL (default: `https://taskvia.vercel.app`) |
| `TASKVIA_TOKEN` | Optional | Taskvia API authentication token. Required when `CREWVIA_TASKVIA=enabled` |
| `AGENT_NAME` | Set by `start.sh` | Name assigned to this agent instance |
| `TASK_TITLE` | Set at runtime | Human-readable title of the current task card |
| `TASK_ID` | Set at runtime | Card ID of the current task (e.g., `card-042`) |
| `CREWVIA_PROJECT` | Optional | Project identifier sent to Taskvia for multi-project filtering (default: `crewvia`) |
| `CREWVIA_APPROVAL_CHANNEL` | Optional | Approval notification channel: `taskvia` (default) / `ntfy` / `both` |
| `NTFY_URL` | Required for ntfy | ntfy server base URL (e.g., `https://ntfy.elni.net`) |
| `NTFY_TOPIC` | Required for ntfy | ntfy topic name. Use `taskvia-approval-` prefix for ACL compatibility |
| `NTFY_USER` | Required for ntfy | ntfy Basic auth username (required if server uses `auth-default-access: deny-all`) |
| `NTFY_PASS` | Required for ntfy | ntfy Basic auth password |
| `APPROVAL_TOKEN_TTL_SECONDS` | Optional | One-time token TTL in seconds (default: `900`) |
| `CREWVIA_VERIFICATION_UI` | Optional | Set in **Taskvia's** Vercel env (not crewvia). `disabled` hides all verification UI and redirects `/verification-queue` to `/` |
| `CREWVIA_MUX` | Optional | Mux backend override: `tmux`, `herdr`, `rex` or `hc`. Overrides `mode:` in `config/crewvia.yaml` |
| `CREWVIA_REX_SESSION` | Optional | Rex session name used by the Rex backend (default: `crewvia`) |
| `CREWVIA_MUX_RECORD_SWEEP` | Optional | Set `0` to stop the cleanup of stale mux spawn records (`registry/mux/*.json`, left behind when a pane vanished without going through `kill`). Enabled by default; only the cleanup stops, nothing else. See `knowledge/daemon-authority.md` §7-14 |
| `CREWVIA_WORKER_PERMISSION_MODE` | Optional | `claude --permission-mode` value for Worker sessions (default: `auto`). Set empty to fall back to the CLI's own default/manual mode |
| `CREWVIA_DIRECTOR_PERMISSION_MODE` | Optional | `claude --permission-mode` value for the Director session (default: unset — CLI's own default/manual mode, since the Director bypasses the Taskvia approval hook entirely and relies on this as its only gate) |

Example `.env`-style configuration:

```bash
export TASKVIA_URL="https://taskvia.vercel.app"
export TASKVIA_TOKEN="tvk_xxxxxxxxxxxxxxxxxxxx"

# ntfy push notifications (optional — set CREWVIA_APPROVAL_CHANNEL=ntfy or both)
export CREWVIA_APPROVAL_CHANNEL="both"
export NTFY_URL="https://ntfy.elni.net"
export NTFY_TOPIC="taskvia-approval-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
export NTFY_USER="taskvia"
export NTFY_PASS="your-ntfy-password"
```

> **Standalone mode**: Run with `./crewvia --no-taskvia` or set `CREWVIA_TASKVIA=disabled` to skip
> all approval gates and log posting. No token needed. Suitable for local development and CI.
>
> If `TASKVIA_TOKEN` is not set and mode is `enabled`, Crewvia falls back to standalone automatically.

### 2b. Machine-local config (optional): `config/crewvia.local.yaml`

Values that differ per machine (the mux backend `mode:`, Telegram / IRC credential references, models, …) go in
`config/crewvia.local.yaml`, which is **git-ignored** and layered over the shared `config/crewvia.yaml`. This keeps
`git status` clean and stops one machine's setting from reaching another through a pull.

```bash
cp config/crewvia.local.yaml.example config/crewvia.local.yaml   # then keep only this machine's values
python3 scripts/lib_config.py dump --json                        # show the effective (merged) config
python3 scripts/lib_config.py get mode                           # one key
```

- Merge rule: dicts merge deeply, lists and scalars are replaced, `key: null` removes the shared value. No local file = shared values only.
- Only the top-level keys in `lib_config.ALLOWED_KEYS` may appear; an unknown key, a type mismatch, or a file that cannot be read makes
  the config **unreadable** — crewvia refuses to start (and the daemons stand down) rather than silently falling back to the shared value.
- The local file is always read from the **main checkout** (so Worker worktrees see the same values). Environment variables
  (`CREWVIA_MUX`, …) still win over both files.
- **After changing the local file, restart the dispatcher by hand**: `python3 scripts/lib_daemon_watch.py restart dispatcher`
  (values read once at start-up — credentials, `mux.state_grace_seconds` — are not re-read otherwise).
- Never put secret values in it; use `op://` references or a 0600 file outside the repository.

**Migrating (one-time).** Move this machine's hand-edited differences from `config/crewvia.yaml` into the local file, then discard them
(`git checkout config/crewvia.yaml`). `registry/workers.yaml` is no longer tracked: on a machine that already has it, **stop crewvia
(no Workers running) and** back it up, `git checkout registry/workers.yaml`, `git fetch origin main && git merge --ff-only origin/main` (what `sync-main-checkout.sh` runs), then copy it back — do not use
`sync-main-checkout.sh` for that pull. Also back it up **before** checking out a commit/branch from before the untracking, reverting this change, or `git reset --hard` to before it — git replaces an ignored file silently and then deletes it when you come back. Details: `knowledge/machine-local-config.md` §7.

### 3. Grant execute permissions

```bash
chmod +x hooks/*.sh scripts/*.sh
```

### 4. Register hooks in Claude Code settings

Crewvia relies on Claude Code's hook system for approval gating and knowledge logging.
Add the following to `~/.claude/settings.json`:

```json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "",
        "hooks": [
          {
            "type": "command",
            "command": "/path/to/crewvia/hooks/pre-tool-use.sh"
          }
        ]
      }
    ],
    "PostToolUse": [
      {
        "matcher": "",
        "hooks": [
          {
            "type": "command",
            "command": "/path/to/crewvia/hooks/post-tool-use.sh"
          }
        ]
      }
    ]
  }
}
```

Replace `/path/to/crewvia` with the absolute path to your Crewvia installation.

> **Note**: Claude Code merges hook configurations, so existing hooks are preserved.
> You can verify the active hooks with `claude config list`.

### 5. Install Crewvia skills

Crewvia ships built-in skills in the `skills/` directory. Install them as symlinks so
Claude Code can load them, and so `git pull` always keeps them up to date:

```bash
# From the crewvia repo root
ln -sf "$(pwd)/skills/crewvia-qa" ~/.claude/skills/crewvia-qa
```

> **Existing installation**: if `~/.claude/skills/crewvia-qa` already exists as a
> regular directory (pre-skill-migration), back it up first:
> ```bash
> mv ~/.claude/skills/crewvia-qa ~/.claude/skills/crewvia-qa.bak
> ln -sf "$(pwd)/skills/crewvia-qa" ~/.claude/skills/crewvia-qa
> ```

---

## Starting Agents

The recommended way to launch agents is via the `./crewvia` launcher script,
which handles Taskvia mode selection, token loading, and agent startup in one step.

### Quick start

```bash
# Start Director (prompts for Taskvia mode if config/crewvia.yaml has taskvia: ask)
./crewvia

# Start Director with Taskvia approval flow enabled
./crewvia --taskvia

# Start Director in standalone mode (no Taskvia, no token needed)
./crewvia --no-taskvia

# Start a Worker
./crewvia worker docs research
./crewvia --no-taskvia worker code python
```

> **Taskvia mode priority**: `CREWVIA_TASKVIA` env var > `--taskvia/--no-taskvia` flag > `config/crewvia.yaml taskvia:` key > interactive prompt (`ask`)

Alternatively, use `scripts/start.sh` directly — the script sets `AGENT_NAME`
based on the role and skill set, then starts Claude Code.

### Start as Director

```bash
./scripts/start.sh director
```

The Director reads `agents/director.md` as its system prompt and begins
managing the kanban board. Only one Director should run per project.

### Start as Worker

```bash
./scripts/start.sh worker <skill1> <skill2> ...
```

Examples:

```bash
# Worker specializing in ops and bash scripting
./scripts/start.sh worker ops bash

# Worker specializing in Python development
./scripts/start.sh worker code python

# Worker for documentation and research
./scripts/start.sh worker docs research
```

The skill set is hashed to a consistent name from `config/worker-names.yaml`,
so the same skills always produce the same name (e.g., `ops bash` → "Kai").

#### Automatic model selection by skill

Crewvia automatically picks the optimal Claude model for each Worker based on its skills.
The mapping is defined in `config/crewvia.yaml` under `model_per_skill`:

| Skill | Default model | Rationale |
|---|---|---|
| `planning`, `plan_review`, `review`, `research`, `design` | `opus` | Deep reasoning reduces errors |
| `docs`, `qa`, `verify` | `sonnet` | Haiku ignores `--permission-mode auto` and stalls on approval dialogs |
| `code`, `bash`, `python`, `typescript`, `database`, `cloud`, `ops` | `sonnet` | worker_model fallback (not in model_per_skill) |

When multiple skills are specified, the strongest model wins (`opus > sonnet > haiku`).

To override the model for a specific Worker launch, set `CREWVIA_WORKER_MODEL`:

```bash
# Force Opus for a docs Worker
CREWVIA_WORKER_MODEL=opus ./scripts/start.sh worker docs
```

To permanently change the mapping, edit `model_per_skill` in `config/crewvia.yaml`.

### Running with tmux (optional)

When `./crewvia` starts in tmux mode, it automatically attaches you to the Director
window after launching. No manual `tmux attach` needed:

- **Outside tmux**: `exec tmux attach-session` opens the Director window in your terminal.
- **Inside tmux** (e.g. nested session): `tmux switch-client` switches to the `crewvia` session.

To manually set up a session instead:

```bash
# Create a session with Director + 3 Workers
tmux new-session -s crewvia -n director
tmux send-keys "cd /path/to/crewvia && ./scripts/start.sh director" Enter

tmux new-window -t crewvia -n workers
tmux split-window -h
tmux split-window -v
tmux select-pane -t crewvia:workers.1
tmux send-keys "cd /path/to/crewvia && ./scripts/start.sh worker ops bash" Enter
tmux select-pane -t crewvia:workers.2
tmux send-keys "cd /path/to/crewvia && ./scripts/start.sh worker code python" Enter
tmux select-pane -t crewvia:workers.3
tmux send-keys "cd /path/to/crewvia && ./scripts/start.sh worker docs research" Enter
```

### Running with herdr (alternative to tmux)

[herdr](https://herdr.dev) is an agent-oriented terminal multiplexer and an alternative
parallel execution backend. Set `mode: herdr` in `config/crewvia.local.yaml` (machine-local; or use
`CREWVIA_MUX=herdr`) to select it, then launch with `./crewvia` from a plain terminal:

```bash
# Launch from a plain terminal (outside any existing herdr session).
# ./crewvia starts the herdr server if it is not running, then auto-attaches.
./crewvia
```

Workers are launched automatically into herdr tabs — no manual tab management needed.
If you run `./crewvia` from **inside** an existing herdr pane, the tab focus is updated
but automatic attach is skipped (nested `herdr` attach is not supported).

For a per-session override without editing the config:

```bash
CREWVIA_MUX=herdr ./crewvia
```

### Running with Rex (alternative to tmux / herdr)

[Rex](https://www.superlogical.com/rex/docs/) can be the parallel execution backend too.
Install the `rex` CLI (`which rex`; `rex version` must say `api: revision 9`), then select it with
`mode: rex` in `config/crewvia.local.yaml` (machine-local) or per launch:

```bash
CREWVIA_MUX=rex ./crewvia
```

- `./crewvia` checks the server with `scripts/lib_mux.py ensure-server`. If a server already
  answers on the default socket (probably your Rex app's), it is **used as is**; crewvia never
  starts or stops the default-socket server on its own. If none runs, crewvia starts one with a
  cleaned environment. To use another socket, set `rex: {endpoint: unix:///abs/path.sock}` in
  `config/crewvia.yaml` (absolute `unix://` path, at most 108 bytes).
- Director and Workers appear as windows (`<Name>-director`, `<Name>-worker`, `dispatcher`,
  `watchdog`) in the Rex session `crewvia` (`CREWVIA_REX_SESSION` to rename).
- **The `rex` CLI has no terminal client to attach to.** To watch the windows you need the Rex
  app connected to the same server. Terminal-only: `rex ls`, `rex block ls -s crewvia`,
  `rex capture -b <block_id>`. How the session looks in the app is **not yet verified**.
- A `rex` with another API revision, or an unreadable server, makes `./crewvia` fail; it does not
  fall back to tmux/herdr.
- `herdr-task-graph` is herdr-only and does not run under Rex (`tasks.json` is still generated).
- **Switching backends on a machine in use: stop crewvia first** (`scripts/crewvia-stop.sh`).
  The spawn records in `registry/mux/` are one per name, so herdr and Rex must not run at the
  same time. `crewvia-stop.sh --full` does not stop a Rex server (`rex server stop` does, and also
  stops your app's other sessions).
- An already running server's environment is not cleaned (crewvia cannot read it), so variables
  from an agent session can leak into every pane; `ensure-server` warns about it. For a clean
  environment: `rex server stop`, then `./crewvia`.
- After a Rex server restart, restored windows are shells whose previous generation crewvia
  refuses to kill normally. Recover with `python3 scripts/lib_daemon_watch.py restart <name> --force`
  (details: `knowledge/rex-mux-backend.md` §14).
- To go back: set `mode:` back to `tmux`/`herdr` (or unset `CREWVIA_MUX`) after stopping crewvia.
  `CREWVIA_REX_SOCK` is test-only; if set in production, Rex is treated as unavailable.

### Running with hc (herdr-core, alternative to tmux / herdr / Rex)

[herdr-core](https://herdr.dev) (`hc`) is a newer, lighter terminal manager that can also be the
parallel execution backend. Install the `hc` CLI, then select it with `mode: hc` in
`config/crewvia.local.yaml` (machine-local; the committed default in `config/crewvia.yaml` is `mode: tmux`) or per launch:

```bash
CREWVIA_MUX=hc ./crewvia
```

- `./crewvia` starts the `hc` server if it is not already running (`hc server start` is
  idempotent — a running server is left untouched); the default socket is used as is.
- Only `hc`'s JSON-RPC protocol generation `1` is accepted (checked via `hc connect`'s `hello`
  method); any other generation, or an unreadable server, makes `./crewvia` fail — it does not
  fall back to tmux/herdr/Rex.
- Director and Workers appear as terminals (`<name>-director`, `<name>-worker`, `dispatcher`,
  `watchdog`, lower-cased — `hc`'s own naming rules do not accept the upper-case names crewvia
  uses internally; the original spelling is kept in each terminal's `crewvia_name` label).
- `hc` ships a real terminal client: `hc attach <name>` (needs a real tty — it cannot be driven
  from a script or a cron job). `hc ls --all`, `hc get <name>` and `hc read <name> --lines N`
  work non-interactively.
- `hc` keeps a finished terminal around until `hc rm` removes it — crewvia's own `kill()` ends
  the running program but does not `hc rm` the terminal, so `hc ls --all` may show old, finished
  crewvia terminals; this is expected and harmless (`hc rm <address>` cleans them up by hand if
  you want to).
- `herdr-task-graph` is herdr-only and does not run under hc (`tasks.json` is still generated).
- **Switching backends on a machine in use: stop crewvia first** (`scripts/crewvia-stop.sh`).
  The spawn records in `registry/mux/` are one per name, so only one mux backend should be
  driving a given checkout at a time.
- To go back: set `mode:` back to `tmux`/`herdr`/`rex` (or unset `CREWVIA_MUX`) after stopping
  crewvia.

### Task graph view with herdr-task-graph (optional)

[herdr-task-graph](https://github.com/tyz-works/herdr-task-graph) is a herdr plugin that
draws the task dependency DAG, which tasks are running, and which are ready to run in
parallel. Every time `plan.sh` changes the queue, Crewvia rewrites
`registry/task-graph/tasks.json` (all active missions, ids qualified as `<mission>:<tNNN>`);
the plugin only reads that file. **Use plugin 0.3.0 or later** (0.2.0 fixed `[offline]` and
made it reload by itself; 0.3.0 fixed overlapping boxes and shows the task label and mission).
Older versions still work, with the limits described under
[Limitations](#limitations) and how to move off them under
[Upgrading the plugin](#upgrading-the-plugin).

Crewvia also writes a top-level `groups` array (one `{"id": "<mission slug>", "title":
"<short name>"}` per mission that has at least one task, ordered like
`queue/state.yaml`'s `active_missions`). **Plugin 0.4.0 or later** uses it to split the view
into one page per mission that you switch between; 0.3.0 and earlier simply ignore the
unknown field, so `groups` does not raise the minimum plugin version above 0.3.0 — it only
matters once you upgrade to use per-mission pages.

**Nothing here is required.** Crewvia works exactly the same without the plugin, without
herdr, and in tmux mode: generating the file never calls herdr, and if generation itself
fails, `plan.sh` logs one line to stderr and keeps its own exit code. Set
`CREWVIA_TASK_GRAPH=0` to turn generation off completely (nothing is written, nothing is
logged).

#### board.html (works without the plugin, e.g. under Rex)

Next to `tasks.json`, `plan.sh` also writes a self-contained `registry/task-graph/board.html`
(no external CSS/JS/fonts; same `CREWVIA_TASK_GRAPH=0` switch, same atomic write). The top
lists what is **stuck** (needs_director with its reason, failed, held by a failed dependency,
blocked, unreadable cards, in_progress for 60+ minutes) or says nothing is stuck; below it is
the per-mission dependency graph with workers and elapsed time. It reloads itself every few
seconds. Rebuild it by hand with `plan.sh board` and open it in the terminal browser:

```bash
terminal-browser   # then open file:///<crewvia checkout>/registry/task-graph/board.html
```

#### Setup (once)

Run this from the **main checkout** of Crewvia, not from a worker worktree — the symlink
must point at the file that Director and Workers actually update.

```bash
# 1. The plugin (or `herdr plugin link <path-to-a-local-clone>` for development)
herdr plugin install tyz-works/herdr-task-graph
#    then check the reported version is 0.3.0 or later (see "Upgrading the plugin" if not)

# 2. Generate the file once so the link has something to point at
./scripts/plan.sh task-graph

# 3. Point the plugin's config dir at Crewvia's file
CONFIG_DIR="$(herdr plugin config-dir io.github.tyz-works.task-graph)"
mkdir -p "$CONFIG_DIR"
ln -sfn "$PWD/registry/task-graph/tasks.json" "$CONFIG_DIR/tasks.json"
```

Crewvia owns the file; the symlink is the only thing in the plugin's config dir, so there is
never a second copy to keep in sync. Generation replaces the file atomically, and the link
follows it.

Do **not** use `HERDR_TASKS_FILE`. It is read by the plugin, but plugin panes inherit the
environment of the running herdr *server*, not of the shell that invokes the action, so an
`export` in your shell never reaches the pane (verified against herdr 0.9.0). It only works if
it was set when the herdr server started, and restarting the server closes every tab.

#### Opening it

Open it when you want to look; `./crewvia` does not open it for you (it is an optional
extra, and Crewvia must not depend on herdr for it):

```bash
herdr plugin action invoke open-task-graph --plugin io.github.tyz-works.task-graph
```

Each invocation opens a new tab, so close the old one when you are done.

#### Reading the view

| Plugin state | Crewvia status |
|---|---|
| `READY` / `WAIT` | `pending` — `READY` when the dependencies are met by the same rule `plan.sh pull` uses, otherwise `WAIT`. A `failed` dependency does **not** count as met: the task waits (`[保留: <id> が failed]`) until a Director runs `plan.sh release-dep` (see [Failed dependencies hold their dependents](#failed-dependencies-hold-their-dependents)) |
| `RUN` | `in_progress`, `verifying` |
| `DONE` | `done`, `verified`, `skipped` (`[skip]`) |
| `FAIL` | `failed`, `verification_failed` (`[検証NG]`), `cancelled` (`[中止]`), unreadable task file (`[破損]`) |
| `BLOCK` | `blocked` (`[停止]`); waiting for a human: `needs_director`, `needs_human_review`, `ready_for_verification` (all `[要判断]`); unknown status (`[status不明]`) |

`WAIT` means "waiting for a dependency", `BLOCK [要判断]` means "waiting for a person".
Other markers in a title: `[依存不明: id]` (depends on a task that does not exist),
`[循環依存: id]` (a dependency cycle was cut there so the rest of the graph still renders),
`[id重複: id]`, and a single `[表示する task なし]` node when there are no tasks at all.

#### Limitations

Measured in an isolated herdr 0.9.0 with Crewvia `f9353fa` and plugin `d2b8195` (0.3.0),
three missions / 62 tasks and two agent panes. Details and the raw numbers:
`knowledge/task-graph.md`.

**With plugin 0.3.0 or later**

- **The header reads `[live]`, not `[connected]`.** That is the plugin's word for "connected to
  the herdr socket, not `[offline]`". It stays `[live]` while Workers are running, and the
  boxes show the agent's state (`claude · idle`).
- **It reloads by itself.** The plugin watches `tasks.json` (mtime, inode, size; the symlink is
  followed). After `plan.sh update`, the footer counts changed in **0.4 to 0.6 seconds**
  (four runs: 0.58 / 0.36 / 0.35 / 0.36 s, including the ~0.15 s `plan.sh` itself) without
  pressing `r`. `r` still reloads on demand.
- **Boxes do not overlap and every task is reachable.** A level wider than the pane wraps into
  rows, and the graph scrolls (`↑ N more` / `↓ N more`). At widths 80, 120 and 200, `j` pressed
  62 times visits all 62 tasks with the selection always on screen. A box shows
  `[STATE] tNNN · <mission tail>`, the title, then the agent. At width 200 an AGENTS panel takes
  the right side, so boxes are narrower and the title is shorter (cosmetic).
- **Enter on a task with a Worker focuses that Worker's pane** (see "Worker ↔ task pane link"
  below; checked by comparing `focused_pane_id` before and after).
- **An unreadable file is an error, not the sample.** If `tasks.json` exists in the plugin's
  config dir (a dangling symlink counts) but cannot be read, the bottom line shows
  `ERROR: cannot read …/tasks.json` and the last good graph stays on screen; it recovers on its
  own once the file is back (2 s in the test).
- **The agent name shown is `claude`, not the Worker's name** (`Arjun-worker`): the plugin does
  not read the pane label. Enter still lands on the right pane. Showing the name needs a change
  in the plugin.
- **The title check still matters.** If the config dir has **no** `tasks.json` entry at all, the
  plugin has nothing configured and shows its bundled example graph without any error. So if the
  title is neither `crewvia / <slug>` (exactly one active mission) nor `crewvia / N missions`
  (zero, or two or more), you are looking at that example: re-run `./scripts/plan.sh task-graph`
  and check the link.
- **`open-task-graph` opens a new tab on every invocation** (its manifest says "Open or focus",
  but it does not avoid duplicates). Close the old tab; automating the invocation would pile up
  tabs. Not addressed yet.

**With plugin 0.1.1 (what you get if you have not upgraded)**

- **It does not reload by itself.** Press `r` to re-read the file. Crewvia updates the file
  immediately, but the tab keeps showing what it read last (measured: file updated, tab
  unchanged after 4 s, `r` brought it up to date).
- **With herdr 0.9.0, it shows `[offline]` as soon as one agent exists.** Once a Worker is
  running, the header reads `TASK DAG [offline]` and the bottom line
  `ERROR: [Errno 32] Broken pipe`, and there is no live agent state. Cause: the plugin sent
  `events.subscribe` on the same connection after `session.snapshot`, but the server closes a
  connection after one request unless the first request is `events.subscribe`. Fixed in
  plugin 0.2.0 (separate connections).
- **Boxes overlap** when a level has many tasks (a box is cut like `[DO|`), and rows that do
  not fit are dropped. Fixed in plugin 0.3.0.
- **A missing or unreadable file silently shows the bundled example.** Fixed in plugin 0.2.0
  for a configured-but-unreadable file (see the title check above).
- Task states you see are Crewvia's in every version: Crewvia writes an explicit `status` for
  every task, and the plugin prefers it to anything it derives from an agent, so `[offline]`
  only costs you the agent name and state inside a box.

**Regardless of the plugin version**

- **Worker ↔ task pane link.** The generated `pane_match` (`<Name>-worker`) never matches in
  herdr 0.9.0: the plugin sees the agent's `pane_id`, not the pane label that carries
  `<Name>-worker`. So for a task with a Worker on it, Crewvia also writes that Worker's `pane_id`,
  taken from its spawn record (`registry/mux/<Name>-worker.json`), which the plugin does match.
  This only reads the record and `/proc`; it never contacts herdr. The `pane_id` is left out
  (and only `pane_match` remains) when the record is missing, unreadable, not from herdr, or
  names a herdr server that is no longer running. Each node also carries a short `label`
  (`tNNN`) and a `group` (the mission slug, which tells apart the same `tNNN` of different
  missions); plugins that do not know them ignore them, and 0.3.0 shows them. Details:
  `knowledge/task-graph.md` §4-4.
- Only active missions are drawn, so `plan.sh archive` a finished mission to clear it from the
  view.

#### Upgrading the plugin

Do this only when you decide to change the plugin the running herdr uses; it changes your
herdr, so it is not something a Worker does. The commands below were rehearsed end to end in an
isolated herdr (there, `herdr` was pointed at the isolated server; you run it as is).

The plugin you are replacing is a `link` to a local clone. Note its path first — it is your way
back — and if it is under `/tmp`, copy it somewhere that survives a reboot before you switch:

```bash
ID=io.github.tyz-works.task-graph
herdr plugin list          # note the current [local:<path>] — this is the rollback target
```

```bash
# 0. Make sure the new clone is at the commit you intend (0.3.0 or later)
NEW=~/workspace/herdr-task-graph
git -C "$NEW" fetch origin && git -C "$NEW" rev-parse HEAD origin/main

# 1. Close the open Task Graph tab: an already-open pane keeps running the old code
PANE=$(herdr api snapshot | python3 -c 'import sys,json; s=json.load(sys.stdin)["result"]["snapshot"]; print([p["pane_id"] for p in s["panes"] if p.get("label")=="Task Graph"][0])')
herdr plugin pane close "$PANE"      # skip if no Task Graph tab is open

# 2. Swap the link
herdr plugin unlink $ID
herdr plugin link "$NEW"             # the reply shows the new version, e.g. 0.3.0

# 3. Open it again (each call opens a new tab)
herdr plugin action invoke open-task-graph --plugin $ID
```

Check: `herdr plugin list` shows `[local:<NEW>]` and the link reply said the new version. The
tab title is `crewvia / <slug>` (or `crewvia / N missions`), the header reads `[live]`, there is
no `ERROR:` line, and the bottom line shows the `j/k … Enter … r … q` keys. You do **not** have
to recreate the config-dir symlink: `unlink` / `link` leave `tasks.json` there (checked with
`ls -l`), so the swap cannot make the plugin lose Crewvia's file. It takes a few seconds.

**Rolling back** (rehearsed too): link the old clone again.

```bash
PANE=$(herdr api snapshot | python3 -c 'import sys,json; s=json.load(sys.stdin)["result"]["snapshot"]; print([p["pane_id"] for p in s["panes"] if p.get("label")=="Task Graph"][0])')
herdr plugin pane close "$PANE"
herdr plugin unlink $ID
herdr plugin link <the path you noted from `herdr plugin list`>   # e.g. the 0.1.1 clone
herdr plugin action invoke open-task-graph --plugin $ID
```

The link reply shows the old version and the tab goes back to how the old version looked
(0.1.1: `[offline]`, `Broken pipe`, overlapping boxes, with Workers running). If the old clone
lived under `/tmp` and was deleted by a reboot, the link fails — which is why you copy it first.

Operational notes and troubleshooting: `knowledge/task-graph.md`.

---

## Taskvia Integration

[Taskvia](https://taskvia.vercel.app) is a lightweight kanban WebUI that serves as the
approval gateway and knowledge log for Crewvia agents.

### Getting your TASKVIA_TOKEN

1. Visit [taskvia.vercel.app](https://taskvia.vercel.app)
2. Sign in with your account
3. Navigate to **Settings → API Tokens**
4. Click **Generate new token**
5. Copy the token and set `TASKVIA_TOKEN` in your environment

### Getting your TASKVIA_URL

For the hosted service, use the default:
```
https://taskvia.vercel.app
```

For a self-hosted instance, set `TASKVIA_URL` to your deployment URL.

### Approval flow (PreToolUse hook)

When a Worker is about to execute a tool call, `hooks/pre-tool-use.sh` sends an
approval request to Taskvia. The card moves to **Awaiting Approval** on the kanban board.
You approve or deny from the WebUI (or Slack/Discord integration if configured).

```
Worker wants to run tool
        ↓
POST /api/request  →  card appears in "Awaiting Approval"
        ↓
poll /api/status/:id every 1s (up to 600s)
        ↓
approved → exit 0 (tool executes)
denied   → exit 1 (tool blocked, Claude Code shows error)
timeout  → exit 1 (blocked after 10 minutes)
```

### Knowledge logging (PostToolUse hook)

After tool execution, Workers post discoveries to `POST /api/log`. Log types:

| Type | Description | Retention |
|------|-------------|-----------|
| `knowledge` | Discoveries, patterns, caveats | Pushed to Obsidian |
| `improvement` | Improvement proposals | Pushed to Obsidian |
| `work` | Routine work logs | Temporary, discarded |

### Mobile push notifications via ntfy (optional)

Crewvia can send approval requests as push notifications to your iPhone via a
[self-hosted ntfy server](https://ntfy.sh). This enables one-tap approve/deny without
opening the Taskvia WebUI.

**How it works** (`CREWVIA_APPROVAL_CHANNEL=ntfy` or `both`):

```
Worker triggers tool call
        ↓
POST /api/request  { notify: true }  →  Taskvia
                                          ├─ Redis: approval card created
                                          ├─ Redis: one-time token (TTL 900s)
                                          └─ ntfy: push notification sent
                                                    ↓
                                          [iPhone ntfy app]
                                          ✓承認 / ✗却下 action button
                                                    ↓
                                          POST /api/approve-token/<token>
                                             or /api/deny-token/<token>
                                                    ↓
                                          Redis: card status → approved/denied
        ↓
poll /api/status/:id every 1s  →  detect approved/denied  →  exit 0/1
```

**Setup**:

1. Set up a self-hosted ntfy server (see [ntfy docs](https://docs.ntfy.sh/))
2. Create a topic with the `taskvia-approval-` prefix (e.g., `taskvia-approval-my32chartoken`)
3. Subscribe to the topic in the ntfy iOS app
4. Set environment variables:

```bash
export CREWVIA_APPROVAL_CHANNEL="ntfy"   # or "both" for ntfy + WebUI
export NTFY_URL="https://ntfy.example.com"
export NTFY_TOPIC="taskvia-approval-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
export NTFY_USER="taskvia"
export NTFY_PASS="your-ntfy-password"
```

5. Set the same `NTFY_*` variables in Taskvia's environment (Vercel dashboard or `.env.local`)

> **Mode comparison**:
>
> | Mode | Approve via | Use case |
> |------|-------------|---------|
> | `taskvia` (default) | Browser WebUI | Desktop-first workflows |
> | `ntfy` | iPhone push notification | Mobile-first, away from desk |
> | `both` | Either WebUI or iPhone | Maximum flexibility |

### Verification push (crewvia QA → Taskvia)

After a Worker completes a task, the QA layer pushes verification results to Taskvia so Admirals can monitor status in the Board UI.

```
plan.sh verify-result <task_id> <verdict> [rework_count]
       ↓
scripts/taskvia-verification-sync.sh
       ↓
POST $TASKVIA_URL/api/verification    (Bearer $TASKVIA_TOKEN)
       ↓
Taskvia Board: verification badge updates within 5 seconds (polling)
```

**Prerequisites**: The approval card (`POST /api/request`) must already exist for the `task_id` before pushing verification data. The Board reads `approval:{id}` to render a card — `POST /api/verification` alone will not make a card appear.

**no-op when**: `TASKVIA_TOKEN` is unset or `CREWVIA_TASKVIA=disabled` — verification push is silently skipped.

**E2E testing**: Use `pnpm dev` (localhost) with a shared Upstash Redis. Vercel Preview URLs may be SSO-protected and block external POSTs (see [Troubleshooting](#troubleshooting)).

### Standalone mode (Taskvia disabled)

Run in standalone mode when you don't need approval gating — useful for local development,
CI pipelines, or when you haven't set up a Taskvia account yet.

**Three ways to enable standalone mode** (listed by priority):

```bash
# 1. Environment variable (highest priority)
CREWVIA_TASKVIA=disabled ./crewvia

# 2. CLI flag
./crewvia --no-taskvia

# 3. Permanent setting in config/crewvia.yaml
#    taskvia: disabled
```

When standalone mode is active:
- PreToolUse hook exits `0` immediately (all tools allowed without approval)
- PostToolUse hook skips log posting to Taskvia
- `TASKVIA_TOKEN` is not required and not read
- `scripts/taskvia-sync.sh` exits silently (no sync)
- `scripts/fetch-requests.sh` and `scripts/process-request.sh` exit with an error
  (these scripts require Taskvia by design)

> **Legacy behavior**: If `TASKVIA_TOKEN` is simply not set (and `CREWVIA_TASKVIA` is
> not `disabled`), Crewvia also falls back to standalone automatically — this preserves
> backwards compatibility for existing setups.

---

## Customizing worker-names.yaml

`config/worker-names.yaml` controls the name pool and optional customizations.

### Default behavior

Without customizations, all names in the pool can become either an Director or Worker.
Names are assigned deterministically based on the skill set hash:

```
skills: [ops, bash]  →  always assigned the same name (e.g., "Kai")
skills: [code, python]  →  always assigned a different name (e.g., "Luca")
```

This ensures **name continuity**: the same "Kai" personality accumulates knowledge
about `ops` and `bash` tasks across multiple sessions.

### Customization examples

Edit `config/worker-names.yaml` to customize name behavior:

```yaml
# Pin a name to a specific role
customizations:
  - name: Kai
    role: director    # This name is always Director, never a Worker

# Fix a name to specific skills
  - name: Luca
    role: worker
    skills: [code, python]   # Luca is always the Python coder

# Disable a name (remove from pool)
  - name: Sora
    disabled: true

# Allow a name for both roles (default behavior, explicit)
  - name: Mira
    role: any
```

### Adding new names

Add entries to the `names` list in `worker-names.yaml`:

```yaml
names:
  - Kai
  - Luca
  - Sora
  - Mira
  - Yuki       # ← new entry
  - Tariq      # ← new entry
```

The pool covers first names from East Asia, South Asia, Middle East, Europe,
the Americas, Africa, and Slavic regions — 50 names by default.

### Skills reference

| Tag | Capability |
|-----|-----------|
| `ops` | Infrastructure, server operations |
| `bash` | Shell scripting, command execution |
| `code` | General-purpose coding |
| `python` | Python development |
| `typescript` | TypeScript / JavaScript |
| `research` | Information gathering, analysis |
| `database` | DB operations, queries |
| `cloud` | Cloud platforms (AWS, OCI, GCP) |
| `docs` | Documentation writing |
| `design` | Writes design documents (`knowledge/*.md`) and opens them as a PR. Same permissions as `docs`; model `opus` |
| `codex-review` | Automated PR review via Codex CLI (Kai-codex). No Worker needed — the Dispatcher spawns `scripts/kai-review.sh` directly when a task with this skill and a `--pr-number` is unblocked (`plan.sh done <id> "<result>" --pr <N>` on the PR-producing task sets it for you). Requires the `codex` CLI (see [Prerequisites](#prerequisites)). See `knowledge/codex-reviewer.md`. A diff over 300KB is refused (fail-closed) and the refusal is recorded, so the Dispatcher does not respawn the review — switch to a manual diff review, or split the PR and `plan.sh update <id> --pr-number <new PR>` |

---

## Autonomous Improvement System

Workers can propose and (within limits) self-execute minor improvements discovered
during task execution. The scope is controlled by `config/autonomous-improvement.yaml`.

### How it works

```
Worker discovers an improvement opportunity
           ↓
Check against autonomous-improvement.yaml
           ↓
allowed?  →  Report to Director as "improvement proposal"
              Director adds card to Backlog (low priority)
              Auto-executes when scheduled
           ↓
requires_approval?  →  POST /api/log with type: "improvement"
                        Logged to Obsidian for human review
                        Executed only when user explicitly requests it
```

### Default allowed improvements (no approval needed)

- `docs` — Documentation and README updates
- `refactor` — Code refactoring with no behavioral change
- `comment` — Adding/improving inline comments and log messages
- `test` — Adding new test cases

### Default requires-approval improvements

- `external` — Changes to external services or APIs
- `config` — Modifications to configuration files
- `delete` — Any deletion of files or directories
- `dependency` — Adding, updating, or removing packages
- `new_file` — Creating new files or directories

### Rate limiting

`max_per_day: 5` caps the number of autonomous improvements per day to prevent
runaway self-modification. Proposals exceeding the limit are escalated to
`requires_approval` automatically.

Set `max_per_day: 0` to disable autonomous improvements entirely.

---

## Architecture

```
┌─────────────────────────────────────────────────────────────────┐
│                         Taskvia WebUI                           │
│     Backlog │ In Progress │ Awaiting Approval │ Done            │
└──────────────────────────┬──────────────────────────────────────┘
                           │ REST API
        ┌──────────────────┼──────────────────────┐
        │                  │                      │
┌───────▼──────┐   ┌───────▼──────┐       ┌───────▼──────┐
│ Director │   │   Worker A   │       │   Worker B   │
│   (1 agent)  │   │  ops, bash   │       │ code, python │
│              │   │   "Kai"      │       │   "Luca"     │
└──────┬───────┘   └──────┬───────┘       └──────┬───────┘
       │ ▲                │ ▲ assign              │ ▲ assign
       │ │notify          │ │ (mux send)          │ │ (mux send)
       │ │                └─┴─────────────────────┘─┘
       │ │                          │
       │ └──────────────────────────┤
       │                   ┌────────▼────────┐
       │                   │   Dispatcher    │
       │                   │  (bg daemon,    │
       └──────────────────►│   5-sec poll)   │
          notify (Worker   └─────────────────┘
          needed / done)
```

### Dispatcher モデル（並列モード）

並列モード (tmux または herdr) では `scripts/dispatcher.sh` が常駐バックグラウンドプロセスとして動作する。
Director が直接 Worker にタスクを送る代わりに、Dispatcher がタスクを割り当てる。

| コンポーネント | 役割 |
|---|---|
| **Director** | ミッション受領・プラン作成・Worker 起動・Dispatcher 通知への応答 |
| **Dispatcher** | 5秒ごとにタスク状況を確認し、idle Worker にタスクを割り当てる |
| **Worker** | Dispatcher からの assign を受け取り、`plan.sh pull` で取得して実行 |

### Dispatcher と Watchdog の責務境界・相互監視

並列モードでは `scripts/dispatcher.sh`（5秒ポーリング）と `scripts/watchdog.py`（30秒ポーリング）
の 2 つの常駐デーモンが動く。責務は明確に分かれている:

| デーモン | 権限 | 判断材料 |
|---|---|---|
| **Dispatcher** | 仕事の割り当ての判定者 | `queue/`（task frontmatter・assignments・mission state） |
| **Watchdog** | Worker を終了させる唯一の実行者。後始末（task を `pending` に戻す・assignment を消す）まで自己完結 | `registry/`（heartbeat・pane の生死） |

両者は互いの存在を知らないまま並んで動いているだけでは、片方が死んでも誰も気付けない。そこで
dispatcher と watchdog は `scripts/lib_daemon_watch.py` を通じて**相互に heartbeat を見張り**、
相手が stale（既定: dispatcher 60秒 / watchdog 240秒）かつプロセスが実際に消えていることを確認できた
場合にだけ respawn し、Director へ事後報告する（判定は常に fail-closed — 確証が無ければ respawn せず
保留する）。しきい値・flap ガード等は `config/crewvia.yaml` の `daemons:` ブロックで調整できる。

相互監視は「相手を見る」仕組みなので、**両方が同時に死ぬ**（herdr 再起動・OOM 等）ケースだけは
互いに救えない。この場合だけ、Director セッションの PostToolUse hook（`hooks/post-tool-use.sh`）が
両デーモンの heartbeat 同時 stale を検知し、Director の次のツール実行の拍子に 1 行警告する（60秒に
1回まで throttle）。判定は安いものから順に行い（`registry/daemons/` の存在確認 → heartbeat の
mtime → role 解決 → throttle）、throttle マーカーは role が director と判明した呼び出しだけが
消費する。Worker のツール呼び出しはマーカーに一切触れないため、Worker が並行して動いていても
Director の通知窓が奪われることはない（t049）。詳細設計は `knowledge/daemon-authority.md` を参照。

### Telegram (optional): ask the user with buttons

When the Director needs a decision it can send a question with buttons to Telegram (`scripts/ask_user.sh`) instead of blocking
on the terminal; the answer is forwarded to the Director's screen by the dispatcher. Nothing happens unless you configure it:
set `telegram.credentials.source` in `config/crewvia.yaml` to `op` (1Password CLI, with `op://` references) or `file` (a `0600`
file outside the repository containing `bot_token=` and `chat_id=`). The bot token is never written to the config, the
command line or the logs, and `CREWVIA_TG_*` environment variables are not read. **Use a bot dedicated to crewvia** — a second
consumer of `getUpdates` on the same bot steals updates. Restart the dispatcher after configuring it. Design:
`knowledge/director-escalation-telegram.md`.

### Communication flow

1. Director decomposes mission → registers tasks with `plan.sh add`
2. Director spawns Workers with required skills via `bash scripts/start.sh worker <skill>`
3. Dispatcher (started automatically) polls every 5 seconds for idle Workers + unblocked tasks
4. Dispatcher assigns tasks to idle Workers via mux backend (`tmux send-keys` or `herdr pane run`)
5. Worker pulls assigned task via `plan.sh pull --task <id> --mission <slug>`, executes it
6. Before risky tool calls, PreToolUse hook requests approval from Taskvia
7. Worker reports completion via `plan.sh done <id> --execution <ex-…>` (the `execution_id` from your own pull JSON, written literally — never re-read from `.crewvia-env` / `plan status`; Bash drops env between calls, so name it on every report — an unnamed report still passes but prints a warning on stderr and will be refused later), then waits for next Dispatcher assign
8. Dispatcher notifies Director when a new Worker skill is needed or all missions are complete
9. Director responds to Dispatcher notifications (spawns Workers / archives mission)

Assignments are checked by machine, not by the Worker's self-check (see `knowledge/assignment-routing.md`):

- `start.sh` records each Worker's `TARGET_DIR` (or `null`) in `registry/workers/<Name>/target_dir.json`.
  The Dispatcher only hands a `target_dir` task to a Worker whose recorded `TARGET_DIR` matches, and never
  hands a crewvia-local task to a Worker started in another repo. When no Worker can take a task, the
  request to the Director carries a ready-to-paste `start.sh` command.
- The Dispatcher does not send a second task to a Worker whose first task was sent but not yet pulled.
- `plan.sh pull --task` refuses (exit 3, writes nothing) a task whose `target_dir` does not match the
  Worker's `TARGET_DIR`, and a Worker that already holds a different task (in progress or assigned).
- `plan.sh done <id> "<result>" --pr <N> --execution <ex-…>` writes `pr_number` onto the `codex-review` / `review` tasks that
  are blocked by `<id>` and un-blocks a `blocked` `codex-review` task. `--pr` is explicit only; the result
  text is never parsed. A drafted plan may mark a task `status: blocked` if it has a `blocked_reason`.
  If a `codex-review` task is waiting on `<id>` for its PR number, `done` without `--pr` is refused (exit 2,
  nothing written); a task that does not produce a PR closes with `--no-pr "<reason>"` (recorded on the card).
  The Dispatcher also tells the Director once about a ready `codex-review` task that has no `pr_number`.

State-based notifications (a task in `needs_director`, a `failed` task with a handoff, a refused
`codex-review`) are sent **once per state**, not repeated on a timer: the Dispatcher keeps a
ledger in `registry/daemons/notified-state.json` and notifies again only when the situation
changes. If a notification never reached you, delete that file and the current states are
re-sent once (see `knowledge/notify-once.md`).

### Failed dependencies hold their dependents

When a task fails (typically a QA task), the tasks that list it in `blocked_by` are **held**,
not started: `plan.sh pull` and the Dispatcher both refuse them, `plan.sh status` shows
`🛑 tNNN … HELD` with the command to release it, and the task graph marks it `[保留: <id> が failed]`.
A Director decides after reading why it failed:

```bash
plan.sh release-dep <task_id> --mission <slug>                  # safe to proceed (e.g. a fix task)
plan.sh update <task_id> --mission <slug> --status skipped      # abandon it
```

`--mission` matters: task IDs are numbered per mission, so without it the command applies to the
default mission's task with the same ID. `cancelled` dependencies still count as met.
See `knowledge/failed-dependency-hold.md`.

`plan.sh fail` also requires evidence: `--head <sha>` (a real commit; or `--no-head "<reason>"`,
which is recorded on the card) and, if a handoff is passed, an absolute path whose content
mentions that head — so a stale handoff from an earlier round cannot be resubmitted
(see `knowledge/fail-evidence.md`).

### `plan.sh` arguments are strict

An unknown option (`--agent` on `done`, a typo) or a surplus positional argument is refused with the
usage and exit 2 (`pull` exits 1 — its exit 2 means "no task available"); nothing is written.
`-h` / `--help` prints the usage for every subcommand and writes nothing to `queue/` or `registry/`.
Everything after `--` is positional (for a title that begins with an option-looking word).

Without `--mission`, `done` / `fail` / `needs-director` / `update` refuse a task id that exists in
several missions and print the command to type for each — unless `CREWVIA_MISSION_SLUG` names a
mission where *you* (`AGENT_NAME`) are the worker of that task and it is `in_progress`. `pull` takes
its skills from `--skills`, then `$SKILLS`, then the registry (and refuses if there are none), and a
registry `role: director` cannot pull. See `knowledge/plan-sh-strict-args.md`.

### Kanban card structure

```json
{
  "card_id": "card-042",
  "column": "backlog",
  "assigned_to": "Kai",
  "priority": "high",
  "task": "Deploy updated API to OCI",
  "skills_required": ["ops", "bash"],
  "tool": "Bash(oci iam ...)",
  "blocked_by": ["card-038"]
}
```

Column transitions:
```
Backlog → In Progress → Awaiting Approval → Done
```

---

## Directory Structure

```
crewvia/
├── config/
│   ├── crewvia.yaml               # Shared settings (committed)
│   ├── crewvia.local.yaml         # This machine's overrides (git-ignored; see crewvia.local.yaml.example)
│   ├── worker-names.yaml          # Name pool and customizations
│   ├── skills.yaml                # Skill tag definitions
│   └── autonomous-improvement.yaml  # Self-improvement scope settings
├── hooks/
│   ├── pre-tool-use.sh            # PreToolUse hook — Taskvia approval gate
│   └── post-tool-use.sh           # PostToolUse hook — knowledge log posting +
│                                   #   Director-only backstop for simultaneous
│                                   #   dispatcher/watchdog death
├── agents/
│   ├── director.md            # Director system prompt
│   └── worker.md                  # Worker system prompt
├── scripts/
│   └── start.sh                   # Agent launcher (sets AGENT_NAME, starts Claude Code)
├── CLAUDE.md                      # System spec and design decisions
└── README.md                      # This file
```

---

## Troubleshooting

### ntfy push notifications not arriving on iPhone

**Step 1 — Verify ntfy server directly**

```bash
curl -u <NTFY_USER>:<NTFY_PASS> \
  -H "Title: test" -d "hello" \
  https://<NTFY_URL>/<NTFY_TOPIC>
# 200 → server is reachable
# 401/403 → check NTFY_USER / NTFY_PASS (server may use auth-default-access: deny-all)
```

> **Note**: Always test with `POST`, not `GET`. `GET` hits the subscribe endpoint and will
> return a streaming response (not 401/200 as a publish test). This distinction matters when
> scripting health checks (lesson from E2E testing).

**Step 2 — Verify Taskvia → ntfy path**

```bash
curl -X POST https://taskvia.vercel.app/api/request \
  -H "Authorization: Bearer <TASKVIA_TOKEN>" \
  -H "Content-Type: application/json" \
  -d '{"tool":"test","agent":"debug","task_title":"test","notify":true}'
# Check: does the iPhone receive a notification within ~5 seconds?
# If not, the NTFY_* vars in Taskvia's environment are likely wrong or empty.
```

**Step 3 — Check Taskvia production environment variables (most common cause)**

> **⚠️ Lesson L1**: Vercel production environment variables are **completely independent** from
> `.env.local`. Even if ntfy works in local development, you must separately add `NTFY_URL`,
> `NTFY_TOPIC`, `NTFY_USER`, and `NTFY_PASS` to Vercel's **Settings > Environment Variables**
> for the **Production** environment.
>
> `vercel env ls` shows that a variable *exists* but cannot confirm its value is non-empty —
> Encrypted variables can be stored with an empty value. Run `vercel env pull` or send a live
> test notification to verify.

### ntfy notification arrives but approve/deny doesn't register

- The one-time token may have expired (`APPROVAL_TOKEN_TTL_SECONDS`, default 900 s)
- Debug via Upstash Redis: `SCAN 0 MATCH approval_token:*` — if the token key is missing, it has expired
- The `request_id` field in `approval_token:<token>` links back to `approval:<id>` for cross-referencing

### Silent failure — no notification and no error

> **⚠️ Lesson L2**: `publishApprovalRequest()` in Taskvia returns silently when `NTFY_URL` or
> `NTFY_TOPIC` is empty (`if (!ntfyUrl || !topic) return;`). No error is logged. To confirm
> whether the function ran:
>
> - Check Upstash Redis for `approval_token:*` keys. If a token exists, the function executed
>   past the early-return guard — the issue is downstream (network, wrong topic, auth).
> - If no token exists, `NTFY_URL` or `NTFY_TOPIC` is empty in the Taskvia environment.
>   Check Vercel dashboard → Settings → Environment Variables.

### Verification badge not appearing on Board (Lesson L6)

The Board renders cards from `approval:index` → `approval:{id}`. The verification badge is overlaid onto an existing card using `task_id`. If you only call `POST /api/verification` without a prior `POST /api/request`, no card will appear on the Board.

**Fix**: Always create the approval card first, then push verification data using the same `task_id`.

### Approval card disappears before verification push (Lesson L7)

`approval:{id}` has a TTL of 600 seconds. If the verification push is delayed more than ~10 minutes after card creation, the card expires and the index becomes an orphan.

**Fix**: Push verification results immediately after the QA run completes. In practice, complete the full `pending → verifying → verified` cycle within one 10-minute window.

### POST to Vercel Preview is blocked (Lesson L4)

Vercel Preview URLs may be protected by Team SSO, blocking external HTTP POSTs from scripts.

**Fix**: Run E2E tests against `pnpm dev` (localhost) using the same Upstash Redis instance. To bypass SSO on Preview, set `VERCEL_AUTOMATION_BYPASS_SECRET` in Vercel project settings.

### `vercel curl` does not support POST (Lesson L5)

`vercel curl` (≤ v50.37.3) ignores `-X POST` and only performs GET requests.

**Fix**: Use standard `curl` with `Authorization: Bearer <TASKVIA_TOKEN>`:

```bash
curl -X POST "$TASKVIA_URL/api/verification" \
  -H "Authorization: Bearer $TASKVIA_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{ "task_id": "...", "verdict": "pass", ... }'
```

### `CREWVIA_VERIFICATION_UI` has no effect (Lesson L8)

This variable is read **server-side** by Taskvia (Server Component / Server Action). It does **not** need the `NEXT_PUBLIC_` prefix. Set it in **Taskvia's** Vercel environment variables, not in crewvia.

```bash
# ✅ Correct — server-side env var in Taskvia's Vercel project
CREWVIA_VERIFICATION_UI=disabled

# ❌ Wrong — NEXT_PUBLIC_ prefix is unnecessary and will not work
NEXT_PUBLIC_CREWVIA_VERIFICATION_UI=disabled
```

---

## Contributing

Issues and pull requests are welcome on [GitHub](https://github.com/tyz-works/crewvia).

---

## License

MIT
