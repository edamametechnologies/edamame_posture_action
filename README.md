# EDAMAME Posture GitHub Action

> **EDAMAME** is the trust layer for AI agents and the machines they run on, proven by both security posture and runtime behavior. **EDAMAME Posture** secures CI/CD runners and any server running AI agents, cloud or self-hosted, **EDAMAME Security** protects workstations and the AI agents on them, **EDAMAME Hub** gives teams fleet visibility, AI governance and proof, and **EDAMAME Portal** handles account access and the managed LLM subscription.

Harden GitHub Actions runners and continuously verify runtime/network behavior to catch suspicious activity fast — before it turns into source/code or secret exfiltration.

### At a glance

- **Runner hardening**: Baseline security checks + optional **auto-remediation** to reduce drift and obvious misconfigurations.
- **Network anomaly detection**: Optional **network scanning** + **packet capture** with **L7 process attribution** (process name, path, parent lineage, open files, temp-origin detection) to surface unexpected outbound traffic and suspicious destinations.
- **“Token loophole” mitigation (access control)**: Add an extra enforcement layer via **EDAMAME Hub** that continuously checks **identity + device posture + context** so **stolen tokens/keys can’t be used from untrusted endpoints**.
- **Supply-chain / backdoor signals**: Detect “unexpected network behavior” patterns that show up in real incidents (e.g., **CVE-2025-30066**-style surprises) by comparing observed traffic to your expected baseline/allowlist.
- **Developer-first**: Works on **Windows, Linux, and macOS** runners with copy/paste setup.

For the broader “Zero Trust at the GitHub layer” framing (your GitHub organization reachable only from machines that meet your policies, through GitHub's own IP allow list), see: https://www.edamame.tech/zerotrust-github

Watch: [Gate a GitHub Actions build on its runner's posture, its egress and attacks](https://youtu.be/rwHbr6JwHp8) · [An API key for EDAMAME Posture in your CI/CD](https://youtu.be/c7XXrqBRAKE)

### Pinning

- Default: `uses: edamametechnologies/edamame_posture_action@v1`. Picks up
  the latest backwards-compatible v1 release automatically. Recommended
  for most users.
- Reproducible: `uses: edamametechnologies/edamame_posture_action@v1.2.0`
  (or any other `vX.Y.Z` on the [releases page](https://github.com/edamametechnologies/edamame_posture_action/releases)).
  Pinned to an immutable tag. Recommended for release-critical
  workflows where you need byte-identical action behavior across runs.

Every release publishes an immutable `vX.Y.Z` tag and its GitHub
Release. The moving `v1` tag then follows it; moving `v1` is reserved
to organization admins (only they may update or delete `v*` tags), so
`@v1` changes only once a release has been validated. See
[`CHANGELOG.md`](CHANGELOG.md) for the version history.

## Overview
This GitHub Action sets up and configures [EDAMAME Posture](https://github.com/edamametechnologies/edamame_posture_cli), the CLI for runner and build-host trust gates, posture checks, and optional runtime network enforcement.
It supports Windows, Linux, and macOS runners, checking for and installing any missing dependencies such as wget, curl, jq, Node.js, etc.

## Quickstart (copy/paste)

```yaml
name: edamame-posture

on: [push]

jobs:
  posture:
    runs-on: ubuntu-latest
    steps:
      - name: Setup EDAMAME Posture
        uses: edamametechnologies/edamame_posture_action@v1
        with:
          edamame_user: ${{ vars.EDAMAME_POSTURE_USER }}      # required for connected mode
          edamame_domain: ${{ vars.EDAMAME_POSTURE_DOMAIN }}
          edamame_pin: ${{ secrets.EDAMAME_POSTURE_PIN }}
          edamame_id: ${{ github.run_id }}
          network_scan: true
          packet_capture: true
          auto_remediate: true

      - name: Dump EDAMAME sessions
        uses: edamametechnologies/edamame_posture_action@v1
        with:
          dump_sessions_log: true
          exit_on_whitelist_exceptions: true
```

## Key inputs (most commonly used)

- `edamame_user`, `edamame_domain`, `edamame_pin`, `edamame_id`: Connected-mode credentials (recommended for artifact access and auto-whitelist).
- `network_scan` / `packet_capture`: Enable monitoring and capture (set both to `true` for full visibility).
- `auto_remediate`: Apply safe fixes before your build.
- `whitelist`: Named list to enforce (`github_ubuntu`, `github_macos`, `github_windows`, `github`, `builder`, `edamame`); an unknown name fails the setup; a custom whitelist applies in its place.
- `auto_whitelist`: Learn the runner pool's egress whitelist across runs, then enforce it (a new endpoint fails the job).
- `dump_sessions_log` + `exit_on_*`: Fail the workflow on violations at teardown.
- `vulnerability_detection` + `dump_vulnerability_findings`: Start the runtime CVE-style detector and fail later if active findings exist.
- `agent_kill_switch_policy` / `agent_kill_switch_attacks`: Stop an AI agent's own processes when it breaks the organization's AI policy or a confirmed attack is attributed to it (`off`, `warn` or `enforce`; edamame_posture 2.4.1 or later). See [Agent Kill Switch](#5-agent-kill-switch).

## Adversarial Coverage (CVE-Style)

This repository includes adversarial tests that exercise runtime network-policy enforcement against CVE-2025-30066-style behavior.

Covered patterns:
- allowed-domain exfiltration (non-gating)
- DNS-over-HTTPS
- CDN piggybacking
- process masquerade

Configuration and runners:
- `tests/adversarial_scenarios.json` (source of truth for scenarios and expected outcomes)
- `tests/run_adversarial_lima.sh` (local runner)
- `.github/workflows/test_adversarial_evasion.yml` (CI runner; matrix is generated from `tests/adversarial_scenarios.json`)

Local example:

```bash
./tests/run_adversarial_lima.sh --scenario dns_over_https --mode enforcement
```

Limitations:
- This validates runtime policy enforcement and behavioral signals; it is not a CVE signature scanner.

## Runtime Vulnerability Gate

Use this when you want the CI job to stop on EDAMAME runtime vulnerability findings, similar to `exit_on_whitelist_exceptions` or `exit_on_blacklisted_sessions`.

This gate does **not** require an LLM provider or API key. The detector emits model-independent runtime findings from packet capture, blacklist/anomaly evidence, file integrity events, and host telemetry. For CI/security gates, though, configuring an LLM is strongly recommended: EDAMAME can use it for adjudication, suppression of likely false positives, and clearer human-readable alert text. Without an LLM, raw detector findings still gate the workflow.

```yaml
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      - name: Start EDAMAME runtime monitoring
        uses: edamametechnologies/edamame_posture_action@v1
        with:
          disconnected_mode: true
          network_scan: true
          packet_capture: true
          vulnerability_detection: true
          vulnerability_detection_interval: "60"

      - name: Build and test
        run: |
          ./build.sh
          ./test.sh

      - name: Stop on runtime vulnerability findings
        uses: edamametechnologies/edamame_posture_action@v1
        with:
          dump_vulnerability_findings: true
          exit_on_vulnerability_findings: true
```

The final step prints the detector status and fails the workflow when there are active **alertable** findings (HIGH or CRITICAL severity, non-dismissed). The action prefers `active_alertable_findings` from the daemon when available so LOW-severity ambient findings (e.g. CI bootstrappers like `rustup-init` running from `/tmp/`, build scripts writing benign `.log` artifacts) stay visible in the dashboard for operator triage without by themselves failing the run. Older daemons that predate the alertable counter fall back to the raw `active_findings` total.

For postmortem of a wedged daemon (e.g. an integration test that hung and tripped the gate), set `display_logs: true` in the same end-of-job invocation. See [Daemon log collection](#daemon-log-collection) below for the upload pattern.

### Persistent self-hosted runners: only this job's findings fail the gate

On a self-hosted runner that keeps its posture daemon between jobs, the daemon's finding history outlives each job: a finding an earlier job left active (never triaged, never dismissed) would otherwise fail every later job on that runner. The gate therefore fails only on findings **first seen after this job's setup**:

- The setup invocation records the time the job's setup started (`EDAMAME_POSTURE_SETUP_TIME`, exported to the job) and the findings the detector already reports at that point (`EDAMAME_POSTURE_GATE_BASELINE`, a file under `$RUNNER_TEMP`).
- At the gate, an active HIGH/CRITICAL finding counts as older when it was already active at the setup, or when nothing at all was first seen since the setup. Older findings are printed as warnings with their first-seen time (an upper bound, "first seen no later than", unless the daemon reports a per-finding `first_detected`); the gate fails on the others.
- Nothing is dismissed or cleared: the history is unchanged, and the older findings stay visible until someone triages and dismisses them on the runner.
- If the detector already reported a finding first seen during the setup itself, the findings present at setup are not trusted as older ones (a finding from the setup window is not an earlier job's), and the gate falls back to counting every active finding unless nothing was first seen since the setup.
- On a fresh runner (GitHub-hosted, ephemeral), nothing predates the setup, so every finding counts as before.

The detector's liveness checks (detector off or stalled, adjudication withheld) are never scoped: they fail the gate whatever the age of the findings.

The session gates (`exit_on_whitelist_exceptions`, `exit_on_blacklisted_sessions`, `exit_on_anomalous_sessions`, with `dump_sessions_log`) are scoped to the job as well when the installed edamame_posture accepts `get-sessions --since` (2.3.5 and later): the action passes `--since "$EDAMAME_POSTURE_SETUP_TIME"`, and a session fails a gate only when its last activity is at or after the setup. A session that started before the setup and is still active counts, and so does a session without a readable last activity. The older sessions the daemon still holds are printed as warnings; nothing is dismissed. With an older edamame_posture every session the daemon holds counts. On a runner whose daemon outlives jobs, make the action's setup invocation the job's first step: traffic of the steps before it is outside the session gates' scope.

The live cancellation that `cancel_on_violation` enables runs in the daemon. Its attack pattern check counts the findings first seen since the setup time the daemon inherited (`EDAMAME_POSTURE_SETUP_TIME`, when this job's setup started it), otherwise since the daemon's own start; a daemon an earlier job left running keeps that earlier start. Its whitelist and blacklist checks are not scoped to a job: they count every session the daemon holds, which covers everything it captured since it started. On a runner whose daemon outlives jobs, a session an earlier job left (a blacklisted one, for instance) still counts in a later job's live checks.

## Daemon log collection

When `display_logs: true` is set, the action dumps every EDAMAME daemon log file (`/var/log/edamame/edamame_*_<pid>.YYYY-MM-DD` on Linux/macOS, the binary's parent directory on Windows) into the job log AND keeps a copy of each under a stable directory in `$RUNNER_TEMP`. Both go through the action's log sanitizer, which needs Python 3.8 or later on the runner (GitHub-hosted runners have it; the image of a container job may not). The directory path is exported as the `EDAMAME_DAEMON_LOGS_PATH` env var so a downstream step can hand it to `actions/upload-artifact` without having to recompute paths or trust the daemon's PID.

Pattern:

```yaml
      - name: Stop on runtime vulnerability findings
        uses: edamametechnologies/edamame_posture_action@v1
        with:
          dump_vulnerability_findings: true
          exit_on_vulnerability_findings: true
          display_logs: true

      - name: Upload EDAMAME daemon logs
        if: always() && env.EDAMAME_DAEMON_LOGS_PATH != ''
        uses: actions/upload-artifact@v4
        with:
          name: edamame-daemon-logs-${{ github.job }}
          path: ${{ env.EDAMAME_DAEMON_LOGS_PATH }}
          if-no-files-found: ignore
```

Notes:
- The action pre-creates `/var/log/edamame` with mode `1777` on Unix runners, so both the root daemon and non-`sudo` CLI invocations can write their PID-suffixed log files without "Permission denied" warnings.
- Each file is tail-capped at 2 MB in the job log to keep the run page responsive; the copy in `EDAMAME_DAEMON_LOGS_PATH` is uncapped.
- Without Python 3.8 or later the job log names each file with its size instead of printing it, the step warns, and the directory in `EDAMAME_DAEMON_LOGS_PATH` is left empty.
- What the job log shows of the daemon's log files, and of the posture CLI's output in the action's steps, its errors included, passes through a filter: `##[` becomes `## [`, a `::` at the start of a line or after leading blanks becomes `: :`, and a NUL byte becomes `?`; a last line without a new line gains one. What a gate prints is shown line by line, as the command prints it. The files the gates read and the exit codes are unchanged, and the copies in `EDAMAME_DAEMON_LOGS_PATH` do not pass through this filter.
- If no daemon ever started in this job (e.g. the action only ran in `stop` or dump mode and the daemon was never up), the directory exists but may be empty -- `if-no-files-found: ignore` keeps that from failing the upload.

## Installation Behavior

This action uses an intelligent installation strategy that prefers package managers over direct binary downloads.

### Multi-Step Optimization

When the action is called multiple times in the same workflow (e.g., setup → policy checks → augment → stop), it intelligently skips redundant operations:

**Initial Setup Call (credentials provided):**
- Runs the installer to download/upgrade the binary
- Installer configures service/daemon
- Service starts with network flags
- Packet capture begins

**Subsequent Calls (policy checks, augment, dump, stop):**
- Skips the installer step entirely
- Avoids any chance of stopping the running daemon for a binary refresh
- Service keeps running with original configuration
- Packet capture data preserved for augmentation

The installer is skipped when any of the following inputs is set, since these
operations target an already-running daemon and a surprise binary refresh
could otherwise kill it mid-workflow:

- `stop`, `dump_sessions_log`
- `edamame_policy`, `edamame_minimum_score`
- `create_custom_whitelists`, `augment_custom_whitelists`

### Package Manager Priority (Default)

The action automatically detects the platform and attempts installation via the appropriate package manager:

| Platform | Package Manager | Command | Fallback |
|----------|----------------|---------|----------|
| **macOS** | Homebrew | `brew install --cask edamametechnologies/tap/edamame-posture` | Direct binary download |
| **Windows** | Chocolatey | `choco install edamame-posture` | Direct binary download |
| **Linux (Alpine)** | APK | `apk add edamame-posture` | Direct binary download (musl) |
| **Linux (Debian/Ubuntu)** | APT | `apt install edamame-posture` | Direct binary download (glibc/musl) |
| **Linux (Other)** | N/A | - | Direct binary download (musl) |

**Supported Linux Distributions:**
- Alpine Linux (APK package manager)
- Debian/Ubuntu and derivatives (APT package manager)
- Containers (Ubuntu 18.04+, Alpine, etc.)
- Custom distros (fallback to musl or glibc binary)

### Installation States

The action handles different installation states intelligently:

1. **Not Installed**
   - Attempts package manager installation first
   - Falls back to direct binary download if package manager fails
   - Makes binary executable and sets up environment

2. **Already Installed**
   - Detects existing installation (via package manager or binary)
   - If installed via package manager: attempts to upgrade to latest version
   - If already running with matching credentials: skips restart
   - Sets appropriate command path for subsequent steps

3. **Debug Mode**
   - Package managers don't support debug builds
   - Automatically falls back to direct binary download
   - Downloads debug version from GitHub releases

### Command Path Resolution

The action sets `EDAMAME_POSTURE_CMD` based on the installation method and environment:

- **Package Manager Install**: `sudo -E edamame_posture` (Linux/macOS) or `edamame_posture` (Windows)
- **Direct Binary Install**: `sudo -E ./edamame_posture` (Linux/macOS) or `./edamame_posture.exe` (Windows)
- **Pre-existing Install**: Detected automatically from system PATH

**Privilege Escalation**:
- Uses `sudo -E` to preserve environment variables (required for CI/CD detection)
- Falls back to `doas` on Alpine Linux (where `sudo` is not available by default)
- Runs directly if already root (e.g., in containers)
- Windows: No privilege escalation needed

### Self-Hosted vs. GitHub-Hosted Runners

- **Self-Hosted Runners**  
  - Detects existing installations and preserves them
  - Attempts upgrades via the same method used for installation
  - Skips restart if already running with correct configuration

- **GitHub-Hosted Runners**  
  - Fresh installation on each run
  - Prefers package managers for cleaner, system-integrated installs
  - Falls back to binary download if package manager unavailable

## Inputs

- `edamame_user`: EDAMAME Posture user (required to start the process in the background)  
- `edamame_domain`: EDAMAME Posture domain (required to start the process in the background)  
- `edamame_pin`: EDAMAME Posture PIN (required to start the process in the background). Pass it from a secret; the action hands it to the installer and the daemon in the `EDAMAME_PIN` environment variable, never on a command line (installers older than 2.0.2 still get `--pin`)  
- `edamame_id`: EDAMAME identifier suffix (required when starting the process in the background)  
- `edamame_policy`: EDAMAME policy name that the device must comply with (the action will fail if the device does not comply)  
- `edamame_minimum_score`: Minimum score that the device must achieve (the action will fail if the device does not achieve the minimum score)  
- `edamame_mandatory_threats`: Comma-separated list of mandatory threats that the device must not exhibit (the action will fail if the device detects these threats)  
- `edamame_mandatory_prefixes`: Comma-separated list of mandatory tag prefixes covering threats that the device must not exhibit (the action will fail if the device does not have the prefixes)  
- `auto_remediate`: Automatically remediate posture issues (default: false)  
- `skip_remediations`: Remediations to skip (comma-separated) (default: `remote login enabled,remote desktop enabled,local firewall disabled,automatic login enabled`)  
- `network_scan`: Scan the local network for critical devices (default: false)  
- `packet_capture`: Capture network traffic (`auto` mirrors `network_scan`; set to `true`/`false` to override)  
- `check_whitelist`: When `true`, turn on the daemon's live whitelist check, which `cancel_on_violation` acts on during capture. The check reads the whitelist the daemon has loaded at each check: the `whitelist` input's, or a custom whitelist or the auto-whitelist loaded later. With edamame_posture 2.3.5 and later it needs no `whitelist` name (with none loaded there is nothing to check, and the setup warns when the call loads no whitelist at all: no `whitelist`, no `auto_whitelist`, no custom whitelist file loaded, which includes a create run, since it only writes its file); an older daemon does not start with `check_whitelist` and no `whitelist`. Setting `whitelist` turns the check on by itself; once a custom whitelist is loaded, the check reads the custom whitelist (see [Combining with Default Whitelists](#combining-with-default-whitelists)) (default: false)  
- `check_blacklist`: When `true`, fail if blacklisted sessions are observed during capture (default: true)  
- `check_anomalous`: Deprecated for live enforcement; live cancellation now uses vulnerability findings when `vulnerability_detection` and `exit_on_vulnerability_findings` are enabled (default: true)
- `cancel_on_violation`: When `true`, attempt to cancel the current CI pipeline if violations are detected during capture (default: false). With `packet_capture` and edamame_posture 2.3.5 and later, a stop of the capture the daemon was running cancels too: once the capture has been seen running, a check that finds it stopped and no longer wanted (an operator's `stop_capture`, agentic protection turned off, a managed policy) cancels at once, and so does a check that finds it not running but still wanted (a start or restart of it failed; the cancel line says the capture could not be restarted). A capture restart under way or one that worked (an interface change, a whitelist, blacklist or filter change), the action's own steps and teardown, and a capture that never started do not. A capture that dies under the daemon is seen when the daemon reconciles its capture: a failed start then cancels, one that works does not.  
- `cancel_pipeline_script`: Path to custom cancellation script (default: `$HOME/cancel_pipeline.sh`). Script receives violation reason as first argument. See Pipeline Cancellation section for details.
- `disconnected_mode`: Start EDAMAME Posture in disconnected mode without requiring domain authentication (default: false)
- `dump_sessions_log`: Dump sessions log (default: false)  
- `checkout`: Checkout the repo through the git CLI (default: false)  
- `checkout_submodules`: Checkout git submodules (default: false). Submodules of the repository's owner on this server (`https://github.com/<owner>/...`) are fetched with `token`, through the action's credential helper; the runner account's and the system's own helpers are neither asked nor told for them. Every other submodule (another owner's on this server, or one on another host) is fetched with the runner account's own git configuration, its rewrites and its credential helpers, as in v1.2.8: a private submodule of another owner needs credentials of the account's own (a helper, or a deploy key behind an ssh rewrite). GitHub-hosted runners have none: there, set `checkout_submodules: false` and check such a submodule out in a step of your own, with a token that can read it (a fine-grained PAT and a GitHub App installation token each read the repositories of one owner). One exception for the owner's submodules: when the account's configuration rewrites the owner's URL (`https://github.com/<owner>/`) to an http(s) URL with a user part, that rewrite is not applied to them; they are fetched with `token` instead. `github.token` cannot read another private repository: pass a `token` that can read the owner's private submodules (a fine-grained PAT or a GitHub App token of that owner, with contents read) and drop the rewrite. Rewrites to ssh (a deploy key) and to a URL without a user part apply as before. Still applied: a rewrite of the owner's URL itself or of one submodule's URL (git takes the account's at equal length), and one for a submodule of another owner or server; prefer a credential helper of the account's for those repositories. With a git before 2.27, which cannot scope a helper to a path, the action's helper answers for every repository on this server, of any owner, and the account's own helpers for this server are not asked: `token` must then read every private submodule on the server; where the submodules belong to several owners, update git or check them out in a step of your own. Nothing is kept in a submodule: a later git command of the job inside one (a push included, which follows the account's own `pushInsteadOf`) uses the account's own rewrites and helpers.  
- `persist_credentials`: With `checkout`, keep a credential helper in `.git/config` for later git commands of the job (`true`), or keep nothing (`false`) (default: true). The helper answers for the owner's repositories on this server (`credential.https://github.com/<owner>/.helper`; for the whole server with a git before 2.27), after an empty entry for the same key that keeps the account's own helpers out of them, with `credential.https://github.com/<owner>/.useHttpPath` true: git-lfs asks git for a credential with the repository's path only then (a `git lfs pull`, a pre-push upload, the smudge of the checkout and of the owner's submodules; the step's own git commands get the same entries). The helper reads the token from an owner-only file, `$RUNNER_TEMP/edamame-checkout-token`. A step that runs git in a Docker container of its own (`docker run -v "$GITHUB_WORKSPACE:/src" ...`, or a Docker container action) has the workspace's `.git/config` but not that file, so its git commands get no token from the helper: with `docker run`, mount the file at the same path too (`-v "$RUNNER_TEMP/edamame-checkout-token:$RUNNER_TEMP/edamame-checkout-token:ro"`; the container's user must be able to read it, as root can), or pass that step a token of its own, as a Docker container action needs. The repository's URL is rewritten to itself (`insteadOf` and `pushInsteadOf`) so that a rewrite of the server's URL in the runner account's own configuration is applied neither to its fetches nor to its pushes (an operator's own rewrite onto the repository's URL, in `.git/config`, is kept). Once the job is over the runner deletes the file and the kept helper answers nothing (the empty entry before it still keeps the account's own helpers out of the owner's repositories); on a runner that keeps its workspace, the next `checkout` of this action removes them. An operator's own helpers in `.git/config` are kept: for the owner's repositories they are inert while the action's entries follow them (the action's go in a section at the end of the file), and answer again once a run with `false` removed them; for other owners' repositories they answer as before. So are the operator's own empty entries and `useHttpPath`, but under the key that holds the action's helper, where git cannot tell the operator's from the action's. A comment the operator writes inside the action's section is removed with it (the section is written again at the end of the file). One exception: an operator's own entry under the action's very key (a `username`, say) keeps that section where it is, and the action's entries go at its end. Whenever git reads a credential helper entry after the action's in its configuration (a later section of the repository's file, a worktree's own file, or the job's `GIT_CONFIG_*` entries), it would ask that helper after the action's and hand it the token: nothing is kept then, as with `false`, and the step says so in a warning. An include there (`include.path`, or `includeIf` whatever its condition: a later branch switch can make it true) counts as a helper. Every worktree's own file is read: the main worktree's `.git/config.worktree` and each linked worktree's `.git/worktrees/<name>/config.worktree` (a linked worktree, `git worktree add`, reads the repository's `.git/config` and the action's entries with it), even while `extensions.worktreeConfig` is off, since a later `git sparse-checkout` turns it on. A helper for any URL counts too, another host's included, though git would not tell it this token; so does an earlier helper whose value holds the action's marker (`edamame-checkout-token`), or an account file that includes the workspace's own `.git/config`: refusals on the safe side. The check reads git's configuration as it stands when the step ends: a helper, an include, a `-c` or a `GIT_CONFIG_*` entry that a later step writes is not seen. A workflow that runs untrusted code after the checkout should use `persist_credentials: false`: that code can read the token file, or add a helper of its own.  
- `wait_for_https`: Wait until this runner can clone the repository: its address over https answers, then `git ls-remote` with `token` (default: false)  
- `wait`: Wait for a while (180 seconds) (default: false)  
- `wait_for_api`: Wait until the GitHub API answers this runner, through the GitHub CLI (default: false)  
- `wait_repository`: Repository (`owner/name`) that `wait_for_api` and `wait_for_https` probe (default: the workflow's own repository). Set it to a private or internal repository when the workflow's repository is public: see [Connected Mode and IP Allow Lists](#connected-mode-and-ip-allow-lists) (default: "")  
- `token`: GitHub token used to checkout the repo and by the `wait_for_api` / `wait_for_https` probes; it must be able to read `wait_repository` (default: ${{ github.token }}, which can read only the workflow's own repository)  
- `display_logs`: Dump the EDAMAME daemon's rolling log files (`/var/log/edamame/edamame_*_<pid>.YYYY-MM-DD` on Unix, beside the binary on Windows) to the job log AND keep a copy of them in `$RUNNER_TEMP/edamame-daemon-logs/`, both through the action's log sanitizer (Python 3.8 or later). The path is exported as `EDAMAME_DAEMON_LOGS_PATH` for downstream `actions/upload-artifact` steps. See [Daemon log collection](#daemon-log-collection) for an upload example. (default: false)  
- `debug`: Enable debug mode - downloads debug version of binary and sets log level to debug (default: false)  
- `edamame_posture_version`: The EDAMAME Posture release to install (`X.Y.Z`), by its tag, even one not published yet (a prerelease), with that release's own installer (`install.sh --version`, EDAMAME Posture 2.4.0 and later: an older release's installer is refused). Empty: the latest published release, as before (on Linux, the version the APT or APK repository holds: since EDAMAME Posture 2.4.0 a repository receives a version only once its release is published, so this is the latest published release, or the one before it while the repository catches up). When empty, the `EDAMAME_ACTION_POSTURE_VERSION` environment variable is read instead (a workflow can set it once for every call of the action); the step writes the version to it for the later steps of the job (default: "")  
- `get_device_info`: Display device info including eBPF support status. Linux only (default: false)
- `verify_ebpf`: Verify eBPF is properly embedded in the binary. Fails if eBPF was not compiled in (build failure). Runtime restrictions (kernel settings, containers) are acceptable and won't fail. Implies `get_device_info=true`. Linux only (default: false)
- `whitelist`: Named whitelist to enforce (default: ""): `github_ubuntu`, `github_macos`, `github_windows`, `github`, `builder` or `edamame`. The action applies it to the daemon explicitly (a daemon reused from an earlier job on a persistent runner keeps its own otherwise) and fails the setup on a name that does not exist. It also turns on the daemon's live whitelist check, as `check_whitelist` does. A custom whitelist (`auto_whitelist`, or `set_custom_whitelists` with `custom_whitelists_path`) applies in its place, and the setup warns: the two are not merged, and the live check then checks the custom whitelist (see [Combining with Default Whitelists](#combining-with-default-whitelists)).
- `exit_on_whitelist_exceptions`: Exit with error when whitelist exceptions are detected (default: true). It checks the whitelist this job set up; a job that set none has nothing to check (a whitelist an earlier job left on a persistent daemon is not used), and a whitelist that cannot be checked (capture not running) fails the job (exit 2)
- `exit_on_blacklisted_sessions`: Exit with error when blacklisted sessions are detected (default: false). A blacklisted session the daemon holds fails the job (exit 1), also one seen before the capture stopped; with none held, the gate exits 2 when the capture is not running or the daemon does not answer
- `exit_on_anomalous_sessions`: Exit with error when anomalous sessions are detected (default: false). Same rules as `exit_on_blacklisted_sessions`, for anomalous sessions. With edamame_posture 2.3.5 and later, the gate says in its output when the anomaly model had not judged any session yet

  The three session gates run with `dump_sessions_log: true` and need the packet capture (`packet_capture`, or `network_scan` with `packet_capture: auto`) started at setup. Exit 1 is a violation; exit 2 means a gate could not certify (the capture is not running, or the daemon did not answer) and no gate found a violation: it fails the job, but it is not a violation found. Only the sessions active since this job's setup count (see [Persistent self-hosted runners](#persistent-self-hosted-runners-only-this-jobs-findings-fail-the-gate)).
- `vulnerability_detection`: Start the runtime attack pattern detector during setup (default: false). When combined with `exit_on_vulnerability_findings: true`, the action fails fast unless `agentic_mode` is `analyze` or `auto`, `agentic_provider` is set, and the provider credential env var is present.
- `vulnerability_detection_interval`: Detector tick interval in seconds (default: 60)
- `dump_vulnerability_findings`: Print runtime attack pattern detector status/findings in a later action invocation (default: false)
- `exit_on_vulnerability_findings`: Exit with error when active HIGH/CRITICAL runtime attack pattern findings first seen after this job's setup are detected; findings an earlier job left active are printed as warnings (see [Persistent self-hosted runners](#persistent-self-hosted-runners-only-this-jobs-findings-fail-the-gate)) (default: true)
- `report_email`: Send a compliance report to this email address (default: "")
- `create_custom_whitelists`: Create custom whitelists from captured network sessions (default: false)
- `custom_whitelists_path`: Path to save or load custom whitelists JSON (default: "")
- `set_custom_whitelists`: Apply custom whitelists from a file specified in custom_whitelists_path (default: false)
- `augment_custom_whitelists`: When `true`, runs `augment-custom-whitelists` and writes the result to the file specified by `custom_whitelists_path` (overwriting it). Requires `network_scan: true` with packet capture enabled.
- `auto_whitelist`: Learn the runner pool's egress whitelist across workflow runs, then enforce it. Requires packet capture (`network_scan: true`). See **Automated Whitelist Lifecycle** below (default: false)
- `auto_whitelist_artifact_name`: Name of the runner pool's whitelist artifact (default: `edamame-auto-whitelist`); the action appends the runner OS and architecture. Make it unique per matrix job, with every matrix value the jobs differ by: `edamame-auto-whitelist-${{ matrix.runs-on }}-${{ matrix.target }}`, or a literal runs-on suffix for a fixed `runs-on`. Jobs that share a name share one artifact, and the last to finish replaces what the others learned — see **Artifact naming (runner pools)** under Automated Whitelist Lifecycle.
- `auto_whitelist_stability_threshold`: A learning run counts as stable when it saw no endpoint outside the whitelist and removed none (default: "0"); above 0, also when what it added stays at or under that percentage of the entries (a run that removed an endpoint is never stable)
- `auto_whitelist_stability_consecutive_runs`: Number of consecutive stable runs required (default: "3")
- `auto_whitelist_max_iterations`: Runs after which a whitelist that has not settled is reported as not settled (default: "25"); what it then does is `auto_whitelist_unsettled`
- `auto_whitelist_unsettled`: What a whitelist that has not settled after `auto_whitelist_max_iterations` runs does: `learn` keeps learning, and each run warns with what the last runs added; `enforce` enforces it as it stands (the behaviour before this input). See **A whitelist that does not settle** under Automated Whitelist Lifecycle (default: "learn")
- `promote_exceptions`: At the teardown of an enforcing auto-whitelist run, add the endpoints outside the whitelist instead of failing the job. They are added without review: the job warns, lists them, and keeps them in `auto_whitelist_added.json` in the artifact. It acts on enforcing runs only; a learning run learns whatever it says. A deliberate one-off; left on, it turns enforcement off (default: false)
- `include_local_traffic`: Include local traffic in network capture and session logs (default: false)
- `agentic_mode`: AI assistant mode for automated security todo processing: `auto` (execute actions), `analyze` (recommendations only), `disabled` (leave the daemon's persisted agentic state as it is; default), or `off` (turn agentic protection off: the Assistant, attack pattern detection and divergence detection; requires edamame_posture >= 2.0.2). Strict vulnerability gating needs `analyze` or `auto` unless `adjudication_mode` is `advisory` or `deterministic`
- `agentic_provider`: LLM provider for AI assistant: `edamame` (recommended), `claude`, `openai` (all use `EDAMAME_LLM_API_KEY` env), `ollama` (uses `EDAMAME_LLM_BASE_URL` env), or `none` (default: "none")
- `agentic_interval`: Interval in seconds for automated AI assistant todo processing (default: 3600)
- `agent_kill_switch_policy`: Agent kill switch, policy trigger: `off`, `warn` or `enforce`, in lower case. With `enforce`, the daemon stops an AI agent's own processes when the organization's AI policy fails on the device and a cause names that agent; with `warn` it only reports what it would stop. Empty (default): the option is not passed and the daemon keeps the setting it has stored, which is off unless it was set before. Any other value fails the action's first step. Applied when the action installs and starts the daemon. Requires edamame_posture 2.4.1 or later: with an older one the setup fails and says so. See [Agent Kill Switch](#5-agent-kill-switch) (default: "")
- `agent_kill_switch_attacks`: Agent kill switch, attacks trigger: `off`, `warn` or `enforce`, in lower case. With `enforce`, the daemon stops an AI agent's own processes when a confirmed Critical attack pattern finding is attributed to that agent; with `warn` it only reports what it would stop. Empty (default), other values and the required edamame_posture version: as for `agent_kill_switch_policy` (default: "")
- `stop`: Stop the background process  (default: false)

### Connected Mode and IP Allow Lists

Some GitHub organizations enforce IP allow lists that block unauthenticated artifact and API access. In those environments, provide connected-mode credentials (`edamame_user`, `edamame_domain`, `edamame_pin`, `edamame_id`) so EDAMAME can authenticate the runner before it downloads or uploads artifacts (for example, while using auto-whitelist or other artifact-dependent features). Disconnected runners without IP restrictions can continue using the action—including auto-whitelist—without those credentials.

A GitHub-hosted runner starts outside the allow list. Once the daemon connects, EDAMAME Hub adds the runner's IP, which can take more than ten minutes. `wait_for_api` (or `wait_for_https`) holds the job until access is granted: 20 attempts, one minute apart (about 19 minutes).

In the first minutes the runner's entry can leave the allow list and come back a few seconds later, and a clone in between is refused. So the wait does not end at the first answer: the access must hold for 30 seconds without a refusal, within the same 19 minutes (a repository anyone can read ends the wait at once). Use `wait_for_https` when a later step clones a private repository: it reads that repository with `git ls-remote`, as the clone will. A wait that fails names the repository and says whether the allow list or the token refused it.

**Which repository the wait probes matters.** By default it probes the workflow's own repository. In a **public** repository that probe succeeds immediately, because public reads are not restricted, while everything the allow list guards is still refused: `git push`, pull requests and releases created with a token, and any private or internal repository. A job in a public repository that does any of those after the action must set `wait_repository` to a private or internal repository and pass a `token` that can read it:

```yaml
      - uses: edamametechnologies/edamame_posture_action@v1
        with:
          edamame_user: ${{ vars.EDAMAME_POSTURE_USER }}
          edamame_domain: ${{ vars.EDAMAME_POSTURE_DOMAIN }}
          edamame_pin: ${{ secrets.EDAMAME_POSTURE_PIN }}
          edamame_id: ${{ github.run_id }}
          wait_for_api: true
          wait_repository: your-org/a-private-repo      # a repository the token can read
          token: ${{ secrets.YOUR_ORG_TOKEN }}           # the token the job uses later
```

A job that only reads public repositories needs neither. In a private repository the default probe already proves access.

## Steps

1. **Check the agent kill switch inputs** (when `agent_kill_switch_policy` or `agent_kill_switch_attacks` is set)  
   - A value other than `off`, `warn` or `enforce` fails the action here, before anything is installed or started

1. **Kill processes left by earlier jobs** (Windows self-hosted runners, first setup of the job)  
   - A cancelled job whose cleanup never ran can leave its posture daemon and its build or test processes running into later jobs
   - Kills an `edamame_posture`, or a process whose image or command line is under the runner's directory or work directory, only when it was created before this job's `Runner.Worker` and it is an orphan of an earlier job: none of its live parents is a runner process, a service, a scheduled task, WMI or a logon or SSH session
   - Never touches this job's processes or the runner's own chain; logs every process it kills or leaves alone; touches no file and no service

1. **Record this job's setup time** (first setup of the job)  
   - Exports `EDAMAME_POSTURE_SETUP_TIME`, the start of the job's setup; the attack pattern gate fails only on findings first seen after it (see [Persistent self-hosted runners](#persistent-self-hosted-runners-only-this-jobs-findings-fail-the-gate))
   - Exports the same moment in seconds since the epoch as `EDAMAME_POSTURE_SETUP_EPOCH`

1. **Dependencies**  
   Checks for and installs required dependencies for your runner's OS—wget, curl, jq, Node.js, GitHub CLI (gh), etc.—using the appropriate package manager:
   - **Windows**: Chocolatey (`choco install`)
   - **Linux (Alpine)**: APK (`apk add`)
   - **Linux (Debian/Ubuntu)**: APT (`apt-get install`)
   - **macOS**: Homebrew (`brew install`)
   
   Optimized to skip `apt-get update` / `apk update` when all tools are already present (faster subsequent action calls).

1. **Install or Update EDAMAME Posture**  
   - **Detection**: Checks if EDAMAME Posture is already installed
   - **Package Manager Priority**: 
     - macOS: Attempts `brew install --cask edamametechnologies/tap/edamame-posture` (or `brew upgrade` if installed)
     - Windows: Attempts `choco install edamame-posture` (or `choco upgrade` if installed)
     - Alpine Linux: Attempts `apk add edamame-posture` (or `apk upgrade` if installed)
     - Debian/Ubuntu: Attempts `apt install edamame-posture` (or `apt upgrade` if installed)
   - **Fallback**: Downloads appropriate binary from GitHub releases if package manager fails
   - **Repository Setup**: Automatically adds package repositories and signing keys if needed
   - **Debug Mode**: Bypasses package managers and downloads debug binaries directly
   - **Installer source**: the `install.sh` asset of the latest [edamame_posture release](https://github.com/edamametechnologies/edamame_posture_cli/releases/latest), the installer published with the binaries it installs; `install.sh` from `main` only when that release has no such asset (HTTP 404); the same asset by the latest release's tag as a retry. No older release's installer is used: when none of these downloads, the setup fails. An installer that predates `EDAMAME_PIN` gets the PIN with `--pin`
   - **Outputs**: Sets `install_method`, `binary_already_present`, and `installed_via_package_manager` for use in subsequent steps

1. **Show initial posture**  
   - Calls `score` to display the current posture prior to any remediation.

1. **Get device info and verify eBPF** (optional)  
   - If `get_device_info` or `verify_ebpf` is true, displays device info including eBPF support status
   - With `verify_ebpf: true`, fails if eBPF was not embedded at build time (build failure)
   - Runtime restrictions (kernel settings, containers) are acceptable and won't cause failure
   - Sets `ebpf_status` output: `enabled`, `disabled_build`, `disabled_runtime`, `not_supported`, or `unknown`
   - Sets `ebpf_message` output with human-readable status

1. **Auto remediate posture issues**  
   - If `auto_remediate` is true, invokes `remediate`.  
   - Respects `skip_remediations` if specified.

1. **Report email**  
   - If `report_email` is set, requests a compliance report for that email address by fetching a signature and using `request-report`.

1. **Check local policy compliance**  
   - If `edamame_minimum_score` and optionally `edamame_mandatory_threats` are set, verifies device compliance.
   - Uses `check-policy` to check against the specified minimum score and mandatory threats.
   - Validates mandatory prefixes if provided.
   - Exits with an error if the device fails to comply.

1. **Check domain policy compliance**  
   - If both `edamame_domain` and `edamame_policy` are set, verifies device compliance.
   - Uses `check-policy-for-domain` to evaluate compliance with the specified domain policy.
   - Exits with an error if the device fails to comply.

1. **Wait for a while**  
   - If `wait` is true, sleeps for 180 seconds. Useful if you need more lead time for certain environments.

1. **Start EDAMAME Posture daemon**  
   The daemon starts automatically based on the provided configuration:
   
   **Connected Mode** (credentials provided):
   - Requires: `edamame_user`, `edamame_domain`, `edamame_pin`, and `edamame_id`
   - Starts with `start --user X --domain Y --pin Z` command
   - Connects to EDAMAME backend for centralized management
   - Adds a unique timestamp suffix to `edamame_id` for ephemeral runners
   
   **Disconnected Mode** (no credentials, but network monitoring enabled):
   - Triggered when any of: `network_scan`, `packet_capture`, `whitelist`, or `cancel_on_violation` is set
   - Starts with `background-start-disconnected` command
   - Runs locally without backend connection
   - Full network monitoring capabilities available
   
   **Skipped when**:
   - `dump_sessions_log: true` (teardown operation)
   - `stop: true` (stopping the daemon)
   - No credentials AND no network monitoring flags set
   
   **Additional behavior**:
   - Creates cancellation script at `$HOME/cancel_pipeline.sh` if `cancel_on_violation` is enabled
   - Passes `--agent-kill-switch-policy` and `--agent-kill-switch-attacks` for the agent kill switch inputs that are set, in both modes (see [Agent Kill Switch](#5-agent-kill-switch))
   - Uses `sudo -E` (or `doas` on Alpine) to preserve CI environment variables for proper CI/CD detection
   - Waits for connection to EDAMAME backend (connected mode only)
   - Records the attack pattern findings the daemon already reports (first setup of the job, `EDAMAME_POSTURE_GATE_BASELINE`), so the gate can tell them from this job's

1. **Apply this job's whitelist**  
   - Applies the `whitelist` input to the daemon explicitly (a daemon an earlier job started on a persistent runner is reused as it is); an unknown name fails the setup
   - Records which whitelist this job asked for, so the teardown checks that one and never a whitelist an earlier job left behind
   - Warns when `whitelist` is set together with a custom whitelist (`auto_whitelist`, or `set_custom_whitelists` with `custom_whitelists_path`): the custom whitelist applies in place of the named one, and the live whitelist check that `whitelist` turns on then checks the custom whitelist

1. **Set up the auto-whitelist** (if `auto_whitelist` is true)  
   - Takes the runner pool's whitelist from the newest artifact of an earlier run of the same workflow on the same branch (never a fork or an untrusted trigger); any listing or download failure fails the job
   - Decides this run's mode from the state saved with it: learning, or enforcing
   - Keeps the files in `$RUNNER_TEMP/edamame-auto-whitelist` (exported as `EDAMAME_AUTO_WHITELIST_DIR`) and loads the whitelist into the daemon

1. **Apply custom whitelists** (if `set_custom_whitelists` is true)  
   - Loads the whitelist from `custom_whitelists_path`; a file the daemon refuses (malformed JSON, an unknown field, no `custom_whitelist`) fails the step
   - An empty whitelist is loaded as it is: it allows nothing

1. **Wait for API access**  
   - If `wait_for_api` is true, periodically tests API access using `gh api` until granted or timeout (20 attempts, one minute apart), then until the access has held for 30 seconds (checked by the https wait instead when `wait_for_https` is also set)
   - Probes `wait_repository` when set, else the workflow's own repository (in a public repository, set `wait_repository`: see [Connected Mode and IP Allow Lists](#connected-mode-and-ip-allow-lists))
   - Runs AFTER daemon has started and connected (daemon can whitelist runner IP via EDAMAME backend)
   - Required for organizations with IP allow lists enabled

1. **Wait for https access**  
   - If `wait_for_https` is true, reads the repository as a clone does (its address over https, then `git ls-remote` with `token`) until granted or timeout, then until the access has held for 30 seconds
   - Probes `wait_repository` when set, else the workflow's own repository
   - Runs AFTER daemon has started and connected

1. **Checkout the repo through the git CLI**  
   - If `checkout` is true, tries up to 10 times to fetch and check out the specified branch

1. **Check and learn the auto-whitelist** (teardown, if the auto-whitelist was set up in this job)  
   - Checks this job's egress sessions, from its setup to the check, against the whitelist file it downloaded, not against whatever the daemon holds
   - With edamame_posture 2.3.5 and later the daemon refreshes its session list for the check: one call, which normally takes one capture pass and about 2 seconds and can take up to about three minutes when a pass is slow. An older daemon refreshes its list about once a minute: the check is repeated until that list has changed, for about 70 seconds
   - The daemon's session list keeps a session for about 2 hours after its last packet, whether or not it is in the whitelist, and a busy host can drop sessions earlier: when the job's setup is 2 hours or more before the check, the sessions that ended more than 2 hours before the check may not be checked, and the step warns
   - Enforcing run: anything outside the whitelist is a violation and is not learned (unless `promote_exceptions` is true); learning run: the traffic is added and a run that saw nothing new counts toward stability. A learning run past `auto_whitelist_max_iterations` runs (with `auto_whitelist_unsettled: learn`) warns that the whitelist has not settled, with what the last runs added
   - Records the verdict in `auto_whitelist_verdict.json`. A check the daemon refuses certifies nothing: it is not repeated, and the job fails
   - When the job uploads, warns if this workflow run already holds the pool's artifact, uploaded by another job (see [Artifact naming (runner pools)](#artifact-naming-runner-pools)). It reads the run's artifacts with the `token` input, which needs `actions: read`, as the setup's download does. The warning changes no result, and an error while checking is a warning about the check

1. **Dump sessions log**  
   - If `dump_sessions_log` is true, retrieves network sessions from daemon
   - Sessions include L7 process attribution (process name, path, parent chain, open files, temp-origin detection)
   - Outside auto-whitelist mode, `exit_on_whitelist_exceptions` checks the whitelist this job set up
   - See [EDAMAME Core API MCP Reference](https://github.com/edamametechnologies/edamame_core_api/blob/main/MCP.md#l7-session-enrichment-fields) for complete session field documentation

1. **Upload the auto-whitelist artifact**  
   - Saves the whitelist, its state, the verdict and the endpoints added this run for the next run, including after a violation (the whitelist is then unchanged)

1. **Fail on an auto-whitelist violation**  
   - Fails the job, after the artifact is saved, when an enforcing run saw an endpoint outside the whitelist or when the traffic could not be checked

1. **Collect EDAMAME daemon logs**  
   - If `display_logs` is true, dumps the daemon's rolling logs (`/var/log/edamame/edamame_*_<pid>.YYYY-MM-DD` on Unix, beside the binary on Windows) to the job log
   - Keeps a sanitized copy of each in `$RUNNER_TEMP/edamame-daemon-logs/` and exports the path as `EDAMAME_DAEMON_LOGS_PATH`
   - Suitable for downstream `actions/upload-artifact` consumption (see [Daemon log collection](#daemon-log-collection))

1. **Create custom whitelist**  
   - If `create_custom_whitelists` is true, generates a whitelist from the current network sessions.
   - If `custom_whitelists_path` is provided, saves the whitelist to this file.
   - Otherwise, outputs the whitelist JSON to the action log.
   - Process and username metadata observed in sessions are intentionally omitted so that generated entries stay stable across runs.
   - Limited functionality on Windows due to licensing constraints.

1. **Apply custom whitelist**  
   - If `custom_whitelists_path` is provided and `create_custom_whitelists` is not true, loads and applies the whitelist.
   - Reads the whitelist JSON from the specified file and applies it using `set-custom-whitelists`.
   - Exits with an error if the specified file is not found.

1. **Stop EDAMAME Posture**  
   - If `stop` is true, stops the background daemon process
   - Verifies daemon has stopped with retry loop (up to 10 seconds)
   - Force-kills process if graceful stop fails
   - Ensures clean shutdown before workflow completion or before starting disconnected mode

## Automation Options

This GitHub Action provides multiple automation capabilities that can be combined to create comprehensive, hands-off security workflows. These options work together to provide defense-in-depth for your CI/CD pipelines.

### Overview of Automation Capabilities

| Capability | Input | Type | Scope | Use Case |
|-----------|-------|------|-------|----------|
| **Auto-Remediation** | `auto_remediate` | One-shot | Security posture | Fix security issues before build |
| **AI Assistant (Agentic)** | `agentic_mode` | Continuous | Security todos | Automated "Do It For Me" security management |
| **Network Violation Detection** | `exit_on_*` | One-shot | Network traffic | Detect supply chain attacks, unauthorized connections |
| **Pipeline Cancellation** | `cancel_on_violation` | Real-time | CI/CD pipeline | Stop builds immediately on security violations |
| **Agent Kill Switch** | `agent_kill_switch_policy`, `agent_kill_switch_attacks` | Real-time | An AI agent's own processes | Stop an AI agent that breaks the AI policy or that a confirmed attack is attributed to; the job continues |

### 1. Auto-Remediation (One-Shot)

**Purpose**: Automatically fix common security issues before your build starts.

> ⚠️ **Extreme caution**: Auto-remediation can change authentication, firewall, or remote access settings on the runner. Misconfiguration may lock you out of self-hosted machines or kill long-lived sessions. Use it only when you fully understand every fix that may be applied, and avoid enabling it on shared or critical infrastructure without staged testing.

**How to enable**:
```yaml
- uses: edamametechnologies/edamame_posture_action@v1
  with:
    auto_remediate: true
    # Optional: replaces the default list, so keep its entries
    skip_remediations: "remote login enabled,remote desktop enabled,local firewall disabled,automatic login enabled,Windows Script Host enabled"
```

**Best for**:
- Hardening CI runners before build
- Quick security posture improvement
- Automated compliance enforcement

**Limitations**:
- One-time action only (doesn't monitor for new issues during build)
- Some fixes skipped by default to avoid disrupting CI environment
- By default, the action skips remediation of `remote login enabled`, `remote desktop enabled`, `local firewall disabled`, and `automatic login enabled` (see `skip_remediations` input). If you override `skip_remediations`, make sure to preserve those entries unless you explicitly want the action to change those services—removing them can cut off RDP/SSH access, switch firewall states in the middle of a job, or turn off the automatic logon a self-hosted Windows runner starts from (the runner then does not come back after its next reboot).

### 2. AI Assistant (Continuous Remediation)

**Purpose**: Continuous "Do It For Me" security management using LLM intelligence throughout workflow execution.

**How to enable**:
```yaml
- uses: edamametechnologies/edamame_posture_action@v1
  with:
    edamame_user: ${{ vars.EDAMAME_POSTURE_USER }}
    edamame_domain: ${{ vars.EDAMAME_POSTURE_DOMAIN }}
    edamame_pin: ${{ secrets.EDAMAME_POSTURE_PIN }}
    edamame_id: ${{ github.run_id }}
    agentic_mode: auto              # or 'analyze' for recommendations only
    agentic_provider: claude        # or 'openai', 'ollama'
    agentic_interval: 600           # Check every 10 minutes
  env:
    EDAMAME_LLM_API_KEY: ${{ secrets.ANTHROPIC_API_KEY }}
    EDAMAME_AGENTIC_SLACK_BOT_TOKEN: ${{ secrets.SLACK_BOT_TOKEN }}  # Optional
    EDAMAME_AGENTIC_SLACK_ACTIONS_CHANNEL: "C01234567"  # Optional
```

**Modes**:
- **`auto`**: Automatically resolves safe/low-risk items; escalates high-risk items
- **`analyze`**: Provides recommendations without executing actions
- **`disabled`**: No AI processing requested; the daemon's persisted agentic state is left as it is (default)
- **`off`**: Turn agentic protection off (the Assistant and both detection engines); requires edamame_posture >= 2.0.2

**Best for**:
- Long-running workflows that need adaptive security
- Reducing manual security work
- Teams wanting AI-powered security automation

**Cost**: ~$1-3/day for 24/7 operation with cloud LLMs; $0 with Ollama (local)

### 3. Network Violation Detection & Exit Codes

**Purpose**: Detect unauthorized network connections and fail workflows when violations occur.

**How to enable**:
```yaml
# At workflow start
- name: Setup EDAMAME Posture
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    network_scan: true
    packet_capture: true
    whitelist: github_ubuntu

# At workflow end
- name: Verify Network Activity
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    dump_sessions_log: true
    exit_on_whitelist_exceptions: true   # Fail if traffic violates whitelist
    exit_on_blacklisted_sessions: true   # Fail if blacklisted IPs contacted
    exit_on_anomalous_sessions: true     # Fail if ML detects anomalies
```

**Exit Behavior**:
- Workflow succeeds (exit 0) if no violations detected
- Workflow fails (exit 1) if any enabled check detects violations
- Workflow fails (exit 2) if an enabled check could not certify and none detected a violation: the packet capture is not running (start it at setup with `packet_capture`), or the daemon did not answer. A blacklisted or anomalous session the daemon holds is still a violation (exit 1) with the capture off.
- With edamame_posture 2.3.5 and later, only the sessions active since this job's setup fail a check (`--since`); older sessions the daemon still holds are printed as warnings
- Detailed session logs show exactly what was detected

**Best for**:
- Supply chain attack prevention (like CVE-2025-30066)
- Zero-trust CI/CD networking
- Detecting malicious dependencies or compromised build steps

### 4. Pipeline Cancellation (Real-Time)

**Purpose**: Immediately stop workflows when security violations are detected during execution (not just at end).

**How to enable**:
```yaml
- uses: edamametechnologies/edamame_posture_action@v1
  with:
    edamame_user: ${{ vars.EDAMAME_POSTURE_USER }}
    edamame_domain: ${{ vars.EDAMAME_POSTURE_DOMAIN }}
    edamame_pin: ${{ secrets.EDAMAME_POSTURE_PIN }}
    edamame_id: ${{ github.run_id }}
    network_scan: true
    packet_capture: true
    whitelist: github_ubuntu
    check_whitelist: true           # Enable real-time whitelist checking
    check_blacklist: true           # Enable real-time blacklist checking
    vulnerability_detection: true   # Enable live attack pattern detection
    exit_on_vulnerability_findings: true # Enable live vulnerability gate
    cancel_on_violation: true       # Cancel pipeline on violation
    # cancel_pipeline_script: custom_path.sh  # Optional: custom cancellation script
```

**How it works**:
- EDAMAME monitors network traffic in real-time during workflow execution
- Daemon checks for violations every 10 seconds
- When a violation is detected, executes cancellation script to stop the workflow
- Cancellation typically occurs within 10-15 seconds of violation

**Security Model**:
- Action creates `$HOME/cancel_pipeline.sh` (when no custom path is provided) with captured CI environment variables
- Uses `sudo -E` to preserve `$HOME` so daemon and action share the same path (e.g., `/home/runner` on GitHub Actions, `/Users/runner` on macOS, `C:\Users\runneradmin` on Windows)
- Script contains embedded `GITHUB_TOKEN` value (not environment reference) so the daemon doesn't need token access
- On GitLab CI the script cancels through the GitLab API with `GITLAB_TOKEN`, a token with API access, and needs curl 7.55 or later; an HTTP error is logged as a failure. GitLab takes no CI job token for a pipeline cancel, so the job's `CI_JOB_TOKEN` is not used: without `GITLAB_TOKEN` the script sends nothing and logs an error
- Daemon executes script when violations detected using `bash $HOME/cancel_pipeline.sh`
- Daemon never has direct access to authentication tokens
- Works securely even when daemon runs with sudo/elevated privileges

**CI/CD Environment Detection**:
- The daemon must detect it's running in a CI/CD environment for `cancel_on_violation` to work
- Uses `sudo -E` (Linux/macOS) or `doas` (Alpine) to preserve environment variables like `GITHUB_ACTIONS`, `CI`, etc.
- If running as root (e.g., in containers), no privilege escalation is needed

**Inputs**:
- `cancel_on_violation`: Enable automatic cancellation (default: false)
- `cancel_pipeline_script`: Custom script path (default: $HOME/cancel_pipeline.sh)

**Best for**:
- High-security environments where violations must stop immediately
- Preventing data exfiltration in progress
- Reducing wasted compute time on compromised builds

**Note**: Provides defense-in-depth beyond just exit code checking at workflow end.

### 5. Agent Kill Switch

**Purpose**: Stop an AI agent that runs on the runner when it breaks your organization's AI policy, or when a confirmed attack is attributed to it. The daemon stops the agent's own processes; the job goes on.

**Requires** edamame_posture 2.4.1 or later.

**How to enable**:
```yaml
- uses: edamametechnologies/edamame_posture_action@v1
  with:
    edamame_user: ${{ vars.EDAMAME_POSTURE_USER }}
    edamame_domain: ${{ vars.EDAMAME_POSTURE_DOMAIN }}
    edamame_pin: ${{ secrets.EDAMAME_POSTURE_PIN }}
    edamame_id: ${{ github.run_id }}
    attack_pattern_detection: true      # The kill switch is in force while the detector (or the AI Assistant) runs
    agent_kill_switch_policy: enforce   # Stop an agent the AI policy failure names
    agent_kill_switch_attacks: warn     # Only report an agent a confirmed attack is attributed to
```

**The two triggers**:
- `agent_kill_switch_policy` (policy trigger): the organization's AI policy fails on the device, and a cause of the failure names the agent.
- `agent_kill_switch_attacks` (attacks trigger): a confirmed Critical attack pattern finding is attributed to the agent. The findings are the attack pattern detector's: this trigger has nothing to act on unless the detector runs (for instance with `vulnerability_detection: true`, see [Runtime Vulnerability Gate](#runtime-vulnerability-gate)).

**The three modes**, for each trigger, in lower case:

| Mode | What the daemon does |
|------|----------------------|
| `off` | Nothing: the trigger is off |
| `warn` | Reports the agent and what it would stop; stops nothing |
| `enforce` | Stops the agent's own processes |

**Off by default**: both triggers are off until you set them. An input left empty passes no option to the daemon, which keeps the setting it has stored: off on a fresh install (a GitHub-hosted runner), and whatever was set last on a runner that keeps its daemon between jobs. On such a runner, set `off` to turn a trigger off. Start with `warn` to see what `enforce` would stop.

**In force only while agentic protection is on**: the kill switch acts while the attack pattern detector runs (`attack_pattern_detection: true`) or the AI Assistant does (`agentic_mode: auto` or `analyze`). With neither, the modes are stored and nothing is stopped: the status then reads `inactive`, `protection is off`. The policy trigger also needs the connected mode, because the AI policy verdict comes from EDAMAME Hub: with `disconnected_mode: true` its status reads `cannot_tell` and no agent is blocked.

Set the inputs on the call that installs and starts EDAMAME Posture (the setup call of the job); the later calls of the job (policy checks, dumps, stop) do not change the setting. A value other than `off`, `warn` or `enforce` fails the action's first step, before anything is installed or started. That includes `quarantine`, which the command line of edamame_posture 2.4.2 and later takes for the policy trigger: it locks the agent's programs on the machine, and the lock would stay on the runner after the job. With an edamame_posture older than 2.4.1 the setup fails with an error that says so, rather than start without the kill switch you asked for.

**How it differs from `cancel_on_violation`**:

| | `cancel_on_violation` | Agent kill switch |
|---|---|---|
| Acts on | The pipeline: the workflow run is cancelled | The agent: its own processes are stopped |
| The job | Stops | Continues |
| Triggered by | The daemon's live checks (whitelist, blacklist, attack pattern findings, a capture that stopped) | An AI policy failure that names the agent; a confirmed Critical attack pattern finding attributed to the agent |

The two can be combined: the kill switch stops the agent, and the live checks cancel the run on a violation.

**Limits**:
- The kill switch stops an agent a few seconds after it starts. It does not prevent the start: what the agent did in those seconds is done.
- On Linux and Windows an agent is identified by its name.
- On macOS and Linux the agent's processes are asked to end, and those that still run 5 seconds later are killed. On Windows they are terminated at once, without a request to quit. Either way, what the agent had not saved is lost.
- A daemon that does not run as root cannot stop an agent that runs under another account. That agent is then reported as not stopped; it is not hidden.
- The attacks trigger acts on findings that a model confirmed: with `adjudication_mode: deterministic`, or with no LLM configured, it cannot fire and the status reads `cannot_tell`.
- `warn` stops nothing: it reports.

**Reading the status**: in a later step of the job,
```yaml
- name: Agent kill switch status
  shell: bash
  run: $EDAMAME_POSTURE_CMD agent-kill-switch-status
```
prints the kill switch's status as JSON and exits 0 (`edamame_posture agent-kill-switch-status` on a machine of your own). The action exports `EDAMAME_POSTURE_CMD`, see [Command Path Resolution](#command-path-resolution).

**Inputs**:
- `agent_kill_switch_policy`: `off`, `warn` or `enforce` (default: empty, the stored setting is kept)
- `agent_kill_switch_attacks`: `off`, `warn` or `enforce` (default: empty, the stored setting is kept)

### Combining Automation Options

You can combine all these capabilities for comprehensive automation:

```yaml
name: Comprehensive Security Automation

jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      # 1. Setup with all automation enabled
      - name: Setup EDAMAME Posture with Full Automation
        uses: edamametechnologies/edamame_posture_action@v1
        with:
          # Authentication
          edamame_user: ${{ vars.EDAMAME_POSTURE_USER }}
          edamame_domain: ${{ vars.EDAMAME_POSTURE_DOMAIN }}
          edamame_pin: ${{ secrets.EDAMAME_POSTURE_PIN }}
          edamame_id: ${{ github.run_id }}
          
          # One-shot remediation
          auto_remediate: true
          
          # Network monitoring with real-time cancellation
          network_scan: true
          packet_capture: true
          whitelist: github_ubuntu
          check_whitelist: true
          check_blacklist: true
          vulnerability_detection: true
          exit_on_vulnerability_findings: true
          cancel_on_violation: true
          
          # AI Assistant for continuous remediation
          agentic_mode: auto
          agentic_provider: claude
          agentic_interval: 600
        env:
          EDAMAME_LLM_API_KEY: ${{ secrets.ANTHROPIC_API_KEY }}
          EDAMAME_AGENTIC_SLACK_BOT_TOKEN: ${{ secrets.SLACK_BOT_TOKEN }}
          EDAMAME_AGENTIC_SLACK_ACTIONS_CHANNEL: "C01234567"
      
      # 2. Your build/test steps
      - name: Build
        run: |
          npm install
          npm run build
          npm test
      
      # 3. Final verification with exit on violations
      - name: Verify Network Activity
        uses: edamametechnologies/edamame_posture_action@v1
        with:
          dump_sessions_log: true
          exit_on_whitelist_exceptions: true
          exit_on_blacklisted_sessions: true
          exit_on_anomalous_sessions: true
```

### Recommended Patterns by Environment

| Environment | Auto-Remediate | AI Assistant | Network Detection | Cancellation |
|------------|----------------|--------------|-------------------|--------------|
| **Public Repos** | ✅ Yes | ❌ No | `exit_on_whitelist_exceptions: true` | ❌ No |
| **Private Repos (Dev)** | ✅ Yes | `analyze` mode | `exit_on_whitelist_exceptions: true` | ❌ No |
| **Private Repos (Prod)** | ✅ Yes | `disabled` | All exit flags | ✅ Yes |
| **Air-Gapped CI** | ✅ Yes | `auto` (Ollama) | `exit_on_whitelist_exceptions: true` | ✅ Yes |

### Disconnected Mode (No Hub Required)

All automation features work in disconnected mode without requiring EDAMAME Hub authentication:

```yaml
- uses: edamametechnologies/edamame_posture_action@v1
  with:
    disconnected_mode: true        # No Hub authentication needed
    auto_remediate: true           # Still works
    network_scan: true
    packet_capture: true
    whitelist: github_ubuntu
    check_whitelist: true          # Still works
    cancel_on_violation: true      # Still works
    # Note: AI Assistant requires Hub connection or local Ollama
```

## Usage Pattern

For optimal security monitoring in your CI/CD workflows, follow this recommended pattern:

1. **Setup at Workflow Beginning**  
   Place the main EDAMAME Posture setup step at the very beginning of your workflow, before any build, test, or deployment steps. This ensures complete capture of all network activity and security posture evaluation throughout the entire workflow execution.

   ```yaml
   - name: Setup EDAMAME Posture
     uses: edamametechnologies/edamame_posture_action@v1
     with:
       edamame_user: ${{ vars.EDAMAME_POSTURE_USER }}
       edamame_domain: ${{ vars.EDAMAME_POSTURE_DOMAIN }}
       edamame_pin: ${{ secrets.EDAMAME_POSTURE_PIN }}
       edamame_id: ${{ github.run_id }}
       network_scan: true   # Discover LAN-connected peers
       packet_capture: true # Capture network traffic (optional: defaults to auto)
       # Other configuration parameters
   ```

> **Important:** Network traffic capture requires `packet_capture` to be enabled. With the default `auto` value, capture automatically turns on whenever `network_scan` is `true`.

2. **Dump Sessions at Workflow End**  
   Add a second EDAMAME Posture action step at the very end of your workflow to dump and analyze the captured session logs. This provides a comprehensive view of all network activity that occurred during workflow execution and a detection of communications outside of the default or custom whitelist.

   ```yaml
   - name: Dump EDAMAME Posture sessions
     uses: edamametechnologies/edamame_posture_action@v1
     with:
       dump_sessions_log: true
   ```

3. **Using Custom Whitelists with Conformance Checking**  
   For stricter security controls, you can use custom whitelists and enforce conformance. This pattern will cause the workflow to exit with a non-zero exit code if any non-conforming communications are detected during the session dump.

   ```yaml
   # At the beginning of the workflow
   - name: Setup EDAMAME Posture with Custom Whitelist
     uses: edamametechnologies/edamame_posture_action@v1
     with:
       edamame_user: ${{ vars.EDAMAME_POSTURE_USER }}
       edamame_domain: ${{ vars.EDAMAME_POSTURE_DOMAIN }}
       edamame_pin: ${{ secrets.EDAMAME_POSTURE_PIN }}
       edamame_id: ${{ github.run_id }}
       network_scan: true
       packet_capture: true
       custom_whitelists_path: ./whitelists.json  # Path to your predefined whitelist
       set_custom_whitelists: true  # Required to apply the custom whitelist
       
   # ... your workflow steps ...
   
   # At the end of the workflow
   - name: Dump EDAMAME Posture sessions with conformance check
     uses: edamametechnologies/edamame_posture_action@v1
     with:
       dump_sessions_log: true
       exit_on_whitelist_exceptions: true  # Will exit with non-zero code if whitelist exceptions are detected
       exit_on_blacklisted_sessions: false # Will not exit with error if blacklisted sessions are detected (default)
       exit_on_anomalous_sessions: false   # Will not exit with error if anomalous sessions are detected (default)
   ```

4. **Disconnected Mode for Air-Gapped or Restricted Environments**
   For environments where you want all the security monitoring capabilities without requiring domain authentication or external connectivity:

   ```yaml
   # At the beginning of the workflow
   - name: Setup EDAMAME Posture in Disconnected Mode
     uses: edamametechnologies/edamame_posture_action@v1
     with:
       disconnected_mode: true
       network_scan: true
       packet_capture: true
       whitelist: github_ubuntu
       
   # ... your workflow steps ...
   
   # At the end of the workflow
   - name: Verify Network Activity
     uses: edamametechnologies/edamame_posture_action@v1
     with:
       dump_sessions_log: true
       exit_on_whitelist_exceptions: true  # Will exit with non-zero code if whitelist exceptions are detected
   ```

   > **Important:** Disconnected mode provides all the network monitoring and local security policy checking capabilities without requiring EDAMAME Hub registration.

This pattern is demonstrated in the example workflows included in the EDAMAME repositories, such as the `release_deploy_debs.yml` workflow, where the initial setup is performed at the beginning and session logs are dumped at the very end of the workflow execution.

5. **Compatibility with Claude Code GitHub Actions**

   EDAMAME Posture works with [Claude Code GitHub Actions](https://code.claude.com/docs/en/github-actions) just as it does with any other runner-based CI/CD step. Place the EDAMAME Posture setup step **before** the Claude Code action so the runner is hardened, monitored, and granted access to code only after posture initialization is complete. Claude Code then operates on a secured runner with full network visibility.

   ```yaml
   steps:
     - name: Setup EDAMAME Posture
       uses: edamametechnologies/edamame_posture_action@v1
       with:
         edamame_user: ${{ vars.EDAMAME_POSTURE_USER_VM }}
         edamame_domain: ${{ vars.EDAMAME_POSTURE_DOMAIN_VM }}
         edamame_pin: ${{ secrets.EDAMAME_POSTURE_PIN_VM }}
         edamame_id: ${{ github.run_id }}
         checkout: true
         checkout_submodules: true

     - name: Run Claude Code
       id: claude
       uses: anthropics/claude-code-action@v1
       with:
         claude_code_oauth_token: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}
   ```

   This ordering ensures that EDAMAME Posture hardens the runner and begins network capture before Claude Code accesses the repository or makes any network calls. All traffic generated by the Claude Code action is monitored and subject to the same whitelist, blacklist, and anomaly detection policies as any other workflow step.

## Custom Whitelist Management

Custom whitelists are a powerful feature for implementing zero-trust network security in your CI/CD pipelines. They enable you to define and enforce exactly which network endpoints your workflows are permitted to access, providing defense against supply chain attacks, data exfiltration, and unauthorized communications.

### What Are Custom Whitelists?

A **whitelist** is a list of approved network endpoints (domains, IPs, ports) that your CI/CD workflow is allowed to communicate with. EDAMAME Posture provides two types of whitelists:

1. **Default Whitelists** (e.g., `github`, `github_ubuntu`, `github_macos`, `github_windows`)
   - Pre-configured lists of common CI/CD infrastructure endpoints (GitHub Actions, package managers, build tools)
   - Platform-specific to account for OS differences
   - Suitable for standard workflows with typical dependencies
   - Applied when named in the `whitelist` input
   - Name the services the runner and EDAMAME Posture use; entries that name a network owner apply only to destinations without a name, so a connection to most named hosts of a cloud or CDN provider needs its own entry in a custom whitelist

2. **Custom Whitelists**
   - User-defined lists tailored to your specific workflow requirements
   - Created from observed network traffic during "learning" runs
   - Incrementally refined as your pipeline evolves
   - Enforced to fail builds when unauthorized endpoints are contacted
   - Stored as JSON files that can be version-controlled

### Why Use Custom Whitelists?

Custom whitelists provide critical security benefits:

- **Supply Chain Attack Prevention**: Detect when compromised dependencies attempt to contact malicious endpoints (e.g., CVE-2025-30066)
- **Data Exfiltration Detection**: Identify when build processes try to send sensitive data to unauthorized servers
- **Compliance Enforcement**: Ensure workflows only access approved services and APIs
- **Zero-Trust Networking**: Implement "deny by default, allow by exception" security model
- **Change Detection**: Alert when new network dependencies are introduced (intentionally or maliciously)

### Custom Whitelist Lifecycle

The custom whitelist feature follows a three-phase lifecycle:

```
┌─────────────┐      ┌──────────────┐      ┌─────────────┐
│  Learning   │ ───> │ Augmentation │ ───> │ Enforcement │
│   Phase     │      │    Phase     │      │    Phase    │
└─────────────┘      └──────────────┘      └─────────────┘
  Generate           Add new endpoints     Fail on violations
  baseline           incrementally         
```

#### Phase 1: Learning (Generate Baseline)

In the learning phase, you run your workflow with network capture enabled to observe all network communications and automatically generate a baseline whitelist.

**Purpose**: Capture all legitimate network traffic from a known-good workflow execution.

**Configuration**:

```yaml
- name: Setup EDAMAME Posture (Learning Mode)
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    network_scan: true                      # Enable network monitoring
    packet_capture: true                    # Capture all traffic
    create_custom_whitelists: true          # Generate whitelist from traffic
    custom_whitelists_path: ./whitelists.json  # Save to this file

# ... your build/test steps ...

- name: Save Generated Whitelist
  uses: actions/upload-artifact@v4
  with:
    name: custom-whitelist
    path: ./whitelists.json
```

**What happens**:
1. EDAMAME monitors all network traffic during your workflow execution
2. At the end, it generates a JSON file containing all observed endpoints
3. The file includes domains, IPs, ports, and protocols for each connection
4. You save this file for use in subsequent runs

**Best Practices**:
- Run learning mode on a clean, trusted environment
- Include all typical workflow scenarios (different branches, test suites, etc.)
- Review the generated whitelist manually to understand your workflow's network footprint
- Store the whitelist in version control or as a workflow artifact

#### Phase 2: Augmentation (Incremental Refinement)

As your workflow evolves and legitimately needs to access new endpoints, you can incrementally add them to your whitelist rather than regenerating it from scratch.

**Purpose**: Merge new legitimate endpoints into an existing whitelist without losing previously approved entries.

**Configuration**:

```yaml
- name: Download Existing Whitelist
  uses: actions/download-artifact@v4
  with:
    name: custom-whitelist
    path: .

- name: Start EDAMAME Posture
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    network_scan: true
    packet_capture: true
    custom_whitelists_path: ./whitelists.json
    set_custom_whitelists: true             # Load baseline whitelist first

# ... your build/test steps that may access new endpoints ...

- name: Augment Whitelist with New Endpoints
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    augment_custom_whitelists: true         # Merge new + existing entries
    custom_whitelists_path: ./whitelists.json  # Read from and write to this file

- name: Save Updated Whitelist
  uses: actions/upload-artifact@v4
  with:
    name: custom-whitelist
    path: ./whitelists.json
```

**What happens**:
1. Download the existing baseline whitelist file
2. Start EDAMAME Posture and load the baseline whitelist into memory (`set_custom_whitelists: true`)
3. Monitor network traffic during workflow execution
4. Run augmentation to identify any new endpoints not in the existing whitelist
5. Merge the new endpoints with existing entries (preserves all previous entries)
6. Overwrite `whitelists.json` with the augmented version

**When to use**:
- Adding new dependencies or services to your workflow
- Updating package versions that contact new CDN endpoints
- Expanding test coverage that accesses new APIs
- Rolling out changes incrementally across multiple runs

**Best Practices**:
- Use augmentation mode temporarily when introducing known changes
- Review the augmented whitelist to verify only expected endpoints were added
- Switch back to enforcement mode once changes are validated
- Document why new endpoints were added (in commit messages or PR descriptions)

#### Phase 3: Enforcement (Lock Down)

Once your whitelist is complete and validated, switch to enforcement mode where any communication to non-whitelisted endpoints will cause your workflow to fail.

**Purpose**: Detect and prevent unauthorized network communications.

**Configuration**:

```yaml
- name: Download Whitelist
  uses: actions/download-artifact@v4
  with:
    name: custom-whitelist
    path: .

- name: Setup EDAMAME Posture (Enforcement Mode)
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    edamame_user: ${{ vars.EDAMAME_POSTURE_USER }}
    edamame_domain: ${{ vars.EDAMAME_POSTURE_DOMAIN }}
    edamame_pin: ${{ secrets.EDAMAME_POSTURE_PIN }}
    edamame_id: ${{ github.run_id }}
    network_scan: true
    packet_capture: true
    custom_whitelists_path: ./whitelists.json
    set_custom_whitelists: true             # Apply the whitelist
    whitelist: github_ubuntu                # Turns on real-time checking, with every edamame_posture (since 2.3.5
                                            # check_whitelist: true does too, without a name); the custom
                                            # whitelist replaces the named one (the setup warns)
    cancel_on_violation: true               # Cancel workflow on violation

# ... your build/test steps ...

- name: Verify Network Compliance
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    dump_sessions_log: true
    exit_on_whitelist_exceptions: true      # Fail if violations detected
```

**What happens**:
1. EDAMAME loads your custom whitelist at workflow start
2. Monitors all network traffic in real-time during execution
3. Compares each connection against the whitelist
4. With `whitelist` (or `check_whitelist: true`) and `cancel_on_violation: true`:
   - Immediately attempts to cancel the workflow when a violation of the whitelist in force is detected (`github_ubuntu` until the custom whitelist is loaded, then the custom whitelist)
5. If `exit_on_whitelist_exceptions: true`:
   - Fails the workflow at the end if any violations occurred
6. Detailed logs show exactly which endpoints violated the whitelist

**Best Practices**:
- Use enforcement mode as your default for production workflows
- Enable `cancel_on_violation` for high-security environments
- Monitor logs regularly for legitimate endpoints that need to be added
- Test whitelist changes in non-production environments first
- Keep whitelists in version control to track changes over time

### Complete Lifecycle Example

Here's a complete workflow showing all three phases:

```yaml
name: Whitelist Lifecycle Demo

on:
  workflow_dispatch:
    inputs:
      mode:
        description: 'Whitelist mode'
        required: true
        type: choice
        options:
          - learning
          - augmentation
          - enforcement

jobs:
  security-scan:
    runs-on: ubuntu-latest
    steps:
      - name: Checkout
        uses: actions/checkout@v4

      # Download existing whitelist (except in learning mode)
      - name: Download Existing Whitelist
        if: inputs.mode != 'learning'
        uses: actions/download-artifact@v4
        with:
          name: custom-whitelist
          path: .
        continue-on-error: true

      # LEARNING MODE
      - name: Setup EDAMAME (Learning)
        if: inputs.mode == 'learning'
        uses: edamametechnologies/edamame_posture_action@v1
        with:
          network_scan: true
          packet_capture: true
          create_custom_whitelists: true
          custom_whitelists_path: ./whitelists.json

      # AUGMENTATION MODE
      - name: Setup EDAMAME (Augmentation)
        if: inputs.mode == 'augmentation'
        uses: edamametechnologies/edamame_posture_action@v1
        with:
          network_scan: true
          packet_capture: true
          custom_whitelists_path: ./whitelists.json
          set_custom_whitelists: true        # Load baseline whitelist first

      # ... your build/test steps that may access new endpoints ...

      - name: Augment Whitelist
        if: inputs.mode == 'augmentation'
        uses: edamametechnologies/edamame_posture_action@v1
        with:
          augment_custom_whitelists: true
          custom_whitelists_path: ./whitelists.json

      # ENFORCEMENT MODE
      - name: Setup EDAMAME (Enforcement)
        if: inputs.mode == 'enforcement'
        uses: edamametechnologies/edamame_posture_action@v1
        with:
          edamame_user: ${{ vars.EDAMAME_POSTURE_USER }}
          edamame_domain: ${{ vars.EDAMAME_POSTURE_DOMAIN }}
          edamame_pin: ${{ secrets.EDAMAME_POSTURE_PIN }}
          edamame_id: ${{ github.run_id }}
          network_scan: true
          packet_capture: true
          custom_whitelists_path: ./whitelists.json
          set_custom_whitelists: true
          whitelist: github_ubuntu   # Turns on real-time checking, with every edamame_posture (since 2.3.5
                                     # check_whitelist: true does too, without a name); the custom whitelist
                                     # replaces the named one once loaded (the setup warns)
          cancel_on_violation: true

      # Your actual workflow steps
      - name: Build and Test
        run: |
          npm install
          npm run build
          npm test

      # Final verification (enforcement mode)
      - name: Verify Compliance
        if: inputs.mode == 'enforcement'
        uses: edamametechnologies/edamame_posture_action@v1
        with:
          dump_sessions_log: true
          exit_on_whitelist_exceptions: true

      # Save/update whitelist (learning and augmentation modes)
      - name: Save Whitelist
        if: inputs.mode != 'enforcement'
        uses: actions/upload-artifact@v4
        with:
          name: custom-whitelist
          path: ./whitelists.json
```

### Whitelist Management Strategies

#### Strategy 1: Per-Environment Whitelists

Maintain separate whitelists for different environments:

```yaml
- name: Setup EDAMAME with Environment-Specific Whitelist
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    custom_whitelists_path: ./whitelists-${{ github.ref_name }}.json
    set_custom_whitelists: true
```

**Use case**: Development, staging, and production may access different APIs and services.

#### Strategy 2: Repository Artifact Storage

Store whitelists as GitHub Actions artifacts:

```yaml
# Save
- uses: actions/upload-artifact@v4
  with:
    name: whitelist-${{ runner.os }}
    path: ./whitelists.json
    retention-days: 90

# Load
- uses: actions/download-artifact@v4
  with:
    name: whitelist-${{ runner.os }}
    path: .
```

**Use case**: Ephemeral runners that don't persist files between runs.

#### Strategy 3: Version Control

Commit whitelists to your repository:

```yaml
# After learning/augmentation
- name: Commit Updated Whitelist
  run: |
    git config user.name "github-actions[bot]"
    git config user.email "github-actions[bot]@users.noreply.github.com"
    git add whitelists.json
    git commit -m "Update custom whitelist [skip ci]"
    git push
```

**Use case**: Transparent change tracking and team collaboration.

#### Strategy 4: Platform-Specific Whitelists

Create separate whitelists for each runner OS:

```yaml
- name: Setup EDAMAME with Platform Whitelist
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    custom_whitelists_path: ./whitelists-${{ runner.os }}.json
    set_custom_whitelists: true
```

**Use case**: Cross-platform builds with different package managers and dependencies.

### Whitelist JSON Format

Custom whitelists are JSON files with this structure (the enforced list is the one named `custom_whitelist`):

```json
{
  "date": "September 29th 2026",
  "signature": null,
  "whitelists": [
    {
      "name": "custom_whitelist",
      "extends": null,
      "endpoints": [
        { "domain": "github.com", "ip": "140.82.112.3", "port": 443, "protocol": "TCP" },
        { "domain": "registry.npmjs.org", "port": 443, "protocol": "TCP" },
        { "domains": ["*.actions.githubusercontent.com"], "ports": [443], "protocol": "TCP" },
        { "ip": "203.0.113.10", "port": 8443, "protocol": "TCP", "description": "artifact server" },
        { "as_number": 8075, "as_owner": "MICROSOFT-CORP-MSN-AS-BLOCK", "port": 443, "protocol": "TCP", "unresolved_only": true }
      ]
    }
  ]
}
```

How an entry matches a session (protocol, port and process are always checked first):

- **An entry with a domain** matches a session whose destination has a name (a DNS answer or TLS SNI) only by that name. Its addresses are a stand-in for sessions that have no name.
- **An address-only entry** matches by address, except a named destination on shared infrastructure (a CDN or cloud front end), which only a domain entry covers: many sites answer on those addresses.
- **An AS-only entry** matches on its AS fields. With `"unresolved_only": true` it covers sessions without a name only (the auto-whitelist learns these for unnamed traffic to shared infrastructure).

A file the daemon refuses (malformed JSON, an unknown field, no `custom_whitelist`, an `extends` it does not define) fails the load: the whitelist already in force stays.

You can manually edit these files to:
- Remove entries you want to exclude
- Document entries with `description`
- Merge whitelists from different sources (`merge-custom-whitelists-from-files`)

### Troubleshooting

**Problem**: Workflow fails with "Whitelist exception detected"

**Solutions**:
1. Check the session logs to identify the blocked endpoint
2. Verify if the endpoint is legitimate for your workflow
3. If legitimate, run in augmentation mode to add it
4. If unexpected, investigate potential supply chain compromise

**Problem**: Whitelist becomes too permissive over time

**Solutions**:
1. Periodically regenerate the baseline in learning mode
2. Review and prune unused entries manually
3. Use separate whitelists for different workflow types
4. Document each endpoint's purpose in comments

**Problem**: Real-time checking misses violations

**Solutions**:
1. Ensure `packet_capture: true` is set
2. Enable both the live check (`whitelist` or `check_whitelist: true`, with `cancel_on_violation: true`; before edamame_posture 2.3.5 `check_whitelist` also needs a `whitelist` name) and `exit_on_whitelist_exceptions: true` (end-of-run)
3. Check that EDAMAME Posture has network capture permissions
4. On Windows, note that packet capture has licensing limitations
5. A custom whitelist is loaded only when `set_custom_whitelists` is true with `custom_whitelists_path` and without `create_custom_whitelists` (or when `auto_whitelist` is true), whether or not `whitelist` is set. The action loads it during the setup, after the daemon starts.

### Advanced Features

#### Combining with Default Whitelists

A custom whitelist replaces the named whitelist; the two are not merged. When `auto_whitelist` is set, or `custom_whitelists_path` with `set_custom_whitelists` (without `create_custom_whitelists`), the daemon loads the custom whitelist (`custom_whitelist`) in place of the named one. With both set, the custom whitelist file is loaded after the auto-whitelist and applies. The setup says so with a warning that names the whitelist that applies:

```yaml
- name: Setup with a custom whitelist
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    whitelist: github_ubuntu              # Replaced by the custom whitelist (the setup warns)
    custom_whitelists_path: ./custom.json # The whitelist this job is checked against
    set_custom_whitelists: true
```

`whitelist` does more than name a list: it also turns on the daemon's live whitelist check, as `check_whitelist` does. The check is on only when the daemon was started with it (with a whitelist name, or with `check_whitelist`): a daemon started without either, to which a later call applied a name, has none, and a daemon an earlier job left on a persistent runner keeps what that job started it with; the setup's warnings say "if". That check acts with `cancel_on_violation`, and it reads the whitelist in force: the named whitelist from the daemon's start until the custom whitelist is loaded, then the custom whitelist; the daemon's log names the list it reads when it changes. Removing `whitelist` turns the live check off unless `check_whitelist` is set: with edamame_posture 2.3.5 and later the daemon starts with `check_whitelist` and no `whitelist` name, and its live check reads the whitelist loaded later (an older daemon does not start that way). With `auto_whitelist`, the whitelist in force in a learning run is the one learned so far, and it is empty in the first run: with `whitelist` (or `check_whitelist`) and `cancel_on_violation` set, the live check cancels a learning run at its first endpoint not learned yet. The setup's warning says so, for `whitelist` and for `check_whitelist` without a name.

To keep endpoints of a named list, copy them into your custom whitelist. A whitelist in the file may `extends` only whitelists the same file defines: a file whose whitelist extends a named list (`github_ubuntu`, ...) is refused, and the setup fails (edamame_posture 2.0.3 and later).

A later call of the action in the same job that loads a custom whitelist or the auto-whitelist in place of a named whitelist an earlier call applied warns too, and names that whitelist. A job's first call that loads one without the step "Apply this job's whitelist" (no setup inputs, or a call that reads the attack pattern findings) warns about its own `whitelist` the same way.

#### Blacklist Integration

Custom whitelists work in conjunction with EDAMAME's built-in blacklist:

```yaml
- name: Setup with Whitelist and Blacklist
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    custom_whitelists_path: ./whitelists.json
    set_custom_whitelists: true
    exit_on_whitelist_exceptions: true    # Fail if not on whitelist
    exit_on_blacklisted_sessions: true    # Fail if on blacklist
```

**Behavior**: An endpoint must be on the whitelist AND NOT on the blacklist to be permitted.

#### Anomaly Detection

Machine learning-based anomaly detection complements whitelist enforcement:

```yaml
- name: Setup with Multi-Layer Detection
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    custom_whitelists_path: ./whitelists.json
    set_custom_whitelists: true
    exit_on_whitelist_exceptions: true    # Explicit whitelist check
    exit_on_anomalous_sessions: true      # ML-based anomaly detection
```

**Use case**: Detect unusual communication patterns even among whitelisted endpoints (e.g., data exfiltration to a normally-trusted API).

### Related Inputs Summary

| Input | Type | Default | Purpose |
|-------|------|---------|---------|
| `create_custom_whitelists` | boolean | false | Generate whitelist from observed traffic |
| `custom_whitelists_path` | string | "" | Path to whitelist JSON file |
| `set_custom_whitelists` | boolean | false | Apply whitelist from file |
| `augment_custom_whitelists` | boolean | false | Merge new entries into existing whitelist |
| `auto_whitelist` | boolean | false | **Automated whitelist lifecycle (see below)** |
| `exit_on_whitelist_exceptions` | boolean | true | Fail workflow on violations (end-of-run) |
| `check_whitelist` | boolean | false | Enable real-time whitelist checking of the whitelist the daemon has loaded (`whitelist` turns it on by itself; before edamame_posture 2.3.5 it needs a `whitelist` name) |
| `cancel_on_violation` | boolean | false | Cancel workflow immediately on violation |
| `whitelist` | string | "" | Named whitelist (`github_ubuntu`, `github_macos`, `github_windows`, ...); an unknown name fails the setup; a custom whitelist replaces it |

## Automated Whitelist Lifecycle (Auto-Whitelist Mode)

The auto-whitelist learns the egress endpoints of a runner pool across workflow runs, then enforces them: once the whitelist has settled, a job that contacts an endpoint outside it fails, and that endpoint is **not** learned.

> **Important**: Auto-whitelist reads and writes GitHub artifacts. In an organization with an IP allow list, use connected mode with `wait_for_api: true` so EDAMAME Hub allows the runner first. A disconnected daemon cannot, and the job then fails rather than start a new whitelist. See [Requirements](#requirements-1).

### How Auto-Whitelist Works

Each run starts in the mode its saved state says, decided **before** the run:

1. **First run**: no artifact yet. The job's egress traffic becomes the whitelist.
2. **Learning runs**: the whitelist is checked against the job's traffic; what is outside it is added. A run that saw nothing new and removed nothing counts as stable.
3. **Enforcing runs**: after `auto_whitelist_stability_consecutive_runs` stable runs in a row (default 3), every run checks the job's traffic against the whitelist. Anything outside it fails the job and is not added. `promote_exceptions: true` adds it instead, without review (see below).
4. **Not settled**: a whitelist still learning after `auto_whitelist_max_iterations` runs (default 25) keeps learning, and each of its runs warns with what the last runs added (`auto_whitelist_unsettled: learn`, the default). With `auto_whitelist_unsettled: enforce` it is enforced as it stands instead. See [A whitelist that does not settle](#a-whitelist-that-does-not-settle).

What is checked and learned:

- **Only this job's traffic**: the egress sessions active since the job's setup, up to the teardown check. On a persistent self-hosted runner, the daemon's history from earlier jobs is not counted.
- **Up to the check**: a connection opened shortly before the teardown is normally checked too. With edamame_posture 2.3.5 and later, the daemon refreshes its session list for the check and its answer says up to when: the teardown makes one call, which normally takes one capture pass and about 2 seconds and can take up to about three minutes when a pass is slow. An older daemon refreshes its list about once a minute and answers from the list it has: the teardown repeats the check until that list has changed, for about 70 seconds (the time the calls take counts toward them). A learning run then learns in a second call, which waits for a capture pass of its own with 2.3.5 and later (up to about three minutes more).
- **Within two hours**: the daemon's session list keeps a session for about 2 hours after its last packet, whether or not it is in the whitelist, and a host past 100,000 sessions drops some earlier. When the job's setup is 2 hours or more before the teardown check, the traffic of the job that ended more than 2 hours before the check may already be gone from the daemon's list: an enforcing run may not check it, and a learning run may not learn it. The teardown then warns (in the job log and the job summary); the verdict covers the sessions the daemon still held and is not changed by the warning. To be sure the whole job is checked, keep it within 2 hours of its setup.
- **A refused check certifies nothing**: the daemon refuses the check when it cannot vouch for its session list: the capture is not running, it was being started, stopped or restarted, or had its sessions cleared or its filter changed, while the check ran; the list could not be refreshed; demo mode is on; or the session filter keeps local traffic only. The teardown does not repeat a refused check. The verdict is `refused`, nothing is learned or counted, and the job fails with the daemon's reason. An answer that reports a success without the number of sessions checked and the list of those outside the whitelist is refused the same way, with the action's own reason.
- **Against the whitelist file the job downloaded**, not against whatever the daemon holds: another job on a shared daemon, or a build step, cannot change what this job is checked against or what gets saved.
- **By name first**: a destination with a name (DNS answer or TLS SNI) is matched by name. A learned entry's addresses only stand in for sessions without a name, and addresses on shared infrastructure (CDNs, cloud front ends) are never learned: `gist.githubusercontent.com` does not pass because `raw.githubusercontent.com`, on the same Fastly addresses, is in the whitelist. Unnamed traffic to shared infrastructure (connections opened before the capture started, for instance) is learned by network (AS) for unnamed sessions only.

### Usage Pattern

Auto-whitelist requires a **two-step pattern** in your workflow:

```yaml
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      # Step 1: Setup Phase
      - name: Setup EDAMAME Posture
        uses: edamametechnologies/edamame_posture_action@v1
        with:
          edamame_user: ${{ vars.EDAMAME_POSTURE_USER }}
          edamame_domain: ${{ vars.EDAMAME_POSTURE_DOMAIN }}
          edamame_pin: ${{ secrets.EDAMAME_POSTURE_PIN }}
          edamame_id: ${{ github.run_id }}
          network_scan: true
          packet_capture: true
          wait_for_api: true
          auto_whitelist: true
          # One whitelist per runner pool (see "Artifact naming" below).
          auto_whitelist_artifact_name: edamame-auto-whitelist-ubuntu-latest
          # Optional tuning:
          # auto_whitelist_stability_consecutive_runs: "3"   # clean runs before enforcing
          # auto_whitelist_max_iterations: "25"              # runs before "not settled" warnings
          # auto_whitelist_unsettled: "learn"                # or "enforce" it as it stands then

      # Step 2: Your Build/Test/Deploy Work
      - name: Build Application
        run: |
          npm install
          npm run build
          npm test

      # Step 3: Teardown Phase
      - name: Dump EDAMAME Posture Sessions
        if: always()
        uses: edamametechnologies/edamame_posture_action@v1
        with:
          dump_sessions_log: true
```

### What Happens Across Workflow Runs

**Run 1 (first run)**: no whitelist exists. The job's egress traffic (`github.com`, `registry.npmjs.org`) becomes the whitelist. Nothing fails.

**Run 2 (learning)**: the job also contacts `cdn.jsdelivr.net`. It is outside the whitelist, so it is added; the run is not stable.

**Runs 3-5 (learning)**: nothing outside the whitelist. Each run counts: 1/3, 2/3, 3/3. After run 5, the state says the next run enforces.

**Run 6 and later (enforcing)**: a run whose traffic stays inside the whitelist passes. A run that contacts anything else **fails**, lists the endpoints, and leaves the whitelist unchanged, so the next run fails on them too until someone decides.

### Rotating host names and removed endpoints

Names that rotate on hosted runners are learned as one family entry, so a later run that meets another member adds nothing. Two cases: a numbered storage account under a shared-hosting suffix (`productionresultssa<digits:1-2>.blob.core.windows.net`), and per-region or per-role front ends under one provider's domain (`hosted-compute-<chars>.githubapp.com`).

Entries you write are kept as written, with two caveats:
- an entry copied from a learned list, or a learned entry whose name you edited, keeps the learned description and is folded like a learned one (write your own description to keep it as is);
- process bindings are kept by the learning step (`augment-custom-whitelists-from-file`). The fallback for a posture older than 2.0.3 augments the daemon's live whitelist instead, and drops them.

Each learning run counts the endpoints of the stored whitelist that the learned one no longer allows (`removed_count` in the verdict, `last_removed_count` in the state, and a log line). An endpoint without a name or an address (a whole network, by its AS fields) is still allowed only by another such endpoint with the same AS number, owner and country. A learning run that removed an endpoint is not counted as stable, whatever it added and whatever `auto_whitelist_stability_threshold` says. This happens, for example, when a learned family that a newer ownership list no longer allows is dropped: the names of it that the run meets are learned again in its place.

The count reads what each endpoint allows, not how it is written, and errs towards counting: a wildcard you write in place of a learned family (`*.blob.core.windows.net` for `productionresultssa<digits:1-2>.blob.core.windows.net`) counts that family as removed once, which costs one more learning run.

An enforced whitelist is never learned again, so a narrower ownership list reaches it only when the lifecycle goes back to learning.

These still count as new: traffic without a name, one-off hosts of a job, and names under a shared-hosting suffix that differ in letters. A pool can therefore need more learning runs than the stability window.

A whitelist learned by 2.3.5 should be enforced by 2.3.5 or later: earlier daemons match a family entry against nothing.

### Configuration Options

| Input | Type | Default | Description |
|-------|------|---------|-------------|
| `auto_whitelist` | boolean | `false` | Enable the auto-whitelist |
| `auto_whitelist_artifact_name` | string | `edamame-auto-whitelist` | Runner pool's artifact name; the OS and architecture are appended (see **Artifact naming** below) |
| `auto_whitelist_stability_threshold` | string | `"0"` | A learning run is stable when it saw nothing outside the whitelist and removed nothing; above 0, also when its additions stay at or under this percentage (a run that removed an endpoint is never stable) |
| `auto_whitelist_stability_consecutive_runs` | string | `"3"` | Consecutive stable learning runs before the whitelist is enforced |
| `auto_whitelist_max_iterations` | string | `"25"` | Runs after which a whitelist that has not settled is reported as not settled |
| `auto_whitelist_unsettled` | string | `"learn"` | What a whitelist not settled after `auto_whitelist_max_iterations` runs does: `learn` keeps learning and warns on each run; `enforce` enforces it as it stands (see below) |
| `promote_exceptions` | boolean | `false` | On an enforcing run, add the endpoints outside the whitelist instead of failing (unreviewed; see below). No effect on a learning run |

### Artifact naming (runner pools)

The whitelist and its state travel in one GitHub artifact, per runner pool, OS and architecture:

- **Name it after the pool** (the job's `runs-on` label): `edamame-auto-whitelist-${{ matrix.runs-on }}`, or the literal label for a fixed `runs-on`. The action appends the runner OS and architecture: `edamame-auto-whitelist-ubuntu-latest` is stored as `edamame-auto-whitelist-ubuntu-latest-linux-x64`. A pool label shared across operating systems can therefore never mix their whitelists.
- **Only trusted earlier runs feed it**: the artifact is taken from the newest run of the **same workflow file**, on the **same branch**, in this repository (never a fork), triggered by `push`, `workflow_dispatch`, `schedule`, `merge_group`, `release` or `repository_dispatch` (a `pull_request` run feeds only other `pull_request` runs of its branch). `pull_request_target`, `workflow_run` and other triggers never feed a whitelist. Another workflow using the same name keeps its own whitelist.
- **Failures fail**: if the artifacts cannot be listed or downloaded (IP allow list, API error), or the artifact is incomplete, the job fails. Only a listing that answered with no eligible artifact starts a new whitelist.
- **Files**: `auto_whitelist.json` (the whitelist), `auto_whitelist_state.json` (iteration, consecutive stable runs, next mode), `auto_whitelist_verdict.json` (this run's result: mode, endpoints outside the whitelist, endpoints added, endpoints removed, and `name_matches`: of the sessions the whitelist matched by destination name, how many read each measurement of that name for their address (`answered`: the daemon observed a DNS answer giving the address for the name, by the session's first packet; `reverse_confirmed`: the name is the address's reverse name and a lookup of the name returned the address; `refuted_no_such_name`, `refuted_no_records`, `refuted_other_addresses`: the name is the address's reverse name and a lookup of the name found no such name, no address of that family, or other addresses only; `not_this_name`: the observed answers for the name gave other addresses only; `unobserved`: no answer for the name was observed; `unmeasured`), as the daemon reports them, `null` from a daemon that does not; it changes no result) and `auto_whitelist_added.json`. During the job they are in `$RUNNER_TEMP/edamame-auto-whitelist` (`EDAMAME_AUTO_WHITELIST_DIR`).

```yaml
jobs:
  build:
    strategy:
      matrix:
        include:
          - runs-on: vm-runner-windows
          - runs-on: macos-latest
    runs-on: ${{ matrix.runs-on }}
    steps:
      - uses: edamametechnologies/edamame_posture_action@v1
        with:
          auto_whitelist: true
          auto_whitelist_artifact_name: edamame-auto-whitelist-${{ matrix.runs-on }}
```

Matrix legs of one workflow that share a `runs-on` label, OS and architecture share one artifact: each leg's upload replaces the one before it, so the last leg to finish writes the whitelist and its state, and what the other legs learned is lost. When legs differ in something else (a build target, for instance), put it in the name as well, such as `edamame-auto-whitelist-${{ matrix.runs-on }}-${{ matrix.target }}`; a new name starts a new whitelist.

At the teardown, a job warns when its workflow run already holds the pool's artifact, uploaded by another job. The warning does not change the job's result, and an error while checking is a warning too. The check sees the uploads made before it ran (in a re-run, those of the current attempt). It does not see two jobs that check before either has uploaded, an upload another job made in an earlier attempt, or runs of the workflow that overlap: each run uploads into its own artifacts, the next run takes the newest of them, and what the other run learned is lost without a warning. A job that runs the teardown twice (two calls of the action with `auto_whitelist`) warns at the second about its own first upload.

**Migrating from action versions before 1.2**: artifacts named without the OS and architecture suffix, and the repository-wide `auto-whitelist-state` artifact, are not read, so every pool learns its whitelist again under the new name. `auto_whitelist_state_artifact_name` is ignored. Delete the old artifacts once the new ones exist:

```bash
gh api "repos/OWNER/REPO/actions/artifacts?name=edamame-auto-whitelist-ubuntu-latest" --paginate \
  --jq '.artifacts[].id' | xargs -I {} gh api -X DELETE repos/OWNER/REPO/actions/artifacts/{}
```

### A whitelist that does not settle

A whitelist settles when `auto_whitelist_stability_consecutive_runs` runs in a row (default 3) saw nothing outside it and removed nothing. A job that meets a new name on most runs (rotating hosts, one-off downloads) never gets there. `auto_whitelist_max_iterations` (default 25) is the number of runs after which the action says so, and `auto_whitelist_unsettled` decides what happens then:

- **`learn` (default)**: the whitelist keeps learning. A new endpoint is added and does not fail the job; the whitelist is enforced only once it settles, however many runs that takes. Each run warns, in the job log and the job summary, that the whitelist has not settled after N runs, and lists what the last runs added: the number of endpoints each of the last five learning runs added, and some of their names (at most ten in the warning, at most ten per run in the summary). The setup reports the mode as `LEARNING, NOT SETTLED`.
- **`enforce`**: the whitelist is enforced as it stands, with a warning that it did not settle. A new endpoint fails the job and is not learned. This was the only behaviour before this input, and it suits a job whose whitelist you have reviewed and accept as it is.

With `enforce`, a whitelist that never settled fails the job on every name it has not met yet, and the job keeps failing until someone promotes the names or deletes the artifact. With `learn`, a new endpoint fails nothing until the whitelist settles (the other gates of the job still apply): read the warning, and either make the job's traffic stable (a custom whitelist with wildcards for rotating names, see Troubleshooting) or switch to `enforce` once you have reviewed the whitelist.

The setting is read at each run's setup, so changing it takes effect at the next run. A whitelist an earlier version of the action enforced because of `auto_whitelist_max_iterations` goes back to learning under `learn` (its state records that the whitelist did not settle), and is enforced again once it settles.

`promote_exceptions` acts on enforcing runs only: under `learn` that is a whitelist that settled, under `enforce` also one past `auto_whitelist_max_iterations`. A learning run, not settled or not, learns its traffic whatever `promote_exceptions` says, and keeps counting toward stability.

The record of what the last runs added is kept in the state (`recent_runs` in `auto_whitelist_state.json` and in the verdict). A state saved by an earlier version has none: the first run after the upgrade lists its own additions only, and the record fills as runs learn.

### Promoting endpoints (`promote_exceptions`)

When an enforcing run fails on an endpoint you have reviewed and want to allow, rerun with `promote_exceptions: true` (a learning run, including a whitelist that has not settled under `auto_whitelist_unsettled: learn`, adds its endpoints anyway and ignores it): the endpoints outside the whitelist are added instead of failing the job. They are added **without further review**: the job warns, lists them, and keeps them in `auto_whitelist_added.json` in the artifact. Pass it from a repository variable and reset the variable right after:

```bash
gh variable set EDAMAME_AUTO_WHITELIST_PROMOTE_EXCEPTIONS --body "true" --repo OWNER/REPO
gh workflow run <workflow-file> --repo OWNER/REPO
# after that run:
gh variable set EDAMAME_AUTO_WHITELIST_PROMOTE_EXCEPTIONS --body "false" --repo OWNER/REPO
```

```yaml
- name: Dump EDAMAME Posture sessions
  if: always()
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    dump_sessions_log: true
    promote_exceptions: ${{ vars.EDAMAME_AUTO_WHITELIST_PROMOTE_EXCEPTIONS }}
```

Left on, promotion adds everything and enforces nothing.

### When to Use Auto-Whitelist

**Good fit:**
- Pipelines with a stable set of dependencies and services
- A runner pool that runs the same workflow regularly

**Not a good fit:**
- Pipelines that contact different endpoints on every run (the whitelist does not settle: it keeps learning and warns, or with `auto_whitelist_unsettled: enforce` is enforced as it stands)
- Endpoints with rotating names (numbered hosts, regional names): each new name is a new endpoint
- When you need to review every entry: use a custom whitelist (`custom_whitelists_path`) under version control

### Requirements

**Connected mode for artifact access**

The auto-whitelist lists, downloads and uploads GitHub artifacts. In an organization with an IP allow list:

1. The runner's IP must be allowed first: connected mode (`edamame_user`, `edamame_domain`, `edamame_pin`, `edamame_id`) lets EDAMAME Hub add it, and `wait_for_api: true` waits for that.
2. Without it, the artifact API answers `403` and the job **fails**: a whitelist that cannot be read is never replaced by a new one.

A public repository without IP restrictions can use disconnected mode.

### Monitoring Progress

The setup reports the mode:

```
Mode: LEARNING (iteration 4, 2/3 consecutive runs without a new endpoint, 42 endpoints). Nothing fails on new endpoints yet.
```

```
Mode: ENFORCING (3 consecutive runs saw nothing new; 44 endpoints). A new endpoint fails this job and is not learned.
```

```
Mode: LEARNING, NOT SETTLED (iteration 31; 30 runs, past auto_whitelist_max_iterations (25), and 0/3 consecutive runs without a new endpoint, 97 endpoints). With auto_whitelist_unsettled: learn the whitelist keeps learning: a new endpoint does not fail the job until 3 consecutive runs see nothing new. The teardown reports what the last runs added.
```

The teardown of such a run warns, and the job summary repeats it with a table of the last runs (iteration, run, endpoints outside the whitelist, added, removed, names added):

```
::warning::auto_whitelist: the whitelist has not settled after 31 runs (auto_whitelist_max_iterations: 25). It keeps learning and is not enforced: a new endpoint does not fail the job until 3 consecutive runs see nothing new (now 0/3). What the last 5 run(s) added, oldest first: 3, 0, 4, 2, 1 endpoint(s) (TCP objects.githubusercontent.com:443, ...). To enforce it as it stands, set auto_whitelist_unsettled: enforce (README, "A whitelist that does not settle").
```

The teardown first says what it checks, then how the daemon's session list was read. With edamame_posture 2.3.5 and later:

```
Checking this job's traffic since 2026-12-06T08:12:31Z against the whitelist. With edamame_posture 2.3.5 and later the daemon refreshes its session list first, which can take up to about three minutes.
The daemon refreshed its session list for this check (the call took 4s): the answer holds the traffic the capture had received by 2026-12-06T08:41:07.123456Z.
```

With an older daemon, the same first line, then one of:

```
The daemon's session list changed after 35s; checking that answer.
The daemon's session list did not change within 70s; checking it as it stands.
```

It then reports what it checked, and writes the same to the job summary:

```
=== Auto-whitelist (edamame-auto-whitelist-ubuntu-latest-linux-x64) ===
Started: enforcing. Egress sessions checked: 57. Not in the whitelist: 1.
  - TCP gist.githubusercontent.com 185.199.110.133:443 process=python3 AS54113 FASTLY
Result: VIOLATION. The endpoints above are not learned; the job fails at the end of this step list.
```

The auto-whitelist steps print each value of an endpoint (its name, address, port, protocol, process and network owner) and the run ids they keep with every character but letters, digits, space and `. * _ : / < > , ( ) -` as `?`, and each line starts with fixed text. An error the daemon gives is shown whole, on one line, with `##[` as `## [` and `%` as `?`. The whitelist file and the verdict keep everything as learned.

### Troubleshooting

**Problem**: An enforcing run fails on an endpoint

1. Review the endpoints listed in the job log and the job summary. An unexpected endpoint can be a compromised dependency or build step.
2. If it is legitimate, promote it once (`promote_exceptions`, above), or delete the artifact to learn the pool's whitelist again.

**Problem**: The job fails with `this job's traffic could not be checked against the whitelist`

- The daemon refused the check, and the message gives its reason. Nothing is certified, nothing is learned, and the run does not count toward stability.
- `capture is not running`: the daemon was started without packet capture, or the capture stopped. Set `network_scan: true` (or `packet_capture: true`) in the setup invocation.
- The capture was started, stopped or restarted, or its sessions were cleared or its filter changed, while the check ran, or the session list could not be refreshed: rerun the job. Where the reason says `run the check again`, that is a rerun of the job: the action checks once, at the teardown.
- `demo mode`, or a session filter that keeps local traffic only: the daemon is not in a state to check a job's egress traffic. Turn demo mode off, or set the session filter to global or all, on the runner.
- `the daemon's answer could not be read`: the daemon answered a success without the number of sessions checked or the list of those outside the whitelist, so nothing was shown to conform. Rerun the job; if it happens again, update edamame_posture on the runner.

**Problem**: The teardown warns that the job's setup was 2 hours or more before the check

- The daemon's session list keeps a session for about 2 hours after its last packet, whether or not it is in the whitelist, and a host past 100,000 sessions drops some earlier. The traffic of the job that ended more than 2 hours before the check may therefore not have been checked (enforcing run) or learned (learning run). The verdict covers the sessions the daemon still held.
- To be sure the whole job is checked, split it so that each job reaches its teardown within 2 hours of its setup.

**Problem**: The whitelist never settles

- The job contacts new endpoints on every run (often rotating names). After `auto_whitelist_max_iterations` runs each run warns that the whitelist has not settled and lists what the last runs added; it keeps learning, and a new endpoint does not fail the job (`auto_whitelist_unsettled: learn`, the default). With `auto_whitelist_unsettled: enforce` it is enforced as it stands instead, and then fails on each new name. See [A whitelist that does not settle](#a-whitelist-that-does-not-settle).
- The warning and the job summary name what the last runs added; the `added` list in `auto_whitelist_verdict.json` of each learning run and `recent_runs` in `auto_whitelist_state.json` hold the same.
- A `auto_whitelist_stability_threshold` above 0 tolerates small additions; a custom whitelist with wildcards (`*.example.com`) is the precise alternative.

**Problem**: The setup fails listing or downloading the artifact

- `IP allow list`: use connected mode with `wait_for_api: true`.
- Other API errors: rerun; the job does not start a new whitelist in place of one it could not read.

**Delete the artifact to restart learning**:

```bash
gh api "repos/OWNER/REPO/actions/artifacts?name=ARTIFACT_NAME" --paginate --jq '.artifacts[].id' \
  | xargs -I {} gh api -X DELETE repos/OWNER/REPO/actions/artifacts/{}
```

(`ARTIFACT_NAME` includes the OS and architecture suffix, for example `edamame-auto-whitelist-ubuntu-latest-linux-x64`.)

### Combining with Other Features

Auto-whitelist works with the other EDAMAME features:

```yaml
- name: Setup EDAMAME Posture
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    edamame_user: ${{ vars.EDAMAME_POSTURE_USER }}
    edamame_domain: ${{ vars.EDAMAME_POSTURE_DOMAIN }}
    edamame_pin: ${{ secrets.EDAMAME_POSTURE_PIN }}
    edamame_id: ${{ github.run_id }}
    network_scan: true
    packet_capture: true
    wait_for_api: true
    auto_whitelist: true                          # Automated whitelist
    auto_whitelist_artifact_name: edamame-auto-whitelist-${{ matrix.runs-on }}
    check_blacklist: true                         # Also check blacklists
    vulnerability_detection: true                 # Also check runtime vulnerabilities
    exit_on_vulnerability_findings: true          # Fail/cancel on active vuln findings
    cancel_on_violation: true                     # Cancel on any violation
```

## Advanced Installation Features

### Automatic Repository Configuration

When using package managers, the action automatically configures the necessary repositories and signing keys:

**Alpine Linux (APK)**:
```bash
# Automatically downloads and installs signing key
wget -O /tmp/edamame.rsa.pub https://edamame.s3.eu-west-1.amazonaws.com/repo/alpine/v3.15/{arch}/edamame.rsa.pub
sudo cp /tmp/edamame.rsa.pub /etc/apk/keys/

# Adds repository
echo "https://edamame.s3.eu-west-1.amazonaws.com/repo/alpine/v3.15/main" | sudo tee -a /etc/apk/repositories
```

**Debian/Ubuntu (APT)**:
```bash
# Automatically imports GPG key
wget -O - https://edamame.s3.eu-west-1.amazonaws.com/repo/public.key | sudo gpg --dearmor -o /usr/share/keyrings/edamame.gpg

# Adds repository
echo "deb [arch=amd64 signed-by=/usr/share/keyrings/edamame.gpg] https://edamame.s3.eu-west-1.amazonaws.com/repo stable main" | sudo tee /etc/apt/sources.list.d/edamame.list
```

**macOS (Homebrew)**:
```bash
# Fully-qualified name self-trusts (and auto-taps) the EDAMAME tap (Homebrew 6.0.0 Tap Trust)
brew install --cask edamametechnologies/tap/edamame-posture
```

### Upgrade Behavior

If EDAMAME Posture is already installed via a package manager, the action will attempt to upgrade it:

- **Automatic Updates**: Runs `brew upgrade`, `choco upgrade`, `apk upgrade`, or `apt upgrade` as appropriate
- **Version Consistency**: Ensures runners always use the latest stable version
- **Graceful Handling**: Continues with existing version if upgrade fails or isn't needed

### Benefits of Package Manager Installation

Using package managers provides several advantages over direct binary downloads:

1. **System Integration**: Binaries installed in standard system paths (`/usr/bin`, `/usr/local/bin`)
2. **Automatic Updates**: Easy to keep up-to-date with latest security fixes
3. **Dependency Management**: Package managers handle any system dependencies
4. **Cleaner Uninstall**: Standard removal process via package manager
5. **Consistent Paths**: No need to track different binary locations

### Fallback Strategy

If package manager installation fails, the action gracefully falls back to direct binary download:

- Downloads from GitHub releases using latest tag redirect
- Supports debug builds (not available via package managers)
- Handles rate limiting with automatic retries
- Places binary in `$HOME` directory with execute permissions
- Stops when it cannot resolve or download the latest release (edamame_posture 2.0.3 or later), and the setup fails: no older version is installed instead

## Note
For public repos that need access to private repos (or other restricted endpoints), pass the `token` input to this action. This allows the action to handle partial or delayed permissions during checkout, API access, or HTTPS waiting steps.

## Examples

### Basic Security Check
```yaml
- name: EDAMAME Posture Check
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    auto_remediate: true
```

### Verify eBPF Support (Linux)
```yaml
# Verify that eBPF was properly embedded in the binary
# Fails only on build failures, accepts runtime restrictions
- name: Verify eBPF Support
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    verify_ebpf: true
```

### Creating a Custom Whitelist
```yaml
- name: EDAMAME Posture with Custom Whitelist Creation
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    network_scan: true                      # Enable network scanning
    packet_capture: true                    # Capture network traffic
    create_custom_whitelists: true           # Generate a whitelist from observed traffic
    custom_whitelists_path: ./whitelists.json # Save to this file
```

### Applying a Custom Whitelist
```yaml
- name: EDAMAME Posture with Custom Whitelist
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    network_scan: true                      # Enable network scanning
    packet_capture: true                    # Capture network traffic
    custom_whitelists_path: ./whitelists.json # Load and apply this whitelist
    set_custom_whitelists: true             # Required to apply the custom whitelist
    exit_on_whitelist_exceptions: true      # Fail if whitelist exceptions are detected
```

### Full CI/CD Integration with Custom Whitelist
```yaml
- name: EDAMAME Posture Setup with Continuous Monitoring
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    edamame_user: ${{ secrets.EDAMAME_USER }}
    edamame_domain: ${{ secrets.EDAMAME_DOMAIN }}
    edamame_pin: ${{ secrets.EDAMAME_PIN }}
    edamame_id: "cicd-runner"
    network_scan: true
    packet_capture: true
    custom_whitelists_path: ./whitelists.json
    set_custom_whitelists: true             # Required to apply the custom whitelist
    exit_on_whitelist_exceptions: true      # Fail if whitelist exceptions are detected
    auto_remediate: true
```

### Using Disconnected Mode with Local Policy Checking
```yaml
- name: EDAMAME Posture in Disconnected Mode
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    disconnected_mode: true                  # Run without domain authentication
    network_scan: true                       # Monitor network traffic
    whitelist: github_ubuntu                 # Apply appropriate whitelist
    auto_remediate: true                     # Fix security issues automatically
    edamame_minimum_score: 2.0               # Enforce minimum security score
    edamame_mandatory_threats: "encrypted disk disabled,critical vulnerability"
```

### Using AI Assistant with EDAMAME Portal LLM (Recommended for CI/CD)
```yaml
- name: EDAMAME Posture with EDAMAME Portal LLM
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    edamame_user: ${{ vars.EDAMAME_POSTURE_USER }}
    edamame_domain: ${{ vars.EDAMAME_POSTURE_DOMAIN }}
    edamame_pin: ${{ secrets.EDAMAME_POSTURE_PIN }}
    edamame_id: ${{ github.run_id }}
    network_scan: true
    agentic_mode: analyze                     # AI provides recommendations without executing
    agentic_provider: edamame                 # Use EDAMAME Portal LLM
    agentic_interval: 3600                    # Check for new todos every hour
  env:
    EDAMAME_LLM_API_KEY: ${{ secrets.EDAMAME_LLM_API_KEY }}  # Get at https://portal.edamame.tech/api-keys
```

### Using AI Assistant with BYOLLM (Bring Your Own LLM)
```yaml
- name: EDAMAME Posture with AI Assistant (BYOLLM)
  uses: edamametechnologies/edamame_posture_action@v1
  with:
    edamame_user: ${{ vars.EDAMAME_POSTURE_USER }}
    edamame_domain: ${{ vars.EDAMAME_POSTURE_DOMAIN }}
    edamame_pin: ${{ secrets.EDAMAME_POSTURE_PIN }}
    edamame_id: ${{ github.run_id }}
    network_scan: true
    agentic_mode: analyze                     # AI provides recommendations without executing
    agentic_provider: claude                  # Use Claude as the LLM provider
    agentic_interval: 3600                    # Check for new todos every hour
  env:
    EDAMAME_LLM_API_KEY: ${{ secrets.ANTHROPIC_API_KEY }}  # Required for claude/openai
```

**AI Assistant Modes:**
- `disabled`: No AI assistance requested (default; the persisted agentic state is left as it is)
- `off`: Turn agentic protection off (requires edamame_posture >= 2.0.2)
- `analyze`: AI analyzes security todos and provides recommendations without executing actions
- `auto`: AI automatically executes low-risk security actions and escalates high-risk items

**LLM Providers (`agentic_provider`):**
- **`edamame`** (recommended): EDAMAME Portal LLM - set `EDAMAME_LLM_API_KEY` env var
- **`claude`**: Anthropic Claude - set `EDAMAME_LLM_API_KEY` env var
- **`openai`**: OpenAI GPT - set `EDAMAME_LLM_API_KEY` env var
- **`ollama`**: Local Ollama - set `EDAMAME_LLM_BASE_URL` env var

**Additional environment variables for Slack notifications:
- `EDAMAME_AGENTIC_SLACK_BOT_TOKEN`: Slack bot token for notifications
- `EDAMAME_AGENTIC_SLACK_ACTIONS_CHANNEL`: Channel for action notifications
- `EDAMAME_AGENTIC_SLACK_ESCALATIONS_CHANNEL`: Channel for escalations

## EDAMAME Ecosystem

This GitHub Action is part of the broader EDAMAME security ecosystem:

- **EDAMAME Core**: The core implementation used by all EDAMAME components (closed source)
- **[EDAMAME Security App](https://github.com/edamametechnologies/edamame_security)**: Desktop/mobile security application with full UI and enhanced capabilities (closed source)
- **[EDAMAME Foundation](https://github.com/edamametechnologies/edamame_foundation)**: Foundation library providing security assessment functionality
- **[EDAMAME Posture](https://github.com/edamametechnologies/edamame_posture)**: CLI tool for security posture assessment and remediation
- **[EDAMAME Helper](https://github.com/edamametechnologies/edamame_helper)**: Helper application for executing privileged security checks
- **[EDAMAME CLI](https://github.com/edamametechnologies/edamame_cli)**: Interface to EDAMAME core services
- **[GitHub Action](https://github.com/edamametechnologies/edamame_posture_action)**: CI/CD integration to enforce posture and network controls
- **[GitLab Action](https://gitlab.com/edamametechnologies/edamame_posture_action)**: CI/CD integration to enforce posture and network controls
- **[Threat Models](https://github.com/edamametechnologies/threatmodels)**: Threat model definitions used throughout the system
- **[EDAMAME Hub](https://hub.edamame.tech)**: Web portal for centralized management when using these components in team environments

## Incremental Whitelist Augmentation

In situations where your pipeline progressively accesses new domains or endpoints over time, you can **iteratively build up a custom whitelist** in a series of "learning" runs and then lock it down for enforcement.

1. **First run – generate baseline**
   ```yaml
   - name: Setup EDAMAME Posture (Learning Mode)
     uses: edamametechnologies/edamame_posture_action@v1
     with:
      network_scan: true                  # Discover LAN peers
      packet_capture: true                # Capture traffic
       create_custom_whitelists: true      # Auto-generate whitelist JSON
       custom_whitelists_path: whitelists.json
   ```
   This step records all endpoints observed during the run and saves them to `whitelists.json`.

2. **Subsequent runs – augment**
   As new endpoints appear in later executions you can merge them into the existing file instead of replacing it:
   ```yaml
   - name: Start EDAMAME Posture
     uses: edamametechnologies/edamame_posture_action@v1
     with:
      network_scan: true
      packet_capture: true
      custom_whitelists_path: whitelists.json
      set_custom_whitelists: true           # Load baseline whitelist first

   # ... your build/test steps ...

   - name: Augment Whitelist
     uses: edamametechnologies/edamame_posture_action@v1
     with:
      augment_custom_whitelists: true       # Merge new + existing entries
      custom_whitelists_path: whitelists.json
   ```
   The action will:
   1. Load the existing baseline whitelist into memory (`set_custom_whitelists: true`)
   2. Monitor network traffic during workflow execution
   3. Generate an **augmented** whitelist (`augment-custom-whitelists`) that merges new endpoints with the baseline
   4. Overwrite the existing `whitelists.json` so the list steadily grows (the `augment-custom-whitelists` command preserves existing entries and removes volatile process/username metadata to keep entries reusable)

3. **Enforcement mode – lock it**
   Once your whitelist is mature, switch to **enforcement** by simply applying it and failing on exceptions:
   ```yaml
   - name: EDAMAME Posture – Enforce Whitelist
     uses: edamametechnologies/edamame_posture_action@v1
     with:
      network_scan: true
      packet_capture: true
       custom_whitelists_path: whitelists.json
       set_custom_whitelists: true          # Apply the list
       exit_on_whitelist_exceptions: true   # Fail if any new endpoint appears
   ```

### New Inputs
| Name | Default | Description |
|------|---------|-------------|
| `augment_custom_whitelists` | `false` | When `true`, runs `augment-custom-whitelists` and writes the result to the file specified by `custom_whitelists_path` (overwriting it). Requires `network_scan: true` and packet capture to be enabled. |

> **Tip:** Store `whitelists.json` as a version-controlled artifact (e.g., in your repo or an S3 bucket) to share it across pipeline runs and agents.

## CLI to GitHub Action Parameter Mapping

This section shows how GitHub Action inputs map to CLI flags.

### background-start / start Command

| Action Input | CLI Flag | Type | Default | Notes |
|--------------|----------|------|---------|-------|
| `edamame_user` | `--user` | string | - | Required for connected mode |
| `edamame_domain` | `--domain` | string | - | Required for connected mode |
| `edamame_pin` | `--pin` | string | - | Required for connected mode |
| `edamame_id` | `--device-id` | string | - | Optional suffix for device ID |
| `network_scan` | `--network-scan` | flag | false | Enable LAN scanning |
| `packet_capture` | `--packet-capture` | flag | auto | Enable packet capture |
| `whitelist` | `--whitelist` | string | "" | Whitelist name (also applied with `set-whitelist`) |
| `check_whitelist` | `--fail-on-whitelist` | flag | false | Live whitelist check, acted on by `--cancel-on-violation`; also passed when `whitelist` is set; before edamame_posture 2.3.5 the daemon does not start with it and no `--whitelist` |
| `check_blacklist` | `--fail-on-blacklist` | flag | true | Fail on blacklist matches |
| `vulnerability_detection` + `exit_on_vulnerability_findings` | `--fail-on-findings` | flag | true/true | Fail on active vulnerability findings |
| `cancel_on_violation` | `--cancel-on-violation` | flag | false | Cancel CI on violations |
| `include_local_traffic` | `--include-local-traffic` | flag | false | Include local traffic |
| `agentic_mode` | `--agentic-mode` | string | "disabled" | AI assistant mode |
| `agentic_provider` | `--agentic-provider` | string | "none" | LLM provider: edamame, claude, openai, ollama |
| `agentic_interval` | `--agentic-interval` | number | 3600 | Processing interval (seconds) |
| `agent_kill_switch_policy` | `--agent-kill-switch-policy` | string | "" | Agent kill switch, policy trigger: `off`, `warn` or `enforce`; empty passes nothing (the stored setting is kept); edamame_posture 2.4.1 or later |
| `agent_kill_switch_attacks` | `--agent-kill-switch-attacks` | string | "" | Agent kill switch, attacks trigger: `off`, `warn` or `enforce`; empty passes nothing (the stored setting is kept); edamame_posture 2.4.1 or later |
| `adjudication_mode` | `vulnerability-adjudication-mode` | string | "llm" | Detector publication without the LLM: `llm` (withhold), `advisory` (deterministic fallback), `deterministic` (never consult the LLM; strict gating needs no LLM key) |

### background-start-disconnected Command

| Action Input | CLI Flag | Type | Default | Notes |
|--------------|----------|------|---------|-------|
| `disconnected_mode` | (command selection) | boolean | false | Triggers disconnected mode |
| `network_scan` | `--network-scan` | flag | false | Enable LAN scanning |
| `packet_capture` | `--packet-capture` | flag | auto | Enable packet capture |
| `whitelist` | `--whitelist` | string | "" | Whitelist name |
| `check_whitelist` | `--fail-on-whitelist` | flag | false | Live whitelist check, acted on by `--cancel-on-violation`; also passed when `whitelist` is set; before edamame_posture 2.3.5 the daemon does not start with it and no `--whitelist` |
| `check_blacklist` | `--fail-on-blacklist` | flag | true | Fail on blacklist matches |
| `vulnerability_detection` + `exit_on_vulnerability_findings` | `--fail-on-findings` | flag | true/true | Fail on active vulnerability findings |
| `cancel_on_violation` | `--cancel-on-violation` | flag | false | Cancel CI on violations |
| `include_local_traffic` | `--include-local-traffic` | flag | false | Include local traffic |
| `agentic_mode` | `--agentic-mode` | string | "disabled" | AI assistant mode |
| `agentic_provider` | `--agentic-provider` | string | "none" | LLM provider: edamame, claude, openai, ollama |
| `agent_kill_switch_policy` | `--agent-kill-switch-policy` | string | "" | Agent kill switch, policy trigger: `off`, `warn` or `enforce`; empty passes nothing (the stored setting is kept); edamame_posture 2.4.1 or later |
| `agent_kill_switch_attacks` | `--agent-kill-switch-attacks` | string | "" | Agent kill switch, attacks trigger: `off`, `warn` or `enforce`; empty passes nothing (the stored setting is kept); edamame_posture 2.4.1 or later |

**Note:** `agentic_interval` is supported in disconnected mode and is passed through as `--agentic-interval`.

### get-sessions Command

| Action Input | CLI Flag | Type | Default | Notes |
|--------------|----------|------|---------|-------|
| `dump_sessions_log` | (triggers command) | boolean | false | Run get-sessions |
| `exit_on_whitelist_exceptions` | `--fail-on-whitelist` | flag | true | Fail on whitelist violations |
| `exit_on_blacklisted_sessions` | `--fail-on-blacklist` | flag | false | Fail on blacklist matches |
| `exit_on_anomalous_sessions` | `--fail-on-anomalous` | flag | false | Fail on anomalous sessions |
| (job setup time) | `--since <RFC3339>` | string | `EDAMAME_POSTURE_SETUP_TIME` | Added with a `--fail-on-*` flag when the installed binary accepts it (edamame_posture >= 2.3.5) |

### Other Commands

| Action Input | CLI Command | Notes |
|--------------|-------------|-------|
| `auto_remediate` | `remediate` | Auto-remediate posture issues |
| `skip_remediations` | (passed as argument) | Comma-separated remediations to skip |
| `edamame_minimum_score` | `check-policy` | Local policy check - minimum score |
| `edamame_mandatory_threats` | `check-policy` | Local policy check - threat IDs |
| `edamame_mandatory_prefixes` | `check-policy` | Local policy check - tag prefixes |
| `edamame_policy` | `check-policy-for-domain` | Domain policy name |
| `create_custom_whitelists` | `create-custom-whitelists` | Generate whitelist from sessions |
| `set_custom_whitelists` | `set-custom-whitelists-from-file` | Apply whitelist from file |
| `augment_custom_whitelists` | `augment-custom-whitelists` | Augment existing whitelist |
| `stop` | `stop` | Stop background process |

### Environment Variables for Advanced Features

These environment variables can be set in the workflow to configure advanced features:

| Variable | Purpose | Required For |
|----------|---------|--------------|
| `EDAMAME_LLM_API_KEY` | LLM API key (all providers) | `agentic_provider: edamame/claude/openai` |
| `EDAMAME_LLM_BASE_URL` | Ollama base URL | `agentic_provider: ollama` |
| `EDAMAME_LLM_MODEL` | Override default model | Agentic features (optional) |
| `EDAMAME_AGENTIC_SLACK_BOT_TOKEN` | Slack bot token | Slack notifications (optional) |
| `EDAMAME_AGENTIC_SLACK_ACTIONS_CHANNEL` | Slack channel for actions | Slack notifications (optional) |
| `EDAMAME_AGENTIC_SLACK_ESCALATIONS_CHANNEL` | Slack channel for escalations | Slack notifications (optional) |
| `EDAMAME_LOG_LEVEL` | Log verbosity (info/debug/trace) | Debugging (optional) |

### CLI Arguments Not Exposed

The following CLI arguments are intentionally not exposed in the GitHub Action:

- `--zeek-format` - Not relevant for GitHub Actions output
- Verbose flags (`-v`, `-vv`, `-vvv`) - Use debug mode instead
- MCP server commands - Not needed in CI/CD (see [EDAMAME Core API MCP Reference](https://github.com/edamametechnologies/edamame_core_api/blob/main/MCP.md) for interactive use)
- Identity management commands (add/remove pwned emails) - Available via MCP for interactive AI agents
- Direct device/session management commands - Not relevant for CI/CD

### Special Handling

#### packet_capture

The action input supports three values:
- `"true"` - Always enable packet capture
- `"false"` - Never enable packet capture  
- `"auto"` (default) - Enable if `network_scan` is true

This is translated to `--packet-capture` flag when enabled.

#### whitelist

The action passes the name as given (no OS suffix is added): use `github_ubuntu`, `github_macos` or `github_windows` for the runner's OS. It applies the name to the daemon at setup and fails the setup on a name that does not exist.

#### device_id

The action automatically appends a timestamp suffix to avoid conflicts in matrix jobs: `${device_id}_${timestamp}`.

On **shared multi-worker self-hosted hosts** (one systemd
`edamame_posture.service` for several `actions-runner*` workers), a
device-id-only mismatch must not restart the daemon when Hub user/domain
already match. `edamame_posture/install.sh` soft-matches that case and
reuses the connected unit so concurrent jobs do not thrash each other.
See `edamame_app/CICD.md` ("Self-Hosted Linux: Shared Posture Daemon")
and `self_hosted/linux/README.md`.
