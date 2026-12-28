#!/usr/bin/env bash

run_menu() {
    source "$PROJECT_DIR/modules/system.sh"

    while true; do
        echo
        echo "================================"
        echo "       VPS INSTALLER"
        echo "================================"
        echo "1. Комплексная установка"
        echo "2. Подготовка системы"
        echo "3. Nginx"
        echo "4. HAProxy"
        echo "5. Certbot"
        echo "6. MTProxyL + Telemt Panel"
        echo "7. AmneziaWG"
        echo "8. WGDashboard"
        echo "9. AdGuard Home"
        echo "10. Изменить основной домен"
        echo "0. Выход"
        echo "================================"

        read_menu_choice "Выбери действие: "
        choice="$MENU_CHOICE"

        case "$choice" in
            1)
                source "$PROJECT_DIR/modules/install_all.sh"
                install_all
                ;;
            2)
                system_module
                ;;
            3)
                source "$PROJECT_DIR/modules/nginx.sh"
                nginx_module
                ;;
            4)
                source "$PROJECT_DIR/modules/haproxy.sh"
                haproxy_module
                ;;
            5)
                source "$PROJECT_DIR/modules/certbot.sh"
                certbot_module
                ;;
            6)
                source "$PROJECT_DIR/modules/mtproxyl.sh"
                mtproxyl_module
                ;;
            7)
                source "$PROJECT_DIR/modules/awg.sh"
                awg_module
                ;;
            8)
                source "$PROJECT_DIR/modules/wgdashboard.sh"
                wgdashboard_module
                ;;
            9)
                source "$PROJECT_DIR/modules/adguard.sh"
                adguard_module
                ;;
            10)
                change_domain
                pause_screen
                ;;
            0)
                echo "Выход."
                return 0
                ;;
            *)
                echo "Неверный пункт меню."
                ;;
        esac
    done
}
