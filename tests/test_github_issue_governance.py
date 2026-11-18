#!/usr/bin/env python3
"""Unit tests for tools/github_issue_governance.py using Python stdlib unittest."""

from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any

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
) -> dict[str, Any]:
    """Build a synthetic GitHub issue dictionary."""
    return {
        "number": number,
        "state": state,
        "created_at": created_at,
        "body": body,
        "labels": [{"name": name} for name in labels],
    }


class FakeGitHubClient:
    """In-memory mock implementing the GitHubClient interface used by governance."""

    def __init__(self) -> None:
        self.issues: dict[int, dict[str, Any]] = {}
        self.parents: dict[int, int | None] = {}
        self.parent_sequences: dict[int, list[int | None]] = {}
        self.children: dict[int, list[int]] = {}
        self.pulls: dict[int, dict[str, Any]] = {}
        self.branches: dict[str, str] = {"main": "sha-main"}
        self.comparisons: dict[tuple[str, str], dict[str, Any]] = {}
        self.pr_runs: list[dict[str, Any]] = []
        self.rerun_calls: list[int] = []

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

    def get_issue(self, repo: str, number: int) -> dict[str, Any]:
        return self.issues[number]

    def list_open_issues(self, repo: str) -> list[dict[str, Any]]:
        return [i for i in self.issues.values() if i.get("state") == "open"]

    def get_issue_parent(self, repo: str, number: int) -> dict[str, Any] | None:
        seq = self.parent_sequences.get(number)
        if seq:
            parent_num = seq.pop(0)
            return self.issues[parent_num] if parent_num is not None else None
        parent_num = self.parents.get(number)
        return self.issues[parent_num] if parent_num is not None else None

    def list_sub_issues(self, repo: str, number: int) -> list[dict[str, Any]]:
        return [self.issues[child_num] for child_num in self.children.get(number, [])]

    def get_pull_request(self, repo: str, number: int) -> dict[str, Any]:
        return self.pulls[number]

    def list_open_pulls(self, repo: str) -> list[dict[str, Any]]:
        return [p for p in self.pulls.values() if p.get("state") == "open"]

    def get_branch_sha(self, repo: str, branch: str) -> str:
        return self.branches[branch]

    def compare_commits(self, repo: str, base_sha: str, head_sha: str) -> dict[str, Any]:
        return self.comparisons[(base_sha, head_sha)]

    def list_pr_workflow_runs(self, repo: str) -> list[dict[str, Any]]:
        return self.pr_runs

    def rerun_workflow_run(self, repo: str, run_id: int) -> None:
        self.rerun_calls.append(run_id)


class GovernanceTests(unittest.TestCase):
    """Comprehensive unit tests for issue hierarchy and FIFO PR gates."""

    REPO = "ncouture/github-epic"

    def _seed_standard_epic(self) -> FakeGitHubClient:
        client = FakeGitHubClient()
        client.add_issue(make_issue(1, ["super-issue", "epic-esque", "wow"]))
        client.add_issue(
            make_issue(
                2,
                ["sub-issue", "issue", "work", "P1"],
                created_at="2026-11-18T12:00:01Z",
                body="Super-Issue: #1\n\nFirst P1 task.",
            ),
            parent_num=1,
        )
        client.add_issue(
            make_issue(
                3,
                ["sub-issue", "issue", "work", "P1"],
                created_at="2026-11-18T12:00:02Z",
                body="Super-Issue: #1\n\nSecond P1 task.",
            ),
            parent_num=1,
        )
        client.add_issue(
            make_issue(
                4,
                ["sub-issue", "issue", "work", "P2"],
                created_at="2026-11-18T12:00:03Z",
                body="Super-Issue: #1\n\nP2 task.",
            ),
            parent_num=1,
        )
        client.branches["epic/1-ci-governance"] = "sha-epic"
        client.branches["issue/2-first-task"] = "sha-leaf-2"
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
            "base": {"ref": "epic/1-ci-governance", "sha": "sha-epic"},
            "head": {"ref": "issue/2-first-task", "sha": "sha-leaf-2"},
        }
        return client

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
        client.issues[2] = make_issue(2, ["sub-issue", "issue", "P1"], body="Super-Issue: #1")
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
            2, ["sub-issue", "issue", "work", "P1", "P2"], body="Super-Issue: #1"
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

    def test_enforce_issues_blocks_nested_sub_issue_from_both_parent_and_child(self) -> None:
        client = self._seed_standard_epic()
        client.add_issue(
            make_issue(
                5,
                ["sub-issue", "issue", "work", "P1"],
                created_at="2026-11-18T12:00:05Z",
                body="Super-Issue: #2",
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
        finally:
            Path(event_path).unlink(missing_ok=True)

    def test_enforce_issues_reruns_completed_open_pr_runs(self) -> None:
        client = self._seed_standard_epic()
        client.pr_runs = [
            {
                "id": 1001,
                "workflow_id": 77,
                "head_sha": "sha-leaf-2",
                "run_number": 1,
                "status": "completed",
            },
            {
                "id": 1002,
                "workflow_id": 77,
                "head_sha": "sha-leaf-2",
                "run_number": 2,
                "status": "completed",
            },
            {
                "id": 1003,
                "workflow_id": 88,
                "head_sha": "sha-leaf-2",
                "run_number": 1,
                "status": "in_progress",
            },
            {
                "id": 1004,
                "workflow_id": 77,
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
            "base": {"ref": "epic/1-ci-governance", "sha": "sha-epic"},
            "head": {"ref": "issue/3-second-task", "sha": "sha-leaf-3"},
        }
        with self.assertRaisesRegex(gov.GovernanceError, "Priority-FIFO gate violation"):
            gov.cmd_validate_pr(client, self.REPO, 11, "main")  # type: ignore[arg-type]

    def test_validate_pr_rejects_cross_tier_priority_even_if_p2_created_earlier(self) -> None:
        client = self._seed_standard_epic()
        # Make P2 (#4) have an EARLIER created_at timestamp than P1 (#2)
        client.issues[4]["created_at"] = "2026-11-18T11:00:00Z"
        client.branches["issue/4-p2-task"] = "sha-leaf-4"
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
            "base": {"ref": "epic/1-ci-governance", "sha": "sha-epic"},
            "head": {"ref": "issue/4-p2-task", "sha": "sha-leaf-4"},
        }
        with self.assertRaisesRegex(gov.GovernanceError, "Priority-FIFO gate violation"):
            gov.cmd_validate_pr(client, self.REPO, 12, "main")  # type: ignore[arg-type]

    def test_validate_pr_rejects_leaf_pr_targeting_main(self) -> None:
        client = self._seed_standard_epic()
        client.pulls[13] = {
            "number": 13,
            "state": "open",
            "draft": False,
            "title": "feat(core): direct to main (#2)",
            "body": "Super-Issue: #1\nImplements #2",
            "base": {"ref": "main", "sha": "sha-main"},
            "head": {"ref": "issue/2-first-task", "sha": "sha-leaf-2"},
        }
        with self.assertRaisesRegex(gov.GovernanceError, "Invariant 4"):
            gov.cmd_validate_pr(client, self.REPO, 13, "main")  # type: ignore[arg-type]

    def test_validate_pr_rejects_super_issue_with_zero_sub_issues(self) -> None:
        client = FakeGitHubClient()
        client.add_issue(make_issue(1, ["super-issue", "epic-esque", "wow"]))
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
            "base": {"ref": "main", "sha": "sha-main"},
            "head": {"ref": "epic/1-empty", "sha": "sha-epic"},
        }
        with self.assertRaisesRegex(gov.GovernanceError, "at least one sub-issue"):
            gov.cmd_validate_pr(client, self.REPO, 14, "main")  # type: ignore[arg-type]

    def test_validate_pr_final_integration_blocks_open_sub_issues_and_passes_when_closed(self) -> None:
        client = self._seed_standard_epic()
        client.comparisons[("sha-main", "sha-epic")] = {
            "status": "ahead",
            "ahead_by": 3,
            "behind_by": 0,
        }
        client.pulls[15] = {
            "number": 15,
            "state": "open",
            "draft": True,
            "title": "feat(governance): final integration (#1)",
            "body": "Super-Issue: #1\nCloses #1",
            "base": {"ref": "main", "sha": "sha-main"},
            "head": {"ref": "epic/1-ci-governance", "sha": "sha-epic"},
        }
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


if __name__ == "__main__":
    unittest.main()
