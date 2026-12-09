#!/usr/bin/env bash
#
# Removes the installed .deb and checks that the tunnel service went with it.

set -euox pipefail

sudo apt-get remove --yes firezone-client-gui

if systemctl cat firezone-client-tunnel; then
    echo "firezone-client-tunnel.service still exists"
    exit 1
fi
if which firezone-client-tunnel; then
    echo "firezone-client-tunnel is still installed"
    exit 1
fi
