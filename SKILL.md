---
name: github-epic
description: Executes major features and refactors through a traceable GitHub Super-Issue state machine with a fork-of-main integration branch, flat sub-issues, super-issue blocked-by dependencies, inferred native Issue Types, mandatory assignees, Development branch/PR links, native status lifecycle transitions, and strict P0..Pn + FIFO PR merges. Use when invoked via /github-epic or @github-epic.
---

# GitHub Super-Issue and Priority-FIFO workflow

Execute the requested engineering objective through a deterministic, revertable Git and GitHub CLI (`gh`) state machine that satisfies repository CI governance gates (`issue-hierarchy-guard.yml` and `pr-super-issue-fifo-gate.yml`).

Resolve the bundled CLI helper once per session so all phase commands stay portable:

```bash
EPIC_CTL="${EPIC_CTL:-$HOME/.gemini/config/skills/github-epic/scripts/epic-ctl.sh}"
```

## Mandatory repository governance invariants

1. Always assign every assignable GitHub resource; leave nothing unassigned. Set the assignee of every super-issue, sub-issue, leaf PR, final integration PR, and draft PR to the repository's default CODEOWNER, resolved in GitHub precedence order (`.github/CODEOWNERS` -> `CODEOWNERS` -> `docs/CODEOWNERS`) from the last `*` rule's first assignable individual `@user` (skipping teams and email addresses), falling back to the `gh` authenticated username resolved via `gh api user` whenever no assignable default codeowner exists. `epic-ctl.sh` resolves, verifies post-write, and repairs non-empty assignment across every involved issue and PR at every lifecycle step (`create-super`, `add-sub`, `start-sub`, `open-leaf-pr`, `complete-sub`, `open-final-pr`, `complete-epic`, plus `assign-default <num>` and `assign-self <num>`). Only `Issue` and `PullRequest` resources accept assignees; Milestones, Labels, Branches, Tags, Releases, Comments, Projects v2 boards, and Issue relationship links are not assignable. Pull request reviewers are separate from assignees, and GitHub forbids self-review on your own PRs. CI governance requires at least one valid assignee (checking both `assignees` and `assignedActors`) on every governed issue and PR by default (opt out with `--no-require-assignee`).
2. Label every super-issue with `super-issue`, `epic-esque`, and `wow`, attach at least one native sub-issue before opening any PR, and mark the super-issue `blocked-by` ALL of its same-repo sub-issues. No super-issue may lack `blocked-by` sub-issue(s) once sub-issues exist or on any PR. Immediately after attaching `parent`, `add-sub` links `#<super_num>` `blocked-by` `#<sub_num>` via REST `POST /repos/{owner}/{repo}/issues/{super_num}/dependencies/blocked_by` (sending integer `issue_id`, idempotent with pre-check and HTTP 422 re-verification). Use `sync-super-blockers <super_num>` to reconcile existing epics. Every lifecycle step (`start-sub`, `open-leaf-pr`, `complete-sub`, `open-final-pr`, `complete-epic`) verifies and repairs missing blockers, and zero open blockers may remain on `#<super_num>` before opening or merging the final integration PR. GitHub caps `blocked_by` (and `blocking`) dependencies at 50 per issue (versus 100 direct sub-issues), so split larger initiatives across multiple super-issues rather than exceeding 50 sub-issues under one super-issue. CI governance enforces `require_super_blocked_by=True` by default (opt out with `--no-require-super-blocked-by`).
3. Never leave native GitHub Issue `Type` unset or default on any super-issue or sub-issue. Always infer the native Issue `Type` for every super-issue from the epic's general goal (title and plan body) and for every sub-issue from its description (title and scoped body), resolving against the repository's enabled Issue Types (`isEnabled == true`; GA on both organization and personal repositories, starting with `Bug`, `Task`, and `Feature` plus up to 25 custom owner types). Both `create-super` and `add-sub` default to `--type auto`, verify `issueType` post-write, and fail closed with `Settings -> Planning -> Issue types` guidance if zero Issue Types are enabled (opt out only via `--no-require-issue-type`). Every lifecycle step repairs unset types via `verify_or_repair_issue_type`. CI governance enforces `require_issue_type=True` by default (opt out with `--no-require-issue-type`).
4. Label every sub-issue with `sub-issue`, `issue`, `work`, and exactly one integer priority label (`P0`, `P1`, `P2`, ..., `P<n>`, matching `^P(0|[1-9][0-9]*)$` where `P0` is highest priority; leading zeros such as `P00` and `P01` are rejected). The `P0..Pn` labels remain mandatory and authoritative for deterministic FIFO ordering and CI gating; the native `Priority` Issue Field complements them and never replaces them.
5. Keep the hierarchy flat (`depth = 1`). Link sub-issues to the super-issue through the native sub-issues API (`parent`). Never create a sub-issue under another sub-issue, and never attach a parent to a super-issue.
6. Follow fork-of-main branch topology and link every super-issue and sub-issue in GitHub's "Development" setting ("Link a branch, pull request, or create a branch") to its respective branch(es) and PR(s). Never commit directly to or open leaf sub-issue PRs against the repository default branch. Fork `epic/<super_num>-<kebab-slug>` from the default branch (linked to `#<super_num>` in Development), cut each `issue/<sub_num>-<sub-slug>` branch from the advancing tip of `epic/<super_num>-<kebab-slug>` linked in `#<sub_num>`'s Development setting (`gh issue develop` / GraphQL `createLinkedBranch`, never falling back to an unlinked branch), and link every leaf and final PR explicitly via GraphQL `addCloseIssueReferences` (`open-leaf-pr`, `open-final-pr`, `link-dev`) because GitHub ignores `Closes #N` keywords on PRs targeting non-default branches (`epic/*`). Multiple branches (`link-branch <issue_num> --branch <b1> [--branch <b2> ...] [--base <base_ref>]`) and multiple PRs (`link-dev <issue_num> <pr_num> [<pr_num> ...]`) per issue are supported up to GitHub's cap of 10 Development links per issue. Merge leaf PRs into `epic/<super_num>-<kebab-slug>` (`--merge-method rebase` default, or `--merge-method squash`). CI governance enforces `require_dev_link=True` by default on active `issue/*` and `epic/*` branches and all governed PRs (opt out with `--no-require-dev-link`).
7. Execute open sub-issues in strict ascending `(int(P<n>), created_at, number)` order (Priority-FIFO, with `P0` highest). Never create `blocked by` or `blocking` links that invert sibling FIFO priority within the same super-issue, and never start or merge a leaf PR while any `blocked by` issue remains open (enforced by `epic-ctl.sh` and `github_issue_governance.py`).
8. Never set `Target date` on any issue (`epic-ctl.sh set-field` rejects `Target date` case-insensitively on both native Issue Fields and the Projects v2 fallback), and never create or link `security alert` relationships during epic workflows (`epic-ctl.sh link` rejects `security-alert` and `security_alert`).

## Native GitHub metadata, relationships, and statuses

GitHub exposes separate native surfaces for classification, custom fields, relationships, and lifecycle status.

### Issue Types and Issue Statuses

* Issue Types are GA issue classification metadata on both organization-owned and personal user-owned repositories. Every account starts with `Bug`, `Task`, and `Feature` and supports up to 25 custom owner-defined types (`Settings -> Planning -> Issue types`). `epic-ctl.sh` discovers all enabled types (`isEnabled == true`) at runtime via GraphQL `repository.issueTypes(first: 100)` (with REST `GET /repos/{owner}/{repo}/issue-types` fallback). Both `create-super` and `add-sub` default to `--type auto`, running deterministic inference from the super-issue's general goal or the sub-issue's description (matching Conventional Commit prefixes, weighted keywords, and custom enabled type names and descriptions). An explicit `--type <Name>` is validated against enabled types and fails closed if unknown or disabled. If a repository has zero enabled Issue Types, `epic-ctl.sh` fails closed with `Settings -> Planning -> Issue types` guidance instead of creating an untyped issue (opt out only via `--no-require-issue-type`). Because GitHub's REST API silently drops `type` without push access, `epic-ctl.sh` verifies `issueType` is non-null post-write and repairs unset types across every lifecycle step via `gh issue edit --type` (falling back to REST `PATCH /repos/{owner}/{repo}/issues/{num}` or GraphQL `updateIssueIssueType`). Use `infer-type`, `ensure-type`, or `set-type` for standalone inspection or updates. Both `tools/github_issue_governance.py` and the shipped CI workflows enforce `require_issue_type=True` by default (`--no-require-issue-type` opt-out).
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
* `blocked by` and `blocking`: native Issue Dependencies managed via REST `POST /repos/{owner}/{repo}/issues/{issue_number}/dependencies/blocked_by` (`-F issue_id="<integer_db_id>"`, compatible across all `gh` CLI versions, with pre-check and HTTP 422 re-verification). `add-sub` immediately links `#<super_num>` `blocked-by` `#<sub_num>` after attaching `parent`, `sync-super-blockers <super_num>` reconciles existing epics, and every lifecycle step verifies and repairs missing blockers. Every super-issue must be `blocked-by` all of its same-repo sub-issues (up to GitHub's 50-blocker cap per issue) and have zero open blockers before final merge. Sibling dependencies (`--blocked-by`, `--blocking`, `"${EPIC_CTL}" link <N> blocked-by|blocking <M>`) must respect FIFO order, and open blockers prevent `start-sub` and leaf PR validation.
* `relates to`: native GraphQL `addRelatesTo` relationship managed via `--relates-to` or `"${EPIC_CTL}" link <N> relates-to <M>`.
* `security alert`: forbidden. Never create or attach security-alert relationships.
* Development setting linking ("Link a branch, pull request, or create a branch"): GitHub restricts closing keywords (`Closes #M`, `Fixes #M`, `Resolves #M`) to PRs targeting the repository's default branch. On non-default base branches (`epic/<N>-<slug>`), closing keywords do not link the PR in the Development sidebar and do not auto-close the sub-issue on merge. Therefore explicit GraphQL `addCloseIssueReferences` (`open-leaf-pr`, `open-final-pr`, `link-dev`) is mandatory, and verification must query `closedByPullRequestsReferences(first: 100, includeClosedPrs: true)` (GitHub defaults `includeClosedPrs` to `false`, which hides merged and closed PRs) alongside `linkedBranches(first: 100)`.
* Branch linking and limits: `create-super` creates and links `epic/<N>-<slug>` in `#N`'s Development setting and `start-sub` creates and links `issue/<M>-<slug>` in `#M`'s Development setting via `gh issue develop` / GraphQL `createLinkedBranch` (failing loudly rather than creating an unlinked branch). Because `createLinkedBranch` only creates a new remote ref and returns `linkedBranch: null` if the branch already exists on remote, an already-pushed standalone branch cannot be retroactively linked without recreating the ref (`epic-ctl.sh` reports this clearly and detects diverged local branches); once a PR exists for that branch, link the PR directly via `link-dev <issue_num> <pr_num>`. Multiple branches (`link-branch <issue_num> --branch <b1> [--branch <b2> ...] [--base <base_ref>]`) and multiple PRs (`link-dev <issue_num> <pr_num> [<pr_num> ...]`) per issue are supported up to GitHub's 10-link Development cap per issue (and 10 linked issues per PR). Opening a PR from a linked branch auto-promotes the standalone branch entry to the PR entry in the Development panel. `open-leaf-pr` and `open-final-pr` always link the open PR via `addCloseIssueReferences` and verify it in `closedByPullRequestsReferences(first: 100, includeClosedPrs: true)`; `complete-sub` and `complete-epic` verify the link before and after merge (`includeClosedPrs: true`) before setting `Done` (or falling back to Projects v2 and `gh issue close --reason completed`).

## CI governance defaults

All 4 governance gates are ON by default in `tools/github_issue_governance.py` (`enforce-issues` and `validate-pr`) and in both shipped workflows (`issue-hierarchy-guard.yml` and `pr-super-issue-fifo-gate.yml`):

* Assignees (`require_assignee=True`, opt-out `--no-require-assignee`; `--require-assignee` default-on alias): requires at least one valid assignee (recognizing both `assignees` and `assignedActors`) on every governed super-issue, sub-issue, leaf PR, and final integration PR.
* Issue Types (`require_issue_type=True`, opt-out `--no-require-issue-type`; `--require-issue-type` backward-compatible default-on alias): validates non-null, properly cased Issue Types against the repository's cached enabled Issue Types (falling back to `Task`, `Bug`, `Feature` when unavailable), rejecting unset or wrong-case values such as `task`.
* Super-issue `blocked-by` all sub-issues (`require_super_blocked_by=True`, opt-out `--no-require-super-blocked-by`; `--require-super-blocked-by` default-on alias): verifies every same-repo sub-issue is in the super-issue's `blocked_by` list (with `issues`-event retry for the brief post-creation window) and verifies `sub_num` is in `parent.blocked_by`. Separately, `validate_final_integration_pr` enforces zero open blockers on the super-issue unconditionally (even when `--no-require-super-blocked-by` is passed). `validate-pr` unconditionally requires at least one sub-issue (`require_sub_issues=True`); `enforce-issues` defaults `require_sub_issues` to `event_name != "issues"` (preserving `issues` event actions during Phase 1 unless `--require-sub-issues` is passed, while rejecting 0-sub-issue super-issues on `schedule` and `workflow_dispatch` unless `--no-require-sub-issues` is passed).
* Development branch/PR linkage (`require_dev_link=True`, opt-out `--no-require-dev-link`; `--require-dev-link` default-on alias): queries `linkedBranches(first: 100)` and `closedByPullRequestsReferences(first: 100, includeClosedPrs: true)` with `headRefName`. Whenever a PR exists (`validate-pr`), the PR number itself must appear in `closedByPullRequestsReferences` (a `linkedBranch` cannot mask an unlinked PR); `validate_leaf_pr` also validates extra active `issue/<sub_num>-*` branches on `#<sub_num>`, and `validate_final_integration_pr` also validates extra active `epic/<super_num>-*` branches on `#<super_num>`. On branch-only audits (`enforce-issues`), every active `issue/<sub_num>-*` branch on an open sub-issue and every active `epic/<super_num>-*` branch on an open super-issue must match either `linkedBranches` or a linked PR's `headRefName`.
* Workflow behavior and rolling-upgrade safety: `issue-hierarchy-guard.yml` passes `--rerun-open-prs --rerun-workflow pr-super-issue-fifo-gate.yml` alongside the default-on gates. `pr-super-issue-fifo-gate.yml` enables `--allow-non-epic-prs` by default (passing Dependabot or chore PRs whose head branch does not start with `epic/` or `issue/` and whose base branch does not start with `epic/` while keeping strict validation on all `epic/*` and `issue/*` PRs) and loads the canonical `origin/<default_branch>:tools/github_issue_governance.py`, probing `validate-pr --help` before passing flags so upgrades against older default branches never fail `argparse`.

## Plan-only mode vs active execution

Before Phase 1, check whether the user requested planning only or full implementation:

### Plan-only mode

When the user asks only to create a GitHub epic and sub-issues without implementing code, ask whether initial statuses should be `Backlog` or `Todo` (or honor the choice they already stated). Pass `--status Backlog` or `--status Todo` to `create-super` and every `add-sub` call. Because `epic-ctl.sh` runs `setIssueStatus` after creation and default assignee enforcement, GitHub's auto-assign-to-`Todo` rule does not override `Backlog`. All governance invariants still apply in plan-only mode (inferred native Issue Types, non-empty assignees, `epic/*` Development branch link, and super-issue `blocked-by` all sub-issues). Complete Phase 1 and Phase 2 (including the checklist in the super-issue body) and stop cleanly after Phase 2 without cutting leaf branches or opening PRs.

### Active execution mode

Create issues with the default `--status Todo`, then proceed through Phases 3 and 4, transitioning statuses `Todo` -> `In progress` -> `In review` -> `Done`.

## Phase 0: Preflight and label bootstrap

1. Verify a clean working tree (`git status --porcelain` is empty) and active GitHub CLI auth (`gh auth status`). Abort if uncommitted local changes exist.
2. Export `EPIC_CTL` and run preflight to sync the default branch, resolve the authenticated `gh` username via `gh api user` (best-effort under non-user tokens) and the default assignee (default `CODEOWNERS` owner or authenticated `gh` user), bootstrap the 9 canonical labels (`super-issue`, `epic-esque`, `wow`, `sub-issue`, `issue`, `work`, plus priority tiers `P0` `#B60205` highest, `P1` `#D93F0B` high, and `P2` `#FBCA04` standard; `P3+` labels are created on demand with `#1D76DB` without clobbering `P0`-`P2`), and discover enabled repository Issue Types (`isEnabled == true`), Issue Statuses, and Issue Fields. Pass `--ensure-fields` (or set `EPIC_AUTO_ENABLE_FIELDS=1`) to create missing native owner Issue Fields (`Priority`, `Effort`, `Start date`) before falling back to Projects v2:

```bash
EPIC_CTL="${EPIC_CTL:-$HOME/.gemini/config/skills/github-epic/scripts/epic-ctl.sh}"
"${EPIC_CTL}" preflight
```

## Phase 1: Codebase audit, super-issue creation, and fork of default branch

1. Audit the repository (`rg`, manifests, tests, configs) to map every affected file and dependency before modifying code.
2. Create the root super-issue (`super-issue`, `epic-esque`, `wow`, assigned to default `CODEOWNERS` owner or authenticated `gh` user with post-create verification, `--type auto` inferred from the super-issue's general goal against enabled repository Issue Types and verified non-null post-write, `--priority-field High`, `Start date` set to UTC today, no `Target date`) and create/link `epic/<EPIC_NUM>-<kebab-slug>` from the default branch in `#${EPIC_NUM}`'s Development setting:

```bash
EPIC_NUM=$("${EPIC_CTL}" create-super \
  "<conventional-title>" \
  "<kebab-slug>" \
  "<markdown-plan>" \
  --type auto \
  --priority-field High \
  --status Todo)
```

`--type auto` is the default when `--type` is omitted; pass an explicit `--type <TypeName>` only when overriding inference with a specific enabled repository Issue Type. If zero Issue Types are enabled on the repository, `create-super` fails closed with `Settings -> Planning -> Issue types` guidance unless `--no-require-issue-type` is explicitly passed. In plan-only mode, pass `--status Backlog` or `--status Todo` per the user's choice. Optional relationship flags `--blocked-by <csv>`, `--blocking <csv>`, and `--relates-to <csv>` are also supported.

## Phase 2: Flat priority-ranked sub-issues (FIFO creation order)

1. Decompose the work into atomic, single-responsibility leaf tasks ordered by dependency (`P0` first, then `P1`, `P2`, ..., `P<n>`). Keep each super-issue at or below 50 sub-issues so every sub-issue can be linked as a `blocked-by` dependency on `#${EPIC_NUM}` within GitHub's 50-blocker platform cap.
2. Create sub-issues sequentially in the exact execution order required within each priority tier so their GitHub `created_at` timestamps encode the intended FIFO sequence:

```bash
SUB_NUM=$("${EPIC_CTL}" add-sub \
  "${EPIC_NUM}" \
  "P0" \
  "<conventional-sub-title>" \
  "<scoped-sub-body>" \
  --type auto \
  --status Todo)
```

`add-sub` validates `^P(0|[1-9][0-9]*)$` (rejecting leading zeros like `P00` and `P01`, and creating `P3+` labels on demand with `#1D76DB` without clobbering `P0`-`P2`), infers the native Issue `Type` from the sub-issue's title and description (`--type auto` default, validated and verified non-null post-write against enabled repository Issue Types, and repairing `#${EPIC_NUM}`'s Issue Type if unset), assigns the default `CODEOWNERS` owner (or authenticated `gh` user) and verifies/repairs non-empty assignees on both `#${EPIC_NUM}` and `#${SUB_NUM}`, links `parent` to `#${EPIC_NUM}`, immediately links `#${EPIC_NUM}` `blocked-by` `#${SUB_NUM}` via REST `POST .../dependencies/blocked_by` and verifies presence, maps `Priority` from `P<n>` by default (`P0` -> `Urgent` with `High` fallback, `P1` -> `High`, `P2` -> `Medium`, `P3+` -> `Low`; overridable via `--priority-field`), sets `Start date` to UTC today, checks optional `--blocked-by`, `--blocking`, and `--relates-to` links against sibling FIFO inversions, applies `--status` after assignment, and spaces creation by 1 second for distinct FIFO timestamps.
3. Update the parent super-issue body with a Markdown checklist ordered by `[P0..Pn, created_at]` for human visibility, and run `"${EPIC_CTL}" sync-super-blockers "${EPIC_NUM}"` if reconciling pre-existing or manually edited sub-issues so `#${EPIC_NUM}` is verified `blocked-by` every sub-issue.
4. If operating in plan-only mode, stop here and report `#${EPIC_NUM}`, `epic/${EPIC_NUM}-<kebab-slug>`, and the ordered sub-issues to the user.

## Phase 3: Strict P0..Pn + FIFO sub-issue execution loop

Repeat until `"${EPIC_CTL}" next "${EPIC_NUM}"` prints `NONE`:

1. Query the deterministic head of the open queue:

```bash
SUB_NUM=$("${EPIC_CTL}" next "${EPIC_NUM}")
```

If `next` warns on stderr about open `blocked by` dependencies, resolve the blocker before proceeding.
2. Start the sub-issue. `start-sub` checks clean state, queue position, and open blockers on `#${SUB_NUM}`, verifies and repairs `#${EPIC_NUM}` `blocked-by` `#${SUB_NUM}`, verifies and repairs non-empty assignees and non-null enabled Issue Types on both `#${EPIC_NUM}` and `#${SUB_NUM}`, syncs `epic/${EPIC_NUM}-<kebab-slug>`, creates and links `issue/${SUB_NUM}-<sub-slug>` in `#${SUB_NUM}`'s GitHub Development setting via `gh issue develop` (with GraphQL `createLinkedBranch` fallback and strict `linkedBranches` verification, failing loudly rather than creating an unlinked branch), and transitions `#${EPIC_NUM}` (if `Todo` or `Backlog`) and `#${SUB_NUM}` to `In progress`:

```bash
"${EPIC_CTL}" start-sub "${EPIC_NUM}" "${SUB_NUM}" "<sub-slug>"
```

If a sub-issue requires additional linked branches, create and link them through `"${EPIC_CTL}" link-branch "${SUB_NUM}" --branch <b1> [--branch <b2> ...] [--base "epic/${EPIC_NUM}-<kebab-slug>"]`.
3. Implement only the changes scoped to `#${SUB_NUM}`, run the project test suite, linter, and type-checker, fix any failures, and commit with `<type>(<scope>): <summary> (#${SUB_NUM})`.
4. Push `issue/${SUB_NUM}-<sub-slug>` and open the leaf PR targeting `epic/${EPIC_NUM}-<kebab-slug>`. `open-leaf-pr` verifies and repairs `#${EPIC_NUM}` `blocked-by` `#${SUB_NUM}`, verifies or creates the sub-issue Development branch link before pushing (reporting a clear error if an unlinked remote branch already exists or local history diverged), verifies and repairs assignees on `#${EPIC_NUM}`, `#${SUB_NUM}`, and the new PR plus Issue Types on `#${EPIC_NUM}` and `#${SUB_NUM}`, includes `Super-Issue: #${EPIC_NUM}` and `Implements #${SUB_NUM}`, links the open PR in `#${SUB_NUM}`'s Development sidebar via `addCloseIssueReferences` and verifies `closedByPullRequestsReferences(first: 100, includeClosedPrs: true)`, and transitions `#${SUB_NUM}` to `In review` (pass `--draft` to keep status `In progress`):

```bash
PR_NUM=$("${EPIC_CTL}" open-leaf-pr \
  "${EPIC_NUM}" \
  "${SUB_NUM}" \
  "<type>(<scope>): <summary> (#${SUB_NUM})" \
  "<optional-summary>")
```

If a sub-issue spans multiple PRs, link all of them in Development via `"${EPIC_CTL}" link-dev "${SUB_NUM}" <pr_1> [<pr_2> ...]`.
5. Complete the sub-issue. `complete-sub` verifies and repairs `#${EPIC_NUM}` `blocked-by` `#${SUB_NUM}`, non-empty assignees on `#${EPIC_NUM}`, `#${SUB_NUM}`, and `#${PR_NUM}`, and non-null Issue Types on `#${EPIC_NUM}` and `#${SUB_NUM}`, watches CI checks, confirms the PR Development link before merge, merges into `epic/${EPIC_NUM}-<kebab-slug>` (`--merge-method rebase` default, or `--merge-method squash`) with `--delete-branch`, verifies the Development link after merge with `closedByPullRequestsReferences(first: 100, includeClosedPrs: true)`, optionally sets post-completion `Effort`, posts or updates the separate compute-cost comment when `EPIC_COMPUTE_COST` or `--compute-cost` is enabled (never modifying `Effort`), transitions `#${SUB_NUM}` to `Done` (auto-closing as `COMPLETED`, or falling back to Projects v2 and `gh issue close --reason completed`), and syncs local `epic/${EPIC_NUM}-<kebab-slug>`:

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
2. Open the final integration PR targeting the repository default branch (pass `--draft` by default for human review). `open-final-pr` verifies `next "${EPIC_NUM}"` is `NONE`, runs `sync-super-blockers "${EPIC_NUM}"` and verifies zero open blockers remain on `#${EPIC_NUM}`, verifies and repairs assignees on `#${EPIC_NUM}` and the PR plus Issue Type on `#${EPIC_NUM}`, includes `Super-Issue: #${EPIC_NUM}` and `Closes #${EPIC_NUM}`, explicitly links the open PR in `#${EPIC_NUM}`'s Development sidebar via `addCloseIssueReferences` and verifies `closedByPullRequestsReferences(first: 100, includeClosedPrs: true)`, and transitions `#${EPIC_NUM}` to `In review` when ready (or keeps `In progress` when `--draft`):

```bash
FINAL_PR_NUM=$("${EPIC_CTL}" open-final-pr \
  "${EPIC_NUM}" \
  "<conventional-super-title> (#${EPIC_NUM})" \
  "<optional-summary>" \
  --draft)
```

3. Stop here by default and leave the final merge into the default branch to the human reviewer. Once approved (or when the user explicitly requests finishing the merge), run `complete-epic`, which runs `sync-super-blockers "${EPIC_NUM}"` and verifies zero open blockers on `#${EPIC_NUM}`, verifies and repairs non-empty assignees on `#${EPIC_NUM}` and `#${FINAL_PR_NUM}` plus Issue Type on `#${EPIC_NUM}`, watches checks, confirms the PR Development link before and after merge (`includeClosedPrs: true`), merges with `--merge-method rebase` (default, or `--merge-method squash`) and `--delete-branch`, sets optional rollup `Effort`, posts or updates the separate compute-cost comment when `EPIC_COMPUTE_COST` or `--compute-cost` is enabled, transitions `#${EPIC_NUM}` to `Done`, and syncs the local default branch:

```bash
"${EPIC_CTL}" complete-epic \
  "${EPIC_NUM}" \
  "${FINAL_PR_NUM}" \
  --effort Medium
```

## CLI reference

| Subcommand | Signature | Purpose |
| --- | --- | --- |
| `preflight` | `preflight [--ensure-fields]` | Verify clean tree and `gh` auth, resolve default assignee, sync default branch, bootstrap 9 canonical labels, discover enabled Issue Types and repo capabilities |
| `bootstrap-fields` | `bootstrap-fields [--best-effort]` | Create missing native owner Issue Fields (`Priority`, `Effort`, `Start date`; never `Target date`) |
| `create-super` | `create-super "<title>" "<slug>" ["<body>"] [--type auto\|<Name>] [--no-require-issue-type] [--priority-field ...] [--status Todo\|Backlog] [--blocked-by ...] [--blocking ...] [--relates-to ...]` | Create root super-issue with inferred enabled Issue Type, verified default assignee, `Start date`, and linked `epic/<num>-<slug>` branch |
| `add-sub` | `add-sub <super_num> <P0..Pn> "<title>" ["<body>"] [--type auto\|<Name>] [--no-require-issue-type] [--priority-field ...] [--status Todo\|Backlog] [--blocked-by ...] [--blocking ...] [--relates-to ...]` | Create flat `depth=1` sub-issue with inferred enabled Issue Type, verified default assignees (`super` + `sub`), native `parent` link, immediate `#<super_num>` `blocked-by` `#<sub_num>` link, and 1s FIFO spacing |
| `sync-super-blockers` | `sync-super-blockers <super_num>` | Idempotently link `#<super_num>` `blocked-by` every same-repo sub-issue (fails closed on 0 sub-issues, >50 sub-issues, or verification failure) |
| `next` | `next <super_num>` | Return next open sub-issue in `(int(P<n>), created_at, number)` order or `NONE` |
| `start-sub` | `start-sub <super_num> <sub_num> <slug> [--no-require-issue-type]` | Verify clean tree, FIFO head, zero open blockers; verify/repair super blocker, assignees, and Issue Types; create/link `issue/<sub_num>-<slug>` in Development; set `In progress` |
| `open-leaf-pr` | `open-leaf-pr <super_num> <sub_num> "<title>" ["<body>"] [--draft] [--no-require-issue-type]` | Verify/repair super blocker, branch link, assignees (`super`, `sub`, `pr`), and Issue Types; open leaf PR into `epic/*`; link PR via `addCloseIssueReferences`; set `In review` (unless `--draft`) |
| `complete-sub` | `complete-sub <super_num> <sub_num> <pr_num> [--effort High\|Medium\|Low] [--merge-method rebase\|squash] [--compute-cost] [--cost-json <path\|->] [--cost-text <str>] [--no-require-issue-type]` | Verify/repair super blocker, assignees, Issue Types, and PR Development link (`includeClosedPrs: true`); watch checks; merge with `--delete-branch`; set optional `Effort`/compute-cost; set `Done` |
| `open-final-pr` | `open-final-pr <super_num> "<title>" ["<body>"] [--draft] [--no-require-issue-type]` | Verify `next` is `NONE`; run `sync-super-blockers` and verify zero open blockers; verify/repair assignees and Issue Type; open final PR to default branch; link PR via `addCloseIssueReferences`; set `In review` (unless `--draft`) |
| `complete-epic` | `complete-epic <super_num> <pr_num> [--effort High\|Medium\|Low] [--merge-method rebase\|squash] [--compute-cost] [--cost-json <path\|->] [--cost-text <str>] [--no-require-issue-type]` | Run `sync-super-blockers` and verify zero open blockers; verify/repair assignees, Issue Type, and PR Development link (`includeClosedPrs: true`); watch checks; merge with `--delete-branch`; set optional rollup `Effort`/compute-cost; set `Done` |
| `assign-default` | `assign-default <num>` | Assign default `CODEOWNERS` owner (or authenticated `gh` user) on an issue or PR and verify non-empty assignees |
| `assign-self` | `assign-self <num>` | Assign the authenticated `gh` username (`gh api user`) on an issue or PR and verify non-empty assignees |
| `infer-type` | `infer-type <super\|sub> --title "<title>" [--body "<body>" \| --body-file <path\|->]` | Deterministically infer an enabled repository Issue Type from goal or description text (`--body-file -` reads stdin) |
| `ensure-type` | `ensure-type <issue_num> [--role super\|sub] [--type <Name\|auto>] [--no-require-issue-type]` | Verify or repair an issue's native Issue Type against enabled repository Issue Types |
| `set-type` | `set-type <issue_num> <TypeName> [--no-require-issue-type]` | Set an enabled repository Issue Type on an issue and verify non-null post-write |
| `set-status` | `set-status <issue_num> <status>` | Set native `PlanningStatus` (with Projects v2 fallback and `gh issue close --reason ...` for closed statuses) |
| `set-field` | `set-field <issue_num> <field> <value>` | Set native Issue Field or Projects v2 fallback; rejects `Target date` case-insensitively |
| `set-effort` | `set-effort <issue_num> <High\|Medium\|Low>` | Set post-completion `Effort` (`Estimate` fallback) |
| `link` | `link <issue_num> <blocked-by\|blocking\|relates-to> <target_num>` | Create dependency (via REST `POST .../dependencies/blocked_by`) or `relates to` link with FIFO guard; rejects `security-alert`/`security_alert` |
| `link-branch` | `link-branch <issue_num> <branch_name> [base_ref] [--base <base_ref>] [--checkout]` or `link-branch <issue_num> --branch <b1> [--branch <b2> ...] [--base <base_ref>]` | Create and link one or more branches in an issue's Development setting via `gh issue develop` / `createLinkedBranch` and verify `linkedBranches` (`--checkout` is single-branch only) |
| `link-dev` | `link-dev <issue_num> <pr_num> [<pr_num> ...]` | Link one or more PRs in an issue's Development setting via `addCloseIssueReferences` and verify in `closedByPullRequestsReferences(first: 100, includeClosedPrs: true)` |
| `record-cost` | `record-cost <issue_num> [--cost-json <path\|->] [--cost-text <str>] [--source <mode>]` | Idempotently create or patch the `<!-- github-epic:compute-cost -->` comment without touching `Effort` |

## Verification checklist

Confirm every item before reporting Phase 2 (plan-only) or Phase 4 (execution) complete:

* Assignees: every super-issue, sub-issue, leaf PR, and final PR has at least one valid assignee (zero unassigned resources).
* Issue Types: every super-issue and sub-issue has a non-null, enabled native GitHub Issue `Type` inferred from its goal or description (zero untyped issues).
* Super-issue blockers: `#<super_num>` is `blocked-by` every same-repo sub-issue (within the 50-blocker limit), and zero open blockers remain on `#<super_num>` before opening or merging the final integration PR.
* Development links: `epic/<super_num>-<slug>` is linked to `#<super_num>`, every active `issue/<sub_num>-*` branch is linked to `#<sub_num>`, and every leaf PR and final PR appears in `closedByPullRequestsReferences(first: 100, includeClosedPrs: true)` for its issue.
* Hierarchy and order: flat `depth = 1` native sub-issues, canonical labels (`P0..Pn` matching `^P(0|[1-9][0-9]*)$`), strict `(int(P<n>), created_at, number)` FIFO execution, and no sibling blocker inversions.
* Forbidden fields and links: no `Target date` set on any issue and no `security alert` relationships created.
