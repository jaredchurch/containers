#!/bin/sh
# Entrypoint tests. GitHub/API and runner commands are mocked, but the PAT
# permission boundary is exercised with the real ubuntu account and runuser.

set -eu

if [ "$(id -u)" -ne 0 ]; then
    echo "Run this test as root (CI invokes it with sudo)." >&2
    exit 1
fi

if ! id ubuntu >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin ubuntu
fi

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT HUP INT TERM

mkdir -p "$TMP_DIR/bin" "$TMP_DIR/runner"
# Allow the unprivileged account to traverse the fixture directory; the PAT
# itself remains protected by root ownership and mode 0400.
chmod 755 "$TMP_DIR"
printf 'test-pat\n' > "$TMP_DIR/pat"
chown root:root "$TMP_DIR/pat"
chmod 400 "$TMP_DIR/pat"
chown ubuntu:ubuntu "$TMP_DIR/runner"
chmod 700 "$TMP_DIR/runner"
printf 'stale-registration\n' > "$TMP_DIR/runner/.runner"
chown ubuntu:ubuntu "$TMP_DIR/runner/.runner"

cat > "$TMP_DIR/bin/curl" <<'MOCK'
#!/bin/sh
OUTPUT=""
HEADER_FILE=""
printf '%s\n' "$@" > "$CURL_ARGS_FILE"
while [ "$#" -gt 0 ]; do
    case "$1" in
        --output) OUTPUT=$2; shift 2 ;;
        --header)
            case "$2" in @*) HEADER_FILE=${2#@} ;; esac
            shift 2
            ;;
        --write-out) shift 2 ;;
        *) shift ;;
    esac
done
CALLS=0
[ ! -f "$CURL_CALLS_FILE" ] || CALLS=$(cat "$CURL_CALLS_FILE")
CALLS=$((CALLS + 1))
printf '%s' "$CALLS" > "$CURL_CALLS_FILE"
if [ -n "$HEADER_FILE" ]; then
    cat "$HEADER_FILE" > "$CURL_CONFIG_FILE"
    stat -c '%a' "$HEADER_FILE" > "$CURL_HEADER_MODE_FILE"
fi
if [ "${MOCK_CURL_FAIL:-0}" = "1" ]; then
    exit 7
fi
HTTP_CODE=${MOCK_HTTP_CODE:-201}
if [ "$CALLS" -eq 1 ] && [ -n "${MOCK_FIRST_HTTP_CODE:-}" ]; then
    HTTP_CODE=$MOCK_FIRST_HTTP_CODE
fi
if [ -n "${MOCK_BODY:-}" ]; then
    printf '%s' "$MOCK_BODY" > "$OUTPUT"
elif [ "$HTTP_CODE" = "201" ]; then
    printf '{"token":"mock-registration-token"}' > "$OUTPUT"
else
    printf '{"message":"mock API error"}' > "$OUTPUT"
fi
printf '%s' "$HTTP_CODE"
MOCK

cat > "$TMP_DIR/bin/findmnt" <<'MOCK'
#!/bin/sh
[ "${MOCK_FINDMNT_FAIL:-0}" = "1" ] && exit 1
echo "${MOCK_MOUNT_OPTIONS:-ro,relatime}"
MOCK

cat > "$TMP_DIR/bin/python3" <<'MOCK'
#!/bin/sh
echo "Python 3 test"
MOCK

cat > "$TMP_DIR/runner/config.sh" <<'MOCK'
#!/bin/sh
printf '%s\n' "$*" > "$CONFIG_ARGS_FILE"
[ "${MOCK_CONFIG_FAIL:-0}" = "1" ] && exit 1
printf 'fresh-registration\n' > .runner
MOCK

cat > "$TMP_DIR/runner/run.sh" <<'MOCK'
#!/bin/sh
printf 'listener-started\n' > "$LISTENER_FILE"
MOCK

chmod +x "$TMP_DIR/bin/"* "$TMP_DIR/runner/config.sh" "$TMP_DIR/runner/run.sh"
chown ubuntu:ubuntu "$TMP_DIR/runner/config.sh" "$TMP_DIR/runner/run.sh"

# Files written by the mocked runner account.
: > "$TMP_DIR/config-args"
: > "$TMP_DIR/listener"
chmod 666 "$TMP_DIR/config-args" "$TMP_DIR/listener"

run_entrypoint() {
    env \
        PATH="$TMP_DIR/bin:$PATH" \
        PAT_FILE="$TMP_DIR/pat" \
        RUNNER_DIR="$TMP_DIR/runner" \
        AIRFLOW_REPO_PATH="$TMP_DIR/nonexistent-airflow" \
        CONFIG_ARGS_FILE="$TMP_DIR/config-args" \
        LISTENER_FILE="$TMP_DIR/listener" \
        CURL_ARGS_FILE="$TMP_DIR/curl-args" \
        CURL_CONFIG_FILE="$TMP_DIR/curl-config" \
        CURL_CALLS_FILE="$TMP_DIR/curl-calls" \
        CURL_HEADER_MODE_FILE="$TMP_DIR/curl-header-mode" \
        GITHUB_ORG="air-ltd" \
        HOSTNAME="runner-test-1" \
        RETRY_DELAY_SECONDS=0 \
        MAX_REGISTER_ATTEMPTS=2 \
        MOCK_MOUNT_OPTIONS="ro,relatime" \
        "$@" sh "$SCRIPT_DIR/entrypoint.sh"
}

expect_failure() {
    CASE_NAME=$1
    shift
    rm -f "$TMP_DIR/runner/.runner" "$TMP_DIR/curl-calls"
    if run_entrypoint "CURL_CALLS_FILE=$TMP_DIR/$CASE_NAME.calls" "$@" > "$TMP_DIR/$CASE_NAME.log" 2>&1; then
        echo "FAIL: $CASE_NAME unexpectedly succeeded." >&2
        exit 1
    fi
}

# Real permission boundary: root-owned 0400 PAT is unreadable by ubuntu.
if runuser -u ubuntu -- test -r "$TMP_DIR/pat"; then
    echo "FAIL: ubuntu unexpectedly read root-owned mode-0400 PAT." >&2
    exit 1
fi

# Happy path includes a transient 500 followed by successful registration.
run_entrypoint \
    "CURL_CALLS_FILE=$TMP_DIR/success.calls" \
    "MOCK_FIRST_HTTP_CODE=500" > "$TMP_DIR/success.log" 2>&1

grep -q '^fresh-registration$' "$TMP_DIR/runner/.runner"
grep -q -- '--ephemeral' "$TMP_DIR/config-args"
grep -q -- '--disableupdate' "$TMP_DIR/config-args"
grep -q -- '--replace' "$TMP_DIR/config-args"
grep -q -- '--token mock-registration-token' "$TMP_DIR/config-args"
grep -q '^listener-started$' "$TMP_DIR/listener"
if grep -Fq 'test-pat' "$TMP_DIR/curl-args"; then
    echo "FAIL: PAT appeared in curl command-line arguments." >&2
    exit 1
fi
grep -Fq 'Authorization: Bearer test-pat' "$TMP_DIR/curl-config"
grep -q '^600$' "$TMP_DIR/curl-header-mode"
grep -q '^2
chmod 444 "$TMP_DIR/pat"
if ! runuser -u ubuntu -- test -r "$TMP_DIR/pat"; then
    echo "FAIL: expected ubuntu to read mode-0444 PAT." >&2
    exit 1
fi
expect_failure runner-can-read-pat
grep -q 'the runner user can read' "$TMP_DIR/runner-can-read-pat.log"
[ ! -f "$TMP_DIR/runner-can-read-pat.calls" ]
chmod 400 "$TMP_DIR/pat"

# A writable or uninspectable PAT mount must fail before any API request.
expect_failure writable-mount "MOCK_MOUNT_OPTIONS=rw,relatime"
grep -q 'writable mount' "$TMP_DIR/writable-mount.log"
[ ! -f "$TMP_DIR/writable-mount.calls" ]

expect_failure unknown-mount "MOCK_FINDMNT_FAIL=1"
grep -q 'unable to determine mount options' "$TMP_DIR/unknown-mount.log"
[ ! -f "$TMP_DIR/unknown-mount.calls" ]

# Authentication failures are non-retryable.
expect_failure auth-failure "MOCK_HTTP_CODE=401"
grep -q '^1$' "$TMP_DIR/auth-failure.calls"

# Invalid/missing token response and curl transport failures are retried only
# up to the configured attempt limit.
expect_failure malformed-response "MOCK_BODY={not-json}"
grep -q '^2$' "$TMP_DIR/malformed-response.calls"

expect_failure curl-failure "MOCK_CURL_FAIL=1"
grep -q '^2$' "$TMP_DIR/curl-failure.calls"
grep -q 'curl exit 7' "$TMP_DIR/curl-failure.log"

expect_failure exhausted-retries "MOCK_HTTP_CODE=500"
grep -q '^2$' "$TMP_DIR/exhausted-retries.calls"

# Failed runner configuration must obtain a fresh registration token.
expect_failure config-failure "MOCK_CONFIG_FAIL=1"
grep -q '^2$' "$TMP_DIR/config-failure.calls"

echo "PASS: real ubuntu PAT permission boundary, lifecycle, transient retry, read-only mount enforcement, PAT isolation, authentication failure, malformed response, curl exit reporting, retry exhaustion and configuration retry."
 "$TMP_DIR/success.calls"

# The runner installation and registration state must be immutable to job code.
for protected_file in config.sh run.sh .runner; do
    if runuser -u ubuntu -- test -w "$TMP_DIR/runner/$protected_file"; then
        echo "FAIL: ubuntu can modify protected runner file $protected_file." >&2
        exit 1
    fi
done
if runuser -u ubuntu -- sh -c 'printf "job-tamper\\n" >> "$1"' sh "$TMP_DIR/runner/run.sh" 2>/dev/null; then
    echo "FAIL: ubuntu modified run.sh after registration." >&2
    exit 1
fi
runuser -u ubuntu -- test -w "$TMP_DIR/runner/_work"
runuser -u ubuntu -- test -w "$TMP_DIR/runner/_diag"
runuser -u ubuntu -- sh -c 'touch "$1/probe"' sh "$TMP_DIR/runner/_work"
[ -f "$TMP_DIR/runner/_work/probe" ]

# Simulate the same container being restarted after an ephemeral job. The
# existing runner directory is retained, but startup must reconfigure it and
# restore the protected ownership boundary before starting another listener.
run_entrypoint \
    "CURL_CALLS_FILE=$TMP_DIR/restart.calls" > "$TMP_DIR/restart.log" 2>&1
grep -q '^fresh-registration
chmod 444 "$TMP_DIR/pat"
if ! runuser -u ubuntu -- test -r "$TMP_DIR/pat"; then
    echo "FAIL: expected ubuntu to read mode-0444 PAT." >&2
    exit 1
fi
expect_failure runner-can-read-pat
grep -q 'the runner user can read' "$TMP_DIR/runner-can-read-pat.log"
[ ! -f "$TMP_DIR/runner-can-read-pat.calls" ]
chmod 400 "$TMP_DIR/pat"

# A writable or uninspectable PAT mount must fail before any API request.
expect_failure writable-mount "MOCK_MOUNT_OPTIONS=rw,relatime"
grep -q 'writable mount' "$TMP_DIR/writable-mount.log"
[ ! -f "$TMP_DIR/writable-mount.calls" ]

expect_failure unknown-mount "MOCK_FINDMNT_FAIL=1"
grep -q 'unable to determine mount options' "$TMP_DIR/unknown-mount.log"
[ ! -f "$TMP_DIR/unknown-mount.calls" ]

# Authentication failures are non-retryable.
expect_failure auth-failure "MOCK_HTTP_CODE=401"
grep -q '^1$' "$TMP_DIR/auth-failure.calls"

# Invalid/missing token response and curl transport failures are retried only
# up to the configured attempt limit.
expect_failure malformed-response "MOCK_BODY={not-json}"
grep -q '^2$' "$TMP_DIR/malformed-response.calls"

expect_failure curl-failure "MOCK_CURL_FAIL=1"
grep -q '^2$' "$TMP_DIR/curl-failure.calls"
grep -q 'curl exit 7' "$TMP_DIR/curl-failure.log"

expect_failure exhausted-retries "MOCK_HTTP_CODE=500"
grep -q '^2$' "$TMP_DIR/exhausted-retries.calls"

# Failed runner configuration must obtain a fresh registration token.
expect_failure config-failure "MOCK_CONFIG_FAIL=1"
grep -q '^2$' "$TMP_DIR/config-failure.calls"

echo "PASS: real ubuntu PAT permission boundary, lifecycle, transient retry, read-only mount enforcement, PAT isolation, authentication failure, malformed response, curl exit reporting, retry exhaustion and configuration retry."
 "$TMP_DIR/runner/.runner"
if runuser -u ubuntu -- test -w "$TMP_DIR/runner/run.sh"; then
    echo "FAIL: runner startup files became writable after restart." >&2
    exit 1
fi
grep -q '^listener-started
chmod 444 "$TMP_DIR/pat"
if ! runuser -u ubuntu -- test -r "$TMP_DIR/pat"; then
    echo "FAIL: expected ubuntu to read mode-0444 PAT." >&2
    exit 1
fi
expect_failure runner-can-read-pat
grep -q 'the runner user can read' "$TMP_DIR/runner-can-read-pat.log"
[ ! -f "$TMP_DIR/runner-can-read-pat.calls" ]
chmod 400 "$TMP_DIR/pat"

# A writable or uninspectable PAT mount must fail before any API request.
expect_failure writable-mount "MOCK_MOUNT_OPTIONS=rw,relatime"
grep -q 'writable mount' "$TMP_DIR/writable-mount.log"
[ ! -f "$TMP_DIR/writable-mount.calls" ]

expect_failure unknown-mount "MOCK_FINDMNT_FAIL=1"
grep -q 'unable to determine mount options' "$TMP_DIR/unknown-mount.log"
[ ! -f "$TMP_DIR/unknown-mount.calls" ]

# Authentication failures are non-retryable.
expect_failure auth-failure "MOCK_HTTP_CODE=401"
grep -q '^1$' "$TMP_DIR/auth-failure.calls"

# Invalid/missing token response and curl transport failures are retried only
# up to the configured attempt limit.
expect_failure malformed-response "MOCK_BODY={not-json}"
grep -q '^2$' "$TMP_DIR/malformed-response.calls"

expect_failure curl-failure "MOCK_CURL_FAIL=1"
grep -q '^2$' "$TMP_DIR/curl-failure.calls"
grep -q 'curl exit 7' "$TMP_DIR/curl-failure.log"

expect_failure exhausted-retries "MOCK_HTTP_CODE=500"
grep -q '^2$' "$TMP_DIR/exhausted-retries.calls"

# Failed runner configuration must obtain a fresh registration token.
expect_failure config-failure "MOCK_CONFIG_FAIL=1"
grep -q '^2$' "$TMP_DIR/config-failure.calls"

echo "PASS: real ubuntu PAT permission boundary, lifecycle, transient retry, read-only mount enforcement, PAT isolation, authentication failure, malformed response, curl exit reporting, retry exhaustion and configuration retry."
 "$TMP_DIR/listener"

# Loosen the actual file permissions: the real ubuntu process can now read it.
chmod 444 "$TMP_DIR/pat"
if ! runuser -u ubuntu -- test -r "$TMP_DIR/pat"; then
    echo "FAIL: expected ubuntu to read mode-0444 PAT." >&2
    exit 1
fi
expect_failure runner-can-read-pat
grep -q 'the runner user can read' "$TMP_DIR/runner-can-read-pat.log"
[ ! -f "$TMP_DIR/runner-can-read-pat.calls" ]
chmod 400 "$TMP_DIR/pat"

# A writable or uninspectable PAT mount must fail before any API request.
expect_failure writable-mount "MOCK_MOUNT_OPTIONS=rw,relatime"
grep -q 'writable mount' "$TMP_DIR/writable-mount.log"
[ ! -f "$TMP_DIR/writable-mount.calls" ]

expect_failure unknown-mount "MOCK_FINDMNT_FAIL=1"
grep -q 'unable to determine mount options' "$TMP_DIR/unknown-mount.log"
[ ! -f "$TMP_DIR/unknown-mount.calls" ]

# Authentication failures are non-retryable.
expect_failure auth-failure "MOCK_HTTP_CODE=401"
grep -q '^1$' "$TMP_DIR/auth-failure.calls"

# Invalid/missing token response and curl transport failures are retried only
# up to the configured attempt limit.
expect_failure malformed-response "MOCK_BODY={not-json}"
grep -q '^2$' "$TMP_DIR/malformed-response.calls"

expect_failure curl-failure "MOCK_CURL_FAIL=1"
grep -q '^2$' "$TMP_DIR/curl-failure.calls"
grep -q 'curl exit 7' "$TMP_DIR/curl-failure.log"

expect_failure exhausted-retries "MOCK_HTTP_CODE=500"
grep -q '^2$' "$TMP_DIR/exhausted-retries.calls"

# Failed runner configuration must obtain a fresh registration token.
expect_failure config-failure "MOCK_CONFIG_FAIL=1"
grep -q '^2$' "$TMP_DIR/config-failure.calls"

echo "PASS: real ubuntu PAT permission boundary, lifecycle, transient retry, read-only mount enforcement, PAT isolation, authentication failure, malformed response, curl exit reporting, retry exhaustion and configuration retry."
