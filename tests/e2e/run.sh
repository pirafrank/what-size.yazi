#!/usr/bin/env bash
set -Eeuo pipefail

# Resolve the script directory without invoking a user-customized `pwd`
# function or alias. A newline in this value would corrupt every sourced path.
SCRIPT_DIR="$(realpath -- "$(dirname -- "${BASH_SOURCE[0]}")")"
ORIG_HOME="${HOME:-}"
ORIG_PATH="${PATH:-}"
export ORIG_HOME ORIG_PATH

YAZI_VERSION="${YAZI_VERSION:-}"
HARNESS_ATTEMPT="${HARNESS_ATTEMPT:-1}"
export YAZI_VERSION HARNESS_ATTEMPT

# GitHub Actions sets GITHUB_WORKSPACE to the repository root, but local runs may not have it.
GITHUB_WORKSPACE="${GITHUB_WORKSPACE:-$(git -C "$SCRIPT_DIR/../.." rev-parse --show-toplevel)}"
export GITHUB_WORKSPACE

TEST_ROOT="${TEST_ROOT:-${RUNNER_TEMP:-/tmp}/what-size-e2e-${YAZI_VERSION:-path}-run${GITHUB_RUN_ID:-local}-att${GITHUB_RUN_ATTEMPT:-1}-try${HARNESS_ATTEMPT}-$$}"
export TEST_ROOT

SESSION="what-size-e2e-${GITHUB_RUN_ID:-local}-att${GITHUB_RUN_ATTEMPT:-1}-try${HARNESS_ATTEMPT}-$$"
TMUX_SOCKET="what-size-e2e-${GITHUB_RUN_ID:-local}-att${GITHUB_RUN_ATTEMPT:-1}-try${HARNESS_ATTEMPT}-$$"
TMUX_CONF="$TEST_ROOT/tmux.conf"
export SESSION TMUX_SOCKET TMUX_CONF

# Yazi's --client-id is parsed as an unsigned 64-bit numeric DDS identifier.
CLIENT_ID="$(date +%s)$(( $$ % 100000 ))${HARNESS_ATTEMPT}"
if [[ ! "$CLIENT_ID" =~ ^[0-9]+$ ]]; then
    echo "Generated invalid CLIENT_ID: $CLIENT_ID" >&2
    exit 1
fi
export CLIENT_ID

CURRENT_PHASE="bootstrap"
DEFAULT_PHASE_CATEGORY="infrastructure"
FAILURE_CATEGORY=""
FAILURE_REASON=""
ERR_LINE=""
ERR_CMD=""
FINALIZED=0

mkdir -p \
    "$TEST_ROOT/diagnostics/screens" \
    "$TEST_ROOT/diagnostics/logs" \
    "$TEST_ROOT/fixture" \
    "$TEST_ROOT/runtime"
chmod 700 "$TEST_ROOT/runtime"

printf '%s\n' "$CURRENT_PHASE" > "$TEST_ROOT/diagnostics/failed-scenario"

# Record early metadata before risky operations.
{
    printf 'yazi_channel=%s\n' "$([[ "$YAZI_VERSION" == nightly ]] && echo nightly || echo stable)"
    printf 'yazi_requested_version=%s\n' "${YAZI_VERSION:-path}"
    printf 'what_size_commit=%s\n' "${GITHUB_SHA:-$(git -C "$GITHUB_WORKSPACE" rev-parse HEAD 2>/dev/null || echo local)}"
    printf 'github_run_id=%s\n' "${GITHUB_RUN_ID:-local}"
    printf 'github_run_attempt=%s\n' "${GITHUB_RUN_ATTEMPT:-1}"
    printf 'harness_attempt=%s\n' "$HARNESS_ATTEMPT"
    printf 'github_ref=%s\n' "${GITHUB_REF:-local}"
    printf 'github_run_url=%s\n' "${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-local}/actions/runs/${GITHUB_RUN_ID:-local}"
    printf 'tmux_socket=%s\n' "$TMUX_SOCKET"
    printf 'client_id=%s\n' "$CLIENT_ID"
} > "$TEST_ROOT/diagnostics/metadata.txt"

# Keep environment diagnostics intentionally small so secrets are not copied
# into the failure artifact.
{
    uname -a 2>/dev/null || echo "uname=unavailable"
    printf 'TERM=%s\nshell=%s\n' "${TERM:-xterm-256color}" "$BASH_VERSION"
    tmux -V 2>/dev/null || echo "tmux=unavailable"
    poof --version 2>&1 || echo "poof=unavailable"
} > "$TEST_ROOT/diagnostics/environment.txt"

cleanup_owned_resources() {
    if command -v tmux >/dev/null 2>&1 && [[ -f "$TMUX_CONF" ]]; then
        tmux -L "$TMUX_SOCKET" -f "$TMUX_CONF" kill-server 2>/dev/null || true
    fi
}

capture_failure_evidence() {
    if command -v tmux >/dev/null 2>&1 && [[ -f "$TMUX_CONF" ]]; then
        if tmux -L "$TMUX_SOCKET" -f "$TMUX_CONF" has-session -t "$SESSION" 2>/dev/null; then
            tmux -L "$TMUX_SOCKET" -f "$TMUX_CONF" capture-pane -t "$SESSION" -p -J \
                > "$TEST_ROOT/diagnostics/screens/99-failure.txt" 2>/dev/null || true
            tmux -L "$TMUX_SOCKET" -f "$TMUX_CONF" list-panes -t "$SESSION" -F \
                'pane_dead=#{pane_dead} exit_status=#{pane_dead_status} signal=#{pane_dead_signal} command=#{pane_current_command}' \
                > "$TEST_ROOT/diagnostics/pane-status.txt" 2>/dev/null || true
            if check_pane_alive >/dev/null 2>&1 && [[ -n "${YA_PATH:-}" ]]; then
                "${YA_PATH}" emit-to "$CLIENT_ID" tasks:show >/dev/null 2>&1 || true
                sleep 0.2
                "${YA_PATH}" emit-to "$CLIENT_ID" tasks:inspect >/dev/null 2>&1 || true
                sleep 0.2
                tmux -L "$TMUX_SOCKET" -f "$TMUX_CONF" capture-pane -t "$SESSION" -p -J \
                    > "$TEST_ROOT/diagnostics/screens/99-task-inspect.txt" 2>/dev/null || true
            fi
        fi
    fi

    local state_dir="${XDG_STATE_HOME:-$TEST_ROOT/home/.local/state}"
    local log=""
    if [[ -d "$state_dir" ]]; then
        log="$(find "$state_dir" -type f -path '*/yazi/*.log' -print -quit 2>/dev/null || true)"
    fi
    if [[ -n "$log" && -f "$log" ]]; then
        cp "$log" "$TEST_ROOT/diagnostics/logs/yazi.log" 2>/dev/null || true
    fi
}

write_result_json() {
    local outcome="$1"
    local category="$2"
    local reason="$3"
    local exit_status="$4"
    local commit_sha
    commit_sha="${GITHUB_SHA:-$(git -C "$GITHUB_WORKSPACE" rev-parse HEAD 2>/dev/null || echo local)}"

    if command -v jq >/dev/null 2>&1; then
        jq -n \
            --arg outcome "$outcome" \
            --arg phase "${CURRENT_PHASE:-unknown}" \
            --arg category "$category" \
            --arg reason "$reason" \
            --argjson exit_status "$exit_status" \
            --arg attempt "${GITHUB_RUN_ATTEMPT:-1}" \
            --arg harness_attempt "${HARNESS_ATTEMPT:-1}" \
            --arg req_ver "${YAZI_VERSION:-path}" \
            --arg res_ver "${RESOLVED_YAZI_VERSION:-unknown}" \
            --arg res_build "${RESOLVED_YAZI_BUILD:-unknown}" \
            --arg commit "$commit_sha" \
            --arg err_line "${ERR_LINE:-}" \
            --arg err_cmd "${ERR_CMD:-}" \
            '{
                schema_version: 1,
                outcome: $outcome,
                phase: $phase,
                category: $category,
                reason: $reason,
                exit_status: $exit_status,
                attempt: ($attempt | tonumber? // 1),
                harness_attempt: ($harness_attempt | tonumber? // 1),
                yazi_requested_version: $req_ver,
                yazi_resolved_version: $res_ver,
                yazi_build: $res_build,
                what_size_commit: $commit,
                error_line: (if $err_line == "" then null else $err_line end),
                error_command: (if $err_cmd == "" then null else $err_cmd end),
                evidence_paths: {
                    result: "result.json",
                    metadata: "metadata.txt",
                    environment: "environment.txt",
                    failure_screen: "screens/99-failure.txt",
                    pane_status: "pane-status.txt",
                    yazi_log: "logs/yazi.log"
                }
            }' > "$TEST_ROOT/diagnostics/result.json" 2>/dev/null || true
    else
        printf '{"schema_version":1,"outcome":"%s","phase":"%s","category":"%s","exit_status":%d}\n' \
            "$outcome" "${CURRENT_PHASE:-unknown}" "$category" "$exit_status" \
            > "$TEST_ROOT/diagnostics/result.json" 2>/dev/null || true
    fi
}

on_error() {
    local status=$?
    if [[ -z "$ERR_LINE" ]]; then
        ERR_LINE="${BASH_LINENO[0]:-}"
        ERR_CMD="${BASH_COMMAND:-}"
    fi
    return "$status"
}

on_signal() {
    local sig="$1"
    local code="$2"
    FAILURE_CATEGORY="${FAILURE_CATEGORY:-infrastructure}"
    FAILURE_REASON="Interrupted by signal $sig"
    exit "$code"
}

finalize() {
    local exit_status=$?
    trap - EXIT ERR INT TERM
    if [[ "${FINALIZED:-0}" == 1 ]]; then
        exit "$exit_status"
    fi
    FINALIZED=1
    set +e

    if [[ "$exit_status" -eq 0 ]]; then
        CURRENT_PHASE="completed"
        rm -f "$TEST_ROOT/diagnostics/failed" "$TEST_ROOT/diagnostics/failed-scenario"
        write_result_json "pass" "none" "" 0
        cleanup_owned_resources
        exit 0
    fi

    local category="${FAILURE_CATEGORY:-${DEFAULT_PHASE_CATEGORY:-unknown}}"
    local reason="${FAILURE_REASON:-Command failed (exit=$exit_status) in phase ${CURRENT_PHASE:-unknown}}"
    if [[ -n "$ERR_LINE" && -z "$FAILURE_REASON" ]]; then
        reason="$reason at line $ERR_LINE ($ERR_CMD)"
    fi

    printf '%s\n' "$exit_status" > "$TEST_ROOT/diagnostics/failed"
    printf '%s\n' "${CURRENT_PHASE:-unknown}" > "$TEST_ROOT/diagnostics/failed-scenario"
    capture_failure_evidence
    write_result_json "fail" "$category" "$reason" "$exit_status"
    cleanup_owned_resources
    exit "$exit_status"
}

trap on_error ERR
trap 'on_signal INT 130' INT
trap 'on_signal TERM 143' TERM
trap finalize EXIT

# Ensure poof is installed before switching HOME to the isolated test root.
# shellcheck disable=SC1091
source "$SCRIPT_DIR/ensure-poof.sh"

export HOME="$TEST_ROOT/home"
export XDG_CONFIG_HOME="$HOME/.config"
export XDG_STATE_HOME="$HOME/.local/state"
export XDG_CACHE_HOME="$HOME/.cache"
export XDG_RUNTIME_DIR="$TEST_ROOT/runtime"
export TERM="${TERM:-xterm-256color}"
export YAZI_LOG=debug

mkdir -p "$XDG_CONFIG_HOME/yazi/plugins/what-size.yazi"

# Phase 1: Binary validation
CURRENT_PHASE="binary_validation"
DEFAULT_PHASE_CATEGORY="binary_validation"
printf '%s\n' "$CURRENT_PHASE" > "$TEST_ROOT/diagnostics/failed-scenario"

if ! command -v tmux >/dev/null 2>&1; then
    FAILURE_CATEGORY="infrastructure"
    FAILURE_REASON="tmux is missing from PATH"
    echo "$FAILURE_REASON" >&2
    exit 1
fi

# shellcheck disable=SC1091
source "$SCRIPT_DIR/install-yazi.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib.sh"

# Phase 2: Fixture setup
set_phase fixture_setup harness

# Install the exact checkout under test. This prevents CI from accidentally
# loading a published plugin package instead of the source in this commit.
cp "$GITHUB_WORKSPACE/main.lua" "$XDG_CONFIG_HOME/yazi/plugins/what-size.yazi/main.lua"

# Enforce deterministic alphabetical sorting for fixture selection.
cat > "$XDG_CONFIG_HOME/yazi/yazi.toml" <<'EOF'
[mgr]
sort_by = "alphabetical"
sort_sensitive = true
sort_reverse = false
sort_dir_first = true
EOF

# Configure what-size with a unique status marker and add a read-only E2E state
# probe for hover and selection count synchronization.
cat > "$XDG_CONFIG_HOME/yazi/init.lua" <<'EOF'
require("what-size"):setup({
    priority = 400,
    LEFT = "[WHAT-SIZE:",
    RIGHT = "]",
})

if Status and type(Status.children_add) == "function" then
    Status:children_add(function()
        local hovered = cx and cx.active and cx.active.current and cx.active.current.hovered
        local hov_name = hovered and hovered.name or "none"
        local sel_count = cx and cx.active and cx.active.selected and #cx.active.selected or 0
        return ui.Span(string.format("[E2E:hov=%s;sel=%d]", hov_name, sel_count))
    end, 500, Status.RIGHT)
end
EOF

cp "$XDG_CONFIG_HOME/yazi/init.lua" "$TEST_ROOT/diagnostics/init.lua"
cp "$XDG_CONFIG_HOME/yazi/yazi.toml" "$TEST_ROOT/diagnostics/yazi.toml"

# Use two distinct file sizes so directory (12.00 KB) and selection (4.00 KB)
# totals are non-identical and stale status cannot satisfy subsequent checks.
head -c 4096 /dev/zero > "$TEST_ROOT/fixture/a-selected.dat"
head -c 8192 /dev/zero > "$TEST_ROOT/fixture/b-unselected.dat"

# Phase 3: Tmux setup
set_phase tmux_setup harness

cat > "$TMUX_CONF" <<'EOF'
set -g default-terminal "xterm-256color"
set -g remain-on-exit on
EOF

tmux_cmd new-session -d -s "$SESSION" -x 120 -y 40 "sleep 60"
tmux_cmd set-option -t "$SESSION" remain-on-exit on

printf -v yazi_launch_cmd '%q ' \
    env \
    "HOME=$HOME" \
    "XDG_CONFIG_HOME=$XDG_CONFIG_HOME" \
    "XDG_STATE_HOME=$XDG_STATE_HOME" \
    "XDG_CACHE_HOME=$XDG_CACHE_HOME" \
    "XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR" \
    "TERM=$TERM" \
    "YAZI_LOG=$YAZI_LOG" \
    "$YAZI_PATH" --client-id "$CLIENT_ID" "$TEST_ROOT/fixture"

tmux_cmd respawn-pane -k -t "$SESSION" "$yazi_launch_cmd"

# Phase 4: Startup and readiness
set_phase startup_readiness startup_inconclusive
wait_for_screen "a-selected.dat"
wait_for_screen "b-unselected.dat"
wait_for_ipc
save_screen 00-start.txt

# Phase 5: Directory calculation and status
set_phase directory_calculation functional_candidate
emit plugin what-size
wait_for_screen 'Current Dir: 12.00 KB'
save_screen 01-cwd-notification.txt

set_phase directory_status functional_candidate
wait_for_screen '[WHAT-SIZE:12.00 KB]'
save_screen 02-cwd-status.txt

# Phase 6: Explicit focus and selection synchronization
set_phase selection functional_candidate
emit reveal "$TEST_ROOT/fixture/a-selected.dat"
wait_for_screen '[E2E:hov=a-selected.dat;sel=0]'
emit toggle
wait_for_screen '[E2E:hov=a-selected.dat;sel=1]'

# Phase 7: Selected calculation and status
set_phase selected_calculation functional_candidate
emit plugin what-size
wait_for_screen 'Selected: 4.00 KB'
save_screen 03-selected-notification.txt

set_phase selected_status functional_candidate
wait_for_screen '[WHAT-SIZE:4.00 KB]'
save_screen 04-selected-status.txt

# Phase 8: Deselection
# Clipboard behavior depends on a desktop clipboard provider, which is not
# deterministic on headless CI runners.
set_phase deselection functional_candidate
emit toggle
wait_for_screen '[E2E:hov=a-selected.dat;sel=0]'
wait_until_absent '[WHAT-SIZE:4.00 KB]'
check_pane_alive
save_screen 05-after-deselect.txt

# Phase 9: Shutdown
set_phase shutdown harness
emit quit
shutdown_deadline=$((SECONDS + 15))

while check_pane_alive && (( SECONDS < shutdown_deadline )); do
    sleep 0.2
done

if [[ "$LAST_PANE_STATE" == "alive" ]]; then
    FAILURE_CATEGORY="harness"
    FAILURE_REASON="Yazi did not shut down cleanly within 15s"
    echo "$FAILURE_REASON" >&2
    exit 1
elif [[ "$LAST_PANE_STATE" == "missing" ]]; then
    FAILURE_CATEGORY="harness"
    FAILURE_REASON="Tmux session or pane disappeared unexpectedly during shutdown"
    echo "$FAILURE_REASON" >&2
    exit 1
fi

if [[ "${LAST_PANE_EXIT_STATUS:-}" == "unknown" ]]; then
    # tmux can report pane_dead=1 on PTY EOF slightly before SIGCHLD populates
    # pane_dead_status, or leave pane_dead_status empty in some environments.
    status_deadline=$((SECONDS + 1))
    while (( SECONDS < status_deadline )); do
        sleep 0.1
        check_pane_alive || true
        if [[ "${LAST_PANE_EXIT_STATUS:-unknown}" != "unknown" ]]; then
            break
        fi
    done
fi

if [[ "${LAST_PANE_EXIT_STATUS:-}" == "unknown" ]]; then
    pane_dead_signal="$(tmux_cmd list-panes -t "$SESSION" -F '#{pane_dead_signal}' 2>/dev/null | head -n1 || true)"
    if [[ -n "$pane_dead_signal" ]]; then
        FAILURE_CATEGORY="functional_candidate"
        FAILURE_REASON="Yazi terminated by signal: $pane_dead_signal"
        echo "$FAILURE_REASON" >&2
        exit 1
    fi
    echo "Warning: tmux reported pane_dead=1 with empty pane_dead_status and no signal; continuing." >&2
elif [[ -z "${LAST_PANE_EXIT_STATUS:-}" || "$LAST_PANE_EXIT_STATUS" != "0" ]]; then
    FAILURE_CATEGORY="functional_candidate"
    FAILURE_REASON="Yazi exited with unexpected status: ${LAST_PANE_EXIT_STATUS:-unknown}"
    echo "$FAILURE_REASON" >&2
    exit 1
fi

# Phase 10: Log inspection
set_phase log_inspection functional_candidate
# shellcheck disable=SC1091
source "$SCRIPT_DIR/inspect-log.sh"
