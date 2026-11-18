#!/usr/bin/env bash
# ==============================================================================
# epic-ctl.sh — Deterministic CLI Helper for the Antigravity @github-epic Skill
# ==============================================================================
set -Eeuo pipefail
IFS=$'\n\t'

cmd="${1:-help}"
shift || true

ensure_clean_and_authed() {
  if [[ -n "$(git status --porcelain)" ]]; then
    echo "ERROR: Working tree is dirty. Commit or stash changes before running @github-epic." >&2
    exit 1
  fi
  gh auth status >/dev/null
}

default_branch() {
  gh repo view --json defaultBranchRef -q '.defaultBranchRef.name'
}

bootstrap_labels() {
  gh label create "super-issue" --color "5319E7" --description "Top-level parent super-issue" --force >/dev/null
  gh label create "epic-esque"  --color "6F42C1" --description "Required epic-level classification for super-issues" --force >/dev/null
  gh label create "wow"         --color "D93F0B" --description "Required governance marker for super-issues" --force >/dev/null
  gh label create "sub-issue"   --color "0075CA" --description "Direct child issue of a super-issue (leaf node only)" --force >/dev/null
  gh label create "issue"       --color "0E8A16" --description "Required issue classification for sub-issues" --force >/dev/null
  gh label create "work"        --color "FBCA04" --description "Required actionable work marker for sub-issues" --force >/dev/null
  gh label create "P1"          --color "B60205" --description "Priority 1 (highest execution order, FIFO within tier)" --force >/dev/null
  gh label create "P2"          --color "D93F0B" --description "Priority 2 (addressed after all P1 issues, FIFO within tier)" --force >/dev/null
  gh label create "P3"          --color "FBCA04" --description "Priority 3 (addressed after all P2 issues, FIFO within tier)" --force >/dev/null
}

case "${cmd}" in
  preflight)
    ensure_clean_and_authed
    DEF_BR="$(default_branch)"
    git checkout "${DEF_BR}"
    git pull --ff-only origin "${DEF_BR}"
    bootstrap_labels
    echo "OK: Preflight passed on default branch '${DEF_BR}' and canonical labels verified."
    ;;

  create-super)
    # Usage: epic-ctl.sh create-super "<title>" "<kebab-slug>" "<body>"
    title="${1:?Missing super-issue title}"
    slug="${2:?Missing branch kebab-slug}"
    body="${3:-Super-issue tracking branch-isolated priority-FIFO implementation.}"
    ensure_clean_and_authed
    bootstrap_labels
    DEF_BR="$(default_branch)"
    git checkout "${DEF_BR}"
    git pull --ff-only origin "${DEF_BR}"

    epic_url="$(gh issue create \
      --title "${title}" \
      --label "super-issue,epic-esque,wow" \
      --body "${body}")"
    epic_num="$(basename "${epic_url}")"

    branch_name="epic/${epic_num}-${slug}"
    git checkout -b "${branch_name}" "${DEF_BR}" >/dev/null 2>&1
    git push -u origin "${branch_name}" >/dev/null 2>&1
    printf '%s\n' "${epic_num}"
    ;;

  add-sub)
    # Usage: epic-ctl.sh add-sub <super_num> <P1..Pn> "<title>" "<body>"
    super_num="${1:?Missing parent super-issue number}"
    priority_lbl="${2:?Missing priority label (e.g. P1, P2, P3)}"
    title="${3:?Missing sub-issue title}"
    body="${4:-}"

    if [[ ! "${priority_lbl}" =~ ^P[1-9][0-9]*$ ]]; then
      echo "ERROR: Invalid priority label '${priority_lbl}'. Expected P1, P2, P3, ..., P<n>." >&2
      exit 1
    fi

    # Client-side guard: forbid creating a sub-issue under another sub-issue!
    if gh api "repos/{owner}/{repo}/issues/${super_num}/parent" >/dev/null 2>&1; then
      echo "ERROR: Issue #${super_num} already has a parent; nested sub-issues are strictly forbidden." >&2
      exit 1
    fi

    parent_labels="$(gh issue view "${super_num}" --json labels -q '[.labels[].name] | join(",")')"
    if [[ ",${parent_labels}," == *",sub-issue,"* ]]; then
      echo "ERROR: Issue #${super_num} is labeled 'sub-issue'; nested sub-issues are strictly forbidden." >&2
      exit 1
    fi

    # Ensure dynamic P<n> label exists if > P3
    gh label create "${priority_lbl}" --color "1D76DB" \
      --description "Priority ${priority_lbl#P} (FIFO within tier)" --force >/dev/null

    full_body="Super-Issue: #${super_num}"$'\n\n'"${body}"
    sub_url="$(gh issue create \
      --title "${title}" \
      --label "sub-issue,issue,work,${priority_lbl}" \
      --body "${full_body}")"
    sub_num="$(basename "${sub_url}")"

    sub_id="$(gh api "repos/{owner}/{repo}/issues/${sub_num}" --jq '.id')"
    gh api --method POST "repos/{owner}/{repo}/issues/${super_num}/sub_issues" \
      -F sub_issue_id="${sub_id}" >/dev/null

    # Sleep 1s so consecutive sub-issues receive distinct ISO-8601 created_at timestamps for strict FIFO.
    sleep 1
    printf '%s\n' "${sub_num}"
    ;;

  next)
    # Usage: epic-ctl.sh next <super_num>
    # Prints the next open sub-issue number ordered by (P<n> integer asc, created_at asc, number asc) or NONE.
    super_num="${1:?Missing super-issue number}"
    next_num="$(gh api --paginate "repos/{owner}/{repo}/issues/${super_num}/sub_issues" \
      --jq '
        [ .[]
          | select(.state == "open")
          | . as $iss
          | ( [ $iss.labels[]?.name | select(test("^P[1-9][0-9]*$")) | ltrimstr("P") | tonumber ] | min // 999999999 ) as $prank
          | { number: $iss.number, prank: $prank, created_at: $iss.created_at }
        ]
        | sort_by(.prank, .created_at, .number)
        | .[0].number // "NONE"
      ')"
    printf '%s\n' "${next_num}"
    ;;

  *)
    cat <<USAGE
Usage: $(basename "$0") <command> [args...]

Commands:
  preflight                                      Verify clean git tree, auth, sync default branch, bootstrap labels
  create-super "<title>" "<slug>" "<body>"       Create super-issue (super-issue,epic-esque,wow) + push epic/<num>-<slug>
  add-sub <super_num> <P1..Pn> "<title>" "<body>" Create flat leaf sub-issue (sub-issue,issue,work,P<n>) with FIFO spacing
  next <super_num>                               Print next required open sub-issue number by P1..Pn + FIFO created_at
USAGE
    ;;
esac
