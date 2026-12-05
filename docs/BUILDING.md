# Сборка, тесты и упаковка релиза

Инструкция для разработки на проверенной машине: **MacBookPro16,3 / i5-8257U / macOS 13.7.8**. Сборка PowerMode рассчитана на `x86_64`; на Apple Silicon приложение собрать можно, но Touch Bar и hardware PowerMode там отсутствуют.

## Требования

- macOS 13 Ventura (калибровка и helper — строго 13.7.8).
- Xcode Command Line Tools: `xcrun`, `clang`, `swiftc`, `codesign`, `ditto`.
- `python3` для тестов и бенчмарка.
- Для аппаратного PowerMode: загруженные `MMIOShift.kext` и `VoltageShift.kext`, обычно при отключённом SIP.
- Для установки: пароль администратора. `install.sh` меняет `/Applications`, `~/Library/LaunchAgents`, `/Library/PrivilegedHelperTools`, `/Library/LaunchDaemons` и `/etc/sudoers.d`.

## Сборка приложения

```bash
cd macos-awesometouchbar
./build.sh
```

`build.sh`:

1. компилирует `DFRBridge.m`;
2. компилирует Swift-исходники в `AwesomeTouchBar.app/Contents/MacOS/AwesomeTouchBar`;
3. собирает `PowerMode/mmioshift` и `PowerMode/Controller` в `Contents/Resources/PowerMode`;
4. копирует kexts, plists, `install_helper.sh`, `configure.command`;
5. подписывает bundle ad-hoc (`codesign --force --sign -`).

> Скрипт удаляет и пересоздаёт `.build_clt/` и `AwesomeTouchBar.app/`. Не держите там ничего нужного.

Проверка подписи и версии:

```bash
codesign --verify --deep --strict --verbose=2 AwesomeTouchBar.app
/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' AwesomeTouchBar.app/Contents/Info.plist
```

## Установка

```bash
./install.sh
```

Скрипт спросит, устанавливать ли passwordless PowerMode helper. Если ответить `Y`, он выполнит `install_helper.sh install` через `sudo` и поставит:

- `/Library/PrivilegedHelperTools/com.arthur.AwesomeTouchBar.PowerMode/current` (root-owned);
- `com.arthur.AwesomeTouchBar.ThermalController.plist` и `...ThermalWatchdog.plist` в `/Library/LaunchDaemons`;
- правило `/etc/sudoers.d/awesometouchbar-powermode` только для `status`, `apply eco`, `apply max`, `restore`;
- LaunchAgent приложения в `~/Library/LaunchAgents`.

Для ручной установки helper без приложения:

```bash
sudo SUDO_USER="$USER" /bin/bash \
  AwesomeTouchBar.app/Contents/Resources/PowerMode/install_helper.sh install \
  "$PWD/AwesomeTouchBar.app/Contents/Resources/PowerMode"
```

`install_helper.sh revoke` останавливает thermal-службы, удаляет daemons и sudoers, но не удаляет helper-каталог.

## Тесты

Все команды выполняются из корня `macos-awesometouchbar`.

### Политика

```bash
swiftc -O PowerMode/ThermalPolicy.swift PowerMode/tests/main.swift -o /tmp/atb-policy-tests
/tmp/atb-policy-tests
```

Покрывает разгон, потолок 22/26 Вт, тримку, одиночный скачок, подтверждённый прогноз, OS speed limit, аварийный откат и невалидные датчики.

### Актуатор

```bash
clang++ -std=c++11 -O2 PowerMode/tests/thermal_actuator.cpp -o /tmp/atb-actuator-test
/tmp/atb-actuator-test
```

Проверяет порядок Turbo/PL1/PL2 и аварийное восстановление при сбоях записи.

### Helper

```bash
python3 PowerMode/tests/helper_thermal.py
```

Изолированный каталог, фейковые `pmset`/`mmioshift`, проверка `thermal`, `thermal-failsafe`, `thermal-recover`, блокировки, pending и `apply max` при живых heartbeat.

### Controller/watchdog

```bash
clang -c -O2 -fobjc-arc -I Sources/ObjCBridge/include Sources/ObjCBridge/DFRBridge.m -o /tmp/atb-bridge.o
swiftc -O -D THERMAL_TESTING \
  -import-objc-header Sources/ObjCBridge/include/DFRBridge.h \
  PowerMode/ThermalPolicy.swift PowerMode/Controller/main.swift /tmp/atb-bridge.o \
  -framework AppKit -framework IOKit -o /tmp/atb-controller-test
python3 PowerMode/tests/controller_lifecycle.py /tmp/atb-controller-test
```

Проверяет heartbeat, падение controller/watchdog, ошибку датчика и повреждённый маркер сессии.

### Installer и benchmark

```bash
python3 PowerMode/tests/installer.py
python3 PowerMode/tests/benchmark.py
```

`installer.py` запускает установщик в изолированном дереве с фейковым `launchctl`; `benchmark.py` проверяет safety-сценарии `measure.py` на фейковых probe/worker.

### Полный прогон

```bash
set -e
swiftc -O PowerMode/ThermalPolicy.swift PowerMode/tests/main.swift -o /tmp/atb-policy-tests
/tmp/atb-policy-tests
clang++ -std=c++11 -O2 PowerMode/tests/thermal_actuator.cpp -o /tmp/atb-actuator-test
/tmp/atb-actuator-test
python3 PowerMode/tests/helper_thermal.py
python3 PowerMode/tests/benchmark.py
python3 PowerMode/tests/installer.py
clang -c -O2 -fobjc-arc -I Sources/ObjCBridge/include Sources/ObjCBridge/DFRBridge.m -o /tmp/atb-bridge.o
swiftc -O -D THERMAL_TESTING -import-objc-header Sources/ObjCBridge/include/DFRBridge.h \
  PowerMode/ThermalPolicy.swift PowerMode/Controller/main.swift /tmp/atb-bridge.o \
  -framework AppKit -framework IOKit -o /tmp/atb-controller-test
python3 PowerMode/tests/controller_lifecycle.py /tmp/atb-controller-test
```

## Нагрузочный бенчмарк

Соберите воркеры:

```bash
clang -O2 -Wall -Wextra -Werror PowerMode/Benchmark/cpu_work.c -o /tmp/atb-cpu-work
clang -O2 -fobjc-arc -I Sources/ObjCBridge/include PowerMode/temperature_probe.m \
  -framework AppKit -framework IOKit -o /tmp/atb-temperature-probe
swiftc -O PowerMode/Benchmark/gpu_work.swift -framework Metal -o /tmp/atb-gpu-work
```

Опциональный источник системной частоты (root-цикл `powermetrics`):

```bash
chmod +x PowerMode/Benchmark/ghz_sampler.sh
sudo PowerMode/Benchmark/ghz_sampler.sh /tmp/atb_cpu_ghz 900 &
```

Скрипт делает один замер `powermetrics` в секунду и обновляет `/tmp/atb_cpu_ghz`; `900` — количество замеров (около 15 минут). Остановить можно `sudo kill` по PID, который покажет `jobs`/`pgrep`. `--ghz-file` в `measure.py` читает этот файл; без него бенчмарк тоже работает, просто не пишет `ghz` в трассу.

Запуск 300-секундного mixed-прогона:

```bash
python3 PowerMode/Benchmark/measure.py \
  --probe /tmp/atb-temperature-probe \
  --worker /tmp/atb-cpu-work \
  --gpu-worker /tmp/atb-gpu-work \
  --workers 4 \
  --seconds 300 \
  --start-below 68 \
  --stop-at 87 \
  --require-speed-limit 95 \
  --start-timeout 120 \
  --ghz-file /tmp/atb_cpu_ghz \
  --trace PowerMode/measurements/run.jsonl
```

`measure.py` печатает JSON: `reason`, `peak_c`, `operations_per_second`, `last_60s_*`, `min_cpu_speed_limit`, `min_ghz`, `median_ghz` и т.д. Трасса не перезаписывается: указывайте новое имя.

## Упаковка релиза

```bash
rm -rf /tmp/atb-dist
mkdir /tmp/atb-dist
cp -R AwesomeTouchBar.app /tmp/atb-dist/
cp install.sh README.md /tmp/atb-dist/
cp -R docs /tmp/atb-dist/
cd /tmp/atb-dist
ditto -c -k --sequesterRsrc . /tmp/AwesomeTouchBar-macOS-v1.0.zip
shasum -a 256 /tmp/AwesomeTouchBar-macOS-v1.0.zip
```

Архив должен содержать `AwesomeTouchBar.app`, `install.sh`, `README.md` и `docs/` в корне. Проверьте `unzip -l`.

Подпись ad-hoc, notarization нет. Для распространения без предупреждений Gatekeeper нужен Developer ID и notarization; это отдельный шаг и в v1.0 не выполнялся.

## Публикация

Публичный репозиторий: <https://github.com/dndkds/awesome-touchbar>. Релиз:

```bash
gh release create v1.0 /tmp/AwesomeTouchBar-macOS-v1.0.zip \
  --repo dndkds/awesome-touchbar \
  --title "AwesomeTouchBar v1.0 (macOS)" \
  --notes-file /tmp/release-notes.md
```

Тег `v1.0` должен указывать на тот же коммит, из которого собрано приложение.
