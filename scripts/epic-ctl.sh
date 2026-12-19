#!/usr/bin/env bash
# ==============================================================================
# epic-ctl.sh — Deterministic CLI Helper for the Antigravity @github-epic Skill
# ==============================================================================
set -Eeuo pipefail
IFS=$'\n\t'

# Cached per-invocation metadata (never hardcoded; always dynamically discovered).
REPO_NWO=""
REPO_OWNER=""
REPO_NAME=""
GH_LOGIN=""
GH_LOGIN_ERROR=""
DEFAULT_ASSIGNEE=""
DEFAULT_ASSIGNEE_SOURCE=""
CODEOWNERS_FOUND_PATH=""
CODEOWNERS_CONTENT=""
REPO_CAPS_LOADED="false"
REPO_CAPS_TSV=""
REPO_HAS_PLANNING_STATUSES="false"
REPO_CAN_SEE_ISSUE_FIELDS="false"

# Cached per-invocation Projects v2 fallback metadata (lazily discovered only when native features are unavailable).
PROJECT_FALLBACK_LOADED="false"
PROJECT_FALLBACK_AVAILABLE="false"
PROJECT_FALLBACK_ID=""
PROJECT_FALLBACK_NUMBER=""
PROJECT_FALLBACK_OWNER=""
PROJECT_FALLBACK_TITLE=""
PROJECT_FALLBACK_FIELDS_TSV=""
PROJECT_ITEM_CACHE_TSV=""
PROJECT_LAST_ITEM_ID=""

# ------------------------------------------------------------------------------
# Logging, usage, and validation helpers
# ------------------------------------------------------------------------------

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

warn() {
  printf 'WARN: %s\n' "$*" >&2
}

info() {
  printf 'INFO: %s\n' "$*" >&2
}

print_usage() {
  cat <<USAGE
Usage: $(basename "$0") <command> [args...]

Commands:
  preflight [--ensure-fields]
      Verify clean git tree, gh auth, pull default branch, bootstrap 9 canonical
      labels, optionally enable missing native Issue Fields (--ensure-fields or
      EPIC_AUTO_ENABLE_FIELDS=1|true|on), and log discovered repo capabilities.

  bootstrap-fields [--best-effort]
      Create missing canonical owner-level native Issue Fields (Priority, Effort,
      Start date — never Target date) via GraphQL createIssueField.

  create-super "<title>" "<slug>" ["<body>"] [options]
      Create super-issue (super-issue,epic-esque,wow), assign default CODEOWNER
      (or authenticated gh user), infer/validate native Issue Type (never unset),
      set Priority/Start date/Status, apply links, verify post-write assignee &
      Issue Type, and create/link epic/<num>-<slug> in Development.
      Options:
        --type <Name|auto>                       (default: auto, inferred from epic goal)
        --no-require-issue-type                  (opt out only if repo has 0 enabled types)
        --priority-field Urgent|High|Medium|Low  (default: High)
        --status Todo|Backlog                    (default: Todo)
        --blocked-by <csv>
        --blocking <csv>
        --relates-to <csv>

  add-sub <super_num> <P0..Pn> "<title>" ["<body>"] [options]
      Create flat leaf sub-issue (sub-issue,issue,work,P<n>), link native parent,
      immediately link #<super_num> blocked-by #<sub_num>, verify/repair default
      assignee & Issue Type on both super and sub, set Priority/Start date/Status,
      and apply links.
      Options:
        --type <Name|auto>                       (default: auto, inferred from description)
        --no-require-issue-type                  (opt out only if repo has 0 enabled types)
        --priority-field Urgent|High|Medium|Low  (default: P0->Urgent/High, P1->High, P2->Medium, P3+->Low)
        --status Todo|Backlog                    (default: Todo)
        --blocked-by <csv>
        --blocking <csv>
        --relates-to <csv>

  next <super_num>
      Print next open sub-issue number by (P<n>, created_at, number) or NONE.
      Warns on stderr if head-of-queue has open blocked_by dependencies.

  start-sub <super_num> <sub_num> <slug> [--no-require-issue-type]
      Verify FIFO head & zero open blockers, verify/repair #<super_num> blocked-by
      #<sub_num>, sync epic branch, create/link issue/<sub_num>-<slug> in
      Development (gh issue develop / createLinkedBranch), ensure default assignee
      & Issue Type on super and sub, and set status to In progress.

  open-leaf-pr <super_num> <sub_num> "<conventional_title>" ["<body>"] [--draft] [--no-require-issue-type]
      Validate branch & title, verify/repair #<super_num> blocked-by #<sub_num>,
      verify/repair assignee & Issue Type on super/sub/PR, verify/link branch in
      Development, ensure Super-Issue/Implements refs, push branch, create PR
      targeting epic branch, link PR in Development via addCloseIssueReferences,
      and set status.

  complete-sub <super_num> <sub_num> <pr_num> [options]
      Ensure default assignee & Issue Type on super/sub/PR, verify/repair
      #<super_num> blocked-by #<sub_num>, watch checks, ensure/verify Development
      PR link (includeClosedPrs: true), merge PR, optionally set Effort,
      transition sub-issue to Done, optionally record compute-cost comment, and
      sync epic branch.
      Options:
        --effort High|Medium|Low
        --merge-method rebase|squash             (default: rebase)
        --compute-cost                           (enable opt-in cost comment)
        --cost-json <path|->                     (JSON telemetry file or stdin)
        --cost-text <str>                        (raw /stats telemetry text)
        --no-require-issue-type                  (opt out only if repo has 0 enabled types)

  open-final-pr <super_num> "<conventional_title>" ["<body>"] [--draft] [--no-require-issue-type]
      Verify next == NONE, run sync-super-blockers and verify zero open blockers
      on #<super_num>, verify/repair assignee & Issue Type on super & PR, validate
      title, ensure Super-Issue/Closes refs, push epic branch, create PR targeting
      default branch, explicitly link PR in Development via addCloseIssueReferences,
      and transition super-issue to In review (unless --draft).

  complete-epic <super_num> <pr_num> [options]
      Verify next == NONE, run sync-super-blockers and verify zero open blockers
      on #<super_num>, ensure default assignee & Issue Type on super & PR, watch
      checks, ensure/verify Development PR link (includeClosedPrs: true), merge
      PR, optionally set Effort, transition super-issue to Done, optionally record
      compute-cost comment, and sync default branch.
      Options:
        --effort High|Medium|Low
        --merge-method rebase|squash             (default: rebase)
        --compute-cost                           (enable opt-in cost comment)
        --cost-json <path|->                     (JSON telemetry file or stdin)
        --cost-text <str>                        (raw /stats telemetry text)
        --no-require-issue-type                  (opt out only if repo has 0 enabled types)

Atomic Helpers:
  assign-default <num>
  assign-self <num>
  infer-type <super|sub> --title "<title>" [--body "<body>" | --body-file <path|->]
  ensure-type <issue_num> [--role super|sub] [--type <Name|auto>] [--no-require-issue-type]
  set-type <issue_num> <Name> [--no-require-issue-type]
  set-status <issue_num> <Backlog|Todo|In progress|In review|Done|Not planned|Duplicate>
  set-field <issue_num> <field_name> <value>
  set-effort <issue_num> <High|Medium|Low>
  sync-super-blockers <super_num>
  link <issue_num> <blocked-by|blocking|relates-to> <target_num>
  link-branch <issue_num> <branch_name> [base_ref] [--base <base_branch>] [--checkout]
  link-branch <issue_num> --branch <b1> [--branch <b2> ...] [--base <base_branch>]
  link-dev <issue_num> <pr_num> [<pr_num> ...]
  record-cost <issue_num> [--cost-json <path|->] [--cost-text <str>] [--source <auto|ccusage|otel|json|cmd|text>]

Environment Variables:
  EPIC_AUTO_ENABLE_FIELDS    Set to 1|true|on to run best-effort field bootstrap in preflight.
  EPIC_PROJECT_NUMBER        Explicit Projects v2 fallback project number (optional).
  EPIC_PROJECT_OWNER         Explicit Projects v2 fallback project owner login (optional).
  EPIC_COMPUTE_COST          Opt-in cost comment mode: 1|true|on|auto|ccusage|otel|json|cmd|text (default: off).
  EPIC_COMPUTE_COST_CMD      Shell command producing cost JSON or /stats text.
  EPIC_COMPUTE_COST_FILE     Path to ccusage, OTLP metrics, Claude/normalized JSON, or /stats text.
  EPIC_COMPUTE_COST_SESSION  Session ID passed to 'ccusage session --id <id> --json --offline'.
USAGE
}

usage_err() {
  printf 'ERROR: %s\n' "$*" >&2
  print_usage >&2
  exit 2
}

join_by() {
  local delim="$1"
  shift || true
  local out="" item=""
  for item in "$@"; do
    if [[ -n "${out}" ]]; then
      out+="${delim}${item}"
    else
      out="${item}"
    fi
  done
  printf '%s' "${out}"
}

lowercase() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

maybe_sleep() {
  local secs="$1"
  if [[ "${EPIC_CTL_NO_SLEEP:-0}" != "1" ]]; then
    sleep "${secs}"
  fi
}

validate_pos_int() {
  local val="$1"
  local desc="${2:-number}"
  if [[ ! "${val}" =~ ^[1-9][0-9]*$ ]]; then
    die "Invalid ${desc} '${val}'. Expected a positive integer."
  fi
}

validate_slug() {
  local slug="$1"
  if [[ ! "${slug}" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]]; then
    die "Invalid kebab-slug '${slug}'. Expected lowercase alphanumeric segments matching ^[a-z0-9]+(-[a-z0-9]+)*$."
  fi
}

validate_priority_label() {
  local lbl="$1"
  if [[ ! "${lbl}" =~ ^P(0|[1-9][0-9]*)$ ]]; then
    die "Invalid priority label '${lbl}'. Expected P0, P1, P2, ..., P<n> (no leading zeros)."
  fi
}

validate_issue_type_arg() {
  local val="$1"
  if [[ -z "${val}" || "${val}" == *$'\n'* || "${val}" == *$'\r'* || "${val}" == *$'\t'* ]]; then
    die "Invalid issue type '${val}'. Expected 'auto' or a non-empty enabled repository Issue Type name."
  fi
}

validate_issue_role_arg() {
  local val="$1"
  case "${val}" in
    super|sub) ;;
    *) die "Invalid issue role '${val}'. Expected 'super' or 'sub'." ;;
  esac
}

validate_priority_field_arg() {
  local val="$1"
  case "${val}" in
    Urgent|High|Medium|Low) ;;
    *) die "Invalid priority field value '${val}'. Expected one of: Urgent, High, Medium, Low." ;;
  esac
}

validate_create_status_arg() {
  local val="$1"
  case "${val}" in
    Todo|Backlog) ;;
    *) die "Invalid initial status '${val}'. Expected one of: Todo, Backlog." ;;
  esac
}

validate_any_status_arg() {
  local val="$1"
  case "${val}" in
    "Backlog"|"Todo"|"In progress"|"In review"|"Done"|"Not planned"|"Duplicate") ;;
    *)
      die "Invalid status '${val}'. Expected one of: Backlog, Todo, In progress, In review, Done, Not planned, Duplicate."
      ;;
  esac
}

validate_effort_arg() {
  local val="$1"
  case "${val}" in
    High|Medium|Low) ;;
    *) die "Invalid effort value '${val}'. Expected one of: High, Medium, Low." ;;
  esac
}

validate_merge_method_arg() {
  local val="$1"
  case "${val}" in
    rebase|squash) ;;
    *) die "Invalid merge method '${val}'. Expected one of: rebase, squash." ;;
  esac
}

validate_cost_source_arg() {
  local val="$1"
  case "${val}" in
    auto|ccusage|otel|json|cmd|text) ;;
    *) die "Invalid compute cost source '${val}'. Expected one of: auto, ccusage, otel, json, cmd, text." ;;
  esac
}

is_truthy_flag() {
  local val_lc=""
  val_lc="$(lowercase "${1:-}")"
  case "${val_lc}" in
    1|true|on) return 0 ;;
    *) return 1 ;;
  esac
}

# Prints normalized mode (auto|ccusage|otel|json|cmd|text) and returns 0 when
# EPIC_COMPUTE_COST is enabled; returns 1 when disabled or unset.
resolve_compute_cost_env_mode() {
  local raw="${EPIC_COMPUTE_COST:-}"
  raw="${raw#"${raw%%[![:space:]]*}"}"
  raw="${raw%"${raw##*[![:space:]]}"}"
  local val_lc=""
  val_lc="$(lowercase "${raw}")"
  case "${val_lc}" in
    ""|0|off|false)
      return 1
      ;;
    1|true|on|auto)
      printf 'auto\n'
      return 0
      ;;
    ccusage|otel|json|cmd|text)
      printf '%s\n' "${val_lc}"
      return 0
      ;;
    *)
      warn "Unrecognized EPIC_COMPUTE_COST value '${raw}'; treating as disabled (expected: 1|true|on|auto|ccusage|otel|json|cmd|text or 0|false|off)."
      return 1
      ;;
  esac
}

validate_csv_issue_nums() {
  local csv="$1"
  local flag_name="$2"
  [[ -n "${csv}" ]] || die "Option ${flag_name} requires a non-empty comma-separated list of issue numbers."
  if [[ "${csv}" == ,* || "${csv}" == *, || "${csv}" == *,,* ]]; then
    die "Invalid CSV '${csv}' for ${flag_name}: empty entries are not allowed."
  fi
  local -a items=()
  local item=""
  IFS=',' read -r -a items <<< "${csv}"
  for item in "${items[@]}"; do
    validate_pos_int "${item}" "${flag_name} target issue number"
  done
}

validate_conventional_title() {
  local title="$1"
  local num="$2"
  local title_re="^[a-z]+(\([^)]+\))?!?: .+ \(#${num}\)$"
  if [[ ! "${title}" =~ ${title_re} ]]; then
    die "PR title '${title}' must follow Conventional Commits and end with '(#${num})'."
  fi
}

# ------------------------------------------------------------------------------
# Git, auth, and repository discovery helpers
# ------------------------------------------------------------------------------

ensure_clean_and_authed() {
  if [[ -n "$(git status --porcelain)" ]]; then
    die "Working tree is dirty. Commit or stash changes before running @github-epic."
  fi
  gh auth status >/dev/null
}

parse_origin_repo_spec() {
  local url=""
  url="$(git remote get-url origin 2>/dev/null || true)"
  [[ -n "${url}" ]] || return 1

  local host="" owner="" repo=""
  local ssh_scp_re='^git@([A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+):([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)$'
  local url_re='^(ssh|https?)://([^@/:]+@)?([A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+)(:[0-9]+)?/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/?$'

  if [[ "${url}" =~ ${ssh_scp_re} ]]; then
    host="${BASH_REMATCH[1]}"
    owner="${BASH_REMATCH[3]}"
    repo="${BASH_REMATCH[4]}"
  elif [[ "${url}" =~ ${url_re} ]]; then
    host="${BASH_REMATCH[3]}"
    owner="${BASH_REMATCH[6]}"
    repo="${BASH_REMATCH[7]}"
  else
    return 1
  fi

  repo="${repo%.git}"
  if [[ -z "${owner}" || -z "${repo}" || "${owner}" == "." || "${owner}" == ".." || "${repo}" == "." || "${repo}" == ".." ]]; then
    return 1
  fi

  if [[ "$(lowercase "${host}")" == "github.com" ]]; then
    printf '%s/%s\n' "${owner}" "${repo}"
  else
    printf '%s/%s/%s\n' "${host}" "${owner}" "${repo}"
  fi
}

resolve_repo() {
  if [[ -z "${REPO_NWO}" ]]; then
    local repo_spec=""
    if [[ -n "${GH_REPO:-}" ]]; then
      repo_spec="${GH_REPO}"
    else
      repo_spec="$(parse_origin_repo_spec || true)"
    fi

    if [[ -n "${repo_spec}" ]]; then
      REPO_NWO="$(gh repo view "${repo_spec}" --json nameWithOwner --jq '.nameWithOwner')"
    else
      REPO_NWO="$(gh repo view --json nameWithOwner --jq '.nameWithOwner')"
    fi

    if [[ "${REPO_NWO}" != */* ]]; then
      die "Could not resolve repository 'owner/name' via 'gh repo view'."
    fi
    REPO_OWNER="${REPO_NWO%%/*}"
    REPO_NAME="${REPO_NWO#*/}"

    local repo_host=""
    if [[ -n "${repo_spec}" ]]; then
      local stripped_spec="${repo_spec#https://}"
      stripped_spec="${stripped_spec#http://}"
      stripped_spec="${stripped_spec%/}"
      if [[ "${stripped_spec}" == */*/* ]]; then
        repo_host="${stripped_spec%%/*}"
      fi
    fi
    if [[ -n "${repo_host}" && "$(lowercase "${repo_host}")" != "github.com" ]]; then
      export GH_REPO="${repo_host}/${REPO_NWO}"
    else
      export GH_REPO="${REPO_NWO}"
    fi
  fi
}

validate_assignee_login() {
  local login="$1"
  local context="${2:-assignee}"
  if [[ -z "${login}" || "${login}" == "null" || "${login}" == @* || "${login}" == *$'\n'* || "${login}" =~ [[:space:]] ]]; then
    die "Invalid ${context} login '${login:-<empty>}': expected a bare GitHub username (never empty, 'null', or '@'-prefixed)."
  fi
}

try_resolve_login() {
  GH_LOGIN_ERROR=""
  if [[ -n "${GH_LOGIN}" ]]; then
    if [[ "${GH_LOGIN}" == "null" || "${GH_LOGIN}" == @* || "${GH_LOGIN}" == *$'\n'* || "${GH_LOGIN}" =~ [[:space:]] ]]; then
      GH_LOGIN_ERROR="Invalid cached GitHub login '${GH_LOGIN}' (expected a bare username, never empty, 'null', or '@'-prefixed)."
      GH_LOGIN=""
      return 1
    fi
    return 0
  fi

  local out="" rc=0
  out="$(gh api user --jq '.login // ""' 2>&1)" || rc=$?
  out="${out%$'\r'}"
  if (( rc != 0 )); then
    GH_LOGIN_ERROR="Could not resolve authenticated GitHub username via 'gh api user' (exit ${rc}): ${out}"
    return 1
  fi
  if [[ -z "${out}" || "${out}" == "null" || "${out}" == @* || "${out}" == *$'\n'* || "${out}" =~ [[:space:]] ]]; then
    GH_LOGIN_ERROR="Invalid authenticated GitHub username '${out:-<empty>}' returned by 'gh api user' (expected a bare username, never empty, 'null', or '@'-prefixed)."
    return 1
  fi
  GH_LOGIN="${out}"
  return 0
}

resolve_login() {
  if ! try_resolve_login; then
    die "${GH_LOGIN_ERROR} Authenticate a user account via 'gh auth login', or configure an assignable individual default owner in CODEOWNERS."
  fi
}

# Loads the highest-precedence CODEOWNERS file per GitHub rules:
#   1. .github/CODEOWNERS
#   2. CODEOWNERS
#   3. docs/CODEOWNERS
# Populates CODEOWNERS_FOUND_PATH and CODEOWNERS_CONTENT in the caller's shell.
load_codeowners() {
  CODEOWNERS_FOUND_PATH=""
  CODEOWNERS_CONTENT=""
  local repo_root="" rel_path="" abs_path=""
  repo_root="$(git rev-parse --show-toplevel 2>/dev/null || true)"

  if [[ -n "${repo_root}" ]]; then
    for rel_path in ".github/CODEOWNERS" "CODEOWNERS" "docs/CODEOWNERS"; do
      abs_path="${repo_root}/${rel_path}"
      if [[ -f "${abs_path}" && -r "${abs_path}" ]]; then
        CODEOWNERS_FOUND_PATH="${rel_path}"
        CODEOWNERS_CONTENT="$(cat "${abs_path}")"
        return 0
      fi
    done
    return 1
  fi

  # Outside a local Git checkout, fall back to GitHub Contents API in precedence order.
  resolve_repo
  local b64="" decoded=""
  for rel_path in ".github/CODEOWNERS" "CODEOWNERS" "docs/CODEOWNERS"; do
    b64="$(gh api "repos/${REPO_NWO}/contents/${rel_path}" --jq '.content // ""' 2>/dev/null || true)"
    if [[ -n "${b64}" && "${b64}" != "null" ]]; then
      if decoded="$(printf '%s' "${b64}" | tr -d '\n\r' | base64 -d 2>/dev/null)"; then
        CODEOWNERS_FOUND_PATH="${rel_path}"
        CODEOWNERS_CONTENT="${decoded}"
        return 0
      fi
    fi
  done
  return 1
}

# Reads CODEOWNERS text on stdin and prints ordered candidate individual GitHub
# logins from the winning (last) '*' catch-all rule, skipping teams and emails.
parse_default_codeowners() {
  local line="" trimmed="" tok="" login="" login_lc="" seen="|"
  local -a tokens=()
  local -a winning_tokens=()
  local user_re='^[A-Za-z0-9]([A-Za-z0-9_-]{0,37}[A-Za-z0-9])?$'

  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    trimmed="${line#"${line%%[![:space:]]*}"}"
    [[ -n "${trimmed}" && "${trimmed}" != \#* ]] || continue

    tokens=()
    IFS=$' \t' read -r -a tokens <<< "${trimmed}"
    if (( ${#tokens[@]} == 0 )) || [[ "${tokens[0]}" != "*" ]]; then
      continue
    fi

    # Last '*' rule wins per GitHub CODEOWNERS semantics (a bare '*' clears defaults).
    winning_tokens=()
    local i=1
    while (( i < ${#tokens[@]} )); do
      tok="${tokens[i]}"
      if [[ "${tok}" == \#* ]]; then
        break
      fi
      if [[ "${tok}" == *#* ]]; then
        tok="${tok%%#*}"
        [[ -n "${tok}" ]] && winning_tokens+=("${tok}")
        break
      fi
      winning_tokens+=("${tok}")
      i=$(( i + 1 ))
    done
  done

  for tok in "${winning_tokens[@]+"${winning_tokens[@]}"}"; do
    # Only individual @username mentions are assignable on GitHub issues/PRs
    # (org teams '@org/team' and email addresses cannot be assigned).
    if [[ "${tok}" != @* || "${tok}" == */* ]]; then
      continue
    fi
    login="${tok#@}"
    if [[ ! "${login}" =~ ${user_re} ]]; then
      continue
    fi
    login_lc="$(lowercase "${login}")"
    if [[ "${seen}" == *"|${login_lc}|"* ]]; then
      continue
    fi
    seen+="${login_lc}|"
    printf '%s\n' "${login}"
  done
}

is_user_assignable() {
  local login="$1"
  resolve_repo
  gh api "repos/${REPO_NWO}/assignees/${login}" >/dev/null 2>&1
}

# Resolves the non-empty default assignee into DEFAULT_ASSIGNEE and
# DEFAULT_ASSIGNEE_SOURCE: first assignable individual default CODEOWNER ('*'),
# falling back to the authenticated gh user login.
resolve_default_assignee() {
  if [[ -n "${DEFAULT_ASSIGNEE}" ]]; then
    validate_assignee_login "${DEFAULT_ASSIGNEE}" "default assignee"
    return 0
  fi
  resolve_repo

  local candidate=""
  local -a candidates=()
  local had_codeowners="false"
  if load_codeowners; then
    had_codeowners="true"
    while IFS= read -r candidate; do
      [[ -n "${candidate}" ]] || continue
      candidates+=("${candidate}")
    done < <(parse_default_codeowners <<< "${CODEOWNERS_CONTENT}")

    for candidate in "${candidates[@]+"${candidates[@]}"}"; do
      if is_user_assignable "${candidate}"; then
        validate_assignee_login "${candidate}" "default CODEOWNER"
        DEFAULT_ASSIGNEE="${candidate}"
        DEFAULT_ASSIGNEE_SOURCE="default CODEOWNER from ${CODEOWNERS_FOUND_PATH}"
        return 0
      else
        warn "Default CODEOWNER '@${candidate}' from '${CODEOWNERS_FOUND_PATH}' is not assignable in ${REPO_NWO}; trying next candidate."
      fi
    done
  fi

  # Defer 'gh api user' until CODEOWNERS lookup finds no assignable owner so
  # GitHub App / GITHUB_TOKEN callers (where 'gh api user' returns 403) work
  # cleanly whenever CODEOWNERS specifies an assignable default owner.
  resolve_login
  if [[ "${had_codeowners}" == "true" ]]; then
    if (( ${#candidates[@]} == 0 )); then
      info "No individual default CODEOWNER ('*') found in '${CODEOWNERS_FOUND_PATH}'; falling back to authenticated user @${GH_LOGIN}."
    else
      warn "No assignable default CODEOWNER found in '${CODEOWNERS_FOUND_PATH}'; falling back to authenticated user @${GH_LOGIN}."
    fi
  fi

  DEFAULT_ASSIGNEE="${GH_LOGIN}"
  DEFAULT_ASSIGNEE_SOURCE="authenticated gh user"
  validate_assignee_login "${DEFAULT_ASSIGNEE}" "default assignee"
}

default_branch() {
  resolve_repo
  local br=""
  br="$(gh repo view "${GH_REPO:-${REPO_NWO}}" --json defaultBranchRef --jq '.defaultBranchRef.name // ""' 2>/dev/null || true)"
  if [[ -z "${br}" || "${br}" == "null" ]]; then
    br="$(gh api "repos/${REPO_NWO}" --jq '.default_branch // ""' 2>/dev/null || true)"
  fi
  if [[ -z "${br}" || "${br}" == "null" ]]; then
    die "Could not determine default branch for repository '${REPO_NWO}'."
  fi
  printf '%s\n' "${br}"
}

bootstrap_labels() {
  gh label create "super-issue" --color "5319E7" --description "Top-level parent super-issue" --force >/dev/null
  gh label create "epic-esque"  --color "6F42C1" --description "Required epic-level classification for super-issues" --force >/dev/null
  gh label create "wow"         --color "D93F0B" --description "Required governance marker for super-issues" --force >/dev/null
  gh label create "sub-issue"   --color "0075CA" --description "Direct child issue of a super-issue (leaf node only)" --force >/dev/null
  gh label create "issue"       --color "0E8A16" --description "Required issue classification for sub-issues" --force >/dev/null
  gh label create "work"        --color "FBCA04" --description "Required actionable work marker for sub-issues" --force >/dev/null
  gh label create "P0"          --color "B60205" --description "Highest priority execution tier" --force >/dev/null
  gh label create "P1"          --color "D93F0B" --description "High priority execution tier" --force >/dev/null
  gh label create "P2"          --color "FBCA04" --description "Standard priority execution tier" --force >/dev/null
}

resolve_epic_branch() {
  local super_num="$1"
  local pattern="^epic/${super_num}-[a-z0-9]+(-[a-z0-9]+)*$"
  local -a candidates=()
  local line=""
  local br=""
  local existing=""
  local dup="false"

  git fetch --prune origin >&2 || true

  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    br="${line#origin/}"
    if [[ "${br}" =~ ${pattern} ]]; then
      dup="false"
      for existing in "${candidates[@]+"${candidates[@]}"}"; do
        if [[ "${existing}" == "${br}" ]]; then
          dup="true"
          break
        fi
      done
      if [[ "${dup}" == "false" ]]; then
        candidates+=("${br}")
      fi
    fi
  done < <(
    git for-each-ref --format='%(refname:short)' "refs/remotes/origin/epic/${super_num}-*"
    git for-each-ref --format='%(refname:short)' "refs/heads/epic/${super_num}-*"
  )

  if (( ${#candidates[@]} == 0 )); then
    while IFS= read -r line; do
      [[ -n "${line}" ]] || continue
      br="${line#*refs/heads/}"
      if [[ "${br}" =~ ${pattern} ]]; then
        dup="false"
        for existing in "${candidates[@]+"${candidates[@]}"}"; do
          if [[ "${existing}" == "${br}" ]]; then
            dup="true"
            break
          fi
        done
        if [[ "${dup}" == "false" ]]; then
          candidates+=("${br}")
        fi
      fi
    done < <(git ls-remote --heads origin "refs/heads/epic/${super_num}-*" 2>/dev/null || true)
  fi

  if (( ${#candidates[@]} == 0 )); then
    die "Could not find integration branch 'epic/${super_num}-<slug>' locally or on origin."
  fi
  if (( ${#candidates[@]} > 1 )); then
    die "Ambiguous integration branches for super-issue #${super_num}: ${candidates[*]}"
  fi
  printf '%s\n' "${candidates[0]}"
}

sync_branch_from_origin() {
  local branch="$1"
  git fetch --prune origin >&2 || true
  if ! git show-ref --verify --quiet "refs/heads/${branch}" \
    && ! git show-ref --verify --quiet "refs/remotes/origin/${branch}"; then
    git fetch origin "+refs/heads/${branch}:refs/remotes/origin/${branch}" >&2 || true
  fi
  if git show-ref --verify --quiet "refs/heads/${branch}"; then
    git checkout "${branch}" >&2
    if git show-ref --verify --quiet "refs/remotes/origin/${branch}"; then
      git pull --ff-only origin "${branch}" >&2
    fi
  elif git show-ref --verify --quiet "refs/remotes/origin/${branch}"; then
    git checkout -b "${branch}" "origin/${branch}" >&2
  else
    die "Branch '${branch}' does not exist locally or on origin."
  fi
}

# ------------------------------------------------------------------------------
# Dynamic GitHub capability discovery (GraphQL, zero hardcoded node IDs)
# ------------------------------------------------------------------------------

load_repo_capabilities() {
  if [[ "${REPO_CAPS_LOADED}" == "true" ]]; then
    return 0
  fi
  resolve_repo

  local out=""
  local query=""
  local jq_expr=""

  # shellcheck disable=SC2016
  query='
query($owner: String!, $name: String!) {
  repository(owner: $owner, name: $name) {
    viewerCanSeeIssueFields
    issueTypes(first: 100) { nodes { id name description isEnabled } }
    planningStatuses(first: 20) { nodes { id name category { key state stateReason } } }
    issueFields(first: 50) {
      nodes {
        __typename
        ... on IssueFieldSingleSelect { id name options { id name } }
        ... on IssueFieldDate { id name }
      }
    }
  }
}'

  # shellcheck disable=SC2016
  jq_expr='
.data.repository as $r
| [
    "CAPS\t\($r.viewerCanSeeIssueFields // false)\t\(if $r.planningStatuses == null then "false" else "true" end)",
    ($r.issueTypes.nodes[]? | select(.isEnabled == true) | "TYPE\t\(if (.id // "") == "" then "-" else .id end)\t\((.name // "-") | gsub("[\t\r\n]"; " "))\t\(if ((.description // "") | gsub("[\t\r\n]"; " ")) == "" then "-" else ((.description // "") | gsub("[\t\r\n]"; " ")) end)"),
    ($r.planningStatuses.nodes[]? | "STATUS\t\(.id)\t\(.name)\t\(.category.key // "-")\t\(.category.state // "-")"),
    ($r.issueFields.nodes[]? |
      if .__typename == "IssueFieldSingleSelect" then
        "FIELD\t\(.id)\t\(.name)\tSINGLE_SELECT",
        (. as $f | .options[]? | "OPTION\t\($f.id)\t\($f.name)\t\(.id)\t\(.name)")
      elif .__typename == "IssueFieldDate" then
        "FIELD\t\(.id)\t\(.name)\tDATE"
      else
        empty
      end
    )
  ] | .[]'

  if out="$(gh api graphql -f owner="${REPO_OWNER}" -f name="${REPO_NAME}" -f query="${query}" --jq "${jq_expr}" 2>/dev/null)"; then
    REPO_CAPS_TSV="${out}"
  else
    warn "Combined capability discovery failed for ${REPO_NWO}; falling back to per-feature probing."
    REPO_CAPS_TSV=""
    local partial=""

    # shellcheck disable=SC2016
    if partial="$(gh api graphql -f owner="${REPO_OWNER}" -f name="${REPO_NAME}" \
      -f query='query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { issueTypes(first: 100) { nodes { id name description isEnabled } } } }' \
      --jq '.data.repository.issueTypes.nodes[]? | select(.isEnabled == true) | "TYPE\t\(if (.id // "") == "" then "-" else .id end)\t\((.name // "-") | gsub("[\t\r\n]"; " "))\t\(if ((.description // "") | gsub("[\t\r\n]"; " ")) == "" then "-" else ((.description // "") | gsub("[\t\r\n]"; " ")) end)"' 2>/dev/null)"; then
      [[ -n "${partial}" ]] && REPO_CAPS_TSV+="${partial}"$'\n'
    fi

    # shellcheck disable=SC2016
    if partial="$(gh api graphql -f owner="${REPO_OWNER}" -f name="${REPO_NAME}" \
      -f query='query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { planningStatuses(first: 20) { nodes { id name category { key state stateReason } } } } }' \
      --jq 'if .data.repository.planningStatuses == null then empty else .data.repository.planningStatuses.nodes[]? | "STATUS\t\(.id)\t\(.name)\t\(.category.key // "-")\t\(.category.state // "-")" end' 2>/dev/null)"; then
      if [[ -n "${partial}" ]]; then
        REPO_CAPS_TSV+="${partial}"$'\n'
        REPO_HAS_PLANNING_STATUSES="true"
      fi
    fi

    # shellcheck disable=SC2016
    if partial="$(gh api graphql -f owner="${REPO_OWNER}" -f name="${REPO_NAME}" \
      -f query='query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { viewerCanSeeIssueFields issueFields(first: 50) { nodes { __typename ... on IssueFieldSingleSelect { id name options { id name } } ... on IssueFieldDate { id name } } } } }' \
      --jq '.data.repository.issueFields.nodes[]? | if .__typename == "IssueFieldSingleSelect" then "FIELD\t\(.id)\t\(.name)\tSINGLE_SELECT", (. as $f | .options[]? | "OPTION\t\($f.id)\t\($f.name)\t\(.id)\t\(.name)") elif .__typename == "IssueFieldDate" then "FIELD\t\(.id)\t\(.name)\tDATE" else empty end' 2>/dev/null)"; then
      if [[ -n "${partial}" ]]; then
        REPO_CAPS_TSV+="${partial}"$'\n'
        REPO_CAN_SEE_ISSUE_FIELDS="true"
      fi
    fi
  fi

  # REST fallback for Issue Types when GraphQL returned none (older GHES or partial GraphQL outage).
  local has_gql_types="false"
  if [[ -n "${REPO_CAPS_TSV}" ]] && grep -q $'^TYPE\t' <<< "${REPO_CAPS_TSV}"; then
    has_gql_types="true"
  fi
  if [[ "${has_gql_types}" == "false" ]]; then
    local rest_types=""
    # shellcheck disable=SC2016
    if rest_types="$(gh api --paginate "repos/${REPO_NWO}/issue-types?per_page=100" \
      --jq '.[] | select(.is_enabled == true) | "TYPE\t\(if (.node_id // "") != "" then .node_id elif (.id // "") != "" then (.id | tostring) else "-" end)\t\((.name // "-") | gsub("[\t\r\n]"; " "))\t\(if ((.description // "") | gsub("[\t\r\n]"; " ")) == "" then "-" else ((.description // "") | gsub("[\t\r\n]"; " ")) end)"' 2>/dev/null)"; then
      if [[ -n "${rest_types}" ]]; then
        if [[ -n "${REPO_CAPS_TSV}" && "${REPO_CAPS_TSV}" != *$'\n' ]]; then
          REPO_CAPS_TSV+=$'\n'
        fi
        REPO_CAPS_TSV+="${rest_types}"$'\n'
      fi
    fi
  fi

  local tag="" col1="" col2="" _=""
  if [[ -n "${REPO_CAPS_TSV}" ]]; then
    while IFS=$'\t' read -r tag col1 col2 _; do
      case "${tag}" in
        CAPS)
          REPO_CAN_SEE_ISSUE_FIELDS="${col1}"
          REPO_HAS_PLANNING_STATUSES="${col2}"
          ;;
        STATUS)
          REPO_HAS_PLANNING_STATUSES="true"
          ;;
        FIELD)
          REPO_CAN_SEE_ISSUE_FIELDS="true"
          ;;
      esac
    done <<< "${REPO_CAPS_TSV}"
  fi

  REPO_CAPS_LOADED="true"
}

log_repo_capabilities() {
  load_repo_capabilities
  local -a types=()
  local -a statuses=()
  local -a fields=()
  local tag="" col1="" col2="" col3="" _=""

  if [[ -n "${REPO_CAPS_TSV}" ]]; then
    while IFS=$'\t' read -r tag col1 col2 col3 _; do
      : "${col1}"
      case "${tag}" in
        TYPE) types+=("${col2}") ;;
        STATUS) statuses+=("${col2}") ;;
        FIELD) fields+=("${col2}(${col3})") ;;
      esac
    done <<< "${REPO_CAPS_TSV}"
  fi

  if (( ${#types[@]} > 0 )); then
    info "Repo Issue Types enabled: $(join_by ", " "${types[@]}")"
  else
    warn "Repo Issue Types: none/unavailable on ${REPO_NWO}. Enable Issue Types in GitHub UI (Settings -> Planning -> Issue types); issue creation and lifecycle checks require an enabled Issue Type unless --no-require-issue-type is passed."
  fi

  if [[ "${REPO_HAS_PLANNING_STATUSES}" == "true" ]] && (( ${#statuses[@]} > 0 )); then
    info "Repo Issue Statuses (planningStatuses): $(join_by ", " "${statuses[@]}")"
  else
    warn "Repo Issue Statuses (planningStatuses): unavailable on ${REPO_NWO} (will fall back to gh issue close)."
  fi

  if (( ${#fields[@]} > 0 )); then
    info "Repo Issue Fields (visible=${REPO_CAN_SEE_ISSUE_FIELDS}): $(join_by ", " "${fields[@]}") (Target date is intentionally never set)"
  else
    warn "Repo Issue Fields (visible=${REPO_CAN_SEE_ISSUE_FIELDS}): none/disabled on ${REPO_NWO} (will skip native fields gracefully)."
  fi
}

has_enabled_issue_types() {
  load_repo_capabilities
  [[ -n "${REPO_CAPS_TSV}" ]] && grep -q $'^TYPE\t' <<< "${REPO_CAPS_TSV}"
}

enabled_issue_types_csv() {
  load_repo_capabilities
  local -a names=()
  local tag="" _="" name=""
  if [[ -n "${REPO_CAPS_TSV}" ]]; then
    while IFS=$'\t' read -r tag _ name _; do
      if [[ "${tag}" == "TYPE" && -n "${name}" && "${name}" != "-" ]]; then
        names+=("${name}")
      fi
    done <<< "${REPO_CAPS_TSV}"
  fi
  join_by ", " "${names[@]+"${names[@]}"}"
}

die_no_enabled_issue_types() {
  resolve_repo
  die "Repository '${REPO_NWO}' has zero enabled GitHub Issue Types. Enable Issue Types in GitHub UI (Settings -> Planning -> Issue types) before running @github-epic, or pass --no-require-issue-type to opt out."
}

find_issue_type_row() {
  local wanted_lc=""
  wanted_lc="$(lowercase "$1")"
  load_repo_capabilities
  [[ -n "${REPO_CAPS_TSV}" ]] || return 1

  local tag="" tid="" name="" desc=""
  while IFS=$'\t' read -r tag tid name desc; do
    if [[ "${tag}" == "TYPE" && -n "${name}" && "${name}" != "-" ]]; then
      if [[ "$(lowercase "${name}")" == "${wanted_lc}" ]]; then
        printf '%s\t%s\t%s\n' "${tid}" "${name}" "${desc}"
        return 0
      fi
    fi
  done <<< "${REPO_CAPS_TSV}"
  return 1
}

find_issue_type_name() {
  local row="" tid="" name="" desc=""
  if row="$(find_issue_type_row "$1")"; then
    IFS=$'\t' read -r tid name desc <<< "${row}"
    : "${tid}" "${desc}"
    printf '%s\n' "${name}"
    return 0
  fi
  return 1
}

find_issue_type_exact() {
  local wanted="$1"
  load_repo_capabilities
  [[ -n "${REPO_CAPS_TSV}" ]] || return 1

  local tag="" _="" name=""
  while IFS=$'\t' read -r tag _ name _; do
    if [[ "${tag}" == "TYPE" && "${name}" == "${wanted}" ]]; then
      printf '%s\n' "${name}"
      return 0
    fi
  done <<< "${REPO_CAPS_TSV}"
  return 1
}

normalize_words_padded() {
  local s=""
  s="$(lowercase "$1" | tr -cs 'a-z0-9' ' ')"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  if [[ -n "${s}" ]]; then
    printf ' %s ' "${s}"
  else
    printf ' '
  fi
}

strip_issue_boilerplate() {
  local raw="$1"
  local line="" out=""
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    if [[ "${line}" =~ ^[[:space:]]*Super-Issue:[[:space:]]*#[0-9]+[[:space:]]*$ ]]; then
      continue
    fi
    if [[ "${line}" == "Super-issue tracking branch-isolated priority-FIFO implementation." ]]; then
      continue
    fi
    if [[ -n "${out}" ]]; then
      out+=$'\n'"${line}"
    else
      out="${line}"
    fi
  done <<< "${raw}"
  printf '%s' "${out}"
}

is_type_stopword() {
  case "$1" in
    a|an|the|and|or|for|of|to|in|on|is|are|be|been|being|with|this|that|these|those|from|by|as|at|it|its|into|about|all|any|can|will|has|have|had|not|no|but|use|used|using|issue|issues|type|types|work|item|items|track|tracking|related|general|specific|piece|request|idea|unexpected|problem|behavior|new|code|change|changes|update|updates|based|more|than|when|where|which|what|who|how|also|other|only|some|such|each|your|our|their)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

padded_has_word_or_stem() {
  local padded="$1"
  local tok="$2"
  [[ "${padded}" == *" ${tok} "* ]] && return 0
  if (( ${#tok} >= 4 )); then
    if [[ "${padded}" == *" ${tok}s "* || "${padded}" == *" ${tok}es "* || "${padded}" == *" ${tok}ed "* || "${padded}" == *" ${tok}ing "* ]]; then
      return 0
    fi
    if [[ "${tok}" == *ies ]] && (( ${#tok} >= 6 )); then
      local sing="${tok%ies}y"
      [[ "${padded}" == *" ${sing} "* ]] && return 0
    elif [[ "${tok}" == *es ]] && (( ${#tok} >= 5 )); then
      local sing="${tok%es}"
      [[ "${padded}" == *" ${sing} "* ]] && return 0
    elif [[ "${tok}" == *s ]] && (( ${#tok} >= 4 )); then
      local sing="${tok%s}"
      [[ "${padded}" == *" ${sing} "* ]] && return 0
    elif [[ "${tok}" == *ing ]] && (( ${#tok} >= 6 )); then
      local base="${tok%ing}"
      [[ "${padded}" == *" ${base} "* || "${padded}" == *" ${base}e "* ]] && return 0
    fi
  fi
  return 1
}

issue_type_tie_rank() {
  local role="$1"
  local tname_lc="$2"
  if [[ "${role}" == "super" ]]; then
    case "${tname_lc}" in
      feature) printf '100\n' ;;
      epic) printf '90\n' ;;
      enhancement) printf '85\n' ;;
      story) printf '80\n' ;;
      task) printf '70\n' ;;
      bug) printf '60\n' ;;
      defect) printf '55\n' ;;
      chore) printf '50\n' ;;
      *) printf '40\n' ;;
    esac
  else
    case "${tname_lc}" in
      task) printf '100\n' ;;
      chore) printf '90\n' ;;
      feature) printf '80\n' ;;
      story) printf '75\n' ;;
      bug) printf '70\n' ;;
      defect) printf '65\n' ;;
      *) printf '40\n' ;;
    esac
  fi
}

# Deterministically classifies an issue into one of the repository's enabled
# GitHub Issue Types based on Conventional Commit prefix, weighted keyword
# scoring on title + goal/description, and custom repo type name/description
# matching. Prints the resolved canonical enabled type name to stdout, or
# returns 1 if the repository has zero enabled Issue Types.
infer_issue_type() {
  local role="$1"
  local title="$2"
  local body="${3:-}"
  validate_issue_role_arg "${role}"
  load_repo_capabilities

  local -a type_names=()
  local -a type_names_lc=()
  local -a type_descs=()
  local has_bug="false" has_feature="false" has_task="false"

  local tag="" tid="" tname="" tdesc="" tname_lc=""
  if [[ -n "${REPO_CAPS_TSV}" ]]; then
    while IFS=$'\t' read -r tag tid tname tdesc; do
      : "${tid}"
      if [[ "${tag}" == "TYPE" && -n "${tname}" && "${tname}" != "-" ]]; then
        [[ "${tdesc}" == "-" ]] && tdesc=""
        tname_lc="$(lowercase "${tname}")"
        type_names+=("${tname}")
        type_names_lc+=("${tname_lc}")
        type_descs+=("${tdesc}")
        case "${tname_lc}" in
          bug) has_bug="true" ;;
          feature) has_feature="true" ;;
          task) has_task="true" ;;
        esac
      fi
    done <<< "${REPO_CAPS_TSV}"
  fi

  local num_types="${#type_names[@]}"
  if (( num_types == 0 )); then
    return 1
  fi
  if (( num_types == 1 )); then
    printf '%s\n' "${type_names[0]}"
    return 0
  fi

  local title_lc="" clean_body="" title_pad="" body_pad=""
  title_lc="$(lowercase "${title}")"
  clean_body="$(strip_issue_boilerplate "${body}")"
  title_pad="$(normalize_words_padded "${title}")"
  body_pad="$(normalize_words_padded "${clean_body}")"

  local cc_prefix=""
  local cc_re='^([a-z][a-z0-9_-]*)(\([^)]+\))?!?:[[:space:]]'
  if [[ "${title_lc}" =~ ${cc_re} ]]; then
    cc_prefix="${BASH_REMATCH[1]}"
  fi

  local bug_score=0 feat_score=0 task_score=0
  case "${cc_prefix}" in
    fix|bug|bugfix|hotfix|revert)
      bug_score=$(( bug_score + 10 ))
      ;;
    feat|feature)
      feat_score=$(( feat_score + 10 ))
      ;;
    chore|refactor|docs|doc|test|tests|ci|build|style|deps|ops|infra|maintenance|task)
      task_score=$(( task_score + 8 ))
      ;;
    perf)
      feat_score=$(( feat_score + 5 ))
      task_score=$(( task_score + 4 ))
      ;;
    sec|security)
      bug_score=$(( bug_score + 5 ))
      task_score=$(( task_score + 5 ))
      ;;
  esac

  local kw=""
  local -a bug_words=(
    bug bugs fix fixes fixed fixing bugfix hotfix crash crashes crashing broken
    exception panic regression defect failure failing fails fault flaky race
    deadlock leak leaks oom timeout hang hangs corrupt corruption incorrect
    wrong mismatch cve vulnerability vulnerabilities revert patch outage incident
  )
  for kw in "${bug_words[@]}"; do
    if [[ "${title_pad}" == *" ${kw} "* ]]; then
      bug_score=$(( bug_score + 3 ))
    elif [[ "${body_pad}" == *" ${kw} "* ]]; then
      bug_score=$(( bug_score + 2 ))
    fi
  done

  local -a bug_phrases=(
    "null pointer" "memory leak" "stack trace" "not working" "fails to"
    "500 error" "404 error" "401 error" "403 error" "runtime error"
    "syntax error" "type error" "race condition"
  )
  for kw in "${bug_phrases[@]}"; do
    if [[ "${title_pad}" == *" ${kw} "* ]]; then
      bug_score=$(( bug_score + 3 ))
    elif [[ "${body_pad}" == *" ${kw} "* ]]; then
      bug_score=$(( bug_score + 2 ))
    fi
  done

  local -a feat_words=(
    feat feature features implement implements implementing implementation
    introduce introduces introducing capability capabilities enhancement
    enhancements support supporting enable enabling endpoint endpoints command
    subcommand ui ux dashboard widget integration plugin workflow wizard export
    import oauth sso webhook api sdk launch deliver
  )
  for kw in "${feat_words[@]}"; do
    if [[ "${title_pad}" == *" ${kw} "* ]]; then
      feat_score=$(( feat_score + 3 ))
    elif [[ "${body_pad}" == *" ${kw} "* ]]; then
      feat_score=$(( feat_score + 2 ))
    fi
  done

  local -a light_feat_words=(new add adds adding create creating build building)
  for kw in "${light_feat_words[@]}"; do
    if [[ "${title_pad}" == *" ${kw} "* || "${body_pad}" == *" ${kw} "* ]]; then
      feat_score=$(( feat_score + 1 ))
    fi
  done

  local -a task_words=(
    task tasks chore chores refactor refactoring refactored cleanup clean docs
    doc documentation readme guide guides test tests testing unittest coverage
    lint linter shellcheck format formatting ci cd pipeline pipelines deps
    dependency dependencies upgrade upgrades bump migrate migration migrating
    infra infrastructure devops deploy deployment config configure configuration
    setup bootstrap scaffold audit harden hardening maintenance maintain
    housekeeping rename reorganize extract simplify deprecate remove prune
    benchmark profile spike research investigate investigation document
    documenting sync backfill verify verification
  )
  for kw in "${task_words[@]}"; do
    if [[ "${title_pad}" == *" ${kw} "* ]]; then
      task_score=$(( task_score + 3 ))
    elif [[ "${body_pad}" == *" ${kw} "* ]]; then
      task_score=$(( task_score + 2 ))
    fi
  done

  local best_idx=0 best_score=-1 best_rank=-1
  local i=0 s=0 rank=0
  while (( i < num_types )); do
    tname_lc="${type_names_lc[i]}"
    tdesc="${type_descs[i]}"
    s=0

    case "${tname_lc}" in
      bug)
        s=$(( s + bug_score ))
        ;;
      feature)
        s=$(( s + feat_score ))
        ;;
      task)
        s=$(( s + task_score ))
        ;;
      *)
        # Custom enabled repository Issue Type scoring: prefix + name + description.
        if [[ -n "${cc_prefix}" ]]; then
          if [[ "${cc_prefix}" == "${tname_lc}" ]]; then
            s=$(( s + 14 ))
          elif (( ${#cc_prefix} >= 3 )) && [[ "${tname_lc}" == "${cc_prefix}"* || "${cc_prefix}" == "${tname_lc}"* ]]; then
            s=$(( s + 12 ))
          else
            case "${cc_prefix}" in
              doc|docs)
                case "${tname_lc}" in documentation|docs|doc) s=$(( s + 12 )) ;; esac
                ;;
              sec|security)
                case "${tname_lc}" in security|sec|appsec|infosec) s=$(( s + 12 )) ;; esac
                ;;
              perf)
                case "${tname_lc}" in performance|perf) s=$(( s + 12 )) ;; esac
                ;;
              infra|ops|ci|devops)
                case "${tname_lc}" in infrastructure|infra|ops|operations|devops) s=$(( s + 12 )) ;; esac
                ;;
              test|tests|qa)
                case "${tname_lc}" in testing|test|tests|qa) s=$(( s + 12 )) ;; esac
                ;;
            esac
          fi
        fi

        local tname_norm="" matched_full="false"
        tname_norm="$(normalize_words_padded "${tname_lc}")"
        tname_norm="${tname_norm# }"
        tname_norm="${tname_norm% }"
        if [[ -n "${tname_norm}" ]]; then
          if [[ "${title_pad}" == *" ${tname_norm} "* ]]; then
            s=$(( s + 12 ))
            matched_full="true"
          elif [[ "${body_pad}" == *" ${tname_norm} "* ]]; then
            s=$(( s + 8 ))
            matched_full="true"
          fi

          local -a name_toks=()
          local ntok=""
          IFS=' ' read -r -a name_toks <<< "${tname_norm}"
          for ntok in "${name_toks[@]+"${name_toks[@]}"}"; do
            if (( ${#ntok} < 3 )) || is_type_stopword "${ntok}"; then
              continue
            fi
            if [[ "${matched_full}" == "true" && "${ntok}" == "${tname_norm}" ]]; then
              continue
            fi
            if padded_has_word_or_stem "${title_pad}" "${ntok}"; then
              s=$(( s + 6 ))
            elif padded_has_word_or_stem "${body_pad}" "${ntok}"; then
              s=$(( s + 4 ))
            fi
          done
        fi

        if [[ -n "${tdesc}" ]]; then
          local tdesc_norm="" dtok="" seen_dtoks="|" desc_bonus=0
          local -a desc_toks=()
          tdesc_norm="$(normalize_words_padded "${tdesc}")"
          tdesc_norm="${tdesc_norm# }"
          tdesc_norm="${tdesc_norm% }"
          if [[ -n "${tdesc_norm}" ]]; then
            IFS=' ' read -r -a desc_toks <<< "${tdesc_norm}"
            for dtok in "${desc_toks[@]+"${desc_toks[@]}"}"; do
              if (( ${#dtok} < 3 )) || is_type_stopword "${dtok}"; then
                continue
              fi
              if [[ "${seen_dtoks}" == *"|${dtok}|"* ]]; then
                continue
              fi
              seen_dtoks+="${dtok}|"
              if padded_has_word_or_stem "${title_pad}" "${dtok}"; then
                desc_bonus=$(( desc_bonus + 3 ))
              elif padded_has_word_or_stem "${body_pad}" "${dtok}"; then
                desc_bonus=$(( desc_bonus + 2 ))
              fi
              if (( desc_bonus >= 10 )); then
                desc_bonus=10
                break
              fi
            done
          fi
          s=$(( s + desc_bonus ))
        fi

        # Synonym fallback when repository replaced canonical Bug/Feature/Task with custom types.
        if [[ "${has_bug}" == "false" ]]; then
          case "${tname_lc}" in
            defect|incident|bugfix|regression|problem) s=$(( s + bug_score )) ;;
          esac
        fi
        if [[ "${has_feature}" == "false" ]]; then
          case "${tname_lc}" in
            story|enhancement|epic|capability|proposal|rfc|initiative) s=$(( s + feat_score )) ;;
          esac
        fi
        if [[ "${has_task}" == "false" ]]; then
          case "${tname_lc}" in
            chore|maintenance|refactor|refactoring|techdebt|operations|ops|workitem|work) s=$(( s + task_score )) ;;
          esac
        fi
        ;;
    esac

    rank="$(issue_type_tie_rank "${role}" "${tname_lc}")"
    if (( s > best_score )) || { (( s == best_score )) && (( rank > best_rank )); }; then
      best_score="${s}"
      best_rank="${rank}"
      best_idx="${i}"
    fi
    i=$(( i + 1 ))
  done

  printf '%s\n' "${type_names[best_idx]}"
}

resolve_requested_issue_type() {
  local role="$1"
  local requested_type="$2"
  local title="$3"
  local body="$4"
  local require_issue_type="${5:-true}"

  validate_issue_role_arg "${role}"
  validate_issue_type_arg "${requested_type}"
  resolve_repo
  load_repo_capabilities

  if ! has_enabled_issue_types; then
    if [[ "${require_issue_type}" == "true" ]]; then
      die_no_enabled_issue_types
    fi
    warn "Repository '${REPO_NWO}' has zero enabled GitHub Issue Types; continuing without --type due to --no-require-issue-type."
    printf '\n'
    return 0
  fi

  local resolved=""
  if [[ "$(lowercase "${requested_type}")" == "auto" ]]; then
    resolved="$(infer_issue_type "${role}" "${title}" "${body}")"
    info "Inferred Issue Type '${resolved}' for ${role}-issue."
    printf '%s\n' "${resolved}"
    return 0
  fi

  if resolved="$(find_issue_type_name "${requested_type}")"; then
    printf '%s\n' "${resolved}"
    return 0
  fi

  die "Issue type '${requested_type}' is not enabled on ${REPO_NWO} (enabled Issue Types: $(enabled_issue_types_csv))."
}

find_planning_status_id() {
  local wanted_lc=""
  wanted_lc="$(lowercase "$1")"
  load_repo_capabilities
  [[ "${REPO_HAS_PLANNING_STATUSES}" == "true" && -n "${REPO_CAPS_TSV}" ]] || return 1

  local tag="" id="" name="" _=""
  while IFS=$'\t' read -r tag id name _; do
    if [[ "${tag}" == "STATUS" ]]; then
      if [[ "$(lowercase "${name}")" == "${wanted_lc}" ]]; then
        printf '%s\t%s\n' "${id}" "${name}"
        return 0
      fi
    fi
  done <<< "${REPO_CAPS_TSV}"
  return 1
}

find_issue_field() {
  local wanted_lc=""
  wanted_lc="$(lowercase "$1")"
  load_repo_capabilities
  [[ -n "${REPO_CAPS_TSV}" ]] || return 1

  local tag="" id="" name="" kind="" _=""
  while IFS=$'\t' read -r tag id name kind _; do
    if [[ "${tag}" == "FIELD" ]]; then
      if [[ "$(lowercase "${name}")" == "${wanted_lc}" ]]; then
        printf '%s\t%s\t%s\n' "${id}" "${name}" "${kind}"
        return 0
      fi
    fi
  done <<< "${REPO_CAPS_TSV}"
  return 1
}

find_issue_field_option() {
  local field_lc="" opt_lc=""
  field_lc="$(lowercase "$1")"
  opt_lc="$(lowercase "$2")"
  load_repo_capabilities
  [[ -n "${REPO_CAPS_TSV}" ]] || return 1

  local tag="" _="" fname="" oid="" oname=""
  while IFS=$'\t' read -r tag _ fname oid oname; do
    if [[ "${tag}" == "OPTION" ]]; then
      if [[ "$(lowercase "${fname}")" == "${field_lc}" && "$(lowercase "${oname}")" == "${opt_lc}" ]]; then
        printf '%s\t%s\n' "${oid}" "${oname}"
        return 0
      fi
    fi
  done <<< "${REPO_CAPS_TSV}"
  return 1
}

# ------------------------------------------------------------------------------
# Native Issue Fields auto-enablement (owner-level GraphQL createIssueField)
# ------------------------------------------------------------------------------

is_scope_or_perm_error() {
  local txt="$1"
  grep -qiE '403|FORBIDDEN|INSUFFICIENT_SCOPES|missing required scopes|not accessible|must have admin|requires.*scope|permission' <<< "${txt}"
}

ensure_native_issue_fields() {
  local mode="${1:-strict}" # strict | best-effort
  resolve_repo

  local query="" jq_expr="" out="" rc=0
  # shellcheck disable=SC2016
  query='
query($owner: String!, $name: String!) {
  repository(owner: $owner, name: $name) {
    owner { id __typename login }
    issueFields(first: 50) {
      nodes {
        __typename
        ... on IssueFieldSingleSelect { name }
        ... on IssueFieldMultiSelect { name }
        ... on IssueFieldDate { name }
        ... on IssueFieldText { name }
        ... on IssueFieldNumber { name }
      }
    }
  }
}'
  # shellcheck disable=SC2016
  jq_expr='
.data.repository as $r
| [
    "OWNER\t\($r.owner.id // "-")\t\($r.owner.__typename // "-")\t\($r.owner.login // "-")",
    ($r.issueFields.nodes[]? | .name? // empty | "FIELD\t\(gsub("[\t\r\n]"; " "))")
  ] | .[]'

  out="$(gh api graphql -f owner="${REPO_OWNER}" -f name="${REPO_NAME}" -f query="${query}" --jq "${jq_expr}" 2>&1)" || rc=$?
  if (( rc != 0 )); then
    warn "Failed to query repository owner and existing Issue Fields for ${REPO_NWO}: ${out}"
    if [[ "${mode}" == "strict" ]]; then
      return 1
    fi
    return 0
  fi

  local owner_id="" owner_typename="" owner_login=""
  local has_priority="false" has_effort="false" has_start_date="false"
  local tag="" col1="" col2="" col3="" fname_lc=""

  while IFS=$'\t' read -r tag col1 col2 col3; do
    case "${tag}" in
      OWNER)
        [[ "${col1}" == "-" ]] || owner_id="${col1}"
        [[ "${col2}" == "-" ]] || owner_typename="${col2}"
        [[ "${col3}" == "-" ]] || owner_login="${col3}"
        ;;
      FIELD)
        fname_lc="$(lowercase "${col1}")"
        case "${fname_lc}" in
          "priority") has_priority="true" ;;
          "effort") has_effort="true" ;;
          "start date") has_start_date="true" ;;
        esac
        ;;
    esac
  done <<< "${out}"

  if [[ -z "${owner_id}" ]]; then
    warn "Could not resolve owner GraphQL ID for ${REPO_NWO}; cannot bootstrap Issue Fields."
    if [[ "${mode}" == "strict" ]]; then
      return 1
    fi
    return 0
  fi

  [[ -n "${owner_login}" ]] || owner_login="${REPO_OWNER}"
  local refresh_cmd="gh auth refresh -s user"
  if [[ "${owner_typename}" == "Organization" ]]; then
    refresh_cmd="gh auth refresh -s admin:org"
  fi

  local -a missing_fields=()
  [[ "${has_priority}" == "true" ]] || missing_fields+=("Priority")
  [[ "${has_effort}" == "true" ]] || missing_fields+=("Effort")
  [[ "${has_start_date}" == "true" ]] || missing_fields+=("Start date")
  # Policy: Target date is NEVER created or touched.

  if (( ${#missing_fields[@]} == 0 )); then
    info "All canonical native Issue Fields (Priority, Effort, Start date) already exist for ${owner_login}."
    return 0
  fi

  local created_any="false"
  local had_error="false"
  local field_name="" mutation="" mut_out="" mut_rc=0

  for field_name in "${missing_fields[@]}"; do
    case "${field_name}" in
      "Priority")
        # shellcheck disable=SC2016
        mutation='
mutation($ownerId: ID!) {
  createIssueField(input: {
    ownerId: $ownerId,
    name: "Priority",
    dataType: SINGLE_SELECT,
    visibility: RESTRICTED,
    options: [
      { name: "Urgent", color: PINK, priority: 1 },
      { name: "High", color: RED, priority: 2 },
      { name: "Medium", color: YELLOW, priority: 3 },
      { name: "Low", color: GREEN, priority: 4 }
    ]
  }) {
    issueField {
      __typename
      ... on IssueFieldSingleSelect { id name }
    }
  }
}'
        ;;
      "Effort")
        # shellcheck disable=SC2016
        mutation='
mutation($ownerId: ID!) {
  createIssueField(input: {
    ownerId: $ownerId,
    name: "Effort",
    dataType: SINGLE_SELECT,
    visibility: RESTRICTED,
    options: [
      { name: "High", color: RED, priority: 1 },
      { name: "Medium", color: YELLOW, priority: 2 },
      { name: "Low", color: GREEN, priority: 3 }
    ]
  }) {
    issueField {
      __typename
      ... on IssueFieldSingleSelect { id name }
    }
  }
}'
        ;;
      "Start date")
        # shellcheck disable=SC2016
        mutation='
mutation($ownerId: ID!) {
  createIssueField(input: {
    ownerId: $ownerId,
    name: "Start date",
    dataType: DATE,
    visibility: RESTRICTED
  }) {
    issueField {
      __typename
      ... on IssueFieldDate { id name }
    }
  }
}'
        ;;
    esac

    mut_out=""
    mut_rc=0
    mut_out="$(gh api graphql -f ownerId="${owner_id}" -f query="${mutation}" 2>&1)" || mut_rc=$?
    if (( mut_rc == 0 )); then
      info "Created native Issue Field '${field_name}' (visibility: RESTRICTED) for ${owner_typename:-owner} '${owner_login}'."
      created_any="true"
    else
      had_error="true"
      if is_scope_or_perm_error "${mut_out}"; then
        warn "Permission/scope denied creating native Issue Field '${field_name}' for ${owner_typename:-owner} '${owner_login}'. Run '${refresh_cmd}' or enable via GitHub UI (Settings -> Planning -> Issue fields); otherwise configure Projects v2 fallback (EPIC_PROJECT_NUMBER + 'gh auth refresh -s project')."
        break
      else
        warn "Failed to create native Issue Field '${field_name}' for ${owner_login}: ${mut_out}"
      fi
    fi
  done

  if [[ "${created_any}" == "true" ]]; then
    REPO_CAPS_LOADED="false"
  fi

  if [[ "${had_error}" == "true" ]]; then
    if [[ "${mode}" == "strict" ]]; then
      return 1
    fi
    return 0
  fi
  return 0
}

# ------------------------------------------------------------------------------
# GitHub Projects v2 fallback (when native Issue Fields or planningStatuses are unavailable)
# ------------------------------------------------------------------------------

check_project_write_scope() {
  local headers="" scopes=""
  headers="$(gh api -i user 2>/dev/null | tr -d '\r' || true)"
  scopes="$(awk -F': ' 'tolower($1)=="x-oauth-scopes"{print $2; exit}' <<< "${headers}")"

  # Empty X-Oauth-Scopes occurs for fine-grained PATs / GitHub Apps (and minimal test mocks);
  # defer to the GraphQL probe / CLI calls in that case.
  if [[ -z "${scopes}" ]]; then
    return 0
  fi

  local -a scope_list=()
  local sc="" has_project="false"
  IFS=',' read -r -a scope_list <<< "${scopes}"
  for sc in "${scope_list[@]+"${scope_list[@]}"}"; do
    sc="${sc#"${sc%%[![:space:]]*}"}"
    sc="${sc%"${sc##*[![:space:]]}"}"
    if [[ "${sc}" == "project" ]]; then
      has_project="true"
      break
    fi
  done

  if [[ "${has_project}" != "true" ]]; then
    warn "Projects v2 fallback requires 'project' write scope (current token scopes lack 'project'; note 'read:project' is read-only). Run 'gh auth refresh -s project' to enable Projects v2 fallback; skipping."
    return 1
  fi
  return 0
}

discover_fallback_project() {
  if [[ "${PROJECT_FALLBACK_LOADED}" == "true" ]]; then
    [[ "${PROJECT_FALLBACK_AVAILABLE}" == "true" ]]
    return $?
  fi
  PROJECT_FALLBACK_LOADED="true"
  PROJECT_FALLBACK_AVAILABLE="false"
  PROJECT_FALLBACK_ID=""
  PROJECT_FALLBACK_NUMBER=""
  PROJECT_FALLBACK_OWNER=""
  PROJECT_FALLBACK_TITLE=""
  PROJECT_FALLBACK_FIELDS_TSV=""

  resolve_repo

  local want_num="${EPIC_PROJECT_NUMBER:-}"
  local want_owner="${EPIC_PROJECT_OWNER:-}"
  local want_owner_lc=""
  want_owner_lc="$(lowercase "${want_owner}")"

  if [[ -n "${want_num}" && ! "${want_num}" =~ ^[1-9][0-9]*$ ]]; then
    warn "Invalid EPIC_PROJECT_NUMBER '${want_num}' (expected positive integer); skipping Projects v2 fallback."
    return 1
  fi

  if ! check_project_write_scope; then
    return 1
  fi

  local query="" jq_expr="" raw="" rc=0
  # shellcheck disable=SC2016
  query='
query($owner: String!, $name: String!) {
  repository(owner: $owner, name: $name) {
    projectsV2(first: 10) {
      nodes {
        id number title url closed
        owner {
          ... on User { login }
          ... on Organization { login }
        }
        fields(first: 50) {
          nodes {
            __typename
            ... on ProjectV2Field { id name dataType }
            ... on ProjectV2SingleSelectField { id name dataType options { id name } }
          }
        }
      }
    }
  }
}'
  # shellcheck disable=SC2016
  jq_expr='
.data.repository.projectsV2.nodes[]?
| select(. != null)
| . as $p
| (
    "PROJ\t\($p.id)\t\($p.number)\t\($p.owner.login // "-")\t\($p.closed)\t\(($p.title // "-") | gsub("[\t\r\n]"; " "))",
    ($p.fields.nodes[]? |
      if .__typename == "ProjectV2SingleSelectField" then
        "PFIELD\t\($p.id)\t\(.id)\tSINGLE_SELECT\t\((.name // "-") | gsub("[\t\r\n]"; " "))",
        (. as $f | .options[]? | "POPT\t\($p.id)\t\($f.id)\t\(.id)\t\((.name // "-") | gsub("[\t\r\n]"; " "))")
      elif .__typename == "ProjectV2Field" and .dataType == "DATE" then
        "PFIELD\t\($p.id)\t\(.id)\tDATE\t\((.name // "-") | gsub("[\t\r\n]"; " "))"
      else
        empty
      end
    )
  )'

  raw="$(gh api graphql -f owner="${REPO_OWNER}" -f name="${REPO_NAME}" -f query="${query}" --jq "${jq_expr}" 2>&1)" || rc=$?
  if (( rc != 0 )); then
    if is_scope_or_perm_error "${raw}"; then
      warn "Projects v2 fallback unavailable (missing 'project' scope). Run 'gh auth refresh -s project' to enable Projects v2 fallback; skipping."
    else
      warn "Projects v2 discovery query failed for ${REPO_NWO}; skipping Projects v2 fallback."
    fi
    return 1
  fi

  local sel_id="" sel_num="" sel_owner="" sel_title="" sel_closed=""
  local open_count=0
  local tag="" p_id="" p_num="" p_owner="" p_closed="" p_title="" p_owner_lc=""

  if [[ -n "${raw}" ]]; then
    while IFS=$'\t' read -r tag p_id p_num p_owner p_closed p_title; do
      [[ "${tag}" == "PROJ" ]] || continue
      [[ "${p_owner}" == "-" ]] && p_owner="${REPO_OWNER}"
      [[ "${p_title}" == "-" ]] && p_title=""
      p_owner_lc="$(lowercase "${p_owner}")"

      if [[ -n "${want_num}" ]]; then
        if [[ "${p_num}" == "${want_num}" ]]; then
          if [[ -z "${want_owner_lc}" || "${p_owner_lc}" == "${want_owner_lc}" ]]; then
            sel_id="${p_id}"
            sel_num="${p_num}"
            sel_owner="${p_owner}"
            sel_title="${p_title}"
            sel_closed="${p_closed}"
            break
          fi
        fi
      else
        if [[ "${p_closed}" == "false" ]]; then
          if [[ -z "${want_owner_lc}" || "${p_owner_lc}" == "${want_owner_lc}" ]]; then
            open_count=$(( open_count + 1 ))
            if (( open_count == 1 )); then
              sel_id="${p_id}"
              sel_num="${p_num}"
              sel_owner="${p_owner}"
              sel_title="${p_title}"
              sel_closed="${p_closed}"
            fi
          fi
        fi
      fi
    done <<< "${raw}"
  fi

  # If explicit EPIC_PROJECT_NUMBER was not among the linked repository projects,
  # query the project directly under EPIC_PROJECT_OWNER (or REPO_OWNER).
  if [[ -n "${want_num}" && -z "${sel_id}" ]]; then
    local lookup_owner="${want_owner:-${REPO_OWNER}}"
    local owner_query="" owner_jq="" owner_raw="" owner_rc=0
    # shellcheck disable=SC2016
    owner_query='
query($owner: String!, $number: Int!) {
  repositoryOwner(login: $owner) {
    ... on ProjectV2Owner {
      projectV2(number: $number) {
        id number title url closed
        owner {
          ... on User { login }
          ... on Organization { login }
        }
        fields(first: 50) {
          nodes {
            __typename
            ... on ProjectV2Field { id name dataType }
            ... on ProjectV2SingleSelectField { id name dataType options { id name } }
          }
        }
      }
    }
  }
}'
    # shellcheck disable=SC2016
    owner_jq='
.data.repositoryOwner.projectV2
| select(. != null)
| . as $p
| (
    "PROJ\t\($p.id)\t\($p.number)\t\($p.owner.login // "-")\t\($p.closed)\t\(($p.title // "-") | gsub("[\t\r\n]"; " "))",
    ($p.fields.nodes[]? |
      if .__typename == "ProjectV2SingleSelectField" then
        "PFIELD\t\($p.id)\t\(.id)\tSINGLE_SELECT\t\((.name // "-") | gsub("[\t\r\n]"; " "))",
        (. as $f | .options[]? | "POPT\t\($p.id)\t\($f.id)\t\(.id)\t\((.name // "-") | gsub("[\t\r\n]"; " "))")
      elif .__typename == "ProjectV2Field" and .dataType == "DATE" then
        "PFIELD\t\($p.id)\t\(.id)\tDATE\t\((.name // "-") | gsub("[\t\r\n]"; " "))"
      else
        empty
      end
    )
  )'
    owner_raw="$(gh api graphql -f owner="${lookup_owner}" -F number="${want_num}" -f query="${owner_query}" --jq "${owner_jq}" 2>&1)" || owner_rc=$?
    if (( owner_rc != 0 )); then
      if is_scope_or_perm_error "${owner_raw}"; then
        warn "Projects v2 fallback unavailable (missing 'project' scope). Run 'gh auth refresh -s project' to enable Projects v2 fallback; skipping."
      else
        warn "Failed to look up explicit fallback project #${want_num} (owner: ${lookup_owner}); skipping."
      fi
      return 1
    fi
    raw="${owner_raw}"
    if [[ -n "${raw}" ]]; then
      while IFS=$'\t' read -r tag p_id p_num p_owner p_closed p_title; do
        [[ "${tag}" == "PROJ" ]] || continue
        [[ "${p_owner}" == "-" ]] && p_owner="${lookup_owner}"
        [[ "${p_title}" == "-" ]] && p_title=""
        sel_id="${p_id}"
        sel_num="${p_num}"
        sel_owner="${p_owner}"
        sel_title="${p_title}"
        sel_closed="${p_closed}"
        break
      done <<< "${raw}"
    fi
  fi

  if [[ -z "${want_num}" ]] && (( open_count > 1 )); then
    warn "Found ${open_count} open Projects v2 linked to ${REPO_NWO}; set EPIC_PROJECT_NUMBER (and optional EPIC_PROJECT_OWNER) to choose a fallback project."
    return 1
  fi

  if [[ -z "${sel_id}" ]]; then
    if [[ -n "${want_num}" ]]; then
      warn "Explicit Projects v2 fallback project #${want_num} (owner: ${want_owner:-${REPO_OWNER}}) was not found; skipping."
    fi
    return 1
  fi

  if [[ "${sel_closed}" == "true" ]]; then
    warn "Projects v2 fallback project #${sel_num} ('${sel_title}') is closed; skipping."
    return 1
  fi

  local line=""
  PROJECT_FALLBACK_ID="${sel_id}"
  PROJECT_FALLBACK_NUMBER="${sel_num}"
  PROJECT_FALLBACK_OWNER="${sel_owner}"
  PROJECT_FALLBACK_TITLE="${sel_title}"
  PROJECT_FALLBACK_FIELDS_TSV=""
  while IFS= read -r line; do
    case "${line}" in
      "PFIELD"$'\t'"${sel_id}"$'\t'*|"POPT"$'\t'"${sel_id}"$'\t'*)
        PROJECT_FALLBACK_FIELDS_TSV+="${line}"$'\n'
        ;;
    esac
  done <<< "${raw}"

  PROJECT_FALLBACK_AVAILABLE="true"
  info "Using Projects v2 fallback: #${PROJECT_FALLBACK_NUMBER} ('${PROJECT_FALLBACK_TITLE}', owner: ${PROJECT_FALLBACK_OWNER})."
  return 0
}

find_project_field() {
  local wanted_lc=""
  wanted_lc="$(lowercase "$1")"
  [[ "${PROJECT_FALLBACK_AVAILABLE}" == "true" && -n "${PROJECT_FALLBACK_FIELDS_TSV}" ]] || return 1

  local tag="" _="" fid="" fkind="" fname=""
  while IFS=$'\t' read -r tag _ fid fkind fname; do
    if [[ "${tag}" == "PFIELD" ]]; then
      if [[ "$(lowercase "${fname}")" == "${wanted_lc}" ]]; then
        printf '%s\t%s\t%s\n' "${fid}" "${fname}" "${fkind}"
        return 0
      fi
    fi
  done <<< "${PROJECT_FALLBACK_FIELDS_TSV}"
  return 1
}

find_project_field_option() {
  local field_id="$1"
  local opt_lc=""
  opt_lc="$(lowercase "$2")"
  [[ "${PROJECT_FALLBACK_AVAILABLE}" == "true" && -n "${PROJECT_FALLBACK_FIELDS_TSV}" ]] || return 1

  local tag="" _="" fid="" oid="" oname=""
  while IFS=$'\t' read -r tag _ fid oid oname; do
    if [[ "${tag}" == "POPT" && "${fid}" == "${field_id}" ]]; then
      if [[ "$(lowercase "${oname}")" == "${opt_lc}" ]]; then
        printf '%s\t%s\n' "${oid}" "${oname}"
        return 0
      fi
    fi
  done <<< "${PROJECT_FALLBACK_FIELDS_TSV}"
  return 1
}

ensure_project_item_id() {
  local issue_num="$1"
  PROJECT_LAST_ITEM_ID=""
  resolve_repo

  local c_num="" c_id=""
  if [[ -n "${PROJECT_ITEM_CACHE_TSV}" ]]; then
    while IFS=$'\t' read -r c_num c_id; do
      if [[ "${c_num}" == "${issue_num}" && -n "${c_id}" ]]; then
        PROJECT_LAST_ITEM_ID="${c_id}"
        return 0
      fi
    done <<< "${PROJECT_ITEM_CACHE_TSV}"
  fi

  local issue_url="https://github.com/${REPO_NWO}/issues/${issue_num}"
  local raw_out="" item_id="" line="" rc=0
  raw_out="$(gh project item-add "${PROJECT_FALLBACK_NUMBER}" \
    --owner "${PROJECT_FALLBACK_OWNER}" \
    --url "${issue_url}" \
    --format json --jq '.id' 2>&1)" || rc=$?

  if (( rc == 0 )); then
    while IFS= read -r line; do
      line="${line%$'\r'}"
      line="${line#"${line%%[![:space:]]*}"}"
      line="${line%"${line##*[![:space:]]}"}"
      [[ -n "${line}" ]] && item_id="${line}"
    done <<< "${raw_out}"
  fi

  if (( rc != 0 )) || [[ -z "${item_id}" || "${item_id}" == "null" ]]; then
    if is_scope_or_perm_error "${raw_out}"; then
      warn "Projects v2 item-add failed (missing 'project' write scope). Run 'gh auth refresh -s project'; skipping."
      PROJECT_FALLBACK_AVAILABLE="false"
    else
      warn "Projects v2 item-add failed for issue #${issue_num}: ${raw_out}"
    fi
    return 1
  fi

  PROJECT_ITEM_CACHE_TSV+="${issue_num}"$'\t'"${item_id}"$'\n'
  PROJECT_LAST_ITEM_ID="${item_id}"
  return 0
}

apply_project_field() {
  local issue_num="$1"
  local field_name="$2"
  local value="$3"
  local strict="${4:-false}"

  local field_lc="" field_norm=""
  field_lc="$(lowercase "${field_name}")"
  field_norm="${field_lc//[[:space:]_-]/}"
  if [[ "${field_norm}" == "targetdate" ]]; then
    die "Setting 'Target date' is strictly forbidden by @github-epic policy."
  fi

  if ! discover_fallback_project; then
    return 1
  fi

  local frow="" fid="" fname="" fkind=""
  if ! frow="$(find_project_field "${field_name}")"; then
    if [[ "${field_lc}" == "effort" ]] && frow="$(find_project_field "Estimate")"; then
      :
    else
      warn "Fallback project #${PROJECT_FALLBACK_NUMBER} has no matching field for '${field_name}'; skipping."
      return 1
    fi
  fi
  IFS=$'\t' read -r fid fname fkind <<< "${frow}"

  local item_id="" edit_out="" edit_rc=0
  if [[ "${fkind}" == "SINGLE_SELECT" ]]; then
    local orow="" oid="" oname=""
    if ! orow="$(find_project_field_option "${fid}" "${value}")"; then
      if [[ "${strict}" == "false" && "$(lowercase "${fname}")" == "priority" && "$(lowercase "${value}")" == "urgent" ]]; then
        if orow="$(find_project_field_option "${fid}" "High")"; then
          warn "Fallback project #${PROJECT_FALLBACK_NUMBER} field '${fname}' lacks 'Urgent'; falling back to 'High'."
        fi
      fi
    fi
    if [[ -z "${orow}" ]]; then
      warn "Option '${value}' not found on Projects v2 field '${fname}' (project #${PROJECT_FALLBACK_NUMBER}); skipping."
      return 1
    fi
    IFS=$'\t' read -r oid oname <<< "${orow}"

    ensure_project_item_id "${issue_num}" || return 1
    item_id="${PROJECT_LAST_ITEM_ID}"
    edit_out="$(gh project item-edit \
      --id "${item_id}" \
      --project-id "${PROJECT_FALLBACK_ID}" \
      --field-id "${fid}" \
      --single-select-option-id "${oid}" 2>&1)" || edit_rc=$?
    if (( edit_rc != 0 )); then
      if is_scope_or_perm_error "${edit_out}"; then
        warn "Projects v2 item-edit failed (missing 'project' write scope). Run 'gh auth refresh -s project'; skipping."
        PROJECT_FALLBACK_AVAILABLE="false"
      else
        warn "Projects v2 item-edit failed for issue #${issue_num} field '${fname}': ${edit_out}"
      fi
      return 1
    fi
    info "Set issue #${issue_num} Projects v2 field '${fname}' = '${oname}' (project #${PROJECT_FALLBACK_NUMBER})."
    return 0
  elif [[ "${fkind}" == "DATE" ]]; then
    if [[ ! "${value}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
      die "Invalid date '${value}' for field '${fname}'. Expected YYYY-MM-DD."
    fi
    ensure_project_item_id "${issue_num}" || return 1
    item_id="${PROJECT_LAST_ITEM_ID}"
    edit_out="$(gh project item-edit \
      --id "${item_id}" \
      --project-id "${PROJECT_FALLBACK_ID}" \
      --field-id "${fid}" \
      --date "${value}" 2>&1)" || edit_rc=$?
    if (( edit_rc != 0 )); then
      if is_scope_or_perm_error "${edit_out}"; then
        warn "Projects v2 item-edit failed (missing 'project' write scope). Run 'gh auth refresh -s project'; skipping."
        PROJECT_FALLBACK_AVAILABLE="false"
      else
        warn "Projects v2 item-edit failed for issue #${issue_num} field '${fname}': ${edit_out}"
      fi
      return 1
    fi
    info "Set issue #${issue_num} Projects v2 field '${fname}' = '${value}' (project #${PROJECT_FALLBACK_NUMBER})."
    return 0
  fi

  warn "Unsupported Projects v2 field kind '${fkind}' for '${fname}'; skipping."
  return 1
}

# ------------------------------------------------------------------------------
# GraphQL / REST atomic operations
# ------------------------------------------------------------------------------

get_issue_node_id() {
  local num="$1"
  resolve_repo
  local node_id=""
  # shellcheck disable=SC2016
  node_id="$(gh api graphql -f owner="${REPO_OWNER}" -f name="${REPO_NAME}" -F num="${num}" -f query='
query($owner: String!, $name: String!, $num: Int!) {
  repository(owner: $owner, name: $name) {
    issue(number: $num) { id }
  }
}' --jq '.data.repository.issue.id // ""')"
  if [[ -z "${node_id}" || "${node_id}" == "null" ]]; then
    die "Could not resolve GraphQL node ID for issue #${num} in ${REPO_NWO}."
  fi
  printf '%s\n' "${node_id}"
}

get_pr_node_id() {
  local num="$1"
  resolve_repo
  local node_id=""
  # shellcheck disable=SC2016
  node_id="$(gh api graphql -f owner="${REPO_OWNER}" -f name="${REPO_NAME}" -F num="${num}" -f query='
query($owner: String!, $name: String!, $num: Int!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $num) { id }
  }
}' --jq '.data.repository.pullRequest.id // ""')"
  if [[ -z "${node_id}" || "${node_id}" == "null" ]]; then
    die "Could not resolve GraphQL node ID for PR #${num} in ${REPO_NWO}."
  fi
  printf '%s\n' "${node_id}"
}

get_issue_status_name() {
  local num="$1"
  resolve_repo
  load_repo_capabilities
  if [[ "${REPO_HAS_PLANNING_STATUSES}" != "true" ]]; then
    printf '\n'
    return 0
  fi
  # shellcheck disable=SC2016
  gh api graphql -f owner="${REPO_OWNER}" -f name="${REPO_NAME}" -F num="${num}" -f query='
query($owner: String!, $name: String!, $num: Int!) {
  repository(owner: $owner, name: $name) {
    issue(number: $num) { status { name } }
  }
}' --jq '.data.repository.issue.status.name // ""' 2>/dev/null || true
}

assign_self_impl() {
  local num="$1"
  validate_pos_int "${num}" "issue or PR number"
  resolve_repo
  resolve_login
  validate_assignee_login "${GH_LOGIN}" "authenticated gh user"
  local assigned=""
  assigned="$(gh api -X POST "repos/${REPO_NWO}/issues/${num}/assignees" \
    -f "assignees[]=${GH_LOGIN}" \
    --jq '[.assignees[]?.login] | join(",")' 2>/dev/null || true)"
  if [[ -z "${assigned}" ]]; then
    assigned="$(gh api "repos/${REPO_NWO}/issues/${num}" \
      --jq '[.assignees[]?.login] | join(",")' 2>/dev/null || true)"
  fi
  if [[ -z "${assigned}" ]]; then
    die "Failed to ensure non-empty assignee on #${num} for '@${GH_LOGIN}'."
  fi
  info "Assigned #${num} to @${GH_LOGIN} (assignees: ${assigned})."
}

assign_default_impl() {
  local num="$1"
  validate_pos_int "${num}" "issue or PR number"
  resolve_repo
  resolve_default_assignee
  validate_assignee_login "${DEFAULT_ASSIGNEE}" "default assignee"

  local assigned=""
  local fallback_err=""
  local chosen_assignee="${DEFAULT_ASSIGNEE}"
  local chosen_source="${DEFAULT_ASSIGNEE_SOURCE}"
  assigned="$(gh api -X POST "repos/${REPO_NWO}/issues/${num}/assignees" \
    -f "assignees[]=${DEFAULT_ASSIGNEE}" \
    --jq '[.assignees[]?.login] | join(",")' 2>/dev/null || true)"

  if [[ -z "${assigned}" ]]; then
    if try_resolve_login; then
      if [[ "${DEFAULT_ASSIGNEE}" != "${GH_LOGIN}" ]]; then
        warn "Assigning default CODEOWNER '@${DEFAULT_ASSIGNEE}' to #${num} left assignees empty; falling back to authenticated user '@${GH_LOGIN}'."
        chosen_assignee="${GH_LOGIN}"
        chosen_source="authenticated gh user fallback"
        assigned="$(gh api -X POST "repos/${REPO_NWO}/issues/${num}/assignees" \
          -f "assignees[]=${GH_LOGIN}" \
          --jq '[.assignees[]?.login] | join(",")' 2>/dev/null || true)"
      fi
    else
      fallback_err="${GH_LOGIN_ERROR}"
    fi
  fi

  if [[ -z "${assigned}" ]]; then
    assigned="$(gh api "repos/${REPO_NWO}/issues/${num}" \
      --jq '[.assignees[]?.login] | join(",")' 2>/dev/null || true)"
  fi
  if [[ -z "${assigned}" ]]; then
    if [[ -n "${fallback_err}" ]]; then
      die "Failed to ensure non-empty assignee on #${num}: assigning '@${DEFAULT_ASSIGNEE}' (${DEFAULT_ASSIGNEE_SOURCE}) left assignees empty, and fallback 'gh api user' lookup failed (${fallback_err}). Authenticate a user account via 'gh auth login', or configure an assignable individual default owner in CODEOWNERS."
    fi
    if [[ -n "${GH_LOGIN}" && "${DEFAULT_ASSIGNEE}" != "${GH_LOGIN}" ]]; then
      die "Failed to ensure non-empty assignee on #${num} (tried '@${DEFAULT_ASSIGNEE}' and '@${GH_LOGIN}')."
    fi
    die "Failed to ensure non-empty assignee on #${num} (tried '@${DEFAULT_ASSIGNEE}')."
  fi
  info "Assigned #${num} to @${chosen_assignee} (${chosen_source}; assignees: ${assigned})."
}

verify_or_repair_assignee() {
  local num="$1"
  validate_pos_int "${num}" "issue or PR number"
  resolve_repo
  local current_assignees=""
  current_assignees="$(gh api "repos/${REPO_NWO}/issues/${num}" \
    --jq '[.assignees[]?.login] | join(",")' 2>/dev/null || true)"
  if [[ -n "${current_assignees}" ]]; then
    return 0
  fi
  warn "Resource #${num} has empty assignees after creation; enforcing default assignee."
  assign_default_impl "${num}"
}

get_issue_type_name() {
  local issue_num="$1"
  resolve_repo
  local tname="" rc=0
  # shellcheck disable=SC2016
  tname="$(gh api "repos/${REPO_NWO}/issues/${issue_num}" --jq '.type.name // ""' 2>&1)" || rc=$?
  if (( rc != 0 )); then
    die "Failed to read Issue Type for issue #${issue_num} from ${REPO_NWO}: ${tname}"
  fi
  if [[ -z "${tname}" || "${tname}" == "null" ]]; then
    tname=""
  fi
  printf '%s\n' "${tname}"
}

apply_issue_type_with_fallback() {
  local issue_num="$1"
  local canonical_type="$2"
  resolve_repo

  local row="" type_id="" type_name="" type_desc=""
  if ! row="$(find_issue_type_row "${canonical_type}")"; then
    die "Issue type '${canonical_type}' is not enabled on ${REPO_NWO} (enabled Issue Types: $(enabled_issue_types_csv))."
  fi
  IFS=$'\t' read -r type_id type_name type_desc <<< "${row}"
  : "${type_desc}"
  [[ "${type_id}" == "-" ]] && type_id=""

  local cur_type=""
  if gh issue edit "${issue_num}" --type "${type_name}" >&2; then
    cur_type="$(get_issue_type_name "${issue_num}")"
    if [[ "${cur_type}" == "${type_name}" ]]; then
      info "Set and verified issue #${issue_num} type: '${type_name}'."
      return 0
    fi
    warn "'gh issue edit ${issue_num} --type \"${type_name}\"' did not persist Issue Type (read back: '${cur_type:-unset}'); retrying via REST PATCH."
  else
    warn "'gh issue edit ${issue_num} --type \"${type_name}\"' failed; retrying via REST PATCH."
  fi

  if gh api -X PATCH "repos/${REPO_NWO}/issues/${issue_num}" -f type="${type_name}" >/dev/null 2>&1; then
    cur_type="$(get_issue_type_name "${issue_num}")"
    if [[ "${cur_type}" == "${type_name}" ]]; then
      info "Set and verified issue #${issue_num} type via REST PATCH: '${type_name}'."
      return 0
    fi
    warn "REST PATCH did not persist Issue Type '${type_name}' on #${issue_num} (read back: '${cur_type:-unset}'); retrying via GraphQL updateIssueIssueType."
  else
    warn "REST PATCH failed to set Issue Type '${type_name}' on #${issue_num}; retrying via GraphQL updateIssueIssueType."
  fi

  if [[ -n "${type_id}" ]]; then
    local issue_id=""
    issue_id="$(get_issue_node_id "${issue_num}")"
    # shellcheck disable=SC2016
    if gh api graphql -f issueId="${issue_id}" -f issueTypeId="${type_id}" -f query='
mutation($issueId: ID!, $issueTypeId: ID!) {
  updateIssueIssueType(input: { issueId: $issueId, issueTypeId: $issueTypeId }) {
    issue { id number issueType { id name } }
  }
}' >/dev/null 2>&1; then
      cur_type="$(get_issue_type_name "${issue_num}")"
      if [[ "${cur_type}" == "${type_name}" ]]; then
        info "Set and verified issue #${issue_num} type via GraphQL updateIssueIssueType: '${type_name}'."
        return 0
      fi
    fi
  fi

  die "Failed to set and verify GitHub Issue Type '${type_name}' on issue #${issue_num} (read back: '${cur_type:-unset}') after trying 'gh issue edit --type', REST PATCH, and GraphQL updateIssueIssueType. Verify push/write permissions and Settings -> Planning -> Issue types."
}

verify_or_repair_issue_type() {
  local issue_num="$1"
  local role="${2:-}"
  local desired_type="${3:-}"
  local require_issue_type="${4:-true}"
  validate_pos_int "${issue_num}" "issue number"
  if [[ -n "${role}" ]]; then
    validate_issue_role_arg "${role}"
  fi
  resolve_repo
  load_repo_capabilities

  if ! has_enabled_issue_types; then
    if [[ "${require_issue_type}" == "true" ]]; then
      die_no_enabled_issue_types
    fi
    warn "Repository '${REPO_NWO}' has zero enabled GitHub Issue Types; skipping Issue Type check on #${issue_num} (--no-require-issue-type)."
    return 0
  fi

  local cur_type=""
  cur_type="$(get_issue_type_name "${issue_num}")"

  if [[ -n "${desired_type}" && "$(lowercase "${desired_type}")" != "auto" ]]; then
    local canonical_desired=""
    if ! canonical_desired="$(find_issue_type_name "${desired_type}")"; then
      die "Issue type '${desired_type}' is not enabled on ${REPO_NWO} (enabled Issue Types: $(enabled_issue_types_csv))."
    fi
    if [[ "${cur_type}" == "${canonical_desired}" ]]; then
      info "Verified issue #${issue_num} type: '${cur_type}'."
      return 0
    fi
    warn "Issue #${issue_num} has Issue Type '${cur_type:-unset}' (expected '${canonical_desired}'); repairing."
    apply_issue_type_with_fallback "${issue_num}" "${canonical_desired}"
    return 0
  fi

  if [[ -n "${cur_type}" ]] && find_issue_type_exact "${cur_type}" >/dev/null; then
    info "Verified issue #${issue_num} type: '${cur_type}'."
    return 0
  fi

  local iss_blob="" iss_meta="" iss_title="" iss_labels="" iss_body="" iss_rc=0
  # shellcheck disable=SC2016
  iss_blob="$(gh api "repos/${REPO_NWO}/issues/${issue_num}" \
    --jq '"\(if ((.title // "") | gsub("[\t\r\n]"; " ")) == "" then "-" else ((.title // "") | gsub("[\t\r\n]"; " ")) end)\t\(if ([.labels[]?.name] | join(",")) == "" then "-" else ([.labels[]?.name] | join(",")) end)\n\(.body // "")"' 2>&1)" || iss_rc=$?
  if (( iss_rc != 0 )); then
    die "Failed to read issue #${issue_num} metadata from ${REPO_NWO} for Issue Type inference: ${iss_blob}"
  fi
  iss_meta="${iss_blob%%$'\n'*}"
  if [[ "${iss_blob}" == *$'\n'* ]]; then
    iss_body="${iss_blob#*$'\n'}"
  fi
  IFS=$'\t' read -r iss_title iss_labels <<< "${iss_meta}"
  [[ "${iss_title}" == "-" ]] && iss_title=""
  [[ "${iss_labels}" == "-" ]] && iss_labels=""

  if [[ -z "${role}" ]]; then
    if [[ ",${iss_labels}," == *",super-issue,"* ]]; then
      role="super"
    else
      role="sub"
    fi
  fi

  local inferred_type=""
  inferred_type="$(infer_issue_type "${role}" "${iss_title}" "${iss_body}")"
  warn "Issue #${issue_num} has unset/invalid Issue Type ('${cur_type:-unset}'); repairing to inferred type '${inferred_type}'."
  apply_issue_type_with_fallback "${issue_num}" "${inferred_type}"
}

set_type_impl() {
  local issue_num="$1"
  local requested_type="$2"
  local require_issue_type="${3:-true}"
  validate_pos_int "${issue_num}" "issue number"
  validate_issue_type_arg "${requested_type}"
  resolve_repo
  load_repo_capabilities

  if ! has_enabled_issue_types; then
    if [[ "${require_issue_type}" == "true" ]]; then
      die_no_enabled_issue_types
    fi
    warn "Repository '${REPO_NWO}' has zero enabled GitHub Issue Types; skipping set-type on #${issue_num} (--no-require-issue-type)."
    return 0
  fi

  local resolved=""
  if ! resolved="$(find_issue_type_name "${requested_type}")"; then
    die "Issue type '${requested_type}' is not enabled on ${REPO_NWO} (enabled Issue Types: $(enabled_issue_types_csv))."
  fi
  apply_issue_type_with_fallback "${issue_num}" "${resolved}"
}

apply_issue_status() {
  local issue_num="$1"
  local requested_status="$2"
  local close_fallback="${3:-false}"
  local close_comment="${4:-}"
  validate_pos_int "${issue_num}" "issue number"
  validate_any_status_arg "${requested_status}"
  resolve_repo

  local status_line="" status_id="" status_name=""
  if status_line="$(find_planning_status_id "${requested_status}")"; then
    IFS=$'\t' read -r status_id status_name <<< "${status_line}"
    local issue_id=""
    issue_id="$(get_issue_node_id "${issue_num}")"
    # shellcheck disable=SC2016
    if gh api graphql -f issueId="${issue_id}" -f statusId="${status_id}" -f query='
mutation($issueId: ID!, $statusId: ID!) {
  setIssueStatus(input: { issueId: $issueId, statusId: $statusId }) {
    issue { id number state stateReason status { id name } }
  }
}' >/dev/null; then
      info "Set issue #${issue_num} status to '${status_name}'."
      return 0
    fi
    warn "setIssueStatus('${status_name}') failed for issue #${issue_num}."
  else
    warn "Planning status '${requested_status}' is unavailable on ${REPO_NWO}."
  fi

  # Fallback to Projects v2 Status field if available. Note: updating Project v2 Status
  # does NOT close the issue by itself, so closed statuses still run gh issue close below.
  apply_project_field "${issue_num}" "Status" "${requested_status}" "false" || true

  if [[ "${close_fallback}" == "true" ]]; then
    case "${requested_status}" in
      "Done")
        warn "Falling back to 'gh issue close ${issue_num} --reason completed'."
        if [[ -n "${close_comment}" ]]; then
          gh issue close "${issue_num}" --reason completed --comment "${close_comment}" >&2
        else
          gh issue close "${issue_num}" --reason completed >&2
        fi
        ;;
      "Not planned")
        warn "Falling back to 'gh issue close ${issue_num} --reason \"not planned\"'."
        gh issue close "${issue_num}" --reason "not planned" >&2
        ;;
      "Duplicate")
        warn "Falling back to 'gh issue close ${issue_num} --reason duplicate'."
        gh issue close "${issue_num}" --reason duplicate >&2
        ;;
    esac
  fi
  return 0
}

apply_issue_field() {
  local issue_num="$1"
  local field_name="$2"
  local value="$3"
  local strict="${4:-true}"

  validate_pos_int "${issue_num}" "issue number"
  [[ -n "${field_name}" ]] || die "Issue field name cannot be empty."
  [[ -n "${value}" ]] || die "Issue field value cannot be empty."

  local field_lc="" field_norm=""
  field_lc="$(lowercase "${field_name}")"
  field_norm="${field_lc//[[:space:]_-]/}"
  if [[ "${field_norm}" == "targetdate" ]]; then
    die "Setting 'Target date' is strictly forbidden by @github-epic policy."
  fi

  resolve_repo
  local field_row="" field_id="" canonical_field="" field_kind=""
  if ! field_row="$(find_issue_field "${field_name}")"; then
    if apply_project_field "${issue_num}" "${field_name}" "${value}" "${strict}"; then
      return 0
    fi
    warn "Issue field '${field_name}' is not enabled on ${REPO_NWO}; skipping."
    return 0
  fi
  IFS=$'\t' read -r field_id canonical_field field_kind <<< "${field_row}"
  : "${field_id}"

  local resolved_val=""
  if [[ "${field_kind}" == "SINGLE_SELECT" ]]; then
    local opt_row="" opt_id="" opt_name=""
    if ! opt_row="$(find_issue_field_option "${canonical_field}" "${value}")"; then
      if [[ "${strict}" == "true" ]]; then
        die "Option '${value}' is not valid for Issue Field '${canonical_field}' on ${REPO_NWO}."
      fi
      warn "Option '${value}' not found on Issue Field '${canonical_field}' in ${REPO_NWO}; skipping."
      return 0
    fi
    IFS=$'\t' read -r opt_id opt_name <<< "${opt_row}"
    : "${opt_id}"
    resolved_val="${opt_name}"
  elif [[ "${field_kind}" == "DATE" ]]; then
    if [[ ! "${value}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
      die "Invalid date '${value}' for field '${canonical_field}'. Expected YYYY-MM-DD."
    fi
    resolved_val="${value}"
  else
    warn "Unsupported field kind '${field_kind}' for '${canonical_field}'; skipping."
    return 0
  fi

  local issue_id=""
  issue_id="$(get_issue_node_id "${issue_num}")"

  # shellcheck disable=SC2016
  if gh api graphql -f issueId="${issue_id}" -f fieldName="${canonical_field}" -f value="${resolved_val}" -f query='
mutation($issueId: ID!, $fieldName: String!, $value: String!) {
  updateIssue(input: {
    id: $issueId,
    issueFieldUpdates: [{ fieldName: $fieldName, operation: SET, value: $value }]
  }) {
    issue {
      id number
      issueFieldValues(first: 20) {
        nodes {
          __typename
          ... on IssueFieldSingleSelectValue { name value }
          ... on IssueFieldDateValue { value }
        }
      }
    }
  }
}' >/dev/null; then
    info "Set issue #${issue_num} field '${canonical_field}' = '${resolved_val}'."
  else
    if [[ "${strict}" == "true" ]]; then
      die "Failed to set Issue Field '${canonical_field}' = '${resolved_val}' on issue #${issue_num}."
    fi
    warn "Failed to set Issue Field '${canonical_field}' = '${resolved_val}' on issue #${issue_num}; continuing."
  fi
}

set_effort_impl() {
  local issue_num="$1"
  local effort="$2"
  validate_pos_int "${issue_num}" "issue number"
  validate_effort_arg "${effort}"
  resolve_repo

  if find_issue_field "Effort" >/dev/null; then
    apply_issue_field "${issue_num}" "Effort" "${effort}" "true"
  elif find_issue_field "Estimate" >/dev/null; then
    apply_issue_field "${issue_num}" "Estimate" "${effort}" "true"
  elif apply_project_field "${issue_num}" "Effort" "${effort}" "true"; then
    return 0
  else
    warn "Neither 'Effort' nor 'Estimate' Issue Field is enabled on ${REPO_NWO}; skipping."
  fi
}

get_open_blockers() {
  local issue_num="$1"
  local best_effort="${2:-false}"
  resolve_repo
  local raw="" rc=0
  # shellcheck disable=SC2016
  raw="$(gh api --paginate "repos/${REPO_NWO}/issues/${issue_num}/dependencies/blocked_by?per_page=100" \
    --jq '.[] | select(.state == "open") | "#\(.number)"' 2>&1)" || rc=$?
  if (( rc != 0 )); then
    if [[ "${best_effort}" == "true" ]]; then
      warn "Could not query blocked_by dependencies for #${issue_num}: ${raw}"
      return 0
    fi
    die "Failed to query blocked_by dependencies for #${issue_num} in ${REPO_NWO}: ${raw}"
  fi
  if [[ -z "${raw}" ]]; then
    return 0
  fi
  local -a blockers=()
  local line=""
  while IFS= read -r line; do
    [[ -n "${line}" ]] && blockers+=("${line}")
  done <<< "${raw}"
  if (( ${#blockers[@]} > 0 )); then
    join_by ", " "${blockers[@]}"
    printf '\n'
  fi
}

compute_next_sub() {
  local super_num="$1"
  resolve_repo
  local rows=""
  # shellcheck disable=SC2016
  rows="$(gh api --paginate "repos/${REPO_NWO}/issues/${super_num}/sub_issues?per_page=100" \
    --jq '
      .[]
      | select(.state == "open")
      | . as $iss
      | ( [ $iss.labels[]?.name | select(type == "string" and test("^P(0|[1-9][0-9]*)$")) | ltrimstr("P") | tonumber ] | if length > 0 then min else 999999999 end ) as $prank
      | "\($prank)\t\($iss.created_at)\t\($iss.number)"
    ')"
  if [[ -z "${rows}" ]]; then
    printf 'NONE\n'
    return 0
  fi
  local sorted="" next_num=""
  sorted="$(LC_ALL=C sort -t$'\t' -k1,1n -k2,2 -k3,3n <<< "${rows}")"
  IFS=$'\t' read -r _ _ next_num <<< "${sorted}"
  printf '%s\n' "${next_num:-NONE}"
}

get_issue_fifo_meta() {
  local num="$1"
  resolve_repo
  # shellcheck disable=SC2016
  gh api "repos/${REPO_NWO}/issues/${num}" --jq '
    . as $iss
    | ( [ $iss.labels[]?.name | select(type == "string" and test("^P(0|[1-9][0-9]*)$")) | ltrimstr("P") | tonumber ] | if length > 0 then min else 999999999 end ) as $prank
    | "\($iss.state)\t\($prank)\t\($iss.created_at)\t\($iss.number)"
  '
}

check_sibling_priority_inversion() {
  local blocked_num="$1"
  local blocker_num="$2"
  resolve_repo

  local parent_a="" parent_b=""
  parent_a="$(gh api "repos/${REPO_NWO}/issues/${blocked_num}/parent" --jq '.number // ""' 2>/dev/null || true)"
  [[ -n "${parent_a}" && "${parent_a}" != "null" ]] || return 0

  parent_b="$(gh api "repos/${REPO_NWO}/issues/${blocker_num}/parent" --jq '.number // ""' 2>/dev/null || true)"
  [[ -n "${parent_b}" && "${parent_b}" != "null" && "${parent_a}" == "${parent_b}" ]] || return 0

  local meta_a="" meta_b=""
  local state_a="" rank_a="" created_a="" num_a=""
  local state_b="" rank_b="" created_b="" num_b=""
  meta_a="$(get_issue_fifo_meta "${blocked_num}")"
  meta_b="$(get_issue_fifo_meta "${blocker_num}")"
  IFS=$'\t' read -r state_a rank_a created_a num_a <<< "${meta_a}"
  IFS=$'\t' read -r state_b rank_b created_b num_b <<< "${meta_b}"

  if [[ "${state_a}" != "open" || "${state_b}" != "open" ]]; then
    return 0
  fi

  local a_before_b="false"
  if (( rank_a < rank_b )); then
    a_before_b="true"
  elif (( rank_a == rank_b )); then
    if [[ "${created_a}" < "${created_b}" ]]; then
      a_before_b="true"
    elif [[ "${created_a}" == "${created_b}" ]] && (( num_a < num_b )); then
      a_before_b="true"
    fi
  fi

  if [[ "${a_before_b}" == "true" ]]; then
    die "FIFO priority-inversion deadlock under Super-Issue #${parent_a}: #${blocked_num} (P${rank_a}, ${created_a}) sorts before its blocker #${blocker_num} (P${rank_b}, ${created_b})."
  fi
}

precheck_new_sub_inversion() {
  local super_num="$1"
  local new_rank="$2"
  local rel_type="$3"
  local target_num="$4"
  resolve_repo

  local target_parent=""
  target_parent="$(gh api "repos/${REPO_NWO}/issues/${target_num}/parent" --jq '.number // ""' 2>/dev/null || true)"
  [[ "${target_parent}" == "${super_num}" ]] || return 0

  local meta="" state_t="" rank_t="" created_t="" num_t=""
  meta="$(get_issue_fifo_meta "${target_num}")"
  IFS=$'\t' read -r state_t rank_t created_t num_t <<< "${meta}"
  : "${created_t}" "${num_t}"
  [[ "${state_t}" == "open" ]] || return 0

  # New sub-issue will be created AFTER existing sibling #target_num.
  if [[ "${rel_type}" == "blocked-by" ]]; then
    if (( new_rank < rank_t )); then
      die "FIFO priority-inversion deadlock under Super-Issue #${super_num}: new P${new_rank} sub-issue cannot be blocked-by lower-priority open sibling #${target_num} (P${rank_t})."
    fi
  elif [[ "${rel_type}" == "blocking" ]]; then
    if (( new_rank >= rank_t )); then
      die "FIFO priority-inversion deadlock under Super-Issue #${super_num}: new P${new_rank} sub-issue (created later) cannot block earlier/higher-priority open sibling #${target_num} (P${rank_t})."
    fi
  fi
}

get_issue_db_id() {
  local num="$1"
  validate_pos_int "${num}" "issue number"
  resolve_repo
  local db_id=""
  db_id="$(gh api "repos/${REPO_NWO}/issues/${num}" --jq '.id // ""')"
  if [[ -z "${db_id}" || "${db_id}" == "null" || ! "${db_id}" =~ ^[1-9][0-9]*$ ]]; then
    die "Could not resolve integer database ID for issue #${num} in ${REPO_NWO}."
  fi
  printf '%s\n' "${db_id}"
}

is_same_repo_url() {
  local rurl="${1:-}"
  if [[ -z "${rurl}" || "${rurl}" == "-" ]]; then
    return 0
  fi
  local rurl_lc="" nwo_lc=""
  rurl_lc="$(lowercase "${rurl}")"
  nwo_lc="$(lowercase "${REPO_NWO}")"
  [[ "${rurl_lc}" == *"/repos/${nwo_lc}" ]]
}

list_blocked_by_entries() {
  local issue_num="$1"
  resolve_repo
  # Prints: number \t id \t state \t repository_url (with '-' sentinel for empty fields)
  # shellcheck disable=SC2016
  gh api --paginate "repos/${REPO_NWO}/issues/${issue_num}/dependencies/blocked_by?per_page=100" \
    --jq '.[] | "\(if (.number // "") == "" then "-" else (.number | tostring) end)\t\(if (.id // "") == "" then "-" else (.id | tostring) end)\t\(if (.state // "") == "" then "-" else .state end)\t\(if (.repository_url // "") == "" then "-" else .repository_url end)"'
}

is_blocked_by_present() {
  local blocked_num="$1"
  local blocker_num="$2"
  local rows="" row_num="" row_id="" row_state="" row_repo=""
  rows="$(list_blocked_by_entries "${blocked_num}" 2>/dev/null || true)"
  [[ -n "${rows}" ]] || return 1
  while IFS=$'\t' read -r row_num row_id row_state row_repo; do
    : "${row_id}" "${row_state}"
    if [[ "${row_num}" == "${blocker_num}" ]] && is_same_repo_url "${row_repo}"; then
      return 0
    fi
  done <<< "${rows}"
  return 1
}

is_blocked_by_cap_error() {
  local blocked_num="$1"
  local post_out="$2"
  if grep -qiE '(422|unprocessable|validation failed)' <<< "${post_out}"; then
    if grep -qiE '(blocked[_ -]?by|blocking|dependenc(y|ies)).*(limit|maximum|max|([^0-9]|^)50([^0-9]|$))|(limit|maximum|max)[[:space:]]+(of[[:space:]]+)?50([^0-9]|$)' <<< "${post_out}"; then
      return 0
    fi
  fi
  local rows="" count=0 row_num=""
  rows="$(list_blocked_by_entries "${blocked_num}" 2>/dev/null || true)"
  if [[ -n "${rows}" ]]; then
    while IFS=$'\t' read -r row_num _; do
      [[ -n "${row_num}" && "${row_num}" != "-" ]] && count=$(( count + 1 ))
    done <<< "${rows}"
  fi
  (( count >= 50 ))
}

verify_zero_open_blockers() {
  local issue_num="$1"
  local action_desc="${2:-proceed}"
  resolve_repo
  local open_blockers=""
  open_blockers="$(get_open_blockers "${issue_num}" "false")"
  if [[ -n "${open_blockers}" ]]; then
    die "Cannot ${action_desc} for #${issue_num}: open blocked-by dependencies remain: ${open_blockers}."
  fi
}

# Idempotently links #<blocked_num> blocked-by #<blocker_num> via REST
# POST /repos/{owner}/{repo}/issues/{blocked_num}/dependencies/blocked_by using
# integer database ID (-F issue_id=...), pre-checking GET .../dependencies/blocked_by
# for idempotency, treating duplicate HTTP 422 safely only after verifying presence,
# and failing loudly if the 50-blocker platform limit is hit.
add_blocked_by_dependency() {
  local blocked_num="$1"
  local blocker_num="$2"
  local blocker_db_id="${3:-}"
  validate_pos_int "${blocked_num}" "blocked issue number"
  validate_pos_int "${blocker_num}" "blocker issue number"
  if [[ "${blocked_num}" == "${blocker_num}" ]]; then
    die "Cannot link issue #${blocked_num} blocked-by itself."
  fi
  resolve_repo

  local existing_rows="" total_count=0 already_present="false"
  local row_num="" row_id="" row_state="" row_repo=""
  existing_rows="$(list_blocked_by_entries "${blocked_num}")"
  if [[ -n "${existing_rows}" ]]; then
    while IFS=$'\t' read -r row_num row_id row_state row_repo; do
      [[ -n "${row_num}" && "${row_num}" != "-" ]] || continue
      : "${row_id}" "${row_state}"
      total_count=$(( total_count + 1 ))
      if [[ "${row_num}" == "${blocker_num}" ]] && is_same_repo_url "${row_repo}"; then
        already_present="true"
      fi
    done <<< "${existing_rows}"
  fi

  if [[ "${already_present}" == "true" ]]; then
    info "Verified #${blocked_num} is already blocked-by #${blocker_num}."
    return 0
  fi

  if (( total_count >= 50 )); then
    die "Cannot link #${blocked_num} blocked-by #${blocker_num}: issue #${blocked_num} already has ${total_count} blocked-by dependencies (GitHub platform limit is 50 blocked_by links per issue). Split the epic into smaller super-issues (<=50 sub-issues each)."
  fi

  if [[ -z "${blocker_db_id}" || "${blocker_db_id}" == "0" || "${blocker_db_id}" == "-" ]]; then
    blocker_db_id="$(get_issue_db_id "${blocker_num}")"
  fi
  validate_pos_int "${blocker_db_id}" "blocker database issue ID"

  local post_out="" post_rc=0
  post_out="$(gh api -X POST "repos/${REPO_NWO}/issues/${blocked_num}/dependencies/blocked_by" \
    -F issue_id="${blocker_db_id}" 2>&1)" || post_rc=$?

  if (( post_rc != 0 )); then
    if grep -qiE '422|unprocessable|already|duplicate' <<< "${post_out}"; then
      if is_blocked_by_present "${blocked_num}" "${blocker_num}"; then
        info "Confirmed #${blocked_num} is blocked-by #${blocker_num} (idempotent HTTP 422 duplicate)."
        return 0
      fi
    fi
    if is_blocked_by_cap_error "${blocked_num}" "${post_out}"; then
      die "Failed to link #${blocked_num} blocked-by #${blocker_num}: GitHub's 50 blocked-by dependencies platform limit was exceeded (${post_out})."
    fi
    die "Failed to link #${blocked_num} blocked-by #${blocker_num} (issue_id=${blocker_db_id}): ${post_out}"
  fi

  if ! is_blocked_by_present "${blocked_num}" "${blocker_num}"; then
    die "Verification failed after linking #${blocked_num} blocked-by #${blocker_num}: #${blocker_num} did not appear in GET repos/${REPO_NWO}/issues/${blocked_num}/dependencies/blocked_by."
  fi
  info "Linked and verified #${blocked_num} blocked-by #${blocker_num}."
}

sync_super_blockers_impl() {
  local super_num="$1"
  validate_pos_int "${super_num}" "super-issue number"
  resolve_repo

  local sub_rows=""
  # shellcheck disable=SC2016
  sub_rows="$(gh api --paginate "repos/${REPO_NWO}/issues/${super_num}/sub_issues?per_page=100" \
    --jq '.[] | "\(if (.number // "") == "" then "-" else (.number | tostring) end)\t\(if (.id // "") == "" then "-" else (.id | tostring) end)\t\(if (.state // "") == "" then "-" else .state end)\t\(if (.repository_url // "") == "" then "-" else .repository_url end)"')"

  local -a sub_nums=()
  local -a sub_ids=()
  local seen_subs="|"
  local row_num="" row_id="" row_state="" row_repo=""
  if [[ -n "${sub_rows}" ]]; then
    while IFS=$'\t' read -r row_num row_id row_state row_repo; do
      [[ -n "${row_num}" && "${row_num}" != "-" ]] || continue
      : "${row_state}"
      if ! is_same_repo_url "${row_repo}"; then
        info "Skipping cross-repo sub-issue #${row_num} (${row_repo}) during sync-super-blockers on #${super_num}."
        continue
      fi
      if [[ "${seen_subs}" == *"|${row_num}|"* ]]; then
        continue
      fi
      seen_subs+="${row_num}|"
      sub_nums+=("${row_num}")
      sub_ids+=("${row_id}")
    done <<< "${sub_rows}"
  fi

  local sub_count="${#sub_nums[@]}"
  if (( sub_count == 0 )); then
    die "Super-issue #${super_num} has 0 same-repo sub-issues; a super-issue must be blocked-by its sub-issue(s)."
  fi
  if (( sub_count > 50 )); then
    die "Super-issue #${super_num} has ${sub_count} same-repo sub-issues, exceeding GitHub's 50 blocked-by dependencies limit per issue. Split the epic into smaller super-issues (<=50 sub-issues each)."
  fi

  local existing_rows="" existing_total=0 existing_same_repo="|"
  existing_rows="$(list_blocked_by_entries "${super_num}")"
  if [[ -n "${existing_rows}" ]]; then
    while IFS=$'\t' read -r row_num row_id row_state row_repo; do
      [[ -n "${row_num}" && "${row_num}" != "-" ]] || continue
      : "${row_id}" "${row_state}"
      existing_total=$(( existing_total + 1 ))
      if is_same_repo_url "${row_repo}"; then
        existing_same_repo+="${row_num}|"
      fi
    done <<< "${existing_rows}"
  fi

  local -a missing_nums=()
  local -a missing_ids=()
  local i=0
  while (( i < sub_count )); do
    if [[ "${existing_same_repo}" != *"|${sub_nums[i]}|"* ]]; then
      missing_nums+=("${sub_nums[i]}")
      missing_ids+=("${sub_ids[i]}")
    fi
    i=$(( i + 1 ))
  done

  local missing_count="${#missing_nums[@]}"
  if (( existing_total + missing_count > 50 )); then
    die "Cannot sync blockers for super-issue #${super_num}: existing blockers (${existing_total}) + missing sub-issues (${missing_count}) = $(( existing_total + missing_count )), exceeding GitHub's 50 blocked-by dependencies platform limit."
  fi

  local m_idx=0 m_num="" m_id="" post_out="" post_rc=0
  while (( m_idx < missing_count )); do
    m_num="${missing_nums[m_idx]}"
    m_id="${missing_ids[m_idx]}"
    if [[ -z "${m_id}" || "${m_id}" == "0" || "${m_id}" == "-" ]]; then
      m_id="$(get_issue_db_id "${m_num}")"
    fi
    validate_pos_int "${m_id}" "sub-issue #${m_num} database ID"

    post_out=""
    post_rc=0
    post_out="$(gh api -X POST "repos/${REPO_NWO}/issues/${super_num}/dependencies/blocked_by" \
      -F issue_id="${m_id}" 2>&1)" || post_rc=$?
    if (( post_rc != 0 )); then
      if grep -qiE '422|unprocessable|already|duplicate' <<< "${post_out}"; then
        if is_blocked_by_present "${super_num}" "${m_num}"; then
          info "Confirmed #${super_num} is blocked-by #${m_num} (idempotent HTTP 422 duplicate)."
        elif is_blocked_by_cap_error "${super_num}" "${post_out}"; then
          die "Failed to link #${super_num} blocked-by #${m_num}: GitHub's 50 blocked-by dependencies platform limit was exceeded (${post_out})."
        else
          die "Failed to link #${super_num} blocked-by #${m_num} (HTTP 422 and not present in blocked_by): ${post_out}"
        fi
      elif is_blocked_by_cap_error "${super_num}" "${post_out}"; then
        die "Failed to link #${super_num} blocked-by #${m_num}: GitHub's 50 blocked-by dependencies platform limit was exceeded (${post_out})."
      else
        die "Failed to link #${super_num} blocked-by #${m_num} (issue_id=${m_id}): ${post_out}"
      fi
    fi
    m_idx=$(( m_idx + 1 ))
  done

  # Final read-back verification across EVERY same-repo sub-issue.
  local verified_rows="" verified_same_repo="|"
  verified_rows="$(list_blocked_by_entries "${super_num}")"
  if [[ -n "${verified_rows}" ]]; then
    while IFS=$'\t' read -r row_num row_id row_state row_repo; do
      [[ -n "${row_num}" && "${row_num}" != "-" ]] || continue
      : "${row_id}" "${row_state}"
      if is_same_repo_url "${row_repo}"; then
        verified_same_repo+="${row_num}|"
      fi
    done <<< "${verified_rows}"
  fi

  local -a still_missing=()
  local snum=""
  for snum in "${sub_nums[@]}"; do
    if [[ "${verified_same_repo}" != *"|${snum}|"* ]]; then
      still_missing+=("#${snum}")
    fi
  done

  if (( ${#still_missing[@]} > 0 )); then
    die "Super-issue #${super_num} blocked-by verification failed; missing sub-issue blocker(s): $(join_by ", " "${still_missing[@]}")."
  fi

  info "Verified super-issue #${super_num} is blocked-by all ${sub_count} same-repo sub-issue(s) (repaired: ${missing_count})."
}

apply_link() {
  local issue_num="$1"
  local rel_type="$2"
  local target_num="$3"
  validate_pos_int "${issue_num}" "issue number"
  validate_pos_int "${target_num}" "target issue number"

  if [[ "${issue_num}" == "${target_num}" ]]; then
    die "Cannot link issue #${issue_num} to itself."
  fi

  local rel_lc="" rel_norm=""
  rel_lc="$(lowercase "${rel_type}")"
  rel_norm="${rel_lc//[[:space:]_-]/}"
  if [[ "${rel_norm}" == "securityalert" || "${rel_norm}" == "securityalerts" ]]; then
    die "Linking 'security-alert' relationships is strictly forbidden by @github-epic policy."
  fi
  case "${rel_lc}" in
    blocked-by|blocking|relates-to)
      ;;
    *)
      usage_err "Invalid relationship type '${rel_type}'. Allowed: blocked-by, blocking, relates-to."
      ;;
  esac

  resolve_repo
  case "${rel_lc}" in
    blocked-by)
      check_sibling_priority_inversion "${issue_num}" "${target_num}"
      add_blocked_by_dependency "${issue_num}" "${target_num}"
      info "Linked #${issue_num} blocked-by #${target_num}."
      ;;
    blocking)
      check_sibling_priority_inversion "${target_num}" "${issue_num}"
      add_blocked_by_dependency "${target_num}" "${issue_num}"
      info "Linked #${issue_num} blocking #${target_num} (#${target_num} blocked-by #${issue_num})."
      ;;
    relates-to)
      local issue_id="" related_id=""
      issue_id="$(get_issue_node_id "${issue_num}")"
      related_id="$(get_issue_node_id "${target_num}")"
      # shellcheck disable=SC2016
      gh api graphql -f issueId="${issue_id}" -f relatedId="${related_id}" -f query='
mutation($issueId: ID!, $relatedId: ID!) {
  addRelatesTo(input: { issueId: $issueId, relatedIssueId: $relatedId }) {
    issue { id number }
    relatedIssue { id number }
  }
}' >/dev/null
      info "Linked #${issue_num} relates-to #${target_num}."
      ;;
  esac
}

apply_csv_links() {
  local issue_num="$1"
  local rel_type="$2"
  local csv="$3"
  [[ -n "${csv}" ]] || return 0
  local -a targets=()
  local target=""
  IFS=',' read -r -a targets <<< "${csv}"
  for target in "${targets[@]}"; do
    apply_link "${issue_num}" "${rel_type}" "${target}"
  done
}

verify_linked_branch_quiet() {
  local issue_num="$1"
  local branch_name="$2"
  resolve_repo
  local linked_names=""
  # shellcheck disable=SC2016
  linked_names="$(gh api graphql -f owner="${REPO_OWNER}" -f name="${REPO_NAME}" -F num="${issue_num}" -f query='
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
          id
          number
          state
          headRefName
        }
      }
    }
  }
}' --jq '([.data.repository.issue.linkedBranches.nodes[]?.ref?.name | select(. != null)] + [.data.repository.issue.closedByPullRequestsReferences.nodes[]?.headRefName | select(. != null)]) | unique | .[]' 2>/dev/null || true)"
  if [[ -z "${linked_names}" ]]; then
    return 1
  fi
  printf '%s\n' "${linked_names}" | grep -Fxq -- "${branch_name}"
}

verify_linked_branch() {
  local issue_num="$1"
  local branch_name="$2"
  if ! verify_linked_branch_quiet "${issue_num}" "${branch_name}"; then
    die "Development branch link check failed: branch '${branch_name}' is NOT linked to issue #${issue_num} in its Development setting (linkedBranches / closedByPullRequestsReferences)."
  fi
  info "Verified Development branch link: issue #${issue_num} <-> branch '${branch_name}'."
}

create_linked_branch_graphql() {
  local issue_num="$1"
  local base_branch="$2"
  local branch_name="$3"
  resolve_repo

  local issue_id="" repo_and_oid="" repo_id="" base_oid="" created_name=""
  issue_id="$(get_issue_node_id "${issue_num}")"

  # Resolve repository node ID and remote base branch tip SHA in one GraphQL call.
  # shellcheck disable=SC2016
  repo_and_oid="$(gh api graphql \
    -f owner="${REPO_OWNER}" \
    -f name="${REPO_NAME}" \
    -f refName="refs/heads/${base_branch}" \
    -f query='
query($owner: String!, $name: String!, $refName: String!) {
  repository(owner: $owner, name: $name) {
    id
    ref(qualifiedName: $refName) {
      target { oid }
    }
  }
}' --jq '"\(.data.repository.id // "")\t\(.data.repository.ref.target.oid // "")"' 2>/dev/null || true)"

  IFS=$'\t' read -r repo_id base_oid <<< "${repo_and_oid}"
  if [[ -z "${repo_id}" || -z "${base_oid}" ]]; then
    return 1
  fi

  # shellcheck disable=SC2016
  created_name="$(gh api graphql \
    -f issueId="${issue_id}" \
    -f oid="${base_oid}" \
    -f name="${branch_name}" \
    -f repoId="${repo_id}" \
    -f query='
mutation($issueId: ID!, $oid: GitObjectID!, $name: String!, $repoId: ID!) {
  createLinkedBranch(input: { issueId: $issueId, oid: $oid, name: $name, repositoryId: $repoId }) {
    linkedBranch {
      id
      ref { name }
    }
  }
}' --jq '.data.createLinkedBranch.linkedBranch.ref.name // ""' 2>/dev/null || true)"

  [[ "${created_name}" == "${branch_name}" ]]
}

checkout_branch_tracking() {
  local branch_name="$1"
  local base_branch="$2"
  local cur_br=""
  cur_br="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  if [[ "${cur_br}" == "${branch_name}" ]]; then
    return 0
  fi

  git fetch origin "+refs/heads/${branch_name}:refs/remotes/origin/${branch_name}" >&2 || true
  if git show-ref --verify --quiet "refs/heads/${branch_name}"; then
    git checkout "${branch_name}" >&2
  elif git show-ref --verify --quiet "refs/remotes/origin/${branch_name}"; then
    git checkout -b "${branch_name}" "origin/${branch_name}" >&2
  else
    git checkout -b "${branch_name}" "${base_branch}" >&2
  fi
}

# Ensures branch_name is created and linked in issue_num's GitHub Development
# setting via `gh issue develop` with GraphQL `createLinkedBranch` fallback,
# and strictly verifies linkage (never silently falling back to an unlinked branch).
ensure_linked_branch() {
  local issue_num="$1"
  local base_branch="$2"
  local branch_name="$3"
  local do_checkout="${4:-false}"
  validate_pos_int "${issue_num}" "issue number"
  [[ -n "${base_branch}" ]] || die "Base branch cannot be empty when linking branch for #${issue_num}."
  [[ -n "${branch_name}" ]] || die "Branch name cannot be empty when linking branch for #${issue_num}."
  resolve_repo

  if verify_linked_branch_quiet "${issue_num}" "${branch_name}"; then
    if [[ "${do_checkout}" == "true" ]]; then
      checkout_branch_tracking "${branch_name}" "${base_branch}"
    fi
    info "Verified Development branch link: issue #${issue_num} <-> branch '${branch_name}'."
    return 0
  fi

  # GitHub's createLinkedBranch / gh issue develop can ONLY create a new remote
  # ref; diagnose pre-existing unlinked remote branches upfront to avoid stray
  # git config gh-merge-base entries and provide actionable remediation.
  if git ls-remote --exit-code --heads origin "${branch_name}" >/dev/null 2>&1; then
    die "Failed to link branch '${branch_name}' to issue #${issue_num} in Development: remote branch 'origin/${branch_name}' already exists unlinked. GitHub's createLinkedBranch API cannot retroactively link an existing remote branch. Delete the unlinked remote branch (if no open PR uses it) and re-run 'start-sub'/'link-branch', OR once a PR exists for this branch link the PR directly via 'link-dev ${issue_num} <pr_num>'."
  fi

  local local_exists="false"
  if git show-ref --verify --quiet "refs/heads/${branch_name}"; then
    local_exists="true"
    git fetch origin "+refs/heads/${base_branch}:refs/remotes/origin/${base_branch}" >/dev/null 2>&1 || true
    if git show-ref --verify --quiet "refs/remotes/origin/${base_branch}"; then
      if ! git merge-base --is-ancestor "refs/remotes/origin/${base_branch}" "refs/heads/${branch_name}" 2>/dev/null; then
        warn "Local branch '${branch_name}' has diverged from 'origin/${base_branch}' (missing upstream commits on '${base_branch}'). Rebase '${branch_name}' onto 'origin/${base_branch}' before pushing so the linked remote branch can fast-forward cleanly."
      fi
    fi
  fi

  local -a dev_args=(
    "${issue_num}"
    --base "${base_branch}"
    --name "${branch_name}"
  )
  if [[ "${do_checkout}" == "true" && "${local_exists}" == "false" ]]; then
    dev_args+=(--checkout)
  fi

  if ! gh issue develop "${dev_args[@]}" >&2; then
    warn "'gh issue develop' failed for #${issue_num} ('${branch_name}'); retrying via GraphQL createLinkedBranch."
  fi

  if ! verify_linked_branch_quiet "${issue_num}" "${branch_name}"; then
    if ! create_linked_branch_graphql "${issue_num}" "${base_branch}" "${branch_name}"; then
      warn "GraphQL createLinkedBranch did not link '${branch_name}' to #${issue_num}."
    fi
  fi

  if ! verify_linked_branch_quiet "${issue_num}" "${branch_name}"; then
    if git ls-remote --exit-code --heads origin "${branch_name}" >/dev/null 2>&1; then
      die "Failed to link branch '${branch_name}' to issue #${issue_num} in Development: remote branch 'origin/${branch_name}' already exists unlinked. GitHub's createLinkedBranch API cannot retroactively link an existing remote branch. Delete the unlinked remote branch (if no open PR uses it) and re-run 'start-sub'/'link-branch', OR once a PR exists for this branch link the PR directly via 'link-dev ${issue_num} <pr_num>'."
    fi
    die "Failed to link branch '${branch_name}' to issue #${issue_num} in Development via both 'gh issue develop' and GraphQL 'createLinkedBranch'."
  fi

  if [[ "${do_checkout}" == "true" ]]; then
    checkout_branch_tracking "${branch_name}" "${base_branch}"
  fi

  info "Verified Development branch link: issue #${issue_num} <-> branch '${branch_name}'."
}

get_linked_pr_numbers() {
  local issue_num="$1"
  resolve_repo
  # shellcheck disable=SC2016
  gh api graphql -f owner="${REPO_OWNER}" -f name="${REPO_NAME}" -F num="${issue_num}" -f query='
query($owner: String!, $name: String!, $num: Int!) {
  repository(owner: $owner, name: $name) {
    issue(number: $num) {
      closedByPullRequestsReferences(first: 100, includeClosedPrs: true) {
        nodes { id number state headRefName }
      }
    }
  }
}' --jq '[.data.repository.issue.closedByPullRequestsReferences.nodes[]?.number] | map(tostring) | join(",")' 2>/dev/null || true
}

verify_dev_links() {
  local issue_num="$1"
  shift
  (( $# >= 1 )) || die "verify_dev_links requires at least one PR number."
  local linked_nums=""
  linked_nums="$(get_linked_pr_numbers "${issue_num}")"
  local -a missing=()
  local -a verified=()
  local pr_num=""
  for pr_num in "$@"; do
    if [[ ",${linked_nums}," == *",${pr_num},"* ]]; then
      verified+=("#${pr_num}")
    else
      missing+=("#${pr_num}")
    fi
  done
  if (( ${#missing[@]} > 0 )); then
    die "Development relationship check failed: PR(s) $(join_by ", " "${missing[@]}") NOT linked to issue #${issue_num} in closedByPullRequestsReferences(first: 100, includeClosedPrs: true)."
  fi
  info "Verified Development relationship: issue #${issue_num} <-> PR(s) $(join_by ", " "${verified[@]}")."
}

verify_dev_link() {
  local issue_num="$1"
  local pr_num="$2"
  verify_dev_links "${issue_num}" "${pr_num}"
}

link_dev_impl() {
  (( $# >= 2 )) || usage_err "link-dev requires <issue_num> <pr_num> [<pr_num> ...]."
  local issue_num="$1"
  shift
  validate_pos_int "${issue_num}" "issue number"

  local -a pr_nums=()
  local seen_prs="|"
  local arg=""
  for arg in "$@"; do
    validate_pos_int "${arg}" "PR number"
    if [[ "${seen_prs}" != *"|${arg}|"* ]]; then
      seen_prs+="${arg}|"
      pr_nums+=("${arg}")
    fi
  done

  if (( ${#pr_nums[@]} == 0 )); then
    usage_err "link-dev requires at least one PR number."
  fi
  if (( ${#pr_nums[@]} > 10 )); then
    die "Cannot link ${#pr_nums[@]} pull requests to issue #${issue_num}: GitHub limits manually linked PRs in Development to 10 per issue."
  fi

  resolve_repo

  local issue_id="" pr_num="" pr_id=""
  issue_id="$(get_issue_node_id "${issue_num}")"

  local -a pr_ids=()
  local -a gql_args=(-f "issueId=${issue_id}")
  for pr_num in "${pr_nums[@]}"; do
    pr_id="$(get_pr_node_id "${pr_num}")"
    pr_ids+=("${pr_id}")
    gql_args+=(-f "pullRequestIds[]=${pr_id}")
  done

  local mutation="" mut_out="" mut_rc=0
  # shellcheck disable=SC2016
  mutation='
mutation($issueId: ID!, $pullRequestIds: [ID!]!) {
  addCloseIssueReferences(input: { issueId: $issueId, pullRequestIds: $pullRequestIds }) {
    issue {
      id number
      closedByPullRequestsReferences(first: 100, includeClosedPrs: true) {
        nodes { id number state headRefName }
      }
    }
  }
}'

  mut_out="$(gh api graphql "${gql_args[@]}" -f query="${mutation}" 2>&1)" || mut_rc=$?
  if (( mut_rc != 0 )); then
    warn "GraphQL addCloseIssueReferences failed for issue #${issue_num}: ${mut_out}"
    if (( ${#pr_nums[@]} > 1 )); then
      # Batch mutation can fail if a subset of PRs were already linked; retry any unlinked PRs individually.
      local cur_linked="" idx=0 item_out="" item_rc=0
      cur_linked="$(get_linked_pr_numbers "${issue_num}")"
      while (( idx < ${#pr_nums[@]} )); do
        pr_num="${pr_nums[idx]}"
        if [[ ",${cur_linked}," != *",${pr_num},"* ]]; then
          item_out=""
          item_rc=0
          item_out="$(gh api graphql -f "issueId=${issue_id}" -f "pullRequestIds[]=${pr_ids[idx]}" \
            -f query="${mutation}" 2>&1)" || item_rc=$?
          if (( item_rc != 0 )); then
            warn "GraphQL addCloseIssueReferences failed for issue #${issue_num} <-> PR #${pr_num}: ${item_out}"
          fi
        fi
        idx=$(( idx + 1 ))
      done
    fi
  fi

  # Authoritative post-write verification against closedByPullRequestsReferences(first: 100, includeClosedPrs: true).
  verify_dev_links "${issue_num}" "${pr_nums[@]}"
}

watch_pr_checks() {
  local pr_num="$1"
  local attempt=1
  local max_attempts=5
  local out=""
  local rc=0

  while (( attempt <= max_attempts )); do
    out=""
    rc=0
    out="$(gh pr checks "${pr_num}" --watch 2>&1)" || rc=$?
    if [[ -n "${out}" ]]; then
      printf '%s\n' "${out}" >&2
    fi
    if (( rc == 0 )); then
      return 0
    fi
    if grep -qi "no checks reported" <<< "${out}"; then
      if (( attempt < max_attempts )); then
        warn "PR #${pr_num} checks not yet registered (attempt ${attempt}/${max_attempts}); retrying..."
        maybe_sleep 3
        attempt=$(( attempt + 1 ))
        continue
      fi
    fi
    die "PR #${pr_num} checks failed (exit ${rc})."
  done
  die "PR #${pr_num} checks did not report within ${max_attempts} attempts."
}

ensure_pr_body_refs() {
  local body="$1"
  local super_num="$2"
  local link_keyword="$3" # "Implements" or "Closes"
  local target_num="$4"

  local prefix=""
  if ! grep -qiE "^Super-Issue:[[:space:]]*#${super_num}[[:space:]]*$" <<< "${body}"; then
    prefix+="Super-Issue: #${super_num}"$'\n'
  fi
  if ! grep -qiE "^${link_keyword}:?[[:space:]]*#${target_num}[[:space:]]*$" <<< "${body}"; then
    prefix+="${link_keyword} #${target_num}"$'\n'
  fi

  if [[ -n "${prefix}" ]]; then
    if [[ -n "${body}" ]]; then
      printf '%s\n%s' "${prefix}" "${body}"
    else
      printf '%s' "${prefix%$'\n'}"
    fi
  else
    printf '%s' "${body}"
  fi
}

# ------------------------------------------------------------------------------
# Opt-in AI compute cost telemetry (strictly separate from native Effort field)
# ------------------------------------------------------------------------------

render_compute_cost_comment_plain() {
  local source_label="$1"
  local raw_text="$2"
  local now_utc=""
  now_utc="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  local fence='```'
  while [[ "${raw_text}" == *"${fence}"* ]]; do
    fence+='`'
  done

  printf '<!-- github-epic:compute-cost -->\n'
  printf '### AI Compute Cost Telemetry\n\n'
  printf '| Metric | Value |\n'
  printf '| --- | --- |\n'
  # shellcheck disable=SC2016
  printf '| Source | `%s` |\n' "${source_label}"
  # shellcheck disable=SC2016
  printf '| Updated (UTC) | `%s` |\n' "${now_utc}"
  printf '| Scope Note | Separate from GitHub'\''s engineering Effort field |\n'
  if [[ -n "${raw_text}" ]]; then
    printf '\n%stext\n%s\n%s\n' "${fence}" "${raw_text}" "${fence}"
  fi
}

render_compute_cost_comment() {
  local source_hint="$1"
  local force_text="$2"
  local raw_payload="$3"

  if ! command -v python3 >/dev/null 2>&1; then
    warn "python3 not found on PATH; posting raw compute cost telemetry without JSON normalization."
    render_compute_cost_comment_plain "${source_hint}" "${raw_payload}"
    return 0
  fi

  local py_script=""
  read -r -d '' py_script <<'PYEOF' || true
import datetime, json, os, sys

raw = sys.stdin.read().strip()
source_hint = os.environ.get("EPIC_COST_SOURCE_HINT", "auto") or "auto"
force_text = os.environ.get("EPIC_COST_FORCE_TEXT", "0") == "1"
now_utc = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

def md_cell(val):
    s = str(val).replace("|", "\\|").replace("\r", " ").replace("\n", " ").strip()
    return s

def fmt_int(val):
    if val is None:
        return None
    try:
        return f"{int(round(float(val))):,}"
    except (TypeError, ValueError):
        return None

def fmt_usd(val):
    if val is None:
        return None
    try:
        return f"${float(val):.4f}"
    except (TypeError, ValueError):
        return None

def fmt_dur(ms):
    if ms is None:
        return None
    try:
        ms_f = float(ms)
    except (TypeError, ValueError):
        return None
    if ms_f < 1000:
        return f"{int(round(ms_f))}ms"
    secs = ms_f / 1000.0
    if secs < 60:
        return f"{secs:.1f}s"
    mins = int(secs // 60)
    rem = secs - mins * 60
    return f"{mins}m {rem:.1f}s"

def safe_num(val):
    if val is None or isinstance(val, bool):
        return None
    try:
        return float(val)
    except (TypeError, ValueError):
        return None

def render_plain(src, text):
    fence = "```"
    while fence in text:
        fence += "`"
    lines = [
        "<!-- github-epic:compute-cost -->",
        "### AI Compute Cost Telemetry",
        "",
        "| Metric | Value |",
        "| --- | --- |",
        f"| Source | `{md_cell(src)}` |",
        f"| Updated (UTC) | `{now_utc}` |",
        "| Scope Note | Separate from GitHub's engineering Effort field |",
    ]
    if text:
        lines.extend(["", f"{fence}text", text, fence])
    return "\n".join(lines)

def parse_json_payload(text):
    try:
        return json.loads(text)
    except Exception:
        pass
    objs = []
    for line in text.splitlines():
        s = line.strip()
        if not s:
            continue
        try:
            obj = json.loads(s)
        except Exception:
            return None
        if isinstance(obj, dict):
            objs.append(obj)
        else:
            return None
    if objs and all("resourceMetrics" in o for o in objs):
        merged = []
        for o in objs:
            rm = o.get("resourceMetrics")
            if isinstance(rm, list):
                merged.extend(rm)
        return {"resourceMetrics": merged}
    return None

def attr_map(attrs):
    out = {}
    if not isinstance(attrs, list):
        return out
    for a in attrs:
        if not isinstance(a, dict):
            continue
        k = a.get("key")
        v = a.get("value")
        if not k or not isinstance(v, dict):
            continue
        for vk in ("stringValue", "intValue", "doubleValue", "boolValue"):
            if vk in v and v[vk] is not None:
                out[k] = v[vk]
                break
    return out

def normalize_otlp(data):
    cost_usd = 0.0
    has_cost = False
    in_tok = 0
    out_tok = 0
    cache_read = 0
    cache_create = 0
    other_tok = 0
    has_tok = False
    dur_ms = 0.0
    has_dur = False
    models = []
    session_id = None

    for rm in data.get("resourceMetrics", []) or []:
        if not isinstance(rm, dict):
            continue
        res_attrs = attr_map((rm.get("resource") or {}).get("attributes"))
        for mk in ("gen_ai.request.model", "gen_ai.response.model", "model", "model_name"):
            mv = res_attrs.get(mk)
            if mv and str(mv) not in models:
                models.append(str(mv))
        if not session_id:
            for sk in ("session.id", "session_id", "claude_code.session.id", "gemini_cli.session.id"):
                if res_attrs.get(sk):
                    session_id = str(res_attrs[sk])
                    break
        for sm in rm.get("scopeMetrics", []) or []:
            if not isinstance(sm, dict):
                continue
            for m in sm.get("metrics", []) or []:
                if not isinstance(m, dict):
                    continue
                mname = str(m.get("name") or "")
                mname_l = mname.lower()
                unit = str(m.get("unit") or "").lower()
                dps = []
                for container_key in ("sum", "gauge", "histogram"):
                    cont = m.get(container_key)
                    if isinstance(cont, dict) and isinstance(cont.get("dataPoints"), list):
                        dps.extend(cont["dataPoints"])
                for dp in dps:
                    if not isinstance(dp, dict):
                        continue
                    val = safe_num(dp.get("asDouble"))
                    if val is None:
                        val = safe_num(dp.get("asInt"))
                    if val is None:
                        val = safe_num(dp.get("sum"))
                    if val is None:
                        continue
                    attrs = attr_map(dp.get("attributes"))
                    for mk in ("gen_ai.request.model", "gen_ai.response.model", "model", "model_name"):
                        mv = attrs.get(mk)
                        if mv and str(mv) not in models:
                            models.append(str(mv))
                    if not session_id:
                        for sk in ("session.id", "session_id", "claude_code.session.id", "gemini_cli.session.id"):
                            if attrs.get(sk):
                                session_id = str(attrs[sk])
                                break
                    if mname_l.endswith(".cost.usage") or mname_l.endswith(".cost") or mname_l == "gen_ai.client.cost":
                        cost_usd += val
                        has_cost = True
                    elif mname_l.endswith(".token.usage") or mname_l.endswith(".tokens") or mname_l == "gen_ai.client.token.usage":
                        has_tok = True
                        ttype = str(attrs.get("type") or attrs.get("token_type") or attrs.get("gen_ai.token.type") or "").lower()
                        ival = int(round(val))
                        if ttype in ("input", "prompt"):
                            in_tok += ival
                        elif ttype in ("output", "completion", "candidates"):
                            out_tok += ival
                        elif ttype in ("cacheread", "cache_read", "cached", "cache_read_input"):
                            cache_read += ival
                        elif ttype in ("cachecreation", "cache_creation", "cache_creation_input"):
                            cache_create += ival
                        else:
                            other_tok += ival
                    elif mname_l.endswith(".duration") or mname_l.endswith(".active_time.total"):
                        has_dur = True
                        if unit == "ms":
                            dur_ms += val
                        else:
                            dur_ms += val * 1000.0

    total_tok = (in_tok + out_tok + cache_read + cache_create + other_tok) if has_tok else None
    return {
        "source": "otel",
        "cost_usd": cost_usd if has_cost else None,
        "input_tokens": in_tok if has_tok else None,
        "output_tokens": out_tok if has_tok else None,
        "cache_read_tokens": cache_read if (has_tok and cache_read > 0) else None,
        "cache_creation_tokens": cache_create if (has_tok and cache_create > 0) else None,
        "total_tokens": total_tok,
        "models": models,
        "session_id": session_id,
        "duration_ms": dur_ms if has_dur else None,
        "notes": None,
    }

def collect_models_from_entries(entries):
    models = []
    if not isinstance(entries, list):
        return models
    for e in entries:
        if not isinstance(e, dict):
            continue
        for m in e.get("modelsUsed") or e.get("models") or []:
            if m and str(m) not in models:
                models.append(str(m))
        for mb in e.get("modelBreakdowns") or []:
            if isinstance(mb, dict) and mb.get("modelName"):
                mn = str(mb["modelName"])
                if mn not in models:
                    models.append(mn)
    return models

def normalize_dict(data):
    # 1. OpenTelemetry OTLP ExportMetricsServiceRequest
    if "resourceMetrics" in data and isinstance(data["resourceMetrics"], list):
        return normalize_otlp(data)

    # 2. ccusage daily / session list with totals
    if isinstance(data.get("totals"), dict) and any(
        k in data for k in ("daily", "session", "sessions", "monthly", "weekly", "projects")
    ):
        t = data["totals"]
        entries = []
        for k in ("daily", "session", "sessions", "monthly", "weekly", "projects"):
            if isinstance(data.get(k), list):
                entries.extend(data[k])
        models = collect_models_from_entries(entries)
        sid = None
        if len(entries) == 1 and isinstance(entries[0], dict) and entries[0].get("sessionId"):
            sid = str(entries[0]["sessionId"])
        return {
            "source": "ccusage",
            "cost_usd": safe_num(t.get("totalCost")),
            "input_tokens": safe_num(t.get("inputTokens")),
            "output_tokens": safe_num(t.get("outputTokens")),
            "cache_read_tokens": safe_num(t.get("cacheReadTokens")),
            "cache_creation_tokens": safe_num(t.get("cacheCreationTokens")),
            "total_tokens": safe_num(t.get("totalTokens")),
            "models": models,
            "session_id": sid,
            "duration_ms": None,
            "notes": None,
        }

    # 3. ccusage single session
    if "sessionId" in data and any(
        k in data for k in ("totalCost", "totalTokens", "inputTokens", "modelBreakdowns")
    ):
        models = collect_models_from_entries([data])
        return {
            "source": "ccusage",
            "cost_usd": safe_num(data.get("totalCost")),
            "input_tokens": safe_num(data.get("inputTokens")),
            "output_tokens": safe_num(data.get("outputTokens")),
            "cache_read_tokens": safe_num(data.get("cacheReadTokens")),
            "cache_creation_tokens": safe_num(data.get("cacheCreationTokens")),
            "total_tokens": safe_num(data.get("totalTokens")),
            "models": models,
            "session_id": str(data.get("sessionId")) if data.get("sessionId") else None,
            "duration_ms": None,
            "notes": None,
        }

    # 4. ccusage blocks
    if isinstance(data.get("blocks"), list):
        blocks = [b for b in data["blocks"] if isinstance(b, dict) and not b.get("isGap")]
        active = [b for b in blocks if b.get("isActive")]
        selected = active or blocks
        cost = 0.0
        has_cost = False
        in_t = out_t = cr_t = cc_t = tot_t = 0
        has_t = False
        models = collect_models_from_entries(selected)
        for b in selected:
            c = safe_num(b.get("costUSD") if b.get("costUSD") is not None else b.get("totalCost"))
            if c is not None:
                cost += c
                has_cost = True
            tc = b.get("tokenCounts") if isinstance(b.get("tokenCounts"), dict) else b
            ci = safe_num(tc.get("inputTokens"))
            co = safe_num(tc.get("outputTokens"))
            ccr = safe_num(tc.get("cacheReadInputTokens") if tc.get("cacheReadInputTokens") is not None else tc.get("cacheReadTokens"))
            ccc = safe_num(tc.get("cacheCreationInputTokens") if tc.get("cacheCreationInputTokens") is not None else tc.get("cacheCreationTokens"))
            ct = safe_num(b.get("totalTokens"))
            if any(x is not None for x in (ci, co, ccr, ccc, ct)):
                has_t = True
                in_t += int(round(ci or 0))
                out_t += int(round(co or 0))
                cr_t += int(round(ccr or 0))
                cc_t += int(round(ccc or 0))
                tot_t += int(round(ct)) if ct is not None else int(round((ci or 0) + (co or 0) + (ccr or 0) + (ccc or 0)))
        return {
            "source": "ccusage",
            "cost_usd": cost if has_cost else None,
            "input_tokens": in_t if has_t else None,
            "output_tokens": out_t if has_t else None,
            "cache_read_tokens": cr_t if (has_t and cr_t > 0) else None,
            "cache_creation_tokens": cc_t if (has_t and cc_t > 0) else None,
            "total_tokens": tot_t if has_t else None,
            "models": models,
            "session_id": None,
            "duration_ms": None,
            "notes": None,
        }

    # 5. Claude Code statusLine / hook JSON
    if isinstance(data.get("cost"), dict) or isinstance(data.get("context_window"), dict):
        cost_d = data.get("cost") if isinstance(data.get("cost"), dict) else {}
        cw = data.get("context_window") if isinstance(data.get("context_window"), dict) else {}
        cur = cw.get("current_usage") if isinstance(cw.get("current_usage"), dict) else {}
        models = []
        mobj = data.get("model")
        if isinstance(mobj, dict):
            mn = mobj.get("id") or mobj.get("display_name")
            if mn:
                models.append(str(mn))
        elif isinstance(mobj, str) and mobj:
            models.append(mobj)
        return {
            "source": "claude-hook" if source_hint in ("auto", "json", "file") else source_hint,
            "cost_usd": safe_num(cost_d.get("total_cost_usd")),
            "input_tokens": safe_num(cw.get("total_input_tokens")),
            "output_tokens": safe_num(cw.get("total_output_tokens")),
            "cache_read_tokens": safe_num(cur.get("cache_read_input_tokens")),
            "cache_creation_tokens": safe_num(cur.get("cache_creation_input_tokens")),
            "total_tokens": None,
            "models": models,
            "session_id": str(data["session_id"]) if data.get("session_id") else None,
            "duration_ms": safe_num(cost_d.get("total_duration_ms")),
            "notes": None,
        }

    # 6. Claude CLI JSON (`claude -p --output-format json`)
    if "total_cost_usd" in data or isinstance(data.get("usage"), dict):
        u = data.get("usage") if isinstance(data.get("usage"), dict) else {}
        models = []
        if isinstance(data.get("modelUsage"), dict):
            models = [str(k) for k in data["modelUsage"].keys()]
        return {
            "source": "claude-cli" if source_hint in ("auto", "json", "file") else source_hint,
            "cost_usd": safe_num(data.get("total_cost_usd")),
            "input_tokens": safe_num(u.get("input_tokens")),
            "output_tokens": safe_num(u.get("output_tokens")),
            "cache_read_tokens": safe_num(u.get("cache_read_input_tokens")),
            "cache_creation_tokens": safe_num(u.get("cache_creation_input_tokens")),
            "total_tokens": None,
            "models": models,
            "session_id": str(data["session_id"]) if data.get("session_id") else None,
            "duration_ms": safe_num(data.get("duration_ms")),
            "notes": None,
        }

    # 7. Portable normalized JSON contract
    norm_keys = {
        "source", "cost_usd", "input_tokens", "output_tokens",
        "cache_read_tokens", "cache_creation_tokens", "total_tokens",
        "models", "session_id", "duration_ms", "notes",
    }
    if any(k in data for k in norm_keys):
        models = data.get("models")
        if isinstance(models, str):
            models = [models] if models else []
        elif isinstance(models, list):
            models = [str(m) for m in models if m]
        else:
            models = []
        src = data.get("source") or (source_hint if source_hint not in ("auto", "file") else "json")
        return {
            "source": str(src),
            "cost_usd": safe_num(data.get("cost_usd")),
            "input_tokens": safe_num(data.get("input_tokens")),
            "output_tokens": safe_num(data.get("output_tokens")),
            "cache_read_tokens": safe_num(data.get("cache_read_tokens")),
            "cache_creation_tokens": safe_num(data.get("cache_creation_tokens")),
            "total_tokens": safe_num(data.get("total_tokens")),
            "models": models,
            "session_id": str(data["session_id"]) if data.get("session_id") else None,
            "duration_ms": safe_num(data.get("duration_ms")),
            "notes": str(data["notes"]) if data.get("notes") else None,
        }

    return None

if force_text:
    print(render_plain("text", raw))
    sys.exit(0)

parsed = parse_json_payload(raw)
if not isinstance(parsed, dict):
    src = "text" if source_hint in ("auto", "file") else source_hint
    print(render_plain(src, raw))
    sys.exit(0)

rec = normalize_dict(parsed)
if rec is None:
    src = source_hint if source_hint != "auto" else "json"
    print(render_plain(src, raw))
    sys.exit(0)

if rec["total_tokens"] is None:
    parts = [rec["input_tokens"], rec["output_tokens"], rec["cache_read_tokens"], rec["cache_creation_tokens"]]
    if any(p is not None for p in parts):
        rec["total_tokens"] = sum(p or 0 for p in parts)

rows = [("Source", f"`{md_cell(rec['source'])}`")]
usd = fmt_usd(rec["cost_usd"])
if usd is not None:
    rows.append(("Cost (USD)", f"`{usd}`"))
for label, key in (
    ("Input tokens", "input_tokens"),
    ("Output tokens", "output_tokens"),
    ("Cache read tokens", "cache_read_tokens"),
    ("Cache creation tokens", "cache_creation_tokens"),
    ("Total tokens", "total_tokens"),
):
    fv = fmt_int(rec[key])
    if fv is not None:
        rows.append((label, f"`{fv}`"))
if rec["models"]:
    rows.append(("Models", ", ".join(f"`{md_cell(m)}`" for m in rec["models"])))
if rec["session_id"]:
    rows.append(("Session", f"`{md_cell(rec['session_id'])}`"))
dur = fmt_dur(rec["duration_ms"])
if dur is not None:
    rows.append(("Duration", f"`{dur}`"))
if rec["notes"]:
    rows.append(("Notes", md_cell(rec["notes"])))
rows.append(("Updated (UTC)", f"`{now_utc}`"))
rows.append(("Scope Note", "Separate from GitHub's engineering Effort field"))

lines = [
    "<!-- github-epic:compute-cost -->",
    "### AI Compute Cost Telemetry",
    "",
    "| Metric | Value |",
    "| --- | --- |",
]
for k, v in rows:
    lines.append(f"| {k} | {v} |")
print("\n".join(lines))
PYEOF

  local rendered="" rc=0
  rendered="$(
    EPIC_COST_SOURCE_HINT="${source_hint}" \
    EPIC_COST_FORCE_TEXT="${force_text}" \
    python3 -B -E -c "${py_script}" <<< "${raw_payload}" 2>/dev/null
  )" || rc=$?

  if (( rc != 0 )) || [[ -z "${rendered}" ]]; then
    warn "Compute cost JSON normalization failed; falling back to plain-text comment."
    render_compute_cost_comment_plain "${source_hint}" "${raw_payload}"
    return 0
  fi

  printf '%s\n' "${rendered}"
}

post_or_update_cost_comment() {
  local issue_num="$1"
  local comment_body="$2"
  resolve_repo

  local existing_ids="" cid=""
  # shellcheck disable=SC2016
  existing_ids="$(gh api --paginate "repos/${REPO_NWO}/issues/${issue_num}/comments?per_page=100" \
    --jq '.[] | select((.body // "") | contains("<!-- github-epic:compute-cost -->")) | .id' 2>/dev/null || true)"
  if [[ -n "${existing_ids}" ]]; then
    cid="$(tail -n 1 <<< "${existing_ids}")"
  fi

  if [[ "${cid}" =~ ^[1-9][0-9]*$ ]]; then
    gh api -X PATCH "repos/${REPO_NWO}/issues/comments/${cid}" \
      -f body="${comment_body}" >/dev/null
    info "Updated compute cost comment (id=${cid}) on issue #${issue_num}."
  else
    printf '%s\n' "${comment_body}" | gh issue comment "${issue_num}" --body-file - >&2
    info "Posted compute cost comment on issue #${issue_num}."
  fi
}

record_compute_cost_impl() {
  local issue_num="$1"
  local super_num="${2:-}"
  local pr_num="${3:-}"
  local source_mode="${4:-}"
  local cost_json_path="${5:-}"
  local cost_text="${6:-}"
  local preloaded_json="${7:-}"

  validate_pos_int "${issue_num}" "issue number"
  resolve_repo

  if [[ -z "${source_mode}" ]]; then
    local env_mode=""
    if env_mode="$(resolve_compute_cost_env_mode)"; then
      source_mode="${env_mode}"
    else
      source_mode="auto"
    fi
  fi
  validate_cost_source_arg "${source_mode}"

  local raw_payload=""
  local source_hint="${source_mode}"
  local force_text="0"
  local explicit_input="false"

  # 1. Explicit CLI --cost-json or --cost-text
  if [[ -n "${cost_json_path}" ]]; then
    explicit_input="true"
    if [[ "${cost_json_path}" == "-" ]]; then
      if [[ -n "${preloaded_json}" ]]; then
        raw_payload="${preloaded_json}"
      else
        raw_payload="$(cat)"
      fi
    else
      if [[ ! -r "${cost_json_path}" ]]; then
        die "Compute cost JSON file not found or unreadable: '${cost_json_path}'."
      fi
      raw_payload="$(cat "${cost_json_path}")"
    fi
    if [[ "${source_hint}" == "auto" ]]; then
      source_hint="json"
    fi
  elif [[ -n "${cost_text}" ]]; then
    explicit_input="true"
    raw_payload="${cost_text}"
    source_hint="text"
    force_text="1"
  fi

  # 2. EPIC_COMPUTE_COST_CMD (with EPIC_ISSUE_NUM, EPIC_SUPER_NUM, EPIC_PR_NUM, EPIC_REPO exported)
  if [[ "${explicit_input}" == "false" && -z "${raw_payload}" ]] && [[ "${source_mode}" == "auto" || "${source_mode}" == "cmd" ]]; then
    if [[ -n "${EPIC_COMPUTE_COST_CMD:-}" ]]; then
      local cmd_out="" cmd_rc=0
      cmd_out="$(
        EPIC_ISSUE_NUM="${issue_num}" \
        EPIC_SUPER_NUM="${super_num}" \
        EPIC_PR_NUM="${pr_num}" \
        EPIC_REPO="${REPO_NWO}" \
        bash -c "${EPIC_COMPUTE_COST_CMD}"
      )" || cmd_rc=$?
      if (( cmd_rc == 0 )) && [[ -n "${cmd_out}" ]]; then
        raw_payload="${cmd_out}"
        source_hint="cmd"
      else
        warn "EPIC_COMPUTE_COST_CMD failed (exit ${cmd_rc}) or returned empty output."
      fi
    fi
  fi

  # 3. EPIC_COMPUTE_COST_FILE (ccusage JSON, OTLP metrics JSON, Claude/normalized JSON, or /stats text)
  if [[ "${explicit_input}" == "false" && -z "${raw_payload}" ]] && [[ "${source_mode}" != "cmd" ]]; then
    if [[ -n "${EPIC_COMPUTE_COST_FILE:-}" ]]; then
      if [[ -r "${EPIC_COMPUTE_COST_FILE}" ]]; then
        raw_payload="$(cat "${EPIC_COMPUTE_COST_FILE}")"
        if [[ -n "${raw_payload}" ]]; then
          if [[ "${source_mode}" == "text" ]]; then
            source_hint="text"
            force_text="1"
          elif [[ "${source_mode}" == "auto" ]]; then
            source_hint="file"
          else
            source_hint="${source_mode}"
          fi
        else
          warn "EPIC_COMPUTE_COST_FILE '${EPIC_COMPUTE_COST_FILE}' is empty."
        fi
      else
        warn "EPIC_COMPUTE_COST_FILE '${EPIC_COMPUTE_COST_FILE}' not found or unreadable."
      fi
    fi
  fi

  # 4. ccusage on PATH
  if [[ "${explicit_input}" == "false" && -z "${raw_payload}" ]] && [[ "${source_mode}" == "auto" || "${source_mode}" == "ccusage" ]]; then
    if command -v ccusage >/dev/null 2>&1; then
      local cc_out="" cc_rc=0
      if [[ -n "${EPIC_COMPUTE_COST_SESSION:-}" ]]; then
        cc_out="$(ccusage session --id "${EPIC_COMPUTE_COST_SESSION}" --json --offline 2>/dev/null)" || cc_rc=$?
      else
        cc_out="$(ccusage daily --json --offline 2>/dev/null)" || cc_rc=$?
      fi
      if (( cc_rc == 0 )) && [[ -n "${cc_out}" ]]; then
        raw_payload="${cc_out}"
        source_hint="ccusage"
      else
        warn "'ccusage' invocation failed (exit ${cc_rc}) or returned empty output."
      fi
    fi
  fi

  # 5. Graceful skip if nothing found (never fail a merge/close because telemetry wasn't available).
  if [[ -z "${raw_payload}" ]]; then
    warn "No compute cost telemetry available (mode=${source_mode}). Provide --cost-json <path|->, --cost-text <str>, EPIC_COMPUTE_COST_CMD, EPIC_COMPUTE_COST_FILE, or install 'ccusage' on PATH. Skipping compute cost comment."
    return 0
  fi

  local comment_body=""
  comment_body="$(render_compute_cost_comment "${source_hint}" "${force_text}" "${raw_payload}")"
  post_or_update_cost_comment "${issue_num}" "${comment_body}"
}

# ------------------------------------------------------------------------------
# Subcommand handlers
# ------------------------------------------------------------------------------

cmd_preflight() {
  local ensure_fields="false"
  while (( $# > 0 )); do
    case "$1" in
      --ensure-fields)
        ensure_fields="true"
        shift
        ;;
      *)
        usage_err "Unknown argument for preflight: $1"
        ;;
    esac
  done

  if is_truthy_flag "${EPIC_AUTO_ENABLE_FIELDS:-}"; then
    ensure_fields="true"
  fi

  ensure_clean_and_authed
  resolve_repo
  if try_resolve_login; then
    info "Authenticated GitHub user: @${GH_LOGIN} (repo: ${REPO_NWO})"
  else
    warn "Authenticated GitHub user unavailable via 'gh api user' (non-user token such as GITHUB_TOKEN?); relying on CODEOWNERS default assignee resolution (repo: ${REPO_NWO})."
  fi

  local def_br=""
  def_br="$(default_branch)"
  git checkout "${def_br}" >&2
  git pull --ff-only origin "${def_br}" >&2
  resolve_default_assignee
  info "Default assignee: @${DEFAULT_ASSIGNEE} (${DEFAULT_ASSIGNEE_SOURCE})"
  bootstrap_labels
  if [[ "${ensure_fields}" == "true" ]]; then
    ensure_native_issue_fields "best-effort"
  fi
  log_repo_capabilities
  printf "OK: Preflight passed on default branch '%s' and canonical labels verified.\n" "${def_br}"
}

cmd_bootstrap_fields() {
  local mode="strict"
  while (( $# > 0 )); do
    case "$1" in
      --best-effort)
        mode="best-effort"
        shift
        ;;
      *)
        usage_err "Unknown argument for bootstrap-fields: $1"
        ;;
    esac
  done

  gh auth status >/dev/null
  resolve_repo
  if ensure_native_issue_fields "${mode}"; then
    printf "OK: Native Issue Fields bootstrap complete for %s.\n" "${REPO_NWO}"
  else
    exit 1
  fi
}

cmd_create_super() {
  (( $# >= 2 )) || usage_err "create-super requires <title> and <slug>."
  local title="$1"
  local slug="$2"
  shift 2

  local default_body="Super-issue tracking branch-isolated priority-FIFO implementation."
  local user_body=""
  local body="${default_body}"
  if (( $# > 0 )) && [[ "$1" != --* ]]; then
    if [[ -n "$1" ]]; then
      user_body="$1"
      body="$1"
    fi
    shift
  fi

  local issue_type="auto"
  local require_issue_type="true"
  local priority_field="High"
  local status="Todo"
  local blocked_by_csv=""
  local blocking_csv=""
  local relates_to_csv=""

  while (( $# > 0 )); do
    case "$1" in
      --type)
        (( $# >= 2 )) || usage_err "--type requires a value."
        issue_type="$2"
        shift 2
        ;;
      --no-require-issue-type)
        require_issue_type="false"
        shift
        ;;
      --priority-field)
        (( $# >= 2 )) || usage_err "--priority-field requires a value."
        priority_field="$2"
        shift 2
        ;;
      --status)
        (( $# >= 2 )) || usage_err "--status requires a value."
        status="$2"
        shift 2
        ;;
      --blocked-by)
        (( $# >= 2 )) || usage_err "--blocked-by requires a CSV of issue numbers."
        blocked_by_csv="$2"
        shift 2
        ;;
      --blocking)
        (( $# >= 2 )) || usage_err "--blocking requires a CSV of issue numbers."
        blocking_csv="$2"
        shift 2
        ;;
      --relates-to)
        (( $# >= 2 )) || usage_err "--relates-to requires a CSV of issue numbers."
        relates_to_csv="$2"
        shift 2
        ;;
      *)
        usage_err "Unknown argument for create-super: $1"
        ;;
    esac
  done

  [[ -n "${title}" ]] || die "Super-issue title cannot be empty."
  validate_slug "${slug}"
  validate_issue_type_arg "${issue_type}"
  validate_priority_field_arg "${priority_field}"
  validate_create_status_arg "${status}"
  [[ -z "${blocked_by_csv}" ]] || validate_csv_issue_nums "${blocked_by_csv}" "--blocked-by"
  [[ -z "${blocking_csv}" ]] || validate_csv_issue_nums "${blocking_csv}" "--blocking"
  [[ -z "${relates_to_csv}" ]] || validate_csv_issue_nums "${relates_to_csv}" "--relates-to"

  ensure_clean_and_authed
  resolve_repo
  bootstrap_labels

  local def_br=""
  def_br="$(default_branch)"
  git checkout "${def_br}" >&2
  git pull --ff-only origin "${def_br}" >&2

  resolve_default_assignee
  load_repo_capabilities
  local resolved_type=""
  resolved_type="$(resolve_requested_issue_type "super" "${issue_type}" "${title}" "${user_body}" "${require_issue_type}")"

  local -a create_args=(
    --title "${title}"
    --label "super-issue,epic-esque,wow"
    --assignee "${DEFAULT_ASSIGNEE}"
    --body "${body}"
  )
  if [[ -n "${resolved_type}" ]]; then
    create_args+=(--type "${resolved_type}")
  fi

  local epic_url="" epic_num=""
  epic_url="$(gh issue create "${create_args[@]}")"
  epic_num="$(basename "${epic_url}")"
  validate_pos_int "${epic_num}" "created super-issue number"
  verify_or_repair_assignee "${epic_num}"
  verify_or_repair_issue_type "${epic_num}" "super" "${resolved_type}" "${require_issue_type}"

  local today_utc=""
  today_utc="$(date -u +%Y-%m-%d)"
  apply_issue_field "${epic_num}" "Priority" "${priority_field}" "false"
  apply_issue_field "${epic_num}" "Start date" "${today_utc}" "false"

  apply_csv_links "${epic_num}" "blocked-by" "${blocked_by_csv}"
  apply_csv_links "${epic_num}" "blocking" "${blocking_csv}"
  apply_csv_links "${epic_num}" "relates-to" "${relates_to_csv}"

  # Set status AFTER creation & assignment so GitHub auto-assign-to-Todo does not clobber Backlog.
  apply_issue_status "${epic_num}" "${status}" "false"

  local branch_name="epic/${epic_num}-${slug}"
  ensure_linked_branch "${epic_num}" "${def_br}" "${branch_name}" "true"

  printf '%s\n' "${epic_num}"
}

cmd_add_sub() {
  (( $# >= 3 )) || usage_err "add-sub requires <super_num>, <P0..Pn>, and <title>."
  local super_num="$1"
  local priority_lbl="$2"
  local title="$3"
  shift 3

  local body=""
  if (( $# > 0 )) && [[ "$1" != --* ]]; then
    body="$1"
    shift
  fi

  local issue_type="auto"
  local require_issue_type="true"
  local priority_field=""
  local priority_explicit="false"
  local status="Todo"
  local blocked_by_csv=""
  local blocking_csv=""
  local relates_to_csv=""

  while (( $# > 0 )); do
    case "$1" in
      --type)
        (( $# >= 2 )) || usage_err "--type requires a value."
        issue_type="$2"
        shift 2
        ;;
      --no-require-issue-type)
        require_issue_type="false"
        shift
        ;;
      --priority-field)
        (( $# >= 2 )) || usage_err "--priority-field requires a value."
        priority_field="$2"
        priority_explicit="true"
        shift 2
        ;;
      --status)
        (( $# >= 2 )) || usage_err "--status requires a value."
        status="$2"
        shift 2
        ;;
      --blocked-by)
        (( $# >= 2 )) || usage_err "--blocked-by requires a CSV of issue numbers."
        blocked_by_csv="$2"
        shift 2
        ;;
      --blocking)
        (( $# >= 2 )) || usage_err "--blocking requires a CSV of issue numbers."
        blocking_csv="$2"
        shift 2
        ;;
      --relates-to)
        (( $# >= 2 )) || usage_err "--relates-to requires a CSV of issue numbers."
        relates_to_csv="$2"
        shift 2
        ;;
      *)
        usage_err "Unknown argument for add-sub: $1"
        ;;
    esac
  done

  validate_pos_int "${super_num}" "super-issue number"
  validate_priority_label "${priority_lbl}"
  [[ -n "${title}" ]] || die "Sub-issue title cannot be empty."
  validate_issue_type_arg "${issue_type}"
  validate_create_status_arg "${status}"

  local p_rank="${priority_lbl#P}"
  if [[ "${priority_explicit}" == "true" ]]; then
    validate_priority_field_arg "${priority_field}"
  else
    if (( p_rank == 0 )); then
      priority_field="Urgent"
    elif (( p_rank == 1 )); then
      priority_field="High"
    elif (( p_rank == 2 )); then
      priority_field="Medium"
    else
      priority_field="Low"
    fi
  fi

  [[ -z "${blocked_by_csv}" ]] || validate_csv_issue_nums "${blocked_by_csv}" "--blocked-by"
  [[ -z "${blocking_csv}" ]] || validate_csv_issue_nums "${blocking_csv}" "--blocking"
  [[ -z "${relates_to_csv}" ]] || validate_csv_issue_nums "${relates_to_csv}" "--relates-to"

  resolve_repo

  # Client-side guard: forbid nested sub-issues (depth=1) and require canonical super-issue labels.
  if gh api "repos/${REPO_NWO}/issues/${super_num}/parent" >/dev/null 2>&1; then
    die "Issue #${super_num} already has a parent; nested sub-issues are strictly forbidden."
  fi

  local parent_labels=""
  parent_labels="$(gh issue view "${super_num}" --json labels --jq '[.labels[].name] | join(",")')"
  if [[ ",${parent_labels}," == *",sub-issue,"* ]]; then
    die "Issue #${super_num} is labeled 'sub-issue'; nested sub-issues are strictly forbidden."
  fi
  local req_lbl=""
  for req_lbl in "super-issue" "epic-esque" "wow"; do
    if [[ ",${parent_labels}," != *",${req_lbl},"* ]]; then
      die "Parent issue #${super_num} is missing required super-issue label '${req_lbl}' (found: '${parent_labels}')."
    fi
  done

  # Pre-check sibling FIFO priority inversion before creating an issue on GitHub.
  local -a pre_targets=()
  local pre_target=""
  if [[ -n "${blocked_by_csv}" ]]; then
    IFS=',' read -r -a pre_targets <<< "${blocked_by_csv}"
    for pre_target in "${pre_targets[@]}"; do
      precheck_new_sub_inversion "${super_num}" "${p_rank}" "blocked-by" "${pre_target}"
    done
  fi
  if [[ -n "${blocking_csv}" ]]; then
    IFS=',' read -r -a pre_targets <<< "${blocking_csv}"
    for pre_target in "${pre_targets[@]}"; do
      precheck_new_sub_inversion "${super_num}" "${p_rank}" "blocking" "${pre_target}"
    done
  fi

  load_repo_capabilities
  local resolved_type=""
  resolved_type="$(resolve_requested_issue_type "sub" "${issue_type}" "${title}" "${body}" "${require_issue_type}")"

  # Fail BEFORE creating a sub-issue if the super-issue already reached GitHub's 50 blocked-by limit.
  local super_blocker_rows="" super_blocker_count=0 row_num=""
  super_blocker_rows="$(list_blocked_by_entries "${super_num}")"
  if [[ -n "${super_blocker_rows}" ]]; then
    while IFS=$'\t' read -r row_num _; do
      [[ -n "${row_num}" && "${row_num}" != "-" ]] && super_blocker_count=$(( super_blocker_count + 1 ))
    done <<< "${super_blocker_rows}"
  fi
  if (( super_blocker_count >= 50 )); then
    die "Cannot add sub-issue to super-issue #${super_num}: #${super_num} already has ${super_blocker_count} blocked-by dependencies (GitHub platform limit is 50 blocked_by links per issue). Split the epic into smaller super-issues (<=50 sub-issues each)."
  fi

  # Ensure dynamic P<n> label exists ONLY for n > 2 (never overwrite canonical P0-P2 colors/descriptions).
  if (( p_rank > 2 )); then
    gh label create "${priority_lbl}" --color "1D76DB" \
      --description "Priority tier ${priority_lbl}" --force >/dev/null
  fi

  if [[ "${priority_explicit}" == "false" && "${priority_field}" == "Urgent" ]]; then
    if find_issue_field "Priority" >/dev/null && ! find_issue_field_option "Priority" "Urgent" >/dev/null; then
      if find_issue_field_option "Priority" "High" >/dev/null; then
        warn "Priority field on ${REPO_NWO} lacks 'Urgent'; falling back to 'High' for P0."
        priority_field="High"
      fi
    fi
  fi

  # Ensure parent super-issue remains assigned and typed before adding sub-issues.
  verify_or_repair_assignee "${super_num}"
  verify_or_repair_issue_type "${super_num}" "super" "" "${require_issue_type}"

  local full_body="Super-Issue: #${super_num}"
  if [[ -n "${body}" ]]; then
    full_body+=$'\n\n'"${body}"
  fi

  resolve_default_assignee
  local -a create_args=(
    --title "${title}"
    --label "sub-issue,issue,work,${priority_lbl}"
    --assignee "${DEFAULT_ASSIGNEE}"
    --body "${full_body}"
  )
  if [[ -n "${resolved_type}" ]]; then
    create_args+=(--type "${resolved_type}")
  fi

  local sub_url="" sub_num="" sub_meta="" sub_id="" sub_assignees=""
  sub_url="$(gh issue create "${create_args[@]}")"
  sub_num="$(basename "${sub_url}")"
  validate_pos_int "${sub_num}" "created sub-issue number"

  sub_meta="$(gh api "repos/${REPO_NWO}/issues/${sub_num}" --jq '"\(.id)\t\([.assignees[]?.login] | join(","))"')"
  IFS=$'\t' read -r sub_id sub_assignees <<< "${sub_meta}"
  if [[ -z "${sub_assignees}" ]]; then
    warn "Sub-issue #${sub_num} has empty assignees after creation; enforcing default assignee."
    assign_default_impl "${sub_num}"
  fi

  # Attach sub-issue to native parent AND immediately mark super-issue blocked-by sub-issue.
  gh api --method POST "repos/${REPO_NWO}/issues/${super_num}/sub_issues" \
    -F sub_issue_id="${sub_id}" >/dev/null
  add_blocked_by_dependency "${super_num}" "${sub_num}" "${sub_id}"

  verify_or_repair_issue_type "${sub_num}" "sub" "${resolved_type}" "${require_issue_type}"

  local today_utc=""
  today_utc="$(date -u +%Y-%m-%d)"
  apply_issue_field "${sub_num}" "Priority" "${priority_field}" "false"
  apply_issue_field "${sub_num}" "Start date" "${today_utc}" "false"

  apply_csv_links "${sub_num}" "blocked-by" "${blocked_by_csv}"
  apply_csv_links "${sub_num}" "blocking" "${blocking_csv}"
  apply_csv_links "${sub_num}" "relates-to" "${relates_to_csv}"

  # Set status AFTER creation & assignment so GitHub auto-assign-to-Todo does not clobber Backlog.
  apply_issue_status "${sub_num}" "${status}" "false"

  # Sleep 1s so consecutive sub-issues receive distinct ISO-8601 created_at timestamps for strict FIFO.
  maybe_sleep 1
  printf '%s\n' "${sub_num}"
}

cmd_next() {
  (( $# == 1 )) || usage_err "next requires exactly <super_num>."
  local super_num="$1"
  validate_pos_int "${super_num}" "super-issue number"
  resolve_repo

  local next_num=""
  next_num="$(compute_next_sub "${super_num}")"
  if [[ "${next_num}" != "NONE" ]]; then
    local open_blockers=""
    open_blockers="$(get_open_blockers "${next_num}" "true")"
    if [[ -n "${open_blockers}" ]]; then
      warn "Head-of-queue sub-issue #${next_num} has open blocked_by dependencies: ${open_blockers}"
    fi
  fi
  printf '%s\n' "${next_num}"
}

cmd_start_sub() {
  (( $# >= 3 )) || usage_err "start-sub requires <super_num> <sub_num> <slug> [--no-require-issue-type]."
  local super_num="$1"
  local sub_num="$2"
  local slug="$3"
  shift 3

  local require_issue_type="true"
  while (( $# > 0 )); do
    case "$1" in
      --no-require-issue-type)
        require_issue_type="false"
        shift
        ;;
      *)
        usage_err "Unknown argument for start-sub: $1"
        ;;
    esac
  done

  validate_pos_int "${super_num}" "super-issue number"
  validate_pos_int "${sub_num}" "sub-issue number"
  validate_slug "${slug}"

  ensure_clean_and_authed
  resolve_repo

  local head_num=""
  head_num="$(compute_next_sub "${super_num}")"
  if [[ "${head_num}" == "NONE" ]]; then
    die "Super-issue #${super_num} has no open sub-issues."
  fi
  if [[ "${head_num}" != "${sub_num}" ]]; then
    die "Priority-FIFO violation: #${sub_num} is not head-of-queue under #${super_num} (expected #${head_num})."
  fi

  local open_blockers=""
  open_blockers="$(get_open_blockers "${sub_num}")"
  if [[ -n "${open_blockers}" ]]; then
    die "Cannot start sub-issue #${sub_num}: blocked by open issue(s): ${open_blockers}."
  fi

  # Ensure super-issue is blocked-by this sub-issue before starting work.
  add_blocked_by_dependency "${super_num}" "${sub_num}"

  local epic_branch="" sub_branch=""
  epic_branch="$(resolve_epic_branch "${super_num}")"
  sync_branch_from_origin "${epic_branch}"

  sub_branch="issue/${sub_num}-${slug}"
  ensure_linked_branch "${sub_num}" "${epic_branch}" "${sub_branch}" "true"

  assign_default_impl "${super_num}"
  assign_default_impl "${sub_num}"
  verify_or_repair_issue_type "${super_num}" "super" "" "${require_issue_type}"
  verify_or_repair_issue_type "${sub_num}" "sub" "" "${require_issue_type}"

  local super_status="" super_status_lc=""
  super_status="$(get_issue_status_name "${super_num}")"
  super_status_lc="$(lowercase "${super_status}")"
  if [[ -z "${super_status_lc}" || "${super_status_lc}" == "todo" || "${super_status_lc}" == "backlog" ]]; then
    apply_issue_status "${super_num}" "In progress" "false"
  fi
  apply_issue_status "${sub_num}" "In progress" "false"

  info "Started sub-issue #${sub_num} on branch '${sub_branch}' from '${epic_branch}'."
}

cmd_open_leaf_pr() {
  (( $# >= 3 )) || usage_err "open-leaf-pr requires <super_num> <sub_num> \"<conventional_title>\" [\"<body>\"] [--draft] [--no-require-issue-type]."
  local super_num="$1"
  local sub_num="$2"
  local title="$3"
  shift 3

  local body=""
  if (( $# > 0 )) && [[ "$1" != --* ]]; then
    body="$1"
    shift
  fi

  local is_draft="false"
  local require_issue_type="true"
  while (( $# > 0 )); do
    case "$1" in
      --draft)
        is_draft="true"
        shift
        ;;
      --no-require-issue-type)
        require_issue_type="false"
        shift
        ;;
      *)
        usage_err "Unknown argument for open-leaf-pr: $1"
        ;;
    esac
  done

  validate_pos_int "${super_num}" "super-issue number"
  validate_pos_int "${sub_num}" "sub-issue number"
  validate_conventional_title "${title}" "${sub_num}"

  gh auth status >/dev/null
  resolve_repo

  local cur_branch="" branch_re=""
  cur_branch="$(git rev-parse --abbrev-ref HEAD)"
  branch_re="^issue/${sub_num}-[a-z0-9]+(-[a-z0-9]+)*$"
  if [[ ! "${cur_branch}" =~ ${branch_re} ]]; then
    die "Current branch '${cur_branch}' must match 'issue/${sub_num}-<kebab-slug>'."
  fi

  # Enforce super-issue blocked-by sub-issue, assignees, and Issue Types on super & sub.
  add_blocked_by_dependency "${super_num}" "${sub_num}"
  verify_or_repair_assignee "${super_num}"
  verify_or_repair_assignee "${sub_num}"
  verify_or_repair_issue_type "${super_num}" "super" "" "${require_issue_type}"
  verify_or_repair_issue_type "${sub_num}" "sub" "" "${require_issue_type}"

  local epic_branch="" full_body=""
  epic_branch="$(resolve_epic_branch "${super_num}")"
  full_body="$(ensure_pr_body_refs "${body}" "${super_num}" "Implements" "${sub_num}")"

  # Ensure the sub-issue branch is linked in the sub-issue's Development setting BEFORE pushing.
  ensure_linked_branch "${sub_num}" "${epic_branch}" "${cur_branch}" "false"

  git push -u origin HEAD >&2

  resolve_default_assignee
  local -a pr_args=(
    --base "${epic_branch}"
    --head "${cur_branch}"
    --title "${title}"
    --body "${full_body}"
    --assignee "${DEFAULT_ASSIGNEE}"
  )
  if [[ "${is_draft}" == "true" ]]; then
    pr_args+=(--draft)
  fi

  local pr_url="" pr_num=""
  pr_url="$(gh pr create "${pr_args[@]}")"
  pr_num="$(basename "${pr_url}")"
  validate_pos_int "${pr_num}" "created leaf PR number"
  verify_or_repair_assignee "${pr_num}"

  # Immediately link PR to sub-issue Development sidebar while open.
  link_dev_impl "${sub_num}" "${pr_num}"

  if [[ "${is_draft}" == "true" ]]; then
    apply_issue_status "${sub_num}" "In progress" "false"
  else
    apply_issue_status "${sub_num}" "In review" "false"
  fi

  printf '%s\n' "${pr_num}"
}

cmd_complete_sub() {
  (( $# >= 3 )) || usage_err "complete-sub requires <super_num> <sub_num> <pr_num> [--effort High|Medium|Low] [--merge-method rebase|squash] [--compute-cost] [--cost-json <path|->] [--cost-text <str>] [--no-require-issue-type]."
  local super_num="$1"
  local sub_num="$2"
  local pr_num="$3"
  shift 3

  local effort=""
  local merge_method="rebase"
  local compute_cost="false"
  local cost_json_path=""
  local cost_text=""
  local require_issue_type="true"
  while (( $# > 0 )); do
    case "$1" in
      --effort)
        (( $# >= 2 )) || usage_err "--effort requires a value (High|Medium|Low)."
        effort="$2"
        shift 2
        ;;
      --merge-method)
        (( $# >= 2 )) || usage_err "--merge-method requires a value (rebase|squash)."
        merge_method="$2"
        shift 2
        ;;
      --compute-cost)
        compute_cost="true"
        shift
        ;;
      --cost-json)
        (( $# >= 2 )) || usage_err "--cost-json requires a file path or '-'."
        cost_json_path="$2"
        compute_cost="true"
        shift 2
        ;;
      --cost-text)
        (( $# >= 2 )) || usage_err "--cost-text requires a text string."
        cost_text="$2"
        compute_cost="true"
        shift 2
        ;;
      --no-require-issue-type)
        require_issue_type="false"
        shift
        ;;
      *)
        usage_err "Unknown argument for complete-sub: $1"
        ;;
    esac
  done

  validate_pos_int "${super_num}" "super-issue number"
  validate_pos_int "${sub_num}" "sub-issue number"
  validate_pos_int "${pr_num}" "PR number"
  validate_merge_method_arg "${merge_method}"
  [[ -z "${effort}" ]] || validate_effort_arg "${effort}"
  if [[ -n "${cost_json_path}" && -n "${cost_text}" ]]; then
    usage_err "Cannot specify both --cost-json and --cost-text."
  fi
  if [[ -n "${cost_json_path}" && "${cost_json_path}" != "-" && ! -r "${cost_json_path}" ]]; then
    die "Compute cost JSON file not found or unreadable: '${cost_json_path}'."
  fi

  local preloaded_json=""
  if [[ "${cost_json_path}" == "-" ]]; then
    preloaded_json="$(cat)"
  fi

  local cost_env_mode=""
  local should_record_cost="false"
  if [[ "${compute_cost}" == "true" ]]; then
    should_record_cost="true"
    if cost_env_mode="$(resolve_compute_cost_env_mode)"; then
      :
    else
      cost_env_mode="auto"
    fi
  elif cost_env_mode="$(resolve_compute_cost_env_mode)"; then
    should_record_cost="true"
  fi

  ensure_clean_and_authed
  resolve_repo

  assign_default_impl "${pr_num}"
  verify_or_repair_assignee "${sub_num}"
  verify_or_repair_assignee "${super_num}"
  add_blocked_by_dependency "${super_num}" "${sub_num}"
  verify_or_repair_issue_type "${super_num}" "super" "" "${require_issue_type}"
  verify_or_repair_issue_type "${sub_num}" "sub" "" "${require_issue_type}"
  watch_pr_checks "${pr_num}"

  # Ensure Development link exists BEFORE merging PR.
  link_dev_impl "${sub_num}" "${pr_num}"

  local epic_branch="" cur_branch="" leaf_branch_re=""
  epic_branch="$(resolve_epic_branch "${super_num}")"
  cur_branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  leaf_branch_re="^issue/${sub_num}-[a-z0-9]+(-[a-z0-9]+)*$"
  if [[ "${cur_branch}" =~ ${leaf_branch_re} ]]; then
    # Switch off the leaf branch before `gh pr merge --delete-branch` so git
    # submodules/worktrees can delete the local branch cleanly without bouncing
    # through the repository default branch.
    sync_branch_from_origin "${epic_branch}"
  fi

  gh pr merge "${pr_num}" "--${merge_method}" --delete-branch >&2

  # Verify Development link persists on closed/merged PR BEFORE marking Done.
  verify_dev_link "${sub_num}" "${pr_num}"

  if [[ -n "${effort}" ]]; then
    set_effort_impl "${sub_num}" "${effort}"
  fi

  apply_issue_status "${sub_num}" "Done" "true" \
    "Merged (${merge_method}) into \`${epic_branch}\` via PR #${pr_num} (Super-Issue #${super_num})."

  if [[ "${should_record_cost}" == "true" ]]; then
    record_compute_cost_impl "${sub_num}" "${super_num}" "${pr_num}" \
      "${cost_env_mode}" "${cost_json_path}" "${cost_text}" "${preloaded_json}" \
      || warn "Compute cost comment hook encountered an error for issue #${sub_num}; continuing."
  fi

  sync_branch_from_origin "${epic_branch}"
  if [[ "${cur_branch}" =~ ${leaf_branch_re} ]] \
    && git show-ref --verify --quiet "refs/heads/${cur_branch}" \
    && ! git show-ref --verify --quiet "refs/remotes/origin/${cur_branch}"; then
    git branch -D "${cur_branch}" >&2 || true
  fi
  info "Completed sub-issue #${sub_num} via PR #${pr_num} (${merge_method}-merged into '${epic_branch}')."
}

cmd_open_final_pr() {
  (( $# >= 2 )) || usage_err "open-final-pr requires <super_num> \"<conventional_title>\" [\"<body>\"] [--draft] [--no-require-issue-type]."
  local super_num="$1"
  local title="$2"
  shift 2

  local body=""
  if (( $# > 0 )) && [[ "$1" != --* ]]; then
    body="$1"
    shift
  fi

  local is_draft="false"
  local require_issue_type="true"
  while (( $# > 0 )); do
    case "$1" in
      --draft)
        is_draft="true"
        shift
        ;;
      --no-require-issue-type)
        require_issue_type="false"
        shift
        ;;
      *)
        usage_err "Unknown argument for open-final-pr: $1"
        ;;
    esac
  done

  validate_pos_int "${super_num}" "super-issue number"
  validate_conventional_title "${title}" "${super_num}"

  gh auth status >/dev/null
  resolve_repo

  local head_num=""
  head_num="$(compute_next_sub "${super_num}")"
  if [[ "${head_num}" != "NONE" ]]; then
    die "Cannot open final PR for super-issue #${super_num}: open sub-issues remain (next: #${head_num})."
  fi

  # Reconcile super-issue blocked-by ALL sub-issues and verify zero open blockers remain.
  sync_super_blockers_impl "${super_num}"
  verify_zero_open_blockers "${super_num}" "open final PR"
  verify_or_repair_assignee "${super_num}"
  verify_or_repair_issue_type "${super_num}" "super" "" "${require_issue_type}"

  local epic_branch="" def_br="" full_body=""
  epic_branch="$(resolve_epic_branch "${super_num}")"
  def_br="$(default_branch)"
  full_body="$(ensure_pr_body_refs "${body}" "${super_num}" "Closes" "${super_num}")"

  if ! verify_linked_branch_quiet "${super_num}" "${epic_branch}"; then
    if ! git ls-remote --exit-code --heads origin "${epic_branch}" >/dev/null 2>&1; then
      ensure_linked_branch "${super_num}" "${def_br}" "${epic_branch}" "false"
    else
      warn "Remote branch 'origin/${epic_branch}' already exists unlinked on GitHub (createLinkedBranch cannot retroactively link an existing remote branch); enforcing Development linkage explicitly via addCloseIssueReferences on the final PR."
    fi
  fi

  git push -u origin "${epic_branch}" >&2

  resolve_default_assignee
  local -a pr_args=(
    --base "${def_br}"
    --head "${epic_branch}"
    --title "${title}"
    --body "${full_body}"
    --assignee "${DEFAULT_ASSIGNEE}"
  )
  if [[ "${is_draft}" == "true" ]]; then
    pr_args+=(--draft)
  fi

  local pr_url="" pr_num=""
  pr_url="$(gh pr create "${pr_args[@]}")"
  pr_num="$(basename "${pr_url}")"
  validate_pos_int "${pr_num}" "created final PR number"
  verify_or_repair_assignee "${pr_num}"

  # Always explicitly link final PR to super-issue Development sidebar and verify.
  link_dev_impl "${super_num}" "${pr_num}"

  if [[ "${is_draft}" != "true" ]]; then
    apply_issue_status "${super_num}" "In review" "false"
  fi

  printf '%s\n' "${pr_num}"
}

cmd_complete_epic() {
  (( $# >= 2 )) || usage_err "complete-epic requires <super_num> <pr_num> [--effort High|Medium|Low] [--merge-method rebase|squash] [--compute-cost] [--cost-json <path|->] [--cost-text <str>] [--no-require-issue-type]."
  local super_num="$1"
  local pr_num="$2"
  shift 2

  local effort=""
  local merge_method="rebase"
  local compute_cost="false"
  local cost_json_path=""
  local cost_text=""
  local require_issue_type="true"
  while (( $# > 0 )); do
    case "$1" in
      --effort)
        (( $# >= 2 )) || usage_err "--effort requires a value (High|Medium|Low)."
        effort="$2"
        shift 2
        ;;
      --merge-method)
        (( $# >= 2 )) || usage_err "--merge-method requires a value (rebase|squash)."
        merge_method="$2"
        shift 2
        ;;
      --compute-cost)
        compute_cost="true"
        shift
        ;;
      --cost-json)
        (( $# >= 2 )) || usage_err "--cost-json requires a file path or '-'."
        cost_json_path="$2"
        compute_cost="true"
        shift 2
        ;;
      --cost-text)
        (( $# >= 2 )) || usage_err "--cost-text requires a text string."
        cost_text="$2"
        compute_cost="true"
        shift 2
        ;;
      --no-require-issue-type)
        require_issue_type="false"
        shift
        ;;
      *)
        usage_err "Unknown argument for complete-epic: $1"
        ;;
    esac
  done

  validate_pos_int "${super_num}" "super-issue number"
  validate_pos_int "${pr_num}" "PR number"
  validate_merge_method_arg "${merge_method}"
  [[ -z "${effort}" ]] || validate_effort_arg "${effort}"
  if [[ -n "${cost_json_path}" && -n "${cost_text}" ]]; then
    usage_err "Cannot specify both --cost-json and --cost-text."
  fi
  if [[ -n "${cost_json_path}" && "${cost_json_path}" != "-" && ! -r "${cost_json_path}" ]]; then
    die "Compute cost JSON file not found or unreadable: '${cost_json_path}'."
  fi

  local preloaded_json=""
  if [[ "${cost_json_path}" == "-" ]]; then
    preloaded_json="$(cat)"
  fi

  local cost_env_mode=""
  local should_record_cost="false"
  if [[ "${compute_cost}" == "true" ]]; then
    should_record_cost="true"
    if cost_env_mode="$(resolve_compute_cost_env_mode)"; then
      :
    else
      cost_env_mode="auto"
    fi
  elif cost_env_mode="$(resolve_compute_cost_env_mode)"; then
    should_record_cost="true"
  fi

  ensure_clean_and_authed
  resolve_repo

  local head_num=""
  head_num="$(compute_next_sub "${super_num}")"
  if [[ "${head_num}" != "NONE" ]]; then
    die "Cannot complete super-issue #${super_num}: open sub-issues remain (next: #${head_num})."
  fi

  # Reconcile super-issue blocked-by ALL sub-issues and verify zero open blockers remain BEFORE merging.
  sync_super_blockers_impl "${super_num}"
  verify_zero_open_blockers "${super_num}" "complete super-issue"

  assign_default_impl "${pr_num}"
  verify_or_repair_assignee "${super_num}"
  verify_or_repair_issue_type "${super_num}" "super" "" "${require_issue_type}"
  watch_pr_checks "${pr_num}"

  # Ensure Development link exists BEFORE merging PR.
  link_dev_impl "${super_num}" "${pr_num}"

  local def_br="" cur_branch="" epic_branch_re=""
  def_br="$(default_branch)"
  cur_branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  epic_branch_re="^epic/${super_num}-[a-z0-9]+(-[a-z0-9]+)*$"
  if [[ "${cur_branch}" =~ ${epic_branch_re} ]]; then
    # Switch to the default branch before `gh pr merge --delete-branch` so git
    # submodules/worktrees can delete the local epic branch cleanly.
    sync_branch_from_origin "${def_br}"
  fi

  gh pr merge "${pr_num}" "--${merge_method}" --delete-branch >&2

  # Verify Development link persists on closed/merged PR BEFORE marking Done.
  verify_dev_link "${super_num}" "${pr_num}"

  if [[ -n "${effort}" ]]; then
    set_effort_impl "${super_num}" "${effort}"
  fi

  apply_issue_status "${super_num}" "Done" "true" \
    "Merged (${merge_method}) into \`${def_br}\` via PR #${pr_num}."

  if [[ "${should_record_cost}" == "true" ]]; then
    record_compute_cost_impl "${super_num}" "${super_num}" "${pr_num}" \
      "${cost_env_mode}" "${cost_json_path}" "${cost_text}" "${preloaded_json}" \
      || warn "Compute cost comment hook encountered an error for issue #${super_num}; continuing."
  fi

  sync_branch_from_origin "${def_br}"
  if [[ "${cur_branch}" =~ ${epic_branch_re} ]] \
    && git show-ref --verify --quiet "refs/heads/${cur_branch}" \
    && ! git show-ref --verify --quiet "refs/remotes/origin/${cur_branch}"; then
    git branch -D "${cur_branch}" >&2 || true
  fi
  info "Completed super-issue #${super_num} via PR #${pr_num} (${merge_method}-merged into '${def_br}')."
}

cmd_sync_super_blockers() {
  (( $# == 1 )) || usage_err "sync-super-blockers requires exactly <super_num>."
  local super_num="$1"
  validate_pos_int "${super_num}" "super-issue number"
  sync_super_blockers_impl "${super_num}"
  printf 'OK: Super-issue #%s is blocked-by all same-repo sub-issues.\n' "${super_num}"
}

cmd_infer_type() {
  (( $# >= 1 )) || usage_err "infer-type requires <super|sub> --title <title> [--body <body> | --body-file <path>]."
  local role="$1"
  shift
  validate_issue_role_arg "${role}"

  local title=""
  local body=""
  local body_set="false"
  local body_file=""

  while (( $# > 0 )); do
    case "$1" in
      --title)
        (( $# >= 2 )) || usage_err "--title requires a value."
        title="$2"
        shift 2
        ;;
      --body)
        (( $# >= 2 )) || usage_err "--body requires a value."
        body="$2"
        body_set="true"
        shift 2
        ;;
      --body-file)
        (( $# >= 2 )) || usage_err "--body-file requires a path or '-'."
        body_file="$2"
        shift 2
        ;;
      *)
        usage_err "Unknown argument for infer-type: $1"
        ;;
    esac
  done

  [[ -n "${title}" ]] || usage_err "infer-type requires a non-empty --title."
  if [[ "${body_set}" == "true" && -n "${body_file}" ]]; then
    usage_err "Cannot specify both --body and --body-file for infer-type."
  fi
  if [[ -n "${body_file}" ]]; then
    if [[ "${body_file}" == "-" ]]; then
      body="$(cat)"
    else
      if [[ ! -r "${body_file}" ]]; then
        die "Body file not found or unreadable: '${body_file}'."
      fi
      body="$(cat "${body_file}")"
    fi
  fi

  resolve_repo
  load_repo_capabilities
  if ! has_enabled_issue_types; then
    die_no_enabled_issue_types
  fi

  local inferred=""
  inferred="$(infer_issue_type "${role}" "${title}" "${body}")"
  printf '%s\n' "${inferred}"
}

cmd_ensure_type() {
  (( $# >= 1 )) || usage_err "ensure-type requires <issue_num> [--role super|sub] [--type <Name|auto>] [--no-require-issue-type]."
  local issue_num="$1"
  shift

  local role=""
  local desired_type="auto"
  local require_issue_type="true"

  while (( $# > 0 )); do
    case "$1" in
      --role)
        (( $# >= 2 )) || usage_err "--role requires 'super' or 'sub'."
        role="$2"
        shift 2
        ;;
      --type)
        (( $# >= 2 )) || usage_err "--type requires a value (<Name|auto>)."
        desired_type="$2"
        shift 2
        ;;
      --no-require-issue-type)
        require_issue_type="false"
        shift
        ;;
      *)
        usage_err "Unknown argument for ensure-type: $1"
        ;;
    esac
  done

  validate_pos_int "${issue_num}" "issue number"
  if [[ -n "${role}" ]]; then
    validate_issue_role_arg "${role}"
  fi
  validate_issue_type_arg "${desired_type}"

  verify_or_repair_issue_type "${issue_num}" "${role}" "${desired_type}" "${require_issue_type}"
  local final_type=""
  final_type="$(get_issue_type_name "${issue_num}")"
  if [[ -n "${final_type}" ]]; then
    printf '%s\n' "${final_type}"
  else
    printf 'NONE\n'
  fi
}

cmd_set_type() {
  (( $# >= 2 )) || usage_err "set-type requires <issue_num> <Name> [--no-require-issue-type]."
  local issue_num="$1"
  local requested_type="$2"
  shift 2

  local require_issue_type="true"
  while (( $# > 0 )); do
    case "$1" in
      --no-require-issue-type)
        require_issue_type="false"
        shift
        ;;
      *)
        usage_err "Unknown argument for set-type: $1"
        ;;
    esac
  done

  set_type_impl "${issue_num}" "${requested_type}" "${require_issue_type}"
}

cmd_link_branch() {
  (( $# >= 2 )) || usage_err "link-branch requires <issue_num> (<branch_name> [base_ref] | --branch <b1> [--branch <b2> ...]) [--base <base_branch>] [--checkout]."
  local issue_num="$1"
  shift

  local -a branches=()
  local seen_branches="|"
  local used_branch_flag="false"
  local base_branch=""
  local do_checkout="false"

  while (( $# > 0 )); do
    case "$1" in
      --branch)
        (( $# >= 2 )) || usage_err "--branch requires a branch name."
        [[ -n "$2" ]] || die "Branch name cannot be empty."
        used_branch_flag="true"
        if [[ "${seen_branches}" != *"|$2|"* ]]; then
          seen_branches+="$2|"
          branches+=("$2")
        fi
        shift 2
        ;;
      --base)
        (( $# >= 2 )) || usage_err "--base requires a branch name."
        base_branch="$2"
        shift 2
        ;;
      --checkout)
        do_checkout="true"
        shift
        ;;
      --*)
        usage_err "Unknown argument for link-branch: $1"
        ;;
      *)
        if (( ${#branches[@]} == 0 )) && [[ "${used_branch_flag}" == "false" ]]; then
          [[ -n "$1" ]] || die "Branch name cannot be empty."
          seen_branches+="$1|"
          branches+=("$1")
          shift
        elif (( ${#branches[@]} == 1 )) && [[ "${used_branch_flag}" == "false" && -z "${base_branch}" ]]; then
          base_branch="$1"
          shift
        else
          usage_err "Unexpected positional argument for link-branch: $1 (use repeated --branch <name> to link multiple branches)."
        fi
        ;;
    esac
  done

  validate_pos_int "${issue_num}" "issue number"
  if (( ${#branches[@]} == 0 )); then
    usage_err "link-branch requires at least one branch name (positional or via --branch)."
  fi
  if (( ${#branches[@]} > 10 )); then
    die "Cannot link ${#branches[@]} branches to issue #${issue_num}: GitHub limits Development links to 10 items per issue."
  fi
  if (( ${#branches[@]} > 1 )) && [[ "${do_checkout}" == "true" ]]; then
    usage_err "--checkout can only be used when linking a single branch."
  fi

  gh auth status >/dev/null
  resolve_repo

  local br="" eff_base="" parent_num="" parent_checked="false" cached_epic_branch="" cached_def_branch=""
  local issue_branch_re='^issue/([1-9][0-9]*)-[a-z0-9]+(-[a-z0-9]+)*$'
  for br in "${branches[@]}"; do
    eff_base="${base_branch}"
    if [[ -z "${eff_base}" ]]; then
      if [[ "${br}" =~ ${issue_branch_re} ]]; then
        if [[ "${parent_checked}" == "false" ]]; then
          parent_checked="true"
          parent_num="$(gh api "repos/${REPO_NWO}/issues/${issue_num}/parent" --jq '.number // ""' 2>/dev/null || true)"
          if [[ "${parent_num}" =~ ^[1-9][0-9]*$ ]]; then
            cached_epic_branch="$(resolve_epic_branch "${parent_num}")"
          fi
        fi
        if [[ -n "${cached_epic_branch}" ]]; then
          eff_base="${cached_epic_branch}"
        else
          if [[ -z "${cached_def_branch}" ]]; then
            cached_def_branch="$(default_branch)"
          fi
          eff_base="${cached_def_branch}"
        fi
      else
        if [[ -z "${cached_def_branch}" ]]; then
          cached_def_branch="$(default_branch)"
        fi
        eff_base="${cached_def_branch}"
      fi
    fi
    ensure_linked_branch "${issue_num}" "${eff_base}" "${br}" "${do_checkout}"
  done
}

cmd_record_cost() {
  (( $# >= 1 )) || usage_err "record-cost requires <issue_num> [--cost-json <path|->] [--cost-text <str>] [--source <auto|ccusage|otel|json|cmd|text>]."
  local issue_num="$1"
  shift

  local cost_json_path=""
  local cost_text=""
  local source_mode=""
  while (( $# > 0 )); do
    case "$1" in
      --cost-json)
        (( $# >= 2 )) || usage_err "--cost-json requires a file path or '-'."
        cost_json_path="$2"
        shift 2
        ;;
      --cost-text)
        (( $# >= 2 )) || usage_err "--cost-text requires a text string."
        cost_text="$2"
        shift 2
        ;;
      --source)
        (( $# >= 2 )) || usage_err "--source requires a value (auto|ccusage|otel|json|cmd|text)."
        source_mode="$2"
        shift 2
        ;;
      *)
        usage_err "Unknown argument for record-cost: $1"
        ;;
    esac
  done

  validate_pos_int "${issue_num}" "issue number"
  if [[ -n "${source_mode}" ]]; then
    validate_cost_source_arg "${source_mode}"
  fi
  if [[ -n "${cost_json_path}" && -n "${cost_text}" ]]; then
    usage_err "Cannot specify both --cost-json and --cost-text."
  fi
  if [[ -n "${cost_json_path}" && "${cost_json_path}" != "-" && ! -r "${cost_json_path}" ]]; then
    die "Compute cost JSON file not found or unreadable: '${cost_json_path}'."
  fi

  record_compute_cost_impl "${issue_num}" "${EPIC_SUPER_NUM:-}" "${EPIC_PR_NUM:-}" \
    "${source_mode}" "${cost_json_path}" "${cost_text}" ""
}

# ------------------------------------------------------------------------------
# Main dispatch
# ------------------------------------------------------------------------------

if (( $# == 0 )); then
  usage_err "Missing command."
fi

cmd="$1"
shift

case "${cmd}" in
  preflight)
    cmd_preflight "$@"
    ;;
  bootstrap-fields)
    cmd_bootstrap_fields "$@"
    ;;
  create-super)
    cmd_create_super "$@"
    ;;
  add-sub)
    cmd_add_sub "$@"
    ;;
  next)
    cmd_next "$@"
    ;;
  start-sub)
    cmd_start_sub "$@"
    ;;
  open-leaf-pr)
    cmd_open_leaf_pr "$@"
    ;;
  complete-sub)
    cmd_complete_sub "$@"
    ;;
  open-final-pr)
    cmd_open_final_pr "$@"
    ;;
  complete-epic)
    cmd_complete_epic "$@"
    ;;
  assign-default)
    (( $# == 1 )) || usage_err "assign-default requires exactly <num>."
    assign_default_impl "$1"
    ;;
  assign-self)
    (( $# == 1 )) || usage_err "assign-self requires exactly <num>."
    assign_self_impl "$1"
    ;;
  infer-type)
    cmd_infer_type "$@"
    ;;
  ensure-type)
    cmd_ensure_type "$@"
    ;;
  set-type)
    cmd_set_type "$@"
    ;;
  set-status)
    (( $# == 2 )) || usage_err "set-status requires <issue_num> <status>."
    apply_issue_status "$1" "$2" "true"
    ;;
  set-field)
    (( $# == 3 )) || usage_err "set-field requires <issue_num> <field_name> <value>."
    apply_issue_field "$1" "$2" "$3" "true"
    ;;
  set-effort)
    (( $# == 2 )) || usage_err "set-effort requires <issue_num> <High|Medium|Low>."
    set_effort_impl "$1" "$2"
    ;;
  sync-super-blockers)
    cmd_sync_super_blockers "$@"
    ;;
  link)
    (( $# == 3 )) || usage_err "link requires <issue_num> <blocked-by|blocking|relates-to> <target_num>."
    apply_link "$1" "$2" "$3"
    ;;
  link-branch)
    cmd_link_branch "$@"
    ;;
  link-dev)
    link_dev_impl "$@"
    ;;
  record-cost)
    cmd_record_cost "$@"
    ;;
  -h|--help|help)
    print_usage
    exit 0
    ;;
  *)
    usage_err "Unknown command '${cmd}'."
    ;;
esac
