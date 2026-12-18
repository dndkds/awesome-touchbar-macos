#!/bin/sh
# perfmode — переключить троттлинг, не помня пути и не требуя root.
#
#   perfmode status          что запрошено и что реально делает машина
#   perfmode stock           штатная защита (BD PROCHOT включён)
#   perfmode max | ultra     внешний PROCHOT игнорируется, HWP на максимум
#
# Файл состояния читает root-демон com.arthur.perf, он и применяет MSR.
# Точные значения регистров может показать только с sudo:
#   sudo atb-perf bdprochot status

STATE=/var/tmp/atb_perf_mode
APP=/Applications/AwesomeTouchBar.app/Contents/MacOS/AwesomeTouchBar

case "$1" in
    "" | status)
        want=$(cat "$STATE" 2>/dev/null)
        [ -z "$want" ] && want=stock
        echo "запрошен профиль: $want"
        if [ -x "$APP" ]; then
            "$APP" --dump-temps | awk -F'= ' '/^CPU max/{printf "температура:  %s C\n", $2+0; exit}'
            "$APP" --dump-fan | awk '{for (i = 1; i <= NF; i++) if ($i ~ /^mode=/) printf "кулер:        %s\n", ($i == "mode=1" ? "форсирован" : "автоматика")}'
        fi
        pmset -g therm 2>/dev/null | awk '/CPU_Speed_Limit/{printf "лимит СМС:    %s%%\n", $3}'
        launchctl print system/com.arthur.perf 2>/dev/null |
            awk '/^[[:space:]]*state =/{print "демон:       ", $3}'
        ;;
    stock | max | ultra)
        echo "$1" >"$STATE"
        echo "запрошен профиль: $1 (демон применит в течение 5 секунд)"
        ;;
    *)
        echo "использование: perfmode [status|stock|max|ultra]" >&2
        exit 1
        ;;
esac
