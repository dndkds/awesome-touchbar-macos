#!/bin/sh
# perfd.sh — держит выбранный профиль MSR в силе и следит за температурой.
#
# Запускается из LaunchDaemon com.arthur.perf от имени root. Приложение права
# на запись MSR не имеет, поэтому лишь пишет желаемый профиль в
# /var/tmp/atb_perf_mode, а исполнять приходится здесь.
#
# Регистры пере-применяются КАЖДЫЙ цикл, а не только при смене профиля:
# прошивка и SMC возвращают 0x1FC и 0x610 обратно после сна и части термособытий,
# и одноразовой записи на перезагрузку не хватает.

BIN=/usr/local/bin/atb-perf
APP=/Applications/AwesomeTouchBar.app/Contents/MacOS/AwesomeTouchBar
STATE=/var/tmp/atb_perf_mode
BASELINE=/var/tmp/atb_perf_pl_baseline
LOG=/var/log/atb-perf.log
LIMIT=${ATB_PERF_TEMP:-97}

cpu_temp() {
    "$APP" --dump-temps 2>/dev/null | awk -F'= ' '/^CPU max/{print $2+0; exit}'
}

# Один раз сохраняем заводские лимиты, чтобы "stock" было куда возвращать.
if [ ! -s "$BASELINE" ]; then
    "$BIN" plsave >>"$LOG" 2>&1
fi

applied=""

while :; do
    want=$(cat "$STATE" 2>/dev/null)
    case "$want" in stock | max | ultra) : ;; *) want=stock ;; esac

    temp=$(cpu_temp)
    active="$want"

    # Межблок: ушли в упор к Tjmax — возвращаем защиту, какой бы профиль ни просили.
    if [ "$want" != "stock" ] && [ -n "$temp" ]; then
        if awk -v x="$temp" -v l="$LIMIT" 'BEGIN { exit !(x >= l) }'; then
            active=stock
            if [ "$applied" != "interlock" ]; then
                echo "$(date '+%F %T') межблок: ${temp}C >= ${LIMIT}C, защита возвращена" >>"$LOG"
            fi
        fi
    fi

    if [ "$applied" != "$active" ]; then
        echo "$(date '+%F %T') профиль: $active (было: ${applied:-нет})" >>"$LOG"
        applied="$active"
    fi

    "$BIN" perf "$active" >/dev/null 2>&1 || echo "$(date '+%F %T') не удалось применить $active" >>"$LOG"

    sleep 5
done
