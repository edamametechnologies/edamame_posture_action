# Changelog

All notable changes to this GitHub Action are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

The moving major-version tag (`v1`) follows the latest backwards-compatible
release once an organization admin moves it (only admins may update `v*`
tags). Immutable `vX.Y.Z` tags are published for reproducible pins; see the
README "Pinning" section.

## [Unreleased]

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
