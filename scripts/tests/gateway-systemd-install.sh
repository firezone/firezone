#!/usr/bin/env bash

# Installs the newest Gateway release with scripts/gateway-systemd-install.sh,
# then runs the script again without a token to upgrade to the given Gateway
# binary, the way the upgrade docs tell users to. The Gateway must reach the
# portal at FIREZONE_API_URL after both runs.

set -euo pipefail

binary=$1
script=scripts/gateway-systemd-install.sh
version=$("$binary" --version | awk '{ print $2 }')
health_check_addr=127.0.0.1:18080

: "${FIREZONE_TOKEN:?FIREZONE_TOKEN is required}"
: "${FIREZONE_API_URL:?FIREZONE_API_URL is required}"

previous=$(sed -n '/^GATEWAY_CHECKSUMS="$/,/^"$/p' "$script" | awk 'NF == 4 { print $1; exit }')
previous_sha256=$(sed -n '/^GATEWAY_CHECKSUMS="$/,/^"$/p' "$script" | awk 'NF == 4 { print $2; exit }')
latest_sha256=$(sha256sum "$binary" | awk '{ print $1 }')

# Serve the binary the way the download site does. Only x86_64 is installed
# here, so its checksum stands in for the other architectures.
dl=$(mktemp -d)
mkdir -p "$dl/$version"
cp "$binary" "$dl/$version/x86_64"
python3 -m http.server 8000 --bind 127.0.0.1 --directory "$dl" >/dev/null 2>&1 &
server=$!
trap 'kill $server' EXIT

# The portal already listens on port 8080.
sudo mkdir -p /etc/systemd/system/firezone-gateway.service.d
printf '[Service]\nEnvironment="HEALTH_CHECK_ADDR=%s"\n' "$health_check_addr" |
    sudo tee /etc/systemd/system/firezone-gateway.service.d/health-check.conf >/dev/null

wait_ready() {
    for _ in $(seq 60); do
        if curl -fsS "http://$health_check_addr/readyz" >/dev/null; then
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

echo "Upgrading Gateway to $version"
env -u FIREZONE_TOKEN \
    FIREZONE_ARTIFACT_BASE_URL=http://127.0.0.1:8000 \
    FIREZONE_GATEWAY_CHECKSUMS="$version $latest_sha256 $latest_sha256 $latest_sha256" \
    bash "$script"
expect_binary "$latest_sha256"
systemctl is-active --quiet firezone-gateway
wait_ready
