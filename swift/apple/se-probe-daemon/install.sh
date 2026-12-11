#!/bin/bash
# Run with: sudo bash ~/se-probe/install.sh
set -euo pipefail
BASE="/Library/Application Support/se-probe"
PLIST=/Library/LaunchDaemons/dev.firezone.se-probe.plist

mkdir -p "$BASE/bin" "$BASE/user" "$BASE/sudo" "$BASE/daemon"
install -m 755 -o root -g wheel /Users/firezone/se-probe/se-probe "$BASE/bin/se-probe"
chown firezone:staff "$BASE/user"

echo "== sudo run"
"$BASE/bin/se-probe" sudo "$BASE/sudo"

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>dev.firezone.se-probe</string>
  <key>ProgramArguments</key>
  <array>
    <string>$BASE/bin/se-probe</string>
    <string>daemon</string>
    <string>$BASE/daemon</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>StartInterval</key><integer>60</integer>
  <key>StandardOutPath</key><string>/dev/null</string>
  <key>StandardErrorPath</key><string>$BASE/daemon/stderr.log</string>
</dict>
</plist>
EOF
chown root:wheel "$PLIST"
chmod 644 "$PLIST"
launchctl bootstrap system "$PLIST"
echo "== LaunchDaemon loaded; it runs at load, every 60 s, and at every boot"
