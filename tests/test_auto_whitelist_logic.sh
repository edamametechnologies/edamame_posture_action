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
# The cases' stubs and what they record go under the job's own temp folder
# when there is one (RUNNER_TEMP), like the other test scripts: a job's files
# belong there, and a runner that watches the system temp folder is not shown
# stand-in programs and fake credentials in it. cygpath: on Windows the
# folder goes on PATH, where a drive letter's colon would split it.
BASE="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
if command -v cygpath > /dev/null 2>&1; then
  BASE="$(cygpath -u "$BASE")"
fi
BASE_TMP="$(mktemp -d "${BASE%/}/auto_whitelist_logic_test.XXXXXX")"
trap 'rm -rf "$BASE_TMP"' EXIT

# jq.exe on Windows ends lines with CR LF: strip the CR so values compare
# equal on every OS. pipefail keeps jq's exit status (jq -e).
jq() { command jq "$@" | tr -d '\r'; }

# A carriage return, for the tests that look for one. Git Bash drops the \r of
# a $'\r' written inside "$( )", and an empty pattern matches every line.
CR=$'\r'

# same_lines FILE FILE: the files are the same, byte for byte. On Windows the
# awk and sed of Git Bash write a CR LF line end as LF: there a CR at the end
# of a line does not count, and one inside a line still does.
same_lines() {
  case "$OSTYPE" in
    msys*|cygwin*) cmp -s <(sed "s/$CR*\$//" "$1") <(sed "s/$CR*\$//" "$2") ;;
    *) cmp -s "$1" "$2" ;;
  esac
}

PASSED=0
FAILED=0
FAILURES=()

REPO="acme/widgets"
BRANCH="main"
WORKFLOW=".github/workflows/release.yml"
RUN_ID="9000"
# The jq the stubs and the script use, for a scenario that wraps it: its
# path, never a function or an alias of the calling shell.
REAL_JQ="$(type -P jq)"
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
    paginate=false
    if [[ "${1:-}" == "--paginate" ]]; then
      paginate=true
      shift
    fi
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
      *"/actions/runs/"*"/artifacts?"*)
        # The artifacts of one run (the teardown's check for another job of
        # the run that uploaded the same pool): run_artifacts.json, or none.
        if [[ -f "$d/fail_run_artifacts" ]]; then cat "$d/fail_run_artifacts" >&2; exit 1; fi
        if [[ -f "$d/run_artifacts.json" ]]; then cat "$d/run_artifacts.json"; else echo '{"total_count":0,"artifacts":[]}'; fi
        # A second page, as `gh api --paginate` prints it (one JSON document
        # per page, one after the other): only when the call asks for every
        # page.
        if [[ "$paginate" == "true" && -f "$d/run_artifacts_page2.json" ]]; then cat "$d/run_artifacts_page2.json"; fi
        exit 0
        ;;
      *"/actions/runs/"*"/attempts/"*)
        # One attempt of a run: attempts/<n>.json.
        if [[ -f "$d/fail_attempt" ]]; then cat "$d/fail_attempt" >&2; exit 1; fi
        n="${url##*/}"
        if [[ -f "$d/attempts/$n.json" ]]; then cat "$d/attempts/$n.json"; exit 0; fi
        echo "gh: Not Found (HTTP 404)" >&2
        exit 1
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
  set-whitelist)
    # The action's step "Apply this job's whitelist" (a named whitelist).
    echo "$2" > "$d/active"
    echo "Whitelist set to $2"
    ;;
  evaluate-custom-whitelists-from-file)
    cp "$2" "$d/evaluated_whitelist.json"
    # evaluate_stderr: what the call prints on its error output.
    if [[ -f "$d/evaluate_stderr" ]]; then cat "$d/evaluate_stderr" >&2; fi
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
    # augment_stderr: what the call prints on its error output.
    if [[ -f "$d/augment_stderr" ]]; then cat "$d/augment_stderr" >&2; fi
    [[ -f "$d/augment_added.json" ]] || echo '[]' > "$d/augment_added.json"
    # augment_remove.json: the names the learned whitelist no longer holds;
    # augment_replace.json: the endpoints it holds in place of the stored
    # ones (both before augment_added.json is added).
    [[ -f "$d/augment_remove.json" ]] || echo '[]' > "$d/augment_remove.json"
    [[ -f "$d/augment_replace.json" ]] || echo 'null' > "$d/augment_replace.json"
    jq -c --slurpfile added_file "$d/augment_added.json" --slurpfile remove_file "$d/augment_remove.json" \
      --slurpfile replace_file "$d/augment_replace.json" \
      '$added_file[0] as $added | $remove_file[0] as $remove | $replace_file[0] as $replace | {success: true,
      whitelist: (.whitelists |= map(if .name == "custom_whitelist" then
        .endpoints = ([(if $replace == null then .endpoints else $replace end)[]
          | select(.domain as $n | ($remove | any(. == $n)) | not)] + $added) else . end)),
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

# windows_find DIR: a stand-in for Windows' find.exe, which a self-hosted
# Windows runner can have first on PATH: it takes none of find's options.
windows_find() {
  mkdir -p "$1"
  printf '#!/usr/bin/env bash\necho "FIND: Parameter format not correct" >&2\nexit 2\n' > "$1/find"
  chmod +x "$1/find"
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
    # Through the filter: some of these hold lines the runner would act on.
    for f in setup teardown finalize findings_step wait_step access; do
      [[ -f "$CASE_DIR/$f.out" ]] && { echo "      --- $f output"; bash "$ROOT/scripts/log_filter.sh" < "$CASE_DIR/$f.out" | sed 's/^/      | /'; }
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
  check "the check is scoped to the job's setup time" file_has "$STUB_DIR/calls.log" \
    "evaluate-custom-whitelists-from-file .*--since 2026-09-29T10:00:00Z"
  check "so is what the run learns" file_has "$STUB_DIR/calls.log" \
    "augment-custom-whitelists-from-file .*--since 2026-09-29T10:00:00Z"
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

# The daemon's name_matches (how the destination names of the sessions
# matched by name were measured) is recorded in the verdict as reported,
# null when the answer carries none, and changes no result.
NAME_MATCHES='{"matched": 3, "answered": 1, "reverse_confirmed": 0,
  "refuted_no_such_name": 0, "refuted_no_records": 0, "refuted_other_addresses": 1,
  "not_this_name": 0, "unobserved": 1, "unmeasured": 0}'

scenario_name_matches_recorded_as_reported() {
  begin name_matches_recorded_as_reported
  one_eligible 7 3
  run_step setup
  jq -n --argjson name_matches "$NAME_MATCHES" \
    '{success: true, evaluated: 3, conforming: 3, non_conforming: [], name_matches: $name_matches}' \
    > "$STUB_DIR/evaluate.json"
  run_step teardown
  check "teardown succeeds" eq "$?" 0
  check "conforming verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" conforming
  check "name_matches recorded as reported" eq \
    "$(jq --argjson expected "$NAME_MATCHES" '.name_matches == $expected' "$(wd)/auto_whitelist_verdict.json")" true
  run_step finalize
  check "finalize passes" eq "$?" 0
  finish_case name_matches_recorded_as_reported
}

scenario_name_matches_absent_is_null() {
  begin name_matches_absent_is_null
  one_eligible 7 3
  run_step setup
  run_step teardown
  check "teardown succeeds" eq "$?" 0
  check "conforming verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" conforming
  check "null without name_matches" eq "$(jqf '.name_matches' auto_whitelist_verdict.json)" null
  check "the field is written" eq "$(jqf 'has("name_matches")' auto_whitelist_verdict.json)" true
  finish_case name_matches_absent_is_null
}

scenario_name_matches_change_no_result() {
  begin name_matches_change_no_result
  one_eligible 7 3
  run_step setup
  gist_exception
  jq --argjson name_matches "$NAME_MATCHES" '. + {name_matches: $name_matches}' \
    "$STUB_DIR/evaluate.json" > "$STUB_DIR/evaluate.json.new"
  mv "$STUB_DIR/evaluate.json.new" "$STUB_DIR/evaluate.json"
  run_step teardown
  check "teardown records the violation" eq "$?" 0
  check "violation verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" violation
  check "name_matches recorded with the violation" eq \
    "$(jq --argjson expected "$NAME_MATCHES" '.name_matches == $expected' "$(wd)/auto_whitelist_verdict.json")" true
  run_step finalize
  check "finalize fails the job" eq "$?" 1
  finish_case name_matches_change_no_result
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

# auto_whitelist_unsettled: enforce keeps the behaviour from before the
# input: a whitelist that has not settled after max_iterations runs is
# enforced as it stands, and a new endpoint then fails the job and is not
# learned. Only the setup gets the input: the teardown reads it from the
# setup's config.
scenario_max_iterations() {
  begin max_iterations
  one_eligible 24 0
  run_step setup AW_UNSETTLED=enforce
  check "setup succeeds" eq "$?" 0
  check "the config records enforce" eq "$(jqf '.unsettled' auto_whitelist_config.json)" enforce
  check "still learning at 24/25" eq "$(jqf '.start_mode' auto_whitelist_config.json)" learning
  gist_exception
  run_step teardown
  check "teardown succeeds" eq "$?" 0
  check "next run enforces by max_iterations" eq "$(jqf '"\(.iteration)/\(.mode)/\(.mode_reason)"' auto_whitelist_state.json)" "25/enforcing/max_iterations"
  check "warned" file_has_text "$CASE_DIR/teardown.out" \
    "::warning::auto_whitelist: 25 learning runs without settling; the next run enforces the whitelist as it stands (auto_whitelist_unsettled: enforce)."
  check "no not-settled warning" file_lacks "$CASE_DIR/teardown.out" "has not settled"
  check "the summary does not say it keeps learning" file_lacks "$CASE_DIR/summary.md" "has not settled"
  run_step finalize
  check "the learning run passes" eq "$?" 0

  # The next run starts enforcing: the gist fails it and is not learned.
  new_case max_iterations_next
  one_eligible 25 0
  run_step setup AW_UNSETTLED=Enforce
  check "next: setup succeeds" eq "$?" 0
  check "next: enforcing by max_iterations (the value's case does not matter)" \
    eq "$(jqf '.start_mode + "/" + .start_reason' auto_whitelist_config.json)" "enforcing/max_iterations"
  check "next: the setup warns" file_has_text "$CASE_DIR/setup.out" \
    "::warning::auto_whitelist: the whitelist did not settle within 25 learning runs; it is enforced as it stands (auto_whitelist_unsettled: enforce; 2 endpoints). A new endpoint fails this job."
  gist_exception
  run_step teardown
  check "next: violation" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" violation
  check "next: nothing learned" no_file "$STUB_DIR/augment_called"
  check "next: still enforcing" eq "$(jqf '"\(.iteration)/\(.stable_count)/\(.mode)/\(.mode_reason)"' auto_whitelist_state.json)" "26/0/enforcing/max_iterations"
  run_step finalize
  check "next: finalize fails the job" eq "$?" 1
  finish_case max_iterations
}

# seed_state FILTER: apply the jq FILTER to the state of the eligible
# artifact one_eligible made (run 8001).
seed_state() {
  local file="$STUB_DIR/downloads/8001/$ARTIFACT/auto_whitelist_state.json"
  jq "$1" "$file" > "$file.tmp" && mv "$file.tmp" "$file"
}

# warnings_of FILE: the number of workflow warnings FILE holds.
warnings_of() { grep -c '^::warning::' "$1"; }

GIST_LABEL="TCP gist.githubusercontent.com:443"

# By default (auto_whitelist_unsettled: learn) a whitelist that has not
# settled after max_iterations runs keeps learning: a new endpoint does not
# fail the job, and every run says, in one warning and in the job summary,
# that it has not settled and what the last runs added.
scenario_unsettled_keeps_learning_past_max_iterations() {
  begin unsettled_keeps_learning_past_max_iterations
  # The run that reaches the budget (24 runs saved, 25 allowed).
  one_eligible 24 0
  run_step setup
  check "setup succeeds" eq "$?" 0
  check "learn is the default" eq "$(jqf '.unsettled' auto_whitelist_config.json)" learn
  check "still learning at 24/25" eq "$(jqf '.start_mode + "/" + .start_reason' auto_whitelist_config.json)" "learning/learning"
  check "a state without recent_runs: none carried" eq "$(jqf '.recent_runs | tojson' auto_whitelist_config.json)" "[]"
  gist_exception
  run_step teardown
  check "teardown succeeds" eq "$?" 0
  check "learning verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" learning
  check "the gist is learned" eq "$(jqf '[.whitelists[0].endpoints[].domain] | index("gist.githubusercontent.com") != null' auto_whitelist.json)" true
  check "the next run keeps learning: not settled" eq "$(jqf '"\(.iteration)/\(.mode)/\(.mode_reason)"' auto_whitelist_state.json)" "25/learning/unsettled"
  check "the verdict says so too" eq "$(jqf '.next_mode + "/" + .next_reason' auto_whitelist_verdict.json)" "learning/unsettled"
  check "one warning" eq "$(warnings_of "$CASE_DIR/teardown.out")" 1
  check "the warning: not settled after 25 runs, what this run added, how to enforce" file_has_text "$CASE_DIR/teardown.out" \
    "::warning::auto_whitelist: the whitelist has not settled after 25 runs (auto_whitelist_max_iterations: 25). It keeps learning and is not enforced: a new endpoint does not fail the job until 3 consecutive runs see nothing new (now 0/3). What the last 1 run(s) added, oldest first: 1 endpoint(s) ($GIST_LABEL). To enforce it as it stands, set auto_whitelist_unsettled: enforce (README, \"A whitelist that does not settle\")."
  check "no enforcing announcement" file_lacks "$CASE_DIR/teardown.out" "the next run enforces"
  check "the log lists the run" file_has_text "$CASE_DIR/teardown.out" \
    "  iteration 25 (run $RUN_ID): 1 outside the whitelist, 1 added, 0 removed: $GIST_LABEL"
  check "the summary says it" file_has_text "$CASE_DIR/summary.md" \
    "**The whitelist has not settled after 25 runs** (\`auto_whitelist_max_iterations\`: 25). It keeps learning and is not enforced"
  check "the summary's row" file_has_text "$CASE_DIR/summary.md" "| 25 | $RUN_ID | 1 | 1 | 0 | \`$GIST_LABEL\` |"
  check "the state records the run" eq "$(jqf '.recent_runs | tojson' auto_whitelist_state.json)" \
    "[{\"iteration\":25,\"run_id\":\"$RUN_ID\",\"outside\":1,\"added\":1,\"removed\":0,\"names\":[\"$GIST_LABEL\"]}]"
  run_step finalize
  check "finalize passes" eq "$?" 0

  # Far past the budget, with what the earlier runs added in the state: the
  # last 5 runs are kept, 20 names each; the warning names 10, newest run
  # first, each once.
  new_case unsettled_keeps_learning_past_max_iterations_later
  one_eligible 30 1
  seed_state '.recent_runs = [
    {iteration: 26, run_id: "8100", outside: 2, added: 2, removed: 0, names: ["TCP r26a.example.com:443", "TCP r26b.example.com:443"]},
    {iteration: 27, run_id: "8101", outside: 3, added: 3, removed: 0, names: ["TCP r27a.example.com:443", "TCP r27b.example.com:443", "TCP r27c.example.com:443"]},
    {iteration: 28, run_id: "8102", outside: 1, added: 0, removed: 1, names: []},
    {iteration: 29, run_id: "8103", outside: 4, added: 4, removed: 0, names: ["TCP r29a.example.com:443", "TCP r29b.example.com:443", "TCP r27a.example.com:443", "UDP r29d.example.com:53"]},
    {iteration: 30, run_id: "8104", outside: 25, added: 25, removed: 0,
     names: [range(1; 21) | "TCP r30-\(if . < 10 then "0" else "" end)\(.).example.com:443"]}]'
  run_step setup
  check "later: setup succeeds" eq "$?" 0
  check "later: learning, not settled" eq "$(jqf '.start_mode + "/" + .start_reason' auto_whitelist_config.json)" "learning/unsettled"
  check "later: the setup says so" file_has_text "$CASE_DIR/setup.out" \
    "Mode: LEARNING, NOT SETTLED (iteration 31; 30 runs, past auto_whitelist_max_iterations (25), and 1/3 consecutive runs without a new endpoint, 2 endpoints)."
  check "later: no warning at the setup" eq "$(warnings_of "$CASE_DIR/setup.out")" 0
  check "later: the config carries the 5 runs" eq "$(jqf '[.recent_runs[].iteration] | tojson' auto_whitelist_config.json)" "[26,27,28,29,30]"
  gist_exception
  run_step teardown
  check "later: learning verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" learning
  check "later: learned" file_has "$STUB_DIR/augment_called" called
  check "later: counter reset, still not settled" eq "$(jqf '"\(.iteration)/\(.stable_count)/\(.mode)/\(.mode_reason)"' auto_whitelist_state.json)" "31/0/learning/unsettled"
  check "later: the last 5 runs kept" eq "$(jqf '[.recent_runs[].iteration] | tojson' auto_whitelist_state.json)" "[27,28,29,30,31]"
  check "later: 20 names a run at most" eq "$(jqf '[.recent_runs[].names | length] | tojson' auto_whitelist_state.json)" "[3,0,4,20,1]"
  check "later: one warning" eq "$(warnings_of "$CASE_DIR/teardown.out")" 1
  check "later: the warning's counts and names" file_has_text "$CASE_DIR/teardown.out" \
    "has not settled after 31 runs (auto_whitelist_max_iterations: 25). It keeps learning and is not enforced: a new endpoint does not fail the job until 3 consecutive runs see nothing new (now 0/3). What the last 5 run(s) added, oldest first: 3, 0, 4, 25, 1 endpoint(s) ($GIST_LABEL, TCP r30-01.example.com:443, TCP r30-02.example.com:443, TCP r30-03.example.com:443, TCP r30-04.example.com:443, TCP r30-05.example.com:443, TCP r30-06.example.com:443, TCP r30-07.example.com:443, TCP r30-08.example.com:443, TCP r30-09.example.com:443, and 23 more additions)."
  check "later: the dropped run is not named" file_lacks "$CASE_DIR/teardown.out" "r26a"
  check "later: the summary's rows, oldest first" eq "$(grep -E '^\| (27|28|29|30|31) \|' "$CASE_DIR/summary.md" | cut -d'|' -f2 | tr -d ' ' | tr '\n' ',')" "27,28,29,30,31,"
  check "later: a row past 10 names" file_has_text "$CASE_DIR/summary.md" \
    "| 30 | 8104 | 25 | 25 | 0 | \`TCP r30-01.example.com:443\`, \`TCP r30-02.example.com:443\`, \`TCP r30-03.example.com:443\`, \`TCP r30-04.example.com:443\`, \`TCP r30-05.example.com:443\`, \`TCP r30-06.example.com:443\`, \`TCP r30-07.example.com:443\`, \`TCP r30-08.example.com:443\`, \`TCP r30-09.example.com:443\`, \`TCP r30-10.example.com:443\` and 15 more |"
  check "later: a run that added nothing" file_has_text "$CASE_DIR/summary.md" "| 28 | 8102 | 1 | 0 | 1 |  |"
  run_step finalize
  check "later: finalize passes" eq "$?" 0

  # The same whitelist with an empty AW_UNSETTLED (an empty input): learn.
  new_case unsettled_keeps_learning_past_max_iterations_empty
  one_eligible 40 0
  run_step setup AW_UNSETTLED=
  check "empty: learning, not settled" eq "$(jqf '.unsettled + "/" + .start_mode + "/" + .start_reason' auto_whitelist_config.json)" "learn/learning/unsettled"

  # Exactly at the budget (25 runs saved, 25 allowed): "at", not "past".
  new_case unsettled_keeps_learning_past_max_iterations_at
  one_eligible 25 0
  run_step setup
  check "at: learning, not settled" eq "$(jqf '.start_mode + "/" + .start_reason' auto_whitelist_config.json)" "learning/unsettled"
  check "at: the setup says at" file_has_text "$CASE_DIR/setup.out" \
    "Mode: LEARNING, NOT SETTLED (iteration 26; 25 runs, at auto_whitelist_max_iterations (25), and 0/3 consecutive runs"
  finish_case unsettled_keeps_learning_past_max_iterations
}

# A whitelist past max_iterations that then settles is enforced, as one that
# settles within the budget is: stability is the one way to enforcement.
scenario_unsettled_settles_after_max_iterations() {
  begin unsettled_settles_after_max_iterations
  one_eligible 30 2
  run_step setup
  check "setup succeeds" eq "$?" 0
  check "learning, not settled yet" eq "$(jqf '.start_mode + "/" + .start_reason' auto_whitelist_config.json)" "learning/unsettled"
  run_step teardown
  check "teardown succeeds" eq "$?" 0
  check "a run with nothing new is stable" eq "$(jqf '.run_stable' auto_whitelist_verdict.json)" true
  check "third stable run: the next run enforces" eq "$(jqf '"\(.iteration)/\(.stable_count)/\(.mode)/\(.mode_reason)"' auto_whitelist_state.json)" "31/3/enforcing/stable"
  check "announced" file_has_text "$CASE_DIR/teardown.out" "The whitelist is settled (3 consecutive runs without a new endpoint): the next run ENFORCES it."
  check "no warning" eq "$(warnings_of "$CASE_DIR/teardown.out")" 0
  check "the summary does not say it keeps learning" file_lacks "$CASE_DIR/summary.md" "has not settled"
  check "the run is recorded" eq "$(jqf '.recent_runs[-1] | "\(.iteration)/\(.added)/\(.outside)"' auto_whitelist_state.json)" "31/0/0"
  run_step finalize
  check "finalize passes" eq "$?" 0

  # The next run enforces: a new endpoint fails it and is not learned.
  new_case unsettled_settles_after_max_iterations_next
  one_eligible 31 3
  run_step setup
  check "next: enforcing, stable" eq "$(jqf '.start_mode + "/" + .start_reason' auto_whitelist_config.json)" "enforcing/stable"
  gist_exception
  run_step teardown
  check "next: violation" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" violation
  check "next: nothing learned" no_file "$STUB_DIR/augment_called"
  check "next: still enforcing" eq "$(jqf '"\(.mode)/\(.mode_reason)"' auto_whitelist_state.json)" "enforcing/stable"
  check "next: no not-settled warning" file_lacks "$CASE_DIR/teardown.out" "has not settled"
  run_step finalize
  check "next: finalize fails the job" eq "$?" 1
  finish_case unsettled_settles_after_max_iterations
}

# auto_whitelist_unsettled takes learn or enforce, in any case; anything else
# stops the setup before it reads an artifact, with the value on one line.
scenario_unsettled_input_is_checked() {
  begin unsettled_input_is_checked
  local value
  for value in warn fail "learn
::error::injected"; do
    new_case unsettled_input_is_checked_value
    one_eligible 30 0
    run_step setup "AW_UNSETTLED=$value"
    check "'$value': setup fails" eq "$?" 1
    check "'$value': says why" file_has_text "$CASE_DIR/setup.out" "::error::auto_whitelist_unsettled must be learn or enforce (got '"
    check "'$value': on one line" eq "$(grep -c '^::error::' "$CASE_DIR/setup.out")" 1
    check "'$value': nothing listed" eq "$(grep -c 'actions/artifacts' "$STUB_DIR/calls.log")" 0
    check "'$value': no config" no_file "$(wd)/auto_whitelist_config.json"
  done
  new_case unsettled_input_is_checked_learn
  one_eligible 30 0
  run_step setup AW_UNSETTLED=LEARN
  check "LEARN: learning, not settled" eq "$(jqf '.unsettled + "/" + .start_mode + "/" + .start_reason' auto_whitelist_config.json)" "learn/learning/unsettled"
  finish_case unsettled_input_is_checked
}

# promote_exceptions acts on enforcing runs only. With learn a whitelist past
# max_iterations that has not settled is learning, and promotion changes
# nothing; once it settles, it is enforced and promotion adds the endpoints
# outside it. With enforce a whitelist past max_iterations is enforced, and
# promotion adds them, as before the input.
scenario_promote_with_each_unsettled_value() {
  begin promote_with_each_unsettled_value
  # learn, not settled: a learning run, whatever promote says.
  local promote
  for promote in true false; do
    new_case promote_learn_unsettled
    one_eligible 30 0
    run_step setup
    gist_exception
    run_step teardown "AW_PROMOTE=$promote"
    check "learn, not settled, promote $promote: learning" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" learning
    check "learn, not settled, promote $promote: learned" eq "$(jqf '[.whitelists[0].endpoints[].domain] | index("gist.githubusercontent.com") != null' auto_whitelist.json)" true
    check "learn, not settled, promote $promote: no promotion said" file_lacks "$CASE_DIR/teardown.out" "PROMOTED"
    check "learn, not settled, promote $promote: still not settled" eq "$(jqf '"\(.mode)/\(.mode_reason)"' auto_whitelist_state.json)" "learning/unsettled"
    check "learn, not settled, promote $promote: the warning" file_has "$CASE_DIR/teardown.out" "^::warning::auto_whitelist: the whitelist has not settled after 31 runs"
    run_step finalize
    check "learn, not settled, promote $promote: passes" eq "$?" 0
  done

  # learn, settled: an enforcing run; promotion adds, its absence fails.
  new_case promote_learn_settled
  one_eligible 30 3
  run_step setup
  check "learn, settled: enforcing" eq "$(jqf '.start_mode + "/" + .start_reason' auto_whitelist_config.json)" "enforcing/stable"
  gist_exception
  run_step teardown AW_PROMOTE=true
  check "learn, settled, promote: promoted" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" promoted
  check "learn, settled, promote: added" eq "$(jqf '[.whitelists[0].endpoints[].domain] | index("gist.githubusercontent.com") != null' auto_whitelist.json)" true
  check "learn, settled, promote: said" file_has "$CASE_DIR/teardown.out" "PROMOTED"
  check "learn, settled, promote: still enforcing" eq "$(jqf '"\(.stable_count)/\(.mode)/\(.mode_reason)"' auto_whitelist_state.json)" "3/enforcing/stable"
  check "learn, settled, promote: the run is recorded" eq "$(jqf '.recent_runs[-1] | "\(.iteration)/\(.added)/\(.names[0])"' auto_whitelist_state.json)" "31/1/$GIST_LABEL"
  check "learn, settled, promote: no not-settled warning" file_lacks "$CASE_DIR/teardown.out" "has not settled"
  run_step finalize
  check "learn, settled, promote: passes" eq "$?" 0
  new_case promote_learn_settled_off
  one_eligible 30 3
  run_step setup
  gist_exception
  run_step teardown AW_PROMOTE=false
  check "learn, settled, no promote: violation" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" violation
  check "learn, settled, no promote: not recorded as learned" eq "$(jqf '.recent_runs | length' auto_whitelist_state.json)" 0
  run_step finalize
  check "learn, settled, no promote: fails" eq "$?" 1

  # enforce, not settled: an enforcing run by max_iterations; promotion
  # adds, its absence fails.
  new_case promote_enforce_unsettled
  one_eligible 30 0
  run_step setup AW_UNSETTLED=enforce
  check "enforce, not settled: enforcing" eq "$(jqf '.start_mode + "/" + .start_reason' auto_whitelist_config.json)" "enforcing/max_iterations"
  gist_exception
  run_step teardown AW_PROMOTE=true
  check "enforce, not settled, promote: promoted" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" promoted
  check "enforce, not settled, promote: added" eq "$(jqf '[.whitelists[0].endpoints[].domain] | index("gist.githubusercontent.com") != null' auto_whitelist.json)" true
  check "enforce, not settled, promote: still enforcing" eq "$(jqf '"\(.stable_count)/\(.mode)/\(.mode_reason)"' auto_whitelist_state.json)" "0/enforcing/max_iterations"
  check "enforce, not settled, promote: no not-settled warning" file_lacks "$CASE_DIR/teardown.out" "has not settled"
  run_step finalize
  check "enforce, not settled, promote: passes" eq "$?" 0
  new_case promote_enforce_unsettled_off
  one_eligible 30 0
  run_step setup AW_UNSETTLED=enforce
  gist_exception
  run_step teardown AW_PROMOTE=false
  check "enforce, not settled, no promote: violation" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" violation
  check "enforce, not settled, no promote: nothing learned" no_file "$STUB_DIR/augment_called"
  run_step finalize
  check "enforce, not settled, no promote: fails" eq "$?" 1
  finish_case promote_with_each_unsettled_value
}

# The state keeps its format: a state saved before recent_runs existed, or
# with a recent_runs this version cannot read, loads; what it holds is put on
# one line before it reaches a workflow command or the summary. A config
# written by a setup before auto_whitelist_unsettled is read as that setup
# meant it: a whitelist past max_iterations is enforced.
scenario_older_states_and_configs_load() {
  begin older_states_and_configs_load
  # A state as action 1.2.8 saved it for a whitelist enforced by
  # max_iterations.
  one_eligible 30 0
  seed_state '{format: 2, artifact_name: "edamame-auto-whitelist-ubuntu-latest-linux-x64", iteration: 30, stable_count: 0,
    mode: "enforcing", mode_reason: "max_iterations", last_verdict: "violation", last_removed_count: 0,
    updated_at: "2026-12-05T12:55:28Z", run_id: "8001", run_attempt: "1", workflow: ".github/workflows/release.yml",
    branch: "main", runner_os: "Linux", runner_arch: "X64"}'
  run_step setup
  check "1.2.8 state: setup succeeds" eq "$?" 0
  check "1.2.8 state: learning again, not settled" eq "$(jqf '.start_mode + "/" + .start_reason' auto_whitelist_config.json)" "learning/unsettled"
  check "1.2.8 state: no runs carried" eq "$(jqf '.recent_runs | tojson' auto_whitelist_config.json)" "[]"
  gist_exception
  run_step teardown
  check "1.2.8 state: learning verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" learning
  check "1.2.8 state: the format is unchanged" eq "$(jqf '.format' auto_whitelist_state.json)" 2
  check "1.2.8 state: this run recorded" eq "$(jqf '[.recent_runs[].iteration] | tojson' auto_whitelist_state.json)" "[31]"
  run_step finalize
  check "1.2.8 state: passes" eq "$?" 0

  # recent_runs that is not a list.
  new_case older_states_and_configs_load_string
  one_eligible 30 0
  seed_state '.recent_runs = "not a list"'
  run_step setup
  check "a string: setup succeeds" eq "$?" 0
  check "a string: read as none" eq "$(jqf '.recent_runs | tojson' auto_whitelist_config.json)" "[]"

  # Entries that are not runs, values out of shape, text with control
  # characters, a backtick and a bar.
  new_case older_states_and_configs_load_junk
  one_eligible 30 0
  seed_state '.recent_runs = ["junk", 5, null,
    {iteration: -1, run_id: "77\n::error::run", outside: "many", added: 2.7, removed: null,
     names: ["TCP a|b`c.example.com:443\n::error::injected", 7, {}]}]'
  run_step setup
  check "junk: setup succeeds" eq "$?" 0
  check "junk: only the run is kept, cleaned" eq "$(jqf '.recent_runs | tojson' auto_whitelist_config.json)" \
    '[{"iteration":null,"run_id":"77?::error::run","outside":null,"added":2,"removed":null,"names":["TCP a|b`c.example.com:443?::error::injected","7","{}"]}]'
  run_step teardown
  check "junk: teardown succeeds" eq "$?" 0
  check "junk: no workflow command from the state" eq "$(grep -c '^::error::' "$CASE_DIR/teardown.out")" 0
  check "junk: the warning has the name on its line, neutralized" file_has_text "$CASE_DIR/teardown.out" "TCP a?b?c.example.com:443?::error::injected"
  check "junk: the summary escapes the bar and the backtick" file_has_text "$CASE_DIR/summary.md" \
    "| ? | 77?::error::run | ? | 2 | ? | \`TCP a\\|b'c.example.com:443?::error::injected\`, \`7\`, \`{}\` |"
  check "junk: the summary has no line from the state" eq "$(grep -c '^::error::' "$CASE_DIR/summary.md")" 0
  run_step finalize
  check "junk: passes" eq "$?" 0

  # A config from a setup before auto_whitelist_unsettled (no unsettled, no
  # recent_runs): the teardown enforces at the budget, as that setup did.
  new_case older_states_and_configs_load_config
  one_eligible 24 0
  run_step setup
  jq 'del(.unsettled, .recent_runs)' "$(wd)/auto_whitelist_config.json" > "$(wd)/config.tmp" && mv "$(wd)/config.tmp" "$(wd)/auto_whitelist_config.json"
  gist_exception
  run_step teardown
  check "old config: teardown succeeds" eq "$?" 0
  check "old config: the next run enforces by max_iterations" eq "$(jqf '"\(.iteration)/\(.mode)/\(.mode_reason)"' auto_whitelist_state.json)" "25/enforcing/max_iterations"
  check "old config: no not-settled warning" file_lacks "$CASE_DIR/teardown.out" "has not settled"
  check "old config: this run recorded" eq "$(jqf '[.recent_runs[].iteration] | tojson' auto_whitelist_state.json)" "[25]"
  finish_case older_states_and_configs_load
}

# The input reaches the script: action.yml declares it with the default
# learn and passes it to the setup step, and the lifecycle test's feature
# workflow, which must reach an enforcing run within a few iterations,
# pins enforce.
scenario_unsettled_input_reaches_the_setup() {
  begin unsettled_input_reaches_the_setup
  local feature="$ROOT/.github/workflows/test_auto_whitelist_feature.yml"
  check "the input's default is learn" eq "$(awk '
      { line = $0; sub(/\r$/, "", line) }
      line == "  auto_whitelist_unsettled:" { inside = 1; next }
      inside && line ~ /^  [a-z]/ { exit }
      inside && line ~ /^    default: / { print line }' "$ROOT/action.yml")" '    default: "learn"'
  check "the setup step gets it" eq "$(step_block "Set up the auto-whitelist" | grep -cxF "        AW_UNSETTLED: \${{ inputs.auto_whitelist_unsettled }}")" 1
  check "the teardown step does not need it" eq "$(step_block "Check and learn the auto-whitelist" | grep -c 'AW_UNSETTLED')" 0
  check "the feature workflow pins enforce" eq "$(tr -d '\r' < "$feature" | grep -cxF '          auto_whitelist_unsettled: "enforce"')" 1
  finish_case unsettled_input_reaches_the_setup
}

# Names reach the log as data. Every name the log prints (the endpoints
# outside the whitelist, the endpoints added, the runs kept in the state, the
# warning) shows "##[", a new line and a % escape with "?" in their place.
scenario_names_reach_the_log_as_data() {
  begin names_reach_the_log_as_data
  one_eligible 30 0
  seed_state '.recent_runs = [{iteration: 30, run_id: "8104\n::error::run", outside: 4, added: 4, removed: 0,
    names: ["TCP ##[error]old.example.com:443", "TCP ::warning::old.example.com:443",
            "TCP %0A::error::old.example.com:443", "TCP old.example.com\n::warning::forged-old:443"]}]'
  run_step setup
  check "setup succeeds" eq "$?" 0
  jq -n '{success: true, evaluated: 7, conforming: 3, non_conforming: [
      {name: "##[error]x.example.com", process: "python3", owner: "FASTLY"},
      {name: "::warning::x.example.com", process: "py\n##[group]proc", owner: "FASTLY"},
      {name: "%0A::error::x.example.com", process: "python3", owner: "%0A::error::owner"},
      {name: "x.example.com\n::warning::forged", process: "python3", owner: "##[add-mask]FASTLY"}]
    | map({protocol: "TCP", src_ip: "10.1.0.4", src_port: 50123, dst_ip: "185.199.110.133", dst_port: 443,
           dst_domain: .name, as_number: 54113, as_owner: .owner, process: .process,
           last_activity: "2026-09-29T10:05:00Z", reason: "Domain mismatch"})}' > "$STUB_DIR/evaluate.json"
  echo 1 > "$STUB_DIR/evaluate_rc"
  jq -n '["##[error]x.example.com", "::warning::x.example.com", "%0A::error::x.example.com", "x.example.com\n::warning::forged"]
    | map({domain: ., port: 443, protocol: "TCP"})' > "$STUB_DIR/augment_added.json"
  run_step teardown
  check "teardown succeeds" eq "$?" 0
  check "learning, not settled" eq "$(jqf '.next_mode + "/" + .next_reason' auto_whitelist_verdict.json)" "learning/unsettled"
  check "no ##[ in the log" eq "$(grep -c '##\[' "$CASE_DIR/teardown.out")" 0
  check "no line starts a workflow command but the action's own" \
    eq "$(grep -E '^[[:space:]]*::' "$CASE_DIR/teardown.out" | grep -cvE '^::(warning|notice|error)::auto_whitelist')" 0
  check "no % in a warning" eq "$(grep '^::warning::' "$CASE_DIR/teardown.out" | grep -c '%')" 0
  check "one warning" eq "$(warnings_of "$CASE_DIR/teardown.out")" 1
  check "the warning names them, neutralized" file_has_text "$CASE_DIR/teardown.out" \
    "(TCP ???error?x.example.com:443, TCP ::warning::x.example.com:443, TCP ?0A::error::x.example.com:443, TCP x.example.com?::warning::forged:443, TCP ???error?old.example.com:443, TCP ::warning::old.example.com:443, TCP ?0A::error::old.example.com:443, TCP old.example.com?::warning::forged-old:443)"
  check "the run kept in the state, neutralized" file_has_text "$CASE_DIR/teardown.out" \
    "  iteration 30 (run 8104?::error::run): 4 outside the whitelist, 4 added, 0 removed: TCP ???error?old.example.com:443,"
  check "an endpoint outside the whitelist, neutralized" file_has_text "$CASE_DIR/teardown.out" \
    "  - TCP x.example.com?::warning::forged 185.199.110.133:443 process=python3 AS54113 ???add-mask?FASTLY"
  check "a process, neutralized" file_has_text "$CASE_DIR/teardown.out" "process=py????group?proc AS54113 FASTLY"
  check "an owner, neutralized" file_has_text "$CASE_DIR/teardown.out" "AS54113 ?0A::error::owner"
  check "an endpoint added, neutralized" file_has_text "$CASE_DIR/teardown.out" "  - TCP ???error?x.example.com  ports=443 "
  check "the state keeps the names on one line" eq "$(jqf '.recent_runs[-1].names | tojson' auto_whitelist_state.json)" \
    '["TCP ##[error]x.example.com:443","TCP ::warning::x.example.com:443","TCP %0A::error::x.example.com:443","TCP x.example.com?::warning::forged:443"]'
  run_step finalize
  check "finalize passes" eq "$?" 0
  finish_case names_reach_the_log_as_data
}

# A run that added nothing says what it saw: a clean run past max_iterations
# (the first run after a 1.2.8 state enforced by max_iterations, here) saw
# nothing new; runs that saw endpoints outside the whitelist, or removed
# some, are counted apart, and so are runs recorded without their counts.
scenario_unsettled_warning_says_what_the_runs_saw() {
  begin unsettled_warning_says_what_the_runs_saw
  one_eligible 30 0
  seed_state '{format: 2, artifact_name: "edamame-auto-whitelist-ubuntu-latest-linux-x64", iteration: 30, stable_count: 0,
    mode: "enforcing", mode_reason: "max_iterations", last_verdict: "conforming", last_removed_count: 0,
    updated_at: "2026-12-05T12:55:28Z", run_id: "8001", run_attempt: "1", workflow: ".github/workflows/release.yml",
    branch: "main", runner_os: "Linux", runner_arch: "X64"}'
  run_step setup
  run_step teardown
  check "clean: teardown succeeds" eq "$?" 0
  check "clean: a stable learning run" eq "$(jqf '"\(.verdict)/\(.run_stable)"' auto_whitelist_verdict.json)" "learning/true"
  check "clean: still not settled" eq "$(jqf '"\(.iteration)/\(.stable_count)/\(.mode)/\(.mode_reason)"' auto_whitelist_state.json)" "31/1/learning/unsettled"
  check "clean: the warning says the run saw nothing new" file_has_text "$CASE_DIR/teardown.out" \
    "(now 1/3). The last 1 run(s) saw nothing new and added nothing. To enforce it as it stands"
  check "clean: no false reason" file_lacks "$CASE_DIR/teardown.out" "outside the whitelist or removed"
  run_step finalize
  check "clean: passes" eq "$?" 0

  new_case unsettled_warning_says_what_the_runs_saw_mixed
  one_eligible 30 0
  seed_state '.recent_runs = [
    {iteration: 28, run_id: "8102", outside: 2, added: 0, removed: 0, names: []},
    {iteration: 29, run_id: "8103", outside: "many", added: 0, removed: 0, names: []},
    {iteration: 30, run_id: "8104", outside: 0, added: 0, removed: 1, names: []}]'
  run_step setup
  run_step teardown
  check "mixed: teardown succeeds" eq "$?" 0
  check "mixed: each run counted once" file_has_text "$CASE_DIR/teardown.out" \
    "The last 4 run(s) added nothing: 1 saw nothing new, 2 saw endpoints outside the whitelist or removed endpoints from it, 1 carry no record of what they saw. To enforce it"
  finish_case unsettled_warning_says_what_the_runs_saw
}

# What a run records of itself, and what the warning makes of the records:
# the endpoints outside the whitelist, those added and those removed are
# three counts; a name is cut to 200 characters; a name several runs added
# is named once.
scenario_unsettled_record_counts_and_names() {
  begin unsettled_record_counts_and_names
  one_eligible 30 0
  seed_state '.recent_runs = [
    {iteration: 29, run_id: "8103", outside: 2, added: 2, removed: 0, names: ["TCP a.example.com:443", "TCP b.example.com:443"]},
    {iteration: 30, run_id: "8104", outside: 2, added: 2, removed: 0, names: ["TCP a.example.com:443", "TCP c.example.com:443"]}]'
  run_step setup
  local long
  long="$(printf 'l%.0s' $(seq 1 240)).example.com"
  jq -n --arg long "$long" '{success: true, evaluated: 6, conforming: 3, non_conforming: [
      "gist.githubusercontent.com", $long, "folded.example.com"]
    | map({protocol: "TCP", src_ip: "10.1.0.4", src_port: 50123, dst_ip: "185.199.110.133", dst_port: 443,
           dst_domain: ., as_number: 54113, as_owner: "FASTLY", process: "python3",
           last_activity: "2026-09-29T10:05:00Z", reason: "Domain mismatch"})}' > "$STUB_DIR/evaluate.json"
  echo 1 > "$STUB_DIR/evaluate_rc"
  jq -n --arg long "$long" '["gist.githubusercontent.com", $long] | map({domain: ., port: 443, protocol: "TCP"})' \
    > "$STUB_DIR/augment_added.json"
  echo '["raw.githubusercontent.com"]' > "$STUB_DIR/augment_remove.json"
  run_step teardown
  check "teardown succeeds" eq "$?" 0
  check "three counts: outside, added, removed" eq "$(jqf '.recent_runs[-1] | "\(.outside)/\(.added)/\(.removed)"' auto_whitelist_state.json)" "3/2/1"
  check "the verdict agrees" eq "$(jqf '"\(.non_conforming | length)/\(.added | length)/\(.removed_count)"' auto_whitelist_verdict.json)" "3/2/1"
  check "a long name is cut to 200 characters" eq "$(jqf '.recent_runs[-1].names | map(length) | tojson' auto_whitelist_state.json)" "[34,200]"
  check "the cut name starts as the name" eq "$(jqf '.recent_runs[-1].names[1][0:8]' auto_whitelist_state.json)" "TCP llll"
  check "the log line of the run" file_has_text "$CASE_DIR/teardown.out" \
    "  iteration 31 (run $RUN_ID): 3 outside the whitelist, 2 added, 1 removed: $GIST_LABEL, TCP llll"
  check "a name two runs added is named once" file_has_text "$CASE_DIR/teardown.out" \
    "What the last 3 run(s) added, oldest first: 2, 2, 2 endpoint(s) ($GIST_LABEL, TCP $(printf 'l%.0s' $(seq 1 196)), TCP a.example.com:443, TCP c.example.com:443, TCP b.example.com:443, and 1 more additions)."
  finish_case unsettled_record_counts_and_names
}

# A refused check certifies nothing and says nothing about settling; a
# config whose setting this version does not know is read as enforce, the
# behaviour of every version before the setting.
scenario_unsettled_refused_and_unknown_setting() {
  begin unsettled_refused_and_unknown_setting
  one_eligible 30 0
  run_step setup
  echo '{"success": false, "error": "capture is not running: no traffic was observed to check against the whitelist"}' > "$STUB_DIR/evaluate.json"
  echo 2 > "$STUB_DIR/evaluate_rc"
  run_step teardown
  check "refused: teardown records it" eq "$?" 0
  check "refused verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" refused
  check "refused: no not-settled warning" file_lacks "$CASE_DIR/teardown.out" "has not settled"
  check "refused: nothing about settling in the summary" file_lacks "$CASE_DIR/summary.md" "has not settled"
  check "refused: no run recorded" eq "$(jqf '.recent_runs | length' auto_whitelist_state.json)" 0

  new_case unsettled_refused_and_unknown_setting_config
  one_eligible 30 0
  run_step setup
  jq '.unsettled = "Learn later"' "$(wd)/auto_whitelist_config.json" > "$(wd)/config.tmp" && mv "$(wd)/config.tmp" "$(wd)/auto_whitelist_config.json"
  gist_exception
  run_step teardown
  check "unknown setting: teardown succeeds" eq "$?" 0
  check "unknown setting: read as enforce" eq "$(jqf '"\(.iteration)/\(.mode)/\(.mode_reason)"' auto_whitelist_state.json)" "31/enforcing/max_iterations"
  check "unknown setting: no not-settled warning" file_lacks "$CASE_DIR/teardown.out" "has not settled"
  finish_case unsettled_refused_and_unknown_setting
}

# recent_runs travels between the steps in files, never as an argument: five
# runs of 20 names of 200 characters pass the 32 K characters a whole command
# line may hold on Windows. A jq that records any argument longer than 8 KiB
# stands in for the real one.
scenario_recent_runs_travel_in_files() {
  begin recent_runs_travel_in_files
  # A wrapper that called itself would never return.
  if [[ "$REAL_JQ" != /* ]]; then
    check "jq has a path ($REAL_JQ)" false
    finish_case recent_runs_travel_in_files
    return
  fi
  cat > "$CASE_DIR/bin/jq" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do
  if ((\${#a} > 8192)); then echo "\${#a}" >> "\$STUB_DIR/long_args.log"; fi
done
exec "$REAL_JQ" "\$@"
STUB
  chmod +x "$CASE_DIR/bin/jq"
  one_eligible 30 0
  # $i and $n are jq variables.
  # shellcheck disable=SC2016
  seed_state '.recent_runs = [range(26; 31) as $i | {iteration: $i, run_id: "8\($i)", outside: 20, added: 20, removed: 0,
    names: [range(20) as $n | "TCP \($i)-\($n)-" + ("x" * 180) + ".example.com:443"]}]'
  run_step setup
  check "setup succeeds" eq "$?" 0
  check "the config carries the five runs" eq "$(jqf '.recent_runs | map(.names | length) | tojson' auto_whitelist_config.json)" "[20,20,20,20,20]"
  gist_exception
  run_step teardown
  check "teardown succeeds" eq "$?" 0
  check "the state keeps the last five" eq "$(jqf '[.recent_runs[].iteration] | tojson' auto_whitelist_state.json)" "[27,28,29,30,31]"
  check "no argument past 8 KiB" no_file "$STUB_DIR/long_args.log"
  finish_case recent_runs_travel_in_files
}

# forged_commands FILE: how many lines of FILE the runner would act on that
# the action did not write. A line holds "##[" (the runner's older parser acts
# on it anywhere), or starts with "::" once leading whitespace is removed and
# is not one of the action's own ::warning::, ::notice:: or ::error:: lines
# (each starts "::<kind>::auto_whitelist"), or is one of those and holds a %
# (an escape the runner decodes). A carriage return ends a line for the
# runner as a new line does; any byte that is not printable ASCII counts as
# whitespace, which is wider than the runner's.
forged_commands() {
  LC_ALL=C awk '
    { n = split($0, piece, "\r")
      for (i = 1; i <= n; i++) {
        p = piece[i]
        if (index(p, "##[")) { bad++; continue }
        sub(/^[^!-~]+/, "", p)
        if (p ~ /^::/ && (p !~ /^::(warning|notice|error)::auto_whitelist/ || index(p, "%"))) bad++
      } }
    END { print bad + 0 }' "$1"
}

# Every field a teardown log line prints is data, whatever it holds: given
# "##[error]", a new line followed by "::error::", "%0A" or a leading "::",
# no field leaves a line the runner acts on, and no line starts with a
# field, an empty one included (the protocol here): each line of the lists
# starts with "  - ". The fields: the protocol, name, address, port, process,
# AS number and owner of an endpoint outside the whitelist; the protocol,
# names, addresses, port, port ranges and AS number of an endpoint added; the
# run id and names of a run kept in the state.
scenario_every_logged_field_is_data() {
  begin every_logged_field_is_data
  one_eligible 30 0
  seed_state '.recent_runs = [{iteration: 30, run_id: "##[error]run\n::error::run%0A", outside: 1, added: 2, removed: 0,
    names: ["::error::n", "x\n##[error]y"]}]'
  run_step setup
  check "setup succeeds" eq "$?" 0
  jq -n '{success: true, evaluated: 4, conforming: 2, non_conforming: [
      {protocol: "TCP\n::error::proto", src_ip: "10.1.0.4", src_port: 50123, dst_ip: "1.2.3.4\n::error::ip",
       dst_port: "443##[error]port", dst_domain: "::warning::dom", as_number: "%0A::error::as",
       as_owner: "own\n::error::owner", process: "##[group]proc", last_activity: "2026-09-29T10:05:00Z", reason: "Domain mismatch"},
      {protocol: "", src_ip: "10.1.0.4", src_port: 50124, dst_ip: "", dst_port: "", dst_domain: "::error::empty",
       as_number: null, as_owner: "", process: "", last_activity: "2026-09-29T10:05:00Z", reason: "Domain mismatch"}]}' \
    > "$STUB_DIR/evaluate.json"
  echo 1 > "$STUB_DIR/evaluate_rc"
  jq -n '[
      {protocol: "", domain: "::error::d1", port: "8443\n::error::port"},
      {protocol: "UDP\n::error::p", ips: ["10.0.0.1", "##[error]ip"],
       ports: [{start: "1##[error]s", end: "2\n::error::e"}, "53%0A::error::x"]},
      {protocol: "TCP", ip: "::error::ip3", ports: [], unresolved_only: true, as_number: "##[error]as\n::error::as"},
      {protocol: "TCP", domains: ["a.example.com", "%0A##[error]d"], port: 443}]' > "$STUB_DIR/augment_added.json"
  run_step teardown
  check "teardown succeeds" eq "$?" 0
  check "learning, not settled" eq "$(jqf '.next_mode + "/" + .next_reason' auto_whitelist_verdict.json)" "learning/unsettled"
  check "no line the runner would act on" eq "$(forged_commands "$CASE_DIR/teardown.out")" 0
  check "no carriage return" eq "$(LC_ALL=C grep -c "$CR" "$CASE_DIR/teardown.out")" 0
  check "outside: every field shown, neutralized" file_has_text "$CASE_DIR/teardown.out" \
    "  - TCP?::error::proto ::warning::dom 1.2.3.4?::error::ip:443???error?port process=???group?proc AS?0A::error::as own?::error::owner"
  check "outside: empty fields shown as ?" file_has_text "$CASE_DIR/teardown.out" \
    "  - ? ::error::empty ?:? process=? AS? "
  check "added: an empty protocol, a single port" file_has_text "$CASE_DIR/teardown.out" \
    "  - ? ::error::d1  ports=8443?::error::port "
  check "added: addresses and port ranges" file_has_text "$CASE_DIR/teardown.out" \
    "  - UDP?::error::p  10.0.0.1,???error?ip ports=1???error?s-2?::error::e,53?0A::error::x "
  check "added: an AS number" file_has_text "$CASE_DIR/teardown.out" \
    "  - TCP  ::error::ip3 ports= AS???error?as?::error::as (unnamed traffic only)"
  check "added: names" file_has_text "$CASE_DIR/teardown.out" \
    "  - TCP a.example.com,?0A???error?d  ports=443 "
  check "the run kept: its run id and names" file_has_text "$CASE_DIR/teardown.out" \
    "  iteration 30 (run ???error?run?::error::run?0A): 1 outside the whitelist, 2 added, 0 removed: ::error::n, x????error?y"
  run_step finalize
  check "finalize passes" eq "$?" 0
  finish_case every_logged_field_is_data
}

# An error text the daemon gives reaches the log and the job's error
# annotation as data, and the posture CLI's error output is shown line by
# line through the action's filter (scripts/log_filter.sh), none of it
# dropped: a refused check, an answer that is no check at all, and a
# learning call that failed.
scenario_error_texts_reach_the_log_as_data() {
  begin error_texts_reach_the_log_as_data
  local forged="it's refused; ##[error]x"$'\n'"::error::forged %0A::error::y"
  one_eligible 4 2
  run_step setup
  jq -n --arg e "$forged" '{success: false, error: $e}' > "$STUB_DIR/evaluate.json"
  echo 2 > "$STUB_DIR/evaluate_rc"
  run_step teardown
  check "refused: teardown records the refusal" eq "$?" 0
  check "refused: the verdict keeps the text as given" eq "$(jqf '.error' auto_whitelist_verdict.json)" "$forged"
  check "refused: the log shows it on one line" file_has_text "$CASE_DIR/teardown.out" \
    "Result: NOT CERTIFIED: it's refused; ## [error]x?::error::forged ?0A::error::y"
  check "refused: no line the runner would act on" eq "$(forged_commands "$CASE_DIR/teardown.out")" 0
  run_step finalize
  check "refused: finalize fails the job" eq "$?" 1
  check "refused: the annotation shows it, without a %" file_has_text "$CASE_DIR/finalize.out" \
    "::error::auto_whitelist: this job's traffic could not be checked against the whitelist: it's refused; ## [error]x?::error::forged ?0A::error::y. Nothing is certified."
  check "refused: finalize: no line the runner would act on" eq "$(forged_commands "$CASE_DIR/finalize.out")" 0

  new_case error_texts_reach_the_log_as_data_no_check
  one_eligible 4 2
  run_step setup
  echo 'not a check' > "$STUB_DIR/evaluate.json"
  echo 1 > "$STUB_DIR/evaluate_rc"
  printf '%s\n' "Error: ##[error]x" "::error::forged" $'  \t::warning::w' $'cr\r::error::c' "plain" > "$STUB_DIR/evaluate_stderr"
  run_step teardown
  check "no check: the teardown fails" eq "$?" 1
  check "no check: the action's error" file_has_text "$CASE_DIR/teardown.out" "::error::auto_whitelist: the posture CLI did not check the traffic"
  check "no check: no line the runner would act on" eq "$(forged_commands "$CASE_DIR/teardown.out")" 0
  check "no check: every line of the error output is shown" eq "$(grep -cxF -e "Error: ## [error]x" -e ": :error::forged" \
    -e $'  \t: :warning::w' -e "cr$CR: :error::c" -e "plain" "$CASE_DIR/teardown.out")" 5

  new_case error_texts_reach_the_log_as_data_learning
  one_eligible 4 2
  run_step setup
  wrap_posture
  jq -n --arg e "$forged" '{success: false, error: $e}' > "$STUB_DIR/augment_answer.json"
  printf '%s\n' "Error: ##[error]x" "::error::forged" "plain" > "$STUB_DIR/augment_stderr"
  run_step teardown
  check "learning failed: the teardown fails" eq "$?" 1
  check "learning failed: the reason, on one line" file_has_text "$CASE_DIR/teardown.out" \
    "::error::auto_whitelist: learning from this job's traffic failed (exit 0): it's refused; ## [error]x?::error::forged ?0A::error::y"
  check "learning failed: no line the runner would act on" eq "$(forged_commands "$CASE_DIR/teardown.out")" 0
  check "learning failed: every line of the error output is shown" eq "$(grep -cxF -e "Error: ## [error]x" -e ": :error::forged" \
    -e "plain" "$CASE_DIR/teardown.out")" 3
  finish_case error_texts_reach_the_log_as_data
}

# A run kept without a number of endpoints added (a state edited by hand, or
# damaged) is unknown, never one that added nothing, and a warning that
# names no endpoint adds no "(, and N more additions)".
scenario_unsettled_warning_reads_uncounted_runs() {
  begin unsettled_warning_reads_uncounted_runs
  one_eligible 30 0
  seed_state '.recent_runs = [
    {iteration: 29, run_id: "8103", outside: 0, added: "many", removed: 0, names: []},
    {iteration: 30, run_id: "8104", outside: 0, added: -1, removed: 0, names: []}]'
  run_step setup
  run_step teardown
  check "uncounted: teardown succeeds" eq "$?" 0
  check "uncounted: not read as nothing added" file_lacks "$CASE_DIR/teardown.out" "added nothing"
  check "uncounted: the counts say so" file_has_text "$CASE_DIR/teardown.out" \
    "What the last 3 run(s) added, oldest first: ?, ?, 0 endpoint(s). A ? is a run whose count was not recorded. To enforce it"

  new_case unsettled_warning_reads_uncounted_runs_unnamed
  one_eligible 30 0
  seed_state '.recent_runs = [{iteration: 30, run_id: "8104", outside: 3, added: 3, removed: 0, names: []}]'
  run_step setup
  run_step teardown
  check "unnamed: teardown succeeds" eq "$?" 0
  check "unnamed: the counts, no empty list of names" file_has_text "$CASE_DIR/teardown.out" \
    "What the last 2 run(s) added, oldest first: 3, 0 endpoint(s). To enforce it"
  check "unnamed: no (, and" file_lacks "$CASE_DIR/teardown.out" "(, and"
  finish_case unsettled_warning_reads_uncounted_runs
}

# The teardown takes the runs it carries from the config the setup wrote,
# not from the file the setup left beside it: a setup that left no such
# file (an earlier version of the action, or a file removed between the
# steps) still carries the runs.
scenario_teardown_reads_recent_runs_from_the_config() {
  begin teardown_reads_recent_runs_from_the_config
  one_eligible 30 0
  seed_state '.recent_runs = [{iteration: 30, run_id: "8104", outside: 1, added: 1, removed: 0, names: ["TCP a.example.com:443"]}]'
  run_step setup
  check "setup succeeds" eq "$?" 0
  rm -f "$(wd)/auto_whitelist_recent_runs.json"
  gist_exception
  run_step teardown
  check "teardown succeeds" eq "$?" 0
  check "the state carries the earlier run and this one" eq "$(jqf '[.recent_runs[].run_id] | tojson' auto_whitelist_state.json)" '["8104","9000"]'
  check "the warning names both" file_has_text "$CASE_DIR/teardown.out" "(TCP gist.githubusercontent.com:443, TCP a.example.com:443)"

  # A file that another step of the job replaced between the two steps is
  # not read either: the runs still come from the config.
  new_case teardown_reads_recent_runs_from_the_config_replaced
  one_eligible 30 0
  seed_state '.recent_runs = [{iteration: 30, run_id: "8104", outside: 1, added: 1, removed: 0, names: ["TCP a.example.com:443"]}]'
  run_step setup
  check "replaced: setup succeeds" eq "$?" 0
  printf '%s\n' '[{"iteration":29,"run_id":"7777","outside":1,"added":1,"removed":0,"names":["TCP planted.example.com:443"]}]' \
    > "$(wd)/auto_whitelist_recent_runs.json"
  gist_exception
  run_step teardown
  check "replaced: teardown succeeds" eq "$?" 0
  check "replaced: the state carries the config's runs" eq "$(jqf '[.recent_runs[].run_id] | tojson' auto_whitelist_state.json)" '["8104","9000"]'
  check "replaced: the planted name is not shown" file_lacks "$CASE_DIR/teardown.out" "planted.example.com"
  finish_case teardown_reads_recent_runs_from_the_config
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
  if [[ -f "$d/augment_stderr" ]]; then cat "$d/augment_stderr" >&2; fi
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

# step_body NAME: the script of the step NAME's `run: |` block, as the runner
# gets it (without its indentation).
step_body() {
  step_block "$1" | awk '
    body && /[^[:space:]]/ && !/^        / { exit }
    body { sub(/^        /, ""); print }
    /^      run: \|$/ { body = 1 }
  '
}

# sessions_gate BINARY WHITELIST BLACKLIST ANOMALOUS [SETUP_TIME]: run the
# action's step "Dump sessions log if requested" (extracted to
# sessions_gate.sh) with these exit_on_* inputs, against a posture stub
# (BINARY: posture_since, whose get-sessions --help lists --since, or
# posture_no_since, whose help does not) and with EDAMAME_POSTURE_SETUP_TIME
# set to SETUP_TIME when one is given. The command lines the stub ran
# (--help excepted) go to sessions_calls.log, the exit status to SESSIONS_RC.
sessions_gate() {
  : > "$CASE_DIR/sessions_calls.log"
  env HOME="$CASE_DIR/home" RUNNER_TEMP="$CASE_DIR/runner_temp" GITHUB_ACTION_PATH="$ROOT" \
    SESSIONS_CALLS="$CASE_DIR/sessions_calls.log" \
    EDAMAME_POSTURE_CMD="$CASE_DIR/sessions_bin/$1" \
    EXIT_ON_WHITELIST_EXCEPTIONS="$2" EXIT_ON_BLACKLISTED_SESSIONS="$3" \
    EXIT_ON_ANOMALOUS_SESSIONS="$4" ${5:+EDAMAME_POSTURE_SETUP_TIME="$5"} \
    bash "$CASE_DIR/sessions_gate.sh" > "$CASE_DIR/sessions_gate.out" 2>&1
  SESSIONS_RC=$?
}
sessions_calls() { tr -d '\r' < "$CASE_DIR/sessions_calls.log"; }
# The action's log filter (scripts/log_filter.sh) leaves no line the runner
# acts on and changes nothing else: "##[" becomes "## [", a "::" that only
# whitespace precedes (at a line start or after a carriage return) becomes
# ": :", a NUL byte becomes "?", and every other byte is copied, CR LF line
# ends included; a last line without a new line gains one. It exits 0
# whatever it reads.
scenario_log_filter_neutralizes_commands_only() {
  begin log_filter_neutralizes_commands_only
  local in="$CASE_DIR/filter.in" out="$CASE_DIR/filter.out" want="$CASE_DIR/filter.want"
  printf '%s\n' "2026-12-10T10:00:00Z INFO edamame_core::capture: session to x.example.com" \
    "::error::forged" "   ::warning::forged" $'\t::add-mask::secret' "a ##[error]b" "###[group]c" \
    $'cr\r::error::d' $'\xc2\xa0::error::nbsp' $'crlf line\r' ":::three" "keeps ::error:: in a line" "" > "$in"
  printf '%s\n' "2026-12-10T10:00:00Z INFO edamame_core::capture: session to x.example.com" \
    ": :error::forged" "   : :warning::forged" $'\t: :add-mask::secret' "a ## [error]b" "### [group]c" \
    $'cr\r: :error::d' $'\xc2\xa0: :error::nbsp' $'crlf line\r' ": ::three" "keeps ::error:: in a line" "" > "$want"
  # A NUL byte is "?": an awk that stopped matching at the NUL but printed
  # the whole line would let the "##[" after it through.
  printf 'nul\000##[error]after\n\000::error::nul-start\n' >> "$in"
  printf 'nul?## [error]after\n?::error::nul-start\n' >> "$want"
  bash "$ROOT/scripts/log_filter.sh" < "$in" > "$out"
  check "the filter exits 0" eq "$?" 0
  check "the output is the input with the commands neutralized" same_lines "$out" "$want"
  check "no line the runner would act on" eq "$(forged_commands "$out")" 0
  printf 'no new line at the end' | bash "$ROOT/scripts/log_filter.sh" > "$out"
  printf 'no new line at the end\n' > "$want"
  check "a last line without a new line is kept, and gains one" cmp -s "$out" "$want"
  : | bash "$ROOT/scripts/log_filter.sh" > "$out"
  check "nothing in, nothing out" eq "$(wc -c < "$out" | tr -d ' ')" 0

  # An image without an awk: the step fails and its log says what is missing.
  local shell
  shell="$(command -v bash)"
  mkdir -p "$CASE_DIR/no_awk"
  (set -o pipefail; echo "::error::forged" | PATH="$CASE_DIR/no_awk" "$shell" "$ROOT/scripts/log_filter.sh") > "$out" 2> "$CASE_DIR/no_awk.err"
  check "no awk: it exits 127" eq "$?" 127
  check "no awk: nothing on the standard output" eq "$(wc -c < "$out" | tr -d ' ')" 0
  check "no awk: one error line that names it" eq \
    "$(grep -c "^::error::.*through 'awk'.*Install 'awk' in the job's image" "$CASE_DIR/no_awk.err")/$(grep -c . "$CASE_DIR/no_awk.err")" 1/1
  finish_case log_filter_neutralizes_commands_only
}

# Under mawk (Debian's and Ubuntu's awk, which holds what it reads) the filter
# runs perl instead: the same bytes come out. A stub awk says it is mawk, or
# that it is not, and is this machine's awk otherwise; the input mixes what
# the filter looks for, and has a line longer than an awk's buffer. Without a
# perl the awk program filters.
scenario_log_filter_writes_the_same_under_mawk() {
  begin log_filter_writes_the_same_under_mawk
  local in="$CASE_DIR/mixed.in" kind i awk_path perl_path long
  local tokens=('##[' '::' ':' ' ' '\r' '\t' '\000' '\302\240' 'a' '#' '[' '\n' '::error::')
  awk_path=$(type -P awk)
  perl_path=$(type -P perl || true)
  for ((i = 0; i < 4000; i++)); do
    # shellcheck disable=SC2059  # the tokens are formats: they name bytes
    printf "${tokens[(i * i + i * 7 + i / 13) % ${#tokens[@]}]}"
  done > "$in"
  printf -v long '%09000d' 0
  printf '\n%s##[error]%s\n::last line' "$long" "$long" >> "$in"
  for kind in mawk other; do
    mkdir -p "$CASE_DIR/as_$kind"
    printf '%s\n' '#!/usr/bin/env bash' "if [[ \"\${1:-}\" == -W ]]; then echo '$kind 1.3.4'; exit 0; fi" \
      "exec '$awk_path' \"\$@\"" > "$CASE_DIR/as_$kind/awk"
    if [[ -n "$perl_path" ]]; then
      printf '%s\n' '#!/usr/bin/env bash' "echo ran >> '$CASE_DIR/$kind.perl'" "exec '$perl_path' \"\$@\"" > "$CASE_DIR/as_$kind/perl"
      chmod +x "$CASE_DIR/as_$kind/perl"
    fi
    chmod +x "$CASE_DIR/as_$kind/awk"
    PATH="$CASE_DIR/as_$kind:$PATH" bash "$ROOT/scripts/log_filter.sh" < "$in" > "$CASE_DIR/$kind.out"
    check "$kind: the filter exits 0" eq "$?" 0
    check "$kind: no line the runner would act on" eq "$(forged_commands "$CASE_DIR/$kind.out")" 0
  done
  check "the input has lines the runner would act on" between "$(forged_commands "$in")" 100 4000
  check "the same bytes come out" same_lines "$CASE_DIR/mawk.out" "$CASE_DIR/other.out"
  check "the long line is whole" eq "$(grep -a -c "^${long}## \[error\]${long}\$" "$CASE_DIR/mawk.out")" 1
  check "perl only in place of mawk" no_file "$CASE_DIR/other.perl"
  if [[ -n "$perl_path" ]]; then
    # Once on the sample, once on the input.
    check "perl in place of mawk" eq "$(grep -c ran "$CASE_DIR/mawk.perl")" 2
  fi
  finish_case log_filter_writes_the_same_under_mawk
}

# The filter writes each line as soon as it reads it, through a pipe as in
# the steps: a command that prints a line and then waits (a wait that times
# out, a step that is cancelled) has its line in the job log while it waits.
# The reader looks for the line for 10 seconds at most and only then lets
# the producer go on; the producer waits for that (two minutes at most, so
# it ends if the reader does not), so a line held until the input ends
# cannot arrive while the reader looks.
scenario_log_filter_writes_each_line_at_once() {
  begin log_filter_writes_each_line_at_once
  local out="$CASE_DIR/stream.out" seen="$CASE_DIR/stream.seen" arrived i n pid how path
  # Once with this machine's awk, once as under mawk where there is a perl.
  mkdir -p "$CASE_DIR/as_mawk"
  printf '%s\n' '#!/usr/bin/env bash' "if [[ \"\${1:-}\" == -W ]]; then echo 'mawk 1.3.4'; exit 0; fi" \
    "exec '$(type -P awk)' \"\$@\"" > "$CASE_DIR/as_mawk/awk"
  chmod +x "$CASE_DIR/as_mawk/awk"
  for how in awk mawk; do
    path="$PATH"
    if [[ "$how" == mawk ]]; then
      type -P perl >/dev/null || continue
      path="$CASE_DIR/as_mawk:$PATH"
    fi
    arrived=no; i=0
    rm -f "$seen"
    : > "$out"
    {
      printf 'first ##[error]x\n'
      n=0
      while [[ ! -e "$seen" && $n -lt 1200 ]]; do sleep 0.1; n=$((n + 1)); done
      printf 'second\n'
    } | PATH="$path" bash "$ROOT/scripts/log_filter.sh" | cat > "$out" &
    pid=$!
    while [[ $i -lt 100 ]]; do
      if grep -qxF 'first ## [error]x' "$out"; then arrived=yes; break; fi
      sleep 0.1
      i=$((i + 1))
    done
    : > "$seen"
    wait "$pid"
    check "$how: the first line arrives while its producer waits" eq "$arrived" yes
    check "$how: then the rest" eq "$(tr '\n' '|' < "$out")" "first ## [error]x|second|"
  done
  finish_case log_filter_writes_each_line_at_once
}

# python_for_the_sanitizer: whether scripts/print_logs.sh finds a Python 3.8 or
# later (as it looks for one) and prints the daemon's logs through the
# sanitizer. Without one (the container legs install only bash, git and jq) it
# names a log and does not print it.
python_for_the_sanitizer() {
  local candidate
  for candidate in python3 python; do
    if "$candidate" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

# The steps of action.yml that print what the posture CLI or the daemon's log
# files hold pass it through the filter: a session list with a forged name,
# and a daemon log with a forged line and a fake secret. The session gates keep
# their exit codes. The daemon's logs go through the sanitizer first, their
# copies too: the copy is the daemon's file with the secret masked, and the
# filter changes nothing in it. Without a Python 3 nothing of a log is printed
# or kept.
scenario_posture_output_reaches_the_log_through_the_filter() {
  begin posture_output_reaches_the_log_through_the_filter
  local bin="$CASE_DIR/sessions_bin" rc s
  step_body "Dump sessions log if requested" > "$CASE_DIR/sessions_gate.sh"
  mkdir -p "$bin"
  cat > "$bin/posture_forged" <<'STUB'
#!/usr/bin/env bash
if [[ " $* " == *" --help "* ]]; then exit 0; fi
printf '%s\n' "$*" >> "$SESSIONS_CALLS"
printf '%s\n' "TCP 10.1.0.4:50123 -> x.example.com##[error]forged:443 (python3)" \
  "TCP 10.1.0.4:50124 -> y.example.com" "::warning::forged-session:443 (curl)"
printf '%s\n' "##[add-mask]stderr" "  ::error::stderr" >&2
exit "${FORGED_RC:-0}"
STUB
  chmod +x "$bin/posture_forged"
  for rc in 0 1 2; do
    FORGED_RC=$rc sessions_gate posture_forged false true false
    check "sessions, exit $rc: the step exits $rc" eq "$SESSIONS_RC" "$rc"
    check "sessions, exit $rc: no line the runner would act on" eq "$(forged_commands "$CASE_DIR/sessions_gate.out")" 0
    check "sessions, exit $rc: the lines are shown, neutralized" eq "$(grep -cxF \
      -e "TCP 10.1.0.4:50123 -> x.example.com## [error]forged:443 (python3)" -e ": :warning::forged-session:443 (curl)" \
      -e "## [add-mask]stderr" -e "  : :error::stderr" "$CASE_DIR/sessions_gate.out")" 4
  done

  local logs="$CASE_DIR/posture_bin" dest="$CASE_DIR/runner_temp/edamame-daemon-logs"
  mkdir -p "$logs"
  printf '%s\r\n' "2026-12-10 INFO session to ##[error]x.example.com" "::error::forged-log-line" \
    "2026-12-10 DEBUG header Authorization: Bearer S3CRET-FAKE" \
    "2026-12-10 INFO done" > "$logs/edamame_posture_4242.2026-12-10"
  sed 's/S3CRET-FAKE/[REDACTED]/' "$logs/edamame_posture_4242.2026-12-10" > "$CASE_DIR/log.want"
  step_body "Collect EDAMAME daemon logs if requested" > "$CASE_DIR/collect_logs.sh"
  windows_find "$CASE_DIR/windows_find"
  env HOME="$CASE_DIR/home" RUNNER_TEMP="$CASE_DIR/runner_temp" RUNNER_OS=Windows GITHUB_ENV="$CASE_DIR/github_env" \
    EDAMAME_BINARY_PATH="$logs/edamame_posture.exe" GITHUB_ACTION_PATH="$ROOT" PATH="$CASE_DIR/windows_find:$PATH" \
    bash "$CASE_DIR/collect_logs.sh" > "$CASE_DIR/collect_logs.out" 2>&1
  check "logs: the step succeeds" eq "$?" 0
  check "logs: no forged line the runner would act on" eq "$(forged_shown "$CASE_DIR/collect_logs.out")" 0
  check "logs: the secret is not shown" file_lacks "$CASE_DIR/collect_logs.out" S3CRET-FAKE
  if python_for_the_sanitizer; then
    # The CR of the file's CR LF line ends, where the filter's awk keeps it.
    local eol="$CR"
    case "$OSTYPE" in msys*|cygwin*) eol="" ;; esac
    check "logs: the lines are shown, neutralized and masked" eq "$(grep -cxF -e "2026-12-10 INFO session to ## [error]x.example.com$eol" \
      -e ": :error::forged-log-line$eol" -e "2026-12-10 DEBUG header Authorization: Bearer [REDACTED]$eol" \
      -e "2026-12-10 INFO done$eol" "$CASE_DIR/collect_logs.out")" 4
    check "logs: the copy is the daemon's file, masked and not filtered" same_lines "$dest/edamame_posture_4242.2026-12-10" "$CASE_DIR/log.want"
  else
    check "logs, no Python 3: the step says the copies are not kept" file_has_text "$CASE_DIR/collect_logs.out" \
      "::warning::the daemon logs could not be sanitized; they are not kept for upload"
    check "logs, no Python 3: nothing of the log is shown" file_lacks "$CASE_DIR/collect_logs.out" "2026-12-10 INFO"
    check "logs, no Python 3: no copy is kept" no_file "$dest/edamame_posture_4242.2026-12-10"
  fi

  # Every step that dumps the daemon's log files, or prints a posture
  # command's output named here, goes through the filter.
  for s in "Inspect edamame_posture service (if present)" "Wait for EDAMAME Posture connection" \
    "Start EDAMAME Posture in disconnected mode if requested" "Start attack pattern detector if requested" \
    "Wait for API access to be granted if requested" "Wait for https access to the repo be granted if requested" \
    "Dump attack pattern findings if requested" "Augment existing custom whitelists if requested" \
    "Checkout the repo through the git CLI if requested" "Create custom whitelists from network sessions if requested" \
    "Dump sessions log if requested" "Check file integrity monitoring events" "Collect EDAMAME daemon logs if requested"; do
    check "$s: uses the filter" between "$(step_block "$s" | grep -cF "bash \"\$GITHUB_ACTION_PATH/scripts/log_filter.sh\"")" 1 9
  done
  check "every step that dumps a daemon log file uses the filter" eq "$(awk '
    { line = $0; sub(/\r$/, "", line) }
    line ~ /^    - name: / { if (dumps && !filtered) n++; dumps = 0; filtered = 0 }
    line ~ /-exec (sudo )?(cat|tail)/ { dumps = 1 }
    index(line, "scripts/print_logs.sh\"") && !index(line, "--sanitize") { dumps = 1 }
    index(line, "scripts/log_filter.sh") { filtered = 1 }
    END { if (dumps && !filtered) n++; print n + 0 }' "$ROOT/action.yml")" 0
  check "no step dumps a daemon log file around the sanitizer" eq "$(grep -cE -- '-exec (sudo )?(cat|tail) ' "$ROOT/action.yml")" 0
  check "the service status, which ends with log lines, goes through the sanitizer" eq "$(
    step_block "Inspect edamame_posture service (if present)" \
      | grep -cF "bash \"\$GITHUB_ACTION_PATH/scripts/print_logs.sh\" --stdin 2>&1 | bash \"\$GITHUB_ACTION_PATH/scripts/log_filter.sh\"")" 1
  finish_case posture_output_reaches_the_log_through_the_filter
}

# The steps read the action's inputs and the results of its earlier steps from
# their env (INPUTS_*, STEPS_*, IN_*), and no script takes a ${{ }}
# expression. A name a step's script reads and its env does not set is empty
# there: a gate behind it would not run, and nothing would say so.
scenario_steps_declare_the_inputs_they_read() {
  begin steps_declare_the_inputs_they_read
  check "every input a script reads is in its step's env" eq "$(awk '
    function report(    v) {
      for (v in reads) if (!(v in sets)) printf "%s: %s; ", step, v
      split("", reads); split("", sets)
    }
    { line = $0; sub(/\r$/, "", line) }
    line ~ /^    - name: / { report(); step = line; sub(/^    - name: /, "", step); part = "" }
    line ~ /^      [a-z-]+:/ { part = line; sub(/^      /, "", part); sub(/:.*/, "", part); next }
    part == "env" && line ~ /^        [A-Z][A-Z0-9_]*:/ { v = line; sub(/^        /, "", v); sub(/:.*/, "", v); sets[v] = 1 }
    part == "run" {
      while (match(line, /\$\{?(INPUTS|STEPS|IN)_[A-Z0-9_]+/)) {
        v = substr(line, RSTART, RLENGTH); gsub(/[${]/, "", v); reads[v] = 1
        line = substr(line, RSTART + RLENGTH)
      }
    }
    END { report() }' "$ROOT/action.yml")" ""
  check "no script takes an expression" eq "$(awk '
    { line = $0; sub(/\r$/, "", line) }
    line ~ /^      [a-z-]+:/ { inrun = (line ~ /^      run:/) }
    line ~ /^    - / { inrun = 0 }
    inrun && index(line, "${{") { n++ }
    END { print n + 0 }' "$ROOT/action.yml")" 0
  finish_case steps_declare_the_inputs_they_read
}

# The install step reads the state file the installer wrote, under every bash
# a runner may start it with: a Windows path keeps its separators, and none of
# the values falls back to its default (the bash 3.2 of macOS reads nothing
# from `source <(...)`, and a binary that was already there read as a fresh
# install, which auto_remediate then remediates).
scenario_install_state_is_read_by_every_bash() {
  begin install_state_is_read_by_every_bash
  local shell path want
  step_body "Install or Update EDAMAME Posture" \
    | awk '/^echo "=== Installer State ==="$/ { on = 1 } on { print }' > "$CASE_DIR/read_state.sh"
  check "the step ends with the read" between "$(grep -c . "$CASE_DIR/read_state.sh")" 6 40
  for shell in bash /bin/bash; do
    [[ -x "$(type -P "$shell")" ]] || continue
    for path in 'C:\ProgramData\chocolatey/bin/edamame_posture.exe' /usr/local/bin/edamame_posture; do
      printf '%s\n' "binary_path=$path" "install_method=chocolatey" "installed_via_package_manager=true" \
        "binary_already_present=true" "platform=any" > "$CASE_DIR/state"
      : > "$CASE_DIR/github_output"
      env STATE_FILE="$CASE_DIR/state" GITHUB_OUTPUT="$CASE_DIR/github_output" \
        "$shell" --noprofile --norc -eo pipefail -u "$CASE_DIR/read_state.sh" > "$CASE_DIR/read_state.out" 2>&1
      check "$shell, $path: the read succeeds" eq "$?" 0
      want="binary_already_present=true|installed_via_package_manager=true|install_method=chocolatey|binary_path=${path//\\//}|"
      check "$shell, $path: every value is read" eq "$(tr '\n' '|' < "$CASE_DIR/github_output")" "$want"
    done
  done
  finish_case install_state_is_read_by_every_bash
}

# forged_shown FILE: how many lines of FILE the runner would act on (read as
# forged_commands reads them) hold "forged", the mark of the text the stubs
# below print as others would choose it. The steps' own annotations
# (::error::, ::warning title=) are not counted.
forged_shown() {
  LC_ALL=C awk '
    { n = split($0, piece, "\r")
      for (i = 1; i <= n; i++) {
        p = piece[i]
        if (!index(p, "forged")) continue
        if (index(p, "##[")) { bad++; continue }
        sub(/^[^!-~]+/, "", p)
        if (p ~ /^::/) bad++
      } }
    END { print bad + 0 }' "$1"
}

# replace_text FROM TO: standard input with every FROM replaced by TO, both
# taken as text.
replace_text() {
  LC_ALL=C awk -v from="$1" -v to="$2" '
    { line = $0; out = ""
      while ((k = index(line, from)) > 0) { out = out substr(line, 1, k - 1) to; line = substr(line, k + length(from)) }
      print out line }'
}

# The findings step and the connection wait run as the runner runs them,
# their inputs in env, against posture stubs that print "##[" and a
# leading "::" (marked "forged") on both outputs. The job log shows that text
# neutralized; the files the gate reads keep what the CLI printed (the
# findings with its error output, the status without it); the step exits
# with the gate's code. The wait reads the daemon's log files from the home
# (the package log directory is replaced by one that does not exist).
scenario_findings_and_wait_steps_filter_only_the_log() {
  begin findings_and_wait_steps_filter_only_the_log
  local bin="$CASE_DIR/posture_stubs" temp="$CASE_DIR/runner_temp" home="$CASE_DIR/home" rc
  mkdir -p "$bin" "$temp" "$home"
  step_body "Dump attack pattern findings if requested" > "$CASE_DIR/findings_step.sh"
  check "findings: no expression is left" eq "$(grep -cF "\${{" "$CASE_DIR/findings_step.sh")" 0
  cat > "$bin/posture_findings" <<'STUB'
#!/usr/bin/env bash
if [[ " $* " == *" --help "* ]]; then exit 0; fi
case "$1" in
  attack-pattern-findings)
    printf '%s\n' "HIGH credential_harvest destination x.example.com##[error]forged-finding" \
      "::warning::forged-finding-line" '{"findings": [], "timestamp": null}'
    printf '%s\n' "##[add-mask]forged-findings-stderr" >&2 ;;
  attack-pattern-status)
    if [[ " $* " == *" --fail-on-findings "* ]]; then
      printf '%s\n' "Active alertable findings: 1 ##[error]forged-gate" "::error::forged-gate-line"
      printf '%s\n' "  ::notice::forged-gate-stderr" >&2
      exit "${GATE_RC:-0}"
    fi
    printf '%s\n' '{"active_findings": 1}' "::error::forged-status-line"
    printf '%s\n' "##[warning]forged-status-stderr" >&2 ;;
esac
exit 0
STUB
  chmod +x "$bin/posture_findings"
  printf '%s\n' "HIGH credential_harvest destination x.example.com##[error]forged-finding" \
    "::warning::forged-finding-line" '{"findings": [], "timestamp": null}' \
    "##[add-mask]forged-findings-stderr" > "$CASE_DIR/findings.want"
  printf '%s\n' '{"active_findings": 1}' "::error::forged-status-line" > "$CASE_DIR/status.want"
  # Gate 0 and 2 end the step at once; gate 1 goes on to tell this job's
  # findings from older ones, finds none listed and fails (exit 1).
  for rc in 0 1 2; do
    : > "$temp/edamame_vulnerability_findings.json"
    : > "$temp/edamame_vulnerability_status.json"
    env HOME="$home" RUNNER_TEMP="$temp" GITHUB_ACTION_PATH="$ROOT" GATE_RC="$rc" \
      INPUTS_EXIT_ON_ATTACK_PATTERN_FINDINGS=true EDAMAME_POSTURE_CMD="$bin/posture_findings" \
      bash "$CASE_DIR/findings_step.sh" > "$CASE_DIR/findings_step.out" 2>&1
    check "findings, gate $rc: the step exits $rc" eq "$?" "$rc"
    check "findings, gate $rc: no forged line the runner would act on" eq "$(forged_shown "$CASE_DIR/findings_step.out")" 0
    check "findings, gate $rc: the lines are shown, neutralized" eq "$(grep -cxF \
      -e "HIGH credential_harvest destination x.example.com## [error]forged-finding" -e ": :warning::forged-finding-line" \
      -e "## [add-mask]forged-findings-stderr" -e ": :error::forged-status-line" -e "## [warning]forged-status-stderr" \
      -e "Active alertable findings: 1 ## [error]forged-gate" -e ": :error::forged-gate-line" \
      -e "  : :notice::forged-gate-stderr" "$CASE_DIR/findings_step.out")" 8
    check "findings, gate $rc: the findings file is what the CLI printed" \
      cmp -s "$temp/edamame_vulnerability_findings.json" "$CASE_DIR/findings.want"
    check "findings, gate $rc: the status file is the CLI's standard output" \
      cmp -s "$temp/edamame_vulnerability_status.json" "$CASE_DIR/status.want"
  done

  step_body "Wait for EDAMAME Posture connection" \
    | replace_text '/var/log/edamame' "$CASE_DIR/no_package_log_dir" > "$CASE_DIR/wait_step.sh"
  check "wait: no expression is left" eq "$(grep -cF "\${{" "$CASE_DIR/wait_step.sh")" 0
  check "wait: the package log directory is replaced" eq "$(grep -cF '/var/log/edamame' "$CASE_DIR/wait_step.sh")" 0
  cat > "$bin/posture_wait" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == "wait-for-connection" ]]; then
  printf '%s\n' "Connecting to ##[error]forged-wait.example.com" "::error::forged-wait-line"
  exit 3
fi
exit 0
STUB
  chmod +x "$bin/posture_wait"
  printf '%s\n' "2026-12-10 INFO session to ##[error]forged-daemon.example.com" "::add-mask::forged-daemon-line" \
    "2026-12-10 DEBUG header Authorization: Bearer S3CRET-FAKE" > "$home/edamame_posture.2026-12-10"
  windows_find "$CASE_DIR/windows_find"
  env HOME="$home" RUNNER_TEMP="$temp" RUNNER_OS=Linux GITHUB_ACTION_PATH="$ROOT" EDAMAME_PIN_INPUT=123456 \
    INPUTS_EDAMAME_USER=user INPUTS_EDAMAME_DOMAIN=example.com EDAMAME_POSTURE_CMD="$bin/posture_wait" \
    PATH="$CASE_DIR/windows_find:$PATH" \
    bash "$CASE_DIR/wait_step.sh" > "$CASE_DIR/wait_step.out" 2>&1
  check "wait: the step fails" eq "$?" 1
  check "wait: no forged line the runner would act on" eq "$(forged_shown "$CASE_DIR/wait_step.out")" 0
  check "wait: the CLI's lines are shown, neutralized" eq "$(grep -cxF \
    -e "Connecting to ## [error]forged-wait.example.com" -e ": :error::forged-wait-line" "$CASE_DIR/wait_step.out")" 2
  check "wait: the secret is not shown" file_lacks "$CASE_DIR/wait_step.out" S3CRET-FAKE
  if python_for_the_sanitizer; then
    check "wait: the daemon's log is shown, neutralized and masked" eq "$(grep -cxF \
      -e "2026-12-10 INFO session to ## [error]forged-daemon.example.com" -e ": :add-mask::forged-daemon-line" \
      -e "2026-12-10 DEBUG header Authorization: Bearer [REDACTED]" "$CASE_DIR/wait_step.out")" 3
  else
    check "wait, no Python 3: the daemon's log is named, not shown" eq "$(grep -cE \
      '^\([0-9]+ bytes; no Python 3 interpreter to sanitize it: not printed\)$|2026-12-10 INFO' "$CASE_DIR/wait_step.out")" 1
  fi
  check "wait: the CLI's log file keeps what it printed" eq "$(grep -c forged "$temp/edamame_wait_for_connection.log")" 2
  finish_case findings_and_wait_steps_filter_only_the_log
}

# A case that fails shows what its steps printed, with nothing in it the
# runner would act on: a leg that only a runner has is read from its log.
scenario_a_failed_case_shows_what_its_steps_printed() {
  begin a_failed_case_shows_what_its_steps_printed
  local shown f
  for f in findings_step wait_step access; do
    printf '%s\n' "$f: find: Parameter format not correct" "$f ##[error]forged" "::error::forged $f" > "$CASE_DIR/$f.out"
  done
  shown="$CASE_DIR/shown"
  (CASE_OK=false; CASE_WHY=("a check"); finish_case a_case) > "$shown"
  for f in findings_step wait_step access; do
    check "$f.out is shown" eq "$(grep -cxF -e "      --- $f output" -e "      | $f: find: Parameter format not correct" \
      -e "      | $f ## [error]forged" -e "      | : :error::forged $f" "$shown")" 4
  done
  check "nothing the runner would act on" eq "$(forged_shown "$shown")" 0
  finish_case a_failed_case_shows_what_its_steps_printed
}

# access_stubs: GitHub as a runner sees it whose address is on and off the
# organization's allow list, on a clock that only `sleep` moves. gh, curl and
# git answer from these files of ACCESS:
#   refused      "FROM TO" lines: the seconds in which every request is refused
#   git_refused  the same, for git only
#   public       there when anyone can read the repository
#   answer       what a refusal says (default: the allow list)
#   cost         the seconds a request of gh or curl takes (default: none)
# Each request goes to ACCESS/calls with its time.
access_stubs() {
  ACCESS="$CASE_DIR/access"
  rm -rf "$ACCESS"
  mkdir -p "$ACCESS/bin"
  echo 0 > "$ACCESS/clock"
  : > "$ACCESS/refused"
  : > "$ACCESS/git_refused"
  : > "$ACCESS/calls"
  echo "The organization has an IP allow list enabled, and this address ##[error]forged is not permitted" > "$ACCESS/answer"
  cat > "$ACCESS/bin/lib" <<'STUB'
now=$(< "$ACCESS/clock")
if [[ "${0##*/}" =~ ^(gh|curl)$ && -s "$ACCESS/cost" ]]; then
  now=$((now + $(< "$ACCESS/cost")))
  echo "$now" > "$ACCESS/clock"
fi
note() { printf '%s %s\n' "$now" "$*" >> "$ACCESS/calls"; }
refused() { # refused FILE
  local from to
  while read -r from to; do
    if ((now >= from && now < to)); then return 0; fi
  done < "$ACCESS/$1"
  return 1
}
STUB
  cat > "$ACCESS/bin/sleep" <<'STUB'
#!/usr/bin/env bash
. "$ACCESS/bin/lib"
echo "$((now + $1))" > "$ACCESS/clock"
STUB
  cat > "$ACCESS/bin/date" <<'STUB'
#!/usr/bin/env bash
. "$ACCESS/bin/lib"
echo "$((1790000000 + now))"
STUB
  cat > "$ACCESS/bin/gh" <<'STUB'
#!/usr/bin/env bash
. "$ACCESS/bin/lib"
note gh "$*"
if refused refused; then echo "gh: $(< "$ACCESS/answer") (HTTP 403)" >&2; exit 1; fi
if [[ -e "$ACCESS/public" ]]; then echo false; else echo true; fi
STUB
  cat > "$ACCESS/bin/curl" <<'STUB'
#!/usr/bin/env bash
. "$ACCESS/bin/lib"
token=no out=/dev/null args="$*"
while (($# > 0)); do
  case "$1" in
    --config) if [[ "$2" == - ]] && grep -qxF 'user = "x-access-token:t0ken-fake"'; then token=yes; fi; shift ;;
    -o) out="$2"; shift ;;
  esac
  shift
done
note curl "token=$token" "$args"
: > "$out"
if [[ "$token" == no && ! -e "$ACCESS/public" ]]; then printf 401; exit 0; fi
if refused refused; then cp "$ACCESS/answer" "$out"; printf 403; exit 0; fi
printf 200
STUB
  cat > "$ACCESS/bin/git" <<'STUB'
#!/usr/bin/env bash
. "$ACCESS/bin/lib"
note git "$*"
if refused refused || refused git_refused; then
  printf '%s\n' "remote: $(< "$ACCESS/answer")" \
    "fatal: unable to access 'https://someone:s3cret-fake@github.com/acme/private.git/': The requested URL returned error: 403" >&2
  exit 128
fi
printf '%s\tHEAD\n' 0123456789012345678901234567890123456789
STUB
  chmod +x "$ACCESS"/bin/*
}

# access_wait STEP [VAR=value...]: run the action's step (API or https) as the
# runner does, its access.out and exit status (ACCESS_RC) kept.
access_wait() {
  local step
  case "$1" in
    api) step="Wait for API access to be granted if requested" ;;
    https) step="Wait for https access to the repo be granted if requested" ;;
  esac
  shift
  step_body "$step" > "$CASE_DIR/access.sh"
  env "${CASE_ENV[@]}" ACCESS="$ACCESS" PATH="$ACCESS/bin:$PATH" GITHUB_ACTION_PATH="$ROOT" ACTION_TOKEN=t0ken-fake \
    GH_TOKEN=t0ken-fake INPUTS_WAIT_FOR_API=true INPUTS_WAIT_FOR_HTTPS=true WAIT_REPOSITORY=acme/private "$@" \
    bash "$CASE_DIR/access.sh" > "$CASE_DIR/access.out" 2>&1
  ACCESS_RC=$?
  ACCESS_END=$(< "$ACCESS/clock")
}
access_requests() { grep -c "^[0-9]* $1 " "$ACCESS/calls"; }

# wait_for_https: a private repository is read as a clone reads it (git
# ls-remote with the token), and the wait ends once that has held for 30
# seconds; the token is on no command line and in no output.
scenario_https_wait_ends_when_a_private_clone_holds() {
  begin https_wait_ends_when_a_private_clone_holds
  access_stubs
  access_wait https
  check "listed from the start: granted" eq "$ACCESS_RC" 0
  check "listed from the start: it held 30 seconds" eq "$ACCESS_END" 30
  check "every attempt reads the repository with git" eq "$(access_requests git)" 4
  check "git asks for the repository's HEAD" eq "$(grep -c ' git .* ls-remote https://github.com/acme/private.git HEAD$' "$ACCESS/calls")" 4
  check "one request without the token: can anyone read it" eq "$(grep -c ' curl token=no ' "$ACCESS/calls")" 1
  check "the token is on no command line" file_lacks "$ACCESS/calls" t0ken-fake
  check "nor in the output" file_lacks "$CASE_DIR/access.out" t0ken-fake

  access_stubs
  echo "0 125" > "$ACCESS/refused"
  access_wait https
  check "listed after two minutes: granted" eq "$ACCESS_RC" 0
  check "listed after two minutes: the attempt at 180 s, then 30 seconds" eq "$ACCESS_END" 210
  check "says how long it took" file_has_text "$CASE_DIR/access.out" "Time taken to grant access: 3 minutes and 30 seconds."

  # The runner's entry leaves the list for a few seconds after it was granted.
  access_stubs
  echo "18 22" > "$ACCESS/refused"
  access_wait https
  check "refused again: granted in the end" eq "$ACCESS_RC" 0
  check "refused again at 20 s: 30 seconds from the next answer" eq "$ACCESS_END" 60
  check "says it was refused again" file_has_text "$CASE_DIR/access.out" "access was granted and is refused again"

  # The refs are served, the read that a clone does next is refused.
  access_stubs
  echo "0 125" > "$ACCESS/git_refused"
  access_wait https
  check "a refused git: granted in the end" eq "$ACCESS_RC" 0
  check "a refused git is not access" eq "$ACCESS_END" 210
  check "git's answer is shown" file_has_text "$CASE_DIR/access.out" "git ls-remote: remote: The organization has an IP allow list enabled"
  check "without the credential of a URL" file_lacks "$CASE_DIR/access.out" s3cret-fake
  check "nor a line the runner would act on" eq "$(forged_shown "$CASE_DIR/access.out")" 0
  finish_case https_wait_ends_when_a_private_clone_holds
}

# A repository anyone can read proves nothing of the allow list: no 30 seconds
# for it. Without git (a container that has none) the refs decide.
scenario_https_wait_of_a_public_repository_or_without_git() {
  begin https_wait_of_a_public_repository_or_without_git
  access_stubs
  touch "$ACCESS/public"
  access_wait https
  check "public: granted" eq "$ACCESS_RC" 0
  check "public: at the first answer" eq "$ACCESS_END/$(access_requests git)" 0/1
  check "public: says that it proves nothing for a private one" file_has_text "$CASE_DIR/access.out" "Anyone can read acme/private"

  # As where git is not installed: `command -v git` finds none.
  access_stubs
  ACCESS_RC=$(
    # shellcheck disable=SC2329  # the step's script calls it
    command() { if [[ "$*" == "-v git" ]]; then return 1; fi; builtin command "$@"; }
    export -f command
    access_wait https
    echo "$ACCESS_RC"
  )
  ACCESS_END=$(< "$ACCESS/clock")
  check "no git: granted" eq "$ACCESS_RC" 0
  check "no git: held 30 seconds" eq "$ACCESS_END/$(access_requests git)" 30/0
  finish_case https_wait_of_a_public_repository_or_without_git
}

# The wait ends within its 19 minutes, and says what to do.
scenario_access_wait_ends_in_time_and_says_why() {
  begin access_wait_ends_in_time_and_says_why
  local mode
  for mode in https api; do
    access_stubs
    echo "0 99999" > "$ACCESS/refused"
    access_wait "$mode"
    check "$mode: never listed: the step fails" eq "$ACCESS_RC" 1
    check "$mode: after 19 minutes, 20 attempts" file_has_text "$CASE_DIR/access.out" "was not granted in 19 minutes and 0 seconds, 20 attempts."
    check "$mode: the clock says so too" eq "$ACCESS_END" 1140
    check "$mode: the error names the repository and the allow list" file_has "$CASE_DIR/access.out" \
      "^::error::GitHub refuses this runner's address for acme/private: the organization's IP allow list does not hold it"
    check "$mode: GitHub's answer is shown, neutralized" file_has_text "$CASE_DIR/access.out" "## [error]forged"
    check "$mode: no line the runner would act on" eq "$(forged_shown "$CASE_DIR/access.out")" 0

    # Requests take time too: the last attempt is still made at 19 minutes.
    access_stubs
    echo 3 > "$ACCESS/cost"
    echo "0 1139" > "$ACCESS/refused"
    access_wait "$mode"
    check "$mode: slow requests, listed at the end: granted" eq "$ACCESS_RC" 0
    check "$mode: slow requests: soon after 19 minutes" between "$ACCESS_END" 1140 1150

    # Refused on and off, never for 30 seconds without a refusal.
    access_stubs
    awk 'BEGIN { for (t = 15; t < 1200; t += 20) print t, t + 10 }' > "$ACCESS/refused"
    access_wait "$mode" INPUTS_WAIT_FOR_API=true INPUTS_WAIT_FOR_HTTPS="$([[ "$mode" == https ]] && echo true)"
    check "$mode: on and off: never past 19 minutes" between "$ACCESS_END" 1120 1140

    # Listed at the last moment: not a failure, but said.
    access_stubs
    echo "0 1130" > "$ACCESS/refused"
    access_wait "$mode" INPUTS_WAIT_FOR_HTTPS="$([[ "$mode" == https ]] && echo true)"
    check "$mode: listed at the end: granted" eq "$ACCESS_RC" 0
    check "$mode: listed at the end: within the time" eq "$ACCESS_END" 1140
    check "$mode: listed at the end: a warning" file_has "$CASE_DIR/access.out" "^::warning::.* access to acme/private works, but the time to wait is up"
  done

  access_stubs
  echo "0 99999" > "$ACCESS/git_refused"
  echo "Repository not found." > "$ACCESS/answer"
  access_wait https
  check "a token that cannot read it: the step fails" eq "$ACCESS_RC" 1
  check "a token that cannot read it: the error says so" file_has "$CASE_DIR/access.out" "^::error::The token cannot read acme/private"

  access_stubs
  access_wait https WAIT_REPOSITORY="--upload-pack=x/y z"
  check "not a repository name: fails at once" eq "$ACCESS_RC/$ACCESS_END/$(grep -c . "$ACCESS/calls")" 1/0/0
  finish_case access_wait_ends_in_time_and_says_why
}

# wait_for_api: the same on the REST API; with wait_for_https too, that wait
# (the next step) checks that the access holds, not both.
scenario_api_wait_holds_unless_the_https_wait_follows() {
  begin api_wait_holds_unless_the_https_wait_follows
  access_stubs
  echo "18 22" > "$ACCESS/refused"
  access_wait api INPUTS_WAIT_FOR_HTTPS=false
  check "api alone: granted" eq "$ACCESS_RC" 0
  check "api alone: 30 seconds from the last refusal" eq "$ACCESS_END" 60
  check "api alone: asks for the repository" file_has_text "$ACCESS/calls" "gh api repos/acme/private "

  access_stubs
  access_wait api
  check "https follows: granted" eq "$ACCESS_RC" 0
  check "https follows: at the first answer" eq "$ACCESS_END/$(access_requests gh)" 0/1

  access_stubs
  touch "$ACCESS/public"
  access_wait api INPUTS_WAIT_FOR_HTTPS=false WAIT_REPOSITORY=
  check "public: at the first answer" eq "$ACCESS_RC/$ACCESS_END" 0/0
  check "no wait_repository: asks for this run" file_has_text "$ACCESS/calls" "gh api repos/$REPO/actions/runs/$RUN_ID "

  access_stubs
  access_wait api INPUTS_WAIT_FOR_API=false
  check "not requested: nothing is asked" eq "$ACCESS_RC/$(grep -c . "$ACCESS/calls")" 0/0
  finish_case api_wait_holds_unless_the_https_wait_follows
}

# loud_stub: write the posture stub loud_step runs. It records each call in
# loud_calls.log.
loud_stub() {
  cat > "$CASE_DIR/bin/posture_loud" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_DIR/loud_calls.log"
if [[ "$1" == "$LOUD_COMMAND" ]]; then
  printf '%s\n' "##[warning]forged on the error output" >&2
  printf '%s\n' "2026-12-22T10:00:00Z INFO session to ##[error]forged.example.com" "::error::forged by a name"
  exit "$LOUD_RC"
fi
case "$1" in
  get-whitelist-name) echo "${LOUD_ACTIVE:-}" ;;
  request-signature) echo "Signature: 0123abcd" ;;
  status) exit 1 ;;
esac
exit 0
STUB
  chmod +x "$CASE_DIR/bin/posture_loud"
}

# loud_step STEP COMMAND RC WANT SHOWN [VAR=value...]: run the action's step
# STEP as the runner runs it, against a posture stub whose COMMAND prints what
# the CLI prints when the daemon answers it with an error (a line of its own
# on its error output, then the daemon's last log lines on its standard
# output) and exits RC. The step must exit WANT, leave no line the runner
# would act on, and show SHOWN of the three lines, neutralized.
loud_step() {
  local step="$1" command="$2" rc="$3" want="$4" shown="$5" what out="$CASE_DIR/loud_step.out"
  shift 5
  what="$step, $command exits $rc"
  : > "$STUB_DIR/loud_calls.log"
  step_body "$step" | replace_text '/tmp/' "$CASE_DIR/" > "$CASE_DIR/loud_step.sh"
  check "$what: the step has a body" between "$(grep -c . "$CASE_DIR/loud_step.sh")" 2 400
  env HOME="$CASE_DIR/home" RUNNER_TEMP="$CASE_DIR/runner_temp" RUNNER_OS=macOS GITHUB_ACTION_PATH="$ROOT" \
    GITHUB_OUTPUT="$CASE_DIR/github_output" STUB_DIR="$STUB_DIR" PATH="$CASE_DIR/bin:$PATH" \
    EDAMAME_POSTURE_CMD="$CASE_DIR/bin/posture_loud" LOUD_COMMAND="$command" LOUD_RC="$rc" ${1+"$@"} \
    bash --noprofile --norc -eo pipefail "$CASE_DIR/loud_step.sh" > "$out" 2>&1
  check "$what: the step exits $want" eq "$?" "$want"
  check "$what: no forged line the runner would act on" eq "$(forged_shown "$out")" 0
  check "$what: the lines are shown, neutralized" eq "$(loud_lines "$out")" "$shown"
}
loud_lines() {
  grep -cxF -e "2026-12-22T10:00:00Z INFO session to ## [error]forged.example.com" -e ": :error::forged by a name" \
    -e "## [warning]forged on the error output" "$1"
}

# Every step that runs a posture command shows what it prints through the
# filter, its error output too, and exits as it did: with the CLI's code
# where the command is the gate, or with the step's own.
scenario_every_posture_command_reaches_the_log_through_the_filter() {
  begin every_posture_command_reaches_the_log_through_the_filter
  local rc policy custom="$CASE_DIR/custom.json" created="$CASE_DIR/created.json" tool
  whitelist_json api.github.com > "$custom"
  record_sleeps
  loud_stub
  # The step that stops the daemon may kill processes by name: never here.
  for tool in sudo pkill taskkill systemctl; do
    printf '%s\n' '#!/usr/bin/env bash' "echo \"$tool \$*\" >> \"\$STUB_DIR/killed.log\"" > "$CASE_DIR/bin/$tool"
  done
  chmod +x "$CASE_DIR/bin"/*

  for rc in 0 1 2; do
    loud_step "Show initial posture" score "$rc" "$rc" 3
    loud_step "Check local policy compliance" check-policy "$rc" "$rc" 3 INPUTS_EDAMAME_MINIMUM_SCORE=2.0
    loud_step "Check domain policy compliance" check-policy-for-domain "$rc" "$rc" 3 \
      INPUTS_EDAMAME_DOMAIN=example.com INPUTS_EDAMAME_POLICY=policy
  done
  for rc in 0 2; do
    loud_step "Get device info and verify eBPF support" get-device-info "$rc" 0 3 INPUTS_VERIFY_EBPF=false
    policy="Auto remediate/harden posture issues if requested and if we are not running in a self-hosted runner (the binary is already present)"
    loud_step "$policy" remediate "$rc" "$rc" 3 INPUTS_AUTO_REMEDIATE=true STEPS_INSTALL_POSTURE_OUTPUTS_BINARY_ALREADY_PRESENT=false
    loud_step "$policy" remediate "$rc" "$rc" 3 INPUTS_AUTO_REMEDIATE=true STEPS_INSTALL_POSTURE_OUTPUTS_BINARY_ALREADY_PRESENT=false \
      INPUTS_SKIP_REMEDIATIONS="automatic login"
    loud_step "Report email" request-report "$rc" "$rc" 3 INPUTS_REPORT_EMAIL=user@example.com
    loud_step "Start EDAMAME Posture in disconnected mode if requested" background-start-disconnected "$rc" "$rc" 3 \
      INPUTS_DISCONNECTED_MODE=true
    loud_step "Start attack pattern detector if requested" vulnerability-start "$rc" "$rc" 3 \
      INPUTS_ATTACK_PATTERN_DETECTION_INTERVAL=60 INPUTS_ADJUDICATION_MODE=llm
    loud_step "Start attack pattern detector if requested" vulnerability-adjudication-mode "$rc" "$rc" 3 \
      INPUTS_ATTACK_PATTERN_DETECTION_INTERVAL=60 INPUTS_ADJUDICATION_MODE=deterministic
    loud_step "Apply this job's whitelist" set-whitelist "$rc" $((rc > 0)) 3 REQUESTED_WHITELIST=github_ubuntu \
      AUTO_WHITELIST=false SET_CUSTOM_WHITELISTS=false CUSTOM_WHITELISTS_PATH="" CREATE_CUSTOM_WHITELISTS=false \
      CANCEL_ON_VIOLATION=false CHECK_WHITELIST=false
    loud_step "Apply custom whitelists if provided" set-custom-whitelists-from-file "$rc" "$rc" 3 \
      LOUD_ACTIVE=custom_whitelist CUSTOM_WHITELISTS_PATH="$custom" REQUESTED_WHITELIST=""
    loud_step "Create custom whitelists from network sessions if requested" create-custom-whitelists "$rc" "$rc" 3 \
      INPUTS_CREATE_CUSTOM_WHITELISTS=true INPUTS_CUSTOM_WHITELISTS_PATH=""
    # The command's code is logged; the step goes on to check that the daemon stopped.
    loud_step "Stop EDAMAME Posture process if requested" stop "$rc" 0 3 INPUTS_STOP=true
  done
  # The command's standard output is read by the step, or is the file the job
  # asked for: the job log has its error output only. (No signature in it: the
  # step exits with the 1 of the search for one.)
  loud_step "Report email" request-signature 2 1 1 INPUTS_REPORT_EMAIL=user@example.com
  loud_step "Augment existing custom whitelists if requested" augment-custom-whitelists 2 2 1 \
    CUSTOM_WHITELISTS_PATH="$CASE_DIR/absent.json"
  loud_step "Create custom whitelists from network sessions if requested" create-custom-whitelists 2 2 1 \
    INPUTS_CREATE_CUSTOM_WHITELISTS=true INPUTS_CUSTOM_WHITELISTS_PATH="$created"
  check "create: the file has what the CLI printed" file_has_text "$created" "session to ##[error]forged.example.com"
  loud_step "Start EDAMAME Posture in disconnected mode if requested" start-file-monitor 0 0 2 \
    INPUTS_DISCONNECTED_MODE=true INPUTS_FILE_MONITORING=true
  loud_step "Start EDAMAME Posture in disconnected mode if requested" start-file-monitor 2 1 3 \
    INPUTS_DISCONNECTED_MODE=true INPUTS_FILE_MONITORING=true
  check "no process is killed" no_file "$STUB_DIR/killed.log"

  # The auto-whitelist's setup loads its whitelist with the CLI too.
  for rc in 0 2; do
    run_step setup EDAMAME_POSTURE_CMD="$CASE_DIR/bin/posture_loud" LOUD_COMMAND=set-custom-whitelists-from-file \
      LOUD_RC="$rc" LOUD_ACTIVE=custom_whitelist
    check "auto-whitelist setup, exit $rc: it exits $((rc > 0))" eq "$?" $((rc > 0))
    check "auto-whitelist setup, exit $rc: no forged line the runner would act on" eq "$(forged_shown "$CASE_DIR/setup.out")" 0
    check "auto-whitelist setup, exit $rc: the lines are shown, neutralized" eq "$(loud_lines "$CASE_DIR/setup.out")" 3
  done

  # And no command is added without it: a line of action.yml that runs the
  # CLI filters what it prints, sends both outputs elsewhere, or keeps its
  # standard output (a file, a variable) with its error output sent elsewhere
  # or kept with it.
  check "every posture command of action.yml is filtered or not shown" eq "$(awk '
    { line = $0; sub(/\r$/, "", line); sub(/^[[:space:]]+/, "", line) }
    line ~ /^#/ || line ~ /^echo / || !(index(line, "$EDAMAME_POSTURE_CMD") || line ~ /\$CREATE_CMD .*[>|]/) { next }
    line ~ /^EDAMAME_POSTURE_CMD/ || line ~ /CREATE_CMD="\$EDAMAME_POSTURE_CMD/ { next }
    { calls++ }
    index(line, "scripts/log_filter.sh") { next }
    line ~ />[ ]?\/dev\/null 2>&1/ { next }
    line ~ />[ ]?"\$[A-Za-z_]+" 2>(&1|\/dev\/null)/ { next }
    line ~ /=\$\(\$EDAMAME_POSTURE_CMD .*2>(&1|\/dev\/null|")/ || line ~ /="\$\(\$EDAMAME_POSTURE_CMD .*2>\/dev\/null/ { next }
    index(line, "if ! $EDAMAME_POSTURE_CMD get-whitelists 2>/dev/null | sed -n ") == 1 { next }
    { printf "%d: %s; ", NR, line }
    END { if (calls < 30) printf "only %d calls read", calls }' "$ROOT/action.yml")" ""
  finish_case every_posture_command_reaches_the_log_through_the_filter
}

# The step "Check file integrity monitoring events" ends with the CLI's exit
# code: with exit_on_file_tampering the CLI is asked for a verdict
# (--fail-on-suspicious), and its 1 (suspicious events) and 2 (no answer) fail
# the job. Both outputs reach the job log through the filter.
scenario_file_events_step_fails_as_the_cli_does() {
  begin file_events_step_fails_as_the_cli_does
  local rc step="Check file integrity monitoring events"
  loud_stub
  for rc in 0 1 2; do
    loud_step "$step" get-file-events "$rc" "$rc" 3 INPUTS_EXIT_ON_FILE_TAMPERING=true
    check "exit_on_file_tampering, exit $rc: the CLI is asked for a verdict" \
      eq "$(tr -d '\r' < "$STUB_DIR/loud_calls.log")" "get-file-events --fail-on-suspicious"
    loud_step "$step" get-file-events "$rc" "$rc" 3 INPUTS_EXIT_ON_FILE_TAMPERING=false
    check "no exit_on_file_tampering, exit $rc: the CLI is asked for the list" \
      eq "$(tr -d '\r' < "$STUB_DIR/loud_calls.log")" "get-file-events"
  done
  finish_case file_events_step_fails_as_the_cli_does
}

# The step "Dump sessions log if requested" passes --since with the job's
# setup time to get-sessions only when it passes a --fail-on-* flag, the
# setup time is known, and the installed edamame_posture lists --since in
# get-sessions --help (2.3.5 and later). Without a gate flag --since is a
# usage error (exit 2), which would fail every job that dumps the sessions
# without a gate, auto-whitelist jobs included.
scenario_sessions_gate_takes_the_job_scope() {
  begin sessions_gate_takes_the_job_scope
  local setup="2026-09-29T10:00:00Z" bin="$CASE_DIR/sessions_bin"
  step_body "Dump sessions log if requested" > "$CASE_DIR/sessions_gate.sh"
  check "the step has a body" between "$(grep -c . "$CASE_DIR/sessions_gate.sh")" 20 300
  mkdir -p "$bin"
  cat > "$bin/posture_since" <<'STUB'
#!/usr/bin/env bash
if [[ " $* " == *" --help "* ]]; then
  printf '%s\n' "Usage: edamame_posture get-sessions [OPTIONS]" \
    "      --since <RFC3339>  With a --fail-on-* flag: only sessions active at or after this time"
  exit 0
fi
printf '%s\n' "$*" >> "$SESSIONS_CALLS"
STUB
  cat > "$bin/posture_no_since" <<'STUB'
#!/usr/bin/env bash
if [[ " $* " == *" --help "* ]]; then
  printf '%s\n' "Usage: edamame_posture get-sessions [OPTIONS]" "      --fail-on-blacklist"
  exit 0
fi
printf '%s\n' "$*" >> "$SESSIONS_CALLS"
STUB
  chmod +x "$bin/posture_since" "$bin/posture_no_since"

  sessions_gate posture_since false true false "$setup"
  check "a gate flag, a binary with --since: the step succeeds" eq "$SESSIONS_RC" 0
  check "a gate flag, a binary with --since: --since is passed" \
    eq "$(sessions_calls)" "get-sessions --fail-on-blacklist --since $setup"

  sessions_gate posture_since true false true "$setup"
  check "two gate flags: --since is passed once, after them" \
    eq "$(sessions_calls)" "get-sessions --fail-on-whitelist --fail-on-anomalous --since $setup"

  sessions_gate posture_since false false false "$setup"
  check "no gate flag: the step succeeds" eq "$SESSIONS_RC" 0
  check "no gate flag: --since is not passed" eq "$(sessions_calls)" "get-sessions"

  sessions_gate posture_since false true false
  check "no setup time: --since is not passed" eq "$(sessions_calls)" "get-sessions --fail-on-blacklist"

  sessions_gate posture_no_since false true true "$setup"
  check "a binary without --since: the step succeeds" eq "$SESSIONS_RC" 0
  check "a binary without --since: --since is not passed" \
    eq "$(sessions_calls)" "get-sessions --fail-on-blacklist --fail-on-anomalous"
  finish_case sessions_gate_takes_the_job_scope
}

# With exit_on_whitelist_exceptions, the step "Dump sessions log if
# requested" checks the job's traffic against the whitelist this job set, and
# only against that one. What the job asked for is in the request file its
# setup wrote: the whitelist it named or loaded must still be the daemon's,
# or the step fails; a whitelist that was there before the job does not judge
# it, one set since does; without a request file the CLI decides. The
# auto-whitelist has its own verdict. The CLI's exit code is the step's.
#
# whitelist_gate ACTIVE [KIND NAME ACTIVE_AT_SETUP]: run the step with ACTIVE
# as the daemon's whitelist and this request (no KIND: no request file).
whitelist_gate() {
  local request="$CASE_DIR/runner_temp/edamame-whitelist-request.json"
  rm -f "$request"
  if [[ $# -gt 1 ]]; then
    jq -n --arg kind "$2" --arg name "$3" --arg at "$4" '{kind: $kind, name: $name, active_at_setup: $at}' > "$request"
  fi
  echo "$1" > "$CASE_DIR/daemon_whitelist"
  sessions_gate posture_gate true false false
}
scenario_sessions_gate_checks_the_whitelist_of_the_job() {
  begin sessions_gate_checks_the_whitelist_of_the_job
  local bin="$CASE_DIR/sessions_bin" kind rc
  step_body "Dump sessions log if requested" > "$CASE_DIR/sessions_gate.sh"
  check "the step has a body" between "$(grep -c . "$CASE_DIR/sessions_gate.sh")" 20 300
  mkdir -p "$bin"
  cat > "$bin/posture_gate" <<'STUB'
#!/usr/bin/env bash
here="$(cd "$(dirname "$0")/.." && pwd)"
if [[ "$1" == "get-whitelist-name" ]]; then cat "$here/daemon_whitelist"; exit 0; fi
printf '%s\n' "$*" >> "$SESSIONS_CALLS"
if [[ -f "$here/gate_rc" && " $* " == *" --fail-on-whitelist "* ]]; then exit "$(cat "$here/gate_rc")"; fi
exit 0
STUB
  chmod +x "$bin/posture_gate"

  for kind in named custom; do
    whitelist_gate wanted "$kind" wanted ""
    check "$kind, still the daemon's: the step succeeds" eq "$SESSIONS_RC" 0
    check "$kind, still the daemon's: it is checked" eq "$(sessions_calls)" "get-sessions --fail-on-whitelist"
    whitelist_gate other "$kind" wanted ""
    check "$kind, another one now: the step fails" eq "$SESSIONS_RC" 1
    check "$kind, another one now: it names both" file_has_text "$CASE_DIR/sessions_gate.out" \
      "::error::The daemon now enforces 'other', not this job's 'wanted'"
    check "$kind, another one now: the session gate is not run" eq "$(sessions_calls)" ""
    whitelist_gate "" "$kind" wanted ""
    check "$kind, none now: the step fails" eq "$SESSIONS_RC" 1
    check "$kind, none now: it says so" file_has_text "$CASE_DIR/sessions_gate.out" \
      "::error::The daemon now enforces 'no whitelist', not this job's 'wanted'"
  done

  whitelist_gate earlier none "" earlier
  check "none asked for, one left by an earlier job: the step succeeds" eq "$SESSIONS_RC" 0
  check "none asked for, one left by an earlier job: it does not judge this job" eq "$(sessions_calls)" "get-sessions"
  check "none asked for, one left by an earlier job: the log says so" file_has_text "$CASE_DIR/sessions_gate.out" \
    "the daemon's 'earlier' was already there when the job set up"
  whitelist_gate since none "" earlier
  check "none asked for, one set since: it is checked" eq "$(sessions_calls)" "get-sessions --fail-on-whitelist"
  whitelist_gate since none "" ""
  check "none asked for, the first one set since: it is checked" eq "$(sessions_calls)" "get-sessions --fail-on-whitelist"
  whitelist_gate "" none "" ""
  check "none asked for, none active: nothing to check" eq "$SESSIONS_RC/$(sessions_calls)" "0/get-sessions"
  whitelist_gate wanted
  check "no request file: the CLI decides" eq "$(sessions_calls)" "get-sessions --fail-on-whitelist"

  whitelist_gate "x##[error]forged" none "" "x## [error]forged"
  check "a name with a command in it: no line the runner would act on" eq "$(forged_shown "$CASE_DIR/sessions_gate.out")" 0
  check "a name with a command in it: shown neutralized" file_has_text "$CASE_DIR/sessions_gate.out" "the daemon's 'x## [error]forged'"

  for rc in 1 2; do
    echo "$rc" > "$CASE_DIR/gate_rc"
    whitelist_gate wanted named wanted ""
    check "the CLI's gate exits $rc: so does the step" eq "$SESSIONS_RC" "$rc"
  done
  whitelist_gate earlier none "" earlier
  check "none asked for, one left by an earlier job, exceptions in the list: the step succeeds" eq "$SESSIONS_RC" 0
  AUTO_WHITELIST_ENABLED=true whitelist_gate custom_whitelist auto custom_whitelist ""
  check "auto-whitelist: its own verdict decides" eq "$SESSIONS_RC/$(sessions_calls)" "0/get-sessions"
  finish_case sessions_gate_checks_the_whitelist_of_the_job
}

# apply_whitelist WHITELIST AUTO SET_CUSTOM PATH CREATE [CANCEL [CHECK
# [ACTIVE]]]: run the action's step "Apply this job's whitelist" (extracted to
# apply_whitelist.sh) with these inputs (CANCEL: cancel_on_violation, CHECK:
# check_whitelist, both default false), against the posture stub with no
# whitelist active (ACTIVE: the whitelist the stub's daemon enforces, as one
# an earlier job left). Its output goes to apply.out, its exit status to
# APPLY_RC, the whitelist it records for the teardown to request.json.
apply_whitelist() {
  local request="$CASE_DIR/runner_temp/edamame-whitelist-request.json"
  rm -f "$request" "$STUB_DIR/active" "$CASE_DIR/request.json"
  if [[ -n "${8:-}" ]]; then echo "$8" > "$STUB_DIR/active"; fi
  seed_request_file
  : > "$STUB_DIR/calls.log"
  env REQUESTED_WHITELIST="$1" AUTO_WHITELIST="$2" SET_CUSTOM_WHITELISTS="$3" \
    CUSTOM_WHITELISTS_PATH="$4" CREATE_CUSTOM_WHITELISTS="$5" CANCEL_ON_VIOLATION="${6:-false}" \
    CHECK_WHITELIST="${7:-false}" \
    RUNNER_TEMP="$CASE_DIR/runner_temp" STUB_DIR="$STUB_DIR" PATH="$CASE_DIR/bin:$PATH" \
    GITHUB_ACTION_PATH="$ROOT" EDAMAME_POSTURE_CMD="$CASE_DIR/bin/edamame_posture" \
    bash "$CASE_DIR/apply_whitelist.sh" > "$CASE_DIR/apply.out" 2>&1
  APPLY_RC=$?
  cp "$request" "$CASE_DIR/request.json" 2>/dev/null || true
}
apply_warnings() { grep -c '^::warning::' "$CASE_DIR/apply.out"; }

# seed_request KIND [NAME [CANCEL]]: what an earlier call of the action
# recorded in the request file (kind named, custom, auto or none; CANCEL, its
# cancel_on_violation, default false), for the next step run; seed_request
# with no argument: no earlier call recorded anything.
seed_request() {
  rm -f "$CASE_DIR/seed_request.json"
  if [[ $# -gt 0 ]]; then
    jq -n --arg kind "$1" --arg name "${2:-}" --argjson cancel "${3:-false}" \
      '{kind: $kind, name: $name, active_at_setup: "edamame", cancel_on_violation: $cancel}' > "$CASE_DIR/seed_request.json"
  fi
}
seed_request_file() {
  local request="$CASE_DIR/runner_temp/edamame-whitelist-request.json"
  rm -f "$request"
  if [[ -f "$CASE_DIR/seed_request.json" ]]; then cp "$CASE_DIR/seed_request.json" "$request"; fi
}
request_kind() { jq -r '.kind + "/" + .name' "$CASE_DIR/request.json" 2>/dev/null; }

# A custom whitelist applies in place of the named whitelist (the daemon
# loads custom_whitelist in place of the built-in lists; the two are not
# merged), and the live whitelist check of a daemon started with a whitelist
# name then checks the custom whitelist. The action's step "Apply this job's
# whitelist", run as
# action.yml has it, warns when `whitelist` is set together with
# auto_whitelist, or with set_custom_whitelists and a path, and names the
# whitelist that applies: with both, the custom whitelist file, loaded last.
# With the auto-whitelist and cancel_on_violation, it adds what the live
# check does to learning runs. It records cancel_on_violation with the
# whitelist, for a later call's warning. Where the named whitelist applies,
# or none is asked for, it does not warn.
scenario_named_whitelist_replaced_by_custom_warns() {
  begin named_whitelist_replaced_by_custom_warns
  local inputs w a s p c live
  live="If the daemon was started with a whitelist name or with check_whitelist, its live whitelist check (which cancel_on_violation acts on) is on and then checks"
  step_body "Apply this job's whitelist" > "$CASE_DIR/apply_whitelist.sh"
  check "the step has a body" between "$(grep -c . "$CASE_DIR/apply_whitelist.sh")" 20 300

  apply_whitelist github_ubuntu true false "" false
  check "named + auto: the step succeeds" eq "$APPLY_RC" 0
  check "named + auto: one warning" eq "$(apply_warnings)" 1
  check "named + auto: the warning, as it is" file_has_text "$CASE_DIR/apply.out" \
    "::warning::whitelist ('github_ubuntu') is set together with auto_whitelist: the auto-whitelist applies in place of 'github_ubuntu'; the two are not merged. $live the auto-whitelist (README, \"Combining with Default Whitelists\")."
  check "named + auto: the auto-whitelist is recorded" eq "$(request_kind)" "auto/custom_whitelist"
  check "named + auto: the named whitelist is not set" file_lacks "$STUB_DIR/calls.log" "set-whitelist"

  apply_whitelist github_ubuntu true false "" false true
  check "named + auto + cancel_on_violation: one warning" eq "$(apply_warnings)" 1
  check "named + auto + cancel_on_violation: it says learning runs are cancelled" file_has_text "$CASE_DIR/apply.out" \
    "$live the auto-whitelist; if it was also started with cancel_on_violation, a learning run is then cancelled at its first endpoint not learned yet (the first learning run's whitelist is empty) (README, \"Combining with Default Whitelists\")."
  check "named + auto + cancel_on_violation: cancel_on_violation is recorded" eq "$(jq -r '.cancel_on_violation' "$CASE_DIR/request.json")" true

  apply_whitelist github_ubuntu false true ./custom.json false
  check "named + custom: the step succeeds" eq "$APPLY_RC" 0
  check "named + custom: one warning" eq "$(apply_warnings)" 1
  check "named + custom: the warning, as it is" file_has_text "$CASE_DIR/apply.out" \
    "::warning::whitelist ('github_ubuntu') is set together with set_custom_whitelists with custom_whitelists_path: the custom whitelist from ./custom.json applies in place of 'github_ubuntu'; the two are not merged. $live the custom whitelist (README, \"Combining with Default Whitelists\")."
  check "named + custom: the custom whitelist is recorded" eq "$(request_kind)" "custom/custom_whitelist"
  check "named + custom: the named whitelist is not set" file_lacks "$STUB_DIR/calls.log" "set-whitelist"

  # The live check of a custom whitelist cancels on what it does not allow:
  # nothing more to say about cancel_on_violation.
  apply_whitelist github_ubuntu false true ./custom.json false true
  check "named + custom + cancel_on_violation: one warning" eq "$(apply_warnings)" 1
  check "named + custom + cancel_on_violation: about the custom whitelist only" file_has_text "$CASE_DIR/apply.out" \
    "$live the custom whitelist (README, \"Combining with Default Whitelists\")."

  # Both: the custom whitelist file is loaded after the auto-whitelist and
  # applies; the step records auto_whitelist, as before.
  apply_whitelist github_ubuntu true true ./custom.json false true
  check "named + auto + custom: one warning" eq "$(apply_warnings)" 1
  check "named + auto + custom: it names the custom whitelist file" file_has_text "$CASE_DIR/apply.out" \
    "::warning::whitelist ('github_ubuntu') is set together with auto_whitelist and set_custom_whitelists with custom_whitelists_path: the custom whitelist from ./custom.json (loaded after the auto-whitelist) applies in place of 'github_ubuntu'; the two are not merged. $live the custom whitelist (README, \"Combining with Default Whitelists\")."
  check "named + auto + custom: the auto-whitelist is recorded" eq "$(request_kind)" "auto/custom_whitelist"

  # A file that is created at the teardown is not loaded: the auto-whitelist
  # applies.
  apply_whitelist github_ubuntu true true ./custom.json true
  check "named + auto + a file to create: it names the auto-whitelist" file_has_text "$CASE_DIR/apply.out" \
    "::warning::whitelist ('github_ubuntu') is set together with auto_whitelist: the auto-whitelist applies in place of 'github_ubuntu'"

  # The named whitelist applies: a custom whitelist that is created at the
  # teardown, a set_custom_whitelists without a path, a path without
  # set_custom_whitelists, or no custom whitelist at all.
  for inputs in "github_ubuntu|false|true|./custom.json|true" "github_ubuntu|false|true||false" \
    "github_ubuntu|false|false|./custom.json|false" "github_ubuntu|false|false||false"; do
    IFS='|' read -r w a s p c <<< "$inputs"
    apply_whitelist "$w" "$a" "$s" "$p" "$c"
    check "$inputs: the step succeeds" eq "$APPLY_RC" 0
    check "$inputs: no warning" eq "$(apply_warnings)" 0
    check "$inputs: the named whitelist is recorded" eq "$(request_kind)" "named/github_ubuntu"
    check "$inputs: and set" file_has "$STUB_DIR/calls.log" "set-whitelist github_ubuntu"
  done

  # No named whitelist: nothing is replaced.
  apply_whitelist "" true false "" false
  check "auto alone: no warning" eq "$(apply_warnings)" 0
  check "auto alone: recorded" eq "$(request_kind)" "auto/custom_whitelist"
  apply_whitelist "" false true ./custom.json false
  check "custom alone: no warning" eq "$(apply_warnings)" 0
  check "custom alone: recorded" eq "$(request_kind)" "custom/custom_whitelist"
  apply_whitelist "" false false "" false
  check "nothing asked: the step succeeds" eq "$APPLY_RC" 0
  check "nothing asked: no warning" eq "$(apply_warnings)" 0
  check "nothing asked: recorded" eq "$(request_kind)" "none/"
  finish_case named_whitelist_replaced_by_custom_warns
}

# check_whitelist without a whitelist name (edamame_posture 2.3.5): the
# daemon's live check reads the auto-whitelist, empty in the first learning
# run, and with cancel_on_violation a learning run may be cancelled at its
# first endpoint not learned yet. The setup says so once. Not without
# cancel_on_violation, not without check_whitelist, not with a custom
# whitelist file (it applies in place of the auto-whitelist), not without the
# auto-whitelist; with a name, the named-whitelist warning says it instead.
scenario_check_whitelist_without_a_name_warns_for_learning_runs() {
  begin check_whitelist_without_a_name_warns_for_learning_runs
  local inputs w a s p c cancel check
  step_body "Apply this job's whitelist" > "$CASE_DIR/apply_whitelist.sh"

  apply_whitelist "" true false "" false true true
  check "check + auto + cancel: the step succeeds" eq "$APPLY_RC" 0
  check "check + auto + cancel: one warning" eq "$(apply_warnings)" 1
  check "check + auto + cancel: the warning, as it is" file_has_text "$CASE_DIR/apply.out" \
    "::warning::check_whitelist, auto_whitelist and cancel_on_violation are set without a whitelist name: a learning run may be cancelled at its first endpoint that is not learned yet (README, \"Combining with Default Whitelists\")."
  check "check + auto + cancel: the auto-whitelist is recorded" eq "$(request_kind)" "auto/custom_whitelist"

  for inputs in "|true|false||false|false|true" "|true|false||false|true|false" \
    "|true|true|./custom.json|false|true|true"; do
    IFS='|' read -r w a s p c cancel check <<< "$inputs"
    apply_whitelist "$w" "$a" "$s" "$p" "$c" "$cancel" "$check"
    check "$inputs: the step succeeds" eq "$APPLY_RC" 0
    check "$inputs: no warning" eq "$(apply_warnings)" 0
  done
  # check + cancel with no whitelist at all: the warning of
  # check_whitelist_without_any_whitelist_warns, not this one.
  apply_whitelist "" false false "" false true true
  check "check + cancel, no whitelist: the step succeeds" eq "$APPLY_RC" 0
  check "check + cancel, no whitelist: not the learning-run warning" file_lacks "$CASE_DIR/apply.out" "set without a whitelist name"

  apply_whitelist github_ubuntu true false "" false true true
  check "named + check + auto + cancel: one warning" eq "$(apply_warnings)" 1
  check "named + check + auto + cancel: the named-whitelist warning" file_has_text "$CASE_DIR/apply.out" \
    "::warning::whitelist ('github_ubuntu') is set together with auto_whitelist"
  check "named + check + auto + cancel: not the unnamed one" file_lacks "$CASE_DIR/apply.out" "set without a whitelist name"
  finish_case check_whitelist_without_a_name_warns_for_learning_runs
}

# check_whitelist when the call loads no whitelist at all (no whitelist, no
# custom whitelist file, no auto_whitelist): edamame_posture 2.3.5 starts the
# daemon's live check without a name, and the step "Apply this job's
# whitelist" warns in one line that the end-of-job gate checks nothing and
# the live check has no whitelist of this job to check, with or without
# cancel_on_violation, beside the warning about an inherited whitelist. A
# create run loads none either (it only writes its file), and the warning
# says so. Without check_whitelist, or with a whitelist
# loaded, it does not.
scenario_check_whitelist_without_any_whitelist_warns() {
  begin check_whitelist_without_any_whitelist_warns
  local nothing="::warning::check_whitelist is set, but this run loads no whitelist (it names none, auto_whitelist is off, and it loads no custom whitelist file; a create run only writes one): the end-of-job whitelist gate checks nothing, and the daemon's live whitelist check has no whitelist of this job to check."
  local cancel inputs w a s p c
  step_body "Apply this job's whitelist" > "$CASE_DIR/apply_whitelist.sh"

  for cancel in false true; do
    apply_whitelist "" false false "" false "$cancel" true
    check "check, no whitelist, cancel $cancel: the step succeeds" eq "$APPLY_RC" 0
    check "check, no whitelist, cancel $cancel: one warning" eq "$(apply_warnings)" 1
    check "check, no whitelist, cancel $cancel: the warning, as it is" file_has_text "$CASE_DIR/apply.out" "$nothing"
    check "check, no whitelist, cancel $cancel: none is recorded" eq "$(request_kind)" "none/"
    check "check, no whitelist, cancel $cancel: none requested" file_has_text "$CASE_DIR/apply.out" "Whitelist: none requested"
  done

  apply_whitelist "" false false "" false true true edamame
  check "check, an inherited whitelist: the step succeeds" eq "$APPLY_RC" 0
  check "check, an inherited whitelist: two warnings" eq "$(apply_warnings)" 2
  check "check, an inherited whitelist: this job loads none" file_has_text "$CASE_DIR/apply.out" "$nothing"
  check "check, an inherited whitelist: the inherited one" file_has_text "$CASE_DIR/apply.out" \
    "::warning::The daemon enforces whitelist 'edamame', which this job did not ask for"

  apply_whitelist "" false true ./custom.json true true true
  check "check, a create run: the step succeeds" eq "$APPLY_RC" 0
  check "check, a create run: the warning" file_has_text "$CASE_DIR/apply.out" "$nothing"

  apply_whitelist "" false false "" false true false
  check "no check, no whitelist: no warning" eq "$(apply_warnings)" 0

  for inputs in "github_ubuntu|false|false||false" "|true|false||false" "|false|true|./custom.json|false"; do
    IFS='|' read -r w a s p c <<< "$inputs"
    apply_whitelist "$w" "$a" "$s" "$p" "$c" false true
    check "$inputs, check: the step succeeds" eq "$APPLY_RC" 0
    check "$inputs, check: a whitelist is loaded, not this warning" file_lacks "$CASE_DIR/apply.out" "this run loads no whitelist"
  done
  finish_case check_whitelist_without_any_whitelist_warns
}

# A later call of the action in the job that loads a custom whitelist in
# place of a named whitelist an earlier call applied (the request file says
# kind "named") says so, naming that whitelist: the step "Apply this job's
# whitelist" when the call sets up again, the step "Apply custom whitelists
# if provided", and the auto-whitelist setup. One warning per call: the first
# of them records what the call loads, and the steps after it read that.
scenario_named_whitelist_replaced_in_a_later_call_warns() {
  begin named_whitelist_replaced_in_a_later_call_warns
  local request="$CASE_DIR/runner_temp/edamame-whitelist-request.json" kind custom_file
  local earlier="::warning::whitelist 'github_ubuntu', which an earlier call of the action applied in this job, is replaced by"
  local tail="the two are not merged. If the daemon was started with a whitelist name or with check_whitelist, its live whitelist check (which cancel_on_violation acts on) is on and then checks"
  local learning="; if it was also started with cancel_on_violation, a learning run is then cancelled at its first endpoint not learned yet (the first learning run's whitelist is empty) (README"
  step_body "Apply this job's whitelist" > "$CASE_DIR/apply_whitelist.sh"
  step_body "Apply custom whitelists if provided" > "$CASE_DIR/apply_custom.sh"
  step_body "Set up the auto-whitelist" > "$CASE_DIR/auto_setup.sh"
  check "the custom step has a body" between "$(grep -c . "$CASE_DIR/apply_custom.sh")" 10 100
  check "the auto-whitelist setup step has a body" between "$(grep -c . "$CASE_DIR/auto_setup.sh")" 5 100

  # A call that sets up again, with a custom whitelist and no `whitelist`.
  seed_request named github_ubuntu
  apply_whitelist "" false true ./custom.json false
  check "set up again with a custom whitelist: the step succeeds" eq "$APPLY_RC" 0
  check "set up again with a custom whitelist: one warning" eq "$(apply_warnings)" 1
  check "set up again with a custom whitelist: the warning, as it is" file_has_text "$CASE_DIR/apply.out" \
    "$earlier the custom whitelist from ./custom.json; $tail the custom whitelist (README, \"Combining with Default Whitelists\")."
  check "set up again with a custom whitelist: the custom whitelist is recorded" eq "$(request_kind)" "custom/custom_whitelist"
  apply_whitelist "" true false "" false
  check "set up again with the auto-whitelist: it names the auto-whitelist" file_has_text "$CASE_DIR/apply.out" \
    "$earlier the auto-whitelist; $tail the auto-whitelist (README, \"Combining with Default Whitelists\")."
  apply_whitelist "" true true ./custom.json false
  check "set up again with both: it names the custom whitelist file" file_has_text "$CASE_DIR/apply.out" \
    "$earlier the custom whitelist from ./custom.json (loaded after the auto-whitelist); $tail the custom whitelist"
  # The cancel_on_violation recorded with the named whitelist: what the live
  # check does to learning runs, said for the auto-whitelist only.
  seed_request named github_ubuntu true
  apply_whitelist "" true false "" false
  check "set up again with the auto-whitelist, cancel recorded: the learning runs" file_has_text "$CASE_DIR/apply.out" \
    "$earlier the auto-whitelist; $tail the auto-whitelist$learning"
  seed_request named github_ubuntu true
  apply_whitelist "" false true ./custom.json false
  check "set up again with a custom whitelist, cancel recorded: nothing about learning runs" file_lacks "$CASE_DIR/apply.out" "learning run"
  seed_request named github_ubuntu false
  apply_whitelist "" true false "" false
  check "set up again with the auto-whitelist, no cancel recorded: one warning" eq "$(apply_warnings)" 1
  check "set up again with the auto-whitelist, no cancel recorded: nothing about learning runs" file_lacks "$CASE_DIR/apply.out" "learning run"
  seed_request named github_ubuntu
  # This call's own `whitelist` is the one replaced: one warning, about it.
  apply_whitelist github_macos false true ./custom.json false
  check "set up again with a whitelist of its own: one warning" eq "$(apply_warnings)" 1
  check "set up again with a whitelist of its own: about it" file_has_text "$CASE_DIR/apply.out" \
    "::warning::whitelist ('github_macos') is set together with"
  for kind in custom auto none; do
    seed_request "$kind" custom_whitelist
    apply_whitelist "" false true ./custom.json false
    check "set up again after a $kind whitelist: no warning" eq "$(apply_warnings)" 0
  done
  seed_request
  apply_whitelist "" false true ./custom.json false
  check "set up again after no recorded whitelist: no warning" eq "$(apply_warnings)" 0

  # A call without the setup inputs: the custom step alone.
  custom_file="$CASE_DIR/home/custom.json"
  whitelist_json api.github.com > "$custom_file"
  # apply_custom [WHITELIST]: the custom step, with this call's `whitelist`.
  apply_custom() {
    seed_request_file
    env CUSTOM_WHITELISTS_PATH="$custom_file" REQUESTED_WHITELIST="${1:-}" \
      RUNNER_TEMP="$CASE_DIR/runner_temp" HOME="$CASE_DIR/home" \
      STUB_DIR="$STUB_DIR" PATH="$CASE_DIR/bin:$PATH" GITHUB_ACTION_PATH="$ROOT" \
      EDAMAME_POSTURE_CMD="$CASE_DIR/bin/edamame_posture" \
      bash "$CASE_DIR/apply_custom.sh" > "$CASE_DIR/custom.out" 2>&1
    CUSTOM_RC=$?
  }
  seed_request named github_ubuntu
  apply_custom
  check "custom step: it succeeds" eq "$CUSTOM_RC" 0
  check "custom step: one warning" eq "$(grep -c '^::warning::' "$CASE_DIR/custom.out")" 1
  check "custom step: the warning, as it is" file_has_text "$CASE_DIR/custom.out" \
    "$earlier the custom whitelist from $custom_file; $tail the custom whitelist (README, \"Combining with Default Whitelists\")."
  check "custom step: the custom whitelist is recorded" eq "$(jq -r '.kind + "/" + .name + "/" + .active_at_setup' "$request")" "custom/custom_whitelist/edamame"
  for kind in custom auto none; do
    seed_request "$kind" custom_whitelist
    apply_custom
    check "custom step after a $kind whitelist: it succeeds" eq "$CUSTOM_RC" 0
    check "custom step after a $kind whitelist: no warning" eq "$(grep -c '^::warning::' "$CASE_DIR/custom.out")" 0
  done
  seed_request
  apply_custom
  check "custom step after no recorded whitelist: no warning" eq "$(grep -c '^::warning::' "$CASE_DIR/custom.out")" 0

  # A call that sets up the auto-whitelist without the setup inputs.
  # auto_setup SET_CUSTOM PATH CREATE [WHITELIST [CANCEL]]: the auto setup
  # step, with this call's inputs.
  auto_setup() {
    seed_request_file
    env "${CASE_ENV[@]}" GITHUB_ACTION_PATH="$ROOT" SET_CUSTOM_WHITELISTS="$1" CUSTOM_WHITELISTS_PATH="$2" \
      CREATE_CUSTOM_WHITELISTS="$3" REQUESTED_WHITELIST="${4:-}" CANCEL_ON_VIOLATION="${5:-false}" \
      bash "$CASE_DIR/auto_setup.sh" > "$CASE_DIR/setup.out" 2>&1
    AUTO_RC=$?
  }
  seed_request named github_ubuntu
  auto_setup false "" false
  check "auto setup: it succeeds" eq "$AUTO_RC" 0
  check "auto setup: one warning" eq "$(grep -c '^::warning::' "$CASE_DIR/setup.out")" 1
  check "auto setup: the warning, as it is" file_has_text "$CASE_DIR/setup.out" \
    "$earlier the auto-whitelist; $tail the auto-whitelist (README, \"Combining with Default Whitelists\")."
  check "auto setup: the auto-whitelist is recorded" eq "$(jq -r '.kind + "/" + .name + "/" + .active_at_setup' "$request")" "auto/custom_whitelist/edamame"
  seed_request named github_ubuntu true
  auto_setup false "" false
  check "auto setup, cancel recorded: the learning runs" file_has_text "$CASE_DIR/setup.out" \
    "$earlier the auto-whitelist; $tail the auto-whitelist$learning"
  seed_request named github_ubuntu
  auto_setup true ./custom.json false
  check "auto setup with a custom whitelist file: it names the file" file_has_text "$CASE_DIR/setup.out" \
    "$earlier the custom whitelist from ./custom.json (loaded after the auto-whitelist); $tail the custom whitelist"
  seed_request named github_ubuntu
  auto_setup true ./custom.json true
  check "auto setup with a file to create: it names the auto-whitelist" file_has_text "$CASE_DIR/setup.out" \
    "$earlier the auto-whitelist;"
  for kind in auto none; do
    seed_request "$kind" custom_whitelist
    auto_setup false "" false
    check "auto setup after a $kind whitelist: it succeeds" eq "$AUTO_RC" 0
    check "auto setup after a $kind whitelist: no warning" eq "$(grep -c '^::warning::' "$CASE_DIR/setup.out")" 0
    check "auto setup after a $kind whitelist: the auto-whitelist is recorded" eq "$(jq -r '.kind' "$request")" auto
  done
  # Both in one call: the auto setup warns, naming the file, and the custom
  # step after it says nothing more.
  seed_request named github_ubuntu
  auto_setup true "$custom_file" false
  check "both in one call: the auto setup warns" eq "$(grep -c '^::warning::' "$CASE_DIR/setup.out")" 1
  cp "$request" "$CASE_DIR/seed_request.json"
  apply_custom
  check "both in one call: the custom step succeeds" eq "$CUSTOM_RC" 0
  check "both in one call: the custom step does not warn again" eq "$(grep -c '^::warning::' "$CASE_DIR/custom.out")" 0
  check "both in one call: the custom whitelist is recorded last" eq "$(jq -r '.kind' "$request")" custom

  # The job's first call, without the step "Apply this job's whitelist" (no
  # setup inputs, or a call that reads the attack pattern findings): no
  # request file yet, so the call's own `whitelist` is the named one, and the
  # warning is the same call's.
  local same="::warning::whitelist ('github_ubuntu') is set together with"
  seed_request
  auto_setup false "" false github_ubuntu
  check "first call, auto setup: it succeeds" eq "$AUTO_RC" 0
  check "first call, auto setup: one warning" eq "$(grep -c '^::warning::' "$CASE_DIR/setup.out")" 1
  check "first call, auto setup: the warning, as it is" file_has_text "$CASE_DIR/setup.out" \
    "$same auto_whitelist: the auto-whitelist applies in place of 'github_ubuntu'; $tail the auto-whitelist (README, \"Combining with Default Whitelists\")."
  check "first call, auto setup: the auto-whitelist is recorded" eq "$(jq -r '.kind' "$request")" auto
  seed_request
  auto_setup false "" false github_ubuntu true
  check "first call, auto setup with cancel_on_violation: the learning runs" file_has_text "$CASE_DIR/setup.out" \
    "$same auto_whitelist: the auto-whitelist applies in place of 'github_ubuntu'; $tail the auto-whitelist$learning"
  seed_request
  auto_setup true "$custom_file" false github_ubuntu
  check "first call, auto setup with a file: it names the file" file_has_text "$CASE_DIR/setup.out" \
    "$same auto_whitelist and set_custom_whitelists with custom_whitelists_path: the custom whitelist from $custom_file (loaded after the auto-whitelist)"
  cp "$request" "$CASE_DIR/seed_request.json"
  apply_custom github_ubuntu
  check "first call, the custom step after the auto setup: no warning again" eq "$(grep -c '^::warning::' "$CASE_DIR/custom.out")" 0
  seed_request
  apply_custom github_ubuntu
  check "first call, custom step: it succeeds" eq "$CUSTOM_RC" 0
  check "first call, custom step: one warning" eq "$(grep -c '^::warning::' "$CASE_DIR/custom.out")" 1
  check "first call, custom step: the warning, as it is" file_has_text "$CASE_DIR/custom.out" \
    "$same set_custom_whitelists with custom_whitelists_path: the custom whitelist from $custom_file applies in place of 'github_ubuntu'; $tail the custom whitelist (README, \"Combining with Default Whitelists\")."
  # With a request file, the step "Apply this job's whitelist" saw this
  # call's or an earlier call's `whitelist`: only a named record warns.
  seed_request none ""
  auto_setup false "" false github_ubuntu
  check "a recorded none, auto setup with a whitelist: no warning" eq "$(grep -c '^::warning::' "$CASE_DIR/setup.out")" 0
  seed_request none ""
  apply_custom github_ubuntu
  check "a recorded none, custom step with a whitelist: no warning" eq "$(grep -c '^::warning::' "$CASE_DIR/custom.out")" 0
  seed_request
  finish_case named_whitelist_replaced_in_a_later_call_warns
}

# one_warning_line FILE: FILE holds one line, a ::warning::, and no CR (the
# runner reads a lone CR as the end of a line too).
one_warning_line() {
  [[ "$(grep -c . "$1")" == 1 && "$(grep -c "$CR" "$1")" == 0 ]] && grep -q '^::warning::' "$1"
}

# whitelist_replaced.sh prints values the workflow passes (a custom
# whitelist path, a whitelist name, the name the request file records): each
# is flattened to the warning's one line, with no CR or LF left, so none can
# begin a workflow command of its own. The script exits 0 whatever the request
# file holds, and says nothing unless it records a named whitelist by name.
scenario_whitelist_replaced_one_line_never_fails() {
  begin whitelist_replaced_one_line_never_fails
  local script="$ROOT/scripts/whitelist_replaced.sh" rt="$CASE_DIR/wr_rt" out="$CASE_DIR/wr.out" rc=0 request text
  request="$rt/edamame-whitelist-request.json"
  mkdir -p "$rt"
  wr() { RUNNER_TEMP="$rt" bash "$script" "$@" > "$out" 2>&1; rc=$?; }
  wr custom $'./a\r\n::error::path' $'gh\n::error::name' true
  check "same call, CR LF in the path, LF in the name: exit 0" eq "$rc" 0
  check "same call, CR LF and LF: one warning line, no CR" one_warning_line "$out"
  wr auto+custom $'./a\r::error::cr' $'gh\r::error::cr' true
  check "same call, a lone CR in the path and the name: one warning line, no CR" one_warning_line "$out"
  printf '%s' '{"kind":"named","name":"gh\r\n::error::earlier"}' > "$request"
  wr custom $'./b\n::error::path'
  check "later call, CR LF in the recorded name: exit 0" eq "$rc" 0
  check "later call, CR LF in the recorded name: one warning line, no CR" one_warning_line "$out"
  for text in '<html>' '[1]' '{"kind":3}' '{"kind":"named"}' '{"kind":"named","name":""}' \
    '{"kind":"named","name":{"a":1}}' '{"kind":"named","name":"a"}{"kind":"named","name":"b"}'; do
    printf '%s' "$text" > "$request"
    wr auto
    check "request file $text: exit 0" eq "$rc" 0
    check "request file $text: nothing said" eq "$(grep -c . "$out")" 0
  done
  rm -f "$request"
  mkdir "$request"
  wr auto
  check "request file is a directory: exit 0" eq "$rc" 0
  rmdir "$request"
  finish_case whitelist_replaced_one_line_never_fails
}

# The steps that call whitelist_replaced.sh run under set -u: every variable
# their script reads comes from the step's env, the runner (RUNNER_TEMP,
# GITHUB_ACTION_PATH, HOME, PATH), the action's earlier steps
# (EDAMAME_POSTURE_CMD) or the script itself. A tested body with an env the
# step does not have fails every job that reaches it.
scenario_whitelist_steps_have_their_env() {
  begin whitelist_steps_have_their_env
  local s body v read_vars assigned envs
  for s in "Apply this job's whitelist" "Set up the auto-whitelist" "Apply custom whitelists if provided"; do
    body=$(step_body "$s")
    read_vars=$(printf '%s\n' "$body" | grep -oE '\$\{?[A-Z][A-Z0-9_]*' | tr -d '\044{' | awk '!seen[$0]++')
    assigned=$(printf '%s\n' "$body" | grep -oE '(^|[[:space:];(])(local )?[A-Z][A-Z0-9_]*=' | grep -oE '[A-Z][A-Z0-9_]*' | awk '!seen[$0]++')
    envs=$(step_block "$s" | grep -oE '^        [A-Z][A-Z0-9_]*: ' | tr -d ' :')
    check "$s: reads some variables" between "$(grep -c . <<< "$read_vars")" 3 40
    for v in $read_vars; do
      case "$v" in RUNNER_TEMP | GITHUB_ACTION_PATH | HOME | PATH | EDAMAME_POSTURE_CMD) continue ;; esac
      if ! grep -qx -- "$v" <<< "$assigned"; then
        check "$s: $v is in the step's env" eq "$(grep -cx -- "$v" <<< "$envs")" 1
      fi
    done
  done
  finish_case whitelist_steps_have_their_env
}

# add_run_artifact ID NAME CREATED [EXPIRED]: an artifact of this workflow run
# (RUN_ID), as the run's artifact listing reports it.
add_run_artifact() {
  [[ -f "$STUB_DIR/run_artifacts.json" ]] || echo '{"total_count":0,"artifacts":[]}' > "$STUB_DIR/run_artifacts.json"
  jq --argjson id "$1" --arg name "$2" --arg created "$3" --argjson expired "${4:-false}" --argjson run "$RUN_ID" \
    '.total_count += 1 | .artifacts += [{id: $id, name: $name, expired: $expired, created_at: $created,
      workflow_run: {id: $run, repository_id: 1, head_repository_id: 1, head_branch: "main"}}]' \
    "$STUB_DIR/run_artifacts.json" > "$STUB_DIR/run_artifacts.tmp" && mv "$STUB_DIR/run_artifacts.tmp" "$STUB_DIR/run_artifacts.json"
}
collision_warnings() {
  grep -c "^::warning::auto_whitelist: this workflow run already holds artifact $ARTIFACT, uploaded by another job" "$CASE_DIR/teardown.out"
}
collision_check_warnings() {
  grep -c "^::warning::auto_whitelist: could not check whether another job of this workflow run uploaded the same artifact" "$CASE_DIR/teardown.out"
}
run_listing_calls() { grep -c "/actions/runs/$RUN_ID/artifacts?name=$ARTIFACT&" "$STUB_DIR/calls.log"; }

# Two jobs of one workflow run that name the same pool upload one artifact
# name, and the later upload replaces the earlier: what the first learned is
# lost. The teardown reads this run's artifacts of the pool and warns when
# another job already uploaded one, naming the README section. The warning
# changes no verdict, export or exit.
scenario_pool_shared_in_this_run_warns() {
  begin pool_shared_in_this_run_warns
  one_eligible 4 2
  run_step setup
  add_run_artifact 601 "$ARTIFACT" "2026-09-29T10:20:00Z"
  add_run_artifact 602 "edamame-auto-whitelist-macos-latest-macos-arm64" "2026-09-29T10:21:00Z"
  run_step teardown
  check "teardown succeeds" eq "$?" 0
  check "one warning about the shared pool" eq "$(collision_warnings)" 1
  check "it gives when the other job uploaded" file_has_text "$CASE_DIR/teardown.out" "uploaded by another job at 2026-09-29T10:20:00Z."
  check "it names the README section" file_has_text "$CASE_DIR/teardown.out" '(README, "Artifact naming (runner pools)")'
  check "the job summary says so" file_has_text "$CASE_DIR/summary.md" "Another job of this workflow run already uploaded artifact \`$ARTIFACT\`"
  check "no warning about the check" eq "$(collision_check_warnings)" 0
  check "this run's artifacts of this pool are listed" eq "$(run_listing_calls)" 1
  check "the first attempt reads no attempt" file_lacks "$STUB_DIR/calls.log" "/attempts/"
  check "learning verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" learning
  check "upload requested" file_has "$CASE_DIR/github_env" "AUTO_WHITELIST_UPLOAD=true"
  run_step finalize
  check "finalize passes" eq "$?" 0

  # An enforcing run with a violation: the warning beside it, the job fails
  # on the violation as before.
  new_case pool_shared_in_this_run_warns-violation
  one_eligible 7 3
  run_step setup
  gist_exception
  add_run_artifact 601 "$ARTIFACT" "2026-09-29T10:20:00Z"
  run_step teardown
  check "violation: teardown records it" eq "$?" 0
  check "violation: one warning about the shared pool" eq "$(collision_warnings)" 1
  check "violation: verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" violation
  run_step finalize
  check "violation: finalize fails the job" eq "$?" 1
  finish_case pool_shared_in_this_run_warns
}

# Without another job's artifact of this pool in this run, nothing is said:
# none at all, only another pool's, or an expired one. A run that uploads
# nothing (a refused first run) does not check.
scenario_pool_not_shared_is_silent() {
  begin pool_not_shared_is_silent
  local variant
  for variant in none other_pool expired; do
    new_case "pool_not_shared_is_silent-$variant"
    one_eligible 4 2
    run_step setup
    case "$variant" in
      other_pool) add_run_artifact 602 "edamame-auto-whitelist-macos-latest-macos-arm64" "2026-09-29T10:21:00Z" ;;
      expired) add_run_artifact 603 "$ARTIFACT" "2026-09-29T10:22:00Z" true ;;
    esac
    run_step teardown
    check "$variant: teardown succeeds" eq "$?" 0
    check "$variant: the run's artifacts are listed" eq "$(run_listing_calls)" 1
    check "$variant: no warning" eq "$(grep -c '^::warning::' "$CASE_DIR/teardown.out")" 0
    check "$variant: nothing in the summary" file_lacks "$CASE_DIR/summary.md" "Another job of this workflow run"
  done

  new_case pool_not_shared_is_silent-refused-first-run
  run_step setup
  echo '{"success": false, "error": "capture is not running"}' > "$STUB_DIR/evaluate.json"
  add_run_artifact 601 "$ARTIFACT" "2026-09-29T10:20:00Z"
  run_step teardown
  check "refused first run: nothing to upload" file_has "$CASE_DIR/github_env" "AUTO_WHITELIST_UPLOAD=false"
  check "refused first run: no listing" eq "$(run_listing_calls)" 0
  check "refused first run: no warning about the pool" eq "$(collision_warnings)" 0
  finish_case pool_not_shared_is_silent
}

# The check only reads: when the run's artifacts cannot be listed, or this
# attempt's start cannot be read, the teardown warns about the check and goes
# on, with the verdict, exports and exits it has without it.
scenario_pool_collision_check_error_is_a_warning() {
  begin pool_collision_check_error_is_a_warning
  local mode
  for mode in learning conforming; do
    new_case "pool_collision_check_error_is_a_warning-$mode"
    if [[ "$mode" == learning ]]; then one_eligible 4 2; else one_eligible 7 3; fi
    run_step setup
    add_run_artifact 601 "$ARTIFACT" "2026-09-29T10:20:00Z"
    echo "gh: Server Error (HTTP 502)" > "$STUB_DIR/fail_run_artifacts"
    run_step teardown
    check "$mode: teardown succeeds" eq "$?" 0
    check "$mode: one warning about the check" eq "$(collision_check_warnings)" 1
    check "$mode: it says what failed" file_has_text "$CASE_DIR/teardown.out" "listing this run's artifacts named $ARTIFACT failed: gh: Server Error (HTTP 502)"
    check "$mode: and that the result is not changed" file_has_text "$CASE_DIR/teardown.out" "The check is skipped; the job's result is not changed."
    check "$mode: no warning about the pool" eq "$(collision_warnings)" 0
    check "$mode: verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" "$mode"
    check "$mode: upload requested" file_has "$CASE_DIR/github_env" "AUTO_WHITELIST_UPLOAD=true"
    run_step finalize
    check "$mode: finalize passes" eq "$?" 0
  done

  new_case pool_collision_check_error_is_a_warning-attempt
  one_eligible 4 2
  run_step setup GITHUB_RUN_ATTEMPT=2
  echo "gh: Server Error (HTTP 500)" > "$STUB_DIR/fail_attempt"
  run_step teardown GITHUB_RUN_ATTEMPT=2
  check "attempt: teardown succeeds" eq "$?" 0
  check "attempt: one warning about the check" eq "$(collision_check_warnings)" 1
  check "attempt: it says what failed" file_has_text "$CASE_DIR/teardown.out" "reading when attempt 2 of this run started failed: gh: Server Error (HTTP 500)"

  new_case pool_collision_check_error_is_a_warning-no-start
  one_eligible 4 2
  run_step setup GITHUB_RUN_ATTEMPT=2
  mkdir -p "$STUB_DIR/attempts"
  echo '{"id": 9000, "run_attempt": 2}' > "$STUB_DIR/attempts/2.json"
  run_step teardown GITHUB_RUN_ATTEMPT=2
  check "no start time: teardown succeeds" eq "$?" 0
  check "no start time: one warning about the check" eq "$(collision_check_warnings)" 1
  check "no start time: it says why" file_has_text "$CASE_DIR/teardown.out" "the answer holds no start time (run_started_at)"
  finish_case pool_collision_check_error_is_a_warning
}

# In a re-run attempt, the artifact this job uploaded in an earlier attempt
# is still listed: only the artifacts created since this attempt started
# count.
scenario_pool_collision_in_a_rerun_counts_this_attempt() {
  begin pool_collision_in_a_rerun_counts_this_attempt
  one_eligible 4 2
  run_step setup GITHUB_RUN_ATTEMPT=2
  mkdir -p "$STUB_DIR/attempts"
  echo '{"id": 9000, "run_attempt": 2, "run_started_at": "2026-09-29T09:58:00Z"}' > "$STUB_DIR/attempts/2.json"
  add_run_artifact 601 "$ARTIFACT" "2026-09-29T09:30:00Z"
  run_step teardown GITHUB_RUN_ATTEMPT=2
  check "an earlier attempt's artifact: teardown succeeds" eq "$?" 0
  check "an earlier attempt's artifact: this attempt's start is read" file_has "$STUB_DIR/calls.log" "actions/runs/$RUN_ID/attempts/2"
  check "an earlier attempt's artifact: no warning" eq "$(grep -c '^::warning::' "$CASE_DIR/teardown.out")" 0
  add_run_artifact 602 "$ARTIFACT" "2026-09-29T10:12:00Z"
  run_step teardown GITHUB_RUN_ATTEMPT=2
  check "this attempt's artifact: teardown succeeds" eq "$?" 0
  check "this attempt's artifact: one warning" eq "$(collision_warnings)" 1
  check "this attempt's artifact: the newest is named" file_has_text "$CASE_DIR/teardown.out" "uploaded by another job at 2026-09-29T10:12:00Z."
  finish_case pool_collision_in_a_rerun_counts_this_attempt
}

# Only an artifact of exactly this pool's name is another job's upload: a
# name that starts with it, or one it starts with, is another pool. A page of
# the run's listing after the first counts like the first.
scenario_pool_collision_reads_the_exact_name_on_every_page() {
  begin pool_collision_reads_the_exact_name_on_every_page
  local variant
  for variant in longer shorter; do
    new_case "pool_collision_reads_the_exact_name_on_every_page-$variant"
    one_eligible 4 2
    run_step setup
    case "$variant" in
      longer) add_run_artifact 604 "$ARTIFACT-2" "2026-09-29T10:20:00Z" ;;
      shorter) add_run_artifact 605 "${ARTIFACT%-x64}" "2026-09-29T10:20:00Z" ;;
    esac
    run_step teardown
    check "$variant: teardown succeeds" eq "$?" 0
    check "$variant: no warning" eq "$(grep -c '^::warning::' "$CASE_DIR/teardown.out")" 0
  done

  new_case pool_collision_reads_the_exact_name_on_every_page-second-page
  one_eligible 4 2
  run_step setup
  add_run_artifact 602 "edamame-auto-whitelist-macos-latest-macos-arm64" "2026-09-29T10:21:00Z"
  jq -n --arg name "$ARTIFACT" --argjson run "$RUN_ID" \
    '{total_count: 2, artifacts: [{id: 606, name: $name, expired: false, created_at: "2026-09-29T10:22:00Z",
      workflow_run: {id: $run}}]}' > "$STUB_DIR/run_artifacts_page2.json"
  run_step teardown
  check "second page: teardown succeeds" eq "$?" 0
  check "second page: one warning about the shared pool" eq "$(collision_warnings)" 1
  check "second page: it gives that upload's time" file_has_text "$CASE_DIR/teardown.out" "uploaded by another job at 2026-09-29T10:22:00Z."
  finish_case pool_collision_reads_the_exact_name_on_every_page
}

# A listing the teardown cannot read (gh answers, but not with the run's
# artifacts) is one warning about the check, never a failure: the verdict,
# the upload and the exit stay as they are.
scenario_pool_collision_unreadable_listing_is_a_warning() {
  begin pool_collision_unreadable_listing_is_a_warning
  local variant attempt
  for variant in html array number_time; do
    new_case "pool_collision_unreadable_listing_is_a_warning-$variant"
    attempt=1
    [[ "$variant" == number_time ]] && attempt=2
    one_eligible 4 2
    run_step setup "GITHUB_RUN_ATTEMPT=$attempt"
    case "$variant" in
      html) echo '<html><body>Service Unavailable</body></html>' > "$STUB_DIR/run_artifacts.json" ;;
      array) echo '[]' > "$STUB_DIR/run_artifacts.json" ;;
      number_time)
        mkdir -p "$STUB_DIR/attempts"
        echo '{"id": 9000, "run_attempt": 2, "run_started_at": "2026-09-29T09:58:00Z"}' > "$STUB_DIR/attempts/2.json"
        jq -n --arg name "$ARTIFACT" '{total_count: 1, artifacts: [{id: 607, name: $name, expired: false, created_at: 5}]}' \
          > "$STUB_DIR/run_artifacts.json"
        ;;
    esac
    run_step teardown "GITHUB_RUN_ATTEMPT=$attempt"
    check "$variant: teardown succeeds" eq "$?" 0
    check "$variant: one warning about the check" eq "$(collision_check_warnings)" 1
    check "$variant: no warning about the pool" eq "$(collision_warnings)" 0
    check "$variant: verdict" eq "$(jqf '.verdict' auto_whitelist_verdict.json)" learning
    check "$variant: upload requested" file_has "$CASE_DIR/github_env" "AUTO_WHITELIST_UPLOAD=true"
  done
  finish_case pool_collision_unreadable_listing_is_a_warning
}

# The teardown step hands the check the action's token: without GH_TOKEN, gh
# answers nothing in a job and every auto-whitelist teardown would warn that
# it could not check.
scenario_teardown_step_has_the_token() {
  begin teardown_step_has_the_token
  check "the teardown step sets GH_TOKEN from the token input" \
    eq "$(step_block "Check and learn the auto-whitelist" | grep -cxF "        GH_TOKEN: \${{ inputs.token }}")" 1
  finish_case teardown_step_has_the_token
}

# ---------------------------------------------------------------------------
# The lifecycle test's orchestrator (tests/test_auto_whitelist_feature.sh),
# against a stub gh. Dispatching iteration I makes a run whose artifact,
# under the pool the dispatch named, holds the verdict scripted for I
# (orch/I.json; orch/I.conclusion, success by default). What the iterations
# themselves do on a runner is not simulated.
# ---------------------------------------------------------------------------

make_orchestrator_stubs() {
  cat > "$CASE_DIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
d="$STUB_DIR"
echo "gh $*" >> "$d/calls.log"
case "$1 $2" in
  "auth status") exit 0 ;;
  "api --paginate")
    if [[ -f "$d/list_fails" ]]; then echo "HTTP 502: Bad Gateway" >&2; exit 1; fi
    # The artifacts of one name, as the API lists them: pool_ids/<name, any
    # "/" as "_"> (one id per line), and the dispatched runs that uploaded it (one artifact
    # each, its id the run's). The name is read from the query as GitHub
    # reads it: up to the next "&" or "#", then decoded. With other_names,
    # the answer also holds an artifact of another name (id 999), as a query
    # that did not filter on the name would.
    name="${3#*name=}"
    name="${name%%&*}"
    name="${name%%#*}"
    name=$(printf '%b' "${name//%/\\x}")
    {
      cat "$d/pool_ids/${name//\//_}" 2>/dev/null
      for f in "$d"/dispatched_*; do
        [[ -f "$f" ]] || continue
        read -r iteration pool < "$f"
        if [[ "$pool-linux-x64" == "$name" && -f "$d/orch/$iteration.json" ]]; then echo "${f##*_}"; fi
      done
    } | jq -R -s --arg name "$name" --argjson other "$([[ -f "$d/other_names" ]] && echo true || echo false)" \
      '[split("\n")[] | select(. != "") | {id: tonumber, name: $name}]
       + (if $other then [{id: 999, name: ($name + "-2")}] else [] end) | {total_count: length, artifacts: .}'
    exit 0
    ;;
  "api -X")
    echo "${4##*/}" >> "$d/deleted.log"
    exit 0
    ;;
  "run list")
    cat "$d/latest_run" 2>/dev/null
    exit 0
    ;;
  "workflow run")
    iteration=""
    pool=""
    for a in "$@"; do
      case "$a" in
        iteration=*) iteration="${a#iteration=}" ;;
        pool=*) pool="${a#pool=}" ;;
      esac
    done
    id=$(($(cat "$d/latest_run" 2>/dev/null || echo 100) + 1))
    echo "$id" > "$d/latest_run"
    echo "$iteration $pool" > "$d/dispatched_$id"
    echo "$iteration $pool" >> "$d/dispatched.log"
    exit 0
    ;;
  "run view")
    read -r iteration pool < "$d/dispatched_$3"
    case "$*" in
      *"--json status"*) echo completed ;;
      *"--json conclusion"*) cat "$d/orch/$iteration.conclusion" 2>/dev/null || echo success ;;
    esac
    exit 0
    ;;
  "run download")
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
    read -r iteration pool < "$d/dispatched_$id"
    if [[ "$name" != "$pool-linux-x64" || ! -f "$d/orch/$iteration.json" ]]; then
      echo "no artifact named $name in run $id" >&2
      exit 1
    fi
    mkdir -p "$dir"
    cp "$d/orch/$iteration.json" "$dir/auto_whitelist_verdict.json"
    exit 0
    ;;
esac
echo "unexpected gh $*" >&2
exit 2
STUB
  cat > "$CASE_DIR/bin/sleep" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
  chmod +x "$CASE_DIR/bin/gh" "$CASE_DIR/bin/sleep"
  mkdir -p "$STUB_DIR/orch" "$STUB_DIR/pool_ids"
}

# orch_iteration I START_MODE START_REASON VERDICT NEXT_MODE [NON_CONFORMING]
# [SAVED_ITERATION]: the verdict iteration I's artifact holds.
orch_iteration() {
  jq -n --argjson i "${7:-$1}" --arg start_mode "$2" --arg start_reason "$3" --arg verdict "$4" \
    --arg next_mode "$5" --argjson non_conforming "${6:-[]}" \
    '{start_mode: $start_mode, start_reason: $start_reason, verdict: $verdict, evaluated: 5,
      non_conforming: $non_conforming, added: [], iteration: $i,
      stable_count: (if $start_reason == "stable" then 2 else 0 end), next_mode: $next_mode,
      next_reason: (if $next_mode == "enforcing" then "max_iterations" else "learning" end),
      endpoints: 10}' > "$STUB_DIR/orch/$1.json"
}

# run_orchestrator RUN_ID ATTEMPT: the orchestrator as the runner workflow
# runs it, in run RUN_ID, attempt ATTEMPT.
run_orchestrator() {
  env PATH="$CASE_DIR/bin:$PATH" STUB_DIR="$STUB_DIR" GITHUB_REPOSITORY="$REPO" GITHUB_REF_NAME="$BRANCH" \
    GITHUB_RUN_ID="$1" GITHUB_RUN_ATTEMPT="$2" GITHUB_STEP_SUMMARY="$CASE_DIR/summary.md" \
    AW_TEST_RESULTS_DIR="$CASE_DIR/results" bash "$ROOT/tests/test_auto_whitelist_feature.sh" > "$CASE_DIR/orchestrator.out" 2>&1
}

GIST_ROW='{"protocol": "TCP", "dst_domain": "gist.githubusercontent.com", "dst_ip": "185.199.110.133", "dst_port": 443, "process": "curl", "as_number": 54113, "as_owner": "FASTLY"}'
BLOB_ROW='{"protocol": "TCP", "dst_domain": "productionresultssa01.blob.core.windows.net", "dst_ip": "20.60.1.1", "dst_port": 443, "process": "Runner.Worker", "as_number": 8075, "as_owner": "MICROSOFT-CORP-MSN-AS-BLOCK"}'
DNS_ROW='{"protocol": "UDP", "dst_ip": "1.1.1.1", "dst_port": 53, "as_number": 13335, "as_owner": "CLOUDFLARENET"}'

# Table rows of the summary that name the gist.
summary_gist_rows() { grep -c '^| .*gist\.githubusercontent\.com' "$CASE_DIR/summary.md"; }
summary_iteration_rows() { grep -c '^| [0-9][0-9]* | \[' "$CASE_DIR/summary.md"; }

# Each run of the orchestrator passes every iteration a pool of its own,
# named after the run and its attempt, and reads the iterations' records
# from that pool only: an iteration that outlives a cancelled run writes a
# pool no later run reads. The feature workflow hands the pool to the action.
# The pool names earlier versions shared are cleaned first, and this run's
# pool after it passed.
scenario_lifecycle_pool_per_run() {
  begin lifecycle_pool_per_run
  local feature="$ROOT/.github/workflows/test_auto_whitelist_feature.yml" pool
  check "the feature workflow takes a pool" eq "$(grep -cE '^      pool:$' "$feature")" 1
  check "and hands it to the action" eq "$(grep -cF "auto_whitelist_artifact_name: \${{ inputs.pool || format('test-auto-whitelist-feature-{0}', github.ref_name) }}" "$feature")" 1

  make_orchestrator_stubs
  pool="test-auto-whitelist-feature-$BRANCH-777-2"
  orch_iteration 1 learning first_run learning learning
  orch_iteration 2 learning learning learning enforcing
  orch_iteration 3 enforcing max_iterations violation enforcing "[$GIST_ROW]"
  echo 21 > "$STUB_DIR/pool_ids/test-auto-whitelist-feature-$BRANCH-linux-x64"
  run_orchestrator 777 2
  check "the test passes" eq "$?" 0
  check "three iterations dispatched" eq "$(grep -c . "$STUB_DIR/dispatched.log")" 3
  check "each with this run's pool" eq "$(grep -cx "[0-9] $pool" "$STUB_DIR/dispatched.log")" 3
  check "the records are read from this run's pool" eq "$(grep -c "run download .* --name $pool-linux-x64 " "$STUB_DIR/calls.log")" 3
  check "the shared pool's artifact is deleted first" eq "$(sed -n 1p "$STUB_DIR/deleted.log")" 21
  check "this run's pool after the pass" eq "$(sed -n '2,$p' "$STUB_DIR/deleted.log" | tr '\n' ' ')" "101 102 103 "

  new_case lifecycle_pool_per_run-attempt-1
  make_orchestrator_stubs
  orch_iteration 1 learning first_run learning enforcing
  orch_iteration 2 enforcing max_iterations violation enforcing "[$GIST_ROW]"
  run_orchestrator 777 1
  check "attempt 1: the test passes" eq "$?" 0
  check "attempt 1: a pool of its own" eq "$(grep -cx "[0-9] test-auto-whitelist-feature-$BRANCH-777-1" "$STUB_DIR/dispatched.log")" 2

  new_case lifecycle_pool_per_run-other-run
  make_orchestrator_stubs
  orch_iteration 1 learning first_run learning enforcing
  orch_iteration 2 enforcing max_iterations violation enforcing "[$GIST_ROW]"
  run_orchestrator 778 1
  check "another run: a pool of its own" eq "$(grep -cx "[0-9] test-auto-whitelist-feature-$BRANCH-778-1" "$STUB_DIR/dispatched.log")" 2
  finish_case lifecycle_pool_per_run
}

# The job summary: the iterations, why the enforcing run enforced (stable or
# max_iterations), and the sessions outside the whitelist in that run other
# than the gist fetch. It reports; the test's result is decided by the same
# assertions as before.
scenario_lifecycle_summary_reports_enforcement() {
  begin lifecycle_summary_reports_enforcement
  make_orchestrator_stubs
  orch_iteration 1 learning first_run learning learning
  orch_iteration 2 learning learning learning enforcing
  orch_iteration 3 enforcing max_iterations violation enforcing "[$GIST_ROW, $BLOB_ROW, $DNS_ROW]"
  run_orchestrator 777 1
  check "max_iterations: the test passes" eq "$?" 0
  check "max_iterations: passed" file_has_text "$CASE_DIR/summary.md" "### Auto-whitelist lifecycle: passed"
  check "max_iterations: one row per iteration" eq "$(summary_iteration_rows)" 3
  check "max_iterations: why it enforced" file_has_text "$CASE_DIR/summary.md" \
    "Enforcement started: **max_iterations: the learning budget ran out before the whitelist settled**."
  check "max_iterations: how many others" file_has_text "$CASE_DIR/summary.md" \
    "Outside the whitelist in the enforcing run, other than the gist fetch: **2**."
  check "max_iterations: a named one" file_has_text "$CASE_DIR/summary.md" \
    "| TCP | productionresultssa01.blob.core.windows.net | 20.60.1.1:443 | Runner.Worker | AS8075 MICROSOFT-CORP-MSN-AS-BLOCK |"
  check "max_iterations: an unnamed one" file_has_text "$CASE_DIR/summary.md" "| UDP | (no name) | 1.1.1.1:53 | ? | AS13335 CLOUDFLARENET |"
  check "max_iterations: not the gist" eq "$(summary_gist_rows)" 0
  check "max_iterations: the log says it too" file_has_text "$CASE_DIR/orchestrator.out" \
    "Outside the whitelist in the enforcing run, other than the gist fetch: 2"

  new_case lifecycle_summary_reports_enforcement-stable
  make_orchestrator_stubs
  orch_iteration 1 learning first_run learning learning
  orch_iteration 2 learning learning learning enforcing
  orch_iteration 3 enforcing stable violation enforcing "[$GIST_ROW]"
  run_orchestrator 777 1
  check "stable: the test passes" eq "$?" 0
  check "stable: why it enforced" file_has_text "$CASE_DIR/summary.md" \
    "Enforcement started: **stable: 2 consecutive learning runs saw nothing new**."
  check "stable: no other session" file_has_text "$CASE_DIR/summary.md" \
    "Outside the whitelist in the enforcing run, other than the gist fetch: none."

  # Many other sessions: the first 50 rows, and the rest counted.
  new_case lifecycle_summary_reports_enforcement-many
  make_orchestrator_stubs
  orch_iteration 1 learning first_run learning enforcing
  orch_iteration 2 enforcing max_iterations violation enforcing \
    "$(jq -nc --argjson gist "$GIST_ROW" '[$gist] + [range(60) | {protocol: "TCP", dst_domain: "h\(.).example.com", dst_ip: "192.0.2.1", dst_port: 443}]')"
  run_orchestrator 777 1
  check "many: the test passes" eq "$?" 0
  check "many: the count" file_has_text "$CASE_DIR/summary.md" "other than the gist fetch: **60**."
  check "many: 50 rows" eq "$(grep -c '^| TCP | h[0-9]*\.example\.com' "$CASE_DIR/summary.md")" 50
  check "many: the rest counted" file_has_text "$CASE_DIR/summary.md" "... and 10 more"
  finish_case lifecycle_summary_reports_enforcement
}

# The assertions are those of before; a failed test reports why in the
# summary, with the enforcing run's other sessions when it had one.
scenario_lifecycle_assertions_unchanged() {
  begin lifecycle_assertions_unchanged
  # The enforcing iteration failed its own assertions (the gist fetch not
  # reported): the test fails, and the summary still lists that run's
  # sessions.
  make_orchestrator_stubs
  orch_iteration 1 learning first_run learning enforcing
  orch_iteration 2 enforcing max_iterations violation enforcing "[$BLOB_ROW]"
  echo failure > "$STUB_DIR/orch/2.conclusion"
  run_orchestrator 777 1
  check "a failed iteration: the test fails" eq "$?" 1
  check "a failed iteration: it says so" file_has_text "$CASE_DIR/orchestrator.out" "Iteration 2 failed its own assertions (run 102)"
  check "a failed iteration: FAILED" file_has_text "$CASE_DIR/summary.md" "### Auto-whitelist lifecycle: FAILED"
  check "a failed iteration: with the reason" file_has_text "$CASE_DIR/summary.md" "Iteration 2 failed its own assertions (run 102)"
  check "a failed iteration: its other sessions" file_has_text "$CASE_DIR/summary.md" "other than the gist fetch: **1**."

  # A state fed from elsewhere (the record says another iteration).
  new_case lifecycle_assertions_unchanged-chain
  make_orchestrator_stubs
  orch_iteration 1 learning first_run learning learning "[]" 2
  run_orchestrator 777 1
  check "a broken chain: the test fails" eq "$?" 1
  check "a broken chain: it says so" file_has_text "$CASE_DIR/summary.md" \
    "Iteration 1: the saved state says iteration 2; the state chain was broken or fed from elsewhere"
  check "a broken chain: no enforcing run is reported" file_lacks "$CASE_DIR/summary.md" "Enforcement started"

  # A mode other than the one saved for it.
  new_case lifecycle_assertions_unchanged-mode
  make_orchestrator_stubs
  orch_iteration 1 learning first_run learning learning
  orch_iteration 2 enforcing max_iterations violation enforcing "[$GIST_ROW]"
  run_orchestrator 777 1
  check "a mode not saved: the test fails" eq "$?" 1
  check "a mode not saved: it says so" file_has_text "$CASE_DIR/orchestrator.out" \
    "Iteration 2 started enforcing, but iteration 1 saved learning for it"

  # No enforcing run within the budget.
  new_case lifecycle_assertions_unchanged-budget
  make_orchestrator_stubs
  local i
  for i in 1 2 3 4 5 6 7 8 9; do orch_iteration "$i" learning learning learning learning; done
  run_orchestrator 777 1
  check "no enforcing run: the test fails" eq "$?" 1
  check "no enforcing run: it says so" file_has_text "$CASE_DIR/summary.md" "No enforcing iteration within 9 runs"
  check "no enforcing run: nine rows" eq "$(summary_iteration_rows)" 9
  check "no enforcing run: the pool is kept" no_file "$STUB_DIR/deleted.log"
  finish_case lifecycle_assertions_unchanged
}

# The summary reports and decides nothing: when it cannot be written (the
# summary path is a directory), a test that passed still passes and one that
# failed still fails, with the same exit status.
scenario_lifecycle_summary_cannot_change_the_result() {
  begin lifecycle_summary_cannot_change_the_result
  make_orchestrator_stubs
  mkdir -p "$CASE_DIR/summary.md"
  orch_iteration 1 learning first_run learning enforcing
  orch_iteration 2 enforcing max_iterations violation enforcing "[$GIST_ROW, $BLOB_ROW]"
  run_orchestrator 777 1
  check "unwritable summary, a pass: the test passes" eq "$?" 0
  check "unwritable summary, a pass: it says so" file_has_text "$CASE_DIR/orchestrator.out" "TEST PASSED"

  new_case lifecycle_summary_cannot_change_the_result-failed
  make_orchestrator_stubs
  mkdir -p "$CASE_DIR/summary.md"
  orch_iteration 1 learning first_run learning enforcing
  orch_iteration 2 enforcing max_iterations violation enforcing "[$BLOB_ROW]"
  echo failure > "$STUB_DIR/orch/2.conclusion"
  run_orchestrator 777 1
  check "unwritable summary, a failure: the test fails" eq "$?" 1
  check "unwritable summary, a failure: it says why" file_has_text "$CASE_DIR/orchestrator.out" "Iteration 2 failed its own assertions (run 102)"
  finish_case lifecycle_summary_cannot_change_the_result
}

# The orchestrator reads and deletes artifacts by their exact name: the name
# is encoded in the query (a "#" or "&" of a branch name would cut or extend
# it), and an artifact of another name in the answer is left alone. The pool
# it passes holds only the characters the feature workflow accepts.
scenario_lifecycle_names_are_exact() {
  begin lifecycle_names_are_exact
  local BRANCH='fix#1&b/x' pool legacy
  pool="test-auto-whitelist-feature-fix-1-b-x-778-1"
  legacy="test-auto-whitelist-feature-fix#1&b/x-linux-x64"
  make_orchestrator_stubs
  touch "$STUB_DIR/other_names"
  orch_iteration 1 learning first_run learning enforcing
  orch_iteration 2 enforcing max_iterations violation enforcing "[$GIST_ROW]"
  echo 31 > "$STUB_DIR/pool_ids/${legacy//\//_}"
  run_orchestrator 778 1
  check "the test passes" eq "$?" 0
  check "the pool holds only letters, digits, '.', '_' and '-'" eq "$(grep -cx "[0-9] $pool" "$STUB_DIR/dispatched.log")" 2
  check "the shared pool's name is encoded in the query" file_has_text "$STUB_DIR/calls.log" \
    "actions/artifacts?name=test-auto-whitelist-feature-fix%231%26b%2Fx-linux-x64&per_page=100"
  check "no query carries the name as it is" file_lacks "$STUB_DIR/calls.log" "name=test-auto-whitelist-feature-fix#"
  check "the shared pool's artifact is deleted" eq "$(sed -n 1p "$STUB_DIR/deleted.log")" 31
  check "this run's artifacts are deleted after the pass" eq "$(sed -n '2,$p' "$STUB_DIR/deleted.log" | tr '\n' ' ')" "101 102 "
  check "an artifact of another name is never deleted" file_lacks "$STUB_DIR/deleted.log" "^999$"
  finish_case lifecycle_names_are_exact
}

# A listing of the artifacts the API refuses stops the test before anything
# is dispatched: the cleanup is not skipped in silence.
scenario_lifecycle_listing_error_stops_the_test() {
  begin lifecycle_listing_error_stops_the_test
  make_orchestrator_stubs
  touch "$STUB_DIR/list_fails"
  orch_iteration 1 learning first_run learning enforcing
  run_orchestrator 779 1
  check "the test fails" eq "$?" 1
  check "it says why" file_has_text "$CASE_DIR/orchestrator.out" "Could not list artifacts named"
  check "nothing is dispatched" no_file "$STUB_DIR/dispatched.log"
  finish_case lifecycle_listing_error_stops_the_test
}

# workflow_step_body FILE NAME: the script of the step NAME of a workflow's
# job, as the runner gets it (without its indentation).
workflow_step_body() {
  awk -v name="$2" '
    { line = $0; sub(/\r$/, "", line) }
    line ~ /^      - name: / { if (inside) exit; inside = (line == "      - name: " name); next }
    inside && body && line ~ /[^[:space:]]/ && line !~ /^          / { exit }
    inside && body { sub(/^          /, "", line); print line }
    inside && line ~ /^        run: \|$/ { body = 1 }
  ' "$1"
}

# The feature workflow takes a pool of letters, digits, ".", "_" and "-"
# only, or none, and checks it before any step reads it.
scenario_feature_workflow_checks_the_pool() {
  begin feature_workflow_checks_the_pool
  local feature="$ROOT/.github/workflows/test_auto_whitelist_feature.yml" pool rc
  workflow_step_body "$feature" "Check the pool input" > "$CASE_DIR/check_pool.sh"
  check "the step has a body" between "$(grep -c . "$CASE_DIR/check_pool.sh")" 3 20
  check "it is the job's first step" eq "$(grep -m1 -E '^      - name: ' "$feature")" "      - name: Check the pool input"
  check "it reads the input" eq "$(grep -cF "          POOL: \${{ inputs.pool }}" "$feature")" 1
  for pool in "" "test-auto-whitelist-feature-main-777-2" "test-auto-whitelist-feature-fix-1-b-x-local-20261208120000-1"; do
    env POOL="$pool" bash "$CASE_DIR/check_pool.sh" > "$CASE_DIR/check_pool.out" 2>&1
    rc=$?
    check "'$pool' is accepted" eq "$rc" 0
  done
  for pool in "a/b" "a b" "a#b" 'a;b' "\$(id)" "a"$'\n'"b" "a"$'\n' "::warning::x"; do
    env POOL="$pool" bash "$CASE_DIR/check_pool.sh" > "$CASE_DIR/check_pool.out" 2>&1
    rc=$?
    check "'${pool//$'\n'/\\n}' is refused" eq "$rc" 1
    check "'${pool//$'\n'/\\n}' is refused with one error line" eq "$(grep -c . "$CASE_DIR/check_pool.out")" 1
    check "'${pool//$'\n'/\\n}': the error does not repeat the value" file_has_text "$CASE_DIR/check_pool.out" \
      "::error::The pool input may hold only letters, digits, '.', '_' and '-'."
  done
  finish_case feature_workflow_checks_the_pool
}

# The feature workflow's scripts take no ${{ }} expression: the inputs, the
# branch and the step results reach them through the step's env. The job's
# name keeps its expression (a display name, not a script, and the env
# context is not available there).
scenario_feature_workflow_runs_take_no_inline_expressions() {
  begin feature_workflow_runs_take_no_inline_expressions
  local feature="$ROOT/.github/workflows/test_auto_whitelist_feature.yml"
  check "the scripts take no expression" eq "$(awk '
    { line = $0; sub(/\r$/, "", line) }
    inrun { match(line, /^ */); if (line ~ /[^[:space:]]/ && RLENGTH <= ind) inrun = 0 }
    inrun && index(line, "${{") { n++ }
    line ~ /^ *run: [|>]-?$/ { match(line, /^ */); ind = RLENGTH; inrun = 1; next }
    line ~ /^ *run: / && index(line, "${{") { n++ }
    END { print n + 0 }
  ' "$feature")" 0
  check "the scripts are found" eq "$(grep -cE '^ +run: \|$' "$feature")" 6
  check "the iteration reaches two steps through env" eq "$(grep -cF "ITERATION: \${{ inputs.iteration }}" "$feature")" 2
  check "the branch through env" eq "$(grep -cF "BRANCH: \${{ github.ref_name }}" "$feature")" 1
  check "the mode through env" eq "$(grep -cF "MODE: \${{ steps.mode.outputs.mode }}" "$feature")" 1
  check "the dump outcome through env" eq "$(grep -cF "DUMP_OUTCOME: \${{ steps.dump_sessions.outcome }}" "$feature")" 1
  workflow_step_body "$feature" '"Show iteration info"' > "$CASE_DIR/show_info.sh"
  env ITERATION=3 BRANCH=fix-1 RUN_ID=777 POOL=p bash "$CASE_DIR/show_info.sh" > "$CASE_DIR/show_info.out" 2>&1
  check "the info step shows the iteration" file_has_text "$CASE_DIR/show_info.out" "  AUTO-WHITELIST TEST - ITERATION 3"
  check "and the branch" file_has_text "$CASE_DIR/show_info.out" "  Branch: fix-1"
  check "and the run" file_has_text "$CASE_DIR/show_info.out" "  Run ID: 777"
  check "the traffic step reads the iteration from env" eq "$(workflow_step_body "$feature" '"Generate test traffic"' | grep -cxF "iteration=\"\$ITERATION\"")" 1
  workflow_step_body "$feature" '"Assert iteration outcome"' > "$CASE_DIR/assert.sh"
  check "the assertion reads the mode from env" eq "$(grep -cxF "mode=\"\$MODE\"" "$CASE_DIR/assert.sh")" 1
  check "and the dump outcome" eq "$(grep -cxF "dump_outcome=\"\$DUMP_OUTCOME\"" "$CASE_DIR/assert.sh")" 1
  finish_case feature_workflow_runs_take_no_inline_expressions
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

# A learning run whose learned whitelist no longer allows an endpoint of the
# stored one is not stable, though the check saw nothing new and the learning
# call added nothing: the runs counted before it were counted on a whitelist
# that allowed the endpoint.
scenario_learning_run_that_removed_is_not_stable() {
  begin learning_run_that_removed_is_not_stable
  one_eligible 4 2
  run_step setup
  echo '["raw.githubusercontent.com"]' > "$STUB_DIR/augment_remove.json"
  run_step teardown
  check "teardown succeeds" eq "$?" 0
  check "the check saw nothing new" eq "$(jqf '.non_conforming | length' auto_whitelist_verdict.json)" 0
  check "the learning call added nothing" eq "$(jqf '.added | length' auto_whitelist_verdict.json)" 0
  check "one stored endpoint removed" eq "$(jqf '.removed_count' auto_whitelist_verdict.json)" 1
  check "the run is not stable" eq "$(jqf '.run_stable' auto_whitelist_verdict.json)" false
  check "the count restarts" eq "$(jqf '"\(.stable_count)/\(.mode)/\(.last_removed_count)"' auto_whitelist_state.json)" "0/learning/1"
  check "the learned whitelist is kept" eq "$(jqf '[.whitelists[0].endpoints[].domain] | join(",")' auto_whitelist.json)" "api.github.com"
  check "logged" file_has "$CASE_DIR/teardown.out" "no longer allows: 1. This run is not counted as stable."
  finish_case learning_run_that_removed_is_not_stable
}

# The threshold weighs what a run added, never what it removed: a run that
# adds one endpoint of two (50 %) under a 50 % threshold is stable, and is not
# when it also removed one.
scenario_removal_is_not_weighed_against_the_threshold() {
  begin removal_is_not_weighed_against_the_threshold
  local variant remove expected stable removed
  for variant in "none true 3 0" "raw.githubusercontent.com false 0 1"; do
    read -r remove expected stable removed <<< "$variant"
    new_case "removal_is_not_weighed_against_the_threshold-$remove"
    one_eligible 4 2
    run_step setup "AW_THRESHOLD=50"
    echo '[{"domain": "late.example.com", "port": 443, "protocol": "TCP"}]' > "$STUB_DIR/augment_added.json"
    if [[ "$remove" != "none" ]]; then
      jq -n --arg r "$remove" '[$r]' > "$STUB_DIR/augment_remove.json"
    fi
    run_step teardown
    check "$remove: teardown succeeds" eq "$?" 0
    check "$remove: removed $removed" eq "$(jqf '.removed_count' auto_whitelist_verdict.json)" "$removed"
    check "$remove: stable is $expected" eq "$(jqf '.run_stable' auto_whitelist_verdict.json)" "$expected"
    check "$remove: stable count $stable" eq "$(jqf '.stable_count' auto_whitelist_state.json)" "$stable"
  done
  finish_case removal_is_not_weighed_against_the_threshold
}

# A learned whitelist that only widens what the stored one allowed (another
# port on a stored name, a stored name taken into a family, another address,
# a family's span widened, a digit family taken into a `<chars>` one) removes
# nothing: the run is counted as before. One that narrows an endpoint (a port,
# the protocol, a process binding, a family too narrow for the name, a lost
# address, unresolved_only set, another network, an address in place of a
# network, a name of two labels under a one-label family, a family's span
# narrowed, a `<chars>` family in digits) removes it. A row's sixth field,
# when present, is the stored list's endpoints in place of the default two.
scenario_learning_run_that_only_widens_removes_nothing() {
  begin learning_run_that_only_widens_removes_nothing
  local variant case_name replace expected stable removed stored
  while IFS='|' read -r case_name replace expected stable removed stored; do
    new_case "learning_run_that_only_widens_removes_nothing-$case_name"
    add_artifact 501 8001 "2026-09-28T10:00:00Z" "$BRANCH" false
    add_run 8001 workflow_dispatch "$WORKFLOW" "$BRANCH"
    add_download 8001 4 2 2 api.github.com productionresultssa19.blob.core.windows.net
    if [[ -n "$stored" ]]; then
      jq --argjson stored "$stored" '.whitelists[0].endpoints = $stored' "$STUB_DIR/downloads/8001/$ARTIFACT/auto_whitelist.json" > "$STUB_DIR/wl.tmp"
    else
      jq '.whitelists[0].endpoints[1].ip = "192.0.2.19"' "$STUB_DIR/downloads/8001/$ARTIFACT/auto_whitelist.json" > "$STUB_DIR/wl.tmp"
    fi
    mv "$STUB_DIR/wl.tmp" "$STUB_DIR/downloads/8001/$ARTIFACT/auto_whitelist.json"
    run_step setup
    printf '%s\n' "$replace" > "$STUB_DIR/augment_replace.json"
    run_step teardown
    check "$case_name: teardown succeeds" eq "$?" 0
    check "$case_name: removed $removed" eq "$(jqf '.removed_count' auto_whitelist_verdict.json)" "$removed"
    check "$case_name: stable is $expected" eq "$(jqf '.run_stable' auto_whitelist_verdict.json)" "$expected"
    check "$case_name: stable count $stable" eq "$(jqf '.stable_count' auto_whitelist_state.json)" "$stable"
  done <<'CASES'
widened|[{"domain":"api.github.com","ports":[80,443],"protocol":"TCP"},{"domain":"productionresultssa<digits:1-2>.blob.core.windows.net","port":443,"protocol":"TCP","ips":["192.0.2.19","192.0.2.20"],"description":"Learned family"}]|true|3|0
port_narrowed|[{"domain":"api.github.com","port":80,"protocol":"TCP"},{"domain":"productionresultssa19.blob.core.windows.net","port":443,"protocol":"TCP","ip":"192.0.2.19"}]|false|0|1
protocol_changed|[{"domain":"api.github.com","port":443,"protocol":"UDP"},{"domain":"productionresultssa19.blob.core.windows.net","port":443,"protocol":"TCP","ip":"192.0.2.19"}]|false|0|1
process_bound|[{"domain":"api.github.com","port":443,"protocol":"TCP","process":"curl"},{"domain":"productionresultssa19.blob.core.windows.net","port":443,"protocol":"TCP","ip":"192.0.2.19"}]|false|0|1
family_too_narrow|[{"domain":"api.github.com","port":443,"protocol":"TCP"},{"domain":"productionresultssa<digits:1-1>.blob.core.windows.net","port":443,"protocol":"TCP","ip":"192.0.2.19"}]|false|0|1
address_lost|[{"domain":"api.github.com","port":443,"protocol":"TCP"},{"domain":"productionresultssa<digits:1-2>.blob.core.windows.net","port":443,"protocol":"TCP"}]|false|0|1
description_changed|[{"domain":"api.github.com","port":443,"protocol":"TCP","description":"edited"},{"domain":"productionresultssa19.blob.core.windows.net","port":443,"protocol":"TCP","ip":"192.0.2.19","description":"edited"}]|true|3|0
network_unchanged|[{"port":443,"protocol":"TCP","as_number":64510,"as_owner":"EXAMPLE-HOSTING","as_country":"US"}]|true|3|0|[{"port":443,"protocol":"TCP","as_number":64510,"as_owner":"EXAMPLE-HOSTING","as_country":"US"}]
network_owner_case|[{"port":443,"protocol":"TCP","as_number":64510,"as_owner":"example-hosting","as_country":"us"}]|true|3|0|[{"port":443,"protocol":"TCP","as_number":64510,"as_owner":"EXAMPLE-HOSTING","as_country":"US"}]
network_widened_ports|[{"ports":[443,8443],"protocol":"TCP","as_number":64510,"as_owner":"EXAMPLE-HOSTING","as_country":"US"}]|true|3|0|[{"port":443,"protocol":"TCP","as_number":64510,"as_owner":"EXAMPLE-HOSTING","as_country":"US"}]
network_as_number_changed|[{"port":443,"protocol":"TCP","as_number":64511,"as_owner":"EXAMPLE-HOSTING","as_country":"US"}]|false|0|1|[{"port":443,"protocol":"TCP","as_number":64510,"as_owner":"EXAMPLE-HOSTING","as_country":"US"}]
network_owner_changed|[{"port":443,"protocol":"TCP","as_number":64510,"as_owner":"OTHER-HOSTING","as_country":"US"}]|false|0|1|[{"port":443,"protocol":"TCP","as_number":64510,"as_owner":"EXAMPLE-HOSTING","as_country":"US"}]
network_country_changed|[{"port":443,"protocol":"TCP","as_number":64510,"as_owner":"EXAMPLE-HOSTING","as_country":"FR"}]|false|0|1|[{"port":443,"protocol":"TCP","as_number":64510,"as_owner":"EXAMPLE-HOSTING","as_country":"US"}]
network_to_an_address|[{"port":443,"protocol":"TCP","as_number":64510,"as_owner":"EXAMPLE-HOSTING","as_country":"US","ip":"198.51.100.9"}]|false|0|1|[{"port":443,"protocol":"TCP","as_number":64510,"as_owner":"EXAMPLE-HOSTING","as_country":"US"}]
network_unresolved_only_set|[{"port":443,"protocol":"TCP","as_number":64510,"as_owner":"EXAMPLE-HOSTING","as_country":"US","unresolved_only":true}]|false|0|1|[{"port":443,"protocol":"TCP","as_number":64510,"as_owner":"EXAMPLE-HOSTING","as_country":"US"}]
unresolved_only_kept|[{"ports":[443,8443],"protocol":"TCP","as_number":64510,"as_owner":"EXAMPLE-HOSTING","as_country":"US","unresolved_only":true}]|true|3|0|[{"port":443,"protocol":"TCP","as_number":64510,"as_owner":"EXAMPLE-HOSTING","as_country":"US","unresolved_only":true}]
chars_takes_a_label|[{"domain":"node-<chars>.example.com","port":443,"protocol":"TCP"}]|true|3|0|[{"domain":"node-a1.example.com","port":443,"protocol":"TCP"}]
chars_does_not_cross_a_dot|[{"domain":"node-<chars>.example.com","port":443,"protocol":"TCP"}]|false|0|1|[{"domain":"node-a.b.example.com","port":443,"protocol":"TCP"}]
chars_family_regrown|[{"domain":"backend-<chars>-prod.example.com","port":443,"protocol":"TCP"}]|true|3|0|[{"domain":"backend-<chars>e-prod.example.com","port":443,"protocol":"TCP"}]
chars_family_one_label_deeper|[{"domain":"node-<chars>.example.com","port":443,"protocol":"TCP"}]|false|0|1|[{"domain":"node-<chars>.a.example.com","port":443,"protocol":"TCP"}]
digit_span_widened|[{"domain":"store<digits:1-3>.example.com","port":443,"protocol":"TCP"}]|true|3|0|[{"domain":"store<digits:1-2>.example.com","port":443,"protocol":"TCP"}]
digit_span_narrowed|[{"domain":"store<digits:1-2>.example.com","port":443,"protocol":"TCP"}]|false|0|1|[{"domain":"store<digits:1-3>.example.com","port":443,"protocol":"TCP"}]
digits_to_chars|[{"domain":"results<chars>.example.com","port":443,"protocol":"TCP"}]|true|3|0|[{"domain":"results<digits:1-2>.example.com","port":443,"protocol":"TCP"}]
chars_to_digits|[{"domain":"results<digits:1-2>.example.com","port":443,"protocol":"TCP"}]|false|0|1|[{"domain":"results<chars>.example.com","port":443,"protocol":"TCP"}]
CASES
  finish_case learning_run_that_only_widens_removes_nothing
}

# Review: an entry for a network (no name, no address) allows every address
# in it. The learner's factorizing merges it with an address entry learned in
# the same network on another port (its key holds the AS fields, not whether
# the entry holds addresses), and the merged entry allows that address only:
# the stored entry is narrowed, and the run must not count as stable. The
# unchanged row is the control.
scenario_review_hf_network_entry_narrowed_to_an_address_removes() {
  begin review_hf_network_entry_narrowed_to_an_address_removes
  local case_name replace expected stable removed
  while IFS='|' read -r case_name replace expected stable removed; do
    new_case "review_hf_network_entry_narrowed_to_an_address_removes-$case_name"
    add_artifact 501 8001 "2026-09-28T10:00:00Z" "$BRANCH" false
    add_run 8001 workflow_dispatch "$WORKFLOW" "$BRANCH"
    add_download 8001 4 2 2 api.github.com
    jq '.whitelists[0].endpoints += [{"as_number": 64510, "as_owner": "EXAMPLE-HOSTING", "as_country": "US", "port": 443, "protocol": "TCP"}]' \
      "$STUB_DIR/downloads/8001/$ARTIFACT/auto_whitelist.json" > "$STUB_DIR/wl.tmp" &&
      mv "$STUB_DIR/wl.tmp" "$STUB_DIR/downloads/8001/$ARTIFACT/auto_whitelist.json"
    run_step setup
    printf '%s\n' "$replace" > "$STUB_DIR/augment_replace.json"
    run_step teardown
    check "$case_name: teardown succeeds" eq "$?" 0
    check "$case_name: removed $removed" eq "$(jqf '.removed_count' auto_whitelist_verdict.json)" "$removed"
    check "$case_name: stable is $expected" eq "$(jqf '.run_stable' auto_whitelist_verdict.json)" "$expected"
    check "$case_name: stable count $stable" eq "$(jqf '.stable_count' auto_whitelist_state.json)" "$stable"
  done <<'CASES'
unchanged|[{"domain":"api.github.com","port":443,"protocol":"TCP"},{"as_number":64510,"as_owner":"EXAMPLE-HOSTING","as_country":"US","port":443,"protocol":"TCP"}]|true|3|0
narrowed_to_address|[{"domain":"api.github.com","port":443,"protocol":"TCP"},{"as_number":64510,"as_owner":"EXAMPLE-HOSTING","as_country":"US","ports":[443,8443],"ip":"198.51.100.9","protocol":"TCP"}]|false|0|1
CASES
  finish_case review_hf_network_entry_narrowed_to_an_address_removes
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
  name_matches_recorded_as_reported
  name_matches_absent_is_null
  name_matches_change_no_result
  learning_settles
  learning_new_endpoint_resets
  max_iterations
  unsettled_keeps_learning_past_max_iterations
  unsettled_settles_after_max_iterations
  unsettled_input_is_checked
  promote_with_each_unsettled_value
  older_states_and_configs_load
  unsettled_input_reaches_the_setup
  names_reach_the_log_as_data
  unsettled_warning_says_what_the_runs_saw
  unsettled_record_counts_and_names
  unsettled_refused_and_unknown_setting
  recent_runs_travel_in_files
  every_logged_field_is_data
  error_texts_reach_the_log_as_data
  unsettled_warning_reads_uncounted_runs
  teardown_reads_recent_runs_from_the_config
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
  learning_run_that_removed_is_not_stable
  removal_is_not_weighed_against_the_threshold
  learning_run_that_only_widens_removes_nothing
  review_hf_network_entry_narrowed_to_an_address_removes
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
  sessions_gate_takes_the_job_scope
  sessions_gate_checks_the_whitelist_of_the_job
  log_filter_neutralizes_commands_only
  log_filter_writes_the_same_under_mawk
  log_filter_writes_each_line_at_once
  posture_output_reaches_the_log_through_the_filter
  steps_declare_the_inputs_they_read
  install_state_is_read_by_every_bash
  findings_and_wait_steps_filter_only_the_log
  a_failed_case_shows_what_its_steps_printed
  https_wait_ends_when_a_private_clone_holds
  https_wait_of_a_public_repository_or_without_git
  access_wait_ends_in_time_and_says_why
  api_wait_holds_unless_the_https_wait_follows
  every_posture_command_reaches_the_log_through_the_filter
  file_events_step_fails_as_the_cli_does
  named_whitelist_replaced_by_custom_warns
  named_whitelist_replaced_in_a_later_call_warns
  check_whitelist_without_a_name_warns_for_learning_runs
  check_whitelist_without_any_whitelist_warns
  whitelist_replaced_one_line_never_fails
  whitelist_steps_have_their_env
  pool_shared_in_this_run_warns
  pool_not_shared_is_silent
  pool_collision_check_error_is_a_warning
  pool_collision_in_a_rerun_counts_this_attempt
  pool_collision_reads_the_exact_name_on_every_page
  pool_collision_unreadable_listing_is_a_warning
  teardown_step_has_the_token
  lifecycle_pool_per_run
  lifecycle_summary_reports_enforcement
  lifecycle_assertions_unchanged
  lifecycle_summary_cannot_change_the_result
  lifecycle_names_are_exact
  feature_workflow_checks_the_pool
  feature_workflow_runs_take_no_inline_expressions
  lifecycle_listing_error_stops_the_test
)

command -v jq >/dev/null 2>&1 || { echo "jq is required"; exit 2; }

if (($# > 0)); then
  SELECTED=("$@")
else
  SELECTED=("${ALL_SCENARIOS[@]}")
fi
for scenario in "${SELECTED[@]}"; do
  if ! declare -F "scenario_$scenario" >/dev/null; then
    echo "no scenario is named '$scenario' (the names are in ALL_SCENARIOS)"
    exit 2
  fi
done
for scenario in "${SELECTED[@]}"; do
  "scenario_$scenario"
done

echo ""
echo "$PASSED passed, $FAILED failed"
if ((FAILED > 0)); then
  printf '  failed: %s\n' "${FAILURES[@]}"
  exit 1
fi
