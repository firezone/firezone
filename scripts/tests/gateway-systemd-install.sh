#!/usr/bin/env bash

# Installs the previous Gateway release with scripts/gateway-systemd-install.sh,
# then runs the script again without a token to upgrade to the newest release,
# the way the upgrade docs tell users to. The Gateway must reach the portal
# after both runs.

set -euo pipefail

script=scripts/gateway-systemd-install.sh

: "${FIREZONE_TOKEN:?FIREZONE_TOKEN is required}"

checksums=$(sed -n '/^GATEWAY_CHECKSUMS="$/,/^"$/p' "$script" | awk 'NF == 4')
read -r latest latest_sha256 _ _ <<<"$(sed -n 1p <<<"$checksums")"
read -r previous previous_sha256 _ _ <<<"$(sed -n 2p <<<"$checksums")"

wait_ready() {
    for _ in $(seq 60); do
        if curl -fsS http://127.0.0.1:8080/readyz >/dev/null; then
            return 0
        fi
        sleep 2
    done

    echo "Gateway did not connect to the portal" >&2
    return 1
}

expect_binary() {
    local expected=$1
    local actual

    actual=$(sudo sha256sum /opt/firezone/bin/firezone-gateway | awk '{ print $1 }')
    if [ "$actual" != "$expected" ]; then
        echo "Installed binary is $actual, expected $expected" >&2
        return 1
    fi
}

echo "Installing Gateway $previous"
FIREZONE_VERSION="$previous" bash "$script"
expect_binary "$previous_sha256"
wait_ready

echo "Upgrading Gateway to $latest"
env -u FIREZONE_TOKEN bash "$script"
expect_binary "$latest_sha256"
systemctl is-active --quiet firezone-gateway
wait_ready
