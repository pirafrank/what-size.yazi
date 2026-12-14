#!/usr/bin/env bash
set -Eeuo pipefail

: "${TEST_ROOT:?TEST_ROOT is required}"
: "${YAZI_VERSION:?YAZI_VERSION is required}"

should_package=false
if [[ -f "$TEST_ROOT/diagnostics/failed" ]]; then
    should_package=true
elif [[ "${HARNESS_OUTCOME:-}" == failure || "${FORCE_PACKAGE:-false}" == true ]]; then
    should_package=true
elif [[ -f "$TEST_ROOT/diagnostics/result.json" ]]; then
    if command -v jq >/dev/null 2>&1; then
        outcome="$(jq -r '.outcome // empty' "$TEST_ROOT/diagnostics/result.json" 2>/dev/null || true)"
        if [[ "$outcome" == fail || "$outcome" == flaky ]]; then
            should_package=true
        fi
    fi
fi

[[ "$should_package" == true ]] || exit 0

mkdir -p "$TEST_ROOT/diagnostics"

if [[ ! -f "$TEST_ROOT/diagnostics/result.json" ]]; then
    scenario="$(cat "$TEST_ROOT/diagnostics/failed-scenario" 2>/dev/null || echo unknown)"
    if command -v jq >/dev/null 2>&1; then
        jq -n \
            --arg phase "$scenario" \
            --arg category "unknown" \
            --arg reason "Harness failed before writing result.json" \
            --arg attempt "${GITHUB_RUN_ATTEMPT:-1}" \
            --arg harness_attempt "${HARNESS_ATTEMPT:-1}" \
            --arg req_ver "${YAZI_VERSION:-path}" \
            '{
                schema_version: 1,
                outcome: "fail",
                phase: $phase,
                category: $category,
                reason: $reason,
                exit_status: 1,
                attempt: ($attempt | tonumber? // 1),
                harness_attempt: ($harness_attempt | tonumber? // 1),
                yazi_requested_version: $req_ver,
                diagnostics_incomplete: true
            }' > "$TEST_ROOT/diagnostics/result.json"
    else
        printf '{"schema_version":1,"outcome":"fail","phase":"unknown","category":"unknown","reason":"Harness failed before writing result.json","exit_status":1,"diagnostics_incomplete":true}\n' \
            > "$TEST_ROOT/diagnostics/result.json"
    fi
fi

if [[ -f "$TEST_ROOT/diagnostics/failed-scenario" ]]; then
    scenario="$(cat "$TEST_ROOT/diagnostics/failed-scenario" 2>/dev/null || echo unknown)"
    if [[ -f "$TEST_ROOT/diagnostics/metadata.txt" ]] && ! grep -q '^failed_scenario=' "$TEST_ROOT/diagnostics/metadata.txt" 2>/dev/null; then
        printf 'failed_scenario=%s\n' "$scenario" >> "$TEST_ROOT/diagnostics/metadata.txt"
    fi
fi

dest_dir="${GITHUB_WORKSPACE:-$(pwd)}"
safe_version="$(printf '%s' "$YAZI_VERSION" | tr -c 'A-Za-z0-9._-' '_')"
run_id="$(printf '%s' "${GITHUB_RUN_ID:-local}" | tr -c 'A-Za-z0-9._-' '_')"
attempt="$(printf '%s' "${GITHUB_RUN_ATTEMPT:-1}" | tr -c 'A-Za-z0-9._-' '_')"
harness_attempt="$(printf '%s' "${HARNESS_ATTEMPT:-1}" | tr -c 'A-Za-z0-9._-' '_')"

artifact_name="what-size-yazi-${safe_version}-run${run_id}-att${attempt}-try${harness_attempt}-diagnostics"
archive="${artifact_name}.tar.gz"

# Keep the failure payload self-contained: one archive with all evidence from
# the failed compatibility attempt.
tar -czf "$dest_dir/$archive" -C "$TEST_ROOT" diagnostics

if [[ -n "${GITHUB_ENV:-}" ]]; then
    {
        printf 'DIAGNOSTIC_ARCHIVE=%s\n' "$dest_dir/$archive"
        printf 'DIAGNOSTIC_ARTIFACT_NAME=%s\n' "$artifact_name"
    } >> "$GITHUB_ENV"
fi

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    {
        printf 'archive=%s\n' "$dest_dir/$archive"
        printf 'artifact_name=%s\n' "$artifact_name"
    } >> "$GITHUB_OUTPUT"
fi
