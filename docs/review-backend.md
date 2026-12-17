# Reviewer backend: design record and measurements

Why `/critical-review` is built the way it is, and what was measured while porting it (2026-09-08).
The README says what the pieces do; this is the why and the numbers.

## Decisions

- **The reviewer never sees the brief.** Telling a reviewer what a change is "supposed" to do
  collapses its true-positive rate (arXiv 2603.18740: framing a change as intended/bug-free took
  detection from 97.2 % to 3.6 % for one model; even strong models lose double digits, driven by
  false negatives). The paper's own fix is to redact intent before review. So `review-backend.sh`
  has no input for it at all — withholding is structural, not a prompt instruction — and the
  command applies the brief only after the review, behind a mandatory re-read of the source.
- **No self-review fallback.** The private command reviewed the diff itself when Codex was
  unavailable. In a transcript that is indistinguishable from an independent review, which defeats
  the point of the command. Exit 3 (no backend) and exit 4 (backend failed) stop the command.
- **One adapter script, not the Codex plugin.** Wrapping `codex-companion.mjs` would have kept the
  node + plugin dependency that v1 excluded. The plugin's two modes map to plain CLI calls:
  built-in review → `codex exec review --uncommitted | --base <ref>`; adversarial → `codex exec
  --sandbox read-only --output-schema <f> - < prompt`.
- **`claude -p --restricted`, not `--bare`.** `--bare` skips hooks and settings but also disables
  OAuth (API key only). `--restricted` removes the shell/code tools, ignores user/project/local
  settings (so none of the caller's hooks or plugins run inside the reviewer), and keeps OAuth.
  Verified: a haiku probe read a file through `Read`, could not create a file, and the caller's own
  SessionStart hook did not fire.
- **Models are pinned.** The Codex built-in reviewer once fell back to a deprecated model that the
  account was not entitled to, and failed. Pins live in a gitignored conf; defaults ship in the
  script and in `review-backend.conf.example`. Same for the codex reasoning effort (2026-09-16):
  `codex exec review` has no `--effort` flag, so an unpinned run takes `~/.codex/config.toml` or,
  absent that, the model default — low for gpt-5.6-sol. The script passes
  `-c model_reasoning_effort=<pin>` on both codex paths; verified that the override shows in the run
  header and that an invalid value fails the request instead of falling back.
- **Default codex model `gpt-6.3-astra` since v0.11.0**, the flagship (gpt-6.2-sol since v0.6.0,
  gpt-6.1-sol since v0.3.0, before that gpt-5.6-sol). Mind the renaming: in the GPT-6 family `sol`
  is the mid tier (`astra` = flagship, `luna` = small), unlike 5.6 where `sol` was the top. Basis:
  one parallel run on the same diff (maintainer, 2026-12-15, CLI 0.170): astra found sol's 3 real
  bugs plus 1 more, 0 false alarms, 166 s; sol had 1 false alarm, 203 s. Plan-quota cost not
  measured. Earlier: on a diff with four planted bugs 6.2-sol and 6.1-sol each found 4 of 4
  (2026-11-18, one run each). Tested with codex CLI 0.170.0; 0.163 does not know the GPT-6.2+ names
  (400 `model_not_found`), the versions in between are untested.
- **Per-run model: `--model <name>`** (script flag; `/critical-review --model` and `/plan --codex
  --model` pass it through). It beats the env and the conf, applies to whichever backend runs, and is
  refused for `custom`. Codex short names: `astra` = gpt-6.3-astra, `sol` = gpt-6.2-sol (the cheaper
  choice for light changes or frequent runs); anything else is passed as given. The short names also
  work in `CODEX_REVIEW_MODEL`. To stay on sol for good: `CODEX_REVIEW_MODEL="sol"` in the conf.
- **Not every ChatGPT plan may use every model.** Measured on the maintainer's plan (2026-12-15, CLI
  0.170): accepted gpt-6.3-astra, gpt-6.2-astra, gpt-6.2-sol; refused ("not supported when using
  Codex with a ChatGPT account") gpt-6.3-sol, gpt-6.3-luna, gpt-6.2-luna. Smaller plans are untested.
  A refusal is exit 4 like any failed run, and the script then names the way out (`--model sol` or
  `CODEX_REVIEW_MODEL`) instead of leaving only the vendor's error.
  Negative control (2026-11-18, CLI 0.170.0): `CODEX_REVIEW_MODEL=gpt-bogus-0` through the script →
  codex prints the 400 and exits 1, the script exits 4 with empty stdout. CLIs up to 0.155 exit 0 on
  that 400; the script then relies on the empty `-o` file (exit 4 "no final message written") —
  untested on an old CLI, so update codex or pin a model it knows.
- **Session snapshot is write-once.** SessionStart fires again after a compaction and on resume
  with the same session id; overwriting the markers would move the baseline to "now" and hide the
  session's earlier edits from `/verify` and `/critical-review`. A FORK is different: it gets a new
  id, so the hook stamps a fresh start for it (see "Forked sessions" below).

## v0.7.0: Gemini as a fourth backend

Built on the maintainer's machine first and ported after real use (four reviews, a judge and a model
comparison, 24-25.11.2026). Facts measured on agy 1.5.16:

- **Why agy and not the Gemini CLI:** the Gemini CLI stopped serving personal Google AI Pro/Ultra
  logins in June 2026 and does not know Gemini 4 Neon. The Antigravity CLI (`agy`) does. Google's
  Antigravity FAQ calls wrapping agy into other tools "not supported" on consumer plans; that is the
  user's call, which is one reason the backend is never auto-detected.
- **Headless agy is not read-only by default.** Without rules, one prompt made it write a file, run a
  command and read a file outside its workspace. `--settings '<json>'` applies per run and is never
  saved; deny rules for `read_file(*)`, `write_file(*)`, `command(*)`, `read_url(*)`, `execute_url(*)`
  and `mcp(*)` blocked all three: the tool step ends `ERROR` with "Permission denied" and the run
  still exits 0. So the script checks every tool step itself and accepts only that exact outcome.
- **`read_file` cannot be confined to one file:** an allow rule for one path loses to `deny
  read_file(*)`, and path globs like `read_file(/Users/*)` match nothing. Hence no file access at all
  and the diff inline, with 25 lines of context and the new-file line number on every line it may cite.
- **`-p` takes the next argument as its prompt.** With stream-json input write `-p=` (attached empty
  value); the prompt then comes from stdin.
- **stream-json events are nested:** `{"event":"init","init":{"model":…}}`, `{"event":"step_update",
  "step_update":{…}}`, `{"event":"result","result":{"status","response","error"}}`. The model is
  checked against the one requested; an unknown model exits 1.
- **A content-filter refusal is `status SUCCESS`** with prose; it fails as "not a JSON review".
- **Terminal wrappers:** cmux puts its own `agy` wrapper first on PATH (it installs the terminal's
  hooks first). The script skips such paths and honours `AGY_BIN`.
- **v0.7.1 (Codex review of v0.7.0):** the answer must match `review-findings.schema.json` (required
  fields, types, enums), or exit 4; only agy's own policy denial ("… Matches user-configured deny rule")
  counts as a blocked tool, not any "Permission denied"; an added line starting with `++` keeps its number;
  the working tree goes to Gemini as ONE diff against HEAD, so numbers are lines on disk; `AGY_BIN` must
  be an executable file and is run by its absolute path; setup-check recognises `gemini`.
- **First real run (this port's v0.6.7 commit):** three real gaps in the new staging-guard tokenizer,
  fixed in the same release (comment with an apostrophe, `$(…)` as a redirect target, a quoted `#`).

## v0.8.0: spec review for /plan --codex

`/plan --codex` used `Skill(codex:rescue)`: held to review-only by prompt wording, model and effort
from each host's `~/.codex/config.toml`, and it needed the Codex plugin. It now runs
`review-backend.sh --spec <file>`, the adapter `/critical-review` uses. The spec was itself reviewed by
Codex before any code existed; its six points shaped the following.

- **The no-brief rule still holds.** A spec is intent. Spec mode never takes a diff: `--spec` with
  `--scope`, `--base`, `--detect` or `--mode native` is exit 1. The rule is now "never intent next to
  a diff", which is what the arXiv result is about.
- **Plain text, no findings schema:** a spec has no diff lines to cite. Every backend fails an empty or
  whitespace-only answer (exit 4); before v0.8.0 `-s` let whitespace through, in code review too.
- **Read-only, stated per backend:** codex runs in its read-only sandbox with `--disable hooks` (an
  enabled, trusted codex hook runs outside the sandbox), and the answer counts only if codex's own run
  header — the block between the first two `--------` lines, not the transcript that echoes the spec —
  shows `sandbox: read-only`, the requested model and the pinned effort (the status line only echoes
  what was asked for). claude gets Read/Grep/Glob only. gemini has no tools,
  so it judges from the spec alone, and a content-filter refusal (status SUCCESS with prose) is caught
  by its wording because the answer is no longer JSON. A custom command is the user's own and runs
  with the user's rights. MCP servers configured in `~/.codex/config.toml` are a separate surface, as
  in code review; `/critical-review`'s codex runs keep hooks enabled as before (unchanged in v0.8.0).
- **The spec is validated before any backend is looked up:** a regular readable file, no symlink,
  non-empty, at most 200,000 bytes, resolved to an absolute path before the reviewer runs from the
  repository root (or the current directory outside a repo, with `--skip-git-repo-check` for codex).
  Its text is appended with `cat`, so `$(…)` and backticks in it never run.
- **Timeout belongs to the caller:** `/plan` runs the adapter in the background and acts on the
  completion notice. A review at high effort takes minutes, and gemini's own limit is 900 s, longer
  than a foreground tool call. Every exit other than 0 is `PLAN NOT REVIEWED`.
- **Rejected:** copying the private `codex exec` block (a second vendor-specific file) and a separate
  `plan-review.sh` (it would duplicate every launcher).
- **Known gap, not fixed here:** a repository that tracks `.claude/plans/` sends plan text into
  `/critical-review`'s ordinary diff. This repository ignores the directory.
- **The release review (Codex on the working tree) found six holes, all fixed before release:** an
  empty `--spec ""` fell through to a review of the whole dirty tree, which `/plan` would have shown as
  `PLAN REVIEWED`; codex hooks run outside the sandbox (now `--disable hooks`); the header check read
  the whole transcript, where the echoed spec could satisfy it; a path with an apostrophe broke
  `PLAN_FILE='…'`; `CDPATH` leaked into the resolved path; `tail -n 20` cut off the adapter's reason.
- **Verified live (2026-11-26):** codex read the cited file (named the value only that file holds) with
  the header showing read-only / gpt-6.2-sol / high; claude haiku, nested in a session, quoted the cited
  line; `/guardrails:plan --codex` through `claude -p --plugin-dir` printed `PLAN REVIEWED`, and with a
  failing custom reviewer `PLAN NOT REVIEWED (exit 4)`. A write probe was refused by codex itself, so it
  shows no write happened, not that the sandbox blocks one.
- **Headless `claude -p`:** Phase 2.5 is a Bash call. Without `--allowedTools "Bash(bash:*)"` the harness
  refuses it and `/plan` reports `PLAN NOT REVIEWED` (measured; it did not fake a review). In
  `acceptEdits` mode a write to `.claude/plans/` is refused as a sensitive file, so the spec lands
  elsewhere; Phase 2.5 takes whatever path the model fills in.

## v0.3.0: scope helper and event log

- **Scope classification is a shipped script** (`scripts/scope-delta.sh`), not an inline block the
  model executes: tested as the exact executable, no awk positional-parameter workarounds. One
  verdict per path; it never answers with an empty diff. Suggested by the Codex plan review.
- **A failed snapshot lookup is `LIKELY`, not the full diff.** The private copy maps it to the full
  diff, which claims pre-session lines as this session's; publicly the "scope unverifiable" bucket
  is a real render path. Untracked new files get a whole-file hunk (`git diff HEAD` prints nothing
  for them, so their findings could be dropped before).
- **Every log event after `run` names its run id explicitly**, printed with the review. A
  session-wide "latest run" pointer credits a late reply about an earlier review to the newest
  one. `review-log.py` rejects malformed calls and writes nothing; the stats reader counts rows
  with non-string ids as malformed (the private reader crashed on them).
- **Rejected:** folding the compaction read-back into `session-start.sh` (separate script keeps
  the private drift pair 1:1).

## v0.5.2: a dirty list is complete or absent

`scope-delta.sh` calls every path missing from the dirty list `FULL`: this session's work, in scope
and auto-fixable. So an incomplete list hands another session's uncommitted edits to the auto-fixer.
Found by a parallel session on 2026-11-04, then reproduced in a scratch repo here:

- **The session-start snapshot dropped every path git quotes** (`grep -v '^"'`): `ü.txt` and
  `q"x.txt`, dirty before the session, came back `FULL` with whole-file hunks. The old comment claimed
  the opposite. Now `git status -z`, paths verbatim.
- **A failed `git status` left both baseline files empty**, which reads as "tree was clean". A corrupt
  index does it naturally: `rev-parse HEAD` works, `status` exits 128. Now neither file is written,
  scope-delta exits 2 and the command takes the gitStatus fallback. Same for a path with a newline or TAB.
- **`git hash-object --stdin-paths` C-unquotes a line that starts with `"`** (git 2.39.5): a file
  literally named `"x.txt"` was hashed as `x.txt`, with matching counts and rc 0, so the pairing
  guard never fired. Every path is fed as `./<path>`.
- **Phase 6 had the same parser, and there the "safe" empty file was unsafe.** Its blobs file was
  the next review's only dirty list, so a hash mismatch emptied it and every dirty path came back
  `FULL`. The last-review baseline is now a dirty/blobs pair like the session-start one, written
  whole or not at all. Whether an empty artefact is the safe direction depends on how its reader reads it.
- **Even a complete list says nothing about authorship**: a file clean at session start that another
  session dirties later is `FULL` too. The command now moves a `FULL` path the conversation never
  wrote to `LIKELY (not-written-here)`. That check is judgement, not code; the snapshot fixes stay.
- Each new test was run against the old code first and failed on its intended assertion.
- **v0.5.3, found by the release review:** the v0.5.2 hook collected paths with
  `paths="${paths}${p}${NL}"`, which copies the string on every append. At 5,000 untracked files
  under bash 3.2 the session start took 9.1 s (v0.5.1: 0.6–1.0 s). The parse loop now writes to a
  temp file that is moved into place: 1.1 s, byte-identical output. In a hook, build lists in a
  file, not in a shell string.

## Forked sessions: markers follow the parent

- A fork (`claude --resume <id> --fork-session`, or, sometimes, a session moved to another account) continues
  the conversation under a new session id. The session files are keyed by id, so the fork had no
  last-review marker and the hook stamped a start at the fork's HEAD: both commands lost
  everything before the fork.
- `scripts/review-marker-inherit.py` reads `forkedFrom.sessionId` from the fork's transcript
  (`<config dir>/projects/*/<sid>.jsonl`; undocumented field, present on every copied record) and
  copies the parent's sets. Last review: only if the fork has none and the parent wrote it at or
  before the last copied record (a later parent review would hide the fork's own commits); the
  cutoff is the earliest along a chain of forks. Start: the older one wins, if it is not newer than the cutoff. Dirty/blobs as a pair or
  not at all; anything unclear copies nothing, i.e. a wider scope.
- `/critical-review` (Step 2) and `/verify` (Phase 1) call it first, then read the start marker
  FILE before `CLAUDE_SESSION_START_COMMIT`: the hook exports the fork's own, later start into the
  env, and env-first would ignore the inherited one.
- Test lesson: the first port built `claude-session-session-start-*`, and fixture tests that wrote
  markers under the same assumed names passed. Only a test that creates the markers with the real
  hook caught it. Tests of a consumer of session files drive the real producer.
- Not every account move forks: 42 of 104 moves on 10-15 Dec 2026 got a new id, none of 186 in the
  two weeks before (cause unknown). The script is silent when there is no fork; for a fork it prints
  one line on every run, `fork of <id>: conversation start <commit>` or "scope before the fork is
  incomplete".
- From the v0.12.0 review (gpt-6.3-astra): a transcript naming two different parents copies nothing
  (the cutoff came from any parent's records); a fork whose parent's start marker is gone (the hook
  GCs after 7 days) says so and points to `--base`. Dropped as theoretical: a parent review racing
  the mtime check (millisecond windows).
- Ported back from the maintainer's config (16 Dec 2026), closing what v0.12.0 left open: a start
  counts only if it is not newer than the earliest fork cutoff, so a parent start written AFTER the
  fork (expired, then resumed) is neither taken nor read as "a start exists", and two forks with the
  first start gone report the incomplete scope. Records without a timestamp copy no start either.
  A set is copied through temp files and `os.replace`, so a failed copy leaves the fork's own set
  whole instead of half a set.
- A commit marker counts only if it holds a 40- or 64-hex id: in a repo without commits the start hook
  writes `HEAD`, which as an inherited base would make every later review empty (17 Dec 2026).

## Gotchas found while building

- `${CLAUDE_SESSION_ID}` and `${CLAUDE_PLUGIN_ROOT}` are substituted into command text by the
  harness (verified with a probe plugin); they are not environment variables inside Bash calls.
  Anything that needs them takes them as arguments.
- `claude -p --json-schema` rejects a schema carrying a `$schema` draft key
  (`no schema with key or ref "https://json-schema.org/draft/2020-12/schema"`). The shipped schema
  has no `$schema`/`title` so the same file works for `codex --output-schema` and `claude --json-schema`.
- `claude -p --output-format json` returns the structured object in `structured_output`; an
  envelope with `is_error:false` and an empty result is possible and must not count as a review.
- `codex exec` without a prompt reads instructions from stdin and hangs on a tty; the script closes
  stdin for the built-in reviewer and feeds the prompt on stdin (`-`) in prompt mode. The same
  applies to `codex login status` when a stub reads stdin in tests.
- An untracked symlink passes `-f`; `cat` on it ships the target to the reviewer and
  `git hash-object -w` writes the target into the object database. Every reader checks `-L` first.
- A pure deletion is a `+c,0` hunk; no current line overlaps it. Findings on lines `c`/`c+1` count.
- bash 3.2 with `set -u` treats an empty array as unbound: `"${arr[@]}"` aborts the script. Optional
  argv is expanded as `${arr[@]+"${arr[@]}"}`; the bats suite runs under `/bin/bash` too, so this is caught.
  (Caveat, found 2026-10-20: under bash 3.2 a failing `[[ … ]]` mid-test does not fail the test —
  a crash or a `[ … ]` assertion is caught there, a `[[ … ]]` pattern match only on CI's bash 5.)
- `pipefail` + `producer | grep -q` reads a match as a miss once the input outgrows the pipe buffer
  (grep exits early, the producer gets SIGPIPE, status 141). In `scope-delta.sh` that turned a
  pre-dirty file in a 3.4 MB baseline into `FULL` and a 270 KB text diff into `no-text-hunks`;
  the v0.3.0 release review found it, `tests/review-tools.bats` holds the regression.
- In `claude -p` with no prompt host, Bash reads of the session files under `$TMPDIR` are denied
  even with `Bash(cat:*)` allowed (outside the working directory); the command still completes by
  other means, but costs turns. An interactive session prompts once instead.

## Measurements

| Run | Model | Wall time | Notes |
|---|---|---|---|
| `codex exec review --base HEAD~1` | gpt-5.5 | 90 s | 1-file diff |
| `codex exec review --base HEAD~1` | gpt-5.6-sol | 109 s | same diff |
| codex prompt mode with focus, 1 commit | gpt-5.6-sol | 122 s | schema-valid JSON |
| codex built-in, 13-file working tree (the port) | gpt-5.6-sol | 226 s / 292 s | two passes |
| claude backend, same tree, with focus | claude-sonnet-5 | 197 s | schema-valid JSON |
| nested `claude -p --plugin-dir . "/guardrails:critical-review --review-only"`, nothing to review | Fable 5.1 | 72 s, $0.81 | 19 turns |
| same, `--working-tree` on a planted symlink-guard removal | Fable 5.1 + codex gpt-5.6-sol | 321 s, $0.83 | 42 turns; found it as critical with the right line |
| `codex exec review --base HEAD~1` with `-c model_reasoning_effort=high` | gpt-5.6-sol | 188 s | found the bash 3.2 empty-array crash in the effort patch itself |
| codex prompt mode with focus, effort high, 6-file working tree | gpt-5.6-sol | 93 s | schema-valid JSON, approve |
| bats suite (58 tests, fake backends) | — | ~25 s | bash 5.3 and 3.2 |
| `codex exec review --base 34ec8c7`, v0.3.0 (20 files) | gpt-6.1-sol, effort high | — | 1 real finding (the pipefail bug above); re-review of the fix and a third native pass clean |
| bogus model through the script (`CODEX_REVIEW_MODEL=gpt-bogus-0`) | CLI 0.160.0 | seconds | codex exit 1 → script exit 4, empty stdout |
| bats suite (78 tests) | — | — | bash 5.3 and 3.2 |
| `--scope working-tree`, 1-file diff with 4 planted bugs, v0.6.0 | gpt-6.2-sol, effort high, CLI 0.170.0 | 58 s | 4 of 4 found, plus a rounding regression |
| bogus model through the script (`CODEX_REVIEW_MODEL=gpt-bogus-0`) | CLI 0.170.0 | 6 s | codex exit 1 → script exit 4, empty stdout |

## What the reviewers found in the port itself

Twelve findings over three live passes, all confirmed against the code and fixed before the
commit: commits from another session interleaved inside the review range still contributed hunks;
`claude -p` loaded the caller's hooks and plugins; a second review in one session re-reviewed the
same uncommitted hunks (fixed with a review-point blob snapshot); a silent 200-entry cap in the
dirty snapshot; an empty Claude envelope passed as a review; the SessionStart re-fire reset the
baseline; symlink following in two places; deletion-only hunks dropped; `--feature` searched
`--all` and could pick an unmerged branch; working-tree reviews reported zero changed files;
`--print-prompt` printed nothing in native mode. A fourth pass on the committed result found the
one place the symlink guard was still missing. The tool caught its own bugs; that is the argument
for running it.
