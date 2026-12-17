#!/usr/bin/env bats
# Tests for scripts/review-marker-inherit.py: a forked session takes over the /critical-review
# session files of the session it was forked from. Run from the repo root: bats tests/

T0=1797000000

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  INHERIT="${INHERIT_SCRIPT:-$ROOT/scripts/review-marker-inherit.py}"
  M="$BATS_TEST_TMPDIR/markers"; P="$BATS_TEST_TMPDIR/projects"
  mkdir -p "$M" "$P/proj"
  export REVIEW_MARKER_DIR="$M" REVIEW_PROJECTS_DIR="$P"
}

# transcript <sid> [<parent> [<epoch of the last copied record> [nostamp]]]
# Two records copied from <parent>, a non-JSON line, and a message that merely contains the word.
transcript() {
  python3 - "$P/proj/$1.jsonl" "$1" "${2:-}" "${3:-$((T0 + 100))}" "${4:-}" <<'PY'
import json, sys
from datetime import datetime, timezone
out, sid, parent, copied, nostamp = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), sys.argv[5]
recs = [{"type": "session-owner", "sessionId": sid}]
if parent:
    for t in (copied - 50, copied):
        r = {"type": "user", "sessionId": sid, "forkedFrom": {"sessionId": parent, "messageUuid": "x"}}
        if not nostamp:
            r["timestamp"] = datetime.fromtimestamp(t, timezone.utc).isoformat().replace("+00:00", "Z")
        recs.append(r)
recs.append({"type": "user", "sessionId": sid, "text": 'the word "forkedFrom" in a message',
             "timestamp": "2030-01-01T00:00:00Z"})
open(out, "w").write("not json\n" + "".join(json.dumps(r) + "\n" for r in recs))
PY
}

# cid <label>: a fixed 40-hex commit id for a label. The script only takes real ids as a base.
cid() { printf '%s' "$1" | git hash-object --stdin; }

# mark <kind> <sid> <epoch> <label> [nopair]: commit (+ dirty + blobs) files with that mtime. The commit
# file holds cid <label>, the others "<label>-<part>"; get maps the id back to "<label>-commit".
mark() {
  local part parts="commit dirty blobs" f
  [ "${5:-}" = nopair ] && parts=commit
  for part in $parts; do
    f="$M/claude-session-$1-$part-$2"
    if [ "$part" = commit ]; then
      cid "$4" > "$f"; printf '%s %s\n' "$(cid "$4")" "$4" >> "$BATS_TEST_TMPDIR/labels"
    else
      printf '%s' "$4-$part" > "$f"
    fi
    python3 -c 'import os, sys; os.utime(sys.argv[1], (int(sys.argv[2]),) * 2)' "$f" "$3"
  done
}

get() {
  local v
  v=$(cat "$M/claude-session-$1-$2-$3" 2>/dev/null) || { echo ABSENT; return; }
  if [ "$2" = commit ] && [ -f "$BATS_TEST_TMPDIR/labels" ]; then
    local id label
    while read -r id label; do [ "$id" = "$v" ] && { echo "$label-commit"; return; }; done < "$BATS_TEST_TMPDIR/labels"
  fi
  printf '%s\n' "$v"
}
stamps() { python3 -c 'import os, sys; d = sys.argv[1]; print(sorted((f, os.stat(os.path.join(d, f)).st_mtime_ns) for f in os.listdir(d)))' "$M"; }

@test "inherit: a fork gets both complete sets; a second run changes nothing and names the start again" {
  transcript old; transcript new old
  mark last-review old $((T0 + 10)) R; mark start old "$T0" S
  run python3 "$INHERIT" new
  [ "$status" -eq 0 ]
  for part in commit dirty blobs; do
    [ "$(get last-review "$part" new)" = "R-$part" ]
    [ "$(get start "$part" new)" = "S-$part" ]
  done
  printf '%s\n' "$output" | grep -qx "fork of old: conversation start $(cid S)"
  before=$(stamps)
  run python3 "$INHERIT" new
  [ "$status" -eq 0 ]
  [ "$output" = "fork of old: conversation start $(cid S)" ]
  [ "$(stamps)" = "$before" ]
}

@test "inherit: a review the parent ran AFTER the fork is not taken, the parent's start still is" {
  transcript new old
  mark last-review old $((T0 + 500)) LATER; mark start old "$T0" S
  python3 "$INHERIT" new
  [ "$(get last-review commit new)" = ABSENT ]
  [ "$(get start commit new)" = S-commit ]
}

@test "inherit: the fork's own last review stays; its later start is replaced by the parent's" {
  transcript new old
  mark last-review old $((T0 + 10)) R; mark last-review new $((T0 + 200)) OWN
  mark start old "$T0" S; mark start new $((T0 + 150)) LATE
  python3 "$INHERIT" new
  [ "$(get last-review commit new)" = OWN-commit ]
  [ "$(get start commit new)" = S-commit ]
  [ "$(get start dirty new)" = S-dirty ]
}

@test "inherit: a parent without a dirty/blobs pair drops the fork's pair instead of mixing" {
  transcript new old
  mark start old "$T0" S nopair; mark start new $((T0 + 150)) LATE
  python3 "$INHERIT" new
  [ "$(get start commit new)" = S-commit ]
  [ "$(get start dirty new)" = ABSENT ]
  [ "$(get start blobs new)" = ABSENT ]
}

@test "inherit: two forks in a row bring the grandparent's markers, cut off at the FIRST fork" {
  transcript c b $((T0 + 300)); transcript b a $((T0 + 100))
  mark last-review a $((T0 + 50)) R; mark start a "$T0" S
  python3 "$INHERIT" c
  [ "$(get last-review commit c)" = R-commit ]
  [ "$(get start commit c)" = S-commit ]
  rm -f "$M"/claude-session-*-c
  mark last-review a $((T0 + 200)) AFTER-B
  python3 "$INHERIT" c
  [ "$(get last-review commit c)" = ABSENT ]
}

@test "inherit: copied records without a timestamp inherit nothing and say the scope is incomplete" {
  transcript new old $((T0 + 100)) nostamp
  mark last-review old $((T0 + 10)) R; mark start old "$T0" S
  run python3 "$INHERIT" new
  [ "$(get last-review commit new)" = ABSENT ]
  [ "$(get start commit new)" = ABSENT ]
  printf '%s\n' "$output" | grep -q 'scope before the fork is incomplete'
}

@test "inherit: no fork, no transcript, a fork loop: exit 0 and nothing touched" {
  transcript plain; mark start plain "$T0" P
  run python3 "$INHERIT" plain
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(get start commit plain)" = P-commit ]
  run python3 "$INHERIT" missing
  [ "$status" -eq 0 ]
  transcript x y; transcript y x
  run python3 "$INHERIT" x
  [ "$status" -eq 0 ]
}

@test "inherit: an odd own id is refused, an odd parent id is ignored" {
  for bad in ../evil '*' .. ''; do
    run python3 "$INHERIT" "$bad"
    [ "$status" -eq 2 ]
  done
  transcript bad ../../etc/passwd
  run python3 "$INHERIT" bad
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "inherit: a transcript naming two different parents copies nothing" {
  transcript new old
  printf '%s\n' '{"type":"user","sessionId":"new","forkedFrom":{"sessionId":"other"},"timestamp":"2026-12-01T00:00:00Z"}' \
    >> "$P/proj/new.jsonl"
  mark last-review old $((T0 + 10)) R; mark start old "$T0" S
  run python3 "$INHERIT" new
  [ "$status" -eq 0 ]
  [ "$(get last-review commit new)" = ABSENT ]
  [ "$(get start commit new)" = ABSENT ]
}

@test "inherit: a fork whose parent has no start marker left says so and keeps its own" {
  transcript new old
  mark last-review old $((T0 + 10)) R; mark start new $((T0 + 150)) LATE
  run python3 "$INHERIT" new
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -q '^fork of old: no session-start marker from before the fork left'
  [ "$(get start commit new)" = LATE-commit ]
  # a parent that still has one: no warning
  mark start old "$T0" S
  run python3 "$INHERIT" new
  [ "$status" -eq 0 ]
  [ -z "$(printf '%s\n' "$output" | grep 'incomplete')" ]
}

@test "inherit: a start the parent wrote AFTER the fork is not taken, with or without an own start" {
  for own in yes no; do
    rm -f "$M"/claude-session-*
    transcript new old; mark start old $((T0 + 900)) RECREATED
    [ "$own" = yes ] && mark start new $((T0 + 150)) LATE
    run python3 "$INHERIT" new
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" | grep -q 'scope before the fork is incomplete'
    [ -z "$(printf '%s\n' "$output" | grep 'conversation start')" ]
    if [ "$own" = yes ]; then [ "$(get start commit new)" = LATE-commit ]; else [ "$(get start commit new)" = ABSENT ]; fi
  done
}

@test "inherit: two forks, the first start is gone: takes the older start and still says incomplete" {
  transcript c b $((T0 + 300)); transcript b a $((T0 + 100))
  mark start b $((T0 + 150)) B-LATE; mark start c $((T0 + 350)) C-LATE
  run python3 "$INHERIT" c
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -q 'scope before the fork is incomplete'
  [ "$(get start commit c)" = B-LATE-commit ]
}

@test "inherit: a start marker without a commit id (HEAD from a repo without commits) counts as missing" {
  # the own start holds HEAD and is OLDER than the parent's: still replaced by the parent's real start
  transcript new old
  mark start old $((T0 + 20)) S; mark start new "$T0" LATE
  printf 'HEAD\n' > "$M/claude-session-start-commit-new"
  python3 -c 'import os, sys; os.utime(sys.argv[1], (int(sys.argv[2]),) * 2)' "$M/claude-session-start-commit-new" "$T0"
  run python3 "$INHERIT" new
  [ "$status" -eq 0 ]
  [ "$(get start commit new)" = S-commit ]
  # the parent's start holds HEAD, written before the fork: never taken, the scope is incomplete
  rm -f "$M"/claude-session-start-*
  mark start old "$T0" P
  printf 'HEAD\n' > "$M/claude-session-start-commit-old"
  python3 -c 'import os, sys; os.utime(sys.argv[1], (int(sys.argv[2]),) * 2)' "$M/claude-session-start-commit-old" "$T0"
  run python3 "$INHERIT" new
  [ "$(get start commit new)" = ABSENT ]
  printf '%s\n' "$output" | grep -q 'scope before the fork is incomplete'
}

@test "inherit: a failed copy leaves the fork's own set whole and no temp files" {
  [ "$(id -u)" -ne 0 ] || skip "root reads a mode-000 file"
  transcript new old; mark start old "$T0" S; mark start new $((T0 + 150)) LATE
  chmod 000 "$M/claude-session-start-dirty-old"
  run python3 "$INHERIT" new
  chmod 600 "$M/claude-session-start-dirty-old"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -q 'markers not inherited'
  for part in commit dirty blobs; do [ "$(get start "$part" new)" = "LATE-$part" ]; done
  [ "$(ls "$M" | wc -l | tr -d ' ')" -eq 6 ]
}

@test "inherit wiring: /critical-review calls the script and reads the start FILE before the env var" {
  CR="$ROOT/commands/critical-review.md"
  grep -q 'INHERIT="<dir of RB>/review-marker-inherit.py"' "$CR"
  grep -qF '[ -f "$INHERIT" ] && python3 "$INHERIT" "${CLAUDE_SESSION_ID}"' "$CR"
  # The env var holds the fork's own (later) start, so it must only be the fallback.
  [ "$(grep -c '\[ -f "\$MARK" \] && [A-Z_]*=\$(cat "\$MARK")' "$CR")" -eq 2 ]
  [ "$(grep -c '\[ -z "\$[A-Z_]*" \] && [A-Z_]*="\${CLAUDE_SESSION_START_COMMIT:-}"' "$CR")" -eq 2 ]
}

@test "inherit end to end: the real start hook's markers and the command's last-review names" {
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
  R="$BATS_TEST_TMPDIR/repo"; git init -q "$R"; cd "$R"
  echo a > f; git add f; git commit -qm one; first=$(git rev-parse HEAD)
  echo dirty > f
  printf '{"session_id":"par","cwd":"%s","source":"startup"}' "$R" | TMPDIR="$M" bash "$ROOT/hooks/session-start.sh"
  [ -s "$M/claude-session-start-commit-par" ]
  # the names Phase 6 of the command writes, one hour before the fork
  grep -q 'claude-session-last-review-commit-\${CLAUDE_SESSION_ID}' "$ROOT/commands/critical-review.md"
  git rev-parse HEAD > "$M/claude-session-last-review-commit-par"
  printf 'f\n' > "$M/claude-session-last-review-dirty-par"; : > "$M/claude-session-last-review-blobs-par"
  for f in "$M"/claude-session-*-par; do
    python3 -c 'import os, sys, time; t = time.time() - 3600; os.utime(sys.argv[1], (t, t))' "$f"
  done
  git add f; git commit -qm two
  printf '{"session_id":"kid","cwd":"%s","source":"resume"}' "$R" | TMPDIR="$M" bash "$ROOT/hooks/session-start.sh"
  [ "$(cat "$M/claude-session-start-commit-kid")" != "$first" ]      # the hook stamped the fork's own start
  transcript kid par "$(date +%s)"
  run python3 "$INHERIT" kid
  [ "$status" -eq 0 ]
  [ "$(cat "$M/claude-session-start-commit-kid")" = "$first" ]
  [ "$(cat "$M/claude-session-last-review-commit-kid")" = "$first" ]
  cmp "$M/claude-session-start-dirty-kid" "$M/claude-session-start-dirty-par"
}

# The Phase 1 shell block of commands/verify.md, with the harness substitutions applied.
verify_block() {
  awk '/^## Phase 1/{p=1} p&&/^```bash$/{b=1;next} b&&/^```$/{exit} b' "$ROOT/commands/verify.md" \
    | sed -e "s#\${CLAUDE_PLUGIN_ROOT}#$PLUGIN#g" -e "s#\${CLAUDE_SESSION_ID}#$1#g"
}

@test "verify scope: a fork sees the commit from before the fork; a plain session is unchanged" {
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
  PLUGIN="${INHERIT_PLUGIN_ROOT:-$ROOT}"
  R="$BATS_TEST_TMPDIR/repo"; git init -q "$R"; cd "$R"
  echo a > f; git add f; git commit -qm one; first=$(git rev-parse HEAD)
  printf '{"session_id":"par","cwd":"%s","source":"startup"}' "$R" | TMPDIR="$M" bash "$ROOT/hooks/session-start.sh"
  python3 -c 'import os, sys, time; t = time.time() - 3600; os.utime(sys.argv[1], (t, t))' "$M/claude-session-start-commit-par"
  echo b > g; git add g; git commit -qm before-fork
  printf '{"session_id":"kid","cwd":"%s","source":"resume"}' "$R" | TMPDIR="$M" bash "$ROOT/hooks/session-start.sh"
  transcript kid par "$(date +%s)"
  verify_block kid > "$BATS_TEST_TMPDIR/v.sh"
  grep -q review-marker-inherit.py "$BATS_TEST_TMPDIR/v.sh"
  # the env var holds the fork's own later start, as the hook exported it
  run env TMPDIR="$M" CLAUDE_SESSION_START_COMMIT="$(git rev-parse HEAD)" bash "$BATS_TEST_TMPDIR/v.sh"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -q "^Scope: session start $first"
  printf '%s\n' "$output" | grep -q '^ g | 1 +$'
  # a session that is not a fork keeps its own start
  printf '{"session_id":"solo","cwd":"%s","source":"startup"}' "$R" | TMPDIR="$M" bash "$ROOT/hooks/session-start.sh"
  verify_block solo > "$BATS_TEST_TMPDIR/s.sh"
  run env TMPDIR="$M" bash "$BATS_TEST_TMPDIR/s.sh"
  printf '%s\n' "$output" | grep -q "^Scope: session start $(git rev-parse HEAD)"
}
