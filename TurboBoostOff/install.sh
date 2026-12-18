#!/bin/bash
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C

label=com.arthur.TurboBoostOff
root=/Library/PrivilegedHelperTools/com.arthur.AwesomeTouchBar.TurboBoostOff
parent=/Library/PrivilegedHelperTools
daemon=/Library/LaunchDaemons/$label.plist

if ((EUID != 0)); then
    echo 'Turbo Boost setup requires administrator access.' >&2
    exit 77
fi

if [[ $# == 2 && $1 == install ]]; then
    source_dir=$2
    if [[ ! -x $source_dir/disable-turbo || ! -f $source_dir/disable_turbo.sh ||
          ! -d $source_dir/VoltageShift.kext || ! -f $source_dir/com.arthur.TurboBoostOff.plist ]]; then
        echo 'Turbo Boost payload is incomplete.' >&2
        exit 66
    fi
    if [[ "$(sysctl -n hw.model)" != MacBookPro16,3 ||
          "$(sysctl -n machdep.cpu.brand_string)" != *'i5-8257U'* ||
          "$(sw_vers -productVersion)" != 13.7.8 ]]; then
        echo 'Turbo Boost setup is restricted to MacBookPro16,3 / i5-8257U / macOS 13.7.8.' >&2
        exit 69
    fi

    for old_label in \
        com.arthur.AwesomeTouchBar.ThermalController \
        com.arthur.AwesomeTouchBar.ThermalWatchdog \
        com.arthur.AwesomeTouchBar.KextLoader; do
        if launchctl print "system/$old_label" >/dev/null 2>&1; then
            launchctl bootout "system/$old_label"
        fi
    done
    if launchctl print "system/$label" >/dev/null 2>&1; then
        launchctl bootout "system/$label"
    fi

    stage=$(mktemp -d "$parent/.TurboBoostOff.XXXXXXXX")
    trap 'rm -rf -- "$stage"' EXIT
    ditto "$source_dir/VoltageShift.kext" "$stage/VoltageShift.kext"
    install -o root -g wheel -m 755 "$source_dir/disable-turbo" "$stage/disable-turbo"
    install -o root -g wheel -m 755 "$source_dir/disable_turbo.sh" "$stage/disable_turbo.sh"
    chown -R root:wheel "$stage"
    chmod -R go-w "$stage"

    rm -rf -- "$root"
    mv -- "$stage" "$root"
    trap - EXIT

    kmutil unload -b com.sicreative.VoltageShift >/dev/null 2>&1 || true
    kmutil load -p "$root/VoltageShift.kext"
    "$root/disable_turbo.sh"

    install -o root -g wheel -m 644 "$source_dir/com.arthur.TurboBoostOff.plist" "$daemon"
    plutil -lint "$daemon"
    launchctl enable "system/$label"
    launchctl bootstrap system "$daemon"
    launchctl print "system/$label" >/dev/null
    echo 'Turbo Boost off is installed and verified for this session; the daemon will reapply it at boot.'
    exit 0
fi

if [[ $# == 1 && $1 == revoke ]]; then
    if launchctl print "system/$label" >/dev/null 2>&1; then
        launchctl bootout "system/$label"
    fi
    rm -f -- "$daemon"
    kmutil unload -b com.sicreative.VoltageShift >/dev/null 2>&1 || true
    rm -rf -- "$root"
    echo 'Turbo Boost off was removed.'
    exit 0
fi

echo "Usage: $0 install <payload-directory> | revoke" >&2
exit 64
