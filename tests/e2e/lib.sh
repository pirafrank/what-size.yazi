#!/usr/bin/env bash
# shellcheck disable=SC2034
set -Eeuo pipefail

tmux_cmd() {
    tmux -L "$TMUX_SOCKET" -f "$TMUX_CONF" "$@"
}

capture_screen() {
    tmux_cmd capture-pane -t "$SESSION" -p -J
}

save_screen() {
    local name="$1"
    local screen
    screen="$(capture_screen)"
    printf '%s\n' "$screen" > "$TEST_ROOT/diagnostics/screens/$name"
}

query_pane_status() {
    tmux_cmd list-panes -t "$SESSION" -F '#{pane_dead} #{pane_dead_status}' 2>/dev/null | head -n1
}

# Returns:
#   0 -> pane is alive
#   1 -> pane is dead (remain-on-exit kept it; LAST_PANE_EXIT_STATUS is set)
#   2 -> session or pane is missing
check_pane_alive() {
    LAST_PANE_STATE=""
    LAST_PANE_EXIT_STATUS=""

    if ! tmux_cmd has-session -t "$SESSION" 2>/dev/null; then
        LAST_PANE_STATE="missing"
        return 2
    fi

    local status_line pane_dead pane_exit
    status_line="$(query_pane_status || true)"
    if [[ -z "$status_line" ]]; then
        LAST_PANE_STATE="missing"
        return 2
    fi

    read -r pane_dead pane_exit <<< "$status_line"
    if [[ "$pane_dead" == "1" ]]; then
        LAST_PANE_STATE="dead"
        LAST_PANE_EXIT_STATUS="${pane_exit:-unknown}"
        return 1
    fi

    LAST_PANE_STATE="alive"
    return 0
}

_wait_for_screen_state() {
    local mode="$1"
    local text="$2"
    local timeout="${3:-15}"
    local interval="${4:-0.2}"

    if [[ "$mode" != "present" && "$mode" != "absent" ]]; then
        FAILURE_CATEGORY="harness"
        FAILURE_REASON="Invalid screen wait mode: $mode"
        echo "$FAILURE_REASON" >&2
        return 2
    fi

    LAST_SCREEN=""
    LAST_CAPTURE_ERR=""
    LAST_POLL_ERROR=""

    local deadline=$((SECONDS + timeout))
    local screen=""
    local err_file="$TEST_ROOT/diagnostics/capture-error.tmp"

    while (( SECONDS < deadline )); do
        if ! check_pane_alive; then
            LAST_POLL_ERROR="pane_${LAST_PANE_STATE}"
            if [[ "$LAST_PANE_STATE" == "dead" ]]; then
                capture_screen > "$TEST_ROOT/diagnostics/screens/99-pane-dead.txt" 2>/dev/null || true
                LAST_SCREEN="$(cat "$TEST_ROOT/diagnostics/screens/99-pane-dead.txt" 2>/dev/null || true)"
                if [[ "${CURRENT_PHASE:-}" == "startup_readiness" ]]; then
                    FAILURE_CATEGORY="startup_inconclusive"
                else
                    FAILURE_CATEGORY="${FAILURE_CATEGORY:-functional_candidate}"
                fi
                FAILURE_REASON="Pane died unexpectedly (exit_status=${LAST_PANE_EXIT_STATUS:-unknown}) while waiting for screen text ($mode): $text"
            else
                FAILURE_CATEGORY="harness"
                FAILURE_REASON="Tmux session or pane disappeared unexpectedly while waiting for screen text ($mode): $text"
            fi
            echo "$FAILURE_REASON" >&2
            return 1
        fi

        if ! screen="$(capture_screen 2>"$err_file")"; then
            local cap_status=$?
            LAST_CAPTURE_ERR="$(cat "$err_file" 2>/dev/null || true)"
            rm -f "$err_file"
            LAST_POLL_ERROR="capture_error"
            FAILURE_CATEGORY="harness"
            FAILURE_REASON="tmux capture-pane failed (exit=$cap_status): ${LAST_CAPTURE_ERR:-no stderr}"
            echo "$FAILURE_REASON" >&2
            return 1
        fi
        rm -f "$err_file"
        LAST_SCREEN="$screen"

        local matched=false
        if [[ "$screen" == *"$text"* ]]; then
            matched=true
        fi

        if [[ ( "$mode" == "present" && "$matched" == true ) || ( "$mode" == "absent" && "$matched" == false ) ]]; then
            if ! check_pane_alive; then
                LAST_POLL_ERROR="pane_${LAST_PANE_STATE}"
                FAILURE_CATEGORY="harness"
                FAILURE_REASON="Pane died or disappeared immediately after screen match ($mode): $text"
                echo "$FAILURE_REASON" >&2
                return 1
            fi
            return 0
        fi

        sleep "$interval"
    done

    LAST_POLL_ERROR="timeout"
    if [[ "$mode" == "present" ]]; then
        FAILURE_REASON="Timed out waiting for screen text: $text"
    else
        FAILURE_REASON="Timed out waiting for screen text to disappear: $text"
    fi
    echo "$FAILURE_REASON" >&2
    if [[ -n "$LAST_SCREEN" ]]; then
        printf '%s\n' "$LAST_SCREEN" >&2
    fi
    return 1
}

wait_for_screen() {
    _wait_for_screen_state present "$1" "${2:-${E2E_TIMEOUT:-15}}" "${3:-0.2}"
}

wait_until_absent() {
    _wait_for_screen_state absent "$1" "${2:-${E2E_TIMEOUT:-15}}" "${3:-0.2}"
}

wait_for_ipc() {
    local timeout="${1:-${E2E_TIMEOUT:-15}}"
    local interval="${2:-0.2}"
    local deadline=$((SECONDS + timeout))

    while (( SECONDS < deadline )); do
        if ! check_pane_alive; then
            if [[ "$LAST_PANE_STATE" == "dead" ]]; then
                FAILURE_CATEGORY="startup_inconclusive"
                FAILURE_REASON="Yazi exited (status=${LAST_PANE_EXIT_STATUS:-unknown}) before IPC became ready"
            else
                FAILURE_CATEGORY="harness"
                FAILURE_REASON="Tmux pane disappeared before IPC became ready"
            fi
            echo "$FAILURE_REASON" >&2
            return 1
        fi

        if "${YA_PATH:-ya}" emit-to "$CLIENT_ID" arrow 0 >/dev/null 2>&1; then
            return 0
        fi

        sleep "$interval"
    done

    FAILURE_CATEGORY="startup_inconclusive"
    FAILURE_REASON="Timed out waiting for Yazi IPC readiness (client_id=$CLIENT_ID)"
    echo "$FAILURE_REASON" >&2
    return 1
}

set_phase() {
    CURRENT_PHASE="$1"
    if [[ -n "${2:-}" ]]; then
        DEFAULT_PHASE_CATEGORY="$2"
    fi
    if [[ -d "${TEST_ROOT:-}/diagnostics" ]]; then
        printf '%s\n' "$CURRENT_PHASE" > "$TEST_ROOT/diagnostics/failed-scenario"
    fi
}

set_scenario() {
    set_phase "$@"
}

assert_session_alive() {
    check_pane_alive
}

emit() {
    "${YA_PATH:-ya}" emit-to "$CLIENT_ID" "$@"
}
