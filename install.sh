#!/bin/bash
# Build the model-free application locally. Never disable Gatekeeper or SIP.
set -euo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
unset PYTHONHOME PYTHONPATH DYLD_LIBRARY_PATH DYLD_INSERT_LIBRARIES

fail() { printf '\nMetaxy: %s\n' "$*" >&2; exit 1; }
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || fail 'Нужен Mac с Apple Silicon. Windows и Intel пока не поддерживаются.'
[[ "$(id -u)" != 0 ]] || fail 'Запусти команду обычным пользователем. Пароль администратора будет запрошен только там, где он необходим.'
os_major="$(sw_vers -productVersion | cut -d. -f1)"
[[ "$os_major" -ge 15 ]] || fail 'Нужна macOS 15 или новее.'

cache="${METAXY_INSTALL_CACHE:-$HOME/Library/Caches/Metaxy/installer}"
mkdir -p "$cache"
source_root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ ! -f "$source_root/scripts/runtime-lock.json" ]]; then
  # Also supports bash <(curl .../install.sh) after the repository is published.
  source_root="$(mktemp -d "$cache/source.XXXXXXXX")"
  printf 'Загружаю исходный код Metaxy…\n'
  curl --fail --location --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
    https://github.com/Pupok462/metaxy/archive/refs/heads/main.tar.gz -o "$source_root/source.tar.gz"
  tar -xzf "$source_root/source.tar.gz" -C "$source_root" --strip-components 1
  [[ -f "$source_root/scripts/runtime-lock.json" && -f "$source_root/install.sh" ]] || fail 'Архив исходников неполон.'
  exec /bin/bash "$source_root/install.sh" "$@"
fi
if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then
  printf '%s\n' 'bash install.sh [--prepare-only] [--runtime PATH] [--output PATH]' \
    'По умолчанию: подготовить, проверить и установить приложение + драйвер.' \
    '--prepare-only: собрать проверенный .pkg без установки или изменения аудиосистемы.' \
    'Модели и движки не устанавливаются. Нужны Apple Silicon, SDK 26+ и 3 ГБ свободного места.'
  exit 0
fi
free_kb="$(df -Pk "$cache" | awk 'NR==2 {print $4}')"
[[ "$free_kb" -ge 3145728 ]] || fail 'Для сборки нужно 3 ГБ свободного места на диске.'

if ! xcrun --find swiftc >/dev/null 2>&1; then
  printf 'Устанавливаю инструменты Apple. Подтверди системное окно установки.\n'
  xcode-select --install || true
  for ((attempt=0; attempt<240; attempt++)); do
    xcrun --find swiftc >/dev/null 2>&1 && break
    sleep 5
  done
fi
xcrun --find swiftc >/dev/null 2>&1 || fail 'Заверши установку Command Line Tools и повтори эту команду.'
sdk_major="$(xcrun --sdk macosx --show-sdk-version | cut -d. -f1)"
[[ "$sdk_major" -ge 26 ]] || fail 'Для сборки нужен macOS SDK 26+. Обнови Command Line Tools или Xcode и повтори команду.'

# A verified relocatable Python also bootstraps Macs without Python installed.
python_archive="$cache/python"
python_sha=141b69743c3d14686cce46e5264152f8f906ae31d41b2d8e2987542606ce24c9
if [[ ! -f "$python_archive" || "$(shasum -a 256 "$python_archive" | cut -d' ' -f1)" != "$python_sha" ]]; then
  curl --fail --location --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --continue-at - \
    'https://github.com/astral-sh/python-build-standalone/releases/download/20261208/cpython-3.12.16%2B20261208-aarch64-apple-darwin-install_only_stripped.tar.gz' -o "$python_archive.part"
  [[ "$(shasum -a 256 "$python_archive.part" | cut -d' ' -f1)" == "$python_sha" ]] || fail 'Не совпала контрольная сумма Python.'
  mv "$python_archive.part" "$python_archive"
fi
bootstrap="$(mktemp -d "$cache/bootstrap.XXXXXXXX")"
trap 'rm -rf -- "$bootstrap"' EXIT
tar -xzf "$python_archive" -C "$bootstrap"
export PYTHONDONTWRITEBYTECODE=1
"$bootstrap/python/bin/python3" -I -B "$source_root/scripts/install_macos.py" --cache "$cache" "$@"
