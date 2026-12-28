#!/usr/bin/env bash
set -Eeuo pipefail

REPOSITORY_OWNER="vlmaksime"
REPOSITORY_NAME="vps-installer"

INSTALL_DIR="/opt/vps-installer"
RELEASE_API="https://api.github.com/repos/${REPOSITORY_OWNER}/${REPOSITORY_NAME}/releases/latest"

bootstrap_error() {
    echo "[ERROR] $*" >&2
    return 1
}

echo
echo "========================================"
echo "          VPS INSTALLER BOOTSTRAP"
echo "========================================"
echo

if [[ $EUID -ne 0 ]]; then
    bootstrap_error "Запустите bootstrap от root."
    exit 1
fi

for command_name in curl tar mktemp install python3; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
        bootstrap_error "Не найдена необходимая команда: $command_name"
        exit 1
    fi
done

if [[ -L "$INSTALL_DIR" ]]; then
    bootstrap_error "$INSTALL_DIR является символической ссылкой. Автоматическая установка отменена."
    exit 1
fi

if [[ -e "$INSTALL_DIR" ]]; then
    if [[ ! -d "$INSTALL_DIR" ]]; then
        bootstrap_error "$INSTALL_DIR существует и не является каталогом."
        exit 1
    fi

    if find "$INSTALL_DIR" -mindepth 1 -maxdepth 1 -print -quit | grep -q .; then
        bootstrap_error "Каталог $INSTALL_DIR уже существует и не пуст."
        echo "Существующие файлы не изменены."
        echo "Проверьте каталог вручную перед повторным запуском."
        exit 1
    fi

    rmdir "$INSTALL_DIR"
fi

TMP_DIR="$(mktemp -d /opt/vps-installer-bootstrap.XXXXXX)"

bootstrap_cleanup() {
    rm -rf -- "$TMP_DIR"
}

trap bootstrap_cleanup EXIT

ARCHIVE_FILE="$TMP_DIR/project.tar.gz"
EXTRACT_DIR="$TMP_DIR/project"

mkdir -p "$EXTRACT_DIR"

echo "[INFO] Получение последнего стабильного релиза..."

RELEASE_FILE="$TMP_DIR/release.json"

curl -fLsS \
    --retry 3 \
    --connect-timeout 10 \
    --max-time 60 \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "$RELEASE_API" \
    -o "$RELEASE_FILE" || {
        bootstrap_error "Не удалось получить информацию о последнем релизе."
        exit 1
    }

RELEASE_TAG="$(python3 - "$RELEASE_FILE" <<'PYRELEASE'
import json
import re
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as f:
        release = json.load(f)

    tag = release.get("tag_name", "")

    if release.get("draft") or release.get("prerelease"):
        raise ValueError("Релиз не является стабильным.")

    if not re.fullmatch(r"v?[0-9][A-Za-z0-9._+-]*", tag):
        raise ValueError("Недопустимый формат тега релиза.")

    print(tag)

except Exception as exc:
    print(f"[ERROR] Некорректный ответ GitHub API: {exc}", file=sys.stderr)
    sys.exit(1)
PYRELEASE
)" || {
    bootstrap_error "Не удалось определить версию релиза."
    exit 1
}

ARCHIVE_URL="https://codeload.github.com/${REPOSITORY_OWNER}/${REPOSITORY_NAME}/tar.gz/refs/tags/${RELEASE_TAG}"

echo "[OK] Найден стабильный релиз: ${RELEASE_TAG}"
echo "[INFO] Загрузка архива ${RELEASE_TAG}..."

curl -fL \
    --retry 3 \
    --connect-timeout 10 \
    --max-time 300 \
    "$ARCHIVE_URL" \
    -o "$ARCHIVE_FILE" || {
        bootstrap_error "Не удалось загрузить архив релиза ${RELEASE_TAG}."
        exit 1
    }

[[ -s "$ARCHIVE_FILE" ]] || {
    bootstrap_error "Загруженный архив пуст."
    exit 1
}

echo "[INFO] Проверка архива..."

tar -tzf "$ARCHIVE_FILE" >/dev/null || {
    bootstrap_error "Архив повреждён или имеет неверный формат."
    exit 1
}

tar -xzf "$ARCHIVE_FILE" \
    -C "$EXTRACT_DIR" \
    --strip-components=1 || {
        bootstrap_error "Не удалось распаковать архив."
        exit 1
    }

for required_file in \
    install.sh \
    config/settings.conf.example \
    functions/common.sh \
    functions/menu.sh \
    modules/install_all.sh; do

    if [[ ! -f "$EXTRACT_DIR/$required_file" ]]; then
        bootstrap_error "В архиве отсутствует $required_file"
        exit 1
    fi
done

echo "[INFO] Подготовка каталога установки..."

mv "$EXTRACT_DIR" "$INSTALL_DIR"

chmod 755 "$INSTALL_DIR/install.sh"

if [[ ! -f "$INSTALL_DIR/config/settings.conf" ]]; then
    install -m 600 \
        "$INSTALL_DIR/config/settings.conf.example" \
        "$INSTALL_DIR/config/settings.conf"
    echo "[OK] Создан локальный settings.conf."
else
    echo "[INFO] Существующий settings.conf сохранён."
fi

echo
echo "[OK] Проект размещён в $INSTALL_DIR"
echo "[INFO] Запуск основного установщика..."
echo

if bash "$INSTALL_DIR/install.sh"; then
    INSTALL_RC=0
else
    INSTALL_RC=$?
fi

exit "$INSTALL_RC"
