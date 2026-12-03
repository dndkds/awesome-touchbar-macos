#!/bin/bash
# Usage: sudo ./apply_mode.sh <eco|stock|balanced|max|ultra> [keepalive]
set -e

MODE="${1:-max}"
KEEPALIVE="${2:-}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONSOLE_USER="$(stat -f %Su /dev/console 2>/dev/null || echo "${SUDO_USER:-$USER}")"
UID_NUM="$(id -u "$CONSOLE_USER" 2>/dev/null || id -u)"
USER_HOME="$(dscl . -read "/Users/$CONSOLE_USER" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
[ -z "$USER_HOME" ] && USER_HOME="$HOME"

VS="$SCRIPT_DIR/voltageshift"
MMIO="$SCRIPT_DIR/mmioshift"
MMIO_KEXT="$SCRIPT_DIR/MMIOShift.kext"
VS_KEXT="$SCRIPT_DIR/VoltageShift.kext"

# Ensure MMIOShift.kext and VoltageShift.kext are loaded if available
if ! kextstat 2>/dev/null | grep -q "com.local.MMIOShift"; then
    if [ -d "$MMIO_KEXT" ]; then
        kmutil load -p "$MMIO_KEXT" >/dev/null 2>&1 || true
    fi
fi
if ! kextstat 2>/dev/null | grep -q "VoltageShift"; then
    if [ -d "$VS_KEXT" ]; then
        kmutil load -p "$VS_KEXT" >/dev/null 2>&1 || true
    fi
fi

run_as_user() {
    if [ "$(id -u)" -eq 0 ] && [ -n "$CONSOLE_USER" ] && [ "$CONSOLE_USER" != "root" ]; then
        sudo -u "$CONSOLE_USER" "$@" >/dev/null 2>&1 || true
    else
        "$@" >/dev/null 2>&1 || true
    fi
}

case "$MODE" in
    eco)
        pmset -a lowpowermode 1 >/dev/null 2>&1 || true
        run_as_user defaults write NSGlobalDomain NSAppSleepDisabled -bool NO
        run_as_user defaults write NSGlobalDomain NSAutomaticWindowAnimationsEnabled -bool true
        run_as_user defaults write com.apple.universalaccess reduceTransparency -bool false
        run_as_user defaults write com.apple.universalaccess reduceMotion -bool false
        if [ "$KEEPALIVE" != "keepalive" ]; then
            sysctl -w kern.maxvnodes=132096 >/dev/null 2>&1 || true
            mdutil -i on / >/dev/null 2>&1 || true
            for agent in com.apple.photoanalysisd com.apple.mediaanalysisd com.apple.siriknowledged com.apple.suggestd com.apple.knowledge-agent com.apple.triald; do
                launchctl bootstrap "gui/$UID_NUM" "/System/Library/LaunchAgents/$agent.plist" >/dev/null 2>&1 || true
            done
        fi
        "$VS" turbo 0 >/dev/null 2>&1 || true
        "$VS" write 0x1FC 0x64005F >/dev/null 2>&1 || true
        "$VS" write 0x774 0xC8232704 >/dev/null 2>&1 || true
        "$MMIO" setpl 10 15 >/dev/null 2>&1 || true
        launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.thermald.plist >/dev/null 2>&1 || true
        ;;
    stock)
        pmset -a lowpowermode 0 >/dev/null 2>&1 || true
        run_as_user defaults write NSGlobalDomain NSAppSleepDisabled -bool NO
        run_as_user defaults write NSGlobalDomain NSAutomaticWindowAnimationsEnabled -bool true
        run_as_user defaults write com.apple.universalaccess reduceTransparency -bool false
        run_as_user defaults write com.apple.universalaccess reduceMotion -bool false
        if [ "$KEEPALIVE" != "keepalive" ]; then
            sysctl -w kern.maxvnodes=132096 >/dev/null 2>&1 || true
            mdutil -i on / >/dev/null 2>&1 || true
            for agent in com.apple.photoanalysisd com.apple.mediaanalysisd com.apple.siriknowledged com.apple.suggestd com.apple.knowledge-agent com.apple.triald; do
                launchctl bootstrap "gui/$UID_NUM" "/System/Library/LaunchAgents/$agent.plist" >/dev/null 2>&1 || true
            done
        fi
        "$VS" turbo 1 >/dev/null 2>&1 || true
        "$VS" write 0x1FC 0x64005F >/dev/null 2>&1 || true
        "$VS" write 0x774 0x90232704 >/dev/null 2>&1 || true
        "$MMIO" setpl 15 25 >/dev/null 2>&1 || true
        launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.thermald.plist >/dev/null 2>&1 || true
        ;;
    balanced)
        pmset -a lowpowermode 0 >/dev/null 2>&1 || true
        run_as_user defaults write NSGlobalDomain NSAppSleepDisabled -bool NO
        "$VS" turbo 1 >/dev/null 2>&1 || true
        "$VS" write 0x1FC 0x64005E >/dev/null 2>&1 || true
        "$VS" write 0x774 0x40272704 >/dev/null 2>&1 || true
        "$MMIO" setpl 25 35 >/dev/null 2>&1 || true
        launchctl bootout system /System/Library/LaunchDaemons/com.apple.thermald.plist >/dev/null 2>&1 || true
        ;;
    max)
        pmset -a lowpowermode 0 >/dev/null 2>&1 || true
        run_as_user defaults write NSGlobalDomain NSAppSleepDisabled -bool YES
        "$VS" turbo 1 >/dev/null 2>&1 || true
        "$VS" write 0x1FC 0x64005E >/dev/null 2>&1 || true
        "$VS" write 0x774 0x00272714 >/dev/null 2>&1 || true
        "$MMIO" setpl 35 45 >/dev/null 2>&1 || true
        launchctl bootout system /System/Library/LaunchDaemons/com.apple.thermald.plist >/dev/null 2>&1 || true
        ;;
    ultra)
        pmset -a lowpowermode 0 >/dev/null 2>&1 || true
        run_as_user defaults write NSGlobalDomain NSAppSleepDisabled -bool YES
        run_as_user defaults write NSGlobalDomain NSAutomaticWindowAnimationsEnabled -bool false
        run_as_user defaults write NSGlobalDomain NSWindowResizeTime -float 0.001
        run_as_user defaults write com.apple.dock launchanim -bool false
        run_as_user defaults write com.apple.dock expose-animation-duration -float 0.05
        run_as_user defaults write com.apple.dock autohide-time-modifier -float 0
        run_as_user defaults write com.apple.universalaccess reduceTransparency -bool true
        run_as_user defaults write com.apple.universalaccess reduceMotion -bool true
        if [ "$KEEPALIVE" != "keepalive" ]; then
            sysctl -w kern.maxvnodes=262144 >/dev/null 2>&1 || true
            mdutil -i off / >/dev/null 2>&1 || true
            for agent in com.apple.photoanalysisd com.apple.mediaanalysisd com.apple.siriknowledged com.apple.suggestd com.apple.knowledge-agent com.apple.triald; do
                launchctl bootout "gui/$UID_NUM/$agent" >/dev/null 2>&1 || true
            done
            killall Dock >/dev/null 2>&1 || true
            xattr -dr com.apple.quarantine /Applications/*.app >/dev/null 2>&1 || true
            (
                FREQ_FILE="$USER_HOME/Library/Application Support/PowerModeMenu/frequent_apps.txt"
                if [ -f "$FREQ_FILE" ]; then
                    while IFS= read -r app_path; do
                        [ -d "$app_path/Contents/MacOS" ] && find "$app_path/Contents/MacOS" "$app_path/Contents/Frameworks" -maxdepth 3 -type f 2>/dev/null | xargs cat >/dev/null 2>&1 || true
                    done < "$FREQ_FILE"
                else
                    for app in "Brave Browser.app" "Firefox.app" "Telegram.app" "Antigravity.app" "Obsidian.app" "ChatGPT.app" "Safari.app"; do
                        [ -d "/Applications/$app/Contents/MacOS" ] && find "/Applications/$app/Contents/MacOS" "/Applications/$app/Contents/Frameworks" -maxdepth 3 -type f 2>/dev/null | xargs cat >/dev/null 2>&1 || true
                    done
                fi
            ) &
        fi
        for proc in mds_stores mds photoanalysisd mediaanalysisd; do
            for pid in $(pgrep -x "$proc" 2>/dev/null); do
                renice +20 -p "$pid" >/dev/null 2>&1 || true
            done
        done
        "$VS" turbo 1 >/dev/null 2>&1 || true
        "$VS" write 0x1FC 0x64005E >/dev/null 2>&1 || true
        "$VS" write 0x774 0x00272725 >/dev/null 2>&1 || true
        "$MMIO" setpl 45 60 >/dev/null 2>&1 || true
        launchctl bootout system /System/Library/LaunchDaemons/com.apple.thermald.plist >/dev/null 2>&1 || true
        ;;
    *)
        echo "Unknown mode: $MODE"
        exit 1
        ;;
esac
