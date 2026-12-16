#!/usr/bin/env bats
# Tests for scripts/rules-budget.py: throwaway repo, boundary sizes, a real `git commit` against the
# documented pre-commit hook. Run from the repo root: bats tests/

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  S="${RULES_BUDGET_SCRIPT:-$ROOT/scripts/rules-budget.py}"
  T="$BATS_TEST_TMPDIR"
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
  RULES=.claude/rules
  R="$T/repo"; mkdir -p "$R/$RULES/sub" "$R/pkg"; cd "$R"; git init -q
}

# mk <path> <total chars> [frontmatter]: a file with exactly that many CHARACTERS (body: multi-byte ü)
mk() {
  python3 - "$1" "$2" "${3-paths: src/**}" <<'PY'
import sys
path, size, fm = sys.argv[1], int(sys.argv[2]), sys.argv[3].replace("\\n", "\n")
head = f"---\n{fm}\n---\n" if fm else ""
open(path, "w", encoding="utf-8").write(head + "ü" * (size - len(head)))
PY
}
gate() { local rc=0; python3 "$S" --staged >/dev/null 2>"$T/err" || rc=$?; echo "$rc"; }
audit() { local rc=0; python3 "$S" >"$T/out" 2>&1 || rc=$?; echo "$rc"; }
restore() { git reset -q; git checkout -q -- "$RULES"; }
stage() { git add "${1:-$RULES}"; }

@test "rules-budget: the ceiling counts characters; own max_chars raises it; shrinking always passes" {
  [ "$(audit)" -eq 0 ]
  mk $RULES/a.md 25000; stage; [ "$(gate)" -eq 0 ]; [ "$(audit)" -eq 0 ]; git commit -qm a
  mk $RULES/a.md 25001; stage; [ "$(gate)" -eq 1 ]; [ "$(audit)" -eq 1 ]
  grep -q 'OVER' "$T/out"
  mk $RULES/a.md 25001 'max_chars: 26000\npaths:\n  - "src/**"'; stage; [ "$(gate)" -eq 0 ]
  mk $RULES/a.md 24001 'max_chars: 24000\npaths: src/**'; stage; [ "$(gate)" -eq 0 ]
}

@test "rules-budget: an oversized file may shrink but not grow, nor raise its ceiling and grow at once" {
  mk $RULES/big.md 50000; stage; [ "$(gate)" -eq 1 ]; git commit -qm big
  mk $RULES/big.md 49000; stage; [ "$(gate)" -eq 0 ]
  mk $RULES/big.md 50001; stage; [ "$(gate)" -eq 1 ]
  grep -q '50,000 -> 50,001' "$T/err"
  mk $RULES/big.md 50001 'max_chars: 60000\npaths: src/**'; stage; [ "$(gate)" -eq 1 ]
  mk $RULES/big.md 50000 'max_chars: 60000\npaths: src/**'; stage; [ "$(gate)" -eq 0 ]
  restore
  git mv $RULES/big.md $RULES/big2.md; [ "$(gate)" -eq 0 ]          # pure rename
  git mv $RULES/big2.md $RULES/big.md
  echo x > pkg/x.py; stage pkg; [ "$(gate)" -eq 0 ]                 # unrelated commit next to it
}

@test "rules-budget: a new rule whose paths: Claude Code cannot read is refused" {
  mk $RULES/sub/n.md 100 ''; stage; [ "$(gate)" -eq 1 ]
  for bad in 'paths:' 'paths: []' 'paths: null' 'paths: ~' 'paths: ["src/**"' 'paths: "src/**' \
             'paths:\n  - "src/**"\n  broken' 'paths:\n  - ""' 'paths:\n  - **/*.sh' 'paths:\n  - {a,b}/**' \
             'paths:\n  - "a/**"\n  - **/*.sh' 'paths: [**/*.sh]' 'paths: ["a/**", **/*.sh]'; do
    mk $RULES/sub/n.md 100 "$bad"; stage
    [ "$(gate)" -eq 1 ] || { echo "accepted: $bad"; false; }
  done
}

@test "rules-budget: readable paths: forms pass" {
  for good in 'paths: **/*.sh' 'paths: {a,b}/**' 'paths: src/**' 'paths: src/**, lib/**' \
              'paths: ["a/**", "b/*.{ts,tsx}"]' 'paths: [\n  "a/**",\n  "b/**"\n]' \
              'paths:\n- a/**\n# note\n- "b/**"  # why\nmax_chars: 900' '# top\npaths:\n  - "**/*.md"' \
              'paths:\n  - "x/**"'; do
    mk $RULES/sub/n.md 200 "$good"; stage
    [ "$(gate)" -eq 0 ] || { echo "refused: $good"; cat "$T/err"; false; }
  done
}

@test "rules-budget: CRLF, symlinks, package rules, non-ASCII names, index over working tree" {
  mk $RULES/a.md 25000; stage; git commit -qm a
  mk $RULES/a.md 300 'max_chars: 100\npaths: src/**'
  python3 -c "import sys; p = sys.argv[1]; t = open(p, encoding='utf-8').read(); open(p, 'w', encoding='utf-8', newline='').write(t.replace('\n', '\r\n'))" $RULES/a.md
  git rm -q --cached $RULES/a.md; git commit -qm gone; stage
  [ "$(gate)" -eq 1 ]
  grep -q 'ceiling 100$' "$T/err"                                  # its own ceiling, not "unscoped"
  git reset -q; mk $RULES/a.md 25000; stage; git commit -qm back
  ln -s ../../pkg/real.md $RULES/l.md; stage; [ "$(gate)" -eq 0 ]; git commit -qm link
  rm $RULES/l.md; mk $RULES/l.md 30000; stage; [ "$(gate)" -eq 1 ]
  git reset -q; rm $RULES/l.md; git checkout -q -- $RULES
  mkdir -p pkg/.claude/rules; mk pkg/.claude/rules/p.md 100 ''; stage pkg
  [ "$(gate)" -eq 0 ]; git commit -qm pkgrule                      # loads with its directory only
  git mv pkg/.claude/rules/p.md $RULES/p.md; [ "$(gate)" -eq 1 ]   # moved to the root: every session
  git mv $RULES/p.md pkg/.claude/rules/p.md
  mk $RULES/ü.md 30000; stage; [ "$(gate)" -eq 1 ]; git rm -qf $RULES/ü.md
  mk $RULES/a.md 30000; stage; mk $RULES/a.md 100; [ "$(gate)" -eq 1 ]
}

@test "rules-budget: nested CLAUDE.md is listed, not gated; worktree copies are not counted" {
  mk pkg/CLAUDE.md 60000 ''
  mkdir -p .claude/worktrees/w/pkg; mk .claude/worktrees/w/pkg/CLAUDE.md 70000 ''
  audit >/dev/null
  grep -q 'pkg/CLAUDE.md' "$T/out"
  run grep -q worktrees "$T/out"; [ "$status" -eq 1 ]
  grep -q 'cut off in a 200K window' "$T/out"
  stage pkg; [ "$(gate)" -eq 0 ]
}

@test "rules-budget: the documented hook stops a real commit, also a pathspec one, and never on a crash" {
  python3 "$S" --help | sed -n '/^# --- hook ---$/,/^# --- end ---$/p' | sed '1d;$d' \
    | sed "s#python3 scripts/rules-budget.py#python3 '$S'#" > .git/hooks/pre-commit
  chmod +x .git/hooks/pre-commit
  grep -q "^out=\$(python3 '$S' --staged" .git/hooks/pre-commit
  mk $RULES/a.md 100; stage; git commit -qm ok
  mk $RULES/a.md 30000; stage
  run git commit -qm bad
  [ "$status" -eq 1 ]
  printf '%s\n' "$output" | grep -q 'rules-budget: commit stopped'
  run git commit -qm bad -- $RULES/a.md
  [ "$status" -eq 1 ]
  mk $RULES/a.md 20000
  run git commit -qm good -- $RULES/a.md
  [ "$status" -eq 0 ]
  # a gate that cannot run (here: the script is gone) warns and lets the commit through
  sed -i.bak "s#'$S'#'$T/missing.py'#" .git/hooks/pre-commit
  mk $RULES/a.md 30000; stage
  run git commit -qm unchecked
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -q 'commit NOT checked'
}

@test "rules-budget: outside a repo the check says NOT CHECKED and exits 2" {
  cd "$T"
  run python3 "$S"
  [ "$status" -eq 2 ]
  printf '%s\n' "$output" | grep -q 'NOT CHECKED'
}
