#!/usr/bin/env bash

haproxy_diagnostics() {
    echo
    echo "===== ДИАГНОСТИКА HAPROXY ====="

    if dpkg-query -W -f='${Status}' haproxy 2>/dev/null | grep -q "install ok installed"; then
        echo "[OK] Пакет HAProxy установлен"
        haproxy -v | head -n 1
    else
        echo "[INFO] Пакет HAProxy не установлен"
    fi

    echo
    echo "Состояние службы:"

    if systemctl list-unit-files haproxy.service --no-legend 2>/dev/null | grep -q haproxy; then
        systemctl is-active haproxy 2>/dev/null || true
        systemctl is-enabled haproxy 2>/dev/null || true
    else
        echo "[INFO] Служба HAProxy не обнаружена"
    fi

    echo
    echo "Проверка конфигурации:"

    if command -v haproxy >/dev/null 2>&1 && [[ -f /etc/haproxy/haproxy.cfg ]]; then
        if haproxy -c -f /etc/haproxy/haproxy.cfg; then
            echo "[OK] Конфигурация HAProxy корректна"
        else
            echo "[ERROR] Ошибка конфигурации HAProxy"
        fi
    else
        echo "[INFO] Конфигурация HAProxy пока отсутствует"
    fi

    echo
    echo "Проверка TCP портов:"

    for port in 80 443 8443 15444; do
        echo
        echo "--- TCP порт $port ---"

        if ss -ltnH "( sport = :$port )" | grep -q .; then
            ss -ltnp "( sport = :$port )"
        else
            echo "[FREE] Порт не занят"
        fi
    done

    echo
    echo "===== ДИАГНОСТИКА ЗАВЕРШЕНА ====="
    echo "Настройки и службы не изменялись."
}


haproxy_install() {
    local backup_dir="$BACKUP_DIR/haproxy"
    local backup_file
    local package_status

    echo
    echo "===== УСТАНОВКА HAPROXY ====="

    package_status=$(dpkg-query -W -f='${Status}' haproxy 2>/dev/null || true)

    # Повторный запуск не должен менять состояние уже установленной службы.
    if [[ "$package_status" == "install ok installed" ]]; then
        if ! command -v haproxy >/dev/null 2>&1; then
            log_error "Пакет HAProxy установлен, но исполняемый файл не найден."
            return 1
        fi

        echo "[OK] HAProxy уже установлен."
        haproxy -v | head -n 1

        if [[ -f /etc/haproxy/haproxy.cfg ]]; then
            if haproxy -c -f /etc/haproxy/haproxy.cfg; then
                echo "[OK] Текущая конфигурация HAProxy корректна."
            else
                log_warn "Текущая конфигурация HAProxy содержит ошибки."
                echo "[INFO] Существующая конфигурация и состояние службы не изменялись."
            fi
        else
            log_warn "Конфигурационный файл HAProxy отсутствует."
        fi

        echo "[INFO] Повторная установка не требуется."
        return 0
    fi

    echo
    echo "Проверка плана установки:"
    echo

    if ! apt-get -s install haproxy; then
        log_error "Не удалось получить план установки."
        return 1
    fi

    echo
    echo "HAProxy будет установлен из репозитория Ubuntu."
    echo "После установки служба будет остановлена и отключена."
    echo "Порт 443 не будет задействован установщиком."
    echo

    if ! confirm_action "Продолжить установку?"; then
        echo "Установка отменена."
        return 0
    fi

    # Резервное копирование существующего конфига до установки.
    if [[ -f /etc/haproxy/haproxy.cfg ]]; then
        if ! mkdir -p "$backup_dir"; then
            log_error "Не удалось создать каталог резервных копий HAProxy."
            return 1
        fi

        backup_file="$backup_dir/haproxy.cfg.$(date +%Y%m%d-%H%M%S)-$$-$(date +%N).bak"

        if ! cp -a /etc/haproxy/haproxy.cfg "$backup_file"; then
            log_error "Не удалось создать резервную копию конфигурации HAProxy."
            return 1
        fi

        echo "[OK] Резервная копия: $backup_file"
    fi

    echo
    log_info "Начата установка HAProxy"

    if ! apt-get install -y haproxy; then
        log_error "Не удалось установить HAProxy."
        return 1
    fi

    if ! command -v haproxy >/dev/null 2>&1; then
        log_error "Исполняемый файл HAProxy не найден после установки."
        return 1
    fi

    echo
    haproxy -v | head -n 1

    echo
    echo "===== ОСТАНОВКА И ОТКЛЮЧЕНИЕ HAPROXY ====="

    if ! systemctl disable --now haproxy; then
        log_error "Команда остановки и отключения HAProxy завершилась ошибкой."

        # Дополнительная попытка привести службу в безопасное состояние.
        systemctl stop haproxy >/dev/null 2>&1 || true
        systemctl disable haproxy >/dev/null 2>&1 || true

        if systemctl is-active --quiet haproxy; then
            log_error "КРИТИЧЕСКИ: HAProxy продолжает работать."
        fi

        if systemctl is-enabled --quiet haproxy; then
            log_error "HAProxy остался включён в автозагрузку."
        fi

        return 1
    fi

    if systemctl is-active --quiet haproxy; then
        log_error "Не удалось остановить HAProxy."
        return 1
    fi

    if systemctl is-enabled --quiet haproxy; then
        log_error "Не удалось отключить автозапуск HAProxy."
        return 1
    fi

    echo "[OK] Служба HAProxy остановлена."
    echo "[OK] Автозапуск HAProxy отключён."

    echo
    echo "===== ПРОВЕРКА КОНФИГУРАЦИИ ====="

    if [[ ! -f /etc/haproxy/haproxy.cfg ]]; then
        log_error "После установки отсутствует /etc/haproxy/haproxy.cfg."
        return 1
    fi

    if ! haproxy -c -f /etc/haproxy/haproxy.cfg; then
        log_error "Проверка конфигурации HAProxy завершилась ошибкой."
        return 1
    fi

    log_info "HAProxy установлен. Служба остановлена и отключена."

    echo
    echo "[OK] Установка завершена."
    echo "[OK] Исполняемый файл HAProxy доступен."
    echo "[OK] Конфигурация HAProxy корректна."
    echo "[OK] Служба остановлена."
    echo "[OK] Автозапуск отключён."
    echo "[INFO] Порт 443 пока не задействован установщиком."
    echo "[INFO] Автозапуск будет включён после настройки маршрутизации."
}

haproxy_validate_sni_settings() {
    local haproxy_port_num
    local mtproxyl_port_num
    local domain

    if [[ -z "${MAIN_DOMAIN:-}" || -z "${WEB_DOMAIN:-}" ||
          -z "${HAPROXY_PORT:-}" || -z "${MTPROXYL_NGINX_PORT:-}" ]]; then
        log_error "Не заданы необходимые параметры в settings.conf."
        return 1
    fi

    # Проверка DNS-имён: только допустимые символы и корректные метки.
    for domain in "$MAIN_DOMAIN" "$WEB_DOMAIN"; do
        if (( ${#domain} > 253 )) ||
           [[ ! "$domain" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]]; then
            log_error "Некорректное DNS-имя: $domain"
            return 1
        fi
    done

    # DNS-имена регистронезависимы.
    if [[ "${MAIN_DOMAIN,,}" == "${WEB_DOMAIN,,}" ]]; then
        log_error "Основной и WEB-домен не должны совпадать."
        return 1
    fi

    # Проверка формата портов до арифметических операций.
    if [[ ! "$HAPROXY_PORT" =~ ^[0-9]{1,5}$ ]]; then
        log_error "Некорректный публичный порт HAProxy: $HAPROXY_PORT"
        return 1
    fi

    if [[ ! "$MTPROXYL_NGINX_PORT" =~ ^[0-9]{1,5}$ ]]; then
        log_error "Некорректный backend-порт MTProxyL Nginx: $MTPROXYL_NGINX_PORT"
        return 1
    fi

    haproxy_port_num=$((10#$HAPROXY_PORT))
    mtproxyl_port_num=$((10#$MTPROXYL_NGINX_PORT))

    if (( haproxy_port_num < 1 || haproxy_port_num > 65535 )); then
        log_error "Публичный порт HAProxy должен быть в диапазоне 1–65535."
        return 1
    fi

    if (( mtproxyl_port_num < 1 || mtproxyl_port_num > 65535 )); then
        log_error "Backend-порт MTProxyL Nginx должен быть в диапазоне 1–65535."
        return 1
    fi

    # 8443 — фиксированный backend системного Nginx.
    if (( haproxy_port_num == 8443 ||
          haproxy_port_num == mtproxyl_port_num ||
          mtproxyl_port_num == 8443 )); then
        log_error "Публичный порт и backend-порты должны быть различными."
        return 1
    fi

    return 0
}



haproxy_restore_sni_backup() {
    local config="$1"
    local backup_file="$2"
    local was_active="$3"
    local was_enabled="$4"
    local port="$5"
    local restore_temp
    local restore_failed=false

    echo
    echo "===== ВОССТАНОВЛЕНИЕ HAPROXY ====="

    if [[ ! -s "$backup_file" ]]; then
        log_error "КРИТИЧЕСКИ: резервная копия отсутствует или пуста: $backup_file"
        return 1
    fi

    restore_temp=$(mktemp /etc/haproxy/.haproxy.restore.XXXXXX) || {
        log_error "КРИТИЧЕСКИ: не удалось создать временный файл восстановления."
        return 1
    }

    if ! cp -a "$backup_file" "$restore_temp"; then
        log_error "КРИТИЧЕСКИ: не удалось скопировать резервную копию."
        rm -f "$restore_temp"
        return 1
    fi

    if ! mv -f "$restore_temp" "$config"; then
        log_error "КРИТИЧЕСКИ: не удалось атомарно восстановить конфигурацию."
        rm -f "$restore_temp"
        return 1
    fi

    if ! haproxy -c -f "$config"; then
        log_error "КРИТИЧЕСКИ: восстановленная конфигурация не прошла проверку."
        return 1
    fi

    echo "[OK] Исходная конфигурация восстановлена и проверена."

    if [[ "$was_active" == true ]]; then
        if ! systemctl reload haproxy; then
            log_warn "Reload не удался. Пробуем перезапустить HAProxy."
            if ! systemctl restart haproxy; then
                log_error "КРИТИЧЕСКИ: не удалось применить исходную конфигурацию."
                restore_failed=true
            fi
        fi
    else
        if ! systemctl stop haproxy; then
            if systemctl is-active --quiet haproxy; then
                log_error "Не удалось вернуть службу в исходное состояние inactive."
                restore_failed=true
            fi
        fi
    fi

    if [[ "$was_enabled" == true ]]; then
        if ! systemctl enable haproxy; then
            log_error "Не удалось восстановить исходный автозапуск enabled."
            restore_failed=true
        fi
    else
        if ! systemctl disable haproxy; then
            log_error "Не удалось восстановить исходный автозапуск disabled."
            restore_failed=true
        fi
    fi

    if [[ "$was_active" == true ]]; then
        if ! systemctl is-active --quiet haproxy; then
            log_error "HAProxy не активен после восстановления."
            restore_failed=true
        fi

        if ! ss -ltnH "( sport = :${port} )" | grep -q .; then
            log_error "После восстановления отсутствует listener на порту ${port}."
            restore_failed=true
        fi
    else
        if systemctl is-active --quiet haproxy; then
            log_error "HAProxy остался активен, хотя до операции был остановлен."
            restore_failed=true
        fi

        if ss -ltnH "( sport = :${port} )" | grep -q .; then
            log_error "Порт ${port} продолжает прослушиваться после остановки HAProxy."
            restore_failed=true
        fi
    fi

    if [[ "$was_enabled" == true ]]; then
        if ! systemctl is-enabled --quiet haproxy; then
            log_error "Не восстановлено исходное состояние автозапуска enabled."
            restore_failed=true
        fi
    else
        if systemctl is-enabled --quiet haproxy; then
            log_error "Не восстановлено исходное состояние автозапуска disabled."
            restore_failed=true
        fi
    fi

    if [[ "$restore_failed" == true ]]; then
        log_error "КРИТИЧЕСКИ: восстановление завершилось не полностью. Требуется диагностика."
        return 1
    fi

    echo "[OK] Исходное состояние службы восстановлено."
    echo "[OK] Исходное состояние автозапуска восстановлено."
    return 0
}

haproxy_configure_sni() {
    local config="/etc/haproxy/haproxy.cfg"
    local backup_dir="$BACKUP_DIR/haproxy"
    local backup_file
    local temp_file
    local begin_count
    local end_count
    local was_active=false
    local was_enabled=false
    local service_action
    local port
    local main_http_code
    local web_http_code

    echo
    echo "===== НАСТРОЙКА SNI-МАРШРУТИЗАЦИИ HAPROXY ====="

    if ! command -v haproxy >/dev/null 2>&1 || [[ ! -f "$config" ]]; then
        log_error "HAProxy не установлен или конфигурация отсутствует."
        return 1
    fi

    local service_state
    local enabled_state

    service_state=$(systemctl is-active haproxy 2>/dev/null) || true
    enabled_state=$(systemctl is-enabled haproxy 2>/dev/null) || true

    case "$service_state" in
        active)
            was_active=true
            ;;
        inactive)
            was_active=false
            ;;
        *)
            log_error "Неожиданное состояние HAProxy: ${service_state:-неизвестно}."
            log_error "Настройка SNI отменена без изменения конфигурации."
            return 1
            ;;
    esac

    case "$enabled_state" in
        enabled)
            was_enabled=true
            ;;
        disabled)
            was_enabled=false
            ;;
        *)
            log_error "Неожиданное состояние автозапуска HAProxy: ${enabled_state:-неизвестно}."
            log_error "Настройка SNI отменена без изменения конфигурации."
            return 1
            ;;
    esac

    if ! haproxy_validate_sni_settings; then
        return 1
    fi

    begin_count=$(grep -Fxc '# BEGIN VPS-INSTALLER SNI ROUTING' "$config" || true)
    end_count=$(grep -Fxc '# END VPS-INSTALLER SNI ROUTING' "$config" || true)

    if [[ "$begin_count" != "$end_count" ||
          "$begin_count" -gt 1 ]]; then
        log_error "Обнаружены отсутствующие или дублированные маркеры управляемого блока."
        return 1
    fi

    if [[ "$begin_count" == "1" && "$end_count" == "1" ]]; then
        local begin_line
        local end_line

        begin_line=$(awk '$0 == "# BEGIN VPS-INSTALLER SNI ROUTING" { print NR; exit }' "$config")
        end_line=$(awk '$0 == "# END VPS-INSTALLER SNI ROUTING" { print NR; exit }' "$config")

        if [[ ! "$begin_line" =~ ^[0-9]+$ ||
              ! "$end_line" =~ ^[0-9]+$ ]] ||
           (( begin_line >= end_line )); then
            log_error "Маркеры SNI расположены в неправильном порядке."
            log_error "Конфигурация не будет изменена."
            return 1
        fi
    fi

    if [[ "$was_active" != true ]] &&
       ss -ltnH "( sport = :${HAPROXY_PORT} )" | grep -q .; then
        log_error "Порт ${HAPROXY_PORT} уже занят другим процессом."
        return 1
    fi

    for port in 8443 "$MTPROXYL_NGINX_PORT"; do
        if ! ss -ltnH "( sport = :${port} )" | grep -q .; then
            log_error "Backend-порт ${port} не прослушивается."
            return 1
        fi
    done

    if ! curl --connect-timeout 3 --max-time 5 -fsS \
        --resolve "${MAIN_DOMAIN}:8443:127.0.0.1" \
        "https://${MAIN_DOMAIN}:8443/health" >/dev/null; then
        log_error "Основной HTTPS backend не проходит проверку."
        return 1
    fi

    # Проверяем, не настроена ли уже корректная SNI-маршрутизация.
    begin_count=$(grep -Fxc '# BEGIN VPS-INSTALLER SNI ROUTING' "$config" || true)
    end_count=$(grep -Fxc '# END VPS-INSTALLER SNI ROUTING' "$config" || true)

    if [[ "$begin_count" == "1" && "$end_count" == "1" ]]; then
        local managed_block
        managed_block=$(sed -n \
            '/^# BEGIN VPS-INSTALLER SNI ROUTING$/,/^# END VPS-INSTALLER SNI ROUTING$/p' \
            "$config")

        if printf '%s\n' "$managed_block" | grep -Fqx 'frontend vps_installer_https' &&
           printf '%s\n' "$managed_block" | grep -Fqx "    bind *:${HAPROXY_PORT}" &&
           printf '%s\n' "$managed_block" | grep -Fqx '    mode tcp' &&
           printf '%s\n' "$managed_block" | grep -Fqx '    option tcplog' &&
           printf '%s\n' "$managed_block" | grep -Fqx "    tcp-request content reject if { req.ssl_hello_type 1 } !{ req.ssl_sni -i ${MAIN_DOMAIN} ${WEB_DOMAIN} }" &&
           printf '%s\n' "$managed_block" | grep -Fqx "    use_backend be_main_nginx if { req.ssl_sni -i ${MAIN_DOMAIN} }" &&
           printf '%s\n' "$managed_block" | grep -Fqx "    use_backend be_web_mtproxyl if { req.ssl_sni -i ${WEB_DOMAIN} }" &&
           printf '%s\n' "$managed_block" | grep -Fqx 'backend be_main_nginx' &&
           printf '%s\n' "$managed_block" | grep -Fqx '    server main_nginx 127.0.0.1:8443' &&
           printf '%s\n' "$managed_block" | grep -Fqx 'backend be_web_mtproxyl' &&
           printf '%s\n' "$managed_block" | grep -Fqx "    server mtproxyl_nginx 127.0.0.1:${MTPROXYL_NGINX_PORT} send-proxy" &&
           [[ "$was_active" == true ]] &&
           systemctl is-enabled --quiet haproxy &&
           ss -ltnH "( sport = :${HAPROXY_PORT} )" | grep -q . &&
           haproxy -c -f "$config" >/dev/null 2>&1; then

            local existing_main_code
            local existing_web_code

            existing_main_code=$(curl --connect-timeout 3 --max-time 7 \
                -sS -o /dev/null -w '%{http_code}' \
                --resolve "${MAIN_DOMAIN}:${HAPROXY_PORT}:127.0.0.1" \
                "https://${MAIN_DOMAIN}:${HAPROXY_PORT}/health" || true)

            existing_web_code=$(curl --connect-timeout 3 --max-time 7 \
                -sS -o /dev/null -w '%{http_code}' \
                --resolve "${WEB_DOMAIN}:${HAPROXY_PORT}:127.0.0.1" \
                "https://${WEB_DOMAIN}:${HAPROXY_PORT}/" || true)

            if [[ "$existing_main_code" == "200" &&
                  "$existing_web_code" == "200" ]]; then
                log_info "SNI-маршрутизация уже настроена и работает."
                echo "[OK] Конфигурация HAProxy корректна."
                echo "[OK] Основной домен: HTTP 200."
                echo "[OK] WEB-домен: HTTP 200."
                echo "[OK] HAProxy активен и включён в автозапуск."
                echo "[OK] Резервная копия не создавалась."
                echo "[OK] Конфигурация не изменялась."
                echo "[OK] HAProxy не перезагружался."
                return 0
            fi
        fi
    fi

    echo
    echo "Параметры маршрутизации:"
    echo "  ${MAIN_DOMAIN} -> 127.0.0.1:8443"
    echo "  ${WEB_DOMAIN} -> 127.0.0.1:${MTPROXYL_NGINX_PORT} (send-proxy)"
    echo "  Неизвестный SNI -> отказ"
    echo "  Публичный listener: *:${HAPROXY_PORT}"
    echo
    if [[ "$was_active" == true ]]; then
        echo "[INFO] После проверки будет выполнен reload HAProxy."
    else
        echo "[INFO] После проверки будет выполнен первый запуск HAProxy."
    fi
    echo "[INFO] После успешной проверки обоих доменов будет включён автозапуск HAProxy."
    echo

    if ! confirm_action "Создать конфигурацию SNI-маршрутизации?"; then
        echo "Операция отменена."
        return 0
    fi

    if ! mkdir -p "$backup_dir"; then
        log_error "Не удалось создать каталог резервных копий: $backup_dir"
        return 1
    fi

    backup_file="$backup_dir/haproxy.cfg.$(date +%Y%m%d-%H%M%S)-$(date +%N).bak"

    if ! cp -a "$config" "$backup_file"; then
        log_error "Не удалось создать резервную копию."
        return 1
    fi

    log_info "Резервная копия: $backup_file"

    temp_file=$(mktemp /etc/haproxy/.haproxy.cfg.XXXXXX) || {
        log_error "Не удалось создать временный файл конфигурации HAProxy."
        return 1
    }

    if ! awk '
        /^# BEGIN VPS-INSTALLER SNI ROUTING$/ { skip=1; next }
        /^# END VPS-INSTALLER SNI ROUTING$/ { skip=0; next }
        !skip { print }
    ' "$config" > "$temp_file"; then
        rm -f "$temp_file"
        log_error "Не удалось подготовить копию исходной конфигурации."
        return 1
    fi

    if ! cat >> "$temp_file" <<HAPROXY

# BEGIN VPS-INSTALLER SNI ROUTING

frontend vps_installer_https
    bind *:${HAPROXY_PORT}
    mode tcp
    option tcplog

    tcp-request inspect-delay 5s
    tcp-request content reject if { req.ssl_hello_type 1 } !{ req.ssl_sni -i ${MAIN_DOMAIN} ${WEB_DOMAIN} }
    tcp-request content accept if { req.ssl_hello_type 1 }
    tcp-request content reject if WAIT_END

    use_backend be_main_nginx if { req.ssl_sni -i ${MAIN_DOMAIN} }
    use_backend be_web_mtproxyl if { req.ssl_sni -i ${WEB_DOMAIN} }

backend be_main_nginx
    mode tcp
    server main_nginx 127.0.0.1:8443

backend be_web_mtproxyl
    mode tcp
    server mtproxyl_nginx 127.0.0.1:${MTPROXYL_NGINX_PORT} send-proxy

# END VPS-INSTALLER SNI ROUTING
HAPROXY
    then
        rm -f "$temp_file"
        log_error "Не удалось записать SNI-блок во временную конфигурацию."
        return 1
    fi

    if ! chmod --reference="$config" "$temp_file"; then
        rm -f "$temp_file"
        log_error "Не удалось установить права временного конфига."
        return 1
    fi

    if ! chown --reference="$config" "$temp_file"; then
        rm -f "$temp_file"
        log_error "Не удалось установить владельца временного конфига."
        return 1
    fi

    echo
    echo "===== ПРОВЕРКА НОВОЙ КОНФИГУРАЦИИ ====="

    if ! haproxy -c -f "$temp_file"; then
        log_error "Новая конфигурация HAProxy не прошла проверку."
        rm -f "$temp_file"
        return 1
    fi

    if ! mv -f "$temp_file" "$config"; then
        rm -f "$temp_file"
        return 1
    fi

    if ! haproxy -c -f "$config"; then
        log_error "Проверка установленного конфига не пройдена."
        haproxy_restore_sni_backup "$config" "$backup_file" \
            "$was_active" "$was_enabled" "$HAPROXY_PORT" || true
        return 1
    fi

    if [[ "$was_active" == true ]]; then
        service_action="reload"
        echo
        echo "===== ПЕРЕЗАГРУЗКА HAPROXY ====="

        if ! systemctl reload haproxy; then
            log_error "Reload HAProxy завершился ошибкой."
            haproxy_restore_sni_backup "$config" "$backup_file" \
                "$was_active" "$was_enabled" "$HAPROXY_PORT" || true
            return 1
        fi
    else
        service_action="start"
        echo
        echo "===== ЗАПУСК HAPROXY ====="

        if ! systemctl start haproxy; then
            log_error "Не удалось запустить HAProxy."
            haproxy_restore_sni_backup "$config" "$backup_file" \
                "$was_active" "$was_enabled" "$HAPROXY_PORT" || true
            return 1
        fi
    fi

    if ! systemctl is-active --quiet haproxy ||
       ! ss -ltnH "( sport = :${HAPROXY_PORT} )" | grep -q .; then
        log_error "HAProxy не подтвердил активное состояние или listener ${HAPROXY_PORT}."

        haproxy_restore_sni_backup "$config" "$backup_file" \
            "$was_active" "$was_enabled" "$HAPROXY_PORT" || true
        return 1
    fi

    echo
    echo "===== ПРОВЕРКА МАРШРУТИЗАЦИИ ЧЕРЕЗ HAPROXY ====="

    main_http_code=$(curl --connect-timeout 3 --max-time 7 \
        -sS -o /dev/null -w '%{http_code}' \
        --resolve "${MAIN_DOMAIN}:${HAPROXY_PORT}:127.0.0.1" \
        "https://${MAIN_DOMAIN}:${HAPROXY_PORT}/health" || true)

    if [[ "$main_http_code" != "200" ]]; then
        log_error "Основной домен через HAProxy вернул HTTP ${main_http_code:-ошибка} вместо 200."
        echo "[INFO] Восстанавливаем прежнюю конфигурацию."

        haproxy_restore_sni_backup "$config" "$backup_file" \
            "$was_active" "$was_enabled" "$HAPROXY_PORT" || true
        return 1
    fi
    echo "[OK] Основной домен: HTTP 200"

    web_http_code=$(curl --connect-timeout 3 --max-time 7 \
        -sS -o /dev/null -w '%{http_code}' \
        --resolve "${WEB_DOMAIN}:${HAPROXY_PORT}:127.0.0.1" \
        "https://${WEB_DOMAIN}:${HAPROXY_PORT}/" || true)

    if [[ "$web_http_code" != "200" ]]; then
        log_error "WEB-домен через HAProxy вернул HTTP ${web_http_code:-ошибка} вместо 200."
        echo "[INFO] Восстанавливаем прежнюю конфигурацию."

        haproxy_restore_sni_backup "$config" "$backup_file" \
            "$was_active" "$was_enabled" "$HAPROXY_PORT" || true
        return 1
    fi
    echo "[OK] WEB-домен: HTTP 200"

    echo
    echo "===== ВКЛЮЧЕНИЕ АВТОЗАПУСКА HAPROXY ====="

    if ! systemctl enable haproxy; then
        log_error "Не удалось включить автозапуск HAProxy."
        echo "[INFO] Восстанавливаем прежнюю конфигурацию."

        haproxy_restore_sni_backup "$config" "$backup_file" \
            "$was_active" "$was_enabled" "$HAPROXY_PORT" || true
        return 1
    fi

    if ! systemctl is-enabled --quiet haproxy; then
        log_error "HAProxy не подтвердил состояние enabled."
        echo "[INFO] Восстанавливаем прежнюю конфигурацию."

        haproxy_restore_sni_backup "$config" "$backup_file" \
            "$was_active" "$was_enabled" "$HAPROXY_PORT" || true
        return 1
    fi

    log_info "SNI-маршрутизация применена; HAProxy успешно выполнил ${service_action}."
    echo "[OK] Основной домен -> системный Nginx"
    echo "[OK] WEB-домен -> MTProxyL Nginx с PROXY protocol"
    echo "[OK] Неизвестный SNI и подключения без ClientHello отклоняются"
    echo "[OK] HAProxy активен, порт ${HAPROXY_PORT} прослушивается"
    echo "[OK] Оба домена проверены через HAProxy: HTTP 200"
    echo "[OK] Автозапуск HAProxy включён"
}

haproxy_module() {
    while true; do
        echo
        echo "================================"
        echo "          HAPROXY"
        echo "================================"
        echo "1. Диагностика"
        echo "2. Установка HAProxy"
        echo "3. Настроить SNI-маршрутизацию"
        echo "0. Вернуться в главное меню"
        echo "================================"

        read_menu_choice "Выбери действие: "
        choice="$MENU_CHOICE"

        case "$choice" in
            1)
                haproxy_diagnostics
                pause_screen
                ;;
            2)
                if haproxy_install; then
                    :
                else
                    echo "[WARN] Установка HAProxy завершилась с ошибкой."
                fi
                pause_screen
                ;;
            3)
                if haproxy_configure_sni; then
                    :
                else
                    echo "[WARN] Настройка SNI-маршрутизации завершилась с ошибкой."
                fi
                pause_screen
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
