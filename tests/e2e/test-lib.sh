#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2016
set -Eeuo pipefail

SCRIPT_DIR="$(realpath -- "$(dirname -- "${BASH_SOURCE[0]}")")"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

STUB_BIN="$TMP_ROOT/bin"
mkdir -p "$STUB_BIN"

export TEST_ROOT="$TMP_ROOT/test-root"
export SESSION="test-session"
export TMUX_SOCKET="test-socket"
export TMUX_CONF="$TMP_ROOT/tmux.conf"
export CLIENT_ID="123456"
mkdir -p "$TEST_ROOT/diagnostics/screens"
: > "$TMUX_CONF"

# Stub ya and tmux controlled via files in $TMP_ROOT/state
STATE_DIR="$TMP_ROOT/state"
mkdir -p "$STATE_DIR"

cat > "$STUB_BIN/tmux" <<'EOF'
#!/usr/bin/env bash
# Strip -L <sock> -f <conf>
while [[ $# -gt 0 ]]; do
    case "$1" in
        -L|-f) shift 2 ;;
        *) break ;;
    esac
done
cmd="${1:-}"
shift || true
case "$cmd" in
    has-session)
        [[ "$(cat "$STATE_DIR/has_session" 2>/dev/null || echo 0)" == "0" ]]
        ;;
    list-panes)
        cat "$STATE_DIR/list_panes"
        ;;
    capture-pane)
        rc="$(cat "$STATE_DIR/capture_rc" 2>/dev/null || echo 0)"
        if [[ "$rc" != "0" ]]; then
            echo "mock capture error" >&2
            exit "$rc"
        fi
        cat "$STATE_DIR/screen"
        ;;
    *)
        exit 0
        ;;
esac
EOF

cat > "$STUB_BIN/ya" <<'EOF'
#!/usr/bin/env bash
count_file="$STATE_DIR/ya_calls"
calls=$(( $(cat "$count_file" 2>/dev/null || echo 0) + 1 ))
echo "$calls" > "$count_file"
fail_until="$(cat "$STATE_DIR/ya_fail_until" 2>/dev/null || echo 0)"
if (( calls <= fail_until )); then
    exit 1
fi
exit 0
EOF

chmod +x "$STUB_BIN/tmux" "$STUB_BIN/ya"
export PATH="$STUB_BIN:$PATH"
export STATE_DIR
export YA_PATH="$STUB_BIN/ya"

# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib.sh"

assert_eq() {
    local expected="$1"
    local actual="$2"
    local msg="$3"
    if [[ "$expected" != "$actual" ]]; then
        echo "ASSERTION FAILED: $msg (expected='$expected', actual='$actual')" >&2
        exit 1
    fi
}

reset_state() {
    echo "0" > "$STATE_DIR/has_session"
    echo "0 0" > "$STATE_DIR/list_panes"
    echo "0" > "$STATE_DIR/capture_rc"
    echo "0" > "$STATE_DIR/ya_calls"
    echo "0" > "$STATE_DIR/ya_fail_until"
    : > "$STATE_DIR/screen"
    FAILURE_CATEGORY=""
    FAILURE_REASON=""
    LAST_POLL_ERROR=""
    LAST_SCREEN=""
}

# 1. Literal special character match
reset_state
printf '%s\n' 'Header [WHAT-SIZE:4.00 KB] $pecial *chars*' > "$STATE_DIR/screen"
wait_for_screen '[WHAT-SIZE:4.00 KB] $pecial *chars*' 2 0.05
echo "PASS: literal special character match"

# 2. Non-match timeout
reset_state
printf '%s\n' 'Some other text' > "$STATE_DIR/screen"
if wait_for_screen 'Never appears' 1 0.05 2>/dev/null; then
    echo "FAIL: expected timeout" >&2
    exit 1
fi
assert_eq "timeout" "$LAST_POLL_ERROR" "timeout error recorded"
assert_eq "Some other text" "$LAST_SCREEN" "last screen preserved on timeout"
echo "PASS: non-match timeout"

# 3. Absent text succeeds
reset_state
printf '%s\n' 'Only directory status' > "$STATE_DIR/screen"
wait_until_absent '[WHAT-SIZE:4.00 KB]' 2 0.05
echo "PASS: absent text"

# 4. Capture failure never treated as absent text
reset_state
echo "1" > "$STATE_DIR/capture_rc"
if wait_until_absent '[WHAT-SIZE:4.00 KB]' 2 0.05 2>/dev/null; then
    echo "FAIL: capture failure must not succeed as absent" >&2
    exit 1
fi
assert_eq "capture_error" "$LAST_POLL_ERROR" "capture error recorded"
assert_eq "harness" "$FAILURE_CATEGORY" "capture error category"
echo "PASS: capture failure rejected"

# 5. Dead pane during polling fails immediately
reset_state
echo "1 42" > "$STATE_DIR/list_panes"
printf '%s\n' 'Crash output' > "$STATE_DIR/screen"
if wait_for_screen 'anything' 5 0.05 2>/dev/null; then
    echo "FAIL: dead pane must fail" >&2
    exit 1
fi
assert_eq "pane_dead" "$LAST_POLL_ERROR" "dead pane error recorded"
assert_eq "42" "$LAST_PANE_EXIT_STATUS" "dead pane exit status captured"
assert_eq "Crash output" "$LAST_SCREEN" "dead pane screen captured"
echo "PASS: dead pane detection"

# 6. Unknown mode rejected
reset_state
if _wait_for_screen_state invalid_mode 'text' 1 0.05 2>/dev/null; then
    echo "FAIL: invalid mode must fail" >&2
    exit 1
fi
echo "PASS: invalid mode rejected"

# 7. wait_for_ipc retries until ready
reset_state
echo "2" > "$STATE_DIR/ya_fail_until"
wait_for_ipc 3 0.05
assert_eq "3" "$(cat "$STATE_DIR/ya_calls")" "wait_for_ipc retried until call 3"
echo "PASS: wait_for_ipc delayed readiness"

echo "All lib.sh regression tests passed."
