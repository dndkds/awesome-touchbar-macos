#!/bin/bash
# Usage: sudo ./apply_mode.sh <eco|max> [keepalive]
set -e

MODE="${1:-max}"
KEEPALIVE="${2:-}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONSOLE_USER="$(stat -f %Su /dev/console 2>/dev/null || echo "${SUDO_USER:-$USER}")"
UID_NUM="$(id -u "$CONSOLE_USER" 2>/dev/null || id -u)"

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
    eco|stock)
        pmset -a lowpowermode 1 >/dev/null 2>&1 || true
        pmset -b powernap 0 tcpkeepalive 0 proximitywake 0 >/dev/null 2>&1 || true
        run_as_user defaults write NSGlobalDomain NSAppSleepDisabled -bool NO
        if [ "$KEEPALIVE" != "keepalive" ]; then
            sysctl -w kern.maxvnodes=132096 >/dev/null 2>&1 || true
            for proc in photoanalysisd mediaanalysisd; do
                for pid in $(pgrep -x "$proc" 2>/dev/null); do
                    renice +20 -p "$pid" >/dev/null 2>&1 || true
                done
            done
        fi
        "$VS" turbo 0 >/dev/null 2>&1 || true
        "$VS" write 0x1FC 0x64005F >/dev/null 2>&1 || true
        "$VS" write 0x774 0xC8001204 >/dev/null 2>&1 || true
        "$MMIO" setpl 8 12 >/dev/null 2>&1 || true
        launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.thermald.plist >/dev/null 2>&1 || true
        ;;
    max|balanced|ultra)
        pmset -a lowpowermode 0 >/dev/null 2>&1 || true
        run_as_user defaults write NSGlobalDomain NSAppSleepDisabled -bool YES
        if [ "$KEEPALIVE" != "keepalive" ]; then
            sysctl -w kern.maxvnodes=262144 >/dev/null 2>&1 || true
            for proc in mds_stores mds photoanalysisd mediaanalysisd; do
                for pid in $(pgrep -x "$proc" 2>/dev/null); do
                    renice +10 -p "$pid" >/dev/null 2>&1 || true
                done
            done
        fi
        "$VS" turbo 1 >/dev/null 2>&1 || true
        "$VS" write 0x1FC 0x64005E >/dev/null 2>&1 || true
        "$VS" write 0x774 0x00272714 >/dev/null 2>&1 || true
        "$MMIO" setpl 35 45 >/dev/null 2>&1 || true
        launchctl bootout system /System/Library/LaunchDaemons/com.apple.thermald.plist >/dev/null 2>&1 || true
        ;;
    *)
        echo "Unknown mode: $MODE"
        exit 1
        ;;
esac
