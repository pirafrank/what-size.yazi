#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(realpath -- "$(dirname -- "${BASH_SOURCE[0]}")")"
BASE_TEST_ROOT="${TEST_ROOT:-${RUNNER_TEMP:-/tmp}/what-size-e2e-${YAZI_VERSION:-path}-run${GITHUB_RUN_ID:-local}-att${GITHUB_RUN_ATTEMPT:-1}-$$}"
mkdir -p "$BASE_TEST_ROOT"

FINAL_RESULT_JSON="$BASE_TEST_ROOT/final-result.json"

write_final_result() {
    local outcome="$1"
    local category="$2"
    local phase="$3"
    local reason="$4"
    local flaky="$5"
    local confirmed="$6"
    local attempts="$7"
    local exit_status="$8"
    local try1_dir="$9"
    local try2_dir="${10:-}"

    local res_ver="unknown"
    local res_build="unknown"
    local commit_sha="${GITHUB_SHA:-local}"
    if [[ -f "$try1_dir/diagnostics/result.json" ]] && command -v jq >/dev/null 2>&1; then
        res_ver="$(jq -r '.yazi_resolved_version // "unknown"' "$try1_dir/diagnostics/result.json" 2>/dev/null || echo unknown)"
        res_build="$(jq -r '.yazi_build // "unknown"' "$try1_dir/diagnostics/result.json" 2>/dev/null || echo unknown)"
        commit_sha="$(jq -r '.what_size_commit // "local"' "$try1_dir/diagnostics/result.json" 2>/dev/null || echo local)"
    fi

    if command -v jq >/dev/null 2>&1; then
        jq -n \
            --arg outcome "$outcome" \
            --arg category "$category" \
            --arg phase "$phase" \
            --arg reason "$reason" \
            --argjson flaky "$flaky" \
            --argjson confirmed "$confirmed" \
            --argjson attempts "$attempts" \
            --argjson exit_status "$exit_status" \
            --arg attempt "${GITHUB_RUN_ATTEMPT:-1}" \
            --arg req_ver "${YAZI_VERSION:-path}" \
            --arg res_ver "$res_ver" \
            --arg res_build "$res_build" \
            --arg commit "$commit_sha" \
            --arg try1_dir "$try1_dir" \
            --arg try2_dir "$try2_dir" \
            '{
                schema_version: 1,
                outcome: $outcome,
                category: $category,
                phase: $phase,
                reason: $reason,
                flaky: $flaky,
                confirmed_regression: $confirmed,
                attempts: $attempts,
                exit_status: $exit_status,
                run_attempt: ($attempt | tonumber? // 1),
                yazi_requested_version: $req_ver,
                yazi_resolved_version: $res_ver,
                yazi_build: $res_build,
                what_size_commit: $commit,
                attempt_roots: (if $try2_dir == "" then [$try1_dir] else [$try1_dir, $try2_dir] end)
            }' > "$FINAL_RESULT_JSON"
    else
        printf '{"schema_version":1,"outcome":"%s","category":"%s","phase":"%s","flaky":%s,"confirmed_regression":%s,"attempts":%d,"exit_status":%d}\n' \
            "$outcome" "$category" "$phase" "$flaky" "$confirmed" "$attempts" "$exit_status" \
            > "$FINAL_RESULT_JSON"
    fi

    if [[ -n "${GITHUB_ENV:-}" ]]; then
        printf 'FINAL_RESULT_JSON=%s\n' "$FINAL_RESULT_JSON" >> "$GITHUB_ENV"
    fi
    if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
        printf 'final_result_json=%s\n' "$FINAL_RESULT_JSON" >> "$GITHUB_OUTPUT"
    fi
}

read_attempt_field() {
    local result_file="$1"
    local field="$2"
    local default_val="$3"
    if [[ -f "$result_file" ]] && command -v jq >/dev/null 2>&1; then
        jq -r --arg d "$default_val" ".$field // \$d" "$result_file" 2>/dev/null || echo "$default_val"
    else
        echo "$default_val"
    fi
}

TRY1_ROOT="$BASE_TEST_ROOT/try1"
set +e
TEST_ROOT="$TRY1_ROOT" HARNESS_ATTEMPT=1 "$SCRIPT_DIR/run.sh"
exit1=$?
set -e

if [[ "$exit1" -eq 0 ]]; then
    write_final_result "pass" "none" "completed" "" "false" "false" 1 0 "$TRY1_ROOT"
    exit 0
fi

res1="$TRY1_ROOT/diagnostics/result.json"
cat1="$(read_attempt_field "$res1" category unknown)"
phase1="$(read_attempt_field "$res1" phase unknown)"
reason1="$(read_attempt_field "$res1" reason "Attempt 1 failed (exit=$exit1)")"

# Permanent validation/infrastructure errors are not retried here.
case "$cat1" in
    startup_inconclusive|functional_candidate|harness|unknown)
        ;;
    *)
        write_final_result "fail" "$cat1" "$phase1" "$reason1" "false" "false" 1 "$exit1" "$TRY1_ROOT"
        exit "$exit1"
        ;;
esac

echo "Attempt 1 failed (category=$cat1, phase=$phase1); running confirmation attempt 2..." >&2

TRY2_ROOT="$BASE_TEST_ROOT/try2"
set +e
TEST_ROOT="$TRY2_ROOT" HARNESS_ATTEMPT=2 "$SCRIPT_DIR/run.sh"
exit2=$?
set -e

if [[ "$exit2" -eq 0 ]]; then
    # Pass following a fail is classified as flaky/inconclusive and kept non-green.
    write_final_result "flaky" "$cat1" "$phase1" "Flaky: attempt 1 failed ($reason1) and attempt 2 passed" "true" "false" 2 1 "$TRY1_ROOT" "$TRY2_ROOT"
    echo "Confirmation attempt 2 passed after attempt 1 failure; classifying run as flaky/inconclusive." >&2
    exit 1
fi

res2="$TRY2_ROOT/diagnostics/result.json"
cat2="$(read_attempt_field "$res2" category unknown)"
phase2="$(read_attempt_field "$res2" phase unknown)"

final_category="$cat1"
confirmed="false"
if [[ "$cat1" == "functional_candidate" && "$cat2" == "functional_candidate" && "$phase1" == "$phase2" ]]; then
    final_category="functional_confirmed"
    confirmed="true"
fi

write_final_result "fail" "$final_category" "$phase1" "$reason1" "false" "$confirmed" 2 "$exit2" "$TRY1_ROOT" "$TRY2_ROOT"
exit "$exit2"
