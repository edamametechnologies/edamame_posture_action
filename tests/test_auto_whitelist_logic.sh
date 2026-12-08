#!/usr/bin/env bash
# Deterministic tests of scripts/auto_whitelist.sh: the artifact selection,
# the mode decision, enforcement, promotion, learning and every failure path,
# with `gh` and the posture CLI replaced by stubs. Runs wherever bash and jq
# run (Linux, macOS, Windows Git Bash, containers without unzip).
#
# A fake `sort` and `unzip` sit first on PATH and record any call: the script
# must use neither (on Windows `sort` can resolve to sort.exe; some containers
# have no unzip).
#
# Usage: tests/test_auto_whitelist_logic.sh [scenario ...]

set -uo pipefail

# A job that ran this action before the tests (the self-hosted legs set up
# EDAMAME Posture first) inherits what the action exported to GITHUB_ENV, such
# as EDAMAME_POSTURE_SETUP_EPOCH. Each case sets the variables it needs; none
# may come from the job.
while IFS= read -r inherited; do
  unset "$inherited"
done < <(compgen -e | grep -E '^(EDAMAME_|AUTO_WHITELIST_|AW_)' || true)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/auto_whitelist.sh"
BASE_TMP="$(mktemp -d)"
trap 'rm -rf "$BASE_TMP"' EXIT

# jq.exe on Windows ends lines with CR LF: strip the CR so values compare
# equal on every OS. pipefail keeps jq's exit status (jq -e).
jq() { command jq "$@" | tr -d '\r'; }

PASSED=0
FAILED=0
FAILURES=()

REPO="acme/widgets"
BRANCH="main"
WORKFLOW=".github/workflows/release.yml"
RUN_ID="9000"
POOL="edamame-auto-whitelist-ubuntu-latest"
ARTIFACT="$POOL-linux-x64"

make_stubs() {
  local bin="$1"
  mkdir -p "$bin"
  cat > "$bin/gh" <<'STUB'
#!/usr/bin/env bash
d="$STUB_DIR"
echo "gh $*" >> "$d/calls.log"
case "$1" in
  api)
    shift
    [[ "${1:-}" == "--paginate" ]] && shift
    url="$1"
    case "$url" in
      *"/actions/artifacts?"*)
        # refuse_list_times N: the next N calls are refused with refuse_list.
        if [[ -f "$d/refuse_list_times" ]]; then
          n=$(cat "$d/refuse_list_times")
          if ((n > 0)); then
            echo $((n - 1)) > "$d/refuse_list_times"
            cat "$d/refuse_list" >&2
            exit 1
          fi
        fi
        if [[ -f "$d/fail_list" ]]; then cat "$d/fail_list" >&2; exit 1; fi
        cat "$d/artifacts.json"
        exit 0
        ;;
      *"/actions/runs/"*)
        id="${url##*/}"
        if [[ -f "$d/fail_run" ]]; then cat "$d/fail_run" >&2; exit 1; fi
        if [[ -f "$d/runs/$id.json" ]]; then cat "$d/runs/$id.json"; exit 0; fi
        echo "gh: Not Found (HTTP 404)" >&2
        exit 1
        ;;
    esac
    echo "unexpected gh api $url" >&2
    exit 2
    ;;
  run)
    [[ "$2" == "download" ]] || exit 2
    id="$3"
    shift 3
    name=""
    dir=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --name) name="$2"; shift 2 ;;
        --dir) dir="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    if [[ -f "$d/fail_download" ]]; then cat "$d/fail_download" >&2; exit 1; fi
    src="$d/downloads/$id/$name"
    if [[ ! -d "$src" ]]; then echo "no artifact named $name in run $id" >&2; exit 1; fi
    mkdir -p "$dir"
    cp "$src"/* "$dir"/
    ;;
  *)
    exit 2
    ;;
esac
STUB
  cat > "$bin/edamame_posture" <<'STUB'
#!/usr/bin/env bash
d="$STUB_DIR"
echo "posture $*" >> "$d/calls.log"
case "$1" in
  set-custom-whitelists-from-file)
    if [[ -f "$d/refuse_load" ]]; then echo "Error setting custom whitelists: refused" >&2; exit 3; fi
    cp "$2" "$d/loaded.json"
    echo "custom_whitelist" > "$d/active"
    ;;
  get-whitelist-name)
    cat "$d/active" 2>/dev/null || echo ""
    ;;
  evaluate-custom-whitelists-from-file)
    cp "$2" "$d/evaluated_whitelist.json"
    # evaluate_<n>.json answers the n-th call when present (a session list
    # that changes between two checks), evaluate.json every other call.
    n=$(( $(cat "$d/evaluate_count" 2>/dev/null || echo 0) + 1 ))
    echo "$n" > "$d/evaluate_count"
    # What the teardown had logged when the call was made.
    if [[ -f "$d/../teardown.out" ]]; then cp "$d/../teardown.out" "$d/teardown_at_call_$n.out"; fi
    # call_seconds: what every call takes on the fake clock (now_epoch).
    if [[ -f "$d/call_seconds" && -f "$d/now_epoch" ]]; then
      echo $(( $(cat "$d/now_epoch") + $(cat "$d/call_seconds") )) > "$d/now_epoch"
    fi
    # evaluate_delay: the seconds every call takes (a daemon whose checks
    # are slow).
    if [[ -f "$d/evaluate_delay" ]]; then sleep "$(cat "$d/evaluate_delay")"; fi
    answer="$d/evaluate.json"
    if [[ -f "$d/evaluate_$n.json" ]]; then answer="$d/evaluate_$n.json"; fi
    # @CALL_TIME@ in an answer reads as the second the call answers, in UTC,
    # as a daemon stamps "checked_until" (never before the call). The value
    # is kept in call_time.
    now=$(date -u +%Y-%m-%dT%H:%M:%S)
    echo "$now" > "$d/call_time"
    sed "s/@CALL_TIME@/$now/g" "$answer"
    exit "$(cat "$d/evaluate_rc" 2>/dev/null || echo 0)"
    ;;
  augment-custom-whitelists-from-file)
    echo called >> "$d/augment_called"
    [[ -f "$d/augment_added.json" ]] || echo '[]' > "$d/augment_added.json"
    jq -c --slurpfile added_file "$d/augment_added.json" '$added_file[0] as $added | {success: true,
      whitelist: (.whitelists |= map(if .name == "custom_whitelist" then .endpoints += $added else . end)),
      added: $added, evaluated: 3, non_conforming: ($added | length)}' "$2"
    ;;
  *)
    echo "unexpected posture command $1" >&2
    exit 2
    ;;
esac
STUB
  # Stand-ins for Windows' sort.exe and a container without unzip: the
  # script must call neither.
  cat > "$bin/sort" <<'STUB'
#!/usr/bin/env bash
echo "sort $*" >> "$STUB_DIR/forbidden.log"
echo "Input file specified two times." >&2
exit 1
STUB
  cat > "$bin/unzip" <<'STUB'
#!/usr/bin/env bash
echo "unzip $*" >> "$STUB_DIR/forbidden.log"
echo "unzip: command not found" >&2
exit 127
STUB
  chmod +x "$bin"/*
}

# Fresh scenario directories and environment.
new_case() {
  CASE_DIR="$BASE_TMP/$1"
  rm -rf "$CASE_DIR"
  mkdir -p "$CASE_DIR/stub/runs" "$CASE_DIR/stub/downloads" "$CASE_DIR/runner_temp" "$CASE_DIR/home"
  STUB_DIR="$CASE_DIR/stub"
  export STUB_DIR
  make_stubs "$CASE_DIR/bin"
  : > "$STUB_DIR/calls.log"
  echo '{"total_count":0,"artifacts":[]}' > "$STUB_DIR/artifacts.json"
  echo '{"success": true, "evaluated": 3, "conforming": 3, "non_conforming": []}' > "$STUB_DIR/evaluate.json"
  CASE_ENV=(
    "PATH=$CASE_DIR/bin:$PATH"
    "STUB_DIR=$STUB_DIR"
    "RUNNER_TEMP=$CASE_DIR/runner_temp"
    "HOME=$CASE_DIR/home"
    "GITHUB_ENV=$CASE_DIR/github_env"
    "GITHUB_STEP_SUMMARY=$CASE_DIR/summary.md"
    "GITHUB_REPOSITORY=$REPO"
    "GITHUB_RUN_ID=$RUN_ID"
    "GITHUB_RUN_ATTEMPT=1"
    "GITHUB_JOB=build"
    "GITHUB_REF_NAME=$BRANCH"
    "GITHUB_HEAD_REF="
    "GITHUB_EVENT_NAME=workflow_dispatch"
    "GITHUB_WORKFLOW=Release"
    "GITHUB_WORKFLOW_REF=$REPO/$WORKFLOW@refs/heads/$BRANCH"
    "RUNNER_OS=Linux"
    "RUNNER_ARCH=X64"
    "EDAMAME_POSTURE_SETUP_TIME=2026-09-29T10:00:00Z"
    "EDAMAME_POSTURE_CMD=$CASE_DIR/bin/edamame_posture"
    "AW_ARTIFACT_NAME=$POOL"
    "AW_THRESHOLD=0"
    "AW_CONSECUTIVE=3"
    "AW_MAX_ITERATIONS=25"
    "AW_DISCONNECTED=false"
    "AW_PROMOTE=false"
    "AW_REFRESH_WAIT_SECS=0"
    "GH_TOKEN=test"
  )
  : > "$CASE_DIR/github_env"
}

run_step() {
  local step="$1"
  shift
  env "${CASE_ENV[@]}" "$@" bash "$SCRIPT" "$step" > "$CASE_DIR/$step.out" 2>&1
}

WORKDIR_REL="runner_temp/edamame-auto-whitelist"

whitelist_json() {
  # whitelist_json DOMAIN... -> a custom whitelist with one entry per domain
  local entries="[]" d
  for d in "$@"; do
    entries=$(jq -c --arg d "$d" '. + [{domain: $d, port: 443, protocol: "TCP"}]' <<< "$entries")
  done
  jq -n --argjson e "$entries" '{date: "d", signature: null, whitelists: [{name: "custom_whitelist", extends: null, endpoints: $e}]}'
}

# add_artifact ID RUN_ID CREATED BRANCH FORK(true|false) [NAME]
add_artifact() {
  local id="$1" run="$2" created="$3" branch="$4" fork="$5" name="${6:-$ARTIFACT}"
  local head_repo=1
  [[ "$fork" == "true" ]] && head_repo=2
  jq --argjson id "$id" --argjson run "$run" --arg created "$created" --arg branch "$branch" \
    --arg name "$name" --argjson head "$head_repo" \
    '.total_count += 1 | .artifacts += [{id: $id, name: $name, expired: false, created_at: $created,
      workflow_run: {id: $run, repository_id: 1, head_repository_id: $head, head_branch: $branch}}]' \
    "$STUB_DIR/artifacts.json" > "$STUB_DIR/artifacts.tmp" && mv "$STUB_DIR/artifacts.tmp" "$STUB_DIR/artifacts.json"
}

# add_run RUN_ID EVENT PATH BRANCH [FORK]
add_run() {
  local run="$1" event="$2" path="$3" branch="$4" fork="${5:-false}"
  local head_repo=1
  [[ "$fork" == "true" ]] && head_repo=2
  jq -n --argjson id "$run" --arg event "$event" --arg path "$path" --arg branch "$branch" --argjson head "$head_repo" \
    '{id: $id, event: $event, path: $path, name: "Release", head_branch: $branch, head_sha: "abc",
      repository: {id: 1}, head_repository: {id: $head}}' > "$STUB_DIR/runs/$run.json"
}

# add_download RUN_ID ITERATION STABLE_COUNT [FORMAT] [DOMAINS...]
add_download() {
  local run="$1" iteration="$2" stable="$3" format="${4:-2}"
  shift 4 2>/dev/null || shift $#
  local dir="$STUB_DIR/downloads/$run/$ARTIFACT"
  mkdir -p "$dir"
  if (($# > 0)); then
    whitelist_json "$@" > "$dir/auto_whitelist.json"
  else
    whitelist_json api.github.com raw.githubusercontent.com > "$dir/auto_whitelist.json"
  fi
  jq -n --argjson f "$format" --argjson i "$iteration" --argjson s "$stable" \
    '{format: $f, iteration: $i, stable_count: $s, mode: "learning"}' > "$dir/auto_whitelist_state.json"
}

one_eligible() {
  # One trusted artifact from an earlier dispatch of the same workflow on main.
  local iteration="$1" stable="$2"
  add_artifact 501 8001 "2026-09-28T10:00:00Z" "$BRANCH" false
  add_run 8001 workflow_dispatch "$WORKFLOW" "$BRANCH"
  add_download 8001 "$iteration" "$stable" 2
}

gist_exception() {
  cat > "$STUB_DIR/evaluate.json" <<'JSON'
{"success": true, "evaluated": 4, "conforming": 3, "non_conforming": [
 {"protocol": "TCP", "src_ip": "10.1.0.4", "src_port": 50123, "dst_ip": "185.199.110.133", "dst_port": 443,
  "dst_domain": "gist.githubusercontent.com", "as_number": 54113, "as_owner": "FASTLY", "process": "python3",
  "last_activity": "2026-09-29T10:05:00Z", "reason": "Domain mismatch"}]}
JSON
  echo 1 > "$STUB_DIR/evaluate_rc"
  echo '[{"domain": "gist.githubusercontent.com", "port": 443, "protocol": "TCP"}]' > "$STUB_DIR/augment_added.json"
}

wd() { printf '%s/%s' "$CASE_DIR" "$WORKDIR_REL"; }
jqf() { jq -r "$1" "$(wd)/$2"; }

check() {
  # check DESCRIPTION CONDITION...
  local what="$1"
  shift
  if "$@"; then
    return 0
  fi
  CASE_OK=false
  CASE_WHY+=("$what")
  return 0
}

eq() { [[ "$1" == "$2" ]]; }
file_has() { grep -q -- "$2" "$1" 2>/dev/null; }
# The same for a text taken as it is, not as a pattern.
file_has_text() { grep -qF -- "$2" "$1" 2>/dev/null; }
file_lacks() { ! grep -q -- "$2" "$1" 2>/dev/null; }
no_file() { [[ ! -e "$1" ]]; }
between() { [[ "$1" =~ ^[0-9]+$ ]] && (($1 >= $2 && $1 <= $3)); }
utc_second() { [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; }

no_forbidden_tools() { no_file "$STUB_DIR/forbidden.log"; }

finish_case() {
  local name="$1"
  check "the script must not call sort or unzip" no_forbidden_tools
  if [[ "$CASE_OK" == "true" ]]; then
    PASSED=$((PASSED + 1))
    echo "PASS  $name"
  else
    FAILED=$((FAILED + 1))
    FAILURES+=("$name")
    echo "FAIL  $name"
    local why
    for why in "${CASE_WHY[@]}"; do echo "      - $why"; done
    for f in setup teardown finalize; do
      [[ -f "$CASE_DIR/$f.out" ]] && { echo "      --- $f output"; sed 's/^/      | /' "$CASE_DIR/$f.out"; }
    done
  fi
}

begin() {
  CASE_OK=true
  CASE_WHY=()
  new_case "$1"
}

# ---------------------------------------------------------------------------
# Scenarios
# ---------------------------------------------------------------------------

scenario_first_run_learns() {
  begin first_run_learns
  run_step setup
  check "setup succeeds" eq "$?" 0
  check "mode learning/first_run" eq "$(jqf '.start_mode + "/" + .start_reason' auto_whitelist_config.json)" "learning/first_run"
  check "an empty whitelist is loaded" eq "$(jq '.whitelists[0].endpoints | length' "$STUB_DIR/loaded.json")" 0
  check "EDAMAME_AUTO_WHITELIST_MODE exported" file_has "$CASE_DIR/github_env" "EDAMAME_AUTO_WHITELIST_MODE=learning"
  gist_exception
  run_step teardown
  check "teardown succeeds" eq "$?" 0
  check "learning verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" learning
  check "gist learned on the first run" eq "$(jqf '[.whitelists[0].endpoints[].domain] | index("gist.githubusercontent.com") != null' auto_whitelist.json)" true
  check "iteration 1, stable 0, next learning" eq "$(jqf '"\(.iteration)/\(.stable_count)/\(.mode)"' auto_whitelist_state.json)" "1/0/learning"
  check "the check is scoped to the job's setup time" file_has "$STUB_DIR/calls.log" "--since 2026-09-29T10:00:00Z"
  check "upload requested" file_has "$CASE_DIR/github_env" "AUTO_WHITELIST_UPLOAD=true"
  run_step finalize
  check "finalize passes" eq "$?" 0
  finish_case first_run_learns
}

scenario_stable_start_fails_on_new_endpoint() {
  begin stable_start_fails_on_new_endpoint
  one_eligible 7 3
  run_step setup
  check "setup succeeds" eq "$?" 0
  check "mode enforcing/stable" eq "$(jqf '.start_mode + "/" + .start_reason' auto_whitelist_config.json)" "enforcing/stable"
  local before
  before=$(jqf '.whitelist_sha256' auto_whitelist_config.json)
  gist_exception
  run_step teardown
  check "teardown records the violation" eq "$?" 0
  check "violation verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" violation
  check "nothing learned (augment not called)" no_file "$STUB_DIR/augment_called"
  check "whitelist unchanged" eq "$(jqf '[.whitelists[0].endpoints[].domain] | index("gist.githubusercontent.com")' auto_whitelist.json)" null
  check "stable count kept, next run enforces" eq "$(jqf '"\(.stable_count)/\(.mode)"' auto_whitelist_state.json)" "3/enforcing"
  run_step finalize
  check "finalize fails the job" eq "$?" 1
  check "finalize names the endpoint" file_has "$CASE_DIR/teardown.out" "gist.githubusercontent.com"
  check "finalize reports the violation" file_has "$CASE_DIR/finalize.out" "not in the enforced whitelist"
  [[ -n "$before" ]]
  finish_case stable_start_fails_on_new_endpoint
}

scenario_stable_start_promote() {
  begin stable_start_promote
  one_eligible 7 3
  run_step setup
  gist_exception
  run_step teardown AW_PROMOTE=true
  check "teardown succeeds" eq "$?" 0
  check "promoted verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" promoted
  check "gist added" eq "$(jqf '[.whitelists[0].endpoints[].domain] | index("gist.githubusercontent.com") != null' auto_whitelist.json)" true
  check "added report lists gist" eq "$(jqf '.[0].domain' auto_whitelist_added.json)" "gist.githubusercontent.com"
  check "promotion is flagged as unreviewed" file_has "$CASE_DIR/teardown.out" "PROMOTED"
  check "still enforcing" eq "$(jqf '"\(.stable_count)/\(.mode)"' auto_whitelist_state.json)" "3/enforcing"
  run_step finalize
  check "finalize passes" eq "$?" 0
  finish_case stable_start_promote
}

scenario_promote_many_exceptions() {
  # Live 2026-10-02 (posture release_debs): a release runner's exception list
  # passed the 128 KiB Linux allows one argument, and the verdict's jq never
  # started ("Argument list too long"). 6000 rows also pass macOS's 1 MiB total.
  begin promote_many_exceptions
  one_eligible 7 3
  run_step setup
  jq -n '{success: true, evaluated: 6000, conforming: 0, non_conforming: [range(6000) | {
    protocol: "TCP", src_ip: "10.1.0.4", src_port: (40000 + .), dst_ip: "185.199.110.133", dst_port: 443,
    dst_domain: "host-\(.).cdn.example.com", as_number: 54113, as_owner: "FASTLY", process: "python3",
    last_activity: "2026-10-02T19:15:00Z", reason: "Domain mismatch"}]}' > "$STUB_DIR/evaluate.json"
  echo 1 > "$STUB_DIR/evaluate_rc"
  jq -n '[range(6000) | {domain: "host-\(.).cdn.example.com", port: 443, protocol: "TCP"}]' > "$STUB_DIR/augment_added.json"
  run_step teardown AW_PROMOTE=true
  check "teardown succeeds" eq "$?" 0
  check "promoted verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" promoted
  check "verdict keeps every exception" eq "$(jqf '.non_conforming | length' auto_whitelist_verdict.json)" 6000
  check "verdict keeps every addition" eq "$(jqf '.added | length' auto_whitelist_verdict.json)" 6000
  run_step finalize
  check "finalize passes" eq "$?" 0
  finish_case promote_many_exceptions
}

scenario_stable_start_conforming() {
  begin stable_start_conforming
  one_eligible 7 3
  run_step setup
  run_step teardown
  check "conforming verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" conforming
  check "nothing learned" no_file "$STUB_DIR/augment_called"
  check "iteration advances" eq "$(jqf '.iteration' auto_whitelist_state.json)" 8
  run_step finalize
  check "finalize passes" eq "$?" 0
  finish_case stable_start_conforming
}

scenario_learning_settles() {
  begin learning_settles
  one_eligible 4 2
  run_step setup
  check "mode learning" eq "$(jqf '.start_mode' auto_whitelist_config.json)" learning
  run_step teardown
  check "learning verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" learning
  check "a run with nothing new is stable" eq "$(jqf '.run_stable' auto_whitelist_verdict.json)" true
  check "third stable run: next run enforces" eq "$(jqf '"\(.stable_count)/\(.mode)/\(.mode_reason)"' auto_whitelist_state.json)" "3/enforcing/stable"
  check "announced" file_has "$CASE_DIR/teardown.out" "the next run ENFORCES it"
  finish_case learning_settles
}

scenario_learning_new_endpoint_resets() {
  begin learning_new_endpoint_resets
  one_eligible 4 2
  run_step setup
  gist_exception
  run_step teardown
  check "stable count reset" eq "$(jqf '"\(.stable_count)/\(.mode)"' auto_whitelist_state.json)" "0/learning"
  check "gist learned while learning" eq "$(jqf '[.whitelists[0].endpoints[].domain] | index("gist.githubusercontent.com") != null' auto_whitelist.json)" true
  run_step finalize
  check "finalize passes while learning" eq "$?" 0
  finish_case learning_new_endpoint_resets
}

scenario_max_iterations() {
  begin max_iterations
  one_eligible 24 0
  run_step setup
  check "still learning at 24/25" eq "$(jqf '.start_mode' auto_whitelist_config.json)" learning
  gist_exception
  run_step teardown
  check "next run enforces by max_iterations" eq "$(jqf '"\(.iteration)/\(.mode)/\(.mode_reason)"' auto_whitelist_state.json)" "25/enforcing/max_iterations"
  check "warned" file_has "$CASE_DIR/teardown.out" "without settling"
  # The next run starts enforcing.
  finish_case max_iterations
}

scenario_selects_only_trusted_artifact() {
  begin selects_only_trusted_artifact
  # Newest first: a fork, another branch, another workflow, a
  # pull_request_target run, then the trusted one.
  add_artifact 505 8005 "2026-09-28T15:00:00Z" "$BRANCH" true
  add_run 8005 pull_request "$WORKFLOW" "$BRANCH" true
  add_artifact 504 8004 "2026-09-28T14:00:00Z" "feature-x" false
  add_run 8004 push "$WORKFLOW" "feature-x"
  add_artifact 503 8003 "2026-09-28T13:00:00Z" "$BRANCH" false
  add_run 8003 workflow_dispatch ".github/workflows/other.yml" "$BRANCH"
  add_artifact 502 8002 "2026-09-28T12:00:00Z" "$BRANCH" false
  add_run 8002 pull_request_target "$WORKFLOW" "$BRANCH"
  add_artifact 501 8001 "2026-09-28T10:00:00Z" "$BRANCH" false
  add_run 8001 workflow_dispatch "$WORKFLOW" "$BRANCH"
  add_download 8001 3 1 2
  # This run's own artifact is never used.
  add_artifact 506 "$RUN_ID" "2026-09-29T11:00:00Z" "$BRANCH" false
  run_step setup
  check "setup succeeds" eq "$?" 0
  check "the trusted artifact is chosen" eq "$(jqf '.source.run.id' auto_whitelist_config.json)" 8001
  check "fork skipped" file_has "$CASE_DIR/setup.out" "produced by a fork"
  check "other branch skipped" file_has "$CASE_DIR/setup.out" "produced on branch feature-x"
  check "other workflow skipped" file_has "$CASE_DIR/setup.out" "produced by workflow .github/workflows/other.yml"
  check "pull_request_target skipped" file_has "$CASE_DIR/setup.out" "produced by a pull_request_target run"
  check "only the artifacts of this pool, OS and architecture are listed" file_has "$STUB_DIR/calls.log" "artifacts?name=$ARTIFACT&"
  finish_case selects_only_trusted_artifact
}

scenario_no_trusted_artifact_starts_new() {
  begin no_trusted_artifact_starts_new
  add_artifact 505 8005 "2026-09-28T15:00:00Z" "feature-x" false
  add_run 8005 push "$WORKFLOW" "feature-x"
  run_step setup
  check "setup succeeds" eq "$?" 0
  check "first run" eq "$(jqf '.start_reason' auto_whitelist_config.json)" first_run
  finish_case no_trusted_artifact_starts_new
}

scenario_pool_name_carries_os_and_arch() {
  begin pool_name_carries_os_and_arch
  run_step setup RUNNER_OS=Windows RUNNER_ARCH=ARM64
  check "effective artifact name" eq "$(jqf '.artifact_name' auto_whitelist_config.json)" "$POOL-windows-arm64"
  finish_case pool_name_carries_os_and_arch
}

expect_setup_failure() {
  # expect_setup_failure NAME TEXT
  run_step setup
  check "setup fails" eq "$?" 1
  check "setup explains: $2" file_has "$CASE_DIR/setup.out" "$2"
  check "no whitelist is loaded" no_file "$STUB_DIR/loaded.json"
}

scenario_list_refused_by_allow_list() {
  begin list_refused_by_allow_list
  echo "gh: Although you appear to have the correct authorization credentials, the \`acme\` organization has an IP allow list enabled, and your IP address is not permitted to access this resource. (HTTP 403)" > "$STUB_DIR/fail_list"
  expect_setup_failure list_refused_by_allow_list "Set wait_for_api: true"
  check "no wait without wait_for_api" eq "$(artifact_calls)" 1
  finish_case list_refused_by_allow_list
}

ALLOW_LIST_REFUSAL="gh: Although you appear to have the correct authorization credentials, the \`acme\` organization has an IP allow list enabled, and your IP address is not permitted to access this resource. (HTTP 403)"

artifact_calls() { grep -c "/actions/artifacts?" "$STUB_DIR/calls.log"; }

scenario_allow_list_wait_then_listed() {
  begin allow_list_wait_then_listed
  echo "$ALLOW_LIST_REFUSAL" > "$STUB_DIR/refuse_list"
  echo 2 > "$STUB_DIR/refuse_list_times"
  run_step setup AW_WAIT_FOR_API=true AW_ALLOW_LIST_INTERVAL=0
  check "setup succeeds once the runner is allowed" eq "$?" 0
  check "mode learning/first_run" eq "$(jqf '.start_mode + "/" + .start_reason' auto_whitelist_config.json)" "learning/first_run"
  check "the wait is logged" file_has "$CASE_DIR/setup.out" "does not list this runner yet (attempt 1 of 20)"
  check "the wait ends on attempt 3" file_has "$CASE_DIR/setup.out" "answers this runner (attempt 3)"
  check "three probes, then the listing" eq "$(artifact_calls)" 4
  finish_case allow_list_wait_then_listed
}

scenario_allow_list_wait_exhausted() {
  begin allow_list_wait_exhausted
  echo "$ALLOW_LIST_REFUSAL" > "$STUB_DIR/fail_list"
  run_step setup AW_WAIT_FOR_API=true AW_ALLOW_LIST_ATTEMPTS=3 AW_ALLOW_LIST_INTERVAL=0
  check "setup fails" eq "$?" 1
  check "says it waited" file_has "$CASE_DIR/setup.out" "after waiting for EDAMAME Hub to allow this runner"
  check "three probes, then the listing" eq "$(artifact_calls)" 4
  check "no whitelist is loaded" no_file "$STUB_DIR/loaded.json"
  finish_case allow_list_wait_exhausted
}

scenario_allow_list_wait_only_for_the_allow_list() {
  begin allow_list_wait_only_for_the_allow_list
  echo "gh: Server Error (HTTP 502)" > "$STUB_DIR/fail_list"
  run_step setup AW_WAIT_FOR_API=true AW_ALLOW_LIST_INTERVAL=0
  check "setup fails" eq "$?" 1
  check "the server error is reported" file_has "$CASE_DIR/setup.out" "not starting a new one in its place"
  check "one probe, then the listing" eq "$(artifact_calls)" 2
  finish_case allow_list_wait_only_for_the_allow_list
}

scenario_list_refused_disconnected() {
  begin list_refused_disconnected
  echo "gh: ... has an IP allow list enabled ... (HTTP 403)" > "$STUB_DIR/fail_list"
  run_step setup AW_DISCONNECTED=true AW_WAIT_FOR_API=true
  check "setup fails" eq "$?" 1
  check "explains disconnected mode" file_has "$CASE_DIR/setup.out" "disconnected daemon cannot"
  check "a disconnected daemon does not wait" eq "$(artifact_calls)" 1
  finish_case list_refused_disconnected
}

scenario_list_server_error() {
  begin list_server_error
  echo "gh: Server Error (HTTP 502)" > "$STUB_DIR/fail_list"
  expect_setup_failure list_server_error "not starting a new one in its place"
  finish_case list_server_error
}

scenario_run_lookup_error() {
  begin run_lookup_error
  add_artifact 501 8001 "2026-09-28T10:00:00Z" "$BRANCH" false
  echo "gh: Server Error (HTTP 500)" > "$STUB_DIR/fail_run"
  expect_setup_failure run_lookup_error "looking up run 8001"
  finish_case run_lookup_error
}

scenario_download_error() {
  begin download_error
  one_eligible 3 1
  echo "error downloading: HTTP 503" > "$STUB_DIR/fail_download"
  expect_setup_failure download_error "downloading artifact"
  finish_case download_error
}

scenario_corrupt_artifact() {
  begin corrupt_artifact
  add_artifact 501 8001 "2026-09-28T10:00:00Z" "$BRANCH" false
  add_run 8001 workflow_dispatch "$WORKFLOW" "$BRANCH"
  add_download 8001 3 1 1
  expect_setup_failure corrupt_artifact "state format"
  finish_case corrupt_artifact
}

scenario_daemon_refuses_load() {
  begin daemon_refuses_load
  touch "$STUB_DIR/refuse_load"
  run_step setup
  check "setup fails" eq "$?" 1
  check "explains" file_has "$CASE_DIR/setup.out" "the daemon refused the whitelist"
  finish_case daemon_refuses_load
}

scenario_check_refused() {
  begin check_refused
  one_eligible 7 3
  run_step setup
  echo '{"success": false, "error": "capture is not running: no traffic was observed to check against the whitelist"}' > "$STUB_DIR/evaluate.json"
  echo 2 > "$STUB_DIR/evaluate_rc"
  run_step teardown
  check "teardown records the refusal" eq "$?" 0
  check "refused verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" refused
  check "iteration unchanged" eq "$(jqf '.iteration' auto_whitelist_state.json)" 7
  run_step finalize
  check "finalize fails the job" eq "$?" 1
  check "finalize says nothing is certified" file_has "$CASE_DIR/finalize.out" "Nothing is certified"
  finish_case check_refused
}

evaluate_calls() { cat "$STUB_DIR/evaluate_count" 2>/dev/null || echo 0; }

# The daemon refreshes its session list once a minute: a session of the last
# minute before teardown is in the list only after the next refresh. The
# check is repeated until the answer changes, so the late gist fetch is
# reported.
scenario_late_session_reaches_the_check() {
  begin late_session_reaches_the_check
  one_eligible 7 3
  run_step setup
  check "mode enforcing/stable" eq "$(jqf '.start_mode + "/" + .start_reason' auto_whitelist_config.json)" "enforcing/stable"
  echo '{"success": true, "evaluated": 3, "conforming": 3, "non_conforming": []}' > "$STUB_DIR/evaluate_1.json"
  gist_exception
  run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=1
  check "teardown records the violation" eq "$?" 0
  check "the check ran again after the refresh" eq "$(evaluate_calls)" 2
  check "violation verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" violation
  check "the late gist fetch is reported" eq "$(jqf '[.non_conforming[].dst_domain] | index("gist.githubusercontent.com") != null' auto_whitelist_verdict.json)" true
  check "the teardown says the list changed" file_has "$CASE_DIR/teardown.out" "session list changed after 1s"
  run_step finalize
  check "finalize fails the job" eq "$?" 1
  finish_case late_session_reaches_the_check
}

# No refresh changes the answer within the period: it is checked as it stands.
scenario_unchanged_list_checked_after_the_period() {
  begin unchanged_list_checked_after_the_period
  one_eligible 7 3
  run_step setup
  run_step teardown AW_REFRESH_WAIT_SECS=3 AW_REFRESH_POLL_SECS=1
  check "teardown succeeds" eq "$?" 0
  check "one check, then one per second of the period" eq "$(evaluate_calls)" 4
  check "conforming verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" conforming
  check "the teardown says the list did not change" file_has "$CASE_DIR/teardown.out" "did not change within 3s"
  run_step finalize
  check "finalize passes" eq "$?" 0
  finish_case unchanged_list_checked_after_the_period
}

# A refusal is final: it is not repeated, and a refusal after a good answer
# wins (nothing is certified).
scenario_refusal_ends_the_wait() {
  begin refusal_ends_the_wait
  one_eligible 7 3
  run_step setup
  echo '{"success": false, "error": "capture is not running: no traffic was observed to check against the whitelist"}' > "$STUB_DIR/evaluate.json"
  echo 2 > "$STUB_DIR/evaluate_rc"
  run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=1
  check "a refused first check is not repeated" eq "$(evaluate_calls)" 1
  check "refused verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" refused
  rm -f "$STUB_DIR/evaluate_count"
  echo '{"success": true, "evaluated": 3, "conforming": 3, "non_conforming": []}' > "$STUB_DIR/evaluate_1.json"
  new_state_dir=$(wd)
  rm -f "$new_state_dir/auto_whitelist_verdict.json"
  run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=1
  check "a refusal after a good answer ends the wait" eq "$(evaluate_calls)" 2
  check "and is the verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" refused
  finish_case refusal_ends_the_wait
}

# A `sleep` that records its argument and returns at once, for the scenarios
# where only the number of waits matters; on a fake clock (now_epoch) it moves
# the clock on by its argument. It sits first on the script's PATH.
record_sleeps() {
  cat > "$CASE_DIR/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo "sleep $*" >> "$STUB_DIR/sleeps.log"
if [[ -f "$STUB_DIR/now_epoch" ]]; then
  echo $(( $(cat "$STUB_DIR/now_epoch") + $1 )) > "$STUB_DIR/now_epoch"
fi
STUB
  chmod +x "$CASE_DIR/bin/sleep"
}

lines_of() {
  local n=0
  [[ -f "$1" ]] && n=$(grep -c "" "$1")
  echo "$n"
}
sleep_calls() { lines_of "$STUB_DIR/sleeps.log"; }
augment_calls() { lines_of "$STUB_DIR/augment_called"; }

# Run the teardown once more in the same case, as if for the first time.
again() {
  rm -f "$STUB_DIR/evaluate_count" "$STUB_DIR/sleeps.log" "$STUB_DIR/augment_called" "$(wd)/auto_whitelist_verdict.json"
}

# with_checked_until JSON_VALUE: add that value to the stub's answer.
with_checked_until() {
  jq -c --argjson v "$1" '. + {checked_until: $v}' "$STUB_DIR/evaluate.json" > "$STUB_DIR/evaluate.tmp" &&
    mv "$STUB_DIR/evaluate.tmp" "$STUB_DIR/evaluate.json"
}

REFRESHED="The daemon refreshed its session list for this check"

# A "checked_until" stamped by the stub at the second of the call.
STAMPED='"@CALL_TIME@.123456Z"'

# From edamame_posture 2.3.5 the daemon refreshes its session list for each
# check and says in the answer up to when ("checked_until"). Such an answer is
# final: one call and no wait, whatever the period.
scenario_refreshed_answer_is_checked_once() {
  begin refreshed_answer_is_checked_once
  one_eligible 7 3
  run_step setup
  record_sleeps
  local suffix until
  for suffix in ".123456Z" "Z" ".123456789+00:00"; do
    again
    gist_exception
    with_checked_until "\"@CALL_TIME@$suffix\""
    run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=1
    check "$suffix: teardown records the violation" eq "$?" 0
    until="$(cat "$STUB_DIR/call_time")$suffix"
    check "$until: one check" eq "$(evaluate_calls)" 1
    check "$until: no wait" eq "$(sleep_calls)" 0
    check "$until: the teardown says the list was read for the check" file_has "$CASE_DIR/teardown.out" "^$REFRESHED (the call took [0-9]*s): "
    check "$until: and by when" file_has_text "$CASE_DIR/teardown.out" ": the answer holds the traffic the capture had received by $until."
    check "$until: nothing about a repeat" file_lacks "$CASE_DIR/teardown.out" "The daemon's session list"
    check "$until: violation verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" violation
    check "$until: the gist fetch is reported" eq "$(jqf '[.non_conforming[].dst_domain] | index("gist.githubusercontent.com") != null' auto_whitelist_verdict.json)" true
  done
  # Windows tools can end the answer's lines with CR LF: still one answer.
  again
  gist_exception
  with_checked_until "$STAMPED"
  { tr -d '\n' < "$STUB_DIR/evaluate.json"; printf '\r\n'; } > "$STUB_DIR/evaluate.tmp" && mv "$STUB_DIR/evaluate.tmp" "$STUB_DIR/evaluate.json"
  run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=1
  check "CR LF: one check" eq "$(evaluate_calls)" 1
  check "CR LF: the time is logged without the CR" file_has "$CASE_DIR/teardown.out" "had received by $(cat "$STUB_DIR/call_time").123456Z[.]$"
  check "CR LF: violation verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" violation
  run_step finalize
  check "finalize fails the job" eq "$?" 1
  finish_case refreshed_answer_is_checked_once
}

# A learning run against such a daemon: one check, then the learning call.
scenario_refreshed_learning_run_makes_two_calls() {
  begin refreshed_learning_run_makes_two_calls
  one_eligible 4 2
  run_step setup
  record_sleeps
  gist_exception
  with_checked_until "$STAMPED"
  run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=1
  check "teardown succeeds" eq "$?" 0
  check "one check" eq "$(evaluate_calls)" 1
  check "one learning call" eq "$(augment_calls)" 1
  check "no wait" eq "$(sleep_calls)" 0
  check "learning verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" learning
  check "gist learned" eq "$(jqf '[.whitelists[0].endpoints[].domain] | index("gist.githubusercontent.com") != null' auto_whitelist.json)" true
  finish_case refreshed_learning_run_makes_two_calls
}

# Anything else in the place of that time is read as an older daemon, which
# answers from the list it has: the check is repeated as before. That covers
# no key, null, a number, an empty string, and a text that is not a whole UTC
# time (a wrong reading must repeat, never skip the repeat). The times are
# after any call, so only their shape repeats the check.
scenario_answer_without_refresh_time_is_repeated() {
  begin answer_without_refresh_time_is_repeated
  one_eligible 7 3
  run_step setup
  record_sleeps
  local value
  for value in absent null 1765010467 '""' '"soon"' '"2099-12-06 08:41:07 UTC"' \
    '"2099-12-06T09:41:07+01:00"' '"2099-12-06T08:41:07Z\n"' '" 2099-12-06T08:41:07Z"' \
    true '["2099-12-06T08:41:07Z"]' '{"at": "2099-12-06T08:41:07Z"}'; do
    again
    echo '{"success": true, "evaluated": 3, "conforming": 3, "non_conforming": []}' > "$STUB_DIR/evaluate.json"
    [[ "$value" == absent ]] || with_checked_until "$value"
    run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=5
    check "$value: teardown succeeds" eq "$?" 0
    check "$value: one check, then one per wait of the period" eq "$(evaluate_calls)" 3
    check "$value: two waits" eq "$(sleep_calls)" 2
    check "$value: the teardown says the list did not change" file_has "$CASE_DIR/teardown.out" "did not change within 10s"
    check "$value: not read as refreshed" file_lacks "$CASE_DIR/teardown.out" "$REFRESHED"
    check "$value: conforming verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" conforming
  done
  finish_case answer_without_refresh_time_is_repeated
}

# The time counts only on an answer that is one JSON object, a success with
# its counts. Any other output that carries it is not trusted as refreshed:
# such a success whose time is misplaced is repeated as for an older daemon;
# an answer the script cannot read whole is refused at once, and the job does
# not pass on it.
scenario_malformed_answer_with_refresh_time_is_not_trusted() {
  begin malformed_answer_with_refresh_time_is_not_trusted
  one_eligible 7 3
  run_step setup
  record_sleeps
  local until="$STAMPED" answer
  local answers=(
    "{\"success\": true, \"evaluated\": 3, \"non_conforming\": [], \"checked_until\": $until} {\"success\": true, \"evaluated\": 3, \"non_conforming\": [], \"checked_until\": $until}"
    "{\"success\": false, \"error\": \"capture is not running\"} {\"success\": true, \"evaluated\": 3, \"non_conforming\": [], \"checked_until\": $until}"
    "{\"success\": true, \"non_conforming\": [], \"checked_until\": $until}"
    "{\"success\": true, \"evaluated\": \"3\", \"non_conforming\": [], \"checked_until\": $until}"
    "{\"success\": true, \"evaluated\": 3, \"checked_until\": $until}"
    "{\"success\": true, \"evaluated\": 3, \"non_conforming\": 0, \"checked_until\": $until}"
    "{\"success\": \"true\", \"evaluated\": 3, \"non_conforming\": [], \"checked_until\": $until}"
    "{\"success\": true, \"evaluated\": 3, \"non_conforming\": [], \"result\": {\"checked_until\": $until}}"
  )
  for answer in "${answers[@]}"; do
    again
    printf '%s\n' "$answer" > "$STUB_DIR/evaluate.json"
    run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=5
    check "$answer: not read as refreshed" file_lacks "$CASE_DIR/teardown.out" "$REFRESHED"
    if jq -e -s 'length == 1 and (.[0] | type == "object" and .success == true
        and (.evaluated | type) == "number" and (.non_conforming | type) == "array")' "$STUB_DIR/evaluate.json" >/dev/null 2>&1; then
      check "$answer: repeated as for an older daemon" eq "$(evaluate_calls)" 3
    else
      check "$answer: one check" eq "$(evaluate_calls)" 1
      check "$answer: refused verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" refused
    fi
  done
  # Output the script cannot read as one answer: a line before the JSON, an
  # array. Never refreshed, and the job does not pass on it.
  for answer in "posture: connecting to the daemon
{\"success\": true, \"evaluated\": 3, \"non_conforming\": [], \"checked_until\": $until}" \
    "[{\"success\": true, \"evaluated\": 3, \"non_conforming\": [], \"checked_until\": $until}]"; do
    again
    printf '%s\n' "$answer" > "$STUB_DIR/evaluate.json"
    run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=5
    check "${answer:0:12}: the teardown fails" eq "$?" 1
    check "${answer:0:12}: not read as refreshed" file_lacks "$CASE_DIR/teardown.out" "$REFRESHED"
    check "${answer:0:12}: no verdict" no_file "$(wd)/auto_whitelist_verdict.json"
  done
  finish_case malformed_answer_with_refresh_time_is_not_trusted
}

# The reasons an edamame_posture 2.3.5 daemon gives when it refuses a check.
REFUSALS=(
  "capture is not running: no traffic was observed to check against the whitelist"
  "capture was being started, stopped or restarted, or its sessions cleared or its filter changed, until the check's bound ran out: its traffic was not checked against the whitelist"
  "capture stopped or restarted, or its sessions were cleared or its filter changed, while the check ran and again while it tried once more: its traffic was not checked against the whitelist; run the check again"
  "the session list could not be refreshed, so the latest traffic was not checked: the session refresh did not finish within the check's bound of 180 s"
  "the session list could not be refreshed, so the latest traffic was not checked: the capture pass in progress did not finish within the check's bound of 180 s, of which 12 s went to the check's look at the capture and any earlier attempt"
  "demo mode: the sessions served are fixtures, not traffic the capture observed; no whitelist check or learn runs while it is on"
  "the session filter in force is local only, so the capture keeps no internet session: set the session filter to global or all, then check again; its traffic was not checked against the whitelist"
)

# A refusal is final whatever its reason: one call, no wait, nothing learned,
# and the job fails with the daemon's reason after the action's own sentence.
scenario_refusal_reasons_fail_the_job_as_they_are() {
  begin refusal_reasons_fail_the_job_as_they_are
  one_eligible 4 2
  run_step setup
  record_sleeps
  echo 2 > "$STUB_DIR/evaluate_rc"
  local reason
  for reason in "${REFUSALS[@]}"; do
    again
    jq -n --arg e "$reason" '{success: false, error: $e}' > "$STUB_DIR/evaluate.json"
    run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=1
    check "${reason%%:*}: teardown records the refusal" eq "$?" 0
    check "${reason%%:*}: one check" eq "$(evaluate_calls)" 1
    check "${reason%%:*}: no wait" eq "$(sleep_calls)" 0
    check "${reason%%:*}: nothing learned" eq "$(augment_calls)" 0
    check "${reason%%:*}: refused verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" refused
    check "${reason%%:*}: the reason is recorded as it is" eq "$(jqf '.error' auto_whitelist_verdict.json)" "$reason"
    check "${reason%%:*}: the teardown gives the reason" file_has_text "$CASE_DIR/teardown.out" "Result: NOT CERTIFIED: $reason"
    run_step finalize
    check "${reason%%:*}: finalize fails the job" eq "$?" 1
    check "${reason%%:*}: finalize gives the reason after its own sentence" file_has_text "$CASE_DIR/finalize.out" "::error::auto_whitelist: this job's traffic could not be checked against the whitelist: $reason. Nothing is certified."
  done
  # A refusal stays one whatever else the answer carries.
  again
  jq -n --arg e "${REFUSALS[0]}" '{success: false, error: $e, checked_until: "@CALL_TIME@.123456Z"}' > "$STUB_DIR/evaluate.json"
  run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=1
  check "a refusal with a time: one check" eq "$(evaluate_calls)" 1
  check "a refusal with a time: refused verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" refused
  check "a refusal with a time: not read as refreshed" file_lacks "$CASE_DIR/teardown.out" "$REFRESHED"
  # The same with a posture that exits 0: the answer decides, not the exit.
  again
  echo 0 > "$STUB_DIR/evaluate_rc"
  run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=1
  check "a refusal with exit 0: one check" eq "$(evaluate_calls)" 1
  check "a refusal with exit 0: refused verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" refused
  run_step finalize
  check "a refusal with exit 0: finalize fails the job" eq "$?" 1
  finish_case refusal_reasons_fail_the_job_as_they_are
}

# The period is time on the clock, the calls included. Against a daemon whose
# checks take 3 s each, a 3 s period with a wait of 1 s ends after the second
# repeat (it started 5 s after the first answer). Counting the waits alone
# would make three repeats; ending on the time a call itself took would end
# after the first, which started only 1 s after the first answer.
scenario_slow_checks_count_toward_the_period() {
  begin slow_checks_count_toward_the_period
  one_eligible 7 3
  run_step setup
  echo 3 > "$STUB_DIR/evaluate_delay"
  run_step teardown AW_REFRESH_WAIT_SECS=3 AW_REFRESH_POLL_SECS=1
  check "teardown succeeds" eq "$?" 0
  check "one check, then two repeats" eq "$(evaluate_calls)" 3
  check "conforming verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" conforming
  check "the teardown says the list did not change" file_has "$CASE_DIR/teardown.out" "did not change within 3s"
  finish_case slow_checks_count_toward_the_period
}

# The repeat counts a call's time one second short, since a call of a few
# hundred milliseconds reads as one second when the second changes while it
# runs: a call of N seconds adds N - 1 to the period, and a call of 1 s or
# less adds nothing. On a fake clock where every call takes N seconds and
# every wait its own length, a period of 4 s with waits of 1 s makes four
# repeats with calls of 0 or 1 s (as against a daemon that answers at once),
# three with calls of 2 s and two with calls of 3 s. Each time the last call
# starts a full period or more after the first answer.
scenario_repeat_counts_each_call_one_second_short() {
  begin repeat_counts_each_call_one_second_short
  one_eligible 7 3
  run_step setup
  record_sleeps
  wrap_posture
  local variant seconds repeats first_answer last_start
  for variant in "0 4" "1 4" "2 3" "3 2"; do
    read -r seconds repeats <<< "$variant"
    again
    : > "$STUB_DIR/check_times.log"
    fake_clock 1765000000
    echo "$seconds" > "$STUB_DIR/call_seconds"
    run_step teardown AW_REFRESH_WAIT_SECS=4 AW_REFRESH_POLL_SECS=1
    check "calls of ${seconds}s: teardown succeeds" eq "$?" 0
    check "calls of ${seconds}s: $repeats repeats" eq "$(evaluate_calls)" "$((repeats + 1))"
    check "calls of ${seconds}s: a wait before each" eq "$(sleep_calls)" "$repeats"
    first_answer=$(grep '^end ' "$STUB_DIR/check_times.log" | head -1 | cut -d' ' -f2)
    last_start=$(grep '^start ' "$STUB_DIR/check_times.log" | tail -1 | cut -d' ' -f2)
    check "calls of ${seconds}s: the last call starts a full period after the first answer ($first_answer, $last_start)" \
      between "$((last_start - first_answer))" 4 1000
    check "calls of ${seconds}s: the list did not change" file_has "$CASE_DIR/teardown.out" "did not change within 4s"
  done
  finish_case repeat_counts_each_call_one_second_short
}

CHECKING="Checking this job's traffic since 2026-09-29T10:00:00Z against the whitelist. With edamame_posture 2.3.5 and later the daemon refreshes its session list first, which can take up to about three minutes."

# The call to a daemon that refreshes its list for the check can take minutes:
# the teardown says what it is doing before the first call, once.
scenario_check_is_announced_before_the_first_call() {
  begin check_is_announced_before_the_first_call
  one_eligible 7 3
  run_step setup
  record_sleeps
  with_checked_until "$STAMPED"
  run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=5
  check "one call" eq "$(evaluate_calls)" 1
  check "said before the call" file_has_text "$STUB_DIR/teardown_at_call_1.out" "$CHECKING"
  check "said once" eq "$(grep -cF -- "$CHECKING" "$CASE_DIR/teardown.out")" 1
  again
  echo '{"success": true, "evaluated": 3, "conforming": 3, "non_conforming": []}' > "$STUB_DIR/evaluate.json"
  run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=5
  check "an older daemon: three calls" eq "$(evaluate_calls)" 3
  check "an older daemon: said before the first call" file_has_text "$STUB_DIR/teardown_at_call_1.out" "$CHECKING"
  check "an older daemon: said once" eq "$(grep -cF -- "$CHECKING" "$CASE_DIR/teardown.out")" 1
  finish_case check_is_announced_before_the_first_call
}

SETUP_PAST_RETENTION="before the check. The traffic of this job that ended more than 2 hours before the check may not have been checked or learned"
RETENTION_WHY="the daemon's session list keeps a session for about 2 hours after its last packet, whether or not it is in the whitelist, and a host past 100,000 sessions drops some earlier. The result covers the sessions the daemon still held."

retention_warnings() { grep -c -- "^::warning::auto_whitelist: this job's setup was .* $SETUP_PAST_RETENTION" "$CASE_DIR/teardown.out"; }

# The setup records its moment in seconds beside the time, as it was given.
scenario_setup_records_its_epoch() {
  begin setup_records_its_epoch
  run_step setup EDAMAME_POSTURE_SETUP_EPOCH=1759140000
  check "setup succeeds" eq "$?" 0
  check "the epoch that came with the setup time is kept" eq "$(jqf '.setup_epoch' auto_whitelist_config.json)" 1759140000
  check "the setup time is unchanged" eq "$(jqf '.setup_time' auto_whitelist_config.json)" "2026-09-29T10:00:00Z"
  run_step setup EDAMAME_POSTURE_SETUP_EPOCH=001759140000
  check "leading zeros are not read as octal" eq "$(jqf '.setup_epoch' auto_whitelist_config.json)" 1759140000
  run_step setup
  check "a setup time without its epoch: unknown" eq "$(jqf '.setup_epoch' auto_whitelist_config.json)" null
  local bad
  for bad in soon -5 1.5 "1759140000 " 17591400001759140000; do
    run_step setup "EDAMAME_POSTURE_SETUP_EPOCH=$bad"
    check "'$bad': setup succeeds" eq "$?" 0
    check "'$bad' is not an epoch: unknown" eq "$(jqf '.setup_epoch' auto_whitelist_config.json)" null
  done
  # No setup time from the job: this step's own clock, for both.
  local before after epoch
  before=$(date -u +%s)
  run_step setup EDAMAME_POSTURE_SETUP_TIME= EDAMAME_POSTURE_SETUP_EPOCH=1759140000
  after=$(date -u +%s)
  epoch=$(jqf '.setup_epoch' auto_whitelist_config.json)
  check "without a setup time the clock is recorded" between "${epoch:-0}" "$before" "$after"
  check "and the time beside it is a UTC time" utc_second "$(jqf '.setup_time' auto_whitelist_config.json)"
  finish_case setup_records_its_epoch
}

# The daemon's session list keeps a session for about 2 h after its last
# packet, whether or not it is in the whitelist (and a busy host drops some
# earlier). A job whose setup is further back than that at the check is told,
# once, that its sessions that ended earlier may not have been checked, and
# why; the verdict is what it would be without the warning.
scenario_long_job_is_told_what_was_not_checked() {
  begin long_job_is_told_what_was_not_checked
  one_eligible 7 3
  local now
  now=$(date -u +%s)
  # Two hours and five minutes before the check.
  run_step setup "EDAMAME_POSTURE_SETUP_EPOCH=$((now - 7500))"
  run_step teardown
  check "teardown succeeds" eq "$?" 0
  check "one warning" eq "$(retention_warnings)" 1
  check "it says how long ago the setup was" file_has "$CASE_DIR/teardown.out" "this job's setup was 2 h 5 min before the check"
  check "it says what may not have been checked" file_has_text "$CASE_DIR/teardown.out" "ended more than 2 hours before the check may not have been checked or learned: $RETENTION_WHY"
  check "the job summary says it too" file_has_text "$CASE_DIR/summary.md" "This job's setup was 2 h 5 min before the check. The traffic of this job that ended more than 2 hours before the check may not have been checked or learned: $RETENTION_WHY"
  check "conforming verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" conforming
  cp "$(wd)/auto_whitelist_verdict.json" "$CASE_DIR/verdict_long.json"
  run_step finalize
  check "finalize passes" eq "$?" 0

  # The same job, set up an hour before the check: no warning, same verdict.
  : > "$CASE_DIR/summary.md"
  run_step setup "EDAMAME_POSTURE_SETUP_EPOCH=$((now - 3600))"
  run_step teardown
  check "a younger job: teardown succeeds" eq "$?" 0
  check "a younger job: no warning" eq "$(retention_warnings)" 0
  check "a younger job: nothing in the summary" file_lacks "$CASE_DIR/summary.md" "before the check"
  check "the verdict is the same with and without the warning" cmp -s "$(wd)/auto_whitelist_verdict.json" "$CASE_DIR/verdict_long.json"

  # A violation stays a violation, with the warning beside it.
  run_step setup "EDAMAME_POSTURE_SETUP_EPOCH=$((now - 7500))"
  gist_exception
  run_step teardown
  check "a long job with a violation: one warning" eq "$(retention_warnings)" 1
  check "a long job with a violation: violation verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" violation
  run_step finalize
  check "a long job with a violation: finalize fails the job" eq "$?" 1

  # A refusal already says that nothing was checked.
  run_step setup "EDAMAME_POSTURE_SETUP_EPOCH=$((now - 7500))"
  echo '{"success": false, "error": "capture is not running: no traffic was observed to check against the whitelist"}' > "$STUB_DIR/evaluate.json"
  echo 2 > "$STUB_DIR/evaluate_rc"
  run_step teardown
  check "a long job whose check is refused: refused verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" refused
  check "a long job whose check is refused: no second message" eq "$(retention_warnings)" 0
  finish_case long_job_is_told_what_was_not_checked
}

# A learning run is told as well: what may not have been checked may not have
# been learned either.
scenario_long_learning_job_is_told_too() {
  begin long_learning_job_is_told_too
  one_eligible 4 2
  local now
  now=$(date -u +%s)
  run_step setup "EDAMAME_POSTURE_SETUP_EPOCH=$((now - 7500))"
  gist_exception
  run_step teardown
  check "teardown succeeds" eq "$?" 0
  check "one warning" eq "$(retention_warnings)" 1
  check "learning verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" learning
  check "gist learned" eq "$(jqf '[.whitelists[0].endpoints[].domain] | index("gist.githubusercontent.com") != null' auto_whitelist.json)" true
  run_step finalize
  check "finalize passes" eq "$?" 0
  finish_case long_learning_job_is_told_too
}

# Without the setup's epoch the age of the job is unknown: no warning, however
# old the setup time reads (it is never parsed).
scenario_unknown_setup_epoch_does_not_warn() {
  begin unknown_setup_epoch_does_not_warn
  one_eligible 7 3
  run_step setup
  check "the setup time is months old" eq "$(jqf '.setup_time' auto_whitelist_config.json)" "2026-09-29T10:00:00Z"
  check "and came without its epoch" eq "$(jqf '.setup_epoch' auto_whitelist_config.json)" null
  run_step teardown
  check "no epoch: teardown succeeds" eq "$?" 0
  check "no epoch: no warning" eq "$(retention_warnings)" 0
  check "no epoch: conforming verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" conforming
  # A config written without the key, and one whose value is not a number.
  local edit
  for edit in 'del(.setup_epoch)' '.setup_epoch = "soon"' '.setup_epoch = -5' '.setup_epoch = 1.5' '.setup_epoch = [1]' \
    '.setup_epoch = "1759140000"' '.setup_epoch = "001759140000"'; do
    jq "$edit" "$(wd)/auto_whitelist_config.json" > "$(wd)/config.tmp" && mv "$(wd)/config.tmp" "$(wd)/auto_whitelist_config.json"
    run_step teardown
    check "$edit: teardown succeeds" eq "$?" 0
    check "$edit: no warning" eq "$(retention_warnings)" 0
    check "$edit: conforming verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" conforming
  done
  # The same config with an epoch more than two hours back does warn.
  jq --argjson e "$(($(date -u +%s) - 7500))" '.setup_epoch = $e' "$(wd)/auto_whitelist_config.json" > "$(wd)/config.tmp" && mv "$(wd)/config.tmp" "$(wd)/auto_whitelist_config.json"
  run_step teardown
  check "with an old epoch: one warning" eq "$(retention_warnings)" 1
  finish_case unknown_setup_epoch_does_not_warn
}

# A `date` that reads a fake clock: `date -u +%s` reads now_epoch and
# `date -u +%Y-%m-%dT%H:%M:%SZ` reads now_utc, each when its file is there;
# every other call goes to the real one. It sits first on the script's PATH.
fake_date() {
  cat > "$CASE_DIR/bin/date" <<'STUB'
#!/usr/bin/env bash
if [[ $# -eq 2 && "$1" == "-u" && "$2" == "+%s" && -f "$STUB_DIR/now_epoch" ]]; then
  cat "$STUB_DIR/now_epoch"
  exit 0
fi
if [[ $# -eq 2 && "$1" == "-u" && "$2" == "+%Y-%m-%dT%H:%M:%SZ" && -f "$STUB_DIR/now_utc" ]]; then
  cat "$STUB_DIR/now_utc"
  exit 0
fi
PATH="${PATH#*:}" exec date "$@"
STUB
  chmod +x "$CASE_DIR/bin/date"
}

# fake_clock EPOCH: `date -u +%s` reads EPOCH.
fake_clock() {
  echo "$1" > "$STUB_DIR/now_epoch"
  fake_date
}

# fake_utc_time TIME: `date -u +%Y-%m-%dT%H:%M:%SZ` reads TIME.
fake_utc_time() {
  echo "$1" > "$STUB_DIR/now_utc"
  fake_date
}

# Both moments are read to the second, so exactly two hours between them can
# hold a session that ended more than two hours before the daemon read its
# list: that warns. One second less does not. A clock behind the setup is no
# age.
scenario_two_hours_to_the_second() {
  begin two_hours_to_the_second
  one_eligible 7 3
  run_step setup EDAMAME_POSTURE_SETUP_EPOCH=1765000000
  fake_clock 1765007199
  run_step teardown
  check "1 h 59 min 59 s: teardown succeeds" eq "$?" 0
  check "1 h 59 min 59 s: no warning" eq "$(retention_warnings)" 0
  fake_clock 1765007200
  run_step teardown
  check "2 h: teardown succeeds" eq "$?" 0
  check "2 h: one warning" eq "$(retention_warnings)" 1
  check "2 h: it gives the age" file_has "$CASE_DIR/teardown.out" "this job's setup was 2 h 0 min before the check"
  check "2 h: conforming verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" conforming
  fake_clock 1764999000
  run_step teardown
  check "a clock behind the setup: teardown succeeds" eq "$?" 0
  check "a clock behind the setup: no warning" eq "$(retention_warnings)" 0
  finish_case two_hours_to_the_second
}

# teardown_outcome: what a teardown leaves for the steps after it and for
# the next run (the files of the artifact, the exports), the time the state
# was written aside.
teardown_outcome() {
  local f
  jq -S 'del(.updated_at)' "$(wd)/auto_whitelist_state.json"
  for f in auto_whitelist_verdict.json auto_whitelist_added.json auto_whitelist_non_conforming.json auto_whitelist.json; do
    jq -S . "$(wd)/$f"
  done
  grep '^AUTO_WHITELIST_' "$CASE_DIR/github_env"
}

# The same answer, taken at once (it says the list was refreshed) or after
# the repeat (it does not): the same verdict, files, exports and exits, in
# every mode.
scenario_one_call_and_repeat_reach_the_same_outcome() {
  begin one_call_and_repeat_reach_the_same_outcome
  local variant iteration stable answer promote with rc_teardown rc_finalize
  for variant in "7 3 clean false" "7 3 gist false" "7 3 gist true" "4 2 gist false" "4 2 clean false" "0 0 gist false"; do
    read -r iteration stable answer promote <<< "$variant"
    for with in key repeat; do
      new_case "one_call_and_repeat_reach_the_same_outcome-$with"
      if ((iteration > 0)); then
        one_eligible "$iteration" "$stable"
      fi
      run_step setup
      record_sleeps
      [[ "$answer" == gist ]] && gist_exception
      [[ "$with" == key ]] && with_checked_until "$STAMPED"
      run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=5 "AW_PROMOTE=$promote"
      rc_teardown=$?
      run_step finalize
      rc_finalize=$?
      teardown_outcome > "$BASE_TMP/outcome-$with"
      echo "teardown $rc_teardown finalize $rc_finalize" >> "$BASE_TMP/outcome-$with"
      if [[ "$with" == key ]]; then
        check "$variant: one call with the time" eq "$(evaluate_calls)" 1
      else
        check "$variant: the repeat without it" eq "$(evaluate_calls)" 3
      fi
    done
    check "$variant: the same outcome" cmp -s "$BASE_TMP/outcome-key" "$BASE_TMP/outcome-repeat"
  done
  finish_case one_call_and_repeat_reach_the_same_outcome
}

# A posture command in front of the stub: it records when each check starts
# and ends (seconds since the epoch), and answers the learning call with
# augment_answer.json when that file exists.
wrap_posture() {
  mv "$CASE_DIR/bin/edamame_posture" "$CASE_DIR/bin/edamame_posture.stub"
  cat > "$CASE_DIR/bin/edamame_posture" <<'STUB'
#!/usr/bin/env bash
d="$STUB_DIR"
if [[ "$1" == "augment-custom-whitelists-from-file" && -f "$d/augment_answer.json" ]]; then
  echo "posture $*" >> "$d/calls.log"
  echo called >> "$d/augment_called"
  cat "$d/augment_answer.json"
  exit 0
fi
if [[ "$1" == "evaluate-custom-whitelists-from-file" ]]; then
  echo "start $(date -u +%s)" >> "$d/check_times.log"
fi
rc=0
"$(dirname "$0")/edamame_posture.stub" "$@" || rc=$?
if [[ "$1" == "evaluate-custom-whitelists-from-file" ]]; then
  echo "end $(date -u +%s)" >> "$d/check_times.log"
  # clock_after_check: what the fake clock reads once the check has answered
  # (a check that took that long).
  if [[ -f "$d/clock_after_check" ]]; then cp "$d/clock_after_check" "$d/now_epoch"; fi
fi
exit "$rc"
STUB
  chmod +x "$CASE_DIR/bin/edamame_posture"
}

# An answer the script cannot take as one JSON document is never read as
# refreshed, whatever it carries, and the job does not pass on it: output
# after the answer (a log line on stdout), and an answer cut short.
scenario_output_around_a_refreshed_answer_fails_closed() {
  begin output_around_a_refreshed_answer_fails_closed
  one_eligible 7 3
  run_step setup
  record_sleeps
  local good='{"success": true, "evaluated": 3, "non_conforming": [], "checked_until": "@CALL_TIME@.123456Z"}'
  local answer
  for answer in "$good
posture: done" \
    "${good%?}" \
    "$good $good"; do
    again
    printf '%s\n' "$answer" > "$STUB_DIR/evaluate.json"
    run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=5
    local rc_teardown=$?
    check "${answer: -14}: not read as refreshed" file_lacks "$CASE_DIR/teardown.out" "$REFRESHED"
    if ((rc_teardown == 0)); then
      run_step finalize
      check "${answer: -14}: the job fails" eq "$?" 1
    fi
  done
  # Blank lines and spaces around the one document are still one answer.
  again
  printf '\n  %s  \n\n' "$good" > "$STUB_DIR/evaluate.json"
  run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=5
  check "blank lines around: one call" eq "$(evaluate_calls)" 1
  check "blank lines around: conforming verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" conforming
  finish_case output_around_a_refreshed_answer_fails_closed
}

# Only a UTC time in the daemon's shape reads as refreshed: another offset
# (even "-00:00", the RFC 3339 unknown offset), a lowercase separator, a
# fraction without digits or a time without seconds repeats the check. The
# times are after any call, so only their shape repeats it.
scenario_near_miss_times_are_repeated() {
  begin near_miss_times_are_repeated
  one_eligible 7 3
  run_step setup
  record_sleeps
  local value
  for value in '"2099-12-06T08:41:07-00:00"' '"2099-12-06T08:41:07z"' '"2099-12-06t08:41:07Z"' \
    '"2099-12-06T08:41:07.Z"' '"2099-12-06T08:41Z"' '"2099-12-06T08:41:07+0000"' '"20991206T084107Z"'; do
    again
    echo '{"success": true, "evaluated": 3, "conforming": 3, "non_conforming": []}' > "$STUB_DIR/evaluate.json"
    with_checked_until "$value"
    run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=5
    check "$value: repeated" eq "$(evaluate_calls)" 3
    check "$value: not read as refreshed" file_lacks "$CASE_DIR/teardown.out" "$REFRESHED"
  done
  finish_case near_miss_times_are_repeated
}

# The answer decides, not the exit status: a success that says it was
# refreshed is taken at once whatever posture exits with, as the repeat
# takes a success whatever the exit.
scenario_refreshed_answer_whatever_the_exit() {
  begin refreshed_answer_whatever_the_exit
  one_eligible 7 3
  run_step setup
  record_sleeps
  local rc
  for rc in 0 1 2 127; do
    again
    gist_exception
    echo "$rc" > "$STUB_DIR/evaluate_rc"
    with_checked_until "$STAMPED"
    run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=5
    check "exit $rc: one call" eq "$(evaluate_calls)" 1
    check "exit $rc: violation verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" violation
  done
  finish_case refreshed_answer_whatever_the_exit
}

# Against an older daemon whose checks are slow, the repeat still ends with a
# call that started a full period after the first answer (that call reads a
# list refreshed after it), and makes fewer calls than counting the waits
# alone would (6 here).
scenario_slow_repeat_keeps_its_safe_end() {
  begin slow_repeat_keeps_its_safe_end
  one_eligible 7 3
  run_step setup
  wrap_posture
  echo 2 > "$STUB_DIR/evaluate_delay"
  run_step teardown AW_REFRESH_WAIT_SECS=5 AW_REFRESH_POLL_SECS=1
  check "teardown succeeds" eq "$?" 0
  local first_answer last_start calls
  first_answer=$(grep '^end ' "$STUB_DIR/check_times.log" | head -1 | cut -d' ' -f2)
  last_start=$(grep '^start ' "$STUB_DIR/check_times.log" | tail -1 | cut -d' ' -f2)
  calls=$(evaluate_calls)
  check "the last call starts a full period after the first answer ($first_answer, $last_start)" \
    between "$((last_start - first_answer))" 5 1000
  check "fewer calls than the waits alone would make ($calls)" between "$calls" 2 4
  check "the teardown says the list did not change" file_has "$CASE_DIR/teardown.out" "did not change within 5s"
  # A period no longer than a call and its wait: ending once the time counted
  # (the last call's included) reaches the period would end after a call that
  # started 1 s after the first answer.
  : > "$STUB_DIR/check_times.log"
  rm -f "$STUB_DIR/evaluate_count" "$(wd)/auto_whitelist_verdict.json"
  run_step teardown AW_REFRESH_WAIT_SECS=2 AW_REFRESH_POLL_SECS=1
  check "period 2: teardown succeeds" eq "$?" 0
  first_answer=$(grep '^end ' "$STUB_DIR/check_times.log" | head -1 | cut -d' ' -f2)
  last_start=$(grep '^start ' "$STUB_DIR/check_times.log" | tail -1 | cut -d' ' -f2)
  check "period 2: the last call starts a full period after the first answer ($first_answer, $last_start)" \
    between "$((last_start - first_answer))" 2 1000
  finish_case slow_repeat_keeps_its_safe_end
}

# The age of the job is read once the check has answered: the daemon reads
# its list during the call, which can take minutes, so a job 1 s short of two
# hours when the call starts and two hours old when it answers is warned.
scenario_age_is_read_after_the_answer() {
  begin age_is_read_after_the_answer
  one_eligible 7 3
  run_step setup EDAMAME_POSTURE_SETUP_EPOCH=1765000000
  wrap_posture
  fake_clock 1765007199
  echo 1765007200 > "$STUB_DIR/clock_after_check"
  with_checked_until "$STAMPED"
  run_step teardown
  check "teardown succeeds" eq "$?" 0
  check "one warning" eq "$(retention_warnings)" 1
  check "it gives the age at the answer" file_has "$CASE_DIR/teardown.out" "this job's setup was 2 h 0 min before the check"
  finish_case age_is_read_after_the_answer
}

# The action's "Record this job's setup time" step exports the setup time and
# the same second since the epoch, from one reading of the clock.
scenario_action_records_the_setup_epoch() {
  begin action_records_the_setup_epoch
  local block="$CASE_DIR/record_setup_time.sh" out="$CASE_DIR/github_env_step" epoch time
  awk '
    /- name: Record this job.s setup time/ { inside = 1; next }
    inside && /^    - name:/ { exit }
    inside && /^      run: \|/ { body = 1; next }
    inside && body { sub(/^        /, ""); print }
  ' "$ROOT/action.yml" > "$block"
  check "the step has a body" between "$(grep -c . "$block")" 3 50
  env GITHUB_ENV="$out" GITHUB_OUTPUT="$CASE_DIR/github_output_step" bash "$block" > "$CASE_DIR/step.out" 2>&1
  check "the step succeeds" eq "$?" 0
  epoch=$(sed -n 's/^EDAMAME_POSTURE_SETUP_EPOCH=//p' "$out")
  time=$(sed -n 's/^EDAMAME_POSTURE_SETUP_TIME=//p' "$out")
  check "the epoch is exported as digits ($epoch)" between "${epoch:-x}" 1700000000 9999999999
  check "the time is a UTC second ($time)" utc_second "$time"
  check "both name the same second" eq "$(jq -rn --argjson e "${epoch:-0}" '$e | todate')" "$time"
  finish_case action_records_the_setup_epoch
}

# step_index NAME: the position of the step NAME among action.yml's steps,
# or 0 when there is none.
step_index() {
  awk -v name="$1" '
    /^    - name: / { n++; line = $0; sub(/\r$/, "", line); sub(/^    - name: /, "", line)
                      if (line == name) { print n; found = 1; exit } }
    END { if (!found) print 0 }
  ' "$ROOT/action.yml"
}

# step_block NAME: the lines of the step NAME, up to the next step.
step_block() {
  awk -v name="$1" '
    { line = $0; sub(/\r$/, "", line) }
    line ~ /^    - name: / { if (inside) exit; inside = (line == "    - name: " name) }
    inside { print line }
  ' "$ROOT/action.yml"
}

# The attack pattern gate reads the findings before any step that can make
# the daemon read its session list again in full, and its trace steps stay
# with it. Its failure does not stop the steps after it: the job fails right
# after the auto-whitelist check, so what runs after a gate failure is what
# ran when the gate came after that check.
scenario_attack_pattern_gate_reads_before_the_full_reads() {
  begin attack_pattern_gate_reads_before_the_full_reads
  local gate="Dump attack pattern findings if requested" name at gate_at check_at fail_at
  gate_at=$(step_index "$gate")
  check "the gate is a step" between "$gate_at" 1 1000
  for name in "Set up the auto-whitelist" "Apply custom whitelists if provided" \
    "Augment existing custom whitelists if requested" \
    "Create custom whitelists from network sessions if requested" \
    "Check and learn the auto-whitelist"; do
    at=$(step_index "$name")
    check "$name: a step" between "$at" 1 1000
    check "$name: after the gate" between "$at" $((gate_at + 1)) 1000
  done
  for name in "Dump attack pattern debug trace if requested" "Upload attack pattern debug trace artifact"; do
    at=$(step_index "$name")
    check "$name: with the gate" between "$at" $((gate_at + 1)) $((gate_at + 2))
  done
  check "the gate has an id" eq "$(step_block "$gate" | grep -cxF '      id: attack_pattern_gate')" 1
  check "the gate does not stop the steps after it" eq "$(step_block "$gate" | grep -cxF '      continue-on-error: true')" 1
  check_at=$(step_index "Check and learn the auto-whitelist")
  fail_at=$(step_index "Fail on attack pattern findings")
  check "the gate's failure fails the job right after the auto-whitelist check" eq "$fail_at" $((check_at + 1))
  check "on the gate's outcome" eq "$(step_block "Fail on attack pattern findings" \
    | grep -cxF "      if: \${{ steps.attack_pattern_gate.outcome == 'failure' }}")" 1
  check "and fails" eq "$(step_block "Fail on attack pattern findings" | grep -cxF '        exit 1')" 1
  # The one whitelist step before the gate sets the job's whitelist at setup:
  # it stays out of any call that asks for the gate.
  check "the job's whitelist is not set in the gate's call" eq "$(step_block "Apply this job's whitelist" \
    | grep -cxF "        (inputs.dump_attack_pattern_findings || inputs.dump_vulnerability_findings) != 'true' &&")" 1
  finish_case attack_pattern_gate_reads_before_the_full_reads
}

# A success the script cannot read whole certifies nothing: without a number
# in "evaluated", or without an array in "non_conforming", the job fails as
# on a refusal, with or without "checked_until". So does a learning call
# whose success carries no "added" array.
scenario_success_it_cannot_read_is_refused() {
  begin success_it_cannot_read_is_refused
  one_eligible 7 3
  run_step setup
  record_sleeps
  local answer rc_teardown rc_finalize until=', "checked_until": "@CALL_TIME@.123456Z"'
  for answer in '{"success": true' '{"success": true, "evaluated": 3' \
    '{"success": true, "evaluated": 3, "non_conforming": null' \
    '{"success": true, "evaluated": 3, "non_conforming": {}' \
    '{"success": true, "non_conforming": []' \
    '{"success": true, "evaluated": null, "non_conforming": []'; do
    local tail
    for tail in "" "$until"; do
      again
      printf '%s%s}\n' "$answer" "$tail" > "$STUB_DIR/evaluate.json"
      run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=5
      rc_teardown=$?
      rc_finalize=0
      if ((rc_teardown == 0)); then
        run_step finalize
        rc_finalize=$?
      fi
      check "$answer$tail}: the job fails" eq "$((rc_teardown + rc_finalize > 0))" 1
    done
  done
  # A learning run whose learning call answers a success without "added".
  new_case success_it_cannot_read_is_refused-augment
  one_eligible 4 2
  run_step setup
  record_sleeps
  wrap_posture
  with_checked_until "$STAMPED"
  jq -c '{success: true, whitelist: ., evaluated: 3, non_conforming: 0}' "$(wd)/auto_whitelist.json" > "$STUB_DIR/augment_answer.json"
  run_step teardown
  rc_teardown=$?
  rc_finalize=0
  if ((rc_teardown == 0)); then
    run_step finalize
    rc_finalize=$?
  fi
  check "a learning call without added: the job fails" eq "$((rc_teardown + rc_finalize > 0))" 1
  finish_case success_it_cannot_read_is_refused
}

UNREADABLE_CHECK="the daemon's answer could not be read: it reports a success without the number of sessions checked and the list of those not in the whitelist"
UNREADABLE_LEARNING="the daemon's answer could not be read: it reports a success without the learned whitelist and the list of endpoints added"

# Such a check is a refusal in the action's own words: refused verdict,
# nothing learned or counted, and the job fails with "Nothing is certified".
# The learning call's failure says the same of its answer.
scenario_success_without_its_counts_is_refused() {
  begin success_without_its_counts_is_refused
  one_eligible 4 2
  run_step setup
  echo '{"success": true, "evaluated": 3, "conforming": 3}' > "$STUB_DIR/evaluate.json"
  run_step teardown
  check "teardown records the refusal" eq "$?" 0
  check "refused verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" refused
  check "the action says why" eq "$(jqf '.error' auto_whitelist_verdict.json)" "$UNREADABLE_CHECK"
  check "nothing learned" eq "$(augment_calls)" 0
  check "iteration unchanged" eq "$(jqf '.iteration' auto_whitelist_state.json)" 4
  check "stable count unchanged" eq "$(jqf '.stable_count' auto_whitelist_state.json)" 2
  run_step finalize
  check "finalize fails the job" eq "$?" 1
  check "finalize says nothing is certified" file_has_text "$CASE_DIR/finalize.out" \
    "::error::auto_whitelist: this job's traffic could not be checked against the whitelist: $UNREADABLE_CHECK. Nothing is certified."

  new_case success_without_its_counts_is_refused-augment
  one_eligible 4 2
  run_step setup
  wrap_posture
  jq -c '{success: true, whitelist: ., added: null}' "$(wd)/auto_whitelist.json" > "$STUB_DIR/augment_answer.json"
  run_step teardown
  check "a learning call without added: teardown fails" eq "$?" 1
  check "and says why" file_has_text "$CASE_DIR/teardown.out" \
    "::error::auto_whitelist: learning from this job's traffic failed (exit 0): $UNREADABLE_LEARNING"
  check "no verdict" no_file "$(wd)/auto_whitelist_verdict.json"

  # A learning answer of two documents, each readable: the action's reason,
  # and the whitelist file as it was.
  new_case success_without_its_counts_is_refused-two
  one_eligible 4 2
  run_step setup
  wrap_posture
  local one before
  one=$(jq -c '{success: true, whitelist: ., added: []}' "$(wd)/auto_whitelist.json")
  printf '%s\n%s\n' "$one" "$one" > "$STUB_DIR/augment_answer.json"
  before=$(cat "$(wd)/auto_whitelist.json")
  run_step teardown
  check "a learning answer of two documents: teardown fails" eq "$?" 1
  check "and says why" file_has_text "$CASE_DIR/teardown.out" \
    "::error::auto_whitelist: learning from this job's traffic failed (exit 0): the daemon's answer could not be read: it holds 2 JSON documents, not one"
  check "the whitelist file is unchanged" eq "$(cat "$(wd)/auto_whitelist.json")" "$before"
  finish_case success_without_its_counts_is_refused
}

# A learning run is stable only when the check saw nothing new and the
# learning call added nothing. Against a daemon that refreshes for each call
# the two read two capture passes, and what the second adds was learned in
# this run.
scenario_learning_run_that_learned_is_not_stable() {
  begin learning_run_that_learned_is_not_stable
  one_eligible 4 2
  run_step setup
  with_checked_until "$STAMPED"
  echo '[{"domain": "late.example.com", "port": 443, "protocol": "TCP"}]' > "$STUB_DIR/augment_added.json"
  run_step teardown
  check "teardown succeeds" eq "$?" 0
  check "the check saw nothing new" eq "$(jqf '.non_conforming | length' auto_whitelist_verdict.json)" 0
  check "the learning call added one endpoint" eq "$(jqf '.added | length' auto_whitelist_verdict.json)" 1
  check "the run is not stable" eq "$(jqf '.run_stable' auto_whitelist_verdict.json)" false
  check "the count restarts" eq "$(jqf '.stable_count' auto_whitelist_state.json)" 0
  check "the next run still learns" eq "$(jqf '.mode' auto_whitelist_state.json)" learning
  finish_case learning_run_that_learned_is_not_stable
}

# With a threshold, what only the learning call added is weighed against it
# as anything else the run added: one endpoint of three is stable under 50 %
# and not under 30 %.
scenario_learning_call_additions_meet_the_threshold() {
  begin learning_call_additions_meet_the_threshold
  local variant threshold expected stable
  for variant in "50 true 3" "30 false 0"; do
    read -r threshold expected stable <<< "$variant"
    new_case "learning_call_additions_meet_the_threshold-$threshold"
    one_eligible 4 2
    run_step setup "AW_THRESHOLD=$threshold"
    echo '[{"domain": "late.example.com", "port": 443, "protocol": "TCP"}]' > "$STUB_DIR/augment_added.json"
    run_step teardown
    check "$threshold %: teardown succeeds" eq "$?" 0
    check "$threshold %: the check saw nothing new" eq "$(jqf '.non_conforming | length' auto_whitelist_verdict.json)" 0
    check "$threshold %: one endpoint added of three" eq "$(jqf '"\(.added | length)/\(.endpoints)"' auto_whitelist_verdict.json)" 1/3
    check "$threshold %: stable is $expected" eq "$(jqf '.run_stable' auto_whitelist_verdict.json)" "$expected"
    check "$threshold %: stable count $stable" eq "$(jqf '.stable_count' auto_whitelist_state.json)" "$stable"
  done
  finish_case learning_call_additions_meet_the_threshold
}

# "checked_until" is never before the call arrived. A success whose time is
# before the second the call started is not an answer read for this call:
# the check is repeated as for an older daemon.
scenario_time_before_the_call_is_not_trusted() {
  begin time_before_the_call_is_not_trusted
  one_eligible 7 3
  run_step setup
  record_sleeps
  local value
  for value in '"2020-01-01T00:00:00Z"' "\"$(date -u -r $(($(date -u +%s) - 3600)) +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d @$(($(date -u +%s) - 3600)) +%Y-%m-%dT%H:%M:%SZ)\""; do
    again
    echo '{"success": true, "evaluated": 3, "conforming": 3, "non_conforming": []}' > "$STUB_DIR/evaluate.json"
    with_checked_until "$value"
    run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=5
    check "$value: repeated" eq "$(evaluate_calls)" 3
    check "$value: not read as refreshed" file_lacks "$CASE_DIR/teardown.out" "$REFRESHED"
  done
  finish_case time_before_the_call_is_not_trusted
}

# The time is compared with the second the call started, to the second: a
# time within that second or after it is read as refreshed, one before it is
# not, across a change of minute, day, month and year alike. The repeat says
# why.
scenario_time_is_compared_to_the_second() {
  begin time_is_compared_to_the_second
  one_eligible 7 3
  run_step setup
  record_sleeps
  local variant start value calls
  for variant in "2026-12-06T08:41:07Z 2026-12-06T08:41:07.000000Z 1" \
    "2026-12-06T08:41:07Z 2026-12-06T08:41:07Z 1" \
    "2026-12-06T08:41:07Z 2026-12-06T08:41:07.999999999+00:00 1" \
    "2026-12-06T08:41:07Z 2026-12-06T08:41:08Z 1" \
    "2026-12-06T08:41:07Z 2026-12-06T08:41:06.999999Z 3" \
    "2026-12-06T08:41:07Z 2026-12-06T08:40:59Z 3" \
    "2027-01-01T00:00:00Z 2026-12-31T23:59:59.999999Z 3" \
    "2027-01-01T00:00:00Z 2027-01-01T00:00:00.000001Z 1" \
    "2026-12-06T08:41:07Z 2026-12-06T08:41:07+00:00 1" \
    "2026-12-06T08:41:07Z 2026-11-06T08:41:07Z 3"; do
    read -r start value calls <<< "$variant"
    again
    fake_utc_time "$start"
    echo '{"success": true, "evaluated": 3, "conforming": 3, "non_conforming": []}' > "$STUB_DIR/evaluate.json"
    with_checked_until "\"$value\""
    run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=5
    check "$value, call at $start: $calls call(s)" eq "$(evaluate_calls)" "$calls"
    if ((calls == 1)); then
      check "$value, call at $start: read as refreshed" file_has "$CASE_DIR/teardown.out" "$REFRESHED"
    else
      check "$value, call at $start: not read as refreshed" file_lacks "$CASE_DIR/teardown.out" "$REFRESHED"
      check "$value, call at $start: the repeat says why" file_has_text "$CASE_DIR/teardown.out" \
        "The daemon's answer holds the traffic the capture had received by $value, before this call started at $start: it was not read for this call, and the check is repeated."
      check "$value, call at $start: then repeats as for an older daemon" file_has "$CASE_DIR/teardown.out" "did not change within 10s"
    fi
  done
  finish_case time_is_compared_to_the_second
}

scenario_first_run_refused_uploads_nothing() {
  begin first_run_refused_uploads_nothing
  run_step setup
  echo '{"success": false, "error": "capture is not running"}' > "$STUB_DIR/evaluate.json"
  run_step teardown
  check "no upload of an empty state" file_has "$CASE_DIR/github_env" "AUTO_WHITELIST_UPLOAD=false"
  run_step finalize
  check "finalize fails" eq "$?" 1
  finish_case first_run_refused_uploads_nothing
}

scenario_tampered_file() {
  begin tampered_file
  one_eligible 7 3
  run_step setup
  jq '.whitelists[0].endpoints += [{"domain": "tampered.example", "port": 443}]' "$(wd)/auto_whitelist.json" > "$(wd)/x.json"
  mv "$(wd)/x.json" "$(wd)/auto_whitelist.json"
  run_step teardown
  check "teardown fails" eq "$?" 1
  check "explains" file_has "$CASE_DIR/teardown.out" "changed during the job"
  finish_case tampered_file
}

scenario_old_posture_cli() {
  begin old_posture_cli
  one_eligible 7 3
  run_step setup
  echo "error: unrecognized subcommand 'evaluate-custom-whitelists-from-file'" > "$STUB_DIR/evaluate.json"
  echo 2 > "$STUB_DIR/evaluate_rc"
  run_step teardown
  check "teardown fails" eq "$?" 1
  check "names the required version" file_has "$CASE_DIR/teardown.out" "2.0.3"
  finish_case old_posture_cli
}

scenario_no_setup_no_check() {
  begin no_setup_no_check
  run_step teardown
  check "teardown is a no-op" eq "$?" 0
  check "disabled" file_has "$CASE_DIR/github_env" "AUTO_WHITELIST_ENABLED=false"
  run_step finalize
  check "finalize passes" eq "$?" 0
  finish_case no_setup_no_check
}

scenario_legacy_home_files_removed() {
  begin legacy_home_files_removed
  echo '{}' > "$CASE_DIR/home/auto_whitelist.json"
  echo 7 > "$CASE_DIR/home/auto_whitelist_stable_count.txt"
  run_step setup
  check "legacy whitelist removed" no_file "$CASE_DIR/home/auto_whitelist.json"
  check "legacy state removed" no_file "$CASE_DIR/home/auto_whitelist_stable_count.txt"
  check "first run: nothing is inherited from the home directory" eq "$(jqf '.start_reason' auto_whitelist_config.json)" first_run
  finish_case legacy_home_files_removed
}

# A clock stepped back while a repeated call runs reads as a call that took
# no time: the repeat lasts as long as against a daemon that answers at once,
# never less.
scenario_clock_stepped_back_during_a_call_keeps_the_repeat() {
  begin clock_stepped_back_during_a_call_keeps_the_repeat
  one_eligible 7 3
  run_step setup
  record_sleeps
  fake_clock 1765000000
  echo -100 > "$STUB_DIR/call_seconds"
  run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=5
  check "teardown succeeds" eq "$?" 0
  check "as many calls as against a daemon that answers at once" eq "$(evaluate_calls)" 3
  check "as many waits" eq "$(sleep_calls)" 2
  check "the whole period" file_has "$CASE_DIR/teardown.out" "did not change within 10s"
  finish_case clock_stepped_back_during_a_call_keeps_the_repeat
}

# Every success of the learning call the script cannot read whole fails the
# run, before anything is learned or counted: no "added" array, no whitelist
# object, "true" as text, and two documents.
scenario_learning_answers_it_cannot_read_fail_the_run() {
  begin learning_answers_it_cannot_read_fail_the_run
  local filter
  for filter in '{success: true, whitelist: ., added: {}}' \
    '{success: true, whitelist: ., added: "late.example.com"}' \
    '{success: true, whitelist: [.], added: []}' \
    '{success: true, added: []}' \
    '{success: "true", whitelist: ., added: []}'; do
    new_case learning_answers_it_cannot_read_fail_the_run-x
    one_eligible 4 2
    run_step setup
    wrap_posture
    jq -c "$filter" "$(wd)/auto_whitelist.json" > "$STUB_DIR/augment_answer.json"
    run_step teardown
    check "$filter: the teardown fails" eq "$?" 1
    check "$filter: no verdict" no_file "$(wd)/auto_whitelist_verdict.json"
  done
  finish_case learning_answers_it_cannot_read_fail_the_run
}

# An unreadable success is refused without a repeat: no answer can be shown
# to conform, so the repeat only delays the refusal.
scenario_unreadable_success_is_refused_at_once() {
  begin unreadable_success_is_refused_at_once
  one_eligible 7 3
  run_step setup
  record_sleeps
  echo '{"success": true}' > "$STUB_DIR/evaluate.json"
  run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=5
  check "teardown records the refusal" eq "$?" 0
  check "refused" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" refused
  check "one call" eq "$(evaluate_calls)" 1
  check "no wait" eq "$(sleep_calls)" 0
  finish_case unreadable_success_is_refused_at_once
}

# refused_or_at_least VERDICT CALLS MIN: the verdict is refused, or the check
# made at least MIN calls.
refused_or_at_least() { [[ "$1" == refused ]] || (($2 >= $3)); }

# An older daemon's repeat ends when the session list has changed since the
# first answer. An unreadable first answer says nothing about that list: a
# readable answer after it is no change, and an enforcing job does not pass
# on a list read one wait after the first call.
scenario_unreadable_then_readable_is_no_change() {
  begin unreadable_then_readable_is_no_change
  one_eligible 7 3
  run_step setup
  record_sleeps
  echo '{"success": true, "evaluated": "3", "conforming": 3, "non_conforming": []}' > "$STUB_DIR/evaluate_1.json"
  echo '{"success": true, "evaluated": 3, "conforming": 3, "non_conforming": []}' > "$STUB_DIR/evaluate.json"
  run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=5
  local verdict calls
  verdict=$(jqf '.verdict' auto_whitelist_verdict.json)
  calls=$(evaluate_calls)
  check "refused, or repeated a full period after the first readable answer (verdict $verdict, $calls calls)" \
    refused_or_at_least "$verdict" "$calls" 4
  finish_case unreadable_then_readable_is_no_change
}

# An answer of two documents is refused at once, in the action's words, also
# when it is the first answer of an older daemon's repeat and a readable answer
# follows: nothing is compared with it.
scenario_answer_of_two_documents_is_refused_at_once() {
  begin answer_of_two_documents_is_refused_at_once
  one_eligible 7 3
  run_step setup
  record_sleeps
  local one='{"success": true, "evaluated": 3, "conforming": 3, "non_conforming": []}'
  printf '%s\n%s\n' "$one" "$one" > "$STUB_DIR/evaluate_1.json"
  echo "$one" > "$STUB_DIR/evaluate.json"
  run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=5
  check "teardown records the refusal" eq "$?" 0
  check "one call" eq "$(evaluate_calls)" 1
  check "no wait" eq "$(sleep_calls)" 0
  check "refused" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" refused
  check "the action says why" eq "$(jqf '.error' auto_whitelist_verdict.json)" \
    "the daemon's answer could not be read: it holds 2 JSON documents, not one"
  run_step finalize
  check "finalize fails the job" eq "$?" 1
  finish_case answer_of_two_documents_is_refused_at_once
}

# A learning answer of two documents is not read whole. The teardown fails
# (so nothing is uploaded) with the action's own reason, before it replaces
# the whitelist file, not on a shell error in the counters.
scenario_learning_answer_of_two_documents_fails_the_run() {
  begin learning_answer_of_two_documents_fails_the_run
  one_eligible 4 2
  run_step setup
  wrap_posture
  local one
  one=$(jq -c '{success: true, whitelist: ., added: []}' "$(wd)/auto_whitelist.json")
  printf '%s\n%s\n' "$one" "$one" > "$STUB_DIR/augment_answer.json"
  run_step teardown
  check "the teardown fails" eq "$?" 1
  check "nothing to upload" file_lacks "$CASE_DIR/github_env" "AUTO_WHITELIST_UPLOAD=true"
  check "the action says why" file_has_text "$CASE_DIR/teardown.out" "::error::auto_whitelist: learning from this job's traffic failed"
  check "the whitelist file is not replaced" eq "$(jq -s 'length' "$(wd)/auto_whitelist.json")" 1
  finish_case learning_answer_of_two_documents_fails_the_run
}

# DAEMON_LOG: what edamame_posture prints after its answer when a call it
# made to the daemon exits 2 (a refusal): the daemon's log, one line per
# entry, after an empty line ("<time> <level> <target>: <message>").
DAEMON_LOG='
2026-12-06T08:41:07.123456Z  INFO edamame_core::core_manager: core started
2026-12-06T08:41:08.000001Z  WARN flodbadd::capture: capture stopped'

# A refused check is a refusal with the daemon's reason, whatever posture
# prints after the answer: posture exits 2 on a refusal and then prints the
# daemon's log on stdout.
scenario_refusal_followed_by_the_daemon_log_is_a_refusal() {
  begin refusal_followed_by_the_daemon_log_is_a_refusal
  one_eligible 7 3
  run_step setup
  record_sleeps
  { jq -nc --arg e "${REFUSALS[0]}" '{success: false, error: $e}'; printf '%s\n' "$DAEMON_LOG"; } > "$STUB_DIR/evaluate.json"
  echo 2 > "$STUB_DIR/evaluate_rc"
  run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=5
  check "teardown records the refusal" eq "$?" 0
  check "one call" eq "$(evaluate_calls)" 1
  check "refused verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json 2>/dev/null)" refused
  check "with the daemon's reason" eq "$(jqf '.error' auto_whitelist_verdict.json 2>/dev/null)" "${REFUSALS[0]}"
  check "not read as an old posture" file_lacks "$CASE_DIR/teardown.out" "This action needs edamame_posture >= 2.0.3"
  run_step finalize
  check "finalize fails the job" eq "$?" 1
  check "finalize says nothing is certified" file_has_text "$CASE_DIR/finalize.out" \
    "::error::auto_whitelist: this job's traffic could not be checked against the whitelist: ${REFUSALS[0]}. Nothing is certified."
  finish_case refusal_followed_by_the_daemon_log_is_a_refusal
}

# A refused learning call fails the run with the daemon's reason, the log
# posture prints after it notwithstanding.
scenario_learning_refusal_followed_by_the_daemon_log_says_why() {
  begin learning_refusal_followed_by_the_daemon_log_says_why
  one_eligible 4 2
  run_step setup
  wrap_posture
  { jq -nc --arg e "${REFUSALS[2]}" '{success: false, error: $e}'; printf '%s\n' "$DAEMON_LOG"; } > "$STUB_DIR/augment_answer.json"
  run_step teardown
  check "the teardown fails" eq "$?" 1
  check "with the daemon's reason" file_has_text "$CASE_DIR/teardown.out" \
    "::error::auto_whitelist: learning from this job's traffic failed (exit 0): ${REFUSALS[2]}"
  finish_case learning_refusal_followed_by_the_daemon_log_says_why
}

# answer_then_log VARIANT ANSWER: ANSWER on its line, then what posture may
# print after it on stdout: the daemon's log (plain); a log whose lines carry
# JSON, a success among them (json); a log longer than a pipe's buffer
# (long); the log after an answer, all with CRLF line ends (crlf).
answer_then_log() {
  local i=0
  case "$1" in
    plain) printf '%s\n%s\n' "$2" "$DAEMON_LOG" ;;
    json)
      printf '%s\n\n%s\n%s\n' "$2" '{"success": true, "evaluated": 0, "conforming": 0, "non_conforming": []}' \
        '2026-12-06T08:41:09.000001Z  INFO edamame_core::api: answer {"success": true}'
      ;;
    long)
      printf '%s\n\n' "$2"
      while ((i < 3000)); do
        printf '2026-12-06T08:41:09.000001Z DEBUG flodbadd::sessions: entry %s of a long log, padded to about a hundred bytes\n' "$i"
        i=$((i + 1))
      done
      ;;
    crlf) printf '%s\r\n\r\n%s\r\n' "$2" '2026-12-06T08:41:08.000001Z  WARN flodbadd::capture: capture stopped' ;;
  esac
}

# A refusal followed by any log text is the refusal, with the daemon's
# reason, for the check (verdict refused, one call, finalize fails) and the
# learning call (the run fails, the whitelist file as it was).
scenario_refusal_followed_by_log_text_is_read_from_its_first_line() {
  begin refusal_followed_by_log_text_is_read_from_its_first_line
  local variant refusal before
  for variant in plain json long crlf; do
    new_case "refusal_followed_by_log_text_is_read_from_its_first_line-check-$variant"
    one_eligible 7 3
    run_step setup
    record_sleeps
    refusal=$(jq -nc --arg e "${REFUSALS[6]}" '{success: false, error: $e}')
    answer_then_log "$variant" "$refusal" > "$STUB_DIR/evaluate.json"
    echo 2 > "$STUB_DIR/evaluate_rc"
    run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=5
    check "$variant: teardown records the refusal" eq "$?" 0
    check "$variant: one call" eq "$(evaluate_calls)" 1
    check "$variant: no wait" eq "$(sleep_calls)" 0
    check "$variant: refused verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json 2>/dev/null)" refused
    check "$variant: with the daemon's reason" eq "$(jqf '.error' auto_whitelist_verdict.json 2>/dev/null)" "${REFUSALS[6]}"
    check "$variant: not read as an old posture" file_lacks "$CASE_DIR/teardown.out" "This action needs edamame_posture"
    run_step finalize
    check "$variant: finalize fails the job" eq "$?" 1
    check "$variant: finalize gives the reason" file_has_text "$CASE_DIR/finalize.out" \
      "::error::auto_whitelist: this job's traffic could not be checked against the whitelist: ${REFUSALS[6]}. Nothing is certified."

    new_case "refusal_followed_by_log_text_is_read_from_its_first_line-learn-$variant"
    one_eligible 4 2
    run_step setup
    wrap_posture
    refusal=$(jq -nc --arg e "${REFUSALS[1]}" '{success: false, error: $e}')
    answer_then_log "$variant" "$refusal" > "$STUB_DIR/augment_answer.json"
    before=$(cat "$(wd)/auto_whitelist.json")
    run_step teardown
    check "$variant: the learning run fails" eq "$?" 1
    check "$variant: with the daemon's reason" file_has_text "$CASE_DIR/teardown.out" \
      "::error::auto_whitelist: learning from this job's traffic failed (exit 0): ${REFUSALS[1]}"
    check "$variant: the whitelist file is unchanged" eq "$(cat "$(wd)/auto_whitelist.json")" "$before"
  done
  finish_case refusal_followed_by_log_text_is_read_from_its_first_line
}

# A success is never read from its first line: followed by log text, it is
# not a success. The check makes one call and the teardown fails before any
# verdict; the learning run fails with the action's reason, the whitelist
# file as it was.
scenario_success_followed_by_log_text_is_not_a_success() {
  begin success_followed_by_log_text_is_not_a_success
  local variant success before
  for variant in plain json; do
    new_case "success_followed_by_log_text_is_not_a_success-check-$variant"
    one_eligible 7 3
    run_step setup
    record_sleeps
    success="{\"success\": true, \"evaluated\": 3, \"conforming\": 3, \"non_conforming\": [], \"checked_until\": $STAMPED}"
    answer_then_log "$variant" "$success" > "$STUB_DIR/evaluate.json"
    run_step teardown AW_REFRESH_WAIT_SECS=10 AW_REFRESH_POLL_SECS=5
    check "$variant: the teardown fails" eq "$?" 1
    check "$variant: one call" eq "$(evaluate_calls)" 1
    check "$variant: no wait" eq "$(sleep_calls)" 0
    check "$variant: not read as refreshed" file_lacks "$CASE_DIR/teardown.out" "$REFRESHED"
    check "$variant: no verdict" no_file "$(wd)/auto_whitelist_verdict.json"

    new_case "success_followed_by_log_text_is_not_a_success-learn-$variant"
    one_eligible 4 2
    run_step setup
    wrap_posture
    success=$(jq -c '{success: true, whitelist: ., added: []}' "$(wd)/auto_whitelist.json")
    answer_then_log "$variant" "$success" > "$STUB_DIR/augment_answer.json"
    before=$(cat "$(wd)/auto_whitelist.json")
    run_step teardown
    check "$variant: the learning run fails" eq "$?" 1
    check "$variant: with the action's reason" file_has_text "$CASE_DIR/teardown.out" \
      "::error::auto_whitelist: learning from this job's traffic failed (exit 0): the daemon's answer could not be read: it holds text that is not JSON"
    check "$variant: the whitelist file is unchanged" eq "$(cat "$(wd)/auto_whitelist.json")" "$before"
    check "$variant: no verdict" no_file "$(wd)/auto_whitelist_verdict.json"
  done
  finish_case success_followed_by_log_text_is_not_a_success
}

ALL_SCENARIOS=(
  first_run_learns
  stable_start_fails_on_new_endpoint
  stable_start_promote
  promote_many_exceptions
  stable_start_conforming
  learning_settles
  learning_new_endpoint_resets
  max_iterations
  selects_only_trusted_artifact
  no_trusted_artifact_starts_new
  pool_name_carries_os_and_arch
  list_refused_by_allow_list
  allow_list_wait_then_listed
  allow_list_wait_exhausted
  allow_list_wait_only_for_the_allow_list
  list_refused_disconnected
  list_server_error
  run_lookup_error
  download_error
  corrupt_artifact
  daemon_refuses_load
  check_refused
  late_session_reaches_the_check
  unchanged_list_checked_after_the_period
  refusal_ends_the_wait
  refreshed_answer_is_checked_once
  refreshed_learning_run_makes_two_calls
  answer_without_refresh_time_is_repeated
  malformed_answer_with_refresh_time_is_not_trusted
  refusal_reasons_fail_the_job_as_they_are
  slow_checks_count_toward_the_period
  repeat_counts_each_call_one_second_short
  check_is_announced_before_the_first_call
  setup_records_its_epoch
  long_job_is_told_what_was_not_checked
  long_learning_job_is_told_too
  unknown_setup_epoch_does_not_warn
  two_hours_to_the_second
  one_call_and_repeat_reach_the_same_outcome
  output_around_a_refreshed_answer_fails_closed
  near_miss_times_are_repeated
  refreshed_answer_whatever_the_exit
  slow_repeat_keeps_its_safe_end
  age_is_read_after_the_answer
  action_records_the_setup_epoch
  success_it_cannot_read_is_refused
  success_without_its_counts_is_refused
  learning_run_that_learned_is_not_stable
  learning_call_additions_meet_the_threshold
  time_before_the_call_is_not_trusted
  time_is_compared_to_the_second
  first_run_refused_uploads_nothing
  tampered_file
  old_posture_cli
  no_setup_no_check
  legacy_home_files_removed
  clock_stepped_back_during_a_call_keeps_the_repeat
  learning_answers_it_cannot_read_fail_the_run
  unreadable_success_is_refused_at_once
  unreadable_then_readable_is_no_change
  answer_of_two_documents_is_refused_at_once
  learning_answer_of_two_documents_fails_the_run
  refusal_followed_by_the_daemon_log_is_a_refusal
  learning_refusal_followed_by_the_daemon_log_says_why
  refusal_followed_by_log_text_is_read_from_its_first_line
  success_followed_by_log_text_is_not_a_success
  attack_pattern_gate_reads_before_the_full_reads
)

command -v jq >/dev/null 2>&1 || { echo "jq is required"; exit 2; }

if (($# > 0)); then
  SELECTED=("$@")
else
  SELECTED=("${ALL_SCENARIOS[@]}")
fi
for scenario in "${SELECTED[@]}"; do
  "scenario_$scenario"
done

echo ""
echo "$PASSED passed, $FAILED failed"
if ((FAILED > 0)); then
  printf '  failed: %s\n' "${FAILURES[@]}"
  exit 1
fi
