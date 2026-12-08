#!/usr/bin/env bash

set -euo pipefail

FIREZONE_ID=${FIREZONE_ID:-}
FIREZONE_TOKEN=${FIREZONE_TOKEN:-}
FIREZONE_API_URL=${FIREZONE_API_URL:-wss://api.firezone.dev}
RUST_LOG=${RUST_LOG:-info}
FIREZONE_VERSION=${FIREZONE_VERSION:-latest}
FIREZONE_ARTIFACT_BASE_URL=${FIREZONE_ARTIFACT_BASE_URL:-https://www.firezone.dev/dl/firezone-gateway}

# The Gateway versions this script can install, newest first. Each row is the
# version and the SHA-256 of its x86_64, aarch64 and armv7 binaries. Release CI
# adds a row for every Gateway release.
GATEWAY_CHECKSUMS="
1.6.6 e1ec3582baf365abb479f80acfa35553a2d85077348cf5abddd66ea52555855e c72e844d3d34b2c0f47c03b5531f29c8a4f025190e1be138a45beba9b9433d14 a21b0f18ae273b31f04f6220b86e8b6fdbac66d6593d2b68e2ea4103026ca793
1.6.5 61257e30246fba6b67bc2029a71c52b3ea2969112a6ce104692c7696e7e57799 156104333bea8c4ca942257b1d7be02bd096aa582aaa88968afb74c37e7681fc 9c565b4c6501ca3d2e6f3820e39247a686c71754fb0bd7c9c8039bc6f5cbcc9c
1.6.4 3af25c212aaea6f6b9a7b9789d96a84a6f8315e6bee60a4de11e989d8879ed3c 1110976293bb7398b9f287e8b283bc1e600b8a07254519e638e9cfdb2e2544e2 4422d00afdfd1c7a7377fcac24cb2339e7af444297db6dcbb4f91a9b0bf803df
1.6.3 c8e774118539c784b07d3b79217bf3a70913a5a6923ae185f44c0cb19f857cc6 8f8ea894db3f4e2bbd8b79957f1075382e0863c220c82263563d0eb6d436bd1f 7dce114a1b6035412289958a1b1a14f224d03700dc541a249a580f37d96c3988
1.6.2 a5a4e2c3c0ca5571297324bacfc83f7163b1c1909003468bb9a522b5961f8390 e103d6eae61e11d65786d20d930224607b6c2812d7fbaa700995ad9f5ed2bdae 84e127633f04134f3f94d55fcebf381fce07d235c867cb6a9109f80769d174cd
1.6.1 fa9972a38e0c49da5265759d8fe4b0ce7d168b03c1968d9bf432e49d18bc3ee2 d16d35d4af6a3ac951befd939be4a629557ccb47abe5fe1915982c3a0008b01f f21ede3549989ad6757e3fde169009ad92683218e069c5989fe89c92aa17c15f
1.6.0 eb3f69a9c510da31b29ef3eca9c1f14bdfcab76665cf450ef1a453677414c521 3e47e7235ea347a2e05a2a9ab991a2ab5f52a21b8cc5be5bd88c0e7cbd91b63f 99d7226daa5a23dc63a51562530b961a2f5e707ca9b9d19c1b62fdb67c21776e
1.5.2 1f1d7e575a01e592d64aa93ea9c6025ee33e7b77dc9c507c18695600c1c41cc0 0772158376371a16d773ecfc1e5cffc6c7f0b92418df6623d6aed61945dda82b 57db065b1ac89e55c2d3be436164f1674130136419e242736ad9ddbf0b2b1fb1
"

# FIREZONE_GATEWAY_CHECKSUMS adds rows in the same format, for example to install
# a Gateway build that is not released yet. Its rows come before the table.
GATEWAY_CHECKSUMS="${FIREZONE_GATEWAY_CHECKSUMS:-}
$GATEWAY_CHECKSUMS"

if [ "$FIREZONE_VERSION" = "latest" ]; then
    checksum_row=$(printf '%s\n' "$GATEWAY_CHECKSUMS" | awk 'NF == 4 { print; exit }')
else
    checksum_row=$(printf '%s\n' "$GATEWAY_CHECKSUMS" | awk -v version="$FIREZONE_VERSION" 'NF == 4 && $1 == version { print; exit }')
fi

if [ -z "$checksum_row" ]; then
    echo "This script cannot install Firezone Gateway $FIREZONE_VERSION. It can install:"
    printf '%s\n' "$GATEWAY_CHECKSUMS" | awk 'NF == 4 { print "  " $1 }'
    exit 1
fi

read -r GATEWAY_VERSION GATEWAY_X86_64_SHA256 GATEWAY_AARCH64_SHA256 GATEWAY_ARMV7_SHA256 <<<"$checksum_row"

# Optional environment variables to configure logging and tracing
FIREZONE_OTLP_GRPC_ENDPOINT=${OTLP_GRPC_ENDPOINT:-}
FIREZONE_GOOGLE_CLOUD_PROJECT_ID=${GOOGLE_CLOUD_PROJECT_ID:-}
FIREZONE_LOG_FORMAT=${FIREZONE_LOG_FORMAT:-}

SERVICE_FILE=${SERVICE_FILE:-/etc/systemd/system/firezone-gateway.service}
INIT_SERVICE_FILE=${INIT_SERVICE_FILE:-/etc/systemd/system/firezone-gateway-init.service}
TOKEN_FILE=${TOKEN_FILE:-/etc/firezone/gateway-token}

legacy_unit_environment() {
    local name=$1

    [ -r "$SERVICE_FILE" ] || return 0

    sed -n "s/^Environment=\"$name=\(.*\)\"$/\1/p" "$SERVICE_FILE" | tail -n 1
}

if [ -z "$FIREZONE_TOKEN" ]; then
    FIREZONE_TOKEN=$(legacy_unit_environment FIREZONE_TOKEN)
fi

if [ -z "$FIREZONE_ID" ]; then
    FIREZONE_ID=$(legacy_unit_environment FIREZONE_ID)
fi

log_format_environment=""
if [ -n "$FIREZONE_LOG_FORMAT" ]; then
    log_format_environment="Environment=\"FIREZONE_LOG_FORMAT=$FIREZONE_LOG_FORMAT\""
fi

otlp_grpc_endpoint_environment=""
if [ -n "$FIREZONE_OTLP_GRPC_ENDPOINT" ]; then
    otlp_grpc_endpoint_environment="Environment=\"OTLP_GRPC_ENDPOINT=$FIREZONE_OTLP_GRPC_ENDPOINT\""
fi

# FIREZONE_ID is optional. Without one the Gateway generates an ID and keeps it in
# its state directory, so only pin it in the unit when one was given or migrated.
firezone_id_environment=""
if [ -n "$FIREZONE_ID" ]; then
    firezone_id_environment="Environment=\"FIREZONE_ID=$FIREZONE_ID\""
fi

if [ -z "$FIREZONE_TOKEN" ] && ! sudo test -s "$TOKEN_FILE"; then
    echo "FIREZONE_TOKEN is required"
    exit 1
fi

if ! systemd_version=$(systemctl --version | awk 'NR == 1 { print $2 }'); then
    echo "systemctl is required"
    exit 1
fi

case "$systemd_version" in
"" | *[!0-9]*)
    echo "Could not determine systemd version"
    exit 1
    ;;
esac

if [ "$systemd_version" -lt 247 ]; then
    echo "systemd 247 or newer is required to pass FIREZONE_TOKEN as a credential"
    exit 1
fi

# Setup user and group
sudo groupadd -f firezone
id -u firezone >/dev/null 2>&1 || sudo useradd -r -g firezone -s /sbin/nologin firezone
if getent group tss >/dev/null; then sudo usermod -aG tss firezone; fi

sudo install -d -m 0755 -o root -g root /etc/firezone

# The Gateway keeps its ID and flow-log spool here. A Gateway that once ran as
# root can leave root-owned files below it, which StateDirectory= does not repair.
sudo install -d -m 0700 -o firezone -g firezone /var/lib/firezone
sudo chown -R firezone:firezone /var/lib/firezone

if [ -n "$FIREZONE_TOKEN" ]; then
    printf '%s\n' "$FIREZONE_TOKEN" | sudo sh -c '
        set -e
        token_file=$1
        token_tmp=$(mktemp "${token_file}.XXXXXX")
        trap '\''rm -f "$token_tmp"'\'' EXIT
        cat > "$token_tmp"
        chown root:root "$token_tmp"
        chmod 0400 "$token_tmp"
        mv "$token_tmp" "$token_file"
        trap - EXIT
    ' sh "$TOKEN_FILE"
fi

# Create systemd unit file
cat <<EOF | sudo tee "$SERVICE_FILE"
[Unit]
Description=Firezone Gateway
After=network.target
Documentation=https://www.firezone.dev/kb
# Setup runs in its own unit: systemd 247 fails ExecStartPre= in a unit that has LoadCredential=
# and a mount namespace (systemd/systemd#18116).
Wants=firezone-gateway-init.service
After=firezone-gateway-init.service

[Service]

# DO NOT EDIT ANY OF THE BELOW BY HAND. USE "systemctl edit firezone-gateway" INSTEAD TO CUSTOMIZE.

Type=simple
User=firezone
Group=firezone
SyslogIdentifier=firezone-gateway

# Creates /var/lib/firezone before the service starts, owned by the service
# user. The Gateway stores its device ID and the flow-log spool there.
StateDirectory=firezone
StateDirectoryMode=0700

LoadCredential=FIREZONE_TOKEN:$TOKEN_FILE

$firezone_id_environment
Environment="FIREZONE_API_URL=$FIREZONE_API_URL"
Environment="RUST_LOG=$RUST_LOG"
Environment="RUST_LOG_STYLE=never"
$log_format_environment
Environment="GOOGLE_CLOUD_PROJECT_ID=$FIREZONE_GOOGLE_CLOUD_PROJECT_ID"
$otlp_grpc_endpoint_environment

# ExecStart script
ExecStart=/opt/firezone/bin/firezone-gateway

# Restart on failure
TimeoutStartSec=15s
TimeoutStopSec=15s
Restart=always
RestartSec=7
# 78 is \`EX_CONFIG\` from \`sysexits.h\`: the portal refused the token, so restarting
# cannot help until an operator installs a new one.
RestartPreventExitStatus=78

#####################
# HARDENING OPTIONS #
#####################

# Give the service its own private /tmp directory.
PrivateTmp=true

# Mount the system directories read-only (except those explicitly allowed).
ProtectSystem=full

# Make users' home directories read-only.
ProtectHome=read-only

# Disallow gaining new privileges (e.g. via execve() of setuid binaries).
NoNewPrivileges=true

# Disallow the creation of new namespaces.
RestrictNamespaces=yes

# Prevent memory from being both writable and executable.
MemoryDenyWriteExecute=true

# Prevent the service from calling personality(2) to change process execution domain.
LockPersonality=true

# Restrict the set of allowed address families.
RestrictAddressFamilies=AF_INET AF_INET6 AF_NETLINK

# Allow the process to have CAP_NET_ADMIN (needed for network administration)
# while restricting it to only that capability.
AmbientCapabilities=CAP_NET_ADMIN
CapabilityBoundingSet=CAP_NET_ADMIN

# Make some sensitive paths inaccessible.
InaccessiblePaths=/root /home

# Set resource limits
LimitNOFILE=65536
LimitNPROC=512
LimitCORE=0

# Set a sane system call filter
SystemCallFilter=@system-service

[Install]
WantedBy=multi-user.target
EOF

# Downloads the Gateway binary and sets up forwarding before every start
cat <<EOF | sudo tee "$INIT_SERVICE_FILE"
[Unit]
Description=Firezone Gateway setup
Documentation=https://www.firezone.dev/kb
After=network.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/firezone-gateway-init
EOF

# Create the init script
cat <<EOF | sudo tee /usr/local/bin/firezone-gateway-init
#!/bin/sh

set -ue

# Define the target directory and binary path
TARGET_DIR="/opt/firezone/bin"
BINARY_PATH="\$TARGET_DIR/firezone-gateway"
ARTIFACT_BASE_URL="${FIREZONE_ARTIFACT_BASE_URL}"
GATEWAY_VERSION="${GATEWAY_VERSION}"

case "\$(uname -m)" in
  x86_64)
    arch="x86_64"
    expected_sha256="${GATEWAY_X86_64_SHA256}"
    ;;
  aarch64 | arm64)
    arch="aarch64"
    expected_sha256="${GATEWAY_AARCH64_SHA256}"
    ;;
  armv7 | armv7l)
    arch="armv7"
    expected_sha256="${GATEWAY_ARMV7_SHA256}"
    ;;
  *)
    echo "Unsupported architecture: \$(uname -m)"
    exit 1
    ;;
esac

download_url="\$ARTIFACT_BASE_URL/\$GATEWAY_VERSION/\$arch"

sha256_for() {
  sha256sum "\$1" | awk '{ print \$1 }'
}

# Create the directory if it doesn’t exist
if [ ! -d "\$TARGET_DIR" ]; then
  mkdir -p "\$TARGET_DIR"
  chown firezone:firezone "\$TARGET_DIR"
  chmod 0755 "\$TARGET_DIR"
fi


# Download the configured gateway version if it doesn't already exist
needs_download=0
if [ -e "\$BINARY_PATH" ]; then
  actual_sha256=\$(sha256_for "\$BINARY_PATH")

  if [ "\$actual_sha256" = "\$expected_sha256" ]; then
    echo "\$BINARY_PATH found and checksum verified. Skipping download."
  else
    echo "\$BINARY_PATH found, but checksum does not match Firezone Gateway \$GATEWAY_VERSION for \$arch."
    needs_download=1
  fi
else
  echo "\$BINARY_PATH not found."
  needs_download=1
fi

if [ "\$needs_download" -eq 1 ]; then
  echo "Downloading Firezone Gateway \$GATEWAY_VERSION from \$download_url..."

  # See https://www.firezone.dev/changelog for available binaries
  rm -f "\$BINARY_PATH.download"
  curl -fsSL "\$download_url" -o "\$BINARY_PATH.download"

  actual_sha256=\$(sha256_for "\$BINARY_PATH.download")
  if [ "\$actual_sha256" != "\$expected_sha256" ]; then
    echo "\$BINARY_PATH.download failed checksum verification!"
    echo "Expected: \$expected_sha256"
    echo "Actual:   \$actual_sha256"
    rm -f "\$BINARY_PATH.download"
    exit 1
  fi

  if file "\$BINARY_PATH.download" | grep -q "ELF"; then
    mv "\$BINARY_PATH.download" "\$BINARY_PATH"
  else
    echo "\$BINARY_PATH.download is not an executable!"
    echo "Ensure '\$download_url' is accessible from this machine,"
    echo "or download binary manually and install to \$BINARY_PATH"
    rm -f "\$BINARY_PATH.download"
    exit 1
  fi
fi

# Set proper permissions on each start
chmod 0755 "\$BINARY_PATH"
chown firezone:firezone "\$BINARY_PATH"

# StateDirectory= skips the files below /var/lib/firezone when the directory
# itself already has the right owner, so repair them on each start.
chown -R firezone:firezone /var/lib/firezone

# Enable masquerading for Firezone tunnel traffic
iptables -C FORWARD -i tun-firezone -j ACCEPT > /dev/null 2>&1 || iptables -I FORWARD 1 -i tun-firezone -j ACCEPT
iptables -C FORWARD -o tun-firezone -j ACCEPT > /dev/null 2>&1 || iptables -I FORWARD 1 -o tun-firezone -j ACCEPT
iptables -t nat -C POSTROUTING -s 100.64.0.0/11 -o e+ -j MASQUERADE > /dev/null 2>&1 || iptables -t nat -A POSTROUTING -s 100.64.0.0/11 -o e+ -j MASQUERADE
iptables -t nat -C POSTROUTING -s 100.64.0.0/11 -o w+ -j MASQUERADE > /dev/null 2>&1 || iptables -t nat -A POSTROUTING -s 100.64.0.0/11 -o w+ -j MASQUERADE
ip6tables -C FORWARD -i tun-firezone -j ACCEPT > /dev/null 2>&1 || ip6tables -I FORWARD 1 -i tun-firezone -j ACCEPT
ip6tables -C FORWARD -o tun-firezone -j ACCEPT > /dev/null 2>&1 || ip6tables -I FORWARD 1 -o tun-firezone -j ACCEPT
ip6tables -t nat -C POSTROUTING -s fd00:2021:1111::/107 -o e+ -j MASQUERADE > /dev/null 2>&1 || ip6tables -t nat -A POSTROUTING -s fd00:2021:1111::/107 -o e+ -j MASQUERADE
ip6tables -t nat -C POSTROUTING -s fd00:2021:1111::/107 -o w+ -j MASQUERADE > /dev/null 2>&1 || ip6tables -t nat -A POSTROUTING -s fd00:2021:1111::/107 -o w+ -j MASQUERADE

# Enable packet forwarding for IPv4 and IPv6
sysctl -w net.ipv4.ip_forward=1
sysctl -w net.ipv4.conf.all.src_valid_mark=1
sysctl -w net.ipv6.conf.all.disable_ipv6=0
sysctl -w net.ipv6.conf.all.forwarding=1
sysctl -w net.ipv6.conf.default.forwarding=1
EOF

# Make the init script executable
sudo chmod +x /usr/local/bin/firezone-gateway-init

# Reload systemd
sudo systemctl daemon-reload

# Enable the service to start on boot
sudo systemctl enable firezone-gateway

# Restart so that a re-run applies the new units and Gateway version to a running Gateway
sudo systemctl restart firezone-gateway

echo "Firezone Gateway installed successfully!"
echo "Run 'sudo systemctl status firezone-gateway' to check the status."
