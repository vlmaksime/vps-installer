#!/usr/bin/env bash

system_check() {
    local errors=0
    local free_kb
    local dpkg_problems

    echo
    echo "===== ПРОВЕРКА СИСТЕМЫ ====="

    # Проверка root
    if [[ $EUID -eq 0 ]]; then
        echo "[OK] Права root"
    else
        echo "[ERROR] Скрипт запущен не от root"
        errors=$((errors + 1))
    fi

    # Проверка Ubuntu
    if [[ -r /etc/os-release ]]; then
        source /etc/os-release
        if [[ "$ID" == "ubuntu" && "$VERSION_ID" == "24.04" ]]; then
            echo "[OK] Ubuntu $VERSION_ID"
        else
            echo "[ERROR] Обнаружена ОС: ${PRETTY_NAME:-неизвестно}"
            echo "        Требуется Ubuntu 24.04 LTS"
            errors=$((errors + 1))
        fi
    else
        echo "[ERROR] Не найден /etc/os-release"
        errors=$((errors + 1))
    fi

    # Проверка DNS
    if getent ahostsv4 archive.ubuntu.com >/dev/null 2>&1; then
        echo "[OK] DNS разрешает archive.ubuntu.com"
    else
        echo "[ERROR] Не удаётся разрешить archive.ubuntu.com"
        errors=$((errors + 1))
    fi

    # Проверка HTTPS-доступа
    if command -v curl >/dev/null 2>&1; then
        local http_code

        if http_code=$(curl -4 -sS -o /dev/null \
            --connect-timeout 5 --max-time 15 \
            -w '%{http_code}' \
            https://archive.ubuntu.com/ubuntu/ 2>/dev/null); then

            if [[ "$http_code" =~ ^[0-9]{3}$ && "$http_code" != "000" ]]; then
                echo "[OK] HTTPS доступен (HTTP $http_code)"
            else
                echo "[ERROR] HTTPS-соединение не подтверждено"
                errors=$((errors + 1))
            fi
        else
            echo "[ERROR] Не удалось установить HTTPS-соединение с archive.ubuntu.com"
            errors=$((errors + 1))
        fi
    else
        echo "[WARN] curl не установлен, HTTPS-проверка пропущена"
    fi

    # Проверка свободного места
    free_kb=$(df -Pk / | awk 'NR==2 {print $4}')
    if [[ "$free_kb" =~ ^[0-9]+$ ]] && (( free_kb >= 1048576 )); then
        echo "[OK] Свободное место: $((free_kb / 1024)) MB"
    else
        echo "[ERROR] На корневом разделе меньше 1 GB свободного места"
        errors=$((errors + 1))
    fi

    # Проверка незавершённых операций dpkg
    dpkg_problems=$(dpkg --audit 2>&1)
    if [[ -z "$dpkg_problems" ]]; then
        echo "[OK] Состояние dpkg"
    else
        echo "[ERROR] Обнаружены незавершённые операции dpkg:"
        echo "$dpkg_problems"
        errors=$((errors + 1))
    fi

    # Проверка блокировок пакетного менеджера
    if command -v fuser >/dev/null 2>&1; then
        local lock_busy=0
        for lock in /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock \
                    /var/lib/apt/lists/lock /var/cache/apt/archives/lock; do
            if fuser "$lock" >/dev/null 2>&1; then
                lock_busy=1
            fi
        done

        if (( lock_busy == 0 )); then
            echo "[OK] Блокировки APT/dpkg не обнаружены"
        else
            echo "[ERROR] Пакетный менеджер сейчас занят"
            errors=$((errors + 1))
        fi
    else
        echo "[WARN] fuser не установлен, проверка блокировок пропущена"
    fi

    echo
    if (( errors == 0 )); then
        echo "[OK] Проверка завершена. Критических проблем нет."
        return 0
    else
        echo "[ERROR] Количество проблем: $errors"
        return 1
    fi
}

system_update() {
    echo
    echo "===== ОБНОВЛЕНИЕ UBUNTU ====="

    if ! system_check; then
        echo
        echo "Исправь обнаруженные проблемы перед обновлением."
        return 1
    fi

    echo
    echo "Будут выполнены следующие операции:"
    echo "  1. Обновление списка пакетов (apt-get update)"
    echo "  2. Обновление установленных пакетов (apt-get upgrade)"
    echo
    echo "Команда upgrade будет запущена без автоматического"
    echo "подтверждения, чтобы ты мог проверить список изменений."
    echo

    if ! confirm_action "Продолжить?"; then
        echo "Операция отменена."
        return 0
    fi

    echo
    log_info "Начато обновление списка пакетов"

    if ! apt-get update; then
        log_error "Не удалось обновить список пакетов"
        return 1
    fi

    log_info "Список пакетов обновлён"

    echo
    if ! confirm_action "Запустить обновление установленных пакетов?"; then
        echo "Обновление пакетов пропущено."
        return 0
    fi

    if apt-get upgrade; then
        log_info "Обновление пакетов завершено"
    else
        log_error "Ошибка при обновлении пакетов"
        return 1
    fi
}

system_module() {
    source "$PROJECT_DIR/modules/initial.sh"

    while true; do
        echo
        echo "================================"
        echo "       ПОДГОТОВКА СИСТЕМЫ"
        echo "================================"
        echo "1. Проверить состояние системы"
        echo "2. Обновить Ubuntu"
        echo "3. Начальная настройка"
        echo "0. Вернуться в главное меню"
        echo "================================"

        read_menu_choice "Выбери действие: "
        choice="$MENU_CHOICE"

        case "$choice" in
            1)
                if system_check; then
                    :
                else
                    echo
                    echo "[WARN] Проверка завершилась с замечаниями."
                fi
                pause_screen
                ;;
            2)
                if system_update; then
                    :
                else
                    echo
                    echo "[WARN] Обновление не выполнено."
                fi
                pause_screen
                ;;
            3)
                initial_setup_module
                ;;
            0)
                return
                ;;
            *)
                echo "Неверный пункт меню."
                ;;
        esac
    done
}
