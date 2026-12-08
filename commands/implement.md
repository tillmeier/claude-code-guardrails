---
name: implement
description: Execute an already-agreed plan one step at a time — implement the smallest shippable increment, verify it before moving on, ask open questions instead of guessing, and HALT on anything unforeseen. Pass a plan file as the argument, or omit it to use the plan already in the conversation.
argument-hint: "[path-to-plan-file | (uses the plan in context)]"
---

# Implement, One Step at a Time

The execution atom between `/plan` and `/verify`. Use it when a plan already exists — an audit
with ranked fixes, a `/plan` spec, or a proposal you've just approved in chat — and you want it
built with discipline instead of one big undifferentiated dump.

The contract, non-negotiable: **implement in small ordered steps · verify each step before the next
· ask rather than guess · stop the moment something is unforeseen.** Speed is not the goal;
not-shipping-a-surprise is.

## Phase 1: Load the plan and LOCK scope before touching code

- If `$ARGUMENTS` is a file path, read it. Otherwise use the agreed plan already in the conversation
  (or the newest `.claude/plans/*.md` if one exists). If you can't find a clear plan, stop and ask
  — don't invent one.
- **Decompose into an ordered step list** of the smallest independently-shippable increments, and
  show it. Ranked-options audits often bury scope ambiguity here — e.g. "implement it" could mean
  *all* the options or just the top-ranked ones the audit itself recommends first. **Surface that as
  an open question (with your `GUESS:` attached — see *Ask, don't guess* below) and get an answer
  before writing anything.** Do not assume "all of it, in listed order" — confirm order and
  cut-line.
- Honor the global anti-fabrication rule: every file/function/column/flag you name in the step plan
  is cited (`path:line`) or hedged. Grep before you assert.

Do not start Phase 2 until the step list and scope are confirmed.

## Phase 2: The step loop

For each step, in order:

1. **Implement** just that increment — the smallest change that stands on its own. No reaching ahead
   into later steps. Before editing, check what the step has to reach (callers, tests, fixtures,
   config, exports) and follow the plan's `Reuse:` line if it has one. If you find an existing helper
   the plan missed, stop and ask before switching to it, even when a project rule names it: the
   switch can change where or how the code runs. For a bug fix, write the regression test first and
   run it before touching the code: it must fail on the intended assertion, not on an import or
   fixture error. Never undo edits in the shared working tree to stage a red run; use a scratch copy
   if the fix already exists. Then grep every caller of the function you touch; fix the root cause
   once in shared code when the evidence shows all callers share the fault, otherwise fix it where it
   occurs. Code you move or merge keeps its
   error handling and validation. Remove imports, helpers and flags your own change made unused;
   mention other dead code in the report instead of deleting it.
2. **Verify it** before moving on: drive the actual behavior the step changed (run the path, hit the
   endpoint, exercise the flow) — not "it compiles." Reuse `/verify`'s logic-mode discipline. If a
   `/plan` spec exists, check this step against its **Verification plan** section. State what you
   drove and what you observed.
   For a bug fix, rerun the regression test from step 1: it must pass now. If the same symptom
   survives a second fix, stop and re-diagnose from the evidence; report before a third attempt.
3. **Report** the step in one or two lines: what changed, what you verified, green/red — then
   continue to the next step. Keep the momentum visible.

**Ask, don't guess.** The moment a step needs a decision the plan didn't settle — an ambiguous
requirement, two reasonable approaches, an unclear expected value — stop and ask. A wrong guess
buried three steps deep is expensive to unwind.

**Every question carries your guess** — the Phase 1 scope / cut-line question included:
`Q: … GUESS: <your best answer + why>`, one question per decision. "Don't guess" means don't ACT
on the guess; stating it lets the user settle the question in one word.

## HALT conditions — stop and surface, do not push through

Stop the loop and report the moment any of these happen (this is the "stop if something unforeseen
happens" clause, made explicit):

- An unexpected error, failing verification (an intended red run of a new regression test is not
  one), or behavior that contradicts the plan's assumptions.
- The step needs a dependency the approved plan does not list, a package install fails (never retry
  with a similarly named package), or you find an existing helper the plan missed that would change
  the agreed approach.
- A bug fix still fails after its second attempt (see step 2).
- The change turns out bigger or more entangled than the plan assumed (hidden blast radius).
- A step would require an **irreversible or out-of-scope action** — deleting data, a force op,
  pushing to main/master, touching prod, a schema migration the plan didn't call for.
- Anything the plan simply didn't foresee.

On halt: say which step, what happened, what you observed, and the options — then wait. Don't
"work around it" silently. Respect command safety (README → Design rules): ask first on rm / bulk
`sed -i` / force ops / pushes; `git reflog` before any reset.

## Phase 3: Handoff

When the confirmed scope is done: summarize what shipped step-by-step, then point to the tail of the
recipe — a final `/verify` as the formal gate (or `/verify --ui` for visual work),
`/save-learnings-to-docs`, then commit (staged BY NAME). Leave prod re-checks for their separate
pass, `/crosscheck`.
