#!/usr/bin/env bash
set -euo pipefail

GUARDIAN_URL=""
GUARDIAN_KEY=""
PRODUCT_NAME=""
PRODUCT_FULL_VERSION=""
UNIFIERS=""
DEPENDENCY_GRAPH=""
PRODUCT_VERSION_FOR_UPLOAD=""
COLLECTION=""
JIRA_COLLECTION_NAME=""
JIRA_PROFILE=""
JIRA_DRY_RUN="false"
POLL_INTERVAL="10"
POLL_TIMEOUT="1800"
OUTPUT_DIR=""

usage() {
  cat <<'EOF'
Synchronize already uploaded scan results through the Guardian REST API.

Required:
  --guardian-url <url>
  --guardian-key <token>

Optional:
  --product-name <name>            Defaults to the repository name without the org
  --product-full-version <full-version>
  --unifiers <csv>                 Comma-separated unifiers, e.g. fossa,prisma
  --dependency-graph <path>        trivy repo JSON to upload before the sync (fix reachability).
                                   Needs --product-version and --product-full-version.
  --product-version <version>      Version the scans were uploaded under, e.g. main
  --collection <name>
  --jira-collection-name <name>
  --jira-profile <name>
  --jira-dry-run <true|false>   Default: false
  --poll-interval <seconds>     Default: 10. Status poll interval (submit + poll is always used).
  --poll-timeout <seconds>      Default: 1800. Give up if the task hasn't finished by then.
  --output-dir <dir>
  -h, --help

Example:
  guardian-db-sync/db_sync_via_api.sh \
    --guardian-url https://guardian.com \
    --guardian-key "$GUARDIAN_API_TOKEN" \
    --product-name some-repo \
    --product-full-version 0.0.1225 \
    --unifiers fossa,prisma \
    --collection test_collection \
    --jira-collection-name test_jira_metadata
EOF
}

require_command() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: required command not found: $cmd" >&2
    exit 1
  fi
}

normalize_bool() {
  local value="$1"
  case "$value" in
    true|false)
      printf '%s\n' "$value"
      ;;
    *)
      echo "ERROR: invalid boolean value: $value (expected true or false)" >&2
      exit 1
      ;;
  esac
}

require_value() {
  local flag="$1"
  local value="$2"
  if [ -z "$value" ]; then
    echo "ERROR: missing required argument: $flag" >&2
    usage
    exit 1
  fi
}

default_product_name() {
  if [ -n "${GITHUB_REPOSITORY:-}" ]; then
    printf '%s\n' "${GITHUB_REPOSITORY#*/}"
  fi
}

print_response() {
  local file="$1"
  if jq -e . "$file" >/dev/null 2>&1; then
    jq . "$file"
  else
    cat "$file"
  fi
}

set_output() {
  local name="$1"
  local value="$2"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf '%s=%s\n' "$name" "$value" >> "$GITHUB_OUTPUT"
  fi
}

set_json_output_from_file() {
  local name="$1"
  local file="$2"
  if [ -n "${GITHUB_OUTPUT:-}" ] && [ -f "$file" ]; then
    local compact_json
    compact_json="$(jq -c . "$file")"
    if [ "${#compact_json}" -gt 50000 ]; then
      echo "WARNING: skipping GitHub output '$name' because the JSON payload exceeds 50000 bytes" >&2
      return 0
    fi
    printf '%s=%s\n' "$name" "$compact_json" >> "$GITHUB_OUTPUT"
  fi
}

append_step_summary() {
  local line="$1"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '%s\n' "$line" >> "$GITHUB_STEP_SUMMARY"
  fi
}

api_post_json() {
  local output_file="$1"
  local token="$2"
  local payload="$3"
  local url="$4"
  # The only POST is the async submit, which returns 202 immediately — bound it so a server that
  # accepts the connection but never responds can't hang the job.
  curl -sS --connect-timeout 10 --max-time 60 \
    -o "$output_file" \
    -w "%{http_code}" \
    -X POST \
    -H "Authorization: Bearer $token" \
    -H "Content-Type: application/json" \
    --data "$payload" \
    "$url"
}

api_get() {
  local output_file="$1"
  local token="$2"
  local url="$3"
  # Status polls return instantly, so bound them so a stalled poll can't hang until the job timeout.
  curl -sS --connect-timeout 10 --max-time 30 \
    -o "$output_file" \
    -w "%{http_code}" \
    -H "Authorization: Bearer $token" \
    "$url"
}

# Submit to the async endpoint, then poll the status endpoint until the task finishes. Writes the
# final DBSynchAndReportResponse (the task's .result) to RESPONSE_FILE so the output/summary parsing
# below works on it directly. Each poll is a short request, so a reconcile that runs for many minutes
# never trips the gateway's request timeout.
run_async() {
  local submit_file status_file
  submit_file="$(mktemp)"
  status_file="$(mktemp)"
  # shellcheck disable=SC2064
  trap "rm -f '$submit_file' '$status_file' 2>/dev/null || true" EXIT

  local code
  code="$(api_post_json "$submit_file" "$GUARDIAN_KEY" "$REQUEST_BODY" "$GUARDIAN_URL/api/v1/db_synch_and_report_async")" || code="000"
  if [ "$code" -lt 200 ] || [ "$code" -ge 300 ]; then
    echo "ERROR: async submit failed with HTTP $code" >&2
    print_response "$submit_file"
    exit 1
  fi
  local task_id
  task_id="$(jq -r '.task_id // empty' "$submit_file")"
  if [ -z "$task_id" ]; then
    echo "ERROR: async submit did not return a task_id" >&2
    print_response "$submit_file"
    exit 1
  fi
  echo "  Submitted task $task_id; polling every ${POLL_INTERVAL}s (timeout ${POLL_TIMEOUT}s)"

  local status_url="$GUARDIAN_URL/api/v1/db_synch_and_report/status/$task_id"
  # Wall-clock deadline (not an iteration count) so it holds regardless of how long each poll takes.
  local start_ts last_stage="" fails=0
  local max_fails=6
  start_ts="$(date +%s)"
  while :; do
    # A transport failure (reset/DNS/empty reply) makes curl exit non-zero and print "000"; capture
    # both so set -e can't kill the loop on a single blip over a ~30-minute poll window.
    code="$(api_get "$status_file" "$GUARDIAN_KEY" "$status_url")" || code="000"
    case "$code" in
      200)
        fails=0
        local task_status stage
        task_status="$(jq -r '.status // "unknown"' "$status_file" 2>/dev/null || echo unknown)"
        stage="$(jq -r '.stage // "-"' "$status_file" 2>/dev/null || echo -)"
        if [ "$stage" != "$last_stage" ]; then
          echo "  [$(date -u +%H:%M:%S)] stage: ${stage} (task ${task_status})"
          last_stage="$stage"
        fi
        case "$task_status" in
          success)
            jq '.result' "$status_file" > "$RESPONSE_FILE"
            echo "  Task $task_id completed."
            return 0
            ;;
          failed)
            echo "ERROR: reconcile task failed: $(jq -r '.error // "unknown error"' "$status_file")" >&2
            exit 1
            ;;
          pending | running) : ;; # keep polling
          *)
            echo "ERROR: unexpected task status '$task_status' from status endpoint" >&2
            print_response "$status_file"
            exit 1
            ;;
        esac
        ;;
      404)
        echo "ERROR: task $task_id not found (HTTP 404) — it may have expired or the pod restarted; re-submit." >&2
        exit 1
        ;;
      000 | 5[0-9][0-9] | 429)
        fails=$((fails + 1))
        echo "  transient poll failure (HTTP $code), ${fails}/${max_fails}" >&2
        if [ "$fails" -ge "$max_fails" ]; then
          echo "ERROR: giving up after ${max_fails} consecutive poll failures (last HTTP $code)" >&2
          exit 1
        fi
        ;;
      *)
        echo "ERROR: status poll failed with HTTP $code" >&2
        print_response "$status_file"
        exit 1
        ;;
    esac
    local now elapsed
    now="$(date +%s)"
    elapsed=$((now - start_ts))
    if [ "$elapsed" -ge "$POLL_TIMEOUT" ]; then
      echo "ERROR: timed out after ${elapsed}s (task still in progress; last HTTP $code)" >&2
      exit 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

while [ $# -gt 0 ]; do
  case "$1" in
    --guardian-url)
      GUARDIAN_URL="$2"
      shift 2
      ;;
    --guardian-key|--guardian-token)
      GUARDIAN_KEY="$2"
      shift 2
      ;;
    --product-name)
      PRODUCT_NAME="$2"
      shift 2
      ;;
    --product-full-version)
      PRODUCT_FULL_VERSION="$2"
      shift 2
      ;;
    --unifiers)
      UNIFIERS="$2"
      shift 2
      ;;
    --dependency-graph)
      DEPENDENCY_GRAPH="$2"
      shift 2
      ;;
    --product-version)
      PRODUCT_VERSION_FOR_UPLOAD="$2"
      shift 2
      ;;
    --collection)
      COLLECTION="$2"
      shift 2
      ;;
    --jira-collection-name|--jira_collection_name)
      JIRA_COLLECTION_NAME="$2"
      shift 2
      ;;
    --jira-profile)
      JIRA_PROFILE="$2"
      shift 2
      ;;
    --jira-dry-run)
      JIRA_DRY_RUN="$(normalize_bool "$2")"
      shift 2
      ;;
    --poll-interval)
      POLL_INTERVAL="$2"
      shift 2
      ;;
    --poll-timeout)
      POLL_TIMEOUT="$2"
      shift 2
      ;;
    --output-dir)
      OUTPUT_DIR="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: unknown argument: $1" >&2
      usage
      exit 1
      ;;
  esac
done

require_command curl
require_command jq

require_value --guardian-url "$GUARDIAN_URL"
require_value --guardian-key "$GUARDIAN_KEY"

if [ -z "$PRODUCT_NAME" ]; then
  PRODUCT_NAME="$(default_product_name)"
fi

require_value --product-name "$PRODUCT_NAME"

# Reject non-positive-integer poll settings before submitting anything: 0 / 08 / abc / "" would
# otherwise leave the poll loop wedged (infinite tight loop, or a silently-disabled timeout).
for pair in "poll-interval:$POLL_INTERVAL" "poll-timeout:$POLL_TIMEOUT"; do
  if ! printf '%s' "${pair#*:}" | grep -qE '^[1-9][0-9]*$'; then
    echo "ERROR: --${pair%%:*} must be a positive integer (got '${pair#*:}')" >&2
    exit 1
  fi
done

GUARDIAN_URL="${GUARDIAN_URL%/}"

if [ -n "$OUTPUT_DIR" ]; then
  mkdir -p "$OUTPUT_DIR"
  RESPONSE_FILE="$OUTPUT_DIR/db_synch_and_report_response.json"
else
  RESPONSE_FILE="$(mktemp)"
fi

UNIFIERS_JSON='[]'
if [ -n "$UNIFIERS" ]; then
  UNIFIERS_JSON="$(printf '%s' "$UNIFIERS" | jq -Rc 'split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))')"
fi

REQUEST_BODY="$(
  jq -n \
    --arg product_name "$PRODUCT_NAME" \
    --arg product_full_version "$PRODUCT_FULL_VERSION" \
    --argjson unifiers "$UNIFIERS_JSON" \
    --arg collection "$COLLECTION" \
    --arg jira_metadata_collection_name "$JIRA_COLLECTION_NAME" \
    --arg jira_profile "$JIRA_PROFILE" \
    --argjson jira_dry_run "$JIRA_DRY_RUN" \
    '{
      product_name: $product_name,
      jira_dry_run: $jira_dry_run
    }
    + (if $product_full_version != "" then {product_full_version: $product_full_version} else {} end)
    + (if ($unifiers | length) > 0 then {unifiers: $unifiers} else {} end)
    + (if $collection != "" then {collection: $collection} else {} end)
    + (if $jira_metadata_collection_name != "" then {jira_metadata_collection_name: $jira_metadata_collection_name} else {} end)
    + (if $jira_profile != "" then {jira_profile: $jira_profile} else {} end)'
)"

echo "Running Guardian sync and report (async) via $GUARDIAN_URL/api/v1/db_synch_and_report_async"
echo "  Product: $PRODUCT_NAME"
if [ -n "$PRODUCT_FULL_VERSION" ]; then
  echo "  Product full version override: $PRODUCT_FULL_VERSION"
fi
if [ -n "$UNIFIERS" ]; then
  echo "  Unifiers: $UNIFIERS"
fi
echo "  S3 bucket: API default"
if [ -n "$COLLECTION" ]; then
  echo "  Vulnerability collection: $COLLECTION"
fi
if [ -n "$JIRA_COLLECTION_NAME" ]; then
  echo "  Jira collection: $JIRA_COLLECTION_NAME"
fi
if [ -n "$JIRA_PROFILE" ]; then
  echo "  Jira profile: $JIRA_PROFILE"
fi
echo "  Jira dry run: $JIRA_DRY_RUN"
echo "  Poll: every ${POLL_INTERVAL}s, timeout ${POLL_TIMEOUT}s"

# Fix reachability: the dependency graph goes next to the uploaded scans, so the
# sync below can check whether each fix is reachable. Best effort: without it
# Guardian holds new fixes as pending until a run that has a graph.
upload_dependency_graph() {
  if [ ! -f "$DEPENDENCY_GRAPH" ]; then
    echo "::warning::Dependency graph $DEPENDENCY_GRAPH not found, syncing without it"
    return 0
  fi
  if [ -z "$PRODUCT_VERSION_FOR_UPLOAD" ] || [ -z "$PRODUCT_FULL_VERSION" ]; then
    echo "::warning::--dependency-graph needs --product-version and --product-full-version, syncing without it"
    return 0
  fi
  local upload_file code
  upload_file="$(mktemp)"
  echo "Uploading dependency graph $DEPENDENCY_GRAPH"
  code="$(
    curl -sS --connect-timeout 10 --max-time 120 \
      -o "$upload_file" \
      -w "%{http_code}" \
      -X POST \
      -H "Authorization: Bearer $GUARDIAN_KEY" \
      -F "product_name=$PRODUCT_NAME" \
      -F "product_version=$PRODUCT_VERSION_FOR_UPLOAD" \
      -F "product_full_version=$PRODUCT_FULL_VERSION" \
      -F "scan_time=$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
      -F "dependency_graph=@${DEPENDENCY_GRAPH};type=application/json" \
      "$GUARDIAN_URL/api/v1/upload_scan_results"
  )" || code="000"
  if [ "$code" -lt 200 ] || [ "$code" -ge 300 ]; then
    echo "::warning::Dependency graph upload failed with HTTP $code, syncing without it"
    print_response "$upload_file"
  else
    echo "  Dependency graph uploaded"
  fi
  rm -f "$upload_file"
}

if [ -n "$DEPENDENCY_GRAPH" ]; then
  upload_dependency_graph
fi

# This action always submits to the async endpoint and polls for completion — the reconcile
# (ingest -> jira_sync -> jira_close) routinely runs longer than the gateway request timeout, so
# there is no synchronous path.
run_async

PRODUCT_NAME="$(jq -r '.db_synch.product_name' "$RESPONSE_FILE")"
PRODUCT_VERSION="$(jq -r '.db_synch.product_version' "$RESPONSE_FILE")"
DB_SUMMARY="$(jq -c '.db_synch.summary' "$RESPONSE_FILE")"
DISPLAY_VERSION="$PRODUCT_VERSION"
if [ -n "$PRODUCT_FULL_VERSION" ]; then
  DISPLAY_VERSION="$PRODUCT_FULL_VERSION"
fi
DB_NEW="$(jq -r '.db_synch.summary.new // 0' "$RESPONSE_FILE")"
DB_RESOLVED="$(jq -r '.db_synch.summary.resolved // 0' "$RESPONSE_FILE")"
DB_UPDATED="$(jq -r '.db_synch.summary.existing_with_diff // 0' "$RESPONSE_FILE")"
DB_RESURFACED="$(jq -r '.db_synch.summary.resurfaced // 0' "$RESPONSE_FILE")"

# Jira reconcile block (present only when the run included a Jira collection). jira_sync exposes a
# status/message; jira_close exposes closed/skipped/failed counts plus the actual closed ticket keys.
HAS_JIRA="$(jq -r '(.jira_sync != null) or (.jira_close != null)' "$RESPONSE_FILE")"
JIRA_SYNC_STATUS="$(jq -r '.jira_sync.status // "-"' "$RESPONSE_FILE")"
JIRA_CLOSED="$(jq -r '.jira_close.closed // 0' "$RESPONSE_FILE")"
JIRA_SKIPPED="$(jq -r '.jira_close.skipped // 0' "$RESPONSE_FILE")"
JIRA_FAILED="$(jq -r '.jira_close.failed // 0' "$RESPONSE_FILE")"
CLOSED_JIRAS="$(jq -r '(.jira_close.closed_jiras // []) | join(", ")' "$RESPONSE_FILE")"

echo "Guardian sync and report completed"
echo "  Product: $PRODUCT_NAME"
echo "  Display version: $DISPLAY_VERSION"
echo "  DB summary: $DB_SUMMARY"

print_response "$RESPONSE_FILE"

set_output product_name "$PRODUCT_NAME"
set_output product_version "$PRODUCT_VERSION"
set_json_output_from_file response_json "$RESPONSE_FILE"

append_step_summary "### Guardian Sync and Report"
append_step_summary "- Product: \`$PRODUCT_NAME\`"
if [ -n "$DISPLAY_VERSION" ]; then
  append_step_summary "- Scanned version: \`$DISPLAY_VERSION\`"
fi
append_step_summary ""
append_step_summary "| Change Type | Count |"
append_step_summary "| --- | ---: |"
append_step_summary "| New | $DB_NEW |"
append_step_summary "| Resolved | $DB_RESOLVED |"
append_step_summary "| Updated | $DB_UPDATED |"
append_step_summary "| Resurfaced | $DB_RESURFACED |"

# Only render the Jira section when the run actually reconciled Jira (a scan-only run has neither
# block), so the summary stays clean for db-sync-only callers.
if [ "$HAS_JIRA" = "true" ]; then
  append_step_summary ""
  append_step_summary "#### Jira"
  append_step_summary "- Sync: \`$JIRA_SYNC_STATUS\`"
  append_step_summary ""
  append_step_summary "| Closed | Skipped | Failed |"
  append_step_summary "| ---: | ---: | ---: |"
  append_step_summary "| $JIRA_CLOSED | $JIRA_SKIPPED | $JIRA_FAILED |"
  if [ -n "$CLOSED_JIRAS" ]; then
    append_step_summary ""
    append_step_summary "Closed tickets: $CLOSED_JIRAS"
  fi
fi
