# GitHub Epic (`github-epic`)

Deterministic, revertable Git and GitHub CLI (`gh`) state machine for decomposing engineering objectives into a flat GitHub Super-Issue hierarchy with strict `P1..Pn` + FIFO pull request execution and CI governance gates.

Invoked via `/github-epic` or `@github-epic` (see [SKILL.md](SKILL.md)).

## Repository Layout

| Path | Purpose |
| --- | --- |
| [SKILL.md](SKILL.md) | Skill definition and Phases 0–4 execution protocol |
| [scripts/epic-ctl.sh](scripts/epic-ctl.sh) | Deterministic CLI helper for preflight, label setup, super/sub-issue creation, and FIFO queue lookup |
| [tools/github_issue_governance.py](tools/github_issue_governance.py) | Standalone Python 3.12 stdlib governance validator (`enforce-issues`, `validate-pr`) |
| [tests/test_github_issue_governance.py](tests/test_github_issue_governance.py) | Stdlib `unittest` suite validating hierarchy, anti-nesting, topology, and Priority-FIFO rules |
| [.github/workflows/issue-hierarchy-guard.yml](.github/workflows/issue-hierarchy-guard.yml) | CI workflow enforcing issue labels, anti-nesting, and open PR re-evaluation |
| [.github/workflows/pr-super-issue-fifo-gate.yml](.github/workflows/pr-super-issue-fifo-gate.yml) | CI workflow enforcing PR branch topology, Priority-FIFO ordering, and unit tests |
| [references/](references/) | Reference workflow templates (`issue-hierarchy-guard.yml`, `pr-super-issue-gate.yml`) |

## Mandatory Governance Invariants

1. **Super-Issue Labels & Ownership:** Every root epic issue must carry `super-issue`, `epic-esque`, and `wow`, and must own at least one native sub-issue before any pull request is validated.
2. **Sub-Issue Labels & Priority:** Every sub-issue under a `super-issue` must carry `sub-issue`, `issue`, `work`, and **exactly one** integer priority label (`P1`, `P2`, `P3`, ..., `P<n>`).
3. **Zero Nested Sub-Issues:** Decomposition is strictly flat (`depth = 1`). Never create a sub-issue under another `sub-issue`, and never attach a parent to a `super-issue`.
4. **Fork-of-Main Topology:** Never open leaf sub-issue PRs directly against `main`. Fork `epic/<super_num>-<kebab-slug>` from `main`, cut each `issue/<sub_num>-<sub-slug>` branch from the advancing tip of `epic/<super_num>-<kebab-slug>`, and squash-merge leaf PRs into `epic/<super_num>-<kebab-slug>`.
5. **Strict `P1..Pn` + FIFO Order:** Process open sub-issues in ascending integer priority order (`P1`, then `P2`, ..., `P<n>`), breaking ties within the same priority tier by `created_at` ascending (First-In, First-Out, then issue `number` ascending).

### Canonical Labels

| Role | Required Labels | Forbidden Labels |
| --- | --- | --- |
| Super-Issue (`depth = 0`) | `super-issue`, `epic-esque`, `wow` | `sub-issue`, `issue`, `work`, `P<n>` |
| Sub-Issue (`depth = 1`) | `sub-issue`, `issue`, `work`, and exactly one `P<n>` | `super-issue`, `epic-esque`, `wow` |

## Branch & Pull Request Topology

```mermaid
flowchart LR
    M["main (default branch)"] -->|"1. create-super forks epic branch"| E["epic/N-slug"]
    E -->|"2. branch from current tip"| S1["issue/A-task-1 (P1, 1st FIFO)"]
    S1 -->|"PR: Super-Issue #N + Implements #A"| E
    E -->|"3. pull & branch after #A merges"| S2["issue/B-task-2 (P1, 2nd FIFO)"]
    S2 -->|"PR: Super-Issue #N + Implements #B"| E
    E -->|"4. pull & branch after #B merges"| S3["issue/C-task-3 (P2)"]
    S3 -->|"PR: Super-Issue #N + Implements #C"| E
    E -->|"5. Draft PR when 0 open sub-issues remain"| M
```

## CLI Reference

### `scripts/epic-ctl.sh`

Requires a clean Git working tree (`git status --porcelain` empty), authenticated `gh` CLI (`gh auth status`), and `jq`.

```bash
# Sync default branch and idempotently create/update canonical labels
./scripts/epic-ctl.sh preflight

# Create root super-issue and push epic/<super_num>-<kebab-slug>
EPIC_NUM=$(./scripts/epic-ctl.sh create-super "<conventional-title>" "<kebab-slug>" "<markdown-plan>")

# Create flat leaf sub-issue linked via GitHub native sub-issues (sleeps 1s for FIFO timestamps)
SUB_NUM=$(./scripts/epic-ctl.sh add-sub "${EPIC_NUM}" "P1" "<conventional-sub-title>" "<scoped-body>")

# Query the deterministic next open sub-issue by (P<n> asc, created_at asc, number asc), or NONE
./scripts/epic-ctl.sh next "${EPIC_NUM}"
```

### `tools/github_issue_governance.py`

Self-contained Python 3.12 stdlib CLI invoked by GitHub Actions (and runnable locally with `GITHUB_TOKEN`, `GH_TOKEN`, or `gh auth token`).

```bash
# Audit all governed open issues (and optional event payload) for labels and depth=1 hierarchy
python3 -E tools/github_issue_governance.py enforce-issues \
  --repo "<owner>/<repo>" \
  --event-name workflow_dispatch

# Validate PR branch topology, commit history, issue links, and Priority-FIFO queue position
python3 -E tools/github_issue_governance.py validate-pr \
  --repo "<owner>/<repo>" \
  --pr <pr_number> \
  --main-branch main
```

### Running Unit Tests

```bash
python3 -E -m unittest discover -s tests -v
```

## Execution Lifecycle (Phases 0–4)

- **Phase 0 — Preflight & Label Bootstrap:** Verify clean working tree and `gh auth status`, fast-forward `main`, and run `./scripts/epic-ctl.sh preflight`.
- **Phase 1 — Audit, Super-Issue & Fork of Main:** Map affected files and run `create-super` to open `#<EPIC_NUM>` and push `epic/<EPIC_NUM>-<slug>`.
- **Phase 2 — Flat Priority-Ranked Sub-Issues:** Run `add-sub` sequentially in exact intended `[P1..Pn, created_at]` execution order and update the parent super-issue checklist.
- **Phase 3 — Priority-FIFO Execution Loop:** Loop on `epic-ctl.sh next "${EPIC_NUM}"` until `NONE`. For each head-of-queue `#<SUB_NUM>`, sync `epic/<EPIC_NUM>-<slug>`, cut `issue/<SUB_NUM>-<sub-slug>`, implement and test locally, open a PR targeting `epic/<EPIC_NUM>-<slug>` with `Super-Issue: #<EPIC_NUM>` and `Implements #<SUB_NUM>`, wait for CI checks, squash-merge with `--delete-branch`, and close `#<SUB_NUM>` as completed.
- **Phase 4 — Final Integration Draft PR (Human Gate):** Verify `epic/<EPIC_NUM>-<slug>` end-to-end and open a **Draft** PR into `main` containing `Super-Issue: #<EPIC_NUM>` and `Closes #<EPIC_NUM>`. Final review and merge into `main` are left to the human reviewer.

## CI Governance Gates & Diagnostics

### Issue & Sub-Issue Hierarchy Guard (`issue-hierarchy-guard.yml`)

Runs on `issues` lifecycle events, a `*/15 * * * *` schedule, and `workflow_dispatch`:

- Enforces label sets for super-issues and sub-issues and rejects mixing markers on one issue.
- Fails if a super-issue has a parent or if a sub-issue owns child sub-issues (`depth > 1`).
- Retries briefly on `issues` creation events so native `POST .../sub_issues` linking from `epic-ctl.sh add-sub` settles cleanly.
- With `--rerun-open-prs`, triggers reruns of completed `pull_request` workflows on open PRs whenever issue state or labels change.

### PR Super-Issue & Priority-FIFO Gate (`pr-super-issue-fifo-gate.yml`)

Runs on `pull_request` events and `workflow_dispatch`:

- **Canonical Validator Protection:** Runs `origin/main:tools/github_issue_governance.py` whenever present on `origin/main` so PR branches cannot weaken their own gate checks.
- **Leaf PRs (`issue/*` → `epic/*`):** Requires `Super-Issue: #<super_num>`, `Implements #<sub_num>`, Conventional Commit title ending in `(#<sub_num>)`, branch ahead of and not behind the live `epic/*` tip, and `#<sub_num>` at index `0` of the `(P<n> asc, created_at asc, number asc)` queue.
- **Final Integration PRs (`epic/*` → `main`):** Requires `Super-Issue: #<super_num>`, `Closes #<super_num>`, Conventional Commit title ending in `(#<super_num>)`, commits ahead of `main`, at least one sub-issue under `#<super_num>`, and zero remaining open sub-issues. Passes for both draft and ready-for-review PRs.
- **Unit Test Suite:** Runs `python3 -E -m unittest discover -s tests -v`.
