#!/usr/bin/env bats
# proc-pattern-guard tests. Run from the repo root: bats tests/
# The helpers are the same as in guard.bats (bats files do not share them).

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  PROC="$ROOT/hooks/proc-pattern-guard.sh"
}

hook_bash() {
  python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[1]}}))' "$2" \
    | bash "$1"
}
hook_raw() { printf '%s' "$2" | bash "$1"; }
blocked() { [ "$status" -eq 2 ]; [[ "$output" == *"BLOCKED"* ]]; }
allowed() { [ "$status" -eq 0 ]; [ -z "$output" ]; }

# ───────────────────────────── proc-pattern-guard ─────────────────────────────

@test "proc guard: is executable (settings.json-style hooks run it by path; without +x it exits 126 = no verdict)" {
  [ -x "$PROC" ]
}

@test "proc guard: blocks pkill -f with a path pattern" {
  run hook_bash "$PROC" 'pkill -f "dist/server/entry.mjs" -n'
  blocked
}

@test "proc guard: blocks sudo pkill" {
  run hook_bash "$PROC" 'sudo pkill node'
  blocked
}

@test "proc guard: blocks killall after cd" {
  run hook_bash "$PROC" 'cd /tmp && killall node'
  blocked
}

@test "proc guard: blocks pkill behind xargs" {
  run hook_bash "$PROC" 'echo x | xargs -n 1 pkill'
  blocked
}

@test "proc guard: blocks pkill inside ssh's quoted command" {
  run hook_bash "$PROC" 'ssh -n host '\''pkill -f php-fpm'\'''
  blocked
}

@test "proc guard: blocks pgrep -f inside bash -c" {
  run hook_bash "$PROC" 'bash -c "pgrep -f x"'
  blocked
}

@test "proc guard: blocks pgrep -af" {
  run hook_bash "$PROC" 'pgrep -af batch_job'
  blocked
}

@test "proc guard: blocks pgrep -f in \$(…)" {
  run hook_bash "$PROC" 'x=$(pgrep -f y); echo $x'
  blocked
}

@test "proc guard: blocks pgrep --full" {
  run hook_bash "$PROC" 'pgrep --full x'
  blocked
}

@test "proc guard: blocks pgrep -f in \$(…) inside double quotes" {
  run hook_bash "$PROC" 'kill "$(pgrep -f job)"'
  blocked
}

@test "proc guard: blocks a pgrep -f watcher loop in bash -c" {
  run hook_bash "$PROC" 'bash -c '\''while pgrep -f "batch job" >/dev/null; do sleep 60; done'\'''
  blocked
}

@test "proc guard: blocks PROC_PATTERN_OK without a bracket class" {
  run hook_bash "$PROC" 'PROC_PATTERN_OK=1 pgrep -f "batch_job"'
  blocked
}

@test "proc guard: blocks pkill by absolute path" {
  run hook_bash "$PROC" '/usr/bin/pkill -x node'
  blocked
}

@test "proc guard: blocks pkill on the second line" {
  run hook_bash "$PROC" $'ls\npkill -9 chrome'
  blocked
}

@test "proc guard: blocks pgrep -fl in ssh behind timeout" {
  run hook_bash "$PROC" 'timeout 20 ssh host '\''pgrep -fl deploy'\'''
  blocked
}

@test "proc guard: blocks killall of a system daemon plus another process" {
  run hook_bash "$PROC" 'killall Dock node'
  blocked
}

@test "proc guard: allows kill by PID" {
  run hook_bash "$PROC" 'kill -INT 12345'
  allowed
}

@test "proc guard: allows pgrep -x" {
  run hook_bash "$PROC" 'pgrep -x node'
  allowed
}

@test "proc guard: allows pgrep -P" {
  run hook_bash "$PROC" 'pgrep -P 12345'
  allowed
}

@test "proc guard: allows plain pgrep name" {
  run hook_bash "$PROC" 'pgrep node'
  allowed
}

@test "proc guard: allows pgrep -F pidfile" {
  run hook_bash "$PROC" 'pgrep -F /tmp/job.pid'
  allowed
}

@test "proc guard: allows ps -p" {
  run hook_bash "$PROC" 'ps -p 1 -o command='
  allowed
}

@test "proc guard: allows grep for the word" {
  run hook_bash "$PROC" 'grep -n pkill notes.md'
  allowed
}

@test "proc guard: allows git log --grep" {
  run hook_bash "$PROC" 'git log --grep pkill'
  allowed
}

@test "proc guard: allows a quoted commit message" {
  run hook_bash "$PROC" 'git commit -m "docs: no; pkill here"'
  allowed
}

@test "proc guard: allows PROC_PATTERN_OK with a bracket class" {
  run hook_bash "$PROC" 'PROC_PATTERN_OK=1 pgrep -f "batch_jo[b] --model x"'
  allowed
}

@test "proc guard: allows pgrep -x -f with the exact argv inside ssh" {
  run hook_bash "$PROC" 'ssh -n host '\''pgrep -x -f "bash /srv/app/deploy.sh" >/dev/null && echo running'\'''
  allowed
}

@test "proc guard: allows killall -HUP mDNSResponder" {
  run hook_bash "$PROC" 'killall -HUP mDNSResponder'
  allowed
}

@test "proc guard: allows killall of a system daemon with a redirect" {
  run hook_bash "$PROC" 'killall -HUP mDNSResponder 2>&1 && echo flushed'
  allowed
}

@test "proc guard: allows killall Dock" {
  run hook_bash "$PROC" 'killall Dock'
  allowed
}

@test "proc guard: allows pkill inside a heredoc body" {
  run hook_bash "$PROC" $'cat <<\'EOF\' > note.md\npkill -f x\nEOF\necho done'
  allowed
}

@test "proc guard: allows a comment line" {
  run hook_bash "$PROC" $'# pkill -f x would be wrong\nls'
  allowed
}

@test "proc guard: ignores other tools and malformed JSON" {
  run hook_raw "$PROC" '{"tool_name":"Read","tool_input":{"file_path":"/x/pkill.md"}}'
  allowed
  run hook_raw "$PROC" '{"tool_name":"Bash", pkill'
  allowed
}

@test "proc guard: the reason names the PID alternative" {
  run hook_bash "$PROC" 'pkill -f x'
  blocked
  [[ "$output" == *"kill -INT <pid>"* ]]
}

# ── Codex review of v0.9.0: bypasses and false blocks ──

@test "proc guard: a here-string does not open a heredoc that hides the next line" {
  run hook_bash "$PROC" $'cat <<< input\npkill worker'
  blocked
}

@test "proc guard: a quoted <<END with no terminator hides nothing" {
  run hook_bash "$PROC" $'grep \'<<END\' f\npkill worker'
  blocked
}

@test "proc guard: an apostrophe in a comment does not hide the next line" {
  run hook_bash "$PROC" $'# don\'t match by name\npkill worker'
  blocked
}

@test "proc guard: a word that looks like a placeholder does not crash the guard" {
  run hook_bash "$PROC" 'pgrep -f Q5'
  blocked
  [[ "$output" != *"Traceback"* ]]
}

@test "proc guard: a quoted flag is still a flag" {
  run hook_bash "$PROC" "pgrep '-f' worker"
  blocked
}

@test "proc guard: sudo --user takes a value" {
  run hook_bash "$PROC" 'sudo --user nobody pkill worker'
  blocked
}

@test "proc guard: allows the lookup command -v pkill" {
  run hook_bash "$PROC" 'command -v pkill'
  allowed
}

@test "proc guard: blocks killall -m (regex) even on a system daemon name" {
  run hook_bash "$PROC" 'killall -m Dock'
  blocked
}

@test "proc guard: allows a system-daemon killall with a spaced redirect" {
  run hook_bash "$PROC" 'killall -HUP mDNSResponder > /dev/null'
  allowed
}

@test "proc guard: allows a search whose pattern follows an ssh word" {
  run hook_bash "$PROC" "git grep -e ssh -e 'pkill -f'"
  allowed
}

@test "proc guard: an escaped quote inside \$'…' does not end the string" {
  cmd=$(cat <<'X'
t $'grep \'<<END\' f\npkill worker' 2
X
)
  run hook_bash "$PROC" "$cmd"
  allowed
}

@test "proc guard: a pkill after a closed \$'…' string is still seen" {
  cmd=$(cat <<'X'
echo $'it\'s'; pkill worker
X
)
  run hook_bash "$PROC" "$cmd"
  blocked
}
