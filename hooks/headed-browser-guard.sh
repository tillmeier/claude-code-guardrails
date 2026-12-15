#!/usr/bin/env bash
#
# headed-browser-guard.sh — Claude Code PreToolUse hook (matcher: Bash|Write|Edit|MultiEdit).
#
# A visible automation browser jumps to the front of the screen and takes the keyboard focus from
# whoever sits at the machine. One session's own Playwright script with headless=False pulled a
# window to the front every few seconds. Playwright and Puppeteer are headless by default, so only
# an EXPLICIT headed launch is denied.
#
#   DENIED : headless=False / headless: false / "headless": false / headless=0, --headed,
#            --no-headless, PWDEBUG=1 (quoted too) / PWDEBUG=console, page.pause(,
#            playwright … --debug / --ui — in a Bash command, or in Write/Edit/MultiEdit content of
#            a .js/.mjs/.cjs/.ts/.py/.sh/.bash/.zsh file
#   ALLOWED: the same text plus the marker  headed-ok  (a comment in the file or the command) for a
#            run the user asked to watch, or an Edit of a file that already carries the marker; a
#            lone search: a command that starts with grep/egrep/rg/ag or git grep/log/diff/show and
#            chains nothing (no && || ; newline $( or backtick); the quoted -m/--message text of
#            git commit/tag; Markdown and other file types; everything when CLAUDE_ALLOW_HEADED=1.
#
# Habit guard, not a sandbox: it judges text only. A script written before this hook or a flag
# built at runtime passes, and so does a launch hidden inside a commit message's $( … ); a Bash
# command that merely EDITS text mentioning these flags (a heredoc rewriting docs, a search behind
# `cd … &&`) is denied — about half of the denials in a 7-day replay of real calls. For those the
# message points to the Edit tool (Markdown is never checked).
# Contract: exit 2 blocks the call and shows stderr to Claude as the reason; exit 0 lets it
# through. The payload is piped to python on stdin, never passed as an argument (a large Write
# payload would exceed ARG_MAX and fail open).

set -uo pipefail
[ "${CLAUDE_ALLOW_HEADED:-}" = "1" ] && exit 0
INPUT=$(cat)

case "$INPUT" in
  *headless*|*headed*|*PWDEBUG*|*page.pause*|*playwright*) ;;
  *) exit 0 ;;
esac

read -r -d '' PY <<'PY'
import json, re, sys

try:
    data = json.loads(sys.stdin.read())
except Exception:
    sys.exit(0)
tool = data.get("tool_name") or ""
ti = data.get("tool_input") or {}
CODE = re.compile(r"\.(m?js|cjs|ts|py|sh|bash|zsh)$")
MARK = "headed-ok"
on_disk = ""
if tool == "Bash":
    text = ti.get("command") or ""
    # A search launches nothing, but only a lone one: whatever is chained after it runs too.
    if re.match(r"\s*(?:grep|egrep|rg|ag|git\s+(?:grep|log|diff|show))\b", text) \
            and not re.search(r"&&|\|\||;|\n|\$\(|`", text):
        sys.exit(0)
    # A commit or tag message only describes a change: drop its quoted text before matching.
    if re.search(r"\bgit\s+(?:commit|tag)\b", text):
        text = re.sub(r"""(?:\s-[A-Za-z]*m|\s--message)(?:=|\s*)("(?:[^"\\]|\\.)*"|'[^']*')""",
                      " ", text)
elif tool in ("Write", "Edit", "MultiEdit"):
    path = ti.get("file_path") or ""
    if not CODE.search(path):
        sys.exit(0)
    parts = [ti.get("content") or "", ti.get("new_string") or ""]
    parts += [e.get("new_string") or "" for e in (ti.get("edits") or []) if isinstance(e, dict)]
    text = "\n".join(parts)
    if tool != "Write":
        # An Edit shows only the replacement; the marker may already sit in the file.
        try:
            with open(path, encoding="utf-8", errors="replace") as f:
                on_disk = f.read(4000000)
        except OSError:
            pass
else:
    sys.exit(0)

HIT = re.compile(
    r"""["']?headless["']?\s*[:=]\s*(?:False|false|0)\b"""
    r"""|--headed\b|--no-headless\b|\bPWDEBUG=["']?(?:1|console)\b|\bpage\.pause\("""
    r"|\bplaywright\b[^\n;&|]*\s--(?:debug|ui)\b"
)
if not HIT.search(text) or MARK in text or MARK in on_disk:
    sys.exit(0)
sys.stderr.write(
    "BLOCKED: this launches a VISIBLE browser, which jumps to the front of the screen and takes the "
    "user's keyboard focus. Run it headless (the Playwright/Puppeteer default: drop headless=False / "
    "--headed) or use a headless chrome-devtools MCP server. Only if the user asked to WATCH this run: "
    "add the marker  headed-ok  (a comment in the file or the command) and retry. If this command "
    "launches nothing and only edits or searches text that mentions these flags, make the edit with "
    "the Edit tool instead (Markdown is never checked) or add  headed-ok.\n"
)
sys.exit(2)
PY

printf '%s' "$INPUT" | python3 -I -c "$PY"
