#!/usr/bin/env bash
# Says when the custom whitelist a call of the action loads takes the place of
# a named whitelist (github_ubuntu, ...).
#
# The daemon loads custom_whitelist in place of the named whitelist: the two
# are not merged. A daemon started with a whitelist name also runs its live
# whitelist check (the action passes --fail-on-whitelist with `whitelist` or
# `check_whitelist`, and posture turns it on for any name; cancel_on_violation
# acts on it): that check stays on, and from then on it checks the whitelist
# loaded in the named one's place. A daemon started with neither (a whitelist
# applied later with set-whitelist) has no live check, and one an earlier job
# started on a persistent runner has whatever that job gave it: the warning
# says "if".
#
# Usage: whitelist_replaced.sh LOADS [PATH [NAME [CANCEL]]]
#   LOADS   what the call loads: auto (the auto-whitelist), custom (the custom
#           whitelist from PATH), or auto+custom (both are set: the custom
#           whitelist from PATH is loaded after the auto-whitelist, and
#           applies).
#   NAME    the call's `whitelist` input. Empty in a later call of the action
#           in the job: the warning then names the named whitelist an earlier
#           call applied, as the request file records it
#           ($RUNNER_TEMP/edamame-whitelist-request.json, kind "named"). A
#           call that recorded what it loads first (custom, auto) says
#           nothing more.
#   CANCEL  the call's cancel_on_violation: with the auto-whitelist, the
#           warning adds what the live check does to learning runs. In a later
#           call, the cancel_on_violation the request file records with the
#           named whitelist (written by the step "Apply this job's
#           whitelist") decides instead.
#
# Prints at most one ::warning:: line and always exits 0: it changes nothing.

set -u

# jq.exe on Windows ends lines with CR LF.
jq() { command jq "$@" | tr -d '\r'; }

# One line: a value printed in a workflow command must not start another.
one_line() { printf '%s' "$1" | tr '\r\n' '  '; }

loads="${1:-}"
path=$(one_line "${2:-}")
name=$(one_line "${3:-}")
cancel="${4:-}"

case "$loads" in
  auto)
    inputs="auto_whitelist"
    what="the auto-whitelist"
    checks="the auto-whitelist"
    ;;
  custom)
    inputs="set_custom_whitelists with custom_whitelists_path"
    what="the custom whitelist from $path"
    checks="the custom whitelist"
    ;;
  auto+custom)
    inputs="auto_whitelist and set_custom_whitelists with custom_whitelists_path"
    what="the custom whitelist from $path (loaded after the auto-whitelist)"
    checks="the custom whitelist"
    ;;
  *)
    exit 0
    ;;
esac
readme='(README, "Combining with Default Whitelists")'
live="If the daemon was started with a whitelist name or with check_whitelist, its live whitelist check (which cancel_on_violation acts on) is on and then checks $checks"
# learning CANCEL: what the live check does to learning runs, when the
# auto-whitelist is what it checks and cancel_on_violation was asked for.
learning() {
  if [[ "$loads" == "auto" && "$1" == "true" ]]; then
    printf '%s' "; if it was also started with cancel_on_violation, a learning run is then cancelled at its first endpoint not learned yet (the first learning run's whitelist is empty)"
  fi
}

if [[ -n "$name" ]]; then
  echo "::warning::whitelist ('$name') is set together with $inputs: $what applies in place of '$name'; the two are not merged. $live$(learning "$cancel") $readme."
  exit 0
fi

# A later call: the named whitelist an earlier call of the action applied,
# if the request file still says so.
request="${RUNNER_TEMP:-}/edamame-whitelist-request.json"
[[ -n "${RUNNER_TEMP:-}" && -f "$request" ]] || exit 0
kind=$(jq -r 'if type == "object" and (.kind | type) == "string" then .kind else "" end' "$request" 2>/dev/null) || kind=""
[[ "$kind" == "named" ]] || exit 0
earlier=$(jq -r 'if (.name | type) == "string" then .name else "" end' "$request" 2>/dev/null) || earlier=""
earlier=$(one_line "$earlier")
[[ -n "$earlier" ]] || exit 0
recorded_cancel=$(jq -r 'if type == "object" and .cancel_on_violation == true then "true" else "" end' "$request" 2>/dev/null) || recorded_cancel=""
echo "::warning::whitelist '$earlier', which an earlier call of the action applied in this job, is replaced by $what; the two are not merged. $live$(learning "$recorded_cancel") $readme."
exit 0
