---
name: github-epic
description: Executes major features and refactors through a traceable GitHub Super-Issue state machine with a fork-of-main integration branch, flat sub-issues, native GitHub metadata and status lifecycle transitions, and strict P0..Pn + FIFO PR merges. Use when invoked via /github-epic or @github-epic.
---

# GitHub Super-Issue and Priority-FIFO workflow

Execute the requested engineering objective through a deterministic, revertable Git and GitHub CLI (`gh`) state machine that satisfies repository CI governance gates (`issue-hierarchy-guard.yml` and `pr-super-issue-fifo-gate.yml`).

Resolve the bundled CLI helper once per session so all phase commands stay portable:

```bash
EPIC_CTL="${EPIC_CTL:-$HOME/.gemini/config/skills/github-epic/scripts/epic-ctl.sh}"
```

## Mandatory repository governance invariants

1. Auto-assign every assignable GitHub resource to `@me`. Assign the currently authenticated GitHub user (`--assignee @me` or `"${EPIC_CTL}" assign-self <num>`) to every super-issue, sub-issue, leaf PR, final integration PR, and draft PR. Only `Issue` and `PullRequest` resources accept assignees; Milestones, Labels, Branches, Tags, Releases, Comments, Projects v2 boards, and Issue relationship links are not assignable. Pull request reviewers are separate from assignees, and GitHub forbids self-review on your own PRs. CI governance enforces at least one assignee on every governed issue and PR by default (bypassable with `--no-require-assignee`).
2. Label every super-issue with `super-issue`, `epic-esque`, and `wow`, and attach at least one native sub-issue before opening any PR.
3. Label every sub-issue with `sub-issue`, `issue`, `work`, and exactly one integer priority label (`P0`, `P1`, `P2`, ..., `P<n>`, matching `^P(0|[1-9][0-9]*)$` where `P0` is highest priority; leading zeros such as `P00` and `P01` are rejected). The `P0..Pn` labels remain mandatory and authoritative for deterministic FIFO ordering and CI gating; the native `Priority` Issue Field complements them and never replaces them.
4. Keep the hierarchy flat (`depth = 1`). Link sub-issues to the super-issue through the native sub-issues API (`parent`). Never create a sub-issue under another sub-issue, and never attach a parent to a super-issue.
5. Follow fork-of-main branch topology. Never commit directly to or open leaf sub-issue PRs against the repository default branch. Fork `epic/<super_num>-<kebab-slug>` from the default branch, cut each `issue/<sub_num>-<sub-slug>` branch from the advancing tip of `epic/<super_num>-<kebab-slug>`, and merge leaf PRs into `epic/<super_num>-<kebab-slug>` (`--merge-method rebase` by default, or `--merge-method squash`).
6. Execute open sub-issues in strict ascending `(int(P<n>), created_at, number)` order (Priority-FIFO, with `P0` highest). Never create `blocked by` or `blocking` links that invert sibling FIFO priority within the same super-issue, and never start or merge a leaf PR while any `blocked by` issue remains open (enforced by `epic-ctl.sh` and `github_issue_governance.py`).
7. Never set `Target date` on any issue (`epic-ctl.sh set-field` rejects `Target date` case-insensitively on both native Issue Fields and the Projects v2 fallback), and never create or link `security alert` relationships during epic workflows (`epic-ctl.sh link` rejects `security-alert` and `security_alert`).

## Native GitHub metadata, relationships, and statuses

GitHub exposes separate native surfaces for classification, custom fields, relationships, and lifecycle status.

### Issue Types and Issue Statuses

* Issue Types (`Task`, `Bug`, `Feature`) are GA issue classification metadata on both org and personal repositories. Default to `Feature` for super-issues, `Task` for sub-issues, and `Bug` for defect fixes. Both shipped CI workflows (`issue-hierarchy-guard.yml` and `pr-super-issue-fifo-gate.yml`) enable `--require-issue-type` by default. If a repository disables Issue Types or uses a custom taxonomy without that name, `epic-ctl.sh` warns and omits `--type`.
* Issue Statuses (`PlanningStatus`: `Backlog`, `Todo`, `In progress`, `In review`, `Done`, `Not planned`, `Duplicate`) are a separate public-preview lifecycle feature on issues. When a Projects v2 board has a matching `Status` field, GitHub syncs them automatically. If `planningStatuses` is unavailable on a repository, `epic-ctl.sh` attempts the Projects v2 fallback (`Status` field) when a linked project is configured or auto-selected, and still falls back to `gh issue close --reason completed` (or `"not planned"` / `duplicate`) for closed statuses because updating a Projects v2 `Status` field does not close the issue by itself.

### Native Issue Fields

When enabled on the owning personal account or org, GitHub provides four default Issue Fields:

| Field | Allowed values | Behavior in `github-epic` |
| --- | --- | --- |
| `Priority` | `Urgent`, `High`, `Medium`, `Low` | Complements `P0..Pn` labels (never replaces them). Defaults: `P0` -> `Urgent` (fallback `High`), `P1` and super-issues -> `High`, `P2` -> `Medium`, `P3+` -> `Low`. Override with `--priority-field`. |
| `Start date` | `YYYY-MM-DD` (UTC) | Set automatically to `<now>` UTC on issue creation. |
| `Target date` | Forbidden | Never set; blocked case-insensitively by `epic-ctl.sh set-field` across native Issue Fields and Projects v2. |
| `Effort` (fallback `Estimate`) | `High`, `Medium`, `Low` | Left unset at creation; set only post-completion via `complete-sub --effort`, `complete-epic --effort`, or `set-effort`. |

GitHub Issue Fields are owner-scoped (Organization or User, inherited by every repository under that owner) with no per-repository enable toggle. Favor enabling missing native Issue Fields before relying on Projects v2: run `"${EPIC_CTL}" bootstrap-fields [--best-effort]` or `"${EPIC_CTL}" preflight --ensure-fields` (or set `EPIC_AUTO_ENABLE_FIELDS=1|true|on`) to create only missing `Priority`, `Effort`, and `Start date` fields via GraphQL `createIssueField` (`visibility: RESTRICTED`; `Target date` is never created or set). Creating owner-level fields requires elevated scopes (`gh auth refresh -s admin:org` for Organization owners or `gh auth refresh -s user` for personal User owners, or manual setup under Settings -> Planning -> Issue fields). On `403` or scope errors, `preflight --ensure-fields` and `bootstrap-fields --best-effort` print guidance and continue, while explicit `bootstrap-fields` prints guidance and exits non-zero.

Choose post-completion `Effort` from explicit user judgment or this deterministic Git and PR-scope rubric:

* `Low`: localized change (typically 1-3 files, under 150 net diff lines excluding lockfiles and generated files, single module, 0-1 CI or review fix cycles).
* `Medium`: multi-file or cross-module change (roughly 4-10 files or 150-500 net diff lines, notable test or schema additions, or moderate review iteration).
* `High`: broad cross-cutting change (more than 10 files or 500 net diff lines, complex state/API/migration work, or multiple rework cycles).
* Super-issue rollup at `complete-epic`: `Low` for 1-2 small sub-issues, `Medium` for 3-5 moderate sub-issues, `High` for 6 or more sub-issues or multiple `High` sub-issues.

### Projects v2 fallback

When native Issue Fields or `planningStatuses` are unavailable or missing a target field on a repository, `epic-ctl.sh` falls back automatically to a linked GitHub Projects v2 board:

* Project selection: set `EPIC_PROJECT_NUMBER` (and optional `EPIC_PROJECT_OWNER`), or let `epic-ctl.sh` auto-select when exactly 1 open project is linked to `repository.projectsV2`.
* Scope requirement: writes require the `project` scope (`gh auth refresh -s project`; `read:project` alone is read-only). When the scope is missing, `epic-ctl.sh` logs a warning and skips cleanly.
* Field updates: adds the issue idempotently via `gh project item-add` and mutates fields via ID-based `gh project item-edit` (`--single-select-option-id` for `Status`, `Priority`, and `Effort` with `Estimate` fallback, matching names and options case-insensitively such as `In progress` and `In Progress`; `--date` for `Start date`). `Target date` remains blocked, and closed statuses still call `gh issue close --reason ...` when `planningStatuses` is unavailable.

### Opt-in compute-cost reporting (`EPIC_COMPUTE_COST`)

Compute-cost reporting is disabled by default (`EPIC_COMPUTE_COST` unset, empty, `0`, `off`, or `false`) and never writes to or overwrites GitHub's native engineering `Effort` field. When enabled, `epic-ctl.sh` records AI compute telemetry separately through an idempotent issue comment containing `<!-- github-epic:compute-cost -->` (patching an existing marked comment via REST API rather than editing the last comment).

* Enable via `EPIC_COMPUTE_COST=1|true|on|auto|ccusage|otel|json|cmd|text` or pass `--compute-cost` (with optional `--cost-json <path|->` or `--cost-text <str>`) to `complete-sub` or `complete-epic`, or run standalone `"${EPIC_CTL}" record-cost <issue_num> [--cost-json <path|->] [--cost-text <str>] [--source <mode>]`.
* Supported harness-native telemetry inputs (resolved in this order for `auto` and boolean modes):
  1. Explicit `--cost-json <path|->` or manual `/stats` text via `--cost-text <str>`.
  2. Custom hook via `EPIC_COMPUTE_COST_CMD` (exports `EPIC_ISSUE_NUM`, `EPIC_SUPER_NUM`, `EPIC_PR_NUM`, `EPIC_REPO`; stdout parsed as JSON or plain text).
  3. File input via `EPIC_COMPUTE_COST_FILE` (`ccusage` JSON, OpenTelemetry OTLP metrics JSON such as `claude_code.*`, `gemini_cli.*`, `gen_ai.*`, Claude hook or CLI JSON, normalized JSON, or plain `/stats` text).
  4. `ccusage` on `PATH` (`ccusage session --id "$EPIC_COMPUTE_COST_SESSION" --json --offline` when `EPIC_COMPUTE_COST_SESSION` is set, otherwise `ccusage daily --json --offline`).
* Missing telemetry or absent `python3` prints a warning (falling back to plain text when `python3` is absent) and returns `0` so merges and issue closures never fail.

### Relationships and Development sidebar linking

* `parent`: flat `depth = 1` sub-issue linkage managed by `add-sub`.
* `blocked by` and `blocking`: native Issue Dependencies managed via `--blocked-by`, `--blocking`, or `"${EPIC_CTL}" link <N> blocked-by|blocking <M>`. Sibling dependencies must respect FIFO order; open blockers prevent both `start-sub` and leaf PR validation.
* `relates to`: native GraphQL `addRelatesTo` relationship managed via `--relates-to` or `"${EPIC_CTL}" link <N> relates-to <M>`.
* `security alert`: forbidden. Never create or attach security-alert relationships.
* Development sidebar linking: GitHub ignores `Closes #M` and `Fixes #M` keywords on PRs targeting non-default branches (`epic/<N>-<slug>`), so those keywords neither populate the Development sidebar nor auto-close the sub-issue on merge. `epic-ctl.sh` handles this directly: `start-sub` links `issue/<M>-<slug>` with `gh issue develop`, `open-leaf-pr` links the open PR to `#M` immediately via GraphQL `addCloseIssueReferences`, and `complete-sub` verifies the link with `closedByPullRequestsReferences(includeClosedPrs: true)` before setting status `Done` (auto-closing `#M` as `COMPLETED`, or falling back to `gh issue close --reason completed`). `open-final-pr` and `complete-epic` apply the same Development link and verification for the super-issue.

Atomic helpers for mid-flight adjustments: `"${EPIC_CTL}" bootstrap-fields [--best-effort]`, `assign-self <num>`, `set-type <issue_num> <Task|Bug|Feature>`, `set-status <issue_num> <status>`, `set-field <issue_num> <field> <value>`, `set-effort <issue_num> <High|Medium|Low>`, `link <issue_num> <blocked-by|blocking|relates-to> <target_num>`, `link-dev <issue_num> <pr_num>`, and `record-cost <issue_num> [--cost-json <path|->] [--cost-text <str>] [--source <mode>]`.

## CI governance defaults

* `issue-hierarchy-guard.yml` passes `--require-issue-type` by default alongside `--rerun-open-prs --rerun-workflow pr-super-issue-fifo-gate.yml`, requiring canonical Issue Types (`Task`, `Bug`, or `Feature`), canonical labels (including `P0..Pn` matching `^P(0|[1-9][0-9]*)$`), `>= 1` assignee, flat `depth = 1` hierarchy, and deadlock-free sibling dependencies on governed issues.
* `pr-super-issue-fifo-gate.yml` enables both `--require-issue-type` and `--allow-non-epic-prs` by default. Non-epic PRs (such as Dependabot or chore PRs whose head branch does not start with `epic/` or `issue/` and whose base branch does not start with `epic/`) pass with an informational log while all `epic/*` and `issue/*` PRs remain strictly validated.
* Rolling-upgrade safety: because `pr-super-issue-fifo-gate.yml` runs the canonical `tools/github_issue_governance.py` fetched from `origin/<default_branch>`, it probes `validate-pr --help` before appending `--require-issue-type` and `--allow-non-epic-prs`, avoiding `argparse` failures when upgrading from an older default branch.

## Plan-only mode vs active execution

Before Phase 1, check whether the user requested planning only or full implementation:

### Plan-only mode

When the user asks only to create a GitHub epic and sub-issues without implementing code, ask whether initial statuses should be `Backlog` or `Todo` (or honor the choice they already stated). Pass `--status Backlog` or `--status Todo` to `create-super` and every `add-sub` call. Because `epic-ctl.sh` runs `setIssueStatus` after creation and `--assignee @me`, GitHub's auto-assign-to-`Todo` rule does not override `Backlog`. Complete Phase 1 and Phase 2 (including the checklist in the super-issue body) and stop cleanly after Phase 2 without cutting leaf branches or opening PRs.

### Active execution mode

Create issues with the default `--status Todo`, then proceed through Phases 3 and 4, transitioning statuses `Todo` -> `In progress` -> `In review` -> `Done`.

## Phase 0: Preflight and label bootstrap

1. Verify a clean working tree (`git status --porcelain` is empty) and active GitHub CLI auth (`gh auth status`). Abort if uncommitted local changes exist.
2. Export `EPIC_CTL` and run preflight to sync the default branch, verify `@me`, bootstrap the 9 canonical labels (`super-issue`, `epic-esque`, `wow`, `sub-issue`, `issue`, `work`, plus priority tiers `P0` `#B60205` highest, `P1` `#D93F0B` high, and `P2` `#FBCA04` standard; `P3+` labels are created on demand with `#1D76DB` without clobbering `P0`-`P2`), and log repository capabilities (Issue Types, Issue Statuses, Issue Fields). Pass `--ensure-fields` (or set `EPIC_AUTO_ENABLE_FIELDS=1`) to create missing native owner Issue Fields (`Priority`, `Effort`, `Start date`) before falling back to Projects v2:

```bash
EPIC_CTL="${EPIC_CTL:-$HOME/.gemini/config/skills/github-epic/scripts/epic-ctl.sh}"
"${EPIC_CTL}" preflight
```

## Phase 1: Codebase audit, super-issue creation, and fork of default branch

1. Audit the repository (`rg`, manifests, tests, configs) to map every affected file and dependency before modifying code.
2. Create the root super-issue (`super-issue`, `epic-esque`, `wow`, `--assignee @me`, default `--type Feature`, `--priority-field High`, `Start date` set to UTC today, no `Target date`) and push `epic/<EPIC_NUM>-<kebab-slug>` forked from the default branch:

```bash
EPIC_NUM=$("${EPIC_CTL}" create-super \
  "<conventional-title>" \
  "<kebab-slug>" \
  "<markdown-plan>" \
  --type Feature \
  --priority-field High \
  --status Todo)
```

In plan-only mode, pass `--status Backlog` or `--status Todo` per the user's choice. Optional relationship flags `--blocked-by <csv>`, `--blocking <csv>`, and `--relates-to <csv>` are also supported.

## Phase 2: Flat priority-ranked sub-issues (FIFO creation order)

1. Decompose the work into atomic, single-responsibility leaf tasks ordered by dependency (`P0` first, then `P1`, `P2`, ..., `P<n>`).
2. Create sub-issues sequentially in the exact execution order required within each priority tier so their GitHub `created_at` timestamps encode the intended FIFO sequence:

```bash
SUB_NUM=$("${EPIC_CTL}" add-sub \
  "${EPIC_NUM}" \
  "P0" \
  "<conventional-sub-title>" \
  "<scoped-sub-body>" \
  --type Task \
  --status Todo)
```

`add-sub` validates `^P(0|[1-9][0-9]*)$` (rejecting leading zeros like `P00` and `P01`, and creating `P3+` labels on demand with `#1D76DB` without clobbering `P0`-`P2`), assigns `@me`, links `parent` to `#${EPIC_NUM}`, maps `Priority` from `P<n>` by default (`P0` -> `Urgent` with `High` fallback, `P1` -> `High`, `P2` -> `Medium`, `P3+` -> `Low`; overridable via `--priority-field`), sets `Start date` to UTC today, checks optional `--blocked-by`, `--blocking`, and `--relates-to` links against sibling FIFO inversions, applies `--status` after assignment, and spaces creation by 1 second for distinct FIFO timestamps. Use `--type Bug` for defect fixes.
3. Update the parent super-issue body with a Markdown checklist ordered by `[P0..Pn, created_at]` for human visibility.
4. If operating in plan-only mode, stop here and report `#${EPIC_NUM}`, `epic/${EPIC_NUM}-<kebab-slug>`, and the ordered sub-issues to the user.

## Phase 3: Strict P0..Pn + FIFO sub-issue execution loop

Repeat until `"${EPIC_CTL}" next "${EPIC_NUM}"` prints `NONE`:

1. Query the deterministic head of the open queue:

```bash
SUB_NUM=$("${EPIC_CTL}" next "${EPIC_NUM}")
```

If `next` warns on stderr about open `blocked by` dependencies, resolve the blocker before proceeding.
2. Start the sub-issue. `start-sub` checks clean state, queue position, and open blockers, syncs `epic/${EPIC_NUM}-<kebab-slug>`, creates and links `issue/${SUB_NUM}-<sub-slug>` via `gh issue develop` (falling back to `git checkout -b`), confirms `@me` assignment on both issues, and transitions `#${EPIC_NUM}` (if `Todo` or `Backlog`) and `#${SUB_NUM}` to `In progress`:

```bash
"${EPIC_CTL}" start-sub "${EPIC_NUM}" "${SUB_NUM}" "<sub-slug>"
```

3. Implement only the changes scoped to `#${SUB_NUM}`, run the project test suite, linter, and type-checker, fix any failures, and commit with `<type>(<scope>): <summary> (#${SUB_NUM})`.
4. Push `issue/${SUB_NUM}-<sub-slug>` and open the leaf PR targeting `epic/${EPIC_NUM}-<kebab-slug>`. `open-leaf-pr` passes `--assignee @me`, includes `Super-Issue: #${EPIC_NUM}` and `Implements #${SUB_NUM}`, links the PR in `#${SUB_NUM}`'s Development sidebar via `addCloseIssueReferences` while open, and transitions `#${SUB_NUM}` to `In review` (pass `--draft` to keep status `In progress`):

```bash
PR_NUM=$("${EPIC_CTL}" open-leaf-pr \
  "${EPIC_NUM}" \
  "${SUB_NUM}" \
  "<type>(<scope>): <summary> (#${SUB_NUM})" \
  "<optional-summary>")
```

5. Complete the sub-issue. `complete-sub` confirms `@me` assignment, watches CI checks, confirms the Development link before merge, merges into `epic/${EPIC_NUM}-<kebab-slug>` (`--merge-method rebase` default, or `--merge-method squash`) with `--delete-branch`, verifies the Development link with `includeClosedPrs: true`, optionally sets post-completion `Effort`, posts or updates the separate compute-cost comment when `EPIC_COMPUTE_COST` or `--compute-cost` is enabled (never modifying `Effort`), transitions `#${SUB_NUM}` to `Done` (auto-closing as `COMPLETED`, or falling back to Projects v2 and `gh issue close --reason completed`), and syncs local `epic/${EPIC_NUM}-<kebab-slug>`:

```bash
"${EPIC_CTL}" complete-sub \
  "${EPIC_NUM}" \
  "${SUB_NUM}" \
  "${PR_NUM}" \
  --effort Low
```

### Mid-epic default-branch hotfix recovery

CI requires `epic/${EPIC_NUM}-<kebab-slug>` to remain ahead of or identical to the repository default branch (`behind_by == 0`). If a hotfix lands on the default branch mid-epic, rebase the epic branch before opening or merging the next PR:

```bash
DEFAULT_BRANCH="$(gh repo view --json defaultBranchRef -q '.defaultBranchRef.name')"
git checkout "epic/${EPIC_NUM}-<kebab-slug>"
git fetch origin
git rebase "origin/${DEFAULT_BRANCH}"
git push --force-with-lease origin "epic/${EPIC_NUM}-<kebab-slug>"
```

If a leaf branch `issue/${SUB_NUM}-<sub-slug>` is already open, rebase it onto `epic/${EPIC_NUM}-<kebab-slug>` and push with `--force-with-lease`.

## Phase 4: Final super-issue integration PR (human gate)

1. Check out `epic/${EPIC_NUM}-<kebab-slug>`, pull latest, verify it is not behind the default branch (run the mid-epic rebase sequence above if needed), and run full end-to-end repository verification.
2. Open the final integration PR targeting the repository default branch (pass `--draft` by default for human review). `open-final-pr` verifies `next "${EPIC_NUM}"` is `NONE`, passes `--assignee @me`, includes `Super-Issue: #${EPIC_NUM}` and `Closes #${EPIC_NUM}`, links the PR in `#${EPIC_NUM}`'s Development sidebar while open, and transitions `#${EPIC_NUM}` to `In review` when ready (or keeps `In progress` when `--draft`):

```bash
FINAL_PR_NUM=$("${EPIC_CTL}" open-final-pr \
  "${EPIC_NUM}" \
  "<conventional-super-title> (#${EPIC_NUM})" \
  "<optional-summary>" \
  --draft)
```

3. Stop here by default and leave the final merge into the default branch to the human reviewer. Once approved (or when the user explicitly requests finishing the merge), run `complete-epic`, which confirms `@me` assignment, watches checks, confirms the Development link before and after merge, merges with `--merge-method rebase` (default, or `--merge-method squash`) and `--delete-branch`, sets optional rollup `Effort`, posts or updates the separate compute-cost comment when `EPIC_COMPUTE_COST` or `--compute-cost` is enabled, transitions `#${EPIC_NUM}` to `Done`, and syncs the local default branch:

```bash
"${EPIC_CTL}" complete-epic \
  "${EPIC_NUM}" \
  "${FINAL_PR_NUM}" \
  --effort Medium
```
