#!/usr/bin/env bash
#
# proc-pattern-guard.sh — Claude Code PreToolUse hook (matcher: Bash).
#
# Denies killing or counting processes by pattern. A pattern also matches every process whose
# command line contains the string, Claude sessions included: one `pkill -f "<path>" -n` ended 42
# sessions in 2 s, and `pgrep -f` inside `ssh host 'bash -c …'` counted its own shell.
#
#   DENIED : pkill …   killall …   pgrep -f / -af / --full …
#            also after sudo/xargs/exec/nohup/env/timeout, after while/if/!, in $(…) and `…`,
#            and inside the quoted command of `ssh host '…'` and `bash -c '…'`
#   ALLOWED: kill -INT <pid>   pgrep -x name   pgrep -x -f "full exact argv"   pgrep -P <pid>
#            pgrep name   ps -p <pid>   killall [-SIG] <macOS UI/system daemon> (Dock, Finder,
#            mDNSResponder, … — single-instance system processes no session runs)
#            PROC_PATTERN_OK=1 pgrep -f "job[ ]pattern"   (deliberate; a bracket class is required,
#            so the caller's own argv does not contain the matching text)
#
# A hook that crashes lets the call through. A second layer that survives that: a
# `Bash(pkill *)` entry in permissions.deny (killall has no deny rule: it could not carry the
# system-daemon exception). Habit guard, not a sandbox: a pkill inside a called script is not seen.
# Contract: exit 2 blocks the call and shows stderr to Claude as the reason; exit 0 lets it
# through. The payload is piped to python on stdin, never passed as an argument (a large payload
# would exceed ARG_MAX and fail open).

set -uo pipefail
INPUT=$(cat)

case "$INPUT" in
  *pkill*|*killall*|*pgrep*) ;;
  *) exit 0 ;;
esac

read -r -d '' PY <<'PY'
import json, re, sys

try:
    data = json.loads(sys.stdin.read())
except Exception:
    sys.exit(0)
if data.get("tool_name") != "Bash":
    sys.exit(0)
cmd = (data.get("tool_input") or {}).get("command") or ""

SHC_BEFORE = re.compile(r"\b(?:ba|z|da)?sh\s+(?:-\w+\s+)*-\w*c\s*$")


def drop_heredoc_bodies(s):
    out, lines, i = [], s.split("\n"), 0
    while i < len(lines):
        line = lines[i]
        out.append(line)
        # `<<<` is a here-string, not a heredoc. A body is skipped only up to a terminator that
        # exists: without one (`grep '<<END' f`) every later line is still checked.
        m = re.search(r"(?<!<)<<(?!<)-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1", line)
        if m:
            word, j = m.group(2), i + 1
            while j < len(lines) and lines[j].strip() != word:
                j += 1
            if j < len(lines):
                out.append(lines[j])
                i = j
        i += 1
    return "\n".join(out)


def subst_bodies(s):
    """Contents of $(...) and `...` inside a double-quoted string: those still run."""
    res, i = [], 0
    while i < len(s):
        if s.startswith("$(", i):
            depth, j = 1, i + 2
            while j < len(s) and depth:
                depth += {"(": 1, ")": -1}.get(s[j], 0)
                j += 1
            res.append(s[i + 2:j - 1])
            i = j
        elif s[i] == "`":
            j = s.find("`", i + 1)
            j = len(s) if j < 0 else j
            res.append(s[i + 1:j])
            i = j + 1
        else:
            i += 1
    return res


SEPARATORS = r"\$\(|`|&&|\|\||[;&|(){}\n]"
PH = re.compile("\x00(\\d+)\x00")   # quote placeholder; NUL cannot occur in a shell command


def decode(tok, quotes):
    return PH.sub(lambda m: quotes[int(m.group(1))], tok)


def runs_code(before, quotes):
    """Is the quoted word that follows `before` the command payload of ssh or `sh -c`? Only when ssh
    or the shell is the command word of this segment: `git grep -e ssh -e 'pkill'` is a search."""
    seg = re.split(SEPARATORS, before)[-1]
    for _, word, _ in command_words(seg, quotes):
        name = word.rsplit("/", 1)[-1]
        return name == "ssh" or (name in ("sh", "bash", "zsh", "dash") and bool(SHC_BEFORE.search(seg)))
    return False


def mask(s):
    """Replace quoted strings by NUL<n>NUL; return masked text, quote table, nested code segments."""
    out, quotes, nested, i = [], [], [], 0
    while i < len(s):
        c = s[i]
        if c == "\\":
            out.append(s[i:i + 2])
            i += 2
        elif c == "#" and (i == 0 or s[i - 1].isspace() or s[i - 1] in ";&|("):
            # a comment runs to the end of the line; its apostrophes open no quote (`# don't`)
            j = s.find("\n", i)
            i = len(s) if j < 0 else j
        elif c in "'\"":
            # backslash escapes inside "…" and inside ANSI-C $'…' (where \' does not end the string)
            esc = c == '"' or (i > 0 and s[i - 1] == "$")
            j = i + 1
            while j < len(s) and s[j] != c:
                j += 2 if (esc and s[j] == "\\") else 1
            body = s[i + 1:j]
            if runs_code("".join(out), quotes):
                nested.append(body)
            elif c == '"':
                nested.extend(subst_bodies(body))
            out.append("\x00%d\x00" % len(quotes))
            quotes.append(body)
            i = j + 1
        else:
            out.append(c)
            i += 1
    return "".join(out), quotes, nested


VALUE_OPTS = {"sudo": {"-u", "-g", "-C", "-h", "-p", "-U", "--user", "--group", "--host", "--prompt",
                       "--other-user"}, "xargs": {"-I", "-n", "-P", "-L", "-s", "-E", "-d"},
              "timeout": {"-s", "-k"}, "nice": {"-n"}}
SYSTEM_PROCS = {"Dock", "Finder", "SystemUIServer", "ControlCenter", "NotificationCenter",
                "mDNSResponder", "cfprefsd", "WindowServer", "coreaudiod", "Spotlight"}
KEYWORDS = {"while", "until", "if", "then", "do", "else", "elif", "!", "time", "{", "}"}


def command_words(seg, quotes):
    """Yield (assignments, command, args) for the command at the start of a segment, quoted words
    decoded (`pgrep '-f' x` is `pgrep -f x`)."""
    raw, toks = seg.split(), []
    k = 0
    while k < len(raw):   # redirections are not arguments: `killall -HUP mDNSResponder > /dev/null`
        if re.match(r"^(\d*(>>?|<)|&>>?)$", raw[k]):
            k += 2   # a bare operator takes the next word as its target
            continue
        if not re.match(r"^(\d*[<>]|&>)", raw[k]):
            toks.append(decode(raw[k], quotes))
        k += 1
    assigns = []
    while toks:
        t = toks[0]
        if t in KEYWORDS:
            toks.pop(0)
        elif re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", t):
            assigns.append(toks.pop(0))
        elif t in ("exec", "nohup", "command", "env", "sudo", "xargs", "timeout", "nice"):
            toks.pop(0)
            while toks and toks[0].startswith("-"):
                opt = toks.pop(0)
                if t == "command" and opt in ("-v", "-V"):
                    return   # a lookup, it runs nothing
                if opt in VALUE_OPTS.get(t, ()) and toks:
                    toks.pop(0)
            if t == "timeout" and toks and re.match(r"^\d", toks[0]):
                toks.pop(0)
        else:
            break
    if toks:
        yield assigns, toks[0], toks[1:]


def verdicts(code, quotes_all, depth=0):
    masked, quotes, nested = mask(drop_heredoc_bodies(code))
    for seg in re.split(SEPARATORS, masked):
        for assigns, word, args in command_words(seg, quotes):
            name = word.rsplit("/", 1)[-1]
            names = [a for a in args if not a.startswith("-")]
            # exact system-daemon names with signal options only: `-m` would make them regexes
            if name == "killall" and names and all(a in SYSTEM_PROCS for a in names) and all(
                    re.match(r"^-(SIG)?[A-Z0-9]+$", a) for a in args if a.startswith("-")):
                continue
            if name in ("pkill", "killall"):
                yield "kill", name
            elif name == "pgrep":
                full = any(a == "--full" or re.match(r"^-[A-Za-z]*f[A-Za-z]*$", a) for a in args)
                exact = any(re.match(r"^-[A-Za-z]*x[A-Za-z]*$", a) for a in args)
                if not full or exact:   # -x -f: the WHOLE argv must equal the pattern, no self-match
                    continue
                ok = "PROC_PATTERN_OK=1" in assigns
                pats = [a for a in args if not a.startswith("-")]
                if ok and any("[" in p and "]" in p for p in pats):
                    continue
                yield "pgrep", "pgrep -f"
    if depth < 3:
        for n in nested:
            yield from verdicts(n, quotes_all, depth + 1)


for kind, what in verdicts(cmd, None):
    if kind == "kill":
        sys.stderr.write(
            "BLOCKED by proc-pattern-guard: %s kills by pattern or name, which also hits other Claude "
            "sessions and any process whose arguments contain the string.\n\n"
            "Kill by PID instead: `$!` or a pid file -> check it with `ps -p <pid> -o command=` -> "
            "`kill -INT <pid>`.\n" % what)
    else:
        sys.stderr.write(
            "BLOCKED by proc-pattern-guard: pgrep -f matches the command line of its own caller (a "
            "watcher loop, ssh's bash -c), so it reports processes that are not there.\n\n"
            "Use `pgrep -x <name>`, a pid file + `ps -p <pid>`, or deliberately "
            "`PROC_PATTERN_OK=1 pgrep -f \"job[ ]pattern\"` (a bracket class the caller's argv does "
            "not contain).\n")
    sys.exit(2)
sys.exit(0)
PY

printf '%s' "$INPUT" | python3 -I -c "$PY"
