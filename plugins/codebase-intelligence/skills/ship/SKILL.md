---
name: ship
description: Scan changes, commit, push, run parallel review fan-out (function/test/security), create a PR, then watch its pipelines and bot reviews until all green — with confirmation at each step. Honors a project's ship profile in presets/*.yaml (skip the local gate, draft a Slack approval request once all green)
argument-hint: "[optional commit message or PR title]"
disable-model-invocation: true
allowed-tools:
  - Bash(git status)
  - Bash(git diff *)
  - Bash(git log *)
  - Bash(git add *)
  - Bash(git commit *)
  - Bash(git push *)
  - Bash(git checkout *)
  - Bash(git branch *)
  - Bash(git merge-base *)
  - Bash(gh pr create *)
  - Bash(gh pr view *)
  # Step 5 — watch the PR's pipelines (read-only)
  - Bash(gh pr checks *)
  - Bash(gh run view *)
  - Bash(gh run list *)
  # Step 5 — review threads (list unresolved, resolve after a decision)
  - Bash(gh api *)
  # Step 3a pre-PR gate — read-only project toolchain (typecheck / lint / build / test)
  - Bash(npm ci *)
  - Bash(npm run *)
  - Bash(npm test *)
  - Bash(npx *)
  - Bash(node -e *)
version: 2.5.0
---

Ship the current changes through commit, push, and PR creation. Confirm with the user before each step using the AskUserQuestion tool.

## Step 0: Load the project profile

Some projects set their own shipping rules in a preset's `ship:` block. Find it before Step 1:

1. Repo name = the main checkout's folder, also inside a worktree:
   `basename "$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")"`.
2. Read every `../../presets/*.yaml`. The profile is the `ship:` block whose `repos:` list contains
   that exact name. A name that only looks similar (`seathq-be` vs `seathq-be-v3`) is not a match.
3. State the result in one line: `Profile: <preset> (<repo>)` or `Profile: none (<repo>)`.

| Profile field | Effect |
|---|---|
| none found | every step below runs as written |
| `local_pre_pr_gate: false` | Step 3a is not run locally; CI is the gate (see Step 3a) |
| `approval_request` | Step 6 drafts the approval message in Slack after Step 5 is done |

## Step 1: Scan

- Run `git status`, `git diff`, `git log --oneline -5`
- Summarise changes (modified / added / deleted / untracked)
- If there are no uncommitted changes, no commits ahead of the base, and no open PR for the branch,
  stop. Committed-and-pushed work with no PR goes on to Step 4; an open PR goes on to Step 5

## Step 2: Stage & Commit

- Propose which files to stage. **Never stage** these:
  - Secrets: `.env*`, `*.pem`, `*.key`, `credentials.json`
  - Lock files: `package-lock.json`, `yarn.lock`, `pnpm-lock.yaml` (unless intentionally updated)
  - Generated: `*.gen.ts`, `*.generated.*`, `*.min.js`, `*.min.css`
  - Build output: `dist/`, `build/`, `.next/`, `__pycache__/`
  - Dependencies: `node_modules/`, `vendor/`, `.venv/`
  - OS/editor: `.DS_Store`, `Thumbs.db`, `*.swp`, `.idea/`, `.vscode/settings.json`
- **Refuse to commit onto the base branch.** Before staging anything, run the assertion in
  `../../shared/branch-rule.md` with `$BASE` from `../../shared/git-base-detection.md`.
  On a 🔴: offer to create `feature/<slug>` off the current work and commit there — never commit to the
  base "just this once", and never resolve it by pushing to the base and opening a PR afterwards.
- Draft a commit message based on the changes, matching the repo's existing commit style — written by
  hand with `git commit -m`, **with no AI attribution** (no assistant `Co-Authored-By:` trailer, no
  "Generated with …" footer). Rule + predicate: `../../shared/atomic-commit.md`; run the predicate over
  `$MERGE_BASE..HEAD` **before Step 3 pushes** — that is the last point a commit can be reworded
  without a force-push.
- **ASK the user to confirm or edit**: show the exact files to stage and the proposed commit message
- Only after confirmation: stage the files and create the commit
- If the commit fails (e.g., pre-commit hook), fix the issue and try again with a NEW commit

## Step 3: Push

- Check if the current branch has an upstream remote
- If not, propose creating one with `git push -u origin <branch>`
- **ASK the user to confirm** before pushing
- Only after confirmation: push to remote

## Step 3a: Pre-PR gate (MANDATORY — runs before the fan-out, never skipped)

**Profile with `local_pre_pr_gate: false`:** do not run the gate or any local typecheck, lint, build
or test command (they run out of memory on this machine; the project chose CI as the gate). Put this
line in the PR body's Pre-PR gate section instead of a receipt:
`Not run locally (project profile: local_pre_pr_gate false); CI checks are the gate.`
Then go to Step 3b. Step 5 still has to see every check green.

Every other case: `Skill(codebase-intelligence:pre-pr-gate)` on the pushed HEAD, once per repo with diffs.

Mechanical, non-negotiable, and **not subject to the Step 3b skip rule**: the fan-out below may be
skipped for a tiny PR, but the gate may not. A one-line change that deletes an import breaks the build
just as thoroughly as a large one.

- ✅ → carry the receipt block into the PR body (Step 4) and continue.
- 🔴 → **do not create the PR.** Report the blockers, fix them, re-run the gate from L1 on the new HEAD
  (max 3 cycles), then continue. Never open a PR "so CI can tell us" about typecheck, build, imports
  or rule violations — the gate already can. It leaves one thing to CI: the full test suite (L5).

Confirmations: the gate is read-only, so it runs without asking. Fixing what it finds follows the
normal edit flow.

## Step 3b: Review fan-out (parallel)

Run after push, before PR draft. Three parallel adversarial reviewers in one message.

### Scope + skip rule

`$BASE` / `$MERGE_BASE` / the size counts come from `../../shared/git-base-detection.md`; this skill
adds only the sensitivity probe:

```bash
SENSITIVE=$(git diff --name-only "$MERGE_BASE"..HEAD | grep -E 'auth|payment|migration|secret|token|crypto' | head -1)
```

**Skip fan-out** when ALL hold:
- `FILES ≤ 2`
- `LOC < 50`
- `SENSITIVE` empty

On skip, emit one line for the PR body: `Skipped: tiny PR ({FILES} files, {LOC} LOC, no sensitive paths)`.

### Otherwise — three parallel reviewers

In a single message, launch three `Agent(general-purpose)` calls. Each gets one prompt block from `REVIEWER_PROMPTS.md` plus the diff range `{MERGE_BASE}..HEAD`. Reviewers are independent — no shared context.

| Reviewer | Lens | Prompt block |
|---|---|---|
| function | Function-Quality 20-item checklist | `REVIEWER_PROMPTS.md#function` |
| test | Test-Quality 16-item checklist | `REVIEWER_PROMPTS.md#test` |
| security | Security 12-item checklist | `REVIEWER_PROMPTS.md#security` |

Each reviewer returns: verdict (`GO` / `NO-GO`), top-3 findings (file:line + one-line description), one-line rollback note if applicable.

### Synthesis

After all three reviewers return:

```
Aggregate verdict:
  - GO if all three say GO
  - NO-GO if any reviewer says NO-GO

Top-3 blockers (highest severity across reviewers, dedup by file:line)

Rollback note (longest single suggestion across reviewers)
```

Surface the synthesis to the user before Step 4 drafts the PR body.

**One pass.** A NO-GO becomes fix commits re-gated by Step 3a; the fan-out is never re-run on its own
fixes (`../../shared/atomic-commit.md`, the caps). Surviving findings go into the PR body's Review Focus.

## Step 4: Pull Request

- Check if PR exists for this branch via `gh pr view`. If yes, show its URL, skip the rest of this
  step, and continue with Step 5 on that PR.
- **Draft the title and body with `Skill(codebase-intelligence:pr-description)` — always, for every
  PR, without asking whether to use it.** It analyses ALL commits on this branch against the real
  merge-base (not just the latest commit), derives the mandatory `[TICKET] task description` title
  (repo root folder name when there is no ticket), fills every template section from the actual diff,
  and **writes the description to the vault before the PR is opened**. Hand it:
  - the **Pre-PR gate** receipt block from Step 3a verbatim, one per repo (mandatory). This is what
    lets reviewers and the PR bots skip re-deriving these checks: every layer's verbatim command, its
    exit code, and the repo's own rule IDs already answered. A PR body without a receipt block whose
    SHA matches the pushed HEAD is incomplete. With a profile `local_pre_pr_gate: false`, hand it the
    Step 3a "Not run locally" line instead.
  - the **Review fan-out** result from Step 3b (mandatory):
    ```
    ## Review fan-out
    - Function: {GO|NO-GO} — {top finding or "—"}
    - Test:     {GO|NO-GO} — {top finding or "—"}
    - Security: {GO|NO-GO} — {top finding or "—"}

    Aggregate: {GO|NO-GO}
    {Top-3 blockers list, or "None"}
    {Rollback note, or "—"}
    ```
    Or, if skipped: `Skipped: tiny PR (N files, M LOC, no sensitive paths)`.
- A **failed vault write blocks the PR** — the description is a vault artifact first and a PR body
  second. Fix the write, do not fall back to a local file.
- **ASK the user to confirm or edit** the returned title and body. This confirmation stays: creating a
  PR is outward-facing. What is *not* asked is which tool wrote the description.
- Only after confirmation: create the PR with `gh pr create`
- Show the PR URL, pass it back to `pr-description` so it patches `pr:` and `## Links` into the vault
  note, then continue to Step 5 — the PR is not shipped until its pipelines are green

## Step 5: Watch pipelines until green (MANDATORY — a PR URL is not "done")

CI is where the full test suite runs; it is never run locally. Step 5 runs on the PR just created, or
on the existing PR when Step 4 found one.

1. **Checks.** `gh pr checks <PR> --watch` in the background (exit 0 = all green, 1 = a check failed,
   8 = pending); you are notified when it exits. Never report "CI is running" and stop.
2. **Red check.** `gh run view <run-id> --log-failed`, name the failing file before touching anything —
   a red check is often an unrelated flake or a worker OOM, not this PR's change. Real failure: fix,
   then commit + push through Steps 2–3 (confirmations stay). Flake/OOM: say so with the log line and
   ask before re-running the failed jobs.
3. **Bot comments.** Once checks settle, run `Skill(codebase-intelligence:prp-pr-review)` on the PR
   (Copilot, Cursor bugbot, human reviewers). Bots can lag the checks: if it finds nothing, wait about
   5 minutes and fetch once more before accepting zero. Every comment is applied or rejected with a
   one-line reason — none left open. After its decision is replied (and any fix pushed), resolve the
   review thread:
   ```bash
   # unresolved threads on the PR (repeat until this prints 0)
   gh api graphql -f query='query($o:String!,$r:String!,$n:Int!){repository(owner:$o,name:$r){pullRequest(number:$n){reviewThreads(first:100){nodes{id isResolved path comments(first:1){nodes{author{login} body}}}}}}}' \
     -f o=<owner> -f r=<repo> -F n=<PR> --jq '[.data.repository.pullRequest.reviewThreads.nodes[]|select(.isResolved|not)]|length'
   gh api graphql -f query='mutation($id:ID!){resolveReviewThread(input:{threadId:$id}){thread{isResolved}}}' -f id=<thread-id>
   ```
4. **Loop.** Any push restarts the pipelines and the bots: go back to 1. Stop after 5 cycles and hand
   the open items to the user.
5. **Done** only when every check has passed on the latest HEAD **and** no bot or reviewer comment is
   unresolved. Report each check with its run URL and each comment with its decision. Anything not
   green is stated as not green, never summarised as "mostly passing".

## Step 6: Approval request (only with a profile `approval_request`)

Runs once, after Step 5 is done. Re-check on the latest HEAD right before drafting; all three must hold:

1. `gh pr checks <PR>` exits 0 (no failed, no pending check);
2. the unresolved-thread query from Step 5 prints `0`;
3. every bot and reviewer comment has its decision from Step 5.

If any fails, do not draft; go back to Step 5. When all hold, write the draft **without asking** (a
draft sends nothing: the user reads it and presses Send in Slack, so it goes out as them):

- **Text:** the profile `message` with `{pr_url}` replaced by the PR URL, e.g.
  `Please approve: https://github.com/org/repo/pull/174`. That exact string is the whole message:
  nothing before or after it, no tool or assistant name, no emoji.
- **Where:** a Slack **draft** in the profile `slack_channel_id` (`slack_channel` is its display name),
  through the Slack draft tool (ToolSearch `+slack draft`, e.g. `slack_send_message_draft`). Never use a
  Slack send-message tool for this: it posts at once and appends "Sent using @Claude".
- **Draft already exists in that channel** (`attached_draft_exists`): do not overwrite it. Tell the user
  and give them the text to paste.
- **No Slack draft tool** (only an authenticate tool, or none): give the user the exact text to paste.
- **Once per PR:** before drafting, check the PR's vault description note for `approval_drafted:`; if
  present, skip. After drafting, add `approval_drafted: {YYYY-MM-DD}` to that note's frontmatter. No vault
  note for this PR: ask the user before drafting.

Report the channel and the draft text, and tell the user the draft is waiting for them to send.

## Rules

- NEVER skip a confirmation step — each step requires explicit user approval
- NEVER run the full test suite locally — CI runs it, and Step 5 watches it
- NEVER force-push
- NEVER commit .env, secrets, or credential files
- If the user says "skip" at any step, skip that step and move to the next — **except Step 3a**: the
  pre-PR gate is not skippable (only a project profile with `local_pre_pr_gate: false` replaces it,
  and then CI must be green in Step 5) and a 🔴 verdict blocks PR creation. If the user insists on opening a PR
  over a 🔴, say plainly which blockers are unresolved, put them at the top of the PR body, and mark the
  PR a draft.
- NEVER weaken a gate, lint severity, or rule glob, and never add `@ts-ignore` / `eslint-disable` /
  `.skip`, to make Step 3a pass — fix the code instead
- NEVER ask whether to use `pr-description`, and never hand-roll a PR body instead of calling it —
  every PR gets the `[TICKET] task description` title and the vault note
- If $ARGUMENTS is provided, use it as the commit message and as the description half of the PR title
  (the `[TICKET]` tag is still derived, never dropped)