#!/usr/bin/env bash

# Starts the newest Gateway release as ghcr.io/firezone/gateway:1, the tag the
# docs tell users to run, then upgrades it to the given image with
# scripts/gateway-docker-upgrade.sh. The Gateway must reach the portal at
# FIREZONE_API_URL before and after the upgrade.

set -euo pipefail

script=$PWD/scripts/gateway-docker-upgrade.sh
image=ghcr.io/firezone/gateway
target=$1

: "${FIREZONE_TOKEN:?FIREZONE_TOKEN is required}"
: "${FIREZONE_API_URL:?FIREZONE_API_URL is required}"

previous=$(sed -n '/^GATEWAY_CHECKSUMS="$/,/^"$/p' scripts/gateway-systemd-install.sh | awk 'NF == 4 { print $1; exit }')

wait_ready() {
    local ip

    for _ in $(seq 60); do
        ip=$(docker inspect --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' firezone-gateway)
        if [ -n "$ip" ] && curl -fsS "http://$ip:8080/readyz" >/dev/null; then
            return 0
        fi
        sleep 2
    done

    echo "Gateway did not connect to the portal" >&2
    return 1
}

echo "Starting Gateway $previous"
docker pull "$image:$previous"
docker tag "$image:$previous" "$image:1"
previous_id=$(docker image inspect --format '{{.Id}}' "$image:1")

docker run -d \
    --restart=unless-stopped \
    --health-cmd="ip link | grep tun-firezone" \
    --name=firezone-gateway \
    --cap-add=NET_ADMIN \
    --env FIREZONE_ID="$(head -c 32 /dev/urandom | sha256sum | cut -d' ' -f1)" \
    --env FIREZONE_TOKEN \
    --env FIREZONE_API_URL \
    --sysctl net.ipv4.ip_forward=1 \
    --sysctl net.ipv4.conf.all.src_valid_mark=1 \
    --sysctl net.ipv6.conf.all.disable_ipv6=0 \
    --sysctl net.ipv6.conf.all.forwarding=1 \
    --sysctl net.ipv6.conf.default.forwarding=1 \
    --device="/dev/net/tun:/dev/net/tun" \
    --volume /var/lib/firezone:/var/lib/firezone \
    "$image:1"
wait_ready

echo "Upgrading Gateway"
# The upgrade script writes its env file to the working directory.
(cd "$(mktemp -d)" && FIREZONE_IMAGE="$target" bash "$script")

running_id=$(docker inspect --format '{{.Image}}' firezone-gateway)
latest_id=$(docker image inspect --format '{{.Id}}' "$target")
if [ "$running_id" = "$previous_id" ] || [ "$running_id" != "$latest_id" ]; then
    echo "Gateway runs $running_id, expected $latest_id" >&2
    exit 1
fi
wait_ready
