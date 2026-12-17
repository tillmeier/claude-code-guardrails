#!/usr/bin/env bats
# Shell tests for the guardrail hooks. Run from the repo root:
#   bats tests/
# Needs bats-core >= 1.5 (brew install bats-core · npm i -g bats · or git clone bats-core and use bin/bats).
# PreToolUse tests feed each hook the same JSON Claude Code sends on stdin.

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  GUARD="$ROOT/hooks/git-staging-guard.sh"
  SQL="$ROOT/hooks/sql-guard.sh"
  FMT="$ROOT/hooks/format-file.sh"
  START="$ROOT/hooks/session-start.sh"
  COMPACT="$ROOT/hooks/precompact-handoff.sh"
  INJECT="$ROOT/hooks/compact-handoff-inject.sh"
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null   # no user hooks/aliases in temp repos
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
}

# Run a PreToolUse hook against one Bash command, exactly as Claude Code would.
#   run hook_bash "$GUARD" 'git add -A'
hook_bash() {
  python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[1]}}))' "$2" \
    | bash "$1"
}
# Same, with raw JSON (or garbage) on stdin.
hook_raw() { printf '%s' "$2" | bash "$1"; }

# After `run`: exit 2 with a BLOCKED reason (bats merges stderr into $output).
blocked() { [ "$status" -eq 2 ]; [[ "$output" == *"BLOCKED"* ]]; }
# After `run`: exit 0 and silent.
allowed() { [ "$status" -eq 0 ]; [ -z "$output" ]; }

new_repo() {  # $1 = name; leaves you inside a fresh repo with one commit
  cd "$BATS_TEST_TMPDIR" && git init -q "$1" && cd "$1" && git commit -q --allow-empty -m init
}

# ───────────────────────────── git-staging-guard ─────────────────────────────

@test "git guard: blocks the incident shape — add -A chained straight into commit" {
  run hook_bash "$GUARD" 'git add -A && git commit -F -'
  blocked
  [[ "$output" == *"offending segment: git add -A"* ]]
  [[ "$output" == *"git add <path>"* ]]          # the reason tells the model what to do instead
}

@test "git guard: blocks add -A even with a stash between add and commit" {
  run hook_bash "$GUARD" 'git add -A && git stash && git commit -m "x"'
  blocked
}

@test "git guard: blocks every bare sweep spelling" {
  for cmd in 'git add -A' 'git add --all' 'git add .' 'git add :/'; do
    run hook_bash "$GUARD" "$cmd"
    blocked
  done
}

@test "git guard: blocks sweeps behind git -C / -c / --no-pager" {
  run hook_bash "$GUARD" 'git -C /some/repo add -A'; blocked
  run hook_bash "$GUARD" 'git -c core.autocrlf=false add .'; blocked
  run hook_bash "$GUARD" 'git --no-pager add --all'; blocked
}

@test "git guard: blocks wrapper spellings — (…), \$(…), { …; }, cd x && …" {
  run hook_bash "$GUARD" '(git add -A)'; blocked
  run hook_bash "$GUARD" '$(git add -A)'; blocked
  run hook_bash "$GUARD" '{ git add -A; }'; blocked
  run hook_bash "$GUARD" 'cd /tmp/x && git add -A'; blocked
}

@test "git guard: blocks a sweep in the middle of a ; / | / newline chain" {
  run hook_bash "$GUARD" 'ls; git add .; ls'; blocked
  run hook_bash "$GUARD" 'true | git add -A'; blocked
  run hook_bash "$GUARD" $'echo one\ngit add -A\necho two'; blocked
}

@test "git guard: blocks commit -a in every spelling, including -a --amend and --all" {
  for cmd in 'git commit -a -m x' 'git commit -am x' 'git commit -sam x' 'git commit -a --amend' 'git commit --all -m x' '(git commit -a)'; do
    run hook_bash "$GUARD" "$cmd"
    blocked
  done
}

@test "git guard: allows staging by name" {
  run hook_bash "$GUARD" 'git add README.md hooks/git-staging-guard.sh'; allowed
  run hook_bash "$GUARD" 'git add -p src/'; allowed
}

@test "git guard: allows a sweep narrowed by an exclude or by named paths after --" {
  run hook_bash "$GUARD" "git add -A -- . ':(exclude,literal)secret.env'"; allowed
  run hook_bash "$GUARD" 'git add -u -- src/a.sh'; allowed
  run hook_bash "$GUARD" 'git add -A -- src/'; allowed
  run hook_bash "$GUARD" 'git add -N new.txt'; allowed
  run hook_bash "$GUARD" 'git add --chmod=+x hooks/x.sh'; allowed
  run hook_bash "$GUARD" 'git add src/a.sh 2>&1'; allowed
}

@test "git guard: a quoted redirect target with spaces is not a pathspec; a quoted path is one word" {
  run hook_bash "$GUARD" 'git add -A 2> "build output.log"'; blocked
  run hook_bash "$GUARD" "git add -A > 'my log.txt' 2>&1"; blocked
  run hook_bash "$GUARD" 'git add -u 2>"a b c.log"'; blocked
  run hook_bash "$GUARD" 'git add -A "."'; blocked
  run hook_bash "$GUARD" 'git add -A "docs/my file.md" src/x.py'; allowed
  run hook_bash "$GUARD" 'git add "docs/my file.md" > "out put.log"'; allowed
}

@test "git guard: a wrapper's closing paren after a removed redirect is not a pathspec" {
  run hook_bash "$GUARD" '(git add -A 2> "build.log")'; blocked
  run hook_bash "$GUARD" '$(git add -u 2>"a b.log")'; blocked
  run hook_bash "$GUARD" 'git add -A ""'; blocked
  run hook_bash "$GUARD" '(git add -A "docs/my file.md" 2> "build.log")'; allowed
}

@test "git guard: a redirect or comment after a sweep is not a pathspec (review 2026-11-19)" {
  for cmd in 'git add -A 2>&1' 'git add -A >/dev/null' 'git add -A > log.txt' 'git add -u 2>/dev/null' 'git add --all # stage'; do
    run hook_bash "$GUARD" "$cmd"
    blocked
  done
}

@test "git guard: allows a dry run, which stages nothing" {
  run hook_bash "$GUARD" 'git add --dry-run -- .'; allowed
  run hook_bash "$GUARD" 'git add -n .'; allowed
}

@test "git guard: blocks -u / --update and a whole-tree pathspec after -- (audit 2026-11-17)" {
  for cmd in 'git add -u' 'git add --update' 'git add -uv' 'git add -u .' 'git -C /x add -u' 'git add -A -- .' 'git add -- .' 'git add -- :/'; do
    run hook_bash "$GUARD" "$cmd"
    blocked
  done
}

@test "git guard: a quoted part glued to a word stays one word (shlex, v0.6.7)" {
  # redirect targets that used to fall apart into a target plus a fake narrowing pathspec
  run hook_bash "$GUARD" 'git add -A > "$TMPDIR"/git.log'; blocked
  run hook_bash "$GUARD" 'git add -A >"build.log"2>&1'; blocked
  # whole-tree pathspecs that used to be read as `.` / `:/`
  run hook_bash "$GUARD" 'git add "."/src/a.sh'; allowed
  run hook_bash "$GUARD" 'git add ":/"$file'; allowed
}

@test "git guard: <> and <<< take their target with them" {
  run hook_bash "$GUARD" 'git add -A <> x.txt'; blocked
  run hook_bash "$GUARD" 'git add -A <<< "some input"'; blocked
  run hook_bash "$GUARD" 'git add src/a.py <<< "some input"'; allowed
}

@test "git guard: a segment with unbalanced quotes is payload, not a command" {
  # the && inside the quoted grep pattern splits the line; the rest is not something the shell runs
  run hook_bash "$GUARD" "cut -c1-190 out.txt | grep -v -E '^ (git add -A |cd [^ ]+ && git add -A )' | head -80"; allowed
  run hook_bash "$GUARD" 'git add -A && echo "it is done"'; blocked
}

@test "git guard: comments and substitutions (second review of the shlex version)" {
  run hook_bash "$GUARD" "git add -A # don't stage it"; blocked        # an apostrophe in a comment is no quote
  run hook_bash "$GUARD" 'git add -A > $(mktemp)'; blocked              # a substitution is one word
  run hook_bash "$GUARD" 'git add -A 2>$(mktemp -d)/x'; blocked
  run hook_bash "$GUARD" 'git add -A > `mktemp`'; blocked
  run hook_bash "$GUARD" 'git add "#notes.md"'; allowed                 # a quoted # is a path
  run hook_bash "$GUARD" 'git add $(git ls-files -m)'; allowed          # a substitution names paths
  run hook_bash "$GUARD" 'git add src/a.py # cleanup'; allowed
}

@test "git guard: separators inside quotes do not split a command (v0.7.1)" {
  run hook_bash "$GUARD" 'git add -A > "audit;log"'; blocked
  run hook_bash "$GUARD" 'git add -A 2>"a|b.log"'; blocked
  run hook_bash "$GUARD" 'echo "a;git add -A"'; allowed
  run hook_bash "$GUARD" "$(printf 'cat <<EOF\ndon'"'"'t\nEOF\ngit add -A')"; blocked   # a heredoc apostrophe hides nothing
  run hook_bash "$GUARD" 'git commit -q -m "feat: for every -abc suffix (x; y)"'; allowed   # a message is no flag
  run hook_bash "$GUARD" 'git commit -m "-a"'; allowed
  run hook_bash "$GUARD" 'git commit -m x -a'; blocked
}

@test "git guard: allows commit without implicit staging" {
  for cmd in 'git commit -m "msg"' 'git commit -F -' 'git commit --amend --no-edit' 'git commit --author="a <a@b>" -m x' 'git commit --allow-empty -m x' 'git commit -S -m x'; do
    run hook_bash "$GUARD" "$cmd"
    allowed
  done
}

@test "git guard: allows other git and non-git commands (fast path)" {
  for cmd in 'git status' 'git diff --cached --name-only' 'git log --oneline' 'ls -la' 'npm test'; do
    run hook_bash "$GUARD" "$cmd"
    allowed
  done
}

@test "git guard: ignores a sweep that only appears inside a payload, not at command position" {
  run hook_bash "$GUARD" 'echo "never run git add -A on a shared repo"'; allowed
  run hook_bash "$GUARD" 'grep -rn "git commit -am" docs/'; allowed
  # Known, accepted residual (habit guard, not a sandbox): a sweep nested inside another command's
  # arguments is not at command position and passes. Documented in the script header.
  run hook_bash "$GUARD" 'echo $(git add -A)'; allowed
}

@test "git guard: only judges the Bash tool" {
  run hook_raw "$GUARD" '{"tool_name":"Edit","tool_input":{"file_path":"x.md","new_string":"git add -A"}}'
  allowed
}

@test "git guard: never blocks on its own bug — garbage and empty input pass" {
  run hook_raw "$GUARD" 'this is not json but mentions git add -A'; allowed
  run hook_raw "$GUARD" ''; allowed
}

# ───────────────────────────── sql-guard ─────────────────────────────

@test "sql guard: blocks DROP TABLE / DROP DATABASE / TRUNCATE TABLE, any case" {
  run hook_bash "$SQL" 'mysql -e "DROP TABLE users"'; blocked
  run hook_bash "$SQL" 'psql -c "drop database app"'; blocked
  run hook_bash "$SQL" 'mysql app -e "TRUNCATE TABLE sessions"'; blocked
}

@test "sql guard: blocks DELETE FROM with no WHERE clause" {
  run hook_bash "$SQL" 'mysql -e "DELETE FROM users"'; blocked
  run hook_bash "$SQL" 'mysql -e "DELETE FROM users;"'; blocked
}

@test "sql guard: blocks a WHERE-less DELETE followed by a redirect, pipe or second statement" {
  run hook_bash "$SQL" 'mysql -e "DELETE FROM users" 2>&1'; blocked
  run hook_bash "$SQL" 'mysql -e "DELETE FROM users;" | cat'; blocked
  run hook_bash "$SQL" "psql -c 'DELETE FROM app.users' > out.txt"; blocked
  run hook_bash "$SQL" 'mysql -e "DELETE FROM users; SELECT 1"'; blocked
}

@test "sql guard: a shell-escaped backtick name is still a table name" {
  run hook_bash "$SQL" 'mysql -e "DELETE FROM \`users\`"'; blocked
  run hook_bash "$SQL" 'mysql -e "DELETE FROM \`app\`.\`users\`" 2>&1'; blocked
  run hook_bash "$SQL" 'mysql -e "TRUNCATE \`users\`"'; blocked
  run hook_bash "$SQL" 'mysql -e "DELETE FROM \`users\` WHERE id = 1"'; allowed
}

@test "sql guard: blocks a WHERE-less DELETE on a shell-escaped quoted identifier" {
  run hook_bash "$SQL" 'psql -c "DELETE FROM \"User\""'; blocked
  run hook_bash "$SQL" 'psql -c "DELETE FROM public.\"User\"" 2>&1'; blocked
  run hook_bash "$SQL" 'bash -c "psql -c \"DELETE FROM users\""'; blocked
}

@test "sql guard: blocks TRUNCATE without the TABLE keyword" {
  run hook_bash "$SQL" 'mysql -e "TRUNCATE users"'; blocked
  run hook_bash "$SQL" 'mysql -e "truncate sessions;" 2>&1'; blocked
  run hook_bash "$SQL" 'mysql -e "SET x=1; TRUNCATE t"'; blocked
}

@test "sql guard: allows truncate(1) and prose that only mentions delete or truncate" {
  run hook_bash "$SQL" 'truncate -s 0 app.log'; allowed
  run hook_bash "$SQL" 'git commit -m "Delete from cache when stale"'; allowed
  run hook_bash "$SQL" 'git commit -m "truncate long lines in the log"'; allowed
  run hook_bash "$SQL" 'git commit -m "Fix truncate behavior"'; allowed
  run hook_bash "$SQL" 'mysql -e "DELETE FROM users WHERE id = 1" 2>&1'; allowed
}

@test "sql guard: a pipe glued to the table name is a regex alternation, not a statement end" {
  run hook_bash "$SQL" 'grep -rnE "Usage\.delete|DELETE FROM usage_log|release_claim" app.py'; allowed
  run hook_bash "$SQL" 'git grep -n -E "TRUNCATE|DELETE FROM member_tags|RENAME TABLE" -- src'; allowed
  run hook_bash "$SQL" 'echo DELETE FROM users | mysql db'; blocked
  run hook_bash "$SQL" 'mysql -e "DELETE FROM users" | cat'; blocked
  run hook_bash "$SQL" 'psql -c "TRUNCATE users" | tail -1'; blocked
}

@test "sql guard: an interpolated table name is still a table name" {
  run hook_bash "$SQL" 'python3 -c '"'"'db.execute_sql(f"DELETE FROM {t}")'"'"''; blocked
  run hook_bash "$SQL" 'mysql db -e "DELETE FROM ${TABLE}"'; blocked
  run hook_bash "$SQL" 'psql -c "TRUNCATE {schema}.{table}"'; blocked
  run hook_bash "$SQL" 'mysql db -e "DELETE FROM ${TABLE} WHERE id = 1"'; allowed
}

@test "sql guard: allows DELETE with a WHERE clause and plain reads" {
  run hook_bash "$SQL" 'mysql -e "DELETE FROM users WHERE id = 1"'; allowed
  run hook_bash "$SQL" 'mysql -e "SELECT * FROM users"'; allowed
}

@test "sql guard: inspects every line, not just the first (the settings.json one-liner did not)" {
  run hook_bash "$SQL" $'echo preparing\nmysql -e "DROP TABLE users"'; blocked
}

@test "sql guard: fast path — commands without the keywords exit 0 silently" {
  run hook_bash "$SQL" 'ls -la'; allowed
  run hook_bash "$SQL" 'git status'; allowed
}

@test "sql guard: only judges the Bash tool and never blocks on garbage" {
  run hook_raw "$SQL" '{"tool_name":"Write","tool_input":{"content":"DROP TABLE x"}}'; allowed
  run hook_raw "$SQL" 'DROP TABLE not json'; allowed
}

# ───────────────────────────── format-file ─────────────────────────────

@test "format-file: no formatter configured in the repo → file untouched, exit 0" {
  new_repo fmt1
  printf 'const  a = 1\n' > a.js
  run bash "$FMT" "$PWD/a.js"
  [ "$status" -eq 0 ]
  [ "$(cat a.js)" = "const  a = 1" ]
}

@test "format-file: takes the path from the hook JSON on stdin when no arg is given" {
  new_repo fmt2
  printf 'const  a = 1\n' > a.js
  run bash -c "printf '%s' '{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$PWD/a.js\"}}' | bash '$FMT'"
  [ "$status" -eq 0 ]
  [ "$(cat a.js)" = "const  a = 1" ]
}

@test "format-file: config present but no binary → skip, never fail the edit" {
  new_repo fmt3
  echo '{}' > .prettierrc
  printf 'const  a = 1\n' > a.js
  run bash "$FMT" "$PWD/a.js"
  [ "$status" -eq 0 ]
  [ "$(cat a.js)" = "const  a = 1" ]
}

@test "format-file: outside a git repo, missing file, or CLAUDE_NO_FORMAT=1 → exit 0" {
  printf 'x' > "$BATS_TEST_TMPDIR/loose.js"
  run bash "$FMT" "$BATS_TEST_TMPDIR/loose.js"; [ "$status" -eq 0 ]
  run bash "$FMT" "$BATS_TEST_TMPDIR/does-not-exist.js"; [ "$status" -eq 0 ]
  run env CLAUDE_NO_FORMAT=1 bash "$FMT" "$BATS_TEST_TMPDIR/loose.js"; [ "$status" -eq 0 ]
  run bash "$FMT" </dev/null; [ "$status" -eq 0 ]
}

# ───────────────────────────── session-start ─────────────────────────────

@test "session-start: records HEAD in the marker file and in CLAUDE_ENV_FILE" {
  new_repo ss1
  head_sha=$(git rev-parse HEAD)
  envf="$BATS_TEST_TMPDIR/env"; : > "$envf"
  run env TMPDIR="$BATS_TEST_TMPDIR" CLAUDE_ENV_FILE="$envf" \
    bash -c "printf '%s' '{\"session_id\":\"test-sid-1\",\"cwd\":\"$PWD\"}' | bash '$START'"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/claude-session-start-commit-test-sid-1")" = "$head_sha" ]
  grep -q "^CLAUDE_SESSION_START_COMMIT=$head_sha\$" "$envf"
}

@test "session-start: uses cwd from the hook JSON, not the hook's own cwd" {
  new_repo ss2
  head_sha=$(git rev-parse HEAD)
  repo="$PWD"; cd "$BATS_TEST_TMPDIR"
  run env TMPDIR="$BATS_TEST_TMPDIR" bash -c "printf '%s' '{\"session_id\":\"test-sid-2\",\"cwd\":\"$repo\"}' | bash '$START'"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/claude-session-start-commit-test-sid-2")" = "$head_sha" ]
}

@test "session-start: no session id, no git repo, or a hostile id → exit 0 and no marker" {
  cd "$BATS_TEST_TMPDIR"
  run env TMPDIR="$BATS_TEST_TMPDIR" bash -c "printf '{}' | bash '$START'"; [ "$status" -eq 0 ]
  run env TMPDIR="$BATS_TEST_TMPDIR" bash -c "printf '%s' '{\"session_id\":\"test-sid-3\",\"cwd\":\"$BATS_TEST_TMPDIR\"}' | bash '$START'"
  [ "$status" -eq 0 ]; [ ! -e "$BATS_TEST_TMPDIR/claude-session-start-commit-test-sid-3" ]
  run env TMPDIR="$BATS_TEST_TMPDIR" bash -c "printf '%s' '{\"session_id\":\"../../etc/evil\"}' | bash '$START'"
  [ "$status" -eq 0 ]; [ -z "$(ls "$BATS_TEST_TMPDIR" | grep evil || true)" ]
}

@test "session-start: snapshots dirty paths and their blobs (rename → new path, deleted → no blob); clean tree → empty files" {
  new_repo ss4
  printf 'v1\n' > tracked.txt; printf 'r\n' > old-name.txt; printf 'gone\n' > doomed.txt
  git add tracked.txt old-name.txt doomed.txt; git commit -qm add
  printf 'v2\n' > tracked.txt; printf 'new\n' > untracked.txt; mkdir -p sub; printf 'x\n' > sub/deep.txt
  git mv old-name.txt new-name.txt; rm doomed.txt
  printf 'SECRET\n' > "$BATS_TEST_TMPDIR/outside4.txt"; ln -s "$BATS_TEST_TMPDIR/outside4.txt" link.txt   # untracked symlink
  run env TMPDIR="$BATS_TEST_TMPDIR" bash -c "printf '%s' '{\"session_id\":\"test-sid-4\",\"cwd\":\"$PWD\"}' | bash '$START'"
  [ "$status" -eq 0 ]
  d="$BATS_TEST_TMPDIR/claude-session-start-dirty-test-sid-4"; b="$BATS_TEST_TMPDIR/claude-session-start-blobs-test-sid-4"
  [ "$(sort "$d" | tr '\n' ' ')" = "doomed.txt link.txt new-name.txt sub/deep.txt tracked.txt untracked.txt " ]
  sha=$(git hash-object tracked.txt)
  grep -q "^${sha}"$'\t'"tracked.txt\$" "$b"
  grep -q "^$(git hash-object sub/deep.txt)"$'\t'"sub/deep.txt\$" "$b"   # pairing stays aligned past the deleted file
  ! grep -q doomed "$b" || false; ! grep -q link.txt "$b" || false                          # deleted: no blob; symlink: never hashed
  [ "$(wc -l < "$b" | tr -d ' ')" -eq 4 ]
  git cat-file -e "$sha"      # written to the object db (-w), so a later `git diff <sha> <sha>` resolves
  # clean tree: both files exist and are empty — "hook ran, nothing was dirty" is distinguishable from "no hook"
  rm link.txt; git add tracked.txt untracked.txt sub/deep.txt; git rm -q doomed.txt; git commit -qm all
  run env TMPDIR="$BATS_TEST_TMPDIR" bash -c "printf '%s' '{\"session_id\":\"test-sid-5\",\"cwd\":\"$PWD\"}' | bash '$START'"
  [ "$status" -eq 0 ]
  d="$BATS_TEST_TMPDIR/claude-session-start-dirty-test-sid-5"; b="$BATS_TEST_TMPDIR/claude-session-start-blobs-test-sid-5"
  [ -f "$d" ] && [ ! -s "$d" ]; [ -f "$b" ] && [ ! -s "$b" ]
}

@test "session-start: paths git would quote stay in the snapshot with their own blob — never read as clean" {
  new_repo ss7
  printf 'inner\n' > x.txt; printf 'a\n' > "ü.txt"; printf 'a\n' > 'q"x.txt'; printf 'a\n' > '"x.txt"'
  git add -- x.txt "ü.txt" 'q"x.txt' '"x.txt"'; git commit -qm add
  printf 'pre\n' >> "ü.txt"; printf 'pre\n' >> 'q"x.txt'; printf 'pre\n' >> '"x.txt"'   # dirty before the session
  run env TMPDIR="$BATS_TEST_TMPDIR" bash -c "printf '%s' '{\"session_id\":\"test-sid-7\",\"cwd\":\"$PWD\"}' | bash '$START'"
  [ "$status" -eq 0 ]
  d="$BATS_TEST_TMPDIR/claude-session-start-dirty-test-sid-7"; b="$BATS_TEST_TMPDIR/claude-session-start-blobs-test-sid-7"
  grep -Fxq "ü.txt" "$d"; grep -Fxq 'q"x.txt' "$d"; grep -Fxq '"x.txt"' "$d"
  # a name starting with a quote is hashed as itself, not C-unquoted into x.txt
  grep -Fxq "$(git hash-object -- '"x.txt"')"$'\t''"x.txt"' "$b"
  [ "$(grep -c "^$(git hash-object x.txt)"$'\t' "$b")" -eq 0 ]
  # the consumer: unchanged pre-dirty files are UNCHANGED, not this session's FULL work
  run bash "$ROOT/scripts/scope-delta.sh" --dirty "$d" --blobs "$b" -- "ü.txt" 'q"x.txt' '"x.txt"'
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -c '^VERDICT UNCHANGED ')" -eq 3 ]
}

@test "session-start: a failing git status leaves NO snapshot (scope-delta exits 2), never an empty one" {
  new_repo ss8
  printf 'a\n' > f.txt; git add f.txt; git commit -qm add
  printf 'pre\n' >> f.txt
  printf 'garbage' > .git/index                         # rev-parse HEAD still works, status exits 128
  git rev-parse HEAD >/dev/null
  run git status --porcelain; [ "$status" -ne 0 ]
  run env TMPDIR="$BATS_TEST_TMPDIR" bash -c "printf '%s' '{\"session_id\":\"test-sid-8\",\"cwd\":\"$PWD\"}' | bash '$START'"
  [ "$status" -eq 0 ]
  [ -s "$BATS_TEST_TMPDIR/claude-session-start-commit-test-sid-8" ]
  [ ! -e "$BATS_TEST_TMPDIR/claude-session-start-dirty-test-sid-8" ]
  [ ! -e "$BATS_TEST_TMPDIR/claude-session-start-blobs-test-sid-8" ]
  [ -z "$(ls "$BATS_TEST_TMPDIR" | grep '^claude-snapshot\.' || true)" ]   # temp file cleaned up
  git read-tree HEAD
  run bash "$ROOT/scripts/scope-delta.sh" --dirty "$BATS_TEST_TMPDIR/claude-session-start-dirty-test-sid-8" \
    --blobs "$BATS_TEST_TMPDIR/claude-session-start-blobs-test-sid-8" -- f.txt
  [ "$status" -eq 2 ]
}

@test "session-start: a path with a newline cannot be listed, so there is no snapshot" {
  new_repo ss9
  printf 'a\n' > "$(printf 'two\nlines.txt')"
  run env TMPDIR="$BATS_TEST_TMPDIR" bash -c "printf '%s' '{\"session_id\":\"test-sid-9\",\"cwd\":\"$PWD\"}' | bash '$START'"
  [ "$status" -eq 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/claude-session-start-dirty-test-sid-9" ]
  [ ! -e "$BATS_TEST_TMPDIR/claude-session-start-blobs-test-sid-9" ]
}

@test "session-start: a re-fire for the same session id (compact / resume) keeps the original baseline" {
  new_repo ss6
  first=$(git rev-parse HEAD)
  printf 'pre\n' > pre.txt
  envf="$BATS_TEST_TMPDIR/env6"; : > "$envf"
  run env TMPDIR="$BATS_TEST_TMPDIR" CLAUDE_ENV_FILE="$envf" bash -c "printf '%s' '{\"session_id\":\"test-sid-6\",\"cwd\":\"$PWD\",\"source\":\"startup\"}' | bash '$START'"
  [ "$status" -eq 0 ]
  # the session then edits and commits; a compaction re-fires the hook with the same id
  printf 'edited\n' > pre.txt; printf 'later\n' > later.txt; git add later.txt; git commit -qm later
  run env TMPDIR="$BATS_TEST_TMPDIR" CLAUDE_ENV_FILE="$envf" bash -c "printf '%s' '{\"session_id\":\"test-sid-6\",\"cwd\":\"$PWD\",\"source\":\"compact\"}' | bash '$START'"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/claude-session-start-commit-test-sid-6")" = "$first" ]
  [ "$(cat "$BATS_TEST_TMPDIR/claude-session-start-dirty-test-sid-6")" = "pre.txt" ]          # later.txt not added
  grep -q "^$(printf 'pre\n' | git hash-object --stdin)"$'\t'"pre.txt\$" "$BATS_TEST_TMPDIR/claude-session-start-blobs-test-sid-6"   # original content, not "edited"
  [ "$(grep -c "^CLAUDE_SESSION_START_COMMIT=$first\$" "$envf")" -eq 2 ]   # re-exported for the new process, same value
}

# ───────────────────────────── precompact-handoff ─────────────────────────────

@test "precompact: snapshots branch, dirty files and the newest plan into the handoff file" {
  new_repo pc1
  mkdir -p .claude/plans; echo plan > .claude/plans/2026-01-01-thing.md; echo dirty > dirty.txt
  h="$BATS_TEST_TMPDIR/handoffs"
  run env CLAUDE_HANDOFF_DIR="$h" bash -c "printf '%s' '{\"session_id\":\"sid-p\"}' | bash '$COMPACT'"
  [ "$status" -eq 0 ]
  out="$h/sid-p.md"; [ -f "$out" ]
  grep -q '^## Compaction @' "$out"
  grep -q -- '- repo: ' "$out"
  grep -q 'dirty.txt' "$out"
  grep -q '2026-01-01-thing.md' "$out"
}

@test "precompact: appends — two compactions leave two sections; unknown session id still writes" {
  new_repo pc2
  h="$BATS_TEST_TMPDIR/handoffs2"
  for i in 1 2; do
    run env CLAUDE_HANDOFF_DIR="$h" bash -c "printf '%s' '{\"session_id\":\"sid-q\"}' | bash '$COMPACT'"
    [ "$status" -eq 0 ]
  done
  [ "$(grep -c '^## Compaction @' "$h/sid-q.md")" -eq 2 ]
  run env CLAUDE_HANDOFF_DIR="$h" bash -c "printf 'not json' | bash '$COMPACT'"
  [ "$status" -eq 0 ]; [ -f "$h/unknown.md" ]
}

@test "precompact: outside a git repo it records the cwd instead" {
  cd "$BATS_TEST_TMPDIR"
  h="$BATS_TEST_TMPDIR/handoffs3"
  run env CLAUDE_HANDOFF_DIR="$h" bash -c "printf '%s' '{\"session_id\":\"sid-r\"}' | bash '$COMPACT'"
  [ "$status" -eq 0 ]
  grep -q 'not in a git repo' "$h/sid-r.md"
}

# ───────────────────────────── compact-handoff-inject ─────────────────────────────

@test "compact read-back: after two compactions, source=compact injects only the LAST section as additionalContext" {
  new_repo ci1
  h="$BATS_TEST_TMPDIR/handoffs-ci1"
  echo first > first.txt
  run env CLAUDE_HANDOFF_DIR="$h" bash -c "printf '%s' '{\"session_id\":\"sid-c\"}' | bash '$COMPACT'"
  rm first.txt; echo second > second.txt
  run env CLAUDE_HANDOFF_DIR="$h" bash -c "printf '%s' '{\"session_id\":\"sid-c\"}' | bash '$COMPACT'"
  [ "$(grep -c '^## Compaction @' "$h/sid-c.md")" -eq 2 ]
  run env CLAUDE_HANDOFF_DIR="$h" bash -c "printf '%s' '{\"session_id\":\"sid-c\",\"source\":\"compact\"}' | bash '$INJECT'"
  [ "$status" -eq 0 ]
  printf '%s' "$output" > "$BATS_TEST_TMPDIR/inject.json"
  python3 - "$BATS_TEST_TMPDIR/inject.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["hookSpecificOutput"]
assert d["hookEventName"] == "SessionStart", d
ctx = d["additionalContext"]
assert ctx.count("## Compaction @") == 1, ctx           # last section only
assert "second.txt" in ctx and "first.txt" not in ctx, ctx
PY2
}

@test "compact read-back: the injected section is capped at 2500 characters" {
  h="$BATS_TEST_TMPDIR/handoffs-ci2"; mkdir -p "$h"
  { echo "## Compaction @ 2026-01-01 00:00:00"; for i in $(seq 1 400); do echo "- line $i of filler text"; done; } > "$h/sid-big.md"
  run env CLAUDE_HANDOFF_DIR="$h" bash -c "printf '%s' '{\"session_id\":\"sid-big\",\"source\":\"compact\"}' | bash '$INJECT'"
  [ "$status" -eq 0 ]
  printf '%s' "$output" > "$BATS_TEST_TMPDIR/big.json"
  python3 -c 'import json,sys; c=json.load(open(sys.argv[1]))["hookSpecificOutput"]["additionalContext"]; s=c[c.index("## Compaction @"):]; assert len(s)==2500, len(s)' "$BATS_TEST_TMPDIR/big.json"
}

@test "compact read-back: silent and exit 0 for another source, no handoff file, a hostile id or garbage" {
  h="$BATS_TEST_TMPDIR/handoffs-ci3"; mkdir -p "$h"; echo "## Compaction @ x" > "$h/sid-s.md"
  run env CLAUDE_HANDOFF_DIR="$h" bash -c "printf '%s' '{\"session_id\":\"sid-s\",\"source\":\"startup\"}' | bash '$INJECT'"; allowed
  run env CLAUDE_HANDOFF_DIR="$h" bash -c "printf '%s' '{\"session_id\":\"sid-s\",\"source\":\"resume\"}' | bash '$INJECT'"; allowed
  run env CLAUDE_HANDOFF_DIR="$h" bash -c "printf '%s' '{\"session_id\":\"sid-none\",\"source\":\"compact\"}' | bash '$INJECT'"; allowed
  echo "## Compaction @ secret" > "$BATS_TEST_TMPDIR/evil.md"
  run env CLAUDE_HANDOFF_DIR="$h" bash -c "printf '%s' '{\"session_id\":\"../evil\",\"source\":\"compact\"}' | bash '$INJECT'"; allowed
  run env CLAUDE_HANDOFF_DIR="$h" bash -c "printf 'not json' | bash '$INJECT'"; allowed
  run env CLAUDE_HANDOFF_DIR="$h" bash -c "bash '$INJECT' </dev/null"; allowed
  # positive control in the same dir: the matching source does inject
  run env CLAUDE_HANDOFF_DIR="$h" bash -c "printf '%s' '{\"session_id\":\"sid-s\",\"source\":\"compact\"}' | bash '$INJECT'"
  [ "$status" -eq 0 ]; [[ "$output" == *'"additionalContext"'* ]]
}

@test "wiring: the read-back is registered as a SessionStart hook with matcher compact" {
  python3 - "$ROOT" <<'PY2'
import json, os, sys
h = json.load(open(os.path.join(sys.argv[1], "hooks", "hooks.json")))
groups = [g for g in h["hooks"]["SessionStart"] if any("compact-handoff-inject.sh" in x["command"] for x in g["hooks"])]
assert len(groups) == 1 and groups[0].get("matcher") == "compact", groups
assert any("session-start.sh" in x["command"] for g in h["hooks"]["SessionStart"] if "matcher" not in g for x in g["hooks"])
PY2
}

# ───────────────────────────── wiring ─────────────────────────────

@test "wiring: every hook script parses (bash -n) and is executable" {
  for f in "$ROOT"/hooks/*.sh "$ROOT"/scripts/*.sh; do
    bash -n "$f"
    [ -x "$f" ]
  done
}

@test "wiring: hooks.json is valid and every command points at a script that exists" {
  python3 - "$ROOT" <<'PY'
import json, os, re, sys
root = sys.argv[1]
h = json.load(open(os.path.join(root, "hooks", "hooks.json")))
cmds = [x["command"] for ev in h["hooks"].values() for grp in ev for x in grp["hooks"]]
assert cmds, "no hook commands"
for c in cmds:
    m = re.search(r'\$\{CLAUDE_PLUGIN_ROOT\}/([^"]+)"', c)
    assert m, "command does not use ${CLAUDE_PLUGIN_ROOT}: " + c
    p = os.path.join(root, m.group(1))
    assert os.path.isfile(p), "missing " + p
assert set(h["hooks"]) == {"SessionStart", "PreToolUse", "PostToolUse", "PreCompact"}, sorted(h["hooks"])
PY
}

@test "wiring: no \$<digit> anywhere in commands/*.md or skills/*/SKILL.md — the harness substitutes positional arguments there" {
  python3 - "$ROOT" <<'PY'
import glob, os, re, sys
root = sys.argv[1]; bad = []
files = glob.glob(os.path.join(root, "commands", "*.md")) + glob.glob(os.path.join(root, "skills", "*", "SKILL.md"))
assert any("/skills/" in f for f in files), "no skill found — glob broken?"
for f in sorted(files):
    for i, line in enumerate(open(f), 1):
        if re.search(r"\$[0-9]", line):
            bad.append("%s:%d: %s" % (os.path.relpath(f, root), i, line.rstrip()))
assert not bad, "\n".join(bad)
PY
}

@test "wiring: every skills/<name>/SKILL.md has frontmatter whose name is its directory and a one-line description" {
  python3 - "$ROOT" <<'PY'
import glob, os, re, sys
root = sys.argv[1]
skills = sorted(glob.glob(os.path.join(root, "skills", "*", "SKILL.md")))
assert skills, "no skills found"
for f in skills:
    text = open(f).read()
    m = re.match(r"---\n(.*?)\n---\n", text, re.S)
    assert m, "no frontmatter: " + f
    fm = dict(l.split(": ", 1) for l in m.group(1).splitlines())
    assert fm.get("name") == os.path.basename(os.path.dirname(f)), (f, fm.get("name"))
    assert 0 < len(fm.get("description", "")) <= 500, (f, len(fm.get("description", "")))
PY
}

@test "wiring: review-backend.conf.example is sourceable and names every key the script reads; the schema is valid JSON" {
  bash -n "$ROOT/scripts/review-backend.conf.example"
  ( . "$ROOT/scripts/review-backend.conf.example" )
  for k in REVIEWER CODEX_REVIEW_MODEL CLAUDE_REVIEW_MODEL CLAUDE_REVIEW_MAX_TURNS REVIEW_CUSTOM_CMD; do
    grep -q "^$k=" "$ROOT/scripts/review-backend.conf.example"
    grep -q "$k" "$ROOT/scripts/review-backend.sh"
  done
  python3 -c 'import json,sys; s=json.load(open(sys.argv[1])); assert s["required"]==["verdict","summary","findings"], s["required"]' "$ROOT/scripts/review-findings.schema.json"
}

@test "wiring: plugin.json and marketplace.json agree on name and version" {
  python3 - "$ROOT" <<'PY'
import json, os, sys
root = sys.argv[1]
p = json.load(open(os.path.join(root, ".claude-plugin", "plugin.json")))
m = json.load(open(os.path.join(root, ".claude-plugin", "marketplace.json")))
entry = [e for e in m["plugins"] if e["name"] == p["name"]]
assert entry, "plugin %s not listed in marketplace.json" % p["name"]
assert entry[0]["version"] == p["version"], (entry[0]["version"], p["version"])
assert os.path.isdir(os.path.join(root, p["outputStyles"])), p["outputStyles"]
PY
}

@test "wiring: sync-commands.sh — --help needs no conf; a missing conf is a clear error, not a silent run" {
  run bash "$ROOT/scripts/sync-commands.sh" --conf="$BATS_TEST_TMPDIR/nope.conf" --help
  [ "$status" -eq 0 ]; [[ "$output" == *"--check"* ]]
  run bash "$ROOT/scripts/sync-commands.sh" --conf="$BATS_TEST_TMPDIR/nope.conf" --check
  [ "$status" -eq 1 ]; [[ "$output" == *"No config at"* ]]
}

@test "wiring: sync-commands.sh sources the conf and pre-flights hosts before touching anything" {
  conf="$BATS_TEST_TMPDIR/sync.conf"
  cat > "$conf" <<EOF
SERVERS=(nohost.invalid)
COMMANDS=(plan.md)
OUTPUT_STYLES=(terse.md)
ACTIVE_STYLE_NAME="Terse"; ACTIVE_STYLE_FILE="terse.md"
LOCAL_CLAUDE_DIR="$ROOT"
SSH_TIMEOUT=2
EOF
  run bash "$ROOT/scripts/sync-commands.sh" --conf="$conf" --check
  [ "$status" -eq 1 ]
  [[ "$output" == *"checking 1 server(s)"* ]]
  [[ "$output" == *"nohost.invalid (unreachable"* ]]
  [[ "$output" == *"No reachable servers"* ]]
  # a conf naming a file that does not exist locally is refused before any SSH happens
  printf 'SERVERS=(nohost.invalid)\nCOMMANDS=(does-not-exist.md)\nLOCAL_CLAUDE_DIR="%s"\n' "$ROOT" > "$conf"
  run bash "$ROOT/scripts/sync-commands.sh" --conf="$conf" --check
  [ "$status" -eq 1 ]; [[ "$output" == *"Missing locally"* ]]
}

@test "wiring: sync-commands.sh leaves __pycache__/ and .DS_Store out of every transfer" {
  fake="$BATS_TEST_TMPDIR/bin"; mkdir -p "$fake"
  printf '#!/bin/sh\nexit 0\n' > "$fake/ssh"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/rsync.log"\nexit 0\n' "$BATS_TEST_TMPDIR" > "$fake/rsync"
  chmod +x "$fake/ssh" "$fake/rsync"
  conf="$BATS_TEST_TMPDIR/sync.conf"
  printf 'SERVERS=(fakehost)\nCOMMANDS=(plan.md)\nSKILLS=(browser-mcp)\nLOCAL_CLAUDE_DIR="%s"\nSSH_TIMEOUT=2\n' "$ROOT" > "$conf"
  PATH="$fake:$PATH" run bash "$ROOT/scripts/sync-commands.sh" --conf="$conf" --no-activate
  [ "$status" -eq 0 ]
  [ "$(grep -c . "$BATS_TEST_TMPDIR/rsync.log")" -ge 2 ]
  [ "$(grep -c -- '--exclude=__pycache__/ --exclude=.DS_Store' "$BATS_TEST_TMPDIR/rsync.log")" -eq "$(grep -c . "$BATS_TEST_TMPDIR/rsync.log")" ]
  grep -q 'skills/browser-mcp' "$BATS_TEST_TMPDIR/rsync.log"
}
