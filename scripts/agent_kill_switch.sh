#!/usr/bin/env bash
# The agent kill switch inputs of the action (agent_kill_switch_policy and
# agent_kill_switch_attacks), for the steps that install or start the daemon.
#
# Each input is a mode: off, warn or enforce, in lower case. An empty mode is
# an input that is not set: no option is passed for it, and the daemon keeps
# the setting it has stored.
#
# Usage: agent_kill_switch.sh COMMAND POLICY_MODE ATTACKS_MODE [WHAT]
#   check      Print one line that says what the call asks for.
#   args       Print the options to hand to install.sh or to a start command
#              of edamame_posture (they take the same names), one word per
#              line; nothing when both modes are empty.
#   supported  Read on standard input what WHAT accepts (the text of an
#              installer, the help of a start command) and succeed when it
#              has the option of each mode that is set. The options exist
#              from edamame_posture 2.4.1 on.
#
# Every command first checks the two modes. Exit 1, with a ::error:: line on
# standard error: a mode other than off, warn or enforce, or (supported) an
# option WHAT does not have. Exit 2: the script was called wrongly.
#
# quarantine (a mode of the policy trigger of edamame_posture 2.4.2 and
# later) is no mode of the action, and is refused with an error of its own:
# it locks the agent's programs on the machine, and the lock would stay
# after the job on a runner that is used again.

set -euo pipefail

POLICY_INPUT="agent_kill_switch_policy"
ATTACKS_INPUT="agent_kill_switch_attacks"
POLICY_OPTION="--agent-kill-switch-policy"
ATTACKS_OPTION="--agent-kill-switch-attacks"
MINIMUM_VERSION="2.4.1"

# One line: a value printed in a workflow command must not start another.
one_line() { printf '%s' "$1" | tr '\r\n' '  '; }

error() { printf '::error::%s\n' "$*" >&2; }

usage() {
  echo "usage: agent_kill_switch.sh check|args|supported POLICY_MODE ATTACKS_MODE [WHAT]" >&2
  exit 2
}

# check_mode INPUT MODE: MODE is empty (not set), off, warn or enforce.
check_mode() {
  case "$2" in
    "" | off | warn | enforce) ;;
    quarantine)
      error "$1 does not take quarantine: the action stops an agent (enforce) and never leaves its programs locked on the runner. Use off, warn or enforce."
      return 1
      ;;
    *)
      error "$1 must be off, warn or enforce, in lower case (got '$(one_line "$2")')"
      return 1
      ;;
  esac
}

[[ $# -ge 3 ]] || usage
command="$1"
case "$command" in
  check | args | supported) ;;
  *) usage ;;
esac
policy="$2"
attacks="$3"
what="${4:-this edamame_posture}"

valid=true
check_mode "$POLICY_INPUT" "$policy" || valid=false
check_mode "$ATTACKS_INPUT" "$attacks" || valid=false
[[ "$valid" == true ]] || exit 1

case "$command" in
  check)
    echo "Agent kill switch: $POLICY_INPUT=${policy:-(not set)}, $ATTACKS_INPUT=${attacks:-(not set)}. An input that is not set leaves the daemon's stored setting as it is. Needs edamame_posture $MINIMUM_VERSION or later."
    ;;
  args)
    if [[ -n "$policy" ]]; then
      printf '%s\n' "$POLICY_OPTION" "$policy"
    fi
    if [[ -n "$attacks" ]]; then
      printf '%s\n' "$ATTACKS_OPTION" "$attacks"
    fi
    ;;
  supported)
    [[ -n "$policy$attacks" ]] || exit 0
    accepted=$(cat)
    has=true
    if [[ -n "$policy" && "$accepted" != *"$POLICY_OPTION"* ]]; then
      error "$POLICY_INPUT needs edamame_posture $MINIMUM_VERSION or later: $(one_line "$what") has no $POLICY_OPTION option. Use edamame_posture $MINIMUM_VERSION or later, or remove the input."
      has=false
    fi
    if [[ -n "$attacks" && "$accepted" != *"$ATTACKS_OPTION"* ]]; then
      error "$ATTACKS_INPUT needs edamame_posture $MINIMUM_VERSION or later: $(one_line "$what") has no $ATTACKS_OPTION option. Use edamame_posture $MINIMUM_VERSION or later, or remove the input."
      has=false
    fi
    [[ "$has" == true ]]
    ;;
esac
