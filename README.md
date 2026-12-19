# GitHub Epic
## *Human-readable PRs* - (`github-epic`)

![GitHub Epic](.github/banner.png)

Deterministic, revertable Git and GitHub CLI (`gh`) state machine for decomposing engineering objectives into a flat GitHub Super-Issue hierarchy with super-issue `blocked-by` dependencies, inferred native Issue Types, mandatory assignees, GitHub Development branch/PR links, native status lifecycle transitions, strict `P0..Pn` + FIFO pull request execution, and CI governance gates.

Invoked via `/github-epic` or `@github-epic` (see [SKILL.md](SKILL.md)).

## Repository layout

| Path | Purpose |
| --- | --- |
| [.gitignore](.gitignore) | Ignores Python bytecode (`__pycache__/`, `*.py[cod]`), tool caches, and editor swap files so local test runs keep the Git working tree clean |
| [SKILL.md](SKILL.md) | Skill definition, governance invariants, plan-only mode, Effort rubric, opt-in compute-cost reporting, Phases 0-4 execution protocol, CLI reference, and verification checklist |
| [scripts/epic-ctl.sh](scripts/epic-ctl.sh) | Pure Bash + `gh` CLI helper for preflight, labels, native Issue Fields bootstrap, Projects v2 fallback, super/sub-issues, inferred Issue Types, super-issue `blocked-by` syncing, Development branch/PR linking, opt-in compute-cost comments, PR lifecycle, and FIFO queue lookup |
| [tools/github_issue_governance.py](tools/github_issue_governance.py) | Standalone Python 3.12 stdlib governance validator (`enforce-issues`, `validate-pr`) with all 4 governance gates ON by default |
| [tests/test_github_issue_governance.py](tests/test_github_issue_governance.py) | Stdlib `unittest` suite validating hierarchy, anti-nesting, assignees, super-issue blockers, Issue Types, Development links, topology, and Priority-FIFO rules |
| [tests/test_epic_ctl.sh](tests/test_epic_ctl.sh) | Offline Bash test harness with a fake `gh` shim covering `epic-ctl.sh` subcommands, guards, pagination, Issue Type inference, super-issue blocker syncing, Development links, Projects v2 fallback, and compute-cost hooks |
| [.github/workflows/issue-hierarchy-guard.yml](.github/workflows/issue-hierarchy-guard.yml) | CI workflow enforcing issue labels, enabled Issue Types, assignees, super-issue `blocked-by` sub-issues, Development branch links, anti-nesting, sibling dependency ordering, and targeted PR gate reruns |
| [.github/workflows/pr-super-issue-fifo-gate.yml](.github/workflows/pr-super-issue-fifo-gate.yml) | CI workflow enforcing PR branch topology, enabled Issue Types, super-issue blockers, Development PR links, non-epic PR passthrough (`--allow-non-epic-prs`), assignees, Priority-FIFO ordering, unit tests, and shell checks |
| [references/](references/) | Reference workflow templates kept identical to `.github/workflows/` (`issue-hierarchy-guard.yml`, `pr-super-issue-fifo-gate.yml`) |

## Prerequisites

* `git` with a clean working tree (`git status --porcelain` empty)
* GitHub CLI `gh` (>= 2.x; `>= 2.94.0` adds native structured issue flags, while `scripts/epic-ctl.sh` uses REST and GraphQL `gh api` paths so core workflows work across `gh` versions), authenticated via `gh auth status`
* `python3` 3.12+ (standard library only; zero third-party packages)
* Optional: `shellcheck` for local linting of shell scripts

Standalone `jq` is not required; `scripts/epic-ctl.sh` uses `gh`'s built-in `--jq` evaluator and optionally uses `python3` (standard library only) to normalize JSON telemetry in `record-cost` (falling back to plain text when `python3` is absent).

Optional GitHub token scopes for extra features:

* `admin:org` (Organization) or `user` (personal account) when creating missing owner-level native Issue Fields via `bootstrap-fields` or `preflight --ensure-fields` (`gh auth refresh -s admin:org` or `gh auth refresh -s user`).
* `project` (read and write) when using the automatic Projects v2 fallback (`gh auth refresh -s project`; `read:project` alone is read-only).

## Mandatory governance invariants

1. Always assign every assignable GitHub resource; leave nothing unassigned. Super-issues, sub-issues, leaf PRs, final PRs, and draft PRs are assigned to the repository's default CODEOWNER, resolved in GitHub precedence order (`.github/CODEOWNERS` -> `CODEOWNERS` -> `docs/CODEOWNERS`) from the last `*` rule's first assignable individual `@user` (skipping org teams and email addresses), falling back to the `gh` authenticated username resolved via `gh api user` when no assignable default codeowner exists. `epic-ctl.sh` resolves, verifies post-write, and repairs non-empty assignees across all involved issues and PRs at every lifecycle step (`create-super`, `add-sub`, `start-sub`, `open-leaf-pr`, `complete-sub`, `open-final-pr`, `complete-epic`, plus `assign-default <num>` and `assign-self <num>`). Milestones, Labels, Branches, Tags, Releases, Comments, Projects v2 boards, and Issue relationship links do not accept assignees (`Assignable` in GitHub's GraphQL schema covers only `Issue` and `PullRequest`). Pull request reviewers are separate from assignees, and GitHub forbids self-review on your own PRs. CI requires at least one valid assignee (recognizing both `assignees` and `assignedActors`) on every governed issue and PR by default (opt out with `--no-require-assignee`).
2. Super-issue labels, ownership, and `blocked-by` ALL sub-issues: every root epic issue carries `super-issue`, `epic-esque`, and `wow`, owns at least one native sub-issue before any PR is validated, and is marked `blocked-by` every same-repo sub-issue. No super-issue may lack `blocked-by` sub-issue(s) once sub-issues exist or on any PR. Immediately after attaching `parent`, `add-sub` links `#<super_num>` `blocked-by` `#<sub_num>` via REST `POST /repos/{owner}/{repo}/issues/{super_num}/dependencies/blocked_by` (sending integer `issue_id`, idempotent with pre-check and HTTP 422 re-verification). `sync-super-blockers <super_num>` reconciles existing epics, every lifecycle step verifies and repairs missing blockers, and zero open blockers may remain on `#<super_num>` before opening or merging the final integration PR. GitHub caps `blocked_by` (and `blocking`) links at 50 per issue (versus 100 direct sub-issues), so split larger epics rather than exceeding 50 sub-issues under one super-issue. CI enforces `require_super_blocked_by=True` by default (opt out with `--no-require-super-blocked-by`).
3. Mandatory native Issue `Type` inference (never unset): no governed super-issue or sub-issue may have an unset or invalid native GitHub Issue `Type`. Always infer the native Issue `Type` from the super-issue's general goal (title and plan body) and from each sub-issue's description (title and scoped body) against the repository's enabled Issue Types (`isEnabled == true`; GA on both organization and personal repositories, starting with `Bug`, `Task`, and `Feature` plus up to 25 custom owner-defined types). Both `create-super` and `add-sub` default to `--type auto`, verify `issueType` post-write, and fail closed with `Settings -> Planning -> Issue types` guidance if zero Issue Types are enabled (opt out only via `--no-require-issue-type`). Every lifecycle step verifies and repairs unset types via `verify_or_repair_issue_type`. CI enforces `require_issue_type=True` by default (opt out with `--no-require-issue-type`).
4. Sub-issue labels and authoritative `P0..Pn` priority: every sub-issue under a super-issue carries `sub-issue`, `issue`, `work`, and exactly one integer priority label (`P0`, `P1`, `P2`, ..., `P<n>`, matching `^P(0|[1-9][0-9]*)$` where `P0` is highest priority; leading zeros such as `P00` and `P01` are rejected). `P0..Pn` labels remain mandatory and authoritative for deterministic FIFO ordering and CI gating; the native `Priority` Issue Field complements them and never replaces them.
5. Zero nested sub-issues: decomposition is strictly flat (`depth = 1`). Never create a sub-issue under another sub-issue, and never attach a parent to a super-issue.
6. Fork-of-main topology and GitHub "Development" setting linking (branch(es) and PR(s)): never open leaf sub-issue PRs directly against the default branch. Fork `epic/<super_num>-<kebab-slug>` from the default branch (linked to `#<super_num>` in Development), cut each `issue/<sub_num>-<sub-slug>` branch from the advancing tip of `epic/<super_num>-<kebab-slug>` linked in `#<sub_num>`'s GitHub "Development" setting ("Link a branch, pull request, or create a branch" via `gh issue develop` / GraphQL `createLinkedBranch`), and link every leaf and final PR explicitly via GraphQL `addCloseIssueReferences` (`open-leaf-pr`, `open-final-pr`, `link-dev`) because GitHub ignores closing keywords (`Closes #N`) on PRs targeting non-default branches (`epic/*`). Multiple branches (`link-branch <issue_num> --branch <b1> [--branch <b2> ...] [--base <base_ref>]`) and multiple PRs (`link-dev <issue_num> <pr_num> [<pr_num> ...]`) per issue are supported up to GitHub's 10-link Development cap per issue. Merge leaf PRs into `epic/<super_num>-<kebab-slug>` (`--merge-method rebase` default, or `--merge-method squash`). CI enforces `require_dev_link=True` by default on active `issue/*` and `epic/*` branches and all governed PRs (opt out with `--no-require-dev-link`).
7. Strict `P0..Pn` + FIFO order and dependency consistency: process open sub-issues in ascending `(int(P<n>), created_at, number)` order (`P0` highest). Native `blocked by` / `blocking` dependencies must never invert sibling FIFO order within a super-issue, and leaf PRs cannot merge while any `blocked by` issue remains open.
8. Forbidden metadata and links: never set `Target date` on any issue (`epic-ctl.sh set-field` rejects `Target date` case-insensitively on both native Issue Fields and the Projects v2 fallback), and never create or link `security alert` relationships (`epic-ctl.sh link` rejects `security-alert` and `security_alert`).

### Canonical labels

| Role | Required labels | Forbidden labels |
| --- | --- | --- |
| Super-Issue (`depth = 0`) | `super-issue`, `epic-esque`, `wow` | `sub-issue`, `issue`, `work`, `P<n>` |
| Sub-Issue (`depth = 1`) | `sub-issue`, `issue`, `work`, and exactly one `P0..Pn` (`^P(0|[1-9][0-9]*)$`) | `super-issue`, `epic-esque`, `wow` |

`epic-ctl.sh preflight` bootstraps 9 canonical labels: the 6 hierarchy markers (`super-issue`, `epic-esque`, `wow`, `sub-issue`, `issue`, `work`) plus 3 priority tiers (`P0` `#B60205` highest, `P1` `#D93F0B` high, `P2` `#FBCA04` standard). Higher-numbered tiers (`P3+`) are created on demand by `add-sub` with color `#1D76DB` without clobbering `P0`-`P2`. Leading-zero labels such as `P00` and `P01` are rejected.

## Native GitHub metadata, relationships, and statuses

### Issue Types vs Issue Statuses

GitHub separates issue classification from issue lifecycle status:

* Issue Types are GA classification metadata on both organization-owned and personal user-owned repositories. Every account starts with `Bug`, `Task`, and `Feature` and supports up to 25 custom owner-defined types under `Settings -> Planning -> Issue types`. `epic-ctl.sh` discovers enabled types (`isEnabled == true`) at runtime via GraphQL `repository.issueTypes(first: 100)` (with REST `GET /repos/{owner}/{repo}/issue-types` fallback). Both `create-super` and `add-sub` default to `--type auto`, inferring an enabled repository type from the super-issue's general goal or the sub-issue's description (using Conventional Commit prefixes, weighted keyword scoring, and custom enabled type names and descriptions). Explicit `--type <Name>` values are validated against enabled repository types and fail closed if unknown or disabled. If zero Issue Types are enabled, `epic-ctl.sh` fails closed with `Settings -> Planning -> Issue types` guidance rather than creating an untyped issue (opt out only via `--no-require-issue-type`). Because GitHub's REST API silently drops `type` without push access, `epic-ctl.sh` verifies `issueType` post-write and repairs unset types across all lifecycle steps via `gh issue edit --type` (falling back to REST `PATCH /repos/{owner}/{repo}/issues/{num}` or GraphQL `updateIssueIssueType`). Standalone helpers `infer-type`, `ensure-type`, and `set-type` expose inference and repair directly. Both `tools/github_issue_governance.py` and the shipped CI workflows enforce `require_issue_type=True` by default (`--no-require-issue-type` opt-out).
* Issue Statuses (`PlanningStatus`: `Backlog`, `Todo`, `In progress`, `In review`, `Done`, `Not planned`, `Duplicate`) are a separate public-preview lifecycle feature directly on issues. When a Projects v2 board has a matching `Status` field, GitHub syncs them automatically. If `planningStatuses` is unavailable on a repository, `epic-ctl.sh` attempts the Projects v2 fallback (`Status` field) when a linked project and `project` scope are available, and still falls back to `gh issue close --reason completed` (or `"not planned"` / `duplicate`) for closed statuses because updating a Projects v2 `Status` field does not close the issue by itself.

### Native Issue Fields

Issue Fields are owner-scoped (Organization or User, inherited by every repository under that owner) with no per-repository enable toggle. When enabled, GitHub provides four default fields:

| Field | Values | Lifecycle rule |
| --- | --- | --- |
| `Priority` | `Urgent`, `High`, `Medium`, `Low` | Complements `P0..Pn` labels (never replaces them). Default mapping: `P0` -> `Urgent` (fallback `High`), `P1` and super-issues -> `High`, `P2` -> `Medium`, `P3+` -> `Low`. Overridable with `--priority-field`. |
| `Start date` | `YYYY-MM-DD` (UTC) | Set automatically to `<now>` UTC on creation. |
| `Target date` | Forbidden | Never set; blocked case-insensitively by `epic-ctl.sh set-field` across native Issue Fields and Projects v2. |
| `Effort` (fallback `Estimate`) | `High`, `Medium`, `Low` | Set only post-completion via `complete-sub --effort`, `complete-epic --effort`, or `set-effort`. |

To favor native Issue Fields before falling back to Projects v2, run `epic-ctl.sh bootstrap-fields [--best-effort]` or `epic-ctl.sh preflight --ensure-fields` (or set `EPIC_AUTO_ENABLE_FIELDS=1|true|on`). Both commands create only missing `Priority`, `Effort`, and `Start date` fields via GraphQL `createIssueField` (`visibility: RESTRICTED`) and never create or touch `Target date`. Owner-level creation requires `admin:org` (Organization) or `user` (personal account) scope, or manual creation under GitHub Settings -> Planning -> Issue fields. On `403` or scope errors, `preflight --ensure-fields` and `bootstrap-fields --best-effort` log guidance and continue, while explicit `bootstrap-fields` logs guidance and exits non-zero.

Post-completion `Effort` uses explicit user judgment or a deterministic Git and PR-scope rubric (files changed, net diff lines excluding lockfiles and generated files, review and CI rework cycles, and sub-issue rollup for the super-issue; see [SKILL.md](SKILL.md)) passed via `--effort High|Medium|Low`.

### Projects v2 fallback

When native Issue Fields or `planningStatuses` are unavailable or missing a target field on a repository, `epic-ctl.sh` falls back automatically to a linked GitHub Projects v2 board:

* Project discovery: reads explicit `EPIC_PROJECT_NUMBER` (and optional `EPIC_PROJECT_OWNER`), or auto-selects a board only when exactly 1 open project is linked in `repository.projectsV2`.
* Scope detection: requires the `project` write scope (`gh auth refresh -s project`; `read:project` alone cannot mutate items). If the scope is missing, `epic-ctl.sh` logs a warning and skips cleanly without exposing tokens.
* Item mutations: adds the issue idempotently via `gh project item-add` and updates fields via ID-based `gh project item-edit` (`--single-select-option-id` for `Status`, `Priority`, and `Effort` with `Estimate` fallback, matching names and option values case-insensitively such as `In progress` and `In Progress`; `--date` for `Start date`). `Target date` remains blocked, and closed statuses still run `gh issue close --reason ...` when `planningStatuses` is unavailable.

### Opt-in compute-cost reporting (`EPIC_COMPUTE_COST`)

Compute-cost reporting is disabled by default (`EPIC_COMPUTE_COST` unset, empty, `0`, `off`, or `false`) and never writes to or overwrites GitHub's native engineering `Effort` field. When enabled, `epic-ctl.sh` posts or updates a single idempotent issue comment containing the marker `<!-- github-epic:compute-cost -->` (patching the existing marked comment via REST API rather than editing the last comment).

* Enable on `complete-sub` and `complete-epic` via `EPIC_COMPUTE_COST=1|true|on|auto|ccusage|otel|json|cmd|text` or `--compute-cost` (with optional `--cost-json <path|->` or `--cost-text <str>`), or call standalone `epic-ctl.sh record-cost <issue_num> [--cost-json <path|->] [--cost-text <str>] [--source <mode>]`.
* Supported harness-native telemetry sources (checked in this order in `auto` and boolean modes):
  1. Explicit `--cost-json <path|->` or manual `/stats` text via `--cost-text <str>`.
  2. Custom hook via `EPIC_COMPUTE_COST_CMD` (exports `EPIC_ISSUE_NUM`, `EPIC_SUPER_NUM`, `EPIC_PR_NUM`, `EPIC_REPO`; stdout parsed as JSON or plain text).
  3. File input via `EPIC_COMPUTE_COST_FILE` (`ccusage` JSON, OpenTelemetry OTLP metrics JSON such as `claude_code.*`, `gemini_cli.*`, `gen_ai.*`, Claude hook or CLI JSON, normalized JSON, or plain `/stats` text).
  4. `ccusage` on `PATH` (`ccusage session --id "$EPIC_COMPUTE_COST_SESSION" --json --offline` when `EPIC_COMPUTE_COST_SESSION` is set, otherwise `ccusage daily --json --offline`).
* If telemetry cannot be collected or `python3` is unavailable, `epic-ctl.sh` prints a warning (using plain-text formatting when `python3` is absent) and exits `0` so PR merges and issue closures are unaffected.

### Relationships and Development sidebar linking

* `parent`: flat `depth = 1` native sub-issues API (`add-sub`).
* `blocked by` and `blocking`: native Issue Dependencies API managed via REST `POST /repos/{owner}/{repo}/issues/{issue_number}/dependencies/blocked_by` (`-F issue_id="<integer_db_id>"`, compatible across all `gh` CLI versions, with pre-check and HTTP 422 duplicate verification). `add-sub` immediately links `#<super_num>` `blocked-by` `#<sub_num>` after attaching `parent`, `sync-super-blockers <super_num>` reconciles existing epics, and every lifecycle step verifies and repairs missing blockers. Every super-issue must be `blocked-by` all same-repo sub-issues (within GitHub's 50-blocker cap per issue) and have zero open blockers before final integration PR merge. Sibling dependencies (`--blocked-by`, `--blocking`, `link <N> blocked-by|blocking <M>`) are enforced against FIFO priority inversions by both `epic-ctl.sh` and `tools/github_issue_governance.py`, and open blockers prevent starting or merging leaf PRs.
* `relates to`: native GraphQL `addRelatesTo` API (`--relates-to`, `link <N> relates-to <M>`).
* `security alert`: forbidden and blocked by `epic-ctl.sh link`.
* Development setting linking ("Link a branch, pull request, or create a branch"): GitHub restricts closing keywords (`Closes #M`, `Fixes #M`, `Resolves #M`) to PRs targeting the repository's default branch. On non-default integration branches (`epic/<N>-<slug>`), closing keywords neither link the PR in the Development sidebar nor auto-close the sub-issue on merge. `epic-ctl.sh` therefore uses GraphQL `addCloseIssueReferences` (`open-leaf-pr`, `open-final-pr`, `link-dev`) and verifies linkage with `closedByPullRequestsReferences(first: 100, includeClosedPrs: true)` (because GitHub's schema defaults `includeClosedPrs` to `false`, hiding merged/closed PRs) alongside `linkedBranches(first: 100)`.
* Multi-branch, multi-PR, and existing-branch rules: `create-super` links `epic/<N>-<slug>` and `start-sub` links `issue/<M>-<slug>` via `gh issue develop` / `createLinkedBranch` and verifies `linkedBranches` (failing loudly rather than creating an unlinked branch). Because `createLinkedBranch` only creates a new remote ref (returning `linkedBranch: null` if the branch already exists on remote), an already-pushed standalone branch cannot be retroactively linked without recreating the ref; once a PR exists for that branch, link the PR directly via `link-dev <issue_num> <pr_num>`. Multiple branches (`link-branch <issue_num> --branch <b1> [--branch <b2> ...] [--base <base_ref>]`) and multiple PRs (`link-dev <issue_num> <pr_num> [<pr_num> ...]`) per issue are supported up to GitHub's cap of 10 Development links per issue (and 10 linked issues per PR). Opening a PR from a linked branch auto-promotes the standalone branch entry to the PR entry in GitHub's Development panel. `open-leaf-pr` and `open-final-pr` always link the open PR via `addCloseIssueReferences` and verify it in `closedByPullRequestsReferences(first: 100, includeClosedPrs: true)`; `complete-sub` and `complete-epic` verify the link before and after merge (`includeClosedPrs: true`) before setting `Done` (closing `#M` as `COMPLETED`, or falling back to Projects v2 and `gh issue close --reason completed`).

## Branch and pull request topology

```mermaid
flowchart LR
    M["default branch (e.g. main)"] -->|"1. create-super (Todo)"| E["epic/N-slug"]
    E -->|"2. start-sub (In progress)"| S1["issue/A-task-1 (P0, 1st FIFO)"]
    S1 -->|"open-leaf-pr (In review, Dev link) -> complete-sub (Done)"| E
    E -->|"3. pull and branch after #A Done"| S2["issue/B-task-2 (P0, 2nd FIFO)"]
    S2 -->|"open-leaf-pr -> complete-sub (Done)"| E
    E -->|"4. pull and branch after #B Done"| S3["issue/C-task-3 (P1)"]
    S3 -->|"open-leaf-pr -> complete-sub (Done)"| E
    E -->|"5. open-final-pr (Closes #N, 0 open subs) -> complete-epic (Done)"| M
```

## CLI reference

### `scripts/epic-ctl.sh`

Set `EPIC_CTL` for portable invocation (and set `EPIC_CTL_NO_SLEEP=1` in automated tests to skip the 1-second FIFO creation delay in `add-sub` and check-registration waits):

```bash
EPIC_CTL="${EPIC_CTL:-$HOME/.gemini/config/skills/github-epic/scripts/epic-ctl.sh}"
```

| Subcommand | Signature | Purpose |
| --- | --- | --- |
| `preflight` | `preflight [--ensure-fields]` | Verify clean tree and `gh` auth, probe the authenticated `gh` username via `gh api user` (best-effort under non-user tokens) and resolve the default assignee (`CODEOWNERS` or authenticated `gh` user), pull default branch, bootstrap 9 canonical labels (including `P0`-`P2`), optionally create missing native owner Issue Fields (`--ensure-fields` or `EPIC_AUTO_ENABLE_FIELDS=1`), and discover enabled repository Issue Types (`isEnabled == true`) and capabilities |
| `bootstrap-fields` | `bootstrap-fields [--best-effort]` | Create missing native owner Issue Fields (`Priority`, `Effort`, `Start date`; never `Target date`) via `createIssueField`; prints scope guidance and exits non-zero on auth failure unless `--best-effort` is passed |
| `create-super` | `create-super "<title>" "<slug>" ["<body>"] [--type auto\|<TypeName>] [--no-require-issue-type] [--priority-field Urgent\|High\|Medium\|Low] [--status Todo\|Backlog] [--blocked-by <csv>] [--blocking <csv>] [--relates-to <csv>]` | Create root super-issue (default `CODEOWNERS` owner or authenticated `gh` user, verified non-empty; `--type auto` inferred from super-issue goal against enabled repo types and verified non-null post-write; `High`, `Start date`, status after assignment), create and link `epic/<num>-<slug>` in Development, print `<num>` |
| `add-sub` | `add-sub <super_num> <P0..Pn> "<title>" ["<body>"] [--type auto\|<TypeName>] [--no-require-issue-type] [--priority-field Urgent\|High\|Medium\|Low] [--status Todo\|Backlog] [--blocked-by <csv>] [--blocking <csv>] [--relates-to <csv>]` | Create flat `depth=1` sub-issue (default `CODEOWNERS` owner or authenticated `gh` user, verified/repaired on both `super` and `sub`; `--type auto` inferred from sub-issue description and verified/repaired on both issues; `P0..Pn` label with on-demand `P3+` creation + mapped `Priority`; `Start date`; native `parent` link; immediate `#<super_num>` `blocked-by` `#<sub_num>` link via REST `POST .../dependencies/blocked_by`; sibling FIFO blocker guard; status after assignment; 1s FIFO spacing), print `<sub_num>` |
| `sync-super-blockers` | `sync-super-blockers <super_num>` | Idempotently link `#<super_num>` `blocked-by` every same-repo sub-issue via REST `POST .../dependencies/blocked_by`; fails closed on 0 sub-issues, >50 sub-issues, or verification failure |
| `next` | `next <super_num>` | Paginate all sub-issues across pages and globally sort open children by `(int(P<n>), created_at, number)`, warn on stderr if head has open blockers, print `<sub_num>` or `NONE` |
| `start-sub` | `start-sub <super_num> <sub_num> <slug> [--no-require-issue-type]` | Verify clean tree, FIFO head, and zero open blockers; verify/repair `#<super_num>` `blocked-by` `#<sub_num>`, default assignees, and enabled Issue Types on both issues; sync `epic/*`; cut and link `issue/<sub_num>-<slug>` in Development via `gh issue develop` / `createLinkedBranch` (verified non-empty); set epic and sub-issue to `In progress` |
| `open-leaf-pr` | `open-leaf-pr <super_num> <sub_num> "<conventional_title>" ["<body>"] [--draft] [--no-require-issue-type]` | Validate branch and title; verify/repair `#<super_num>` `blocked-by` `#<sub_num>`, branch Development link before push, default assignees (`super`, `sub`, `pr`), and Issue Types (`super`, `sub`); add `Super-Issue` and `Implements` refs if missing; push branch; open PR into `epic/*`; link PR in Development via `addCloseIssueReferences` and verify `closedByPullRequestsReferences(first: 100, includeClosedPrs: true)`; set `In review` (unless `--draft`); print `<pr_num>` |
| `complete-sub` | `complete-sub <super_num> <sub_num> <pr_num> [--effort High\|Medium\|Low] [--merge-method rebase\|squash] [--compute-cost] [--cost-json <path\|->] [--cost-text <str>] [--no-require-issue-type]` | Verify/repair `#<super_num>` `blocked-by` `#<sub_num>`, default assignees (`super`, `sub`, `pr`), and Issue Types (`super`, `sub`); watch checks; verify Development link before and after merge (`closedByPullRequestsReferences(first: 100, includeClosedPrs: true)`); merge (`--merge-method rebase` default, or `--merge-method squash`) with `--delete-branch`; set optional `Effort`; post opt-in compute-cost comment; set `Done` (or Projects v2 + close completed); sync `epic/*` |
| `open-final-pr` | `open-final-pr <super_num> "<conventional_title>" ["<body>"] [--draft] [--no-require-issue-type]` | Verify `next <super_num>` is `NONE`; run `sync-super-blockers <super_num>` and verify zero open blockers remain; validate title and `Super-Issue`/`Closes` refs; push `epic/*`; open PR to default branch; verify/repair assignees (`super`, `pr`) and Issue Type (`super`); link PR in Development via `addCloseIssueReferences` and verify `closedByPullRequestsReferences(first: 100, includeClosedPrs: true)`; set `In review` (unless `--draft`); print `<pr_num>` |
| `complete-epic` | `complete-epic <super_num> <pr_num> [--effort High\|Medium\|Low] [--merge-method rebase\|squash] [--compute-cost] [--cost-json <path\|->] [--cost-text <str>] [--no-require-issue-type]` | Run `sync-super-blockers <super_num>` and verify zero open blockers; verify/repair assignees (`super`, `pr`) and Issue Type (`super`); watch checks; verify Development link before and after merge (`includeClosedPrs: true`); merge (`--merge-method rebase` default, or `--merge-method squash`) with `--delete-branch`; set optional rollup `Effort`; post opt-in compute-cost comment; set `Done` (or Projects v2 + close completed); sync local default branch |
| `assign-default` | `assign-default <num>` | Assign default `CODEOWNERS` owner (falling back to authenticated `gh` user) on any issue or PR and verify non-empty assignees |
| `assign-self` | `assign-self <num>` | Add the authenticated `gh` username (`gh api user`) as assignee on any issue or PR and verify non-empty assignees |
| `infer-type` | `infer-type <super\|sub> --title "<title>" [--body "<body>" \| --body-file <path\|->]` | Deterministically infer an enabled repository Issue Type from a super-issue goal or sub-issue description (`--body-file -` reads stdin) |
| `ensure-type` | `ensure-type <issue_num> [--role super\|sub] [--type <Name\|auto>] [--no-require-issue-type]` | Verify or repair an issue's native Issue Type against enabled repository Issue Types (fails closed if zero types enabled unless `--no-require-issue-type`) |
| `set-type` | `set-type <issue_num> <TypeName> [--no-require-issue-type]` | Set a validated enabled repository Issue Type on an issue and verify non-null post-write (via `gh issue edit --type` with REST `PATCH` / GraphQL `updateIssueIssueType` fallback) |
| `set-status` | `set-status <issue_num> <Backlog\|Todo\|In progress\|In review\|Done\|Not planned\|Duplicate>` | Set native `PlanningStatus` via `setIssueStatus` (falling back to Projects v2 `Status` when available, plus `gh issue close --reason ...` for closed statuses) |
| `set-field` | `set-field <issue_num> <field_name> <value>` | Set native Issue Field (`Priority`, `Start date`, `Effort`, etc.), falling back to Projects v2 when native fields are unavailable; rejects `Target date` case-insensitively |
| `set-effort` | `set-effort <issue_num> <High\|Medium\|Low>` | Set post-completion `Effort` (falling back to `Estimate`) via native Issue Fields or Projects v2 fallback |
| `link` | `link <issue_num> <blocked-by\|blocking\|relates-to> <target_num>` | Create native dependency (via REST `POST .../dependencies/blocked_by` with integer `issue_id`) or `relates to` relationship with sibling FIFO inversion guard; rejects `security-alert`/`security_alert` |
| `link-branch` | `link-branch <issue_num> <branch_name> [base_ref] [--base <base_ref>] [--checkout]` or `link-branch <issue_num> --branch <b1> [--branch <b2> ...] [--base <base_ref>]` | Create and link one or more branches in an issue's GitHub Development setting via `gh issue develop` / GraphQL `createLinkedBranch` and verify `linkedBranches(first: 100)` (`--checkout` is single-branch only) |
| `link-dev` | `link-dev <issue_num> <pr_num> [<pr_num> ...]` | Attach one or more PRs to an issue's Development sidebar via `addCloseIssueReferences` and verify every requested PR appears in `closedByPullRequestsReferences(first: 100, includeClosedPrs: true)` |
| `record-cost` | `record-cost <issue_num> [--cost-json <path\|->] [--cost-text <str>] [--source auto\|ccusage\|otel\|json\|cmd\|text]` | Normalize opt-in AI compute-cost telemetry and idempotently create or update the `<!-- github-epic:compute-cost -->` issue comment without modifying `Effort` |

Optional environment variables recognized by `scripts/epic-ctl.sh`: `EPIC_AUTO_ENABLE_FIELDS`, `EPIC_PROJECT_NUMBER`, `EPIC_PROJECT_OWNER`, `EPIC_COMPUTE_COST`, `EPIC_COMPUTE_COST_FILE`, `EPIC_COMPUTE_COST_CMD`, `EPIC_COMPUTE_COST_SESSION`, and `EPIC_CTL_NO_SLEEP`.

Example active-execution sequence:

```bash
"${EPIC_CTL}" preflight
EPIC_NUM=$("${EPIC_CTL}" create-super "feat(auth): add token rotation" "auth-token-rotation" "Epic plan.")
SUB_NUM=$("${EPIC_CTL}" add-sub "${EPIC_NUM}" "P0" "feat(auth): rotate refresh keys" "Scoped task.")
"${EPIC_CTL}" start-sub "${EPIC_NUM}" "${SUB_NUM}" "rotate-refresh-keys"
# implement, test, and commit on issue/<SUB_NUM>-rotate-refresh-keys
PR_NUM=$("${EPIC_CTL}" open-leaf-pr "${EPIC_NUM}" "${SUB_NUM}" "feat(auth): rotate refresh keys (#${SUB_NUM})")
"${EPIC_CTL}" complete-sub "${EPIC_NUM}" "${SUB_NUM}" "${PR_NUM}" --effort Low
FINAL_PR=$("${EPIC_CTL}" open-final-pr "${EPIC_NUM}" "feat(auth): add token rotation (#${EPIC_NUM})" "" --draft)
# after human review and approval:
"${EPIC_CTL}" complete-epic "${EPIC_NUM}" "${FINAL_PR}" --effort Medium
```

### `tools/github_issue_governance.py`

Self-contained Python 3.12 stdlib CLI invoked by GitHub Actions and runnable locally using `GITHUB_TOKEN`, `GH_TOKEN`, or `gh auth token`. All 4 governance gates (`require_assignee`, `require_issue_type`, `require_super_blocked_by`, and `require_dev_link`) are ON by default on both `enforce-issues` and `validate-pr`:

```bash
# Audit governed open issues for labels, enabled Issue Types, assignees, super-issue blockers, Development links, depth=1 hierarchy, and sibling blocker inversions
python3 -B -E tools/github_issue_governance.py enforce-issues \
  --repo "<owner>/<repo>" \
  --event-name workflow_dispatch \
  --rerun-open-prs \
  --rerun-workflow pr-super-issue-fifo-gate.yml

# Validate PR branch topology, enabled Issue Types, assignees, super-issue blockers, Development PR links, and Priority-FIFO queue position
python3 -B -E tools/github_issue_governance.py validate-pr \
  --repo "<owner>/<repo>" \
  --pr <pr_number> \
  --main-branch main \
  --allow-non-epic-prs
```

Governance flags:

* `--require-assignee` / `--no-require-assignee` (`enforce-issues`, `validate-pr`): default ON (`--require-assignee` is a positive default-on alias; `--no-require-assignee` opts out of the `>= 1` valid assignee check across `assignees` and `assignedActors` on governed issues and PRs).
* `--require-issue-type` / `--no-require-issue-type` (`enforce-issues`, `validate-pr`): default ON (`--require-issue-type` is retained as a backward-compatible default-on alias; `--no-require-issue-type` opts out of the enabled native Issue Type check on governed super-issues and sub-issues, which validates against cached repo-enabled Issue Types with canonical `Task`/`Bug`/`Feature` fallback and rejects null or wrong-case values such as `task`).
* `--require-super-blocked-by` / `--no-require-super-blocked-by` (`enforce-issues`, `validate-pr`): default ON (`--require-super-blocked-by` is a positive default-on alias; `--no-require-super-blocked-by` opts out of requiring every same-repo sub-issue to appear in the super-issue's `blocked_by` list and `sub_num` in `parent.blocked_by`). `validate_final_integration_pr` still enforces zero open blockers on the super-issue unconditionally before merge even when `--no-require-super-blocked-by` is passed.
* `--require-dev-link` / `--no-require-dev-link` (`enforce-issues`, `validate-pr`): default ON (`--require-dev-link` is a positive default-on alias; `--no-require-dev-link` opts out of the GitHub Development branch/PR link check across `linkedBranches(first: 100)` and `closedByPullRequestsReferences(first: 100, includeClosedPrs: true)` with `headRefName` on active `issue/*` and `epic/*` branches and all governed PRs).
* `--require-sub-issues` / `--no-require-sub-issues` (`enforce-issues`): require or allow open super-issues with zero sub-issues during `enforce-issues` audits (defaults to `event_name != "issues"`, so it is ON automatically on `schedule` and `workflow_dispatch` while preserving `issues` event actions during Phase 1 unless `--require-sub-issues` is explicitly passed; always enforced unconditionally on `validate-pr`).
* `--rerun-workflow <filter>` (`enforce-issues`): restrict `--rerun-open-prs` reruns to completed `pull_request` workflow runs matching the given workflow filename or name instead of rerunning unrelated workflows.
* `--allow-non-epic-prs` (`validate-pr`): pass PRs whose head branch does not start with `epic/` or `issue/` and whose base branch does not start with `epic/` (such as Dependabot or routine maintenance PRs) with an informational log while keeping strict validation on all `epic/*` and `issue/*` PRs. Enabled by default in `pr-super-issue-fifo-gate.yml`, and opt-in when invoking `validate-pr` directly on the CLI.

### Running tests and lint checks

```bash
python3 -B -E -m unittest discover -s tests -v
bash -n scripts/epic-ctl.sh && shellcheck scripts/epic-ctl.sh
bash tests/test_epic_ctl.sh
```

## Execution lifecycle

### Plan-only mode

When creating a GitHub epic and sub-issues without implementing code, choose `Backlog` or `Todo` and pass `--status Backlog` or `--status Todo` to `create-super` and each `add-sub` call (`epic-ctl.sh` applies `setIssueStatus` after default assignee enforcement so `Backlog` is preserved). Inferred Issue Types, non-empty assignees, `epic/*` Development linking, and super-issue `blocked-by` sub-issue dependencies all apply in plan-only mode. Stop after Phase 2.

### Active execution (Phases 0-4)

* Phase 0 (Preflight and label bootstrap): verify clean working tree and `gh auth status`, sync default branch, resolve default assignee (`CODEOWNERS` or authenticated `gh` user), bootstrap the 9 canonical labels (`super-issue`, `epic-esque`, `wow`, `sub-issue`, `issue`, `work`, `P0`, `P1`, `P2`), optionally create missing native owner Issue Fields (`--ensure-fields` or `EPIC_AUTO_ENABLE_FIELDS=1`), and discover enabled repository Issue Types and capabilities with `epic-ctl.sh preflight`.
* Phase 1 (Audit, super-issue, and fork): audit the codebase and run `create-super` to open `#<EPIC_NUM>` (`Todo`, default `CODEOWNERS` owner or authenticated `gh` user, `--type auto` inferred from the super-issue's general goal and verified post-write, `High`, `Start date`) and create/link `epic/<EPIC_NUM>-<slug>` in Development.
* Phase 2 (Flat priority-ranked sub-issues): run `add-sub` sequentially in exact intended `[P0..Pn, created_at]` order (`Todo`, default `CODEOWNERS` owner or authenticated `gh` user verified on both issues, `--type auto` inferred from each sub-issue's description and verified on both issues, mapped `Priority`, `Start date`, native `parent` link, and immediate `#<EPIC_NUM>` `blocked-by` `#<SUB_NUM>` link) and update the parent super-issue checklist. Keep epics within GitHub's 50-blocker limit per super-issue.
* Phase 3 (Priority-FIFO execution loop): loop on `next "${EPIC_NUM}"` until `NONE`. For each head-of-queue `#<SUB_NUM>`, run `start-sub` (verify/repair super blocker, assignees, and Issue Types + `In progress` + `gh issue develop` / `createLinkedBranch` Development branch link), implement and verify locally, run `open-leaf-pr` (verify/repair super blocker, branch link, assignees on `super`/`sub`/`pr`, and Issue Types + `addCloseIssueReferences` PR Development link verified with `includeClosedPrs: true` + `In review`), and run `complete-sub` (verify/repair super blocker, assignees, Issue Types, and Development link before and after merge with `includeClosedPrs: true`, watch checks, merge with `--merge-method rebase` default or `--merge-method squash` and `--delete-branch`, set optional post-completion `Effort`, post opt-in compute-cost comment when `EPIC_COMPUTE_COST` or `--compute-cost` is enabled, transition to `Done`).
* Phase 4 (Final integration PR, human gate): verify `epic/<EPIC_NUM>-<slug>` is up to date with the default branch and passes end-to-end tests, then run `open-final-pr ... --draft` (runs `sync-super-blockers` and verifies zero open blockers, verifies/repairs assignees and Issue Type, adds `Closes #<EPIC_NUM>`, links PR via `addCloseIssueReferences`, sets `In review` when ready). Leave final merge to the human reviewer, then finish with `complete-epic` (runs `sync-super-blockers` and verifies zero open blockers, verifies/repairs assignees and Issue Type, verifies Development link before and after merge with `includeClosedPrs: true`, merges with `--merge-method rebase` default or `--merge-method squash` and `--delete-branch`, optional rollup `Effort`, opt-in compute-cost comment, transitions to `Done`, syncs default branch).

### Mid-epic default-branch hotfix recovery

If the default branch advances mid-epic, `epic/<EPIC_NUM>-<slug>` falls behind and `validate-pr` blocks merges until rebased:

```bash
DEFAULT_BRANCH="$(gh repo view --json defaultBranchRef -q '.defaultBranchRef.name')"
git checkout "epic/${EPIC_NUM}-<kebab-slug>"
git fetch origin
git rebase "origin/${DEFAULT_BRANCH}"
git push --force-with-lease origin "epic/${EPIC_NUM}-<kebab-slug>"
```

Rebase any active `issue/<SUB_NUM>-<sub-slug>` branch onto the updated `epic/<EPIC_NUM>-<kebab-slug>` branch and push with `--force-with-lease`.

## CI governance gates and diagnostics

### Issue and sub-issue hierarchy guard (`issue-hierarchy-guard.yml`)

Runs on `issues` lifecycle events (including `typed`, `untyped`, `assigned`, and `unassigned`), a 6-hour schedule (`0 */6 * * *`) to conserve Actions minutes while catching drift, and `workflow_dispatch`. Uses least-privilege `issues: read` alongside `contents: read`, `pull-requests: read`, and `actions: write`:

* Enforces all 4 default-on gates on governed issues: canonical label sets (including `P0..Pn` matching `^P(0|[1-9][0-9]*)$`, rejecting leading zeros and mixed markers), non-null enabled Issue Types (`--no-require-issue-type` opt-out), `>= 1` valid assignee recognizing both `assignees` and `assignedActors` (`--no-require-assignee` opt-out), super-issue `blocked-by` every same-repo sub-issue (`--no-require-super-blocked-by` opt-out), and GitHub Development linkage for every active `issue/<sub_num>-*` branch on open sub-issues and `epic/<super_num>-*` branch on open super-issues (`--no-require-dev-link` opt-out).
* Defaults `require_sub_issues` to `event_name != "issues"`, preserving `issues` event actions during Phase 1 before `add-sub` attaches children (unless `--require-sub-issues` is passed), while rejecting 0-sub-issue super-issues on `schedule` and `workflow_dispatch` (unless `--no-require-sub-issues` is passed).
* Fails if a super-issue has a parent or if a sub-issue owns child sub-issues (`depth > 1`).
* Detects intra-epic sibling FIFO priority-inversion deadlocks when an open sub-issue is `blocked by` an open sibling that sorts later in `(int(P<n>), created_at, number)` order.
* Caches per-run lookups so each issue is audited once, and retries native parent and `blocked_by` lookups for the triggering issue on `issues` events.
* With `--rerun-open-prs --rerun-workflow pr-super-issue-fifo-gate.yml`, reruns only completed `pr-super-issue-fifo-gate.yml` workflow runs on open PRs when issue state or labels change.

### PR super-issue and Priority-FIFO gate (`pr-super-issue-fifo-gate.yml`)

Runs on `pull_request` events (including `assigned` and `unassigned`) and `workflow_dispatch`:

* Resolves the repository default branch from `github.event.repository.default_branch` (falling back to `main`) and uses shallow `fetch-depth: 1` plus a single-ref fetch of the default branch.
* Canonical validator protection and rolling-upgrade safety: loads `origin/<default_branch>:tools/github_issue_governance.py` whenever present so PR branches cannot weaken their own gate checks, then probes `validate-pr --help` before appending optional flags so upgrade PRs running against an older default branch never crash `argparse`.
* Default strict gates: all 4 governance gates (`require_assignee`, `require_issue_type`, `require_super_blocked_by`, `require_dev_link`) are ON by default, alongside `--allow-non-epic-prs` (passing Dependabot or routine maintenance PRs whose head branch does not start with `epic/` or `issue/` and whose base branch does not start with `epic/` while keeping strict validation on all `epic/*` and `issue/*` PRs).
* Leaf PRs (`issue/*` -> `epic/*`): require `>= 1` valid assignee (`--no-require-assignee` opt-out), non-null enabled Issue Types on both `#<super_num>` and `#<sub_num>` (`--no-require-issue-type` opt-out), `#<super_num>` `blocked-by` every same-repo sub-issue including `#<sub_num>` (`--no-require-super-blocked-by` opt-out), the PR number itself explicitly linked in `#<sub_num>`'s `closedByPullRequestsReferences(first: 100, includeClosedPrs: true)` plus all active `issue/<sub_num>-*` branches linked (`--no-require-dev-link` opt-out), `Super-Issue: #<super_num>`, `Implements #<sub_num>`, Conventional Commit title ending in `(#<sub_num>)`, zero open `blocked by` dependencies on `#<sub_num>`, branch ahead of and not behind `epic/*`, `epic/*` not behind the default branch, and `#<sub_num>` at index `0` of `(int(P<n>), created_at, number)` (`P0..Pn`, FIFO).
* Final integration PRs (`epic/*` -> `<default_branch>`): require `>= 1` valid assignee, non-null enabled Issue Type on `#<super_num>`, `#<super_num>` `blocked-by` all same-repo sub-issues (`--no-require-super-blocked-by` opt-out) plus zero open blockers remaining on `#<super_num>` unconditionally, the PR number itself explicitly linked in `#<super_num>`'s `closedByPullRequestsReferences(first: 100, includeClosedPrs: true)` and any extra active `epic/<super_num>-*` branches linked (`--no-require-dev-link` opt-out), `Super-Issue: #<super_num>`, `Closes #<super_num>`, Conventional Commit title ending in `(#<super_num>)`, `ahead_by >= 1` and `behind_by == 0` relative to the default branch, at least one sub-issue under `#<super_num>`, and zero open sub-issues. Passes for both draft and ready-for-review PRs.
* Unit test and script check job (`unit-tests`): runs `python3 -B -E -m unittest discover -s tests -v`, `bash -n` and optional `shellcheck` on `scripts/epic-ctl.sh`, and `bash tests/test_epic_ctl.sh`.

### Reference templates

Copy [references/issue-hierarchy-guard.yml](references/issue-hierarchy-guard.yml) and [references/pr-super-issue-fifo-gate.yml](references/pr-super-issue-fifo-gate.yml) into `.github/workflows/` of any target repository adopting `github-epic`. Both files are maintained byte-identical to `.github/workflows/`.

## GitHub API notes and troubleshooting

* 50-blocker dependency limit: GitHub allows up to 100 direct sub-issues per parent but caps `blocked_by` (and `blocking`) dependencies at 50 per issue. If `sync-super-blockers` or `add-sub` reports the 50-blocker limit, split the initiative across multiple super-issues.
* 10-link Development panel cap: GitHub allows up to 10 linked branches/manually linked PRs per issue (and 10 linked issues per PR). Opening a PR from a linked branch auto-promotes the branch entry into the PR entry.
* Closing keywords on non-default base branches: GitHub ignores `Closes #N` / `Fixes #N` on PRs targeting `epic/*`. Always link leaf PRs with `open-leaf-pr` or `link-dev <issue_num> <pr_num> [<pr_num> ...]` (`addCloseIssueReferences`), and query `closedByPullRequestsReferences(first: 100, includeClosedPrs: true)` when inspecting merged PRs (GitHub defaults `includeClosedPrs` to `false`).
* Existing remote branch cannot be retroactively linked: `createLinkedBranch` and `gh issue develop` only create new remote refs and return `linkedBranch: null` if the branch already exists on remote. Once a PR exists for that branch, link the PR directly via `epic-ctl.sh link-dev <issue_num> <pr_num>`. If no PR exists yet, recreate the branch ref via `link-branch` before pushing commits.
* Zero enabled Issue Types: native Issue Types are GA on both organization and personal repositories, so an empty list means the owner disabled all Issue Types. Enable types under GitHub `Settings -> Planning -> Issue types` (or pass `--no-require-issue-type` explicitly to opt out).
* Silent drops on `type` or assignees: GitHub's REST API silently drops `type` or `assignees` if the caller lacks push/write access (`issues: write`, `pull-requests: write`) or if a target login is not assignable in the repository. Verify permissions and `CODEOWNERS` logins; when running under `GITHUB_TOKEN` (where `gh api user` returns `403`), configure a valid assignable default owner in `CODEOWNERS`.
