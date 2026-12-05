#!/bin/bash
# Invoked through sudoers from the root-owned installation.
set -u
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
umask 077

case "$#:$*" in
    '1:status'|'1:restore'|'1:thermal-recover'|'2:apply eco'|'2:apply max') ;;
    2:thermal-failsafe\ *)
        if [[ ! $2 =~ ^[A-Za-z0-9._-]{1,80}$ ]]; then exit 64; fi ;;
    5:thermal\ *)
        if [[ ! $2 =~ ^[A-Za-z0-9._-]{1,80}$ || ! $3 =~ ^[1-9][0-9]?$ ||
              ! $4 =~ ^[1-9][0-9]?$ || ! $5 =~ ^[01]$ ]] ||
            (( $3 < 8 || $3 > 35 || $4 < $3 || $4 > 45 )); then
            echo 'Invalid thermal limits' >&2; exit 64
        fi ;;
    *) echo "Invalid Power Mode operation" >&2; exit 64 ;;
esac
if [[ $EUID != 0 ]]; then
    echo "Power Mode requires administrator access" >&2
    exit 77
fi

cd -P -- "$(dirname -- "$0")" || exit 1
helper_dir=$PWD
state_dir=/Library/PrivilegedHelperTools/com.arthur.AwesomeTouchBar.PowerMode/state
lock="$state_dir/lock"

# Protocol: one result line on stdout. Command diagnostics go to stderr.
reply() {
    printf 'ATB_POWER_MODE\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4"
}

locked=0
for attempt in 1 2 3 4 5; do
    if shlock -f "$lock" -p "$$"; then locked=1; break; fi
    if [[ $1 != status ]]; then break; fi
    sleep 0.1
done
if ((locked == 0)); then
    reply busy none unknown busy
    exit 1
fi
trap 'rm -f -- "$lock"' EXIT
trap 'exit 1' HUP INT TERM

backend=system
# mmioshift checks the platform itself before all thermal register writes.
if [[ $1 == thermal || $1 == thermal-failsafe || $1 == thermal-recover ]]; then
    backend=hardware
elif [[ "$(sysctl -n hw.model)" == MacBookPro16,3 &&
      "$(sysctl -n machdep.cpu.brand_string)" == *' i5-8257U '* &&
      "$(sw_vers -productVersion)" == 13.7.8 ]]; then
    backend=hardware
fi

baseline="$state_dir/baseline.$backend"
pending="$state_dir/pending.$backend"
thermal_active="$state_dir/thermal.active"

heartbeat_fresh() {
    local file pid modified now
    file=$1
    [[ -f $file ]] && read -r pid < "$file" && [[ $pid =~ ^[1-9][0-9]{0,9}$ ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    modified="$(stat -f %m "$file")" && now="$(date +%s)" || return 1
    [[ $modified =~ ^[0-9]+$ && $now =~ ^[0-9]+$ ]] || return 1
    (( now >= modified && now - modified < 4 ))
}

thermal_ready() {
    heartbeat_fresh "$state_dir/thermal.controller" && heartbeat_fresh "$state_dir/thermal.watchdog"
}

# State fields: battery, AC, UPS, PL1 field, PL2 field, Turbo.
# A dash denotes an absent power source or an unavailable hardware field.
read_power_sources() {
    local output
    output="$(pmset -g custom)" || return 1
    awk '
        /^Battery Power:/ { source = "b"; next }
        /^AC Power:/ { source = "c"; next }
        /^UPS Power:/ { source = "u"; next }
        /^[^[:space:]]/ { source = "" }
        source != "" && $1 == "lowpowermode" && $2 ~ /^[01]$/ { value[source] = $2 }
        END {
            if (!("b" in value) && !("c" in value) && !("u" in value)) exit 1
            printf "%s %s %s\n", ("b" in value ? value["b"] : "-"),
                ("c" in value ? value["c"] : "-"), ("u" in value ? value["u"] : "-")
        }
    ' <<< "$output"
}

read_state() {
    local sources limits turbo first second locked
    sources="$(read_power_sources)" || return 1
    if [[ $backend == system ]]; then
        printf '%s - - -\n' "$sources"
        return
    fi

    # These commands only open already loaded IOKit services.
    limits="$("$helper_dir/mmioshift" limits)" || return 2
    if [[ ! $limits =~ ^[0-9]{1,5}\ [0-9]{1,5}\ [01]$ ]]; then return 2; fi
    read -r first second locked <<< "$limits"
    if [[ $locked == 1 ]]; then return 3; fi
    turbo="$("$helper_dir/mmioshift" turbo)" || return 2
    if [[ ! $turbo =~ ^[01]$ ]]; then return 2; fi
    printf '%s %s %s %s\n' "$sources" "$first" "$second" "$turbo"
}

profile_for() {
    local state mode b c u pl1 pl2 turbo
    state=$1
    if [[ $backend == hardware && -f $thermal_active ]] && thermal_ready; then
        read -r b c u pl1 pl2 turbo <<< "$state"
        if [[ $b != 1 && $c != 1 && $u != 1 ]] &&
            (( pl1 >= 32832 && pl1 <= 33048 && pl2 >= pl1 && pl2 <= 33128 )); then
            printf 'max\n'; return
        fi
    fi
    for mode in eco max; do
        if [[ $backend == hardware && $mode == max ]]; then continue; fi
        if [[ $state == "$(target_for "$state" "$mode")" ]]; then
            printf '%s\n' "$mode"
            return
        fi
    done
    printf 'unknown\n'
}

target_for() {
    local battery ac ups low=0 limits='- - -'
    read -r battery ac ups _ <<< "$1"
    if [[ $2 == eco ]]; then
        low=1
        if [[ $backend == hardware ]]; then limits='32832 32864 0'; fi # 8/12 W, enabled
    elif [[ $backend == hardware ]]; then
        limits='32832 32864 0' # start at 8/12 W with Turbo disabled
    fi
    if [[ $battery != - ]]; then battery=$low; fi
    if [[ $ac != - ]]; then ac=$low; fi
    if [[ $ups != - ]]; then ups=$low; fi
    printf '%s %s %s %s\n' "$battery" "$ac" "$ups" "$limits"
}

write_state() {
    local from_b from_c from_u from_pl1 from_pl2 from_turbo
    local to_b to_c to_u to_pl1 to_pl2 to_turbo result=0
    read -r from_b from_c from_u from_pl1 from_pl2 from_turbo <<< "$1"
    read -r to_b to_c to_u to_pl1 to_pl2 to_turbo <<< "$2"
    if [[ $from_b != "$to_b" && $to_b != - ]]; then pmset -b lowpowermode "$to_b" >&2 || result=1; fi
    if [[ $from_c != "$to_c" && $to_c != - ]]; then pmset -c lowpowermode "$to_c" >&2 || result=1; fi
    if [[ $from_u != "$to_u" && $to_u != - ]]; then pmset -u lowpowermode "$to_u" >&2 || result=1; fi
    if [[ $backend == hardware ]]; then
        if [[ $from_pl1 != "$to_pl1" || $from_pl2 != "$to_pl2" ]]; then
            "$helper_dir/mmioshift" setlimits "$to_pl1" "$to_pl2" >&2 || result=1
        fi
        if [[ $from_turbo != "$to_turbo" ]]; then
            "$helper_dir/mmioshift" turbo "$to_turbo" >&2 || result=1
        fi
    fi
    return "$result"
}

save_baseline() {
    local tmp
    tmp="$(mktemp "$baseline.XXXXXX")" || return 1
    if printf '%s\n' "$1" > "$tmp" && mv -f -- "$tmp" "$baseline"; then return 0; fi
    rm -f -- "$tmp"
    return 1
}

# Profile changes take the same lock as thermal writes. Lower power before
# disabling an active controller, so a failed switch cannot strand high limits.
if [[ $1 != status && $1 != thermal && $1 != thermal-failsafe && $1 != thermal-recover && -e $thermal_active ]]; then
    if [[ $backend != hardware ]] || ! touch -- "$pending" ||
        ! "$helper_dir/mmioshift" thermal 8 12 0 >&2 || ! rm -f -- "$thermal_active"; then
        reply partial "$backend" unknown rollback
        exit 1
    fi
fi

# Used by the controller and watchdog, including when normal reads have failed.
# A successful safe write also clears the pending marker: the session is
# intentionally over and the controller log records the failure.
if [[ $1 == thermal-failsafe || $1 == thermal-recover ]]; then
    if [[ ! -e $thermal_active ]]; then reply ok "$backend" unknown none; exit 0; fi
    if [[ $1 == thermal-failsafe ]] &&
        { ! read -r active_session < "$thermal_active" || [[ $active_session != "$2" ]]; }; then
        reply ok "$backend" unknown none; exit 0
    fi
    if [[ $backend != hardware ]] || ! touch -- "$pending"; then
        reply partial "$backend" unknown storage; exit 1
    fi
    if "$helper_dir/mmioshift" thermal 8 12 0 >&2 && rm -f -- "$thermal_active" "$pending"; then
        reply ok "$backend" unknown none; exit 0
    fi
    reply partial "$backend" unknown rollback; exit 1
fi

if [[ $1 == thermal ]]; then
    if [[ $backend != hardware || ! -f $thermal_active || -e $pending ]] ||
        ! read -r active_session < "$thermal_active" || [[ $active_session != "$2" ]]; then
        reply unavailable "$backend" unknown inactive
        exit 1
    fi
    # The actuator verifies both registers in the same driver session.
    # Profile reads (pmset and separate driver opens) are only needed below.
    if ! touch -- "$pending"; then reply error "$backend" unknown storage; exit 1; fi
    if "$helper_dir/mmioshift" thermal "$3" "$4" "$5" >&2 && rm -f -- "$pending"; then
        reply ok "$backend" max none
        exit 0
    fi
    "$helper_dir/mmioshift" thermal 8 12 0 >&2 || echo 'Cannot apply safe thermal limits' >&2
    reply partial "$backend" unknown rollback
    exit 1
fi

state="$(read_state)"
read_result=$?
if ((read_result != 0)); then
    case "$read_result" in
        2) reason=driver ;;
        3) reason=locked ;;
        *) reason=lowpower ;;
    esac
    if [[ -e $pending ]]; then reply partial "$backend" unknown "$reason"
    else reply unavailable "$backend" unknown "$reason"
    fi
    exit 1
fi

if [[ $1 == status ]]; then
    if [[ -e $pending ]]; then reply partial "$backend" unknown rollback; exit 1; fi
    if [[ $backend == hardware && -f $thermal_active ]] && ! thermal_ready; then
        reply error "$backend" unknown controller; exit 1
    fi
    reply ok "$backend" "$(profile_for "$state")" none
    exit 0
fi

if [[ $1 == apply && $2 == max && $backend == hardware ]] && ! thermal_ready; then
    reply error "$backend" "$(profile_for "$state")" controller
    exit 1
fi

if [[ $1 == restore && ! -f $baseline ]]; then
    reply error "$backend" "$(profile_for "$state")" no_baseline
    exit 1
fi
if [[ $1 == restore ]]; then
    if ! read -r target < "$baseline" ||
        [[ ! $target =~ ^[01-]\ [01-]\ [01-]\ ([0-9]{1,5}\ [0-9]{1,5}\ [01]|-\ -\ -)$ ]]; then
        reply error "$backend" unknown storage
        exit 1
    fi
else
    target="$(target_for "$state" "$2")"
    if [[ ! -e $baseline ]] && ! save_baseline "$state"; then
        reply error "$backend" "$(profile_for "$state")" storage
        exit 1
    fi
fi

was_partial=0
if [[ -e $pending ]]; then was_partial=1; fi
if ! touch -- "$pending"; then
    reply error "$backend" unknown storage
    exit 1
fi

# An interrupted operation leaves the marker in place for the next status/restore.
if write_state "$state" "$target" && verified="$(read_state)" && [[ $verified == "$target" ]]; then
    if [[ $1 == apply && $2 == max && $backend == hardware ]]; then
        if ! thermal_ready || ! session_file="$(mktemp "$state_dir/thermal.XXXXXXXX")"; then
            reply partial "$backend" unknown controller; exit 1
        fi
        session_id=${session_file##*/}
        if ! printf '%s\n' "$session_id" > "$session_file" || ! mv -f -- "$session_file" "$thermal_active"; then
            rm -f -- "$session_file"
            reply partial "$backend" unknown storage; exit 1
        fi
    fi
    if ! rm -f -- "$pending"; then reply partial "$backend" unknown storage; exit 1; fi
    if [[ $1 == restore ]] && ! rm -f -- "$baseline"; then reply error "$backend" "$(profile_for "$target")" storage; exit 1; fi
    reply ok "$backend" "$(profile_for "$target")" none
    exit 0
fi

if [[ $1 == apply && $2 == max && $backend == hardware ]]; then
    "$helper_dir/mmioshift" thermal 8 12 0 >&2 || echo 'Cannot apply safe thermal limits' >&2
    reply partial "$backend" unknown rollback
    exit 1
fi

echo 'Power Mode apply or read-back failed, attempting rollback' >&2
if ! current="$(read_state)"; then current=$target; fi
if ! write_state "$current" "$state"; then echo 'Power Mode rollback command failed' >&2; fi
if verified="$(read_state)" && [[ $verified == "$state" ]]; then
    if [[ $was_partial == 0 ]] && rm -f -- "$pending"; then
        reply error "$backend" "$(profile_for "$state")" apply_failed
        exit 1
    fi
fi
reply partial "$backend" unknown rollback
exit 1
