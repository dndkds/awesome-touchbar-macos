#!/bin/bash
set -euo pipefail

payload="$(cd -P -- "$(dirname -- "$0")" && pwd)"
echo 'Настройка Power Mode. Введите пароль администратора macOS, если Terminal его запросит.'
if /usr/bin/sudo /bin/bash "$payload/install_helper.sh" install "$payload"; then
    echo 'Power Mode настроен. Вернитесь в AwesomeTouchBar и нажмите виджет питания.'
else
    echo 'Power Mode не настроен. Причина указана выше.'
    exit 1
fi
