#!/usr/bin/env python3
"""Give a forked session the /critical-review markers of the session it was forked from.

A fork (`claude --resume <id> --fork-session`, or, sometimes, a session moved to another account) continues the
conversation under a NEW session id, but the session files are keyed by id: the fork finds neither its
last-review marker nor the start the conversation really had, and the start hook stamps a fresh one at
the fork's HEAD, so a review silently loses everything before the fork. Every record a forked transcript
copied from its parent names that parent in `forkedFrom.sessionId`, so the parent's markers can be
copied to the new id.

Two sets, each copied as a whole (commit + dirty + blobs; dirty/blobs complete or absent, never mixed):
  last-review    only if this session has none, and only if the parent wrote it at or before the last
                 copied record: a review the parent ran after the fork is not part of this conversation,
                 and taking its commit as the base would hide this session's own unreviewed commits.
  start          the parent's start is this conversation's start. It replaces a newer one the start
                 hook wrote for the fork (same reason the hook never re-stamps on resume: a later start
                 shrinks the scope). A start the parent wrote AFTER the fork (its marker expired and the
                 parent was resumed) is not the conversation's start and is not taken.
For every fork it prints one line, also on a rerun: `fork of <id>: conversation start <commit>`, or
that the scope before the fork is incomplete.
Walks up a chain of forks; the cutoff is the earliest along the chain. Anything unreadable or unclear
copies nothing: the review then falls back to a WIDER scope, never a narrower one.

usage: review-marker-inherit.py <session-id>     exits 0 (2 only for a wrong usage)
env: REVIEW_MARKER_DIR (default $TMPDIR or /tmp), REVIEW_PROJECTS_DIR (default <config dir>/projects)
"""
import glob
import json
import os
import re
import shutil
import sys
from datetime import datetime

MARKERS = os.environ.get("REVIEW_MARKER_DIR") or os.environ.get("TMPDIR") or "/tmp"
PROJECTS = os.environ.get("REVIEW_PROJECTS_DIR") or os.path.join(
    os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude"), "projects")
SID = re.compile(r"[A-Za-z0-9._-]{1,64}\Z")      # ids become file names and glob patterns
COMMIT = re.compile(r"(?:[0-9a-f]{40}|[0-9a-f]{64})\Z")
MAX_DEPTH = 20


def path(kind, part, sid):
    return os.path.join(MARKERS, f"claude-session-{kind}-{part}-{sid}")


def mtime(p):
    try:
        return os.stat(p).st_mtime if os.path.getsize(p) else None
    except OSError:
        return None


def commit_time(kind, sid):
    """mtime of a commit marker, None if it holds no commit id: in a repo without commits the start hook writes the
    word HEAD, and as a base that would make every later review find nothing to look at."""
    p = path(kind, "commit", sid)
    try:
        with open(p) as fh:
            return mtime(p) if COMMIT.match(fh.read().strip()) else None
    except (OSError, UnicodeDecodeError):
        return None


def parent_of(sid):
    """(parent id, time of the last record copied from it) or (None, None)."""
    for transcript in glob.glob(os.path.join(glob.escape(PROJECTS), "*", glob.escape(sid) + ".jsonl")):
        parent = last = None
        try:
            with open(transcript, errors="replace") as fh:
                for line in fh:
                    if '"forkedFrom"' not in line:
                        continue
                    try:
                        rec = json.loads(line)
                    except ValueError:
                        continue
                    link = rec.get("forkedFrom") if isinstance(rec, dict) else None
                    if not isinstance(link, dict):      # the word inside a message text, not the field
                        continue
                    named = link.get("sessionId")
                    if parent is not None and named != parent:     # two parents: no cutoff can be trusted
                        return None, None
                    parent = named
                    try:
                        ts = datetime.fromisoformat(rec["timestamp"].replace("Z", "+00:00")).timestamp()
                        last = ts if last is None else max(last, ts)
                    except (KeyError, ValueError, AttributeError, TypeError):
                        pass
        except OSError:
            continue
        if isinstance(parent, str) and SID.match(parent) and parent not in (sid, ".", ".."):
            return parent, last
    return None, None


def drop(*files):
    for name in files:
        try:
            os.remove(name)
        except FileNotFoundError:
            pass


def copy_set(kind, src, dst):
    """Replace the whole set or leave it alone: a truncated dirty list would pass other sessions' edits off as ours."""
    pair = [path(kind, p, dst) for p in ("dirty", "blobs")]
    parts = ["dirty", "blobs"] if all(os.path.isfile(path(kind, p, src)) for p in ("dirty", "blobs")) else []
    temps = {p: f"{path(kind, p, dst)}.{os.getpid()}.tmp" for p in parts + ["commit"]}
    try:
        for part, temp in temps.items():
            shutil.copy2(path(kind, part, src), temp)   # keeps the mtime: re-runs are no-ops
        drop(*pair)                                     # a pair from another baseline must not survive
        try:
            for part, temp in temps.items():
                os.replace(temp, path(kind, part, dst))
        except OSError:
            drop(*pair)
            raise
    finally:
        drop(*temps.values())


def main(argv):
    if len(argv) != 1 or not SID.match(argv[0]) or argv[0] in (".", ".."):
        print("usage: review-marker-inherit.py <session-id>", file=sys.stderr)
        return 2
    sid = argv[0]
    need_review = commit_time("last-review", sid) is None
    start = commit_time("start", sid)
    start_src, cutoff, cur, seen = None, None, sid, {sid}
    first_parent, dated = None, True
    for _ in range(MAX_DEPTH):
        parent, copied = parent_of(cur)
        if parent is None or parent in seen:
            break
        seen.add(parent)
        first_parent = first_parent or parent
        if copied is None:                              # no timestamp: nothing above can be dated
            need_review = dated = False
        else:
            cutoff = copied if cutoff is None else min(cutoff, copied)
        if need_review:
            t = commit_time("last-review", parent)
            if t is not None and t <= cutoff:
                copy_set("last-review", parent, sid)
                print(f"last-review marker inherited from {parent}")
                need_review = False
        t = commit_time("start", parent)
        if t is not None and dated and t <= cutoff and (start is None or t < start):
            start, start_src = t, parent
        cur = parent
    if start_src:
        copy_set("start", start_src, sid)
        print(f"session-start marker inherited from {start_src}")
    if first_parent and dated and start is not None and start <= cutoff:     # older than the FIRST fork: the real start
        with open(path("start", "commit", sid)) as fh:
            print(f"fork of {first_parent}: conversation start {fh.read().strip()}")
    elif first_parent:                                  # GC'd after 7 days, or rewritten since
        print(f"fork of {first_parent}: no session-start marker from before the fork left (expired?), so the "
              "scope before the fork is incomplete; pass an explicit base (--base <ref>) to cover it")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except OSError as exc:                              # never block a review over bookkeeping
        print(f"review-marker-inherit: {exc} - markers not inherited, the scope before a fork may be incomplete",
              file=sys.stderr)
        sys.exit(0)
