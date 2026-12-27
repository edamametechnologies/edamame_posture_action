#!/usr/bin/env bash
# shellcheck disable=SC2016  # the single-quoted text is awk or perl code, not shell
# Copies standard input to standard output so that the runner reads none of
# its lines as a workflow command.
#
# The action prints the posture CLI's output and the daemon's log files with
# it. The runner acts on "##[" anywhere in a line (its older parser) and on a
# line that starts with "::" once leading whitespace is removed. It also ends
# a line at a carriage return.
#
# So every NUL byte becomes "?", every "##[" becomes "## [", and in each line,
# and in each piece of a line after a carriage return, a "::" that only
# whitespace, control characters or non-ASCII characters precede becomes
# ": :". The test is wider than the runner's whitespace on purpose: it reads
# bytes, not characters. Every other byte is copied as it is; a last line
# without a new line gains one.
#
# NUL first, because an awk that stores a line as a C string stops at the NUL:
# one that matched only up to it but printed the whole line would let a "##["
# after it through. macOS awk drops the rest of the line instead, and gawk
# reads past it. The awk program maps NUL itself where the awk keeps it and
# can name it (checked on a sample below); otherwise tr maps it first. tr
# holds its output until its buffer fills unless told not to, so it runs
# unbuffered where it can be: -u (BSD tr), else stdbuf -o0 (GNU coreutils).
# BusyBox tr writes each time its input runs dry.
#
# Each line is written as soon as it is read (fflush), so a step that times
# out or is cancelled still shows what its command printed until then. mawk,
# the awk of the Debian and Ubuntu images, does not read a line until its
# buffer is full or its input ends, and its option against that (-W
# interactive) loses the end of a long line in some versions. There perl does
# the same as the awk program; Debian and Ubuntu always have it. Without a
# perl mawk filters, and its lines come when its buffer is full.
#
# Used at the end of a pipe: under pipefail the pipe's status is the status of
# the command that printed; the filter exits 0 whatever it reads. Without an
# awk (or a tr, where it needs one) it says so, shows nothing and exits 127: a
# step whose status is the pipe's fails, as every gate's is. It filters only
# what reaches the job log, never a file a later step reads.
#
# Usage: COMMAND 2>&1 | bash log_filter.sh
#        bash log_filter.sh < FILE

set -o pipefail

# On the error output: a step may keep the standard output in a variable.
need() {
  command -v "$1" >/dev/null 2>&1 && return
  echo "::error::The action shows the output of a command through '$1', which is not on this job's PATH: the output is not shown, and a step whose result is that command's fails. Install '$1' in the job's image." >&2
  exit 127
}
need awk

NEUTRALIZE='
BEGIN { NUL = sprintf("%c", 0) }
function neutralize(line,    k, n, i, p, out) {
  # length(NUL) is 0 in an awk whose strings stop at NUL: there index(line, "")
  # would match everywhere, so the loop runs only where NUL can be named.
  if (length(NUL) == 1) {
    while ((k = index(line, NUL)) > 0) {
      line = substr(line, 1, k - 1) "?" substr(line, k + 1)
    }
  }
  gsub(/##\[/, "## [", line)
  n = split(line, piece, "\r")
  out = ""
  for (i = 1; i <= n; i++) {
    p = piece[i]
    if (match(p, /^[^!-~]*::/)) {
      p = substr(p, 1, RLENGTH - 1) " " substr(p, RLENGTH)
    }
    out = out (i > 1 ? "\r" : "") p
  }
  return out
}'

FILTER="$NEUTRALIZE"'
{ print neutralize($0); fflush() }'

PERL_FILTER='
BEGIN { $| = 1 }
chomp;
s/\0/?/g;
s/##\[/## [/g;
s/(\A|\r)([^!-~\r]*:):/$1$2 :/g;
print "$_\n"'

case "$(LC_ALL=C awk -W version </dev/null 2>&1)" in
  mawk*)
    if [ "$(printf 'a\000##[b\r ::c\n' | LC_ALL=C perl -C0 -ne "$PERL_FILTER" 2>/dev/null)" = $'a?## [b\r : :c' ]; then
      LC_ALL=C perl -C0 -ne "$PERL_FILTER"
      exit
    fi ;;
esac

if printf 'a\000##[b\n' | LC_ALL=C awk "$NEUTRALIZE"'
  { ok = (neutralize($0) == "a?## [b") }
  END { exit !ok }' >/dev/null 2>&1; then
  LC_ALL=C awk "$FILTER"
  exit
fi

need tr
if LC_ALL=C tr -u '\000' '?' </dev/null >/dev/null 2>&1; then
  MAP_NUL=(tr -u '\000' '?')
elif LC_ALL=C stdbuf -o0 tr '\000' '?' </dev/null >/dev/null 2>&1; then
  MAP_NUL=(stdbuf -o0 tr '\000' '?')
else
  MAP_NUL=(tr '\000' '?')
fi
LC_ALL=C "${MAP_NUL[@]}" | LC_ALL=C awk "$FILTER"
