#!/bin/zsh
set -u
echo "Установка виртуального микрофона BlackHole 2ch из официального Homebrew Cask."
if [[ -d /Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver ]]; then
  echo "BlackHole 2ch уже установлен."
else
  if ! command -v brew >/dev/null 2>&1; then
    [[ -x /opt/homebrew/bin/brew ]] && export PATH="/opt/homebrew/bin:$PATH"
  fi
  if ! command -v brew >/dev/null 2>&1; then
    echo "Homebrew не найден. Установите BlackHole с официального сайта: https://existential.audio/blackhole/"
    read -r '?Нажмите Enter для выхода. '
    exit 1
  fi
  HOMEBREW_NO_AUTO_UPDATE=1 brew install --cask blackhole-2ch
  if [[ $? -ne 0 ]]; then
    echo "Установка прервана или произошла ошибка. Скрипт не изменял системные права."
    read -r '?Нажмите Enter для выхода. '
    exit 1
  fi
fi
if [[ -d /Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver ]]; then
  echo "Готово. Перезапустите Mac, если это требуется установщиком."
  echo "Откройте Переводчик звонков и Zoom: в Zoom выберите микрофон BlackHole 2ch, динамики оставьте обычными."
else
  echo "Установка завершилась, но драйвер пока не обнаружен. Проверьте сообщения Homebrew."
fi
read -r '?Нажмите Enter для выхода. '
