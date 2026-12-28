#!/bin/bash

set -Eeuo pipefail

PROJECT_DIR="/opt/vps-installer"

source "$PROJECT_DIR/functions/logging.sh"
source "$PROJECT_DIR/functions/common.sh"
source "$PROJECT_DIR/functions/checks.sh"
source "$PROJECT_DIR/functions/menu.sh"

trap 'log_error "Ошибка в строке $LINENO. Код: $?"' ERR

main() {
    log_info "Запуск VPS Installer"

    check_system
    load_config
    configure_domains

    log_info "Версия установщика: $PROJECT_VERSION"

    run_menu
}

main "$@"
