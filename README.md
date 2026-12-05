# AwesomeTouchBar v1.0 (macOS)

Кастомный Touch Bar для MacBook Pro 13" (Intel, T2): компактная телеметрия, батарея, экранный HUD, Caffeine, часы и два режима питания — `Эко` и `Макс`.

> ## ⚠️ Совместимость
>
> **Без проблем приложение работает только на MacBookPro16,3 — MacBook Pro (13-inch, 2020, Two Thunderbolt 3 ports) с Intel Core i5-8257U и macOS 13.7.8 Ventura.**
>
> Именно эта конфигурация проверена на реальном железе: интерфейс, датчики, `Эко`/`Макс`, thermal controller, watchdog и аварийные сценарии. На других моделях приложение может запуститься, но **аппаратное управление PowerMode (PL1/PL2/Turbo через MMIO/MSR) не поддерживается и не тестировалось**. Не загружайте `MMIOShift.kext`/`VoltageShift.kext` на других Mac: это небезопасно.

## Проверьте свою модель

```bash
sysctl -n hw.model
sysctl -n machdep.cpu.brand_string
sw_vers -productVersion
```

Поддерживаемая конфигурация:

```text
MacBookPro16,3
Intel(R) Core(TM) i5-8257U CPU @ 1.40GHz
13.7.8
```

| Конфигурация | Интерфейс | Аппаратный PowerMode |
|---|---|---|
| MacBookPro16,3 + i5-8257U + macOS 13.7.8 | ✅ проверено | ✅ проверено |
| MacBookPro16,3 + macOS ≠ 13.7.8 | ⚠️ может работать | ❌ только штатный `pmset lowpowermode` |
| Другой Intel Mac с Touch Bar | ⚠️ не тестировалось | ❌ платформенная проверка отключает MMIO-путь |
| Apple Silicon | ❌ нет Touch Bar | ❌ |
| Windows / Linux | отдельные проекты, не входят в этот релиз | ❌ |

## Возможности

- **PowerMode: `Эко` и `Макс`.**
  - `Эко`: 8/12 Вт, Turbo Boost выключен, штатный low-power mode включён. Подходит для батареи и тихой работы.
  - `Макс`: адаптивный thermal-контроллер с PL1/PL2 8→22/26 Вт, упреждающим коридором 79–81 °C, обратной связью по `CPU_Speed_Limit` macOS и аварийным откатом на 87,5/88 °C. Подробности — в [docs/POWER_MODE.md](docs/POWER_MODE.md).
- **Телеметрия в две строки:** диск + ОЗУ, нагрузка CPU (`%`, `GHz`, `°C`, `W`) и обороты вентилятора.
- **Компактная батарея:** 5 сегментов по 20 %, точный процент, жёлтый при ≤30 % и красный при ≤15 %. Тап открывает HUD.
- **Свайпы и HUD:** громкость, яркость экрана и подсветка клавиатуры с экранным индикатором.
- **Быстрые действия:** Caffeine (запрет сна), индикатор раскладки, часы с секундами и датой, меню питания.
- **Нативный внешний вид:** приложение работает как `LSUIElement` без иконки в Dock.

## Установка

### Из релизного архива

1. Скачайте `AwesomeTouchBar-macOS-v1.0.zip` со страницы [Releases](https://github.com/dndkds/awesome-touchbar/releases/tag/v1.0) и распакуйте.
2. В терминале из папки с `install.sh`:

   ```bash
   chmod +x install.sh
   ./install.sh
   ```

3. Установщик:
   - соберёт приложение, если рядом лежат `Sources/` и `build.sh`;
   - скопирует `AwesomeTouchBar.app` в `/Applications`;
   - зарегистрирует LaunchAgent `com.arthur.AwesomeTouchBar` в `~/Library/LaunchAgents`;
   - предложит установить root-helper PowerMode и две launchd-службы (потребуется пароль администратора);
   - заменит старое правило `sudoers` и разрешит только `status`, `apply eco`, `apply max`, `restore`.

### Kexts для аппаратного PowerMode

Для управления PL1/PL2/Turbo нужны загруженные `MMIOShift.kext` и `VoltageShift.kext`. Это сторонние kext-расширения; на macOS 13 для их загрузки обычно требуется отключённый SIP и подтверждение в Recovery/Security settings.

```bash
helper=/Library/PrivilegedHelperTools/com.arthur.AwesomeTouchBar.PowerMode/current
sudo chown -R root:wheel "$helper/MMIOShift.kext" "$helper/VoltageShift.kext"
sudo kmutil load -p "$helper/MMIOShift.kext"
sudo kmutil load -p "$helper/VoltageShift.kext"
kmutil showloaded | grep -E 'MMIOShift|VoltageShift'
```

Проверить, что hardware-путь доступен:

```bash
sudo -n /Library/PrivilegedHelperTools/com.arthur.AwesomeTouchBar.PowerMode/current/apply_mode.sh status
# ATB_POWER_MODE	ok	hardware	eco|max	none
```

Если kexts не загружены или SIP не позволяет их загрузить, приложение запустится, но `Эко`/`Макс` будут показывать ошибку драйвера. **На других моделях Mac эти kexts не загружайте.**

> После перезагрузки macOS не загружает kexts из helper-каталога автоматически. Загрузите их снова теми же командами либо установите в `/Library/Extensions` с одобрением kext в настройках безопасности — это отдельная системная настройка, не выполняемая установщиком.

### Сборка из исходников

Нужны Command Line Tools (Swift, clang) и macOS 13+:

```bash
./build.sh
./install.sh
```

`build.sh` пересоздаёт `.build_clt/` и `AwesomeTouchBar.app/`. Проверьте эти пути, если там есть нужные вам сборки.

## PowerMode

`Эко` и `Макс` переключаются виджетом питания на Touch Bar или через меню питания. Доступны также:

```bash
entry=/Library/PrivilegedHelperTools/com.arthur.AwesomeTouchBar.PowerMode/current/apply_mode.sh
sudo -n "$entry" status
sudo -n "$entry" apply eco
sudo -n "$entry" apply max
sudo -n "$entry" restore
```

- **`Эко`** выставляет 8/12 Вт и выключает Turbo на поддерживаемой конфигурации; на остальных Mac переключает штатный `lowpowermode`.
- **`Макс`** стартует с 8/12 Вт и Turbo OFF, затем контроллер поднимает лимиты до 22/26 Вт. Рабочая зона — 79–81 °C: на этой машине macOS начинает собственное ограничение `CPU_Speed_Limit` около 82–83 °C, поэтому контроллер читает `pmset -g therm` и снижает мощность раньше, чем падает частота. Аварийный откат — 87,5 °C по факту или 88 °C по прогнозу.
- **`restore`** возвращает настройки, снятые перед первым переключением. Если baseline не сохранялся, команда вернёт `no_baseline`.
- Контроллер и watchdog работают как две launchd-службы, пишут heartbeat и при потере напарника, ошибке датчика или сбое helper возвращаются к 8/12 Вт с выключенным Turbo. Сессия защищена токеном, а успешный аварийный сброс очищает `pending`, чтобы статус не застревал в `partial`.

### Результаты проверки

Полный протокол — [PowerMode/THERMAL_VALIDATION.md](PowerMode/THERMAL_VALIDATION.md). Кратко:

| Прогон | Пик | OS Speed Limit | Последняя минута |
|---|---:|---|---|
| Mixed CPU+GPU, 300 с | 82,02 °C | 87–100 % | 479M CPU + 143M GPU ops/s |
| CPU-only, 300 с | 83,00 °C | 87–100 % | 920M CPU ops/s; медиана 2,87 ГГц |
| Mixed CPU+GPU, 600 с soak | 83,27 °C | 74–79 % в конце | 301M CPU + 129M GPU ops/s |

10-минутный soak завершился в `max` без откатов и без провала в 30 %: после прогрева плата сама ограничивает систему до 74–79 %, это предел данного шасси, а не сбой контроллера. Пик 83,27 °C — ниже целевых 88 °C.

## Ограничения и риски

- **Одна модель.** Всё проверено только на `MacBookPro16,3` / `i5-8257U` / macOS `13.7.8`. Код платформенной проверки намеренно отключает MMIO-путь на других конфигурациях.
- **Программный потолок.** 88 °C — это цель политики, а не аппаратная гарантия. SMC-датчики обновляются примерно раз в секунду, `pmset`-значение может отставать.
- **Долгая смешанная нагрузка.** Через 10 минут плата упирается в собственный power/thermal limit; для многочасового рендера лучше `Эко` или снижение потолка.
- **Kexts и SIP.** Сторонние kexts не подписаны Apple; их загрузка требует ослабления безопасности системы и ручной загрузки после перезагрузки.
- **Не проверено:** сон/пробуждение, перезагрузка, одновременный отказ controller+watchdog после калибровки.
- **Нет notarization.** Приложение подписано ad-hoc; Gatekeeper может потребовать «Открыть» через контекстное меню или снятие quarantine.

## Удаление

Сначала отзовите helper, пока приложение ещё на месте:

```bash
launchctl bootout "gui/$(id -u)/com.arthur.AwesomeTouchBar" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.arthur.AwesomeTouchBar.plist"
sudo /Applications/AwesomeTouchBar.app/Contents/Resources/PowerMode/install_helper.sh revoke
sudo rm -rf /Library/PrivilegedHelperTools/com.arthur.AwesomeTouchBar.PowerMode
rm -rf /Applications/AwesomeTouchBar.app
```

Если kexts были загружены вручную, выгрузите их:

```bash
sudo kmutil unload -p /Library/PrivilegedHelperTools/com.arthur.AwesomeTouchBar.PowerMode/current/MMIOShift.kext 2>/dev/null || true
sudo kmutil unload -p /Library/PrivilegedHelperTools/com.arthur.AwesomeTouchBar.PowerMode/current/VoltageShift.kext 2>/dev/null || true
```

`revoke` останавливает обе thermal-службы, удаляет `/Library/LaunchDaemons/com.arthur.AwesomeTouchBar.Thermal*.plist` и правило sudoers, но не удаляет helper-каталог — его нужно убрать вручную, как показано выше.

## Документация

- [docs/POWER_MODE.md](docs/POWER_MODE.md) — архитектура PowerMode, пороги, протокол сессии, отказоустойчивость.
- [docs/BUILDING.md](docs/BUILDING.md) — сборка, тесты, бенчмарки, упаковка релиза.
- [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) — диагностика типовых проблем.
- [PowerMode/THERMAL_VALIDATION.md](PowerMode/THERMAL_VALIDATION.md) — сырые измерения и трассы.

## Структура проекта

```text
Sources/AwesomeTouchBar/      UI, телеметрия, PowerMode-клиент
Sources/ObjCBridge/           мост к приватному Touch Bar API
PowerMode/ThermalPolicy.swift политика PL1/PL2 и температурных порогов
PowerMode/Controller/         controller + watchdog
PowerMode/Monitor/            read-only наблюдение
PowerMode/mmioshift.mm        нативный писатель PL1/PL2/Turbo
PowerMode/Benchmark/          CPU/Metal-нагрузка и измерения
PowerMode/tests/              сценарные и lifecycle-тесты
build.sh                      сборка AwesomeTouchBar.app
install.sh                    установка приложения и PowerMode helper
```

## Лицензия

© 2026 Arthur. Исходный код и релизные сборки публикуются как есть; явная open-source лицензия не добавлена. Все права сохранены. Если вы хотите переиспользовать код, сначала свяжитесь с автором.
