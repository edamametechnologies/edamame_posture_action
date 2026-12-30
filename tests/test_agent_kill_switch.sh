#!/usr/bin/env bash
# Deterministic tests of the agent kill switch inputs (agent_kill_switch_policy,
# agent_kill_switch_attacks): scripts/agent_kill_switch.sh, and the lines of
# action.yml that call it, run as they are: the first step (a wrong value
# stops the action before anything is installed or started), the options
# added to the installer's arguments and to the disconnected start's, and the
# refusal of an installer or a binary that does not have the options. The
# posture CLI and the installer are stubs: no daemon, no install, no network.
# bash and awk only.
#
# Usage: tests/test_agent_kill_switch.sh

# shellcheck disable=SC2016  # the quoted texts are lines of action.yml, looked up as they are
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/agent_kill_switch.sh"
ACTION="$ROOT/action.yml"
BASE="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
WORK="$(mktemp -d "${BASE%/}/agent_kill_switch_test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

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

# has WHAT TEXT PART: TEXT holds PART.
has() {
  if [[ "$2" == *"$3"* ]]; then
    PASSED=$((PASSED + 1))
  else
    FAILED=$((FAILED + 1))
    echo "FAIL: $1: '$3' is not in '$2'"
  fi
}

NL=$'\n'
POLICY="--agent-kill-switch-policy"
ATTACKS="--agent-kill-switch-attacks"

# script ARGS...: run the script with nothing to read; OUT, ERR and RC are its
# standard output, its error output and its exit code.
script() {
  OUT=$(bash "$SCRIPT" "$@" 2> "$WORK/err" < /dev/null)
  RC=$?
  ERR=$(cat "$WORK/err")
}

# script_reading FILE ARGS...: the same, with FILE as its standard input.
script_reading() {
  local file="$1"
  shift
  OUT=$(bash "$SCRIPT" "$@" 2> "$WORK/err" < "$file")
  RC=$?
  ERR=$(cat "$WORK/err")
}

errors() { grep -c '^::error::' "$WORK/err" || true; }

# --- the script: the options of each input ------------------------------------

for mode in off warn enforce; do
  script args "$mode" ""
  check "args, policy $mode alone: exit" "$RC" 0
  check "args, policy $mode alone: the option and its value" "$OUT" "$POLICY$NL$mode"
  check "args, policy $mode alone: no error" "$ERR" ""

  script args "" "$mode"
  check "args, attacks $mode alone: exit" "$RC" 0
  check "args, attacks $mode alone: the option and its value" "$OUT" "$ATTACKS$NL$mode"
  check "args, attacks $mode alone: no error" "$ERR" ""
done

script args enforce warn
check "args, both: exit" "$RC" 0
check "args, both: the two options, policy first" "$OUT" "$POLICY${NL}enforce$NL$ATTACKS${NL}warn"

script args off off
check "args, both off: off is passed, it is not the same as not set" "$OUT" "$POLICY${NL}off$NL$ATTACKS${NL}off"

script args "" ""
check "args, neither: exit" "$RC" 0
check "args, neither: nothing is passed" "$OUT" ""

# --- the script: a wrong value --------------------------------------------------

for wrong in Enforce ENFORCE Warn OFF on true false kill "enforce " " warn" "off warn" "--agent-kill-switch-policy"; do
  script args "$wrong" ""
  check "args, policy '$wrong': exit 1" "$RC" 1
  check "args, policy '$wrong': no option is printed" "$OUT" ""
  check "args, policy '$wrong': one error" "$(errors)" 1
  has "args, policy '$wrong': the error names the input" "$ERR" "::error::agent_kill_switch_policy must be off, warn or enforce"
  has "args, policy '$wrong': the error shows the value" "$ERR" "(got '$wrong')"

  script args "" "$wrong"
  check "args, attacks '$wrong': exit 1" "$RC" 1
  check "args, attacks '$wrong': no option is printed" "$OUT" ""
  has "args, attacks '$wrong': the error names the input" "$ERR" "::error::agent_kill_switch_attacks must be off, warn or enforce"
done

script args enforce bogus
check "args, a right policy and a wrong attacks: exit 1" "$RC" 1
check "args, a right policy and a wrong attacks: no option is printed" "$OUT" ""

script args nope bogus
check "args, both wrong: exit 1" "$RC" 1
check "args, both wrong: an error for each" "$(errors)" 2

# quarantine is a mode of edamame_posture 2.4.2 and not one of the action:
# refused by every command, for both inputs, with an error that says why and
# what to use, and no option is printed. Other spellings of it are wrong
# values like the others.
QUARANTINE_ERROR="does not take quarantine: the action stops an agent (enforce) and never leaves its programs locked on the runner. Use off, warn or enforce."
for command in check args supported; do
  script "$command" quarantine "" "the installer"
  check "$command, policy quarantine: exit 1" "$RC" 1
  check "$command, policy quarantine: nothing else is printed" "$OUT" ""
  check "$command, policy quarantine: the error" "$ERR" "::error::agent_kill_switch_policy $QUARANTINE_ERROR"
  script "$command" warn quarantine "the installer"
  check "$command, attacks quarantine: exit 1" "$RC" 1
  check "$command, attacks quarantine: nothing else is printed" "$OUT" ""
  check "$command, attacks quarantine: the error" "$ERR" "::error::agent_kill_switch_attacks $QUARANTINE_ERROR"
done
script args Quarantine ""
check "args, policy Quarantine: exit 1" "$RC" 1
has "args, policy Quarantine: a wrong value" "$ERR" "must be off, warn or enforce, in lower case (got 'Quarantine')"

# A value with a line break is printed on one line: it cannot start a
# workflow command of its own.
script args "x${NL}::error::forged" ""
check "args, a value with a line break: exit 1" "$RC" 1
check "args, a value with a line break: one line that starts a command" "$(errors)" 1
check "args, a value with a line break: one line in all" "$(grep -c '' "$WORK/err")" 1

# --- the script: check ----------------------------------------------------------

script check warn ""
check "check, a right value: exit" "$RC" 0
has "check, a right value: says what is asked" "$OUT" "agent_kill_switch_policy=warn, agent_kill_switch_attacks=(not set)"
has "check, a right value: names the version" "$OUT" "edamame_posture 2.4.1 or later"
script check warn Enforce
check "check, a wrong value: exit 1" "$RC" 1
check "check, a wrong value: prints nothing else" "$OUT" ""
has "check, a wrong value: the error" "$ERR" "::error::agent_kill_switch_attacks must be off, warn or enforce, in lower case (got 'Enforce')"

# --- the script: what an installer or a binary accepts --------------------------

printf '%s\n' '    --agent-kill-switch-policy)' '    --agent-kill-switch-attacks)' > "$WORK/has_both"
printf '%s\n' '      --agent-kill-switch-policy <MODE>' > "$WORK/has_policy"
printf '%s\n' '    --agentic-mode)' '    --cancel-on-violation)' > "$WORK/has_none"
: > "$WORK/empty"

script_reading "$WORK/has_both" supported enforce warn "the installer"
check "supported, both asked, both there: exit" "$RC" 0
check "supported, both asked, both there: no error" "$ERR" ""

script_reading "$WORK/has_none" supported enforce warn "the installer"
check "supported, both asked, none there: exit 1" "$RC" 1
check "supported, both asked, none there: an error for each" "$(errors)" 2
has "supported, none there: the policy error names the version and what lacks the option" "$ERR" \
  "::error::agent_kill_switch_policy needs edamame_posture 2.4.1 or later: the installer has no $POLICY option."
has "supported, none there: the attacks error" "$ERR" \
  "::error::agent_kill_switch_attacks needs edamame_posture 2.4.1 or later: the installer has no $ATTACKS option."

script_reading "$WORK/has_policy" supported enforce "" "the installer"
check "supported, policy asked and there: exit" "$RC" 0
script_reading "$WORK/has_policy" supported "" warn "the installer"
check "supported, attacks asked, only policy there: exit 1" "$RC" 1
check "supported, attacks asked, only policy there: one error" "$(errors)" 1
script_reading "$WORK/has_policy" supported enforce warn "the installer"
check "supported, both asked, only policy there: exit 1" "$RC" 1
check "supported, both asked, only policy there: one error, for attacks" "$(errors)" 1

script_reading "$WORK/empty" supported off "" "the installer"
check "supported, off asked, nothing there: exit 1 (off is an option too)" "$RC" 1
script_reading "$WORK/has_none" supported "" "" "the installer"
check "supported, nothing asked: exit" "$RC" 0
check "supported, nothing asked: no error" "$ERR" ""
script_reading "$WORK/has_both" supported bogus "" "the installer"
check "supported, a wrong value: exit 1" "$RC" 1
has "supported, a wrong value: the error is the value's" "$ERR" "must be off, warn or enforce"

# --- the script: called wrongly ---------------------------------------------------

script
check "no argument: exit 2" "$RC" 2
script args enforce
check "a mode missing: exit 2" "$RC" 2
script start enforce warn
check "an unknown command: exit 2" "$RC" 2
check "an unknown command: nothing printed" "$OUT" ""

# --- action.yml -----------------------------------------------------------------

# step_index NAME: the position of the step NAME among action.yml's steps, or
# 0 when there is none.
step_index() {
  awk -v name="$1" '
    /^    - name: / { n++; line = $0; sub(/\r$/, "", line); sub(/^    - name: /, "", line)
                      if (line == name) { print n; found = 1; exit } }
    END { if (!found) print 0 }
  ' "$ACTION"
}

# step_body NAME: the script of the step NAME.
step_body() {
  awk -v name="$1" '
    { line = $0; sub(/\r$/, "", line) }
    line ~ /^    - name: / { if (inside) exit; inside = (line == "    - name: " name); body = 0; next }
    inside && line ~ /^      run: \|/ { body = 1; next }
    inside && body && line ~ /^      [a-z-]+:/ { exit }
    inside && body { sub(/^        /, "", line); print line }
  ' "$ACTION"
}

# block N FROM TO: the Nth run of lines of action.yml from a line that holds
# FROM to the next line that holds TO.
block() {
  awk -v n="$1" -v from="$2" -v to="$3" '
    { line = $0; sub(/\r$/, "", line) }
    !inside && index(line, from) { seen++; if (seen == n) inside = 1 }
    inside { print line }
    inside && index(line, to) { exit }
  ' "$ACTION"
}

# line_of N TEXT: the number of the Nth line of action.yml that holds TEXT, or 0.
line_of() {
  awk -v n="$1" -v text="$2" '
    index($0, text) { seen++; if (seen == n) { print NR; found = 1; exit } }
    END { if (!found) print 0 }
  ' "$ACTION"
}

# input_default NAME: the default action.yml declares for the input NAME.
input_default() {
  awk -v name="$1" '
    { line = $0; sub(/\r$/, "", line) }
    line ~ /^[a-z]/ { ininputs = (line == "inputs:") }
    ininputs && line ~ /^  [a-z_]+:/ { inside = (line == "  " name ":") }
    ininputs && inside && line ~ /^    default: / { sub(/^    default: /, "", line); print line; exit }
  ' "$ACTION"
}

# as_a_step FILE [VAR=value...]: run FILE as GitHub runs a composite bash
# step; STEP_OUT is what it printed (both outputs), STEP_RC its exit code.
as_a_step() {
  local file="$1"
  shift
  STEP_OUT=$(env GITHUB_ACTION_PATH="$ROOT" "$@" bash --noprofile --norc -eo pipefail "$file" 2>&1 < /dev/null)
  STEP_RC=$?
}

check "action.yml declares agent_kill_switch_policy, empty by default" "$(input_default agent_kill_switch_policy)" '""'
check "action.yml declares agent_kill_switch_attacks, empty by default" "$(input_default agent_kill_switch_attacks)" '""'

# The check is the action's first step: before the dependencies, the install
# and the start.
check "the check of the inputs is the first step" "$(step_index "Check the agent kill switch inputs")" 1
check "the step runs when either input is set" \
  "$(grep -cxF "      if: \${{ inputs.agent_kill_switch_policy != '' || inputs.agent_kill_switch_attacks != '' }}" "$ACTION")" 1

step_body "Check the agent kill switch inputs" > "$WORK/check_step.sh"
check "the first step has a script" "$(grep -cF 'agent_kill_switch.sh" check ' "$WORK/check_step.sh")" 1
for row in "enforce||0" "|warn|0" "off|enforce|0" "Enforce||1" "|kill|1" "warn|ON|1" "quarantine||1" "enforce|quarantine|1"; do
  IFS='|' read -r policy attacks want <<< "$row"
  as_a_step "$WORK/check_step.sh" IN_AGENT_KILL_SWITCH_POLICY="$policy" IN_AGENT_KILL_SWITCH_ATTACKS="$attacks"
  check "first step, policy '$policy' attacks '$attacks': exit $want" "$STEP_RC" "$want"
  if [[ "$want" == 1 ]]; then
    has "first step, policy '$policy' attacks '$attacks': the error names the three values" "$STEP_OUT" "off, warn or enforce"
  else
    check "first step, policy '$policy' attacks '$attacks': no error" "$(printf '%s\n' "$STEP_OUT" | grep -c '::error::' || true)" 0
  fi
done

as_a_step "$WORK/check_step.sh" IN_AGENT_KILL_SWITCH_POLICY=quarantine IN_AGENT_KILL_SWITCH_ATTACKS=
check "first step, quarantine: one error that says why" "$STEP_OUT" "::error::agent_kill_switch_policy $QUARANTINE_ERROR"

# The options reach both commands that install or start the daemon: the
# installer's arguments (INSTALL_ARGS, read from IN_*), and the disconnected
# start's (START_ARGS, read from INPUTS_*). The lines of action.yml are run
# as they are, between an array that holds a first word and a line that
# prints it, under the options the install step sets for itself.
check "two places add the options" "$(grep -cF 'agent_kill_switch.sh" args ' "$ACTION")" 2
adds() {  # N ARRAY: the script that runs the Nth place, which adds to ARRAY
  {
    echo 'set -euo pipefail'
    printf '%s=(first)\n' "$2"
    block "$1" 'KILL_SWITCH_ARGS=$(bash' 'done <<< "$KILL_SWITCH_ARGS"'
    printf 'printf "%%s\\n" "${%s[@]}"\n' "$2"
  } > "$WORK/adds_$2.sh"
}
adds 1 INSTALL_ARGS
adds 2 START_ARGS
for place in "INSTALL_ARGS IN" "START_ARGS INPUTS"; do
  read -r array prefix <<< "$place"
  file="$WORK/adds_$array.sh"
  check "$array: the lines add to $array" "$(grep -cF "$array+=(\"\$word\")" "$file")" 1
  check "$array: the lines read ${prefix}_AGENT_KILL_SWITCH_*" \
    "$(grep -cF "args \"\${${prefix}_AGENT_KILL_SWITCH_POLICY}\" \"\${${prefix}_AGENT_KILL_SWITCH_ATTACKS}\")" "$file")" 1

  as_a_step "$file" "${prefix}_AGENT_KILL_SWITCH_POLICY=enforce" "${prefix}_AGENT_KILL_SWITCH_ATTACKS="
  check "$array, policy alone: exit" "$STEP_RC" 0
  check "$array, policy alone: the arguments" "$STEP_OUT" "first$NL$POLICY${NL}enforce"

  as_a_step "$file" "${prefix}_AGENT_KILL_SWITCH_POLICY=" "${prefix}_AGENT_KILL_SWITCH_ATTACKS=warn"
  check "$array, attacks alone: exit" "$STEP_RC" 0
  check "$array, attacks alone: the arguments" "$STEP_OUT" "first$NL$ATTACKS${NL}warn"

  as_a_step "$file" "${prefix}_AGENT_KILL_SWITCH_POLICY=warn" "${prefix}_AGENT_KILL_SWITCH_ATTACKS=off"
  check "$array, both: exit" "$STEP_RC" 0
  check "$array, both: the arguments" "$STEP_OUT" "first$NL$POLICY${NL}warn$NL$ATTACKS${NL}off"

  as_a_step "$file" "${prefix}_AGENT_KILL_SWITCH_POLICY=" "${prefix}_AGENT_KILL_SWITCH_ATTACKS="
  check "$array, neither: exit" "$STEP_RC" 0
  check "$array, neither: nothing is added" "$STEP_OUT" "first"

  as_a_step "$file" "${prefix}_AGENT_KILL_SWITCH_POLICY=Enforce" "${prefix}_AGENT_KILL_SWITCH_ATTACKS=warn"
  check "$array, a wrong value: the step stops" "$STEP_RC" 1
  check "$array, a wrong value: it stops before its next line" "$(printf '%s\n' "$STEP_OUT" | grep -cx 'first' || true)" 0
  has "$array, a wrong value: the error" "$STEP_OUT" "::error::agent_kill_switch_policy must be off, warn or enforce"
done

# An installer that does not have the options is refused before it runs, and
# its file is removed.
check "the installer is checked once" "$(grep -c 'supported .* < "\$TMP_INSTALL_SCRIPT"; then$' "$ACTION")" 1
{
  echo 'set -euo pipefail'
  block 1 'agent_kill_switch.sh" supported "${IN_AGENT_KILL_SWITCH_POLICY}"' '          fi'
  echo 'echo "the installer runs"'
} > "$WORK/installer_check.sh"
check "the installer check has its lines" "$(grep -c '' "$WORK/installer_check.sh")" 6
for row in "has_both|enforce|warn|0" "has_none|enforce||1" "has_policy||warn|1" "has_policy|off||0"; do
  IFS='|' read -r installer policy attacks want <<< "$row"
  cp "$WORK/$installer" "$WORK/install.sh"
  as_a_step "$WORK/installer_check.sh" TMP_INSTALL_SCRIPT="$WORK/install.sh" \
    IN_AGENT_KILL_SWITCH_POLICY="$policy" IN_AGENT_KILL_SWITCH_ATTACKS="$attacks"
  check "installer $installer, policy '$policy' attacks '$attacks': exit $want" "$STEP_RC" "$want"
  if [[ "$want" == 1 ]]; then
    check "installer $installer, refused: it does not run" "$(printf '%s\n' "$STEP_OUT" | grep -cx 'the installer runs' || true)" 0
    check "installer $installer, refused: its file is removed" "$([[ -e "$WORK/install.sh" ]] && echo kept || echo removed)" removed
    has "installer $installer, refused: the error names the version" "$STEP_OUT" "needs edamame_posture 2.4.1 or later: this edamame_posture installer has no "
  else
    check "installer $installer, accepted: it runs" "$(printf '%s\n' "$STEP_OUT" | grep -cx 'the installer runs' || true)" 1
  fi
done
check "the installer is checked before it runs" \
  "$(( $(line_of 1 'supported "${IN_AGENT_KILL_SWITCH_POLICY}"') < $(line_of 1 'sh "$TMP_INSTALL_SCRIPT" "${INSTALL_ARGS[@]}"') ))" 1
check "the installer's arguments are complete before it runs" \
  "$(( $(line_of 1 'INSTALL_ARGS+=("$word")') < $(line_of 1 'sh "$TMP_INSTALL_SCRIPT" "${INSTALL_ARGS[@]}"') ))" 1

# A binary whose disconnected start does not have the options is refused
# from its help: it is asked for nothing else, and the daemon in place is not
# stopped.
cat > "$WORK/posture" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_CALLS"
if [[ " $* " != *" --help "* ]]; then
  echo "the daemon starts"
  exit 0
fi
echo "Usage: edamame_posture background-start-disconnected [OPTIONS]"
echo "      --agentic-mode <MODE>"
if [[ "${STUB_HAS:-}" == both ]]; then
  echo "      --agent-kill-switch-policy <MODE>"
  echo "      --agent-kill-switch-attacks <MODE>"
fi
echo "a warning on the error output" >&2
STUB
chmod +x "$WORK/posture"
{
  block 1 'START_HELP=$($EDAMAME_POSTURE_CMD background-start-disconnected --help' '<<< "$START_HELP"'
  echo 'echo "the start goes on"'
} > "$WORK/binary_check.sh"
check "the binary check has its lines" "$(grep -c '' "$WORK/binary_check.sh")" 3
for row in "both|enforce|warn|0" "old|enforce||1" "old||warn|1"; do
  IFS='|' read -r binary policy attacks want <<< "$row"
  : > "$WORK/calls"
  as_a_step "$WORK/binary_check.sh" EDAMAME_POSTURE_CMD="$WORK/posture" STUB_CALLS="$WORK/calls" STUB_HAS="$binary" \
    INPUTS_AGENT_KILL_SWITCH_POLICY="$policy" INPUTS_AGENT_KILL_SWITCH_ATTACKS="$attacks"
  check "binary $binary, policy '$policy' attacks '$attacks': exit $want" "$STEP_RC" "$want"
  check "binary $binary: asked for its help only" "$(cat "$WORK/calls")" "background-start-disconnected --help"
  check "binary $binary: its error output is not shown" "$(printf '%s\n' "$STEP_OUT" | grep -c 'a warning on the error output' || true)" 0
  if [[ "$want" == 1 ]]; then
    check "binary $binary, refused: the start does not go on" "$(printf '%s\n' "$STEP_OUT" | grep -cx 'the start goes on' || true)" 0
    has "binary $binary, refused: the error names the version" "$STEP_OUT" "needs edamame_posture 2.4.1 or later: this edamame_posture has no "
  else
    check "binary $binary, accepted: the start goes on" "$(printf '%s\n' "$STEP_OUT" | grep -cx 'the start goes on' || true)" 1
  fi
done
start_step=$(line_of 1 '- name: Start EDAMAME Posture in disconnected mode if requested')
help_line=$(line_of 1 'START_HELP=$($EDAMAME_POSTURE_CMD background-start-disconnected --help')
stop_line=$(awk -v from="$start_step" 'NR > from && index($0, "$EDAMAME_POSTURE_CMD stop") { print NR; exit }' "$ACTION")
start_line=$(line_of 1 '$EDAMAME_POSTURE_CMD "${START_ARGS[@]}"')
check "the binary is checked in the disconnected start's step" "$(( help_line > start_step ))" 1
check "the binary is checked before the daemon in place is stopped" "$(( help_line < ${stop_line:-0} ))" 1
check "the start's arguments are complete before the start" "$(( $(line_of 1 'START_ARGS+=("$word")') < start_line ))" 1

# The two steps that pass the options declare the inputs they read, and no
# script takes the input as an expression.
check "the install step's env holds the two inputs" "$(grep -cE '^        IN_AGENT_KILL_SWITCH_(POLICY|ATTACKS): \$\{\{ inputs\.agent_kill_switch_(policy|attacks) \}\}$' "$ACTION")" 4
check "the disconnected start's env holds the two inputs" "$(grep -cE '^        INPUTS_AGENT_KILL_SWITCH_(POLICY|ATTACKS): \$\{\{ inputs\.agent_kill_switch_(policy|attacks) \}\}$' "$ACTION")" 2
check "the inputs are read from a step's condition or env only" \
  "$(grep -F 'inputs.agent_kill_switch' "$ACTION" | grep -cvE '^      if: |^        (IN|INPUTS)_AGENT_KILL_SWITCH_(POLICY|ATTACKS): ' || true)" 0

echo "passed: $PASSED, failed: $FAILED"
[[ "$FAILED" -eq 0 ]]
