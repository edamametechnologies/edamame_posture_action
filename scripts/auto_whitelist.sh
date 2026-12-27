#!/usr/bin/env bash
# Auto-whitelist lifecycle of the EDAMAME Posture action.
#
#   setup     find this runner pool's whitelist artifact from a trusted earlier
#             run, download it, decide this run's mode from the state it was
#             saved with (learning or enforcing), and load it into the daemon
#   teardown  enforcing: check this job's egress traffic against the
#             whitelist, and learn nothing unless promote_exceptions asks for
#             it; learning: learn from this job's traffic and count the runs
#             that saw nothing new. Writes the next state.
#   finalize  fail the job on a whitelist violation, or when the check could
#             not certify anything (capture not running, daemon refusal)
#
# The run's mode is decided from the state BEFORE the run: a stable whitelist
# is enforced first, and a new endpoint fails the job instead of being
# learned. A whitelist that has not settled after auto_whitelist_max_iterations
# runs keeps learning and says so in every run (auto_whitelist_unsettled:
# learn, the default), or is enforced as it stands (enforce).
# promote_exceptions acts on enforcing runs only: a learning run learns
# whatever it says. The whitelist and its state travel in one artifact per runner pool,
# OS and architecture, taken only from runs of the same workflow, branch and
# repository (never a fork) with a trusted trigger. Any failure to list or
# download artifacts fails the job: only a listing that answered and holds no
# eligible artifact starts a new whitelist. The checks run against the
# whitelist file this job downloaded, not against whatever the daemon holds,
# and only on sessions active since this job's setup (a daemon on a
# persistent runner outlives jobs).
#
# Tools: bash, jq, gh, awk (log_filter.sh, beside this script), and the
# posture CLI in EDAMAME_POSTURE_CMD. No sort, unzip or bc: on Windows `sort`
# can resolve to sort.exe, and containers may lack unzip.

set -euo pipefail

# What the posture CLI prints reaches the job log through the action's shared
# filter (log_filter.sh).
LOG_FILTER="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/log_filter.sh"
readonly LOG_FILTER

# jq.exe on Windows ends lines with CR LF: strip the CR so values compare
# equal on every OS. pipefail keeps jq's exit status (jq -e).
jq() { command jq "$@" | tr -d '\r'; }

FORMAT=2
readonly FORMAT

# The session list the check reads keeps a session for about two hours after
# its last packet, whether or not it is in the whitelist, and a host past
# 100,000 sessions drops some earlier. A session of this job that ended more
# than two hours before the check may therefore be in no answer of the check.
SESSION_RETENTION_SECS=7200
readonly SESSION_RETENTION_SECS

# What the state keeps of the runs that learned (recent_runs), for the
# warning of a whitelist that has not settled: the last RECENT_RUNS_KEPT
# runs, each with its counts and at most RECENT_NAMES_KEPT of the endpoints
# it added. The warning names at most RECENT_NAMES_SHOWN of them.
RECENT_RUNS_KEPT=5
RECENT_NAMES_KEPT=20
RECENT_NAMES_SHOWN=10
readonly RECENT_RUNS_KEPT RECENT_NAMES_KEPT RECENT_NAMES_SHOWN

# jq definitions for recent_runs and for the names the log shows. A state
# written before the field existed has none, and a value that is not a list
# of runs reads as none: the field only informs the warning, so a malformed
# one never stops a run. Every text is stored on one line (a control
# character becomes "?") and cut to 200 characters.
#
# What the log prints from the daemon's answers and from a stored state is
# shown as text, never read by the runner as a workflow command ("::" at the
# start of a line, "##[" anywhere in it, %0A in a command's message):
# - log_safe is applied to every name, address, port, protocol, process,
#   owner, AS number and run id the log prints: every character but letters,
#   digits, space and . * _ : / < > , ( ) - becomes "?", and the text is cut
#   to 200 characters. It then cannot open "##[", end a line or carry a %
#   escape. field($default) is log_safe with $default for a missing or empty
#   value.
# - log_text is applied to an error text the daemon gave: control characters
#   and % become "?", and "##[" becomes "## [". The daemon's reasons are
#   sentences (apostrophes, semicolons, more than 200 characters), and they
#   are kept whole.
# - ":" stays in both (IPv6 addresses, ports), so no line the log prints
#   starts with one of these values, even an empty one: each line starts with
#   fixed text ("  - ", "  iteration", "Result:", "::warning::auto_whitelist:").
#
# endpoint_label names an endpoint of the whitelist file as the log shows it
# ("TCP api.github.com:443"). The $ names in it are jq variables, not shell ones.
# shellcheck disable=SC2016
RECENT_RUNS_JQ='
  def one_line: tostring | gsub("[[:cntrl:]]"; "?") | .[0:200];
  def log_safe: tostring | gsub("[^A-Za-z0-9 .*_:/<>,()-]"; "?") | .[0:200];
  def field($default): if . == null or . == "" then $default else log_safe end;
  def log_text: tostring | gsub("[[:cntrl:]]"; "?") | gsub("%"; "?") | gsub("##\\["; "## [");
  def count: if type == "number" and . >= 0 then floor else null end;
  def last_of($n): .[(length - $n | if . < 0 then 0 else . end):];
  def recent_runs($max_runs; $max_names):
    if type == "array" then
      [ .[] | objects
        | {iteration: (.iteration | count), run_id: ((.run_id // "") | one_line),
           outside: (.outside | count), added: (.added | count), removed: (.removed | count),
           names: (if (.names | type) == "array" then [.names[] | one_line] | .[:$max_names] else [] end)} ]
      | last_of($max_runs)
    else [] end;
  def endpoint_label:
    if type != "object" then one_line
    else
      ([(.domain // empty), (if (.domains | type) == "array" then .domains[] else empty end)] | map(tostring) | join(",")) as $named
      | ([(.ip // empty), (if (.ips | type) == "array" then .ips[] else empty end)] | map(tostring) | join(",")) as $addressed
      | ((.protocol // "?") | tostring) + " "
        + (if $named != "" then $named
           elif $addressed != "" then $addressed
           else "AS\(.as_number // "?") (unnamed traffic)" end)
        + (if .port != null then ":\(.port)"
           elif (.ports | type) == "array" and (.ports | length) > 0 then
             ":" + (.ports | map(if type == "object" then "\(.start)-\(.end)" else tostring end) | join(","))
           else "" end)
      | one_line
    end;'
readonly RECENT_RUNS_JQ

WORK="${RUNNER_TEMP:?RUNNER_TEMP is not set}/edamame-auto-whitelist"
CONFIG="$WORK/auto_whitelist_config.json"
WHITELIST="$WORK/auto_whitelist.json"
STATE="$WORK/auto_whitelist_state.json"
VERDICT="$WORK/auto_whitelist_verdict.json"
ADDED="$WORK/auto_whitelist_added.json"
# recent_runs between the steps of a job (not uploaded): passed to jq as a
# file, since five runs of 20 names can pass what one argument may hold on
# Windows (32 K characters for a whole command line).
RECENT="$WORK/auto_whitelist_recent_runs.json"
NON_CONFORMING="$WORK/auto_whitelist_non_conforming.json"
CHECK_OUT="$WORK/auto_whitelist_check.json"
CHECK_RC=0

log() { printf '%s\n' "$*"; }
notice() { printf '::notice::%s\n' "$*"; }
warn() { printf '::warning::%s\n' "$*"; }
fail() {
  printf '::error::%s\n' "$*"
  exit 1
}

# Append KEY=VALUE to GITHUB_ENV (when running under Actions).
set_env() {
  if [[ -n "${GITHUB_ENV:-}" ]]; then
    printf '%s=%s\n' "$1" "$2" >> "$GITHUB_ENV"
  fi
}

summary() {
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    printf '%s\n' "$*" >> "$GITHUB_STEP_SUMMARY"
  fi
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

now_epoch() { date -u +%s; }

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

is_number() { [[ "$1" =~ ^[0-9]+([.][0-9]+)?$ ]]; }

is_integer() { [[ "$1" =~ ^[0-9]+$ ]]; }

# Seconds since the epoch: digits only, and few enough for shell arithmetic.
is_epoch() { [[ "$1" =~ ^[0-9]{1,12}$ ]]; }

# An RFC 3339 time in UTC, as the daemon writes one
# ("2026-12-06T08:41:07.123456Z").
is_utc_time() {
  local shape='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]+)?(Z|[+]00:00)$'
  [[ "$1" =~ $shape ]]
}

posture() {
  # EDAMAME_POSTURE_CMD may carry a prefix ("sudo -E /usr/bin/edamame_posture").
  # shellcheck disable=SC2086
  ${EDAMAME_POSTURE_CMD:?EDAMAME_POSTURE_CMD is not set} "$@"
}

# The artifact name for this runner pool, OS and architecture. The caller
# names the pool (its runs-on label); the OS and architecture are added so a
# pool label shared across operating systems can never mix their whitelists.
effective_artifact_name() {
  printf '%s-%s-%s' "${AW_ARTIFACT_NAME:?AW_ARTIFACT_NAME is not set}" \
    "$(lower "${RUNNER_OS:-unknown}")" "$(lower "${RUNNER_ARCH:-unknown}")"
}

current_branch() {
  if [[ -n "${GITHUB_HEAD_REF:-}" ]]; then
    printf '%s' "$GITHUB_HEAD_REF"
  else
    printf '%s' "${GITHUB_REF_NAME:-}"
  fi
}

# The workflow file of this run (".github/workflows/x.yml"), from
# GITHUB_WORKFLOW_REF ("owner/repo/.github/workflows/x.yml@refs/heads/main").
current_workflow_path() {
  local ref="${GITHUB_WORKFLOW_REF:-}"
  ref="${ref#"${GITHUB_REPOSITORY:-}"/}"
  printf '%s' "${ref%%@*}"
}

# Explain a failed gh call and stop. A failure to list or download is never
# read as "no previous whitelist": a whitelist that cannot be read is not
# replaced by a new one.
gh_failure() {
  local what="$1" errfile="$2"
  local detail
  detail=$(tr '\n' ' ' < "$errfile" | cut -c1-600)
  if grep -qi "IP allow list" "$errfile"; then
    if [[ "${AW_DISCONNECTED:-false}" == "true" ]]; then
      fail "auto_whitelist: $what was refused by the organization's IP allow list, and a disconnected daemon cannot get this runner allowed. Use connected mode (edamame_user, edamame_domain, edamame_pin) with wait_for_api: true, or run where the artifacts API is reachable. ($detail)"
    fi
    if [[ "${AW_WAIT_FOR_API:-false}" == "true" ]]; then
      fail "auto_whitelist: $what was refused by the organization's IP allow list, after waiting for EDAMAME Hub to allow this runner. ($detail)"
    fi
    fail "auto_whitelist: $what was refused by the organization's IP allow list. Set wait_for_api: true so the job waits until EDAMAME Hub has allowed this runner. ($detail)"
  fi
  fail "auto_whitelist: $what failed, so the previous whitelist cannot be read; not starting a new one in its place. ($detail)"
}

# ---------------------------------------------------------------------------
# setup
# ---------------------------------------------------------------------------

# Events whose runs may feed a whitelist: they run the repository's own code.
# pull_request runs (the PR's code) feed only other pull_request runs of the
# same branch; pull_request_target, workflow_run, issue_comment and the like
# never feed one.
trusted_event() {
  local event="$1" current="$2"
  case "$event" in
    push | workflow_dispatch | schedule | merge_group | release | repository_dispatch) return 0 ;;
    pull_request) [[ "$current" == "pull_request" ]] ;;
    *) return 1 ;;
  esac
}

# With wait_for_api and a connected daemon, wait until the artifacts API
# answers this runner. The organization's IP allow list guards it even in a
# public repository, where wait_for_api's probe of the repository answers at
# once, and EDAMAME Hub allows a newly connected runner a minute or two later.
# Same budget as wait_for_api: 20 attempts, a minute apart. Any other answer
# ends the wait; select_artifact then reports it.
wait_for_artifacts_api() {
  local errfile="$WORK/gh_wait_error.txt" attempt
  local attempts="${AW_ALLOW_LIST_ATTEMPTS:-20}" interval="${AW_ALLOW_LIST_INTERVAL:-60}"
  if [[ "${AW_WAIT_FOR_API:-false}" != "true" || "${AW_DISCONNECTED:-false}" == "true" ]]; then
    return 0
  fi
  for ((attempt = 1; attempt <= attempts; attempt++)); do
    if gh api "repos/${GITHUB_REPOSITORY}/actions/artifacts?per_page=1" > /dev/null 2> "$errfile"; then
      if ((attempt > 1)); then
        log "The artifacts API answers this runner (attempt $attempt)."
      fi
      return 0
    fi
    grep -qi "IP allow list" "$errfile" || return 0
    if ((attempt < attempts)); then
      log "The organization's IP allow list does not list this runner yet (attempt $attempt of $attempts); waiting ${interval}s for EDAMAME Hub to allow it."
      sleep "$interval"
    fi
  done
}

# Write the chosen artifact as JSON ({artifact, run}) to OUT, or leave OUT
# empty when no eligible artifact exists. Fails (exits the script) on any API
# error: it runs in the main shell, never in a command substitution, so a
# failure cannot be mistaken for "nothing found".
select_artifact() {
  local name="$1" branch="$2" workflow_path="$3" current_event="$4" out="$5"
  local encoded listing candidates count i candidate run_id run_json errfile reason
  errfile="$WORK/gh_error.txt"
  : > "$out"
  encoded=$(jq -rn --arg v "$name" '$v|@uri')

  if ! listing=$(gh api --paginate \
    "repos/${GITHUB_REPOSITORY}/actions/artifacts?name=${encoded}&per_page=100" 2>"$errfile"); then
    gh_failure "listing the artifacts named $name" "$errfile"
  fi
  if ! candidates=$(printf '%s' "$listing" | jq -s \
    --arg run "${GITHUB_RUN_ID:-}" --arg branch "$branch" '
      [ .[] | .artifacts[]?
        | select(.expired == false)
        | select(((.workflow_run.id // 0) | tostring) != $run) ]
      | sort_by(.created_at) | reverse
      | map(. + {reject: (
          if (.workflow_run.head_repository_id // -1) != (.workflow_run.repository_id // -2)
          then "produced by a fork"
          elif (.workflow_run.head_branch // "") != $branch
          then "produced on branch \(.workflow_run.head_branch // "?")"
          else null end)})' 2>"$errfile"); then
    gh_failure "reading the artifact listing" "$errfile"
  fi

  count=$(printf '%s' "$candidates" | jq 'length')
  for ((i = 0; i < count; i++)); do
    candidate=$(printf '%s' "$candidates" | jq -c ".[$i]")
    reason=$(printf '%s' "$candidate" | jq -r '.reject // empty')
    run_id=$(printf '%s' "$candidate" | jq -r '.workflow_run.id')
    if [[ -n "$reason" ]]; then
      log "  skipped artifact $(printf '%s' "$candidate" | jq -r '.id') of run $run_id: $reason"
      continue
    fi
    if ! run_json=$(gh api "repos/${GITHUB_REPOSITORY}/actions/runs/${run_id}" 2>"$errfile"); then
      if grep -q "HTTP 404" "$errfile"; then
        log "  skipped artifact of run $run_id: the run no longer exists"
        continue
      fi
      gh_failure "looking up run $run_id (to check where its whitelist comes from)" "$errfile"
    fi
    local event path head_repo repo
    event=$(printf '%s' "$run_json" | jq -r '.event // ""')
    path=$(printf '%s' "$run_json" | jq -r '.path // ""')
    head_repo=$(printf '%s' "$run_json" | jq -r '.head_repository.id // -1')
    repo=$(printf '%s' "$run_json" | jq -r '.repository.id // -2')
    if [[ "$head_repo" != "$repo" ]]; then
      log "  skipped artifact of run $run_id: produced by a fork"
      continue
    fi
    if [[ -n "$workflow_path" && "$path" != "$workflow_path" ]]; then
      log "  skipped artifact of run $run_id: produced by workflow ${path:-?}, not $workflow_path"
      continue
    fi
    if [[ -z "$workflow_path" && "$(printf '%s' "$run_json" | jq -r '.name // ""')" != "${GITHUB_WORKFLOW:-}" ]]; then
      log "  skipped artifact of run $run_id: produced by another workflow"
      continue
    fi
    if ! trusted_event "$event" "$current_event"; then
      log "  skipped artifact of run $run_id: produced by a $event run"
      continue
    fi
    printf '%s' "$candidate" | jq -c --argjson run "$run_json" '{artifact: (. | del(.reject)), run: {id: $run.id, event: $run.event, path: $run.path, head_branch: $run.head_branch, head_sha: $run.head_sha}}' > "$out"
    return 0
  done
  return 0
}

write_empty_whitelist() {
  jq -n '{date: "Initial empty whitelist", signature: null,
    whitelists: [{name: "custom_whitelist", extends: null, endpoints: []}]}' > "$1"
}

validate_whitelist_file() {
  jq -e '(.whitelists | map(select(.name == "custom_whitelist")) | length) == 1' "$1" >/dev/null 2>&1
}

# removed_endpoints OLD NEW: the custom_whitelist endpoints of the whitelist
# file OLD that no endpoint of NEW still allows, as a JSON array. An endpoint
# of NEW allows an endpoint of OLD when it has the same protocol, process and
# unresolved_only; allows each of its names (the same name, or a family
# pattern that takes it: `<chars>` one or more letters, digits, `-` or `_`,
# `<digits:1-N>` one to N digits, within one label), or, for an endpoint
# without names, has no names either and the same AS number; holds every one
# of its addresses, and none when it holds none and has no names (such an
# endpoint allows every address of its network: it is allowed by another with
# the same AS number, owner and country only); and allows every port it
# allows (no port allows any).
# Names compare without ASCII case. The description is not read. A learned
# list that only widens an endpoint (more ports or addresses, its name taken
# into a family) removes nothing.
removed_endpoints() {
  jq -n --slurpfile old "$1" --slurpfile new "$2" '
    def lc: if type == "string" then ascii_downcase else . end;
    def uc: if type == "string" then ascii_upcase else . end;
    def custom: [.whitelists[]? | select(.name == "custom_whitelist") | .endpoints[]?];
    def names: [(.domain // empty), ((.domains // [])[])] | map(lc) | unique;
    def addresses: [(.ip // empty), ((.ips // [])[])] | unique;
    def ranges: [(.port // empty | {s: ., e: .}),
      ((.ports // [])[] | if type == "number" then {s: ., e: .} else {s: .start, e: .end} end)];
    def family: (capture("^(?<head>[^<>*]*)<(?<span>chars|digits:1-(?<max>[1-9][0-9]*))>(?<tail>[^<>*]*)$") // null);
    def part: test("^[a-z0-9_-]*$");
    def allows($p; $n):
      if $p == $n then true
      else ($p | family) as $f
      | if $f == null then false
        elif ($n | test("[<>]")) then
          ($n | family) as $g
          | if $g == null then false
            elif $f.span == "chars" then
              ($g.head | startswith($f.head)) and ($g.tail | endswith($f.tail))
              and (($g.head[($f.head | length):] + $g.tail[:(($g.tail | length) - ($f.tail | length))]) | part)
            else
              $g.head == $f.head and $g.tail == $f.tail and $g.span != "chars"
              and (($g.max | tonumber) <= ($f.max | tonumber))
            end
        elif (($n | startswith($f.head)) and ($n | endswith($f.tail))
          and (($n | length) > (($f.head | length) + ($f.tail | length)))) then
          ($n[($f.head | length):(($n | length) - ($f.tail | length))]) as $mid
          | if $f.span == "chars" then ($mid | test("^[a-z0-9_-]+$"))
            else ($mid | test("^[0-9]+$")) and (($mid | length) <= ($f.max | tonumber))
            end
        else false
        end
      end;
    def covers($l; $s):
      (($l.protocol | uc) == ($s.protocol | uc))
      and (($l.process | lc) == ($s.process | lc))
      and (($l.unresolved_only // false) == ($s.unresolved_only // false))
      and (($s | names) as $sn | ($l | names) as $ln
        | if ($sn | length) > 0 then all($sn[]; . as $n | any($ln[]; allows(.; $n)))
          elif ($s | addresses | length) > 0 then ($ln | length) == 0 and $l.as_number == $s.as_number
          else ($ln | length) == 0 and ($l | addresses | length) == 0
            and $l.as_number == $s.as_number
            and ($l.as_owner | lc) == ($s.as_owner | lc)
            and ($l.as_country | lc) == ($s.as_country | lc)
          end)
      and (((($s | addresses) - ($l | addresses)) | length) == 0)
      and (($l | ranges) as $lr | ($s | ranges) as $sr
        | if ($lr | length) == 0 then true
          else ($sr | length) > 0 and all($sr[]; . as $x | any($lr[]; .s <= $x.s and $x.e <= .e))
          end);
    ($new[0] | custom) as $kept
    | [$old[0] | custom | .[] | . as $s | select(any($kept[]; covers(.; $s)) | not)]'
}

# mode_for ITERATION STABLE_COUNT CONSECUTIVE MAX_ITERATIONS UNSETTLED prints
# the mode a run starts in and why ("mode reason"), from the state saved
# before it. A whitelist that saw nothing new for CONSECUTIVE runs in a row
# is enforced (stable), whatever the run count. One that has not settled
# after MAX_ITERATIONS runs keeps learning (unsettled) when UNSETTLED is
# learn, and is enforced as it stands (max_iterations) when it is enforce.
mode_for() {
  local iteration="$1" stable_count="$2" consecutive="$3" max_iterations="$4" unsettled="$5"
  if ((stable_count >= consecutive)); then
    printf 'enforcing stable'
  elif ((iteration >= max_iterations)); then
    if [[ "$unsettled" == "enforce" ]]; then
      printf 'enforcing max_iterations'
    else
      printf 'learning unsettled'
    fi
  else
    printf 'learning learning'
  fi
}

setup() {
  local name branch workflow_path event selection tmp errfile
  local iteration=0 stable_count=0 first_run=true start_mode=learning start_reason=first_run
  local consecutive="${AW_CONSECUTIVE:-3}" max_iterations="${AW_MAX_ITERATIONS:-25}" threshold="${AW_THRESHOLD:-0}"
  local unsettled
  if ! is_integer "$consecutive" || ((consecutive == 0)); then
    fail "auto_whitelist_stability_consecutive_runs must be a positive integer (got '$consecutive')"
  fi
  if ! is_integer "$max_iterations" || ((max_iterations == 0)); then
    fail "auto_whitelist_max_iterations must be a positive integer (got '$max_iterations')"
  fi
  is_number "$threshold" || fail "auto_whitelist_stability_threshold must be a number (got '$threshold')"
  threshold=$(jq -n --arg t "$threshold" '$t | tonumber')
  unsettled=$(lower "${AW_UNSETTLED:-learn}")
  if [[ "$unsettled" != "learn" && "$unsettled" != "enforce" ]]; then
    fail "auto_whitelist_unsettled must be learn or enforce (got '$(printf '%s' "${AW_UNSETTLED:-}" | tr '\r\n' '  ')')"
  fi

  rm -rf "$WORK"
  mkdir -p "$WORK"
  errfile="$WORK/gh_error.txt"
  # No run has learned yet; a state that records some replaces this below.
  printf '[]\n' > "$RECENT"

  # Files earlier versions of the action kept in the home directory: on a
  # persistent runner they belong to whatever job ran last.
  local legacy
  for legacy in "$HOME"/auto_whitelist.json "$HOME"/auto_whitelist_*.json "$HOME"/auto_whitelist_*.txt; do
    if [[ -f "$legacy" ]]; then
      log "Removing $legacy, left by an earlier job (the whitelist now lives in \$RUNNER_TEMP)"
      rm -f "$legacy"
    fi
  done

  if [[ -n "${AW_STATE_ARTIFACT_NAME:-}" && "${AW_STATE_ARTIFACT_NAME}" != "auto-whitelist-state" ]]; then
    notice "auto_whitelist_state_artifact_name is no longer used: the state travels in the whitelist artifact."
  fi

  name=$(effective_artifact_name)
  branch=$(current_branch)
  workflow_path=$(current_workflow_path)
  event="${GITHUB_EVENT_NAME:-}"
  log "Auto-whitelist artifact: $name (repository ${GITHUB_REPOSITORY}, workflow ${workflow_path:-${GITHUB_WORKFLOW:-?}}, branch ${branch:-?}, event ${event:-?})"

  wait_for_artifacts_api
  select_artifact "$name" "$branch" "$workflow_path" "$event" "$WORK/selection.json"
  selection=$(cat "$WORK/selection.json")
  if [[ -z "$selection" ]]; then
    log "No whitelist from an earlier run of this workflow on this branch: this run starts a new whitelist (learning)."
    write_empty_whitelist "$WHITELIST"
  else
    local run_id artifact_id created
    run_id=$(printf '%s' "$selection" | jq -r '.run.id')
    artifact_id=$(printf '%s' "$selection" | jq -r '.artifact.id')
    created=$(printf '%s' "$selection" | jq -r '.artifact.created_at')
    log "Using artifact $artifact_id from run $run_id (${created}, $(printf '%s' "$selection" | jq -r '.run.event') on $(printf '%s' "$selection" | jq -r '.run.head_branch'))"
    tmp="$WORK/download"
    mkdir -p "$tmp"
    if ! gh run download "$run_id" --repo "$GITHUB_REPOSITORY" --name "$name" --dir "$tmp" 2>"$errfile"; then
      gh_failure "downloading artifact $name from run $run_id" "$errfile"
    fi
    [[ -f "$tmp/auto_whitelist.json" && -f "$tmp/auto_whitelist_state.json" ]] ||
      fail "auto_whitelist: artifact $name from run $run_id lacks auto_whitelist.json or auto_whitelist_state.json; not starting a new whitelist in its place. Delete the artifact to start over."
    validate_whitelist_file "$tmp/auto_whitelist.json" ||
      fail "auto_whitelist: artifact $name from run $run_id holds no valid custom_whitelist; delete the artifact to start over."
    [[ "$(jq -r '.format // 0' "$tmp/auto_whitelist_state.json" 2>/dev/null)" == "$FORMAT" ]] ||
      fail "auto_whitelist: artifact $name from run $run_id has state format $(jq -r '.format // "?"' "$tmp/auto_whitelist_state.json" 2>/dev/null || printf '?') (expected $FORMAT); delete the artifact to start over."
    cp "$tmp/auto_whitelist.json" "$WHITELIST"
    cp "$tmp/auto_whitelist_state.json" "$STATE"
    iteration=$(jq -r '.iteration // 0' "$STATE")
    stable_count=$(jq -r '.stable_count // 0' "$STATE")
    is_integer "$iteration" || fail "auto_whitelist: corrupt state in $name (iteration '$iteration')"
    is_integer "$stable_count" || fail "auto_whitelist: corrupt state in $name (stable_count '$stable_count')"
    first_run=false
    read -r start_mode start_reason <<< "$(mode_for "$iteration" "$stable_count" "$consecutive" "$max_iterations" "$unsettled")"
    # The runs that learned, as the state saved them (none in a state
    # written before recent_runs existed), carried to the teardown through
    # the config, as the counters are.
    if ! jq -c --argjson runs "$RECENT_RUNS_KEPT" --argjson names "$RECENT_NAMES_KEPT" \
      "$RECENT_RUNS_JQ"' .recent_runs | recent_runs($runs; $names)' "$STATE" > "$RECENT" 2>/dev/null ||
      [[ ! -s "$RECENT" ]]; then
      printf '[]\n' > "$RECENT"
    fi
  fi

  local endpoints
  endpoints=$(jq '[.whitelists[] | select(.name == "custom_whitelist") | .endpoints | length] | add // 0' "$WHITELIST")

  # The job's setup in seconds since the epoch, beside setup_time: the
  # teardown compares it with the clock (the two-hour limit of the check) and
  # never has to parse the text. It is the moment setup_time names: the epoch
  # recorded with EDAMAME_POSTURE_SETUP_TIME, or, when this step sets the time
  # itself, the same reading of the clock (one `date`, so the two name the
  # same second). A setup time that came without its epoch leaves it unknown
  # (null) instead of taking the clock, which is later than the time the
  # check starts from.
  local setup_time="${EDAMAME_POSTURE_SETUP_TIME:-}" setup_epoch=null now
  if [[ -z "$setup_time" ]]; then
    now=$(date -u '+%s %Y-%m-%dT%H:%M:%SZ')
    setup_epoch=${now%% *}
    setup_time=${now#* }
    is_epoch "$setup_epoch" || setup_epoch=null
  elif is_epoch "${EDAMAME_POSTURE_SETUP_EPOCH:-}"; then
    setup_epoch=$((10#$EDAMAME_POSTURE_SETUP_EPOCH))
  fi

  jq -n \
    --argjson format "$FORMAT" \
    --arg artifact_name "$name" \
    --arg input_artifact_name "$AW_ARTIFACT_NAME" \
    --argjson threshold "$threshold" \
    --argjson consecutive "$consecutive" \
    --argjson max_iterations "$max_iterations" \
    --arg unsettled "$unsettled" \
    --arg start_mode "$start_mode" \
    --arg start_reason "$start_reason" \
    --argjson first_run "$first_run" \
    --argjson iteration "$iteration" \
    --argjson stable_count "$stable_count" \
    --slurpfile recent_runs "$RECENT" \
    --arg run_id "${GITHUB_RUN_ID:-}" \
    --arg run_attempt "${GITHUB_RUN_ATTEMPT:-}" \
    --arg job "${GITHUB_JOB:-}" \
    --arg setup_time "$setup_time" \
    --argjson setup_epoch "$setup_epoch" \
    --arg branch "$branch" \
    --arg workflow "${workflow_path:-${GITHUB_WORKFLOW:-}}" \
    --arg sha "$(sha256_of "$WHITELIST")" \
    --argjson source "${selection:-null}" \
    '{format: $format, artifact_name: $artifact_name, input_artifact_name: $input_artifact_name,
      stability_threshold: $threshold, stability_consecutive_runs: $consecutive,
      max_iterations: $max_iterations, unsettled: $unsettled,
      start_mode: $start_mode, start_reason: $start_reason,
      first_run: $first_run, iteration: $iteration, stable_count: $stable_count,
      recent_runs: $recent_runs[0],
      run_id: $run_id, run_attempt: $run_attempt, job: $job, setup_time: $setup_time,
      setup_epoch: $setup_epoch,
      branch: $branch, workflow: $workflow, whitelist_sha256: $sha, source: $source}' > "$CONFIG"

  set_env EDAMAME_AUTO_WHITELIST_DIR "$WORK"
  set_env EDAMAME_AUTO_WHITELIST_MODE "$start_mode"
  set_env EDAMAME_AUTO_WHITELIST_ARTIFACT "$name"

  # Load it so the daemon's live view (get-sessions, cancel_on_violation)
  # reflects it. The teardown checks against the file, not the daemon.
  local out
  if ! out=$(posture set-custom-whitelists-from-file "$WHITELIST" 2>&1); then
    printf '%s\n' "$out" | bash "$LOG_FILTER"
    fail "auto_whitelist: the daemon refused the whitelist ($name). Nothing would be checked; stopping."
  fi
  if [[ -n "$out" ]]; then printf '%s\n' "$out" | bash "$LOG_FILTER"; fi
  local active
  active=$(posture get-whitelist-name 2>/dev/null | tr -d '\r' | tail -1 | bash "$LOG_FILTER" || true)
  [[ "$active" == "custom_whitelist" ]] ||
    fail "auto_whitelist: after loading, the daemon enforces '${active:-nothing}' instead of custom_whitelist."

  case "$start_mode:$start_reason" in
    learning:first_run)
      log "Mode: LEARNING (first run). This job's traffic becomes the whitelist; nothing fails on it."
      ;;
    learning:unsettled)
      local position="past"
      ((iteration > max_iterations)) || position="at"
      log "Mode: LEARNING, NOT SETTLED (iteration $((iteration + 1)); $iteration runs, $position auto_whitelist_max_iterations ($max_iterations), and $stable_count/$consecutive consecutive runs without a new endpoint, $endpoints endpoints). With auto_whitelist_unsettled: learn the whitelist keeps learning: a new endpoint does not fail the job until $consecutive consecutive runs see nothing new. The teardown reports what the last runs added."
      ;;
    learning:*)
      log "Mode: LEARNING (iteration $((iteration + 1)), $stable_count/$consecutive consecutive runs without a new endpoint, $endpoints endpoints). Nothing fails on new endpoints yet."
      ;;
    enforcing:stable)
      log "Mode: ENFORCING ($stable_count consecutive runs saw nothing new; $endpoints endpoints). A new endpoint fails this job and is not learned."
      ;;
    enforcing:max_iterations)
      warn "auto_whitelist: the whitelist did not settle within $max_iterations learning runs; it is enforced as it stands (auto_whitelist_unsettled: enforce; $endpoints endpoints). A new endpoint fails this job."
      ;;
  esac
}

# ---------------------------------------------------------------------------
# teardown
# ---------------------------------------------------------------------------

# The check reads the daemon's session list, and a session opened shortly
# before the check must be in that list when it is read: checked earlier, it
# is neither reported nor learned, so the end of a job's traffic could escape
# an enforcing run.
#
# From edamame_posture 2.3.5 the daemon refreshes the list for each check: the
# call waits for a capture pass that began after it, or refuses, and a
# successful answer carries "checked_until" (never before the call): a packet
# the capture had received by that time is in the answer, if the capture
# delivers it within the about 2 s the daemon waits after taking the time.
# Such an answer is final: one call. Repeating it would cost a capture pass
# each time and gain nothing.
#
# An older daemon refreshes the list about once a minute and answers from the
# list it has, without the key. Against it the check is repeated until its
# answer changes (a refresh landed after this step began) or until a refresh
# period has passed without a change (nothing new to take in).
#
# Which of the two answered is read from the answer, never from a version: the
# action keeps a daemon that is already running and may hold a newer binary
# beside it, so the version the CLI prints is not the daemon's. Only an answer
# that is one JSON object, a success with its counts, whose "checked_until" is
# a UTC time, counts as refreshed. Such a success with no key, or with null, a
# number, an empty string or any other text in its place, is read as an older
# daemon's, and the check is repeated: repeating against a daemon that did
# refresh costs time, while a single call to a daemon that did not would let
# the last minute of traffic through unchecked.
#
# The daemon's "checked_until" is never before the call arrived. An answer
# whose time is before the second the call started was not read for this
# call, whatever else it says, and is read as an older daemon's: the check is
# repeated. The daemon and this step read the same host's clock, so this is a
# check against a stale or wrong answer, not a defence against clocks that
# disagree.
#
# A refusal is not repeated, and neither is an answer the teardown cannot
# read whole (not one JSON object, or a success without a number in
# "evaluated" and an array in "non_conforming"): the teardown refuses it at
# once. Repeating it would only delay that refusal, and an answer after it
# would be compared with nothing the daemon said: a readable answer of a list
# not refreshed since would read as a change and end the repeat early.
#
# READABLE_SUCCESS is the jq filter, for an answer read whole (jq -s), that
# selects it when it is one JSON object, a success with its counts.
READABLE_SUCCESS='select(length == 1) | .[0]
  | select(type == "object" and .success == true
      and (.evaluated | type) == "number" and (.non_conforming | type) == "array")'
readonly READABLE_SUCCESS

# readable_counts FILE prints the counts of the answer in FILE when it is
# such a success, and nothing otherwise.
readable_counts() {
  jq -c -s "$READABLE_SUCCESS | {evaluated, non_conforming}" "$1" 2>/dev/null || true
}

# refreshed_until FILE prints that time when the answer in FILE is such a
# success, and nothing otherwise. It reads the value's JSON text, where a
# string keeps its quotes and its escapes: only a whole UTC time passes.
refreshed_until() {
  local value
  value=$(jq -c -s "$READABLE_SUCCESS | .checked_until" "$1" 2>/dev/null || true)
  [[ "$value" == \"*\" ]] || return 0
  value=${value#\"}
  value=${value%\"}
  if is_utc_time "$value"; then
    printf '%s' "$value"
  fi
}

# edamame_posture prints its answer on one line. After a call the daemon
# refused (exit 2) it also prints the daemon's log on stdout, after the
# answer, so a refusal is read from its first line: refusal_on_first_line
# TEXT prints TEXT's first line when that line is one JSON object whose
# success is false, and nothing otherwise. A line read this way can only
# refuse: the check is refused, nothing is learned, and the job fails. Every
# other answer, a success above all, is still read whole, so a success
# followed by anything else is not read as a success.
refusal_on_first_line() {
  local line=""
  IFS= read -r line <<< "$1" || true
  line=${line%$'\r'}
  if printf '%s\n' "$line" | jq -e -s 'length == 1 and (.[0] | type == "object" and .success == false)' >/dev/null 2>&1; then
    printf '%s' "$line"
  fi
}

# not_before TIME START: TIME is not before the second START names, both UTC
# times in the shape is_utc_time accepts. They are compared to the second, as
# the 14 digits YYYYMMDDHHMMSS (a number, in any locale). A time that cannot
# be read is before.
not_before() {
  { is_utc_time "$1" && is_utc_time "$2"; } || return 1
  local time="${1:0:19}" start="${2:0:19}"
  time=${time//[!0-9]/}
  start=${start//[!0-9]/}
  ((10#$time >= 10#$start))
}

# Writes the last answer to CHECK_OUT and its exit status to CHECK_RC; runs in
# the main shell so a failure is never lost in a command substitution.
check_after_refresh() {
  local since="$1" first current checked_until waited=0 rc=0
  local started called took slow=0
  local period="${AW_REFRESH_WAIT_SECS:-70}" interval="${AW_REFRESH_POLL_SECS:-5}"
  is_integer "$period" || period=70
  { is_integer "$interval" && ((interval > 0)); } || interval=5
  # Against a daemon that refreshes its list for the check, the call can take
  # minutes before it prints anything: say what is under way first.
  log "Checking this job's traffic since $since against the whitelist. With edamame_posture 2.3.5 and later the daemon refreshes its session list first, which can take up to about three minutes."
  started=$(now_utc)
  called=$(now_epoch)
  posture evaluate-custom-whitelists-from-file "$WHITELIST" --since "$since" --json > "$CHECK_OUT" 2>"$WORK/check_error.txt" || rc=$?
  took=$(($(now_epoch) - called))
  CHECK_RC=$rc
  first=$(readable_counts "$CHECK_OUT")
  [[ -n "$first" ]] || return 0
  checked_until=$(refreshed_until "$CHECK_OUT")
  if [[ -n "$checked_until" ]] && ! not_before "$checked_until" "$started"; then
    log "The daemon's answer holds the traffic the capture had received by $checked_until, before this call started at $started: it was not read for this call, and the check is repeated."
    checked_until=""
  fi
  if [[ -n "$checked_until" ]]; then
    log "The daemon refreshed its session list for this check (the call took ${took}s): the answer holds the traffic the capture had received by $checked_until."
    return 0
  fi
  # The period is time on the clock: the sleeps, and the time the repeated
  # calls took, so a daemon whose calls are slow cannot stretch the repeat to
  # the period plus the length of every call. The clock is read to the
  # second (date +%s), and a call of a few hundred milliseconds reads as one
  # second when the second changes while it runs: one second is taken off
  # each reading. What is counted is then never more than what passed (a
  # step of the host's clock aside), so the repeat never ends early, and
  # against a daemon that answers at once it is the sleeps alone, as before.
  # A call's time is added when the next call starts: the repeat ends only
  # after a call that started a full period after the first answer, as it
  # did before, so that call reads a list the daemon refreshed after the
  # first answer even when its calls are slow. At worst the repeat lasts the
  # period, one wait and two calls, plus what is not counted (under two
  # seconds a call, and the work between calls); a call that never returns
  # is bounded by nothing here.
  while ((waited < period)); do
    sleep "$interval"
    waited=$((waited + interval + slow))
    rc=0
    called=$(now_epoch)
    posture evaluate-custom-whitelists-from-file "$WHITELIST" --since "$since" --json > "$WORK/auto_whitelist_check_next.json" 2>"$WORK/check_error.txt" || rc=$?
    took=$(($(now_epoch) - called))
    slow=0
    if ((took > 1)); then
      slow=$((took - 1))
    fi
    mv -f "$WORK/auto_whitelist_check_next.json" "$CHECK_OUT"
    CHECK_RC=$rc
    current=$(readable_counts "$CHECK_OUT")
    if [[ "$current" != "$first" ]]; then
      log "The daemon's session list changed after ${waited}s; checking that answer."
      return 0
    fi
  done
  log "The daemon's session list did not change within ${period}s; checking it as it stands."
}

teardown() {
  if [[ ! -f "$CONFIG" ]]; then
    log "No auto-whitelist setup ran in this job; nothing to check."
    set_env AUTO_WHITELIST_ENABLED false
    return 0
  fi
  set_env AUTO_WHITELIST_ENABLED true
  [[ "$(jq -r '.run_id' "$CONFIG")" == "${GITHUB_RUN_ID:-}" ]] ||
    fail "auto_whitelist: $CONFIG belongs to run $(jq -r '.run_id' "$CONFIG"), not this one."
  [[ "$(sha256_of "$WHITELIST")" == "$(jq -r '.whitelist_sha256' "$CONFIG")" ]] ||
    fail "auto_whitelist: $WHITELIST changed during the job; refusing to check against or learn from it."

  local name start_mode start_reason iteration stable_count consecutive max_iterations threshold since first_run
  name=$(jq -r '.artifact_name' "$CONFIG")
  start_mode=$(jq -r '.start_mode' "$CONFIG")
  start_reason=$(jq -r '.start_reason' "$CONFIG")
  iteration=$(jq -r '.iteration' "$CONFIG")
  stable_count=$(jq -r '.stable_count' "$CONFIG")
  consecutive=$(jq -r '.stability_consecutive_runs' "$CONFIG")
  max_iterations=$(jq -r '.max_iterations' "$CONFIG")
  threshold=$(jq -r '.stability_threshold' "$CONFIG")
  since=$(jq -r '.setup_time' "$CONFIG")
  first_run=$(jq -r '.first_run' "$CONFIG")
  # The setup writes a number, or null when the moment is unknown; anything
  # else reads as unknown too.
  local setup_epoch
  setup_epoch=$(jq -r '.setup_epoch | numbers' "$CONFIG")
  local promote="${AW_PROMOTE:-false}"
  # How the setup treats a whitelist that has not settled. A config without
  # the key was written by a setup older than auto_whitelist_unsettled, which
  # enforced such a whitelist: read it that way.
  local unsettled
  unsettled=$(jq -r '.unsettled // "enforce"' "$CONFIG")
  [[ "$unsettled" == "learn" ]] || unsettled=enforce
  # The runs the setup carried (recent_runs), in a file: see RECENT.
  if ! jq -c --argjson runs "$RECENT_RUNS_KEPT" --argjson names "$RECENT_NAMES_KEPT" \
    "$RECENT_RUNS_JQ"' .recent_runs | recent_runs($runs; $names)' "$CONFIG" > "$RECENT" 2>/dev/null ||
    [[ ! -s "$RECENT" ]]; then
    printf '[]\n' > "$RECENT"
  fi

  # 1. Check this job's traffic against the whitelist it started from, once
  #    the daemon has taken in the last of it.
  local check rc=0 checked_at refusal
  check_after_refresh "$since"
  checked_at=$(now_epoch)
  check=$(cat "$CHECK_OUT")
  refusal=$(refusal_on_first_line "$check")
  if [[ -n "$refusal" ]]; then
    check=$refusal
  fi
  rc=$CHECK_RC
  if ! printf '%s' "$check" | jq -e 'type == "object" and has("success")' >/dev/null 2>&1; then
    bash "$LOG_FILTER" < "$WORK/check_error.txt" >&2 || true
    fail "auto_whitelist: the posture CLI did not check the traffic (exit $rc). This action needs edamame_posture >= 2.0.3 (evaluate-custom-whitelists-from-file)."
  fi

  # A refusal is read from its first line (refusal_on_first_line). Any other
  # answer is read whole, as check_after_refresh reads it: one JSON
  # document, whose success is the JSON value true (the text "true" is no
  # success). A success certifies only what it says: without a number of
  # sessions checked and a list of those not in the whitelist, nothing was
  # shown to conform, and the check counts as refused (never as zero sessions
  # and an empty list).
  local verdict evaluated=0 non_conforming='[]' error="" documents name_matches=null
  documents=$(printf '%s' "$check" | jq -s 'length')
  if [[ "$documents" != "1" ]]; then
    error="the daemon's answer could not be read: it holds $documents JSON documents, not one"
    verdict=refused
  elif [[ "$(printf '%s' "$check" | jq -c '.success')" != "true" ]]; then
    error=$(printf '%s' "$check" | jq -r '.error // "unknown error"')
    verdict=refused
  elif ! printf '%s' "$check" | jq -e '(.evaluated | type) == "number" and (.non_conforming | type) == "array"' >/dev/null 2>&1; then
    error="the daemon's answer could not be read: it reports a success without the number of sessions checked and the list of those not in the whitelist"
    verdict=refused
  else
    evaluated=$(printf '%s' "$check" | jq -r '.evaluated')
    non_conforming=$(printf '%s' "$check" | jq -c '.non_conforming')
    # How the destination names of the sessions matched by name were
    # measured, recorded as reported (null from a daemon that does not
    # report it). Nothing below reads it.
    name_matches=$(printf '%s' "$check" | jq -c '.name_matches // null')
  fi
  local exceptions
  exceptions=$(printf '%s' "$non_conforming" | jq 'length')

  # 2. Decide from the mode the run started in.
  local learn=false
  if [[ "${verdict:-}" != "refused" ]]; then
    if [[ "$start_mode" == "enforcing" ]]; then
      if ((exceptions == 0)); then
        verdict=conforming
      elif [[ "$promote" == "true" ]]; then
        verdict=promoted
        learn=true
      else
        verdict=violation
      fi
    else
      verdict=learning
      learn=true
    fi
  fi

  # The check covers the sessions the daemon still holds, and the daemon can
  # drop a session two hours after its last packet (SESSION_RETENTION_SECS
  # above). When this job's setup is further back than that, the sessions
  # that ended more than two hours before the check may be in no answer: not
  # checked in an enforcing run, not learned in a learning one. The report
  # says so; the verdict stays as computed. Exactly two hours counts: both
  # moments are read to the second (the setup's epoch names the second
  # setup_time names, and the check's is read after its answer), so two
  # readings exactly two hours apart can hold a session that ended more than
  # two hours before the daemon read its list. A config without the setup's
  # epoch (a setup time that came without one) is read as unknown, and
  # nothing is said. Neither after a refusal, which already says that
  # nothing was checked.
  local past_retention="" age
  if [[ "$verdict" != "refused" ]] && is_epoch "$setup_epoch" && is_epoch "$checked_at"; then
    age=$((10#$checked_at - 10#$setup_epoch))
    if ((age >= SESSION_RETENTION_SECS)); then
      past_retention=$age
    fi
  fi

  local added='[]' added_count=0 removed_count=0 total_after
  if [[ "$learn" == "true" ]]; then
    # The learning call is read as the check is: a refusal from its first
    # line, any other answer whole: one JSON object, a success that carries
    # the learned whitelist and the list of what it added, or the run fails
    # before anything is written.
    local augment reason documents
    rc=0
    augment=$(posture augment-custom-whitelists-from-file "$WHITELIST" --since "$since" 2>"$WORK/augment_error.txt") || rc=$?
    refusal=$(refusal_on_first_line "$augment")
    if [[ -n "$refusal" ]]; then
      augment=$refusal
    fi
    if ! printf '%s' "$augment" | jq -e -s 'length == 1 and (.[0] | type == "object" and .success == true
        and (.whitelist | type == "object") and (.added | type == "array"))' >/dev/null 2>&1; then
      bash "$LOG_FILTER" < "$WORK/augment_error.txt" >&2 || true
      documents=$(printf '%s' "$augment" | jq -s 'length' 2>/dev/null || true)
      if is_integer "$documents" && ((documents > 1)); then
        reason="the daemon's answer could not be read: it holds $documents JSON documents, not one"
      elif [[ -n "$augment" ]] && ! is_integer "$documents"; then
        reason="the daemon's answer could not be read: it holds text that is not JSON"
      elif printf '%s' "$augment" | jq -e -s 'length == 1 and (.[0] | type == "object" and .success == true)' >/dev/null 2>&1; then
        reason="the daemon's answer could not be read: it reports a success without the learned whitelist and the list of endpoints added"
      else
        reason=$(printf '%s' "$augment" | jq -r -s "$RECENT_RUNS_JQ"' if length == 1 and (.[0] | type == "object") then .[0].error // empty | log_text else empty end' 2>/dev/null || true)
      fi
      fail "auto_whitelist: learning from this job's traffic failed (exit $rc): $reason"
    fi
    printf '%s' "$augment" | jq '.whitelist' > "$WHITELIST.new"
    validate_whitelist_file "$WHITELIST.new" || fail "auto_whitelist: the learned whitelist has no custom_whitelist"
    # What the learned whitelist no longer allows of the stored one: the
    # learning call reports only what it added.
    removed_count=$(removed_endpoints "$WHITELIST" "$WHITELIST.new" | jq 'length') ||
      fail "auto_whitelist: the learned whitelist could not be compared with the stored one"
    is_integer "$removed_count" || fail "auto_whitelist: the learned whitelist could not be compared with the stored one"
    mv "$WHITELIST.new" "$WHITELIST"
    added=$(printf '%s' "$augment" | jq -c '.added')
    added_count=$(printf '%s' "$added" | jq 'length')
  fi
  printf '%s\n' "$added" | jq '.' > "$ADDED"
  printf '%s\n' "$non_conforming" | jq '.' > "$NON_CONFORMING"
  total_after=$(jq '[.whitelists[] | select(.name == "custom_whitelist") | .endpoints | length] | add // 0' "$WHITELIST")

  # 3. Counters. A refused check counts nothing. A learning run is stable when
  #    the check saw nothing the whitelist did not already allow and the
  #    learning call added nothing (or, with a threshold, when what it added
  #    stays under it); enforcing runs keep their count. The two calls each
  #    read the daemon's session list, and a daemon that refreshes the list
  #    for each call reads it twice: an endpoint only the learning call saw
  #    is new in this run all the same. A learning run whose whitelist no
  #    longer allows an endpoint of the stored one is not stable, whatever it
  #    added and whatever the threshold: the runs counted before it were
  #    counted on a whitelist that allowed that endpoint.
  local run_stable=false next_mode next_reason
  if [[ "$verdict" != "refused" ]]; then
    iteration=$((iteration + 1))
    if [[ "$verdict" == "learning" ]]; then
      if [[ "$first_run" != "true" ]] && ((removed_count == 0)); then
        if ((exceptions == 0 && added_count == 0)); then
          run_stable=true
        elif ((total_after > 0)) && jq -en --argjson added "$added_count" --argjson total "$total_after" --argjson threshold "$threshold" \
          '$threshold > 0 and ($added * 100 / $total) <= $threshold' >/dev/null; then
          run_stable=true
        fi
      fi
      if [[ "$run_stable" == "true" ]]; then
        stable_count=$((stable_count + 1))
      else
        stable_count=0
      fi
    fi
  fi
  read -r next_mode next_reason <<< "$(mode_for "$iteration" "$stable_count" "$consecutive" "$max_iterations" "$unsettled")"

  # What the last runs learned (recent_runs), for the warning of a whitelist
  # that has not settled: a run that learned (learning or promoted) adds its
  # counts and the endpoints it added; a run that learned nothing (enforcing,
  # or refused) leaves the list as it was. The earlier runs and the
  # endpoints come from files: the lists can pass what one argument may hold.
  if [[ "$learn" == "true" ]]; then
    if jq -c --slurpfile added "$ADDED" \
      --argjson iteration "$iteration" --arg run_id "${GITHUB_RUN_ID:-}" \
      --argjson outside "$exceptions" --argjson removed "$removed_count" \
      --argjson runs "$RECENT_RUNS_KEPT" --argjson names "$RECENT_NAMES_KEPT" \
      "$RECENT_RUNS_JQ"' (. + [{iteration: $iteration, run_id: $run_id, outside: $outside,
          added: ($added[0] | length), removed: $removed,
          names: [$added[0] | .[:$names][] | endpoint_label]}]) | recent_runs($runs; $names)' \
      "$RECENT" > "$RECENT.next" 2>/dev/null && [[ -s "$RECENT.next" ]]; then
      mv "$RECENT.next" "$RECENT"
    else
      # Informational only: the verdict and the counters stand without it.
      log "The record of what the last runs added could not be updated; it is kept as it was."
      rm -f "$RECENT.next"
    fi
  fi

  # 4. State for the next run, and a record of this one.
  jq -n \
    --argjson format "$FORMAT" \
    --arg artifact_name "$name" \
    --argjson iteration "$iteration" \
    --argjson stable_count "$stable_count" \
    --arg mode "$next_mode" \
    --arg mode_reason "$next_reason" \
    --arg last_verdict "$verdict" \
    --argjson last_removed_count "$removed_count" \
    --slurpfile recent_runs "$RECENT" \
    --arg updated_at "$(now_utc)" \
    --arg run_id "${GITHUB_RUN_ID:-}" \
    --arg run_attempt "${GITHUB_RUN_ATTEMPT:-}" \
    --arg workflow "$(jq -r '.workflow' "$CONFIG")" \
    --arg branch "$(jq -r '.branch' "$CONFIG")" \
    --arg runner_os "${RUNNER_OS:-}" \
    --arg runner_arch "${RUNNER_ARCH:-}" \
    '{format: $format, artifact_name: $artifact_name, iteration: $iteration,
      stable_count: $stable_count, mode: $mode, mode_reason: $mode_reason,
      last_verdict: $last_verdict, last_removed_count: $last_removed_count,
      recent_runs: $recent_runs[0],
      updated_at: $updated_at, run_id: $run_id,
      run_attempt: $run_attempt, workflow: $workflow, branch: $branch,
      runner_os: $runner_os, runner_arch: $runner_arch}' > "$STATE"

  # The two lists go through files: on a busy runner either one passes the
  # 128 KiB a single argument may hold on Linux, and jq never starts
  # ("Argument list too long", posture release_debs 2026-10-02).
  jq -n \
    --arg start_mode "$start_mode" \
    --arg start_reason "$start_reason" \
    --arg verdict "$verdict" \
    --arg error "$error" \
    --argjson evaluated "$evaluated" \
    --slurpfile non_conforming "$NON_CONFORMING" \
    --slurpfile added "$ADDED" \
    --argjson removed_count "$removed_count" \
    --argjson iteration "$iteration" \
    --argjson stable_count "$stable_count" \
    --argjson run_stable "$run_stable" \
    --arg next_mode "$next_mode" \
    --arg next_reason "$next_reason" \
    --argjson endpoints "$total_after" \
    --slurpfile recent_runs "$RECENT" \
    --argjson name_matches "$name_matches" \
    '{start_mode: $start_mode, start_reason: $start_reason, verdict: $verdict,
      error: (if $error == "" then null else $error end), evaluated: $evaluated,
      non_conforming: $non_conforming[0], added: $added[0],
      removed_count: $removed_count, iteration: $iteration,
      stable_count: $stable_count, run_stable: $run_stable,
      next_mode: $next_mode, next_reason: $next_reason, endpoints: $endpoints,
      recent_runs: $recent_runs[0], name_matches: $name_matches}' > "$VERDICT"

  set_env AUTO_WHITELIST_VERDICT "$verdict"
  set_env AUTO_WHITELIST_ITERATION "$iteration"
  set_env AUTO_WHITELIST_STABLE_COUNT "$stable_count"
  set_env AUTO_WHITELIST_NEXT_MODE "$next_mode"
  # A refused check changes nothing; upload only when there is a state to
  # carry (a refused first run has none).
  local upload=true
  if [[ "$verdict" == "refused" && "$first_run" == "true" ]]; then
    upload=false
  fi
  set_env AUTO_WHITELIST_UPLOAD "$upload"

  report "$name" "$past_retention"
  if [[ "$upload" == "true" ]]; then
    check_pool_collision "$name"
  fi
}

# ---------------------------------------------------------------------------
# pool collision
# ---------------------------------------------------------------------------

# Jobs of one workflow run that name the same pool (matrix legs with one
# runs-on label, OS and architecture under one auto_whitelist_artifact_name)
# upload one artifact name, and each upload replaces the one before it: the
# last job to finish writes the whitelist and its state, and what the other
# jobs learned is lost. check_pool_collision NAME warns when this run already
# holds an artifact NAME that another job uploaded.
#
# This job uploads its own after this step, so in the run's first attempt
# every artifact NAME of the run is another job's. In a later attempt the
# artifact this job uploaded in an earlier attempt is still listed: only the
# artifacts created since this attempt started count, and an artifact another
# job uploaded in an earlier attempt is not seen. Two jobs that check before
# either has uploaded do not see each other either.
#
# Two more limits. A job that runs this teardown twice (two calls of the
# action with auto_whitelist in one job) finds its own first upload at the
# second and warns about it as another job's. Runs of the workflow that
# overlap (two pushes, a schedule beside a dispatch) are not seen: each
# uploads into its own run, the next run takes the newest of their
# artifacts, and what the other run learned is lost without a warning.
#
# The check only reads, and it changes nothing: an error is a warning about
# the check, never a failure of the job.
check_pool_collision() {
  local name="$1" errfile="$WORK/gh_collision_error.txt"
  local run_id="${GITHUB_RUN_ID:-}" attempt="${GITHUB_RUN_ATTEMPT:-1}"
  local encoded listing attempt_json since="" found count newest
  [[ -n "$run_id" ]] || return 0
  encoded=$(jq -rn --arg v "$name" '$v|@uri')
  if ! listing=$(gh api --paginate \
    "repos/${GITHUB_REPOSITORY}/actions/runs/${run_id}/artifacts?name=${encoded}&per_page=100" 2>"$errfile"); then
    collision_check_failed "listing this run's artifacts named $name" "$errfile"
    return 0
  fi
  if is_integer "$attempt" && ((10#$attempt > 1)); then
    if ! attempt_json=$(gh api "repos/${GITHUB_REPOSITORY}/actions/runs/${run_id}/attempts/${attempt}" 2>"$errfile"); then
      collision_check_failed "reading when attempt $attempt of this run started" "$errfile"
      return 0
    fi
    since=$(printf '%s' "$attempt_json" | jq -r '.run_started_at // empty' 2>/dev/null || true)
    if ! is_utc_time "$since"; then
      printf '%s\n' "the answer holds no start time (run_started_at)" > "$errfile"
      collision_check_failed "reading when attempt $attempt of this run started" "$errfile"
      return 0
    fi
  fi
  # The listing asks for NAME only; the name is compared here as well.
  if ! found=$(printf '%s' "$listing" | jq -s -c --arg name "$name" --arg since "$since" '
      [ .[] | .artifacts[]? | select(.name == $name and .expired != true)
        | select($since == "" or (((.created_at // "") | .[0:19]) >= ($since | .[0:19]))) ]
      | sort_by(.created_at)' 2>"$errfile"); then
    collision_check_failed "reading this run's artifact listing" "$errfile"
    return 0
  fi
  count=$(printf '%s' "$found" | jq 'length')
  ((count > 0)) || return 0
  newest=$(printf '%s' "$found" | jq -r '.[-1].created_at // "?"')
  warn "auto_whitelist: this workflow run already holds artifact $name, uploaded by another job at $newest. Jobs that share a pool name overwrite each other's artifact: the last upload wins, and what the other jobs learned is lost. Give each job and matrix leg its own auto_whitelist_artifact_name (README, \"Artifact naming (runner pools)\")."
  summary "Another job of this workflow run already uploaded artifact \`$name\` at $newest: jobs that share a pool name overwrite each other's whitelist and state, and the last upload wins. See the README, \"Artifact naming (runner pools)\"."
  summary ""
}

# collision_check_failed WHAT ERRFILE: the pool collision check could not
# run; say so and go on.
collision_check_failed() {
  local detail
  detail=$(tr '\n' ' ' < "$2" 2>/dev/null | cut -c1-300 | sed 's/ *$//' || true)
  warn "auto_whitelist: could not check whether another job of this workflow run uploaded the same artifact ($1 failed: ${detail:-no detail}). The check is skipped; the job's result is not changed."
}

# "2 h 13 min" for a number of seconds.
hours_minutes() { printf '%s h %s min' "$(($1 / 3600))" "$((($1 % 3600) / 60))"; }

# report NAME [SECONDS]: SECONDS is how long before the check this job's
# setup was, given only when that is longer than the daemon keeps a session.
report() {
  local name="$1" past_retention="${2:-}"
  local verdict start_mode evaluated exceptions added_count removed_count next_mode next_reason stable_count iteration endpoints
  verdict=$(jq -r '.verdict' "$VERDICT")
  start_mode=$(jq -r '.start_mode' "$VERDICT")
  evaluated=$(jq -r '.evaluated' "$VERDICT")
  exceptions=$(jq '.non_conforming | length' "$VERDICT")
  added_count=$(jq '.added | length' "$VERDICT")
  removed_count=$(jq -r '.removed_count' "$VERDICT")
  next_mode=$(jq -r '.next_mode' "$VERDICT")
  next_reason=$(jq -r '.next_reason' "$VERDICT")
  stable_count=$(jq -r '.stable_count' "$VERDICT")
  iteration=$(jq -r '.iteration' "$VERDICT")
  endpoints=$(jq -r '.endpoints' "$VERDICT")

  log ""
  log "=== Auto-whitelist ($name) ==="
  log "Started: $start_mode. Egress sessions checked: $evaluated. Not in the whitelist: $exceptions."
  # Every field of these lines comes from the daemon's answer or the
  # learning call: each goes through log_safe, and each line starts with
  # "  - " (RECENT_RUNS_JQ).
  if ((exceptions > 0)); then
    jq -r "$RECENT_RUNS_JQ"' .non_conforming[]
      | "  - \(.protocol | field("?")) \(.dst_domain | field("(no name)")) \(.dst_ip | field("?")):\(.dst_port | field("?")) process=\(.process | field("?")) AS\(.as_number | field("?")) \(.as_owner | field(""))"' "$VERDICT"
  fi
  if [[ -n "$past_retention" ]]; then
    warn "auto_whitelist: this job's setup was $(hours_minutes "$past_retention") before the check. The traffic of this job that ended more than 2 hours before the check may not have been checked or learned: the daemon's session list keeps a session for about 2 hours after its last packet, whether or not it is in the whitelist, and a host past 100,000 sessions drops some earlier. The result covers the sessions the daemon still held."
  fi
  case "$verdict" in
    conforming) log "Result: conforming. Nothing learned." ;;
    violation) log "Result: VIOLATION. The endpoints above are not learned; the job fails at the end of this step list." ;;
    promoted)
      warn "auto_whitelist: $added_count endpoint(s) PROMOTED into the enforced whitelist without review (promote_exceptions=true). Review them in auto_whitelist_added.json of artifact $name."
      ;;
    learning) log "Result: learning. Added $added_count endpoint(s); the whitelist now holds $endpoints." ;;
    refused) log "Result: NOT CERTIFIED: $(jq -r "$RECENT_RUNS_JQ"' .error // "unknown error" | log_text' "$VERDICT")" ;;
  esac
  if [[ "$verdict" == "learning" || "$verdict" == "promoted" ]]; then
    if [[ "$verdict" == "learning" ]] && ((removed_count > 0)); then
      log "Endpoints of the stored whitelist the learned one no longer allows: $removed_count. This run is not counted as stable."
    else
      log "Endpoints of the stored whitelist the learned one no longer allows: $removed_count."
    fi
  fi
  if ((added_count > 0)); then
    log "Added:"
    jq -r "$RECENT_RUNS_JQ"' .added[]
      | ([(.domain // empty), (if (.domains | type) == "array" then .domains[] else empty end)] | map(log_safe) | join(",")) as $named
      | ([(.ip // empty), (if (.ips | type) == "array" then .ips[] else empty end)] | map(log_safe) | join(",")) as $addressed
      | (if .port != null then (.port | log_safe)
         elif (.ports | type) == "array" then (.ports | map(if type == "object" then "\(.start)-\(.end)" else tostring end | log_safe) | join(","))
         else "" end) as $ports
      | "  - \(.protocol | field("?")) \($named) \($addressed) ports=\($ports) \(if .unresolved_only then "AS\(.as_number | field("?")) (unnamed traffic only)" else "" end)"' "$VERDICT"
  fi
  local consecutive max_iterations
  consecutive=$(jq -r '.stability_consecutive_runs' "$CONFIG")
  max_iterations=$(jq -r '.max_iterations' "$CONFIG")
  if [[ "$verdict" != "refused" ]]; then
    if [[ "$next_mode" == "enforcing" && "$start_mode" == "learning" ]]; then
      if [[ "$next_reason" == "stable" ]]; then
        log "The whitelist is settled ($stable_count consecutive runs without a new endpoint): the next run ENFORCES it."
      else
        warn "auto_whitelist: $iteration learning runs without settling; the next run enforces the whitelist as it stands (auto_whitelist_unsettled: enforce)."
      fi
    elif [[ "$next_mode" == "learning" ]]; then
      log "Next run: learning ($stable_count/$consecutive consecutive runs without a new endpoint)."
    fi
  fi
  if [[ "$verdict" != "refused" && "$next_reason" == "unsettled" ]]; then
    unsettled_warning "$iteration" "$max_iterations" "$stable_count" "$consecutive"
  fi

  summary "### EDAMAME auto-whitelist: $verdict"
  summary ""
  summary "Artifact \`$name\`, started **$start_mode**, iteration $iteration, $stable_count consecutive runs without a new endpoint, $endpoints endpoints. Next run: **$next_mode**."
  summary ""
  if [[ -n "$past_retention" ]]; then
    summary "This job's setup was $(hours_minutes "$past_retention") before the check. The traffic of this job that ended more than 2 hours before the check may not have been checked or learned: the daemon's session list keeps a session for about 2 hours after its last packet, whether or not it is in the whitelist, and a host past 100,000 sessions drops some earlier. The result covers the sessions the daemon still held."
    summary ""
  fi
  if ((exceptions > 0)); then
    summary "| Protocol | Destination | Address | Process | Network |"
    summary "|---|---|---|---|---|"
    jq -r '.non_conforming[] | "| \(.protocol) | \(.dst_domain // "(no name)") | \(.dst_ip):\(.dst_port) | \(.process // "?") | AS\(.as_number // "?") \(.as_owner // "") |"' "$VERDICT" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
    summary ""
  fi
  if ((added_count > 0)); then
    summary "$added_count endpoint(s) added to the whitelist (\`auto_whitelist_added.json\` in the artifact)."
  fi
  if ((removed_count > 0)); then
    summary "$removed_count endpoint(s) of the stored whitelist no longer allowed by the learned one."
  fi
  if [[ "$verdict" != "refused" && "$next_reason" == "unsettled" ]]; then
    summary ""
    unsettled_summary "$iteration" "$max_iterations" "$stable_count" "$consecutive"
  fi
}

# ---------------------------------------------------------------------------
# a whitelist that has not settled
# ---------------------------------------------------------------------------

# With auto_whitelist_unsettled: learn, a whitelist that has not settled
# after auto_whitelist_max_iterations runs is not enforced: every run after
# that learns, and says so in a warning and in the job summary, with what the
# last runs added (recent_runs in the verdict, oldest first). The warning is
# one line: the counts of every run kept, and at most RECENT_NAMES_SHOWN of
# the endpoints they added, the newest run's first, each once.

# unsettled_warning ITERATION MAX_ITERATIONS STABLE_COUNT CONSECUTIVE
unsettled_warning() {
  local iteration="$1" max_iterations="$2" stable_count="$3" consecutive="$4"
  local runs counts total uncounted shown names named="" quiet busy
  runs=$(jq '.recent_runs | length' "$VERDICT")
  counts=$(jq -r '[.recent_runs[] | (.added // "?") | tostring] | join(", ")' "$VERDICT")
  # A run kept without a number of endpoints added (a state edited by hand,
  # or damaged) is shown as "?": it is not read as one that added nothing.
  total=$(jq '[.recent_runs[] | .added | numbers] | add // 0' "$VERDICT")
  uncounted=$(jq '[.recent_runs[] | select((.added | type) != "number")] | length' "$VERDICT")
  # The runs that saw nothing outside the whitelist and removed nothing, and
  # those that saw something or removed something (a run recorded without
  # its counts is neither).
  quiet=$(jq '[.recent_runs[] | select(.outside == 0 and .removed == 0)] | length' "$VERDICT")
  busy=$(jq '[.recent_runs[] | select((.outside // 0) > 0 or (.removed // 0) > 0)] | length' "$VERDICT")
  names=$(jq -r --argjson max "$RECENT_NAMES_SHOWN" "$RECENT_RUNS_JQ"'
    reduce (.recent_runs | reverse | .[] | .names[]) as $n ([]; if any(.[]; . == $n) then . else . + [$n] end)
    | .[:$max] | map(log_safe) | join(", ")' "$VERDICT")
  shown=$(jq --argjson max "$RECENT_NAMES_SHOWN" '
    reduce (.recent_runs | reverse | .[] | .names[]) as $n ([]; if any(.[]; . == $n) then . else . + [$n] end)
    | .[:$max] | length' "$VERDICT")
  # The names, when some are kept: with none, the counts say it all.
  if ((shown > 0)); then
    named=" ($names"
    if ((total > shown)); then
      named+=", and $((total - shown)) more additions"
    fi
    named+=")"
  fi
  local what
  if ((runs == 0)); then
    what="No record of what the last runs added is kept yet."
  elif ((total == 0 && uncounted == 0)); then
    if ((quiet == runs)); then
      what="The last $runs run(s) saw nothing new and added nothing."
    else
      local detail="" unknown=$((runs - quiet - busy))
      ((quiet == 0)) || detail="$quiet saw nothing new"
      if ((busy > 0)); then
        detail="${detail:+$detail, }$busy saw endpoints outside the whitelist or removed endpoints from it"
      fi
      if ((unknown > 0)); then
        detail="${detail:+$detail, }$unknown carry no record of what they saw"
      fi
      what="The last $runs run(s) added nothing: $detail."
    fi
  else
    what="What the last $runs run(s) added, oldest first: $counts endpoint(s)$named."
    if ((uncounted > 0)); then
      what+=" A ? is a run whose count was not recorded."
    fi
  fi
  warn "auto_whitelist: the whitelist has not settled after $iteration runs (auto_whitelist_max_iterations: $max_iterations). It keeps learning and is not enforced: a new endpoint does not fail the job until $consecutive consecutive runs see nothing new (now $stable_count/$consecutive). $what To enforce it as it stands, set auto_whitelist_unsettled: enforce (README, \"A whitelist that does not settle\")."
  if ((runs > 0)); then
    log "What the last runs added (oldest first):"
    jq -r "$RECENT_RUNS_JQ"' .recent_runs[] | "  iteration \(.iteration // "?") (run \(.run_id // "?" | log_safe)): \(.outside // "?") outside the whitelist, \(.added // "?") added, \(.removed // "?") removed\(if (.names | length) > 0 then ": " + (.names | map(log_safe) | join(", ")) else "" end)\(if ((.added // 0) > (.names | length)) then " ... and \((.added // 0) - (.names | length)) more" else "" end)"' "$VERDICT"
  fi
}

# unsettled_summary ITERATION MAX_ITERATIONS STABLE_COUNT CONSECUTIVE: the
# same in the job summary, with a row per run kept. A name is shown in a code
# span: a backtick in it becomes ', and | is escaped for the table.
unsettled_summary() {
  local iteration="$1" max_iterations="$2" stable_count="$3" consecutive="$4"
  summary "**The whitelist has not settled after $iteration runs** (\`auto_whitelist_max_iterations\`: $max_iterations). It keeps learning and is not enforced: a new endpoint does not fail the job until $consecutive consecutive runs see nothing new (now $stable_count/$consecutive). To enforce it as it stands, set \`auto_whitelist_unsettled: enforce\`."
  summary ""
  if [[ "$(jq '.recent_runs | length' "$VERDICT")" == "0" ]]; then
    summary "No record of what the last runs added is kept yet."
    return 0
  fi
  summary "What the last runs added (oldest first):"
  summary ""
  summary "| Iteration | Run | Outside | Added | Removed | Endpoints added |"
  summary "|---|---|---|---|---|---|"
  jq -r --argjson max "$RECENT_NAMES_SHOWN" '
    def cell: gsub("`"; "'"'"'") | gsub("[|]"; "\\|");
    .recent_runs[]
    | (.names[:$max] | map("`" + cell + "`") | join(", ")) as $shown
    | ((.added // 0) - ([(.names | length), $max] | min)) as $more
    | "| \(.iteration // "?") | \(.run_id // "?" | cell) | \(.outside // "?") | \(.added // "?") | \(.removed // "?") | \($shown)\(if $more > 0 then " and \($more) more" else "" end) |"' \
    "$VERDICT" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
  summary ""
}

# ---------------------------------------------------------------------------
# finalize
# ---------------------------------------------------------------------------

finalize() {
  [[ -f "$VERDICT" ]] || return 0
  local verdict name
  verdict=$(jq -r '.verdict' "$VERDICT")
  name=$(jq -r '.artifact_name' "$CONFIG" 2>/dev/null || printf '?')
  case "$verdict" in
    violation)
      printf '::error::auto_whitelist: %s endpoint(s) this job contacted are not in the enforced whitelist (%s).\n' "$(jq '.non_conforming | length' "$VERDICT")" "$name"
      log ""
      log "This can be a supply chain compromise (a dependency or build step calling out) or a legitimate new endpoint."
      log "Review the endpoints listed above. To accept them:"
      log "  - rerun with promote_exceptions: true (they are added without review; the list is kept in the artifact), or"
      log "  - delete the artifact $name to learn this pool's whitelist again:"
      log "      gh api repos/${GITHUB_REPOSITORY:-OWNER/REPO}/actions/artifacts?name=$name --jq '.artifacts[].id' | xargs -I {} gh api -X DELETE repos/${GITHUB_REPOSITORY:-OWNER/REPO}/actions/artifacts/{}"
      exit 1
      ;;
    refused)
      fail "auto_whitelist: this job's traffic could not be checked against the whitelist: $(jq -r "$RECENT_RUNS_JQ"' .error // "unknown error" | log_text' "$VERDICT"). Nothing is certified."
      ;;
    *) return 0 ;;
  esac
}

case "${1:-}" in
  setup) setup ;;
  teardown) teardown ;;
  finalize) finalize ;;
  *)
    printf 'usage: %s setup|teardown|finalize\n' "$0" >&2
    exit 2
    ;;
esac
