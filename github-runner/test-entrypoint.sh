#!/bin/sh
# Lightweight integration test for the runner entrypoint. Uses mocked
# GitHub/API and runner commands; no network access or real credentials.

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT HUP INT TERM

mkdir -p "$TMP_DIR/bin" "$TMP_DIR/runner"
printf 'test-pat\n' > "$TMP_DIR/pat"
chmod 600 "$TMP_DIR/pat"
printf 'stale-registration\n' > "$TMP_DIR/runner/.runner"

cat > "$TMP_DIR/bin/curl" <<'MOCK'
#!/bin/sh
OUTPUT=""
HEADER_FILE=""
printf '%s\n' "$@" > "$CURL_ARGS_FILE"
while [ "$#" -gt 0 ]; do
    case "$1" in
        --output) OUTPUT=$2; shift 2 ;;
        --header)
            case "$2" in
                @*) HEADER_FILE=${2#@} ;;
            esac
            shift 2
            ;;
        --write-out) shift 2 ;;
        *) shift ;;
    esac
done
if [ -n "$HEADER_FILE" ]; then
    cat "$HEADER_FILE" > "$CURL_CONFIG_FILE"
    stat -c '%a' "$HEADER_FILE" > "$CURL_HEADER_MODE_FILE"
fi
CALLS=0
[ ! -f "$CURL_CALLS_FILE" ] || CALLS=$(cat "$CURL_CALLS_FILE")
CALLS=$((CALLS + 1))
printf '%s' "$CALLS" > "$CURL_CALLS_FILE"
if [ "$CALLS" -eq 1 ] && [ -n "${MOCK_FIRST_HTTP_CODE:-}" ]; then
    printf '{"message":"temporary failure"}' > "$OUTPUT"
    printf '%s' "$MOCK_FIRST_HTTP_CODE"
else
    printf '{"token":"mock-registration-token"}' > "$OUTPUT"
    printf '201'
fi
MOCK

cat > "$TMP_DIR/bin/runuser" <<'MOCK'
#!/bin/sh
[ "$1" = "-u" ] && shift 2
[ "$1" = "--" ] && shift
if [ "$1" = "test" ] && [ "$2" = "-r" ]; then
    exit 1
fi
exec "$@"
MOCK

cat > "$TMP_DIR/runner/config.sh" <<'MOCK'
#!/bin/sh
printf '%s\n' "$*" > "$CONFIG_ARGS_FILE"
printf 'fresh-registration\n' > .runner
MOCK

cat > "$TMP_DIR/runner/run.sh" <<'MOCK'
#!/bin/sh
printf 'listener-started\n' > "$LISTENER_FILE"
MOCK

cat > "$TMP_DIR/bin/python3" <<'MOCK'
#!/bin/sh
echo "Python 3 test"
MOCK

cat > "$TMP_DIR/bin/id" <<'MOCK'
#!/bin/sh
echo 0
MOCK

cat > "$TMP_DIR/bin/findmnt" <<'MOCK'
#!/bin/sh
[ "${MOCK_MOUNT_OPTIONS:-ro,relatime}" = "ro,relatime" ] || exit 1
echo "${MOCK_MOUNT_OPTIONS:-ro,relatime}"
MOCK

chmod +x "$TMP_DIR/bin/"* "$TMP_DIR/runner/config.sh" "$TMP_DIR/runner/run.sh"

PATH="$TMP_DIR/bin:$PATH" \
MOCK_MOUNT_OPTIONS="ro,relatime" \
PAT_FILE="$TMP_DIR/pat" \
RUNNER_DIR="$TMP_DIR/runner" \
AIRFLOW_REPO_PATH="$TMP_DIR/nonexistent-airflow" \
CONFIG_ARGS_FILE="$TMP_DIR/config-args" \
LISTENER_FILE="$TMP_DIR/listener" \
CURL_ARGS_FILE="$TMP_DIR/curl-args" \
CURL_CONFIG_FILE="$TMP_DIR/curl-config" \
CURL_CALLS_FILE="$TMP_DIR/curl-calls" \
CURL_HEADER_MODE_FILE="$TMP_DIR/curl-header-mode" \
MOCK_FIRST_HTTP_CODE=500 \
GITHUB_ORG="air-ltd" \
HOSTNAME="runner-test-1" \
RETRY_DELAY_SECONDS=0 \
MAX_REGISTER_ATTEMPTS=2 \
sh "$SCRIPT_DIR/entrypoint.sh"

grep -q '^fresh-registration$' "$TMP_DIR/runner/.runner"
grep -q -- '--ephemeral' "$TMP_DIR/config-args"
grep -q -- '--disableupdate' "$TMP_DIR/config-args"
grep -q -- '--replace' "$TMP_DIR/config-args"
grep -q '^listener-started$' "$TMP_DIR/listener"
if grep -Fq 'test-pat' "$TMP_DIR/curl-args"; then
    echo "FAIL: PAT appeared in curl command-line arguments." >&2
    exit 1
fi
grep -Fq 'Authorization: Bearer test-pat' "$TMP_DIR/curl-config"
grep -q '^600$' "$TMP_DIR/curl-header-mode"
grep -q '^2$' "$TMP_DIR/curl-calls"

echo "PASS: stale state refreshed; private header file used; transient API failure retried; listener started."
