#!/usr/bin/env bash

AWG_INSTALLER_DIR="/var/lib/vps-installer/awg-installer"
AWG_INSTALLER_FILE="$AWG_INSTALLER_DIR/install_amneziawg.sh"

AWG_INSTALLER_URL="https://github.com/bivlked/amneziawg-installer/releases/latest/download/install_amneziawg.sh"
AWG_SIGNATURE_URL="${AWG_INSTALLER_URL}.minisig"
AWG_SIGNATURE_FILE="$AWG_INSTALLER_FILE.minisig"

AWG_MINISIGN_PUBLIC_KEY="RWQXfpABHIpZPttqrwYrQNHRTk/iLIz4cVh9KkRwAElHP+CoW/NPEysN"

AWG_SETUP_STATE="/root/awg/setup_state"
AWG_MANAGE_SCRIPT="/root/awg/manage_amneziawg.sh"
AWG_CONFIG_FILE="/etc/amnezia/amneziawg/awg0.conf"


awg_is_installed() {
    command -v awg >/dev/null 2>&1 &&
        [[ -x "$AWG_MANAGE_SCRIPT" ]] &&
        [[ -s "$AWG_CONFIG_FILE" ]]
}


# Установка minisign только после согласия пользователя.
awg_ensure_minisign() {
    echo
    echo "===== ПРОВЕРКА MINISIGN ====="

    if command -v minisign >/dev/null 2>&1; then
        log_info "minisign уже установлен."
        return 0
    fi

    log_warn "minisign не найден."
    echo
    echo "Для проверки подлинности установщика AmneziaWG"
    echo "необходимо установить пакет minisign из репозитория Ubuntu."
    echo

    if ! confirm_action "Установить minisign через APT?"; then
        log_error "Без minisign проверка подписи невозможна."
        log_error "Установка AmneziaWG отменена."
        return 1
    fi

    if ! command -v apt-get >/dev/null 2>&1; then
        log_error "Команда apt-get не найдена."
        return 1
    fi

    echo
    echo "Обновление списка пакетов..."

    if ! apt-get update; then
        log_error "Не удалось обновить список пакетов."
        return 1
    fi

    echo
    echo "Установка minisign..."

    if ! DEBIAN_FRONTEND=noninteractive apt-get install -y minisign; then
        log_error "Не удалось установить minisign."
        return 1
    fi

    hash -r

    if ! command -v minisign >/dev/null 2>&1; then
        log_error "После установки команда minisign не найдена."
        return 1
    fi

    log_info "minisign успешно установлен."
}


# Проверка криптографической подписи и доверенного комментария.
awg_verify_signature() {
    local installer_file="$1"
    local signature_file="$2"
    local signature_output
    local trusted_comment
    local signed_version

    if [[ ! -s "$installer_file" || ! -s "$signature_file" ]]; then
        log_error "Установщик или файл подписи отсутствует."
        return 1
    fi

    if ! signature_output=$(minisign -V \
        -P "$AWG_MINISIGN_PUBLIC_KEY" \
        -m "$installer_file" \
        -x "$signature_file" 2>&1); then
        log_error "Криптографическая проверка подписи не пройдена."
        printf '%s\n' "$signature_output"
        return 1
    fi

    trusted_comment=$(printf '%s\n' "$signature_output" |
        sed -n '/^Trusted comment: /p')

    local trusted_comment_regex='^Trusted comment: amneziawg-installer v[0-9]+(\.[0-9]+)+ install_amneziawg\.sh$'
    if [[ ! "$trusted_comment" =~ $trusted_comment_regex ]]; then
        log_error "Trusted comment отсутствует или имеет неверный формат."
        printf '%s\n' "$signature_output"
        return 1
    fi

    signed_version="${trusted_comment#Trusted comment: amneziawg-installer }"
    signed_version="${signed_version% install_amneziawg.sh}"

    log_info "Подпись подтверждена для релиза $signed_version."
}


# Очистка временных и служебных файлов с проверкой результата.
awg_cleanup_files() {
    local failed=0
    local file

    for file in "$@"; do
        if ! rm -f -- "$file"; then
            log_warn "Не удалось удалить файл: $file"
            failed=1
        fi
    done

    return "$failed"
}


awg_download_installer() {
    echo
    echo "===== ЗАГРУЗКА AMNEZIAWG INSTALLER ====="

    if ! mkdir -p "$AWG_INSTALLER_DIR"; then
        log_error "Не удалось создать каталог установщика."
        return 1
    fi

    if ! chmod 700 "$AWG_INSTALLER_DIR"; then
        log_error "Не удалось установить права доступа к каталогу."
        return 1
    fi

    local temp_file="$AWG_INSTALLER_FILE.download"
    local temp_signature="$AWG_SIGNATURE_FILE.download"

    if ! awg_cleanup_files "$temp_file" "$temp_signature"; then
        log_error "Не удалось очистить старые временные файлы."
        return 1
    fi

    if command -v wget >/dev/null 2>&1; then
        if ! wget -O "$temp_file" "$AWG_INSTALLER_URL"; then
            awg_cleanup_files "$temp_file" "$temp_signature" || true
            log_error "Не удалось скачать установщик AmneziaWG."
            return 1
        fi

        if ! wget -O "$temp_signature" "$AWG_SIGNATURE_URL"; then
            awg_cleanup_files "$temp_file" "$temp_signature" || true
            log_error "Не удалось скачать подпись установщика."
            return 1
        fi
    elif command -v curl >/dev/null 2>&1; then
        if ! curl -fL "$AWG_INSTALLER_URL" -o "$temp_file"; then
            awg_cleanup_files "$temp_file" "$temp_signature" || true
            log_error "Не удалось скачать установщик AmneziaWG."
            return 1
        fi

        if ! curl -fL "$AWG_SIGNATURE_URL" -o "$temp_signature"; then
            awg_cleanup_files "$temp_file" "$temp_signature" || true
            log_error "Не удалось скачать подпись установщика."
            return 1
        fi
    else
        log_error "Для загрузки необходим wget или curl."
        return 1
    fi

    if [[ ! -s "$temp_file" || ! -s "$temp_signature" ]]; then
        awg_cleanup_files "$temp_file" "$temp_signature" || true
        log_error "Установщик или подпись оказались пустыми."
        return 1
    fi

    if ! bash -n "$temp_file"; then
        awg_cleanup_files "$temp_file" "$temp_signature" || true
        log_error "Установщик не прошёл проверку синтаксиса."
        return 1
    fi

    echo
    echo "Проверка цифровой подписи..."

    if ! awg_verify_signature "$temp_file" "$temp_signature"; then
        awg_cleanup_files "$temp_file" "$temp_signature" || true
        return 1
    fi

    if ! chmod 700 "$temp_file" || ! chmod 600 "$temp_signature"; then
        awg_cleanup_files "$temp_file" "$temp_signature" || true
        log_error "Не удалось установить права доступа к загруженным файлам."
        return 1
    fi

    # Сначала сохраняем подпись. Установщик перемещается последним
    # и служит признаком наличия полной пары файлов.
    if ! mv -f "$temp_signature" "$AWG_SIGNATURE_FILE"; then
        awg_cleanup_files \
            "$temp_file" "$temp_signature" \
            "$AWG_INSTALLER_FILE" "$AWG_SIGNATURE_FILE" || true
        log_error "Не удалось сохранить подпись установщика."
        return 1
    fi

    if ! mv -f "$temp_file" "$AWG_INSTALLER_FILE"; then
        awg_cleanup_files \
            "$temp_file" "$temp_signature" \
            "$AWG_INSTALLER_FILE" "$AWG_SIGNATURE_FILE" || true
        log_error "Не удалось сохранить установщик."
        log_error "Неполная пара файлов удалена, если очистка прошла успешно."
        return 1
    fi

    log_info "Установщик и подпись успешно сохранены."
}
awg_diagnostics() {
    echo
    echo "===== ДИАГНОСТИКА AMNEZIAWG ====="

    if command -v awg >/dev/null 2>&1; then
        echo "[OK] Команда awg доступна"
        awg --version 2>&1 | head -n 2 || true
    else
        echo "[--] Команда awg не найдена"
    fi

    if [[ -r /sys/module/amneziawg/version ]]; then
        echo
        echo "Версия модуля ядра:"
        cat /sys/module/amneziawg/version
    else
        echo "[--] Модуль amneziawg не загружен"
    fi

    echo
    if ip link show awg0 >/dev/null 2>&1; then
        echo "[OK] Интерфейс awg0 существует"
        if ! ip -brief address show dev awg0; then
            echo "[WARN] Не удалось получить адрес интерфейса awg0"
        fi
    else
        echo "[--] Интерфейс awg0 не найден"
    fi

    echo
    if systemctl is-active --quiet awg-quick@awg0.service; then
        echo "[OK] Служба awg-quick@awg0 активна"
    else
        echo "[--] Служба awg-quick@awg0 не активна"
    fi

    if [[ -f "$AWG_SETUP_STATE" ]]; then
        echo
        echo "[WARN] Обнаружено состояние установки:"
        echo "$AWG_SETUP_STATE"
    fi
}


awg_install_or_resume() {
    echo

    if [[ -f "$AWG_SETUP_STATE" ]]; then
        echo "Обнаружена незавершённая установка."
        echo "Будет продолжена работа штатного мастера."
    elif awg_is_installed; then
        log_info "AmneziaWG уже установлен."
        awg_diagnostics
        return 0
    elif command -v awg >/dev/null 2>&1 ||
         [[ -e "$AWG_MANAGE_SCRIPT" ]] ||
         [[ -e "$AWG_CONFIG_FILE" ]] ||
         ip link show awg0 >/dev/null 2>&1 ||
         systemctl is-active --quiet awg-quick@awg0.service; then
        log_error "Обнаружены компоненты AWG без состояния установки."
        log_error "Автоматический повторный запуск запрещён."
        awg_diagnostics
        return 1
    fi

    # При возобновлении запрещено подменять исходный установщик
    # новой версией latest.
    if [[ -f "$AWG_SETUP_STATE" ]]; then
        if [[ ! -s "$AWG_INSTALLER_FILE" ]]; then
            log_error "Найдено состояние незавершённой установки AWG,"
            log_error "но исходный установщик отсутствует."
            log_error "Автоматическая загрузка другой версии запрещена."
            return 1
        fi

        if [[ ! -s "$AWG_SIGNATURE_FILE" ]]; then
            log_error "При возобновлении установки отсутствует подпись."
            log_error "Запуск запрещён."
            return 1
        fi
    fi

    # Сначала обеспечиваем наличие средства проверки подписи.
    if ! awg_ensure_minisign; then
        return 1
    fi

    # Не скачиваем новый файл поверх уже сохранённого установщика.
    if [[ ! -s "$AWG_INSTALLER_FILE" ]]; then
        if ! awg_download_installer; then
            return 1
        fi
    else
        log_info "Используется ранее загруженный установщик."
    fi

    if ! bash -n "$AWG_INSTALLER_FILE"; then
        log_error "Сохранённый установщик не прошёл проверку синтаксиса."
        return 1
    fi

    if [[ ! -s "$AWG_SIGNATURE_FILE" ]]; then
        log_error "Подпись отсутствует. Запуск запрещён."
        return 1
    fi

    echo
    echo "Повторная проверка цифровой подписи перед запуском..."

    if ! awg_verify_signature "$AWG_INSTALLER_FILE" "$AWG_SIGNATURE_FILE"; then
        log_error "Проверка подписи не пройдена. Запуск запрещён."
        return 1
    fi

    echo
    echo "===== ШТАТНЫЙ МАСТЕР AMNEZIAWG ====="
    echo
    echo "Установщик будет запущен без дополнительных параметров."
    echo "Все решения по настройке системы принимает штатный мастер."
    echo "После каждой перезагрузки снова выбери пункт 7."
    echo

    if ! confirm_action "Запустить или продолжить установку AmneziaWG?"; then
        log_info "Запуск отменён."
        return 0
    fi

    echo
    echo "Запуск официального установщика..."
    echo

    # Запуск строго без аргументов.
    # Конструкция if защищает VPS Installer от set -e.
    local result=0
    if bash "$AWG_INSTALLER_FILE"; then
        result=0
    else
        result=$?
    fi

    if (( result != 0 )); then
        log_warn "Установщик завершился с кодом $result."
        log_warn "Файлы сохранены для следующего запуска."
        return 0
    fi

    # Установка считается завершённой только при отсутствии state
    # и наличии всех основных компонентов.
    if [[ ! -f "$AWG_SETUP_STATE" ]] && awg_is_installed; then
        log_info "Установка AmneziaWG завершена."
        awg_diagnostics

        if [[ "$AWG_INSTALLER_DIR" == "/var/lib/vps-installer/awg-installer" ]]; then
            if ! rm -rf -- "$AWG_INSTALLER_DIR"; then
                log_warn "Не удалось удалить временный каталог установщика."
                log_warn "Каталог сохранён: $AWG_INSTALLER_DIR"
            else
                log_info "Временные файлы установщика удалены."
            fi
        else
            log_warn "Неожиданный путь каталога. Удаление отменено."
        fi
    else
        log_info "Полное завершение установки пока не подтверждено."
        log_info "Файлы установщика сохранены для следующего запуска."
    fi
}

awg_module() {
    echo
    echo "================================"
    echo "          AMNEZIAWG"
    echo "================================"

    if awg_is_installed && [[ ! -f "$AWG_SETUP_STATE" ]]; then
        log_info "AmneziaWG уже установлен."
        awg_diagnostics
        pause_screen
        return 0
    fi

    if ! awg_install_or_resume; then
        log_warn "Операция с AmneziaWG завершилась ошибкой."
        log_warn "VPS Installer продолжит работу."
    fi

    pause_screen
}
