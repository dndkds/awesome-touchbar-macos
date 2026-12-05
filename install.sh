#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DEST="/Applications/AwesomeTouchBar.app"
PLIST_DEST="$HOME/Library/LaunchAgents/com.arthur.AwesomeTouchBar.plist"
UID_NUM="$(id -u)"

echo "==> Installing AwesomeTouchBar..."

if [ -f "$SCRIPT_DIR/build.sh" ] && [ -d "$SCRIPT_DIR/Sources" ]; then
    echo "==> Building from source..."
    "$SCRIPT_DIR/build.sh"
fi

if [ ! -d "$SCRIPT_DIR/AwesomeTouchBar.app" ]; then
    echo "Error: AwesomeTouchBar.app not found in $SCRIPT_DIR"
    exit 1
fi

POWER_PAYLOAD="$SCRIPT_DIR/AwesomeTouchBar.app/Contents/Resources/PowerMode"
LEGACY_RULE="/private/etc/sudoers.d/awesometouchbar-powermode"
if [[ -f "$POWER_PAYLOAD/install_helper.sh" ]]; then
    pm_default=N
    if [[ -e "$LEGACY_RULE" ]]; then pm_default=Y; fi
    read -r -p "Set up passwordless Power Mode switching? [default: $pm_default] " pm_ans
    if [[ "${pm_ans:-$pm_default}" =~ ^[Yy]$ ]]; then
        sudo /bin/bash "$POWER_PAYLOAD/install_helper.sh" install "$POWER_PAYLOAD"
    elif [[ -e "$LEGACY_RULE" ]]; then
        echo "==> Revoking existing Power Mode access..."
        sudo /bin/bash "$POWER_PAYLOAD/install_helper.sh" revoke
    fi
elif [[ -e "$LEGACY_RULE" ]]; then
    echo "Error: Power Mode installer is missing. Build or unpack the updated app before replacing it." >&2
    exit 1
fi

echo "==> Copying AwesomeTouchBar.app to /Applications..."
rsync -a --delete "$SCRIPT_DIR/AwesomeTouchBar.app/" "$APP_DEST/"
xattr -dr com.apple.quarantine "$APP_DEST" 2>/dev/null || true

echo "==> Installing LaunchAgent ($PLIST_DEST)..."
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST_DEST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.arthur.AwesomeTouchBar</string>
    <key>ProgramArguments</key>
    <array>
        <string>/Applications/AwesomeTouchBar.app/Contents/MacOS/AwesomeTouchBar</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ProcessType</key>
    <string>Interactive</string>
</dict>
</plist>
EOF

launchctl bootout "gui/$UID_NUM/com.arthur.AwesomeTouchBar" 2>/dev/null || true
launchctl bootstrap "gui/$UID_NUM" "$PLIST_DEST"
launchctl kickstart -k "gui/$UID_NUM/com.arthur.AwesomeTouchBar"

echo ""
echo "==> Done! AwesomeTouchBar is running."
