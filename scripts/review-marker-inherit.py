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
                 shrinks the scope).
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
MAX_DEPTH = 20


def path(kind, part, sid):
    return os.path.join(MARKERS, f"claude-session-{kind}-{part}-{sid}")


def mtime(p):
    try:
        return os.stat(p).st_mtime if os.path.getsize(p) else None
    except OSError:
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


def copy_set(kind, src, dst):
    for part in ("dirty", "blobs"):                     # a pair from another baseline must not survive
        try:
            os.remove(path(kind, part, dst))
        except FileNotFoundError:
            pass
    if all(os.path.isfile(path(kind, p, src)) for p in ("dirty", "blobs")):
        for part in ("blobs", "dirty"):
            shutil.copy2(path(kind, part, src), path(kind, part, dst))
    shutil.copy2(path(kind, "commit", src), path(kind, "commit", dst))   # keeps the mtime: re-runs are no-ops


def main(argv):
    if len(argv) != 1 or not SID.match(argv[0]) or argv[0] in (".", ".."):
        print("usage: review-marker-inherit.py <session-id>", file=sys.stderr)
        return 2
    sid = argv[0]
    need_review = mtime(path("last-review", "commit", sid)) is None
    start = mtime(path("start", "commit", sid))
    start_src, cutoff, cur, seen = None, None, sid, {sid}
    first_parent, saw_start = None, False
    for _ in range(MAX_DEPTH):
        parent, copied = parent_of(cur)
        if parent is None or parent in seen:
            break
        seen.add(parent)
        first_parent = first_parent or parent
        if copied is None:                              # no timestamp: nothing above can be dated
            need_review = False
        else:
            cutoff = copied if cutoff is None else min(cutoff, copied)
        if need_review:
            t = mtime(path("last-review", "commit", parent))
            if t is not None and t <= cutoff:
                copy_set("last-review", parent, sid)
                print(f"last-review marker inherited from {parent}")
                need_review = False
        t = mtime(path("start", "commit", parent))
        saw_start = saw_start or t is not None
        if t is not None and (start is None or t < start):
            start, start_src = t, parent
        cur = parent
    if start_src:
        copy_set("start", start_src, sid)
        print(f"session-start marker inherited from {start_src}")
    if first_parent and not saw_start:                  # e.g. GC'd after 7 days: the start stays the fork's own
        print(f"fork of {first_parent}: no session-start marker left for it (expired?), so the scope before the "
              "fork is incomplete; pass an explicit base (--base <ref>) to cover it")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except OSError as exc:                              # never block a review over bookkeeping
        print(f"review-marker-inherit: {exc}", file=sys.stderr)
        sys.exit(0)
