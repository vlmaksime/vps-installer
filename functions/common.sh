#!/bin/bash

PROJECT_DIR="/opt/vps-installer"
CONFIG_FILE="$PROJECT_DIR/config/settings.conf"
BACKUP_DIR="$PROJECT_DIR/backups"

load_config() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        log_error "Файл настроек не найден: $CONFIG_FILE"
        return 1
    fi

    source "$CONFIG_FILE"
}

backup_file() {
    local file="$1"
    local destination
    local filename
    local timestamp
    local backup_path
    local counter=0

    if [[ ! -f "$file" ]]; then
        log_warn "Файл для резервного копирования не найден: $file"
        return 0
    fi

    destination="$BACKUP_DIR$(dirname "$file")"
    filename="$(basename "$file")"
    timestamp="$(date +%Y%m%d-%H%M%S-%N)"

    if ! mkdir -p "$destination"; then
        log_error "Не удалось создать каталог резервных копий: $destination"
        return 1
    fi

    backup_path="$destination/$filename.$timestamp.bak"

    while [[ -e "$backup_path" ]]; do
        ((counter += 1))
        backup_path="$destination/$filename.$timestamp.$counter.bak"
    done

    if ! cp -a "$file" "$backup_path"; then
        log_error "Не удалось создать резервную копию: $file"
        return 1
    fi

    log_info "Создана резервная копия: $backup_path"
}


# Безопасное сохранение основного и WEB-домена.
save_domains() {
    local main_domain="$1"
    local web_domain="$2"
    local temp_file

    if [[ ! -f "$CONFIG_FILE" ]]; then
        log_error "Файл настроек не найден: $CONFIG_FILE"
        return 1
    fi

    backup_file "$CONFIG_FILE" || return 1

    temp_file="$(mktemp "${CONFIG_FILE}.tmp.XXXXXX")" || {
        log_error "Не удалось создать временный файл настроек."
        return 1
    }

    if ! awk -v main="$main_domain" -v web="$web_domain" '
        BEGIN {
            main_seen = 0
            web_seen = 0
        }

        /^MAIN_DOMAIN=/ {
            print "MAIN_DOMAIN=\"" main "\""
            main_seen = 1
            next
        }

        /^WEB_DOMAIN=/ {
            print "WEB_DOMAIN=\"" web "\""
            web_seen = 1
            next
        }

        {
            print
        }

        END {
            if (!main_seen)
                print "MAIN_DOMAIN=\"" main "\""

            if (!web_seen)
                print "WEB_DOMAIN=\"" web "\""
        }
    ' "$CONFIG_FILE" > "$temp_file"; then
        rm -f "$temp_file"
        log_error "Не удалось сформировать новый файл настроек."
        return 1
    fi

    if ! chmod --reference="$CONFIG_FILE" "$temp_file" ||
       ! chown --reference="$CONFIG_FILE" "$temp_file" ||
       ! mv -f -- "$temp_file" "$CONFIG_FILE"; then
        rm -f "$temp_file"
        log_error "Не удалось сохранить файл настроек."
        return 1
    fi

    log_info "Настройки доменов успешно сохранены."
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

# Настройка основного домена и WEB Proxy
configure_domains() {
    local domain

    if [[ -z "${MAIN_DOMAIN:-}" ]]; then
        while true; do
            echo
            echo "===== НАСТРОЙКА ДОМЕНА ====="

            if ! read -r -p "Введи основной домен: " domain; then
                log_warn "Ввод домена прерван."
                return 1
            fi

            domain="${domain,,}"

            if [[ "$domain" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] &&
               [[ ${#domain} -le 253 ]]; then
                MAIN_DOMAIN="$domain"
                break
            fi

            echo "[ERROR] Некорректный домен. Попробуй ещё раз."
        done
    fi

    MAIN_DOMAIN="${MAIN_DOMAIN,,}"

    if [[ ! "$MAIN_DOMAIN" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] ||
       [[ ${#MAIN_DOMAIN} -gt 253 ]]; then
        log_error "В настройках указан некорректный основной домен: $MAIN_DOMAIN"
        return 1
    fi

    WEB_DOMAIN="web.$MAIN_DOMAIN"

    if ! grep -Fxq "MAIN_DOMAIN=\"$MAIN_DOMAIN\"" "$CONFIG_FILE" ||
       ! grep -Fxq "WEB_DOMAIN=\"$WEB_DOMAIN\"" "$CONFIG_FILE"; then
        check_public_dns_domain "$MAIN_DOMAIN" || return 1
        check_public_dns_domain "$WEB_DOMAIN" || return 1

        save_domains "$MAIN_DOMAIN" "$WEB_DOMAIN" || return 1
    fi

    echo
    echo "[OK] Основной домен: $MAIN_DOMAIN"
    echo "[OK] WEB Proxy:      $WEB_DOMAIN"
}


# Изменение основного домена
change_domain() {
    local new_domain
    local new_web_domain

    echo
    echo "===== ИЗМЕНЕНИЕ ДОМЕНА ====="
    echo "Текущий основной домен: $MAIN_DOMAIN"
    echo "Текущий WEB-домен:      $WEB_DOMAIN"
    echo

    while true; do
        if ! read -r -p "Введи новый основной домен: " new_domain; then
            log_warn "Ввод домена прерван."
            return 1
        fi

        new_domain="${new_domain,,}"

        if [[ "$new_domain" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] &&
           [[ ${#new_domain} -le 253 ]]; then
            break
        fi

        echo "[ERROR] Некорректный домен."
    done

    new_web_domain="web.$new_domain"

    echo
    echo "Новые настройки:"
    echo "Основной домен: $new_domain"
    echo "WEB Proxy:      $new_web_domain"
    echo

    if [[ "$new_domain" == "$MAIN_DOMAIN" ]]; then
        echo "Новый домен совпадает с текущим."
        return 0
    fi

    if ! confirm_action "Сохранить новые домены?"; then
        echo "Изменение отменено."
        return 0
    fi

    check_public_dns_domain "$new_domain" || return 1
    check_public_dns_domain "$new_web_domain" || return 1

    save_domains "$new_domain" "$new_web_domain" || return 1

    MAIN_DOMAIN="$new_domain"
    WEB_DOMAIN="$new_web_domain"

    log_info "Основной домен изменён на $MAIN_DOMAIN"
    log_info "WEB-домен изменён на $WEB_DOMAIN"

    echo "[OK] Настройки доменов сохранены."
}


# Универсальный ввод пункта меню.
# Пустой ввод соответствует пункту 0.
read_menu_choice() {
    local prompt="${1:-Выбери действие: }"

    read -r -p "$prompt" MENU_CHOICE
    MENU_CHOICE="${MENU_CHOICE:-0}"
}

# Ожидание нажатия Enter
pause_screen() {
    local prompt="${1:-Нажми Enter для продолжения...}"
    local unused

    read -r -p "$prompt" unused
}

# Универсальный запрос подтверждения
confirm_action() {
    local prompt="${1:-Продолжить?}"
    local answer

    read -r -p "$prompt [y/N]: " answer

    answer="${answer,,}"

    case "$answer" in
        y|yes|д|да)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}
