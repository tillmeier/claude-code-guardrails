#!/usr/bin/env python3
"""Size budget for on-demand Claude instruction files (.claude/rules/**/*.md, nested CLAUDE.md).

Why: these files load in full whenever a matching file is touched, and Claude Code cuts them off without
failing at 40,000 characters (200K window) or 150,000 (1M window, current models). Nothing else limits them, and
they grow back: one project's split rule file went 60 -> 129 KB in 13 days.

  rules-budget.py [--repo DIR]            audit the working tree (exit 1 if a file is OVER or unscoped)
  rules-budget.py --staged [--repo DIR]   gate for a git pre-commit hook: compares the index with HEAD and
                                          exits 1 only for a rule file that GROWS beyond its ceiling or
                                          becomes unscoped. Shrinking an oversized file always passes. A file
                                          already over its ceiling cannot grow by raising `max_chars:` in the
                                          same commit: raise it in a commit of its own.

Ceiling per rule file: `max_chars: N` in its frontmatter (Claude Code ignores the field and strips the
frontmatter), otherwise 25,000. Nested CLAUDE.md files are reported against 40,000, never gated.
A `paths:` that this script cannot read counts as unscoped. Measured 2026-12-16 with headless sessions: a block list with an
unquoted `- **/*.py` or `- {a,b}/**`, or an empty `paths:`, loads in EVERY session; `[**/*.py]` or an unclosed `[` never loads;
the one-line `paths: **/*.py` and a broken OTHER field work as intended.
Exit 2: the check itself could not run. Never read that as a pass.

Pre-commit hook (.git/hooks/pre-commit, executable). Copy this script into the repo first: the plugin's own
path changes with every plugin version. A crash also exits 1, so the hook blocks only on the gate's own message:
# --- hook ---
#!/bin/sh
out=$(python3 scripts/rules-budget.py --staged 2>&1); rc=$?
[ -z "$out" ] || printf '%s\\n' "$out" >&2
case "$rc:$out" in 1:*"rules-budget: commit stopped"*) exit 1 ;; esac
[ "$rc" -eq 0 ] || echo "rules-budget did not run (exit $rc): commit NOT checked" >&2
exit 0
# --- end ---
"""
import argparse
import os
import re
import subprocess
import sys

DEFAULT_CEILING = 25_000
LOADER_CUT_200K = 40_000
LOADER_CUT_1M = 150_000


def git(repo, *args):
    run = subprocess.run(["git", "-C", repo, "-c", "core.quotepath=off", *args], capture_output=True)
    if run.returncode != 0:
        raise RuntimeError(f"git {' '.join(args[:3])}: {run.stderr.decode('utf-8', 'replace').strip()}")
    return run.stdout.decode("utf-8", "replace").replace("\r\n", "\n")


def is_rule(path):
    return re.search(r"(^|/)\.claude/rules/.+\.md$", path) is not None


def is_root_rule(path):
    return path.startswith(".claude/rules/")


def is_nested_claude(path):
    return path.endswith("/CLAUDE.md") and path != ".claude/CLAUDE.md"


def frontmatter(text):
    match = re.match(r"---[ \t]*\n(.*?)\n---[ \t]*(?:\n|$)", text, re.S)
    return match.group(1) if match else ""


def is_scoped(text):
    """True if `paths:` holds at least one readable pattern: a string, a [flow, list] or a block list."""
    match = re.search(r"^paths:[ \t]*(.*(?:\n(?![A-Za-z_][\w-]*:).*)*)", frontmatter(text), re.M)
    if not match:
        return False
    lines = [re.sub(r"(^|\s)#.*$", "", line).strip() for line in match.group(1).split("\n")]
    lines = [line for line in lines if line]
    if not lines:
        return False
    if lines[0].startswith("["):
        flow = " ".join(lines)
        if not flow.endswith("]"):
            return False
        items = re.findall(r"""\s*("[^"]*"|'[^']*'|[^,"'\[\]]+)\s*(?:,|$)""", flow[1:-1])
        rest = re.sub(r"""\s*("[^"]*"|'[^']*'|[^,"'\[\]]+)\s*(?:,|$)""", "", flow[1:-1])
        if rest.strip():
            return False
    elif lines[0].startswith("- "):
        if not all(line.startswith("- ") for line in lines):
            return False
        items = [line[2:].strip() for line in lines]
    elif len(lines) == 1:
        items = [lines[0]]
    else:
        return False
    in_list = lines[0][0] in "[-"
    for item in items:
        quoted = re.fullmatch(r"""\s*("[^"]+"|'[^']+')\s*""", item)
        if not quoted and (re.search(r"""["'\[]""", item.strip()[:1]) or item.strip() in ("", "~", "null", "{}", "true", "false")):
            return False
        if in_list and not quoted and item.strip()[0] in "*{&!%@`|>":
            return False  # YAML syntax inside a list; Claude Code repairs it only for the one-line `paths: **/*.py`
    return bool(items)


def ceiling(text):
    match = re.search(r"^max_chars:[ \t]*(\d+)[ \t]*(?:#.*)?$", frontmatter(text), re.M)
    return int(match.group(1)) if match else DEFAULT_CEILING


def audit(repo):
    listed = git(repo, "ls-files", "-z", "--cached", "--others", "--exclude-standard").split("\0")
    failed, total, rows = False, 0, []
    for path in sorted({p for p in listed if is_rule(p) or is_nested_claude(p)}):
        full = os.path.join(repo, path)
        if "/worktrees/" in path or not os.path.isfile(full):
            continue
        with open(full, encoding="utf-8", errors="replace") as handle:
            text = handle.read()
        size, limit = len(text), ceiling(text)
        notes, at_launch = [], False
        if is_rule(path):
            total += size
            if not is_scoped(text):
                at_launch = is_root_rule(path)
                notes.append("no readable paths: ALWAYS ON" if at_launch else "no readable paths: loads with its directory")
                failed = failed or at_launch
            verdict = "OK" if size <= limit else "OVER"
            failed = failed or size > limit
        else:
            limit = LOADER_CUT_200K
            verdict = "nested ok" if size <= limit else "nested, over"
        if at_launch:
            pass  # loaded at session start, the per-file cut does not apply
        elif size > LOADER_CUT_1M:
            notes.append("cut off in every session")
        elif size > LOADER_CUT_200K:
            notes.append("cut off in a 200K window")
        rows.append((size, limit, verdict, path, "; ".join(notes)))
    for size, limit, verdict, path, notes in sorted(rows, reverse=True):
        print(f"{size:>8,} / {limit:>7,}  {verdict:<12} {path}{'  (' + notes + ')' if notes else ''}")
    print(f"{total:>8,} characters in rule files" if rows else "no rule files or nested CLAUDE.md here")
    return 1 if failed else 0


def staged(repo):
    has_head = subprocess.run(["git", "-C", repo, "rev-parse", "-q", "--verify", "HEAD"],
                              capture_output=True).returncode == 0
    base = "HEAD" if has_head else "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
    fields = git(repo, "diff", "--cached", "--name-status", "-z", "-M", "--diff-filter=AMRT", base).split("\0")
    problems, i = [], 0
    while i < len(fields) - 1:
        renamed = fields[i].startswith("R")
        old, new = (fields[i + 1], fields[i + 2]) if renamed else (fields[i + 1], fields[i + 1])
        added = fields[i].startswith("A")
        i += 3 if renamed else 2
        if not is_rule(new) or git(repo, "ls-files", "-s", "--", f":(literal){new}").startswith("120000"):
            continue  # a symlink's blob is only its target path
        text = git(repo, "show", f":{new}")
        old_is_file = not added and is_rule(old) and not git(repo, "ls-tree", base, "--", f":(literal){old}").startswith("120000")
        before = git(repo, "show", f"{base}:{old}") if old_is_file else ""
        limit = min(ceiling(text), ceiling(before)) if len(before) > ceiling(before) else ceiling(text)
        if len(text) > limit and len(text) > len(before):
            problems.append(f"{new}: {len(before):,} -> {len(text):,} characters, ceiling {limit:,}")
        if is_root_rule(new) and not is_scoped(text) and (is_scoped(before) or not before or not is_root_rule(old)):
            problems.append(f"{new}: no readable `paths:` frontmatter, it would load in every session")
    if problems:
        print("rules-budget: commit stopped, a rule file grows past its ceiling:", file=sys.stderr)
        for line in problems:
            print(f"  {line}", file=sys.stderr)
        print("  Keep at most three lines per rule here and move the story to .claude/docs/, or merge and cut\n"
              "  existing entries. Raising `max_chars:` in the file's frontmatter is the repo owner's decision.",
              file=sys.stderr)
        return 1
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--repo", default=".")
    parser.add_argument("--staged", action="store_true")
    args = parser.parse_args()
    try:
        repo = git(args.repo, "rev-parse", "--show-toplevel").strip()
        return staged(repo) if args.staged else audit(repo)
    except (RuntimeError, OSError) as error:
        print(f"rules-budget: NOT CHECKED: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
