# Сборка и установка

Проверенная конфигурация: **MacBookPro16,3 / i5-8257U / macOS 13.7.8**. Для сборки нужны Xcode Command Line Tools: `xcrun`, `clang`, `swiftc`, `codesign`.

```bash
./build.sh
./install.sh
```

`build.sh` компилирует Touch Bar приложение и отдельный helper для отключения Turbo Boost. На целевой Intel-модели он также упаковывает `VoltageShift.kext`; helper и системная служба ограничены `MacBookPro16,3` / `i5-8257U` / macOS `13.7.8`.

Скрипт пересоздаёт `.build_clt/` и `AwesomeTouchBar.app/`; нужные сборки в этих каталогах следует сохранить отдельно до запуска.

Установщик копирует приложение в `/Applications` и регистрирует LaunchAgent в `~/Library/LaunchAgents`. Он отдельно спросит, включать ли системную службу, которая отключает Turbo Boost при каждом запуске Mac. Установка службы требует прав администратора и разрешённого macOS kernel extension.
