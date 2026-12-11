#!/usr/bin/env bash
#
# Usage: gui-client-upgrade-linux-deb.sh <path to .deb>
#
# Upgrades the latest released .deb to the one built here.

set -euox pipefail

SERVICE_NAME=firezone-client-tunnel
DEB_PATH=$(realpath "$1")

tag=$(gh api "repos/$GITHUB_REPOSITORY/releases?per_page=100" \
    --jq '[.[] | select((.draft | not) and (.tag_name | startswith("gui-client-")))][0].tag_name')
version=${tag#gui-client-}
released="$RUNNER_TEMP/firezone-client-gui-linux_${version}_${ARCH}.deb"
curl --fail --location --silent --show-error --output "$released" \
    "https://github.com/$GITHUB_REPOSITORY/releases/download/$tag/$(basename "$released")"

sudo apt-get update
sudo apt-get install --yes "$released"
sudo apt-get install --yes "$DEB_PATH"

installed=$(dpkg-query --show --showformat '${Version}' firezone-client-gui)
test "$installed" = "$FIREZONE_GUI_VERSION"

which firezone-client-gui firezone-client-tunnel firezone
systemctl is-active "$SERVICE_NAME" || {
    systemctl status "$SERVICE_NAME"
    exit 1
}
