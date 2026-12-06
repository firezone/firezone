#!/usr/bin/env bats

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
SCRIPT="$SCRIPT_DIR/scripts/gateway-systemd-install.sh"

setup() {
    export TEST_ROOT="$BATS_TEST_TMPDIR/root"
    export MOCK_DIR="$BATS_TEST_TMPDIR/mocks"
    export PATH="$MOCK_DIR:$PATH"

    mkdir -p "$TEST_ROOT" "$MOCK_DIR"

    create_sudo_mock
    create_id_mock
    create_systemctl_mock
    create_chown_mock
}

create_sudo_mock() {
    cat >"$MOCK_DIR/sudo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

map_path() {
    case "$1" in
        /etc/* | /usr/local/* | /var/lib/*)
            printf '%s%s' "$TEST_ROOT" "$1"
            ;;
        *)
            printf '%s' "$1"
            ;;
    esac
}

cmd=$1
shift

case "$cmd" in
    systemctl)
        echo "systemctl $*" >>"$TEST_ROOT/sudo-systemctl.log"
        ;;
    groupadd | useradd | usermod)
        exit 0
        ;;
    test)
        mapped=()
        for arg in "$@"; do
            mapped+=("$(map_path "$arg")")
        done
        command test "${mapped[@]}"
        ;;
    install)
        if [ "${1:-}" = "-d" ]; then
            dest=$(map_path "${*: -1}")
            mkdir -p "$dest"
            if [ "${2:-}" = "-m" ]; then
                chmod "$3" "$dest"
            fi
        else
            echo "unexpected install command: install $*" >&2
            exit 1
        fi
        ;;
    sh)
        if [ "${1:-}" != "-c" ]; then
            echo "unexpected sh command: sh $*" >&2
            exit 1
        fi

        script=$2
        shift 2

        mapped_args=()
        for arg in "$@"; do
            mapped_args+=("$(map_path "$arg")")
        done

        PATH="$MOCK_DIR:$PATH" command sh -c "$script" "${mapped_args[@]}"
        ;;
    tee)
        dest=$(map_path "$1")
        mkdir -p "$(dirname "$dest")"
        cat >"$dest"
        ;;
    chown)
        echo "chown $*" >>"$TEST_ROOT/sudo-chown.log"
        ;;
    chmod)
        mode=$1
        dest=$(map_path "$2")
        chmod "$mode" "$dest"
        ;;
    *)
        echo "unexpected sudo command: $cmd $*" >&2
        exit 1
        ;;
esac
EOF
    chmod +x "$MOCK_DIR/sudo"
}

create_id_mock() {
    cat >"$MOCK_DIR/id" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "-u" ] && [ "${2:-}" = "firezone" ]; then
    exit 1
fi

command id "$@"
EOF
    chmod +x "$MOCK_DIR/id"
}

create_systemctl_mock() {
    cat >"$MOCK_DIR/systemctl" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    echo "systemd ${MOCK_SYSTEMD_VERSION:-255}"
    exit 0
fi

exit 0
EOF
    chmod +x "$MOCK_DIR/systemctl"
}

create_chown_mock() {
    cat >"$MOCK_DIR/chown" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    chmod +x "$MOCK_DIR/chown"
}

service_file() {
    echo "$TEST_ROOT/etc/systemd/system/firezone-gateway.service"
}

init_service_file() {
    echo "$TEST_ROOT/etc/systemd/system/firezone-gateway-init.service"
}

token_file() {
    echo "$TEST_ROOT/etc/firezone/gateway-token"
}

init_script() {
    echo "$TEST_ROOT/usr/local/bin/firezone-gateway-init"
}

file_mode() {
    stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"
}

refute_file_contains() {
    local pattern=$1
    local file=$2

    if grep -q -- "$pattern" "$file"; then
        echo "Expected $file not to contain $pattern" >&2
        return 1
    fi
}

@test "gateway-systemd-install: stores token as a systemd credential" {
    run env \
        FIREZONE_ID="test-gateway-id" \
        FIREZONE_NAME="ignored-gateway-name" \
        FIREZONE_TOKEN="test-secret-token" \
        "$SCRIPT"

    [ "$status" -eq 0 ]
    [ -f "$(service_file)" ]
    [ -f "$(token_file)" ]

    grep -q '^LoadCredential=FIREZONE_TOKEN:/etc/firezone/gateway-token$' "$(service_file)"
    grep -q '^Environment="FIREZONE_ID=test-gateway-id"$' "$(service_file)"
    refute_file_contains 'FIREZONE_NAME=' "$(service_file)"
    refute_file_contains 'test-secret-token' "$(service_file)"
    refute_file_contains 'FIREZONE_TOKEN=' "$(service_file)"
    grep -q '^test-secret-token$' "$(token_file)"
    [ "$(file_mode "$(token_file)")" = "400" ]
}

@test "gateway-systemd-install: runs the init script from its own unit" {
    run env \
        FIREZONE_TOKEN="test-secret-token" \
        "$SCRIPT"

    [ "$status" -eq 0 ]
    refute_file_contains '^ExecStartPre=' "$(service_file)"
    grep -q '^Wants=firezone-gateway-init.service$' "$(service_file)"
    grep -q '^After=firezone-gateway-init.service$' "$(service_file)"
    grep -q '^Type=oneshot$' "$(init_service_file)"
    grep -q '^ExecStart=/usr/local/bin/firezone-gateway-init$' "$(init_service_file)"
}

@test "gateway-systemd-install: restarts the Gateway so a re-run applies the new units" {
    run env \
        FIREZONE_TOKEN="test-secret-token" \
        "$SCRIPT"

    [ "$status" -eq 0 ]
    grep -q '^systemctl daemon-reload$' "$TEST_ROOT/sudo-systemctl.log"
    grep -q '^systemctl restart firezone-gateway$' "$TEST_ROOT/sudo-systemctl.log"
    refute_file_contains '^systemctl start' "$TEST_ROOT/sudo-systemctl.log"
}

@test "gateway-systemd-install: installs without FIREZONE_ID and leaves it out of the unit" {
    run env \
        FIREZONE_TOKEN="test-secret-token" \
        "$SCRIPT"

    [ "$status" -eq 0 ]
    [ -f "$(service_file)" ]

    refute_file_contains 'FIREZONE_ID' "$(service_file)"
    grep -q '^StateDirectory=firezone$' "$(service_file)"
    grep -q '^LoadCredential=FIREZONE_TOKEN:/etc/firezone/gateway-token$' "$(service_file)"
}

@test "gateway-systemd-install: unit provisions the state directory" {
    run env \
        FIREZONE_ID="test-gateway-id" \
        FIREZONE_TOKEN="test-secret-token" \
        "$SCRIPT"

    [ "$status" -eq 0 ]

    grep -q '^StateDirectory=firezone$' "$(service_file)"
    grep -q '^StateDirectoryMode=0700$' "$(service_file)"
}

@test "gateway-systemd-install: repairs state directory ownership" {
    run env \
        FIREZONE_TOKEN="test-secret-token" \
        "$SCRIPT"

    [ "$status" -eq 0 ]
    [ -d "$TEST_ROOT/var/lib/firezone" ]
    [ "$(file_mode "$TEST_ROOT/var/lib/firezone")" = "700" ]
    grep -q '^chown -R firezone:firezone /var/lib/firezone$' "$TEST_ROOT/sudo-chown.log"
    grep -q '^chown -R firezone:firezone /var/lib/firezone$' "$(init_script)"
}

@test "gateway-systemd-install: generated init script uses hardcoded artifact URL and verifies checksums" {
    run env \
        FIREZONE_ID="test-gateway-id" \
        FIREZONE_TOKEN="test-secret-token" \
        "$SCRIPT"

    [ "$status" -eq 0 ]
    [ -f "$(init_script)" ]

    grep -q '^ARTIFACT_BASE_URL="https://www.firezone.dev/dl/firezone-gateway"$' "$(init_script)"
    # mark:current-gateway-version
    grep -q '^GATEWAY_VERSION="1.6.6"$' "$(init_script)"
    grep -q 'download_url="$ARTIFACT_BASE_URL/$GATEWAY_VERSION/$arch"' "$(init_script)"
    [ "$(grep -Ec 'expected_sha256="[0-9a-f]{64}"' "$(init_script)")" -eq 3 ]
    grep -q 'failed checksum verification' "$(init_script)"
    refute_file_contains 'CURRENT_GATEWAY_VERSION' "$SCRIPT"
    refute_file_contains 'FIREZONE_VERSION' "$(init_script)"
    refute_file_contains 'FIREZONE_ARTIFACT_URL' "$SCRIPT"
    refute_file_contains 'FIREZONE_ARTIFACT_URL' "$(init_script)"
}

@test "gateway-systemd-install: installs a pinned FIREZONE_VERSION" {
    run env \
        FIREZONE_TOKEN="test-secret-token" \
        FIREZONE_VERSION="1.6.3" \
        "$SCRIPT"

    [ "$status" -eq 0 ]
    grep -q '^GATEWAY_VERSION="1.6.3"$' "$(init_script)"
    grep -q 'expected_sha256="c8e774118539c784b07d3b79217bf3a70913a5a6923ae185f44c0cb19f857cc6"' "$(init_script)"
}

@test "gateway-systemd-install: rejects a FIREZONE_VERSION without a checksum" {
    run env \
        FIREZONE_TOKEN="test-secret-token" \
        FIREZONE_VERSION="9.9.9" \
        "$SCRIPT"

    [ "$status" -ne 0 ]
    [[ "$output" == *"cannot install Firezone Gateway 9.9.9"* ]]
    [[ "$output" == *"1.6.3"* ]]
    [ ! -f "$(service_file)" ]
    [ ! -f "$(token_file)" ]
}

@test "gateway-systemd-install: passes FIREZONE_LOG_FORMAT to the Gateway" {
    run env \
        FIREZONE_TOKEN="test-secret-token" \
        FIREZONE_LOG_FORMAT="json" \
        "$SCRIPT"

    [ "$status" -eq 0 ]
    grep -q '^Environment="FIREZONE_LOG_FORMAT=json"$' "$(service_file)"
    refute_file_contains '^Environment="LOG_FORMAT=' "$(service_file)"
}

@test "gateway-systemd-install: leaves OTLP_GRPC_ENDPOINT out of the unit when unset" {
    run env \
        FIREZONE_TOKEN="test-secret-token" \
        "$SCRIPT"

    [ "$status" -eq 0 ]
    refute_file_contains 'OTLP_GRPC_ENDPOINT' "$(service_file)"
}

@test "gateway-systemd-install: passes OTLP_GRPC_ENDPOINT to the Gateway" {
    run env \
        FIREZONE_TOKEN="test-secret-token" \
        OTLP_GRPC_ENDPOINT="127.0.0.1:4317" \
        "$SCRIPT"

    [ "$status" -eq 0 ]
    grep -q '^Environment="OTLP_GRPC_ENDPOINT=127.0.0.1:4317"$' "$(service_file)"
}

@test "gateway-systemd-install: migrates token and ID from legacy unit" {
    export SERVICE_FILE="$BATS_TEST_TMPDIR/legacy-firezone-gateway.service"
    export TOKEN_FILE="$BATS_TEST_TMPDIR/gateway-token"

    cat >"$SERVICE_FILE" <<'EOF'
[Service]
Environment="FIREZONE_ID=legacy-gateway-id"
Environment="FIREZONE_TOKEN=legacy-secret-token"
EOF

    run "$SCRIPT"

    [ "$status" -eq 0 ]
    grep -q "^LoadCredential=FIREZONE_TOKEN:$TOKEN_FILE$" "$SERVICE_FILE"
    grep -q '^Environment="FIREZONE_ID=legacy-gateway-id"$' "$SERVICE_FILE"
    refute_file_contains 'legacy-secret-token' "$SERVICE_FILE"
    refute_file_contains 'FIREZONE_TOKEN=' "$SERVICE_FILE"
    grep -q '^legacy-secret-token$' "$TOKEN_FILE"
    [ "$(file_mode "$TOKEN_FILE")" = "400" ]
}

@test "gateway-systemd-install: rejects systemd versions without LoadCredential support" {
    run env \
        FIREZONE_ID="test-gateway-id" \
        FIREZONE_TOKEN="test-secret-token" \
        MOCK_SYSTEMD_VERSION="219" \
        "$SCRIPT"

    [ "$status" -ne 0 ]
    [[ "$output" == *"systemd 247 or newer is required"* ]]
    [ ! -f "$(service_file)" ]
    [ ! -f "$(token_file)" ]
}
