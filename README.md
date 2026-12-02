# claude-worklog

A session context hub for Claude Code — automatically injects demand context, logs sessions,
and tracks work across multiple repositories.

## The Problem

When working with Claude Code across multiple repositories, context resets every session.
You spend the first few minutes re-explaining what you're working on, what was done last
session, and what the next steps are. In a multi-repo team (e.g., backend + frontend +
data pipeline), this adds up fast.

## The Solution

`claude-worklog` is a central hub that:

- **Injects context automatically** — the `UserPromptSubmit` hook injects the active
  demand's `CONTEXT.md` at the start of every session, so Claude knows exactly where you
  left off
- **Logs sessions automatically** — the `Stop` hook records the demand's uncommitted files in
  an audit trail and syncs git, once per turn
- **Tracks demands as structured files** — each demand has a `CONTEXT.md` (current state)
  and `session_log.md` (audit trail), committed to a shared git repository
- **Supports parallel sessions** — multiple team members can work simultaneously on
  different demands without conflicts

## How It Works

```
claude-worklog (this repo)
    │
    ├── worklogs/TICKET-123/CONTEXT.md     ← Claude reads at session start
    └── worklogs/TICKET-123/session_log.md ← hooks write during the session

UserPromptSubmit hook (fires on first message)
    └── resolves the demand → injects CONTEXT.md as context into the session
                            → appends what other demands decided about the same objects

Stop hook (fires once per turn)
    └── records this demand's uncommitted files in session_log.md → git sync

PostToolUse hook (fires after each Write/Edit/Bash/PowerShell call)
    └── appends the files the call wrote to logs/actions.jsonl (shell writes included)

SessionEnd hook (fires once, at the true /exit)
    └── clears session state → writes last_demand.txt (the resume point)
                             → appends one line to logs/sessions_ended.jsonl
```

That last line is what makes a crash recoverable. When several sessions die at once this hook runs
in all of them, each removes its own ticket from `active_demands.txt`, and `last_demand.txt` is
single-valued — so all but one demand left no trace at all. The record is a **log, never state**:
nothing resolves a demand from it, and `scripts/resume-sessions.ps1` is its only consumer.

### Demand resolution order

The inject hook resolves which demand belongs to the session, in this order:

1. the session's own demand file (survives restarting Claude in the same tab)
2. the reservation bound to this window, made by `open-parallel.ps1` (see [Parallel
   Sessions](#parallel-sessions)), consumed once and then gone
3. the first message, when it names exactly one existing demand folder (`Demand PROJ-123, ...`).
   This is for sessions opened without `open-parallel.ps1` -- the desktop app, a `claude` typed by
   hand -- which otherwise came up on the resume point even when the message said which demand it
   was about. Two demands named, a ticket with no folder, or a bare number: the chain goes on as
   before. Ticket-shaped words that are not demands (`UTF-8`, `ISO-8601`) do not count, because
   only names with a folder under `worklogs/` are considered
4. the legacy FIFO queue, kept only to drain a reservation still in flight from an older version;
   nothing writes to it any more
5. `active_demands.txt` — first ticket that is neither claimed by another live session nor reserved
   for a window that has not sent its first message yet
6. `last_demand.txt` — the resume point, if it is not already open elsewhere

Step 6 is what makes the first session of the day open with context instead of stand-by:
`active_demands.txt` is ephemeral by design ("who has a live session right now"), so without a
separate resume point, ending the last session erased every trace of the demand.

Before resolving, the hook cleans up state left behind by sessions that ended without `SessionEnd`:
orphan demand files, reservations older than 24h, and `active_demands.txt` entries with no session
behind them at all. It runs **before** resolution on purpose. Running it afterwards fixed the file
for the sessions that came next and never for the one that had just been handed the residue.

### Which files a session wrote (the action log)

`hook_action_log.ps1` (PostToolUse) appends one line per written file to `logs/actions.jsonl`, with
the session's demand, and `day-report.ps1` lists them per demand. It watches `Bash` and `PowerShell`
as well as `Write`/`Edit`, because auto mode prefers the shell for edits: `>>`, `sed -i`, `tee`,
`cp`/`mv`, `Set-Content`/`Out-File`, `[IO.File]::WriteAllText` and `open(..., 'w')` in an inline
script were all invisible to a tool-name matcher.

For a shell command the text only raises candidates and the file system confirms them. A candidate
is kept only if it has a known extension, is not under `/dev/` or `/tmp/`, holds no `$` (an
unresolved variable), exists, and **its mtime changed in the last 90 seconds**. The last rule is what
keeps a heredoc or an example that merely mentions `> notes.md` out of the log. Known gaps, on
purpose: a path held in a variable, a relative path after a `cd` inside the same command, and
`sed -i -e expr file`.

The log measures **how much** was touched, never **whether** something was written. Anything that
decides "was this file written today?" should read that file's mtime, which no write path can skip.
No hook here decides anything from this log.

### Knowledge registry: decisions that outlive their demand

A decision recorded in one demand's `CONTEXT.md` is invisible to the next demand about the same
object, because nobody opens the old file at the moment of deciding. The result is the same rule
decided again, sometimes differently. `knowledge.md` at the hub root is one table for what is worth
carrying across demands; copy `templates/knowledge_template.md` to start it (the template documents
the columns and states).

- **Injection.** On the first message, the inject hook appends up to 5 `active` entries whose object
  (the backticked name in the Object column) appears in the demand's `CONTEXT.md` as a whole word,
  case-insensitive, newest id first, and says how many were left out. `in conflict`, `superseded by`
  and `promoted` entries are not injected, nor are rows inside a code fence. Any failure in this
  step leaves the block empty and the demand's context intact.
- **Closing.** When a demand is closed, its session log declares `Knowledge: K-NNN` or
  `Knowledge: none`. `.\scripts\knowledge.ps1 closing -Ticket PROJ-001` exits 1 when the line is
  missing: writing `none` is a decision, leaving the line out is not.
- **Seeder.** `.\scripts\knowledge.ps1 seed` reads the table rows under every decision heading of
  every `CONTEXT.md`, groups them by the backticked technical names they cite (an underscore and 5+
  characters, since a plain word would group everything) and prints the groups that span two or more
  demands. It writes nothing; a person decides what enters the registry.
- **Check.** `.\scripts\knowledge.ps1 check` exits 1 when two rows share an id (parallel sessions
  minting "highest + 1" at the same time) or when a registry case whose origins sit in two or more
  demands is no longer grouped together by the seeder. Run it before committing a registry change.

Known limit: an object with a generic name (`sales`) matches almost any context and is useless as a
key. Use the technical name.

### Which work gets logged (attribution by evidence)

The `Stop` hook only records uncommitted files it can prove belong to the active demand:

- a git worktree under `worklogs/<TICKET>/`, or
- a monitored repo whose current branch is `<TICKET>` or ends with `/<TICKET>`

A monitored repo sitting on `main` or on another demand's branch is not recorded. This matters with
parallel sessions: those working trees are shared, so a global scan credited one demand's work to
another and corrupted the audit trail. The trade-off is explicit — **if you work without a
per-demand branch or worktree, no uncommitted-files block is written**. The hook also never creates
the day's section in `session_log.md`; that section is the record of what was done, written by you,
and `day-report.ps1` flags demands that have commits but no entry.

### Worktree per demand is optional, per repository

Using a git worktree per demand lets you work on several demands in parallel without stashing, and
keeps the main copy on a stable branch. But a fresh worktree is an empty working directory:
everything git does not track has to be rebuilt there — dependencies, local `.env` files, generated
clients, seeded local databases. For a small repository that costs seconds; for an application
repository it is a full reinstall and reconfiguration on every demand, which is rework.

So the choice belongs to each repository. Claude asks once, the first time it needs to change a given
repository for a demand, and records the answer in `repos.conf`:

```powershell
.\scripts\repo-worktree.ps1                        # list every repo and its preference
.\scripts\repo-worktree.ps1 -Alias backend         # -> yes | no | ask
.\scripts\repo-worktree.ps1 -Alias backend -Use no # record it (stops the question repeating)
```

`ask` means not answered yet. `no` means work happens in the main copy on a branch named after the
demand — which the `Stop` hook recognizes as evidence just as well as a worktree, so the audit trail
works either way.

## Quick Start

**Prerequisites:** [Claude Code](https://code.claude.com), PowerShell 5.1+, Git

**1. Clone and run setup:**
```powershell
git clone https://github.com/natanaeloliver/claude-worklog.git
cd claude-worklog
.\setup.ps1
```

**2. Restart your terminal** to load `WORKLOG_PATH`, then configure your repositories:
```powershell
# Edit repos.conf and add your project repos (see repos.conf.example)
code repos.conf
```

**3. Create your first demand:**
```powershell
.\scripts\new-demand.ps1 -ticket "PROJ-001" -name "My first demand"
```

This creates the demand's **structure only** — it does not activate it and does not touch any live
session's state, so it is safe to run while you are working on something else. To actually work on
it, open a window for it (`.\scripts\open-parallel.ps1 -ticket "PROJ-001"`, which creates the
structure for you if it does not exist yet) or switch the current session with
`.\scripts\switch-demand.ps1`.

**4. Open Claude** inside this directory (the hub) — not inside your other repos:
```powershell
cd C:\path\to\claude-worklog
claude
```

Claude will automatically read the demand context, and reaches your other repositories via
absolute paths (from `repos.conf`) using its normal Read/Edit/Bash tools — no need to `cd`
into them yourself. See [Optional: multi-repo direct mode](#optional-multi-repo-direct-mode)
if you'd rather open Claude directly inside each repo instead.

## Repository Structure

```
claude-worklog/
├── hooks/
│   ├── windows/
│   │   ├── hook_context_inject.ps1   # UserPromptSubmit hook
│   │   ├── hook_session_log.ps1      # Stop hook
│   │   ├── hook_session_end.ps1      # SessionEnd hook
│   │   ├── hook_sync_alert.ps1       # UserPromptSubmit hook: stuck-sync alert, every message
│   │   ├── hook_action_log.ps1       # PostToolUse hook: files written, shell writes included
│   │   └── hook_stop_failure_log.ps1 # StopFailure hook (optional, measurement only)
│   └── bash/                         # Bash hooks (PRs welcome)
├── scripts/
│   ├── new-demand.ps1                # Create a demand's structure (does not activate it)
│   ├── switch-demand.ps1             # Switch active demand mid-session
│   ├── open-parallel.ps1             # Open a demand in a new window
│   ├── resume-sessions.ps1           # List session endings, resume a dead session
│   ├── standby.ps1                   # Clear active demand
│   ├── day-report.ps1                # Daily activity summary
│   ├── stopfailure-report.ps1        # Reads the StopFailure log, prints the verdict
│   ├── repo-worktree.ps1             # Per-repo worktree preference (asked once)
│   ├── knowledge.ps1                 # Knowledge registry: seed, check, closing
│   ├── knowledge_lib.ps1             # Knowledge registry read + injection block
│   ├── active_demands_lib.ps1        # Shared state read/write (self-healing + atomic)
│   ├── session_lib.ps1               # Session identity/liveness + the /rename tab name
│   ├── repos_lib.ps1                 # repos.conf read/write (paths + preferences)
│   └── sync_lib.ps1                  # Sync-Worklog (the one sync path) + WORKLOG_BRANCH
├── tests/
│   └── test-demand-resolution.ps1    # 128 checks in an isolated sandbox
├── templates/
│   ├── CONTEXT_template.md           # Demand context scaffold
│   ├── knowledge_template.md         # Starting point for knowledge.md
│   └── CLAUDE.md.template            # CLAUDE.md template for team repos
├── examples/
│   └── CONTEXT_example.md            # Example filled-in context
├── .claude/
│   ├── settings.json                  # Hook configuration (project-level)
│   └── commands/                      # Slash command skills
│       ├── new-demand.md              # /new-demand
│       ├── switch-demand.md           # /switch-demand
│       ├── day-report.md              # /day-report
│       └── standby.md                 # /standby
├── repos.conf.example                 # Repository configuration template
├── setup.ps1                          # Automated setup
└── ONBOARDING.md                      # Detailed setup guide
```

## Demand Structure

Each demand lives in `worklogs/{TICKET}/` and has two files:

**`CONTEXT.md`** — What Claude reads at session start. Contains:
- Current status (phases and completion)
- Description and business context
- Architecture / data flow
- Artifacts by repository with status
- Next steps (updated each session)
- Technical decisions (date-stamped)

**`session_log.md`** — The audit trail. Each day's entry covers:
- Tests performed and results
- Files consulted
- Logic understood
- Files created or modified
- Conclusions

See [`examples/CONTEXT_example.md`](examples/CONTEXT_example.md) for a complete example.

## Slash Commands (Skills)

Once set up, these commands are available in any Claude session opened in this directory.
To make them global (available in all repos), copy `.claude/commands/` to `~/.claude/commands/`.

| Command | Description |
|---------|-------------|
| `/new-demand` | Create a new demand |
| `/switch-demand` | Switch active demand without restarting |
| `/day-report` | Show today's activity summary |
| `/standby` | Clear active demand (no context injection) |

## Parallel Sessions

For more efficient work, you can open different demands simultaneously in separate terminal windows:

```powershell
.\scripts\open-parallel.ps1 -ticket "PROJ-456"
```

Each session independently tracks its active demand. Claude warns if two sessions open
the same demand, preventing accidental concurrent edits to `CONTEXT.md` and `session_log.md`.

The demand is handed to the new window by a reservation bound to that window, not by its position in
`active_demands.txt` and not by a shared queue. `open-parallel.ps1` generates a token, writes the
ticket into a reservation file keyed by it, and exports the token into the environment that Windows
Terminal propagates to the new window and to no other. The first message of that window consumes the
reservation, once.

A queue cannot do this job: it is global, and the hook pops the first item on `UserPromptSubmit`.
The initial prompt does not fire that event, so the pop waits for the human to type, and what pairs
ticket with window becomes the order of typing rather than the order of opening. Since a new window
comes to the front, the first thing typed lands in the last window opened and consumes the first
reservation, so two windows opened back-to-back get swapped, systematically rather than by luck.

`open-parallel.ps1` also guarantees the demand's structure before reserving anything: the hook only
accepts a reservation for a demand that has a folder, so opening a ticket that has none would
silently fall through to another session's demand. Pass `-name` and the folder is created first.

The new window's tab is renamed to the demand, by passing `/rename <ticket> <title>` as Claude's
initial prompt — a local CLI command, so it costs no API turn. With parallel windows the tab title
is the only thing that says which demand each one is serving, so it carries the full title from the
H1 of `CONTEXT.md`, accents included (only quotes, `;` and control characters are dropped, and a
title over 100 characters is cut at a word boundary).

### Recovering after a crash

```powershell
.\scripts\resume-sessions.ps1                     # list recent session endings
.\scripts\resume-sessions.ps1 -LastCrash -DryRun  # check what would be reopened
.\scripts\resume-sessions.ps1 -LastCrash
```

It reads `logs/sessions_ended.jsonl` (falling back to Claude Code's own transcripts for sessions
that predate the record) and reopens each dead session with `claude --resume <session_id>`, so the
conversation comes back rather than starting over on the same demand. Live sessions are filtered out
of the list, which is not cosmetic: `-LastCrash` anchors its window on the most recent ending, and a
live session's transcript is always the most recently written file.

Delivery here is the resumed session's own demand file — fallback 1, which wins over everything
else. A resume must never go through any first-come-first-served channel: identity is already known
(the `session_id`), and routing it through a shared one lets another live session consume it and
walk off with the ticket.

## Tests

```powershell
powershell -NoProfile -File tests\test-demand-resolution.ps1
```

128 checks in a throwaway sandbox (`WORKLOG_PATH` and `TEMP` are redirected, so your real state is
never touched): the demand resolution chain, the guard against reopening a demand that is already
live, `Stop` refusing to log without a demand file, attribution by evidence, self-healing of a
corrupted `active_demands.txt`, pruning of orphan entries, the window-bound reservation, session
identity against a recycled PID, the per-turn commit message and sync stamp, `new-demand.ps1`
leaving the resume point alone, ASCII-safe hook output, path resolution in `repos.conf`, the
refusal to sync from a branch other than the configured one, `active_demands.txt` keeping one
ticket per line when a second session claims one, the first message naming the demand, and the sync
against a real bare remote (a new demand pushed over another session's uncommitted edit, the inject
hook committing instead of stashing, a real conflict raising the alert and a successful push
clearing it), the action log catching shell writes while dropping mere mentions by mtime, and the
knowledge registry (injection rules, the duplicate-id gate, the seeder and its regression check).
Run it after changing any hook or script.

Each known-bad case is paired with a positive control, so "fix everything by disabling the check"
cannot pass: C21 (a recycled PID must read as dead) sits next to C22 (the same file with a fresh
heartbeat must still read as alive), and C25's "resume point untouched" next to "structure created".

## Configuration

### repos.conf

After running `setup.ps1`, edit `repos.conf` to list the repositories you want monitored:

```
# repos.conf
backend=C:\Users\yourname\Projects\my-backend
frontend=C:\Users\yourname\Projects\my-frontend
```

These repos appear in session logs and the day report — that's their only job. They're read
via absolute path (`git diff`/`git log` against `$repoPath`), not opened as Claude sessions.

### How the hub syncs, and the stuck-sync alert

Every sync -- the `Stop` hook each turn, the inject hook after a pause longer than 90s, and
`new-demand.ps1` -- goes through one function, `Sync-Worklog` in `scripts/sync_lib.ps1`: commit
everything, then `pull --rebase`, then push, under a machine-wide mutex. It never stashes: parallel
sessions share one working tree, and a stash takes the other sessions' uncommitted files off the
disk while it runs.

On a real conflict with the shared branch the rebase is aborted (never left stuck), the commit stays
local, and an alert is written to `%TEMP%\claude_worklog_sync_alert.txt`. The `hook_sync_alert.ps1`
hook then shows it on **every** message until a push succeeds, so nobody works a whole day on a
machine whose commits are not reaching the team. A rebase that never started (network, VPN) is
transient and raises no alert.

The inject hook carries `"timeout": 90` in `settings.json`: with a stale sync stamp it does a full
commit, pull and push, and over a slow VPN plus a busy mutex that passed the 30s at which it was
being cut off, which discards its output.

### WORKLOG_BRANCH: which branch the hub syncs with

The hub commits, pulls and pushes on `main`. Set `WORKLOG_BRANCH` to sync somewhere else:

```powershell
$env:WORKLOG_BRANCH = "dev"   # add it to $PROFILE to keep it across terminals
```

The rule is one guard: **the hub syncs only while its checkout is on that branch.** On any other
branch (or a branch that does not exist, a detached HEAD, or the right name in the wrong case) the
Stop hook commits nothing, pulls nothing and pushes nothing, and the next session opens with a
warning saying so. It never falls
back to `main`, and it never switches branch for you: parallel sessions share one working tree, so
a hook moving `HEAD` would break every other session on the machine.

Leave it unset unless you are working on `claude-worklog` itself. That is what it is for: the Stop
hook commits every turn, so testing the tool inside its own repository is exactly how test commits
end up on `main`.

## Optional: multi-repo direct mode

By default, `claude-worklog` only configures project-level hooks (already shipped in
`.claude/settings.json`), which fire when you open `claude` inside this directory. Claude then
reads/edits your other repos via absolute paths from `repos.conf`, using its normal tools.

If you'd rather open `claude` directly inside each of your repos instead (no need to stay in
the hub), run:

```powershell
.\setup.ps1 -Global
```

This additionally registers the hooks in `~/.claude/settings.json`, so context injection
fires no matter which repo you open Claude in. **Trade-off:** that's a global setting — it
applies to every Claude Code project on the machine, not just this one, and can interact with
hooks or settings other projects already have configured at the user level. Keep it project-level
unless you specifically need to open Claude inside each repo.

If you do use `-Global`, copy `templates/CLAUDE.md.template` to each of your team's
repositories as `CLAUDE.md` and fill in the project overview — it tells Claude how to read the
demand context manually if the hook doesn't fire, since it's no longer guaranteed to be running
from inside the hub.

## Token Efficiency

`claude-worklog` ships with two token efficiency layers out of the box:

| Tool | What it does | Savings | Setup |
|------|-------------|---------|-------|
| [claude-token-efficient](https://github.com/drona23/claude-token-efficient) | Rules in `CLAUDE.md` that keep Claude's responses concise and direct | ~63% | Zero — rules are in `CLAUDE.md` |
| [RTK](https://github.com/rtk-ai/rtk) | Compresses terminal output (git, npm…) before it reaches Claude | 76–98% per command | Optional — see ONBOARDING.md Step 0 |

The `CLAUDE.md` rules apply automatically. RTK is optional but recommended for heavy git workflows.

## Platform Support

| Platform | Status |
|----------|--------|
| Windows (PowerShell 5.1+) | Fully supported |
| Linux / macOS (Bash) | Planned — see `hooks/bash/README.md` |

## License

MIT
