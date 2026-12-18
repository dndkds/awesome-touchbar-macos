#!/bin/bash
set -u
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C

root=/Library/PrivilegedHelperTools/com.arthur.AwesomeTouchBar.TurboBoostOff
kext_id=com.sicreative.VoltageShift

is_loaded() {
    kmutil showloaded 2>/dev/null | awk -v id="$kext_id" '
        { for (i = 1; i <= NF; i++) if ($i == id) { found = 1; exit } }
        END { if (!found) exit 1 }'
}

for attempt in 1 2 3 4 5 6 7 8 9 10; do
    if ! is_loaded; then
        kmutil load -p "$root/VoltageShift.kext" 2>&1 || true
        sleep 2
    fi
    if is_loaded && "$root/disable-turbo"; then
        exit 0
    fi
    sleep 3
done

echo 'Turbo Boost disable failed; check the VoltageShift kernel-extension approval and load status.' >&2
exit 1
