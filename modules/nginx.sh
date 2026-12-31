#!/usr/bin/env bash

nginx_diagnostics() {
    local port
    local nginx_installed=false

    echo
    echo "===== ДИАГНОСТИКА NGINX ====="

    # Проверка установленного пакета
    if dpkg-query -W -f='${Status}' nginx 2>/dev/null |
        grep -q "install ok installed"; then
        nginx_installed=true
        echo "[OK] Пакет nginx установлен"
        nginx -v 2>&1
    else
        echo "[INFO] Пакет nginx не установлен"
    fi

    # Проверка службы
    if systemctl list-unit-files nginx.service --no-legend 2>/dev/null |
        grep -q nginx.service; then
        echo
        echo "Состояние службы:"
        systemctl is-active nginx 2>/dev/null || true
        systemctl is-enabled nginx 2>/dev/null || true
    else
        echo "[INFO] Служба nginx не обнаружена"
    fi

    # Проверка конфигурации
    if [[ "$nginx_installed" == true ]]; then
        echo
        echo "Проверка конфигурации:"
        if nginx -t; then
            echo "[OK] Конфигурация Nginx корректна"
        else
            echo "[ERROR] Обнаружена ошибка конфигурации Nginx"
        fi
    fi

    # Проверка каталогов конфигурации
    echo
    echo "Существующие каталоги:"

    for path in \
        /etc/nginx \
        /etc/nginx/sites-enabled \
        /etc/nginx/conf.d \
        /var/www/html; do

        if [[ -e "$path" ]]; then
            echo "[FOUND] $path"
        else
            echo "[ABSENT] $path"
        fi
    done

    # Проверка сетевых портов
    echo
    echo "Проверка портов:"

    for port in 80 443 8443 15444 15080 8080; do
        echo
        echo "--- TCP порт $port ---"

        if ss -ltnp "sport = :$port" 2>/dev/null |
            grep -q LISTEN; then
            ss -ltnp "sport = :$port"
        else
            echo "[FREE] Порт не занят"
        fi
    done

    echo
    echo "===== ДИАГНОСТИКА ЗАВЕРШЕНА ====="
    echo "Никакие настройки и службы не изменялись."
}


# Резервное копирование файла или ссылки
nginx_backup() {
    local source="$1"
    local destination="$BACKUP_DIR/nginx-$(date +%Y%m%d-%H%M%S)"

    mkdir -p "$destination"
    cp -a --parents "$source" "$destination/"
    log_info "Резервная копия создана: $destination"
}

# Установка и базовая настройка системного Nginx
nginx_install() {
    echo
    echo "===== УСТАНОВКА СИСТЕМНОГО NGINX ====="

    if dpkg-query -W -f='${Status}' nginx 2>/dev/null |
        grep -q "install ok installed"; then
        echo "[INFO] Nginx уже установлен."
        echo "Повторная установка не требуется."
        echo "Используй диагностику для проверки конфигурации."
        return 0
    fi

    # Повторно проверяем критичные порты
    for port in 80 443 8443; do
        if ss -ltn "sport = :$port" 2>/dev/null |
            grep -q LISTEN; then
            echo "[ERROR] TCP порт $port уже занят:"
            ss -ltnp "sport = :$port"
            echo "Установка отменена."
            return 1
        fi
    done

    # Не устанавливаем поверх неизвестной конфигурации
    if [[ -e /etc/nginx ]]; then
        echo "[ERROR] Каталог /etc/nginx уже существует."
        echo "Сначала необходимо проверить его содержимое."
        return 1
    fi

    echo
    echo "План установки:"
    echo "  Пакет: nginx"
    echo "  Внутренний адрес: 127.0.0.1:8443"
    echo "  Публичные порты 80 и 443 не используются"
    echo

    if ! apt-get -s install nginx; then
        log_error "Не удалось сформировать план установки Nginx"
        return 1
    fi

    echo
    if ! confirm_action "Продолжить установку Nginx?"; then
        echo "Установка отменена."
        return 0
    fi

    log_info "Начата установка системного Nginx"

    if ! apt-get install -y nginx; then
        log_error "Ошибка установки Nginx"
        return 1
    fi

    # Останавливаем стандартный сайт до изменения конфигурации
    systemctl stop nginx 2>/dev/null || true
    systemctl disable nginx 2>/dev/null || true

    local default_site="/etc/nginx/sites-enabled/default"
    local custom_site="/etc/nginx/sites-available/vps-installer-panels"
    local enabled_site="/etc/nginx/sites-enabled/vps-installer-panels"

    # Сохраняем стандартную конфигурацию
    if [[ -e "$default_site" || -L "$default_site" ]]; then
        nginx_backup "$default_site"
        rm -f "$default_site"
    fi

    # Не перезаписываем неизвестный файл
    if [[ -e "$custom_site" || -L "$custom_site" ]]; then
        log_error "Файл $custom_site уже существует"
        echo "Автоматическая настройка остановлена."
        return 1
    fi

    if [[ -e "$enabled_site" || -L "$enabled_site" ]]; then
        log_error "Файл $enabled_site уже существует"
        return 1
    fi

    mkdir -p /var/www/panels

    cat > "$custom_site" <<'NGINX'
server {
    listen 127.0.0.1:8443 default_server;
    server_name _;

    root /var/www/panels;
    index index.html;

    location = /health {
        default_type text/plain;
        return 200 "nginx-ok\n";
    }

    location / {
        try_files $uri $uri/ =404;
    }
}
NGINX

    ln -s "$custom_site" "$enabled_site"

    cat > /var/www/panels/index.html <<'HTML'
<!DOCTYPE html>
<html lang="ru">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>VPS Installer</title>
</head>
<body>
    <h1>VPS Installer</h1>
    <p>Системный Nginx работает.</p>
</body>
</html>
HTML

    # Проверяем конфигурацию до запуска
    if ! nginx -t; then
        log_error "Проверка конфигурации Nginx не пройдена"
        systemctl stop nginx 2>/dev/null || true
        systemctl disable nginx 2>/dev/null || true
        return 1
    fi

    if ! systemctl enable --now nginx; then
        log_error "Не удалось запустить системный Nginx"
        systemctl stop nginx 2>/dev/null || true
        systemctl disable nginx 2>/dev/null || true
        return 1
    fi

    # Проверяем результат
    if ! systemctl is-active --quiet nginx; then
        log_error "Nginx не перешёл в состояние active"
        systemctl stop nginx 2>/dev/null || true
        systemctl disable nginx 2>/dev/null || true
        return 1
    fi

    if ! ss -ltn "sport = :8443" 2>/dev/null | grep -q LISTEN; then
        log_error "Nginx не слушает порт 8443"
        systemctl stop nginx 2>/dev/null || true
        systemctl disable nginx 2>/dev/null || true
        return 1
    fi

    for port in 80 443; do
        if ss -ltn "sport = :$port" 2>/dev/null | grep -q LISTEN; then
            log_error "Обнаружен неожиданный listener на порту $port"
            systemctl stop nginx 2>/dev/null || true
            systemctl disable nginx 2>/dev/null || true
            return 1
        fi
    done

    log_info "Системный Nginx успешно установлен и настроен"

    echo
    echo "[OK] Nginx установлен"
    echo "[OK] Служба активна"
    echo "[OK] Внутренний listener: 127.0.0.1:8443"
    echo "[OK] Порты 80 и 443 свободны"
    echo
    nginx -v 2>&1
}



# Обеспечение поддержки WebSocket в системном Nginx.
# Функция изменяет только nginx.conf и не выполняет reload.
nginx_ensure_websocket_map() {
    local config="/etc/nginx/nginx.conf"
    local temp_file
    local http_count

    if [[ ! -f "$config" ]]; then
        log_error "Не найден файл $config"
        return 1
    fi

    if grep -Fq 'map $http_upgrade $connection_upgrade {' "$config"; then
        if grep -Eq '^[[:space:]]*default[[:space:]]+upgrade;' "$config" &&
           grep -Eq "^[[:space:]]*''[[:space:]]+close;" "$config"; then
            log_info "WebSocket map уже настроен."
            return 0
        fi

        log_error "Обнаружен неполный или конфликтующий WebSocket map."
        return 1
    fi

    http_count=$(grep -Ec '^[[:space:]]*http[[:space:]]*\{' "$config" || true)

    if [[ "$http_count" != "1" ]]; then
        log_error "Не найден единственный блок http в nginx.conf."
        return 1
    fi

    temp_file=$(mktemp /etc/nginx/.nginx-websocket.XXXXXX) || return 1

    if ! awk '
        /^[[:space:]]*http[[:space:]]*\{/ && !inserted {
            print
            print ""
            print "    # VPS Installer: WebSocket support"
            print "    map $http_upgrade $connection_upgrade {"
            print "        default upgrade;"
            printf "        %c%c      close;\n", 39, 39
            print "    }"
            inserted=1
            next
        }
        { print }
        END {
            if (!inserted) exit 1
        }
    ' "$config" > "$temp_file"; then
        rm -f "$temp_file"
        log_error "Не удалось добавить WebSocket map."
        return 1
    fi

    chmod --reference="$config" "$temp_file" &&
    chown --reference="$config" "$temp_file" || {
        rm -f "$temp_file"
        return 1
    }

    if ! mv -f "$temp_file" "$config"; then
        rm -f "$temp_file"
        return 1
    fi

    log_info "WebSocket map добавлен в nginx.conf."
}


# Настройка HTTPS для основного домена
nginx_configure_https() {
    local site="/etc/nginx/sites-available/vps-installer-panels"
    local enabled_site="/etc/nginx/sites-enabled/vps-installer-panels"
    local cert_file
    local key_file
    local cert_pub
    local key_pub
    local backup_dir
    local backup_file
    local temp_file
    local managed_blocks=""
    local panel_id
    local panel_begin_count
    local panel_end_count

    check_public_dns_domain "$MAIN_DOMAIN" || return 1

    # Пути к сертификату и приватному ключу основного домена.
    cert_file="/etc/letsencrypt/live/${MAIN_DOMAIN}/fullchain.pem"
    key_file="/etc/letsencrypt/live/${MAIN_DOMAIN}/privkey.pem"

    if [[ ! -f "$site" ]]; then
        log_error "Конфигурация Nginx не найдена: $site"
        return 1
    fi

    if [[ ! -L "$enabled_site" ]] ||
       [[ "$(readlink -f "$enabled_site")" != "$site" ]]; then
        log_error "Символическая ссылка активного сайта Nginx некорректна."
        return 1
    fi

    if [[ ! -r "$cert_file" || ! -r "$key_file" ]]; then
        log_error "Сертификат или приватный ключ недоступен."
        return 1
    fi

    if ! openssl x509 -in "$cert_file" -noout -checkend 0 >/dev/null 2>&1; then
        log_error "Сертификат отсутствует, повреждён или истёк."
        return 1
    fi

    if ! openssl x509 -in "$cert_file" -noout         -checkhost "$MAIN_DOMAIN" >/dev/null 2>&1; then
        log_error "Сертификат не соответствует домену $MAIN_DOMAIN."
        return 1
    fi

    if ! cert_pub=$(openssl x509 -in "$cert_file" -pubkey -noout |
        openssl pkey -pubin -outform DER 2>/dev/null |
        sha256sum | awk '{print $1}'); then
        log_error "Не удалось получить публичный ключ сертификата."
        return 1
    fi

    if ! key_pub=$(openssl pkey -in "$key_file" -pubout -outform DER 2>/dev/null |
        sha256sum | awk '{print $1}'); then
        log_error "Не удалось прочитать приватный ключ."
        return 1
    fi

    if [[ -z "$cert_pub" || "$cert_pub" != "$key_pub" ]]; then
        log_error "Приватный ключ не соответствует сертификату."
        return 1
    fi

    for panel_id in MTPROXYL-PANEL WGDASHBOARD ADGUARD; do
        panel_begin_count=$(grep -Fc "# BEGIN VPS-INSTALLER ${panel_id}" "$site" || true)
        panel_end_count=$(grep -Fc "# END VPS-INSTALLER ${panel_id}" "$site" || true)

        if [[ "$panel_begin_count" != "$panel_end_count" ]] ||
           (( panel_begin_count > 1 )); then
            log_error "Обнаружены некорректные маркеры панели ${panel_id}."
            return 1
        fi
    done

    if ! managed_blocks=$(awk '
        /^    # BEGIN VPS-INSTALLER (MTPROXYL-PANEL|WGDASHBOARD|ADGUARD)$/ {
            if (copying) exit 2
            copying = 1
        }

        copying {
            print
        }

        copying && /^    # END VPS-INSTALLER (MTPROXYL-PANEL|WGDASHBOARD|ADGUARD)$/ {
            print ""
            copying = 0
        }

        END {
            if (copying) exit 3
        }
    ' "$site"); then
        log_error "Не удалось безопасно извлечь управляемые блоки панелей."
        return 1
    fi

    if [[ -n "$managed_blocks" ]]; then
        log_info "Существующие маршруты панелей будут сохранены."
    fi

    # Повторный запуск без изменений, если HTTPS уже настроен правильно.
    if grep -Fqx "    listen 127.0.0.1:8443 ssl default_server;" "$site" &&
       grep -Fqx "    server_name ${MAIN_DOMAIN};" "$site" &&
       grep -Fqx "    ssl_certificate ${cert_file};" "$site" &&
       grep -Fqx "    ssl_certificate_key ${key_file};" "$site"; then

        if nginx -t &&
           systemctl is-active --quiet nginx &&
           curl --connect-timeout 2 --max-time 5 -fsS \
               --resolve "${MAIN_DOMAIN}:8443:127.0.0.1" \
               "https://${MAIN_DOMAIN}:8443/health" >/dev/null 2>&1; then

            log_info "HTTPS уже настроен и работает. Изменения не требуются."
            echo "[OK] Сертификат и ключ проверены."
            echo "[OK] HTTPS отвечает."
            echo "[OK] Nginx не перезагружался."
            echo "[OK] Конфигурация не изменялась."
            return 0
        fi
    fi

    echo
    echo "Параметры HTTPS:"
    echo "  Домен: $MAIN_DOMAIN"
    echo "  Listener: 127.0.0.1:8443"
    echo "  Сертификат: $cert_file"
    echo "  Приватный ключ: $key_file"
    echo "  Публичные порты 80/443: не используются"
    echo

    if ! confirm_action "Настроить HTTPS для $MAIN_DOMAIN?"; then
        echo "Операция отменена."
        return 0
    fi

    backup_dir="$BACKUP_DIR/nginx-https-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$backup_dir"

    backup_file="$backup_dir/vps-installer-panels"
    cp -a "$site" "$backup_file" || return 1

    log_info "Резервная копия: $backup_file"

    temp_file=$(mktemp /etc/nginx/sites-available/.https.XXXXXX) || return 1

    cat > "$temp_file" <<NGINX
server {
    listen 127.0.0.1:8443 ssl default_server;
    server_name ${MAIN_DOMAIN};

    ssl_certificate ${cert_file};
    ssl_certificate_key ${key_file};
    ssl_protocols TLSv1.2 TLSv1.3;

    root /var/www/panels;
    index index.html;

    location = /health {
        default_type text/plain;
        return 200 "nginx-ok\n";
    }

    ${managed_blocks}

    location / {
        try_files \$uri \$uri/ =404;
    }
}
NGINX

    chmod --reference="$site" "$temp_file" || {
        rm -f "$temp_file"
        return 1
    }

    chown --reference="$site" "$temp_file" || {
        rm -f "$temp_file"
        return 1
    }

    if ! mv -f "$temp_file" "$site"; then
        rm -f "$temp_file"
        return 1
    fi

    if ! nginx -t; then
        log_error "Новая конфигурация некорректна. Восстанавливаем backup."
        cp -a "$backup_file" "$site"
        nginx -t
        return 1
    fi

    if ! systemctl reload nginx; then
        log_error "Не удалось перезагрузить Nginx. Восстанавливаем backup."
        cp -a "$backup_file" "$site"
        nginx -t && systemctl reload nginx
        return 1
    fi

    local https_ready=false

    # Reload выполняется асинхронно: ждём запуска новых HTTPS workers.
    for attempt in {1..10}; do
        if curl --connect-timeout 2 --max-time 3 -fsS \
            --resolve "${MAIN_DOMAIN}:8443:127.0.0.1" \
            "https://${MAIN_DOMAIN}:8443/health" \
            >/dev/null 2>&1; then
            https_ready=true
            break
        fi

        sleep 1
    done

    if [[ "$https_ready" != true ]]; then
        log_error "HTTPS не стал доступен за 10 секунд. Восстанавливаем backup."
        cp -a "$backup_file" "$site"

        if nginx -t; then
            systemctl reload nginx
        fi

        return 1
    fi

    log_info "HTTPS успешно настроен для $MAIN_DOMAIN"

    echo
    echo "[OK] Сертификат проверен"
    echo "[OK] Приватный ключ соответствует сертификату"
    echo "[OK] Конфигурация Nginx корректна"
    echo "[OK] HTTPS отвечает на 127.0.0.1:8443"
    echo "[OK] Публичные порты не затронуты"
}


# Универсальная публикация панелей через системный Nginx.
# Поддерживаются MTPROXYL-PANEL и WGDASHBOARD.

nginx_publish_panel() {
    local panel_id="${1:-}"
    local port="${2:-}"

    local path
    local service
    local begin_marker
    local end_marker
    local route_type="websocket"
    local local_url
    local site="/etc/nginx/sites-available/vps-installer-panels"
    local enabled_site="/etc/nginx/sites-enabled/vps-installer-panels"
    local nginx_conf="/etc/nginx/nginx.conf"
    local backup_root="${BACKUP_DIR:-/opt/vps-installer/backups}"
    local backup_dir
    local backup_site
    local backup_nginx
    local block_file
    local temp_file
    local begin_count
    local end_count
    local location_count
    local http_code=""
    local redirect_url=""
    local attempt
    local route_tmp=""
    local route_valid=1
    local -a curl_redirect_args=()

    case "$panel_id" in
        MTPROXYL-PANEL)
            path="/telemt-panel"
            service="mtproxyl-panel"
            begin_marker="# BEGIN VPS-INSTALLER MTPROXYL-PANEL"
            end_marker="# END VPS-INSTALLER MTPROXYL-PANEL"
            ;;
        WGDASHBOARD)
            path="/awg-panel"
            service="wg-dashboard"
            begin_marker="# BEGIN VPS-INSTALLER WGDASHBOARD"
            end_marker="# END VPS-INSTALLER WGDASHBOARD"
            ;;
        ADGUARD)
            path="/adguard"
            service="AdGuardHome"
            begin_marker="# BEGIN VPS-INSTALLER ADGUARD"
            end_marker="# END VPS-INSTALLER ADGUARD"
            route_type="adguard"
            ;;
        *)
            log_error "Неизвестный идентификатор панели: ${panel_id:-не указан}"
            return 1
            ;;
    esac

    echo
    echo "===== ПУБЛИКАЦИЯ ${panel_id} ЧЕРЕЗ NGINX ====="

    if [[ ! "$port" =~ ^[0-9]+$ ]] ||
       (( port < 1 || port > 65535 )); then
        log_error "Некорректный порт панели."
        return 1
    fi

    if [[ -z "${MAIN_DOMAIN:-}" ]]; then
        log_error "MAIN_DOMAIN не задан."
        return 1
    fi

    if [[ ! -f "$site" || ! -f "$nginx_conf" ]] ||
       [[ ! -L "$enabled_site" ]] ||
       [[ "$(readlink -f "$enabled_site")" != "$(readlink -f "$site")" ]]; then
        log_error "Не найдена ожидаемая конфигурация системного Nginx."
        return 1
    fi

    if ! systemctl is-active --quiet nginx ||
       ! systemctl is-active --quiet haproxy; then
        log_error "Nginx или HAProxy не запущен."
        return 1
    fi

    if ! systemctl is-active --quiet "$service" ||
       ! systemctl is-enabled --quiet "$service"; then
        log_error "Служба ${service} не запущена или не включён автозапуск."
        return 1
    fi

    if ! ss -lntH 2>/dev/null |
        awk -v target="127.0.0.1:${port}" '$4 == target { found=1 } END { exit !found }'; then
        log_error "Панель не слушает точно 127.0.0.1:${port}."
        return 1
    fi

    if [[ "$route_type" == "adguard" ]]; then
        local_url="http://127.0.0.1:${port}/"
        curl_redirect_args=(-L)
    else
        local_url="http://127.0.0.1:${port}${path}/"
    fi

    http_code=$(curl "${curl_redirect_args[@]}" -sS -o /dev/null -w '%{http_code}' \
        --connect-timeout 3 --max-time 10 "$local_url" 2>/dev/null) || {
        log_error "Локальная панель не отвечает."
        return 1
    }

    if [[ "$http_code" != "200" ]]; then
        log_error "Локальная панель вернула HTTP ${http_code}."
        return 1
    fi

    echo "[OK] Локальная панель отвечает HTTP 200."

    begin_count=$(grep -Fc "$begin_marker" "$site" || true)
    end_count=$(grep -Fc "$end_marker" "$site" || true)

    if [[ "$begin_count" != "$end_count" ]] ||
       (( begin_count > 1 )); then
        log_error "Некорректные или повторяющиеся маркеры ${panel_id}."
        return 1
    fi

    if (( begin_count == 0 )); then
        location_count=$(grep -Ec '^    location / \{$' "$site" || true)

        if [[ "$location_count" != "1" ]]; then
            log_error "Не найден единственный location /."
            return 1
        fi
    fi

    # Повторный вызов для уже опубликованного маршрута:
    # проверяем конфигурацию и HTTPS без изменения файлов и reload.
    if (( begin_count == 1 )); then
        route_tmp=$(mktemp) || {
            log_error "Не удалось создать временный файл проверки маршрута."
            return 1
        }

        if ! awk -v begin="    ${begin_marker}" -v end="    ${end_marker}" '
            $0 == begin { inside=1; starts++ }
            inside { print }
            $0 == end { inside=0; ends++ }
            END { if (starts != 1 || ends != 1 || inside) exit 1 }
        ' "$site" > "$route_tmp"; then
            route_valid=0
        fi

        if [[ "$route_type" == "adguard" ]]; then
            for required in \
                "    location = ${path} {" \
                "    location ^~ ${path}/ {" \
                "        proxy_pass http://127.0.0.1:${port}/;" \
                "        proxy_redirect / https://$host${path}/;" \
                "        proxy_cookie_path / ${path}/;"
            do
                if ! grep -Fqx "$required" "$route_tmp"; then
                    route_valid=0
                fi
            done
        else
            for required in \
                "    location = ${path} {" \
                "    location ^~ ${path}/ {" \
                "        proxy_pass http://127.0.0.1:${port};" \
                '        proxy_set_header Upgrade $http_upgrade;' \
                '        proxy_set_header Connection $connection_upgrade;'
            do
                if ! grep -Fqx "$required" "$route_tmp"; then
                    route_valid=0
                fi
            done
        fi

        rm -f "$route_tmp"
        route_tmp=""

        if (( route_valid == 1 )); then
            echo "[OK] Существующий маршрут ${path} корректен."

            if ! nginx -t; then
                log_error "Существующая конфигурация Nginx не прошла nginx -t."
                return 1
            fi

            redirect_url=$(curl -k -sS -o /dev/null -w '%{redirect_url}' \
                --connect-timeout 3 --max-time 10 \
                --resolve "${MAIN_DOMAIN}:443:127.0.0.1" \
                "https://${MAIN_DOMAIN}${path}" 2>/dev/null) || true

            if [[ "$redirect_url" != "https://${MAIN_DOMAIN}${path}/" ]]; then
                log_error "Проверка HTTPS-редиректа не пройдена: ${redirect_url:-нет ответа}"
                return 1
            fi

            http_code=$(curl "${curl_redirect_args[@]}" -k -sS -o /dev/null -w '%{http_code}' \
                --connect-timeout 3 --max-time 10 \
                --resolve "${MAIN_DOMAIN}:443:127.0.0.1" \
                "https://${MAIN_DOMAIN}${path}/" 2>/dev/null) || true

            if [[ "$http_code" != "200" ]]; then
                log_error "Публичная проверка панели не пройдена: HTTP ${http_code:-нет ответа}."
                return 1
            fi

            log_info "Маршрут ${path}/ уже опубликован и проверен; Nginx не перезагружался."
            echo "[OK] Локальная панель: HTTP 200"
            echo "[OK] Публичная панель: HTTP 200"
            echo "[OK] HTTPS-редирект проверен"
            echo "[OK] Конфигурация Nginx не изменялась"
            echo "Адрес: https://${MAIN_DOMAIN}${path}/"
            return 0
        fi

        log_warn "Существующий маршрут ${path} отличается от ожидаемого. Будет выполнено безопасное обновление."
    fi

    backup_dir="${backup_root}/nginx-panel-${panel_id}-$(date +%Y%m%d-%H%M%S)"
    backup_site="${backup_dir}/vps-installer-panels"
    backup_nginx="${backup_dir}/nginx.conf"

    if ! mkdir -p "$backup_dir"; then
        log_error "Не удалось создать каталог резервных копий."
        return 1
    fi

    if ! cp -a "$site" "$backup_site" ||
       ! cp -a "$nginx_conf" "$backup_nginx"; then
        log_error "Не удалось создать резервные копии."
        return 1
    fi

    log_info "Резервные копии: ${backup_dir}"

    nginx_panel_rollback() {
        local failed=0

        log_warn "Выполняется откат конфигурации Nginx."

        cp -a "$backup_site" "$site" || failed=1
        cp -a "$backup_nginx" "$nginx_conf" || failed=1

        if (( failed == 0 )); then
            if nginx -t && systemctl reload nginx; then
                log_info "Исходная конфигурация восстановлена."
            else
                log_error "Не удалось проверить или применить восстановленную конфигурацию."
                failed=1
            fi
        else
            log_error "Не удалось восстановить резервные копии."
        fi

        rm -f "${temp_file:-}" "${block_file:-}"
        return "$failed"
    }

    if [[ "$route_type" != "adguard" ]]; then
        if ! nginx_ensure_websocket_map; then
            log_error "Не удалось подготовить WebSocket map."
            nginx_panel_rollback || true
            return 1
        fi
    fi

    block_file=$(mktemp) || {
        nginx_panel_rollback || true
        return 1
    }

    if [[ "$route_type" == "adguard" ]]; then
        if ! cat > "$block_file" <<'NGINX_ADGUARD_BLOCK'
    # BEGIN VPS-INSTALLER ADGUARD
    location = /adguard {
        return 301 https://$host/adguard/;
    }

    location ^~ /adguard/ {
        proxy_pass http://127.0.0.1:__PANEL_PORT__/;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-Host $host;
        proxy_set_header X-Forwarded-Port 443;
        proxy_redirect / https://$host/adguard/;
        proxy_cookie_path / /adguard/;
    }
    # END VPS-INSTALLER ADGUARD
NGINX_ADGUARD_BLOCK
        then
            log_error "Не удалось записать временный блок AdGuard."
            nginx_panel_rollback || true
            return 1
        fi

        if ! sed -i "s|__PANEL_PORT__|${port}|g" "$block_file"; then
            log_error "Не удалось сформировать блок AdGuard."
            nginx_panel_rollback || true
            return 1
        fi
    else
        if ! cat > "$block_file" <<'NGINX_BLOCK'
    # BEGIN VPS-INSTALLER PANEL
    location = __PANEL_PATH__ {
        return 301 https://$host__PANEL_PATH__/;
    }

    location ^~ __PANEL_PATH__/ {
        proxy_pass http://127.0.0.1:__PANEL_PORT__;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-Host $host;
        proxy_set_header X-Forwarded-Port 443;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
    }
    # END VPS-INSTALLER PANEL
NGINX_BLOCK
        then
            log_error "Не удалось записать временный блок Nginx."
            nginx_panel_rollback || true
            return 1
        fi

        if ! sed -i \
            -e "s|__PANEL_PATH__|${path}|g" \
            -e "s|__PANEL_PORT__|${port}|g" \
            -e "s|# BEGIN VPS-INSTALLER PANEL|${begin_marker}|g" \
            -e "s|# END VPS-INSTALLER PANEL|${end_marker}|g" \
            "$block_file"; then
            log_error "Не удалось сформировать блок Nginx."
            nginx_panel_rollback || true
            return 1
        fi
    fi

    temp_file="${site}.tmp.$$"

    if ! awk \
        -v begin="    ${begin_marker}" \
        -v end="    ${end_marker}" \
        -v block_file="$block_file" '
        BEGIN {
            while ((getline line < block_file) > 0) {
                block[++n] = line
            }
            close(block_file)
        }

        $0 == begin {
            if (replacing) exit 2
            for (i = 1; i <= n; i++) print block[i]
            replacing = 1
            replaced = 1
            next
        }

        replacing && $0 == end {
            replacing = 0
            next
        }

        replacing {
            next
        }

        !replaced && !inserted && $0 == "    location / {" {
            for (i = 1; i <= n; i++) print block[i]
            print ""
            inserted = 1
        }

        {
            print
        }

        END {
            if (replacing) exit 3
            if (!replaced && !inserted) exit 4
        }
    ' "$site" > "$temp_file"; then
        log_error "Не удалось безопасно обновить маршрут панели."
        nginx_panel_rollback || true
        return 1
    fi

    if ! chmod --reference="$site" "$temp_file" ||
       ! chown --reference="$site" "$temp_file" ||
       ! mv -f "$temp_file" "$site"; then
        log_error "Не удалось атомарно установить конфигурацию сайта."
        nginx_panel_rollback || true
        return 1
    fi

    if ! nginx -t; then
        log_error "Новая конфигурация не прошла nginx -t."
        nginx_panel_rollback || true
        return 1
    fi

    if ! systemctl reload nginx; then
        log_error "Не удалось перезагрузить Nginx."
        nginx_panel_rollback || true
        return 1
    fi

    redirect_url=""
    for attempt in {1..10}; do
        redirect_url=$(curl -k -sS -o /dev/null -w '%{redirect_url}' \
            --connect-timeout 3 --max-time 10 \
            --resolve "${MAIN_DOMAIN}:443:127.0.0.1" \
            "https://${MAIN_DOMAIN}${path}" 2>/dev/null) || true

        if [[ "$redirect_url" == "https://${MAIN_DOMAIN}${path}/" ]]; then
            break
        fi

        if (( attempt < 10 )); then
            sleep 1
        fi
    done

    if [[ "$redirect_url" != "https://${MAIN_DOMAIN}${path}/" ]]; then
        log_error "Проверка HTTPS-редиректа не пройдена после 10 попыток: ${redirect_url:-нет ответа}"
        nginx_panel_rollback || true
        return 1
    fi

    for attempt in $(seq 1 10); do
        http_code=$(curl "${curl_redirect_args[@]}" -k -sS -o /dev/null -w '%{http_code}' \
            --connect-timeout 3 --max-time 5 \
            --resolve "${MAIN_DOMAIN}:443:127.0.0.1" \
            "https://${MAIN_DOMAIN}${path}/" 2>/dev/null) || true

        [[ "$http_code" == "200" ]] && break
        sleep 1
    done

    if [[ "$http_code" != "200" ]]; then
        log_error "Публичная проверка панели не пройдена: HTTP ${http_code:-нет ответа}."
        nginx_panel_rollback || true
        return 1
    fi

    rm -f "$block_file"

    log_info "Маршрут ${path}/ успешно опубликован."
    echo "[OK] Локальная панель: HTTP 200"
    echo "[OK] Публичная панель: HTTP 200"
    echo "[OK] HTTPS-редирект проверен"
    echo "[OK] Панель доступна через localhost backend"
    echo "[OK] Публичный порт панели не используется"
    echo "Адрес: https://${MAIN_DOMAIN}${path}/"

    return 0
}



# Совместимость со старым пунктом меню.
nginx_publish_mtproxyl_panel() {
    nginx_publish_panel "MTPROXYL-PANEL" "${TELEMT_PANEL_PORT:-8080}"
}


nginx_module() {
    while true; do
        echo
        echo "================================"
        echo "          NGINX"
        echo "================================"
        echo "1. Диагностика Nginx и портов"
        echo "2. Установить системный Nginx"
        echo "3. Настроить HTTPS основного домена"
        echo "0. Вернуться в главное меню"
        echo "================================"

        read_menu_choice "Выбери действие: "
        choice="$MENU_CHOICE"

        case "$choice" in
            1)
                nginx_diagnostics
                pause_screen
                ;;
            2)
                nginx_install
                pause_screen
                ;;
            3)
                if nginx_configure_https; then
                    pause_screen
                else
                    log_error "Настройка HTTPS завершилась с ошибкой."
                    pause_screen
                fi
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
