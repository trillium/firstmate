#!/bin/sh
# Install or refresh the deployed copy and its launchd service (user agent).
set -eu
SRC=$(cd "$(dirname "$0")" && pwd)
DEST="$HOME/store-monitor"
LABEL=com.m1studio1.store-monitor
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
BIND=${MONITOR_BIND:-$(tailscale ip -4 | head -1)}
mkdir -p "$DEST"
cp "$SRC/server.py" "$SRC/index.html" "$SRC/README.md" "$SRC/install.sh" "$DEST/"
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$LABEL</string>
<key>ProgramArguments</key><array><string>/opt/homebrew/bin/python3</string><string>$DEST/server.py</string></array>
<key>EnvironmentVariables</key><dict>
<key>PATH</key><string>/opt/homebrew/bin:/usr/bin:/bin</string>
<key>HOME</key><string>$HOME</string>
<key>MONITOR_BIND</key><string>$BIND</string>
<key>MONITOR_PORT</key><string>${MONITOR_PORT:-4390}</string></dict>
<key>RunAtLoad</key><true/><key>KeepAlive</key><true/>
<key>StandardOutPath</key><string>$DEST/monitor.log</string>
<key>StandardErrorPath</key><string>$DEST/monitor.log</string>
</dict></plist>
PL
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "installed: http://$(hostname -s):${MONITOR_PORT:-4390}/ (bind $BIND)"
