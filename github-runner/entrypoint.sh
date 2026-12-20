#!/bin/sh

# GitHub Actions Self-Hosted Runner - Entrypoint Script
# Ephemeral runners are removed by GitHub after one job (or after 1 day
# without connecting). Always obtain a fresh registration on container start.
#
# This entrypoint runs as root only for secret handling and volume ownership.
# The runner and workflow jobs run as the unprivileged ubuntu user.

set -eu

PAT_FILE=${PAT_FILE:-/tmp/pat}
RUNNER_DIR=${RUNNER_DIR:-/actions-runner}
RUNNER_GROUP=${RUNNER_GROUP:-}
MAX_REGISTER_ATTEMPTS=${MAX_REGISTER_ATTEMPTS:-5}
RETRY_DELAY_SECONDS=${RETRY_DELAY_SECONDS:-5}

log() {
    echo "[$(date)]: $*"
}

check_prerequisites() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "Error: entrypoint must start as root to protect the registration PAT." >&2
        exit 1
    fi

    if [ -L "$PAT_FILE" ] || [ ! -f "$PAT_FILE" ] || [ ! -r "$PAT_FILE" ]; then
        echo "Error: $PAT_FILE is missing, is a symlink, or is unreadable by root. Ensure the PAT is mounted as a regular file." >&2
        exit 1
    fi

    # Require a root-owned file with no group/other permission bits. The
    # unprivileged runner identity must also be unable to read it (including
    # through ACLs), and must not be able to replace it via any parent directory.
    if ! PAT_OWNER_UID=$(stat -c '%u' "$PAT_FILE" 2>/dev/null); then
        echo "Error: unable to determine ownership of $PAT_FILE." >&2
        exit 1
    fi
    if [ "$PAT_OWNER_UID" != "0" ]; then
        echo "Error: $PAT_FILE must be owned by root (UID 0)." >&2
        exit 1
    fi

    if ! PAT_MODE=$(stat -c '%a' "$PAT_FILE" 2>/dev/null); then
        echo "Error: unable to determine permissions of $PAT_FILE." >&2
        exit 1
    fi
    if [ $((0$PAT_MODE & 077)) -ne 0 ]; then
        echo "Error: $PAT_FILE grants group or other permissions; use root-only mode such as 0400." >&2
        exit 1
    fi

    # Inspect the containing mount without touching the secret file or
    # changing its metadata. The PAT must be supplied through a read-only mount.
    if ! MOUNT_OPTIONS=$(findmnt -n -o OPTIONS --target "$PAT_FILE" 2>/dev/null); then
        echo "Error: unable to determine mount options for $PAT_FILE." >&2
        exit 1
    fi
    case ",$MOUNT_OPTIONS," in
        *,ro,*) log "OK: $PAT_FILE is on a read-only mount" ;;
        *)
            echo "Error: $PAT_FILE is on a writable mount; mount the PAT read-only." >&2
            exit 1
            ;;
    esac

    if runuser -u ubuntu -- test -r "$PAT_FILE"; then
        echo "Error: runner user (UID 1000) can read $PAT_FILE; refusing to start." >&2
        exit 1
    fi
    log "OK: runner user cannot read $PAT_FILE."

    PAT_PARENT=$(dirname "$PAT_FILE")
    while :; do
        if runuser -u ubuntu -- test -w "$PAT_PARENT"; then
            # A sticky, non-runner-owned directory (for example /tmp) prevents
            # the runner from unlinking/replacing root-owned entries even when
            # the directory itself is writable.
            if ! PARENT_META=$(stat -c '%u %a' "$PAT_PARENT" 2>/dev/null); then
                echo "Error: unable to verify permissions of parent directory $PAT_PARENT." >&2
                exit 1
            fi
            set -- $PARENT_META
            PARENT_OWNER_UID=$1
            PARENT_MODE=$2
            if [ "$PARENT_OWNER_UID" = "1000" ] || [ $((0$PARENT_MODE & 01000)) -eq 0 ]; then
                echo "Error: runner user can replace entries through writable parent directory $PAT_PARENT." >&2
                exit 1
            fi
        fi
        [ "$PAT_PARENT" = "/" ] && break
        PAT_PARENT=$(dirname "$PAT_PARENT")
    done
    log "OK: runner user cannot replace $PAT_FILE through its parent directories."

    case "$RUNNER_GROUP" in
        general-private|dwh-host-access) ;;
        *)
            echo "Error: RUNNER_GROUP must be general-private or dwh-host-access." >&2
            exit 1
            ;;
    esac

    if [ -z "${GITHUB_ORG:-}" ]; then
        echo "Error: GITHUB_ORG environment variable is required." >&2
        exit 1
    fi

    if [ ! -x "$RUNNER_DIR/config.sh" ] || [ ! -x "$RUNNER_DIR/run.sh" ]; then
        echo "Error: runner software not found in $RUNNER_DIR." >&2
        exit 1
    fi
}

request_registration_token() {
    # Keep credentials and token responses out of logs and process arguments.
    PAT=$(tr -d '\r\n' < "$PAT_FILE")
    if [ -z "$PAT" ]; then
        echo "Error: PAT file is empty." >&2
        return 1
    fi

    URL="https://api.github.com/orgs/${GITHUB_ORG}/actions/runners/registration-token"
    RESPONSE_FILE=$(mktemp)
    HEADER_FILE=$(mktemp)
    chmod 600 "$RESPONSE_FILE" "$HEADER_FILE"
    HTTP_CODE=""

    # Store the authorisation header in a private temporary file. Passing it
    # with curl's @file syntax keeps the PAT out of argv and avoids generating
    # curl configuration syntax from secret material.
    if ! printf 'Authorization: Bearer %s\n' "$PAT" > "$HEADER_FILE"; then
        rm -f "$HEADER_FILE" "$RESPONSE_FILE"
        unset PAT
        echo "Error: unable to prepare registration-token request." >&2
        return 1
    fi
    unset PAT

    # Do not negate this command: $? in the else branch must retain curl's
    # actual non-zero exit status for accurate diagnostics.
    if HTTP_CODE=$(curl --silent --show-error --output "$RESPONSE_FILE" \
        --write-out '%{http_code}' --request POST \
        --header "@$HEADER_FILE" \
        --header "Accept: application/vnd.github+json" \
        --header "X-GitHub-Api-Version: 2022-11-28" \
        "$URL"); then
        :
    else
        CURL_STATUS=$?
        rm -f "$HEADER_FILE" "$RESPONSE_FILE"
        echo "Registration-token request failed (curl exit $CURL_STATUS)." >&2
        return 1
    fi
    rm -f "$HEADER_FILE"

    case "$HTTP_CODE" in
        201)
            TOKEN=$(jq -er '.token | select(type == "string" and length > 0)' "$RESPONSE_FILE" 2>/dev/null || true)
            rm -f "$RESPONSE_FILE"
            if [ -z "$TOKEN" ]; then
                echo "GitHub returned HTTP 201 without a registration token." >&2
                return 1
            fi
            ;;
        429|5??)
            echo "GitHub registration-token API returned HTTP $HTTP_CODE; will retry." >&2
            rm -f "$RESPONSE_FILE"
            return 1
            ;;
        *)
            echo "GitHub registration-token API returned HTTP $HTTP_CODE; check PAT permissions and organisation access." >&2
            rm -f "$RESPONSE_FILE"
            return 2
            ;;
    esac
}

register_runner() {
    ATTEMPT=1
    while [ "$ATTEMPT" -le "$MAX_REGISTER_ATTEMPTS" ]; do
        log "Requesting fresh runner registration (attempt $ATTEMPT/$MAX_REGISTER_ATTEMPTS)..."

        if request_registration_token; then
            RUNNER_NAME=${HOSTNAME:-$(hostname)}
            CONFIG_URL="https://github.com/${GITHUB_ORG}"

            # Runner configuration creates local registration files. Remove
            # only those generated files so a restart can write fresh state.
            # Keep the runner binaries and installation tree root-owned.
            rm -f "$RUNNER_DIR/.runner" "$RUNNER_DIR/.credentials" \
                "$RUNNER_DIR/.credentials_rsaparams" "$RUNNER_DIR/.env" \
                "$RUNNER_DIR/.path"

            # The upstream Runner.Listener configuration interface documents
            # --token as a required string option and exposes no stdin/file or
            # environment alternative. Keep this short-lived token only for
            # this configuration invocation; the listener uses its generated
            # credentials after configuration completes.
            # Temporarily make only the runner root directory writable by the
            # dedicated account. This avoids recursively changing ownership of
            # the runner installation (which can trigger expensive overlayfs
            # copy-up). No job is running during this configuration window.
            mkdir -p "$RUNNER_DIR/_work" "$RUNNER_DIR/_diag"
            chown ubuntu:ubuntu "$RUNNER_DIR"
            chmod 775 "$RUNNER_DIR"
            chown ubuntu:ubuntu "$RUNNER_DIR/_work" "$RUNNER_DIR/_diag"

            if (cd "$RUNNER_DIR" && runuser -u ubuntu -- ./config.sh --url "$CONFIG_URL" --runnergroup "$RUNNER_GROUP" --unattended \
                --replace --token "$TOKEN" --name "$RUNNER_NAME" \
                --ephemeral --disableupdate); then
                # Restore a root-owned installation directory. The runner
                # account retains group access to installation files; the
                # sticky bit protects root-owned entries. The local .runner
                # marker is an intentional exception: it is runner-owned so
                # Runner.Listener can unlink it during ephemeral cleanup.
                chown root:ubuntu "$RUNNER_DIR"
                # run.sh creates run-helper.sh in the runner root at startup.
                # Group write plus the sticky bit permits ubuntu to create and
                # replace its own temporary files, but prevents it from
                # removing or renaming root-owned installation/state files.
                chmod 1775 "$RUNNER_DIR"
                # Protect every root-level file generated by config.sh while
                # retaining group read access for the runner listener.
                # Runtime credentials belong to the listener account. The
                # ephemeral listener removes these files after its job; making
                # them root-owned inside a sticky directory prevents that
                # cleanup and causes Runner.Listener to exit with access denied.
                # Runner.Listener removes .runner as part of ephemeral
                # shutdown, just as it removes its credential files. It must
                # own this local registration marker to unlink it from the
                # sticky runner directory. Workflow code shares this UID and
                # can therefore alter .runner during its own job; the marker
                # is local metadata, not an installation executable or secret.
                if [ -f "$RUNNER_DIR/.runner" ]; then
                    chown ubuntu:ubuntu "$RUNNER_DIR/.runner"
                    chmod 600 "$RUNNER_DIR/.runner"
                fi
                for state_file in .env .path; do
                    if [ -f "$RUNNER_DIR/$state_file" ]; then
                        chown root:ubuntu "$RUNNER_DIR/$state_file"
                        chmod 640 "$RUNNER_DIR/$state_file"
                    fi
                done
                for credential_file in .credentials .credentials_rsaparams; do
                    if [ -f "$RUNNER_DIR/$credential_file" ]; then
                        chown ubuntu:ubuntu "$RUNNER_DIR/$credential_file"
                        chmod 600 "$RUNNER_DIR/$credential_file"
                    fi
                done
                unset PAT TOKEN
                log "Runner registered successfully as $RUNNER_NAME; installation files and protected state are root-owned."
                return 0
            fi
            unset TOKEN
            echo "Runner configuration failed; a fresh token will be requested." >&2
        else
            REQUEST_STATUS=$?
            if [ "$REQUEST_STATUS" -eq 2 ]; then
                unset PAT
                return 1
            fi
        fi

        if [ "$ATTEMPT" -lt "$MAX_REGISTER_ATTEMPTS" ]; then
            # POSIX sh arithmetic has no exponentiation operator. Build the
            # capped exponential delay iteratively for dash/BusyBox portability.
            DELAY=$RETRY_DELAY_SECONDS
            BACKOFF_STEP=1
            while [ "$BACKOFF_STEP" -lt "$ATTEMPT" ] && [ "$DELAY" -lt 60 ]; do
                DELAY=$((DELAY * 2))
                [ "$DELAY" -le 60 ] || DELAY=60
                BACKOFF_STEP=$((BACKOFF_STEP + 1))
            done
            log "Retrying registration in ${DELAY}s."
            sleep "$DELAY"
        fi
        ATTEMPT=$((ATTEMPT + 1))
    done

    unset PAT TOKEN
    echo "Error: unable to register runner after $MAX_REGISTER_ATTEMPTS attempts." >&2
    return 1
}

main() {
    echo ""
    echo "####################### Starting Container #######################"
    python3 --version
    log "Entrypoint running as root; runner jobs will run as ubuntu."

    check_prerequisites

    # A .runner file is only local state. GitHub automatically deletes
    # ephemeral registrations after a job and after one day disconnected.
    # Never trust a persisted .runner file across container starts.
    if [ -f "$RUNNER_DIR/.runner" ]; then
        log "Found previous local runner state; refreshing registration."
    else
        log "No existing runner configuration; registering."
    fi

    register_runner

    log "Starting ephemeral runner listener as ubuntu..."
    cd "$RUNNER_DIR"
    exec runuser -u ubuntu -- ./run.sh
}

main "$@"
