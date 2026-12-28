#!/usr/bin/env bash

certbot_diagnostics() {
    echo
    echo "===== ДИАГНОСТИКА CERTBOT ====="

    if dpkg-query -W -f='${Status}' certbot 2>/dev/null |
        grep -q "install ok installed"; then
        echo "[OK] APT-пакет Certbot установлен."
        certbot --version
    else
        echo "[INFO] APT-пакет Certbot не установлен."
    fi

    if command -v certbot >/dev/null 2>&1; then
        echo "[INFO] Исполняемый файл: $(command -v certbot)"
    else
        echo "[INFO] Команда certbot не найдена."
    fi

    if command -v snap >/dev/null 2>&1 &&
       snap list certbot >/dev/null 2>&1; then
        echo "[WARN] Обнаружена установка Certbot через Snap."
    else
        echo "[OK] Установка Certbot через Snap не обнаружена."
    fi

    if systemctl list-unit-files certbot.timer --no-legend 2>/dev/null |
        grep -q certbot.timer; then
        systemctl status certbot.timer --no-pager 2>/dev/null || true
    else
        echo "[INFO] Таймер автоматического обновления пока не обнаружен."
    fi

    echo
}


certbot_set_installed_flag() {
    local config="$CONFIG_FILE"

    if [[ ! -f "$config" ]]; then
        log_error "Файл настроек не найден: $config"
        return 1
    fi

    if ! grep -q '^INSTALL_CERTBOT=' "$config"; then
        log_error "В settings.conf отсутствует INSTALL_CERTBOT."
        return 1
    fi

    if grep -qx 'INSTALL_CERTBOT="true"' "$config"; then
        INSTALL_CERTBOT="true"
        log_info "INSTALL_CERTBOT уже установлен в true."
        return 0
    fi

    backup_file "$config" || return 1

    if ! sed -i 's/^INSTALL_CERTBOT=.*/INSTALL_CERTBOT="true"/' "$config"; then
        log_error "Не удалось обновить INSTALL_CERTBOT."
        return 1
    fi

    if ! grep -qx 'INSTALL_CERTBOT="true"' "$config"; then
        log_error "Не удалось подтвердить INSTALL_CERTBOT=true."
        return 1
    fi

    INSTALL_CERTBOT="true"
    log_info "INSTALL_CERTBOT установлен в true."
    return 0
}

certbot_install() {
    echo
    echo "===== УСТАНОВКА CERTBOT ====="

    if command -v snap >/dev/null 2>&1 &&
       snap list certbot >/dev/null 2>&1; then
        log_error "Обнаружен Certbot через Snap. Автоматическая установка APT отменена."
        return 1
    fi

    if command -v certbot >/dev/null 2>&1 &&
       ! dpkg-query -W -f='${Status}' certbot 2>/dev/null |
           grep -q "install ok installed"; then
        log_error "Команда certbot уже существует, но APT-пакет не установлен."
        echo "Необходимо выяснить происхождение существующего файла."
        return 1
    fi

    if dpkg-query -W -f='${Status}' certbot 2>/dev/null |
        grep -q "install ok installed"; then
        echo "[INFO] Certbot уже установлен."

        if ! certbot --version; then
            log_error "Не удалось получить версию установленного Certbot."
            return 1
        fi

        certbot_set_installed_flag || return 1
        return 0
    fi

    echo
    echo "План установки:"
    echo "  Источник: репозитории Ubuntu 24.04"
    echo "  Пакет: certbot"
    echo "  Плагины Nginx и Apache устанавливаться не будут."
    echo "  Конфигурация Nginx изменяться не будет."
    echo "  Выпуск сертификатов выполняться не будет."
    echo

    if ! apt-get -s install certbot; then
        log_error "Не удалось сформировать план установки Certbot."
        return 1
    fi

    echo
    if ! confirm_action "Продолжить установку Certbot?"; then
        echo "Установка отменена."
        return 2
    fi

    log_info "Начата установка Certbot."

    if ! apt-get install -y certbot; then
        log_error "Ошибка установки Certbot."
        return 1
    fi

    if ! command -v certbot >/dev/null 2>&1; then
        log_error "Команда certbot не найдена после установки."
        return 1
    fi

    if ! dpkg-query -W -f='${Status}' certbot 2>/dev/null |
        grep -q "install ok installed"; then
        log_error "Пакет Certbot не подтверждён через dpkg."
        return 1
    fi

    certbot --version || return 1

    certbot_set_installed_flag || return 1

    log_info "Установка Certbot успешно завершена."
    echo "[OK] Certbot установлен."
}

CERTBOT_WEBROOT="/var/www/mtproxyl-selfmask"

certbot_check_domain() {
    local domain="$1"
    local server_ip
    local resolved_ip
    local dns_output
    local label
    local octet
    local label_count=0
    local found=false
    local -a octets=()

    echo
    echo "===== ПРОВЕРКА ДОМЕНА: $domain ====="

    if [[ -z "$domain" || ${#domain} -gt 253 || "$domain" != *.* ]]; then
        log_error "Некорректное доменное имя: $domain"
        return 1
    fi

    # IP-адреса вместо доменных имён не принимаются.
    if [[ "$domain" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
        log_error "Вместо доменного имени указан IPv4-адрес."
        return 1
    fi

    # Проверка каждой DNS-метки.
    local remaining="$domain"
    while [[ "$remaining" == *.* ]]; do
        label="${remaining%%.*}"
        remaining="${remaining#*.}"

        if [[ -z "$label" || ${#label} -gt 63 ||
              ! "$label" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]]; then
            log_error "Некорректная DNS-метка в домене: $domain"
            return 1
        fi

        ((label_count += 1))
    done

    if [[ -z "$remaining" || ${#remaining} -gt 63 ||
          ! "$remaining" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]]; then
        log_error "Некорректная DNS-метка в домене: $domain"
        return 1
    fi

    ((label_count += 1))

    if (( label_count < 2 )); then
        log_error "Требуется полное доменное имя."
        return 1
    fi

    for cmd in certbot systemctl ss grep curl getent awk sort; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            log_error "Не найдена необходимая команда: $cmd"
            return 1
        fi
    done

    if [[ ! -d "$CERTBOT_WEBROOT" ]]; then
        log_error "ACME webroot не найден: $CERTBOT_WEBROOT"
        return 1
    fi

    if ! systemctl is-active --quiet mtproxyl-pq-nginx; then
        log_error "Nginx MTProxyL не работает."
        return 1
    fi

    if ! ss -lnt | grep -Eq '(^|[[:space:]])[^[:space:]]*:80[[:space:]]'; then
        log_error "Порт 80 не прослушивается."
        return 1
    fi

    server_ip=$(curl -4 -fsS --max-time 10 https://api.ipify.org) || {
        log_error "Не удалось определить внешний IPv4 сервера."
        return 1
    }

    if [[ ! "$server_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        log_error "Сервис определения IP вернул некорректный IPv4: $server_ip"
        return 1
    fi

    IFS='.' read -r -a octets <<< "$server_ip"

    if [[ ${#octets[@]} -ne 4 ]]; then
        log_error "Некорректный внешний IPv4: $server_ip"
        return 1
    fi

    for octet in "${octets[@]}"; do
        if [[ ! "$octet" =~ ^[0-9]{1,3}$ ]] || (( 10#$octet > 255 )); then
            log_error "Некорректный внешний IPv4: $server_ip"
            return 1
        fi
    done

    dns_output=$(getent ahostsv4 "$domain") || {
        log_error "Не удалось получить DNS-ответ для $domain."
        return 1
    }

    while read -r resolved_ip; do
        [[ -z "$resolved_ip" ]] && continue
        found=true

        if [[ "$resolved_ip" != "$server_ip" ]]; then
            log_error "DNS $domain указывает на $resolved_ip, а сервер имеет IP $server_ip."
            return 1
        fi
    done < <(printf '%s\n' "$dns_output" | awk '{print $1}' | sort -u)

    if [[ "$found" != true ]]; then
        log_error "DNS-запись домена $domain не найдена."
        return 1
    fi

    echo "[OK] DNS указывает на $server_ip."
    echo "[OK] ACME webroot существует."
    echo "[OK] Nginx MTProxyL работает."
    echo "[OK] Порт 80 прослушивается."

    return 0
}
certbot_validate_certificate() {
    local domain="$1"
    local cert_file="$2"
    local cert_key="$3"
    local min_validity="$4"
    local host_check
    local cert_public_key
    local private_public_key

    if [[ ! -s "$cert_file" ]]; then
        log_error "Файл сертификата отсутствует или пуст: $cert_file"
        return 1
    fi

    if [[ ! -s "$cert_key" ]]; then
        log_error "Файл закрытого ключа отсутствует или пуст: $cert_key"
        return 1
    fi

    if ! openssl x509 -in "$cert_file" -noout >/dev/null 2>&1; then
        log_error "Не удалось прочитать сертификат."
        return 1
    fi

    if ! openssl pkey -in "$cert_key" -noout >/dev/null 2>&1; then
        log_error "Не удалось прочитать закрытый ключ."
        return 1
    fi

    host_check=$(LC_ALL=C openssl x509 \
        -in "$cert_file" \
        -noout \
        -checkhost "$domain" 2>&1) || {
        log_error "Не удалось выполнить проверку домена сертификата."
        return 1
    }

    if [[ "$host_check" != "Hostname $domain does match certificate" ]]; then
        log_error "Сертификат не соответствует домену $domain."
        return 1
    fi

    if ! openssl x509 \
        -in "$cert_file" \
        -checkend "$min_validity" \
        -noout >/dev/null 2>&1; then
        log_error "Сертификат истёк или имеет недостаточный запас срока действия."
        return 1
    fi

    cert_public_key=$(openssl x509 \
        -in "$cert_file" \
        -pubkey \
        -noout) || {
        log_error "Не удалось извлечь открытый ключ сертификата."
        return 1
    }

    private_public_key=$(openssl pkey \
        -in "$cert_key" \
        -pubout) || {
        log_error "Не удалось извлечь открытый ключ из закрытого ключа."
        return 1
    }

    if [[ "$cert_public_key" != "$private_public_key" ]]; then
        log_error "Закрытый ключ не соответствует сертификату."
        return 1
    fi

    return 0
}


certbot_issue_certificate() {
    local domain="$1"
    local label="$2"
    local cert_file
    local cert_key

    echo
    echo "===== ВЫПУСК СЕРТИФИКАТА: $label ====="
    echo "Домен: $domain"

    certbot_check_domain "$domain" || return 1

    cert_file="/etc/letsencrypt/live/$domain/fullchain.pem"
    cert_key="/etc/letsencrypt/live/$domain/privkey.pem"

    if [[ -s "$cert_file" && -s "$cert_key" ]]; then
        if certbot_validate_certificate \
            "$domain" "$cert_file" "$cert_key" 2592000; then
            log_info "Действующий сертификат и закрытый ключ проверены. Повторный выпуск не требуется."
            openssl x509 -in "$cert_file" -noout -subject -enddate
            return 0
        fi

        log_warn "Существующий сертификат не прошёл полную проверку или истекает в ближайшие 30 дней."
    else
        log_warn "Существующий сертификат или закрытый ключ отсутствует."
    fi

    echo
    echo "Параметры выпуска:"
    echo "  Домен: $domain"
    echo "  Метод: HTTP-01 / webroot"
    echo "  Webroot: $CERTBOT_WEBROOT"
    echo "  Nginx: MTProxyL"
    echo "  Конфигурации Nginx изменяться не будут."
    echo

    if ! confirm_action "Выпустить сертификат для $domain?"; then
        echo "Операция отменена."
        return 2
    fi

    log_info "Запуск Certbot для домена $domain."

    if certbot certonly \
        --webroot \
        -w "$CERTBOT_WEBROOT" \
        -d "$domain" \
        --cert-name "$domain"; then
        :
    else
        log_error "Certbot завершился с ошибкой для $domain."
        return 1
    fi

    if ! certbot_validate_certificate \
        "$domain" "$cert_file" "$cert_key" 0; then
        log_error "Сертификат после выпуска не прошёл итоговую проверку."
        return 1
    fi

    log_info "Сертификат успешно выпущен и проверен: $domain"
    openssl x509 -in "$cert_file" -noout -subject -enddate

    return 0
}


certbot_install_deploy_hook() {
    local domain="${MAIN_DOMAIN:-}"
    local hook_dir="/etc/letsencrypt/renewal-hooks/deploy"
    local hook_file="$hook_dir/vps-installer-nginx.sh"
    local tmp_file

    echo
    echo "===== НАСТРОЙКА CERTBOT DEPLOY HOOK ====="

    if [[ -z "$domain" || ${#domain} -gt 253 ]] ||
       [[ ! "$domain" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$ ]]; then
        log_error "MAIN_DOMAIN имеет некорректное значение."
        return 1
    fi

    if ! install -d -o root -g root -m 0755 "$hook_dir"; then
        log_error "Не удалось создать каталог deploy hooks."
        return 1
    fi

    if [[ -L "$hook_file" ]]; then
        log_error "Файл hook является символической ссылкой. Перезапись запрещена."
        return 1
    fi

    if [[ -e "$hook_file" ]] &&
       ! grep -Fqx '# VPS_INSTALLER_CERTBOT_DEPLOY_HOOK=1' "$hook_file"; then
        log_error "Обнаружен сторонний файл $hook_file."
        log_error "Перезапись запрещена."
        return 1
    fi

    tmp_file=$(mktemp "$hook_dir/.vps-installer-nginx.XXXXXX") || {
        log_error "Не удалось создать временный файл hook."
        return 1
    }

    if ! cat > "$tmp_file" <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail

# VPS_INSTALLER_CERTBOT_DEPLOY_HOOK=1
# Перезагрузка системного Nginx после обновления основного сертификата.

EXPECTED_DOMAIN="$domain"
EXPECTED_LINEAGE="/etc/letsencrypt/live/$domain"

hook_log() {
    if command -v logger >/dev/null 2>&1; then
        logger -t vps-installer-certbot -- "\$1" || true
    fi
}

hook_fail() {
    hook_log "ERROR: \$1"
    exit 1
}

# Certbot вызывает deploy hooks для каждого обновлённого сертификата.
# WEB-сертификат и остальные lineage пропускаются.
[[ -n "\${RENEWED_LINEAGE:-}" ]] || exit 0
[[ "\$RENEWED_LINEAGE" == "\$EXPECTED_LINEAGE" ]] || exit 0

CERT_FILE="\$EXPECTED_LINEAGE/fullchain.pem"
KEY_FILE="\$EXPECTED_LINEAGE/privkey.pem"

[[ -s "\$CERT_FILE" ]] || hook_fail "Файл сертификата отсутствует."
[[ -s "\$KEY_FILE" ]] || hook_fail "Файл закрытого ключа отсутствует."

HOST_CHECK=\$(LC_ALL=C openssl x509 -in "\$CERT_FILE" -noout -checkhost "\$EXPECTED_DOMAIN" 2>&1) ||
    hook_fail "Не удалось проверить домен сертификата."

if [[ "\$HOST_CHECK" != "Hostname \$EXPECTED_DOMAIN does match certificate" ]]; then
    hook_fail "Сертификат не соответствует основному домену: \$HOST_CHECK"
fi

openssl x509 -in "\$CERT_FILE" -noout -checkend 0 ||
    hook_fail "Срок действия сертификата истёк."

CERT_PUBLIC_KEY=\$(openssl x509 -in "\$CERT_FILE" -pubkey -noout) ||
    hook_fail "Не удалось прочитать открытый ключ сертификата."

PRIVATE_PUBLIC_KEY=\$(openssl pkey -in "\$KEY_FILE" -pubout) ||
    hook_fail "Не удалось прочитать закрытый ключ."

[[ "\$CERT_PUBLIC_KEY" == "\$PRIVATE_PUBLIC_KEY" ]] ||
    hook_fail "Закрытый ключ не соответствует сертификату."

command -v nginx >/dev/null 2>&1 ||
    hook_fail "Команда nginx не найдена."

systemctl is-active --quiet nginx ||
    hook_fail "Системный nginx.service не активен."

nginx -t ||
    hook_fail "Проверка конфигурации Nginx завершилась ошибкой."

systemctl reload nginx ||
    hook_fail "Не удалось выполнить reload системного Nginx."

hook_log "Основной сертификат обновлён. Системный Nginx успешно перезагружен."
exit 0
EOF
    then
        rm -f "$tmp_file"
        log_error "Не удалось сформировать deploy hook."
        return 1
    fi

    if ! bash -n "$tmp_file"; then
        rm -f "$tmp_file"
        log_error "Синтаксическая ошибка в создаваемом deploy hook."
        return 1
    fi

    if [[ -f "$hook_file" ]] && cmp -s "$tmp_file" "$hook_file"; then
        rm -f "$tmp_file"

        if ! chown root:root "$hook_file" ||
           ! chmod 0700 "$hook_file"; then
            log_error "Не удалось проверить права существующего deploy hook."
            return 1
        fi

        log_info "Deploy hook уже актуален. Изменения не требуются."
        return 0
    fi

    if [[ -f "$hook_file" ]]; then
        backup_file "$hook_file" || {
            rm -f "$tmp_file"
            log_error "Не удалось сохранить резервную копию deploy hook."
            return 1
        }
    fi

    if ! chown root:root "$tmp_file" ||
       ! chmod 0700 "$tmp_file" ||
       ! mv -f "$tmp_file" "$hook_file"; then
        rm -f "$tmp_file"
        log_error "Не удалось установить deploy hook."
        return 1
    fi

    if [[ ! -f "$hook_file" ]] ||
       [[ "$(stat -c '%a:%U:%G' "$hook_file")" != "700:root:root" ]] ||
       ! bash -n "$hook_file"; then
        log_error "Итоговая проверка deploy hook не пройдена."
        return 1
    fi

    log_info "Deploy hook системного Nginx установлен."
    echo "[OK] Hook: $hook_file"
    echo "[OK] Домен: $domain"
    echo "[OK] Права: 700 root:root"
}

certbot_issue_main_certificate() {
    if [[ -z "${MAIN_DOMAIN:-}" ]]; then
        log_error "MAIN_DOMAIN не задан в settings.conf."
        return 1
    fi

    local issue_rc=0

    if certbot_issue_certificate "$MAIN_DOMAIN" "основного домена"; then
        :
    else
        issue_rc=$?
        return "$issue_rc"
    fi

    local cert_file="/etc/letsencrypt/live/$MAIN_DOMAIN/fullchain.pem"
    local cert_key="/etc/letsencrypt/live/$MAIN_DOMAIN/privkey.pem"

    if [[ ! -s "$cert_file" || ! -s "$cert_key" ]]; then
        log_error "Основной сертификат или закрытый ключ отсутствует. Deploy hook не установлен."
        return 1
    fi

    certbot_install_deploy_hook
}

certbot_issue_web_certificate() {
    if [[ -z "${WEB_DOMAIN:-}" ]]; then
        log_error "WEB_DOMAIN не задан в settings.conf."
        return 1
    fi

    certbot_issue_certificate "$WEB_DOMAIN" "WEB Proxy"
}

certbot_list_certificates() {
    echo
    echo "===== УСТАНОВЛЕННЫЕ СЕРТИФИКАТЫ ====="
    certbot certificates
}


certbot_test_renewal() {
    echo
    echo "===== ПРОВЕРКА АВТОМАТИЧЕСКОГО ПРОДЛЕНИЯ ====="

    if ! confirm_action "Запустить тестовое продление сертификатов (dry-run)?"; then
        echo "Операция отменена."
        return 2
    fi

    if certbot renew --dry-run; then
        return 0
    else
        local renewal_rc=$?
        return "$renewal_rc"
    fi
}

certbot_module() {
    local choice

    while true; do
        echo
        echo "================================"
        echo "             CERTBOT"
        echo "================================"
        echo "1. Диагностика"
        echo "2. Установка Certbot"
        echo "3. Выпустить сертификат основного домена"
        echo "4. Выпустить сертификат WEB-домена"
        echo "5. Список сертификатов"
        echo "6. Проверка автоматического продления"
        echo "0. Вернуться в главное меню"
        echo "================================"

        read_menu_choice "Выбери действие: "
        choice="$MENU_CHOICE"

        case "$choice" in
            1)
                certbot_diagnostics
                pause_screen
                ;;
            2)
                if certbot_install; then
                    pause_screen
                else
                    local operation_rc=$?
                    if [[ "$operation_rc" -eq 2 ]]; then
                        echo "Установка Certbot отменена пользователем."
                    else
                        log_error "Операция установки Certbot завершилась с ошибкой."
                    fi
                    pause_screen
                fi
                ;;
            3)
                if certbot_issue_main_certificate; then
                    pause_screen
                else
                    local operation_rc=$?
                    if [[ "$operation_rc" -eq 2 ]]; then
                        echo "Выпуск сертификата отменён пользователем."
                    else
                        log_error "Не удалось выпустить сертификат основного домена."
                    fi
                    pause_screen
                fi
                ;;
            4)
                if certbot_issue_web_certificate; then
                    pause_screen
                else
                    local operation_rc=$?
                    if [[ "$operation_rc" -eq 2 ]]; then
                        echo "Выпуск сертификата отменён пользователем."
                    else
                        log_error "Не удалось выпустить сертификат WEB-домена."
                    fi
                    pause_screen
                fi
                ;;
            5)
                certbot_list_certificates
                pause_screen
                ;;
            6)
                if certbot_test_renewal; then
                    pause_screen
                else
                    local operation_rc=$?
                    if [[ "$operation_rc" -eq 2 ]]; then
                        echo "Проверка продления отменена пользователем."
                    else
                        log_error "Проверка продления завершилась с ошибкой."
                    fi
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
