#!/usr/bin/env bats

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"

setup() {
    export WORK_DIR="$BATS_TEST_TMPDIR/repo"
    mkdir -p "$WORK_DIR/scripts"
    cp "$SCRIPT_DIR/scripts/bump-versions.sh" "$SCRIPT_DIR/scripts/gateway-systemd-install.sh" "$WORK_DIR/scripts/"
    cd "$WORK_DIR" || return
}

checksum() {
    printf '%064x' "$1"
}

checksum_rows() {
    sed -n '/^GATEWAY_CHECKSUMS="$/,/^"$/p' scripts/gateway-systemd-install.sh | sed '1d;$d'
}

@test "bump-versions: adds a new gateway release at the top of the checksum table" {
    run scripts/bump-versions.sh update_gateway_checksums 9.9.9 "$(checksum 1)" "$(checksum 2)" "$(checksum 3)"

    [ "$status" -eq 0 ]
    [ "$(checksum_rows | head -n 1)" = "9.9.9 $(checksum 1) $(checksum 2) $(checksum 3)" ]
    [ "$(checksum_rows | grep -c '^1\.6\.5 ')" -eq 1 ]
}

@test "bump-versions: replaces an existing row for the same gateway version" {
    scripts/bump-versions.sh update_gateway_checksums 9.9.9 "$(checksum 1)" "$(checksum 2)" "$(checksum 3)"
    run scripts/bump-versions.sh update_gateway_checksums 9.9.9 "$(checksum 4)" "$(checksum 5)" "$(checksum 6)"

    [ "$status" -eq 0 ]
    [ "$(checksum_rows | grep -c '^9\.9\.9 ')" -eq 1 ]
    [ "$(checksum_rows | head -n 1)" = "9.9.9 $(checksum 4) $(checksum 5) $(checksum 6)" ]
}

@test "bump-versions: rejects an invalid gateway checksum" {
    run scripts/bump-versions.sh update_gateway_checksums 9.9.9 "not-a-checksum" "$(checksum 2)" "$(checksum 3)"

    [ "$status" -ne 0 ]
    [[ "$output" == *"Invalid gateway checksum"* ]]
    [ "$(checksum_rows | grep -c '^9\.9\.9 ')" -eq 0 ]
}
