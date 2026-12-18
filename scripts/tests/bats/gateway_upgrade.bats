#!/usr/bin/env bats

UPGRADE="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)/rust/gateway/debian/firezone-gateway-upgrade.sh"

load test_helper

setup() {
    setup_mock_dir

    export FIREZONE_GATEWAY_STATE_DIR="$BATS_TEST_TMPDIR/state"
    export RELEASES_BODY="$BATS_TEST_TMPDIR/releases.json"
    export APT_CALLS_LOG="$BATS_TEST_TMPDIR/apt_calls.log"
    export INSTALLED_VERSION="1.6.6"
    mkdir -p "$FIREZONE_GATEWAY_STATE_DIR"
    printf '{"id":"derived-id"}' >"$FIREZONE_GATEWAY_STATE_DIR/gateway_id"

    cat >"$MOCK_DIR/curl" <<'MOCK'
#!/usr/bin/env bash
cat "$RELEASES_BODY"
MOCK

    cat >"$MOCK_DIR/dpkg-query" <<'MOCK'
#!/usr/bin/env bash
echo -n "$INSTALLED_VERSION"
MOCK

    # `dpkg --compare-versions a gt b`
    cat >"$MOCK_DIR/dpkg" <<'MOCK'
#!/usr/bin/env bash
[ "$2" != "$4" ] && [ "$(printf '%s\n%s\n' "$2" "$4" | sort -V | tail -n1)" = "$2" ]
MOCK

    cat >"$MOCK_DIR/apt-get" <<'MOCK'
#!/usr/bin/env bash
echo "apt-get $*" >>"$APT_CALLS_LOG"
MOCK

    chmod +x "$MOCK_DIR/curl" "$MOCK_DIR/dpkg-query" "$MOCK_DIR/dpkg" "$MOCK_DIR/apt-get"
}

# The bucket of `derived-id` for 1.6.7 is 10.
@test "gateway upgrade: installs the exact version when in the rollout" {
    printf '{"gateway":"1.6.7","gui":"1.5.23","gateway_rollout":11}' >"$RELEASES_BODY"

    run bash "$UPGRADE"
    [ "$status" -eq 0 ]

    grep -qx 'apt-get install -y --only-upgrade firezone-gateway=1.6.7' "$APT_CALLS_LOG"
}

@test "gateway upgrade: skips when outside the rollout" {
    printf '{"gateway":"1.6.7","gateway_rollout":10}' >"$RELEASES_BODY"

    run bash "$UPGRADE"
    [ "$status" -eq 0 ]

    [[ "$output" == *"bucket 10"* ]]
    [ ! -e "$APT_CALLS_LOG" ]
}

@test "gateway upgrade: upgrades everyone without a rollout field" {
    printf '{"gateway":"1.6.7","gui_rollout":2}' >"$RELEASES_BODY"

    run bash "$UPGRADE"
    [ "$status" -eq 0 ]

    grep -qx 'apt-get install -y --only-upgrade firezone-gateway=1.6.7' "$APT_CALLS_LOG"
}

@test "gateway upgrade: does nothing when up to date" {
    export INSTALLED_VERSION="1.6.7"
    printf '{"gateway":"1.6.7","gateway_rollout":100}' >"$RELEASES_BODY"

    run bash "$UPGRADE"
    [ "$status" -eq 0 ]

    [ ! -e "$APT_CALLS_LOG" ]
}

@test "gateway upgrade: does nothing when installed version is newer" {
    export INSTALLED_VERSION="1.6.10"
    printf '{"gateway":"1.6.7","gateway_rollout":100}' >"$RELEASES_BODY"

    run bash "$UPGRADE"
    [ "$status" -eq 0 ]

    [ ! -e "$APT_CALLS_LOG" ]
}

# Expected buckets come from `rollout_bucket` in `rust/gui-client/client/src/updates.rs`.
@test "gateway upgrade: bucket matches the GUI Client" {
    for case in "derived-id 1.6.7 10" "a1b2c3 1.6.8 84" "00000000000000000000000000000000 2.0.0 75"; do
        read -r id version bucket <<<"$case"
        printf '{"id":"%s"}' "$id" >"$FIREZONE_GATEWAY_STATE_DIR/gateway_id"
        printf '{"gateway":"%s","gateway_rollout":0}' "$version" >"$RELEASES_BODY"

        run bash "$UPGRADE"
        [ "$status" -eq 0 ]
        [[ "$output" == *"bucket $bucket" ]]
    done
}
