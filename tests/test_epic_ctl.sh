#!/usr/bin/env bash
# ==============================================================================
# test_epic_ctl.sh — Self-contained offline test suite for scripts/epic-ctl.sh
# ==============================================================================
set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
EPIC_CTL="${REPO_ROOT}/scripts/epic-ctl.sh"

REAL_JQ="$(command -v jq || true)"
if [[ -z "${REAL_JQ}" ]]; then
  echo "ERROR: 'jq' is required on the test runner to power the offline mock 'gh --jq' shim." >&2
  exit 1
fi

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "${TMP_ROOT}"' EXIT

FAKE_BIN="${TMP_ROOT}/bin"
STATE_DIR="${TMP_ROOT}/state"
ORIGIN_GIT="${TMP_ROOT}/origin.git"
WORK_DIR="${TMP_ROOT}/work"
GH_LOG="${STATE_DIR}/gh.log"

mkdir -p "${FAKE_BIN}" "${STATE_DIR}"

# Shadow standalone jq so any accidental direct jq invocation inside epic-ctl.sh fails loudly.
cat <<'EOF' > "${FAKE_BIN}/jq"
#!/usr/bin/env bash
echo "ERROR: epic-ctl.sh must NOT invoke standalone jq directly!" >&2
exit 99
EOF
chmod +x "${FAKE_BIN}/jq"

# Offline mock gh shim that logs every invocation and evaluates real --jq expressions via REAL_JQ.
cat <<'EOF' > "${FAKE_BIN}/gh"
#!/usr/bin/env bash
set -Eeuo pipefail

: "${MOCK_STATE_DIR:?}"
: "${MOCK_GH_LOG:?}"
: "${MOCK_REAL_JQ:?}"

log_call() {
  local line="gh"
  local arg=""
  for arg in "$@"; do
    arg="${arg//$'\n'/\\n}"
    line+=" | ${arg}"
  done
  printf '%s\n' "${line}" >> "${MOCK_GH_LOG}"
}

log_call "$@"

emit_json() {
  local json="$1"
  local jq_filter="${2:-}"
  if [[ -n "${jq_filter}" ]]; then
    printf '%s' "${json}" | "${MOCK_REAL_JQ}" -r "${jq_filter}"
  else
    printf '%s\n' "${json}"
  fi
}

next_counter() {
  local name="$1"
  local init="$2"
  local f="${MOCK_STATE_DIR}/counter_${name}"
  local val="${init}"
  if [[ -f "${f}" ]]; then
    val="$(cat "${f}")"
    val=$(( val + 1 ))
  fi
  printf '%s' "${val}" > "${f}"
  printf '%s\n' "${val}"
}

caps_json() {
  local mode="${MOCK_CAPABILITIES_MODE:-full}"
  case "${mode}" in
    full)
      cat <<'JSON'
{
  "data": {
    "repository": {
      "viewerCanSeeIssueFields": true,
      "issueTypes": {
        "nodes": [
          {"id": "IT_TASK", "name": "Task", "isEnabled": true},
          {"id": "IT_BUG", "name": "Bug", "isEnabled": true},
          {"id": "IT_FEAT", "name": "Feature", "isEnabled": true}
        ]
      },
      "planningStatuses": {
        "nodes": [
          {"id": "PS_BACKLOG", "name": "Backlog", "category": {"key": "backlog", "state": "OPEN", "stateReason": null}},
          {"id": "PS_TODO", "name": "Todo", "category": {"key": "planned", "state": "OPEN", "stateReason": null}},
          {"id": "PS_INPROG", "name": "In progress", "category": {"key": "started", "state": "OPEN", "stateReason": null}},
          {"id": "PS_INREV", "name": "In review", "category": {"key": "started", "state": "OPEN", "stateReason": null}},
          {"id": "PS_DONE", "name": "Done", "category": {"key": "completed", "state": "CLOSED", "stateReason": "COMPLETED"}},
          {"id": "PS_NOTPLANNED", "name": "Not planned", "category": {"key": "not_planned", "state": "CLOSED", "stateReason": "NOT_PLANNED"}},
          {"id": "PS_DUP", "name": "Duplicate", "category": {"key": "duplicate", "state": "CLOSED", "stateReason": "DUPLICATE"}}
        ]
      },
      "issueFields": {
        "nodes": [
          {
            "__typename": "IssueFieldSingleSelect",
            "id": "IF_PRIORITY",
            "name": "Priority",
            "options": [
              {"id": "OPT_URGENT", "name": "Urgent"},
              {"id": "OPT_HIGH", "name": "High"},
              {"id": "OPT_MED", "name": "Medium"},
              {"id": "OPT_LOW", "name": "Low"}
            ]
          },
          {
            "__typename": "IssueFieldSingleSelect",
            "id": "IF_EFFORT",
            "name": "Effort",
            "options": [
              {"id": "OPT_EHIGH", "name": "High"},
              {"id": "OPT_EMED", "name": "Medium"},
              {"id": "OPT_ELOW", "name": "Low"}
            ]
          },
          {"__typename": "IssueFieldDate", "id": "IF_START", "name": "Start date"},
          {"__typename": "IssueFieldDate", "id": "IF_TARGET", "name": "Target date"}
        ]
      }
    }
  }
}
JSON
      ;;
    null_planning_statuses)
      cat <<'JSON'
{
  "data": {
    "repository": {
      "viewerCanSeeIssueFields": true,
      "issueTypes": {
        "nodes": [
          {"id": "IT_TASK", "name": "Task", "isEnabled": true},
          {"id": "IT_BUG", "name": "Bug", "isEnabled": true},
          {"id": "IT_FEAT", "name": "Feature", "isEnabled": true}
        ]
      },
      "planningStatuses": null,
      "issueFields": {
        "nodes": [
          {
            "__typename": "IssueFieldSingleSelect",
            "id": "IF_PRIORITY",
            "name": "Priority",
            "options": [
              {"id": "OPT_URGENT", "name": "Urgent"},
              {"id": "OPT_HIGH", "name": "High"},
              {"id": "OPT_MED", "name": "Medium"},
              {"id": "OPT_LOW", "name": "Low"}
            ]
          },
          {
            "__typename": "IssueFieldSingleSelect",
            "id": "IF_EFFORT",
            "name": "Effort",
            "options": [
              {"id": "OPT_EHIGH", "name": "High"},
              {"id": "OPT_EMED", "name": "Medium"},
              {"id": "OPT_ELOW", "name": "Low"}
            ]
          },
          {"__typename": "IssueFieldDate", "id": "IF_START", "name": "Start date"}
        ]
      }
    }
  }
}
JSON
      ;;
    no_urgent_priority)
      cat <<'JSON'
{
  "data": {
    "repository": {
      "viewerCanSeeIssueFields": true,
      "issueTypes": {
        "nodes": [
          {"id": "IT_TASK", "name": "Task", "isEnabled": true},
          {"id": "IT_FEAT", "name": "Feature", "isEnabled": true}
        ]
      },
      "planningStatuses": {
        "nodes": [
          {"id": "PS_TODO", "name": "Todo", "category": {"key": "planned", "state": "OPEN", "stateReason": null}}
        ]
      },
      "issueFields": {
        "nodes": [
          {
            "__typename": "IssueFieldSingleSelect",
            "id": "IF_PRIORITY",
            "name": "Priority",
            "options": [
              {"id": "OPT_HIGH", "name": "High"},
              {"id": "OPT_MED", "name": "Medium"},
              {"id": "OPT_LOW", "name": "Low"}
            ]
          },
          {"__typename": "IssueFieldDate", "id": "IF_START", "name": "Start date"}
        ]
      }
    }
  }
}
JSON
      ;;
    estimate_only)
      cat <<'JSON'
{
  "data": {
    "repository": {
      "viewerCanSeeIssueFields": true,
      "issueTypes": {"nodes": []},
      "planningStatuses": null,
      "issueFields": {
        "nodes": [
          {
            "__typename": "IssueFieldSingleSelect",
            "id": "IF_EST",
            "name": "Estimate",
            "options": [
              {"id": "OPT_EHIGH", "name": "High"},
              {"id": "OPT_EMED", "name": "Medium"},
              {"id": "OPT_ELOW", "name": "Low"}
            ]
          }
        ]
      }
    }
  }
}
JSON
      ;;
    empty_caps)
      cat <<'JSON'
{
  "data": {
    "repository": {
      "viewerCanSeeIssueFields": false,
      "issueTypes": {"nodes": []},
      "planningStatuses": null,
      "issueFields": {"nodes": []}
    }
  }
}
JSON
      ;;
    *)
      echo "Unknown MOCK_CAPABILITIES_MODE=${mode}" >&2
      exit 1
      ;;
  esac
}

sub="${1:-}"
shift || true

case "${sub}" in
  auth)
    # gh auth status
    exit 0
    ;;

  repo)
    action="${1:-}"
    shift || true
    if [[ "${action}" != "view" ]]; then
      echo "Unsupported mock gh repo ${action}" >&2
      exit 1
    fi
    jq_filter=""
    repo_arg=""
    while (( $# > 0 )); do
      case "$1" in
        -q|--jq) jq_filter="$2"; shift 2 ;;
        --json) shift 2 ;;
        -*) shift ;;
        *)
          if [[ -z "${repo_arg}" ]]; then
            repo_arg="$1"
          fi
          shift
          ;;
      esac
    done
    if [[ "${MOCK_REQUIRE_REPO_SPEC:-0}" == "1" && -z "${repo_arg}" ]]; then
      echo "No default remote repository has been set" >&2
      exit 1
    fi
    nwo="acme/demo"
    if [[ -n "${repo_arg}" ]]; then
      spec="${repo_arg#https://}"
      spec="${spec#http://}"
      spec="${spec%/}"
      if [[ "${spec}" == */*/* ]]; then
        nwo="${spec#*/}"
      else
        nwo="${spec}"
      fi
    fi
    def_br="main"
    if [[ "${MOCK_EMPTY_DEFAULT_BRANCH:-0}" == "1" ]]; then
      def_br=""
    fi
    emit_json '{"nameWithOwner":"'"${nwo}"'","defaultBranchRef":{"name":"'"${def_br}"'"}}' "${jq_filter}"
    ;;

  label)
    if [[ -n "${GH_REPO:-}" ]]; then
      printf 'label:%s\n' "${GH_REPO}" >> "${MOCK_STATE_DIR}/seen_gh_repo.log"
    fi
    # gh label create ...
    exit 0
    ;;

  issue)
    if [[ -n "${GH_REPO:-}" ]]; then
      printf 'issue:%s\n' "${GH_REPO}" >> "${MOCK_STATE_DIR}/seen_gh_repo.log"
    fi
    action="${1:-}"
    shift || true
    case "${action}" in
      create)
        num="$(next_counter issue 10)"
        printf 'https://github.com/acme/demo/issues/%s\n' "${num}"
        ;;
      view)
        issue_num="$1"
        shift
        jq_filter=""
        while (( $# > 0 )); do
          case "$1" in
            -q|--jq) jq_filter="$2"; shift 2 ;;
            --json) shift 2 ;;
            *) shift ;;
          esac
        done
        if [[ -f "${MOCK_STATE_DIR}/issue_${issue_num}.json" ]]; then
          json="$(cat "${MOCK_STATE_DIR}/issue_${issue_num}.json")"
        else
          json='{"number":'"${issue_num}"',"labels":[{"name":"super-issue"},{"name":"epic-esque"},{"name":"wow"}]}'
        fi
        emit_json "${json}" "${jq_filter}"
        ;;
      edit|close)
        exit 0
        ;;
      comment)
        issue_num="$1"
        shift
        body_file=""
        body_str=""
        while (( $# > 0 )); do
          case "$1" in
            --body-file) body_file="$2"; shift 2 ;;
            -b|--body) body_str="$2"; shift 2 ;;
            --edit-last)
              echo "ERROR: epic-ctl.sh must NEVER use 'gh issue comment --edit-last'!" >&2
              exit 98
              ;;
            *) shift ;;
          esac
        done
        if [[ "${body_file}" == "-" ]]; then
          cat > "${MOCK_STATE_DIR}/last_comment_post_${issue_num}.md"
        elif [[ -n "${body_file}" ]]; then
          cp "${body_file}" "${MOCK_STATE_DIR}/last_comment_post_${issue_num}.md"
        else
          printf '%s\n' "${body_str}" > "${MOCK_STATE_DIR}/last_comment_post_${issue_num}.md"
        fi
        ;;
      develop)
        if [[ "${MOCK_DEVELOP_FAIL:-0}" == "1" ]]; then
          echo "mock gh issue develop failure" >&2
          exit 1
        fi
        # Simulate gh issue develop --base <base> --name <branch> --checkout
        shift # issue number
        base_br=""
        br_name=""
        do_checkout="false"
        while (( $# > 0 )); do
          case "$1" in
            --base) base_br="$2"; shift 2 ;;
            --name) br_name="$2"; shift 2 ;;
            --checkout) do_checkout="true"; shift ;;
            *) shift ;;
          esac
        done
        if [[ "${do_checkout}" == "true" && -n "${br_name}" && -n "${base_br}" ]]; then
          git checkout -b "${br_name}" "${base_br}" >/dev/null 2>&1
        fi
        ;;
      *)
        echo "Unsupported mock gh issue ${action}" >&2
        exit 1
        ;;
    esac
    ;;

  pr)
    action="${1:-}"
    shift || true
    case "${action}" in
      create)
        num="$(next_counter pr 101)"
        printf 'https://github.com/acme/demo/pull/%s\n' "${num}"
        ;;
      checks)
        pr_num="$1"
        if [[ -f "${MOCK_STATE_DIR}/checks_retry_${pr_num}" ]]; then
          rem="$(cat "${MOCK_STATE_DIR}/checks_retry_${pr_num}")"
          if (( rem > 0 )); then
            printf '%s' "$(( rem - 1 ))" > "${MOCK_STATE_DIR}/checks_retry_${pr_num}"
            echo "no checks reported on the 'issue/branch' branch" >&2
            exit 1
          fi
        fi
        echo "All checks were successful"
        ;;
      merge)
        # Simulate remote merge by deleting current local feature branch if --delete-branch
        # and advancing target branch if needed (kept simple; tests stay on clean repo).
        exit 0
        ;;
      *)
        echo "Unsupported mock gh pr ${action}" >&2
        exit 1
        ;;
    esac
    ;;

  project)
    action="${1:-}"
    shift || true
    case "${action}" in
      item-add)
        if [[ "${MOCK_PROJECT_WRITE_ERROR:-0}" == "1" ]]; then
          echo "error adding item: missing required scopes [project]" >&2
          exit 1
        fi
        if [[ "${MOCK_PROJECT_ADD_STDERR:-0}" == "1" ]]; then
          echo "Warning: stray stderr notice from gh project item-add" >&2
        fi
        jq_filter=""
        while (( $# > 0 )); do
          case "$1" in
            -q|--jq) jq_filter="$2"; shift 2 ;;
            --owner|--url|--format) shift 2 ;;
            *) shift ;;
          esac
        done
        emit_json '{"id":"PVTI_ITEM_42"}' "${jq_filter}"
        ;;
      item-edit)
        if [[ "${MOCK_PROJECT_WRITE_ERROR:-0}" == "1" ]]; then
          echo "error editing item: missing required scopes [project]" >&2
          exit 1
        fi
        exit 0
        ;;
      *)
        echo "Unsupported mock gh project ${action}" >&2
        exit 1
        ;;
    esac
    ;;

  api)
    method="GET"
    jq_filter=""
    paginate="false"
    slurp="false"
    include_headers="false"
    endpoint=""
    query=""
    declare -A fields=()

    while (( $# > 0 )); do
      case "$1" in
        -X|--method) method="$2"; shift 2 ;;
        -q|--jq) jq_filter="$2"; shift 2 ;;
        -i|--include) include_headers="true"; shift ;;
        --paginate) paginate="true"; shift ;;
        --slurp) slurp="true"; shift ;;
        -f|-F)
          kv="$2"
          k="${kv%%=*}"
          v="${kv#*=}"
          fields["${k}"]="${v}"
          if [[ "${k}" == "query" ]]; then
            query="${v}"
          fi
          shift 2
          ;;
        -*)
          shift
          ;;
        *)
          if [[ -z "${endpoint}" ]]; then
            endpoint="$1"
          fi
          shift
          ;;
      esac
    done

    # Match real gh v2.99.0 behavior: --slurp cannot be combined with --jq or --template.
    if [[ "${slurp}" == "true" && -n "${jq_filter}" ]]; then
      echo "the --slurp option is not supported with --jq or --template" >&2
      exit 1
    fi

    emit_paginated_pages() {
      local pages_json="$1"
      if [[ "${paginate}" == "true" && -n "${jq_filter}" ]]; then
        local page=""
        while IFS= read -r page; do
          [[ -n "${page}" ]] || continue
          printf '%s' "${page}" | "${MOCK_REAL_JQ}" -r "${jq_filter}"
        done < <(printf '%s' "${pages_json}" | "${MOCK_REAL_JQ}" -c '.[]')
      elif [[ "${slurp}" == "true" ]]; then
        printf '%s\n' "${pages_json}"
      else
        local first_page=""
        first_page="$(printf '%s' "${pages_json}" | "${MOCK_REAL_JQ}" -c '.[0] // []')"
        emit_json "${first_page}" "${jq_filter}"
      fi
    }

    if [[ "${endpoint}" == "user" ]]; then
      if [[ "${include_headers}" == "true" && -n "${MOCK_OAUTH_SCOPES:-}" ]]; then
        printf 'HTTP/2.0 200 OK\r\nX-Oauth-Scopes: %s\r\n\r\n{"login":"tester"}\n' "${MOCK_OAUTH_SCOPES}"
      else
        emit_json '{"login":"tester"}' "${jq_filter}"
      fi
      exit 0
    fi

    if [[ "${endpoint}" == "graphql" ]]; then
      if [[ "${query}" == *"planningStatuses("* ]]; then
        emit_json "$(caps_json)" "${jq_filter}"
      elif [[ "${query}" == *"owner { id __typename login }"* ]]; then
        if [[ "${query}" != *"... on IssueFieldSingleSelect"* || "${query}" != *"... on IssueFieldMultiSelect"* || "${query}" != *"... on IssueFieldDate"* || "${query}" != *"... on IssueFieldText"* || "${query}" != *"... on IssueFieldNumber"* ]]; then
          echo "gh: Selections can't be made directly on unions (see selections on IssueFields)" >&2
          exit 1
        fi
        of_mode="${MOCK_OWNER_FIELDS_MODE:-missing_all}"
        case "${of_mode}" in
          missing_all)
            emit_json '{"data":{"repository":{"owner":{"id":"O_ORG_1","__typename":"Organization","login":"acme"},"issueFields":{"nodes":[]}}}}' "${jq_filter}"
            ;;
          partial)
            emit_json '{"data":{"repository":{"owner":{"id":"O_ORG_1","__typename":"Organization","login":"acme"},"issueFields":{"nodes":[{"name":"Priority"}]}}}}' "${jq_filter}"
            ;;
          all_present)
            emit_json '{"data":{"repository":{"owner":{"id":"O_ORG_1","__typename":"Organization","login":"acme"},"issueFields":{"nodes":[{"name":"Priority"},{"name":"Effort"},{"name":"Start date"}]}}}}' "${jq_filter}"
            ;;
          user_owner)
            emit_json '{"data":{"repository":{"owner":{"id":"U_USER_1","__typename":"User","login":"ncouture"},"issueFields":{"nodes":[]}}}}' "${jq_filter}"
            ;;
          *)
            echo "Unknown MOCK_OWNER_FIELDS_MODE=${of_mode}" >&2
            exit 1
            ;;
        esac
      elif [[ "${query}" == *"createIssueField("* ]]; then
        if [[ "${MOCK_CREATE_FIELD_ERROR:-0}" == "1" ]]; then
          echo "gh: Resource not accessible by integration (HTTP 403 FORBIDDEN)" >&2
          exit 1
        fi
        emit_json '{"data":{"createIssueField":{"issueField":{"__typename":"IssueFieldSingleSelect","id":"IF_CREATED","name":"Created"}}}}' "${jq_filter}"
      elif [[ "${query}" == *"projectsV2("* ]]; then
        pmode="${MOCK_PROJECTS_MODE:-none}"
        case "${pmode}" in
          none)
            emit_json '{"data":{"repository":{"projectsV2":{"nodes":[]}}}}' "${jq_filter}"
            ;;
          scope_error)
            echo '{"errors":[{"type":"INSUFFICIENT_SCOPES","message":"Your token has not been granted the required scopes to execute this query. requires ['"'"'read:project'"'"']"}]}' >&2
            exit 1
            ;;
          single_open)
            emit_json '{"data":{"repository":{"projectsV2":{"nodes":[{"id":"PVT_1","number":1,"title":"Archived","url":"https://github.com/orgs/acme/projects/1","closed":true,"owner":{"login":"acme"},"fields":{"nodes":[]}},{"id":"PVT_5","number":5,"title":"Sprint Board","url":"https://github.com/orgs/acme/projects/5","closed":false,"owner":{"login":"acme"},"fields":{"nodes":[{"__typename":"ProjectV2SingleSelectField","id":"PVTF_STATUS","name":"Status","dataType":"SINGLE_SELECT","options":[{"id":"OPT_ST_TODO","name":"Todo"},{"id":"OPT_ST_INPROG","name":"In Progress"},{"id":"OPT_ST_INREV","name":"In review"},{"id":"OPT_ST_DONE","name":"Done"},{"id":"OPT_ST_DUP","name":"Duplicate"}]},{"__typename":"ProjectV2SingleSelectField","id":"PVTF_PRIO","name":"Priority","dataType":"SINGLE_SELECT","options":[{"id":"OPT_PR_URG","name":"Urgent"},{"id":"OPT_PR_HIGH","name":"High"},{"id":"OPT_PR_MED","name":"Medium"},{"id":"OPT_PR_LOW","name":"Low"}]},{"__typename":"ProjectV2SingleSelectField","id":"PVTF_EST","name":"Estimate","dataType":"SINGLE_SELECT","options":[{"id":"OPT_ES_HIGH","name":"High"},{"id":"OPT_ES_MED","name":"Medium"},{"id":"OPT_ES_LOW","name":"Low"}]},{"__typename":"ProjectV2Field","id":"PVTF_START","name":"Start date","dataType":"DATE"},{"__typename":"ProjectV2Field","id":"PVTF_TARGET","name":"Target date","dataType":"DATE"}]}}]}}}}' "${jq_filter}"
            ;;
          multi_open)
            emit_json '{"data":{"repository":{"projectsV2":{"nodes":[{"id":"PVT_5","number":5,"title":"Board A","url":"https://github.com/orgs/acme/projects/5","closed":false,"owner":{"login":"acme"},"fields":{"nodes":[]}},{"id":"PVT_7","number":7,"title":"Board B","url":"https://github.com/orgs/acme/projects/7","closed":false,"owner":{"login":"acme"},"fields":{"nodes":[{"__typename":"ProjectV2SingleSelectField","id":"PVTF_EFF7","name":"Effort","dataType":"SINGLE_SELECT","options":[{"id":"OPT_E7_HIGH","name":"High"},{"id":"OPT_E7_MED","name":"Medium"},{"id":"OPT_E7_LOW","name":"Low"}]}]}}]}}}}' "${jq_filter}"
            ;;
          *)
            echo "Unknown MOCK_PROJECTS_MODE=${pmode}" >&2
            exit 1
            ;;
        esac
      elif [[ "${query}" == *"projectV2(number:"* ]]; then
        pnum="${fields[number]:-0}"
        pown="${fields[owner]:-acme}"
        if [[ "${pnum}" == "99" ]]; then
          emit_json '{"data":{"repositoryOwner":{"projectV2":{"id":"PVT_99","number":99,"title":"Owner Board","url":"https://github.com/orgs/'"${pown}"'/projects/99","closed":false,"owner":{"login":"'"${pown}"'"},"fields":{"nodes":[{"__typename":"ProjectV2SingleSelectField","id":"PVTF_PRIO99","name":"Priority","dataType":"SINGLE_SELECT","options":[{"id":"OPT_PR99_HIGH","name":"High"}]}]}}}}}' "${jq_filter}"
        else
          emit_json '{"data":{"repositoryOwner":{"projectV2":null}}}' "${jq_filter}"
        fi
      elif [[ "${query}" == *"pullRequest(number:"* ]]; then
        pr_num="${fields[num]:-101}"
        emit_json '{"data":{"repository":{"pullRequest":{"id":"PR_NODE_'"${pr_num}"'"}}}}' "${jq_filter}"
      elif [[ "${query}" == *"status { name }"* ]]; then
        iss_num="${fields[num]:-10}"
        st="Todo"
        if [[ -f "${MOCK_STATE_DIR}/status_${iss_num}" ]]; then
          st="$(cat "${MOCK_STATE_DIR}/status_${iss_num}")"
        fi
        emit_json '{"data":{"repository":{"issue":{"status":{"name":"'"${st}"'"}}}}}' "${jq_filter}"
      elif [[ "${query}" == *"closedByPullRequestsReferences("* && "${query}" != *"addCloseIssueReferences"* ]]; then
        iss_num="${fields[num]:-11}"
        pr_list=""
        if [[ -f "${MOCK_STATE_DIR}/dev_links_${iss_num}" ]]; then
          pr_list="$(cat "${MOCK_STATE_DIR}/dev_links_${iss_num}")"
        fi
        nodes=""
        IFS=',' read -r -a pnums <<< "${pr_list}"
        for pn in "${pnums[@]+"${pnums[@]}"}"; do
          [[ -n "${pn}" ]] || continue
          [[ -n "${nodes}" ]] && nodes+=","
          nodes+='{"id":"PR_NODE_'"${pn}"'","number":'"${pn}"',"state":"MERGED"}'
        done
        emit_json '{"data":{"repository":{"issue":{"closedByPullRequestsReferences":{"nodes":['"${nodes}"']}}}}}' "${jq_filter}"
      elif [[ "${query}" == *"issue(number:"* ]]; then
        iss_num="${fields[num]:-10}"
        emit_json '{"data":{"repository":{"issue":{"id":"ISSUE_NODE_'"${iss_num}"'"}}}}' "${jq_filter}"
      elif [[ "${query}" == *"addCloseIssueReferences"* ]]; then
        iss_id="${fields[issueId]}"
        pr_id="${fields[prId]}"
        iss_num="${iss_id#ISSUE_NODE_}"
        pr_num="${pr_id#PR_NODE_}"
        cur=""
        if [[ -f "${MOCK_STATE_DIR}/dev_links_${iss_num}" ]]; then
          cur="$(cat "${MOCK_STATE_DIR}/dev_links_${iss_num}")"
        fi
        if [[ ",${cur}," != *",${pr_num},"* ]]; then
          if [[ -n "${cur}" ]]; then
            cur="${cur},${pr_num}"
          else
            cur="${pr_num}"
          fi
          printf '%s' "${cur}" > "${MOCK_STATE_DIR}/dev_links_${iss_num}"
        fi
        emit_json '{"data":{"addCloseIssueReferences":{"issue":{"id":"'"${iss_id}"'","number":'"${iss_num}"',"closedByPullRequestsReferences":{"nodes":[{"id":"'"${pr_id}"'","number":'"${pr_num}"',"state":"OPEN"}]}}}}}' "${jq_filter}"
      elif [[ "${query}" == *"setIssueStatus"* ]]; then
        iss_id="${fields[issueId]}"
        st_id="${fields[statusId]}"
        iss_num="${iss_id#ISSUE_NODE_}"
        printf '%s' "${st_id}" > "${MOCK_STATE_DIR}/status_id_${iss_num}"
        emit_json '{"data":{"setIssueStatus":{"issue":{"id":"'"${iss_id}"'","number":'"${iss_num}"',"state":"OPEN","stateReason":null,"status":{"id":"'"${st_id}"'","name":"MockStatus"}}}}}' "${jq_filter}"
      elif [[ "${query}" == *"updateIssue("* ]]; then
        iss_id="${fields[issueId]}"
        iss_num="${iss_id#ISSUE_NODE_}"
        emit_json '{"data":{"updateIssue":{"issue":{"id":"'"${iss_id}"'","number":'"${iss_num}"',"issueFieldValues":{"nodes":[]}}}}}' "${jq_filter}"
      elif [[ "${query}" == *"addRelatesTo"* ]]; then
        emit_json '{"data":{"addRelatesTo":{"issue":{"id":"'"${fields[issueId]}"'","number":1},"relatedIssue":{"id":"'"${fields[relatedId]}"'","number":2}}}}' "${jq_filter}"
      else
        echo "Unhandled GraphQL query: ${query}" >&2
        exit 1
      fi
      exit 0
    fi

    # REST endpoints
    if [[ "${endpoint}" =~ ^repos/[^/]+/[^/]+/issues/([0-9]+)/parent$ ]]; then
      iss_num="${BASH_REMATCH[1]}"
      if [[ -f "${MOCK_STATE_DIR}/parent_${iss_num}" ]]; then
        pnum="$(cat "${MOCK_STATE_DIR}/parent_${iss_num}")"
        emit_json '{"number":'"${pnum}"'}' "${jq_filter}"
        exit 0
      fi
      exit 1
    fi

    if [[ "${endpoint}" =~ ^repos/[^/]+/[^/]+/issues/([0-9]+)/sub_issues(\?.*)?$ ]]; then
      super_num="${BASH_REMATCH[1]}"
      if [[ "${method}" == "POST" ]]; then
        emit_json '{"ok":true}' "${jq_filter}"
        exit 0
      fi
      if [[ -f "${MOCK_STATE_DIR}/sub_issues_${super_num}.json" ]]; then
        json="$(cat "${MOCK_STATE_DIR}/sub_issues_${super_num}.json")"
      else
        json='[[]]'
      fi
      emit_paginated_pages "${json}"
      exit 0
    fi

    if [[ "${endpoint}" =~ ^repos/[^/]+/[^/]+/issues/([0-9]+)/dependencies/blocked_by(\?.*)?$ ]]; then
      iss_num="${BASH_REMATCH[1]}"
      if [[ -f "${MOCK_STATE_DIR}/blocked_by_${iss_num}.json" ]]; then
        json="$(cat "${MOCK_STATE_DIR}/blocked_by_${iss_num}.json")"
      else
        json='[[]]'
      fi
      emit_paginated_pages "${json}"
      exit 0
    fi

    if [[ "${endpoint}" =~ ^repos/[^/]+/[^/]+/issues/([0-9]+)/comments(\?.*)?$ ]]; then
      iss_num="${BASH_REMATCH[1]}"
      if [[ -f "${MOCK_STATE_DIR}/comments_${iss_num}.json" ]]; then
        json="$(cat "${MOCK_STATE_DIR}/comments_${iss_num}.json")"
      else
        json='[[]]'
      fi
      emit_paginated_pages "${json}"
      exit 0
    fi

    if [[ "${endpoint}" =~ ^repos/[^/]+/[^/]+/issues/comments/([0-9]+)$ && "${method}" == "PATCH" ]]; then
      cid="${BASH_REMATCH[1]}"
      printf '%s\n' "${fields[body]:-}" > "${MOCK_STATE_DIR}/last_comment_patch_${cid}.md"
      emit_json '{"id":'"${cid}"'}' "${jq_filter}"
      exit 0
    fi

    if [[ "${endpoint}" =~ ^repos/[^/]+/[^/]+/issues/([0-9]+)/assignees$ ]]; then
      emit_json '{"ok":true}' "${jq_filter}"
      exit 0
    fi

    if [[ "${endpoint}" =~ ^repos/[^/]+/[^/]+/issues/([0-9]+)$ ]]; then
      iss_num="${BASH_REMATCH[1]}"
      if [[ -f "${MOCK_STATE_DIR}/issue_${iss_num}.json" ]]; then
        json="$(cat "${MOCK_STATE_DIR}/issue_${iss_num}.json")"
      else
        json='{"id":'"$(( 10000 + iss_num ))"',"number":'"${iss_num}"',"state":"open","created_at":"2026-12-13T00:00:00Z","labels":[]}'
      fi
      emit_json "${json}" "${jq_filter}"
      exit 0
    fi

    if [[ "${endpoint}" =~ ^repos/[^/]+/[^/]+$ ]]; then
      emit_json '{"default_branch":"main"}' "${jq_filter}"
      exit 0
    fi

    echo "Unhandled mock gh api endpoint: ${method} ${endpoint}" >&2
    exit 1
    ;;

  *)
    echo "Unsupported mock gh subcommand: ${sub}" >&2
    exit 1
    ;;
esac
EOF
chmod +x "${FAKE_BIN}/gh"

# Initialize temporary bare remote and clone working repo on branch 'main'.
git init --bare -b main "${ORIGIN_GIT}" >/dev/null 2>&1
git clone "${ORIGIN_GIT}" "${WORK_DIR}" >/dev/null 2>&1
(
  cd "${WORK_DIR}"
  git config user.name "Test Runner"
  git config user.email "tester@example.com"
  printf 'initial\n' > README.txt
  git add README.txt
  git commit -m "chore: initial commit" >/dev/null 2>&1
  git push -u origin main >/dev/null 2>&1
)

export PATH="${FAKE_BIN}:${PATH}"
export MOCK_STATE_DIR="${STATE_DIR}"
export MOCK_GH_LOG="${GH_LOG}"
export MOCK_REAL_JQ="${REAL_JQ}"
export EPIC_CTL_NO_SLEEP=1

PASS_COUNT=0
FAIL_COUNT=0

reset_state() {
  rm -rf "${STATE_DIR:?}"/*
  : > "${GH_LOG}"
  unset MOCK_CAPABILITIES_MODE || true
  unset MOCK_DEVELOP_FAIL || true
  unset MOCK_OWNER_FIELDS_MODE || true
  unset MOCK_CREATE_FIELD_ERROR || true
  unset MOCK_PROJECTS_MODE || true
  unset MOCK_OAUTH_SCOPES || true
  unset MOCK_PROJECT_WRITE_ERROR || true
  unset MOCK_PROJECT_ADD_STDERR || true
  unset MOCK_REQUIRE_REPO_SPEC || true
  unset MOCK_EMPTY_DEFAULT_BRANCH || true
  unset GH_REPO || true
  unset EPIC_AUTO_ENABLE_FIELDS || true
  unset EPIC_PROJECT_NUMBER || true
  unset EPIC_PROJECT_OWNER || true
  unset EPIC_COMPUTE_COST || true
  unset EPIC_COMPUTE_COST_CMD || true
  unset EPIC_COMPUTE_COST_FILE || true
  unset EPIC_COMPUTE_COST_SESSION || true
  local br=""
  (
    cd "${WORK_DIR}"
    git checkout -f main >/dev/null 2>&1
    git clean -fd >/dev/null 2>&1
    while IFS= read -r br; do
      [[ -n "${br}" && "${br}" != "main" ]] || continue
      git branch -D "${br}" >/dev/null 2>&1 || true
    done < <(git for-each-ref --format='%(refname:short)' refs/heads)
  )
  while IFS= read -r br; do
    [[ -n "${br}" && "${br}" != "main" ]] || continue
    git --git-dir="${ORIGIN_GIT}" branch -D "${br}" >/dev/null 2>&1 || true
  done < <(git --git-dir="${ORIGIN_GIT}" for-each-ref --format='%(refname:short)' refs/heads)
  (
    cd "${WORK_DIR}"
    git fetch --prune origin >/dev/null 2>&1 || true
  )
}

pass() {
  PASS_COUNT=$(( PASS_COUNT + 1 ))
  printf 'PASS: %s\n' "$1"
}

fail() {
  FAIL_COUNT=$(( FAIL_COUNT + 1 ))
  printf 'FAIL: %s\n' "$1" >&2
}

assert_eq() {
  local expected="$1"
  local actual="$2"
  local msg="$3"
  if [[ "${expected}" != "${actual}" ]]; then
    fail "${msg} (expected='${expected}', actual='${actual}')"
    exit 1
  fi
}

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local msg="$3"
  if [[ "${haystack}" != *"${needle}"* ]]; then
    fail "${msg} (missing '${needle}')"
    exit 1
  fi
}

assert_not_contains() {
  local haystack="$1"
  local needle="$2"
  local msg="$3"
  if [[ "${haystack}" == *"${needle}"* ]]; then
    fail "${msg} (unexpectedly found '${needle}')"
    exit 1
  fi
}

assert_log_order() {
  local first_pat="$1"
  local second_pat="$2"
  local msg="$3"
  local line1="" line2=""
  line1="$(grep -n -F "${first_pat}" "${GH_LOG}" | head -n 1 | cut -d: -f1 || true)"
  line2="$(grep -n -F "${second_pat}" "${GH_LOG}" | tail -n 1 | cut -d: -f1 || true)"
  if [[ -z "${line1}" || -z "${line2}" ]] || (( line1 >= line2 )); then
    fail "${msg} (first='${first_pat}' @line ${line1:-none}, second='${second_pat}' @line ${line2:-none})"
    exit 1
  fi
}

run_ctl() {
  (
    cd "${WORK_DIR}"
    "${EPIC_CTL}" "$@"
  )
}

# ------------------------------------------------------------------------------
# 1. Unknown / missing subcommands exit non-zero & print usage to stderr
# ------------------------------------------------------------------------------
reset_state
out="" err="" rc=0
out="$(run_ctl 2>"${TMP_ROOT}/err")" || rc=$?
err="$(cat "${TMP_ROOT}/err")"
if (( rc == 0 )); then fail "missing subcommand should exit non-zero"; exit 1; fi
assert_eq "" "${out}" "missing subcommand stdout must be empty"
assert_contains "${err}" "Usage:" "missing subcommand must print usage to stderr"

rc=0
out="$(run_ctl bogus-subcommand 2>"${TMP_ROOT}/err")" || rc=$?
err="$(cat "${TMP_ROOT}/err")"
if (( rc == 0 )); then fail "unknown subcommand should exit non-zero"; exit 1; fi
assert_eq "" "${out}" "unknown subcommand stdout must be empty"
assert_contains "${err}" "Usage:" "unknown subcommand must print usage to stderr"
pass "unknown and missing subcommands exit non-zero with usage on stderr"

# ------------------------------------------------------------------------------
# 2. preflight logs login, labels, and repo capabilities to stderr
# ------------------------------------------------------------------------------
reset_state
out="$(run_ctl preflight 2>"${TMP_ROOT}/err")"
err="$(cat "${TMP_ROOT}/err")"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${out}" "OK: Preflight passed" "preflight stdout summary"
assert_contains "${err}" "@tester" "preflight logs authenticated login to stderr"
assert_contains "${err}" "Repo Issue Types enabled: Task, Bug, Feature" "preflight logs Issue Types"
assert_contains "${err}" "Repo Issue Statuses" "preflight logs planningStatuses"
assert_contains "${err}" "Repo Issue Fields" "preflight logs Issue Fields"
assert_contains "${log_txt}" "gh | label | create | P0 | --color | B60205 | --description | Highest priority execution tier" "preflight bootstraps P0 red"
assert_contains "${log_txt}" "gh | label | create | P1 | --color | D93F0B | --description | High priority execution tier" "preflight bootstraps P1 orange"
assert_contains "${log_txt}" "gh | label | create | P2 | --color | FBCA04 | --description | Standard priority execution tier" "preflight bootstraps P2 yellow"
assert_not_contains "${log_txt}" "gh | label | create | P3" "preflight does not pre-create P3"
label_create_count="$(grep -c -F "gh | label | create |" "${GH_LOG}" || true)"
assert_eq "9" "${label_create_count}" "preflight bootstraps exactly 9 canonical labels"
pass "preflight logs login, bootstraps 9 canonical labels, and probes repo capabilities"

# ------------------------------------------------------------------------------
# 3. set-field rejects Target date (case-insensitive) & updates valid fields
# ------------------------------------------------------------------------------
reset_state
for bad_field in "Target date" "target date" "TARGET DATE" "Target_Date" "target-date" " Target date " "Target  date" "targetdate"; do
  rc=0
  run_ctl set-field 10 "${bad_field}" "2026-12-31" >/dev/null 2>"${TMP_ROOT}/err" || rc=$?
  if (( rc == 0 )); then fail "set-field must reject '${bad_field}'"; exit 1; fi
  assert_contains "$(cat "${TMP_ROOT}/err")" "strictly forbidden" "set-field error mentions forbidden for ${bad_field}"
done
assert_eq "" "$(cat "${GH_LOG}")" "rejected Target date must make zero gh calls"

run_ctl set-field 10 "priority" "high" 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "fieldName=Priority" "set-field normalizes Priority name"
assert_contains "${log_txt}" "value=High" "set-field normalizes option casing"

: > "${GH_LOG}"
run_ctl set-field 10 "Start date" "2026-12-13" 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "fieldName=Start date" "set-field sets Start date"
assert_contains "${log_txt}" "value=2026-12-13" "set-field sets ISO date"

rc=0
run_ctl set-field 10 "Start date" "12/13/2026" 2>/dev/null || rc=$?
if (( rc == 0 )); then fail "set-field must reject non-ISO date"; exit 1; fi

: > "${GH_LOG}"
MOCK_CAPABILITIES_MODE="empty_caps" run_ctl set-field 10 "Priority" "High" 2>"${TMP_ROOT}/err"
assert_contains "$(cat "${TMP_ROOT}/err")" "not enabled" "set-field degrades gracefully when Issue Fields disabled"
assert_not_contains "$(cat "${GH_LOG}")" "updateIssue(" "disabled Issue Fields skips updateIssue mutation"
pass "set-field rejects Target date case-insensitively and updates Priority/Start date"

# ------------------------------------------------------------------------------
# 4. set-effort validation and Estimate fallback
# ------------------------------------------------------------------------------
reset_state
for bad_eff in "XL" "Extreme" "high" "None" ""; do
  rc=0
  run_ctl set-effort 10 "${bad_eff}" 2>/dev/null || rc=$?
  if (( rc == 0 )); then fail "set-effort must reject '${bad_eff}'"; exit 1; fi
done

for good_eff in "High" "Medium" "Low"; do
  : > "${GH_LOG}"
  run_ctl set-effort 10 "${good_eff}" 2>"${TMP_ROOT}/err"
  log_txt="$(cat "${GH_LOG}")"
  assert_contains "${log_txt}" "fieldName=Effort" "set-effort sets Effort for ${good_eff}"
  assert_contains "${log_txt}" "value=${good_eff}" "set-effort passes ${good_eff}"
done

: > "${GH_LOG}"
MOCK_CAPABILITIES_MODE="estimate_only" run_ctl set-effort 10 "Medium" 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "fieldName=Estimate" "set-effort falls back to Estimate field"
assert_contains "${log_txt}" "value=Medium" "set-effort Estimate fallback sets Medium"
pass "set-effort validates High|Medium|Low and falls back to Estimate"

# ------------------------------------------------------------------------------
# 5. link rejects security-alert/security_alert and guards sibling inversion
# ------------------------------------------------------------------------------
reset_state
for bad_rel in "security-alert" "security_alert" "SECURITY-ALERT" "security alert" " security  alert " "securityalert" "SECURITY_ALERTS"; do
  rc=0
  run_ctl link 10 "${bad_rel}" 20 2>"${TMP_ROOT}/err" || rc=$?
  if (( rc == 0 )); then fail "link must reject '${bad_rel}'"; exit 1; fi
  assert_contains "$(cat "${TMP_ROOT}/err")" "strictly forbidden" "link error mentions forbidden for ${bad_rel}"
done
assert_eq "" "$(cat "${GH_LOG}")" "rejected security-alert must make zero gh calls"

# Siblings under super-issue #10: #11 (P0, T1), #12 (P1, T2), and #13 (P0, T3)
printf '10' > "${STATE_DIR}/parent_11"
printf '10' > "${STATE_DIR}/parent_12"
printf '10' > "${STATE_DIR}/parent_13"
cat <<'JSON' > "${STATE_DIR}/issue_11.json"
{"id":10011,"number":11,"state":"open","created_at":"2026-12-13T01:00:00Z","labels":[{"name":"sub-issue"},{"name":"issue"},{"name":"work"},{"name":"P0"}]}
JSON
cat <<'JSON' > "${STATE_DIR}/issue_12.json"
{"id":10012,"number":12,"state":"open","created_at":"2026-12-13T01:00:05Z","labels":[{"name":"sub-issue"},{"name":"issue"},{"name":"work"},{"name":"P1"}]}
JSON
cat <<'JSON' > "${STATE_DIR}/issue_13.json"
{"id":10013,"number":13,"state":"open","created_at":"2026-12-13T01:00:10Z","labels":[{"name":"sub-issue"},{"name":"issue"},{"name":"work"},{"name":"P0"}]}
JSON

# Inverted: P0 (#11) blocked-by P1 (#12) -> must fail!
rc=0
run_ctl link 11 blocked-by 12 2>"${TMP_ROOT}/err" || rc=$?
if (( rc == 0 )); then fail "link must reject P0 blocked-by P1 sibling inversion"; exit 1; fi
assert_contains "$(cat "${TMP_ROOT}/err")" "priority-inversion" "inversion error mentions priority-inversion"

# Inverted via blocking: P1 (#12) blocking P0 (#11) -> must fail!
rc=0
run_ctl link 12 blocking 11 2>"${TMP_ROOT}/err" || rc=$?
if (( rc == 0 )); then fail "link must reject P1 blocking P0 sibling inversion"; exit 1; fi

# Inverted within P0 tier: earlier P0 (#11) blocked-by later P0 (#13) -> must fail!
rc=0
run_ctl link 11 blocked-by 13 2>"${TMP_ROOT}/err" || rc=$?
if (( rc == 0 )); then fail "link must reject earlier P0 blocked-by later P0 sibling inversion"; exit 1; fi

# Valid: P1 (#12) blocked-by P0 (#11), P0 (#11) blocking P1 (#12), later P0 (#13) blocked-by earlier P0 (#11), and relates-to
: > "${GH_LOG}"
run_ctl link 12 blocked-by 11 2>"${TMP_ROOT}/err"
run_ctl link 11 blocking 12 2>"${TMP_ROOT}/err"
run_ctl link 13 blocked-by 11 2>"${TMP_ROOT}/err"
run_ctl link 11 relates-to 12 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "gh | issue | edit | 12 | --add-blocked-by | 11" "link blocked-by uses gh issue edit"
assert_contains "${log_txt}" "gh | issue | edit | 11 | --add-blocking | 12" "link blocking uses gh issue edit"
assert_contains "${log_txt}" "gh | issue | edit | 13 | --add-blocked-by | 11" "later P0 blocked-by earlier P0 succeeds"
assert_contains "${log_txt}" "addRelatesTo" "link relates-to uses GraphQL addRelatesTo"
pass "link rejects security-alert, enforces sibling FIFO inversion, and applies valid links"

# ------------------------------------------------------------------------------
# 6. create-super validates slug, assigns @me, sets fields & status AFTER create
# ------------------------------------------------------------------------------
reset_state
for bad_slug in "UpperCase" "has_underscore" "-leading" "trailing-" "double--dash"; do
  rc=0
  run_ctl create-super "feat: epic" "${bad_slug}" 2>"${TMP_ROOT}/err" || rc=$?
  if (( rc == 0 )); then fail "create-super must reject slug '${bad_slug}'"; exit 1; fi
done
assert_eq "" "$(cat "${GH_LOG}")" "invalid slug must fail BEFORE calling gh"

epic_num="$(run_ctl create-super "feat: default epic" "default-epic" "Plan text" 2>"${TMP_ROOT}/err")"
assert_eq "10" "${epic_num}" "create-super prints only issue number to stdout"
log_txt="$(cat "${GH_LOG}")"
today_utc="$(date -u +%Y-%m-%d)"
assert_contains "${log_txt}" "--assignee | @me" "create-super passes --assignee @me"
assert_contains "${log_txt}" "--type | Feature" "create-super passes --type Feature"
assert_contains "${log_txt}" "fieldName=Priority" "create-super sets Priority field"
assert_contains "${log_txt}" "value=High" "create-super defaults Priority to High"
assert_contains "${log_txt}" "fieldName=Start date" "create-super sets Start date field"
assert_contains "${log_txt}" "value=${today_utc}" "create-super sets Start date to UTC today"
assert_not_contains "${log_txt}" "Target date" "create-super NEVER sets Target date"
assert_not_contains "${log_txt}" "fieldName=Effort" "create-super does NOT set Effort on create"
assert_contains "${log_txt}" "statusId=PS_TODO" "create-super sets default status Todo"
assert_log_order "gh | issue | create" "statusId=PS_TODO" "status Todo set AFTER gh issue create"
(
  cd "${WORK_DIR}"
  cur_br="$(git rev-parse --abbrev-ref HEAD)"
  assert_eq "epic/10-default-epic" "${cur_br}" "create-super checks out epic/<num>-<slug>"
)
if ! git --git-dir="${ORIGIN_GIT}" show-ref --verify --quiet "refs/heads/epic/10-default-epic"; then
  fail "create-super must push epic/10-default-epic to origin"
  exit 1
fi

# Plan-only Backlog mode: verify status Backlog set AFTER creation & assignment
reset_state
epic_num2="$(run_ctl create-super "feat: backlog epic" "backlog-epic" --status Backlog --type Bug --priority-field Urgent --relates-to 99 2>"${TMP_ROOT}/err")"
assert_eq "10" "${epic_num2}" "create-super backlog returns issue number"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "--type | Bug" "create-super honors --type Bug"
assert_contains "${log_txt}" "value=Urgent" "create-super honors --priority-field Urgent"
assert_contains "${log_txt}" "addRelatesTo" "create-super honors --relates-to"
assert_contains "${log_txt}" "statusId=PS_BACKLOG" "create-super sets Backlog status"
assert_log_order "gh | issue | create" "statusId=PS_BACKLOG" "Backlog status MUST be set AFTER gh issue create --assignee @me"
pass "create-super validates slug, assigns @me, sets Type/Priority/Start date, and sets Todo/Backlog after creation"

# ------------------------------------------------------------------------------
# 7. add-sub: parent guard, P0..Pn validation, no P0-P2 clobber, P3+ create, Priority map, links
# ------------------------------------------------------------------------------
reset_state
# Reject invalid priority labels (leading zeros, negative, malformed) BEFORE any gh call
for bad_prio in "P00" "P01" "P010" "P-1" "P" "p0" "0" "P0a"; do
  rc=0
  run_ctl add-sub 10 "${bad_prio}" "feat: bad prio" 2>"${TMP_ROOT}/err" || rc=$?
  if (( rc == 0 )); then fail "add-sub must reject invalid priority '${bad_prio}'"; exit 1; fi
  assert_contains "$(cat "${TMP_ROOT}/err")" "Invalid priority label" "add-sub error mentions invalid priority label for ${bad_prio}"
done
assert_eq "" "$(cat "${GH_LOG}")" "invalid priority labels must fail BEFORE calling gh"

# Parent missing 'wow' label -> must fail
cat <<'JSON' > "${STATE_DIR}/issue_50.json"
{"id":10050,"number":50,"state":"open","labels":[{"name":"super-issue"},{"name":"epic-esque"}]}
JSON
rc=0
run_ctl add-sub 50 P0 "feat: fail missing wow" 2>"${TMP_ROOT}/err" || rc=$?
if (( rc == 0 )); then fail "add-sub must reject parent missing 'wow' label"; exit 1; fi
assert_contains "$(cat "${TMP_ROOT}/err")" "missing required super-issue label 'wow'" "parent label guard error"

# Parent already has a parent (nested sub-issue) -> must fail
printf '1' > "${STATE_DIR}/parent_51"
rc=0
run_ctl add-sub 51 P0 "feat: fail nested" 2>"${TMP_ROOT}/err" || rc=$?
if (( rc == 0 )); then fail "add-sub must reject nested sub-issue parent"; exit 1; fi

# Valid super-issue #10
cat <<'JSON' > "${STATE_DIR}/issue_10.json"
{"id":10010,"number":10,"state":"open","labels":[{"name":"super-issue"},{"name":"epic-esque"},{"name":"wow"}]}
JSON

# P0 -> Urgent (no gh label create P0)
: > "${GH_LOG}"
sub1="$(run_ctl add-sub 10 P0 "feat: p0 work" "Body 0" 2>"${TMP_ROOT}/err")"
assert_eq "10" "${sub1}" "add-sub prints created sub-issue number"
log_txt="$(cat "${GH_LOG}")"
assert_not_contains "${log_txt}" "gh | label | create" "add-sub P0 MUST NOT clobber P0 label"
assert_contains "${log_txt}" "--assignee | @me" "add-sub passes --assignee @me"
assert_contains "${log_txt}" "--type | Task" "add-sub defaults --type Task"
assert_contains "${log_txt}" "--label | sub-issue,issue,work,P0" "add-sub applies canonical sub-issue labels"
assert_contains "${log_txt}" "repos/acme/demo/issues/10/sub_issues" "add-sub links parent via sub_issues API"
assert_contains "${log_txt}" "fieldName=Priority" "add-sub sets Priority field"
assert_contains "${log_txt}" "value=Urgent" "add-sub P0 maps to Urgent"
assert_not_contains "${log_txt}" "Target date" "add-sub NEVER sets Target date"
assert_log_order "gh | issue | create" "statusId=PS_TODO" "add-sub sets status after creation"

# P1 -> High (no gh label create P1)
: > "${GH_LOG}"
run_ctl add-sub 10 P1 "feat: p1 work" >/dev/null 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_not_contains "${log_txt}" "gh | label | create" "add-sub P1 MUST NOT clobber P1 label"
assert_contains "${log_txt}" "--label | sub-issue,issue,work,P1" "add-sub applies P1 label"
assert_contains "${log_txt}" "value=High" "add-sub P1 maps to High"

# P2 -> Medium (no gh label create P2)
: > "${GH_LOG}"
run_ctl add-sub 10 P2 "feat: p2 work" >/dev/null 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_not_contains "${log_txt}" "gh | label | create" "add-sub P2 MUST NOT clobber P2 label"
assert_contains "${log_txt}" "--label | sub-issue,issue,work,P2" "add-sub applies P2 label"
assert_contains "${log_txt}" "value=Medium" "add-sub P2 maps to Medium"

# P3 -> Low (DOES create P3 label!) + links + Backlog status
: > "${GH_LOG}"
run_ctl add-sub 10 P3 "feat: p3 work" "Body 3" \
  --blocked-by 2 --blocking 3 --relates-to 4 --status Backlog >/dev/null 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "gh | label | create | P3 | --color | 1D76DB | --description | Priority tier P3" "add-sub P3 creates dynamic P3 label"
assert_contains "${log_txt}" "value=Low" "add-sub P3 maps to Low"
assert_contains "${log_txt}" "--add-blocked-by | 2" "add-sub applies --blocked-by"
assert_contains "${log_txt}" "--add-blocking | 3" "add-sub applies --blocking"
assert_contains "${log_txt}" "addRelatesTo" "add-sub applies --relates-to"
assert_contains "${log_txt}" "statusId=PS_BACKLOG" "add-sub sets Backlog status"
assert_log_order "gh | issue | create" "statusId=PS_BACKLOG" "add-sub Backlog set AFTER creation"

# P10 -> Low (multi-digit P<n> creates dynamic P10 label!)
: > "${GH_LOG}"
run_ctl add-sub 10 P10 "feat: p10 work" >/dev/null 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "gh | label | create | P10 | --color | 1D76DB | --description | Priority tier P10" "add-sub P10 creates dynamic P10 label"
assert_contains "${log_txt}" "value=Low" "add-sub P10 maps to Low"

# P0 fallback to High when repo Priority lacks Urgent
: > "${GH_LOG}"
MOCK_CAPABILITIES_MODE="no_urgent_priority" run_ctl add-sub 10 P0 "feat: p0 fallback" >/dev/null 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "value=High" "add-sub P0 falls back to High when Urgent missing"
assert_contains "$(cat "${TMP_ROOT}/err")" "falling back to 'High' for P0" "P0 fallback emits warning"

# Pre-check sibling FIFO priority inversion BEFORE creating an issue
printf '10' > "${STATE_DIR}/parent_11"
printf '10' > "${STATE_DIR}/parent_12"
cat <<'JSON' > "${STATE_DIR}/issue_11.json"
{"id":10011,"number":11,"state":"open","created_at":"2026-12-13T01:00:00Z","labels":[{"name":"sub-issue"},{"name":"issue"},{"name":"work"},{"name":"P0"}]}
JSON
cat <<'JSON' > "${STATE_DIR}/issue_12.json"
{"id":10012,"number":12,"state":"open","created_at":"2026-12-13T01:00:05Z","labels":[{"name":"sub-issue"},{"name":"issue"},{"name":"work"},{"name":"P1"}]}
JSON
: > "${GH_LOG}"
rc=0
run_ctl add-sub 10 P0 "feat: inverted p0" --blocked-by 12 2>"${TMP_ROOT}/err" || rc=$?
if (( rc == 0 )); then fail "add-sub must reject P0 blocked-by open P1 sibling before create"; exit 1; fi
assert_not_contains "$(cat "${GH_LOG}")" "gh | issue | create" "inverted add-sub fails BEFORE gh issue create"

: > "${GH_LOG}"
rc=0
run_ctl add-sub 10 P1 "feat: inverted p1 blocking p0" --blocking 11 2>"${TMP_ROOT}/err" || rc=$?
if (( rc == 0 )); then fail "add-sub must reject P1 blocking open P0 sibling before create"; exit 1; fi
assert_not_contains "$(cat "${GH_LOG}")" "gh | issue | create" "inverted blocking add-sub fails BEFORE gh issue create"

: > "${GH_LOG}"
run_ctl add-sub 10 P1 "feat: valid p1 blocked by p0" --blocked-by 11 >/dev/null 2>"${TMP_ROOT}/err"
assert_contains "$(cat "${GH_LOG}")" "--add-blocked-by | 11" "add-sub allows P1 blocked-by open P0 sibling"
pass "add-sub guards parent, validates P0..Pn, preserves P0-P2 labels, creates P3+, maps Priorities, and links relationships"

# ------------------------------------------------------------------------------
# 8. next: multi-page --paginate global sort (>30 items across 2 pages) + blockers
# ------------------------------------------------------------------------------
reset_state
# Construct 2 pages: Page 1 has 30 items (closed P0s + invalid P00 + open P10/P1); Page 2 has 6 items including open P0 #205!
page1="["
for i in $(seq 1 30); do
  if (( i > 1 )); then page1+=","; fi
  num=$(( 100 + i ))
  if (( i <= 5 )); then
    # Closed P0 items must be ignored
    page1+='{"number":'"${num}"',"state":"closed","created_at":"2026-12-01T00:00:'"$(printf '%02d' "${i}")"'Z","labels":[{"name":"P0"}]}'
  elif (( i == 6 )); then
    # Invalid leading-zero P00 must NOT be treated as P0
    page1+='{"number":'"${num}"',"state":"open","created_at":"2026-12-01T00:00:00Z","labels":[{"name":"P00"}]}'
  elif (( i == 7 )); then
    # Open P10 with earliest timestamp must sort numerically after P0..P9
    page1+='{"number":'"${num}"',"state":"open","created_at":"2026-12-01T00:00:01Z","labels":[{"name":"P10"}]}'
  else
    page1+='{"number":'"${num}"',"state":"open","created_at":"2026-12-02T00:00:'"$(printf '%02d' "${i}")"'Z","labels":[{"name":"P1"}]}'
  fi
done
page1+="]"

page2='['
page2+='{"number":201,"state":"open","created_at":"2026-12-03T00:00:01Z","labels":[{"name":"P2"}]},'
page2+='{"number":206,"state":"open","created_at":"2026-12-03T00:00:10Z","labels":[{"name":"P0"}]},'
page2+='{"number":205,"state":"open","created_at":"2026-12-03T00:00:05Z","labels":[{"name":"P0"}]},'
page2+='{"number":207,"state":"open","created_at":"2026-12-03T00:00:05Z","labels":[{"name":"P0"}]},'
page2+='{"number":208,"state":"open","created_at":"2026-12-03T00:00:02Z","labels":[{"name":"P3"}]},'
page2+='{"number":209,"state":"open","created_at":"2026-12-01T00:00:00Z","labels":[{"name":"P1"}]}'
page2+=']'

printf '[%s,%s]\n' "${page1}" "${page2}" > "${STATE_DIR}/sub_issues_10.json"
# Multi-page blocked_by fixture (open blockers across 2 pages + 1 closed blocker)
printf '[[{"number":99,"state":"open"},{"number":98,"state":"closed"}],[{"number":100,"state":"open"}]]\n' > "${STATE_DIR}/blocked_by_205.json"

out="$(run_ctl next 10 2>"${TMP_ROOT}/err")"
err="$(cat "${TMP_ROOT}/err")"
log_txt="$(cat "${GH_LOG}")"
assert_eq "205" "${out}" "next must sort globally across 2 paginated pages (>30 items) and pick P0 #205 ahead of P1..P10"
assert_contains "${log_txt}" "--paginate | repos/acme/demo/issues/10/sub_issues?per_page=100" "next uses --paginate (without --slurp) and per_page=100"
assert_not_contains "${log_txt}" "--slurp" "next must NOT combine --slurp with --jq"
assert_contains "${err}" "open blocked_by dependencies: #99, #100" "next warns on stderr for all open blockers across pages"
assert_not_contains "${err}" "#98" "next does not warn about closed blocker #98"

# Verify numeric sort places P2 ahead of older P10 and ignores invalid P00/P01
cat <<'JSON' > "${STATE_DIR}/sub_issues_10.json"
[[{"number":301,"state":"open","created_at":"2026-12-01T00:00:00Z","labels":[{"name":"P00"}]},{"number":302,"state":"open","created_at":"2026-12-01T00:00:01Z","labels":[{"name":"P01"}]},{"number":303,"state":"open","created_at":"2026-12-01T00:00:02Z","labels":[{"name":"P10"}]},{"number":304,"state":"open","created_at":"2026-12-02T00:00:00Z","labels":[{"name":"P2"}]}]]
JSON
out="$(run_ctl next 10 2>"${TMP_ROOT}/err")"
assert_eq "304" "${out}" "next sorts P2 ahead of older P10 and ignores leading-zero P00/P01"

printf '[[]]\n' > "${STATE_DIR}/sub_issues_10.json"
out="$(run_ctl next 10 2>"${TMP_ROOT}/err")"
assert_eq "NONE" "${out}" "next prints NONE when no open sub-issues remain"
pass "next sorts globally across multi-page --paginate (>30 items) placing P0 ahead of P1..P10 and warns on multi-page open blockers"

# ------------------------------------------------------------------------------
# 9. start-sub, open-leaf-pr, complete-sub (+ rebase/squash & null planningStatuses)
# ------------------------------------------------------------------------------
reset_state
# Create epic branch first
epic_num="$(run_ctl create-super "feat: lifecycle epic" "lifecycle-epic" "Plan" 2>"${TMP_ROOT}/err")"
assert_eq "10" "${epic_num}" "lifecycle epic created"

# Queue has #11 (P0) and #12 (P1)
cat <<'JSON' > "${STATE_DIR}/sub_issues_10.json"
[[{"number":11,"state":"open","created_at":"2026-12-13T01:00:00Z","labels":[{"name":"P0"}]},{"number":12,"state":"open","created_at":"2026-12-13T01:00:05Z","labels":[{"name":"P1"}]}]]
JSON

# start-sub rejects non-head #12
rc=0
run_ctl start-sub 10 12 "second-item" 2>"${TMP_ROOT}/err" || rc=$?
if (( rc == 0 )); then fail "start-sub must reject non-head-of-queue #12"; exit 1; fi

# start-sub rejects open blocker on #11
printf '[[{"number":77,"state":"open"}]]\n' > "${STATE_DIR}/blocked_by_11.json"
rc=0
run_ctl start-sub 10 11 "first-item" 2>"${TMP_ROOT}/err" || rc=$?
if (( rc == 0 )); then fail "start-sub must reject blocked head #11"; exit 1; fi
rm -f "${STATE_DIR}/blocked_by_11.json"

# Valid start-sub on #11 (also test fallback when gh issue develop fails)
: > "${GH_LOG}"
printf 'Todo' > "${STATE_DIR}/status_10"
MOCK_DEVELOP_FAIL=1 run_ctl start-sub 10 11 "first-item" 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
(
  cd "${WORK_DIR}"
  assert_eq "issue/11-first-item" "$(git rev-parse --abbrev-ref HEAD)" "start-sub checks out issue/11-first-item via fallback"
)
assert_contains "${log_txt}" "repos/acme/demo/issues/10/assignees" "start-sub assigns @me to super-issue"
assert_contains "${log_txt}" "repos/acme/demo/issues/11/assignees" "start-sub assigns @me to sub-issue"
assert_contains "${log_txt}" "issueId=ISSUE_NODE_10 | -f | statusId=PS_INPROG" "start-sub transitions super-issue Todo->In progress"
assert_contains "${log_txt}" "issueId=ISSUE_NODE_11 | -f | statusId=PS_INPROG" "start-sub transitions sub-issue to In progress"

# Commit a change and run open-leaf-pr
(
  cd "${WORK_DIR}"
  printf 'leaf change\n' > feature.txt
  git add feature.txt
  git commit -m "feat(core): implement first item (#11)" >/dev/null 2>&1
)

# Reject open-leaf-pr when checked out on wrong branch (epic/* instead of issue/11-*)
(
  cd "${WORK_DIR}"
  git checkout "epic/10-lifecycle-epic" >/dev/null 2>&1
)
rc=0
run_ctl open-leaf-pr 10 11 "feat(core): wrong branch (#11)" 2>/dev/null || rc=$?
if (( rc == 0 )); then fail "open-leaf-pr must reject non-issue/<sub_num>-<slug> branch"; exit 1; fi
(
  cd "${WORK_DIR}"
  git checkout "issue/11-first-item" >/dev/null 2>&1
)

# Reject bad title (missing (#11))
rc=0
run_ctl open-leaf-pr 10 11 "feat(core): missing number" 2>/dev/null || rc=$?
if (( rc == 0 )); then fail "open-leaf-pr must reject title without (#11)"; exit 1; fi

: > "${GH_LOG}"
pr_num="$(run_ctl open-leaf-pr 10 11 "feat(core): implement first item (#11)" "Details" 2>"${TMP_ROOT}/err")"
assert_eq "101" "${pr_num}" "open-leaf-pr prints PR number to stdout"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "--base | epic/10-lifecycle-epic" "open-leaf-pr targets epic branch"
assert_contains "${log_txt}" "--assignee | @me" "open-leaf-pr assigns @me"
assert_contains "${log_txt}" "Super-Issue: #10\\nImplements #11" "open-leaf-pr prepends required body refs"
assert_contains "${log_txt}" "addCloseIssueReferences" "open-leaf-pr links Development sidebar immediately"
assert_contains "${log_txt}" "statusId=PS_INREV" "open-leaf-pr transitions sub-issue to In review"

# Test draft leaf PR sets In progress instead of In review
: > "${GH_LOG}"
draft_pr="$(run_ctl open-leaf-pr 10 11 "feat(core): draft item (#11)" --draft 2>"${TMP_ROOT}/err")"
assert_eq "102" "${draft_pr}" "open-leaf-pr --draft returns PR number"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "--draft" "open-leaf-pr passes --draft"
assert_contains "${log_txt}" "statusId=PS_INPROG" "draft leaf PR sets In progress"
assert_not_contains "${log_txt}" "statusId=PS_INREV" "draft leaf PR does not set In review"

# complete-sub rejects dirty working tree BEFORE merging
printf 'dirty\n' > "${WORK_DIR}/untracked.tmp"
: > "${GH_LOG}"
rc=0
run_ctl complete-sub 10 11 101 2>"${TMP_ROOT}/err" || rc=$?
if (( rc == 0 )); then fail "complete-sub must reject dirty working tree before merge"; exit 1; fi
assert_not_contains "$(cat "${GH_LOG}")" "gh | pr | merge" "dirty complete-sub fails BEFORE gh pr merge"
rm -f "${WORK_DIR}/untracked.tmp"

# complete-sub with default rebase merge, --effort Medium, and check registration retry!
: > "${GH_LOG}"
printf '1' > "${STATE_DIR}/checks_retry_101"
run_ctl complete-sub 10 11 101 --effort Medium 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "repos/acme/demo/issues/101/assignees" "complete-sub assigns @me to PR"
assert_contains "${log_txt}" "gh | pr | checks | 101 | --watch" "complete-sub watches checks"
assert_contains "${log_txt}" "gh | pr | merge | 101 | --rebase | --delete-branch" "complete-sub defaults to --rebase"
assert_contains "${log_txt}" "addCloseIssueReferences" "complete-sub ensures Development link before merge"
assert_contains "${log_txt}" "closedByPullRequestsReferences(first: 20, includeClosedPrs: true)" "complete-sub verifies Development link after merge"
assert_contains "${log_txt}" "fieldName=Effort | -f | value=Medium" "complete-sub sets post-completion Effort"
assert_contains "${log_txt}" "statusId=PS_DONE" "complete-sub transitions sub-issue to Done"
assert_not_contains "${log_txt}" "/comments" "complete-sub makes zero comment calls when EPIC_COMPUTE_COST is unset"
assert_not_contains "${log_txt}" "gh | issue | comment" "complete-sub posts zero cost comments by default"
assert_log_order "addCloseIssueReferences" "gh | pr | merge | 101" "addCloseIssueReferences runs BEFORE merge"
assert_log_order "gh | pr | merge | 101" "statusId=PS_DONE" "Done runs AFTER merge"
assert_log_order "addCloseIssueReferences" "statusId=PS_DONE" "addCloseIssueReferences runs BEFORE Done"

# complete-sub graceful fallback when planningStatuses is null + explicit --merge-method squash override
: > "${GH_LOG}"
MOCK_CAPABILITIES_MODE="null_planning_statuses" run_ctl complete-sub 10 11 101 --merge-method squash 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "gh | pr | merge | 101 | --squash | --delete-branch" "complete-sub supports explicit --merge-method squash"
assert_contains "${log_txt}" "gh | issue | close | 11 | --reason | completed" "complete-sub falls back to gh issue close when planningStatuses is null"
pass "start-sub, open-leaf-pr, and complete-sub enforce lifecycle, Dev linking, default rebase + squash override, Effort, and null-status fallback"

# ------------------------------------------------------------------------------
# 10. open-final-pr & complete-epic
# ------------------------------------------------------------------------------
# Fails while sub-issues remain open
rc=0
run_ctl open-final-pr 10 "feat: finish lifecycle epic (#10)" 2>"${TMP_ROOT}/err" || rc=$?
if (( rc == 0 )); then fail "open-final-pr must fail when open sub-issues remain"; exit 1; fi

# Mark queue empty -> succeeds
printf '[[]]\n' > "${STATE_DIR}/sub_issues_10.json"
# open-final-pr --draft (omitted body AND explicit "" body): passes --draft and does NOT set In review
: > "${GH_LOG}"
draft_final_1="$(run_ctl open-final-pr 10 "feat: draft final omitted body (#10)" --draft 2>"${TMP_ROOT}/err")"
assert_eq "103" "${draft_final_1}" "open-final-pr --draft (omitted body) prints PR number"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "--draft" "open-final-pr --draft passes --draft (omitted body)"
assert_contains "${log_txt}" "Super-Issue: #10\\nCloses #10" "open-final-pr --draft (omitted body) adds refs"
assert_not_contains "${log_txt}" "statusId=PS_INREV" "open-final-pr --draft does NOT set In review"

: > "${GH_LOG}"
draft_final_2="$(run_ctl open-final-pr 10 "feat: draft final empty body (#10)" "" --draft 2>"${TMP_ROOT}/err")"
assert_eq "104" "${draft_final_2}" "open-final-pr --draft (empty body) prints PR number"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "--draft" "open-final-pr --draft passes --draft (empty body)"
assert_contains "${log_txt}" "Super-Issue: #10\\nCloses #10" "open-final-pr --draft (empty body) adds refs"
assert_not_contains "${log_txt}" "statusId=PS_INREV" "open-final-pr --draft (empty body) does NOT set In review"

: > "${GH_LOG}"
final_pr="$(run_ctl open-final-pr 10 "feat: finish lifecycle epic (#10)" "Summary" 2>"${TMP_ROOT}/err")"
assert_eq "105" "${final_pr}" "open-final-pr prints PR number"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "--base | main" "open-final-pr targets default branch"
assert_contains "${log_txt}" "--head | epic/10-lifecycle-epic" "open-final-pr uses epic branch"
assert_contains "${log_txt}" "--assignee | @me" "open-final-pr assigns @me"
assert_contains "${log_txt}" "Super-Issue: #10\\nCloses #10" "open-final-pr prepends Super-Issue and Closes refs"
assert_contains "${log_txt}" "addCloseIssueReferences" "open-final-pr links Development sidebar"
assert_contains "${log_txt}" "statusId=PS_INREV" "open-final-pr transitions super-issue to In review"

# Default complete-epic uses --rebase
: > "${GH_LOG}"
run_ctl complete-epic 10 105 --effort High 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "repos/acme/demo/issues/105/assignees" "complete-epic assigns @me to PR"
assert_contains "${log_txt}" "gh | pr | merge | 105 | --rebase | --delete-branch" "complete-epic defaults to --rebase"
assert_contains "${log_txt}" "fieldName=Effort | -f | value=High" "complete-epic sets rollup Effort"
assert_contains "${log_txt}" "statusId=PS_DONE" "complete-epic transitions super-issue to Done"
assert_not_contains "${log_txt}" "gh | issue | comment" "complete-epic posts zero cost comments by default"
assert_log_order "gh | pr | merge | 105" "closedByPullRequestsReferences(first: 20, includeClosedPrs: true)" "complete-epic verifies Dev link right after merge"
assert_log_order "closedByPullRequestsReferences(first: 20, includeClosedPrs: true)" "fieldName=Effort" "complete-epic verifies Dev link BEFORE set-effort"
assert_log_order "addCloseIssueReferences" "statusId=PS_DONE" "complete-epic links Dev BEFORE Done"

# Explicit --merge-method squash override on complete-epic
: > "${GH_LOG}"
run_ctl complete-epic 10 105 --merge-method squash 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "gh | pr | merge | 105 | --squash | --delete-branch" "complete-epic supports explicit --merge-method squash"
pass "open-final-pr and complete-epic complete full super-issue integration lifecycle (default rebase + squash override)"

# ------------------------------------------------------------------------------
# 11. Atomic helpers (assign-self, set-type, set-status, link-dev)
# ------------------------------------------------------------------------------
reset_state
run_ctl assign-self 42 2>"${TMP_ROOT}/err"
run_ctl set-type 42 Bug 2>"${TMP_ROOT}/err"
run_ctl set-status 42 "In review" 2>"${TMP_ROOT}/err"
run_ctl link-dev 42 105 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "gh | api | -X | POST | repos/acme/demo/issues/42/assignees | -f | assignees[]=tester" "assign-self posts login to assignees endpoint"
assert_contains "${log_txt}" "gh | issue | edit | 42 | --type | Bug" "set-type edits issue type"
assert_contains "${log_txt}" "statusId=PS_INREV" "set-status mutates planningStatus"
assert_contains "${log_txt}" "addCloseIssueReferences" "link-dev invokes addCloseIssueReferences"

# set-status Duplicate fallback uses --reason duplicate when planningStatuses is null
: > "${GH_LOG}"
MOCK_CAPABILITIES_MODE="null_planning_statuses" run_ctl set-status 42 "Duplicate" 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "gh | issue | close | 42 | --reason | duplicate" "set-status Duplicate falls back to --reason duplicate"
pass "atomic helpers assign-self, set-type, set-status, and link-dev work cleanly"

# ------------------------------------------------------------------------------
# 12. Native Issue Fields auto-enablement (bootstrap-fields & preflight --ensure-fields)
# ------------------------------------------------------------------------------
reset_state
# Missing all 3 canonical fields -> creates Priority, Effort, Start date (NEVER Target date!)
out="$(MOCK_OWNER_FIELDS_MODE="missing_all" run_ctl bootstrap-fields 2>"${TMP_ROOT}/err")"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${out}" "OK: Native Issue Fields bootstrap complete" "bootstrap-fields stdout confirmation"
assert_contains "${log_txt}" "ownerId=O_ORG_1" "bootstrap-fields passes repository owner node ID"
assert_contains "${log_txt}" 'name: "Priority"' "bootstrap-fields creates Priority"
assert_contains "${log_txt}" 'name: "Urgent", color: PINK, priority: 1' "Priority includes Urgent/PINK/1"
assert_contains "${log_txt}" 'name: "Effort"' "bootstrap-fields creates Effort"
assert_contains "${log_txt}" 'name: "Start date"' "bootstrap-fields creates Start date"
assert_contains "${log_txt}" "dataType: DATE" "Start date uses DATE dataType"
assert_contains "${log_txt}" "visibility: RESTRICTED" "created fields use RESTRICTED visibility"
assert_not_contains "${log_txt}" "Target date" "bootstrap-fields NEVER creates Target date"

# Partial (Priority already exists) -> creates ONLY Effort and Start date
: > "${GH_LOG}"
MOCK_OWNER_FIELDS_MODE="partial" run_ctl bootstrap-fields >/dev/null 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_not_contains "${log_txt}" 'name: "Priority"' "bootstrap-fields skips existing Priority"
assert_contains "${log_txt}" 'name: "Effort"' "bootstrap-fields creates missing Effort"
assert_contains "${log_txt}" 'name: "Start date"' "bootstrap-fields creates missing Start date"
assert_not_contains "${log_txt}" "Target date" "partial bootstrap-fields NEVER creates Target date"

# All present -> zero createIssueField calls
: > "${GH_LOG}"
MOCK_OWNER_FIELDS_MODE="all_present" run_ctl bootstrap-fields >/dev/null 2>"${TMP_ROOT}/err"
assert_not_contains "$(cat "${GH_LOG}")" "createIssueField" "all_present bootstrap-fields makes zero createIssueField mutations"

# 403 scope error on Organization owner -> actionable admin:org guidance & non-zero exit
: > "${GH_LOG}"
rc=0
MOCK_OWNER_FIELDS_MODE="missing_all" MOCK_CREATE_FIELD_ERROR=1 run_ctl bootstrap-fields >/dev/null 2>"${TMP_ROOT}/err" || rc=$?
err="$(cat "${TMP_ROOT}/err")"
if (( rc == 0 )); then fail "bootstrap-fields must exit non-zero on hard 403 auth failure"; exit 1; fi
assert_contains "${err}" "gh auth refresh -s admin:org" "Org 403 error guides user to admin:org scope"
assert_contains "${err}" "Settings -> Planning -> Issue fields" "Org 403 error includes GitHub UI fallback path"

# 403 scope error on User owner -> actionable user scope guidance & non-zero exit
rc=0
MOCK_OWNER_FIELDS_MODE="user_owner" MOCK_CREATE_FIELD_ERROR=1 run_ctl bootstrap-fields >/dev/null 2>"${TMP_ROOT}/err" || rc=$?
err="$(cat "${TMP_ROOT}/err")"
if (( rc == 0 )); then fail "bootstrap-fields on User owner must exit non-zero on hard 403 auth failure"; exit 1; fi
assert_contains "${err}" "gh auth refresh -s user" "User 403 error guides user to user scope"

# bootstrap-fields --best-effort on 403 -> warns clearly and exits 0
MOCK_OWNER_FIELDS_MODE="missing_all" MOCK_CREATE_FIELD_ERROR=1 run_ctl bootstrap-fields --best-effort >/dev/null 2>"${TMP_ROOT}/err"
assert_contains "$(cat "${TMP_ROOT}/err")" "gh auth refresh -s admin:org" "best-effort warns on 403 and exits 0"

# preflight --ensure-fields with 403 -> warns and completes preflight cleanly (exit 0)
: > "${GH_LOG}"
out="$(MOCK_OWNER_FIELDS_MODE="missing_all" MOCK_CREATE_FIELD_ERROR=1 run_ctl preflight --ensure-fields 2>"${TMP_ROOT}/err")"
err="$(cat "${TMP_ROOT}/err")"
assert_contains "${out}" "OK: Preflight passed" "preflight --ensure-fields succeeds even when createIssueField returns 403"
assert_contains "${err}" "gh auth refresh -s admin:org" "preflight --ensure-fields emits scope warning"

# preflight triggered via EPIC_AUTO_ENABLE_FIELDS=true
: > "${GH_LOG}"
EPIC_AUTO_ENABLE_FIELDS="true" MOCK_OWNER_FIELDS_MODE="partial" run_ctl preflight >/dev/null 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" 'name: "Effort"' "EPIC_AUTO_ENABLE_FIELDS=true triggers field bootstrap in preflight"
assert_contains "${log_txt}" 'name: "Start date"' "EPIC_AUTO_ENABLE_FIELDS=true creates Start date"
pass "bootstrap-fields and preflight --ensure-fields create only missing canonical fields and handle 403 gracefully"

# ------------------------------------------------------------------------------
# 13. Projects v2 fallback (discovery, explicit override, ID-based edits, scope guard)
# ------------------------------------------------------------------------------
reset_state
# Auto-pick single open linked project #5 (ignoring closed project #1)
MOCK_CAPABILITIES_MODE="empty_caps" MOCK_PROJECTS_MODE="single_open" MOCK_OAUTH_SCOPES="repo, read:org, project" \
  run_ctl set-field 10 "Priority" "High" 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "gh | project | item-add | 5 | --owner | acme | --url | https://github.com/acme/demo/issues/10 | --format | json | --jq | .id" "Projects v2 fallback adds issue idempotently"
assert_contains "${log_txt}" "gh | project | item-edit | --id | PVTI_ITEM_42 | --project-id | PVT_5 | --field-id | PVTF_PRIO | --single-select-option-id | OPT_PR_HIGH" "Projects v2 fallback uses ID-based Single-Select edit for Priority"

# Date field Start date via Projects v2 fallback
: > "${GH_LOG}"
MOCK_CAPABILITIES_MODE="empty_caps" MOCK_PROJECTS_MODE="single_open" \
  run_ctl set-field 10 "Start date" "2026-12-13" 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "gh | project | item-edit | --id | PVTI_ITEM_42 | --project-id | PVT_5 | --field-id | PVTF_START | --date | 2026-12-13" "Projects v2 fallback sets Date field Start date"

# Effort -> Estimate fallback in Projects v2
: > "${GH_LOG}"
MOCK_CAPABILITIES_MODE="empty_caps" MOCK_PROJECTS_MODE="single_open" \
  run_ctl set-effort 10 "Medium" 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "gh | project | item-edit | --id | PVTI_ITEM_42 | --project-id | PVT_5 | --field-id | PVTF_EST | --single-select-option-id | OPT_ES_MED" "Projects v2 set-effort falls back from Effort to Estimate"

# Case-insensitive Status matching ('In progress' -> 'In Progress') without closing issue
: > "${GH_LOG}"
MOCK_CAPABILITIES_MODE="empty_caps" MOCK_PROJECTS_MODE="single_open" \
  run_ctl set-status 10 "In progress" 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "--field-id | PVTF_STATUS | --single-select-option-id | OPT_ST_INPROG" "Projects v2 Status matches In progress -> In Progress case-insensitively"
assert_not_contains "${log_txt}" "gh | issue | close" "open status In progress must not close issue"

# Closed status Done updates Project v2 Status AND STILL closes issue via gh issue close!
: > "${GH_LOG}"
MOCK_CAPABILITIES_MODE="empty_caps" MOCK_PROJECTS_MODE="single_open" \
  run_ctl set-status 10 "Done" 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "--field-id | PVTF_STATUS | --single-select-option-id | OPT_ST_DONE" "Projects v2 Status updated to Done"
assert_contains "${log_txt}" "gh | issue | close | 10 | --reason | completed" "Done still runs gh issue close even after Projects v2 Status update"

# Normalized Target date block still blocks even when Project v2 has a Target date field!
: > "${GH_LOG}"
rc=0
MOCK_CAPABILITIES_MODE="empty_caps" MOCK_PROJECTS_MODE="single_open" \
  run_ctl set-field 10 "Target_Date" "2026-12-31" 2>"${TMP_ROOT}/err" || rc=$?
if (( rc == 0 )); then fail "Projects v2 fallback must STILL block Target date"; exit 1; fi
assert_eq "" "$(cat "${GH_LOG}")" "Target date rejected before any Projects v2 gh calls"

# Ambiguous multi_open projects without EPIC_PROJECT_NUMBER -> warns and skips
: > "${GH_LOG}"
MOCK_CAPABILITIES_MODE="empty_caps" MOCK_PROJECTS_MODE="multi_open" \
  run_ctl set-effort 10 "High" 2>"${TMP_ROOT}/err"
err="$(cat "${TMP_ROOT}/err")"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${err}" "EPIC_PROJECT_NUMBER" "multiple open projects warns to set EPIC_PROJECT_NUMBER"
assert_not_contains "${log_txt}" "gh | project | item-add" "ambiguous projects skips item-add"

# Explicit EPIC_PROJECT_NUMBER=7 picks project #7 from multi_open
: > "${GH_LOG}"
MOCK_CAPABILITIES_MODE="empty_caps" MOCK_PROJECTS_MODE="multi_open" EPIC_PROJECT_NUMBER=7 \
  run_ctl set-effort 10 "High" 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "gh | project | item-add | 7 | --owner | acme" "explicit EPIC_PROJECT_NUMBER=7 selects project #7"
assert_contains "${log_txt}" "--project-id | PVT_7 | --field-id | PVTF_EFF7 | --single-select-option-id | OPT_E7_HIGH" "explicit project #7 updates Effort"

# Explicit EPIC_PROJECT_NUMBER=99 + EPIC_PROJECT_OWNER=customorg (not linked in repo.projectsV2) -> owner lookup
: > "${GH_LOG}"
MOCK_CAPABILITIES_MODE="empty_caps" MOCK_PROJECTS_MODE="none" EPIC_PROJECT_NUMBER=99 EPIC_PROJECT_OWNER="customorg" \
  run_ctl set-field 10 "Priority" "High" 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "gh | project | item-add | 99 | --owner | customorg" "explicit EPIC_PROJECT_OWNER lookup works for unlinked project"
assert_contains "${log_txt}" "--project-id | PVT_99 | --field-id | PVTF_PRIO99 | --single-select-option-id | OPT_PR99_HIGH" "owner lookup edits field on project #99"

# Classic token with read:project (lacking project write scope) -> warns cleanly and skips!
: > "${GH_LOG}"
MOCK_CAPABILITIES_MODE="empty_caps" MOCK_PROJECTS_MODE="single_open" MOCK_OAUTH_SCOPES="repo, read:org, read:project" \
  run_ctl set-field 10 "Priority" "High" 2>"${TMP_ROOT}/err"
err="$(cat "${TMP_ROOT}/err")"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${err}" "gh auth refresh -s project" "read:project-only token emits refresh -s project warning"
assert_not_contains "${log_txt}" "gh | project | item-add" "missing project write scope skips item-add"

# Fine-grained/headerless token hitting GraphQL INSUFFICIENT_SCOPES -> warns cleanly and skips!
: > "${GH_LOG}"
MOCK_CAPABILITIES_MODE="empty_caps" MOCK_PROJECTS_MODE="scope_error" \
  run_ctl set-field 10 "Priority" "High" 2>"${TMP_ROOT}/err"
err="$(cat "${TMP_ROOT}/err")"
assert_contains "${err}" "gh auth refresh -s project" "GraphQL INSUFFICIENT_SCOPES emits refresh -s project warning"

# Fine-grained/headerless token failing on item-add write scope -> warns cleanly and skips!
: > "${GH_LOG}"
MOCK_CAPABILITIES_MODE="empty_caps" MOCK_PROJECTS_MODE="single_open" MOCK_PROJECT_WRITE_ERROR=1 \
  run_ctl set-field 10 "Priority" "High" 2>"${TMP_ROOT}/err"
err="$(cat "${TMP_ROOT}/err")"
assert_contains "${err}" "gh auth refresh -s project" "item-add write scope failure emits refresh -s project warning"
pass "Projects v2 fallback handles discovery, explicit overrides, ID-based edits, scope checks, Target date block, and closed-status close"

# ------------------------------------------------------------------------------
# 14. Opt-in EPIC_COMPUTE_COST & record-cost (strictly separate from Effort)
# ------------------------------------------------------------------------------
reset_state
# Create epic branch for complete-sub/complete-epic tests
run_ctl create-super "feat: cost epic" "cost-epic" "Plan" >/dev/null 2>"${TMP_ROOT}/err"

# Helper fixtures
CCUSAGE_BIN="${TMP_ROOT}/ccusage_bin"
mkdir -p "${CCUSAGE_BIN}"
cat <<'EOF' > "${CCUSAGE_BIN}/ccusage"
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${MOCK_STATE_DIR}/ccusage.log"
if [[ "$*" == *"session --id sess-xyz"* ]]; then
  cat <<'JSON'
{"sessionId":"sess-xyz","totalCost":1.2345,"inputTokens":12000,"outputTokens":3400,"cacheCreationTokens":5000,"cacheReadTokens":80000,"totalTokens":100400,"modelsUsed":["claude-sonnet-4-20250514"]}
JSON
else
  cat <<'JSON'
{"daily":[{"date":"2026-12-13","modelsUsed":["claude-opus-4"]}],"totals":{"inputTokens":10000,"outputTokens":2000,"cacheCreationTokens":1000,"cacheReadTokens":50000,"totalTokens":63000,"totalCost":0.85}}
JSON
fi
EOF
chmod +x "${CCUSAGE_BIN}/ccusage"

# 14a. Disabled by default (unset / 0 / off / false) -> ZERO telemetry calls or comments!
for off_val in "" "0" "off" "false" "FALSE"; do
  : > "${GH_LOG}"
  rm -f "${STATE_DIR}/ccusage.log" "${STATE_DIR}/last_comment_post_11.md"
  EPIC_COMPUTE_COST="${off_val}" PATH="${CCUSAGE_BIN}:${PATH}" \
    run_ctl complete-sub 10 11 101 2>"${TMP_ROOT}/err"
  log_txt="$(cat "${GH_LOG}")"
  assert_not_contains "${log_txt}" "gh | issue | comment" "EPIC_COMPUTE_COST='${off_val}' posts zero comments"
  assert_not_contains "${log_txt}" "/comments" "EPIC_COMPUTE_COST='${off_val}' makes zero comments API calls"
  if [[ -f "${STATE_DIR}/ccusage.log" ]]; then
    fail "EPIC_COMPUTE_COST='${off_val}' must NOT invoke ccusage"
    exit 1
  fi
done

# 14b. ccusage session via PATH + EPIC_COMPUTE_COST_SESSION (and ZERO Effort mutation!)
: > "${GH_LOG}"
rm -f "${STATE_DIR}/ccusage.log" "${STATE_DIR}/last_comment_post_11.md"
EPIC_COMPUTE_COST="ccusage" EPIC_COMPUTE_COST_SESSION="sess-xyz" PATH="${CCUSAGE_BIN}:${PATH}" \
  run_ctl record-cost 11 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
cc_args="$(cat "${STATE_DIR}/ccusage.log")"
posted_md="$(cat "${STATE_DIR}/last_comment_post_11.md")"
assert_contains "${cc_args}" "session --id sess-xyz --json --offline" "record-cost invokes ccusage session --id with --json --offline"
assert_contains "${posted_md}" "<!-- github-epic:compute-cost -->" "cost comment starts with idempotent marker"
assert_contains "${posted_md}" "\`ccusage\`" "cost comment reports ccusage source"
assert_contains "${posted_md}" "\`\$1.2345\`" "cost comment formats USD cost"
assert_contains "${posted_md}" "\`100,400\`" "cost comment formats total tokens"
assert_contains "${posted_md}" "\`claude-sonnet-4-20250514\`" "cost comment includes model"
assert_contains "${posted_md}" "\`sess-xyz\`" "cost comment includes session ID"
assert_contains "${posted_md}" "Separate from GitHub's engineering Effort field" "cost comment notes separation from Effort"
assert_not_contains "${log_txt}" "updateIssue(" "record-cost NEVER mutates native Effort field"

# 14c. ccusage daily fallback when EPIC_COMPUTE_COST_SESSION is unset
rm -f "${STATE_DIR}/ccusage.log" "${STATE_DIR}/last_comment_post_12.md"
PATH="${CCUSAGE_BIN}:${PATH}" run_ctl record-cost 12 --source ccusage 2>"${TMP_ROOT}/err"
assert_contains "$(cat "${STATE_DIR}/ccusage.log")" "daily --json --offline" "ccusage falls back to daily --json --offline"
assert_contains "$(cat "${STATE_DIR}/last_comment_post_12.md")" "\`\$0.8500\`" "ccusage daily totals parsed cleanly"
assert_contains "$(cat "${STATE_DIR}/last_comment_post_12.md")" "\`claude-opus-4\`" "ccusage daily collects modelsUsed"

# 14d. OpenTelemetry OTLP ExportMetricsServiceRequest JSON via EPIC_COMPUTE_COST=otel + EPIC_COMPUTE_COST_FILE
OTLP_FILE="${TMP_ROOT}/otlp_metrics.json"
cat <<'JSON' > "${OTLP_FILE}"
{
  "resourceMetrics": [
    {
      "resource": {
        "attributes": [
          {"key": "session.id", "value": {"stringValue": "otel-sess-9"}}
        ]
      },
      "scopeMetrics": [
        {
          "metrics": [
            {
              "name": "claude_code.cost.usage",
              "sum": {
                "dataPoints": [
                  {
                    "asDouble": 0.425,
                    "attributes": [
                      {"key": "gen_ai.request.model", "value": {"stringValue": "claude-sonnet-4"}}
                    ]
                  }
                ]
              }
            },
            {
              "name": "claude_code.token.usage",
              "sum": {
                "dataPoints": [
                  {
                    "asInt": "1500",
                    "attributes": [
                      {"key": "type", "value": {"stringValue": "input"}},
                      {"key": "gen_ai.request.model", "value": {"stringValue": "claude-sonnet-4"}}
                    ]
                  },
                  {
                    "asInt": "500",
                    "attributes": [
                      {"key": "type", "value": {"stringValue": "output"}},
                      {"key": "gen_ai.request.model", "value": {"stringValue": "claude-sonnet-4"}}
                    ]
                  },
                  {
                    "asInt": "8000",
                    "attributes": [
                      {"key": "token_type", "value": {"stringValue": "cacheRead"}}
                    ]
                  }
                ]
              }
            },
            {
              "name": "gemini_cli.token.usage",
              "sum": {
                "dataPoints": [
                  {
                    "asInt": "200",
                    "attributes": [
                      {"key": "type", "value": {"stringValue": "output"}},
                      {"key": "model", "value": {"stringValue": "gemini-2.5-pro"}}
                    ]
                  }
                ]
              }
            }
          ]
        }
      ]
    }
  ]
}
JSON
: > "${GH_LOG}"
rm -f "${STATE_DIR}/last_comment_post_13.md"
EPIC_COMPUTE_COST="otel" EPIC_COMPUTE_COST_FILE="${OTLP_FILE}" run_ctl record-cost 13 2>"${TMP_ROOT}/err"
posted_md="$(cat "${STATE_DIR}/last_comment_post_13.md")"
assert_contains "${posted_md}" "\`otel\`" "OTLP comment reports otel source"
assert_contains "${posted_md}" "\`\$0.4250\`" "OTLP comment extracts claude_code.cost.usage"
assert_contains "${posted_md}" "\`1,500\`" "OTLP comment extracts input tokens"
assert_contains "${posted_md}" "\`700\`" "OTLP comment sums output tokens across claude_code + gemini_cli"
assert_contains "${posted_md}" "\`8,000\`" "OTLP comment extracts cacheRead tokens"
assert_contains "${posted_md}" "\`10,200\`" "OTLP comment calculates total tokens"
assert_contains "${posted_md}" "\`claude-sonnet-4\`" "OTLP comment extracts gen_ai.request.model"
assert_contains "${posted_md}" "\`gemini-2.5-pro\`" "OTLP comment extracts gemini model"
assert_contains "${posted_md}" "\`otel-sess-9\`" "OTLP comment extracts session.id"
assert_not_contains "$(cat "${GH_LOG}")" "updateIssue(" "OTLP record-cost NEVER mutates Effort"

# 14e. complete-sub with EPIC_COMPUTE_COST=1 + EPIC_COMPUTE_COST_CMD (verifies exported env vars & Effort separation)
: > "${GH_LOG}"
rm -f "${STATE_DIR}/last_comment_post_11.md"
# shellcheck disable=SC2016
EPIC_COMPUTE_COST="1" \
EPIC_COMPUTE_COST_CMD='printf "{\"source\":\"custom-hook\",\"cost_usd\":0.33,\"input_tokens\":400,\"output_tokens\":100,\"notes\":\"issue=%s super=%s pr=%s repo=%s\"}" "$EPIC_ISSUE_NUM" "$EPIC_SUPER_NUM" "$EPIC_PR_NUM" "$EPIC_REPO"' \
  run_ctl complete-sub 10 11 101 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
posted_md="$(cat "${STATE_DIR}/last_comment_post_11.md")"
assert_contains "${posted_md}" "\`custom-hook\`" "EPIC_COMPUTE_COST_CMD normalized JSON parsed"
assert_contains "${posted_md}" "\`\$0.3300\`" "EPIC_COMPUTE_COST_CMD cost_usd formatted"
assert_contains "${posted_md}" "\`500\`" "EPIC_COMPUTE_COST_CMD auto-sums total tokens"
assert_contains "${posted_md}" "issue=11 super=10 pr=101 repo=acme/demo" "EPIC_COMPUTE_COST_CMD receives EPIC_* env vars"
assert_not_contains "${log_txt}" "fieldName=Effort" "complete-sub with EPIC_COMPUTE_COST=1 and no --effort NEVER sets Effort"

# 14f. Plain /stats text via --cost-text + idempotent PATCH update taking LAST marker comment ID!
cat <<'JSON' > "${STATE_DIR}/comments_11.json"
[[{"id":501,"body":"Regular review note"},{"id":502,"body":"<!-- github-epic:compute-cost -->\nOlder table"}],[{"id":509,"body":"<!-- github-epic:compute-cost -->\nLatest table"},{"id":510,"body":"Another user comment"}]]
JSON
: > "${GH_LOG}"
rm -f "${STATE_DIR}/last_comment_post_11.md" "${STATE_DIR}/last_comment_patch_509.md"
run_ctl record-cost 11 --cost-text $'Session cost: $0.19\nTokens: 4.2k in / 1.1k out' 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
patched_md="$(cat "${STATE_DIR}/last_comment_patch_509.md")"
assert_contains "${log_txt}" "gh | api | -X | PATCH | repos/acme/demo/issues/comments/509" "existing marker comment updates LAST matching comment ID via PATCH"
assert_not_contains "${log_txt}" "gh | issue | comment" "idempotent update does NOT create duplicate comment or use --edit-last"
assert_contains "${patched_md}" "<!-- github-epic:compute-cost -->" "patched comment retains idempotent marker"
assert_contains "${patched_md}" "Session cost: \$0.19" "patched comment preserves raw /stats text"
assert_contains "${patched_md}" "Separate from GitHub's engineering Effort field" "plain-text comment notes Effort separation"

# 14g. Stdin --cost-json - with Claude hook JSON + Effort kept strictly independent on complete-epic
: > "${GH_LOG}"
rm -f "${STATE_DIR}/last_comment_post_10.md"
printf '{"session_id":"claude-hook-7","model":{"id":"claude-opus-4"},"cost":{"total_cost_usd":2.5,"total_duration_ms":65000},"context_window":{"total_input_tokens":9000,"total_output_tokens":3000}}\n' \
  | run_ctl complete-epic 10 105 --effort Low --cost-json - 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
posted_md="$(cat "${STATE_DIR}/last_comment_post_10.md")"
assert_contains "${log_txt}" "fieldName=Effort | -f | value=Low" "complete-epic sets explicit --effort Low independently"
assert_contains "${posted_md}" "\`\$2.5000\`" "complete-epic --cost-json - reads stdin Claude hook JSON"
assert_contains "${posted_md}" "\`12,000\`" "Claude hook JSON computes total tokens"
assert_contains "${posted_md}" "\`1m 5.0s\`" "Claude hook JSON formats duration_ms"

# 14h. Missing telemetry with EPIC_COMPUTE_COST=auto warns cleanly and NEVER fails complete-epic
: > "${GH_LOG}"
EPIC_COMPUTE_COST="auto" run_ctl complete-epic 10 105 2>"${TMP_ROOT}/err"
err="$(cat "${TMP_ROOT}/err")"
assert_contains "${err}" "No compute cost telemetry available" "missing telemetry emits actionable warning"
assert_contains "$(cat "${GH_LOG}")" "gh | pr | merge | 105 | --rebase | --delete-branch" "missing telemetry never blocks merge/close"

# 14i. ccusage blocks JSON + explicit --compute-cost overriding EPIC_COMPUTE_COST=false + plain-text CMD
BLOCKS_FILE="${TMP_ROOT}/ccusage_blocks.json"
cat <<'JSON' > "${BLOCKS_FILE}"
{"blocks":[{"isActive":false,"costUSD":9.99,"totalTokens":999999},{"isActive":true,"costUSD":0.64,"tokenCounts":{"inputTokens":3000,"outputTokens":1000,"cacheReadInputTokens":6000,"cacheCreationInputTokens":500},"models":["claude-sonnet-4"]}]}
JSON
rm -f "${STATE_DIR}/last_comment_post_14.md"
EPIC_COMPUTE_COST="false" EPIC_COMPUTE_COST_FILE="${BLOCKS_FILE}" \
  run_ctl record-cost 14 2>"${TMP_ROOT}/err"
posted_md="$(cat "${STATE_DIR}/last_comment_post_14.md")"
assert_contains "${posted_md}" "\`\$0.6400\`" "ccusage blocks prefers active block costUSD"
assert_contains "${posted_md}" "\`10,500\`" "ccusage blocks sums tokenCounts"

rm -f "${STATE_DIR}/last_comment_post_11.md" "${STATE_DIR}/comments_11.json"
EPIC_COMPUTE_COST="false" EPIC_COMPUTE_COST_CMD='printf "Manual /stats: 0.12 USD\n"' \
  run_ctl complete-sub 10 11 101 --compute-cost 2>"${TMP_ROOT}/err"
posted_md="$(cat "${STATE_DIR}/last_comment_post_11.md")"
assert_contains "${posted_md}" "Manual /stats: 0.12 USD" "explicit --compute-cost overrides EPIC_COMPUTE_COST=false and renders plain-text CMD"

# 14j. Graceful plain-text fallback when python3 is absent from PATH
NO_PY_BIN="${TMP_ROOT}/no_py_bin"
mkdir -p "${NO_PY_BIN}"
for util in awk basename bash cat cp cut date dirname env git grep head mv rm sed sort tail tr; do
  util_path="$(command -v "${util}" || true)"
  if [[ -n "${util_path}" ]]; then
    ln -sf "${util_path}" "${NO_PY_BIN}/${util}"
  fi
done
rm -f "${STATE_DIR}/last_comment_post_15.md"
PATH="${FAKE_BIN}:${NO_PY_BIN}" run_ctl record-cost 15 --cost-text "Fallback /stats without python3" 2>"${TMP_ROOT}/err"
err="$(cat "${TMP_ROOT}/err")"
posted_md="$(cat "${STATE_DIR}/last_comment_post_15.md")"
assert_contains "${err}" "python3 not found on PATH" "missing python3 emits clean warning"
assert_contains "${posted_md}" "<!-- github-epic:compute-cost -->" "python3-absent fallback still includes marker"
assert_contains "${posted_md}" "Fallback /stats without python3" "python3-absent fallback posts raw text"
assert_contains "${posted_md}" "Separate from GitHub's engineering Effort field" "python3-absent fallback notes Effort separation"
pass "EPIC_COMPUTE_COST and record-cost support opt-in ccusage/OTLP/cmd/stdin/text, idempotent PATCH updates, python3-absent fallback, and never touch Effort"

# ------------------------------------------------------------------------------
# 15. Multi-remote repo resolution, empty-repo default_branch(), & project item caching
# ------------------------------------------------------------------------------
reset_state
# 15a. 2-remote repo (origin + original-origin, no default remote) resolves origin & exports GH_REPO
MULTI_DIR="${TMP_ROOT}/multi_remote"
mkdir -p "${MULTI_DIR}"
(
  cd "${MULTI_DIR}"
  git init -b main >/dev/null 2>&1
  git remote add origin "git@github.com:stormvault/github-epic"
  git remote add original-origin "git@github.com:ncouture/github-epic"
)
: > "${GH_LOG}"
rm -f "${STATE_DIR}/seen_gh_repo.log"
(
  cd "${MULTI_DIR}"
  MOCK_REQUIRE_REPO_SPEC=1 "${EPIC_CTL}" set-type 42 Task 2>"${TMP_ROOT}/err"
)
log_txt="$(cat "${GH_LOG}")"
assert_contains "${log_txt}" "gh | repo | view | stormvault/github-epic | --json | nameWithOwner" "2-remote repo passes origin spec positionally to gh repo view"
assert_contains "${log_txt}" "gh | issue | edit | 42 | --type | Task" "2-remote repo runs gh issue edit cleanly"
assert_contains "$(cat "${STATE_DIR}/seen_gh_repo.log")" "issue:stormvault/github-epic" "resolve_repo exports GH_REPO to gh subcommands"

# Custom GHE host SSH URL preserves host prefix in exported GH_REPO
(
  cd "${MULTI_DIR}"
  git remote set-url origin "git@ghe.example.com:stormvault/github-epic.git"
)
: > "${GH_LOG}"
rm -f "${STATE_DIR}/seen_gh_repo.log"
(
  cd "${MULTI_DIR}"
  MOCK_REQUIRE_REPO_SPEC=1 "${EPIC_CTL}" set-type 42 Bug 2>"${TMP_ROOT}/err"
)
assert_contains "$(cat "${GH_LOG}")" "gh | repo | view | ghe.example.com/stormvault/github-epic | --json | nameWithOwner" "GHE origin preserves host in gh repo view"
assert_contains "$(cat "${STATE_DIR}/seen_gh_repo.log")" "issue:ghe.example.com/stormvault/github-epic" "GHE origin preserves host in exported GH_REPO"

# HTTPS and ssh:// URLs parse cleanly, and explicit GH_REPO overrides origin
(
  cd "${MULTI_DIR}"
  git remote set-url origin "https://github.com/stormvault/github-epic.git"
)
: > "${GH_LOG}"
(
  cd "${MULTI_DIR}"
  MOCK_REQUIRE_REPO_SPEC=1 "${EPIC_CTL}" assign-self 42 2>"${TMP_ROOT}/err"
)
assert_contains "$(cat "${GH_LOG}")" "gh | repo | view | stormvault/github-epic | --json | nameWithOwner" "HTTPS origin URL parses cleanly"

: > "${GH_LOG}"
(
  cd "${MULTI_DIR}"
  GH_REPO="override/repo" MOCK_REQUIRE_REPO_SPEC=1 "${EPIC_CTL}" assign-self 42 2>"${TMP_ROOT}/err"
)
assert_contains "$(cat "${GH_LOG}")" "gh | repo | view | override/repo | --json | nameWithOwner" "explicit GH_REPO takes precedence over origin"

# Malformed origin URL (stormvault:github-epic) is strictly rejected (not passed as bogus repo spec)
(
  cd "${MULTI_DIR}"
  git remote set-url origin "git@github.com:stormvault:github-epic"
)
: > "${GH_LOG}"
rc=0
(
  cd "${MULTI_DIR}"
  MOCK_REQUIRE_REPO_SPEC=1 "${EPIC_CTL}" assign-self 42 2>"${TMP_ROOT}/err"
) || rc=$?
if (( rc == 0 )); then fail "malformed origin must NOT pass bogus spec to gh repo view"; exit 1; fi
assert_not_contains "$(cat "${GH_LOG}")" "stormvault:github-epic" "malformed origin URL is rejected by parser"

# cmd_next resolves repo once in parent shell
(
  cd "${MULTI_DIR}"
  git remote set-url origin "ssh://git@github.com/stormvault/github-epic.git"
)
printf '[[{"number":11,"state":"open","created_at":"2026-12-13T01:00:00Z","labels":[{"name":"P0"}]}]]\n' > "${STATE_DIR}/sub_issues_10.json"
: > "${GH_LOG}"
next_out="$(cd "${MULTI_DIR}" && MOCK_REQUIRE_REPO_SPEC=1 "${EPIC_CTL}" next 10 2>"${TMP_ROOT}/err")"
assert_eq "11" "${next_out}" "next works cleanly in 2-remote repo"
repo_view_count="$(grep -c -F "gh | repo | view" "${GH_LOG}" || true)"
assert_eq "1" "${repo_view_count}" "cmd_next calls resolve_repo exactly once in parent shell"

# 15b. Empty-repo default_branch() falls back to REST repos/<owner>/<repo> .default_branch
reset_state
out="$(MOCK_EMPTY_DEFAULT_BRANCH=1 run_ctl preflight 2>"${TMP_ROOT}/err")"
log_txt="$(cat "${GH_LOG}")"
assert_contains "${out}" "OK: Preflight passed on default branch 'main'" "empty defaultBranchRef falls back to REST .default_branch"
assert_contains "${log_txt}" "gh | api | repos/acme/demo | --jq | .default_branch // \"\"" "default_branch queries REST fallback when GraphQL defaultBranchRef.name is empty"

# 15c. ensure_project_item_id caches across multiple field edits in parent shell & sanitizes stray stderr
reset_state
MOCK_CAPABILITIES_MODE="empty_caps" MOCK_PROJECTS_MODE="single_open" MOCK_PROJECT_ADD_STDERR=1 \
  run_ctl create-super "feat: cached proj" "cached-proj" "Plan" >/dev/null 2>"${TMP_ROOT}/err"
log_txt="$(cat "${GH_LOG}")"
add_count="$(grep -c -F "gh | project | item-add" "${GH_LOG}" || true)"
edit_count="$(grep -c -F "gh | project | item-edit | --id | PVTI_ITEM_42 |" "${GH_LOG}" || true)"
assert_eq "1" "${add_count}" "gh project item-add is cached across Priority, Start date, and Status edits on same issue"
assert_eq "3" "${edit_count}" "all 3 item-edit calls receive sanitized PVTI_ITEM_42 without stray stderr corruption"

# Write-scope failure on item-add persists PROJECT_FALLBACK_AVAILABLE=false and short-circuits remaining edits
reset_state
MOCK_CAPABILITIES_MODE="empty_caps" MOCK_PROJECTS_MODE="single_open" MOCK_PROJECT_WRITE_ERROR=1 \
  run_ctl create-super "feat: short circuit" "short-circuit" "Plan" >/dev/null 2>"${TMP_ROOT}/err"
add_count="$(grep -c -F "gh | project | item-add" "${GH_LOG}" || true)"
assert_eq "1" "${add_count}" "write-scope failure in ensure_project_item_id persists and short-circuits subsequent field edits"
pass "multi-remote repo resolution, empty-repo default_branch fallback, and parent-shell project item caching work cleanly"

printf '\nAll %d test groups passed (%d failed).\n' "${PASS_COUNT}" "${FAIL_COUNT}"
