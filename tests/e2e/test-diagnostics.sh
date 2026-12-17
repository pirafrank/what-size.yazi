#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(realpath -- "$(dirname -- "${BASH_SOURCE[0]}")")"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

assert_eq() {
    local expected="$1"
    local actual="$2"
    local msg="$3"
    if [[ "$expected" != "$actual" ]]; then
        echo "ASSERTION FAILED: $msg (expected='$expected', actual='$actual')" >&2
        exit 1
    fi
}

make_stub_env() {
    local name="$1"
    local dir="$TMP_ROOT/$name"
    mkdir -p "$dir/bin" "$dir/state" "$dir/test-root"
    # Symlink essential system tools so PATH can be restricted cleanly
    for tool in bash env cat cp mkdir rm chmod touch head grep find date tr tar jq uname realpath dirname git sleep mktemp; do
        local p
        p="$(command -v "$tool" 2>/dev/null || true)"
        if [[ -n "$p" ]]; then
            ln -sf "$p" "$dir/bin/$tool"
        fi
    done
    echo "$dir"
}

write_poof_stub() {
    local bin="$1"
    cat > "$bin/poof" <<'EOF'
#!/usr/bin/env bash
echo "poof 0.6.2"
EOF
    chmod +x "$bin/poof"
}

write_yazi_ya_stubs() {
    local bin="$1"
    local ver="${2:-26.9.1}"
    cat > "$bin/yazi" <<EOF
#!/usr/bin/env bash
if [[ -n "\${YAZI_LOG:-}" ]]; then
    echo "Running with log level \\\`yazi=DEBUG\\\`, logs are written to \\"\$TEST_ROOT/home/.local/state/yazi/yazi.log\\""
fi
echo "Yazi $ver (stub)"
EOF
    cat > "$bin/ya" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "--version" ]]; then
    echo "Ya $ver (stub)"
    exit 0
fi
if [[ "\${1:-}" == "emit-to" ]]; then
    shift 2
    cmd="\${1:-}"
    shift || true
    echo "\$cmd \$*" >> "\$STUB_STATE/emitted"
    case "\$cmd" in
        plugin)
            if [[ -n "\${STUB_MODE:-}" && "\$STUB_MODE" == "wrong_size" ]]; then
                printf 'a-selected.dat\nb-unselected.dat\nCurrent Dir: 99.00 KB\n[WHAT-SIZE:99.00 KB]\n' > "\$STUB_STATE/screen"
            elif [[ "\$(cat "\$STUB_STATE/selected" 2>/dev/null || echo 0)" == "1" ]]; then
                printf 'a-selected.dat\nb-unselected.dat\nSelected: 4.00 KB\n[WHAT-SIZE:4.00 KB]\n[E2E:hov=a-selected.dat;sel=1]\n' > "\$STUB_STATE/screen"
            else
                printf 'a-selected.dat\nb-unselected.dat\nCurrent Dir: 12.00 KB\n[WHAT-SIZE:12.00 KB]\n[E2E:hov=a-selected.dat;sel=0]\n' > "\$STUB_STATE/screen"
            fi
            ;;
        reveal)
            echo "0" > "\$STUB_STATE/selected"
            printf 'a-selected.dat\nb-unselected.dat\n[WHAT-SIZE:12.00 KB]\n[E2E:hov=a-selected.dat;sel=0]\n' > "\$STUB_STATE/screen"
            ;;
        toggle)
            cur="\$(cat "\$STUB_STATE/selected" 2>/dev/null || echo 0)"
            if [[ "\$cur" == "0" ]]; then
                echo "1" > "\$STUB_STATE/selected"
                printf 'a-selected.dat\nb-unselected.dat\n[WHAT-SIZE:12.00 KB]\n[E2E:hov=a-selected.dat;sel=1]\n' > "\$STUB_STATE/screen"
            else
                echo "0" > "\$STUB_STATE/selected"
                printf 'a-selected.dat\nb-unselected.dat\n[E2E:hov=a-selected.dat;sel=0]\n' > "\$STUB_STATE/screen"
            fi
            ;;
        quit)
            if [[ "\${STUB_MODE:-}" == "empty_quit_status" ]]; then
                echo "1" > "\$STUB_STATE/list_panes"
            elif [[ "\${STUB_MODE:-}" == "signal_quit" ]]; then
                echo "1" > "\$STUB_STATE/list_panes"
                echo "11" > "\$STUB_STATE/dead_signal"
            else
                echo "1 0" > "\$STUB_STATE/list_panes"
            fi
            ;;
    esac
    exit 0
fi
exit 0
EOF
    chmod +x "$bin/yazi" "$bin/ya"
}

write_tmux_stub() {
    local bin="$1"
    cat > "$bin/tmux" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-V" ]]; then
    echo "tmux 3.4"
    exit 0
fi
while [[ $# -gt 0 ]]; do
    case "$1" in
        -L|-f) shift 2 ;;
        *) break ;;
    esac
done
cmd="${1:-}"
shift || true
case "$cmd" in
    new-session)
        echo "0" > "$STUB_STATE/has_session"
        echo "0 0" > "$STUB_STATE/list_panes"
        printf 'a-selected.dat\nb-unselected.dat\n' > "$STUB_STATE/screen"
        ;;
    respawn-pane)
        if [[ "${STUB_MODE:-}" == "immediate_exit" ]]; then
            echo "1 17" > "$STUB_STATE/list_panes"
            printf 'panic: immediate exit\n' > "$STUB_STATE/screen"
        elif [[ "${STUB_MODE:-}" == "flaky_once" ]]; then
            try="${HARNESS_ATTEMPT:-1}"
            if [[ "$try" == "1" ]]; then
                echo "1 19" > "$STUB_STATE/list_panes"
                printf 'transient startup crash\n' > "$STUB_STATE/screen"
            fi
        fi
        ;;
    has-session)
        [[ "$(cat "$STUB_STATE/has_session" 2>/dev/null || echo 1)" == "0" ]]
        ;;
    list-panes)
        if [[ "$*" == *"pane_dead_signal"* && "$*" != *"pane_dead "* ]]; then
            cat "$STUB_STATE/dead_signal" 2>/dev/null || true
        else
            cat "$STUB_STATE/list_panes"
        fi
        ;;
    capture-pane)
        cat "$STUB_STATE/screen"
        ;;
    kill-server)
        rm -f "$STUB_STATE/has_session"
        ;;
esac
exit 0
EOF
    chmod +x "$bin/tmux"
}

# 1. Missing poof in CI=true -> infrastructure failure
env1="$(make_stub_env missing_poof)"
set +e
PATH="$env1/bin" CI=true GITHUB_ACTIONS=true TEST_ROOT="$env1/test-root" "$SCRIPT_DIR/run.sh" >/dev/null 2>&1
rc=$?
set -e
assert_eq "1" "$rc" "missing poof exits 1"
assert_eq "infrastructure" "$(jq -r '.category' "$env1/test-root/diagnostics/result.json")" "missing poof category"
echo "PASS: missing poof in CI"

# 2. Missing yazi -> binary_validation failure
env2="$(make_stub_env missing_yazi)"
write_poof_stub "$env2/bin"
write_tmux_stub "$env2/bin"
set +e
PATH="$env2/bin" STUB_STATE="$env2/state" TEST_ROOT="$env2/test-root" "$SCRIPT_DIR/run.sh" >/dev/null 2>&1
rc=$?
set -e
assert_eq "1" "$rc" "missing yazi exits 1"
assert_eq "binary_validation" "$(jq -r '.category' "$env2/test-root/diagnostics/result.json")" "missing yazi category"
echo "PASS: missing yazi"

# 3. Version mismatch -> binary_validation, NOT retried by run-with-retry.sh
env3="$(make_stub_env version_mismatch)"
write_poof_stub "$env3/bin"
write_yazi_ya_stubs "$env3/bin" "26.8.15"
write_tmux_stub "$env3/bin"
set +e
PATH="$env3/bin" STUB_STATE="$env3/state" YAZI_VERSION="v26.9.1" TEST_ROOT="$env3/test-root" "$SCRIPT_DIR/run-with-retry.sh" >/dev/null 2>&1
rc=$?
set -e
assert_eq "1" "$rc" "version mismatch exits 1"
assert_eq "binary_validation" "$(jq -r '.category' "$env3/test-root/final-result.json")" "version mismatch category"
assert_eq "1" "$(jq -r '.attempts' "$env3/test-root/final-result.json")" "version mismatch not retried"
echo "PASS: version mismatch not retried"

# 4. Immediate Yazi exit -> startup_inconclusive, pane output retained
env4="$(make_stub_env immediate_exit)"
write_poof_stub "$env4/bin"
write_yazi_ya_stubs "$env4/bin" "26.9.1"
write_tmux_stub "$env4/bin"
set +e
PATH="$env4/bin" STUB_STATE="$env4/state" STUB_MODE="immediate_exit" YAZI_VERSION="v26.9.1" TEST_ROOT="$env4/test-root" "$SCRIPT_DIR/run.sh" >/dev/null 2>&1
rc=$?
set -e
assert_eq "1" "$rc" "immediate exit fails"
assert_eq "startup_inconclusive" "$(jq -r '.category' "$env4/test-root/diagnostics/result.json")" "immediate exit category"
grep -q "panic: immediate exit" "$env4/test-root/diagnostics/screens/99-failure.txt"
echo "PASS: immediate exit retains pane output"

# 5. Full happy-path E2E with stubs
env5="$(make_stub_env happy_path)"
write_poof_stub "$env5/bin"
write_yazi_ya_stubs "$env5/bin" "26.9.1"
write_tmux_stub "$env5/bin"
PATH="$env5/bin" STUB_STATE="$env5/state" YAZI_VERSION="v26.9.1" TEST_ROOT="$env5/test-root" "$SCRIPT_DIR/run-with-retry.sh" >/dev/null 2>&1
assert_eq "pass" "$(jq -r '.outcome' "$env5/test-root/final-result.json")" "happy path outcome"
assert_eq "1" "$(jq -r '.attempts' "$env5/test-root/final-result.json")" "happy path attempts"
echo "PASS: full happy-path E2E"

# 6. Flaky (fail-then-pass) -> outcome=flaky, confirmed_regression=false, exit 1, both attempts retained
env6="$(make_stub_env flaky)"
write_poof_stub "$env6/bin"
write_yazi_ya_stubs "$env6/bin" "26.9.1"
write_tmux_stub "$env6/bin"
set +e
PATH="$env6/bin" STUB_STATE="$env6/state" STUB_MODE="flaky_once" YAZI_VERSION="v26.9.1" TEST_ROOT="$env6/test-root" "$SCRIPT_DIR/run-with-retry.sh" >/dev/null 2>&1
rc=$?
set -e
assert_eq "1" "$rc" "flaky run stays non-green"
assert_eq "flaky" "$(jq -r '.outcome' "$env6/test-root/final-result.json")" "flaky outcome"
assert_eq "false" "$(jq -r '.confirmed_regression' "$env6/test-root/final-result.json")" "flaky not confirmed regression"
assert_eq "2" "$(jq -r '.attempts' "$env6/test-root/final-result.json")" "flaky attempts=2"
[[ -f "$env6/test-root/try1/diagnostics/result.json" ]]
[[ -f "$env6/test-root/try2/diagnostics/result.json" ]]
echo "PASS: fail-then-pass classified as flaky and retains both attempts"

# 7. Repeated equivalent functional failure -> functional_confirmed, confirmed_regression=true
env7="$(make_stub_env confirmed_func)"
write_poof_stub "$env7/bin"
write_yazi_ya_stubs "$env7/bin" "26.9.1"
write_tmux_stub "$env7/bin"
set +e
PATH="$env7/bin" STUB_STATE="$env7/state" STUB_MODE="wrong_size" E2E_TIMEOUT=1 YAZI_VERSION="v26.9.1" TEST_ROOT="$env7/test-root" "$SCRIPT_DIR/run-with-retry.sh" >/dev/null 2>&1
rc=$?
set -e
assert_eq "1" "$rc" "repeated functional failure exits 1"
assert_eq "functional_confirmed" "$(jq -r '.category' "$env7/test-root/final-result.json")" "confirmed functional category"
assert_eq "true" "$(jq -r '.confirmed_regression' "$env7/test-root/final-result.json")" "confirmed_regression=true"
assert_eq "2" "$(jq -r '.attempts' "$env7/test-root/final-result.json")" "confirmed attempts=2"
echo "PASS: repeated equivalent functional failure confirmed"

# 8. package-diagnostics.sh packages even when failed marker is missing if HARNESS_OUTCOME=failure
env8="$(make_stub_env pkg_missing_marker)"
mkdir -p "$env8/test-root/diagnostics" "$env8/out"
TEST_ROOT="$env8/test-root" YAZI_VERSION="v26.9.1" HARNESS_OUTCOME="failure" GITHUB_WORKSPACE="$env8/out" \
    "$SCRIPT_DIR/package-diagnostics.sh"
ls "$env8/out"/what-size-yazi-v26.9.1-*-diagnostics.tar.gz >/dev/null
assert_eq "unknown" "$(jq -r '.category' "$env8/test-root/diagnostics/result.json")" "fallback result.json created"
echo "PASS: package-diagnostics without failed marker"

# 9. Empty pane_dead_status with no signal on quit -> passes (tmux 3.4 race/behavior)
env9="$(make_stub_env empty_quit_status)"
write_poof_stub "$env9/bin"
write_yazi_ya_stubs "$env9/bin" "26.9.1"
write_tmux_stub "$env9/bin"
PATH="$env9/bin" STUB_STATE="$env9/state" STUB_MODE="empty_quit_status" YAZI_VERSION="v26.9.1" TEST_ROOT="$env9/test-root" "$SCRIPT_DIR/run.sh" >/dev/null 2>&1
assert_eq "pass" "$(jq -r '.outcome' "$env9/test-root/diagnostics/result.json")" "empty quit status passes"
echo "PASS: empty pane_dead_status on quit passes"

# 10. Signal termination on quit -> fails as functional_candidate
env10="$(make_stub_env signal_quit)"
write_poof_stub "$env10/bin"
write_yazi_ya_stubs "$env10/bin" "26.9.1"
write_tmux_stub "$env10/bin"
set +e
PATH="$env10/bin" STUB_STATE="$env10/state" STUB_MODE="signal_quit" YAZI_VERSION="v26.9.1" TEST_ROOT="$env10/test-root" "$SCRIPT_DIR/run.sh" >/dev/null 2>&1
rc=$?
set -e
assert_eq "1" "$rc" "signal quit exits 1"
assert_eq "functional_candidate" "$(jq -r '.category' "$env10/test-root/diagnostics/result.json")" "signal quit category"
echo "PASS: signal termination on quit fails"

# 11. Nightly version parsing ignores 'nightly' in TEST_ROOT / YAZI_LOG banner
env11="$(make_stub_env nightly_parse)"
write_poof_stub "$env11/bin"
write_yazi_ya_stubs "$env11/bin" "26.9.1"
write_tmux_stub "$env11/bin"
PATH="$env11/bin" STUB_STATE="$env11/state" YAZI_VERSION="nightly" TEST_ROOT="$env11/test-root-nightly" "$SCRIPT_DIR/run.sh" >/dev/null 2>&1
assert_eq "pass" "$(jq -r '.outcome' "$env11/test-root-nightly/diagnostics/result.json")" "nightly run passes"
assert_eq "26.9.1" "$(jq -r '.yazi_resolved_version' "$env11/test-root-nightly/diagnostics/result.json")" "nightly resolved version parsed"
echo "PASS: nightly version parsing ignores TEST_ROOT path"

echo "All diagnostics and retry regression tests passed."
