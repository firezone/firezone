#!/bin/bash
# Run with: sudo bash ~/se-probe/uninstall.sh
# Copies the logs to ~/se-probe/logs first, then removes both LaunchDaemons, their files
# and the probe's key blobs in the extension's container.
set -uo pipefail
BASE="/Library/Application Support/se-probe"
GROUP="/private/var/root/Library/Group Containers/47R2M6779T.dev.firezone.firezone"
OUT=/Users/firezone/se-probe/logs
mkdir -p "$OUT"
for m in user sudo daemon trigger; do
  [ -d "$BASE/$m" ] && for f in "$BASE/$m"/*.log; do cp "$f" "$OUT/$m-$(basename "$f")"; done
done
grep -rh "SE-PROBE\|NetworkExtension starting" "$GROUP/Library/Caches/logs/tunnel" > "$OUT/sysext-filelog.txt" 2>/dev/null
chown -R firezone:staff "$OUT"
for label in dev.firezone.se-probe dev.firezone.se-probe-trigger; do
  launchctl bootout "system/$label" 2>/dev/null
  rm -f "/Library/LaunchDaemons/$label.plist"
done
rm -rf "$BASE"
rm -f "$GROUP/Library/Application Support"/se-probe-*.key
echo "removed both LaunchDaemons, $BASE and the probe key blobs; logs kept in $OUT"
