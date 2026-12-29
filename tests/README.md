# Tests

## Auto-whitelist lifecycle

- `test_auto_whitelist_feature.sh`: drives `.github/workflows/test_auto_whitelist_feature.yml` across multiple runs and checks artifact/state progression. Each run of it learns a pool of its own (`test-auto-whitelist-feature-<branch>-<run id>-<attempt>`, any character of the branch name other than a letter, a digit, `.`, `_` or `-` written `-`; the feature workflow refuses any other pool), and its job summary lists the iterations and, for the enforcing run, why it enforced and the sessions outside the whitelist other than the gist fetch.
- `test_auto_whitelist_logic.sh`: deterministic tests with stub `gh` and posture CLIs: `scripts/auto_whitelist.sh`, the action's steps that warn when a custom whitelist replaces a named one (`scripts/whitelist_replaced.sh`), the orchestrator above and the feature workflow's check of its pool.
- `test_auto_whitelist_runner.yml`: long-running runner-pool validation (see README **Artifact naming (runner pools)** for the recommended `auto_whitelist_artifact_name` convention in production workflows).

Production workflows should set `auto_whitelist_artifact_name` from the job's `runs-on` label (for example `edamame-auto-whitelist-${{ matrix.runs-on }}`), not the default single-repo bucket or `runner.os` alone. Details: [README — Automated Whitelist Lifecycle](../README.md#artifact-naming-runner-pools).

## Agent kill switch inputs

- `test_agent_kill_switch.sh`: deterministic tests of `agent_kill_switch_policy` and `agent_kill_switch_attacks`: `scripts/agent_kill_switch.sh` (each input alone, both, neither, a wrong value), and the lines of `action.yml` that call it, run as they are with a stub installer and a stub posture CLI: the first step, the options added to the installer's arguments and to the disconnected start's, and the refusal of an installer or a binary that does not have the options. No daemon, no install, no network; it runs with `test_auto_whitelist_logic.yml`.

## Adversarial scenarios (CVE-style)

Source of truth:
- `adversarial_scenarios.json`: scenario definitions and expected outcomes (`learning` vs `enforcement`).

Local runner:
- `run_adversarial_lima.sh`: executes one scenario (or `all`) and writes evidence to the chosen output directory.

Stability runners:
- `run_adversarial_stability.sh`: repeated local runs (single machine) and a JSON summary.
- `run_adversarial_stability_lima.sh`: host-driven stability runner for a Lima VM.

Suite runner:
- `run_adversarial_suite_lima.sh`: runs a full scenario set against a Lima VM and writes a local summary.

Examples:

```bash
./tests/run_adversarial_lima.sh --scenario dns_over_https --mode enforcement

./tests/run_adversarial_stability_lima.sh \
  --vm edamame-posture-action \
  --iterations 3 \
  --min-pass-rate 95 \
  --max-unknown 0 \
  --scenarios dns_over_https,cdn_piggyback,process_masquerade
```

Evidence:
- `tests/artifacts/` is gitignored; scripts write structured summaries and per-scenario logs there by default.

