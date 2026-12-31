#!/usr/bin/env bash

# Комплексная установка VPS Installer.
# Все модули вызываются напрямую, без вложенных меню.

install_all_service_ready() {
    local service="$1"

    systemctl is-active --quiet "$service" &&
        systemctl is-enabled --quiet "$service"
}

install_all_listener_ready() {
    local address="$1"

    ss -H -lnt 2>/dev/null |
        awk -v expected="$address" '$4 == expected { found=1 }
            END { exit !found }'
}

install_all_port_ready() {
    local port="$1"

    ss -H -lnt 2>/dev/null |
        awk -v suffix=":$port" '$4 ~ (suffix "$") { found=1 }
            END { exit !found }'
}

install_all_http_ready() {
    local url="$1"
    local expected="${2:-200}"
    local code

    code="$(curl -k -sS -L -o /dev/null -w '%{http_code}' \
        --connect-timeout 5 --max-time 15 "$url" 2>/dev/null)" || return 1

    [[ "$code" == "$expected" ]]
}

install_all_public_http_ready() {
    local domain="$1"
    local path="$2"

    local code
    code="$(curl -k -sS -L -o /dev/null -w '%{http_code}' \
        --connect-timeout 5 --max-time 15 \
        --resolve "${domain}:443:127.0.0.1" \
        "https://${domain}${path}" 2>/dev/null)" || return 1

    [[ "$code" == "200" ]]
}

install_all_stage() {
    local label="$1"
    local ready_function="$2"
    local action_function="$3"
    local action_rc=0
    local ready_timeout="${4:-0}"
    local ready_elapsed=0

    echo
    echo "=================================================="
    echo "ЭТАП: $label"
    echo "=================================================="

    if "$ready_function"; then
        echo "[OK] Компонент уже установлен и проверен."
        echo "[SKIP] Повторная установка не требуется."
        return 0
    fi

    echo "[INFO] Компонент требует установки или настройки."

    if "$action_function"; then
        action_rc=0
    else
        action_rc=$?
    fi

    if (( ready_timeout > 0 )); then
        echo "[INFO] Ожидание готовности компонента (до ${ready_timeout} сек.)."

        while ! "$ready_function"; do
            if (( ready_elapsed >= ready_timeout )); then
                break
            fi

            sleep 1
            ((ready_elapsed += 1))
        done
    fi

    if "$ready_function"; then
        echo "[OK] Этап завершён. Состояние подтверждено."
        return 0
    fi

    if (( action_rc != 0 )); then
        log_error "Этап '$label' завершился с кодом $action_rc."
    else
        log_error "Этап '$label' не подтверждён после выполнения."
        log_error "Возможно, операция была отменена или завершилась не полностью."
    fi

    echo
    echo "[ОСТАНОВКА] Комплексная установка приостановлена."
    echo "Исправь проблему и запусти пункт 1 повторно."
    return 1
}

# --------------------------------------------------
# NGINX
# --------------------------------------------------

install_all_nginx_package_ready() {
    dpkg-query -W -f='${Status}' nginx 2>/dev/null |
        grep -q 'install ok installed'
}

install_all_nginx_ready() {
    install_all_nginx_package_ready || return 1
    command -v nginx >/dev/null 2>&1 || return 1
    nginx -t >/dev/null 2>&1 || return 1
    install_all_service_ready nginx.service || return 1
    install_all_listener_ready "127.0.0.1:8443" || return 1

    install_all_http_ready "http://127.0.0.1:8443/health" ||
        install_all_http_ready \
            "https://${MAIN_DOMAIN}:8443/health" || {
                curl -k -sS -o /dev/null --max-time 8 \
                    --resolve "${MAIN_DOMAIN}:8443:127.0.0.1" \
                    "https://${MAIN_DOMAIN}:8443/health" 2>/dev/null
            }
}

install_all_nginx_https_ready() {
    install_all_nginx_ready || return 1

    grep -Fq 'listen 127.0.0.1:8443 ssl' \
        /etc/nginx/sites-available/vps-installer-panels 2>/dev/null ||
        return 1

    certbot_validate_certificate \
        "$MAIN_DOMAIN" \
        "/etc/letsencrypt/live/$MAIN_DOMAIN/fullchain.pem" \
        "/etc/letsencrypt/live/$MAIN_DOMAIN/privkey.pem" \
        2592000 || return 1

    curl -k -sS -o /dev/null --max-time 10 \
        --resolve "${MAIN_DOMAIN}:8443:127.0.0.1" \
        "https://${MAIN_DOMAIN}:8443/health" 2>/dev/null
}

# --------------------------------------------------
# MTPROXYL CORE
# --------------------------------------------------

install_all_mtproxyl_ready() {
    [[ -x "$MTPROXYL_INSTALL_DIR/mtproxyl.sh" ]] || return 1
    command -v mtproxyl >/dev/null 2>&1 || return 1

    install_all_service_ready mtproxyl-telemt.service || return 1
    install_all_service_ready mtproxyl-pq-nginx.service || return 1

    install_all_listener_ready "127.0.0.1:${TELEMT_WEB_PORT}" || return 1
    install_all_listener_ready "127.0.0.1:${MTPROXYL_NGINX_PORT}" || return 1

    install_all_port_ready 80 || return 1

    mtproxyl web status >/dev/null 2>&1
}

# --------------------------------------------------
# CERTBOT
# --------------------------------------------------

install_all_certbot_ready() {
    dpkg-query -W -f='${Status}' certbot 2>/dev/null |
        grep -q 'install ok installed' || return 1

    command -v certbot >/dev/null 2>&1 || return 1
    install_all_service_ready certbot.timer
}

install_all_main_certificate_ready() {
    certbot_validate_certificate \
        "$MAIN_DOMAIN" \
        "/etc/letsencrypt/live/$MAIN_DOMAIN/fullchain.pem" \
        "/etc/letsencrypt/live/$MAIN_DOMAIN/privkey.pem" \
        2592000 || return 1

    [[ -x /etc/letsencrypt/renewal-hooks/deploy/vps-installer-nginx.sh ]]
}

install_all_web_certificate_ready() {
    certbot_validate_certificate \
        "$WEB_DOMAIN" \
        "/etc/letsencrypt/live/$WEB_DOMAIN/fullchain.pem" \
        "/etc/letsencrypt/live/$WEB_DOMAIN/privkey.pem" \
        2592000
}

# --------------------------------------------------
# HAPROXY
# --------------------------------------------------

install_all_haproxy_package_ready() {
    dpkg-query -W -f='${Status}' haproxy 2>/dev/null |
        grep -q 'install ok installed'
}

install_all_haproxy_ready() {
    install_all_haproxy_package_ready || return 1
    command -v haproxy >/dev/null 2>&1 || return 1
    haproxy -c -f /etc/haproxy/haproxy.cfg >/dev/null 2>&1 || return 1

    install_all_service_ready haproxy.service || return 1
    install_all_port_ready 443 || return 1

    install_all_public_http_ready "$MAIN_DOMAIN" "/health" || return 1
    install_all_public_http_ready "$WEB_DOMAIN" "/"
}

# --------------------------------------------------
# AMNEZIAWG
# --------------------------------------------------

install_all_awg_ready() {
    awg_is_installed || return 1
    [[ ! -f "$AWG_SETUP_STATE" ]] || return 1

    install_all_service_ready awg-quick@awg0.service || return 1

    local addresses
    addresses="$(ip -4 -o addr show dev awg0 scope global 2>/dev/null |
        awk '{print $4}')"

    [[ -n "$addresses" ]] || return 1
    [[ "$(wc -l <<< "$addresses")" -eq 1 ]]
}

# --------------------------------------------------
# MTPROXYL PANEL
# --------------------------------------------------

install_all_mtproxyl_panel_ready() {
    [[ -x "$MTPROXYL_PANEL_BINARY" ]] || return 1
    [[ -f "$MTPROXYL_PANEL_CONFIG" ]] || return 1

    install_all_service_ready mtproxyl-panel.service || return 1

    install_all_listener_ready "127.0.0.1:${TELEMT_PANEL_PORT}" || return 1

    install_all_http_ready \
        "http://127.0.0.1:${TELEMT_PANEL_PORT}/telemt-panel/" || return 1

    install_all_public_http_ready "$MAIN_DOMAIN" "/telemt-panel/"
}

# --------------------------------------------------
# WGDASHBOARD
# --------------------------------------------------

install_all_wgdashboard_ready() {
    [[ -x "$WG_DASHBOARD_SCRIPT" ]] || return 1
    [[ -f "$WG_DASHBOARD_DIR/src/wg-dashboard.ini" ]] || return 1
    [[ -f "$WG_DASHBOARD_DIR/src/gunicorn.conf.py" ]] || return 1
    [[ -d "$WG_DASHBOARD_DIR/src/venv" ]] || return 1

    install_all_service_ready wg-dashboard.service || return 1

    install_all_listener_ready "127.0.0.1:${WG_DASHBOARD_PORT}" || return 1

    install_all_http_ready \
        "http://127.0.0.1:${WG_DASHBOARD_PORT}/awg-panel/" || return 1

    install_all_public_http_ready "$MAIN_DOMAIN" "/awg-panel/"
}

# --------------------------------------------------
# WGDASHBOARD CONFIGURATION / RECOVERY
# --------------------------------------------------

install_all_wgdashboard_configure() {
    echo
    echo "===== ПРОВЕРКА И НАСТРОЙКА WGDASHBOARD ====="

    if [[ ! -f "$WG_DASHBOARD_DIR/src/wg-dashboard.ini" ]]; then
        echo "Первоначальная настройка ещё не выполнена."
        wgdashboard_configure_initial_settings || return 1
    else
        echo "[OK] Конфигурация WGDashboard уже существует."
        echo "[OK] Существующие учётные данные будут сохранены."
    fi

    wgdashboard_check_awg || return 1
    wgdashboard_configure_runtime || return 1
    wgdashboard_save_install_flag || return 1
}

# --------------------------------------------------
# ADGUARD HOME
# --------------------------------------------------

install_all_adguard_ready() {
    local expected_marker="VPS_INSTALLER_ADGUARD_VERSION=$ADGUARD_VERSION"

    [[ -x "$ADGUARD_BINARY" ]] || return 1
    [[ -f "$ADGUARD_CONFIG" ]] || return 1

    adguard_install_marker_valid "$expected_marker" || return 1

    install_all_service_ready "$ADGUARD_SERVICE" || return 1

    adguard_get_awg_ip >/dev/null 2>&1 || return 1
    adguard_verify_listeners >/dev/null 2>&1 || return 1

    install_all_http_ready \
        "http://127.0.0.1:${ADGUARD_WEB_PORT}/" || return 1

    install_all_public_http_ready "$MAIN_DOMAIN" "/adguard/"
}

# --------------------------------------------------
# MAIN
# --------------------------------------------------

install_all() {
    local module

    echo
    echo "=============================================="
    echo "       КОМПЛЕКСНАЯ УСТАНОВКА VPS"
    echo "=============================================="

    if [[ "$EUID" -ne 0 ]]; then
        log_error "Комплексная установка должна выполняться от root."
        return 1
    fi

    if [[ -z "${MAIN_DOMAIN:-}" || -z "${WEB_DOMAIN:-}" ]]; then
        log_error "Домены не загружены."
        return 1
    fi

    if [[ "$WEB_DOMAIN" != "web.$MAIN_DOMAIN" ]]; then
        log_error "WEB-домен не соответствует ожидаемому web.<основной домен>."
        return 1
    fi

    # Загружаем определения функций и параметры всех модулей.
    for module in \
        initial \
        nginx \
        mtproxyl \
        certbot \
        haproxy \
        awg \
        wgdashboard \
        adguard
    do
        source "$PROJECT_DIR/modules/$module.sh" || {
            log_error "Не удалось подключить модуль $module."
            return 1
        }
    done

    echo
    echo "Основной домен: $MAIN_DOMAIN"
    echo "WEB-домен:      $WEB_DOMAIN"
    echo "Версия проекта: $PROJECT_VERSION"
    echo
    echo "Уже установленные компоненты будут проверены и пропущены."
    echo "При отмене или ошибке установка остановится."

    if ! confirm_action "Запустить комплексную установку?"; then
        log_info "Комплексная установка отменена."
        return 0
    fi

    # 1. Начальная настройка системы.
    # Ошибки отдельных пунктов фиксируются, но не прерывают
    # установку остальных компонентов.
    if initial_setup_all; then
        echo "[OK] Начальная настройка завершена."
    else
        echo "[WARN] Начальная настройка завершилась с ошибками."
        echo "[WARN] Комплексная установка будет продолжена."
    fi

    # 2. Системный Nginx.
    install_all_stage \
        "Установка Nginx" \
        install_all_nginx_ready \
        nginx_install || return 1

    # 2. MTProxyL. Его собственный frontend занимает порт 80.
    install_all_stage \
        "Установка MTProxyL + Telemt" \
        install_all_mtproxyl_ready \
        mtproxyl_install_core \
        30 || return 1

    # 3. Certbot.
    install_all_stage \
        "Установка Certbot" \
        install_all_certbot_ready \
        certbot_install || return 1

    # 4. Основной сертификат и deploy hook.
    install_all_stage \
        "Основной TLS-сертификат" \
        install_all_main_certificate_ready \
        certbot_issue_main_certificate || return 1

    # 5. Сертификат WEB Proxy.
    install_all_stage \
        "TLS-сертификат WEB Proxy" \
        install_all_web_certificate_ready \
        certbot_issue_web_certificate || return 1

    # 6. HTTPS основного Nginx.
    install_all_stage \
        "Настройка HTTPS Nginx" \
        install_all_nginx_https_ready \
        nginx_configure_https || return 1

    # 7. Установка HAProxy.
    install_all_stage \
        "Установка HAProxy" \
        install_all_haproxy_package_ready \
        haproxy_install || return 1

    # 8. SNI-маршрутизация.
    install_all_stage \
        "Настройка HAProxy SNI" \
        install_all_haproxy_ready \
        haproxy_configure_sni || return 1

    # 9. AmneziaWG.
    install_all_stage \
        "Установка AmneziaWG" \
        install_all_awg_ready \
        awg_install_or_resume || return 1

    # 10. Панель MTProxyL.
    install_all_stage \
        "Установка MTProxyL Panel" \
        install_all_mtproxyl_panel_ready \
        mtproxyl_install_panel || return 1

    # 11. WGDashboard.
    if [[ -d "$WG_DASHBOARD_DIR" ]]; then
        install_all_stage \
            "Проверка и настройка WGDashboard" \
            install_all_wgdashboard_ready \
            install_all_wgdashboard_configure || return 1
    else
        install_all_stage \
            "Установка WGDashboard" \
            install_all_wgdashboard_ready \
            wgdashboard_install || return 1
    fi

    # 12. AdGuard Home.
    install_all_stage \
        "Установка AdGuard Home" \
        install_all_adguard_ready \
        adguard_install || return 1

    echo
    echo "=============================================="
    echo "       ИТОГОВАЯ ПРОВЕРКА"
    echo "=============================================="

    local failed=0
    local check

    for check in \
        install_all_nginx_https_ready \
        install_all_mtproxyl_ready \
        install_all_certbot_ready \
        install_all_main_certificate_ready \
        install_all_web_certificate_ready \
        install_all_haproxy_ready \
        install_all_awg_ready \
        install_all_mtproxyl_panel_ready \
        install_all_wgdashboard_ready \
        install_all_adguard_ready
    do
        if "$check"; then
            echo "[OK] $check"
        else
            echo "[ОШИБКА] $check"
            failed=1
        fi
    done

    if (( failed != 0 )); then
        log_error "Итоговая проверка обнаружила проблемы."
        return 1
    fi

    echo
    echo "=============================================="
    echo "[OK] КОМПЛЕКСНАЯ УСТАНОВКА ЗАВЕРШЕНА"
    echo "=============================================="
    echo "Основной домен: https://$MAIN_DOMAIN/"
    echo "MTProxyL Panel: https://$MAIN_DOMAIN/telemt-panel/"
    echo "WGDashboard:   https://$MAIN_DOMAIN/awg-panel/"
    echo "AdGuard Home:  https://$MAIN_DOMAIN/adguard/"

    return 0
}
