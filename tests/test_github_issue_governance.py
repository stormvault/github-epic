#!/usr/bin/env python3
"""Unit tests for tools/github_issue_governance.py using Python stdlib unittest."""

from __future__ import annotations

import io
import json
import os
import sys
import tempfile
import unittest
import urllib.error
from collections import defaultdict
from pathlib import Path
from typing import Any
from unittest import mock

TOOLS_DIR = Path(__file__).resolve().parent.parent / "tools"
if str(TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(TOOLS_DIR))

import github_issue_governance as gov  # noqa: E402


def make_issue(
    number: int,
    labels: list[str],
    state: str = "open",
    created_at: str = "2026-11-18T12:00:00Z",
    body: str = "",
    assignees: list[dict[str, Any]] | None = None,
    issue_type: str | None = None,
    repository_url: str | None = None,
    assigned_actors: Any = None,
) -> dict[str, Any]:
    """Build a synthetic GitHub issue dictionary."""
    issue: dict[str, Any] = {
        "number": number,
        "state": state,
        "created_at": created_at,
        "body": body,
        "labels": [{"name": name} for name in labels],
        "assignees": [{"login": "octocat"}] if assignees is None else assignees,
        "type": {"name": issue_type} if issue_type is not None else None,
    }
    if repository_url is not None:
        issue["repository_url"] = repository_url
    if assigned_actors is not None:
        issue["assignedActors"] = assigned_actors
    return issue


class FakeGitHubClient:
    """In-memory mock implementing the GitHubClient interface used by governance."""

    def __init__(self) -> None:
        self.issues: dict[int, dict[str, Any]] = {}
        self.parents: dict[int, int | None] = {}
        self.parent_sequences: dict[int, list[int | None]] = {}
        self.children: dict[int, list[int]] = {}
        self.blocked_by: dict[int, list[dict[str, Any]]] = {}
        self.blocked_by_sequences: dict[int, list[list[dict[str, Any]]]] = {}
        self.repo_issue_types: list[dict[str, Any]] | None = None
        self.pulls: dict[int, dict[str, Any]] = {}
        self.branches: dict[str, str] = {"main": "sha-main"}
        self.comparisons: dict[tuple[str, str], dict[str, Any]] = {}
        self.dev_links: dict[int, dict[str, Any]] = {}
        self.dev_link_sequences: dict[int, list[dict[str, Any]]] = {}
        self.pr_runs: list[dict[str, Any]] = []
        self.rerun_calls: list[int] = []
        self.reverse_open_issues: bool = False
        self.call_counts: dict[str, int] = defaultdict(int)
        self.issue_calls: dict[tuple[str, int], int] = defaultdict(int)

    def add_issue(
        self,
        issue: dict[str, Any],
        parent_num: int | None = None,
    ) -> None:
        num = int(issue["number"])
        self.issues[num] = issue
        self.parents[num] = parent_num
        self.children.setdefault(num, [])
        if parent_num is not None:
            self.children.setdefault(parent_num, [])
            if num not in self.children[parent_num]:
                self.children[parent_num].append(num)

    def add_blocked_by(self, issue_num: int, blocker: dict[str, Any]) -> None:
        self.blocked_by.setdefault(issue_num, []).append(blocker)

    def add_dev_branch(self, issue_num: int, branch_name: str) -> None:
        entry = self.dev_links.setdefault(
            issue_num, {"branches": [], "pull_requests": []}
        )
        if branch_name not in entry["branches"]:
            entry["branches"].append(branch_name)

    def add_dev_pr(
        self,
        issue_num: int,
        pr_number: int,
        head_ref: str = "",
        state: str = "OPEN",
    ) -> None:
        entry = self.dev_links.setdefault(
            issue_num, {"branches": [], "pull_requests": []}
        )
        entry["pull_requests"].append(
            {"number": pr_number, "state": state, "headRefName": head_ref}
        )

    def get_issue(self, repo: str, number: int) -> dict[str, Any]:
        self.call_counts["get_issue"] += 1
        self.issue_calls[("get_issue", number)] += 1
        return self.issues[number]

    def list_open_issues(self, repo: str) -> list[dict[str, Any]]:
        self.call_counts["list_open_issues"] += 1
        open_issues = [
            i
            for i in self.issues.values()
            if i.get("state") == "open" and gov._is_same_repo_issue(i, repo)
        ]
        if self.reverse_open_issues:
            return list(reversed(open_issues))
        return open_issues

    def get_issue_parent(self, repo: str, number: int) -> dict[str, Any] | None:
        self.call_counts["get_issue_parent"] += 1
        self.issue_calls[("get_issue_parent", number)] += 1
        seq = self.parent_sequences.get(number)
        if seq:
            parent_num = seq.pop(0)
            return self.issues[parent_num] if parent_num is not None else None
        parent_num = self.parents.get(number)
        return self.issues[parent_num] if parent_num is not None else None

    def list_sub_issues(self, repo: str, number: int) -> list[dict[str, Any]]:
        self.call_counts["list_sub_issues"] += 1
        self.issue_calls[("list_sub_issues", number)] += 1
        return [self.issues[child_num] for child_num in self.children.get(number, [])]

    def list_blocked_by(self, repo: str, number: int) -> list[dict[str, Any]]:
        self.call_counts["list_blocked_by"] += 1
        self.issue_calls[("list_blocked_by", number)] += 1
        seq = self.blocked_by_sequences.get(number)
        if seq:
            return list(seq.pop(0))
        return list(self.blocked_by.get(number, []))

    def list_repo_issue_types(self, repo: str) -> list[dict[str, Any]] | None:
        self.call_counts["list_repo_issue_types"] += 1
        if self.repo_issue_types is None:
            return None
        return [
            entry
            for entry in self.repo_issue_types
            if isinstance(entry, dict) and entry.get("is_enabled", True) is True
        ]

    def get_pull_request(self, repo: str, number: int) -> dict[str, Any]:
        self.call_counts["get_pull_request"] += 1
        return self.pulls[number]

    def list_open_pulls(self, repo: str) -> list[dict[str, Any]]:
        self.call_counts["list_open_pulls"] += 1
        return [p for p in self.pulls.values() if p.get("state") == "open"]

    def get_branch_sha(self, repo: str, branch: str) -> str:
        self.call_counts["get_branch_sha"] += 1
        return self.branches[branch]

    def list_matching_refs(self, repo: str, prefix: str) -> list[dict[str, Any]]:
        self.call_counts["list_matching_refs"] += 1
        norm_prefix = prefix.removeprefix("heads/")
        refs: list[dict[str, Any]] = []
        for branch_name, sha in self.branches.items():
            if branch_name.startswith(norm_prefix):
                refs.append(
                    {
                        "ref": f"refs/heads/{branch_name}",
                        "object": {"sha": sha, "type": "commit"},
                    }
                )
        return refs

    def get_issue_development_links(self, repo: str, number: int) -> dict[str, Any]:
        self.call_counts["get_issue_development_links"] += 1
        self.issue_calls[("get_issue_development_links", number)] += 1
        seq = self.dev_link_sequences.get(number)
        if seq:
            return seq.pop(0)
        entry = self.dev_links.get(number)
        if entry is None:
            return {"branches": [], "pull_requests": []}
        result: dict[str, Any] = {
            "branches": list(entry.get("branches", [])),
            "pull_requests": list(entry.get("pull_requests", [])),
        }
        if "pull_request_head_refs" in entry:
            result["pull_request_head_refs"] = list(entry["pull_request_head_refs"])
        return result

    def compare_commits(self, repo: str, base_sha: str, head_sha: str) -> dict[str, Any]:
        self.call_counts["compare_commits"] += 1
        return self.comparisons[(base_sha, head_sha)]

    def list_pr_workflow_runs(self, repo: str) -> list[dict[str, Any]]:
        self.call_counts["list_pr_workflow_runs"] += 1
        return list(self.pr_runs)

    def rerun_workflow_run(self, repo: str, run_id: int) -> None:
        self.call_counts["rerun_workflow_run"] += 1
        self.rerun_calls.append(run_id)


class _FakeHTTPResponse:
    """Minimal context-manager stand-in for urllib.request.urlopen responses."""

    def __init__(self, body: Any, headers: dict[str, str] | None = None) -> None:
        self._raw = json.dumps(body).encode("utf-8") if body is not None else b""
        self.headers = headers or {}

    def read(self) -> bytes:
        return self._raw

    def __enter__(self) -> _FakeHTTPResponse:
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        return None


class GovernanceTests(unittest.TestCase):
    """Comprehensive unit tests for issue hierarchy, metadata, deps, and FIFO PR gates."""

    REPO = "ncouture/github-epic"

    def _seed_standard_epic(
        self,
        with_types: bool = True,
        with_super_blockers: bool = True,
        with_dev_prs: bool = True,
    ) -> FakeGitHubClient:
        client = FakeGitHubClient()
        client.add_issue(
            make_issue(
                1,
                ["super-issue", "epic-esque", "wow"],
                issue_type="Feature" if with_types else None,
            )
        )
        client.add_issue(
            make_issue(
                2,
                ["sub-issue", "issue", "work", "P0"],
                created_at="2026-11-18T12:00:01Z",
                body="Super-Issue: #1\n\nFirst P0 task.",
                issue_type="Task" if with_types else None,
            ),
            parent_num=1,
        )
        client.add_issue(
            make_issue(
                3,
                ["sub-issue", "issue", "work", "P0"],
                created_at="2026-11-18T12:00:02Z",
                body="Super-Issue: #1\n\nSecond P0 task.",
                issue_type="Bug" if with_types else None,
            ),
            parent_num=1,
        )
        client.add_issue(
            make_issue(
                4,
                ["sub-issue", "issue", "work", "P1"],
                created_at="2026-11-18T12:00:03Z",
                body="Super-Issue: #1\n\nP1 task.",
                issue_type="Task" if with_types else None,
            ),
            parent_num=1,
        )
        if with_super_blockers:
            for num in (2, 3, 4):
                client.add_blocked_by(1, client.issues[num])
        client.branches["epic/1-ci-governance"] = "sha-epic"
        client.branches["issue/2-first-task"] = "sha-leaf-2"
        client.add_dev_branch(1, "epic/1-ci-governance")
        client.add_dev_branch(2, "issue/2-first-task")
        if with_dev_prs:
            client.add_dev_pr(2, 10, head_ref="issue/2-first-task", state="OPEN")
        client.comparisons[("sha-main", "sha-epic")] = {
            "status": "identical",
            "ahead_by": 0,
            "behind_by": 0,
        }
        client.comparisons[("sha-epic", "sha-leaf-2")] = {
            "status": "ahead",
            "ahead_by": 1,
            "behind_by": 0,
        }
        client.pulls[10] = {
            "number": 10,
            "state": "open",
            "draft": False,
            "title": "feat(core): implement first task (#2)",
            "body": "Super-Issue: #1\nImplements #2",
            "assignees": [{"login": "octocat"}],
            "base": {"ref": "epic/1-ci-governance", "sha": "sha-epic"},
            "head": {"ref": "issue/2-first-task", "sha": "sha-leaf-2"},
        }
        return client

    def _add_final_pr(
        self,
        client: FakeGitHubClient,
        pr_num: int = 15,
        ahead_by: int = 3,
        behind_by: int = 0,
        draft: bool = True,
        assignees: list[dict[str, Any]] | None = None,
        link_dev_pr: bool = True,
    ) -> None:
        client.comparisons[("sha-main", "sha-epic")] = {
            "status": "ahead" if behind_by == 0 else "diverged",
            "ahead_by": ahead_by,
            "behind_by": behind_by,
        }
        client.pulls[pr_num] = {
            "number": pr_num,
            "state": "open",
            "draft": draft,
            "title": "feat(governance): final integration (#1)",
            "body": "Super-Issue: #1\nCloses #1",
            "assignees": [{"login": "octocat"}] if assignees is None else assignees,
            "base": {"ref": "main", "sha": "sha-main"},
            "head": {"ref": "epic/1-ci-governance", "sha": "sha-epic"},
        }
        if link_dev_pr:
            client.add_dev_pr(1, pr_num, head_ref="epic/1-ci-governance", state="OPEN")

    # --- Existing Core Hierarchy & FIFO Tests ---

    def test_enforce_issues_valid_flat_hierarchy(self) -> None:
        client = self._seed_standard_epic()
        rc = gov.cmd_enforce_issues(
            client,  # type: ignore[arg-type]
            self.REPO,
            "workflow_dispatch",
            None,
            rerun_open_prs=False,
            retry_delay_s=0.0,
        )
        self.assertEqual(rc, 0)

    def test_enforce_issues_rejects_missing_super_label(self) -> None:
        client = self._seed_standard_epic()
        client.issues[1] = make_issue(1, ["super-issue", "epic-esque"])
        with self.assertRaisesRegex(gov.GovernanceError, "missing required labels"):
            gov.cmd_enforce_issues(
                client,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )

    def test_enforce_issues_rejects_missing_sub_label(self) -> None:
        client = self._seed_standard_epic()
        client.issues[2] = make_issue(2, ["sub-issue", "issue", "P0"], body="Super-Issue: #1")
        with self.assertRaisesRegex(gov.GovernanceError, "missing required labels"):
            gov.cmd_enforce_issues(
                client,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )

    def test_enforce_issues_rejects_zero_priority_labels(self) -> None:
        client = self._seed_standard_epic()
        client.issues[2] = make_issue(
            2, ["sub-issue", "issue", "work"], body="Super-Issue: #1"
        )
        with self.assertRaisesRegex(gov.GovernanceError, "exactly one P<n>"):
            gov.cmd_enforce_issues(
                client,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )

    def test_enforce_issues_rejects_multiple_priority_labels(self) -> None:
        client = self._seed_standard_epic()
        client.issues[2] = make_issue(
            2, ["sub-issue", "issue", "work", "P0", "P1"], body="Super-Issue: #1"
        )
        with self.assertRaisesRegex(gov.GovernanceError, "exactly one P<n>"):
            gov.cmd_enforce_issues(
                client,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )

    def test_priority_label_parsing_accepts_p0_through_pn_and_rejects_leading_zeros(self) -> None:
        extracted = gov.extract_priority_labels(
            {"P10", "P2", "P0", "P1", "P00", "P01", "P010", "P-1", "P", "p0", "work"}
        )
        self.assertEqual(extracted, ["P0", "P1", "P2", "P10"])

        rank_p0 = gov.parse_priority_rank({"sub-issue", "issue", "work", "P0"}, 2)
        self.assertEqual(rank_p0, 0)
        self.assertEqual(
            gov.parse_priority_rank({"sub-issue", "issue", "work", "P10"}, 2), 10
        )

        # Leading-zero and malformed priority labels must be rejected as invalid
        for bad_label in ("P00", "P01", "P010", "P-1", "p0"):
            with self.subTest(bad_label=bad_label):
                client = self._seed_standard_epic()
                client.issues[2] = make_issue(
                    2,
                    ["sub-issue", "issue", "work", bad_label],
                    body="Super-Issue: #1",
                )
                with self.assertRaisesRegex(gov.GovernanceError, "exactly one P<n>"):
                    gov.cmd_enforce_issues(
                        client,  # type: ignore[arg-type]
                        self.REPO,
                        "workflow_dispatch",
                        None,
                        rerun_open_prs=False,
                        retry_delay_s=0.0,
                    )

        # Super-issue carrying P0 is rejected by both label validation and issue audit
        with self.assertRaisesRegex(
            gov.GovernanceError, r"forbidden sub-issue/priority labels: \['P0'\]"
        ):
            gov.validate_super_issue_labels({"super-issue", "epic-esque", "wow", "P0"}, 1)

        client_super_p0 = self._seed_standard_epic()
        client_super_p0.issues[1] = make_issue(
            1, ["super-issue", "epic-esque", "wow", "P0"]
        )
        with self.assertRaisesRegex(
            gov.GovernanceError, r"mixes super-issue and sub-issue markers"
        ):
            gov.cmd_enforce_issues(
                client_super_p0,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )

        # Standalone issue carrying only P0 is still detected as governed sub-issue
        client_bare_p0 = self._seed_standard_epic()
        client_bare_p0.add_issue(make_issue(50, ["P0"]), parent_num=None)
        with self.assertRaisesRegex(gov.GovernanceError, "Sub-issue #50 is missing required labels"):
            gov.cmd_enforce_issues(
                client_bare_p0,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )

    def test_enforce_issues_blocks_nested_sub_issue_from_both_parent_and_child(self) -> None:
        client = self._seed_standard_epic()
        client.add_issue(
            make_issue(
                5,
                ["sub-issue", "issue", "work", "P0"],
                created_at="2026-11-18T12:00:05Z",
                body="Super-Issue: #2",
                issue_type="Task",
            ),
            parent_num=2,
        )
        with self.assertRaisesRegex(gov.GovernanceError, "Nested sub-issue|mixes"):
            gov.validate_sub_issue(
                client,  # type: ignore[arg-type]
                self.REPO,
                5,
                retry_parent_link=False,
                retry_delay_s=0.0,
            )
        with self.assertRaisesRegex(gov.GovernanceError, "Nested sub-issue"):
            gov.validate_sub_issue(
                client,  # type: ignore[arg-type]
                self.REPO,
                2,
                retry_parent_link=False,
                retry_delay_s=0.0,
            )

    def test_enforce_issues_retries_parent_link_on_issues_event(self) -> None:
        client = self._seed_standard_epic()
        client.parent_sequences[2] = [None, None, 1]
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as fp:
            json.dump({"action": "opened", "issue": {"number": 2}}, fp)
            event_path = fp.name
        try:
            rc = gov.cmd_enforce_issues(
                client,  # type: ignore[arg-type]
                self.REPO,
                "issues",
                event_path,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )
            self.assertEqual(rc, 0)
            self.assertEqual(client.issue_calls[("get_issue_parent", 2)], 3)
        finally:
            Path(event_path).unlink(missing_ok=True)

    def test_enforce_issues_reruns_completed_open_pr_runs(self) -> None:
        client = self._seed_standard_epic()
        client.pr_runs = [
            {
                "id": 1001,
                "workflow_id": 77,
                "path": ".github/workflows/pr-super-issue-fifo-gate.yml",
                "name": "PR Super-Issue & Sub-Issue Priority Gate",
                "head_sha": "sha-leaf-2",
                "run_number": 1,
                "status": "completed",
            },
            {
                "id": 1002,
                "workflow_id": 77,
                "path": ".github/workflows/pr-super-issue-fifo-gate.yml",
                "name": "PR Super-Issue & Sub-Issue Priority Gate",
                "head_sha": "sha-leaf-2",
                "run_number": 2,
                "status": "completed",
            },
            {
                "id": 1003,
                "workflow_id": 88,
                "path": ".github/workflows/ci.yml",
                "name": "CI",
                "head_sha": "sha-leaf-2",
                "run_number": 1,
                "status": "in_progress",
            },
            {
                "id": 1004,
                "workflow_id": 77,
                "path": ".github/workflows/pr-super-issue-fifo-gate.yml",
                "name": "PR Super-Issue & Sub-Issue Priority Gate",
                "head_sha": "sha-closed-pr",
                "run_number": 5,
                "status": "completed",
            },
        ]
        rc = gov.cmd_enforce_issues(
            client,  # type: ignore[arg-type]
            self.REPO,
            "workflow_dispatch",
            None,
            rerun_open_prs=True,
            retry_delay_s=0.0,
        )
        self.assertEqual(rc, 0)
        self.assertEqual(client.rerun_calls, [1002])

    def test_validate_pr_allows_head_of_queue_leaf_pr(self) -> None:
        client = self._seed_standard_epic()
        rc = gov.cmd_validate_pr(client, self.REPO, 10, "main")  # type: ignore[arg-type]
        self.assertEqual(rc, 0)

    def test_validate_pr_rejects_intra_tier_fifo_violation(self) -> None:
        client = self._seed_standard_epic()
        client.branches["issue/3-second-task"] = "sha-leaf-3"
        client.comparisons[("sha-epic", "sha-leaf-3")] = {
            "status": "ahead",
            "ahead_by": 1,
            "behind_by": 0,
        }
        client.pulls[11] = {
            "number": 11,
            "state": "open",
            "draft": False,
            "title": "feat(core): implement second task (#3)",
            "body": "Super-Issue: #1\nImplements #3",
            "assignees": [{"login": "octocat"}],
            "base": {"ref": "epic/1-ci-governance", "sha": "sha-epic"},
            "head": {"ref": "issue/3-second-task", "sha": "sha-leaf-3"},
        }
        with self.assertRaisesRegex(gov.GovernanceError, "Priority-FIFO gate violation"):
            gov.cmd_validate_pr(client, self.REPO, 11, "main")  # type: ignore[arg-type]

    def test_validate_pr_rejects_cross_tier_priority_even_if_p1_created_earlier(self) -> None:
        client = self._seed_standard_epic()
        # Make P1 (#4) have an EARLIER created_at timestamp than P0 (#2)
        client.issues[4]["created_at"] = "2026-11-18T11:00:00Z"
        client.branches["issue/4-p1-task"] = "sha-leaf-4"
        client.comparisons[("sha-epic", "sha-leaf-4")] = {
            "status": "ahead",
            "ahead_by": 1,
            "behind_by": 0,
        }
        client.pulls[12] = {
            "number": 12,
            "state": "open",
            "draft": False,
            "title": "docs(readme): write docs (#4)",
            "body": "Super-Issue: #1\nImplements #4",
            "assignees": [{"login": "octocat"}],
            "base": {"ref": "epic/1-ci-governance", "sha": "sha-epic"},
            "head": {"ref": "issue/4-p1-task", "sha": "sha-leaf-4"},
        }
        with self.assertRaisesRegex(
            gov.GovernanceError, r"Priority-FIFO gate violation: #4 cannot merge before queued head #2"
        ):
            gov.cmd_validate_pr(client, self.REPO, 12, "main")  # type: ignore[arg-type]

    def test_sort_open_sub_issues_fifo_p0_through_pn_and_tie_breaking(self) -> None:
        subs = [
            make_issue(10, ["sub-issue", "issue", "work", "P10"], created_at="2026-11-18T09:00:00Z"),
            make_issue(8, ["sub-issue", "issue", "work", "P2"], created_at="2026-11-18T10:00:00Z"),
            make_issue(6, ["sub-issue", "issue", "work", "P1"], created_at="2026-11-18T10:30:00Z"),
            make_issue(7, ["sub-issue", "issue", "work", "P0"], created_at="2026-11-18T12:00:02Z"),
            make_issue(5, ["sub-issue", "issue", "work", "P0"], created_at="2026-11-18T12:00:01Z"),
            make_issue(3, ["sub-issue", "issue", "work", "P0"], created_at="2026-11-18T12:00:01Z"),
            make_issue(
                2,
                ["sub-issue", "issue", "work", "P0"],
                state="closed",
                created_at="2026-11-18T12:00:00Z",
            ),
        ]
        ordered_nums = [int(s["number"]) for s in gov.sort_open_sub_issues_fifo(subs)]
        # P0 first (tie-broken by created_at asc, then issue number asc), then P1, P2, P10
        self.assertEqual(ordered_nums, [3, 5, 7, 6, 8, 10])

    def test_validate_pr_p0_queue_head_beats_p1_and_tie_breaks_by_created_at_and_number(self) -> None:
        client = self._seed_standard_epic()
        # #2 and #3 are both P0 with identical created_at; #4 is P1 with an earlier timestamp
        client.issues[2]["created_at"] = "2026-11-18T12:00:01Z"
        client.issues[3]["created_at"] = "2026-11-18T12:00:01Z"
        client.issues[4]["created_at"] = "2026-11-18T11:00:00Z"
        # #5 is P0 with an earlier created_at than #2/#3 despite higher issue number
        client.add_issue(
            make_issue(
                5,
                ["sub-issue", "issue", "work", "P0"],
                created_at="2026-11-18T12:00:00Z",
                body="Super-Issue: #1\n\nEarliest P0 task.",
                issue_type="Task",
            ),
            parent_num=1,
        )
        client.add_blocked_by(1, client.issues[5])
        for num, slug in ((3, "second-task"), (4, "p1-task"), (5, "earliest-p0")):
            sha = f"sha-leaf-{num}"
            client.branches[f"issue/{num}-{slug}"] = sha
            client.add_dev_branch(num, f"issue/{num}-{slug}")
            client.add_dev_pr(num, 100 + num, head_ref=f"issue/{num}-{slug}", state="OPEN")
            client.comparisons[("sha-epic", sha)] = {
                "status": "ahead",
                "ahead_by": 1,
                "behind_by": 0,
            }
            client.pulls[100 + num] = {
                "number": 100 + num,
                "state": "open",
                "draft": False,
                "title": f"feat(core): task (#{num})",
                "body": f"Super-Issue: #1\nImplements #{num}",
                "assignees": [{"login": "octocat"}],
                "base": {"ref": "epic/1-ci-governance", "sha": "sha-epic"},
                "head": {"ref": f"issue/{num}-{slug}", "sha": sha},
            }

        # #2 blocked by #5 (earlier created_at in P0)
        with self.assertRaisesRegex(gov.GovernanceError, "queued head #5"):
            gov.cmd_validate_pr(client, self.REPO, 10, "main")  # type: ignore[arg-type]

        # #5 passes as P0 head and prints P0 in queue output
        buf = io.StringIO()
        with mock.patch("sys.stdout", buf):
            rc = gov.cmd_validate_pr(client, self.REPO, 105, "main")  # type: ignore[arg-type]
        self.assertEqual(rc, 0)
        self.assertIn("#5(P0,2026-11-18T12:00:00Z)", buf.getvalue())

        # Close #5 -> #2 beats #3 by lower issue number on equal created_at within P0
        client.issues[5]["state"] = "closed"
        with self.assertRaisesRegex(gov.GovernanceError, "queued head #2"):
            gov.cmd_validate_pr(client, self.REPO, 103, "main")  # type: ignore[arg-type]
        self.assertEqual(
            gov.cmd_validate_pr(client, self.REPO, 10, "main"),  # type: ignore[arg-type]
            0,
        )

        # Close #2 -> #3 (P0) still beats earlier-created #4 (P1)
        client.issues[2]["state"] = "closed"
        with self.assertRaisesRegex(gov.GovernanceError, "queued head #3"):
            gov.cmd_validate_pr(client, self.REPO, 104, "main")  # type: ignore[arg-type]
        self.assertEqual(
            gov.cmd_validate_pr(client, self.REPO, 103, "main"),  # type: ignore[arg-type]
            0,
        )

        # Close #3 -> #4 (P1) is now head and passes
        client.issues[3]["state"] = "closed"
        self.assertEqual(
            gov.cmd_validate_pr(client, self.REPO, 104, "main"),  # type: ignore[arg-type]
            0,
        )

    def test_validate_pr_rejects_leaf_pr_targeting_main(self) -> None:
        client = self._seed_standard_epic()
        client.pulls[13] = {
            "number": 13,
            "state": "open",
            "draft": False,
            "title": "feat(core): direct to main (#2)",
            "body": "Super-Issue: #1\nImplements #2",
            "assignees": [{"login": "octocat"}],
            "base": {"ref": "main", "sha": "sha-main"},
            "head": {"ref": "issue/2-first-task", "sha": "sha-leaf-2"},
        }
        with self.assertRaisesRegex(gov.GovernanceError, "Invariant 4"):
            gov.cmd_validate_pr(client, self.REPO, 13, "main")  # type: ignore[arg-type]

    def test_validate_pr_rejects_super_issue_with_zero_sub_issues(self) -> None:
        client = FakeGitHubClient()
        client.add_issue(
            make_issue(1, ["super-issue", "epic-esque", "wow"], issue_type="Feature")
        )
        client.branches["epic/1-empty"] = "sha-epic"
        client.comparisons[("sha-main", "sha-epic")] = {
            "status": "ahead",
            "ahead_by": 1,
            "behind_by": 0,
        }
        client.pulls[14] = {
            "number": 14,
            "state": "open",
            "draft": True,
            "title": "feat(core): empty epic (#1)",
            "body": "Super-Issue: #1\nCloses #1",
            "assignees": [{"login": "octocat"}],
            "base": {"ref": "main", "sha": "sha-main"},
            "head": {"ref": "epic/1-empty", "sha": "sha-epic"},
        }
        with self.assertRaisesRegex(gov.GovernanceError, "at least one sub-issue"):
            gov.cmd_validate_pr(client, self.REPO, 14, "main")  # type: ignore[arg-type]

    def test_validate_pr_final_integration_blocks_open_sub_issues_and_passes_when_closed(self) -> None:
        client = self._seed_standard_epic()
        self._add_final_pr(client, pr_num=15, ahead_by=3, behind_by=0, draft=True)
        with self.assertRaisesRegex(gov.GovernanceError, "still has open sub-issues"):
            gov.cmd_validate_pr(client, self.REPO, 15, "main")  # type: ignore[arg-type]

        for num in (2, 3, 4):
            client.issues[num]["state"] = "closed"

        # Passes when draft=True
        self.assertEqual(
            gov.cmd_validate_pr(client, self.REPO, 15, "main"),  # type: ignore[arg-type]
            0,
        )
        # Also passes when marked ready for review (draft=False)
        client.pulls[15]["draft"] = False
        self.assertEqual(
            gov.cmd_validate_pr(client, self.REPO, 15, "main"),  # type: ignore[arg-type]
            0,
        )

    # --- Requirement 1: Auto-Assignees Enforcement ---

    def test_enforce_issues_rejects_unassigned_super_issue_and_allows_bypass(self) -> None:
        client = self._seed_standard_epic()
        client.issues[1]["assignees"] = []
        with self.assertRaisesRegex(gov.GovernanceError, "Super-issue #1 must have at least one assignee"):
            gov.cmd_enforce_issues(
                client,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )
        rc = gov.cmd_enforce_issues(
            client,  # type: ignore[arg-type]
            self.REPO,
            "workflow_dispatch",
            None,
            rerun_open_prs=False,
            retry_delay_s=0.0,
            require_assignee=False,
        )
        self.assertEqual(rc, 0)

    def test_enforce_issues_rejects_unassigned_sub_issue_and_allows_bypass(self) -> None:
        client = self._seed_standard_epic()
        client.issues[2]["assignees"] = []
        with self.assertRaisesRegex(gov.GovernanceError, "Sub-issue #2 must have at least one assignee"):
            gov.cmd_enforce_issues(
                client,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )
        rc = gov.cmd_enforce_issues(
            client,  # type: ignore[arg-type]
            self.REPO,
            "workflow_dispatch",
            None,
            rerun_open_prs=False,
            retry_delay_s=0.0,
            require_assignee=False,
        )
        self.assertEqual(rc, 0)

    def test_enforce_issues_ignores_unassigned_ungoverned_issue(self) -> None:
        client = self._seed_standard_epic()
        client.add_issue(make_issue(99, ["documentation"], assignees=[]))
        rc = gov.cmd_enforce_issues(
            client,  # type: ignore[arg-type]
            self.REPO,
            "workflow_dispatch",
            None,
            rerun_open_prs=False,
            retry_delay_s=0.0,
        )
        self.assertEqual(rc, 0)

    def test_validate_pr_rejects_unassigned_leaf_pr_and_allows_bypass(self) -> None:
        client = self._seed_standard_epic()
        client.pulls[10]["assignees"] = []
        with self.assertRaisesRegex(gov.GovernanceError, "Pull request #10 must have at least one assignee"):
            gov.cmd_validate_pr(client, self.REPO, 10, "main")  # type: ignore[arg-type]
        rc = gov.cmd_validate_pr(
            client,  # type: ignore[arg-type]
            self.REPO,
            10,
            "main",
            require_assignee=False,
        )
        self.assertEqual(rc, 0)

    def test_validate_pr_rejects_unassigned_final_pr_and_allows_bypass(self) -> None:
        client = self._seed_standard_epic()
        for num in (2, 3, 4):
            client.issues[num]["state"] = "closed"
        self._add_final_pr(client, pr_num=15, ahead_by=3, behind_by=0, assignees=[])
        with self.assertRaisesRegex(gov.GovernanceError, "Pull request #15 must have at least one assignee"):
            gov.cmd_validate_pr(client, self.REPO, 15, "main")  # type: ignore[arg-type]
        rc = gov.cmd_validate_pr(
            client,  # type: ignore[arg-type]
            self.REPO,
            15,
            "main",
            require_assignee=False,
        )
        self.assertEqual(rc, 0)

    # --- Requirement 2 & 3: blocked_by Guard & Intra-Epic Deadlocks ---

    def test_validate_pr_leaf_blocked_by_open_issue_fails_and_closed_passes(self) -> None:
        client = self._seed_standard_epic()
        external_blocker = make_issue(99, ["bug"], state="open")
        cross_repo_blocker = make_issue(
            77,
            [],
            state="open",
            repository_url="https://api.github.com/repos/other-org/other-repo",
        )
        client.add_blocked_by(2, external_blocker)
        client.add_blocked_by(2, cross_repo_blocker)

        with self.assertRaisesRegex(
            gov.GovernanceError,
            r"Sub-issue #2 is blocked by open issue\(s\): #99, other-org/other-repo#77",
        ):
            gov.cmd_validate_pr(client, self.REPO, 10, "main")  # type: ignore[arg-type]

        # Closing all blockers allows leaf PR to pass
        external_blocker["state"] = "closed"
        cross_repo_blocker["state"] = "closed"
        rc = gov.cmd_validate_pr(client, self.REPO, 10, "main")  # type: ignore[arg-type]
        self.assertEqual(rc, 0)

    def test_enforce_issues_detects_cross_tier_priority_inversion_deadlock(self) -> None:
        client = self._seed_standard_epic()
        # P0 (#2) blocked by P1 (#4) -> deadlock!
        client.add_blocked_by(2, client.issues[4])
        with self.assertRaisesRegex(
            gov.GovernanceError,
            r"Priority-inversion deadlock in super-issue #1: open sub-issue #2 \(P0\) is blocked_by open sibling #4 \(P1\)",
        ):
            gov.cmd_enforce_issues(
                client,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )

    def test_enforce_issues_detects_intra_tier_fifo_priority_inversion_deadlock(self) -> None:
        client = self._seed_standard_epic()
        # Earlier P0 (#2) blocked by later P0 (#3) -> FIFO deadlock!
        client.add_blocked_by(2, client.issues[3])
        with self.assertRaisesRegex(
            gov.GovernanceError,
            r"Priority-inversion deadlock in super-issue #1: open sub-issue #2 \(P0\) is blocked_by open sibling #3 \(P0\)",
        ):
            gov.cmd_enforce_issues(
                client,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )

    def test_enforce_issues_allows_non_inverting_and_closed_or_external_blockers(self) -> None:
        client = self._seed_standard_epic()
        # P1 (#4) blocked by P0 (#2) -> valid!
        client.add_blocked_by(4, client.issues[2])
        # Later P0 (#3) blocked by earlier P0 (#2) -> valid!
        client.add_blocked_by(3, client.issues[2])
        # P0 (#2) blocked by open external issue #99 -> not an intra-epic deadlock
        client.add_blocked_by(2, make_issue(99, [], state="open"))
        # P0 (#2) blocked by cross-repo issue #4 (same number as sibling, different repo)
        client.add_blocked_by(
            2,
            make_issue(
                4,
                [],
                state="open",
                repository_url="https://api.github.com/repos/other/repo",
            ),
        )
        rc = gov.cmd_enforce_issues(
            client,  # type: ignore[arg-type]
            self.REPO,
            "workflow_dispatch",
            None,
            rerun_open_prs=False,
            retry_delay_s=0.0,
        )
        self.assertEqual(rc, 0)

        # Also: P0 (#2) blocked by a CLOSED sibling #4 -> no deadlock
        client.issues[4]["state"] = "closed"
        client.add_blocked_by(2, client.issues[4])
        rc = gov.cmd_enforce_issues(
            client,  # type: ignore[arg-type]
            self.REPO,
            "workflow_dispatch",
            None,
            rerun_open_prs=False,
            retry_delay_s=0.0,
        )
        self.assertEqual(rc, 0)

    # --- Optional Issue Type Validation (--require-issue-type) ---

    def test_require_issue_type_valid_passes_and_missing_or_invalid_fails(self) -> None:
        # Valid Feature / Task / Bug pass both enforce-issues and validate-pr
        client = self._seed_standard_epic(with_types=True)
        # Ungoverned issue without type should still pass
        client.add_issue(make_issue(99, ["question"], issue_type=None))
        self.assertEqual(
            gov.cmd_enforce_issues(
                client,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
                require_issue_type=True,
            ),
            0,
        )
        self.assertEqual(
            gov.cmd_validate_pr(
                client,  # type: ignore[arg-type]
                self.REPO,
                10,
                "main",
                require_issue_type=True,
            ),
            0,
        )

        # Missing type on super-issue fails when enabled
        client_missing_super = self._seed_standard_epic(with_types=True)
        client_missing_super.issues[1]["type"] = None
        with self.assertRaisesRegex(gov.GovernanceError, "Super-issue #1 must have a valid Issue Type"):
            gov.cmd_enforce_issues(
                client_missing_super,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
                require_issue_type=True,
            )
        with self.assertRaisesRegex(gov.GovernanceError, "Super-issue #1 must have a valid Issue Type"):
            gov.cmd_validate_pr(
                client_missing_super,  # type: ignore[arg-type]
                self.REPO,
                10,
                "main",
                require_issue_type=True,
            )

        # Invalid/wrong-case type on sub-issue fails when enabled
        client_bad_sub = self._seed_standard_epic(with_types=True)
        client_bad_sub.issues[2]["type"] = {"name": "task"}
        with self.assertRaisesRegex(gov.GovernanceError, "Sub-issue #2 must have a valid Issue Type"):
            gov.cmd_enforce_issues(
                client_bad_sub,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
                require_issue_type=True,
            )

    # --- Optional Non-Epic PR Bypass (--allow-non-epic-prs) ---

    def test_allow_non_epic_prs_bypass_and_strict_enforcement_for_epic_and_issue_branches(self) -> None:
        client = self._seed_standard_epic()
        client.pulls[20] = {
            "number": 20,
            "state": "open",
            "draft": False,
            "title": "chore(deps): bump actions/checkout",
            "body": "Automated dependency bump",
            "assignees": [],
            "base": {"ref": "main", "sha": "sha-main"},
            "head": {"ref": "dependabot/github_actions/actions/checkout-5", "sha": "sha-dep"},
        }
        # Default (disabled): fails topology check
        with self.assertRaisesRegex(gov.GovernanceError, "Fork-of-Main topology violation"):
            gov.cmd_validate_pr(client, self.REPO, 20, "main")  # type: ignore[arg-type]

        # Enabled: passes with skip log
        buf = io.StringIO()
        with mock.patch("sys.stdout", buf):
            rc = gov.cmd_validate_pr(
                client,  # type: ignore[arg-type]
                self.REPO,
                20,
                "main",
                allow_non_epic_prs=True,
            )
        self.assertEqual(rc, 0)
        self.assertIn("skipped for non-epic PR #20", buf.getvalue())

        # issue/* -> main STILL fails even with --allow-non-epic-prs
        client.pulls[21] = {
            "number": 21,
            "state": "open",
            "draft": False,
            "title": "feat(core): direct to main (#2)",
            "body": "Super-Issue: #1\nImplements #2",
            "assignees": [{"login": "octocat"}],
            "base": {"ref": "main", "sha": "sha-main"},
            "head": {"ref": "issue/2-first-task", "sha": "sha-leaf-2"},
        }
        with self.assertRaisesRegex(gov.GovernanceError, "Invariant 4"):
            gov.cmd_validate_pr(
                client,  # type: ignore[arg-type]
                self.REPO,
                21,
                "main",
                allow_non_epic_prs=True,
            )

        # epic/* -> main STILL strictly checked (e.g. unassigned PR rejected)
        for num in (2, 3, 4):
            client.issues[num]["state"] = "closed"
        self._add_final_pr(client, pr_num=22, ahead_by=3, behind_by=0, assignees=[])
        with self.assertRaisesRegex(gov.GovernanceError, "must have at least one assignee"):
            gov.cmd_validate_pr(
                client,  # type: ignore[arg-type]
                self.REPO,
                22,
                "main",
                allow_non_epic_prs=True,
            )

        # Non-epic head targeting epic/* integration branch STILL strictly rejected
        client.pulls[23] = {
            "number": 23,
            "state": "open",
            "draft": False,
            "title": "chore: bypass into epic",
            "body": "",
            "assignees": [{"login": "octocat"}],
            "base": {"ref": "epic/1-ci-governance", "sha": "sha-epic"},
            "head": {"ref": "chore/sneaky", "sha": "sha-sneaky"},
        }
        with self.assertRaisesRegex(gov.GovernanceError, "Fork-of-Main topology violation"):
            gov.cmd_validate_pr(
                client,  # type: ignore[arg-type]
                self.REPO,
                23,
                "main",
                allow_non_epic_prs=True,
            )

    # --- Bug Fixes & Performance Optimizations ---

    def test_rerun_workflow_filter_targets_only_matching_workflows(self) -> None:
        client = self._seed_standard_epic()
        client.pr_runs = [
            {
                "id": 2001,
                "workflow_id": 10,
                "path": ".github/workflows/pr-super-issue-fifo-gate.yml",
                "name": "PR Super-Issue & Sub-Issue Priority Gate",
                "head_sha": "sha-leaf-2",
                "run_number": 3,
                "status": "completed",
            },
            {
                "id": 2002,
                "workflow_id": 20,
                "path": ".github/workflows/deploy.yml",
                "name": "Deploy Production",
                "head_sha": "sha-leaf-2",
                "run_number": 4,
                "status": "completed",
            },
            {
                "id": 2003,
                "workflow_id": 30,
                "path": ".github/workflows/not-pr-super-issue-fifo-gate.yml",
                "name": "Unrelated Similar Suffix",
                "head_sha": "sha-leaf-2",
                "run_number": 5,
                "status": "completed",
            },
        ]
        # Filename filter
        rc = gov.cmd_enforce_issues(
            client,  # type: ignore[arg-type]
            self.REPO,
            "workflow_dispatch",
            None,
            rerun_open_prs=True,
            retry_delay_s=0.0,
            rerun_workflow="pr-super-issue-fifo-gate.yml",
        )
        self.assertEqual(rc, 0)
        self.assertEqual(client.rerun_calls, [2001])

        # Exact path filter
        client.rerun_calls.clear()
        gov.rerun_open_pr_checks(
            client,  # type: ignore[arg-type]
            self.REPO,
            workflow_filter=".github/workflows/pr-super-issue-fifo-gate.yml",
        )
        self.assertEqual(client.rerun_calls, [2001])

        # Case-insensitive workflow name filter
        client.rerun_calls.clear()
        gov.rerun_open_pr_checks(
            client,  # type: ignore[arg-type]
            self.REPO,
            workflow_filter="pr super-issue & sub-issue priority gate",
        )
        self.assertEqual(client.rerun_calls, [2001])

    def test_enforce_issues_eliminates_n_plus_1_and_duplicate_child_audits(self) -> None:
        # Test both ascending and GitHub's newest-first (reversed) open issue ordering
        for reverse_order in (False, True):
            with self.subTest(reverse_open_issues=reverse_order):
                client = self._seed_standard_epic()
                client.reverse_open_issues = reverse_order
                rc = gov.cmd_enforce_issues(
                    client,  # type: ignore[arg-type]
                    self.REPO,
                    "workflow_dispatch",
                    None,
                    rerun_open_prs=False,
                    retry_delay_s=0.0,
                )
                self.assertEqual(rc, 0)
                # Issues seeded from list_open_issues -> zero redundant get_issue calls
                self.assertEqual(client.call_counts["get_issue"], 0)
                # Repo enabled Issue Types fetched ONCE for the entire repo
                self.assertEqual(client.call_counts["list_repo_issue_types"], 1)
                # Each issue's parent and sub_issues fetched at most once
                for num in (1, 2, 3, 4):
                    self.assertEqual(client.issue_calls[("get_issue_parent", num)], 1)
                    self.assertEqual(client.issue_calls[("list_sub_issues", num)], 1)
                # Super-issue blockers fetched ONCE (reused from cache across children)
                # and each open sub-issue's blockers fetched ONCE (deadlock check).
                for num in (1, 2, 3, 4):
                    self.assertEqual(client.issue_calls[("list_blocked_by", num)], 1)
                # Matching refs fetched ONCE per prefix (heads/epic/, heads/issue/);
                # GraphQL dev links queried ONLY for issues with live branches (#1, #2).
                self.assertEqual(client.call_counts["list_matching_refs"], 2)
                self.assertEqual(
                    client.issue_calls[("get_issue_development_links", 1)], 1
                )
                self.assertEqual(
                    client.issue_calls[("get_issue_development_links", 2)], 1
                )
                self.assertEqual(
                    client.issue_calls[("get_issue_development_links", 3)], 0
                )
                self.assertEqual(
                    client.issue_calls[("get_issue_development_links", 4)], 0
                )

    def test_enforce_issues_no_double_retry_and_no_retry_for_non_trigger_issues(self) -> None:
        # Case 1: Trigger issue #2 is orphaned -> retried ONCE (6 attempts, NOT 12)
        client = self._seed_standard_epic()
        client.parents[2] = None
        client.children[1].remove(2)
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as fp:
            json.dump({"action": "opened", "issue": {"number": 2}}, fp)
            event_path = fp.name
        try:
            with self.assertRaisesRegex(gov.GovernanceError, "not linked to a parent"):
                gov.cmd_enforce_issues(
                    client,  # type: ignore[arg-type]
                    self.REPO,
                    "issues",
                    event_path,
                    rerun_open_prs=False,
                    retry_delay_s=0.0,
                )
            self.assertEqual(client.issue_calls[("get_issue_parent", 2)], 6)
        finally:
            Path(event_path).unlink(missing_ok=True)

        # Case 2: Trigger issue is #1 (valid), another open issue #9 is orphaned -> 1 attempt only
        client2 = self._seed_standard_epic()
        client2.add_issue(
            make_issue(
                9,
                ["sub-issue", "issue", "work", "P0"],
                body="Super-Issue: #1",
                issue_type="Task",
            ),
            parent_num=None,
        )
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as fp:
            json.dump({"action": "edited", "issue": {"number": 1}}, fp)
            event_path = fp.name
        try:
            with self.assertRaisesRegex(gov.GovernanceError, "Sub-issue #9 is not linked"):
                gov.cmd_enforce_issues(
                    client2,  # type: ignore[arg-type]
                    self.REPO,
                    "issues",
                    event_path,
                    rerun_open_prs=False,
                    retry_delay_s=0.0,
                )
            self.assertEqual(client2.issue_calls[("get_issue_parent", 9)], 1)
        finally:
            Path(event_path).unlink(missing_ok=True)

    def test_validate_pr_final_integration_rejects_stale_epic_branch_behind_main(self) -> None:
        client = self._seed_standard_epic()
        for num in (2, 3, 4):
            client.issues[num]["state"] = "closed"
        self._add_final_pr(client, pr_num=15, ahead_by=3, behind_by=2, draft=False)
        with self.assertRaisesRegex(gov.GovernanceError, r"behind_by=2.*Rebase"):
            gov.cmd_validate_pr(client, self.REPO, 15, "main")  # type: ignore[arg-type]

        # Zero commits ahead also fails
        self._add_final_pr(client, pr_num=15, ahead_by=0, behind_by=0, draft=False)
        with self.assertRaisesRegex(gov.GovernanceError, r"ahead_by=0"):
            gov.cmd_validate_pr(client, self.REPO, 15, "main")  # type: ignore[arg-type]

    # --- GitHubClient REST Pagination & 404/410 Graceful Handling ---

    def test_github_client_list_blocked_by_graceful_404_410_and_pagination(self) -> None:
        client = gov.GitHubClient(token="test-token", api_url="https://api.example.test")

        for status_code in (404, 410):
            with self.subTest(status_code=status_code):
                err = urllib.error.HTTPError(
                    url="https://api.example.test/repos/o/r/issues/2/dependencies/blocked_by",
                    code=status_code,
                    msg="Not Found",
                    hdrs=None,  # type: ignore[arg-type]
                    fp=io.BytesIO(b'{"message": "not enabled"}'),
                )
                with mock.patch("urllib.request.urlopen", side_effect=err):
                    self.assertEqual(client.list_blocked_by("o/r", 2), [])

        # HTTP 500 still raises GovernanceError
        err_500 = urllib.error.HTTPError(
            url="https://api.example.test/repos/o/r/issues/2/dependencies/blocked_by",
            code=500,
            msg="Server Error",
            hdrs=None,  # type: ignore[arg-type]
            fp=io.BytesIO(b"boom"),
        )
        with (
            mock.patch("urllib.request.urlopen", side_effect=err_500),
            self.assertRaisesRegex(gov.GovernanceError, "HTTP 500"),
        ):
            client.list_blocked_by("o/r", 2)

        # Multi-page pagination via Link rel="next"
        page1 = _FakeHTTPResponse(
            [{"number": 10, "state": "open"}],
            headers={
                "Link": '<https://api.example.test/repos/o/r/issues/2/dependencies/blocked_by?per_page=100&page=2>; rel="next"'
            },
        )
        page2 = _FakeHTTPResponse([{"number": 11, "state": "closed"}])
        with mock.patch("urllib.request.urlopen", side_effect=[page1, page2]) as mock_open:
            items = client.list_blocked_by("o/r", 2)
        self.assertEqual([i["number"] for i in items], [10, 11])
        self.assertEqual(mock_open.call_count, 2)

    def test_github_client_paginates_pr_workflow_runs_and_open_pulls(self) -> None:
        client = gov.GitHubClient(token="test-token", api_url="https://api.example.test")

        # list_pr_workflow_runs follows Link rel="next" across pages
        runs_p1 = _FakeHTTPResponse(
            {"total_count": 2, "workflow_runs": [{"id": 1}]},
            headers={
                "Link": '<https://api.example.test/repos/o/r/actions/runs?event=pull_request&per_page=100&page=2>; rel="next"'
            },
        )
        runs_p2 = _FakeHTTPResponse({"total_count": 2, "workflow_runs": [{"id": 2}]})
        with mock.patch("urllib.request.urlopen", side_effect=[runs_p1, runs_p2]) as mock_open:
            runs = client.list_pr_workflow_runs("o/r")
        self.assertEqual([r["id"] for r in runs], [1, 2])
        self.assertEqual(mock_open.call_count, 2)

        # list_open_pulls follows Link rel="next" across pages
        pr_p1 = _FakeHTTPResponse(
            [{"number": 1}],
            headers={
                "Link": '<https://api.example.test/repos/o/r/pulls?state=open&per_page=100&page=2>; rel="next"'
            },
        )
        pr_p2 = _FakeHTTPResponse([{"number": 2}])
        with mock.patch("urllib.request.urlopen", side_effect=[pr_p1, pr_p2]) as mock_open:
            pulls = client.list_open_pulls("o/r")
        self.assertEqual([p["number"] for p in pulls], [1, 2])
        self.assertEqual(mock_open.call_count, 2)

    # --- Title / Ref Mismatch & Topology Edge Cases ---

    def test_validate_pr_title_and_body_ref_mismatch_edge_cases(self) -> None:
        # Wrong issue number in conventional title
        client = self._seed_standard_epic()
        client.pulls[10]["title"] = "feat(core): implement first task (#99)"
        with self.assertRaisesRegex(gov.GovernanceError, r"Conventional Commits.*#2"):
            gov.cmd_validate_pr(client, self.REPO, 10, "main")  # type: ignore[arg-type]

        # Non-conventional title
        client = self._seed_standard_epic()
        client.pulls[10]["title"] = "Implement first task (#2)"
        with self.assertRaisesRegex(gov.GovernanceError, "Conventional Commits"):
            gov.cmd_validate_pr(client, self.REPO, 10, "main")  # type: ignore[arg-type]

        # Missing Implements ref
        client = self._seed_standard_epic()
        client.pulls[10]["body"] = "Super-Issue: #1\nNo implements line."
        with self.assertRaisesRegex(gov.GovernanceError, "Implements #2"):
            gov.cmd_validate_pr(client, self.REPO, 10, "main")  # type: ignore[arg-type]

        # Conflicting Super-Issue refs
        client = self._seed_standard_epic()
        client.pulls[10]["body"] = "Super-Issue: #1\nSuper-Issue: #99\nImplements #2"
        with self.assertRaisesRegex(gov.GovernanceError, "Super-Issue: #1"):
            gov.cmd_validate_pr(client, self.REPO, 10, "main")  # type: ignore[arg-type]

        # Final PR with extra Closes #2 line rejected
        client = self._seed_standard_epic()
        for num in (2, 3, 4):
            client.issues[num]["state"] = "closed"
        self._add_final_pr(client, pr_num=15, ahead_by=3, behind_by=0)
        client.pulls[15]["body"] = "Super-Issue: #1\nCloses #1\nCloses #2"
        with self.assertRaisesRegex(gov.GovernanceError, "Closes #1"):
            gov.cmd_validate_pr(client, self.REPO, 15, "main")  # type: ignore[arg-type]

    def test_validate_pr_branch_divergence_and_issue_state_edge_cases(self) -> None:
        # Leaf branch behind epic tip
        client = self._seed_standard_epic()
        client.comparisons[("sha-epic", "sha-leaf-2")] = {
            "status": "diverged",
            "ahead_by": 1,
            "behind_by": 1,
        }
        with self.assertRaisesRegex(gov.GovernanceError, "strictly ahead"):
            gov.cmd_validate_pr(client, self.REPO, 10, "main")  # type: ignore[arg-type]

        # Epic branch diverged from main
        client = self._seed_standard_epic()
        client.comparisons[("sha-main", "sha-epic")] = {
            "status": "diverged",
            "ahead_by": 1,
            "behind_by": 1,
        }
        with self.assertRaisesRegex(gov.GovernanceError, "derived from 'main'"):
            gov.cmd_validate_pr(client, self.REPO, 10, "main")  # type: ignore[arg-type]

        # Sub-issue body Super-Issue ref mismatches native parent
        client = self._seed_standard_epic()
        client.issues[2]["body"] = "Super-Issue: #99"
        with self.assertRaisesRegex(gov.GovernanceError, "native parent is #1"):
            gov.cmd_validate_pr(client, self.REPO, 10, "main")  # type: ignore[arg-type]

        # Unsupported base branch
        client = self._seed_standard_epic()
        client.pulls[30] = {
            "number": 30,
            "state": "open",
            "draft": False,
            "title": "feat: test (#2)",
            "body": "Super-Issue: #1\nImplements #2",
            "assignees": [{"login": "octocat"}],
            "base": {"ref": "develop", "sha": "sha-dev"},
            "head": {"ref": "issue/2-first-task", "sha": "sha-leaf-2"},
        }
        with self.assertRaisesRegex(gov.GovernanceError, "unsupported PR base"):
            gov.cmd_validate_pr(client, self.REPO, 30, "main")  # type: ignore[arg-type]

    # --- CLI Parser & main() Tests ---

    def test_cli_main_enforce_issues_and_validate_pr_flags(self) -> None:
        client = self._seed_standard_epic(with_types=True)
        client.issues[1]["assignees"] = []
        client.pulls[10]["assignees"] = []
        client.pr_runs = [
            {
                "id": 500,
                "workflow_id": 1,
                "path": ".github/workflows/pr-super-issue-fifo-gate.yml",
                "name": "PR Super-Issue & Sub-Issue Priority Gate",
                "head_sha": "sha-leaf-2",
                "run_number": 1,
                "status": "completed",
            },
            {
                "id": 501,
                "workflow_id": 2,
                "path": ".github/workflows/other.yml",
                "name": "Other",
                "head_sha": "sha-leaf-2",
                "run_number": 1,
                "status": "completed",
            },
        ]

        with (
            mock.patch.object(gov, "resolve_github_token", return_value="tok"),
            mock.patch.object(gov, "GitHubClient", return_value=client),
        ):
            # enforce-issues fails without --no-require-assignee
            err_buf = io.StringIO()
            with mock.patch("sys.stderr", err_buf):
                rc_fail = gov.main(
                    [
                        "enforce-issues",
                        "--repo",
                        self.REPO,
                        "--event-name",
                        "workflow_dispatch",
                        "--require-issue-type",
                    ]
                )
            self.assertEqual(rc_fail, 1)
            self.assertIn("GOVERNANCE ERROR:", err_buf.getvalue())

            # enforce-issues passes with --no-require-assignee + --rerun-workflow
            rc_ok = gov.main(
                [
                    "enforce-issues",
                    "--repo",
                    self.REPO,
                    "--event-name",
                    "workflow_dispatch",
                    "--rerun-open-prs",
                    "--rerun-workflow",
                    "pr-super-issue-fifo-gate.yml",
                    "--no-require-assignee",
                    "--require-issue-type",
                ]
            )
            self.assertEqual(rc_ok, 0)
            self.assertEqual(client.rerun_calls, [500])

            # validate-pr passes with --no-require-assignee --require-issue-type
            rc_pr = gov.main(
                [
                    "validate-pr",
                    "--repo",
                    self.REPO,
                    "--pr",
                    "10",
                    "--main-branch",
                    "main",
                    "--no-require-assignee",
                    "--require-issue-type",
                ]
            )
            self.assertEqual(rc_pr, 0)

            # validate-pr passes non-epic PR with --allow-non-epic-prs
            client.pulls[40] = {
                "number": 40,
                "state": "open",
                "draft": False,
                "title": "chore: deps",
                "body": "",
                "assignees": [],
                "base": {"ref": "main", "sha": "sha-main"},
                "head": {"ref": "chore/deps", "sha": "sha-deps"},
            }
            rc_non_epic = gov.main(
                [
                    "validate-pr",
                    "--repo",
                    self.REPO,
                    "--pr",
                    "40",
                    "--allow-non-epic-prs",
                ]
            )
            self.assertEqual(rc_non_epic, 0)

    # --- Development Branch / PR Linking & Strict Assignee Validation ---

    def test_validate_assignees_rejects_empty_none_and_malformed_entries(self) -> None:
        for bad in (
            {"assignees": []},
            {"assignees": None},
            {"assignees": [{}]},
            {"assignees": [{"login": ""}]},
            {"assignees": [{"login": "   "}]},
            {"assignees": [""]},
            {},
        ):
            with (
                self.subTest(resource=bad),
                self.assertRaisesRegex(
                    gov.GovernanceError, "must have at least one assignee"
                ),
            ):
                gov.validate_assignees(bad, "Sub-issue", 2, require_assignee=True)

        # Valid assignees list and singular assignee fallback pass cleanly
        gov.validate_assignees(
            {"assignees": [{"login": "default-owner"}]}, "Sub-issue", 2
        )
        gov.validate_assignees(
            {"assignee": {"login": "fallback-user"}}, "Pull request", 10
        )

    def test_validate_pr_enforces_development_link_for_leaf_and_final_prs(self) -> None:
        # 1. Leaf PR with NO Development link (neither linkedBranches nor PR ref) fails
        client = self._seed_standard_epic()
        client.dev_links[2] = {"branches": [], "pull_requests": []}
        with self.assertRaisesRegex(
            gov.GovernanceError,
            r"Sub-issue #2 is not linked to PR #10 \(branch 'issue/2-first-task'\) in its GitHub Development",
        ):
            gov.cmd_validate_pr(
                client,  # type: ignore[arg-type]
                self.REPO,
                10,
                "main",
                retry_delay_s=0.0,
            )
        # Bypassable with require_dev_link=False (--no-require-dev-link)
        self.assertEqual(
            gov.cmd_validate_pr(
                client,  # type: ignore[arg-type]
                self.REPO,
                10,
                "main",
                require_dev_link=False,
                retry_delay_s=0.0,
            ),
            0,
        )

        # 2. Leaf PR passes when GitHub promotes linkedBranch to closedByPullRequestsReferences
        client = self._seed_standard_epic()
        client.dev_links[2] = {"branches": [], "pull_requests": []}
        client.add_dev_pr(2, 10, head_ref="issue/2-first-task", state="OPEN")
        self.assertEqual(
            gov.cmd_validate_pr(
                client,  # type: ignore[arg-type]
                self.REPO,
                10,
                "main",
                retry_delay_s=0.0,
            ),
            0,
        )

        # 3. Leaf PR retries brief post-PR-create race and passes once linked
        client = self._seed_standard_epic()
        client.dev_links[2] = {"branches": [], "pull_requests": []}
        client.dev_link_sequences[2] = [
            {"branches": [], "pull_requests": []},
            {
                "branches": set(),
                "pull_requests": {10},
                "pull_request_head_refs": {"issue/2-first-task"},
            },
        ]
        self.assertEqual(
            gov.cmd_validate_pr(
                client,  # type: ignore[arg-type]
                self.REPO,
                10,
                "main",
                retry_delay_s=0.0,
            ),
            0,
        )
        self.assertEqual(client.issue_calls[("get_issue_development_links", 2)], 2)

        # 4. Final integration PR rejects unlinked super-issue and passes when linked
        client = self._seed_standard_epic()
        for num in (2, 3, 4):
            client.issues[num]["state"] = "closed"
        self._add_final_pr(
            client, pr_num=15, ahead_by=3, behind_by=0, link_dev_pr=False
        )
        client.dev_links[1] = {"branches": [], "pull_requests": []}
        with self.assertRaisesRegex(
            gov.GovernanceError,
            r"Super-issue #1 is not linked to PR #15 \(branch 'epic/1-ci-governance'\) in its GitHub Development",
        ):
            gov.cmd_validate_pr(
                client,  # type: ignore[arg-type]
                self.REPO,
                15,
                "main",
                retry_delay_s=0.0,
            )
        client.add_dev_pr(1, 15, head_ref="epic/1-ci-governance", state="OPEN")
        self.assertEqual(
            gov.cmd_validate_pr(
                client,  # type: ignore[arg-type]
                self.REPO,
                15,
                "main",
                retry_delay_s=0.0,
            ),
            0,
        )

    def test_enforce_issues_validates_active_sub_issue_branch_development_links(self) -> None:
        # 1. Open sub-issue with live issue/2-first-task branch NOT linked in Development -> fails
        client = self._seed_standard_epic()
        client.dev_links[2] = {"branches": [], "pull_requests": []}
        with self.assertRaisesRegex(
            gov.GovernanceError,
            r"Sub-issue #2 is not linked to branch 'issue/2-first-task' in its GitHub Development",
        ):
            gov.cmd_enforce_issues(
                client,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )

        # Bypassable with require_dev_link=False (--no-require-dev-link)
        self.assertEqual(
            gov.cmd_enforce_issues(
                client,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
                require_dev_link=False,
            ),
            0,
        )

        # 2. Passes when linked via closedByPullRequestsReferences headRefName
        client.add_dev_pr(2, 10, head_ref="issue/2-first-task", state="OPEN")
        self.assertEqual(
            gov.cmd_enforce_issues(
                client,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            ),
            0,
        )

        # 3. Issues with NO remote epic/* or issue/* branches make zero GraphQL dev-link calls
        client_no_branches = self._seed_standard_epic()
        del client_no_branches.branches["epic/1-ci-governance"]
        del client_no_branches.branches["issue/2-first-task"]
        client_no_branches.dev_links[1] = {"branches": [], "pull_requests": []}
        client_no_branches.dev_links[2] = {"branches": [], "pull_requests": []}
        self.assertEqual(
            gov.cmd_enforce_issues(
                client_no_branches,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            ),
            0,
        )
        self.assertEqual(client_no_branches.call_counts["list_matching_refs"], 2)
        self.assertEqual(
            client_no_branches.call_counts["get_issue_development_links"], 0
        )

    def test_github_client_graphql_url_dev_links_and_matching_refs(self) -> None:
        # GraphQL URL derivation for github.com, GHES /api/v3, env defaults, and explicit override
        with mock.patch.dict(
            os.environ,
            {
                "GITHUB_API_URL": "https://api.github.com",
                "GITHUB_GRAPHQL_URL": "https://env.example.com/graphql/",
            },
            clear=False,
        ):
            c_env = gov.GitHubClient(token="t")
            self.assertEqual(c_env.graphql_url, "https://env.example.com/graphql")

            c_empty_api = gov.GitHubClient(token="t", api_url="")
            self.assertEqual(c_empty_api.api_url, "https://api.github.com")
            self.assertEqual(c_empty_api.graphql_url, "https://env.example.com/graphql")

            c_pub = gov.GitHubClient(token="t", api_url="https://api.github.com")
            self.assertEqual(c_pub.graphql_url, "https://api.github.com/graphql")

            c_ghes = gov.GitHubClient(
                token="t", api_url="https://ghes.example.com/api/v3"
            )
            self.assertEqual(c_ghes.graphql_url, "https://ghes.example.com/api/graphql")

            c_explicit = gov.GitHubClient(
                token="t",
                api_url="https://ghes.example.com/api/v3",
                graphql_url="https://custom.example.com/graphql/",
            )
            self.assertEqual(
                c_explicit.graphql_url, "https://custom.example.com/graphql"
            )

        # get_issue_development_links queries first: 100 + includeClosedPrs: true and parses sets
        gql_ok = _FakeHTTPResponse(
            {
                "data": {
                    "repository": {
                        "issue": {
                            "linkedBranches": {
                                "nodes": [
                                    {"id": "LB1", "ref": None},
                                    {"id": "LB2", "ref": {"name": "issue/2-task"}},
                                ]
                            },
                            "closedByPullRequestsReferences": {
                                "nodes": [
                                    {
                                        "number": 10,
                                        "state": "OPEN",
                                        "headRefName": "issue/2-task",
                                    },
                                    {
                                        "number": 11,
                                        "state": "MERGED",
                                        "headRefName": "issue/2-part-two",
                                    },
                                ]
                            },
                        }
                    }
                }
            }
        )
        with mock.patch("urllib.request.urlopen", return_value=gql_ok) as mock_open:
            links = c_pub.get_issue_development_links("o/r", 2)
        sent_req = mock_open.call_args[0][0]
        sent_payload = json.loads(sent_req.data.decode("utf-8"))
        self.assertIn("linkedBranches(first: 100)", sent_payload["query"])
        self.assertIn(
            "closedByPullRequestsReferences(first: 100, includeClosedPrs: true)",
            sent_payload["query"],
        )
        self.assertIn("headRefName", sent_payload["query"])
        self.assertIn("state", sent_payload["query"])
        self.assertEqual(links["branches"], {"issue/2-task"})
        self.assertEqual(links["pull_requests"], {10, 11})
        self.assertEqual(
            links["pull_request_head_refs"], {"issue/2-task", "issue/2-part-two"}
        )

        # GraphQL error array raises GovernanceError
        gql_err = _FakeHTTPResponse({"errors": [{"message": "forbidden"}]})
        with (
            mock.patch("urllib.request.urlopen", return_value=gql_err),
            self.assertRaisesRegex(gov.GovernanceError, "GraphQL query failed"),
        ):
            c_pub.get_issue_development_links("o/r", 2)

        # list_matching_refs gracefully handles 404/409 and returns refs on 200
        for code in (404, 409):
            err = urllib.error.HTTPError(
                "https://api.github.com/repos/o/r/git/matching-refs/heads/issue/",
                code,
                "Not Found",
                hdrs={},  # type: ignore[arg-type]
                fp=io.BytesIO(b'{"message":"empty"}'),
            )
            with mock.patch("urllib.request.urlopen", side_effect=err):
                self.assertEqual(c_pub.list_matching_refs("o/r", "heads/issue/"), [])

        refs_ok = _FakeHTTPResponse(
            [{"ref": "refs/heads/issue/2-task", "object": {"sha": "abc"}}]
        )
        with mock.patch("urllib.request.urlopen", return_value=refs_ok):
            self.assertEqual(
                c_pub.list_matching_refs("o/r", "heads/issue/")[0]["ref"],
                "refs/heads/issue/2-task",
            )

    def test_cli_main_no_require_dev_link_flag(self) -> None:
        client = self._seed_standard_epic()
        client.dev_links[2] = {"branches": [], "pull_requests": []}
        with (
            mock.patch.object(gov, "resolve_github_token", return_value="tok"),
            mock.patch.object(gov, "GitHubClient", return_value=client),
            mock.patch.object(gov.time, "sleep", return_value=None),
        ):
            err_buf = io.StringIO()
            with mock.patch("sys.stderr", err_buf):
                rc_fail = gov.main(
                    ["validate-pr", "--repo", self.REPO, "--pr", "10"]
                )
            self.assertEqual(rc_fail, 1)
            self.assertIn("GitHub Development", err_buf.getvalue())

            rc_ok = gov.main(
                [
                    "validate-pr",
                    "--repo",
                    self.REPO,
                    "--pr",
                    "10",
                    "--no-require-dev-link",
                ]
            )
            self.assertEqual(rc_ok, 0)

            rc_issues_ok = gov.main(
                [
                    "enforce-issues",
                    "--repo",
                    self.REPO,
                    "--event-name",
                    "workflow_dispatch",
                    "--no-require-dev-link",
                ]
            )
            self.assertEqual(rc_issues_ok, 0)

    # --- Phase 2: Super-Issue blocked-by All Sub-Issues ---

    def test_super_blocked_by_all_sub_issues_enforcement_and_opt_out(self) -> None:
        # Missing one sub-issue (#4) fails enforce-issues, leaf PR, and final PR
        client = self._seed_standard_epic()
        client.blocked_by[1] = [client.issues[2], client.issues[3]]
        with self.assertRaisesRegex(
            gov.GovernanceError,
            r"Super-issue #1 must be blocked-by all of its sub-issues; "
            r"missing blocked_by link\(s\) for #4.*sync-super-blockers 1",
        ):
            gov.cmd_enforce_issues(
                client,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )
        with self.assertRaisesRegex(
            gov.GovernanceError,
            r"missing blocked_by link\(s\) for #4.*sync-super-blockers 1",
        ):
            gov.cmd_validate_pr(
                client,  # type: ignore[arg-type]
                self.REPO,
                10,
                "main",
                retry_delay_s=0.0,
            )

        # Final integration PR also rejects missing super blocked_by link
        client_final = self._seed_standard_epic()
        for num in (2, 3, 4):
            client_final.issues[num]["state"] = "closed"
        client_final.blocked_by[1] = [client_final.issues[2], client_final.issues[3]]
        self._add_final_pr(client_final, pr_num=15, ahead_by=3, behind_by=0)
        with self.assertRaisesRegex(
            gov.GovernanceError,
            r"missing blocked_by link\(s\) for #4.*sync-super-blockers 1",
        ):
            gov.cmd_validate_pr(
                client_final,  # type: ignore[arg-type]
                self.REPO,
                15,
                "main",
                retry_delay_s=0.0,
            )

        # Missing ALL sub-issues names #2, #3, #4
        client_none = self._seed_standard_epic(with_super_blockers=False)
        with self.assertRaisesRegex(
            gov.GovernanceError,
            r"missing blocked_by link\(s\) for #2, #3, #4",
        ):
            gov.cmd_enforce_issues(
                client_none,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )

        # CLI opt-out (--no-require-super-blocked-by) & no-op alias (--require-super-blocked-by)
        with (
            mock.patch.object(gov, "resolve_github_token", return_value="tok"),
            mock.patch.object(gov, "GitHubClient", return_value=client_none),
        ):
            err_buf = io.StringIO()
            with mock.patch("sys.stderr", err_buf):
                rc_default_fail = gov.main(
                    [
                        "enforce-issues",
                        "--repo",
                        self.REPO,
                        "--event-name",
                        "workflow_dispatch",
                        "--require-super-blocked-by",
                    ]
                )
            self.assertEqual(rc_default_fail, 1)
            self.assertIn("sync-super-blockers 1", err_buf.getvalue())

            self.assertEqual(
                gov.main(
                    [
                        "enforce-issues",
                        "--repo",
                        self.REPO,
                        "--event-name",
                        "workflow_dispatch",
                        "--no-require-super-blocked-by",
                    ]
                ),
                0,
            )
            self.assertEqual(
                gov.main(
                    [
                        "validate-pr",
                        "--repo",
                        self.REPO,
                        "--pr",
                        "10",
                        "--no-require-super-blocked-by",
                    ]
                ),
                0,
            )

    def test_super_blocked_by_retry_on_issues_event_and_validate_sub_issue(self) -> None:
        # 1. Direct validate_sub_issue checks sub_num in parent.blocked_by
        client_direct = self._seed_standard_epic()
        client_direct.blocked_by[1] = [client_direct.issues[3], client_direct.issues[4]]
        with self.assertRaisesRegex(
            gov.GovernanceError,
            r"Super-issue #1 must be blocked-by all of its sub-issues; "
            r"missing blocked_by link\(s\) for #2.*sync-super-blockers 1",
        ):
            gov.validate_sub_issue(
                client_direct,  # type: ignore[arg-type]
                self.REPO,
                2,
                retry_delay_s=0.0,
            )
        gov.validate_sub_issue(
            client_direct,  # type: ignore[arg-type]
            self.REPO,
            2,
            require_super_blocked_by=False,
            retry_delay_s=0.0,
        )

        # 2. Sub-issue `issues` event retries blocked_by link via invalidate_blocked_by
        client_sub_retry = self._seed_standard_epic()
        full_blockers = [
            client_sub_retry.issues[2],
            client_sub_retry.issues[3],
            client_sub_retry.issues[4],
        ]
        partial_blockers = [client_sub_retry.issues[3], client_sub_retry.issues[4]]
        client_sub_retry.blocked_by_sequences[1] = [
            partial_blockers,
            partial_blockers,
            full_blockers,
        ]
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as fp:
            json.dump({"action": "opened", "issue": {"number": 2}}, fp)
            event_path = fp.name
        try:
            rc = gov.cmd_enforce_issues(
                client_sub_retry,  # type: ignore[arg-type]
                self.REPO,
                "issues",
                event_path,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )
            self.assertEqual(rc, 0)
            self.assertEqual(client_sub_retry.issue_calls[("list_blocked_by", 1)], 3)
        finally:
            Path(event_path).unlink(missing_ok=True)

        # 3. Super-issue `issues` event retries blocked_by link and stops once satisfied
        client_super_retry = self._seed_standard_epic()
        client_super_retry.blocked_by_sequences[1] = [
            [client_super_retry.issues[2], client_super_retry.issues[3]],
            [
                client_super_retry.issues[2],
                client_super_retry.issues[3],
                client_super_retry.issues[4],
            ],
        ]
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as fp:
            json.dump({"action": "edited", "issue": {"number": 1}}, fp)
            event_path = fp.name
        try:
            rc = gov.cmd_enforce_issues(
                client_super_retry,  # type: ignore[arg-type]
                self.REPO,
                "issues",
                event_path,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )
            self.assertEqual(rc, 0)
            self.assertEqual(client_super_retry.issue_calls[("list_blocked_by", 1)], 2)
        finally:
            Path(event_path).unlink(missing_ok=True)

        # 4. Trigger issue missing blocker permanently retries exactly 6 times (no double retry)
        client_exhaust = self._seed_standard_epic()
        client_exhaust.blocked_by[1] = [
            client_exhaust.issues[3],
            client_exhaust.issues[4],
        ]
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as fp:
            json.dump({"action": "opened", "issue": {"number": 2}}, fp)
            event_path = fp.name
        try:
            with self.assertRaisesRegex(gov.GovernanceError, r"missing blocked_by link\(s\) for #2"):
                gov.cmd_enforce_issues(
                    client_exhaust,  # type: ignore[arg-type]
                    self.REPO,
                    "issues",
                    event_path,
                    rerun_open_prs=False,
                    retry_delay_s=0.0,
                )
            self.assertEqual(client_exhaust.issue_calls[("list_blocked_by", 1)], 6)
        finally:
            Path(event_path).unlink(missing_ok=True)

        # 5. Non-trigger open super-issue missing blocker makes only 1 attempt
        client_non_trigger = self._seed_standard_epic()
        client_non_trigger.add_issue(make_issue(99, ["documentation"]))
        client_non_trigger.blocked_by[1] = [
            client_non_trigger.issues[2],
            client_non_trigger.issues[3],
        ]
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as fp:
            json.dump({"action": "edited", "issue": {"number": 99}}, fp)
            event_path = fp.name
        try:
            with self.assertRaisesRegex(gov.GovernanceError, r"missing blocked_by link\(s\) for #4"):
                gov.cmd_enforce_issues(
                    client_non_trigger,  # type: ignore[arg-type]
                    self.REPO,
                    "issues",
                    event_path,
                    rerun_open_prs=False,
                    retry_delay_s=0.0,
                )
            self.assertEqual(client_non_trigger.issue_calls[("list_blocked_by", 1)], 1)
        finally:
            Path(event_path).unlink(missing_ok=True)

    def test_super_blocked_by_ignores_cross_repo_sub_issues_and_final_pr_blocks_open_blockers(
        self,
    ) -> None:
        # Cross-repo sub-issue is ignored for same-repo super blocked_by check
        client = self._seed_standard_epic()
        cross_repo_sub = make_issue(
            77,
            [],
            state="open",
            repository_url="https://api.github.com/repos/other-org/other-repo",
        )
        client.add_issue(cross_repo_sub, parent_num=1)
        # Note: cross_repo_sub is NOT added to client.blocked_by[1]
        self.assertEqual(
            gov.cmd_enforce_issues(
                client,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            ),
            0,
        )
        self.assertEqual(
            gov.cmd_validate_pr(
                client,  # type: ignore[arg-type]
                self.REPO,
                10,
                "main",
                retry_delay_s=0.0,
            ),
            0,
        )

        # Final integration PR blocks when super-issue has ANY open blocker (external or cross-repo)
        client_final = self._seed_standard_epic()
        for num in (2, 3, 4):
            client_final.issues[num]["state"] = "closed"
        self._add_final_pr(client_final, pr_num=15, ahead_by=3, behind_by=0)
        ext_blocker = make_issue(99, ["bug"], state="open")
        xrepo_blocker = make_issue(
            77,
            [],
            state="open",
            repository_url="https://api.github.com/repos/other-org/other-repo",
        )
        client_final.add_blocked_by(1, ext_blocker)
        client_final.add_blocked_by(1, xrepo_blocker)
        with self.assertRaisesRegex(
            gov.GovernanceError,
            r"super-issue #1 is blocked by open issue\(s\): #99, other-org/other-repo#77",
        ):
            gov.cmd_validate_pr(
                client_final,  # type: ignore[arg-type]
                self.REPO,
                15,
                "main",
                retry_delay_s=0.0,
            )

        # Closing those blockers allows final integration PR to pass
        ext_blocker["state"] = "closed"
        xrepo_blocker["state"] = "closed"
        self.assertEqual(
            gov.cmd_validate_pr(
                client_final,  # type: ignore[arg-type]
                self.REPO,
                15,
                "main",
                retry_delay_s=0.0,
            ),
            0,
        )

    def test_enforce_issues_zero_sub_issues_creation_window_vs_audit(self) -> None:
        client = FakeGitHubClient()
        client.add_issue(
            make_issue(1, ["super-issue", "epic-esque", "wow"], issue_type="Feature")
        )
        client.branches["epic/1-fresh-epic"] = "sha-epic"
        client.add_dev_branch(1, "epic/1-fresh-epic")

        # 1. `issues` event preserves Phase 1 create-super creation window before add-sub runs
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as fp:
            json.dump({"action": "opened", "issue": {"number": 1}}, fp)
            event_path = fp.name
        try:
            self.assertEqual(
                gov.cmd_enforce_issues(
                    client,  # type: ignore[arg-type]
                    self.REPO,
                    "issues",
                    event_path,
                    rerun_open_prs=False,
                    retry_delay_s=0.0,
                ),
                0,
            )
            # Explicitly passing require_sub_issues=True rejects 0 sub-issues even on `issues`
            with self.assertRaisesRegex(
                gov.GovernanceError,
                r"must own at least one sub-issue and be blocked-by its sub-issue\(s\)",
            ):
                gov.cmd_enforce_issues(
                    client,  # type: ignore[arg-type]
                    self.REPO,
                    "issues",
                    event_path,
                    rerun_open_prs=False,
                    require_sub_issues=True,
                    retry_delay_s=0.0,
                )
        finally:
            Path(event_path).unlink(missing_ok=True)

        # 2. `schedule` and `workflow_dispatch` audits reject open super-issue with 0 sub-issues
        for audit_event in ("schedule", "workflow_dispatch"):
            with (
                self.subTest(event_name=audit_event),
                self.assertRaisesRegex(
                    gov.GovernanceError,
                    r"must own at least one sub-issue and be blocked-by its sub-issue\(s\).*sync-super-blockers 1",
                ),
            ):
                gov.cmd_enforce_issues(
                    client,  # type: ignore[arg-type]
                    self.REPO,
                    audit_event,
                    None,
                    rerun_open_prs=False,
                    retry_delay_s=0.0,
                )

        # 3. `--no-require-sub-issues` opt-out allows 0-sub-issue audit when requested
        with (
            mock.patch.object(gov, "resolve_github_token", return_value="tok"),
            mock.patch.object(gov, "GitHubClient", return_value=client),
        ):
            self.assertEqual(
                gov.main(
                    [
                        "enforce-issues",
                        "--repo",
                        self.REPO,
                        "--event-name",
                        "workflow_dispatch",
                        "--no-require-sub-issues",
                    ]
                ),
                0,
            )

    # --- Phase 2: Hardened Development Setting Checks ---

    def test_development_link_pr_cannot_be_masked_by_linked_branch_or_other_pr(self) -> None:
        # 1. Leaf PR #10 with linkedBranch ONLY (and even another PR #99) MUST FAIL
        client = self._seed_standard_epic(with_dev_prs=False)
        client.add_dev_pr(2, 99, head_ref="issue/2-first-task", state="OPEN")
        with self.assertRaisesRegex(
            gov.GovernanceError,
            r"Sub-issue #2 is not linked to PR #10 \(branch 'issue/2-first-task'\)",
        ):
            gov.cmd_validate_pr(
                client,  # type: ignore[arg-type]
                self.REPO,
                10,
                "main",
                retry_delay_s=0.0,
            )

        # Linking PR #10 explicitly passes
        client.add_dev_pr(2, 10, head_ref="issue/2-first-task", state="OPEN")
        self.assertEqual(
            gov.cmd_validate_pr(
                client,  # type: ignore[arg-type]
                self.REPO,
                10,
                "main",
                retry_delay_s=0.0,
            ),
            0,
        )

        # 2. Final integration PR #15 with linkedBranch ONLY (and other PR #88) MUST FAIL
        client_final = self._seed_standard_epic()
        for num in (2, 3, 4):
            client_final.issues[num]["state"] = "closed"
        self._add_final_pr(
            client_final, pr_num=15, ahead_by=3, behind_by=0, link_dev_pr=False
        )
        client_final.add_dev_pr(1, 88, head_ref="epic/1-ci-governance", state="OPEN")
        with self.assertRaisesRegex(
            gov.GovernanceError,
            r"Super-issue #1 is not linked to PR #15 \(branch 'epic/1-ci-governance'\)",
        ):
            gov.cmd_validate_pr(
                client_final,  # type: ignore[arg-type]
                self.REPO,
                15,
                "main",
                retry_delay_s=0.0,
            )
        client_final.add_dev_pr(1, 15, head_ref="epic/1-ci-governance", state="OPEN")
        self.assertEqual(
            gov.cmd_validate_pr(
                client_final,  # type: ignore[arg-type]
                self.REPO,
                15,
                "main",
                retry_delay_s=0.0,
            ),
            0,
        )

        # 3. is_branch_or_pr_linked handles both set-based and legacy dict-list payloads
        set_payload = {
            "branches": {"issue/2-a"},
            "pull_requests": {10},
            "pull_request_head_refs": {"issue/2-b"},
        }
        self.assertTrue(gov.is_branch_or_pr_linked(set_payload, "issue/2-a", pr_number=None))
        self.assertTrue(gov.is_branch_or_pr_linked(set_payload, "issue/2-b", pr_number=None))
        self.assertFalse(gov.is_branch_or_pr_linked(set_payload, "issue/2-c", pr_number=None))
        self.assertTrue(gov.is_branch_or_pr_linked(set_payload, "issue/2-a", pr_number=10))
        self.assertFalse(gov.is_branch_or_pr_linked(set_payload, "issue/2-a", pr_number=11))

        legacy_payload = {
            "branches": ["issue/2-a"],
            "pull_requests": [{"number": 10, "state": "OPEN", "headRefName": "issue/2-b"}],
        }
        self.assertTrue(gov.is_branch_or_pr_linked(legacy_payload, "issue/2-b", pr_number=None))
        self.assertTrue(gov.is_branch_or_pr_linked(legacy_payload, "issue/2-a", pr_number=10))
        self.assertFalse(gov.is_branch_or_pr_linked(legacy_payload, "issue/2-a", pr_number=11))

    def test_development_link_multi_branch_sub_issue_and_active_epic_branch(self) -> None:
        # 1. Sub-issue #2 with TWO active branches where second branch is unlinked fails BOTH
        #    enforce-issues and validate-pr (leaf PR #10)
        client = self._seed_standard_epic()
        client.branches["issue/2-second-part"] = "sha-leaf-2b"
        with self.assertRaisesRegex(
            gov.GovernanceError,
            r"Sub-issue #2 is not linked to branch 'issue/2-second-part' in its GitHub Development",
        ):
            gov.cmd_enforce_issues(
                client,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )
        with self.assertRaisesRegex(
            gov.GovernanceError,
            r"Sub-issue #2 is not linked to branch 'issue/2-second-part' in its GitHub Development",
        ):
            gov.cmd_validate_pr(
                client,  # type: ignore[arg-type]
                self.REPO,
                10,
                "main",
                retry_delay_s=0.0,
            )

        # Linking second branch via promoted PR headRefName passes BOTH enforce-issues & leaf PR
        client.add_dev_pr(2, 11, head_ref="issue/2-second-part", state="OPEN")
        self.assertEqual(
            gov.cmd_enforce_issues(
                client,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            ),
            0,
        )
        self.assertEqual(
            gov.cmd_validate_pr(
                client,  # type: ignore[arg-type]
                self.REPO,
                10,
                "main",
                retry_delay_s=0.0,
            ),
            0,
        )

        # 2. Active `epic/1-*` branch on super-issue checked in enforce-issues
        client_epic = self._seed_standard_epic()
        client_epic.dev_links[1] = {"branches": [], "pull_requests": []}
        with self.assertRaisesRegex(
            gov.GovernanceError,
            r"Super-issue #1 is not linked to branch 'epic/1-ci-governance' in its GitHub Development",
        ):
            gov.cmd_enforce_issues(
                client_epic,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )
        # Passes when promoted to linked PR headRefName (linkedBranches empty)
        client_epic.add_dev_pr(1, 15, head_ref="epic/1-ci-governance", state="OPEN")
        self.assertEqual(
            gov.cmd_enforce_issues(
                client_epic,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            ),
            0,
        )

    # --- Phase 2: Mandatory Issue Type Default ON & Repo-Enabled Types ---

    def test_issue_type_default_on_opt_out_custom_enabled_and_rest_client(self) -> None:
        # 1. Default ON: unset Issue Type fails without passing require_issue_type=True
        client_unset = self._seed_standard_epic(with_types=False)
        with self.assertRaisesRegex(
            gov.GovernanceError, "Super-issue #1 must have a valid Issue Type"
        ):
            gov.cmd_enforce_issues(
                client_unset,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )
        with self.assertRaisesRegex(
            gov.GovernanceError, "Super-issue #1 must have a valid Issue Type"
        ):
            gov.cmd_validate_pr(
                client_unset,  # type: ignore[arg-type]
                self.REPO,
                10,
                "main",
                retry_delay_s=0.0,
            )

        # CLI defaults fail; `--no-require-issue-type` opts out cleanly
        with (
            mock.patch.object(gov, "resolve_github_token", return_value="tok"),
            mock.patch.object(gov, "GitHubClient", return_value=client_unset),
        ):
            err_buf = io.StringIO()
            with mock.patch("sys.stderr", err_buf):
                self.assertEqual(
                    gov.main(
                        [
                            "enforce-issues",
                            "--repo",
                            self.REPO,
                            "--event-name",
                            "workflow_dispatch",
                        ]
                    ),
                    1,
                )
            self.assertIn("valid Issue Type", err_buf.getvalue())
            self.assertEqual(
                gov.main(
                    [
                        "enforce-issues",
                        "--repo",
                        self.REPO,
                        "--event-name",
                        "workflow_dispatch",
                        "--no-require-issue-type",
                    ]
                ),
                0,
            )
            self.assertEqual(
                gov.main(
                    [
                        "validate-pr",
                        "--repo",
                        self.REPO,
                        "--pr",
                        "10",
                        "--no-require-issue-type",
                    ]
                ),
                0,
            )

        # 2. Custom enabled repo Issue Types accepted; disabled & wrong-case rejected
        client_custom = self._seed_standard_epic(with_types=True)
        client_custom.repo_issue_types = [
            {"name": "Epic", "is_enabled": True},
            {"name": "Spike", "is_enabled": True},
            {"name": "Deprecated", "is_enabled": False},
        ]
        client_custom.issues[1]["type"] = {"name": "Epic"}
        client_custom.issues[2]["type"] = {"name": "Spike"}
        client_custom.issues[3]["type"] = {"name": "Spike"}
        client_custom.issues[4]["type"] = {"name": "Spike"}
        self.assertEqual(
            gov.cmd_enforce_issues(
                client_custom,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            ),
            0,
        )
        # Disabled type rejected
        client_custom.issues[2]["type"] = {"name": "Deprecated"}
        with self.assertRaisesRegex(
            gov.GovernanceError, r"Sub-issue #2 must have a valid Issue Type in \['Epic', 'Spike'\]"
        ):
            gov.cmd_enforce_issues(
                client_custom,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )
        # Wrong-case custom type rejected
        client_custom.issues[2]["type"] = {"name": "spike"}
        with self.assertRaisesRegex(
            gov.GovernanceError, r"Sub-issue #2 must have a valid Issue Type in \['Epic', 'Spike'\]"
        ):
            gov.cmd_enforce_issues(
                client_custom,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )

        # 3. Zero enabled repo Issue Types fails closed with actionable settings guidance
        client_zero_types = self._seed_standard_epic(with_types=True)
        client_zero_types.repo_issue_types = [{"name": "Task", "is_enabled": False}]
        with self.assertRaisesRegex(
            gov.GovernanceError, r"no enabled GitHub Issue Types.*Settings -> Planning -> Issue types"
        ):
            gov.cmd_enforce_issues(
                client_zero_types,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            )

        # 4. GitHubClient.list_repo_issue_types REST pagination, is_enabled filter, 404/410 & 500
        rest_client = gov.GitHubClient(
            token="test-token", api_url="https://api.example.test"
        )
        page1 = _FakeHTTPResponse(
            [
                {"id": 1, "name": "Feature", "is_enabled": True},
                {"id": 2, "name": "Retired", "is_enabled": False},
            ],
            headers={
                "Link": '<https://api.example.test/repos/o/r/issue-types?per_page=100&page=2>; rel="next"'
            },
        )
        page2 = _FakeHTTPResponse([{"id": 3, "name": "Spike", "is_enabled": True}])
        with mock.patch("urllib.request.urlopen", side_effect=[page1, page2]) as mock_open:
            types = rest_client.list_repo_issue_types("o/r")
        self.assertEqual([t["name"] for t in (types or [])], ["Feature", "Spike"])
        self.assertEqual(mock_open.call_count, 2)

        for status_code in (404, 410):
            err = urllib.error.HTTPError(
                url="https://api.example.test/repos/o/r/issue-types",
                code=status_code,
                msg="Not Found",
                hdrs={},  # type: ignore[arg-type]
                fp=io.BytesIO(b'{"message":"unavailable"}'),
            )
            with mock.patch("urllib.request.urlopen", side_effect=err):
                self.assertIsNone(rest_client.list_repo_issue_types("o/r"))

        empty_resp = _FakeHTTPResponse([])
        with mock.patch("urllib.request.urlopen", return_value=empty_resp):
            self.assertEqual(rest_client.list_repo_issue_types("o/r"), [])

        err_500 = urllib.error.HTTPError(
            url="https://api.example.test/repos/o/r/issue-types",
            code=500,
            msg="Server Error",
            hdrs={},  # type: ignore[arg-type]
            fp=io.BytesIO(b"boom"),
        )
        with (
            mock.patch("urllib.request.urlopen", side_effect=err_500),
            self.assertRaisesRegex(gov.GovernanceError, "HTTP 500"),
        ):
            rest_client.list_repo_issue_types("o/r")

    # --- Phase 2: Assignees + assignedActors (Bot / Copilot Support) ---

    def test_validate_assignees_supports_assigned_actors_and_rejects_empty(self) -> None:
        # GraphQL assignedActors connection & list formats pass when assignees is empty
        gov.validate_assignees(
            {
                "assignees": [],
                "assignedActors": {"nodes": [{"login": "copilot-swe-agent[bot]"}]},
            },
            "Sub-issue",
            2,
        )
        gov.validate_assignees(
            {
                "assignees": [],
                "assignedActors": [{"login": "dependabot[bot]"}],
            },
            "Pull request",
            10,
        )

        # Empty/malformed assignedActors with empty assignees still fails
        for bad in (
            {"assignees": [], "assignedActors": {"nodes": []}},
            {"assignees": [], "assignedActors": {"nodes": [{"login": "   "}]}},
            {"assignees": [], "assignedActors": []},
        ):
            with (
                self.subTest(resource=bad),
                self.assertRaisesRegex(
                    gov.GovernanceError, "must have at least one assignee"
                ),
            ):
                gov.validate_assignees(bad, "Super-issue", 1)

        # End-to-end: bot assignedActors pass on super-issue, sub-issue, leaf PR, and final PR
        client = self._seed_standard_epic()
        client.issues[1]["assignees"] = []
        client.issues[1]["assignedActors"] = {
            "nodes": [{"login": "copilot-swe-agent[bot]"}]
        }
        client.issues[2]["assignees"] = []
        client.issues[2]["assignedActors"] = [{"login": "copilot-swe-agent[bot]"}]
        client.pulls[10]["assignees"] = []
        client.pulls[10]["assignedActors"] = {
            "nodes": [{"login": "copilot-swe-agent[bot]"}]
        }
        self.assertEqual(
            gov.cmd_enforce_issues(
                client,  # type: ignore[arg-type]
                self.REPO,
                "workflow_dispatch",
                None,
                rerun_open_prs=False,
                retry_delay_s=0.0,
            ),
            0,
        )
        self.assertEqual(
            gov.cmd_validate_pr(
                client,  # type: ignore[arg-type]
                self.REPO,
                10,
                "main",
                retry_delay_s=0.0,
            ),
            0,
        )

        for num in (2, 3, 4):
            client.issues[num]["state"] = "closed"
        self._add_final_pr(client, pr_num=15, ahead_by=3, behind_by=0, assignees=[])
        client.pulls[15]["assignedActors"] = {
            "nodes": [{"login": "copilot-swe-agent[bot]"}]
        }
        self.assertEqual(
            gov.cmd_validate_pr(
                client,  # type: ignore[arg-type]
                self.REPO,
                15,
                "main",
                retry_delay_s=0.0,
            ),
            0,
        )


if __name__ == "__main__":
    unittest.main()
