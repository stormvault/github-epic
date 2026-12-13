#!/usr/bin/env python3
"""GitHub Super-Issue & Priority-FIFO governance validator CLI.

Enforces the repository governance invariants for `github-epic`:
1. Super-issues carry `super-issue`, `epic-esque`, `wow` and >= 1 sub-issue on PRs.
2. Sub-issues carry `sub-issue`, `issue`, `work`, and exactly one `P<n>` (`P0..Pn`) label.
3. Strictly flat hierarchy (depth = 1): no sub-issues under sub-issues.
4. Fork-of-Main topology (`issue/*` -> `epic/*`, and `epic/*` -> `<default_branch>`).
5. Strict ascending `P0..Pn` priority (`P0` highest) and FIFO `created_at` execution order.
6. Auto-assignee enforcement (>= 1 assignee on governed issues & PRs by default).
7. Native `blocked_by` dependency guard on leaf PRs & intra-epic deadlock detection.
8. Optional GitHub Issue Type validation (`--require-issue-type`) and optional
   non-epic PR bypass (`--allow-non-epic-prs`).
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

SUPER_LABELS: frozenset[str] = frozenset({"super-issue", "epic-esque", "wow"})
SUB_LABELS: frozenset[str] = frozenset({"sub-issue", "issue", "work"})
VALID_ISSUE_TYPES: frozenset[str] = frozenset({"Task", "Bug", "Feature"})

PRIORITY_RE = re.compile(r"^P(0|[1-9][0-9]*)$")
EPIC_BRANCH_RE = re.compile(r"^epic/([1-9][0-9]*)-([a-z0-9]+(?:-[a-z0-9]+)*)$")
ISSUE_BRANCH_RE = re.compile(r"^issue/([1-9][0-9]*)-([a-z0-9]+(?:-[a-z0-9]+)*)$")

SUPER_REF_RE = re.compile(r"(?im)^Super-Issue:\s*#([1-9][0-9]*)\s*$")
IMPL_REF_RE = re.compile(r"(?im)^Implements:?\s*#([1-9][0-9]*)\s*$")
CLOSES_REF_RE = re.compile(r"(?im)^Closes:?\s*#([1-9][0-9]*)\s*$")
LINK_NEXT_RE = re.compile(r'<([^>]+)>;\s*rel="next"')


class GovernanceError(Exception):
    """Raised when a governance invariant or GitHub API call fails."""


def resolve_github_token() -> str:
    """Resolve a GitHub API token from environment or `gh auth token`."""
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    if token:
        return token.strip()
    try:
        proc = subprocess.run(
            ["gh", "auth", "token"],
            check=True,
            capture_output=True,
            text=True,
        )
    except (OSError, subprocess.CalledProcessError) as exc:
        raise GovernanceError(
            "No GITHUB_TOKEN/GH_TOKEN set and `gh auth token` failed."
        ) from exc
    token = proc.stdout.strip()
    if not token:
        raise GovernanceError("Resolved GitHub token is empty.")
    return token


class GitHubClient:
    """Minimal Python stdlib REST client for the GitHub API."""

    def __init__(self, token: str, api_url: str | None = None) -> None:
        self.token = token
        base = api_url or os.environ.get("GITHUB_API_URL") or "https://api.github.com"
        self.api_url = base.rstrip("/")

    def request_json(
        self,
        method: str,
        path_or_url: str,
        payload: dict[str, Any] | None = None,
        allow_404: bool = False,
        allow_statuses: tuple[int, ...] = (),
    ) -> tuple[Any, dict[str, str]]:
        """Execute an authenticated JSON HTTP request against GitHub REST API."""
        url = (
            path_or_url
            if path_or_url.startswith(("https://", "http://"))
            else f"{self.api_url}{path_or_url}"
        )
        headers = {
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {self.token}",
            "User-Agent": "github-epic-governance/1.0",
            "X-GitHub-Api-Version": "2022-11-28",
        }
        body_bytes: bytes | None = None
        if payload is not None:
            headers["Content-Type"] = "application/json"
            body_bytes = json.dumps(payload).encode("utf-8")

        req = urllib.request.Request(url, data=body_bytes, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                raw = resp.read().decode("utf-8").strip()
                resp_headers = {k.lower(): v for k, v in resp.headers.items()}
                parsed = json.loads(raw) if raw else None
                return parsed, resp_headers
        except urllib.error.HTTPError as exc:
            err_body = exc.read().decode("utf-8", errors="replace")
            if (allow_404 and exc.code == 404) or exc.code in allow_statuses:
                return None, {}
            raise GovernanceError(
                f"GitHub API {method} {url} failed with HTTP {exc.code}: {err_body}"
            ) from exc
        except urllib.error.URLError as exc:
            raise GovernanceError(
                f"GitHub API {method} {url} network error: {exc.reason}"
            ) from exc

    def paginate(
        self, path: str, allow_statuses: tuple[int, ...] = ()
    ) -> list[dict[str, Any]]:
        """Fetch all pages for a paginated GitHub REST endpoint returning a JSON list."""
        sep = "&" if "?" in path else "?"
        next_url: str | None = (
            path if "per_page=" in path else f"{path}{sep}per_page=100"
        )
        items: list[dict[str, Any]] = []
        while next_url:
            data, headers = self.request_json(
                "GET", next_url, allow_statuses=allow_statuses
            )
            if isinstance(data, list):
                items.extend(data)
            elif data is None and allow_statuses:
                break
            elif data is not None:
                raise GovernanceError(
                    f"Expected list response from {next_url}, got {type(data).__name__}."
                )
            match = LINK_NEXT_RE.search(headers.get("link", ""))
            next_url = match.group(1) if match else None
        return items

    def paginate_key(
        self, path: str, key: str, max_pages: int | None = None
    ) -> list[dict[str, Any]]:
        """Fetch paginated pages for an endpoint returning `{key: [...]}`."""
        sep = "&" if "?" in path else "?"
        next_url: str | None = (
            path if "per_page=" in path else f"{path}{sep}per_page=100"
        )
        items: list[dict[str, Any]] = []
        pages = 0
        while next_url:
            if max_pages is not None and pages >= max_pages:
                break
            data, headers = self.request_json("GET", next_url)
            pages += 1
            if isinstance(data, dict):
                page_items = data.get(key, [])
                if isinstance(page_items, list):
                    items.extend(page_items)
            elif data is not None:
                raise GovernanceError(
                    f"Expected dict response from {next_url}, got {type(data).__name__}."
                )
            match = LINK_NEXT_RE.search(headers.get("link", ""))
            next_url = match.group(1) if match else None
        return items

    def get_issue(self, repo: str, number: int) -> dict[str, Any]:
        data, _ = self.request_json("GET", f"/repos/{repo}/issues/{number}")
        return data

    def list_open_issues(self, repo: str) -> list[dict[str, Any]]:
        raw = self.paginate(f"/repos/{repo}/issues?state=open")
        return [item for item in raw if "pull_request" not in item]

    def get_issue_parent(self, repo: str, number: int) -> dict[str, Any] | None:
        data, _ = self.request_json(
            "GET", f"/repos/{repo}/issues/{number}/parent", allow_404=True
        )
        return data

    def list_sub_issues(self, repo: str, number: int) -> list[dict[str, Any]]:
        return self.paginate(f"/repos/{repo}/issues/{number}/sub_issues")

    def list_blocked_by(self, repo: str, number: int) -> list[dict[str, Any]]:
        """List issues blocking `#number` via native Issue Dependencies API.

        Gracefully returns `[]` on HTTP 404 or 410 so repositories or servers
        without Issue Dependencies enabled do not fail validation.
        """
        return self.paginate(
            f"/repos/{repo}/issues/{number}/dependencies/blocked_by",
            allow_statuses=(404, 410),
        )

    def get_pull_request(self, repo: str, number: int) -> dict[str, Any]:
        data, _ = self.request_json("GET", f"/repos/{repo}/pulls/{number}")
        return data

    def list_open_pulls(self, repo: str) -> list[dict[str, Any]]:
        return self.paginate(f"/repos/{repo}/pulls?state=open")

    def get_branch_sha(self, repo: str, branch: str) -> str:
        encoded = urllib.parse.quote(branch, safe="/")
        data, _ = self.request_json("GET", f"/repos/{repo}/git/ref/heads/{encoded}")
        sha = data.get("object", {}).get("sha")
        if not sha:
            raise GovernanceError(f"Could not resolve commit SHA for branch '{branch}'.")
        return str(sha)

    def compare_commits(self, repo: str, base_sha: str, head_sha: str) -> dict[str, Any]:
        data, _ = self.request_json(
            "GET", f"/repos/{repo}/compare/{base_sha}...{head_sha}"
        )
        return data

    def list_pr_workflow_runs(
        self, repo: str, max_pages: int = 10
    ) -> list[dict[str, Any]]:
        return self.paginate_key(
            f"/repos/{repo}/actions/runs?event=pull_request",
            "workflow_runs",
            max_pages=max_pages,
        )

    def rerun_workflow_run(self, repo: str, run_id: int) -> None:
        self.request_json("POST", f"/repos/{repo}/actions/runs/{run_id}/rerun")


class CachedGitHubClient:
    """Request-scoped cache wrapper around GitHubClient to eliminate N+1 API calls."""

    def __init__(self, client: Any) -> None:
        self._client = client
        self._issues: dict[tuple[str, int], dict[str, Any]] = {}
        self._parents: dict[tuple[str, int], dict[str, Any] | None] = {}
        self._sub_issues: dict[tuple[str, int], list[dict[str, Any]]] = {}
        self._blocked_by: dict[tuple[str, int], list[dict[str, Any]]] = {}

    def seed_issue(self, repo: str, issue: dict[str, Any]) -> None:
        """Cache a full issue payload already retrieved from a listing endpoint."""
        if "number" in issue:
            self._issues[(repo, int(issue["number"]))] = issue

    def invalidate_parent(self, repo: str, number: int) -> None:
        """Drop a cached parent entry prior to a retry attempt."""
        self._parents.pop((repo, number), None)

    def get_issue(self, repo: str, number: int) -> dict[str, Any]:
        key = (repo, number)
        if key not in self._issues:
            self._issues[key] = self._client.get_issue(repo, number)
        return self._issues[key]

    def list_open_issues(self, repo: str) -> list[dict[str, Any]]:
        issues = self._client.list_open_issues(repo)
        for issue in issues:
            self.seed_issue(repo, issue)
        return issues

    def get_issue_parent(self, repo: str, number: int) -> dict[str, Any] | None:
        key = (repo, number)
        if key not in self._parents:
            self._parents[key] = self._client.get_issue_parent(repo, number)
        return self._parents[key]

    def list_sub_issues(self, repo: str, number: int) -> list[dict[str, Any]]:
        key = (repo, number)
        if key not in self._sub_issues:
            subs = self._client.list_sub_issues(repo, number)
            self._sub_issues[key] = subs
            for sub in subs:
                self.seed_issue(repo, sub)
        return self._sub_issues[key]

    def list_blocked_by(self, repo: str, number: int) -> list[dict[str, Any]]:
        key = (repo, number)
        if key not in self._blocked_by:
            self._blocked_by[key] = self._client.list_blocked_by(repo, number)
        return self._blocked_by[key]

    def __getattr__(self, name: str) -> Any:
        return getattr(self._client, name)


def extract_labels(issue: dict[str, Any]) -> set[str]:
    """Return the set of label names on a GitHub issue payload."""
    names: set[str] = set()
    for lbl in issue.get("labels", []):
        if isinstance(lbl, dict) and "name" in lbl:
            names.add(str(lbl["name"]))
        elif isinstance(lbl, str):
            names.add(lbl)
    return names


def extract_priority_labels(labels: set[str]) -> list[str]:
    """Return sorted `P0..Pn` priority labels present in `labels`."""
    matched = [lbl for lbl in labels if PRIORITY_RE.match(lbl)]
    return sorted(matched, key=lambda lbl: int(lbl[1:]))


def parse_priority_rank(labels: set[str], issue_num: int) -> int:
    """Validate and return the integer priority rank (`0` for `P0`, `1` for `P1`, ...) for a sub-issue."""
    p_labels = extract_priority_labels(labels)
    if len(p_labels) != 1:
        raise GovernanceError(
            f"Sub-issue #{issue_num} must carry exactly one P<n> (P0..Pn) priority label; "
            f"found {p_labels or 'none'}."
        )
    return int(p_labels[0][1:])


def extract_issue_type_name(issue: dict[str, Any]) -> str | None:
    """Return the GitHub Issue Type name if present, otherwise `None`."""
    issue_type = issue.get("type")
    if isinstance(issue_type, dict):
        name = issue_type.get("name")
        if isinstance(name, str) and name:
            return name
    return None


def validate_assignees(
    resource: dict[str, Any],
    kind: str,
    number: int,
    require_assignee: bool = True,
) -> None:
    """Require a governed issue or PR to carry at least one assignee."""
    if not require_assignee:
        return
    if not bool(resource.get("assignees")):
        raise GovernanceError(f"{kind} #{number} must have at least one assignee.")


def validate_issue_type(
    issue: dict[str, Any],
    kind: str,
    number: int,
    require_issue_type: bool = False,
) -> None:
    """When enabled, require a governed issue to have a canonical GitHub Issue Type."""
    if not require_issue_type:
        return
    type_name = extract_issue_type_name(issue)
    if type_name not in VALID_ISSUE_TYPES:
        raise GovernanceError(
            f"{kind} #{number} must have a valid Issue Type in "
            f"{sorted(VALID_ISSUE_TYPES)}; found {type_name!r}."
        )


def _is_same_repo_issue(issue: dict[str, Any], repo: str) -> bool:
    """Return True if a blocker issue belongs to `repo` (or lacks repo URL metadata)."""
    repo_url = str(issue.get("repository_url") or "").strip().rstrip("/")
    if repo_url:
        return repo_url.lower().endswith(f"/repos/{repo.lower()}")
    issue_url = str(issue.get("url") or "").strip()
    if issue_url:
        return f"/repos/{repo.lower()}/issues/" in issue_url.lower()
    return True


def _format_blocker_ref(blocker: dict[str, Any], repo: str) -> str:
    """Format a blocking issue reference as `#N` or `owner/other#N`."""
    num = int(blocker["number"])
    repo_url = str(blocker.get("repository_url") or "").strip().rstrip("/")
    if repo_url:
        marker = "/repos/"
        idx = repo_url.lower().find(marker)
        if idx != -1:
            blocker_repo = repo_url[idx + len(marker) :].strip("/")
            if blocker_repo and blocker_repo.lower() != repo.lower():
                return f"{blocker_repo}#{num}"
    return f"#{num}"


def fetch_parent_with_retry(
    client: Any,
    repo: str,
    issue_num: int,
    retry_parent_link: bool,
    retry_attempts: int = 6,
    retry_delay_s: float = 2.0,
) -> dict[str, Any] | None:
    """Fetch an issue's native parent, optionally retrying brief creation races."""
    attempts = retry_attempts if retry_parent_link else 1
    for attempt in range(attempts):
        if attempt > 0 and isinstance(client, CachedGitHubClient):
            client.invalidate_parent(repo, issue_num)
        parent = client.get_issue_parent(repo, issue_num)
        if parent is not None:
            return parent
        if attempt + 1 < attempts and retry_delay_s > 0:
            time.sleep(retry_delay_s)
    return None


def validate_super_issue_labels(labels: set[str], issue_num: int) -> None:
    """Verify exact super-issue label invariants."""
    missing = sorted(SUPER_LABELS - labels)
    if missing:
        raise GovernanceError(
            f"Super-issue #{issue_num} is missing required labels: {missing}."
        )
    forbidden = sorted((labels & SUB_LABELS) | set(extract_priority_labels(labels)))
    if forbidden:
        raise GovernanceError(
            f"Super-issue #{issue_num} carries forbidden sub-issue/priority labels: {forbidden}."
        )


def validate_sub_issue(
    client: GitHubClient,
    repo: str,
    issue_num: int,
    expected_parent_num: int | None = None,
    retry_parent_link: bool = False,
    retry_delay_s: float = 2.0,
    issue_data: dict[str, Any] | None = None,
    require_assignee: bool = True,
    require_issue_type: bool = False,
    prefetched_parent: dict[str, Any] | None = None,
    parent_fetched: bool = False,
    prefetched_sub_issues: list[dict[str, Any]] | None = None,
) -> dict[str, Any]:
    """Validate Invariants 2, 3, and metadata requirements for a leaf sub-issue."""
    issue = issue_data or client.get_issue(repo, issue_num)
    labels = extract_labels(issue)

    missing = sorted(SUB_LABELS - labels)
    if missing:
        raise GovernanceError(
            f"Sub-issue #{issue_num} is missing required labels: {missing}."
        )
    forbidden_super = sorted(labels & SUPER_LABELS)
    if forbidden_super:
        raise GovernanceError(
            f"Sub-issue #{issue_num} carries forbidden super-issue labels: {forbidden_super}."
        )
    parse_priority_rank(labels, issue_num)
    validate_assignees(issue, "Sub-issue", issue_num, require_assignee=require_assignee)
    validate_issue_type(
        issue, "Sub-issue", issue_num, require_issue_type=require_issue_type
    )

    if parent_fetched:
        parent = prefetched_parent
    else:
        parent = fetch_parent_with_retry(
            client,
            repo,
            issue_num,
            retry_parent_link=retry_parent_link,
            retry_delay_s=retry_delay_s,
        )
    if parent is None:
        raise GovernanceError(
            f"Sub-issue #{issue_num} is not linked to a parent super-issue via GitHub native sub-issues."
        )

    parent_num = int(parent["number"])
    if expected_parent_num is not None and parent_num != expected_parent_num:
        raise GovernanceError(
            f"Sub-issue #{issue_num} parent is #{parent_num}, expected #{expected_parent_num}."
        )

    parent_live = client.get_issue(repo, parent_num)
    parent_labels = extract_labels(parent_live)
    if "sub-issue" in parent_labels or client.get_issue_parent(repo, parent_num) is not None:
        raise GovernanceError(
            f"Nested sub-issue detected: #{issue_num} has parent #{parent_num}, which is itself a sub-issue."
        )
    validate_super_issue_labels(parent_labels, parent_num)
    validate_assignees(
        parent_live, "Super-issue", parent_num, require_assignee=require_assignee
    )
    validate_issue_type(
        parent_live, "Super-issue", parent_num, require_issue_type=require_issue_type
    )

    nested_children = (
        prefetched_sub_issues
        if prefetched_sub_issues is not None
        else client.list_sub_issues(repo, issue_num)
    )
    if nested_children:
        child_nums = [c["number"] for c in nested_children]
        raise GovernanceError(
            f"Nested sub-issue detected: sub-issue #{issue_num} owns child sub-issues {child_nums}."
        )

    body = issue.get("body") or ""
    super_refs = [int(num) for num in SUPER_REF_RE.findall(body)]
    if super_refs and any(ref != parent_num for ref in super_refs):
        raise GovernanceError(
            f"Sub-issue #{issue_num} body references Super-Issue {super_refs}, "
            f"but native parent is #{parent_num}."
        )

    return issue


def validate_intra_epic_deadlocks(
    client: GitHubClient,
    repo: str,
    super_num: int,
    sub_issues: list[dict[str, Any]],
) -> None:
    """Detect FIFO priority-inversion deadlocks among open siblings of a super-issue.

    If open sub-issue `#A` is `blocked_by` open sibling `#B` (in the same
    super-issue) AND `#B` sorts AFTER `#A` in FIFO `(int(P<n>), created_at, number)`
    order (`P0..Pn`, where `P0` is highest), neither issue can legally merge first.
    """
    open_queue = sort_open_sub_issues_fifo(sub_issues)
    if len(open_queue) < 2:
        return

    fifo_pos: dict[int, int] = {}
    rank_by_num: dict[int, int] = {}
    for idx, sub in enumerate(open_queue):
        num = int(sub["number"])
        fifo_pos[num] = idx
        rank_by_num[num] = parse_priority_rank(extract_labels(sub), num)

    for sub in open_queue:
        a_num = int(sub["number"])
        blockers = client.list_blocked_by(repo, a_num)
        for blocker in blockers:
            if str(blocker.get("state", "")).lower() != "open":
                continue
            if "number" not in blocker or not _is_same_repo_issue(blocker, repo):
                continue
            b_num = int(blocker["number"])
            if b_num in fifo_pos and fifo_pos[b_num] > fifo_pos[a_num]:
                raise GovernanceError(
                    f"Priority-inversion deadlock in super-issue #{super_num}: "
                    f"open sub-issue #{a_num} (P{rank_by_num[a_num]}) is blocked_by "
                    f"open sibling #{b_num} (P{rank_by_num[b_num]}), which sorts later "
                    "in FIFO queue order."
                )


def validate_super_issue(
    client: GitHubClient,
    repo: str,
    issue_num: int,
    require_sub_issues: bool = False,
    retry_parent_link: bool = False,
    retry_delay_s: float = 2.0,
    issue_data: dict[str, Any] | None = None,
    require_assignee: bool = True,
    require_issue_type: bool = False,
    check_dependency_deadlocks: bool = True,
    prefetched_parent: dict[str, Any] | None = None,
    parent_fetched: bool = False,
    prefetched_sub_issues: list[dict[str, Any]] | None = None,
) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    """Validate Invariants 1, 3, metadata, and dependencies for a root super-issue."""
    issue = issue_data or client.get_issue(repo, issue_num)
    labels = extract_labels(issue)
    validate_super_issue_labels(labels, issue_num)
    validate_assignees(
        issue, "Super-issue", issue_num, require_assignee=require_assignee
    )
    validate_issue_type(
        issue, "Super-issue", issue_num, require_issue_type=require_issue_type
    )

    parent = prefetched_parent if parent_fetched else client.get_issue_parent(repo, issue_num)
    if parent is not None:
        raise GovernanceError(
            f"Super-issue #{issue_num} cannot have a parent issue (#{parent['number']}); "
            "nested sub-issues are forbidden."
        )

    sub_issues = (
        prefetched_sub_issues
        if prefetched_sub_issues is not None
        else client.list_sub_issues(repo, issue_num)
    )
    if require_sub_issues and not sub_issues:
        raise GovernanceError(
            f"Super-issue #{issue_num} must own at least one sub-issue before PR validation."
        )

    for child in sub_issues:
        validate_sub_issue(
            client,
            repo,
            int(child["number"]),
            expected_parent_num=issue_num,
            retry_parent_link=retry_parent_link,
            retry_delay_s=retry_delay_s,
            issue_data=child,
            require_assignee=require_assignee,
            require_issue_type=require_issue_type,
        )

    if check_dependency_deadlocks:
        validate_intra_epic_deadlocks(client, repo, issue_num, sub_issues)

    return issue, sub_issues


def validate_governed_issue(
    client: GitHubClient,
    repo: str,
    issue_num: int,
    retry_parent_link: bool = False,
    retry_delay_s: float = 2.0,
    require_assignee: bool = True,
    require_issue_type: bool = False,
    issue_data: dict[str, Any] | None = None,
    audited: set[int] | None = None,
) -> str:
    """Classify and validate a single issue; returns its classification."""
    issue = issue_data or client.get_issue(repo, issue_num)
    labels = extract_labels(issue)
    p_labels = extract_priority_labels(labels)
    sub_issues = client.list_sub_issues(repo, issue_num)

    has_sub_label_markers = bool(labels & SUB_LABELS) or bool(p_labels)
    parent = fetch_parent_with_retry(
        client,
        repo,
        issue_num,
        retry_parent_link=retry_parent_link and has_sub_label_markers,
        retry_delay_s=retry_delay_s,
    )

    has_super_markers = bool(labels & SUPER_LABELS) or bool(sub_issues)
    has_sub_markers = has_sub_label_markers or (parent is not None)

    if has_super_markers and has_sub_markers:
        raise GovernanceError(
            f"Issue #{issue_num} mixes super-issue and sub-issue markers/hierarchy."
        )
    if has_super_markers:
        _, validated_subs = validate_super_issue(
            client,
            repo,
            issue_num,
            require_sub_issues=False,
            retry_parent_link=False,
            retry_delay_s=retry_delay_s,
            issue_data=issue,
            require_assignee=require_assignee,
            require_issue_type=require_issue_type,
            check_dependency_deadlocks=True,
            prefetched_parent=parent,
            parent_fetched=True,
            prefetched_sub_issues=sub_issues,
        )
        if audited is not None:
            audited.add(issue_num)
            for child in validated_subs:
                audited.add(int(child["number"]))
        return "super-issue"
    if has_sub_markers:
        validate_sub_issue(
            client,
            repo,
            issue_num,
            retry_parent_link=False,
            retry_delay_s=retry_delay_s,
            issue_data=issue,
            require_assignee=require_assignee,
            require_issue_type=require_issue_type,
            prefetched_parent=parent,
            parent_fetched=True,
            prefetched_sub_issues=sub_issues,
        )
        if audited is not None:
            audited.add(issue_num)
        return "sub-issue"
    if audited is not None:
        audited.add(issue_num)
    return "ungoverned"


def workflow_run_matches_filter(run: dict[str, Any], workflow_filter: str) -> bool:
    """Return True if a workflow run matches `--rerun-workflow <filter>`."""
    needle = workflow_filter.strip().lower()
    if not needle:
        return True
    path = str(run.get("path") or "").strip().lower()
    name = str(run.get("name") or "").strip().lower()
    if path == needle or path.endswith(f"/{needle}"):
        return True
    return name == needle


def rerun_open_pr_checks(
    client: GitHubClient,
    repo: str,
    workflow_filter: str | None = None,
) -> None:
    """Rerun latest completed `pull_request` workflow runs for open PRs."""
    open_prs = client.list_open_pulls(repo)
    if not open_prs:
        print("No open pull requests found to rerun.")
        return

    head_shas = {
        str(pr["head"]["sha"])
        for pr in open_prs
        if isinstance(pr.get("head"), dict) and pr["head"].get("sha")
    }
    if not head_shas:
        return

    runs = client.list_pr_workflow_runs(repo)
    latest_by_key: dict[tuple[str, Any], dict[str, Any]] = {}
    for run in runs:
        sha = str(run.get("head_sha") or "")
        if sha not in head_shas:
            continue
        if workflow_filter and not workflow_run_matches_filter(run, workflow_filter):
            continue
        key = (sha, run.get("workflow_id") or run.get("path") or run.get("name"))
        prev = latest_by_key.get(key)
        run_rank = (int(run.get("run_number", 0)), int(run.get("id", 0)))
        prev_rank = (
            (int(prev.get("run_number", 0)), int(prev.get("id", 0)))
            if prev is not None
            else (-1, -1)
        )
        if prev is None or run_rank > prev_rank:
            latest_by_key[key] = run

    for run in latest_by_key.values():
        if run.get("status") != "completed":
            continue
        run_id = int(run["id"])
        try:
            client.rerun_workflow_run(repo, run_id)
            print(f"Triggered rerun for pull_request workflow run #{run_id}.")
        except GovernanceError as exc:
            print(
                f"Warning: could not rerun workflow run #{run_id}: {exc}",
                file=sys.stderr,
            )


def cmd_enforce_issues(
    client: GitHubClient,
    repo: str,
    event_name: str,
    event_path: str | None,
    rerun_open_prs: bool,
    retry_delay_s: float = 2.0,
    require_assignee: bool = True,
    require_issue_type: bool = False,
    rerun_workflow: str | None = None,
) -> int:
    """Execute `enforce-issues` governance audit."""
    cached_client: Any = (
        client if isinstance(client, CachedGitHubClient) else CachedGitHubClient(client)
    )
    trigger_retry = event_name == "issues"
    audited: set[int] = set()

    if event_name == "issues" and event_path:
        payload = json.loads(Path(event_path).read_text(encoding="utf-8"))
        action = payload.get("action", "")
        event_issue = payload.get("issue")
        if isinstance(event_issue, dict) and action != "deleted":
            issue_num = int(event_issue["number"])
            kind = validate_governed_issue(
                cached_client,
                repo,
                issue_num,
                retry_parent_link=trigger_retry,
                retry_delay_s=retry_delay_s,
                require_assignee=require_assignee,
                require_issue_type=require_issue_type,
                audited=audited,
            )
            print(f"Validated trigger issue #{issue_num} ({kind}).")

    open_issues = cached_client.list_open_issues(repo)
    # Audit super-issues before children so validated children are marked in
    # `audited` and skipped by the outer loop regardless of API sort order.
    ordered_open_issues = sorted(
        open_issues,
        key=lambda item: (
            0 if (extract_labels(item) & SUPER_LABELS) else 1,
            int(item["number"]),
        ),
    )

    for open_issue in ordered_open_issues:
        issue_num = int(open_issue["number"])
        if issue_num in audited:
            continue
        kind = validate_governed_issue(
            cached_client,
            repo,
            issue_num,
            retry_parent_link=False,
            retry_delay_s=retry_delay_s,
            require_assignee=require_assignee,
            require_issue_type=require_issue_type,
            issue_data=open_issue,
            audited=audited,
        )
        print(f"Validated open issue #{issue_num} ({kind}).")

    if rerun_open_prs:
        rerun_open_pr_checks(
            cached_client, repo, workflow_filter=rerun_workflow or None
        )

    print(f"enforce-issues passed ({len(audited)} issue(s) checked).")
    return 0


def validate_conventional_title(title: str, issue_num: int) -> None:
    """Require a conventional commit title ending with `(#<issue_num>)`."""
    pattern = re.compile(rf"^[a-z]+(?:\([^)]+\))?!?: .+ \(#{issue_num}\)$")
    if not pattern.match(title):
        raise GovernanceError(
            f"PR title '{title}' must follow Conventional Commits and end with '(#{issue_num})'."
        )


def validate_required_ref(
    pattern: re.Pattern[str], body: str, expected_num: int, label: str
) -> None:
    """Verify PR body contains the required issue reference matching `expected_num`."""
    matches = [int(m) for m in pattern.findall(body)]
    if expected_num not in matches or any(m != expected_num for m in matches):
        raise GovernanceError(
            f"PR body must contain '{label} #{expected_num}' matching the branch "
            f"(found {matches or 'none'})."
        )


def sort_open_sub_issues_fifo(sub_issues: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Return open sub-issues sorted by `(P<n> asc, created_at asc, number asc)` (`P0..Pn`, `P0` highest)."""
    open_subs = [s for s in sub_issues if s.get("state") == "open"]
    return sorted(
        open_subs,
        key=lambda s: (
            parse_priority_rank(extract_labels(s), int(s["number"])),
            str(s["created_at"]),
            int(s["number"]),
        ),
    )


def validate_leaf_pr(
    client: GitHubClient,
    repo: str,
    pr: dict[str, Any],
    main_branch: str,
    main_sha: str,
    super_num: int,
    sub_num: int,
    require_assignee: bool = True,
    require_issue_type: bool = False,
) -> int:
    """Validate a leaf PR (`issue/<sub_num>-<slug>` -> `epic/<super_num>-<slug>`)."""
    base_ref = str(pr["base"]["ref"])
    head_sha = str(pr["head"]["sha"])
    title = pr.get("title") or ""
    body = pr.get("body") or ""

    validate_assignees(
        pr, "Pull request", int(pr["number"]), require_assignee=require_assignee
    )
    validate_required_ref(SUPER_REF_RE, body, super_num, "Super-Issue:")
    validate_required_ref(IMPL_REF_RE, body, sub_num, "Implements")
    validate_conventional_title(title, sub_num)

    base_tip_sha = client.get_branch_sha(repo, base_ref)
    cmp_leaf = client.compare_commits(repo, base_tip_sha, head_sha)
    if int(cmp_leaf.get("ahead_by", 0)) < 1 or int(cmp_leaf.get("behind_by", 0)) != 0:
        raise GovernanceError(
            f"Branch '{pr['head']['ref']}' must be strictly ahead of the current tip of "
            f"'{base_ref}' (ahead_by={cmp_leaf.get('ahead_by')}, behind_by={cmp_leaf.get('behind_by')})."
        )

    cmp_epic = client.compare_commits(repo, main_sha, base_tip_sha)
    if cmp_epic.get("status") not in ("ahead", "identical"):
        raise GovernanceError(
            f"Integration branch '{base_ref}' must be derived from '{main_branch}' "
            f"(compare status='{cmp_epic.get('status')}')."
        )

    super_issue, all_subs = validate_super_issue(
        client,
        repo,
        super_num,
        require_sub_issues=True,
        require_assignee=require_assignee,
        require_issue_type=require_issue_type,
        check_dependency_deadlocks=False,
    )
    if super_issue.get("state") != "open":
        raise GovernanceError(f"Super-issue #{super_num} must be open.")

    sub_by_num = {int(s["number"]): s for s in all_subs}
    if sub_num not in sub_by_num:
        raise GovernanceError(
            f"Sub-issue #{sub_num} is not a direct child of super-issue #{super_num}."
        )
    if sub_by_num[sub_num].get("state") != "open":
        raise GovernanceError(
            f"Sub-issue #{sub_num} must be open while its PR is pending."
        )

    queue = sort_open_sub_issues_fifo(all_subs)
    if not queue:
        raise GovernanceError(
            f"Super-issue #{super_num} has no open sub-issues in queue."
        )

    formatted_queue = [
        f"#{s['number']}(P{parse_priority_rank(extract_labels(s), int(s['number']))},{s['created_at']})"
        for s in queue
    ]
    print(f"Open sub-issue queue for #{super_num}: {', '.join(formatted_queue)}")

    head_issue_num = int(queue[0]["number"])
    if head_issue_num != sub_num:
        raise GovernanceError(
            f"Priority-FIFO gate violation: #{sub_num} cannot merge before queued head "
            f"#{head_issue_num}."
        )

    blockers = client.list_blocked_by(repo, sub_num)
    open_blockers = sorted(
        {
            _format_blocker_ref(blocker, repo)
            for blocker in blockers
            if str(blocker.get("state", "")).lower() == "open" and "number" in blocker
        },
        key=lambda ref: (
            ref.split("#")[0],
            int(ref.split("#")[1]),
        ),
    )
    if open_blockers:
        raise GovernanceError(
            f"Sub-issue #{sub_num} is blocked by open issue(s): {', '.join(open_blockers)}. "
            "Resolve open blocking dependencies before merging."
        )

    print(
        f"validate-pr passed for leaf PR #{pr['number']}: "
        f"#{sub_num} is head-of-queue under Super-Issue #{super_num}."
    )
    return 0


def validate_final_integration_pr(
    client: GitHubClient,
    repo: str,
    pr: dict[str, Any],
    main_branch: str,
    main_sha: str,
    super_num: int,
    require_assignee: bool = True,
    require_issue_type: bool = False,
) -> int:
    """Validate final integration PR (`epic/<super_num>-<slug>` -> `<default_branch>`)."""
    head_ref = str(pr["head"]["ref"])
    head_sha = str(pr["head"]["sha"])
    title = pr.get("title") or ""
    body = pr.get("body") or ""

    validate_assignees(
        pr, "Pull request", int(pr["number"]), require_assignee=require_assignee
    )
    validate_required_ref(SUPER_REF_RE, body, super_num, "Super-Issue:")
    validate_required_ref(CLOSES_REF_RE, body, super_num, "Closes")
    validate_conventional_title(title, super_num)

    cmp_final = client.compare_commits(repo, main_sha, head_sha)
    ahead_by = int(cmp_final.get("ahead_by", 0))
    behind_by = int(cmp_final.get("behind_by", 0))
    if ahead_by < 1 or behind_by != 0:
        raise GovernanceError(
            f"Final integration branch '{head_ref}' must be strictly ahead of and up to date "
            f"with '{main_branch}' (ahead_by={ahead_by}, behind_by={behind_by}). "
            f"Rebase '{head_ref}' onto '{main_branch}' before final merge."
        )

    super_issue, all_subs = validate_super_issue(
        client,
        repo,
        super_num,
        require_sub_issues=True,
        require_assignee=require_assignee,
        require_issue_type=require_issue_type,
        check_dependency_deadlocks=False,
    )
    if super_issue.get("state") != "open":
        raise GovernanceError(f"Super-issue #{super_num} must remain open until merged.")

    open_subs = [int(s["number"]) for s in all_subs if s.get("state") == "open"]
    if open_subs:
        raise GovernanceError(
            f"Final integration PR into '{main_branch}' blocked: super-issue #{super_num} "
            f"still has open sub-issues {open_subs}."
        )

    print(
        f"validate-pr passed for final integration PR #{pr['number']} "
        f"(draft={pr.get('draft')}, super-issue=#{super_num}, sub-issues={len(all_subs)} closed)."
    )
    return 0


def cmd_validate_pr(
    client: GitHubClient,
    repo: str,
    pr_number: int,
    main_branch: str,
    require_assignee: bool = True,
    require_issue_type: bool = False,
    allow_non_epic_prs: bool = False,
) -> int:
    """Execute `validate-pr` topology, hierarchy, and Priority-FIFO checks."""
    cached_client: Any = (
        client if isinstance(client, CachedGitHubClient) else CachedGitHubClient(client)
    )
    pr = cached_client.get_pull_request(repo, pr_number)
    base_ref = str(pr["base"]["ref"])
    head_ref = str(pr["head"]["ref"])

    if (
        allow_non_epic_prs
        and not head_ref.startswith(("epic/", "issue/"))
        and not base_ref.startswith("epic/")
    ):
        print(
            f"validate-pr skipped for non-epic PR #{pr['number']} "
            f"('{head_ref}' -> '{base_ref}'; --allow-non-epic-prs enabled)."
        )
        return 0

    main_sha = cached_client.get_branch_sha(repo, main_branch)

    m_epic_base = EPIC_BRANCH_RE.match(base_ref)
    if m_epic_base:
        m_issue_head = ISSUE_BRANCH_RE.match(head_ref)
        if not m_issue_head:
            raise GovernanceError(
                f"Fork-of-Main topology violation: PR targeting '{base_ref}' must come "
                f"from 'issue/<sub_num>-<slug>', got '{head_ref}'."
            )
        return validate_leaf_pr(
            cached_client,
            repo,
            pr,
            main_branch,
            main_sha,
            super_num=int(m_epic_base.group(1)),
            sub_num=int(m_issue_head.group(1)),
            require_assignee=require_assignee,
            require_issue_type=require_issue_type,
        )

    if base_ref == main_branch:
        m_epic_head = EPIC_BRANCH_RE.match(head_ref)
        if not m_epic_head:
            if ISSUE_BRANCH_RE.match(head_ref):
                raise GovernanceError(
                    f"Fork-of-Main topology violation (Invariant 4): leaf branch '{head_ref}' "
                    f"cannot target '{main_branch}' directly; target 'epic/<super_num>-<slug>'."
                )
            raise GovernanceError(
                f"Fork-of-Main topology violation: PR targeting '{main_branch}' must come "
                f"from 'epic/<super_num>-<slug>', got '{head_ref}'."
            )
        return validate_final_integration_pr(
            cached_client,
            repo,
            pr,
            main_branch,
            main_sha,
            super_num=int(m_epic_head.group(1)),
            require_assignee=require_assignee,
            require_issue_type=require_issue_type,
        )

    raise GovernanceError(
        f"Fork-of-Main topology violation: unsupported PR base '{base_ref}' <- head '{head_ref}'."
    )


def build_parser() -> argparse.ArgumentParser:
    """Build CLI argument parser."""
    parser = argparse.ArgumentParser(
        description="Enforce GitHub Super-Issue hierarchy and Priority-FIFO (P0..Pn) PR gates."
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_issues = sub.add_parser("enforce-issues", help="Audit issue hierarchy and labels")
    p_issues.add_argument("--repo", required=True, help="Repository owner/name")
    p_issues.add_argument("--event-name", required=True, help="GitHub Actions event name")
    p_issues.add_argument("--event-path", default="", help="Path to GitHub event JSON")
    p_issues.add_argument(
        "--rerun-open-prs",
        action="store_true",
        help="Rerun completed pull_request workflows for open PRs",
    )
    p_issues.add_argument(
        "--rerun-workflow",
        default="",
        help=(
            "Restrict --rerun-open-prs to workflow runs whose path ends with "
            "'/<filter>', equals '<filter>', or whose name matches '<filter>' "
            "(case-insensitive)"
        ),
    )
    p_issues.add_argument(
        "--no-require-assignee",
        action="store_true",
        help="Disable requirement that governed issues have at least one assignee",
    )
    p_issues.add_argument(
        "--require-issue-type",
        action="store_true",
        help="Require governed issues to have a canonical Issue Type (Task, Bug, Feature)",
    )

    p_pr = sub.add_parser("validate-pr", help="Validate PR topology and P0..Pn FIFO gate")
    p_pr.add_argument("--repo", required=True, help="Repository owner/name")
    p_pr.add_argument("--pr", required=True, type=int, help="Pull Request number")
    p_pr.add_argument("--main-branch", default="main", help="Default repository branch")
    p_pr.add_argument(
        "--no-require-assignee",
        action="store_true",
        help="Disable requirement that governed PRs and issues have at least one assignee",
    )
    p_pr.add_argument(
        "--require-issue-type",
        action="store_true",
        help="Require governed issues to have a canonical Issue Type (Task, Bug, Feature)",
    )
    p_pr.add_argument(
        "--allow-non-epic-prs",
        action="store_true",
        help=(
            "Allow PRs whose head branch does not start with 'epic/' or 'issue/' "
            "(e.g., Dependabot or chore PRs targeting the default branch)"
        ),
    )

    return parser


def main(argv: list[str] | None = None) -> int:
    """CLI entry point."""
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        client = GitHubClient(resolve_github_token())
        if args.command == "enforce-issues":
            return cmd_enforce_issues(
                client,
                repo=args.repo,
                event_name=args.event_name,
                event_path=args.event_path or None,
                rerun_open_prs=bool(args.rerun_open_prs),
                require_assignee=not bool(args.no_require_assignee),
                require_issue_type=bool(args.require_issue_type),
                rerun_workflow=args.rerun_workflow or None,
            )
        if args.command == "validate-pr":
            return cmd_validate_pr(
                client,
                repo=args.repo,
                pr_number=int(args.pr),
                main_branch=args.main_branch,
                require_assignee=not bool(args.no_require_assignee),
                require_issue_type=bool(args.require_issue_type),
                allow_non_epic_prs=bool(args.allow_non_epic_prs),
            )
    except GovernanceError as exc:
        print(f"GOVERNANCE ERROR: {exc}", file=sys.stderr)
        return 1
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
