---
disable-model-invocation: true
name: init-local-md
description: Create or reinitialize .claude/local.md with environment-specific configuration. Detects project type, environment, and available tools, then writes an appropriate template. Pass `--force` to overwrite without backup prompt.
argument-hint: "[--force]"
---

# Initialize .claude/local.md

Create or reinitialize the .claude/local.md file with environment-specific configuration. This command detects the current environment and creates an appropriate local.md file.

## Pre-Checks

1. **Check if local.md exists**: if `.claude/local.md` exists, with `--force` overwrite it without asking; otherwise ask once whether to keep a copy as `.claude/local.md.backup` before overwriting.

2. **Ensure .claude directory exists**:
```bash
mkdir -p .claude
```

3. **Verify gitignore**:
```bash
# Check if .claude/local.md is gitignored
if ! grep -q "^\.claude/local\.md$" .gitignore 2>/dev/null; then
    echo "Adding .claude/local.md to .gitignore..."
    echo ".claude/local.md" >> .gitignore
fi
```

## What to write

Inspect the project and the machine, then write `.claude/local.md` with only what this environment needs and Claude cannot derive from the code: OS/shell, language and tool versions in use, how to start the services and the dev server, local ports and endpoints, test/build commands that differ from defaults, known local quirks, and (for a server or CI environment) deploy/log/health-check locations. Use placeholders for anything you could not detect and say so at the top. Never write credentials or secrets into it.

## After writing

Confirm the file exists and that `git check-ignore .claude/local.md` succeeds (add it to `.gitignore` otherwise), then list what needs the user's review.
