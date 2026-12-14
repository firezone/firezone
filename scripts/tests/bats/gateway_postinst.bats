#!/usr/bin/env bats

POSTINST="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)/rust/gateway/debian/postinst"

load test_helper

setup() {
    mock_systemd_sysusers
    mock_gateway_postinst_commands

    export FIREZONE_GATEWAY_STATE_DIR="$BATS_TEST_TMPDIR/var/lib/firezone"
    export FIREZONE_GATEWAY_CONFIG_DIR="$BATS_TEST_TMPDIR/etc/firezone"
    mkdir -p "$FIREZONE_GATEWAY_CONFIG_DIR"
}

mock_gateway_postinst_commands() {
    setup_mock_dir

    cat >"$MOCK_DIR/systemd-id128" <<'MOCK'
#!/usr/bin/env bash
echo "derived-id"
MOCK

    # `install -d` with an owner needs root: keep only the directory.
    cat >"$MOCK_DIR/install" <<'MOCK'
#!/usr/bin/env bash
mkdir -p "${@: -1}"
MOCK

    cat >"$MOCK_DIR/chown" <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK

    chmod +x "$MOCK_DIR/systemd-id128" "$MOCK_DIR/install" "$MOCK_DIR/chown"
}

@test "gateway postinst: writes the derived ID to the state directory on install" {
    run bash "$POSTINST"
    [ "$status" -eq 0 ]

    [ "$(cat "$FIREZONE_GATEWAY_STATE_DIR/gateway_id")" = '{"id":"derived-id"}' ]
    ! grep -q FIREZONE_ID "$FIREZONE_GATEWAY_CONFIG_DIR/gateway-preset-env"
}

@test "gateway postinst: moves the ID out of FIREZONE_ID on upgrade" {
    printf 'FIREZONE_ID=derived-id\n' >"$FIREZONE_GATEWAY_CONFIG_DIR/gateway-preset-env"
    mkdir -p "$FIREZONE_GATEWAY_STATE_DIR"
    printf '{"id":"generated-id"}' >"$FIREZONE_GATEWAY_STATE_DIR/gateway_id"

    run bash "$POSTINST"
    [ "$status" -eq 0 ]

    [ "$(cat "$FIREZONE_GATEWAY_STATE_DIR/gateway_id")" = '{"id":"derived-id"}' ]
    ! grep -q FIREZONE_ID "$FIREZONE_GATEWAY_CONFIG_DIR/gateway-preset-env"
}

@test "gateway postinst: keeps an existing ID on a later upgrade" {
    printf '# managed\n' >"$FIREZONE_GATEWAY_CONFIG_DIR/gateway-preset-env"
    mkdir -p "$FIREZONE_GATEWAY_STATE_DIR"
    printf '{"id":"existing-id"}' >"$FIREZONE_GATEWAY_STATE_DIR/gateway_id"

    run bash "$POSTINST"
    [ "$status" -eq 0 ]

    [ "$(cat "$FIREZONE_GATEWAY_STATE_DIR/gateway_id")" = '{"id":"existing-id"}' ]
}
