# Диагностика

## Приложение не открывается

```bash
xattr -dr com.apple.quarantine /Applications/AwesomeTouchBar.app
open /Applications/AwesomeTouchBar.app
```

Если Gatekeeper блокирует запуск, откройте приложение через контекстное меню Finder. Подпись ad-hoc, notarization нет.

## Touch Bar пустой или не обновляется

Проверьте, что приложение запущено:

```bash
pgrep -fl AwesomeTouchBar
launchctl kickstart -k "gui/$(id -u)/com.arthur.AwesomeTouchBar"
```

На моделях без совместимого Touch Bar приложение не поддерживается.

## Turbo Boost снова включён после запуска

Проверьте LaunchDaemon и kext:

```bash
sudo launchctl print system/com.arthur.TurboBoostOff
kmutil showloaded | grep com.sicreative.VoltageShift
tail -50 /var/log/com.arthur.TurboBoostOff.log
```

Если macOS не разрешила kext, подтвердите его в настройках безопасности и запустите установщик ещё раз:

```bash
sudo /Applications/AwesomeTouchBar.app/Contents/Resources/TurboBoostOff/install.sh install \
  /Applications/AwesomeTouchBar.app/Contents/Resources/TurboBoostOff
```

Служба не задаёт PL1/PL2. Она только отключает Turbo Boost на проверенной конфигурации.
