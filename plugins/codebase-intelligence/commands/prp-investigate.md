---
name: prp-investigate
description: >
  Headless, no-questions investigation of one Jira ticket, made for unattended overnight runs
  (scripts/overnight-investigate.sh). Reads the ticket and every comment, finds the root cause with
  evidence, writes a vault report with a recommendation per open decision, and, when the cause is proven
  and the blast radius is not red, attempts a fix in a fresh local worktree branch, left uncommitted:
  nothing is committed or opened as a PR until the user approves it in the morning briefing. `--briefing YYYY-MM-DD` instead turns the night's reports into one morning briefing.
  Never posts to Jira, never opens a PR, never writes to a database.
argument-hint: <JIRA-TICKET> [--date YYYY-MM-DD] | --briefing <YYYY-MM-DD>
---

# /prp-investigate — overnight investigation of one ticket

**Input**: $ARGUMENTS (one ticket key, e.g. `PROJ-123`, optionally `--date YYYY-MM-DD`)

`{YYYY-MM-DD}` below is the `--date` value when given (the launcher always passes it, so a run that
crosses midnight still lands in the night's folder), else today.

Tier semantics and the PRP invariant set: `../shared/model-tier.md`.

## The headless contract — read first

Nobody is watching. Everything below follows from that.

1. **Never ask.** No `AskUserQuestion`, no "should I…?". Each point where an interactive run would ask
   becomes an entry under `## Decisions for the user` in the report: the question, the options, **your
   recommendation and why**, and what you did in the meantime (usually: took the recommended option
   only if it is reversible, else stopped that branch of work).
2. **Write nothing outside the vault and one local worktree.** No Jira comment, transition or edit; no
   `git commit`; no `git push`; no PR; no database writes; no messages (mail, chat). Draft any reply inside the report.
   The launcher enforces this with deny rules (`../shared/read-only-mandate.md`); do not look for a way
   around a denied call. A denied call is logged in the report, not retried.
3. **Evidence or it did not happen.** Every claim in the report carries a `file:line`, a command and its
   output, a query and its rows, or a quoted Jira comment id. "Probably" goes under Assumptions.
4. **Finish with a report, always.** Running out of budget, a tool failing, or a dead end still ends in
   a written report (`status: partial` and where you stopped). A run with no report is the only failure.

## 1. Load

1. `Skill(codebase-intelligence:session-memory)` → SESSION START, suffix `overnight`. If a prior
   overnight report for this ticket exists, read it: do not redo settled work, start from its
   "Next move".
2. Jira: the ticket (summary, description, AC, status, labels, links) and **all** comments, oldest
   first. Large results: save to a file and extract with `jq`, never skim. Note the newest comment and
   who wrote it; the investigation answers the newest open question first.
3. Repo discovery: find the repos the ticket names (description, branch names, PR links in comments).
   Fetch them; work only from the remote base branch (`../shared/git-base-detection.md`), never from a
   local branch that may be stale or diverged.

## 2. Classify — exactly one, first match wins

| Kind | Signal | What the run produces |
|---|---|---|
| `qa-fail` | A tester says an AC is not met (latest QA comment is a FAIL) | root cause → fix attempt or decision |
| `bug` | Behaviour contradicts expectation, no AC covers it | root cause → fix attempt or decision |
| `blocked` | Status BLOCKED / HOLD, or the newest comment asks a question | the answer, with evidence, drafted as a reply |
| `feature` | New or changed behaviour, nothing to debug | a plan via the `/prp-plan` structure (AC, files, tasks, gates), no code |

A `qa-fail` whose build already matches the AC verbatim is a changed requirement: classify `feature`,
say so under Decisions.

## 3. Investigate (qa-fail · bug · blocked)

Follow `Skill(superpowers:systematic-debugging)` when it is installed; otherwise the same order by hand:

1. **Reproduce or pin the symptom** — the failing request, query, test or log line, quoted exactly.
2. **Trace** — from the entry point to the data, `file:line` at each hop, on the remote base branch.
3. **Hypotheses** — list each with the one observation that would kill it; run that observation.
   Read-only database queries are allowed (`SELECT` only); say which environment you read.
4. **Root cause** — the hypothesis left standing, with its evidence. If two remain, stop there: both go
   in the report with the next observation that splits them.
5. **Check decisions already made** — a ruling in the comments (product owner, tech lead) outranks your
   preference. A fix that contradicts a ruling is not attempted; the conflict goes under Decisions.

## 4. Fix attempt — only when all four hold

- the root cause is proven (step 3.4 left exactly one), **and**
- the fix needs no new or changed AC, **and**
- blast radius is not red: no auth, payments, deploy or db-migration (`../shared/model-tier.md`), **and**
- no ruling in the comments says not to.

Otherwise skip to step 5 and say which condition failed.

Then the `/prp-fix` short path (steps 3 to 5), with these overrides:

1. Worktree: `Skill(codebase-intelligence:worktree-lifecycle)` → ENTER, **git tier only**, branch
   `investigate/{TICKET}-{slug}` (`../shared/branch-rule.md`) off `origin/{base}`, at the skill's sibling
   path. Headless overrides of that skill:
   - Reuse only a worktree already on an `investigate/{TICKET}-*` branch. Any other branch or worktree,
     even one named for this ticket, is the user's: never edit, commit, switch, pull or rebase there.
   - Right after creating it, mark it as this ticket's investigation (the approval gate keys on this
     marker, so a renamed branch or detached HEAD stays gated):
     `echo {TICKET} > "$(git -C {worktree} rev-parse --absolute-git-dir)/overnight-ticket"`
   - No serial fallback: if `git worktree add` fails, skip the fix and say why.
   - A dirty primary checkout does not block ENTER here (the worktree comes from `origin/{base}`), and it
     is never stashed, cleaned or committed.
   - Edits go only inside that worktree path. The launcher denies Edit in every other checkout; a
     denied edit means you are in the wrong directory, not that you should find another way.
2. Repro test red **before** the fix; repo gate (`../shared/gate-command-resolution.md`) green after.
3. **Do not commit, push or open a PR, and do not run EXIT.** Leave the change as an uncommitted diff
   in the worktree for the user to review. Commit, push and PR for this investigation stay blocked by
   the plugin's approval-gate hook until the user ticks `- [x] approve {TICKET}` in the morning briefing,
   and even then each one asks the user to confirm in the UI (the launcher also refuses commits and
   pushes at the git level overnight). Never edit an approval line yourself.
   In the report, give `git -C {worktree} diff --stat` and the full `git diff` in a fenced block, plus the
   commit subject(s) to use once approved (`../shared/atomic-commit.md`).
4. Gate red after three honest attempts → leave the red repro test uncommitted in the worktree, report
   `fix: attempted-red` and what you tried.

## 5. Report — the deliverable

Write per `../shared/vault-persistence.md` (scrub first, `../shared/secret-scrub.md`):

`02-Notes/Reports/Overnight/{YYYY-MM-DD}/{TICKET}.md`, mode `overwrite`:

```markdown
---
title: "Overnight: {TICKET}"
type: report
created: {YYYY-MM-DD}
ticket: {TICKET}
kind: qa-fail|bug|blocked|feature
status: complete|partial
fix: none|uncommitted|attempted-red|skipped
up: "[[{TICKET}]]"
---

# {TICKET} — {one-line summary}

## TL;DR
{three lines max: what is wrong, why, what to do}

## Root cause (or answer)
{claim → evidence, one bullet each, file:line / query / comment id}

## Decisions for the user
1. **{question}** — options: A / B. **Recommend A** because {reason}. Meanwhile: {what the run did}.

## Fix
{branch, worktree path, `git diff --stat`, full diff, commit subject(s) to use once approved, gate command + result — or why skipped}

## Draft Jira reply (not posted)
{ready to paste, in the ticket's own comment style}

## Assumptions
- {anything not verified}

## Denied or failed tool calls
- {tool → reason — or "none"}

## Next move
{single next action for the user, or for the next overnight run}
```

Then SESSION END (write-before-stop) on the session note.

## 6. Final stdout line

Print exactly one last line, which the launcher logs:

```
OVERNIGHT {TICKET} status={complete|partial} kind={kind} fix={fix}
```

---

## Briefing mode — `/prp-investigate --briefing {YYYY-MM-DD}`

The launcher's last call of the night. It produces **the** deliverable the user reads in the morning:
one note that replaces opening every report. Same headless contract (never ask, vault-only writes).

1. Read every `02-Notes/Reports/Overnight/{YYYY-MM-DD}/*.md` report (skip `morning-briefing.md`), and
   the run log the launcher passes after the date (ticket → `report-complete` / `report-partial` /
   `skipped-complete` / `skipped-fail{N}` / `timeout-no-report` / `error-no-report`, Jira updated,
   session id).
2. A **skipped** ticket has no report tonight: find its newest earlier report
   (`02-Notes/Reports/Overnight/*/{TICKET}.md`) and carry its open Decisions, fix branch and drafted reply
   into the briefing, marked `(from {date}, unchanged since)`. `skipped-fail{N}` means parked after
   repeated failures: list it under Runs that failed with "parked until the ticket changes".
3. A ticket that ran but has no report is listed under **Runs that failed**, never silently dropped.
4. For each worktree a report names, check it still exists and show its uncommitted change
   (`git -C {worktree} diff --stat`); a missing worktree or an empty diff is reported, not assumed.
5. Write `02-Notes/Reports/Overnight/{YYYY-MM-DD}/morning-briefing.md`, mode `overwrite`
   (`../shared/vault-persistence.md`, `../shared/secret-scrub.md`). Order is the order the user acts in:

```markdown
---
title: "Morning briefing {YYYY-MM-DD}"
type: report
created: {YYYY-MM-DD}
tickets: {N investigated} / {M in queue}
---

# Morning briefing — {YYYY-MM-DD}

## Start here (top 3)
1. {ticket} — {the one action, e.g. "pick option A" / "review the diff in X" / "post the drafted reply"}

## Approve (tick to unlock commit + PR)
Nothing below is committed. Until a box is ticked, the approval-gate hook refuses every commit, push
and PR for that investigation; once ticked, each one still asks you to confirm in the UI. Never tick
these from a session: only the user does.
- [ ] approve {TICKET} — `{branch}` · `{worktree}` · {one-line change summary}

## Decisions waiting for you
| Ticket | Question | Recommendation | Report |
|---|---|---|---|

## Fixes ready for review (uncommitted, waiting for approval)
| Ticket | Branch · worktree | Diff stat | Gate | Report |
|---|---|---|---|---|

## Replies drafted (not posted)
- [[{TICKET}]] — {one-line gist}

## Findings, no action needed
- [[{TICKET}]] — {TL;DR first line}

## Runs that failed or were skipped
| Ticket | Outcome | Why |
|---|---|---|
```

6. Print one last line: `BRIEFING {YYYY-MM-DD} written tickets={N}`.
