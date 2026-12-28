#!/usr/bin/env bash
# Tests of scripts/print_logs.sh and the sanitizer copy it runs
# (scripts/sanitize_logs.py): what the action prints of the daemon logs, and
# what it hands on for an upload. Every secret here is an obvious fake.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../scripts/print_logs.sh"
base="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
work="$(mktemp -d "${base%/}/print_logs_test.XXXXXX")"
trap 'chmod -R u+rw "$work" 2>/dev/null; rm -rf "$work"' EXIT
fail=0
check() {
  if eval "$2"; then
    echo "ok   - $1"
  else
    echo "FAIL - $1"
    fail=1
  fi
}

logs="$work/var-log-edamame"
mkdir -p "$logs/nested/deeper"
printf 'DEBUG header Authorization: Bearer S3CRET-FAKE\nINFO plain line\n' > "$logs/edamame_posture_42.2026-12-20"
printf 'panicked: PGPASSWORD=S3CRET-FAKE\n' > "$logs/edamame_posture_panic_42.txt"
printf 'PGPASSWORD=S3CRET-FAKE\n' > "$logs/unrelated.txt"
printf 'GH_TOKEN=ghp_FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE\n' > "$logs/nested/deeper/edamame_posture_7.2026-12-20"

out="$(bash "$script" --maxdepth 1 "$logs" "$work/absent")"
check "the log is printed" '[[ "$out" == *"INFO plain line"* ]]'
check "the secret in the log is masked" '[[ "$out" == *"Bearer [REDACTED]"* ]]'
check "the panic report is printed, masked" '[[ "$out" == *"PGPASSWORD=[REDACTED]"* ]]'
check "no fake secret is printed" '[[ "$out" != *S3CRET-FAKE* && "$out" != *ghp_FAKE* ]]'
check "a file that is not a log is not printed" '[[ "$out" != *unrelated.txt* ]]'
check "--maxdepth bounds the walk" '[[ "$out" != *deeper* ]]'

# A self-hosted Windows runner can have Windows' find.exe first on PATH.
winfind="$work/winfind"
mkdir -p "$winfind"
printf '#!/bin/sh\necho "FIND: Parameter format not correct" >&2\nexit 2\n' > "$winfind/find"
chmod +x "$winfind/find"
out="$(PATH="$winfind:$PATH" bash "$script" --maxdepth 1 "$logs")"
check "with find.exe first on PATH the log is still printed" '[[ "$out" == *"INFO plain line"* && "$out" != *"No logs found"* ]]'

all="$(bash "$script" --all "$logs")"
check "--all prints every file, masked" '[[ "$all" == *unrelated.txt* && "$all" != *S3CRET-FAKE* && "$all" != *ghp_FAKE* ]]'

printf 'INFO last lines\nINFO Authorization: Bearer S3CRET-FAKE\n' | bash "$script" --stdin > "$work/stdin.out"
check "--stdin prints its input" 'grep -qx "INFO last lines" "$work/stdin.out"'
check "--stdin masks it" 'grep -q "Bearer \[REDACTED\]" "$work/stdin.out" && ! grep -q "S3CRET-FAKE" "$work/stdin.out"'

# Without a Python 3.8 the log is named with its size, and --sanitize fails so
# that its caller drops the copies.
nopy="$work/nopy"
mkdir -p "$nopy"
printf '#!/bin/sh\nexit 1\n' > "$nopy/python3"
cp "$nopy/python3" "$nopy/python"
chmod +x "$nopy/python3" "$nopy/python"
{
  PATH="$nopy:$PATH" bash "$script" --maxdepth 1 "$logs"
  printf 'INFO S3CRET-FAKE\n' | PATH="$nopy:$PATH" bash "$script" --stdin
} > "$work/nopy.out"
check "without Python 3 two logs and the input are named, not printed" '[[ "$(grep -c "not printed)$" "$work/nopy.out")" == 3 ]]'
check "without Python 3 no line of them is printed" '! grep -q "S3CRET-FAKE\|INFO" "$work/nopy.out"'
if PATH="$nopy:$PATH" bash "$script" --sanitize "$logs" > "$work/nopy.out"; then echo "sanitized" >> "$work/nopy.out"; fi
check "without Python 3 --sanitize fails and says so" 'grep -q "^::warning::print_logs: no Python 3" "$work/nopy.out" && ! grep -qx "sanitized" "$work/nopy.out"'

bash "$script" --sanitize "$logs"
check "--sanitize rewrites in place" '! grep -rq "S3CRET-FAKE\|ghp_FAKE" "$logs"'

if [[ "$(id -u)" != 0 && "$(uname -s)" != MINGW* && "$(uname -s)" != MSYS* ]]; then
  locked="$logs/edamame_posture_43.2026-12-20"
  printf 'PGPASSWORD=S3CRET-FAKE\n' > "$locked"
  chmod 0444 "$locked"
  rc=0
  bash "$script" --sanitize "$logs" 2> "$work/stderr" || rc=$?
  check "a file that cannot be rewritten fails --sanitize" '[[ "$rc" == 1 ]]'
  check "and is named" 'grep -q "::error file=$locked::" "$work/stderr"'
  chmod 0644 "$locked"
fi

exit "$fail"
