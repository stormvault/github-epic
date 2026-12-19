#!/usr/bin/env python3
"""GitHub Super-Issue & Priority-FIFO governance validator CLI.

Enforces the repository governance invariants for `github-epic`:
1. Super-issues carry `super-issue`, `epic-esque`, `wow`, >= 1 sub-issue on PRs
   and scheduled/manual audits, and native `blocked_by` links to ALL same-repo
   sub-issues by default (opt-out via `--no-require-super-blocked-by`).
2. Sub-issues carry `sub-issue`, `issue`, `work`, and exactly one `P<n>` (`P0..Pn`) label.
3. Strictly flat hierarchy (depth = 1): no sub-issues under sub-issues.
4. Fork-of-Main topology (`issue/*` -> `epic/*`, and `epic/*` -> `<default_branch>`).
5. Strict ascending `P0..Pn` priority (`P0` highest) and FIFO `created_at` execution order.
6. Mandatory assignee enforcement (>= 1 valid assignee/assignedActor on governed
   issues & PRs by default; opt-out via `--no-require-assignee`).
7. Native `blocked_by` dependency guard on leaf & final PRs, super-issue `blocked_by`
   completeness, and intra-epic deadlock detection.
8. GitHub Development branch/PR link enforcement (`linkedBranches` /
   `closedByPullRequestsReferences(includeClosedPrs: true)`) on active `issue/*` and
   `epic/*` branches and governed PRs by default (opt-out via `--no-require-dev-link`).
9. Mandatory native GitHub Issue Type validation against repo-enabled Issue Types
   by default (opt-out via `--no-require-issue-type`; backward-compatible
   `--require-issue-type` no-op alias) and optional non-epic PR bypass
   (`--allow-non-epic-prs`).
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
    """Minimal Python stdlib REST & GraphQL client for the GitHub API."""

    def __init__(
        self,
        token: str,
        api_url: str | None = None,
        graphql_url: str | None = None,
    ) -> None:
        self.token = token
        base = api_url or os.environ.get("GITHUB_API_URL") or "https://api.github.com"
        self.api_url = base.rstrip("/")
        gql = graphql_url or (
            None if api_url is not None else os.environ.get("GITHUB_GRAPHQL_URL")
        )
        if gql:
            self.graphql_url = gql.rstrip("/")
        elif self.api_url.endswith("/api/v3"):
            self.graphql_url = f"{self.api_url[:-7]}/api/graphql"
        else:
            self.graphql_url = f"{self.api_url}/graphql"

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

    def list_repo_issue_types(self, repo: str) -> list[dict[str, Any]] | None:
        """List enabled native GitHub Issue Types for `repo`.

        Returns `None` if the endpoint returns HTTP 404/410 (e.g. older GHES) so
        callers can fall back to `VALID_ISSUE_TYPES`. Returns `[]` if the endpoint
        is available but no Issue Types are enabled.
        """
        next_url: str | None = f"/repos/{repo}/issue-types?per_page=100"
        enabled: list[dict[str, Any]] = []
        first_page = True
        while next_url:
            data, headers = self.request_json(
                "GET", next_url, allow_statuses=(404, 410)
            )
            if data is None:
                return None if first_page else enabled
            first_page = False
            if not isinstance(data, list):
                raise GovernanceError(
                    f"Expected list response from {next_url}, got {type(data).__name__}."
                )
            for item in data:
                if isinstance(item, dict) and item.get("is_enabled", True) is True:
                    enabled.append(item)
            match = LINK_NEXT_RE.search(headers.get("link", ""))
            next_url = match.group(1) if match else None
        return enabled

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

    def list_matching_refs(self, repo: str, prefix: str) -> list[dict[str, Any]]:
        """List Git refs matching `prefix` (e.g. `heads/issue/`).

        Gracefully returns `[]` on HTTP 404 or 409 (e.g. empty repository).
        """
        encoded = urllib.parse.quote(prefix, safe="/")
        data, _ = self.request_json(
            "GET",
            f"/repos/{repo}/git/matching-refs/{encoded}",
            allow_statuses=(404, 409),
        )
        if isinstance(data, list):
            return data
        return []

    def request_graphql(
        self, query: str, variables: dict[str, Any]
    ) -> dict[str, Any]:
        """Execute an authenticated GraphQL query against the GitHub GraphQL API."""
        data, _ = self.request_json(
            "POST",
            self.graphql_url,
            payload={"query": query, "variables": variables},
        )
        if not isinstance(data, dict):
            raise GovernanceError(
                f"Expected dict response from GraphQL {self.graphql_url}, "
                f"got {type(data).__name__}."
            )
        errors = data.get("errors")
        if errors:
            raise GovernanceError(
                f"GitHub GraphQL query failed: {json.dumps(errors)}"
            )
        result = data.get("data")
        if not isinstance(result, dict):
            raise GovernanceError(
                f"GitHub GraphQL response missing 'data' object: {json.dumps(data)}"
            )
        return result

    def get_issue_development_links(self, repo: str, number: int) -> dict[str, Any]:
        """Fetch an issue's GitHub Development links (`linkedBranches` and PRs)."""
        if "/" not in repo:
            raise GovernanceError(
                f"Invalid repository '{repo}'; expected 'owner/name'."
            )
        owner, name = repo.split("/", 1)
        query = """
query($owner: String!, $name: String!, $num: Int!) {
  repository(owner: $owner, name: $name) {
    issue(number: $num) {
      linkedBranches(first: 100) {
        nodes {
          id
          ref { name }
        }
      }
      closedByPullRequestsReferences(first: 100, includeClosedPrs: true) {
        nodes {
          number
          state
          headRefName
        }
      }
    }
  }
}
""".strip()
        data = self.request_graphql(
            query, {"owner": owner, "name": name, "num": int(number)}
        )
        issue = (data.get("repository") or {}).get("issue") or {}
        branch_nodes = ((issue.get("linkedBranches") or {}).get("nodes")) or []
        pr_nodes = (
            (issue.get("closedByPullRequestsReferences") or {}).get("nodes")
        ) or []
        branches: set[str] = set()
        for node in branch_nodes:
            if isinstance(node, dict):
                ref = node.get("ref")
                if isinstance(ref, dict) and ref.get("name"):
                    branches.add(str(ref["name"]))
        pull_requests: set[int] = set()
        pull_request_head_refs: set[str] = set()
        for node in pr_nodes:
            if isinstance(node, dict):
                if node.get("number") is not None:
                    pull_requests.add(int(node["number"]))
                head_ref = str(node.get("headRefName") or "")
                if head_ref:
                    pull_request_head_refs.add(head_ref)
        return {
            "branches": branches,
            "pull_requests": pull_requests,
            "pull_request_head_refs": pull_request_head_refs,
        }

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
        self._dev_links: dict[tuple[str, int], dict[str, Any]] = {}
        self._matching_refs: dict[tuple[str, str], list[dict[str, Any]]] = {}
        self._repo_issue_types: dict[str, list[dict[str, Any]] | None] = {}

    def seed_issue(self, repo: str, issue: dict[str, Any]) -> None:
        """Cache a full issue payload already retrieved from a listing endpoint."""
        if "number" in issue:
            self._issues[(repo, int(issue["number"]))] = issue

    def invalidate_parent(self, repo: str, number: int) -> None:
        """Drop a cached parent entry prior to a retry attempt."""
        self._parents.pop((repo, number), None)

    def invalidate_blocked_by(self, repo: str, number: int) -> None:
        """Drop a cached blocked_by list prior to a retry attempt."""
        self._blocked_by.pop((repo, number), None)

    def invalidate_dev_links(self, repo: str, number: int) -> None:
        """Drop a cached Development links entry prior to a retry attempt."""
        self._dev_links.pop((repo, number), None)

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
                if _is_same_repo_issue(sub, repo):
                    self.seed_issue(repo, sub)
        return self._sub_issues[key]

    def list_blocked_by(self, repo: str, number: int) -> list[dict[str, Any]]:
        key = (repo, number)
        if key not in self._blocked_by:
            self._blocked_by[key] = self._client.list_blocked_by(repo, number)
        return self._blocked_by[key]

    def list_repo_issue_types(self, repo: str) -> list[dict[str, Any]] | None:
        if repo not in self._repo_issue_types:
            getter = getattr(self._client, "list_repo_issue_types", None)
            if callable(getter):
                self._repo_issue_types[repo] = getter(repo)
            else:
                self._repo_issue_types[repo] = None
        return self._repo_issue_types[repo]

    def list_matching_refs(self, repo: str, prefix: str) -> list[dict[str, Any]]:
        key = (repo, prefix)
        if key not in self._matching_refs:
            self._matching_refs[key] = self._client.list_matching_refs(repo, prefix)
        return self._matching_refs[key]

    def get_issue_development_links(self, repo: str, number: int) -> dict[str, Any]:
        key = (repo, number)
        if key not in self._dev_links:
            self._dev_links[key] = self._client.get_issue_development_links(
                repo, number
            )
        return self._dev_links[key]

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
    for key in ("type", "issueType"):
        issue_type = issue.get(key)
        if isinstance(issue_type, dict):
            name = issue_type.get("name")
            if isinstance(name, str) and name.strip():
                return name
        elif isinstance(issue_type, str) and issue_type.strip():
            return issue_type
    return None


def _extract_actor_logins(raw: Any) -> list[str]:
    """Extract non-empty actor login strings from REST lists, GraphQL connections, or dicts."""
    if raw is None:
        return []
    if isinstance(raw, dict):
        if "nodes" in raw and isinstance(raw["nodes"], list):
            items: list[Any] = raw["nodes"]
        else:
            login = str(raw.get("login") or "").strip()
            return [login] if login else []
    elif isinstance(raw, list):
        items = raw
    elif isinstance(raw, str):
        val = raw.strip()
        return [val] if val else []
    else:
        return []

    logins: list[str] = []
    for entry in items:
        if isinstance(entry, dict):
            login = str(entry.get("login") or "").strip()
            if login:
                logins.append(login)
        elif isinstance(entry, str) and entry.strip():
            logins.append(entry.strip())
    return logins


def validate_assignees(
    resource: dict[str, Any],
    kind: str,
    number: int,
    require_assignee: bool = True,
) -> None:
    """Require a governed issue or PR to carry at least one valid assignee/assignedActor."""
    if not require_assignee:
        return
    for field in ("assignees", "assignedActors", "assignee"):
        if _extract_actor_logins(resource.get(field)):
            return
    raise GovernanceError(f"{kind} #{number} must have at least one assignee.")


def _extract_dev_link_sets(
    dev_links: dict[str, Any],
) -> tuple[set[str], set[int], set[str]]:
    """Normalize Development links into `(branches, pull_requests, pull_request_head_refs)`."""
    branches = {str(b) for b in (dev_links.get("branches") or ()) if b}
    pr_numbers: set[int] = set()
    pr_head_refs: set[str] = {
        str(ref) for ref in (dev_links.get("pull_request_head_refs") or ()) if ref
    }
    for pr_ref in dev_links.get("pull_requests") or ():
        if isinstance(pr_ref, dict):
            if pr_ref.get("number") is not None:
                pr_numbers.add(int(pr_ref["number"]))
            head_ref = str(pr_ref.get("headRefName") or "")
            if head_ref:
                pr_head_refs.add(head_ref)
        elif isinstance(pr_ref, int) and not isinstance(pr_ref, bool):
            pr_numbers.add(pr_ref)
        elif isinstance(pr_ref, str) and pr_ref.isdigit():
            pr_numbers.add(int(pr_ref))
    return branches, pr_numbers, pr_head_refs


def is_branch_or_pr_linked(
    dev_links: dict[str, Any],
    branch_name: str,
    pr_number: int | None = None,
) -> bool:
    """Return True if the PR (when given) or branch is linked in GitHub Development.

    When `pr_number` is provided, the PR itself must appear in
    `closedByPullRequestsReferences` (`pull_requests`) so a stale or unrelated
    `linkedBranch` cannot mask an unlinked PR.
    When `pr_number` is None (branch-only check), `branch_name` is linked iff it
    appears in `linkedBranches` OR matches a linked PR's `headRefName` (handling
    GitHub's branch -> PR auto-promotion).
    """
    branches, pr_numbers, pr_head_refs = _extract_dev_link_sets(dev_links)
    if pr_number is not None:
        return int(pr_number) in pr_numbers
    return branch_name in branches or branch_name in pr_head_refs


def validate_development_link(
    client: Any,
    repo: str,
    issue_num: int,
    kind: str,
    branch_name: str,
    pr_number: int | None = None,
    require_dev_link: bool = True,
    retry_attempts: int = 1,
    retry_delay_s: float = 2.0,
) -> None:
    """Verify an issue is linked to its branch/PR in GitHub's Development setting."""
    if not require_dev_link:
        return
    attempts = max(1, int(retry_attempts))
    for attempt in range(attempts):
        if attempt > 0 and isinstance(client, CachedGitHubClient):
            client.invalidate_dev_links(repo, issue_num)
        dev_links = client.get_issue_development_links(repo, issue_num)
        if is_branch_or_pr_linked(dev_links, branch_name, pr_number=pr_number):
            return
        if attempt + 1 < attempts and retry_delay_s > 0:
            time.sleep(retry_delay_s)

    if pr_number is not None:
        raise GovernanceError(
            f"{kind} #{issue_num} is not linked to PR #{pr_number} (branch '{branch_name}') "
            "in its GitHub Development setting (closedByPullRequestsReferences). "
            f"Link the PR via 'scripts/epic-ctl.sh link-dev {issue_num} {pr_number}'."
        )
    raise GovernanceError(
        f"{kind} #{issue_num} is not linked to branch '{branch_name}' in its GitHub Development "
        "setting (linkedBranches / closedByPullRequestsReferences). Create/link the branch "
        "via 'gh issue develop', 'scripts/epic-ctl.sh start-sub', or "
        f"'scripts/epic-ctl.sh link-branch {issue_num} {branch_name}'."
    )


def _list_active_branches_for_issue(
    client: Any,
    repo: str,
    issue_num: int,
    ref_prefix: str,
    branch_re: re.Pattern[str],
) -> list[str]:
    """Return sorted active branch names under `ref_prefix` matching `issue_num`."""
    matching_refs = client.list_matching_refs(repo, ref_prefix)
    active_branches: list[str] = []
    for ref_obj in matching_refs:
        if not isinstance(ref_obj, dict):
            continue
        ref_name = str(ref_obj.get("ref") or "")
        if not ref_name.startswith("refs/heads/"):
            continue
        branch_name = ref_name[len("refs/heads/") :]
        match = branch_re.match(branch_name)
        if match and int(match.group(1)) == issue_num:
            active_branches.append(branch_name)
    return sorted(set(active_branches))


def validate_sub_issue_active_branch_links(
    client: Any,
    repo: str,
    issue_num: int,
    issue: dict[str, Any],
    require_dev_link: bool = True,
    exclude_branches: set[str] | None = None,
) -> None:
    """When an open sub-issue has live `issue/<num>-*` branch(es), require Development links."""
    if not require_dev_link:
        return
    if str(issue.get("state") or "").lower() != "open":
        return

    excluded = exclude_branches or set()
    active_branches = [
        branch_name
        for branch_name in _list_active_branches_for_issue(
            client, repo, issue_num, "heads/issue/", ISSUE_BRANCH_RE
        )
        if branch_name not in excluded
    ]

    for branch_name in active_branches:
        validate_development_link(
            client,
            repo,
            issue_num,
            "Sub-issue",
            branch_name,
            require_dev_link=True,
            retry_attempts=1,
            retry_delay_s=0.0,
        )


def validate_super_issue_active_branch_links(
    client: Any,
    repo: str,
    issue_num: int,
    issue: dict[str, Any],
    require_dev_link: bool = True,
    exclude_branches: set[str] | None = None,
) -> None:
    """When an open super-issue has live `epic/<num>-*` branch(es), require Development links."""
    if not require_dev_link:
        return
    if str(issue.get("state") or "").lower() != "open":
        return

    excluded = exclude_branches or set()
    active_branches = [
        branch_name
        for branch_name in _list_active_branches_for_issue(
            client, repo, issue_num, "heads/epic/", EPIC_BRANCH_RE
        )
        if branch_name not in excluded
    ]

    for branch_name in active_branches:
        validate_development_link(
            client,
            repo,
            issue_num,
            "Super-issue",
            branch_name,
            require_dev_link=True,
            retry_attempts=1,
            retry_delay_s=0.0,
        )


def resolve_allowed_issue_types(client: Any, repo: str) -> frozenset[str]:
    """Return enabled Issue Type names for `repo`, falling back to `VALID_ISSUE_TYPES`."""
    getter = getattr(client, "list_repo_issue_types", None)
    raw_types = getter(repo) if callable(getter) else None
    if raw_types is None:
        return VALID_ISSUE_TYPES
    names: set[str] = set()
    for entry in raw_types:
        if isinstance(entry, dict):
            if entry.get("is_enabled", True) is not True:
                continue
            name = entry.get("name")
            if isinstance(name, str) and name.strip():
                names.add(name)
        elif isinstance(entry, str) and entry.strip():
            names.add(entry)
    if not names:
        raise GovernanceError(
            f"Repository '{repo}' has no enabled GitHub Issue Types. "
            "Enable Issue Types under Settings -> Planning -> Issue types "
            "(or opt out explicitly with --no-require-issue-type)."
        )
    return frozenset(names)


def validate_issue_type(
    issue: dict[str, Any],
    kind: str,
    number: int,
    require_issue_type: bool = True,
    allowed_types: frozenset[str] | set[str] | None = None,
) -> None:
    """When enabled, require a governed issue to have an enabled GitHub Issue Type."""
    if not require_issue_type:
        return
    valid_types = (
        frozenset(allowed_types)
        if allowed_types is not None
        else VALID_ISSUE_TYPES
    )
    type_name = extract_issue_type_name(issue)
    if not type_name or type_name not in valid_types:
        raise GovernanceError(
            f"{kind} #{number} must have a valid Issue Type in "
            f"{sorted(valid_types)}; found {type_name!r}."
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


def validate_super_blocked_by_sub_issues(
    client: Any,
    repo: str,
    super_num: int,
    sub_issues: list[dict[str, Any]],
    require_super_blocked_by: bool = True,
    retry_blocked_by: bool = False,
    retry_attempts: int = 6,
    retry_delay_s: float = 2.0,
) -> None:
    """Verify every same-repo sub-issue in `sub_issues` is in `super_num`'s `blocked_by`."""
    if not require_super_blocked_by:
        return
    same_repo_sub_nums = {
        int(sub["number"])
        for sub in sub_issues
        if "number" in sub and _is_same_repo_issue(sub, repo)
    }
    if not same_repo_sub_nums:
        return

    attempts = max(1, int(retry_attempts)) if retry_blocked_by else 1
    missing: list[int] = []
    for attempt in range(attempts):
        if attempt > 0 and isinstance(client, CachedGitHubClient):
            client.invalidate_blocked_by(repo, super_num)
        blockers = client.list_blocked_by(repo, super_num)
        same_repo_blocker_nums = {
            int(b["number"])
            for b in blockers
            if "number" in b and _is_same_repo_issue(b, repo)
        }
        missing = sorted(same_repo_sub_nums - same_repo_blocker_nums)
        if not missing:
            return
        if attempt + 1 < attempts and retry_delay_s > 0:
            time.sleep(retry_delay_s)

    missing_refs = ", ".join(f"#{n}" for n in missing)
    raise GovernanceError(
        f"Super-issue #{super_num} must be blocked-by all of its sub-issues; "
        f"missing blocked_by link(s) for {missing_refs}. "
        f"Run 'scripts/epic-ctl.sh sync-super-blockers {super_num}' to repair."
    )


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
    require_issue_type: bool = True,
    require_dev_link: bool = True,
    require_super_blocked_by: bool = True,
    retry_blocked_by: bool | None = None,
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
    allowed_types = (
        resolve_allowed_issue_types(client, repo) if require_issue_type else None
    )
    validate_issue_type(
        issue,
        "Sub-issue",
        issue_num,
        require_issue_type=require_issue_type,
        allowed_types=allowed_types,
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
        parent_live,
        "Super-issue",
        parent_num,
        require_issue_type=require_issue_type,
        allowed_types=allowed_types,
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

    if (
        require_super_blocked_by
        and _is_same_repo_issue(issue, repo)
        and _is_same_repo_issue(parent, repo)
        and _is_same_repo_issue(parent_live, repo)
    ):
        effective_retry_blocked_by = (
            retry_parent_link if retry_blocked_by is None else retry_blocked_by
        )
        validate_super_blocked_by_sub_issues(
            client,
            repo,
            parent_num,
            [issue],
            require_super_blocked_by=True,
            retry_blocked_by=effective_retry_blocked_by,
            retry_delay_s=retry_delay_s,
        )

    body = issue.get("body") or ""
    super_refs = [int(num) for num in SUPER_REF_RE.findall(body)]
    if super_refs and any(ref != parent_num for ref in super_refs):
        raise GovernanceError(
            f"Sub-issue #{issue_num} body references Super-Issue {super_refs}, "
            f"but native parent is #{parent_num}."
        )

    validate_sub_issue_active_branch_links(
        client, repo, issue_num, issue, require_dev_link=require_dev_link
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
    same_repo_subs = [s for s in sub_issues if _is_same_repo_issue(s, repo)]
    open_queue = sort_open_sub_issues_fifo(same_repo_subs)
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
    require_issue_type: bool = True,
    require_dev_link: bool = True,
    require_super_blocked_by: bool = True,
    retry_blocked_by: bool | None = None,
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
    allowed_types = (
        resolve_allowed_issue_types(client, repo) if require_issue_type else None
    )
    validate_issue_type(
        issue,
        "Super-issue",
        issue_num,
        require_issue_type=require_issue_type,
        allowed_types=allowed_types,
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
        if require_super_blocked_by:
            raise GovernanceError(
                f"Super-issue #{issue_num} must own at least one sub-issue and be "
                f"blocked-by its sub-issue(s). Add sub-issues via "
                f"'scripts/epic-ctl.sh add-sub {issue_num} ...' and run "
                f"'scripts/epic-ctl.sh sync-super-blockers {issue_num}'."
            )
        raise GovernanceError(
            f"Super-issue #{issue_num} must own at least one sub-issue before PR validation."
        )

    effective_retry_blocked_by = (
        retry_parent_link if retry_blocked_by is None else retry_blocked_by
    )
    validate_super_blocked_by_sub_issues(
        client,
        repo,
        issue_num,
        sub_issues,
        require_super_blocked_by=require_super_blocked_by,
        retry_blocked_by=effective_retry_blocked_by,
        retry_delay_s=retry_delay_s,
    )

    for child in sub_issues:
        if not _is_same_repo_issue(child, repo):
            continue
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
            require_dev_link=require_dev_link,
            require_super_blocked_by=require_super_blocked_by,
            retry_blocked_by=False,
        )

    validate_super_issue_active_branch_links(
        client, repo, issue_num, issue, require_dev_link=require_dev_link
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
    require_issue_type: bool = True,
    require_dev_link: bool = True,
    require_super_blocked_by: bool = True,
    require_sub_issues: bool = False,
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
            require_sub_issues=require_sub_issues,
            retry_parent_link=False,
            retry_delay_s=retry_delay_s,
            issue_data=issue,
            require_assignee=require_assignee,
            require_issue_type=require_issue_type,
            require_dev_link=require_dev_link,
            require_super_blocked_by=require_super_blocked_by,
            retry_blocked_by=retry_parent_link,
            check_dependency_deadlocks=True,
            prefetched_parent=parent,
            parent_fetched=True,
            prefetched_sub_issues=sub_issues,
        )
        if audited is not None:
            audited.add(issue_num)
            for child in validated_subs:
                if _is_same_repo_issue(child, repo):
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
            require_dev_link=require_dev_link,
            require_super_blocked_by=require_super_blocked_by,
            retry_blocked_by=retry_parent_link,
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
    require_issue_type: bool = True,
    require_dev_link: bool = True,
    require_super_blocked_by: bool = True,
    require_sub_issues: bool | None = None,
    rerun_workflow: str | None = None,
) -> int:
    """Execute `enforce-issues` governance audit."""
    cached_client: Any = (
        client if isinstance(client, CachedGitHubClient) else CachedGitHubClient(client)
    )
    trigger_retry = event_name == "issues"
    effective_require_sub_issues = (
        require_sub_issues
        if require_sub_issues is not None
        else (event_name != "issues")
    )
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
                require_dev_link=require_dev_link,
                require_super_blocked_by=require_super_blocked_by,
                require_sub_issues=effective_require_sub_issues,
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
            require_dev_link=require_dev_link,
            require_super_blocked_by=require_super_blocked_by,
            require_sub_issues=effective_require_sub_issues,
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
    require_issue_type: bool = True,
    require_dev_link: bool = True,
    require_super_blocked_by: bool = True,
    retry_delay_s: float = 2.0,
) -> int:
    """Validate a leaf PR (`issue/<sub_num>-<slug>` -> `epic/<super_num>-<slug>`)."""
    base_ref = str(pr["base"]["ref"])
    head_ref = str(pr["head"]["ref"])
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
            f"Branch '{head_ref}' must be strictly ahead of the current tip of "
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
        require_dev_link=False,
        require_super_blocked_by=require_super_blocked_by,
        check_dependency_deadlocks=False,
    )
    if super_issue.get("state") != "open":
        raise GovernanceError(f"Super-issue #{super_num} must be open.")

    same_repo_subs = [s for s in all_subs if _is_same_repo_issue(s, repo)]
    sub_by_num = {int(s["number"]): s for s in same_repo_subs}
    if sub_num not in sub_by_num:
        raise GovernanceError(
            f"Sub-issue #{sub_num} is not a direct child of super-issue #{super_num}."
        )
    if sub_by_num[sub_num].get("state") != "open":
        raise GovernanceError(
            f"Sub-issue #{sub_num} must be open while its PR is pending."
        )

    queue = sort_open_sub_issues_fifo(same_repo_subs)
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

    validate_development_link(
        client,
        repo,
        sub_num,
        "Sub-issue",
        head_ref,
        pr_number=int(pr["number"]),
        require_dev_link=require_dev_link,
        retry_attempts=4,
        retry_delay_s=retry_delay_s,
    )
    validate_sub_issue_active_branch_links(
        client,
        repo,
        sub_num,
        sub_by_num[sub_num],
        require_dev_link=require_dev_link,
        exclude_branches={head_ref},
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
    require_issue_type: bool = True,
    require_dev_link: bool = True,
    require_super_blocked_by: bool = True,
    retry_delay_s: float = 2.0,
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
        require_dev_link=False,
        require_super_blocked_by=require_super_blocked_by,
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

    super_blockers = client.list_blocked_by(repo, super_num)
    open_super_blockers = sorted(
        {
            _format_blocker_ref(blocker, repo)
            for blocker in super_blockers
            if str(blocker.get("state", "")).lower() == "open" and "number" in blocker
        },
        key=lambda ref: (
            ref.split("#")[0],
            int(ref.split("#")[1]),
        ),
    )
    if open_super_blockers:
        raise GovernanceError(
            f"Final integration PR into '{main_branch}' blocked: super-issue #{super_num} "
            f"is blocked by open issue(s): {', '.join(open_super_blockers)}. "
            "Resolve open blocking dependencies before merging."
        )

    validate_development_link(
        client,
        repo,
        super_num,
        "Super-issue",
        head_ref,
        pr_number=int(pr["number"]),
        require_dev_link=require_dev_link,
        retry_attempts=4,
        retry_delay_s=retry_delay_s,
    )
    validate_super_issue_active_branch_links(
        client,
        repo,
        super_num,
        super_issue,
        require_dev_link=require_dev_link,
        exclude_branches={head_ref},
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
    require_issue_type: bool = True,
    allow_non_epic_prs: bool = False,
    require_dev_link: bool = True,
    require_super_blocked_by: bool = True,
    retry_delay_s: float = 2.0,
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
            require_dev_link=require_dev_link,
            require_super_blocked_by=require_super_blocked_by,
            retry_delay_s=retry_delay_s,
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
            require_dev_link=require_dev_link,
            require_super_blocked_by=require_super_blocked_by,
            retry_delay_s=retry_delay_s,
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
        "--require-assignee",
        dest="require_assignee",
        action="store_true",
        help="(Default) Require governed issues to have at least one assignee",
    )
    p_issues.add_argument(
        "--no-require-assignee",
        dest="require_assignee",
        action="store_false",
        help="Disable requirement that governed issues have at least one assignee",
    )
    p_issues.add_argument(
        "--require-dev-link",
        dest="require_dev_link",
        action="store_true",
        help=(
            "(Default) Require open issues with live issue/* or epic/* branches "
            "to be linked in their GitHub Development setting"
        ),
    )
    p_issues.add_argument(
        "--no-require-dev-link",
        dest="require_dev_link",
        action="store_false",
        help=(
            "Disable requirement that open issues with live issue/* or epic/* branches "
            "be linked in their GitHub Development setting"
        ),
    )
    p_issues.add_argument(
        "--require-issue-type",
        dest="require_issue_type",
        action="store_true",
        help=(
            "(Default; backward-compatible alias) Require governed issues to have "
            "an enabled native GitHub Issue Type"
        ),
    )
    p_issues.add_argument(
        "--no-require-issue-type",
        dest="require_issue_type",
        action="store_false",
        help="Disable requirement that governed issues have an enabled GitHub Issue Type",
    )
    p_issues.add_argument(
        "--require-super-blocked-by",
        dest="require_super_blocked_by",
        action="store_true",
        help=(
            "(Default) Require every super-issue to be blocked-by all of its "
            "same-repo sub-issues"
        ),
    )
    p_issues.add_argument(
        "--no-require-super-blocked-by",
        dest="require_super_blocked_by",
        action="store_false",
        help="Disable requirement that super-issues be blocked-by all of their sub-issues",
    )
    p_issues.add_argument(
        "--require-sub-issues",
        dest="require_sub_issues",
        action="store_true",
        help=(
            "Require super-issues to own >= 1 sub-issue even on `issues` events "
            "(enabled automatically on `schedule` and `workflow_dispatch`)"
        ),
    )
    p_issues.add_argument(
        "--no-require-sub-issues",
        dest="require_sub_issues",
        action="store_false",
        help="Allow super-issues with zero sub-issues during `enforce-issues` audits",
    )
    p_issues.set_defaults(
        require_assignee=True,
        require_dev_link=True,
        require_issue_type=True,
        require_super_blocked_by=True,
        require_sub_issues=None,
    )

    p_pr = sub.add_parser("validate-pr", help="Validate PR topology and P0..Pn FIFO gate")
    p_pr.add_argument("--repo", required=True, help="Repository owner/name")
    p_pr.add_argument("--pr", required=True, type=int, help="Pull Request number")
    p_pr.add_argument("--main-branch", default="main", help="Default repository branch")
    p_pr.add_argument(
        "--require-assignee",
        dest="require_assignee",
        action="store_true",
        help="(Default) Require governed PRs and issues to have at least one assignee",
    )
    p_pr.add_argument(
        "--no-require-assignee",
        dest="require_assignee",
        action="store_false",
        help="Disable requirement that governed PRs and issues have at least one assignee",
    )
    p_pr.add_argument(
        "--require-dev-link",
        dest="require_dev_link",
        action="store_true",
        help=(
            "(Default) Require governed PRs and active branches to be linked in "
            "GitHub's Development setting"
        ),
    )
    p_pr.add_argument(
        "--no-require-dev-link",
        dest="require_dev_link",
        action="store_false",
        help=(
            "Disable requirement that governed PRs/branches be linked to their "
            "issue in GitHub's Development setting"
        ),
    )
    p_pr.add_argument(
        "--require-issue-type",
        dest="require_issue_type",
        action="store_true",
        help=(
            "(Default; backward-compatible alias) Require governed issues to have "
            "an enabled native GitHub Issue Type"
        ),
    )
    p_pr.add_argument(
        "--no-require-issue-type",
        dest="require_issue_type",
        action="store_false",
        help="Disable requirement that governed issues have an enabled GitHub Issue Type",
    )
    p_pr.add_argument(
        "--require-super-blocked-by",
        dest="require_super_blocked_by",
        action="store_true",
        help=(
            "(Default) Require super-issues to be blocked-by all of their "
            "same-repo sub-issues"
        ),
    )
    p_pr.add_argument(
        "--no-require-super-blocked-by",
        dest="require_super_blocked_by",
        action="store_false",
        help="Disable requirement that super-issues be blocked-by all of their sub-issues",
    )
    p_pr.add_argument(
        "--allow-non-epic-prs",
        action="store_true",
        help=(
            "Allow PRs whose head branch does not start with 'epic/' or 'issue/' "
            "(e.g., Dependabot or chore PRs targeting the default branch)"
        ),
    )
    p_pr.set_defaults(
        require_assignee=True,
        require_dev_link=True,
        require_issue_type=True,
        require_super_blocked_by=True,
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
                require_assignee=bool(args.require_assignee),
                require_issue_type=bool(args.require_issue_type),
                require_dev_link=bool(args.require_dev_link),
                require_super_blocked_by=bool(args.require_super_blocked_by),
                require_sub_issues=args.require_sub_issues,
                rerun_workflow=args.rerun_workflow or None,
            )
        if args.command == "validate-pr":
            return cmd_validate_pr(
                client,
                repo=args.repo,
                pr_number=int(args.pr),
                main_branch=args.main_branch,
                require_assignee=bool(args.require_assignee),
                require_issue_type=bool(args.require_issue_type),
                allow_non_epic_prs=bool(args.allow_non_epic_prs),
                require_dev_link=bool(args.require_dev_link),
                require_super_blocked_by=bool(args.require_super_blocked_by),
            )
    except GovernanceError as exc:
        print(f"GOVERNANCE ERROR: {exc}", file=sys.stderr)
        return 1
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
