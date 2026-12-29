#!/usr/bin/env bash
# print_logs.sh [--maxdepth N] [--all] PATH...
#
# Prints the EDAMAME daemon's log files (`edamame_*.YYYY-MM-DD`) and panic
# reports (`*_panic_*.txt`) found under each PATH, or every file with --all,
# each capped at its last 2 MB, through sanitize_logs.py. Without a Python 3.8
# interpreter a file is named with its size, not printed.
#
# A file the runner's user cannot read is read through `sudo -n` where it
# exists (the daemon's /var/log/edamame is root's); never on Windows.
#
#   print_logs.sh --sanitize DIR   rewrites every text file under DIR in
#                                  place instead (sanitize_logs.py) and exits
#                                  non-zero when there is no interpreter or a
#                                  file could not be rewritten.
#   print_logs.sh --stdin          prints its standard input through the
#                                  sanitizer (the service status, which ends
#                                  with the daemon's last log lines).
set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CAP=2000000

py=""
for candidate in python3 python; do
  if command -v "$candidate" >/dev/null 2>&1 \
    && "$candidate" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' >/dev/null 2>&1; then
    py="$(command -v "$candidate")"
    break
  fi
done

# On Windows `find` can resolve to find.exe, which searches text in files and
# would leave every log unlisted ("No logs found"): the Unix one by its path.
FIND=/usr/bin/find
[ -x "$FIND" ] || FIND="find"

SUDO=""
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) ;;
  *)
    if [ "$(id -u)" != 0 ] && command -v sudo >/dev/null 2>&1 && sudo -n true >/dev/null 2>&1; then
      SUDO="sudo -n"
    fi
    ;;
esac

if [ "${1:-}" = "--sanitize" ]; then
  shift
  if [ -z "$py" ]; then
    echo "::warning::print_logs: no Python 3 interpreter on this runner; the logs are not sanitized"
    exit 1
  fi
  exec "$py" "$here/sanitize_logs.py" "$@"
fi

if [ "${1:-}" = "--stdin" ]; then
  if [ -n "$py" ]; then
    exec "$py" "$here/sanitize_logs.py" -
  fi
  size="$(wc -c | tr -d ' ')"
  echo "(${size:-?} bytes; no Python 3 interpreter to sanitize them: not printed)"
  exit 0
fi

maxdepth=""
all=0
while [ $# -gt 0 ]; do
  case "$1" in
    --maxdepth)
      maxdepth="$2"
      shift 2
      ;;
    --all)
      all=1
      shift
      ;;
    *) break ;;
  esac
done

list_files() {
  local dir="$1"
  local depth=()
  [ -n "$maxdepth" ] && depth=(-maxdepth "$maxdepth")
  if [ "$all" = 1 ]; then
    $SUDO "$FIND" "$dir" ${depth[@]+"${depth[@]}"} -type f -print0 2>/dev/null
  else
    $SUDO "$FIND" "$dir" ${depth[@]+"${depth[@]}"} -type f \
      \( -name 'edamame_*.2*-*-*' -o -name '*_panic_*.txt' \) -print0 2>/dev/null
  fi
}

read_file() {
  if [ -r "$1" ]; then
    tail -c "$CAP" "$1"
  elif [ -n "$SUDO" ]; then
    $SUDO tail -c "$CAP" "$1"
  else
    echo "(not readable by $(id -un 2>/dev/null || echo this user))"
  fi
}

for dir in "$@"; do
  [ -d "$dir" ] || continue
  found=0
  while IFS= read -r -d '' file; do
    found=1
    echo "--- $file ---"
    if [ -n "$py" ]; then
      read_file "$file" | "$py" "$here/sanitize_logs.py" -
    else
      size="$($SUDO wc -c < "$file" 2>/dev/null | tr -d ' ')"
      echo "(${size:-?} bytes; no Python 3 interpreter to sanitize it: not printed)"
    fi
  done < <(list_files "$dir")
  if [ "$found" = 0 ]; then
    echo "No logs found in $dir"
  fi
done
exit 0
