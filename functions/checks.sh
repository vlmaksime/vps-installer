#!/bin/bash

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
