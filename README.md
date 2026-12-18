# AwesomeTouchBar v1.0 (macOS)

Кастомный Touch Bar для MacBook Pro 13" (Intel, T2): телеметрия, батарея, экранный HUD, Caffeine, часы и меню питания.

> ## Совместимость
>
> Проверенная конфигурация: **MacBookPro16,3, Intel Core i5-8257U, macOS 13.7.8 Ventura**. На других моделях приложение может запуститься, но Touch Bar и аппаратное управление Turbo Boost не проверялись.

## Проверьте свою модель

```bash
sysctl -n hw.model
sysctl -n machdep.cpu.brand_string
sw_vers -productVersion
```

| Конфигурация | Приложение | Постоянное отключение Turbo Boost |
|---|---|---|
| MacBookPro16,3 + i5-8257U + macOS 13.7.8 | проверено | поддерживается |
| Другая модель или версия macOS | не проверено | не поддерживается |

## Возможности

- **Телеметрия:** диск, ОЗУ, загрузка CPU, частота, температура и вентилятор.
- **Компактная батарея:** процент заряда и предупреждающие цвета; тап открывает HUD.
- **Свайпы и HUD:** громкость, яркость экрана и подсветка клавиатуры.
- **Быстрые действия:** Caffeine, индикатор раскладки, часы и меню питания.
- **Нативный внешний вид:** приложение работает как `LSUIElement` без иконки в Dock.

## Turbo Boost

Установщик может включить отдельный системный LaunchDaemon, который отключает Intel Turbo Boost при каждом запуске Mac. Helper меняет только бит Turbo Boost в `IA32_MISC_ENABLE`; он не задаёт PL1/PL2 и не переключает режимы питания. Для этого используется `VoltageShift.kext`; загрузка kext может потребовать подтверждения macOS в настройках безопасности.

## Установка

### Из релизного архива

1. Скачайте `AwesomeTouchBar-macOS-v1.0.zip` со страницы [Releases](https://github.com/dndkds/awesome-touchbar/releases/tag/v1.0) и распакуйте.
2. Запустите установщик из распакованной папки:

   ```bash
   chmod +x install.sh
   ./install.sh
   ```

3. Установщик соберёт приложение, скопирует его в `/Applications` и зарегистрирует LaunchAgent. Он также предложит постоянно отключить Turbo Boost; для этого потребуются права администратора.

### Сборка из исходников

Нужны macOS 13+, Xcode Command Line Tools (`xcrun`, `clang`, `swiftc`, `codesign`):

```bash
./build.sh
./install.sh
```

`build.sh` пересоздаёт `.build_clt/` и `AwesomeTouchBar.app/`.

## Удаление

Чтобы убрать только постоянное отключение Turbo Boost:

```bash
sudo /Applications/AwesomeTouchBar.app/Contents/Resources/TurboBoostOff/install.sh revoke
```

Чтобы остановить приложение:

```bash
launchctl bootout "gui/$(id -u)/com.arthur.AwesomeTouchBar" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.arthur.AwesomeTouchBar.plist"
```

После этого можно удалить `/Applications/AwesomeTouchBar.app`.

## Документация

- [docs/BUILDING.md](docs/BUILDING.md) — сборка и установка.
- [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) — диагностика приложения и Turbo Boost helper.

## Структура проекта

```text
Sources/AwesomeTouchBar/      UI и телеметрия
Sources/ObjCBridge/           мост к приватному Touch Bar API
TurboBoostOff/                минимальный helper для отключения Turbo Boost
build.sh                      сборка AwesomeTouchBar.app
install.sh                    установка приложения
```

## Лицензия

© 2026 Arthur. Исходный код и релизные сборки публикуются как есть; явная open-source лицензия не добавлена. Все права сохранены. Если вы хотите переиспользовать код, сначала свяжитесь с автором.
