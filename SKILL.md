---
name: github-epic
description: Executes major features and refactors through a traceable GitHub Super-Issue state machine with a fork-of-main integration branch, flat sub-issues, and strict P1..Pn + FIFO PR merges. Use when invoked via /github-epic or @github-epic.
---

# GitHub Super-Issue & Priority-FIFO Workflow

Execute the requested engineering objective through a deterministic, revertable Git and GitHub CLI (`gh`) state machine that satisfies repository CI governance gates (`issue-hierarchy-guard.yml` and `pr-super-issue-fifo-gate.yml`).

Use the bundled helper script `~/.gemini/config/skills/github-epic/scripts/epic-ctl.sh` whenever available to execute label bootstrapping, native sub-issue linking, and FIFO queue inspection deterministically.

## Mandatory Repository Governance Invariants

1. **Super-Issue Labels:** Every root epic issue must carry all three labels: `super-issue`, `epic-esque`, and `wow`, and must own **at least one** sub-issue before any pull request is opened.
2. **Sub-Issue Labels:** Every sub-issue under a `super-issue` must carry `sub-issue`, `issue`, `work`, and **exactly one** integer priority label (`P1`, `P2`, `P3`, ..., `P<n>`).
3. **Zero Nested Sub-Issues:** Never create a sub-issue under another `sub-issue`. Decomposition is strictly flat (depth = 1) beneath the `super-issue`.
4. **Fork-of-Main Topology:** Never commit or open sub-issue PRs directly against the default branch (`main`). Derive `epic/<super_num>-<kebab-slug>` from `main`, branch each sub-issue from the advancing tip of `epic/<super_num>-<kebab-slug>`, and merge sub-issue PRs into `epic/<super_num>-<kebab-slug>`.
5. **Strict P1..Pn + FIFO Order:** Process open sub-issues strictly in ascending priority order (`P1`, then `P2`, then `P3`, ..., `P<n>`). Within the same priority tier, process issues strictly by creation timestamp (**First-In, First-Out / FIFO**).

## Phase 0: Preflight & Label Bootstrap

1. Verify a clean working tree (`git status --porcelain` must be empty) and active GitHub CLI auth (`gh auth status`). Abort immediately if uncommitted local changes exist.
2. Run preflight synchronization and idempotent label setup:
   ~~~bash
   ~/.gemini/config/skills/github-epic/scripts/epic-ctl.sh preflight
   ~~~

## Phase 1: Codebase Audit, Super-Issue Creation, and Fork of Main

1. Audit the repository thoroughly (`rg`, manifests, tests, configs) to map every affected file and dependency before modifying code.
2. Create the root `super-issue` (`super-issue`, `epic-esque`, `wow`) and immediately push its dedicated integration branch forked from the default branch:
   ~~~bash
   EPIC_NUM=$(~/.gemini/config/skills/github-epic/scripts/epic-ctl.sh \
     create-super "<conventional-title>" "<kebab-slug>" "<markdown-plan>")
   ~~~

## Phase 2: Flat Priority-Ranked Sub-Issues (FIFO Creation Order)

1. Decompose the work into atomic, single-responsibility leaf operations ordered by dependency (`P1` highest priority, then `P2`, `P3`, ..., `P<n>`).
2. Create sub-issues **in the exact order they should execute within each priority tier** so their GitHub `created_at` timestamps reflect your intended FIFO sequence:
   ~~~bash
   ~/.gemini/config/skills/github-epic/scripts/epic-ctl.sh \
     add-sub "${EPIC_NUM}" "P1" "<conventional-sub-title>" "<scoped-sub-body>"
   ~~~
3. Update the parent `super-issue` body with a Markdown checklist ordered by `[P1..Pn, created_at]` for human visibility.

## Phase 3: Strict P1..Pn + FIFO Sub-Issue Execution Loop

Repeat until `~/.gemini/config/skills/github-epic/scripts/epic-ctl.sh next "${EPIC_NUM}"` returns `NONE`:

1. Query the deterministic head of the open queue:
   ~~~bash
   SUB_NUM=$(~/.gemini/config/skills/github-epic/scripts/epic-ctl.sh next "${EPIC_NUM}")
   ~~~
2. Sync the super-issue branch and cut a dedicated leaf branch from its current tip:
   ~~~bash
   git checkout "epic/${EPIC_NUM}-<kebab-slug>"
   git pull --ff-only origin "epic/${EPIC_NUM}-<kebab-slug>"
   git checkout -b "issue/${SUB_NUM}-<sub-slug>"
   ~~~
3. Implement **only** the changes scoped to `#${SUB_NUM}` and run the project's test suite, linter, and type-checker. Fix any failures before committing.
4. Commit (`<type>(<scope>): <summary> (#${SUB_NUM})`), push `issue/${SUB_NUM}-<sub-slug>`, and open a PR targeting `epic/${EPIC_NUM}-<kebab-slug>` whose body explicitly links **both** the super-issue and the sub-issue:
   ~~~bash
   PR_URL=$(gh pr create \
     --base "epic/${EPIC_NUM}-<kebab-slug>" \
     --head "issue/${SUB_NUM}-<sub-slug>" \
     --title "<type>(<scope>): <summary> (#${SUB_NUM})" \
     --body "Super-Issue: #${EPIC_NUM}"$'\n'"Implements #${SUB_NUM}")
   PR_NUM=$(basename "${PR_URL}")
   ~~~
5. Wait for required CI checks (`gh pr checks "${PR_NUM}" --watch`), squash-merge into `epic/${EPIC_NUM}-<kebab-slug>`, and explicitly close `#${SUB_NUM}` as completed before advancing to the next queued sub-issue:
   ~~~bash
   gh pr merge "${PR_NUM}" --squash --delete-branch
   gh issue close "${SUB_NUM}" --reason completed \
     --comment "Squash-merged into \`epic/${EPIC_NUM}-<kebab-slug>\` via PR #${PR_NUM} (Super-Issue #${EPIC_NUM})."
   ~~~

## Phase 4: Final Super-Issue Integration PR (Human Gate)

1. Checkout `epic/${EPIC_NUM}-<kebab-slug>`, pull latest, and run full end-to-end repository verification.
2. Open a **Draft** PR from `epic/${EPIC_NUM}-<kebab-slug>` into the default branch (`main`) containing `Super-Issue: #${EPIC_NUM}` and `Closes #${EPIC_NUM}`:
   ~~~bash
   gh pr create --draft \
     --base "${DEFAULT_BRANCH}" \
     --head "epic/${EPIC_NUM}-<kebab-slug>" \
     --title "<conventional-super-title> (#${EPIC_NUM})" \
     --body "Super-Issue: #${EPIC_NUM}"$'\n'"Closes #${EPIC_NUM}"
   ~~~
3. **Stop here.** Leave the final merge into `main` to the human reviewer.
