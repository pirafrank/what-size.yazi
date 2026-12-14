#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(realpath -- "$(dirname -- "${BASH_SOURCE[0]}")")"
ITERATIONS="${ITERATIONS:-100}"
PARALLEL="${PARALLEL:-1}"
RESULTS_DIR="${RESULTS_DIR:-stress-results}"
OVERALL_TIMEOUT="${OVERALL_TIMEOUT:-1800}"

mkdir -p "$RESULTS_DIR"
summary_file="$RESULTS_DIR/summary.tsv"
printf 'attempt\tstatus\texit_code\tduration_s\tcategory\tphase\n' > "$summary_file"

start_all="$SECONDS"
failures=0

run_one() {
    local idx="$1"
    local log_file="$RESULTS_DIR/attempt-$idx.log"
    local root
    root="$(mktemp -d "${RUNNER_TEMP:-/tmp}/what-size-stress-${idx}-XXXXXX")"
    local t0="$SECONDS"
    local rc=0

    set +e
    TEST_ROOT="$root" "$SCRIPT_DIR/run.sh" > "$log_file" 2>&1
    rc=$?
    set -e

    local dur=$((SECONDS - t0))
    local cat="none"
    local phase="completed"
    if [[ -f "$root/diagnostics/result.json" ]] && command -v jq >/dev/null 2>&1; then
        cat="$(jq -r '.category // "unknown"' "$root/diagnostics/result.json" 2>/dev/null || echo unknown)"
        phase="$(jq -r '.phase // "unknown"' "$root/diagnostics/result.json" 2>/dev/null || echo unknown)"
    fi

    if [[ "$rc" -eq 0 ]]; then
        rm -rf "$root"
        printf '%s\tPASS\t0\t%s\t%s\t%s\n' "$idx" "$dur" "$cat" "$phase" >> "$summary_file"
        printf '%s PASS (%ss)\n' "$idx" "$dur"
        return 0
    else
        printf '%s\tFAIL\t%s\t%s\t%s\t%s\n' "$idx" "$rc" "$dur" "$cat" "$phase" >> "$summary_file"
        printf '%s FAIL (exit=%s, %ss, category=%s, phase=%s, root=%s)\n' \
            "$idx" "$rc" "$dur" "$cat" "$phase" "$root"
        return 1
    fi
}

if (( PARALLEL <= 1 )); then
    for i in $(seq 1 "$ITERATIONS"); do
        if (( SECONDS - start_all >= OVERALL_TIMEOUT )); then
            echo "Overall timeout (${OVERALL_TIMEOUT}s) reached at attempt $i" >&2
            failures=$((failures + 1))
            break
        fi
        if ! run_one "$i"; then
            failures=$((failures + 1))
        fi
    done
else
    pids=()
    for i in $(seq 1 "$ITERATIONS"); do
        if (( SECONDS - start_all >= OVERALL_TIMEOUT )); then
            echo "Overall timeout (${OVERALL_TIMEOUT}s) reached at attempt $i" >&2
            failures=$((failures + 1))
            break
        fi
        run_one "$i" &
        pids+=($!)
        if (( ${#pids[@]} >= PARALLEL )); then
            for pid in "${pids[@]}"; do
                if ! wait "$pid"; then
                    failures=$((failures + 1))
                fi
            done
            pids=()
        fi
    done
    for pid in "${pids[@]}"; do
        if ! wait "$pid"; then
            failures=$((failures + 1))
        fi
    done
fi

printf 'Failures: %s/%s (elapsed %ss)\n' "$failures" "$ITERATIONS" "$((SECONDS - start_all))"
(( failures == 0 ))
