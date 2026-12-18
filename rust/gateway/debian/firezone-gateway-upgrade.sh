#!/usr/bin/env bash

# Upgrades the Gateway to the newest release once its staged rollout includes this Gateway.

set -euo pipefail

RELEASES_URL="${FIREZONE_RELEASES_URL:-https://rest-api.firezone.dev/releases}"
GATEWAY_ID_FILE="${FIREZONE_GATEWAY_STATE_DIR:-/var/lib/firezone}/gateway_id"

releases=$(curl --fail --silent --show-error --max-time 30 "$RELEASES_URL")

latest=$(sed -n 's/.*"gateway":"\([^"]*\)".*/\1/p' <<<"$releases")
if [ -z "$latest" ]; then
    echo "No Gateway version in the response from $RELEASES_URL" >&2
    exit 1
fi

rollout=$(sed -n 's/.*"gateway_rollout":\([0-9]*\).*/\1/p' <<<"$releases")
rollout="${rollout:-100}"

installed=$(dpkg-query --showformat='${Version}' --show firezone-gateway)
if ! dpkg --compare-versions "$latest" gt "$installed"; then
    echo "Installed version $installed is up to date (latest is $latest)"
    exit 0
fi

id=$(sed -n 's/.*"id":"\([^"]*\)".*/\1/p' "$GATEWAY_ID_FILE")
if [ -z "$id" ]; then
    echo "No Gateway ID in $GATEWAY_ID_FILE" >&2
    exit 1
fi

# Same bucketing as the GUI Client: the first two bytes of the hash, big-endian, modulo 100.
hash=$(printf '%s/%s' "$id" "$latest" | sha256sum)
bucket=$((16#${hash:0:4} % 100))

if [ "$bucket" -ge "$rollout" ]; then
    echo "Skipping $latest: rollout is at $rollout% and this Gateway is in bucket $bucket"
    exit 0
fi

echo "Upgrading from $installed to $latest: rollout is at $rollout% and this Gateway is in bucket $bucket"
apt-get update
apt-get install -y --only-upgrade "firezone-gateway=$latest"
