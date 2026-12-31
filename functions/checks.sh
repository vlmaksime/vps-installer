#!/bin/bash

# Проверка публичного DNS домена на соответствие IPv4 сервера.
check_public_dns_domain() {
    local domain="${1,,}"
    local server_ip
    local dns_ips
    local dns_output
    local resolved_ip
    local octet
    local -a octets=()

    echo
    echo "===== ПРОВЕРКА ПУБЛИЧНОГО DNS: $domain ====="

    if [[ -z "$domain" || ${#domain} -gt 253 ||
          ! "$domain" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$ ]]; then
        log_error "Некорректное доменное имя: $domain"
        return 1
    fi

    for cmd in curl getent awk sort; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            log_error "Для DNS-проверки не найдена команда: $cmd"
            return 1
        fi
    done

    server_ip=$(curl -4 -fsS --max-time 10 https://api.ipify.org) || {
        log_error "Не удалось определить внешний IPv4 сервера."
        return 1
    }

    if [[ ! "$server_ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
        log_error "Получен некорректный внешний IPv4: $server_ip"
        return 1
    fi

    IFS='.' read -r -a octets <<< "$server_ip"

    if [[ ${#octets[@]} -ne 4 ]]; then
        log_error "Некорректный внешний IPv4: $server_ip"
        return 1
    fi

    for octet in "${octets[@]}"; do
        if (( 10#$octet > 255 )); then
            log_error "Некорректный внешний IPv4: $server_ip"
            return 1
        fi
    done

    dns_output=$(getent ahostsv4 "$domain") || {
        log_error "Не удалось получить DNS-ответ для $domain."
        return 1
    }

    dns_ips=$(printf '%s\n' "$dns_output" | awk '{print $1}' | sort -u)

    if [[ -z "$dns_ips" ]]; then
        log_error "DNS A-запись домена $domain не найдена."
        return 1
    fi

    while IFS= read -r resolved_ip; do
        [[ -z "$resolved_ip" ]] && continue

        if [[ "$resolved_ip" != "$server_ip" ]]; then
            log_error "DNS $domain указывает на $resolved_ip, сервер имеет IP $server_ip."
            return 1
        fi
    done <<< "$dns_ips"

    echo "[OK] DNS домена $domain указывает на $server_ip."
    return 0
}


check_root() {
    if [[ "$EUID" -ne 0 ]]; then
        log_error "Запусти установщик от root."
        return 1
    fi
}

check_os() {
    if [[ ! -f /etc/os-release ]]; then
        log_error "Не удалось определить ОС."
        return 1
    fi

    source /etc/os-release

    if [[ "$ID" != "ubuntu" || "$VERSION_ID" != "24.04" ]]; then
        log_error "Поддерживается только Ubuntu 24.04 LTS."
        log_error "Обнаружена система: $PRETTY_NAME"
        return 1
    fi

    log_info "ОС проверена: $PRETTY_NAME"
}

check_system() {
    check_root || return 1
    check_os || return 1

    log_info "Базовая проверка системы пройдена."
}
