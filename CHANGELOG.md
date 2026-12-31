# Changelog

All notable changes to this GitHub Action are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

The moving major-version tag (`v1`) follows the latest backwards-compatible
release once an organization admin moves it (only admins may update `v*`
tags). Immutable `vX.Y.Z` tags are published for reproducible pins; see the
README "Pinning" section.

## [Unreleased]

## [1.4.0] - 2026-12-31

### Added

- `agent_kill_switch_policy` and `agent_kill_switch_attacks` (`off` | `warn` |
  `enforce`, default empty): the agent kill switch of EDAMAME Posture 2.4.1
  and later. The daemon stops an AI agent's own processes when the
  organization's AI policy fails on the device and a cause names the agent
  (the policy trigger), or when a confirmed Critical attack pattern finding
  is attributed to the agent (the attacks trigger); with `warn` it only
  reports what it would stop. Both are off by default: an input left empty
  passes no option, and the daemon keeps the setting it has stored. The kill
  switch is in force only while the attack pattern detector
  (`attack_pattern_detection: true`) or the AI Assistant runs. Where
  `cancel_on_violation` cancels the workflow run, the kill switch stops the
  agent and the job continues; the two can be combined. The action passes
  `--agent-kill-switch-policy` and `--agent-kill-switch-attacks` to the
  installer and to the disconnected start. Any other value fails the
  action's first step, before anything is installed or started, and an
  EDAMAME Posture older than 2.4.1 fails the setup with an error that says
  so. The README section "Agent Kill Switch" gives the limits (an agent is
  stopped a few seconds after it starts, not prevented from starting) and
  how to read the status (`edamame_posture agent-kill-switch-status`).
- The two inputs do not take `quarantine`, the mode EDAMAME Posture 2.4.2 adds
  to its policy trigger: the action's first step refuses it and names the modes
  to use. A quarantine locks the agent's programs on the machine, and would
  stay on the runner after the job; `enforce` stops the agent.

### Fixed

- On a self-hosted Windows runner whose `PATH` lists the Windows tools first,
  the daemon's logs were reported as "No logs found" and not collected
  (`display_logs`): the action ran Windows' `find.exe`.
- In an organization with an IP allow list, a clone of a private repository
  could be refused ("The repository owner has an IP allow list enabled")
  seconds after `wait_for_api` and `wait_for_https` had passed: a runner's
  entry can leave the list and come back a few seconds later. The wait now
  ends when the access has held for 30 seconds without a refusal, within the
  same limit of about 19 minutes per input, and `wait_for_https` reads the
  repository with `git ls-remote` and the token, as a clone does. A repository
  anyone can read still ends the wait at the first answer.
- A wait that fails names the repository and says what refused it: the IP
  allow list, or a token that cannot read the repository. Before, it showed
  the last answer or status code only.
- `wait_for_https` asks the server the workflow runs on (`GITHUB_SERVER_URL`),
  as the checkout does, not github.com on every server.

## [1.3.0] - 2026-12-27

### Added

- `edamame_posture_version`: install a given EDAMAME Posture release
  (`X.Y.Z`), a prerelease included, with that release's own installer
  (`install.sh --version`, EDAMAME Posture 2.4.0 and later; an older
  release's installer is refused, since it would install the latest
  release instead). Empty, the default, keeps the latest published
  release. It falls back to the `EDAMAME_ACTION_POSTURE_VERSION` environment
  variable and writes it for the later steps of the job. The release
  pipeline uses it to run the test workflows on the version it built
  before publishing it: `test.yml`, `test_vulnerability_gate.yml`,
  `test_adversarial_evasion.yml`, `test_cancel_on_violation.yml`,
  `CVE-2025-30066.yml` and `agent_security_attacks.yml` take a
  `posture_version` dispatch input, and `scripts/posture_release_ref.sh`
  takes the triggers from that version's tag.
- `auto_whitelist_unsettled` (`learn` | `enforce`, default `learn`): what
  a whitelist that has not settled after `auto_whitelist_max_iterations`
  runs does. `learn` keeps learning it: a new endpoint does not fail the
  job, and the whitelist is enforced only once
  `auto_whitelist_stability_consecutive_runs` runs in a row saw nothing
  new. Each such run warns (one `::warning::` line and the job summary)
  that the whitelist has not settled after N runs, with what the last five
  learning runs added: counts, and at most ten names in the warning and per
  run in the summary. `enforce` enforces it as it stands, as every earlier
  version did. Any other value fails the setup. The state and the verdict
  gain `recent_runs` (the last five learning runs: iteration, run id,
  endpoints outside the whitelist, added, removed, at most 20 names added);
  the state format stays 2, a state without the field loads with an empty
  record, and an earlier version of the action ignores the field. For the
  pools an earlier version enforced at `auto_whitelist_max_iterations`, see
  Changed.
- The setup now warns when `whitelist` is set together with a custom
  whitelist in the same call (`auto_whitelist`, or `set_custom_whitelists`
  with `custom_whitelists_path` and without `create_custom_whitelists`), and
  names the whitelist that applies (with both, the custom whitelist file,
  which is loaded last). A custom whitelist applies in place of the named
  whitelist; the two are not merged. A daemon started with a whitelist name
  keeps its live whitelist check, which `cancel_on_violation` acts on, and
  that check then checks the custom whitelist; the warning says so with an
  "if", since a daemon started with neither a name nor `check_whitelist`
  has no live check. With the auto-whitelist and `cancel_on_violation`, the
  warning adds that a learning run is then cancelled at its first endpoint
  not learned yet. A later call that loads a custom whitelist or the
  auto-whitelist in place of a named whitelist an earlier call applied warns
  too, names that whitelist, and adds the learning-run sentence when that
  call set `cancel_on_violation`. A job's first call that loads one without
  the step "Apply this job's whitelist" (no setup inputs, or a call that
  reads the attack pattern findings) warns about its own `whitelist`.
- `auto_whitelist`: the teardown warns, in the job log and the job summary,
  when its workflow run already holds the pool's artifact, uploaded by
  another job. Jobs or matrix legs that share a pool name upload one
  artifact, and each upload replaces the one before it: what the other jobs
  learned is lost. The teardown reads the run's artifacts with the job's
  token (`actions: read`, which the setup needs too); in a re-run, only the
  artifacts of the current attempt count. The warning changes no verdict,
  and an error while checking is a warning about the check, not a failure.
  The README gives what the check does not see.
- `auto_whitelist_verdict.json` records `name_matches` with edamame_posture
  2.3.5 and later: for the sessions the whitelist matched by destination
  name, how the daemon could confirm that name for the session's address (the
  README lists the counts). It is a record: it changes no result, and an
  older edamame_posture leaves it `null`.
- The session gates (`exit_on_whitelist_exceptions`,
  `exit_on_blacklisted_sessions`, `exit_on_anomalous_sessions`, with
  `dump_sessions_log`) are scoped to the job: when the installed
  edamame_posture accepts `get-sessions --since` (2.3.5 and later), the action
  passes `--since` with the job's setup time (`EDAMAME_POSTURE_SETUP_TIME`),
  as it does for the attack pattern gate. On a runner that outlives jobs, a
  session fails a gate only when its last activity is at or after the setup;
  a session that started before and is still active counts, and so does a
  session without a readable last activity. The older sessions the daemon
  still holds are printed as warnings, and nothing is dismissed. With an
  older edamame_posture, or a job without a recorded setup time, every
  session the daemon holds counts, as before.

### Changed

- `checkout`: git gets the token from a credential helper, for the
  repositories of the workflow repository's owner on the checkout's server.
  The runner account's and the system's credential helpers are not asked for
  those repositories. With `persist_credentials: true`, `.git/config` keeps a
  helper that reads the token from a file the runner deletes at the end of
  the job.
- `checkout`: submodules of another owner, on the same server or on another
  host, are fetched with the runner account's own credentials (its helpers,
  or a deploy key behind an ssh rewrite), as in 1.2.8. GitHub-hosted runners
  have none: set `checkout_submodules: false` and check such a private
  submodule out in a step of your own, with a token that can read it.
- `checkout`: when the runner account's git configuration rewrites
  `https://github.com/` to an http(s) URL with a user part, that rewrite is
  not applied to submodules of the repository's owner. They are fetched with
  the action's `token`, which must then be able to read them: `github.token`
  reads no other private repository, so pass a fine-grained PAT or a GitHub
  App token of that owner with contents read, and drop the rewrite. Rewrites
  to ssh, and to a URL without a user part, are unchanged.
- `checkout` with a git before 2.27, which cannot scope a credential helper
  to a path: the action's helper answers for every repository on the server,
  so `token` must be able to read every private submodule there.
- `persist_credentials: true` keeps nothing, and the step prints a warning,
  when git would ask another credential helper after the action's: a later
  entry, a worktree's `config.worktree` (also while
  `extensions.worktreeConfig` is off), an include, or the job's
  `GIT_CONFIG_*` entries. Later git commands of the job then authenticate as
  with `persist_credentials: false`. The check reads git's configuration as
  it stands when the step ends. A workflow that runs untrusted code after
  the checkout should use `persist_credentials: false`.
- `persist_credentials: true` and Docker: a step that runs git in a Docker
  container of its own (`docker run` with the workspace mounted, or a Docker
  container action) does not have the file the kept helper reads,
  `$RUNNER_TEMP/edamame-checkout-token`. With `docker run`, mount that file
  at the same path; otherwise pass the step a token of its own.
- On a runner that keeps its workspace, the next checkout removes what an
  earlier run kept; an operator's own helpers and rewrites stay.
- git-lfs requests (`git lfs pull`, a pre-push upload, the smudge of the
  checkout and of the owner's submodules) are answered by the action's
  helper.
- GitLab pipeline cancellation uses `GITLAB_TOKEN`, a token with API access,
  only: with only `CI_JOB_TOKEN` it sends nothing and logs an error. It needs
  curl 7.55 or later, and an HTTP error is now logged as a failure.
- The daemon logs in the job log (`display_logs`, the dumps when a wait of
  the setup times out, the service status) and the copies `display_logs`
  keeps under `EDAMAME_DAEMON_LOGS_PATH` need Python 3.8 or later on the
  runner. GitHub-hosted runners have it; the image of a container job may
  not. Without it, the job log names each log with its size instead of
  printing it, and no copy is kept.
- What the posture CLI prints in the action's steps, its errors included, is
  shown in the job log as text, as are the daemon logs above. In these lines
  `##[` becomes `## [`, a `::` at the start of a line or after leading blanks
  becomes `: :`, and a NUL byte becomes `?`; a last line without a new line
  gains one. What a gate prints is shown line by line, as the command prints
  it. The files the gates read (findings, status, the whitelists) and the
  exit codes of the steps are unchanged.
- `auto_whitelist`: the teardown's log shows each value of an endpoint it
  prints (name, address, port, protocol, process, network owner; the
  endpoints outside the whitelist, the endpoints added, the runs kept in the
  state, the warning of a whitelist that has not settled) and each run id
  with every character but letters, digits, space and `. * _ : / < > , ( ) -`
  as `?`, and each line of its lists starts with `- `. An error the daemon
  gives is shown whole, on one line, with `##[` as `## [` and `%` as `?`, in
  the log and in the job's error. The whitelist and the verdict keep
  everything as learned; `recent_runs` keeps each name on one line, cut to
  200 characters. A run kept without a count of the endpoints it added is
  shown as `?`, not as a run that added nothing.
- `auto_whitelist`: a whitelist that has not settled after
  `auto_whitelist_max_iterations` runs keeps learning by default (see
  `auto_whitelist_unsettled` under Added) instead of being enforced as it
  stands. A pool an earlier version enforced at
  `auto_whitelist_max_iterations` goes back to learning at its first run
  with this version (for workflows that use `@v1`, once `v1` moves to it):
  its runs no longer fail on a new endpoint, they learn what the job
  contacts, the endpoints its enforcing runs refused included, and the
  whitelist is enforced again once it settles. To keep such a pool
  enforced as it stands, set `auto_whitelist_unsettled: enforce`.
  `promote_exceptions` still acts on enforcing runs only, so under `learn`
  it adds endpoints only to a whitelist that settled; a learning run learns
  whatever it says. A teardown of this version after a setup of an earlier
  version (a job that calls two versions of the action) reads the missing
  setting as `enforce`, the behaviour that setup had.
- `auto_whitelist`: a learning run whose learned whitelist no longer allows
  an endpoint of the stored one is not counted as stable (the stable count
  goes back to 0), whatever it added and whatever
  `auto_whitelist_stability_threshold` says. The action compares the two
  whitelists itself, on what each endpoint allows (names, family patterns,
  addresses, ports, protocol, process), not on descriptions; an endpoint the
  learned whitelist only widens is not counted. An endpoint without a name
  or an address (a whole network, by its AS fields) is still allowed only by
  another without a name or an address, with the same AS number, owner and
  country. The count is in
  `auto_whitelist_verdict.json` (`removed_count`), in the state
  (`last_removed_count`) and in the job log. This works with every posture
  version.
- `check_whitelist` no longer needs a `whitelist` name with edamame_posture
  2.3.5 and later: the daemon starts with it, and its live whitelist check
  reads the whitelist the daemon has loaded at each check (a custom
  whitelist or the auto-whitelist loaded later; with none loaded there is
  nothing to check). The daemon's log names the list the check reads when it
  changes. With an older edamame_posture the daemon refuses to start and the
  setup fails. With `auto_whitelist` and `cancel_on_violation`, the live
  check then cancels a learning run at its first endpoint not learned yet,
  as with `whitelist`. When the call loads no whitelist at all (no
  `whitelist`, no `auto_whitelist`, no custom whitelist file loaded: a
  create run only writes its file), the setup warns that the end-of-job
  whitelist gate checks nothing and that the live check has no whitelist of
  this job to check.
- The setup warns when `check_whitelist`, `auto_whitelist` and
  `cancel_on_violation` are set without a `whitelist` name: a learning run
  may be cancelled at its first endpoint that is not learned yet. With a
  custom whitelist file, which applies in place of the auto-whitelist, it
  does not warn.
- `cancel_on_violation` with `packet_capture` (edamame_posture 2.3.5 and
  later): a stop of the capture the daemon was running cancels the pipeline,
  with the same mechanism as the other live cancels. Once the capture has
  been seen running, a check that finds it stopped and no longer wanted (an
  operator's `stop_capture`, agentic protection turned off, a managed
  policy) cancels at once, and so does a check that finds it not running
  but still wanted (a start or restart of it failed), with a line that says
  the capture could not be restarted. A capture restart under way or one
  that worked (an interface change, a whitelist, blacklist or filter
  change), the action's own steps and teardown, and a capture that never
  started do not cancel. A capture that dies under the daemon is seen when
  the daemon reconciles its capture: a failed start then cancels, one that
  works does not.
- `exit_on_anomalous_sessions` (edamame_posture 2.3.5 and later) says in its
  output when the anomaly model had not judged any session yet.
- The session gates (`dump_sessions_log` with an `exit_on_*` input) read a
  fresh session list with edamame_posture 2.3.5 and later: `get-sessions`
  first asks the daemon for a capture pass and waits for it, so the step can
  take up to 30 s longer. A pass that cannot run adds one line to its output
  and changes no exit code.
- The default whitelists (`whitelist: github_ubuntu`, `github_macos`,
  `github_windows`, `github`, `builder`, `edamame`) are narrower: they name
  the services the runner and EDAMAME Posture use, and entries that name a
  network owner apply only to destinations without a name. A job that connects
  to a destination they no longer cover reports a whitelist exception (and
  fails with `exit_on_whitelist_exceptions`); add the destination to a custom
  whitelist.
- This repository's own auto-whitelist lifecycle test, not a change for
  workflows that use the action: each of its runs has a pool of its own, it
  sets `auto_whitelist_unsettled: enforce` so that it reaches an enforcing
  run within six runs, its job summary says why the enforcing run enforced,
  and the workflow it dispatches refuses a pool name with a character other
  than a letter, a digit, `.`, `_` or `-`.

### Fixed

- `edamame_minimum_score` and `edamame_policy`: when the policy check fails
  the job, the job log shows what the check printed.
- `augment_custom_whitelists` (with EDAMAME Posture 2.3.5 and later) keeps
  every hand-written entry of the loaded custom whitelist: two entries with
  the same port and protocol but other names, addresses or ports were
  reduced to one, so the sessions the dropped one allowed stopped conforming.
  The result also keeps the other lists `custom_whitelist` extends, so it
  can be loaded again, and the destinations of a learned host family the
  current host-ownership rules no longer allow are learned again in the
  same run instead of one run later.
- README, "Combining with Default Whitelists": it said that a named whitelist
  and a custom whitelist are merged for enforcement. A custom whitelist
  replaces the named whitelist, and a whitelist file may `extends` only the
  whitelists it defines; the section now says so, and says what the live
  whitelist check does next to a custom whitelist.
- README: two enforcement examples set `check_whitelist` with a custom
  whitelist and no `whitelist` name, and a daemon older than edamame_posture
  2.3.5 does not start with `check_whitelist` and no name. They now set
  `whitelist`, which turns the live check on with every version, and say
  why. The README no longer says that a named whitelist is applied from the
  runner's OS: it is applied when the `whitelist` input names it.
- README and input descriptions: the session gates need the packet capture
  (`packet_capture`, or `network_scan` with `packet_capture: auto`). Exit 1
  is a violation; exit 2 is a gate that could not certify (the capture is
  not running, or the daemon did not answer) while none found a violation.
  A blacklisted or anomalous session the daemon holds is still a violation
  with the capture off. The README also says how the session gates are
  scoped to the job, and that the daemon's live whitelist and blacklist
  checks are not: they count every session the daemon holds. It no longer
  says that the live cancellation counts every active finding: the daemon
  counts the findings first seen since the setup time it inherited, else
  since its own start.
- `auto_whitelist_artifact_name`: the description asks for a name unique
  per matrix job, with every matrix value the jobs differ by, for example
  `edamame-auto-whitelist-${{ matrix.runs-on }}-${{ matrix.target }}` in the
  workflow. Jobs that share a name share one artifact, and the last to
  finish replaces what the others learned.

### Security

- Security improvements. Updating is recommended.

## [1.2.8] - 2026-12-06

### Added

- `auto_whitelist`: a job whose setup is 2 hours or more before the teardown
  check now gets a warning, in the job log and the job summary. The daemon's
  session list keeps a session for about 2 hours after its last packet,
  whether or not it is in the whitelist, and a host past 100,000 sessions
  drops some earlier, so the traffic of such a job that ended more than 2
  hours before the check may be neither checked (enforcing run) nor learned
  (learning run), and nothing said so. The verdict is not changed by the
  warning. The setup also exports `EDAMAME_POSTURE_SETUP_EPOCH`, the job's
  setup time in seconds since the epoch.

### Changed

- The attack pattern gate now reads the findings before the auto-whitelist
  and custom whitelist steps, so it is not affected by what those steps make
  the daemon re-read; a gate failure still fails the job after the
  auto-whitelist check, and the steps in between run as before.

### Fixed

- `display_logs`: the daemon's logs are now collected when an earlier step
  of the same invocation failed, the attack-pattern gate included, which is
  the case the README recommends the input for. The step was skipped there.

- `auto_whitelist`: the teardown check now covers the last minute of a job's
  traffic. A daemon before edamame_posture 2.3.5 refreshes its session list
  about once a minute, and a connection opened shortly before the teardown
  was neither checked (an enforcing run could pass with it) nor learned.
  With such a daemon the teardown repeats the check until the daemon's list
  has been refreshed, or until a call made about 70 seconds after the first
  one found no change, which lengthens the teardown of jobs that use
  `auto_whitelist` by about that time. The time the repeated calls take
  counts toward those 70 seconds, so a daemon that answers slowly is asked
  fewer times instead of as many times as one that answers at once. From
  edamame_posture 2.3.5 the daemon refreshes its session list for the check
  itself and says so in its answer: the teardown then makes one call, which
  normally takes one capture pass and about 2 seconds and can take up to
  about three minutes when a pass is slow (a learning run's second call,
  which learns, waits for a pass of its own). The teardown says what it
  checks before its first call. A check the daemon refuses is not repeated:
  it certifies nothing and fails the job.
- `auto_whitelist`: a teardown check whose answer reports a success without
  the number of sessions checked or the list of those not in the whitelist
  now fails the job as a refused check does ("Nothing is certified"). Since
  the auto-whitelist was reworked in 1.2.0, such an answer was read as no
  session and an empty list, and an enforcing run passed on it. It is refused
  at once, without the repeat an older daemon gets, and so is an answer that
  is not one JSON document: a later answer is never compared with one the
  teardown cannot read. The learning call is read the same way: a success
  without the learned whitelist or the list of endpoints it added fails the
  run.
- `auto_whitelist`: a check the daemon refuses now gets the `refused`
  verdict, and the job fails with the daemon's reason ("Nothing is
  certified"). After a call the daemon refuses, edamame_posture prints the
  daemon's log on its standard output, after the answer. Since the
  auto-whitelist was reworked in 1.2.0, the teardown read that output as one
  answer, could not read it, and failed the job as if edamame_posture were
  older than 2.0.3, with the daemon's reason only in the step's error output.
  A refusal is now read from the first line of the output; every other
  answer, a success above all, is still read whole.
- `auto_whitelist`: a learning run counts as stable only when the check saw
  nothing outside the whitelist and the learning call added nothing. An
  endpoint that reached the daemon's session list between the two calls was
  added without breaking the run of stable runs, so the whitelist could be
  enforced right after a run that added to it. With edamame_posture 2.3.5,
  which reads the list afresh for each call, the two calls always read two
  capture passes.
- `dump_attack_pattern_trace`: the trace is now dumped when
  `exit_on_attack_pattern_findings` (or `exit_on_vulnerability_findings`)
  fails the job in the same invocation. Before, the failing gate skipped the
  dump, and the trace artifact was empty in the one case it is needed for.

## [1.2.7] - 2026-12-05

### Changed

- `cancel_pipeline_script`: a custom script path now reaches the daemon. With
  edamame_posture 2.3.4 the daemon runs the script only when it is a regular
  file with a single name, owned by root or by the account that started the
  daemon, and that no other account can write to; otherwise it uses its
  built-in cancellation. On Linux and macOS the action refuses a path that is
  a link or belongs to another account. Requires edamame_posture 2.3.4.
- Windows runners: with the threat models published for edamame_posture
  2.3.4, a Windows runner on physical hardware whose system volume's
  encryption cannot be read (a Windows Server without the BitLocker feature)
  reports the disk encryption check as unknown, which fails a policy that
  requires disk encryption. Runners on virtual machines (GitHub's hosted
  runners, cloud instances) still skip the check.

### Security

- Security improvements. Updating is recommended.

## [1.2.6] - 2026-11-10

### Fixed

- On hosts with a classic `sudo`, the action passes its environment to the
  daemon and to apt with `-E` again. Version 1.2.5 named the variables with
  `--preserve-env=list` on every `sudo` that accepts a list, and a classic
  `sudo` writes the values of variables named that way to its log (the auth
  log or the journal). On a self-hosted runner that log outlives the job: it
  can hold the secrets a workflow exposed to the action's steps since
  1.2.5. The named list is now used only where it is needed (sudo-rs, which
  ignores `-E`). Operators of self-hosted runners that ran 1.2.5 should
  review and purge the `sudo` entries of that period and consider rotating
  the secrets those jobs carried.

## [1.2.5] - 2026-11-04

### Fixed

- The daemon receives the action's environment on hosts whose `sudo` is
  sudo-rs (Ubuntu 25.10 and later, GitHub's `ubuntu-26.04` runners): the
  credentials, the LLM key and the CI detection it reads from the steps'
  environment. sudo-rs ignores `-E` with a warning, which also landed in the
  JSON some steps capture. The action now names the variables to preserve
  (sudo 1.8.21 and later, sudo-rs) and keeps `-E` on older sudo; the same
  applies to its apt calls.

## [1.2.4] - 2026-10-30

### Changed

- `auto_remediate` no longer turns off automatic login: `automatic login
  enabled` joins the default `skip_remediations`. A self-hosted Windows
  runner that starts at an automatic logon did not come back after its next
  reboot. A workflow that sets `skip_remediations` replaces the default list
  and should add the entry itself.

## [1.2.3] - 2026-10-21

### Changed

- Windows setup installs only what the run needs: `wget` only when `curl`
  is missing, and the Visual C++ runtime only when the system lacks it.
  A Chocolatey feed outage no longer fails the setup on a runner that
  already has these tools.

## [1.2.2] - 2026-10-12

### Added

- `persist_credentials` input (default `true`). With `checkout: true` and
  `persist_credentials: false`, the token is removed from the `origin` remote
  URL once the checkout is done, so no credential stays in `.git/config` for
  the rest of the job. Jobs that run `git push` or `git fetch` on that remote
  keep the default.

### Fixed

- Auto-whitelist artifact in container jobs: the upload now reads the job's
  own whitelist directory (`EDAMAME_AUTO_WHITELIST_DIR`) on every runner kind.
  In a container job it stored only `auto_whitelist.json`, without the state
  file, and the next run refused to start a whitelist from that artifact.

## [1.2.1] - 2026-10-03

### Fixed

- `wait_for_https` waits until the runner can actually fetch the
  repository: it probes the endpoint a git clone uses and succeeds only when
  access is granted, instead of accepting the redirect GitHub returns for any
  repository address. The token is passed to curl on stdin, not on its
  command line.
- The auto-whitelist teardown no longer fails on a runner with many
  sessions: it passes the exception and addition lists to `jq` through
  files, where a long list used to exceed the size a single command-line
  argument may have.

## [1.2.0] - 2026-10-01

Requires edamame_posture 2.0.3 or later.

### Added

- Windows self-hosted runners: the first setup of a job stops the processes
  an earlier, interrupted job left running (its posture daemon, build or test
  processes). Only processes started by the runner's earlier jobs are
  stopped, each one is logged, and no file or service is touched.
- `adjudication_mode` input: how the attack pattern detector publishes
  without an LLM adjudicator: `llm` (default), `advisory` (publish the
  deterministic result when the LLM fails or is not configured) or
  `deterministic` (never consult the LLM; the strict gate then needs no LLM
  provider or key).
- The `whitelist` input is applied to the daemon at setup, also when a
  persistent runner reuses a running daemon. An unknown name fails the setup
  and lists the names that exist.

### Changed

- With edamame_posture 2.0.3 or later, the attack pattern gate asks posture
  itself to count only findings first seen since this job's setup
  (`--since`); older posture versions keep the action's own scoping.

- Auto-whitelist:
  - A run's mode, learning or enforcing, is decided at setup from the
    whitelist's saved state. Once the whitelist has settled, a job that
    contacts an endpoint outside it fails, and the endpoint is not added.
  - A learning run counts toward stability when it saw nothing outside the
    whitelist; with `auto_whitelist_stability_threshold` above 0, also when
    its additions stay at or under that percentage of the whitelist's
    entries. After `auto_whitelist_max_iterations` learning runs, the
    whitelist is enforced as it stands, with a warning.
  - Each job is checked, and learns, against the whitelist file it
    downloaded, from the traffic seen since its setup.
  - One artifact per runner pool, OS and architecture: the action appends
    the runner OS and architecture to `auto_whitelist_artifact_name`
    (`edamame-auto-whitelist-ubuntu-latest` is stored as
    `edamame-auto-whitelist-ubuntu-latest-linux-x64`). Artifacts are read
    from earlier runs of the same workflow, on the same branch of the same
    repository, started by `push`, `workflow_dispatch`, `schedule`,
    `merge_group`, `release` or `repository_dispatch`.
  - The job fails when the whitelist artifact cannot be listed or
    downloaded; a new whitelist starts only when no eligible artifact
    exists. In an organization with an IP allow list, use connected mode
    with `wait_for_api: true`: the setup then waits until the allow list
    lets the runner list the artifacts (up to about 20 minutes).
  - `promote_exceptions: true` adds the endpoints outside an enforced
    whitelist instead of failing the job, lists them, and keeps them in
    `auto_whitelist_added.json` in the artifact.
  - Each run records its result in `auto_whitelist_verdict.json` (in the
    artifact, and during the job in `EDAMAME_AUTO_WHITELIST_DIR`) and in the
    job summary.
  - Migration: every runner pool learns its whitelist again under the new
    artifact name; artifacts from earlier versions are not read. Delete them
    once the new ones exist (README, "Artifact naming").
  - Deprecated: `auto_whitelist_state_artifact_name` is ignored; the state
    travels in the whitelist artifact.
- Whitelist matching (edamame_posture 2.0.3): a destination with a name
  (DNS answer or TLS SNI) is matched by its name. An entry's addresses cover
  destinations without a name and, in an entry without a domain, named
  destinations outside shared hosting and CDN networks. A custom whitelist
  that allows a service on a CDN or cloud front end only by its address
  needs a `domain` entry for it.
- `exit_on_whitelist_exceptions` checks the whitelist the job set up. A job
  that set none has nothing to check; a whitelist that cannot be checked
  (capture not running) fails the job.
- `set_custom_whitelists` loads an empty whitelist as it is (it allows
  nothing) and fails the step when the daemon refuses the file.
- `augment_custom_whitelists` learns on top of the file at
  `custom_whitelists_path`, from the traffic seen since the job's setup.
- `debug: true` on macOS installs the debug PKG with an edamame_posture 2.0.3
  or later installer; with an older installer it installs the release PKG
  and keeps debug logging on.
- The attack pattern gate (`exit_on_attack_pattern_findings`, legacy
  `exit_on_vulnerability_findings`) fails only on findings first seen after
  the job's setup. On a persistent self-hosted runner, findings earlier jobs
  left active are printed as warnings with their first-seen time and stay in
  the history. The setup time is exported as `EDAMAME_POSTURE_SETUP_TIME`.
  The detector's liveness checks still fail the gate.
- The installer is the `install.sh` asset of the latest edamame_posture
  release, published with the binaries it installs. When neither that
  installer nor a release can be resolved or downloaded, the setup fails;
  no older installer or version is used instead.
- The action calls the `attack-pattern-*` posture subcommands
  (edamame_posture 1.3.18 or later); inputs are unchanged and the legacy
  `vulnerability_*` inputs are still accepted.
- Release workflow (maintainers): releases only from `main`, requires
  `test.yml` and `test_vulnerability_gate.yml` green on the commit, and
  publishes `vX.Y.Z` without moving `v1`; an organization admin moves `v1`
  once the release is validated.

### Fixed

- Setup waits for the daemon to answer before starting the attack pattern
  detector and the file monitor.

### Documentation

- `wait_repository`: in a public repository, set it to a private repository
  the job needs so `wait_for_api` / `wait_for_https` wait for that access.
  `token` is also the token these waits use.
- README: the pinning example reads `@v1.2.0`, and moving `v1` is described
  as an admin step taken once a release is validated.

## [1.1.10] - 2026-09-29

### Security

- Security improvements. Updating is recommended.

### Added

- `agentic_mode: off` turns agentic protection off (the Assistant, attack
  pattern detection, divergence detection; edamame_posture 2.0.2 or later).
  The strict vulnerability gate treats it like `disabled`.

## [1.1.9] - 2026-09-26

### Fixed

- Linux: a package installed or upgraded later in the job no longer
  restarts the posture daemon. The action installs
  `/etc/needrestart/conf.d/50-edamame-posture.conf`, so needrestart lists
  the daemon instead of restarting it.

## [1.1.8] - 2026-09-25

### Added

- `wait_repository` input: the repository `wait_for_api` and
  `wait_for_https` probe (default: the workflow's repository). In a public
  repository, set it to a private repository the job needs.

### Changed

- `wait_for_api` and `wait_for_https` try 20 times (about 19 minutes)
  instead of 10.

## [1.1.7] - 2026-09-25

### Removed

- The "Sync system clock" setup step, which could hold up the setup on
  self-hosted Windows runners.

### Fixed

- Setup retries transient Hub errors while waiting for the connection
  instead of failing.
- Linux: package installs recover from transient package index errors.

## [1.1.6] - 2026-07-20

### Fixed

- Setup waits longer for a newly registered device to become visible in
  EDAMAME Hub before failing.

## [1.1.5] - 2026-05-28

### Fixed

- The installer finds the latest edamame_posture release reliably on
  GitHub-hosted runners, instead of sometimes installing an old version.

### Documentation

- Recommended `auto_whitelist_artifact_name` naming: one artifact per
  runner pool (`edamame-auto-whitelist-${{ matrix.runs-on }}` or a literal
  runs-on suffix). See README "Artifact naming (runner pools)".

## [1.1.4] - 2026-05-22

### Added

- Preferred attack pattern detector inputs: `attack_pattern_detection`,
  `attack_pattern_detection_interval`, `dump_attack_pattern_findings` and
  `exit_on_attack_pattern_findings`. Each takes precedence when set; the
  legacy `vulnerability_*` names remain accepted.
- Agent security attack detection demo workflow
  (`.github/workflows/agent_security_attacks.yml`).

### Changed

- Documentation and input descriptions refer to "attack pattern
  detection"; the legacy `vulnerability_*` input names are kept.
- `auto_whitelist_max_iterations` defaults to `25` (was `15`).

## [1.1.3] - 2026-05-16

### Changed

- Live cancellation (`cancel_on_violation`) uses attack pattern findings
  when `vulnerability_detection` and `exit_on_vulnerability_findings` are
  both enabled.
- The strict vulnerability gate requires LLM adjudication at setup:
  `agentic_mode: analyze` or `auto`, an `agentic_provider`, and the
  provider's credential in the environment.
- Disconnected mode passes `agentic_interval` to the daemon, like connected
  mode.

### Removed

- Support for posture binaries without `vulnerability-findings
  --active-only` and `vulnerability-status --fail-on-findings`.

## [1.1.2] - 2026-05-15

### Changed

- `dump_vulnerability_findings` prints the daemon's findings as they are,
  and the gate is edamame_posture's own
  (`vulnerability-status --fail-on-findings`).

## [1.1.1] - 2026-05-15

### Fixed

- `stop: true` gives the stop command 30 seconds before verifying and, if
  needed, forcing the daemon to stop, so a stop can no longer hang the job.

## [1.1.0] - 2026-05-14

### Added

- `EDAMAME_DAEMON_LOGS_PATH`, exported with `display_logs: true`: the
  directory holding a copy of the daemon's logs, ready for
  `actions/upload-artifact`. See README "Daemon log collection".
- `dump_vulnerability_findings: true` prints each active finding's details
  (key, check, severity, description, process, destination, open files,
  detection basis).
- README "Pinning": the moving `@v1` tag and immutable `@vX.Y.Z` tags.

### Fixed

- `display_logs: true` collects the daemon's rolling logs
  (`/var/log/edamame/edamame_*_<pid>.YYYY-MM-DD` on Unix, beside the binary
  on Windows).
- Unix: `/var/log/edamame` is created writable for both the daemon and the
  CLI, so CLI commands no longer print log permission errors.

### Changed

- The vulnerability gate fails on active HIGH/CRITICAL findings; LOW
  findings stay visible without failing it.
- Release workflow (maintainers): publishes an immutable `vX.Y.Z` tag and
  release, and validates the version, the CHANGELOG entry and a green
  `test.yml` on the commit first.

## [1.0.0] - 2026-04-17

- Initial immutable-tag release.
- Composite action covering: setup, network scan, packet capture, policy
  checks, custom and auto-whitelist lifecycle, runtime vulnerability gate,
  eBPF support verification, and stop.
