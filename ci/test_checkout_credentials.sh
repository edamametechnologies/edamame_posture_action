#!/usr/bin/env bash
# Offline test of the action's checkout ("Checkout the repo through the git
# CLI if requested", action.yml) against a local smart-HTTP git server that
# takes only x-access-token and the job's token. The step runs as GitHub runs
# a composite bash step, in a temporary HOME whose ~/.gitconfig is a
# customer's:
#   D   none: persist_credentials true, then a later push; false, then a
#       later fetch (nothing kept, so it is refused);
#   E1  a customer insteadOf that rewrites the server to a URL with a user
#       part of theirs: false, and true with a later push;
#   E2  a customer pushInsteadOf to a URL with a user part: true with a
#       later push;
#   E3  a customer insteadOf to an ssh URL (unreachable): false;
#   E4  a workspace kept across jobs: true, the runner deletes the token
#       file (the kept helper then answers nothing), true again (the entries
#       do not grow), false (nothing left);
#   E5  a kept workspace whose .git/config holds an operator's own rewrites
#       onto the repository's URL (insteadOf and pushInsteadOf) and an
#       operator's own helper for the server: true with a later push; the
#       operator adds a second helper, true again with a later push; false.
#       The operator's entries all stay, and their helpers are neither asked
#       nor told while the action's entries follow them;
#   E5d the operator's own empty helper for the server, then their helper:
#       true, a later push, false; the operator's empty entry stays (but
#       with a git before 2.27);
#   E5e the action ran first; the operator then writes a comment in the
#       action's section and adds a helper for the server, in a section after
#       the action's: true (the action's entries move after it), a later
#       push, false;
#   E6  checkout_submodules: true, a submodule of the same owner on the same
#       server, and a customer insteadOf and pushInsteadOf of the server
#       to a URL with a user part: the submodule is fetched with the job's
#       token, never through that rewrite;
#   E7  the same submodule under the account's rewrite of the server to ssh
#       (a deploy key): the submodule still goes over ssh (a local ssh that
#       serves the repositories from disk);
#   E8  a submodule on another host, which the account reaches through its
#       own helper for that host: that helper is asked, and answers;
#   E9  a submodule of another owner on the same server, which the account
#       reaches through its own helper for the server: that helper is asked
#       for it, and answers, as without the action;
#   E10 a git that does not scope a helper to a path (simulated: its
#       "credential fill" answers nothing): the action's helper is the
#       server's; true with a later push; then the workspace kept across an
#       update of git: true (the server's entries go, the owner's come),
#       false;
#   E11 an operator's own entry under the action's key (a username), then
#       their helper for the server in a later section: true keeps nothing
#       and says why (with a git before 2.27 the action's entries go after
#       that helper, under the same key), a later push; the operator adds a
#       helper for every URL at the end: true keeps nothing, false;
#   E12 git-lfs (simulated: a smudge filter and a later command that ask for
#       a credential as git-lfs does, with the path only where
#       credential.<url>.useHttpPath is true; real git-lfs too, where it is
#       installed): the checkout's smudge, an owner submodule's and a later
#       request after true are answered with the job's token; false keeps
#       nothing;
#   E13 helpers git reads after the action's entries: the worktree's own
#       file (extensions.worktreeConfig; and the same file while the
#       extension is off, which a later git sparse-checkout turns on), every
#       other worktree's (a linked worktree's, the later push from it; the
#       step in a linked worktree, under a path with a space: its own file,
#       and the main worktree's), the job's GIT_CONFIG_* entries
#       (GIT_CONFIG_PARAMETERS, which every git reads, and GIT_CONFIG_COUNT),
#       and an include whatever its condition, of the operator's helper on a
#       branch a later step creates (in the worktree's file, and in
#       .git/config after an operator's entry under the action's key): true
#       keeps nothing and says why, and a later push, on that branch,
#       reaches no operator's helper (a git before 2.31 reads no
#       GIT_CONFIG_COUNT, and before 2.27 the action's section follows the
#       include: kept, and that helper is never asked); and a control: the
#       account's and the system's helpers, read before .git/config, refuse
#       nothing;
#   W   the wait for https access (scripts/wait_for_access.sh, whose git
#       ls-remote reads a private repository) in a workspace where another
#       checkout left a header with another token and an operator's helper, on
#       an account that rewrites the server to a URL with a user part of
#       theirs and adds a header of its own: the repository is read with the
#       job's token and none of these.
# Every scenario: the step and the later command succeed (or are refused
# where nothing was kept); the test finds a token in the token file only; the
# server sees the job's token for the owner's repositories and the account's
# for E8's and E9's; the account's own helper, the system's and an operator's
# are never asked or told for the job's server (but for a later fetch after
# persist_credentials: false, which asks them as git does when nothing is
# kept: get only, and E9's submodule of another owner, never the operator's),
# and no helper is called for another host but in E8. What git wrote to the
# helpers is kept under the workspace, which the file check reads: the job's
# token reaches no helper but the action's. The action's helper is kept under
# the owner's key (the server's in E10), with useHttpPath true for the owner's
# URLs.
#
# Usage: ci/test_checkout_credentials.sh   (needs bash, git with
# git-http-backend, python3; no network beyond 127.0.0.1)
set -uo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/checkout-test.XXXXXX")" && [ -d "$work" ] \
  || { echo "FAIL could not create a work directory"; exit 1; }
srv=""
helpers_may_get=no
other_host_ok=no
other_owner_ok=no
xenv=()
# (waited for with stderr closed: bash 3.2 reports the killed job otherwise)
trap '[ -z "$srv" ] || { kill "$srv" && wait "$srv"; } 2>/dev/null; rm -rf "$work"' EXIT

fails=0 ran=0
fail() { echo "FAIL $*"; fails=$((fails + 1)); }

# Random fake tokens, never printed.
JOB="ghp_job$(python3 -c 'import secrets; print(secrets.token_hex(16))')"
OTHER="ghp_cust$(python3 -c 'import secrets; print(secrets.token_hex(16))')"
ACCT="acct_pw$(python3 -c 'import secrets; print(secrets.token_hex(16))')"  # the account's own, for E8's and E9's /othercorp/
export CHK_JOB="$JOB" CHK_ACCT="$ACCT"
# Each of them, and its Basic form for each user name of the test.
tokens=()
for t in "$JOB" "$OTHER" "$ACCT"; do
  tokens+=(-e "$t")
  for u in x-access-token someone acct; do
    tokens+=(-e "$(printf %s "$u:$t" | base64 | tr -d '\n')")
  done
done

# --- the step ------------------------------------------------------------------
python3 - "$here/action.yml" "$work/step.sh" <<'PY' || exit 1
import re, sys
src, out = sys.argv[1:3]
name = 'Checkout the repo through the git CLI if requested'
lines = open(src).read().split('\n')
starts = [i for i, l in enumerate(lines) if re.match(r'^\s*- name:\s*["\']?' + re.escape(name) + r'["\']?\s*$', l)]
if len(starts) != 1:
    sys.exit(f'FAIL the action has {len(starts)} steps named "{name}"')
i = starts[0]
ind = len(lines[i]) - len(lines[i].lstrip())
j = i + 1
while not re.match(r'^\s*run:\s*\|\s*$', lines[j]):
    j += 1
body, col = [], None
for l in lines[j + 1:]:
    if l.strip():
        c = len(l) - len(l.lstrip())
        if c <= ind + 2:
            break
        col = c if col is None else min(col, c)
    body.append(l)
text = '\n'.join(x[col:] if x.strip() else '' for x in body).rstrip('\n') + '\n'
# One attempt, no wait: a refused checkout fails at once instead of in ten minutes.
for old, new in (('for i in {1..10}; do', 'for i in 1; do'), ('sleep 60', 'sleep 0')):
    if text.count(old) != 1:
        sys.exit(f'FAIL the step no longer has "{old}" once: update this test')
    text = text.replace(old, new)
open(out, 'w').write(text)
PY

# --- the server ----------------------------------------------------------------
cat > "$work/server.py" <<'PY'
import base64, http.server, json, os, subprocess, sys, threading
root, port_file, stats_file = sys.argv[1:4]
good = 'Basic ' + base64.b64encode(('x-access-token:' + os.environ['CHK_JOB']).encode()).decode()
# Another owner's repositories, /othercorp/ (E8 through localhost, E9 through 127.0.0.1), take the account's own credential.
good_other = 'Basic ' + base64.b64encode(('acct:' + os.environ['CHK_ACCT']).encode()).decode()
stats = {'refused': 0, 'authorized': 0, 'users': [], 'other_users': []}
lock = threading.Lock()
def save():
    with open(stats_file, 'w') as f:
        json.dump(stats, f)
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass
    def any(self):
        auth = self.headers.get('Authorization', '')
        other = self.path.startswith('/othercorp/')
        seen = stats['other_users' if other else 'users']
        if auth[:6].lower() == 'basic ':
            try:
                user = base64.b64decode(auth[6:]).decode().split(':', 1)[0]
            except Exception:
                user = '?'
            with lock:
                if user not in seen:
                    seen.append(user)
        if auth != (good_other if other else good):
            with lock:
                stats['refused'] += 1
                save()
            self.send_response(401)
            self.send_header('WWW-Authenticate', 'Basic realm="test"')
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        with lock:
            stats['authorized'] += 1
            save()
        path, _, query = self.path.partition('?')
        n = int(self.headers.get('Content-Length') or 0)
        body = self.rfile.read(n) if n else b''
        env = {'PATH': os.environ['PATH'], 'GIT_PROJECT_ROOT': root, 'GIT_HTTP_EXPORT_ALL': '1',
               'PATH_INFO': path, 'QUERY_STRING': query, 'REQUEST_METHOD': self.command,
               'CONTENT_TYPE': self.headers.get('Content-Type', ''), 'CONTENT_LENGTH': str(len(body)),
               'REMOTE_USER': 'x-access-token', 'REMOTE_ADDR': '127.0.0.1'}
        for h, k in (('Content-Encoding', 'HTTP_CONTENT_ENCODING'), ('Git-Protocol', 'GIT_PROTOCOL')):
            if self.headers.get(h):
                env[k] = self.headers[h]
        out = subprocess.run(['git', 'http-backend'], input=body, env=env, capture_output=True).stdout
        head, sep, payload = out.partition(b'\r\n\r\n')
        if not sep:
            head, sep, payload = out.partition(b'\n\n')
        status, headers = 200, []
        for line in head.decode().splitlines():
            k, _, v = line.partition(':')
            if k.lower() == 'status':
                status = int(v.strip().split()[0])
            elif k:
                headers.append((k, v.strip()))
        self.send_response(status)
        for k, v in headers:
            self.send_header(k, v)
        self.send_header('Content-Length', str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)
    do_GET = do_POST = any
srv = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
save()
with open(port_file, 'w') as f:
    f.write(str(srv.server_address[1]))
srv.serve_forever()
PY

mkdir -p "$work/srv/edamametechnologies" "$work/src"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@invalid
if ! { git init -q "$work/src/r" && echo hello > "$work/src/r/README.md" \
        && git -C "$work/src/r" add README.md && git -C "$work/src/r" -c commit.gpgsign=false commit -qm init \
        && git -C "$work/src/r" branch -M main \
        && git clone -q --bare "$work/src/r" "$work/srv/edamametechnologies/edamame_posture.git" \
        && git -C "$work/srv/edamametechnologies/edamame_posture.git" config http.receivepack true; }; then
  echo "FAIL could not create the served repository"; exit 1
fi
sha=$(git -C "$work/src/r" rev-parse HEAD)
# E6's superproject; its submodule's URL names the server, known once it runs.
if ! { git init -q "$work/src/sub" && echo sub > "$work/src/sub/s.txt" \
        && git -C "$work/src/sub" add s.txt && git -C "$work/src/sub" -c commit.gpgsign=false commit -qm sub \
        && git -C "$work/src/sub" branch -M main \
        && git clone -q --bare "$work/src/sub" "$work/srv/edamametechnologies/sub.git"; }; then
  echo "FAIL could not create the served submodule"; exit 1
fi
subsha=$(git -C "$work/src/sub" rev-parse HEAD)

python3 -I "$work/server.py" "$work/srv" "$work/port" "$work/stats.json" &
srv=$!
for _ in $(seq 100); do [ -s "$work/port" ] && break; sleep 0.1; done
[ -s "$work/port" ] || { echo "FAIL the test server did not start"; exit 1; }
port=$(cat "$work/port")
BASE="http://127.0.0.1:$port"
if ! { git init -q "$work/src/super" && echo super > "$work/src/super/README.md" \
        && printf '[submodule "sub"]\n\tpath = sub\n\turl = %s/edamametechnologies/sub.git\n' "$BASE" > "$work/src/super/.gitmodules" \
        && git -C "$work/src/super" add README.md .gitmodules \
        && git -C "$work/src/super" update-index --add --cacheinfo "160000,$subsha,sub" \
        && git -C "$work/src/super" -c commit.gpgsign=false commit -qm super \
        && git -C "$work/src/super" branch -M main \
        && git clone -q --bare "$work/src/super" "$work/srv/edamametechnologies/super.git"; }; then
  echo "FAIL could not create the served superproject"; exit 1
fi
supersha=$(git -C "$work/src/super" rev-parse HEAD)
# E8: a superproject whose submodule is on another host (localhost: the same
# server, whose /othercorp/ repositories take the account's credential).
if ! { git init -q "$work/src/other" && echo other > "$work/src/other/o.txt" \
        && git -C "$work/src/other" add o.txt && git -C "$work/src/other" -c commit.gpgsign=false commit -qm other \
        && git -C "$work/src/other" branch -M main \
        && git clone -q --bare "$work/src/other" "$work/srv/othercorp/other.git" \
        && git init -q "$work/src/super2" && echo super2 > "$work/src/super2/README.md" \
        && printf '[submodule "other"]\n\tpath = other\n\turl = http://localhost:%s/othercorp/other.git\n' "$port" > "$work/src/super2/.gitmodules" \
        && git -C "$work/src/super2" add README.md .gitmodules \
        && git -C "$work/src/super2" update-index --add --cacheinfo "160000,$(git -C "$work/src/other" rev-parse HEAD),other" \
        && git -C "$work/src/super2" -c commit.gpgsign=false commit -qm super2 \
        && git -C "$work/src/super2" branch -M main \
        && git clone -q --bare "$work/src/super2" "$work/srv/edamametechnologies/super2.git"; }; then
  echo "FAIL could not create E8's repositories"; exit 1
fi
super2sha=$(git -C "$work/src/super2" rev-parse HEAD)
othersha=$(git -C "$work/src/other" rev-parse HEAD)
# E9: a superproject whose submodule is another owner's on the same server.
if ! { git init -q "$work/src/super3" && echo super3 > "$work/src/super3/README.md" \
        && printf '[submodule "other"]\n\tpath = other\n\turl = %s/othercorp/other.git\n' "$BASE" > "$work/src/super3/.gitmodules" \
        && git -C "$work/src/super3" add README.md .gitmodules \
        && git -C "$work/src/super3" update-index --add --cacheinfo "160000,$othersha,other" \
        && git -C "$work/src/super3" -c commit.gpgsign=false commit -qm super3 \
        && git -C "$work/src/super3" branch -M main \
        && git clone -q --bare "$work/src/super3" "$work/srv/edamametechnologies/super3.git"; }; then
  echo "FAIL could not create E9's repositories"; exit 1
fi
super3sha=$(git -C "$work/src/super3" rev-parse HEAD)
# E12: a repository of the owner whose .bin files go through a smudge filter
# (fakelfs), with a submodule of the owner that has one too.
if ! { git init -q "$work/src/lfssub" && echo b > "$work/src/lfssub/b.bin" \
        && echo '*.bin filter=fakelfs' > "$work/src/lfssub/.gitattributes" \
        && git -C "$work/src/lfssub" add .gitattributes b.bin \
        && git -C "$work/src/lfssub" -c commit.gpgsign=false commit -qm lfssub \
        && git -C "$work/src/lfssub" branch -M main \
        && git clone -q --bare "$work/src/lfssub" "$work/srv/edamametechnologies/lfssub.git" \
        && git init -q "$work/src/lfs" && echo a > "$work/src/lfs/a.bin" \
        && echo '*.bin filter=fakelfs' > "$work/src/lfs/.gitattributes" \
        && printf '[submodule "lfssub"]\n\tpath = lfssub\n\turl = %s/edamametechnologies/lfssub.git\n' "$BASE" > "$work/src/lfs/.gitmodules" \
        && git -C "$work/src/lfs" add .gitattributes .gitmodules a.bin \
        && git -C "$work/src/lfs" update-index --add --cacheinfo "160000,$(git -C "$work/src/lfssub" rev-parse HEAD),lfssub" \
        && git -C "$work/src/lfs" -c commit.gpgsign=false commit -qm lfs \
        && git -C "$work/src/lfs" branch -M main \
        && git clone -q --bare "$work/src/lfs" "$work/srv/edamametechnologies/lfs.git"; }; then
  echo "FAIL could not create E12's repositories"; exit 1
fi
lfssha=$(git -C "$work/src/lfs" rev-parse HEAD)
# E7: an ssh (named ssh, so git speaks to it as to OpenSSH) that serves the
# repositories from disk and records each call.
mkdir -p "$work/sshbin"
{
  printf '#!/bin/sh\nlog=%q root=%q\n' "$work/ssh.log" "$work/srv"
  cat <<'SH'
echo "ssh $*" >> "$log"
for a in "$@"; do last=$a; done
cmd=${last%% *}
path=${last#* }
path=${path#\'}
path=${path%\'}
exec git "${cmd#git-}" "$root$path"
SH
} > "$work/sshbin/ssh"
chmod +x "$work/sshbin/ssh"
# E10: a git whose "credential fill" answers nothing, as a git before 2.27
# answers the action's probe (a key with a path matches no URL there).
mkdir -p "$work/oldgit"
printf '#!/bin/sh\ncase " $* " in *" credential fill "*) exit 128 ;; esac\nexec %q "$@"\n' "$(command -v git)" > "$work/oldgit/git"
chmod +x "$work/oldgit/git"
# E12: git-lfs's credential request (creds.go): the protocol and the host, and
# the path only when credential.<url>.useHttpPath is true for the URL. A line
# for the request, then what git answered, go to a file outside the
# workspace, read by the test.
mkdir -p "$work/fills"
{
  printf '#!/bin/sh\n'
  cat <<'SH'
url=$1 out=$2
echo asked > "$out"
proto=${url%%://*}
rest=${url#*://}
host=${rest%%/*}
path=${rest#*/}
if [ "$(git config --type=bool --get-urlmatch credential.usehttppath "$url" 2>/dev/null)" = true ]; then
  printf 'protocol=%s\nhost=%s\npath=%s\n\n' "$proto" "$host" "$path"
else
  printf 'protocol=%s\nhost=%s\n\n' "$proto" "$host"
fi | GIT_TERMINAL_PROMPT=0 GIT_ASKPASS='' git credential fill >> "$out" 2>/dev/null
exit 0
SH
} > "$work/lfs-fill"
# git-lfs's smudge: a credential for the remote's URL, the content passed through.
# shellcheck disable=SC2016  # the filter expands its own command substitutions
printf '#!/bin/sh\n%q "$(git config remote.origin.url)" %q/smudge-"$(basename "$1")"\nexec cat\n' "$work/lfs-fill" "$work/fills" > "$work/lfs-smudge"
chmod +x "$work/lfs-fill" "$work/lfs-smudge"
# Whether this git matches a credential key with a path (2.27 and later): the
# action's helper is then kept under the owner's key, else under the server's.
gv=$(git --version | sed -n 's/^git version \([0-9]*\)\.\([0-9]*\).*/\1 \2/p')
path_keys=no
if [ -n "$gv" ]; then
  if [ "${gv% *}" -gt 2 ] || { [ "${gv% *}" = 2 ] && [ "${gv#* }" -ge 27 ]; }; then path_keys=yes; fi
fi
# Whether this git reads GIT_CONFIG_COUNT (2.31 and later).
cfg_count=no
if [ -n "$gv" ]; then
  if [ "${gv% *}" -gt 2 ] || { [ "${gv% *}" = 2 ] && [ "${gv#* }" -ge 31 ]; }; then cfg_count=yes; fi
fi

# The account: a temporary HOME. Its own helper, the system's, an operator's
# repository-local one (E5) and the account's for another host (E8) record
# each call (name, operation, host) and keep what git wrote to them under the
# workspace; the one for the other host answers with the account's credential.
mkdir -p "$work/home" "$work/tmp" "$work/rt" "$work/ws"
for n in own system op other; do
  {
    printf '#!/bin/sh\nname=%s log=%q input=%q\n' "$n" "$work/helpers.log" "$work/ws/$n-helper-input"
    cat <<'SH'
in=$(cat)
printf '%s\n' "$in" >> "$input"
echo "$name $1 $(printf '%s\n' "$in" | sed -n 's/^host=//p')" >> "$log"
SH
    if [ "$n" = other ]; then
      printf 'acct=%q\n' "$ACCT"
      cat <<'SH'
if [ "$1" = get ]; then printf 'username=acct\npassword=%s\n' "$acct"; fi
SH
    fi
  } > "$work/$n-helper"
  chmod +x "$work/$n-helper"
done
if git --version | grep -q 'Apple Git'; then
  # Apple's git also reads Xcode's gitconfig (osxkeychain): no system level.
  sysenv=(GIT_CONFIG_NOSYSTEM=1)
else
  printf '[credential]\n\thelper = %s/system-helper\n' "$work" > "$work/system.gitconfig"
  sysenv=(GIT_CONFIG_SYSTEM="$work/system.gitconfig")
fi
envs=(env -i PATH="$PATH" HOME="$work/home" TMPDIR="$work/tmp" XDG_CONFIG_HOME="$work/home/.config"
      "${sysenv[@]}" GIT_SSH_COMMAND=false GIT_TERMINAL_PROMPT=0
      GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@invalid)

authorized() { python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["authorized"])' "$work/stats.json"; }

customer() {  # format args...: the customer's ~/.gitconfig: own helper, then these lines
  # shellcheck disable=SC2059  # the format is the caller's
  { printf '[credential]\n\thelper = %s/own-helper\n' "$work"; printf "$@"; } > "$work/home/.gitconfig"
}

run() {  # label dir script [VAR=value...]: run a step, record what it showed
  local label=$1 dir=$2 script=$3; shift 3
  ran=$((ran + 1))
  : > "$work/helpers.log"
  mkdir -p "$work/ws/$dir"
  # Both of git's traces, whole (nothing left out of them).
  (cd "$work/ws/$dir" && "${envs[@]}" ${xenv[@]+"${xenv[@]}"} RUNNER_TEMP="$work/rt" \
     GIT_TRACE="$work/trace-$label" GIT_TRACE2="$work/trace2-$label" GIT_TRACE_REDACT=0 GIT_TRACE2_REDACT=0 "$@" \
     bash --noprofile --norc -eo pipefail "$script") > "$work/out-$label" 2>&1
  rc=$?
  { [ -s "$work/trace-$label" ] && [ -s "$work/trace2-$label" ]; } \
    || fail "$label: a trace of git's is missing (GIT_TRACE2 needs git 2.22)"
  if grep -qF "${tokens[@]}" "$work/trace-$label" "$work/trace2-$label" "$work/out-$label"; then
    fail "$label: a token outside its file (git's traces, or the output)"
  fi
  local name op host
  while read -r name op host; do
    if [ "$host" = "127.0.0.1:$port" ]; then
      # Nothing kept: git asks the account's and the system's helpers, as it
      # does for any repository; a get tells them nothing.
      [ "$helpers_may_get" = yes ] && [ "$op" = get ] && continue
      # E9: the account's helpers answer for another owner's submodule.
      [ "$other_owner_ok" = yes ] && [ "$name" != op ] && continue
      fail "$label: a helper other than the action's was called for the job's server: $name $op"
    elif [ "$other_host_ok" != yes ]; then
      fail "$label: a helper was called for another host: $name $op $host"
    fi
  done < "$work/helpers.log"
  return 0
}

step() {  # label dir persist [repository commit submodules]: the action's checkout
  local repo=${4:-edamame_posture} want=${5:-$sha}
  run "$1" "$2" "$work/step.sh" ACTION_TOKEN="$JOB" GITHUB_SERVER_URL="$BASE" \
    GITHUB_REPOSITORY="edamametechnologies/$repo" GITHUB_REF=refs/heads/main GITHUB_SHA="$want" \
    INPUTS_CHECKOUT=true INPUTS_CHECKOUT_SUBMODULES="${6:-false}" INPUTS_PERSIST_CREDENTIALS="$3"
  [ "$rc" = 0 ] || fail "$1: the checkout step exited $rc: $(tail -3 "$work/out-$1" | tr '\n' ' ')"
  [ "$(git -C "$work/ws/$2" rev-parse HEAD 2>/dev/null)" = "$want" ] || fail "$1: the commit is not checked out"
  case $(git -C "$work/ws/$2" remote get-url origin) in
    *@*) fail "$1: the origin URL is not the repository's plain URL" ;;
  esac
}

later() {  # label dir push|fetch want(ok|refused) [branch [command]]: a later git command of the job, on a new branch if given, after a command if given
  : > "$work/later-$1.sh"
  # The command is an earlier step of the job: its failure does not stop the
  # later git command (git 2.25's sparse-checkout init in a linked worktree
  # turns the extension on, then fails: no info/ under the worktree's admin
  # directory).
  [ -z "${6:-}" ] || printf '%s || echo "later: the command before failed"\n' "$6" >> "$work/later-$1.sh"
  [ -z "${5:-}" ] || printf 'git checkout -q -b %s\n' "$5" >> "$work/later-$1.sh"
  # shellcheck disable=SC2016  # the later step expands its own $RANDOM
  case $3 in
    push) printf 'echo "$RANDOM" >> later && git add later && git -c commit.gpgsign=false commit -qm later\n' >> "$work/later-$1.sh" ;;
  esac
  # A refusal counts only from the git command itself, never from a line
  # before it that stopped the script.
  printf 'echo "later: the %s runs"\n' "$3" >> "$work/later-$1.sh"
  case $3 in
    push) printf 'git push -q origin HEAD:refs/heads/%s\n' "$1" >> "$work/later-$1.sh" ;;
    fetch) printf 'git fetch -q origin\n' >> "$work/later-$1.sh" ;;
  esac
  run "$1" "$2" "$work/later-$1.sh"
  grep -qxF "later: the $3 runs" "$work/out-$1" \
    || fail "$1: the later script stopped before its $3 ($rc): $(tail -2 "$work/out-$1" | tr '\n' ' ')"
  case $4 in
    ok) [ "$rc" = 0 ] || fail "$1: the later $3 failed ($rc): $(tail -2 "$work/out-$1" | tr '\n' ' ')" ;;
    refused) [ "$rc" != 0 ] || fail "$1: the later $3 succeeded with nothing kept" ;;
  esac
}

kept() {  # dir: the url and credential entries kept in .git/config
  git -C "$work/ws/$1" config --local --get-regexp '^(url|credential)\.' 2>/dev/null | wc -l | tr -d ' '
}

helpers_of() {  # dir: every credential helper in .git/config, whatever its URL, in file order
  local line v out=
  while IFS= read -r line; do
    v=${line#* }
    [ "$v" = "$line" ] && v=
    case $v in
      '') out="$out empty" ;;
      "$work/op-helper") out="$out operator" ;;
      *edamame-checkout-token*) out="$out action" ;;
      *) out="$out unknown" ;;
    esac
  done < <(git -C "$work/ws/$1" config --local --get-regexp '^credential\.(.*\.)?helper$' 2>/dev/null)
  echo "${out# }"
}

action_key() {  # dir: the key of the action's kept helper (owner, server or none)
  local o s
  o=$(git -C "$work/ws/$1" config --local --get-all "credential.$BASE/edamametechnologies/.helper" 2>/dev/null | grep -c edamame-checkout-token)
  s=$(git -C "$work/ws/$1" config --local --get-all "credential.$BASE.helper" 2>/dev/null | grep -c edamame-checkout-token)
  case "$o $s" in
    '1 0') echo owner ;;
    '0 1') echo server ;;
    '0 0') echo none ;;
    *) echo "owner $o, server $s" ;;
  esac
}
# The action keeps 4 entries (the empty reset, its helper, the two self
# rewrites), and useHttpPath under the owner's key.
if [ "$path_keys" = yes ]; then want_key=owner own_n=5; else want_key=server own_n=4; fi

files_clean() {  # label: no file but the token file holds a token
  local f
  while IFS= read -r f; do
    [ "$f" = "$work/rt/edamame-checkout-token" ] && continue
    if grep -qF -e "$JOB" -e "$OTHER" "$f" 2>/dev/null; then fail "$1: $(basename "$f") holds a token"; fi
  done < <(find "$work/home" "$work/tmp" "$work/ws" "$work/rt" -type f)
}

# D: no customer configuration.
rm -f "$work/home/.gitconfig"
step d_true d_true true; later d_true_push d_true push ok
[ "$(kept d_true)" = "$own_n" ] || fail "d_true: $(kept d_true) entries kept, not the action's $own_n"
[ "$(action_key d_true)" = "$want_key" ] || fail "d_true: the action's helper is kept under [$(action_key d_true)], not the $want_key's key"
step d_false d_false false
helpers_may_get=yes; later d_false_fetch d_false fetch refused; helpers_may_get=no
[ "$(kept d_false)" = 0 ] || fail "d_false: $(kept d_false) entries kept with persist_credentials: false"

# E1: insteadOf to a URL with a user part.
customer '[url "http://someone:%s@127.0.0.1:%s/"]\n\tinsteadOf = %s/\n' "$OTHER" "$port" "$BASE"
step e1_false e1_false false
step e1_true e1_true true; later e1_true_push e1_true push ok

# E2: pushInsteadOf to a URL with a user part.
customer '[url "http://someone:%s@127.0.0.1:%s/"]\n\tpushInsteadOf = %s/\n' "$OTHER" "$port" "$BASE"
step e2_true e2_true true; later e2_true_push e2_true push ok

# E3: insteadOf to an unreachable ssh URL.
customer '[url "ssh://git@127.0.0.1:1/"]\n\tinsteadOf = %s/\n' "$BASE"
step e3_false e3_false false

# E4: a workspace kept across jobs.
rm -f "$work/home/.gitconfig"
step e4_a e4 true
rm -f "$work/rt/edamame-checkout-token"
later e4_stale e4 fetch refused
if grep -q 'No such file\|Permission denied\|edamame-checkout-token' "$work/out-e4_stale"; then
  fail "e4_stale: the kept helper complained once its token file was gone"
fi
step e4_b e4 true
[ "$(kept e4)" = "$own_n" ] || fail "e4_b: $(kept e4) entries after a second run (the entries grew or shrank)"
rm -f "$work/rt/edamame-checkout-token"
step e4_c e4 false
[ "$(kept e4)" = 0 ] || fail "e4_c: $(kept e4) entries left after a run with persist_credentials: false"

# E5: an operator's own rewrites onto the repository's URL and own helper for
# the server, in a kept workspace.
rm -f "$work/home/.gitconfig"
mine="git@example.invalid:edamame_posture.git"
if ! { git init -q "$work/ws/e5" \
        && git -C "$work/ws/e5" config --add "url.$BASE/edamametechnologies/edamame_posture.git.insteadOf" "$mine" \
        && git -C "$work/ws/e5" config --add "url.$BASE/edamametechnologies/edamame_posture.git.pushInsteadOf" "$mine" \
        && git -C "$work/ws/e5" config --add "credential.$BASE.helper" "$work/op-helper"; }; then
  echo "FAIL could not create E5's workspace"; exit 1
fi
operator() {  # dir: the operator's own rewrites still in .git/config
  git -C "$work/ws/$1" config --local --get-regexp '^url\.' 2>/dev/null | grep -cF " $mine"
}
step e5_a e5 true
[ "$(operator e5)" = 2 ] || fail "e5_a: $(operator e5) of the operator's 2 rewrites onto the repository's URL left after a run with persist_credentials: true"
[ "$(helpers_of e5)" = "operator empty action" ] || fail "e5_a: the helpers in .git/config are [$(helpers_of e5)], not the operator's, the empty reset, the action's"
[ "$(kept e5)" = $((3 + own_n)) ] || fail "e5_a: $(kept e5) entries kept, not the operator's 3 and the action's $own_n"
later e5_push e5 push ok
git -C "$work/ws/e5" config --add "credential.$BASE.helper" "$work/op-helper" \
  || { echo "FAIL could not add E5's second helper"; exit 1; }
step e5_b e5 true
[ "$(helpers_of e5)" = "operator operator empty action" ] || fail "e5_b: the helpers in .git/config are [$(helpers_of e5)], not the operator's two, the empty reset, the action's"
[ "$(kept e5)" = $((4 + own_n)) ] || fail "e5_b: $(kept e5) entries kept, not the operator's 4 and the action's $own_n"
later e5_push2 e5 push ok
step e5_c e5 false
[ "$(operator e5)" = 2 ] || fail "e5_c: $(operator e5) of the operator's 2 rewrites onto the repository's URL left after a run with persist_credentials: false"
[ "$(helpers_of e5)" = "operator operator" ] || fail "e5_c: the helpers in .git/config are [$(helpers_of e5)], not the operator's two alone"
[ "$(kept e5)" = 4 ] || fail "e5_c: $(kept e5) entries left, not the operator's 4"

# E5d: the operator's own empty helper for the server, then their helper, and
# no earlier run of the action.
if ! { git init -q "$work/ws/e5d" \
        && git -C "$work/ws/e5d" config --add "credential.$BASE.helper" '' \
        && git -C "$work/ws/e5d" config --add "credential.$BASE.helper" "$work/op-helper"; }; then
  echo "FAIL could not create E5d's workspace"; exit 1
fi
# (With a git before 2.27 the action's helper is under the server's key, where
# git config cannot tell the operator's empty entry from the action's: it goes.)
if [ "$path_keys" = yes ]; then e5d_kept="empty operator"; else e5d_kept="operator"; fi
step e5d_a e5d true
[ "$(helpers_of e5d)" = "$e5d_kept empty action" ] || fail "e5d_a: the helpers in .git/config are [$(helpers_of e5d)], not [$e5d_kept], the empty reset, the action's"
later e5d_push e5d push ok
step e5d_b e5d false
[ "$(helpers_of e5d)" = "$e5d_kept" ] || fail "e5d_b: the helpers in .git/config are [$(helpers_of e5d)], not [$e5d_kept]"

# E5e: the action ran first; the operator then writes a comment in the
# action's section (git keeps a section that holds one when its entries go)
# and adds a helper for the server, in a section after the action's.
git init -q "$work/ws/e5e" || { echo "FAIL could not create E5e's workspace"; exit 1; }
step e5e_a e5e true
if [ "$path_keys" = yes ]; then scope="$BASE/edamametechnologies/"; else scope=$BASE; fi
python3 - "$work/ws/e5e/.git/config" "$scope" <<'PY' || fail "e5e_a: no section of the action's in .git/config to write the operator's comment in"
import sys
p, scope = sys.argv[1:3]
lines = open(p).read().split('\n')
if f'[credential "{scope}"]' not in lines:
    sys.exit(1)
i = lines.index(f'[credential "{scope}"]')
lines.insert(i + 1, '\t# a note of the operator')
open(p, 'w').write('\n'.join(lines))
PY
git -C "$work/ws/e5e" config --add "credential.$BASE.helper" "$work/op-helper" \
  || { echo "FAIL could not add E5e's helper"; exit 1; }
step e5e_b e5e true
[ "$(helpers_of e5e)" = "operator empty action" ] || fail "e5e_b: the helpers in .git/config are [$(helpers_of e5e)], not the operator's, then the empty reset and the action's"
later e5e_push e5e push ok
step e5e_c e5e false
[ "$(helpers_of e5e)" = "operator" ] || fail "e5e_c: the helpers in .git/config are [$(helpers_of e5e)], not the operator's alone"

# E6: a submodule, under a customer rewrite of the server to a URL with a user part.
customer '[url "http://someone:%s@127.0.0.1:%s/"]\n\tinsteadOf = %s/\n\tpushInsteadOf = %s/\n' "$OTHER" "$port" "$BASE" "$BASE"
step e6 e6 true super "$supersha" true
[ "$(git -C "$work/ws/e6/sub" rev-parse HEAD 2>/dev/null)" = "$subsha" ] || fail "e6: the submodule is not checked out"
rm -f "$work/home/.gitconfig"  # the customer's own, the one file meant to hold their credential

# E7: the account's rewrite of the server to ssh (a deploy key): the
# submodule still goes over ssh, as without the action.
customer '[url "ssh://git@127.0.0.1:1/"]\n\tinsteadOf = %s/\n' "$BASE"
: > "$work/ssh.log"
xenv=(GIT_SSH_COMMAND="$(printf %q "$work/sshbin/ssh")")
step e7 e7 false super "$supersha" true
xenv=()
[ "$(git -C "$work/ws/e7/sub" rev-parse HEAD 2>/dev/null)" = "$subsha" ] || fail "e7: the submodule is not checked out"
grep -q 'edamametechnologies/sub\.git' "$work/ssh.log" || fail "e7: the submodule did not go over the account's ssh rewrite"

# E8: a submodule on another host, through the account's own helper for it.
customer '[credential "http://localhost:%s"]\n\thelper = %s/other-helper\n' "$port" "$work"
other_host_ok=yes
step e8 e8 false super2 "$super2sha" true
other_host_ok=no
[ "$(git -C "$work/ws/e8/other" rev-parse HEAD 2>/dev/null)" = "$othersha" ] || fail "e8: the submodule on the other host is not checked out"
grep -qx "other get localhost:$port" "$work/helpers.log" || fail "e8: the account's helper for the other host was not asked"
rm -f "$work/home/.gitconfig"

# E9: a submodule of another owner on the same server, through the account's
# own helper for the server, as without the action. (With a git before 2.27
# the action's helper answers for the whole server, and this submodule needs
# a token that reads it.)
if [ "$path_keys" = yes ]; then
  customer '[credential "%s"]\n\thelper = %s/other-helper\n' "$BASE" "$work"
  other_owner_ok=yes
  step e9 e9 false super3 "$super3sha" true
  other_owner_ok=no
  [ "$(git -C "$work/ws/e9/other" rev-parse HEAD 2>/dev/null)" = "$othersha" ] || fail "e9: the other owner's submodule is not checked out"
  grep -qx "other get 127.0.0.1:$port" "$work/helpers.log" || fail "e9: the account's helper for the server was not asked for the other owner's submodule"
  rm -f "$work/home/.gitconfig"
else
  ran=$((ran + 1))
  echo "SKIP e9: this git does not scope a credential helper to a path"
fi

# E10: a git that does not scope a helper to a path, then the workspace kept
# across an update of git.
xenv=(PATH="$work/oldgit:$PATH")
step e10_a e10 true
[ "$(action_key e10)" = server ] || fail "e10_a: the action's helper is kept under [$(action_key e10)], not the server's key"
grep -q 'does not scope a credential helper' "$work/out-e10_a" || fail "e10_a: the step did not say its helper is the server's"
later e10_push e10 push ok
xenv=()
step e10_b e10 true
[ "$(action_key e10)" = "$want_key" ] || fail "e10_b: the action's helper is kept under [$(action_key e10)], not the $want_key's key"
[ "$(helpers_of e10)" = "empty action" ] || fail "e10_b: the helpers in .git/config are [$(helpers_of e10)], not the empty reset and the action's"
[ "$(kept e10)" = "$own_n" ] || fail "e10_b: $(kept e10) entries kept, not the action's $own_n"
step e10_c e10 false
[ "$(kept e10)" = 0 ] || fail "e10_c: $(kept e10) entries left after a run with persist_credentials: false"

# E11: an operator's own entry under the action's key keeps its section where
# it is; their helper for the server follows it in a later section.
rm -f "$work/rt/edamame-checkout-token"
git init -q "$work/ws/e11" || { echo "FAIL could not create E11's workspace"; exit 1; }
printf '[credential "%s/edamametechnologies/"]\n\tusername = opuser\n[credential "%s"]\n\thelper = %s/op-helper\n' "$BASE" "$BASE" "$work" >> "$work/ws/e11/.git/config"
refused_line='No credential kept in .git/config (persist_credentials: true): git reads a credential helper after'
step e11_a e11 true
if [ "$path_keys" = yes ]; then
  grep -qF "$refused_line" "$work/out-e11_a" || fail "e11_a: the step did not say it kept nothing, and why"
  [ "$(helpers_of e11)" = "operator" ] || fail "e11_a: the helpers in .git/config are [$(helpers_of e11)], not the operator's alone"
  [ "$(kept e11)" = 2 ] || fail "e11_a: $(kept e11) entries in .git/config, not the operator's 2"
  [ ! -e "$work/rt/edamame-checkout-token" ] || fail "e11_a: the token file was written, with nothing kept"
  helpers_may_get=yes; later e11_push e11 push refused; helpers_may_get=no
else
  # The server's key: the action's entries go at the end of the section that
  # holds the operator's helper.
  [ "$(helpers_of e11)" = "operator empty action" ] || fail "e11_a: the helpers in .git/config are [$(helpers_of e11)], not the operator's, the empty reset, the action's"
  later e11_push e11 push ok
fi
printf '[credential]\n\thelper = %s/op-helper\n' "$work" >> "$work/ws/e11/.git/config"
rm -f "$work/rt/edamame-checkout-token"
step e11_b e11 true
grep -qF "$refused_line" "$work/out-e11_b" || fail "e11_b: the step did not say it kept nothing, and why"
[ "$(helpers_of e11)" = "operator operator" ] || fail "e11_b: the helpers in .git/config are [$(helpers_of e11)], not the operator's two"
[ "$(kept e11)" = 3 ] || fail "e11_b: $(kept e11) entries in .git/config, not the operator's 3"
[ ! -e "$work/rt/edamame-checkout-token" ] || fail "e11_b: the token file was written, with nothing kept"
step e11_c e11 false
[ "$(helpers_of e11)" = "operator operator" ] || fail "e11_c: the helpers in .git/config are [$(helpers_of e11)], not the operator's two"
[ "$(kept e11)" = 3 ] || fail "e11_c: $(kept e11) entries in .git/config, not the operator's 3"

# E12: git-lfs asks for a credential with the path only where useHttpPath is
# true for the URL: the checkout's smudge and the owner submodule's (in the
# step), then a later request of the job.
customer '[filter "fakelfs"]\n\tsmudge = %s %%f\n' "$work/lfs-smudge"
answered() {  # label file: git answered the request in the file with the job's token
  if [ ! -s "$2" ]; then
    fail "$1: no credential request was made"
  elif ! grep -qxF "password=$JOB" "$2"; then
    fail "$1: the request was not answered with the job's token"
  fi
  rm -f "$2"
}
step e12_a e12 true lfs "$lfssha" true
answered e12_a_smudge "$work/fills/smudge-a.bin"
answered e12_a_submodule_smudge "$work/fills/smudge-b.bin"
uhp=$(git -C "$work/ws/e12" config --type=bool --get-urlmatch credential.usehttppath "$BASE/edamametechnologies/x.git" 2>/dev/null)
if [ "$path_keys" = yes ]; then
  [ "$uhp" = true ] || fail "e12_a: useHttpPath is [$uhp] for the owner's repositories, not true"
else
  [ -z "$uhp" ] || fail "e12_a: useHttpPath is [$uhp] with the server's key"
fi
# shellcheck disable=SC2016  # the later step expands its own command substitution
printf '%q "$(git remote get-url origin)" %q\n' "$work/lfs-fill" "$work/fills/later" > "$work/later-e12_lfs.sh"
run e12_lfs e12 "$work/later-e12_lfs.sh"
answered e12_lfs "$work/fills/later"
if command -v git-lfs > /dev/null 2>&1; then
  # Real git-lfs: the server answers 401 without the job's token, and only the
  # job's token is accepted on the owner's repositories.
  before=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["authorized"])' "$work/stats.json")
  printf 'git lfs locks > /dev/null 2>&1 || true\n' > "$work/later-e12_gitlfs.sh"
  run e12_gitlfs e12 "$work/later-e12_gitlfs.sh"
  after=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["authorized"])' "$work/stats.json")
  [ "$after" -gt "$before" ] || fail "e12_gitlfs: git-lfs did not send the job's token"
else
  ran=$((ran + 1))
  echo "SKIP e12_gitlfs: git-lfs is not installed"
fi
step e12_b e12 false lfs "$lfssha"
[ "$(kept e12)" = 0 ] || fail "e12_b: $(kept e12) entries left after a run with persist_credentials: false"
rm -f "$work/home/.gitconfig"

# E13: what git reads after .git/config is checked too; what it reads before
# it is not.
customer ''
rm -f "$work/rt/edamame-checkout-token"
git init -q "$work/ws/e13g" || { echo "FAIL could not create E13's workspaces"; exit 1; }
step e13g e13g true
grep -qF 'Kept a credential helper' "$work/out-e13g" || fail "e13g: nothing kept with only the account's and the system's helpers besides the action's"
[ "$(action_key e13g)" = "$want_key" ] || fail "e13g: the action's helper is kept under [$(action_key e13g)], not the $want_key's key"
view=$("${envs[@]}" git -C "$work/ws/e13g" config --includes --get-regexp '^credential\.(.*\.)?helper$' 2>/dev/null)
case $view in
  *"$work/own-helper"*edamame-checkout-token*) ;;
  *) fail "e13g: git does not read the account's helper before the action's" ;;
esac
rm -f "$work/rt/edamame-checkout-token"
if ! { git init -q "$work/ws/e13w" && git -C "$work/ws/e13w" config extensions.worktreeConfig true \
        && git -C "$work/ws/e13w" config --worktree credential.helper "$work/op-helper"; }; then
  echo "FAIL could not create E13's worktree helper"; exit 1
fi
step e13w e13w true
grep -qF "$refused_line" "$work/out-e13w" || fail "e13w: the step did not say it kept nothing, and why"
[ "$(kept e13w)" = 0 ] || fail "e13w: $(kept e13w) entries in .git/config, not none"
[ ! -e "$work/rt/edamame-checkout-token" ] || fail "e13w: the token file was written, with nothing kept"
[ "$(git -C "$work/ws/e13w" config --worktree --get credential.helper)" = "$work/op-helper" ] || fail "e13w: the operator's worktree helper was changed"
helpers_may_get=yes; later e13w_push e13w push refused; helpers_may_get=no
# The same file while its extension is off: git does not read it, and a later
# git sparse-checkout init turns the extension on.
rm -f "$work/rt/edamame-checkout-token"
if ! { git init -q "$work/ws/e13d" \
        && printf '[credential]\n\thelper = %s/op-helper\n' "$work" > "$work/ws/e13d/.git/config.worktree"; }; then
  echo "FAIL could not create E13's dormant worktree file"; exit 1
fi
step e13d e13d true
grep -qF "$refused_line" "$work/out-e13d" || fail "e13d: the step did not say it kept nothing, and why"
[ "$(kept e13d)" = 0 ] || fail "e13d: $(kept e13d) entries in .git/config, not none"
[ ! -e "$work/rt/edamame-checkout-token" ] || fail "e13d: the token file was written, with nothing kept"
[ "$(git -C "$work/ws/e13d" config --file "$work/ws/e13d/.git/config.worktree" --get credential.helper)" = "$work/op-helper" ] || fail "e13d: the operator's worktree file was changed"
helpers_may_get=yes; later e13d_push e13d push refused later 'git sparse-checkout init --cone'; helpers_may_get=no
[ "$(git -C "$work/ws/e13d" config --get extensions.worktreeConfig)" = true ] || fail "e13d: the later git sparse-checkout did not turn the worktree's file on"
rm -f "$work/rt/edamame-checkout-token"
git init -q "$work/ws/e13c" || { echo "FAIL could not create E13's workspaces"; exit 1; }
xenv=(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0="$work/op-helper")
step e13c e13c true
if [ "$cfg_count" = yes ]; then
  grep -qF "$refused_line" "$work/out-e13c" || fail "e13c: the step did not say it kept nothing, and why"
  [ "$(kept e13c)" = 0 ] || fail "e13c: $(kept e13c) entries in .git/config, not none"
  [ ! -e "$work/rt/edamame-checkout-token" ] || fail "e13c: the token file was written, with nothing kept"
  helpers_may_get=yes; later e13c_push e13c push refused; helpers_may_get=no
else
  grep -qF 'Kept a credential helper' "$work/out-e13c" || fail "e13c: nothing kept, with a GIT_CONFIG_COUNT this git does not read"
  later e13c_push e13c push ok
fi
xenv=()
# An include after the action's entries counts whatever its condition: the
# operator's helper on a branch a later step creates, from the worktree's own
# file, then from .git/config after an operator's entry under the action's
# key (which keeps the action's entries in that section, before the include).
printf '[credential]\n\thelper = %s/op-helper\n' "$work" > "$work/op-include.cfg"
rm -f "$work/rt/edamame-checkout-token"
if ! { git init -q "$work/ws/e13i" && git -C "$work/ws/e13i" config extensions.worktreeConfig true \
        && git -C "$work/ws/e13i" config --worktree includeIf.onbranch:later.path "$work/op-include.cfg"; }; then
  echo "FAIL could not create E13's worktree include"; exit 1
fi
step e13i e13i true
grep -qF "$refused_line" "$work/out-e13i" || fail "e13i: the step did not say it kept nothing, and why"
[ "$(kept e13i)" = 0 ] || fail "e13i: $(kept e13i) entries in .git/config, not none"
[ ! -e "$work/rt/edamame-checkout-token" ] || fail "e13i: the token file was written, with nothing kept"
helpers_may_get=yes; later e13i_push e13i push refused later; helpers_may_get=no
rm -f "$work/rt/edamame-checkout-token"
if ! { git init -q "$work/ws/e13j" \
        && printf '[credential "%s/edamametechnologies/"]\n\tusername = opuser\n' "$BASE" >> "$work/ws/e13j/.git/config" \
        && git -C "$work/ws/e13j" config --add includeIf.onbranch:later.path "$work/op-include.cfg"; }; then
  echo "FAIL could not create E13's include"; exit 1
fi
step e13j e13j true
[ "$(git -C "$work/ws/e13j" config --local --get includeIf.onbranch:later.path)" = "$work/op-include.cfg" ] || fail "e13j: the operator's include was changed"
if [ "$path_keys" = yes ]; then
  grep -qF "$refused_line" "$work/out-e13j" || fail "e13j: the step did not say it kept nothing, and why"
  [ "$(kept e13j)" = 1 ] || fail "e13j: $(kept e13j) entries in .git/config, not the operator's 1"
  [ ! -e "$work/rt/edamame-checkout-token" ] || fail "e13j: the token file was written, with nothing kept"
  helpers_may_get=yes; later e13j_push e13j push refused later; helpers_may_get=no
else
  # The server's key: the action's section goes at the end of the file, after
  # the include, and its empty entry drops the operator's helper.
  grep -qF 'Kept a credential helper' "$work/out-e13j" || fail "e13j: nothing kept, with the include before the action's section"
  later e13j_push e13j push ok later
fi
# The job's GIT_CONFIG_PARAMETERS (the form every git reads).
rm -f "$work/rt/edamame-checkout-token"
git init -q "$work/ws/e13p" || { echo "FAIL could not create E13's workspaces"; exit 1; }
xenv=(GIT_CONFIG_PARAMETERS="'credential.helper=$work/op-helper'")
step e13p e13p true
grep -qF "$refused_line" "$work/out-e13p" || fail "e13p: the step did not say it kept nothing, and why"
[ "$(kept e13p)" = 0 ] || fail "e13p: $(kept e13p) entries in .git/config, not none"
[ ! -e "$work/rt/edamame-checkout-token" ] || fail "e13p: the token file was written, with nothing kept"
helpers_may_get=yes; later e13p_push e13p push refused; helpers_may_get=no
xenv=()
# Every worktree of the repository reads the shared .git/config, the action's
# entries with it, and then its own config.worktree. A linked worktree an
# earlier job registered holds the operator's helper in its file, with the
# extension on (e13k) and off (e13m: a later git sparse-checkout in that
# worktree turns it on); the later push runs there. Then the step runs in a
# linked worktree of a main worktree whose path holds a space: its own file
# dormant (e13n), and the main worktree's file (e13o, the extension on, the
# later push from the main worktree).
mkwt() {  # main linked branch: a repository with one commit and a linked worktree
  # (one file in it: a git before 2.27 refuses a sparse checkout that leaves
  # no entry in the worktree)
  git init -q "$work/ws/$1" && printf 'pre\n' > "$work/ws/$1/wt-seed" && git -C "$work/ws/$1" add wt-seed \
    && "${envs[@]}" git -C "$work/ws/$1" -c commit.gpgsign=false commit -q -m pre \
    && "${envs[@]}" git -C "$work/ws/$1" worktree add -q -b "$3" "$work/ws/$2" > /dev/null 2>&1
}
rm -f "$work/rt/edamame-checkout-token"
if ! { mkwt e13k e13kwt e13kb && git -C "$work/ws/e13k" config extensions.worktreeConfig true \
        && printf '[credential]\n\thelper = %s/op-helper\n' "$work" > "$work/ws/e13k/.git/worktrees/e13kwt/config.worktree"; }; then
  echo "FAIL could not create E13's linked worktrees"; exit 1
fi
step e13k e13k true
grep -qF "$refused_line" "$work/out-e13k" || fail "e13k: the step did not say it kept nothing, and why"
[ "$(kept e13k)" = 0 ] || fail "e13k: $(kept e13k) entries in .git/config, not none"
[ ! -e "$work/rt/edamame-checkout-token" ] || fail "e13k: the token file was written, with nothing kept"
helpers_may_get=yes; later e13k_push e13kwt push refused; helpers_may_get=no
rm -f "$work/rt/edamame-checkout-token"
if ! { mkwt e13m e13mwt e13mb \
        && printf '[credential]\n\thelper = %s/op-helper\n' "$work" > "$work/ws/e13m/.git/worktrees/e13mwt/config.worktree"; }; then
  echo "FAIL could not create E13's linked worktrees"; exit 1
fi
step e13m e13m true
grep -qF "$refused_line" "$work/out-e13m" || fail "e13m: the step did not say it kept nothing, and why"
[ "$(kept e13m)" = 0 ] || fail "e13m: $(kept e13m) entries in .git/config, not none"
[ ! -e "$work/rt/edamame-checkout-token" ] || fail "e13m: the token file was written, with nothing kept"
helpers_may_get=yes; later e13m_push e13mwt push refused '' 'git sparse-checkout init --cone'; helpers_may_get=no
[ "$(git -C "$work/ws/e13m" config --get extensions.worktreeConfig)" = true ] || fail "e13m: the later git sparse-checkout did not turn the worktrees' files on"
rm -f "$work/rt/edamame-checkout-token"
if ! { mkwt "e13n main" e13n e13nb && git -C "$work/ws/e13n main" checkout -q --detach \
        && printf '[credential]\n\thelper = %s/op-helper\n' "$work" > "$work/ws/e13n main/.git/worktrees/e13n/config.worktree"; }; then
  echo "FAIL could not create E13's linked worktrees"; exit 1
fi
step e13n e13n true
grep -qF "$refused_line" "$work/out-e13n" || fail "e13n: the step did not say it kept nothing, and why"
[ "$(kept e13n)" = 0 ] || fail "e13n: $(kept e13n) entries in .git/config, not none"
[ ! -e "$work/rt/edamame-checkout-token" ] || fail "e13n: the token file was written, with nothing kept"
helpers_may_get=yes; later e13n_push e13n push refused '' 'git sparse-checkout init --cone'; helpers_may_get=no
rm -f "$work/rt/edamame-checkout-token"
if ! { mkwt "e13o main" e13o e13ob && git -C "$work/ws/e13o main" checkout -q --detach \
        && git -C "$work/ws/e13o main" config extensions.worktreeConfig true \
        && git -C "$work/ws/e13o main" config --worktree credential.helper "$work/op-helper"; }; then
  echo "FAIL could not create E13's linked worktrees"; exit 1
fi
step e13o e13o true
grep -qF "$refused_line" "$work/out-e13o" || fail "e13o: the step did not say it kept nothing, and why"
[ "$(kept e13o)" = 0 ] || fail "e13o: $(kept e13o) entries in .git/config, not none"
[ ! -e "$work/rt/edamame-checkout-token" ] || fail "e13o: the token file was written, with nothing kept"
helpers_may_get=yes; later e13o_push "e13o main" push refused; helpers_may_get=no
rm -f "$work/home/.gitconfig"

customer '[url "http://someone:%s@127.0.0.1:%s/"]\n\tinsteadOf = %s/\n[http "%s/"]\n\textraheader = X-Left-By: the account\n' "$OTHER" "$port" "$BASE" "$BASE"
if ! { git init -q "$work/ws/w" && git -C "$work/ws/w" config credential.helper "$work/op-helper" \
        && git -C "$work/ws/w" config "http.$BASE/.extraheader" "X-Left-By: another checkout"; }; then
  echo "FAIL could not create W's workspace"; exit 1
fi
printf 'bash %q https 0\n' "$here/scripts/wait_for_access.sh" > "$work/wait.sh"
# A refusal ends the wait at once, not in 19 minutes.
mkdir -p "$work/nosleep"
# shellcheck disable=SC2016  # the stand-in expands its own $PPID
printf '#!/bin/sh\nkill $PPID\n' > "$work/nosleep/sleep"
chmod +x "$work/nosleep/sleep"
before=$(authorized)
run w w "$work/wait.sh" PATH="$work/nosleep:$PATH" GIT_TRACE_CURL="$work/curl-w" ACTION_TOKEN="$JOB" GITHUB_SERVER_URL="$BASE" WAIT_REPOSITORY=edamametechnologies/edamame_posture
[ "$rc" = 0 ] || { fail "w: the wait exits $rc, not 0"; sed 's/^/  | /' "$work/out-w"; }
grep -qF 'access granted after 0 minutes' "$work/out-w" || fail "w: the wait did not say that access is granted"
grep -q 'ls-remote' "$work/trace-w" || fail "w: git did not read the repository"
grep -q 'git-upload-pack' "$work/curl-w" || fail "w: git's requests are not in its trace"
if grep -qi 'x-left-by' "$work/curl-w"; then fail "w: a header of the account's or of another checkout's was sent"; fi
# curl's request, then the two of git ls-remote (one with a git that speaks the older protocol).
[ $(($(authorized) - before)) -ge 2 ] || fail "w: $(($(authorized) - before)) requests with the job's token, not curl's and git's"
rm -rf "$work/ws/w"
rm -f "$work/home/.gitconfig"

files_clean files
users=$(python3 -c 'import json, sys; print(",".join(json.load(open(sys.argv[1]))["users"]))' "$work/stats.json")
[ "$users" = x-access-token ] || fail "the server saw the user names [$users], not x-access-token alone"
users=$(python3 -c 'import json, sys; print(",".join(json.load(open(sys.argv[1]))["other_users"]))' "$work/stats.json")
[ "$users" = acct ] || fail "the other host saw the user names [$users], not the account's alone"

if [ "$ran" != 64 ]; then fail "ran $ran steps, not 64"; fi
if [ "$fails" -gt 0 ]; then
  echo "test_checkout_credentials: $fails failure(s)"
  exit 1
fi
echo "test_checkout_credentials: $ran steps (D, E1-E13, W): OK"
