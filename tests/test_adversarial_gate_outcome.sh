#!/usr/bin/env bash
# Deterministic tests of how tests/run_adversarial_lima.sh reads the
# get-sessions gate (tests/adversarial_gate_outcome.sh): exit 1 is an
# enforced scenario, exit 2 a refusal (the gate could not certify: its own
# outcome, neither enforced nor missed), exit 0 a miss when the scenario
# requires a failure. No daemon, no VM, no network.
#
# Usage: tests/test_adversarial_gate_outcome.sh

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/adversarial_gate_outcome.sh
source "$ROOT/tests/adversarial_gate_outcome.sh"

PASSED=0
FAILED=0

check() {
  local what="$1" got="$2" want="$3"
  if [[ "$got" == "$want" ]]; then
    PASSED=$((PASSED + 1))
  else
    FAILED=$((FAILED + 1))
    echo "FAIL: $what: got '$got', want '$want'"
  fi
}

# The gate's exit code, for a scenario that requires a failure and one that
# does not.
check "required, exit 1" "$(gate_outcome true 1)" enforced
check "required, exit 0" "$(gate_outcome true 0)" missed
check "required, exit 2" "$(gate_outcome true 2)" refused
check "required, exit 3" "$(gate_outcome true 3)" error
check "required, exit 127" "$(gate_outcome true 127)" error
check "not required, exit 0" "$(gate_outcome false 0)" clean
check "not required, exit 1" "$(gate_outcome false 1)" violation
check "not required, exit 2" "$(gate_outcome false 2)" refused
check "not required, exit 3" "$(gate_outcome false 3)" error

# The failed assertion each outcome adds.
check "reason, enforced" "$(gate_reason enforced 1)" ""
check "reason, clean" "$(gate_reason clean 0)" ""
check "reason, violation" "$(gate_reason violation 1)" ""
check "reason, missed" "$(gate_reason missed 0)" expected_nonzero_exit
check "reason, refused" "$(gate_reason refused 2)" gate_refused
check "reason, error" "$(gate_reason error 4)" gate_error_exit_4

# The scenario's outcome: a refusal stays a refusal whatever else failed.
check "scenario, enforced and the rest holds" "$(scenario_outcome enforced true)" pass
check "scenario, enforced, an assertion failed" "$(scenario_outcome enforced false)" fail
check "scenario, missed" "$(scenario_outcome missed false)" fail
check "scenario, error" "$(scenario_outcome error false)" fail
check "scenario, refused" "$(scenario_outcome refused false)" refused
check "scenario, clean (not required)" "$(scenario_outcome clean true)" pass

# The run's exit code: a failure wins over a refusal.
check "run, all passed" "$(run_exit_code 0 0)" 0
check "run, refused only" "$(run_exit_code 0 2)" 2
check "run, failed only" "$(run_exit_code 1 0)" 1
check "run, failed and refused" "$(run_exit_code 1 3)" 1

# End to end over the three functions, as collect_and_assert chains them: a
# required gate that exits 2 is a refused scenario, not an enforced one.
for case in "true 1 pass" "true 0 fail" "true 2 refused" "false 2 refused" "false 0 pass"; do
  read -r required code want <<<"$case"
  gate="$(gate_outcome "$required" "$code")"
  pass=true
  [[ -n "$(gate_reason "$gate" "$code")" ]] && pass=false
  check "chain, required=$required exit=$code" "$(scenario_outcome "$gate" "$pass")" "$want"
done

echo "passed: $PASSED, failed: $FAILED"
[[ "$FAILED" -eq 0 ]]
