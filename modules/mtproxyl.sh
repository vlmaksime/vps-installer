#!/usr/bin/env bash

MTPROXYL_INSTALL_DIR="/opt/mtproxyl"
MTPROXYL_PANEL_BINARY="/usr/local/bin/mtproxyl-panel"
MTPROXYL_PANEL_CONFIG="/etc/mtproxyl-panel/config.toml"

mtproxyl_port_is_busy() {
    local port="$1"

    ss -lntH 2>/dev/null |
        awk -v suffix=":$port" '$4 ~ (suffix "$") { found=1 }
            END { exit !found }'
}

mtproxyl_show_port() {
    local port="$1"

    echo "Порт $port:"
    ss -lntp 2>/dev/null |
        awk -v suffix=":$port" '$4 ~ (suffix "$") { print }'
}

mtproxyl_check_free_port() {
    local port="$1"

    if mtproxyl_port_is_busy "$port"; then
        log_error "Порт $port уже занят."
        mtproxyl_show_port "$port"
        return 1
    fi

    echo "[OK] Порт $port свободен."
}

mtproxyl_set_flag() {
    local key="$1"
    local value="${2:-true}"
    local config="$CONFIG_FILE"
    local count

    if [[ "$value" != "true" && "$value" != "false" ]]; then
        log_error "Недопустимое значение флага: $value"
        return 1
    fi

    if [[ ! -f "$config" ]]; then
        log_error "Файл настроек не найден: $config"
        return 1
    fi

    count=$(grep -c "^${key}=" "$config" || true)

    if [[ "$count" != "1" ]]; then
        log_error "В settings.conf должна быть ровно одна строка ${key}."
        return 1
    fi

    if grep -Fxq "${key}=\"${value}\"" "$config"; then
        log_info "${key} уже установлен в ${value}. Изменения не требуются."
        return 0
    fi

    backup_file "$config" || return 1

    if ! sed -i "s/^${key}=.*/${key}=\"${value}\"/" "$config"; then
        log_error "Не удалось обновить ${key}."
        return 1
    fi

    log_info "${key} установлен в ${value}."
}

mtproxyl_diagnostics() {
    echo
    echo "===== ДИАГНОСТИКА MTPROXYL ====="

    if [[ -x "${MTPROXYL_INSTALL_DIR}/mtproxyl.sh" ]] &&
       command -v mtproxyl >/dev/null 2>&1; then
        echo "[OK] MTProxyL установлен."
        if [[ -f "${MTPROXYL_INSTALL_DIR}/version" ]]; then
            echo "Версия: $(cat "${MTPROXYL_INSTALL_DIR}/version")"
        fi
    else
        echo "[INFO] MTProxyL пока не установлен."
    fi

    echo
    echo "===== ДВИЖОК TELEMT ====="

    systemctl list-units --type=service --all --no-legend 2>/dev/null |
        grep -Ei 'telemt|mtproxyl' ||
        echo "[INFO] Службы MTProxyL/Telemt не обнаружены."

    echo
    echo "===== MTPROXYL-PANEL ====="

    if [[ -x "$MTPROXYL_PANEL_BINARY" ]]; then
        echo "[OK] MTProxyL-Panel установлен."
        "$MTPROXYL_PANEL_BINARY" version 2>/dev/null || true
        systemctl status mtproxyl-panel --no-pager 2>/dev/null || true

        if [[ -f "$MTPROXYL_PANEL_CONFIG" ]]; then
            echo
            echo "Параметры прослушивания панели:"
            grep -E '^[[:space:]]*(listen|base_path)[[:space:]]*=' \
                "$MTPROXYL_PANEL_CONFIG" || true
        fi
    else
        echo "[INFO] MTProxyL-Panel пока не установлена."
    fi

    echo
    echo "===== ПОРТЫ ====="

    for port in 80 443 8080 9090 9091 15080 15443 15444; do
        if mtproxyl_port_is_busy "$port"; then
            mtproxyl_show_port "$port"
        else
            echo "[FREE] $port"
        fi
    done

    echo
    echo "===== ФЛАГИ УСТАНОВКИ ====="

    grep -E '^INSTALL_MTPROXYL(_PANEL)?=' "$CONFIG_FILE" || true

    echo
}

mtproxyl_preflight() {
    echo
    echo "===== ПРЕДВАРИТЕЛЬНАЯ ПРОВЕРКА ====="

    if [[ "$EUID" -ne 0 ]]; then
        log_error "Модуль необходимо запускать от root."
        return 1
    fi

    if [[ ! -f /etc/os-release ]] ||
       ! grep -q '^VERSION_ID="24.04"' /etc/os-release; then
        log_error "Ожидается Ubuntu 24.04."
        return 1
    fi

    if ! command -v curl >/dev/null 2>&1; then
        log_error "Не найдена команда curl."
        return 1
    fi

    if [[ -e "$MTPROXYL_INSTALL_DIR" ]] ||
       [[ -e /usr/local/bin/mtproxyl ]]; then
        log_error "Обнаружена существующая установка или каталог MTProxyL."
        echo "Автоматическая установка поверх неё запрещена."
        return 1
    fi

    local port
    for port in 80 443 9090 9091 15443; do
        mtproxyl_check_free_port "$port" || return 1
    done

    if [[ -z "${MTPROXYL_VERSION:-}" ||
          -z "${TELEMT_VERSION:-}" ||
          -z "${MTPROXYL_METRICS_PORT:-}" ||
          -z "${MTPROXYL_API_PORT:-}" ]]; then
        log_error "Не все параметры MTProxyL заданы в settings.conf."
        return 1
    fi

    echo
    echo "[OK] Предварительная проверка завершена."
}

mtproxyl_install_core() {
    local installer
    local installer_url
    local rc

    echo
    echo "===== УСТАНОВКА MTPROXYL + TELEMT ====="

    if [[ -x "${MTPROXYL_INSTALL_DIR}/mtproxyl.sh" ]] ||
       command -v mtproxyl >/dev/null 2>&1; then
        log_warn "MTProxyL уже обнаружен. Повторная установка запрещена."
        return 1
    fi

    mtproxyl_preflight || return 1
    check_public_dns_domain "$WEB_DOMAIN" || return 1

    echo
    echo "Параметры установки:"
    echo "  MTProxyL:          ${MTPROXYL_VERSION}"
    echo "  Telemt:            ${TELEMT_VERSION}"
    echo "  Режим:             Manager / WEB-only"
    echo "  Движок:            Binary"
    echo "  Front:             nginx"
    echo "  WEB frontend:      ${MTPROXYL_FRONTEND}"
    echo "  WEB layout:        ${MTPROXYL_LAYOUT}"
    echo "  WEB domain:        ${WEB_DOMAIN}"
    echo "  Carrier:           ${MTPROXYL_CARRIER}"
    echo "  Carriers:          ${MTPROXYL_CARRIERS}"
    echo "  Secret mode:       ${MTPROXYL_SECRET_MODE}"
    echo "  WEB listener:      127.0.0.1:${TELEMT_WEB_PORT}"
    echo "  Nginx TLS backend:  127.0.0.1:${MTPROXYL_NGINX_PORT}"
    echo "  Публичный порт:    443 (позже через HAProxy)"
    echo "  Порт метрик:       ${MTPROXYL_METRICS_PORT}"
    echo "  API движка:        ${MTPROXYL_API_PORT}"
    echo
    echo "MTProto не устанавливается."
    echo "API управления MTProxyL не включается."
    echo "WEB-only потребует получения TLS-сертификата."
    echo "Для ACME должен быть доступен входящий TCP-порт 80."
    echo "HAProxy будет настроен отдельным этапом."
    echo

    if ! confirm_action "Установить MTProxyL и Telemt в режиме WEB-only?"; then
        echo "Установка отменена."
        return 0
    fi

    installer_url="https://raw.githubusercontent.com/Liafanx/MTProxyL/v${MTPROXYL_VERSION}/install.sh"
    installer="$(mktemp /tmp/mtproxyl-install.XXXXXX.sh)" || {
        log_error "Не удалось создать временный файл."
        return 1
    }

    if ! curl -fL --retry 3 --connect-timeout 10 \
        --max-time 120 "$installer_url" -o "$installer"; then
        rm -f "$installer"
        log_error "Не удалось скачать установщик MTProxyL."
        return 1
    fi

    if ! bash -n "$installer"; then
        rm -f "$installer"
        log_error "Синтаксическая ошибка в скачанном установщике."
        return 1
    fi

    log_info "Запуск штатного установщика MTProxyL ${MTPROXYL_VERSION}."

    if bash "$installer" \
        --version "$MTPROXYL_VERSION" \
        -- \
        --mode manager \
        --engine binary \
        --engine-version "$TELEMT_VERSION" \
        --service-name standard \
        --proxy-mode web \
        --web yes \
        --front nginx \
        --web-frontend "$MTPROXYL_FRONTEND" \
        --web-layout "$MTPROXYL_LAYOUT" \
        --web-domain "$WEB_DOMAIN" \
        --web-carrier "$MTPROXYL_CARRIER" \
        --web-carriers "$MTPROXYL_CARRIERS" \
        --web-secret-mode "$MTPROXYL_SECRET_MODE" \
        --metrics-port "$MTPROXYL_METRICS_PORT" \
        --api-port "$MTPROXYL_API_PORT" \
        --zapret2 no \
        --meko no; then
        rc=0
    else
        rc=$?
    fi

    rm -f "$installer"

    if [[ "$rc" -ne 0 ]]; then
        log_error "Установщик MTProxyL завершился с кодом $rc."
        return "$rc"
    fi

    if [[ ! -x "${MTPROXYL_INSTALL_DIR}/mtproxyl.sh" ]]; then
        log_error "Основной файл MTProxyL не найден после установки."
        return 1
    fi

    log_info "Штатный установщик завершился успешно."

    if command -v mtproxyl >/dev/null 2>&1; then
        mtproxyl web status || log_warn "Не удалось получить статус WEB Proxy."
    fi

    echo
    echo "===== ПРОВЕРКА LISTENER'ОВ ====="
    ss -lntp | grep -E ':(15080|15444|9090|9091)' || true

    mtproxyl_set_flag INSTALL_MTPROXYL || return 1

    log_info "MTProxyL установлен."
    echo "[OK] Установка ядра завершена."
    echo "Следующий этап: диагностика WEB Proxy и установка MTProxyL-Panel."
    echo "HAProxy пока не настраивался."
}
mtproxyl_install_panel() {
    local listen
    local expected_listen

    echo
    echo "===== УСТАНОВКА MTPROXYL-PANEL ====="

    if ! command -v mtproxyl >/dev/null 2>&1 ||
       [[ ! -x "${MTPROXYL_INSTALL_DIR}/mtproxyl.sh" ]]; then
        log_error "Сначала необходимо установить MTProxyL и Telemt."
        return 1
    fi

    if [[ -x "$MTPROXYL_PANEL_BINARY" ]]; then
        log_info "MTProxyL-Panel уже установлена."
        mtproxyl panel status || {
            log_error "Не удалось получить статус MTProxyL-Panel."
            return 1
        }

        source "$PROJECT_DIR/modules/nginx.sh" || return 1

        nginx_publish_panel "MTPROXYL-PANEL" "$TELEMT_PANEL_PORT" || {
            log_error "Не удалось опубликовать существующую MTProxyL-Panel."
            return 1
        }

        log_info "Существующая MTProxyL-Panel проверена и опубликована."
        return 0
    fi

    if mtproxyl_port_is_busy "$TELEMT_PANEL_PORT"; then
        log_error "Порт панели ${TELEMT_PANEL_PORT} уже занят."
        mtproxyl_show_port "$TELEMT_PANEL_PORT"
        return 1
    fi

    echo
    echo "При установке панели выбери:"
    echo "  Порт: ${TELEMT_PANEL_PORT}"
    echo "  Прослушивание: только локальная машина (127.0.0.1)"
    echo "  TLS: без отдельного сертификата для локального соединения"
    echo
    echo "Логин и пароль администратора будут введены в штатном мастере."
    echo "Не используй пароль из командной строки."
    echo

    if ! confirm_action "Запустить установщик MTProxyL-Panel?"; then
        echo "Установка панели отменена."
        return 0
    fi

    if ! mtproxyl panel install; then
        log_error "Установка MTProxyL-Panel завершилась с ошибкой."
        return 1
    fi

    if [[ ! -f "$MTPROXYL_PANEL_CONFIG" ]]; then
        log_error "Конфигурация панели не найдена."
        return 1
    fi

    listen=$(sed -nE \
        's/^[[:space:]]*listen[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' \
        "$MTPROXYL_PANEL_CONFIG" | head -n1)

    expected_listen="127.0.0.1:${TELEMT_PANEL_PORT}"

    if [[ "$listen" != "$expected_listen" ]]; then
        log_error "Панель слушает не ожидаемый локальный адрес."
        echo "Ожидалось: $expected_listen"
        echo "Получено:  ${listen:-не удалось определить}"
        echo "Останавливаем панель и отключаем её автозапуск."

        if systemctl is-active --quiet mtproxyl-panel; then
            if ! systemctl stop mtproxyl-panel; then
                log_error "Не удалось остановить MTProxyL-Panel."
                return 1
            fi
        fi

        if systemctl is-enabled --quiet mtproxyl-panel; then
            if ! systemctl disable mtproxyl-panel; then
                log_error "Не удалось отключить автозапуск MTProxyL-Panel."
                return 1
            fi
        fi

        if systemctl is-active --quiet mtproxyl-panel ||
           systemctl is-enabled --quiet mtproxyl-panel; then
            log_error "Не удалось гарантированно закрыть панель."
            return 1
        fi

        log_warn "Панель остановлена и отключена. Исправь listen перед запуском."
        return 1
    fi

    # Путь панели для будущей публикации через системный Nginx.
    if ! mtproxyl panel path /telemt-panel; then
        log_error "Не удалось установить базовый путь панели."
        return 1
    fi

    echo
    echo "===== ВКЛЮЧЕНИЕ RUNTIME-ТЕЛЕМЕТРИИ ====="

    if ! printf '%s\n' 'y' | mtproxyl expert set server.api runtime_edge_enabled true; then
        log_error "Не удалось включить runtime-телеметрию Telemt."
        return 1
    fi

    if ! mtproxyl restart; then
        log_error "Не удалось перезапустить MTProxyL-Telemt после включения телеметрии."
        return 1
    fi

    log_info "Runtime-телеметрия включена, прокси перезапущен."

    mtproxyl_set_flag INSTALL_MTPROXYL_PANEL || return 1

    log_info "MTProxyL-Panel установлена и привязана к localhost."

    source "$PROJECT_DIR/modules/nginx.sh" || return 1

    nginx_publish_panel "MTPROXYL-PANEL" "$TELEMT_PANEL_PORT" || {
        log_error "Не удалось опубликовать MTProxyL-Panel через Nginx."
        return 1
    }

    echo "[OK] Путь панели: /telemt-panel/"
    echo "[OK] Порт панели: ${TELEMT_PANEL_PORT}"
    echo "[OK] Публикация через системный Nginx выполнена."
}


mtproxyl_uninstall() {
    local cli="/usr/local/bin/mtproxyl"
    local target
    local uninstall_status

    echo
    echo "===== УДАЛЕНИЕ MTPROXYL ====="

    if [[ ! -d "$MTPROXYL_INSTALL_DIR" ]] &&
       [[ ! -L "$cli" ]]; then
        log_warn "MTProxyL не обнаружен. Штатное удаление не требуется."
        return 0
    fi

    if [[ ! -x "$cli" ]]; then
        log_error "Штатная команда MTProxyL отсутствует или недоступна: $cli"
        log_error "Автоматическое удаление невозможно."
        return 1
    fi

    target=$(readlink -f "$cli" 2>/dev/null) || {
        log_error "Не удалось определить путь штатного установщика."
        return 1
    }

    if [[ "$target" != "$MTPROXYL_INSTALL_DIR/mtproxyl.sh" ]]; then
        log_error "Путь штатной команды не совпадает с ожидаемым."
        echo "Ожидается: $MTPROXYL_INSTALL_DIR/mtproxyl.sh"
        echo "Обнаружено: $target"
        return 1
    fi

    if [[ ! -x "$target" ]]; then
        log_error "Файл штатного установщика не исполняемый: $target"
        return 1
    fi

    echo
    echo "Будет запущено штатное удаление MTProxyL."
    echo "Установщик самостоятельно запросит решения по дополнительным компонентам."
    echo
    echo "Системные Nginx, HAProxy, Certbot и самостоятельный AWG"
    echo "не являются целью нашего установщика VPS Installer."
    echo

    if ! confirm_action "Продолжить удаление MTProxyL?"; then
        log_info "Удаление MTProxyL отменено."
        return 0
    fi

    echo
    log_info "Запуск штатного деинсталлятора MTProxyL..."

    "$cli" uninstall
    uninstall_status=$?

    echo
    echo "===== ПРОВЕРКА РЕЗУЛЬТАТА ====="

    if [[ -d "$MTPROXYL_INSTALL_DIR" || -L "$cli" ]]; then
        log_error "Удаление MTProxyL не завершено."
        echo "Код возврата штатного деинсталлятора: $uninstall_status"

        [[ -d "$MTPROXYL_INSTALL_DIR" ]] &&
            echo "[WARN] Остался каталог: $MTPROXYL_INSTALL_DIR"

        [[ -L "$cli" ]] &&
            echo "[WARN] Осталась ссылка: $cli"

        log_warn "Флаги установки оставлены без изменений."
        return 1
    fi

    if [[ "$uninstall_status" != "0" ]]; then
        log_error "Штатный деинсталлятор завершился с кодом $uninstall_status."
        log_warn "Основные файлы могли быть удалены не полностью."
        log_warn "Флаги установки оставлены без изменений."
        return 1
    fi

    log_info "Основные файлы MTProxyL удалены."

    if ! mtproxyl_set_flag INSTALL_MTPROXYL false; then
        log_error "Не удалось сбросить флаг INSTALL_MTPROXYL."
        return 1
    fi

    if [[ ! -e "$MTPROXYL_PANEL_BINARY" &&
          ! -L "$MTPROXYL_PANEL_BINARY" &&
          ! -f "$MTPROXYL_PANEL_CONFIG" ]]; then
        if ! mtproxyl_set_flag INSTALL_MTPROXYL_PANEL false; then
            log_error "Не удалось сбросить флаг INSTALL_MTPROXYL_PANEL."
            return 1
        fi
    else
        log_warn "MTProxyL-Panel обнаружена после удаления."
        log_warn "Её флаг сохранён: INSTALL_MTPROXYL_PANEL."
    fi

    echo
    log_info "Проверка удаления MTProxyL завершена."
    return 0
}

mtproxyl_module() {
    local choice

    while true; do
        echo
        echo "================================"
        echo "             MTPROXYL"
        echo "================================"
        echo "1. Диагностика"
        echo "2. Установка MTProxyL + Telemt"
        echo "3. Установка MTProxyL-Panel"
        echo "4. Удаление MTProxyL"
        echo "0. Вернуться в главное меню"
        echo "================================"

        read_menu_choice "Выбери действие: "
        choice="$MENU_CHOICE"

        case "$choice" in
            1)
                mtproxyl_diagnostics
                pause_screen
                ;;
            2)
                if mtproxyl_install_core; then
                    pause_screen
                else
                    log_error "Операция установки MTProxyL завершилась с ошибкой."
                    pause_screen
                fi
                ;;
            3)
                if mtproxyl_install_panel; then
                    pause_screen
                else
                    log_error "Операция установки панели завершилась с ошибкой."
                    pause_screen
                fi
                ;;
            4)
                if mtproxyl_uninstall; then
                    pause_screen
                else
                    log_error "Операция удаления MTProxyL завершилась с ошибкой."
                    pause_screen
                fi
                ;;
            0)
                return 0
                ;;
            *)
                echo "Неверный пункт меню."
                ;;
        esac
    done
}
