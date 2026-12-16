# claude-code-guardrails

[![CI](https://github.com/tillmeier/claude-code-guardrails/actions/workflows/ci.yml/badge.svg)](https://github.com/tillmeier/claude-code-guardrails/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Hooks, commands and an output style I use with [Claude Code](https://code.claude.com), extracted
from my private config.

- **Hooks** — run outside the model's judgment: block bulk `git add` / `git commit -a`,
  WHERE-less SQL, `pkill` / `killall` / `pgrep -f` and visible automation-browser launches before
  the call executes, record the session-start commit, snapshot work state before context
  compaction and feed it back in right after, run the project's own formatter after edits.
- **Commands** — a delivery loop (`/plan` → `/implement` → `/verify` → `/critical-review` →
  `/crosscheck`) and doc-maintenance commands (`/save-learnings-to-docs`, `/cleanup-docs`,
  `/refactor-claude-md`, `/init-local-md`).
- **Reviewer backend** — `/critical-review` runs an independent, read-only reviewer on the diff
  (Codex CLI, Claude Code CLI, or your own command) through one adapter script, and never shows it
  the task brief.
- **Skill** — `browser-mcp`: how to drive chrome-devtools-mcp cheaply and safely (which server for
  what, token-cheap check order, screenshot/emulate pitfalls, secrets, logged-in apps).
- **Output style** — `terse.md`: result first, no padding.
- **Fleet sync** — push commands/skills/styles to your servers over SSH, audit drift with `--check`.

## Quick start (fresh Mac)

You need Claude Code ≥ 2.1, installed and logged in. Homebrew is optional.

1. **Command-line tools.** Install them if `git --version` asks for them: `xcode-select --install`.
   They provide git and python3.
2. **The plugin.** In Claude Code, run the two commands below, then restart Claude Code:
   ```
   /plugin marketplace add tillmeier/claude-code-guardrails
   /plugin install guardrails@tillmeier
   ```
   - Hooks are active right away.
   - Commands and the skill are namespaced: `/guardrails:plan`, `/guardrails:critical-review`,
     `guardrails:browser-mcp`, ….
3. **Check what works here.** `/guardrails:setup-check` prints ✓/✗ per part, with the exact fix for
   each gap. It installs nothing. Each ✓ says what it rests on, e.g. "login not checked" or
   "browser launch not tested". It also flags hooks that run twice because your `settings.json`
   registers them as well.
4. **Optional browser servers**, for the `browser-mcp` skill and `/verify --ui`. They need Node
   (`^20.19`, `^22.12` or ≥ 23; `brew install node`) and Google Chrome:
   ```bash
   # isolated: temp profile, logged out — measuring and public pages
   claude mcp add -s user chrome-devtools -- npx -y chrome-devtools-mcp@1.10.1 --isolated --screenshotMaxWidth 1280 --screenshotMaxHeight 2000
   # optional, attached to your running Chrome (144+) with its logins. Needs remote debugging enabled
   # at chrome://inspect/#remote-debugging; while that is on, any local process can attach.
   claude mcp add -s user chrome-live -- npx -y chrome-devtools-mcp@1.10.1 --autoConnect --redactNetworkHeaders --screenshotMaxWidth 1280 --screenshotMaxHeight 2000
   ```
   Skip the second server if you don't want an agent acting with your logins.
5. **Optional extras:**
   - `/output-style Terse`.
   - A reviewer for `/critical-review` and `/plan --codex`: the Codex CLI
     (`npm i -g @openai/codex && codex login`) or the Claude Code CLI.
6. **Restart, then run `/guardrails:setup-check` again.**

If the same Mac also carries a hand-installed copy of these files (or a private config they came
from), pick one. Step 3 shows hooks that would run twice.

### By hand

For bare `/plan`, `/verify`, … and control over which hooks run:

```bash
git clone https://github.com/tillmeier/claude-code-guardrails ~/claude-code-guardrails
cp ~/claude-code-guardrails/commands/*.md      ~/.claude/commands/
cp ~/claude-code-guardrails/output-styles/*.md ~/.claude/output-styles/
mkdir -p ~/.claude/skills && cp -R ~/claude-code-guardrails/skills/browser-mcp ~/.claude/skills/
```

then wire the hooks you want into `~/.claude/settings.json`. `/critical-review` looks for its backend
script at `~/claude-code-guardrails/scripts/review-backend.sh`; for a checkout elsewhere, export
`REVIEW_BACKEND=<checkout>/scripts/review-backend.sh`. Wire the hooks:

```json
"hooks": {
  "SessionStart": [
    {"hooks": [{"type": "command", "command": "bash \"$HOME/claude-code-guardrails/hooks/session-start.sh\"", "timeout": 30}]},
    {"matcher": "compact", "hooks": [{"type": "command", "command": "bash \"$HOME/claude-code-guardrails/hooks/compact-handoff-inject.sh\"", "timeout": 10}]}
  ],
  "PreToolUse": [{"matcher": "Bash", "hooks": [
    {"type": "command", "command": "bash \"$HOME/claude-code-guardrails/hooks/sql-guard.sh\"", "timeout": 10},
    {"type": "command", "command": "bash \"$HOME/claude-code-guardrails/hooks/git-staging-guard.sh\"", "timeout": 10},
    {"type": "command", "command": "bash \"$HOME/claude-code-guardrails/hooks/proc-pattern-guard.sh\"", "timeout": 10}
  ]},
  {"matcher": "Bash|Write|Edit|MultiEdit", "hooks": [
    {"type": "command", "command": "bash \"$HOME/claude-code-guardrails/hooks/headed-browser-guard.sh\"", "timeout": 10}
  ]}],
  "PostToolUse": [{"matcher": "Edit|Write|MultiEdit", "hooks": [{"type": "command", "command": "bash \"$HOME/claude-code-guardrails/hooks/format-file.sh\"", "timeout": 60}]}],
  "PreCompact": [{"hooks": [{"type": "command", "command": "bash \"$HOME/claude-code-guardrails/hooks/precompact-handoff.sh\"", "timeout": 30}]}]
}
```

Requirements: bash ≥ 3.2, git, python3. `/critical-review` needs one reviewer: the
[Codex CLI](https://github.com/openai/codex) (logged in), the Claude Code CLI, or a command of your
own (see [Reviewer backend](#reviewer-backend)). Tests need
[bats-core](https://github.com/bats-core/bats-core); the fleet sync needs ssh + rsync.

## Hooks

| File | Fires on | Does |
|---|---|---|
| `git-staging-guard.sh` | PreToolUse (Bash) | Denies `git add -A/--all/-u/--update` with no pathspec, a whole-tree pathspec (`.`, `:/`, `-- .`) unless an `:(exclude)` narrows it, and `git commit -a/-am/--all` — incl. `git -C` forms, command chains, `(…)`, `$(…)`, `{ …; }` |
| `sql-guard.sh` | PreToolUse (Bash) | Denies `DROP TABLE/DATABASE`, `TRUNCATE [TABLE] t`, `DELETE FROM t` with no WHERE (also when a redirect, pipe or second statement follows), on any line of the command |
| `proc-pattern-guard.sh` | PreToolUse (Bash) | Denies `pkill`, `killall` and `pgrep -f/--full` (also behind `sudo`/`xargs`/`timeout`, in `$(…)`, inside `ssh host '…'` and `bash -c '…'`): a pattern also matches other Claude sessions and the caller's own shell. Allows `kill <pid>`, `pgrep -x`, `killall` of macOS system daemons, and `PROC_PATTERN_OK=1 pgrep -f "jo[b]"` |
| `headed-browser-guard.sh` | PreToolUse (Bash, Write, Edit, MultiEdit) | Denies an explicit headed launch of an automation browser, which takes the keyboard focus: `headless=False` / `headless: false` / `headless=0`, `--headed`, `--no-headless`, `PWDEBUG=1`, `page.pause(`, `playwright … --debug`/`--ui` in a command or in a written `.js/.ts/.py/.sh` file. Allows the same text with the marker `headed-ok` (a run you want to watch), searches (`grep`, `rg`, `git grep/log/diff/show` as the command word, nothing chained after them), commit and tag messages, an Edit of a file that already carries the marker, and everything with `CLAUDE_ALLOW_HEADED=1` |
| `session-start.sh` | SessionStart | Writes HEAD, the list of already-dirty files and a blob of each one's content to per-session marker files, so `/verify` and `/critical-review` can scope to what this session changed. Write-once per session id: the re-fire after a compaction or resume keeps the original baseline (a fork gets a new id; the commands copy its parent's markers) |
| `precompact-handoff.sh` | PreCompact | Appends branch, last commits, dirty files and the newest plan file to `~/.claude/handoffs/<session>.md` (override dir with `CLAUDE_HANDOFF_DIR`); GC after 14 days |
| `compact-handoff-inject.sh` | SessionStart (`compact`) | Feeds the last section of that handoff file back into the context right after the compaction (`additionalContext`, capped at 2500 characters); silent for any other start |
| `format-file.sh` | PostToolUse (Edit\|Write\|MultiEdit) | Runs the nearest Biome/Prettier config (walking up to the git root), else black (or `ruff format`), isort and php-cs-fixer if installed, else nothing. Formats only: no lint autofix that could drop an import between two edits. Disable with `CLAUDE_NO_FORMAT=1` |

A blocked call exits 2; the tool call never runs and the model gets the stderr as the reason:

```text
$ git add -A && git commit -F -
BLOCKED by git-staging-guard: bare `git add` sweep (-A / --all / -u / --update / . / :/) with no narrowing pathspec

  offending segment: git add -A

Stage explicitly instead — name the files:
  git add <path> [<path>...]
  git diff --cached --name-only     # then read the index back before committing
[...]

$ git add hooks/git-staging-guard.sh tests/guard.bats
$ git commit -m "guard: judge commit flags per token"
```

Notes:

- Only exit 2 blocks a tool call; exit 1 is a non-blocking notice and the call proceeds. The
  tests assert exit codes, not just messages.
- The four Bash guards gate on a pure-bash prefilter and only parse JSON when the payload could
  match, so they cost ~milliseconds on unrelated calls. Numbers in
  [docs/git-staging-safety.md](docs/git-staging-safety.md).
- They are habit guards, not sandboxes: they inspect text, and an unusual spelling can evade
  them. A payload that merely *mentions* a guarded command (docs, commit messages) usually
  passes. The browser guard is the exception: it judges any text in a Bash command except a
  commit or tag message and a lone search. If a guard trips on text, write it with Edit/Write
  instead of Bash.

## Commands

| Command | Does |
|---|---|
| `/plan` | Short cited spec + verification plan before code; approval gate. `--codex` adds an external review of the spec by the same reviewer `/critical-review` uses (Codex by default; `--model` as there); without one it prints `PLAN NOT REVIEWED` and continues |
| `/implement` | Executes an agreed plan in small steps, verifies each, asks instead of guessing, halts on surprises |
| `/verify` | Ship gate: drives the changed flow for real and emits PASS/FAIL/SKIP with evidence. `--ui` iterates over screenshots per breakpoint (needs a browser MCP, degrades without) |
| `/critical-review` | Exit gate: an independent reviewer sees this session's diff (not the brief), you judge each finding against the code, approve the fixes once in plan mode. `--review-only` for findings in chat, `--adversarial` for the deeper prompt-mode pass, `--model sol` for the cheaper Codex model, `--base`/`--since`/`--feature`/`--final` for wider scopes. Stops with a clear message when no reviewer is available — it never reviews its own work instead |
| `/crosscheck` | Read-only audit of recent unverified work: locate the evidence, verify before asserting, "ran" ≠ "worked" |
| `/save-learnings-to-docs` | Routes session learnings to the cheapest doc tier (hook → path-scoped rule → doc → skill → local → memory → CLAUDE.md last) and reconciles related docs |
| `/cleanup-docs` | Doc audit: measure → verify → cut; token-greps every fact before removing text; reports in bytes |
| `/refactor-claude-md` | Restructures CLAUDE.md into a lean core + on-demand tiers, no `@`-imports |
| `/init-local-md` | Generates a gitignored `.claude/local.md` from detected environment |
| `/setup-check` | What of this plugin is set up on this machine: git/python3, reviewer, Node, Chrome, browser MCP servers, output style, hooks registered twice. ✓/✗ with the exact fix; installs nothing. Not named `doctor`, because Claude Code has a built-in `/doctor` |

The loop in practice: `docs/workflow-recipes.md`. Plan files land in `.claude/plans/`,
gitignore them if you don't want them tracked.

## Skill: browser-mcp

`skills/browser-mcp/SKILL.md` loads before the first
[chrome-devtools-mcp](https://github.com/ChromeDevTools/chrome-devtools-mcp) call. It covers which
server to use for what, the cheapest check order (script → snapshot → screenshot), `filePath`
roots, `wait_for` / `emulate` / screenshot pitfalls, tab hygiene, keeping secrets out of the
transcript, and scraping or replaying the internal API of logged-in apps. `/verify --ui` points to
it. It assumes the two servers from [Quick start](#quick-start-fresh-mac) step 4 (measured on
1.10.1); the second one is optional.

## Reviewer backend

`scripts/review-backend.sh` is the only vendor-specific piece behind `/critical-review` and
`/plan --codex`. It picks a reviewer, assembles the review input from git (the diff; for the working
tree also untracked file bodies) or, with `--spec <file>`, from a design spec, runs the reviewer
read-only and prints the review — plus one stderr line saying which backend, model and mode
actually ran.

| `REVIEWER=` | Runs | Notes |
|---|---|---|
| `codex` | `codex exec review` (Codex's built-in reviewer), or `codex exec --sandbox read-only` with the adversarial prompt when there is focus text / `--adversarial` | needs `codex login`; stdin is closed so nothing can hang |
| `claude` | `claude -p --restricted` with only `Read`/`Grep`/`Glob`, every write and shell tool disallowed, your settings/hooks/plugins not loaded, permission prompts denied, no session persisted, structured JSON output | prompt mode only |
| `gemini` | the Antigravity CLI (`agy`) in an empty directory with per-run deny rules for file reads, writes, commands, web and MCP; the diff goes inline with 25 lines of context and new-file line numbers | prompt mode only, **never auto-detected** (your code goes to Google only when you name it); a run in which a tool did anything, another model answered or the answer is not JSON is exit 4 |
| `custom` | `REVIEW_CUSTOM_CMD` via `bash -c`, prompt on stdin, review on stdout | any other vendor, or a wrapper of your own |

Untracked symlinks are listed but never followed, so a link to a file outside the repository cannot
ship that file to the reviewer. Unset, it auto-detects in that order (custom command configured →
codex logged in → claude) and
refuses with exit 3 and the list of what it checked when nothing is usable. A backend you name
explicitly but that is unavailable is also exit 3 — never a silent substitute. Models are pinned in
`review-backend.conf` (copy `scripts/review-backend.conf.example` to `~/.claude/review-backend.conf`;
the real file is gitignored): a vendor default can be deprecated or unavailable on your account
without warning. The codex default is the flagship `gpt-6.3-astra`; `--model <name>` picks another model
for one run (codex short names `astra`, `sol` = the cheaper gpt-6.2-sol). A model your ChatGPT plan
refuses fails the run (exit 4) with that way out named. The codex reasoning effort is pinned the same way (`CODEX_REVIEW_EFFORT`, default
`high`): the built-in reviewer takes no effort flag and the flagship's own default is low.
Prompt-mode output follows `scripts/review-findings.schema.json`; a spec review is plain text.

Spec mode (`--spec <file>`, used by `/plan --codex`) reviews a design before any code exists. A spec
is intent, so it never goes next to a diff: `--spec` with `--scope`, `--base` or `--detect` is a
usage error. codex and claude may read the files the spec cites; gemini judges from the spec alone.
A codex spec review is accepted only when codex's own run header shows the read-only sandbox, the
pinned model and effort. A custom command gets `REVIEW_SCOPE=spec` and `REVIEW_SPEC`, and an empty
`REVIEW_SCHEMA`.

Three helpers sit next to it, all plain bash/python3 and tested in `tests/review-tools.bats`:
`scope-delta.sh` tells `/critical-review` which lines of each changed file are this session's (one
verdict per file — `FULL`, `DELTA`, `UNCHANGED` or `LIKELY` — so a failed lookup lands in the
"scope unverifiable" bucket instead of silently dropping findings); `review-log.py` appends the
review log as immutable events (`run`, `finding`, `decision`, `resolution`, `brief_drop`,
`brief_drop_overruled`, joined by run id) to `~/.claude/logs/critical-review.jsonl`
(`CLAUDE_REVIEW_LOG_DIR` overrides); `critical-review-stats.py` reads it — distinct ids, undecided
findings reported as unresolved, never guessed. `review-marker-inherit.py` (tested in
`tests/review-marker-inherit.bats`) gives a forked session (`claude --resume <id> --fork-session`)
the session files of the session it was forked from: they are keyed by session id, so without it a
review after a fork would lose everything before the fork.

A code review is deliberately given no way to receive the task brief: framing a change as intended or
bug-free collapses a reviewer's true-positive rate (arXiv 2603.18740). `/critical-review` writes the
brief for itself and applies it only after the review, behind a mandatory re-read of the source.

One honest caveat: a Claude reviewer of Claude-written code is a **fresh context, not an
independent model**. It catches what the author-context missed, but shares the model's blind spots.
Codex or another vendor is the real second opinion; `claude` is the fallback when that is not
installed.

```bash
bash scripts/review-backend.sh --detect                     # which reviewer would run
bash scripts/review-backend.sh --base HEAD~3                # review the last three commits
bash scripts/review-backend.sh --scope working-tree --focus "error handling in the retry path"
bash scripts/review-backend.sh --print-prompt --base main   # show the prompt-mode input, run nothing
bash scripts/review-backend.sh --spec .claude/plans/x.md    # review a design spec (what /plan --codex runs)
```

## Fleet sync

`scripts/sync-commands.sh` pushes selected commands, skills, scripts and output styles to a list
of servers over SSH/rsync and can activate an output style remotely. Hosts and file lists live in
`sync-commands.conf` (gitignored — copy `sync-commands.conf.example`). `--check` compares every
configured file against each server (POSIX cksum) and reports MISSING / DRIFT / unmanaged files,
exit 2 on findings; `--dry-run` shows what would transfer.

## Rule size budget

`scripts/rules-budget.py` measures path-scoped rules (`.claude/rules/**/*.md`) and nested `CLAUDE.md`
files: they load in full when a matching file is touched, and Claude Code hands over only the start
of one beyond 40,000 characters (200K window) or 150,000 (1M). Without arguments it audits the
working tree (exit 1 if a rule is over its ceiling or has no readable `paths:`); `--staged` is a
git pre-commit gate that stops only growth past the ceiling (`max_chars:` in the rule's
frontmatter, default 25,000). The hook template is in the script's `--help`. `/cleanup-docs` and
`/save-learnings-to-docs` call the audit. Tested in `tests/rules-budget.bats`.

## Tests

```bash
bats tests/        # 252 tests: guard patterns, SQL guard, process guard, headed-browser guard, formatter, session marker, handoff + read-back, reviewer backend, spec review, review helpers, rule budget, setup check, wiring
```

CI runs the same suite on ubuntu and on macOS under `/bin/bash` 3.2, the primary target. The backend tests run
against fake `codex`/`claude` executables that record their arguments — no model is ever called.

## Background

The git guard exists because a chained `git add -A && … && git commit` once swept a parallel
session's work into a commit. The incident, the approaches that were tried and rejected, and the
measured hook costs are in [docs/git-staging-safety.md](docs/git-staging-safety.md). Why the
reviewer never sees the brief, why `--restricted` and not `--bare`, measured review times, and what
the reviewers found in this port are in [docs/review-backend.md](docs/review-backend.md). What
`/setup-check` claims and why, and the CLI output it parses: [docs/setup-check.md](docs/setup-check.md).

## Not included

- My commit/push command (couples to private tooling; the staging discipline it implements is in
  the doc above).
- 20 SEO skills and 12 agents that sit next to these files in my config — they are
  [AgriciDaniel's claude-seo](https://github.com/AgriciDaniel/claude-seo) (MIT), not mine.
- Anything client-specific. Scrubbed by grep before every commit.

## Differences from my private copy

- Absolute paths → `${CLAUDE_PLUGIN_ROOT}` / `$HOME`.
- `plan.md --codex` reviews the spec through `scripts/review-backend.sh` (whichever reviewer is
  configured); my copy runs `codex exec` directly.
- `session-start.sh` keys the marker file by session id (`${CLAUDE_SESSION_ID}`) instead of an
  undocumented env-file export, and adds the dirty-file / blob snapshot.
- `critical-review.md` calls `scripts/review-backend.sh` instead of the Codex plugin's companion
  script (my copy is pinned to Codex), logs through `scripts/review-log.py` instead of an inline node
  logger, classifies the session's lines with `scripts/scope-delta.sh` instead of inline awk (a
  broken snapshot lookup goes to "scope unverifiable" rather than to the full diff), and stops
  instead of reviewing its own diff when no reviewer is available.
- `critical-review.md` and `verify.md` read the start marker file before
  `CLAUDE_SESSION_START_COMMIT`: after a fork only the file holds the inherited start (my copy has
  no env export).
- `compact-handoff-inject.sh` refuses session ids that are not `[A-Za-z0-9._-]` before building a
  path from them.
- `format-file.sh` reads the file path from the hook JSON itself, no `jq` wrapper needed.
- `browser-mcp` keeps the lessons and drops the sites they were learned on, my own setup and my
  risk decisions; server names are examples.
- `sync-commands.sh` config moved to `sync-commands.conf`; `--help` works without one; empty
  `SERVERS` is an error, not a silent no-op.

## License

MIT — see `LICENSE`.
