#!/usr/bin/env bats
# headed-browser-guard tests. Run from the repo root: bats tests/

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  HEADED="$ROOT/hooks/headed-browser-guard.sh"
}

# hook <tool_name> <tool_input as JSON>
hook() {
  python3 -c 'import json,sys; print(json.dumps({"tool_name": sys.argv[1], "tool_input": json.loads(sys.argv[2])}))' "$1" "$2" \
    | bash "$HEADED"
}
hook_bash() { hook Bash "$(python3 -c 'import json,sys; print(json.dumps({"command": sys.argv[1]}))' "$1")"; }
blocked() { [ "$status" -eq 2 ]; [[ "$output" == *"BLOCKED"* ]]; }
allowed() { [ "$status" -eq 0 ]; [ -z "$output" ]; }

@test "headed guard: is executable" {
  [ -x "$HEADED" ]
}

# ── denied ──

@test "headed guard: blocks Write of a .py with headless=False" {
  run hook Write '{"file_path":"/tmp/x/shoot.py","content":"b = p.chromium.launch(channel=\"chrome\", headless=False)"}'
  blocked
}

@test "headed guard: blocks Write of a .mjs with headless: false" {
  run hook Write '{"file_path":"/tmp/x/a.mjs","content":"const b = await puppeteer.launch({ headless: false })"}'
  blocked
}

@test "headed guard: blocks Edit of a .ts with a JSON-style \"headless\": false" {
  run hook Edit '{"file_path":"/tmp/x/a.ts","old_string":"a","new_string":"launch({\"headless\": false})"}'
  blocked
}

@test "headed guard: blocks MultiEdit of a .py with headless=0" {
  run hook MultiEdit '{"file_path":"/tmp/x/a.py","edits":[{"old_string":"a","new_string":"launch(headless=0)"}]}'
  blocked
}

@test "headed guard: blocks Write of a .js with page.pause()" {
  run hook Write '{"file_path":"/tmp/x/a.js","content":"await page.pause()"}'
  blocked
}

@test "headed guard: blocks npx playwright test --headed" {
  run hook_bash 'npx playwright test --headed'
  blocked
}

@test "headed guard: blocks --no-headless" {
  run hook_bash 'chrome-devtools start --no-headless --sessionId abc'
  blocked
}

@test "headed guard: blocks PWDEBUG=1" {
  run hook_bash 'PWDEBUG=1 python3 run.py'
  blocked
}

@test "headed guard: blocks headless=False in inline python" {
  run hook_bash 'python3 -c "from playwright.sync_api import sync_playwright as s; s().start().chromium.launch(headless=False)"'
  blocked
}

@test "headed guard: blocks a search that is not the command word (cd … && grep)" {
  # Documented residual: only a command that STARTS with a search tool is exempt.
  run hook_bash 'cd skills && grep -rn headless=False .'
  blocked
}

@test "headed guard: blocks playwright test --debug and --ui" {
  run hook_bash 'npx playwright test --debug'
  blocked
  run hook_bash 'npx playwright test e2e/login.spec.ts --ui'
  blocked
}

@test "headed guard: blocks a quoted PWDEBUG=\"1\" and PWDEBUG=console" {
  run hook_bash 'PWDEBUG="1" npx playwright test'
  blocked
  run hook_bash "PWDEBUG='1' python3 run.py"
  blocked
  run hook_bash 'PWDEBUG=console python3 run.py'
  blocked
}

@test "headed guard: a search exempts nothing chained after it" {
  run hook_bash 'git diff --stat && npx playwright test --headed'
  blocked
  run hook_bash 'grep -c x a.txt; npx playwright test --headed'
  blocked
  run hook_bash 'rg -l foo || PWDEBUG=1 python3 run.py'
  blocked
  run hook_bash $'git log -1\nnpx playwright test --headed'
  blocked
  run hook_bash 'grep x $(npx playwright test --headed)'
  blocked
}

@test "headed guard: a commit message does not hide a chained launch" {
  run hook_bash "git commit -m 'docs' && npx playwright test --headed"
  blocked
}

@test "headed guard: an Edit of a file without the marker on disk is blocked" {
  f="$BATS_TEST_TMPDIR/plain.py"
  printf 'from playwright.sync_api import sync_playwright\n' > "$f"
  run hook Edit "{\"file_path\":\"$f\",\"old_string\":\"a\",\"new_string\":\"launch(headless=False)\"}"
  blocked
}

@test "headed guard: a large Write payload is still judged (stdin, not argv)" {
  f="$BATS_TEST_TMPDIR/big.json"
  python3 -c 'import json; print(json.dumps({"tool_name":"Write","tool_input":{"file_path":"/tmp/x/big.py","content":"x = 1\n" * 200000 + "launch(headless=False)\n"}}))' > "$f"
  [ "$(wc -c < "$f")" -gt 1000000 ]
  run bash "$HEADED" < "$f"
  blocked
}

# ── allowed ──

@test "headed guard: the headed-ok marker in the command lets it through" {
  run hook_bash 'chrome-devtools start --no-headless --sessionId abc  # headed-ok: user asked to watch'
  allowed
}

@test "headed guard: the headed-ok marker in the file lets it through" {
  run hook Write '{"file_path":"/tmp/x/watch.py","content":"# headed-ok: user watches the flow\nlaunch(headless=False)"}'
  allowed
}

@test "headed guard: an Edit of a file that already carries the marker passes" {
  f="$BATS_TEST_TMPDIR/watch.py"
  printf '# headed-ok: the user watches this flow\nlaunch()\n' > "$f"
  run hook Edit "{\"file_path\":\"$f\",\"old_string\":\"launch()\",\"new_string\":\"launch(headless=False)\"}"
  allowed
  run hook MultiEdit "{\"file_path\":\"$f\",\"edits\":[{\"old_string\":\"launch()\",\"new_string\":\"launch(headless=False)\"}]}"
  allowed
}

@test "headed guard: the text of a commit or tag message is not judged" {
  run hook_bash "git commit -m 'guard: deny --headed and headless=False launches' -- hooks/x.sh"
  allowed
  run hook_bash 'git add a b && git commit -am "guard: PWDEBUG=1 is denied"'
  allowed
  run hook_bash 'git tag -a v1 --message="playwright test --debug is denied now"'
  allowed
  run hook_bash $'git commit -m "$(cat <<\'EOF\'\nguard: deny --headed\n\nheadless=False too\nEOF\n)"'
  allowed
}

@test "headed guard: a lone search may pipe" {
  run hook_bash 'git log --oneline | grep -- --headed'
  allowed
}

@test "headed guard: allows a plain playwright run" {
  run hook_bash 'npx playwright test e2e/login.spec.ts --reporter=line'
  allowed
}

@test "headed guard: CLAUDE_ALLOW_HEADED=1 turns it off" {
  run bash -c 'printf "%s" "$1" | CLAUDE_ALLOW_HEADED=1 bash "$2"' _ \
    '{"tool_name":"Bash","tool_input":{"command":"npx playwright test --headed"}}' "$HEADED"
  allowed
}

@test "headed guard: allows headless=True" {
  run hook Write '{"file_path":"/tmp/x/a.py","content":"launch(headless=True)"}'
  allowed
}

@test "headed guard: allows --headless=new" {
  run hook_bash 'chrome --headless=new --dump-dom https://example.com'
  allowed
}

@test "headed guard: does not check Markdown" {
  run hook Edit '{"file_path":"/tmp/x/notes.md","old_string":"a","new_string":"never headless=False"}'
  allowed
}

@test "headed guard: allows grep for the pattern" {
  run hook_bash 'grep -rn headless=False skills/'
  allowed
}

@test "headed guard: allows git grep for the pattern" {
  run hook_bash 'git grep -n -- --headed'
  allowed
}

@test "headed guard: allows an unrelated command" {
  run hook_bash 'ls -la'
  allowed
}

@test "headed guard: ignores other tools" {
  run hook Read '{"file_path":"/x/headless=False.py"}'
  allowed
}

@test "headed guard: malformed JSON fails open" {
  run bash -c 'printf "%s" "{headless=False" | bash "$1"' _ "$HEADED"
  allowed
}
