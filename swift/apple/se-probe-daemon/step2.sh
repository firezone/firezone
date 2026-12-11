#!/bin/bash
# Run with: sudo bash ~/se-probe/step2.sh
set -uo pipefail
BASE="/Library/Application Support/se-probe"
APP=/Users/firezone/Library/Developer/Xcode/DerivedData/Firezone-dgbpeuarhrcapxewkuwmkaacvody/Build/Products/Debug/Firezone.app
PLIST=/Library/LaunchDaemons/dev.firezone.se-probe-trigger.plist

echo "== restart test: stopping the running system extension"
pkill -f dev.firezone.firezone.network-extension.systemextension && echo "stopped" || echo "was not running"

echo "== installing trigger LaunchDaemon (debug CLI 'status' as root every 60 s)"
mkdir -p "$BASE/trigger"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>dev.firezone.se-probe-trigger</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/sh</string>
    <string>-c</string>
    <string>echo "\$(date -u +%FT%TZ) boot=\$(sysctl -n kern.boottime | cut -d, -f1) console=\$(stat -f %Su /dev/console)" &amp;&amp; "$APP/Contents/MacOS/firezone-cli" status</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>StartInterval</key><integer>60</integer>
  <key>StandardOutPath</key><string>$BASE/trigger/trigger.log</string>
  <key>StandardErrorPath</key><string>$BASE/trigger/trigger.log</string>
</dict>
</plist>
EOF
chown root:wheel "$PLIST"
chmod 644 "$PLIST"
launchctl bootstrap system "$PLIST"
sleep 8
echo "== trigger output so far"
cat "$BASE/trigger/trigger.log"
