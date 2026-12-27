# shellcheck shell=bash
# How tests/run_adversarial_lima.sh reads the get-sessions gate of a
# scenario. Sourced by that script and by tests/test_adversarial_gate_outcome.sh.

# What the gate's exit code says about a scenario. get-sessions exits 0
# (no violation), 1 (a violation), 2 (a check could not certify: the capture
# is not running, or the daemon did not answer) or 3 and up (an error). Exit
# 2 is its own outcome, "refused": the gate saw nothing it could certify, so
# the scenario is neither enforced nor missed. The same holds in learning
# mode, where the runner calls plain get-sessions (no failure required): an
# exit 2 is refused, 3 or more an error.
#   gate_outcome <require_failure> <exit code>
#   -> enforced | missed | violation | clean | refused | error
gate_outcome() {
  local require_failure="$1"
  local exit_code="$2"
  case "$exit_code" in
    0) if [[ "$require_failure" == "true" ]]; then echo missed; else echo clean; fi ;;
    1) if [[ "$require_failure" == "true" ]]; then echo enforced; else echo violation; fi ;;
    2) echo refused ;;
    *) echo error ;;
  esac
}

# The reason a gate outcome adds to a scenario's failed assertions, if any.
#   gate_reason <gate outcome> <exit code>
gate_reason() {
  case "$1" in
    missed) echo "expected_nonzero_exit" ;;
    refused) echo "gate_refused" ;;
    error) echo "gate_error_exit_$2" ;;
    *) ;;
  esac
}

# A scenario's outcome: refused when its gate refused (whatever else failed:
# without a certified gate its evidence proves nothing), else fail when any
# assertion failed, else pass.
#   scenario_outcome <gate outcome> <pass: true|false>
scenario_outcome() {
  if [[ "$1" == "refused" ]]; then
    echo refused
  elif [[ "$2" == "true" ]]; then
    echo pass
  else
    echo fail
  fi
}

# The run's exit code: 1 when a scenario failed, else 2 when one was refused
# (nothing failed, but not every scenario was certified), else 0.
#   run_exit_code <fail count> <refused count>
run_exit_code() {
  if [[ "$1" -gt 0 ]]; then
    echo 1
  elif [[ "$2" -gt 0 ]]; then
    echo 2
  else
    echo 0
  fi
}
