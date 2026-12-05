# Диагностика и типовые проблемы

Все команды ниже относятся к проверенной машине и требуют macOS 13.7.8. Если вы на другой модели — сначала прочитайте раздел «Совместимость» в [README](../README.md): аппаратный PowerMode там не поддерживается.

## Быстрая проверка

```bash
entry=/Library/PrivilegedHelperTools/com.arthur.AwesomeTouchBar.PowerMode/current/apply_mode.sh
sysctl -n hw.model
sysctl -n machdep.cpu.brand_string
sw_vers -productVersion
sudo -n "$entry" status
kmutil showloaded | grep -E 'MMIOShift|VoltageShift'
launchctl print system/com.arthur.AwesomeTouchBar.ThermalController 2>/dev/null | grep -E 'state =|pid ='
launchctl print system/com.arthur.AwesomeTouchBar.ThermalWatchdog 2>/dev/null | grep -E 'state =|pid ='
pmset -g therm
```

Ожидаемо:

```text
MacBookPro16,3
Intel(R) Core(TM) i5-8257U CPU @ 1.40GHz
13.7.8
ATB_POWER_MODE	ok	hardware	max	none
```

## Статусы `apply_mode.sh`

| Статус | Значение | Что делать |
|---|---|---|
| `ok ... eco` | Эко активен | — |
| `ok ... max` | Макс активен / hardware-профиль выставлен | — |
| `partial ... rollback` | Запись прервалась, есть `pending` | Повторите `apply eco` или `apply max`; при повторении смотрите лог |
| `unavailable ... driver` | Не открывается MMIO/MSR-сервис | Не загружены kexts или SIP |
| `unavailable ... lowpower` | `pmset` не отвечает | Проверьте `pmset -g custom` |
| `unavailable ... locked` | Регистры PL заблокированы до перезагрузки | Перезагрузите Mac |
| `error ... controller` | Нет свежих heartbeat controller/watchdog | Перезапустите службы / переустановите helper |
| `error ... no_baseline` | Нет сохранённого baseline для restore | Сначала примените `eco`/`max` |
| `error ... setup` | Helper не установлен/старый | `install_helper.sh install` |

## Kexts не загружены

Симптом: PowerMode показывает `driver`, `kmutil showloaded` пуст.

```bash
helper=/Library/PrivilegedHelperTools/com.arthur.AwesomeTouchBar.PowerMode/current
sudo chown -R root:wheel "$helper/MMIOShift.kext" "$helper/VoltageShift.kext"
sudo kmutil load -p "$helper/MMIOShift.kext"
sudo kmutil load -p "$helper/VoltageShift.kext"
```

Если `kmutil` возвращает ошибку подписи/политики, нужен отключённый SIP и разрешение kext в Recovery/Security settings. Это ослабляет безопасность системы; не делайте это на других моделях. После перезагрузки kexts нужно загрузить снова.

## Controller / watchdog

```bash
launchctl print system/com.arthur.AwesomeTouchBar.ThermalController
launchctl print system/com.arthur.AwesomeTouchBar.ThermalWatchdog
```

Перезапуск (без переустановки):

```bash
sudo launchctl kickstart -k system/com.arthur.AwesomeTouchBar.ThermalController
sudo launchctl kickstart -k system/com.arthur.AwesomeTouchBar.ThermalWatchdog
```

Если службы не установлены, переустановите helper:

```bash
sudo SUDO_USER="$USER" /bin/bash \
  /Applications/AwesomeTouchBar.app/Contents/Resources/PowerMode/install_helper.sh install \
  /Applications/AwesomeTouchBar.app/Contents/Resources/PowerMode
```

## Логи

`log` — встроенная команда zsh, поэтому используйте полный путь:

```bash
/usr/bin/log show --info --last 10m \
  --predicate 'subsystem == "com.arthur.AwesomeTouchBar.PowerMode"' \
  --style compact | tail -80
```

Ищите `Applied thermal limits`, `Sensor read or controller timing failed`, `exceeded its deadline`, `Requesting safe limits`.

## «0,6 ГГц» / частота падает

1. Проверьте, не в `Эко` ли вы: `status` → `eco`. В `Эко` базовая частота около 1,4 ГГц, Turbo выключен.
2. Проверьте OS-лимит: `pmset -g therm` → `CPU_Speed_Limit`. Если он 30–70 %, macOS сам ограничивает систему из-за температуры платы/питания.
3. Контроллер `Макс` читает этот лимит и снижает PL, чтобы не провалиться ещё ниже. Для длинной смешанной нагрузки (10+ минут) плата всё равно упирается в 74–79 %; это предел шасси, а не баг.
4. Если частота низкая даже в `Макс` при 60–70 °C, проверьте, что оба процесса живы и сессия активна; при необходимости переключите `Эко` → `Макс`.

## Приложение не открывается

```bash
xattr -dr com.apple.quarantine /Applications/AwesomeTouchBar.app
open /Applications/AwesomeTouchBar.app
```

Если Gatekeeper блокирует: Finder → правый клик → «Открыть». Приложение подписано ad-hoc, notarization нет.

## Touch Bar пустой / виджеты не обновились

```bash
launchctl kickstart -k "gui/$(id -u)/com.arthur.AwesomeTouchBar"
```

Проверьте, что приложение запущено:

```bash
pgrep -fl AwesomeTouchBar
```

Если Touch Bar-сервер macOS завис, помогает перезапуск приложения или вход/выход из системы. На других моделях Touch Bar приложение может не отображаться — это не поддерживаемая конфигурация.

## Восстановление настроек

```bash
entry=/Library/PrivilegedHelperTools/com.arthur.AwesomeTouchBar.PowerMode/current/apply_mode.sh
sudo -n "$entry" restore
```

`restore` возвращает baseline, снятый перед первым переключением. Если baseline нет, вернётся `no_baseline`; в этом случае примените `eco` или перезагрузитесь — macOS сбросит PL1/PL2/Turbo к значениям прошивки.

## Полное удаление

```bash
entry=/Library/PrivilegedHelperTools/com.arthur.AwesomeTouchBar.PowerMode/current/apply_mode.sh
sudo -n "$entry" apply eco
launchctl bootout "gui/$(id -u)/com.arthur.AwesomeTouchBar" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.arthur.AwesomeTouchBar.plist"
sudo /Applications/AwesomeTouchBar.app/Contents/Resources/PowerMode/install_helper.sh revoke
sudo rm -rf /Library/PrivilegedHelperTools/com.arthur.AwesomeTouchBar.PowerMode
rm -rf /Applications/AwesomeTouchBar.app
```

Если kexts были загружены, выгрузите их до удаления helper-каталога:

```bash
sudo kmutil unload -p /Library/PrivilegedHelperTools/com.arthur.AwesomeTouchBar.PowerMode/current/MMIOShift.kext 2>/dev/null || true
sudo kmutil unload -p /Library/PrivilegedHelperTools/com.arthur.AwesomeTouchBar.PowerMode/current/VoltageShift.kext 2>/dev/null || true
```

## Что не делать

- Не загружайте kexts и не запускайте `apply max` на других моделях Mac.
- Не удаляйте `/Library/PrivilegedHelperTools/.../state` вручную при активной сессии: сначала `apply eco`.
- Не запускайте `install_helper.sh revoke`, если приложение уже удалено: скрипт лежит в ресурсах приложения. Сначала отзовите helper, потом удаляйте app.
- Не публикуйте логи с серийными номерами/путями пользователя без проверки.
