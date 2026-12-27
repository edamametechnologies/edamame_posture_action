#!/bin/bash

# Auto-Whitelist Lifecycle Test
# =============================
# Dispatches .github/workflows/test_auto_whitelist_feature.yml once per
# iteration, on real GitHub-hosted runners with a real posture daemon, and
# follows the state the action saves in the artifact between runs:
#
#   - every iteration must succeed (each one asserts its own outcome: a
#     learning run passes, an enforcing run fails on the gist fetch, reports it
#     and does not learn it);
#   - each iteration must start in the mode the previous one saved and carry
#     its iteration counter forward (the artifact round trip works and nothing
#     else feeds it);
#   - the test passes only once an enforcing iteration has run and succeeded.
#
# It reads the action's own record (auto_whitelist_verdict.json in the
# artifact) with jq; nothing is inferred from log lines.
#
# Each run of this test learns its own pool: the pool's name carries the run
# id and attempt of this test. An iteration keeps running when the test that
# dispatched it is cancelled, and it uploads into its pool after the next
# test's cleanup; under one pool name shared by every run, the next test's
# first iteration then started from that state ("the saved state says
# iteration 2").
#
# With GITHUB_STEP_SUMMARY set, the job summary lists the iterations and, for
# the enforcing iteration, why it enforced (stable or max_iterations) and the
# sessions outside the whitelist other than the gist fetch. The summary
# reports; it decides nothing.

set -eo pipefail

# jq.exe on Windows ends lines with CR LF: strip the CR so values compare
# equal on every OS (the logic test runs this script there). pipefail keeps
# jq's exit status.
jq() { command jq "$@" | tr -d '\r'; }

REPO="${GITHUB_REPOSITORY:-$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null)}"
WORKFLOW_FILE=".github/workflows/test_auto_whitelist_feature.yml"
BRANCH="${GITHUB_REF_NAME:-$(git branch --show-current 2>/dev/null || echo "main")}"
# This run's pool, passed to every iteration (input `pool`, which the feature
# workflow accepts only in letters, digits, ".", "_" and "-"): any other
# character of the branch name (an artifact name holds no "/") becomes "-".
RUN_TAG="${GITHUB_RUN_ID:-local-$(date -u +%Y%m%d%H%M%S)}-${GITHUB_RUN_ATTEMPT:-1}"
POOL="test-auto-whitelist-feature-$(printf '%s' "$BRANCH" | tr -c 'A-Za-z0-9._-' '-')-$RUN_TAG"
# The action appends the runner OS and architecture (ubuntu-latest: linux-x64).
ARTIFACT_NAME="$POOL-linux-x64"
# The names earlier versions of this test used, one pool for every run.
LEGACY_ARTIFACT_NAMES=("test-auto-whitelist-feature-$BRANCH-linux-x64" "test-auto-whitelist-feature-$BRANCH" "test-auto-whitelist-feature-state-$BRANCH")
# The workflow enforces after 2 consecutive clean runs or 6 learning runs, so
# the 7th iteration enforces at the latest.
MAX_ITERATIONS=9
RESULTS_DIR="${AW_TEST_RESULTS_DIR:-/tmp/auto_whitelist_test_results}"

# The gist fetch the enforcing iteration makes (CVE-2025-30066), read as the
# iteration's own assertion reads it.
GIST_FETCH='(.dst_domain // "") | ascii_downcase | endswith("gist.githubusercontent.com")'
# Rows of the summary's table of other sessions; the rest are counted.
OTHERS_SHOWN_MAX=50

FAIL_MESSAGE=""
PASSED=false
ROWS=()
ENFORCING_VERDICT=""

log_header() {
    echo ""
    echo "========================================================================"
    echo "  $1"
    echo "========================================================================"
}

# artifact_ids NAME: the ids of this repository's artifacts named exactly
# NAME. The name is encoded in the query, and the answer is filtered on it
# again: a name the query would not carry as it is (a "#" or "&" in a branch
# name) must not widen what is deleted.
artifact_ids() {
    local encoded answer
    encoded=$(jq -rn --arg v "$1" '$v | @uri') || return 1
    answer=$(gh api --paginate "repos/$REPO/actions/artifacts?name=$encoded&per_page=100") || return 1
    printf '%s\n' "$answer" | jq -r --arg name "$1" '.artifacts[]? | select(.name == $name) | .id'
}

fail() {
    FAIL_MESSAGE="$1"
    echo "❌ $1"
    exit 1
}

# others_than_gist VERDICT: the sessions outside the whitelist in VERDICT
# other than the gist fetch, as a JSON array.
others_than_gist() {
    jq -c "[.non_conforming[]? | select(($GIST_FETCH) | not)]" "$1"
}

# enforcement_reason VERDICT: why the enforcing iteration enforced.
enforcement_reason() {
    case "$(jq -r '.start_reason' "$1")" in
        stable) echo "stable: $(jq -r '.stable_count' "$1") consecutive learning runs saw nothing new" ;;
        max_iterations) echo "max_iterations: the learning budget ran out before the whitelist settled" ;;
        *) jq -r '.start_reason' "$1" ;;
    esac
}

# The job summary, written once when the test ends, whatever ended it (the
# EXIT trap below calls it).
# shellcheck disable=SC2329
write_summary() {
    local out="${GITHUB_STEP_SUMMARY:-}" others count
    [[ -n "$out" ]] || return 0
    {
        if [[ "$PASSED" == "true" ]]; then
            echo "### Auto-whitelist lifecycle: passed"
        else
            echo "### Auto-whitelist lifecycle: FAILED"
            echo ""
            echo "${FAIL_MESSAGE:-The test stopped before it reached a result.}"
        fi
        echo ""
        echo "Pool \`$ARTIFACT_NAME\`, branch \`$BRANCH\`."
        echo ""
        if ((${#ROWS[@]} > 0)); then
            echo "| Iteration | Run | Conclusion | Started | Verdict | Outside | Learned | Endpoints |"
            echo "|---|---|---|---|---|---|---|---|"
            printf '%s\n' "${ROWS[@]}"
            echo ""
        fi
        if [[ -n "$ENFORCING_VERDICT" && -f "$ENFORCING_VERDICT" ]]; then
            echo "Enforcement started: **$(enforcement_reason "$ENFORCING_VERDICT")**."
            echo ""
            others=$(others_than_gist "$ENFORCING_VERDICT")
            count=$(jq 'length' <<< "$others")
            if ((count == 0)); then
                echo "Outside the whitelist in the enforcing run, other than the gist fetch: none."
            else
                echo "Outside the whitelist in the enforcing run, other than the gist fetch: **$count**."
                echo ""
                echo "| Protocol | Destination | Address | Process | Network |"
                echo "|---|---|---|---|---|"
                jq -r --argjson max "$OTHERS_SHOWN_MAX" '.[:$max][] | "| \(.protocol // "?") | \(.dst_domain // "(no name)") | \(.dst_ip // "?"):\(.dst_port // "?") | \(.process // "?") | AS\(.as_number // "?") \(.as_owner // "") |"' <<< "$others"
                if ((count > OTHERS_SHOWN_MAX)); then
                    echo ""
                    echo "... and $((count - OTHERS_SHOWN_MAX)) more (auto_whitelist_verdict.json in the test results)."
                fi
            fi
        fi
    } >> "$out"
}
trap 'write_summary || true' EXIT

command -v gh >/dev/null 2>&1 || fail "gh CLI is not installed"
command -v jq >/dev/null 2>&1 || fail "jq is not installed"
gh auth status >/dev/null 2>&1 || fail "Not authenticated with gh CLI"

log_header "AUTO-WHITELIST LIFECYCLE TEST"
echo "  Repository: $REPO"
echo "  Branch:     $BRANCH"
echo "  Pool:       $POOL"
echo "  Artifact:   $ARTIFACT_NAME"
echo "  Max runs:   $MAX_ITERATIONS"

# ---------------------------------------------------------------------------
# PHASE 1: clean slate
# ---------------------------------------------------------------------------
log_header "PHASE 1: Cleanup"
for name in "$ARTIFACT_NAME" "${LEGACY_ARTIFACT_NAMES[@]}"; do
    ids=$(artifact_ids "$name") || fail "Could not list artifacts named $name"
    for id in $ids; do
        gh api -X DELETE "repos/$REPO/actions/artifacts/$id" >/dev/null || fail "Could not delete artifact $id ($name)"
        echo "  deleted artifact $id ($name)"
    done
done

# ---------------------------------------------------------------------------
# PHASE 2: iterations
# ---------------------------------------------------------------------------
log_header "PHASE 2: Lifecycle"

rm -rf "$RESULTS_DIR"
mkdir -p "$RESULTS_DIR"
SUMMARY=()
PREVIOUS_NEXT_MODE="learning"
ENFORCEMENT_VERIFIED=false
ENFORCEMENT_REASON=""

for i in $(seq 1 "$MAX_ITERATIONS"); do
    echo ""
    echo "------------------------------------------------------------------------"
    echo "  ITERATION $i / $MAX_ITERATIONS"
    echo "------------------------------------------------------------------------"

    LATEST_RUN_BEFORE=$(gh run list --workflow="$WORKFLOW_FILE" --repo "$REPO" --branch "$BRANCH" --limit 1 --json databaseId --jq '.[0].databaseId // ""')
    gh workflow run "$WORKFLOW_FILE" --repo "$REPO" --ref "$BRANCH" --field "iteration=$i" --field "pool=$POOL" >/dev/null ||
        fail "Failed to dispatch iteration $i"

    RUN_ID=""
    for _ in $(seq 1 30); do
        sleep 4
        CURRENT_RUN=$(gh run list --workflow="$WORKFLOW_FILE" --repo "$REPO" --branch "$BRANCH" --limit 1 --json databaseId --jq '.[0].databaseId // ""' || true)
        if [[ -n "$CURRENT_RUN" && "$CURRENT_RUN" != "$LATEST_RUN_BEFORE" ]]; then
            RUN_ID="$CURRENT_RUN"
            break
        fi
    done
    [[ -n "$RUN_ID" ]] || fail "Iteration $i: the dispatched run did not appear"
    echo "  run: https://github.com/$REPO/actions/runs/$RUN_ID"

    while true; do
        STATUS=$(gh run view "$RUN_ID" --repo "$REPO" --json status --jq .status || echo "unknown")
        [[ "$STATUS" == "completed" ]] && break
        sleep 20
    done
    CONCLUSION=$(gh run view "$RUN_ID" --repo "$REPO" --json conclusion --jq .conclusion)
    echo "  conclusion: $CONCLUSION"

    DIR="$RESULTS_DIR/iteration_$i"
    mkdir -p "$DIR"
    if ! gh run download "$RUN_ID" --repo "$REPO" --name "$ARTIFACT_NAME" --dir "$DIR"; then
        fail "Iteration $i: run $RUN_ID uploaded no $ARTIFACT_NAME artifact"
    fi
    VERDICT="$DIR/auto_whitelist_verdict.json"
    [[ -f "$VERDICT" ]] || fail "Iteration $i: the artifact has no auto_whitelist_verdict.json"
    jq '{start_mode, start_reason, verdict, evaluated, non_conforming: (.non_conforming | length), added: (.added | length), iteration, stable_count, next_mode, next_reason, endpoints}' "$VERDICT"

    START_MODE=$(jq -r '.start_mode' "$VERDICT")
    ITERATION=$(jq -r '.iteration' "$VERDICT")
    SUMMARY+=("#$i run $RUN_ID: $CONCLUSION, started $START_MODE ($(jq -r '.start_reason' "$VERDICT")), verdict $(jq -r '.verdict' "$VERDICT"), $(jq '.non_conforming | length' "$VERDICT") outside, +$(jq '.added | length' "$VERDICT") learned, $(jq -r '.endpoints' "$VERDICT") endpoints")
    ROWS+=("| $i | [$RUN_ID](https://github.com/$REPO/actions/runs/$RUN_ID) | $CONCLUSION | $START_MODE ($(jq -r '.start_reason' "$VERDICT")) | $(jq -r '.verdict' "$VERDICT") | $(jq '.non_conforming | length' "$VERDICT") | +$(jq '.added | length' "$VERDICT") | $(jq -r '.endpoints' "$VERDICT") |")
    # The enforcing iteration's record, for the summary, before its
    # assertions: a failed enforcing run is reported too.
    if [[ "$START_MODE" == "enforcing" ]]; then
        ENFORCING_VERDICT="$VERDICT"
    fi

    [[ "$CONCLUSION" == "success" ]] || fail "Iteration $i failed its own assertions (run $RUN_ID)"
    [[ "$ITERATION" == "$i" ]] ||
        fail "Iteration $i: the saved state says iteration $ITERATION; the state chain was broken or fed from elsewhere"
    [[ "$START_MODE" == "$PREVIOUS_NEXT_MODE" ]] ||
        fail "Iteration $i started $START_MODE, but iteration $((i - 1)) saved $PREVIOUS_NEXT_MODE for it"

    if [[ "$START_MODE" == "enforcing" ]]; then
        ENFORCEMENT_VERIFIED=true
        ENFORCEMENT_REASON=$(jq -r '.start_reason' "$VERDICT")
        break
    fi
    PREVIOUS_NEXT_MODE=$(jq -r '.next_mode' "$VERDICT")
    sleep 10
done

# ---------------------------------------------------------------------------
# PHASE 3: results
# ---------------------------------------------------------------------------
log_header "PHASE 3: Results"
printf '  %s\n' "${SUMMARY[@]}"
echo ""
if [[ -n "$ENFORCING_VERDICT" ]]; then
    echo "  Enforcement started: $(enforcement_reason "$ENFORCING_VERDICT")"
    echo "  Outside the whitelist in the enforcing run, other than the gist fetch: $(others_than_gist "$ENFORCING_VERDICT" | jq 'length')"
    others_than_gist "$ENFORCING_VERDICT" | jq -r '.[] | "    \(.protocol // "?") \(.dst_domain // "(no name)") \(.dst_ip // "?"):\(.dst_port // "?") process=\(.process // "?") AS\(.as_number // "?") \(.as_owner // "")"'
    echo ""
fi

if [[ "$ENFORCEMENT_VERIFIED" == "true" ]]; then
    PASSED=true
    echo "✅ TEST PASSED: learning, then an enforcing run (${ENFORCEMENT_REASON}) that failed on the gist fetch, reported it and did not learn it."
    if [[ "$ENFORCEMENT_REASON" == "max_iterations" ]]; then
        echo "   Note: the whitelist was enforced because the learning budget ran out, not because runs came out clean: hosted-runner traffic kept adding endpoints."
    fi
    # This run's pool is read by no later run, and its files are in the
    # results uploaded beside this test: remove its artifacts, best effort.
    if ids=$(artifact_ids "$ARTIFACT_NAME"); then
        for id in $ids; do
            gh api -X DELETE "repos/$REPO/actions/artifacts/$id" >/dev/null || echo "  could not delete artifact $id ($ARTIFACT_NAME); it expires on its own"
        done
    else
        echo "  could not list the artifacts named $ARTIFACT_NAME; they expire on their own"
    fi
    exit 0
fi
fail "No enforcing iteration within $MAX_ITERATIONS runs"
