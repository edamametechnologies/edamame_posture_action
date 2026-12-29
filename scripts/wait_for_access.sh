#!/usr/bin/env bash
# Waits until this runner can read the repository the job needs, for the
# action's wait_for_api and wait_for_https inputs.
#
# In an organization with an IP allow list, GitHub refuses a hosted runner
# until EDAMAME Hub has listed its address, which can take more than ten
# minutes. The first answer that is not a refusal does not end that: in the
# first minutes the runner's entry can be taken off the list and put back, a
# few seconds each time, and a clone that falls in such a gap is refused. So
# the wait ends when the access has held for HOLD seconds without a refusal
# (0: at the first answer). A repository anyone can read is not guarded by the
# list, and its first answer ends the wait.
#
#   wait_for_access.sh api HOLD     asks the REST API through gh: the
#                                   repository WAIT_REPOSITORY, or this
#                                   workflow run when it is empty.
#   wait_for_access.sh https HOLD   asks what a clone of WAIT_REPOSITORY asks:
#                                   the address of its refs, then git
#                                   ls-remote, with the token. Without git,
#                                   the first one only.
#
# Exits 0 when access is granted, 1 when it is not after about 19 minutes,
# with the reason. Access that works when the time is up, but has not held
# that long, is reported in a warning and is not a failure.
#
# Reads: GH_TOKEN (api), ACTION_TOKEN (https), WAIT_REPOSITORY,
# GITHUB_REPOSITORY, GITHUB_RUN_ID, GITHUB_SERVER_URL, RUNNER_TEMP. The token
# is on no command line.
set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

LIMIT=1140 # 19 minutes
RETRY=60   # between two refused attempts, while access was never granted
STEP=10    # between two attempts once it was granted

fail() {
  echo "::error::$*"
  exit 1
}

mode="${1:-}"
case "$mode" in
  api) what="API" client=gh ;;
  https) what="HTTPS" client=curl ;;
  *) fail "wait_for_access.sh: say api or https" ;;
esac
command -v "$client" > /dev/null 2>&1 \
  || fail "wait_for_$mode needs $client, which is not on this job's PATH: install it before this action runs"
hold="${2:-}"
[[ "$hold" =~ ^[0-9]{1,3}$ ]] || fail "wait_for_access.sh: say for how many seconds the access must hold"
repository="${WAIT_REPOSITORY:-}"
if [[ -n "$repository" && ! "$repository" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
  fail "wait_repository must be a repository name: owner/name"
fi

work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/edamame-wait.XXXXXX")" && [[ -d "$work" ]] \
  || fail "could not create a temporary directory"
trap 'rm -rf "$work"' EXIT

# What GitHub answered, on one line, without the user part of a URL.
one_line() { LC_ALL=C tr '\r\n\t' '   ' | LC_ALL=C sed 's#://[^/@ ]*@#://#g; s/  */ /g' | LC_ALL=C cut -c1-600; }

refusal=""
public=false

# --- api -----------------------------------------------------------------------
if [[ "$mode" == api ]]; then
  if [[ -n "$repository" ]]; then
    target="repos/$repository"
  else
    target="repos/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-}"
    repository="${GITHUB_REPOSITORY:-}"
  fi
fi
probe_api() {
  local private
  if private=$(gh api "$target" --jq '(.repository // .).private' 2> "$work/answer"); then
    [[ "$private" != false ]] || public=true
    return 0
  fi
  refusal="$(one_line < "$work/answer")"
  return 1
}

# --- https ---------------------------------------------------------------------
server="${GITHUB_SERVER_URL:-https://github.com}"
server="${server%/}"
if [[ "$mode" == https ]]; then
  repository="${repository:-${GITHUB_REPOSITORY:-}}"
  url="$server/$repository.git"
  # The endpoint a clone starts with: github.com answers 301 to any
  # `<repo>.git` URL, even one that does not exist.
  refs="$url/info/refs?service=git-upload-pack"
  target="$url"
fi
refs_status() { # refs_status [the token]
  if [[ -n "${1:-}" ]]; then
    # Through a config on the standard input, never argv.
    printf 'user = "x-access-token:%s"\n' "$1" \
      | curl -s -o "$work/answer" -w '%{http_code}' --max-time 30 --config - "$refs"
  else
    curl -s -o "$work/answer" -w '%{http_code}' --max-time 30 "$refs"
  fi
}
# As a clone in a later step does it, with the action's token and nothing of
# the account's: no other credential helper, no header a checkout step left,
# no rewrite of the URL, no question.
git_reads() {
  # shellcheck disable=SC2016  # expanded by the shell git starts
  local helper='!f() { [ "$1" = get ] && [ -n "$ACTION_TOKEN" ] && printf "username=x-access-token\npassword=%s\n" "$ACTION_TOKEN"; :; }; f'
  (
    cd "$work" || exit 1
    export GIT_TERMINAL_PROMPT=0 GIT_ASKPASS='' SSH_ASKPASS='' GCM_INTERACTIVE=never GIT_CEILING_DIRECTORIES="$work"
    git -c credential.helper= -c "credential.helper=$helper" -c "url.$url.insteadOf=$url" \
      -c "http.$server/.extraheader=" -c http.lowSpeedLimit=1 -c http.lowSpeedTime=30 \
      ls-remote "$url" HEAD
  ) > "$work/refs" 2> "$work/answer"
}
probe_https() {
  local status
  : > "$work/answer"
  status="$(refs_status "${ACTION_TOKEN:-}")"
  if [[ "$status" != 200 ]]; then
    refusal="HTTP status ${status:-000}: $(one_line < "$work/answer")"
    return 1
  fi
  if command -v git > /dev/null 2>&1 && ! git_reads; then
    refusal="git ls-remote: $(one_line < "$work/answer")"
    return 1
  fi
  return 0
}
readable_by_anyone() {
  if [[ "$mode" == https && "$(refs_status)" == 200 ]]; then public=true; fi
  [[ "$public" == true ]]
}

# --- the wait ------------------------------------------------------------------
now() { date +%s; }
minutes() { echo "$(($1 / 60)) minutes and $(($1 % 60)) seconds"; }

echo "Waiting for GitHub $what access to be granted..."
echo "This runs after the daemon has started and connected, so that EDAMAME Hub can allow this runner's address."
echo "Probing: $target"

start=$(now)
attempts=0
granted="" # when access was granted, and not refused since
ever=false
while :; do
  attempts=$((attempts + 1))
  if "probe_$mode"; then
    at=$(now)
    if [[ -z "$granted" ]]; then
      granted=$at
      echo "Attempt $attempts: [OK] access granted after $(minutes $((at - start)))."
      if [[ "$ever" == false ]] && readable_by_anyone; then
        echo "Anyone can read $repository: an IP allow list does not guard it, so this says nothing of a private repository (see wait_repository)."
        break
      fi
      ever=true
      if ((hold > 0)); then echo "Checking that it holds for $hold seconds..."; fi
    fi
    ((at - granted < hold)) || break
    if ((at - start + STEP > LIMIT)); then
      echo "::warning::$what access to $repository works, but the time to wait is up and it was refused less than $hold seconds ago: a later step can be refused again."
      break
    fi
    sleep "$STEP"
    continue
  fi
  at=$(now)
  pause=$RETRY
  if [[ "$ever" == true ]]; then
    pause=$STEP
    echo "Attempt $attempts: [WARNING] access was granted and is refused again."
  else
    echo "Attempt $attempts: [WARNING] access not granted yet."
  fi
  granted=""
  printf 'GitHub answered: %s\n' "$refusal" | bash "$here/log_filter.sh"
  if ((at - start < LIMIT && at - start + pause > LIMIT)); then
    pause=$((LIMIT - (at - start))) # the last attempt is made when the time is up
  fi
  if ((at - start >= LIMIT)); then
    echo "[ERROR] $what access was not granted in $(minutes $((at - start))), $attempts attempts."
    case "$refusal" in
      *"IP allow list"*)
        fail "GitHub refuses this runner's address for $repository: the organization's IP allow list does not hold it. EDAMAME Hub adds it once the daemon is connected (edamame_user, edamame_domain, edamame_pin, edamame_id): check there that the device of this runner is listed and conforms to the policy." ;;
      *"HTTP status 401"* | *"HTTP status 403"* | *"HTTP status 404"* | *"(HTTP 401)"* | *"(HTTP 403)"* | *"(HTTP 404)"* | *"not found"* | *"Authentication failed"*)
        fail "The token cannot read $repository, or there is no such repository. The default token reads the workflow's own repository only: give another one in the input token, or another repository in wait_repository. GitHub's answer is above." ;;
      *)
        fail "$what access to $repository was not granted. GitHub's last answer is above." ;;
    esac
  fi
  echo "Trying again in $pause seconds..."
  sleep "$pause"
done
echo "Time taken to grant access: $(minutes $(($(now) - start)))."
