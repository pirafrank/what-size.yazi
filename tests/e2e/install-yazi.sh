#!/usr/bin/env bash
# shellcheck disable=SC2034
set -Eeuo pipefail

: "${TEST_ROOT:?TEST_ROOT is required}"
mkdir -p "$TEST_ROOT/diagnostics"

if ! YAZI_PATH="$(command -v yazi)"; then
    FAILURE_CATEGORY="binary_validation"
    FAILURE_REASON="yazi is missing from PATH"
    echo "$FAILURE_REASON" >&2
    exit 1
fi

if ! YA_PATH="$(command -v ya)"; then
    FAILURE_CATEGORY="binary_validation"
    FAILURE_REASON="ya is missing from PATH"
    echo "$FAILURE_REASON" >&2
    exit 1
fi

export YAZI_PATH YA_PATH

if ! YAZI_LOG="" yazi --version > "$TEST_ROOT/diagnostics/yazi-version.txt" 2>&1; then
    FAILURE_CATEGORY="binary_validation"
    FAILURE_REASON="Failed to run yazi --version"
    echo "$FAILURE_REASON" >&2
    exit 1
fi

if ! YAZI_LOG="" ya --version > "$TEST_ROOT/diagnostics/ya-version.txt" 2>&1; then
    FAILURE_CATEGORY="binary_validation"
    FAILURE_REASON="Failed to run ya --version"
    echo "$FAILURE_REASON" >&2
    exit 1
fi

extract_version() {
    grep -v '^Running with log level ' | grep -Eo '([0-9]+\.){2}[0-9]+|nightly' | head -n1 || true
}

yazi_version="$(extract_version < "$TEST_ROOT/diagnostics/yazi-version.txt")"
ya_version="$(extract_version < "$TEST_ROOT/diagnostics/ya-version.txt")"
if [[ -z "$yazi_version" || "$yazi_version" != "$ya_version" ]]; then
    FAILURE_CATEGORY="binary_validation"
    FAILURE_REASON="yazi and ya versions differ or could not be parsed (yazi='${yazi_version:-none}', ya='${ya_version:-none}')"
    echo "$FAILURE_REASON" >&2
    exit 1
fi

RESOLVED_YAZI_VERSION="$yazi_version"
RESOLVED_YAZI_BUILD="$(head -n1 "$TEST_ROOT/diagnostics/yazi-version.txt" | tr -d '\r')"
RESOLVED_YA_BUILD="$(head -n1 "$TEST_ROOT/diagnostics/ya-version.txt" | tr -d '\r')"
export RESOLVED_YAZI_VERSION RESOLVED_YAZI_BUILD RESOLVED_YA_BUILD

if [[ -z "${YAZI_VERSION:-}" ]]; then
    export YAZI_VERSION="$yazi_version"
fi

if [[ "$YAZI_VERSION" != nightly ]]; then
    requested_version="${YAZI_VERSION#v}"
    if [[ "$yazi_version" != "$requested_version" ]]; then
        FAILURE_CATEGORY="binary_validation"
        FAILURE_REASON="Installed Yazi does not match requested version $YAZI_VERSION: $yazi_version"
        echo "$FAILURE_REASON" >&2
        exit 1
    fi
fi

{
    printf 'yazi_path=%s\n' "$YAZI_PATH"
    printf 'ya_path=%s\n' "$YA_PATH"
    printf 'yazi_resolved_version=%s\n' "$RESOLVED_YAZI_VERSION"
    printf 'yazi_build=%s\n' "$RESOLVED_YAZI_BUILD"
    printf 'ya_build=%s\n' "$RESOLVED_YA_BUILD"
} >> "$TEST_ROOT/diagnostics/metadata.txt"
