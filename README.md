# GitHub Epic (`github-epic`)

Deterministic, revertable Git and GitHub CLI (`gh`) state machine for decomposing engineering objectives into a flat GitHub Super-Issue hierarchy with native metadata and status lifecycle transitions, auto-assignment, strict `P0..Pn` + FIFO pull request execution, and CI governance gates.

Invoked via `/github-epic` or `@github-epic` (see [SKILL.md](SKILL.md)).

## Repository layout

| Path | Purpose |
| --- | --- |
| [.gitignore](.gitignore) | Ignores Python bytecode (`__pycache__/`, `*.py[cod]`), tool caches, and editor swap files so local test runs keep the Git working tree clean |
| [SKILL.md](SKILL.md) | Skill definition, governance invariants, plan-only mode, Effort rubric, opt-in compute-cost reporting, and Phases 0-4 execution protocol |
| [scripts/epic-ctl.sh](scripts/epic-ctl.sh) | Pure Bash + `gh` CLI helper for preflight, labels, native Issue Fields bootstrap, Projects v2 fallback, super/sub-issues, metadata/relationships/statuses, Development linking, opt-in compute-cost comments, PR lifecycle, and FIFO queue lookup |
| [tools/github_issue_governance.py](tools/github_issue_governance.py) | Standalone Python 3.12 stdlib governance validator (`enforce-issues`, `validate-pr`) |
| [tests/test_github_issue_governance.py](tests/test_github_issue_governance.py) | Stdlib `unittest` suite validating hierarchy, anti-nesting, assignees, blockers, issue types, topology, and Priority-FIFO rules |
| [tests/test_epic_ctl.sh](tests/test_epic_ctl.sh) | Offline Bash test harness with a fake `gh` shim covering `epic-ctl.sh` subcommands, guards, pagination, Projects v2 fallback, and compute-cost hooks |
| [.github/workflows/issue-hierarchy-guard.yml](.github/workflows/issue-hierarchy-guard.yml) | CI workflow enforcing issue labels, Issue Types (`--require-issue-type`), assignees, anti-nesting, sibling dependency ordering, and targeted PR gate reruns |
| [.github/workflows/pr-super-issue-fifo-gate.yml](.github/workflows/pr-super-issue-fifo-gate.yml) | CI workflow enforcing PR branch topology, Issue Types (`--require-issue-type`), non-epic PR passthrough (`--allow-non-epic-prs`), assignees, blockers, Priority-FIFO ordering, unit tests, and shell checks |
| [references/](references/) | Reference workflow templates kept identical to `.github/workflows/` (`issue-hierarchy-guard.yml`, `pr-super-issue-fifo-gate.yml`) |

## Prerequisites

* `git` with a clean working tree (`git status --porcelain` empty)
* GitHub CLI `gh` (>= 2.x), authenticated via `gh auth status`
* `python3` 3.12+ (standard library only; zero third-party packages)
* Optional: `shellcheck` for local linting of shell scripts

Standalone `jq` is not required; `scripts/epic-ctl.sh` uses `gh`'s built-in `--jq` evaluator and optionally uses `python3` (standard library only) to normalize JSON telemetry in `record-cost` (falling back to plain text when `python3` is absent).

Optional GitHub token scopes for extra features:

* `admin:org` (Organization) or `user` (personal account) when creating missing owner-level native Issue Fields via `bootstrap-fields` or `preflight --ensure-fields` (`gh auth refresh -s admin:org` or `gh auth refresh -s user`).
* `project` (read and write) when using the automatic Projects v2 fallback (`gh auth refresh -s project`; `read:project` alone is read-only).

## Mandatory governance invariants

1. Auto-assign every assignable GitHub resource to `@me`. Super-issues, sub-issues, leaf PRs, final PRs, and draft PRs are assigned to the currently authenticated GitHub user (`--assignee @me` or `epic-ctl.sh assign-self <num>`). Milestones, Labels, Branches, Tags, Releases, Comments, Projects v2 boards, and Issue relationship links do not accept assignees (`Assignable` in GitHub's GraphQL schema covers only `Issue` and `PullRequest`). Pull request reviewers are separate from assignees, and GitHub forbids self-review on your own PRs. CI enforces at least one assignee on governed issues and PRs by default (bypassable with `--no-require-assignee`).
2. Super-issue labels and ownership: every root epic issue carries `super-issue`, `epic-esque`, and `wow`, and owns at least one native sub-issue before any PR is validated.
3. Sub-issue labels and authoritative `P0..Pn` priority: every sub-issue under a super-issue carries `sub-issue`, `issue`, `work`, and exactly one integer priority label (`P0`, `P1`, `P2`, ..., `P<n>`, matching `^P(0|[1-9][0-9]*)$` where `P0` is highest priority; leading zeros such as `P00` and `P01` are rejected). `P0..Pn` labels remain mandatory and authoritative for deterministic FIFO ordering and CI gating; the native `Priority` Issue Field complements them and never replaces them.
4. Zero nested sub-issues: decomposition is strictly flat (`depth = 1`). Never create a sub-issue under another sub-issue, and never attach a parent to a super-issue.
5. Fork-of-main topology: never open leaf sub-issue PRs directly against the default branch. Fork `epic/<super_num>-<kebab-slug>` from the default branch, cut each `issue/<sub_num>-<sub-slug>` branch from the advancing tip of `epic/<super_num>-<kebab-slug>`, and merge leaf PRs into `epic/<super_num>-<kebab-slug>` (`--merge-method rebase` default, or `--merge-method squash`).
6. Strict `P0..Pn` + FIFO order and dependency consistency: process open sub-issues in ascending `(int(P<n>), created_at, number)` order (`P0` highest). Native `blocked by` / `blocking` dependencies must never invert sibling FIFO order within a super-issue, and leaf PRs cannot merge while any `blocked by` issue remains open.
7. Forbidden metadata and links: never set `Target date` on any issue (`epic-ctl.sh set-field` rejects `Target date` case-insensitively on both native Issue Fields and the Projects v2 fallback), and never create or link `security alert` relationships (`epic-ctl.sh link` rejects `security-alert` and `security_alert`).

### Canonical labels

| Role | Required labels | Forbidden labels |
| --- | --- | --- |
| Super-Issue (`depth = 0`) | `super-issue`, `epic-esque`, `wow` | `sub-issue`, `issue`, `work`, `P<n>` |
| Sub-Issue (`depth = 1`) | `sub-issue`, `issue`, `work`, and exactly one `P0..Pn` (`^P(0|[1-9][0-9]*)$`) | `super-issue`, `epic-esque`, `wow` |

`epic-ctl.sh preflight` bootstraps 9 canonical labels: the 6 hierarchy markers (`super-issue`, `epic-esque`, `wow`, `sub-issue`, `issue`, `work`) plus 3 priority tiers (`P0` `#B60205` highest, `P1` `#D93F0B` high, `P2` `#FBCA04` standard). Higher-numbered tiers (`P3+`) are created on demand by `add-sub` with color `#1D76DB` without clobbering `P0`-`P2`. Leading-zero labels such as `P00` and `P01` are rejected.

## Native GitHub metadata, relationships, and statuses

### Issue Types vs Issue Statuses

GitHub separates issue classification from issue lifecycle status:

* Issue Types (`Task`, `Bug`, `Feature`) are GA classification metadata on both org and personal repositories. `epic-ctl.sh` defaults to `Feature` for super-issues, `Task` for sub-issues, and `Bug` for defect fixes, and degrades cleanly with a warning if Issue Types are disabled or use a custom taxonomy lacking that name. Both shipped CI workflows (`issue-hierarchy-guard.yml` and `pr-super-issue-fifo-gate.yml`) enable `--require-issue-type` by default.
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
* `blocked by` and `blocking`: native Issue Dependencies API (`--blocked-by`, `--blocking`, `link <N> blocked-by|blocking <M>`). Enforced against sibling FIFO priority inversions by both `epic-ctl.sh` and `tools/github_issue_governance.py`; open blockers prevent starting or merging leaf PRs.
* `relates to`: native GraphQL `addRelatesTo` API (`--relates-to`, `link <N> relates-to <M>`).
* `security alert`: forbidden and blocked by `epic-ctl.sh link`.
* Development sidebar linking: GitHub ignores `Closes #M` and `Fixes #M` keywords on PRs targeting non-default branches (`epic/<N>-<slug>`). To keep the Development sidebar accurate and close sub-issues deterministically, `start-sub` links `issue/<M>-<slug>` via `gh issue develop`, `open-leaf-pr` links the open PR via GraphQL `addCloseIssueReferences` immediately after PR creation, and `complete-sub` verifies the Development link with `closedByPullRequestsReferences(includeClosedPrs: true)` before setting `Done` (which closes `#M` as `COMPLETED`, or falls back to `gh issue close --reason completed`). `open-final-pr` and `complete-epic` apply the same linking and verification for the super-issue.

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
| `preflight` | `preflight [--ensure-fields]` | Verify clean tree and `gh` auth, log `@me`, pull default branch, bootstrap 9 canonical labels (including `P0`-`P2`), optionally create missing native owner Issue Fields (`--ensure-fields` or `EPIC_AUTO_ENABLE_FIELDS=1`), and probe repo capabilities |
| `bootstrap-fields` | `bootstrap-fields [--best-effort]` | Create missing native owner Issue Fields (`Priority`, `Effort`, `Start date`; never `Target date`) via `createIssueField`; prints scope guidance and exits non-zero on auth failure unless `--best-effort` is passed |
| `create-super` | `create-super "<title>" "<slug>" ["<body>"] [--type Feature\|Task\|Bug] [--priority-field Urgent\|High\|Medium\|Low] [--status Todo\|Backlog] [--blocked-by <csv>] [--blocking <csv>] [--relates-to <csv>]` | Create root super-issue (`@me`, `Feature`, `High`, `Start date`, status after assignment), push `epic/<num>-<slug>`, print `<num>` |
| `add-sub` | `add-sub <super_num> <P0..Pn> "<title>" ["<body>"] [--type Task\|Bug\|Feature] [--priority-field Urgent\|High\|Medium\|Low] [--status Todo\|Backlog] [--blocked-by <csv>] [--blocking <csv>] [--relates-to <csv>]` | Create flat `depth=1` sub-issue (`@me`, `Task`, `P0..Pn` label with on-demand `P3+` creation + mapped `Priority`, `Start date`, sibling FIFO blocker guard, status after assignment, 1s FIFO spacing), print `<sub_num>` |
| `next` | `next <super_num>` | Paginate all sub-issues across pages and globally sort open children by `(int(P<n>), created_at, number)`, warn on stderr if head has open blockers, print `<sub_num>` or `NONE` |
| `start-sub` | `start-sub <super_num> <sub_num> <slug>` | Verify clean tree, FIFO head, and zero open blockers; sync `epic/*`; cut and link `issue/<sub_num>-<slug>` via `gh issue develop`; assign `@me`; set epic and sub-issue to `In progress` |
| `open-leaf-pr` | `open-leaf-pr <super_num> <sub_num> "<conventional_title>" ["<body>"] [--draft]` | Validate branch and title, add `Super-Issue` and `Implements` refs if missing, push branch, open PR into `epic/*` with `--assignee @me`, link Development sidebar via `addCloseIssueReferences`, set `In review` (unless `--draft`), print `<pr_num>` |
| `complete-sub` | `complete-sub <super_num> <sub_num> <pr_num> [--effort High\|Medium\|Low] [--merge-method rebase\|squash] [--compute-cost] [--cost-json <path\|->] [--cost-text <str>]` | Confirm `@me` on PR, watch checks, verify Development link before and after merge (`includeClosedPrs: true`), merge (`--merge-method rebase` default, or `--merge-method squash`) with `--delete-branch`, set optional `Effort`, post opt-in compute-cost comment, set `Done` (or Projects v2 + close completed), sync `epic/*` |
| `open-final-pr` | `open-final-pr <super_num> "<conventional_title>" ["<body>"] [--draft]` | Verify `next <super_num>` is `NONE`, validate title and `Super-Issue`/`Closes` refs, push `epic/*`, open PR to default branch with `--assignee @me`, link Development sidebar, set `In review` (unless `--draft`), print `<pr_num>` |
| `complete-epic` | `complete-epic <super_num> <pr_num> [--effort High\|Medium\|Low] [--merge-method rebase\|squash] [--compute-cost] [--cost-json <path\|->] [--cost-text <str>]` | Confirm `@me` on PR, watch checks, verify Development link before and after merge, merge (`--merge-method rebase` default, or `--merge-method squash`) with `--delete-branch`, set optional rollup `Effort`, post opt-in compute-cost comment, set `Done` (or Projects v2 + close completed), sync local default branch |
| `assign-self` | `assign-self <num>` | Add authenticated `@me` login as assignee on any issue or PR |
| `set-type` | `set-type <issue_num> <Task\|Bug\|Feature>` | Set native Issue Type with graceful fallback when unsupported |
| `set-status` | `set-status <issue_num> <Backlog\|Todo\|In progress\|In review\|Done\|Not planned\|Duplicate>` | Set native `PlanningStatus` via `setIssueStatus` (falling back to Projects v2 `Status` when available, plus `gh issue close --reason ...` for closed statuses) |
| `set-field` | `set-field <issue_num> <field_name> <value>` | Set native Issue Field (`Priority`, `Start date`, `Effort`, etc.), falling back to Projects v2 when native fields are unavailable; rejects `Target date` case-insensitively |
| `set-effort` | `set-effort <issue_num> <High\|Medium\|Low>` | Set post-completion `Effort` (falling back to `Estimate`) via native Issue Fields or Projects v2 fallback |
| `link` | `link <issue_num> <blocked-by\|blocking\|relates-to> <target_num>` | Create native dependency or `relates to` relationship with sibling FIFO inversion guard; rejects `security-alert`/`security_alert` |
| `link-dev` | `link-dev <issue_num> <pr_num>` | Attach PR to issue Development sidebar via `addCloseIssueReferences` and verify via `closedByPullRequestsReferences(includeClosedPrs: true)` |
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

Self-contained Python 3.12 stdlib CLI invoked by GitHub Actions and runnable locally using `GITHUB_TOKEN`, `GH_TOKEN`, or `gh auth token`:

```bash
# Audit governed open issues for labels, Issue Types, assignees, depth=1 hierarchy, and sibling blocker inversions
python3 -B -E tools/github_issue_governance.py enforce-issues \
  --repo "<owner>/<repo>" \
  --event-name workflow_dispatch \
  --rerun-open-prs \
  --rerun-workflow pr-super-issue-fifo-gate.yml \
  --require-issue-type

# Validate PR branch topology, Issue Types, assignees, blockers, issue links, and Priority-FIFO queue position
python3 -B -E tools/github_issue_governance.py validate-pr \
  --repo "<owner>/<repo>" \
  --pr <pr_number> \
  --main-branch main \
  --require-issue-type \
  --allow-non-epic-prs
```

Optional governance flags:

* `--rerun-workflow <filter>` (`enforce-issues`): restrict `--rerun-open-prs` reruns to completed `pull_request` workflow runs matching the given workflow filename or name instead of rerunning unrelated workflows.
* `--no-require-assignee` (`enforce-issues`, `validate-pr`): opt out of the default `>= 1` assignee check on governed issues and PRs.
* `--require-issue-type` (`enforce-issues`, `validate-pr`): require governed super-issues and sub-issues to carry a canonical Issue Type (`Task`, `Bug`, or `Feature`). Enabled by default in both shipped CI workflows (`issue-hierarchy-guard.yml` and `pr-super-issue-fifo-gate.yml`), and opt-in when invoking `tools/github_issue_governance.py` directly on the CLI.
* `--allow-non-epic-prs` (`validate-pr`): pass PRs whose head branch does not start with `epic/` or `issue/` and whose base branch does not start with `epic/` (such as Dependabot or routine maintenance PRs) with an informational log while keeping strict validation on all `epic/*` and `issue/*` PRs. Enabled by default in `pr-super-issue-fifo-gate.yml`, and opt-in when invoking `validate-pr` directly on the CLI.

### Running tests and lint checks

```bash
python3 -B -E -m unittest discover -s tests -v
bash -n scripts/epic-ctl.sh && shellcheck scripts/epic-ctl.sh
bash tests/test_epic_ctl.sh
```

## Execution lifecycle

### Plan-only mode

When creating a GitHub epic and sub-issues without implementing code, choose `Backlog` or `Todo` and pass `--status Backlog` or `--status Todo` to `create-super` and each `add-sub` call (`epic-ctl.sh` applies `setIssueStatus` after `--assignee @me` so `Backlog` is preserved). Stop after Phase 2.

### Active execution (Phases 0-4)

* Phase 0 (Preflight and label bootstrap): verify clean working tree and `gh auth status`, sync default branch, bootstrap the 9 canonical labels (`super-issue`, `epic-esque`, `wow`, `sub-issue`, `issue`, `work`, `P0`, `P1`, `P2`), optionally create missing native owner Issue Fields (`--ensure-fields` or `EPIC_AUTO_ENABLE_FIELDS=1`), and probe repo capabilities with `epic-ctl.sh preflight`.
* Phase 1 (Audit, super-issue, and fork): audit the codebase and run `create-super` to open `#<EPIC_NUM>` (`Todo`, `@me`, `Feature`, `High`, `Start date`) and push `epic/<EPIC_NUM>-<slug>`.
* Phase 2 (Flat priority-ranked sub-issues): run `add-sub` sequentially in exact intended `[P0..Pn, created_at]` order (`Todo`, `@me`, `Task`, mapped `Priority`, `Start date`, native `parent` link) and update the parent super-issue checklist.
* Phase 3 (Priority-FIFO execution loop): loop on `next "${EPIC_NUM}"` until `NONE`. For each head-of-queue `#<SUB_NUM>`, run `start-sub` (`In progress` + `gh issue develop`), implement and verify locally, run `open-leaf-pr` (`--assignee @me` + `addCloseIssueReferences` Development link + `In review`), and run `complete-sub` (watch checks, confirm Development link before and after merge, merge with `--merge-method rebase` default or `--merge-method squash` and `--delete-branch`, set optional post-completion `Effort`, post opt-in compute-cost comment when `EPIC_COMPUTE_COST` or `--compute-cost` is enabled, transition to `Done`).
* Phase 4 (Final integration PR, human gate): verify `epic/<EPIC_NUM>-<slug>` is up to date with the default branch and passes end-to-end tests, then run `open-final-pr ... --draft` (`--assignee @me`, `Closes #<EPIC_NUM>`, Development link, `In review` when ready). Leave final merge to the human reviewer, then finish with `complete-epic` (verify Development link, merge with `--merge-method rebase` default or `--merge-method squash` and `--delete-branch`, optional rollup `Effort`, opt-in compute-cost comment, transition to `Done`, sync default branch).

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

* Validates super-issue and sub-issue label sets (including `P0..Pn` matching `^P(0|[1-9][0-9]*)$`, rejecting leading zeros such as `P00` and `P01`), rejects mixed markers, enforces canonical Issue Types (`Task`, `Bug`, or `Feature`) via `--require-issue-type` by default, and requires `>= 1` assignee on governed issues (unless `--no-require-assignee` is passed).
* Fails if a super-issue has a parent or if a sub-issue owns child sub-issues (`depth > 1`).
* Detects intra-epic sibling FIFO priority-inversion deadlocks when an open sub-issue is `blocked by` an open sibling that sorts later in `(int(P<n>), created_at, number)` order.
* Caches per-run lookups so each issue is audited once, and retries native parent linking only for the triggering issue on `issues` events.
* With `--rerun-open-prs --rerun-workflow pr-super-issue-fifo-gate.yml`, reruns only completed `pr-super-issue-fifo-gate.yml` workflow runs on open PRs when issue state or labels change.

### PR super-issue and Priority-FIFO gate (`pr-super-issue-fifo-gate.yml`)

Runs on `pull_request` events (including `assigned` and `unassigned`) and `workflow_dispatch`:

* Resolves the repository default branch from `github.event.repository.default_branch` (falling back to `main`) and uses shallow `fetch-depth: 1` plus a single-ref fetch of the default branch.
* Canonical validator protection and rolling-upgrade safety: loads `origin/<default_branch>:tools/github_issue_governance.py` whenever present so PR branches cannot weaken their own gate checks, then probes `validate-pr --help` before appending `--require-issue-type` and `--allow-non-epic-prs` so upgrade PRs running against an older default branch never crash `argparse`.
* Default strict flags: enables `--require-issue-type` (requiring `Task`, `Bug`, or `Feature` on governed super-issues and sub-issues) and `--allow-non-epic-prs` (passing Dependabot or routine maintenance PRs whose head branch does not start with `epic/` or `issue/` and whose base branch does not start with `epic/` while keeping strict validation on all `epic/*` and `issue/*` PRs).
* Leaf PRs (`issue/*` -> `epic/*`): require `>= 1` assignee (unless `--no-require-assignee`), `Super-Issue: #<super_num>`, `Implements #<sub_num>`, Conventional Commit title ending in `(#<sub_num>)`, zero open `blocked by` dependencies on `#<sub_num>`, branch ahead of and not behind `epic/*`, `epic/*` not behind the default branch, and `#<sub_num>` at index `0` of `(int(P<n>), created_at, number)` (`P0..Pn`, FIFO).
* Final integration PRs (`epic/*` -> `<default_branch>`): require `>= 1` assignee, `Super-Issue: #<super_num>`, `Closes #<super_num>`, Conventional Commit title ending in `(#<super_num>)`, `ahead_by >= 1` and `behind_by == 0` relative to the default branch, at least one sub-issue under `#<super_num>`, and zero open sub-issues. Passes for both draft and ready-for-review PRs.
* Unit test and script check job (`unit-tests`): runs `python3 -B -E -m unittest discover -s tests -v`, `bash -n` and optional `shellcheck` on `scripts/epic-ctl.sh`, and `bash tests/test_epic_ctl.sh`.

### Reference templates

Copy [references/issue-hierarchy-guard.yml](references/issue-hierarchy-guard.yml) and [references/pr-super-issue-fifo-gate.yml](references/pr-super-issue-fifo-gate.yml) into `.github/workflows/` of any target repository adopting `github-epic`. Both files are maintained byte-identical to `.github/workflows/`.
