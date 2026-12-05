#!/bin/bash
# Called by install.sh after the user authorizes Power Mode setup.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
umask 077

helper_parent=/Library/PrivilegedHelperTools
root="$helper_parent/com.arthur.AwesomeTouchBar.PowerMode"
policy_dir=/private/etc/sudoers.d
rule="$policy_dir/awesometouchbar-powermode"
entry="$root/current/apply_mode.sh"
daemon_dir=/Library/LaunchDaemons
controller_label=com.arthur.AwesomeTouchBar.ThermalController
watchdog_label=com.arthur.AwesomeTouchBar.ThermalWatchdog

if ((EUID != 0)); then
    echo 'Power Mode setup requires administrator access.' >&2
    exit 77
fi
require_protected_directory() {
    local owner mode listing
    if [[ -d $1 && ! -L $1 ]]; then
        read -r owner mode <<< "$(stat -f '%u %Lp' "$1")"
        listing="$(ls -lde "$1")"
        if [[ $owner == 0 && $mode =~ ^[0-7]+$ ]] && (( (8#$mode & 022) == 0 )) &&
            ! grep -Eq '^[[:space:]]+[[:digit:]]+: .* allow ' <<< "$listing"; then
            return
        fi
    fi
    echo "Power Mode directory is not protected: $1" >&2
    exit 1
}

for dir in / /Library /private /private/etc "$daemon_dir"; do
    require_protected_directory "$dir"
done
stop_thermal_services() {
    local token label
    if [[ -e $root/state/thermal.active ]]; then
        require_protected_directory "$root"
        require_protected_directory "$root/state"
        if [[ ! -x $entry ]]; then
            echo 'Cannot safely stop the active thermal controller.' >&2
            exit 1
        fi
        if read -r token < "$root/state/thermal.active" && [[ $token =~ ^[A-Za-z0-9._-]{1,80}$ ]]; then
            "$entry" thermal-failsafe "$token" || { echo 'Cannot safely stop the active thermal controller.' >&2; exit 1; }
        else
            "$entry" thermal-recover || { echo 'Cannot recover the thermal controller state.' >&2; exit 1; }
        fi
    fi
    for label in "$controller_label" "$watchdog_label"; do
        if launchctl print "system/$label" >/dev/null 2>&1; then
            launchctl bootout "system/$label"
        fi
    done
}
if [[ $# == 1 && $1 == revoke ]]; then
    stop_thermal_services
    rm -f -- "$daemon_dir/$controller_label.plist" "$daemon_dir/$watchdog_label.plist"
    if [[ -e $policy_dir || -L $policy_dir ]]; then
        require_protected_directory "$policy_dir"
        rm -f -- "$rule"
    fi
    exit 0
fi
if [[ $# != 2 || $1 != install || ! ${SUDO_USER:-} =~ ^[a-zA-Z0-9_][a-zA-Z0-9_-]*$ ]]; then
    echo 'Power Mode setup requires a valid invoking user and install operation.' >&2
    exit 64
fi
source_dir="$(cd -P -- "$(dirname -- "$0")" && pwd)"
payload=$2
for dir in "$helper_parent" "$policy_dir"; do
    if [[ ! -e $dir && ! -L $dir ]]; then install -d -o root -g wheel -m 755 "$dir"; fi
    require_protected_directory "$dir"
done
if [[ -f $rule ]] && grep -Fq '/Applications/AwesomeTouchBar.app/Contents/Resources/PowerMode/apply_mode.sh' "$rule"; then
    rm -f -- "$rule"
    echo 'Legacy sudoers rule removed.'
fi
if [[ ! -e $root && ! -L $root ]]; then install -d -o root -g wheel -m 755 "$root"; fi
require_protected_directory "$root"
if [[ ! -e $root/state && ! -L $root/state ]]; then install -d -o root -g wheel -m 700 "$root/state"; fi
require_protected_directory "$root/state"
chmod 0700 "$root/state"

# Prepare the new policy and executable tree before changing the active entry point.
stage="$(mktemp -d "$root/release.XXXXXX")"
rule_stage=
link_stage="$root/.current.${stage##*.}"
published=0
cleanup() {
    if [[ -n $rule_stage ]]; then rm -f -- "$rule_stage"; fi
    rm -f -- "$link_stage"
    if ((published == 0)); then rm -rf -- "$stage"; fi
}
trap cleanup EXIT

install -o root -g wheel -m 755 "$source_dir/apply_mode.sh" "$stage/apply_mode.sh"
if [[ -f $payload/mmioshift ]]; then
    install -o root -g wheel -m 755 "$payload/mmioshift" "$stage/mmioshift"
    for extension in MMIOShift.kext VoltageShift.kext; do
        cp -RX "$payload/$extension" "$stage/$extension"
        chown -R root:wheel "$stage/$extension"
        chmod -R go-w "$stage/$extension"
    done
fi
if [[ "$(sysctl -n hw.model)" == MacBookPro16,3 &&
      "$(sysctl -n machdep.cpu.brand_string)" == *' i5-8257U '* &&
      "$(sw_vers -productVersion)" == 13.7.8 ]]; then
    install -o root -g wheel -m 755 "$payload/thermal-controller" "$stage/thermal-controller"
    for label in "$controller_label" "$watchdog_label"; do
        plutil -lint "$source_dir/$label.plist"
    done
    enable_thermal=1
else
    enable_thermal=0
fi
chmod 0755 "$stage"
rule_stage="$(mktemp "$policy_dir/.awesometouchbar-powermode.XXXXXX")"
printf '%s ALL=(root) NOPASSWD: NOSETENV: %s status, %s apply eco, %s apply max, %s restore\n' \
    "$SUDO_USER" "$entry" "$entry" "$entry" "$entry" > "$rule_stage"
chown root:wheel "$rule_stage"
chmod 0440 "$rule_stage"
visudo -cf "$rule_stage"

stop_thermal_services
ln -s -- "${stage##*/}" "$link_stage"
mv -fh -- "$link_stage" "$root/current"
published=1
if ! mv -f -- "$rule_stage" "$rule"; then
    echo 'Power Mode executable installed, but sudoers was not replaced.' >&2
    exit 1
fi
if ! visudo -c; then
    rm -f -- "$rule"
    echo 'Power Mode executable installed, but its sudoers rule was removed after validation failed.' >&2
    exit 1
fi
if ((enable_thermal)); then
    for label in "$controller_label" "$watchdog_label"; do
        install -o root -g wheel -m 644 "$source_dir/$label.plist" "$daemon_dir/$label.plist"
        launchctl bootstrap system "$daemon_dir/$label.plist"
    done
else
    rm -f -- "$daemon_dir/$controller_label.plist" "$daemon_dir/$watchdog_label.plist"
fi
echo 'Power Mode executable and restricted sudoers rule installed.'
