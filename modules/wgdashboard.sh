#!/usr/bin/env bash

WG_DASHBOARD_DIR="/opt/WGDashboard"
WG_DASHBOARD_SCRIPT="/opt/WGDashboard/src/wgd.sh"
WG_DASHBOARD_VERSION="v4.3.5"
WG_DASHBOARD_PORT="${WGDASHBOARD_PORT:-10086}"
WG_DASHBOARD_CONFIG="/etc/amnezia/amneziawg"

# Проверка наличия установленного AWG.
wgdashboard_check_awg() {
    if ! command -v awg >/dev/null 2>&1; then
        log_error "Команда awg не найдена."
        return 1
    fi

    if [[ ! -f "$WG_DASHBOARD_CONFIG/awg0.conf" ]]; then
        log_error "Не найдена конфигурация AWG: $WG_DASHBOARD_CONFIG/awg0.conf"
        return 1
    fi

    if ! systemctl is-active --quiet awg-quick@awg0.service; then
        log_error "Служба awg-quick@awg0.service не активна."
        return 1
    fi

    log_info "Установка AWG обнаружена."
}

# Проверка свободного порта панели.
wgdashboard_check_port() {
    local port="$WG_DASHBOARD_PORT"

    if ! [[ "$port" =~ ^[0-9]+$ ]] ||
       (( port < 1 || port > 65535 )); then
        log_error "Некорректный порт WGDashboard: $port"
        return 1
    fi

    if ss -lntH "sport = :$port" 2>/dev/null | grep -q .; then
        log_error "Порт $port уже занят."
        return 1
    fi
}

# Проверка полноценного виртуального окружения с pip.
wgdashboard_venv_works() {
    local test_dir
    local result=0

    test_dir="$(mktemp -d /tmp/wgd-venv-check.XXXXXX)" || return 1

    if ! python3 -m venv "$test_dir/venv" >/dev/null 2>&1; then
        result=1
    elif ! "$test_dir/venv/bin/python" -m pip --version >/dev/null 2>&1; then
        result=1
    fi

    rm -rf "$test_dir"
    return "$result"
}

# Установка минимальных системных зависимостей.
wgdashboard_install_base_dependencies() {
    local -a packages=()

    command -v curl >/dev/null 2>&1 || packages+=(curl)
    command -v git >/dev/null 2>&1 || packages+=(git)

    dpkg-query -W -f='${db:Status-Status}' ca-certificates 2>/dev/null |
        grep -q '^installed$' || packages+=(ca-certificates)

    # Проверяем реальное создание venv, а не только наличие команды.
    if ! wgdashboard_venv_works; then
        packages+=(python3-venv)
    fi

    # Официальный установщик WGDashboard проверяет системный pip.
    if ! python3 -m pip --version >/dev/null 2>&1; then
        packages+=(python3-pip)
    fi

    if ((${#packages[@]})); then
        log_info "Установка необходимых системных пакетов: ${packages[*]}"

        apt-get update || {
            log_error "Не удалось обновить список пакетов."
            return 1
        }

        apt-get install -y "${packages[@]}" || {
            log_error "Не удалось установить системные зависимости."
            return 1
        }
    fi

    for package in curl git; do
        if ! command -v "$package" >/dev/null 2>&1; then
            log_error "После установки отсутствует команда $package."
            return 1
        fi
    done

    if ! python3 -m pip --version >/dev/null 2>&1; then
        log_error "Системный pip по-прежнему недоступен."
        return 1
    fi

    if ! wgdashboard_venv_works; then
        log_error "Не удалось создать виртуальное окружение Python с pip."
        return 1
    fi

    log_info "Python venv и pip успешно проверены."
}

# Node.js 22 через официальный репозиторий NodeSource.
wgdashboard_install_nodejs() {
    local major=""
    local minor=""
    local setup_file=""

    if command -v node >/dev/null 2>&1 &&
       command -v npm >/dev/null 2>&1; then
        major="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || true)"
        minor="$(node -p 'process.versions.node.split(".")[1]' 2>/dev/null || true)"

        if [[ "$major" == "22" ]] &&
           [[ "$minor" =~ ^[0-9]+$ ]] &&
           (( minor >= 12 )); then
            log_info "Подходящий Node.js уже установлен: $(node --version)"
            return 0
        fi
    fi

    if ! command -v curl >/dev/null 2>&1; then
        log_error "Для загрузки установщика NodeSource необходим curl."
        return 1
    fi

    log_info "Подготовка Node.js 22 через NodeSource."

    setup_file="$(mktemp /tmp/vps-installer-nodesource.XXXXXX)" || {
        log_error "Не удалось создать временный файл NodeSource."
        return 1
    }

    if ! curl -fL --retry 3 \
        --connect-timeout 10 --max-time 120 \
        https://deb.nodesource.com/setup_22.x \
        -o "$setup_file"; then
        rm -f -- "$setup_file"
        log_error "Не удалось загрузить установщик NodeSource."
        return 1
    fi

    if [[ ! -s "$setup_file" ]]; then
        rm -f -- "$setup_file"
        log_error "Загруженный установщик NodeSource пуст."
        return 1
    fi

    if ! bash "$setup_file"; then
        rm -f -- "$setup_file"
        log_error "Не удалось подключить репозиторий NodeSource."
        return 1
    fi

    if ! rm -f -- "$setup_file"; then
        log_error "Не удалось удалить временный установщик NodeSource."
        return 1
    fi

    apt-get install -y nodejs || {
        log_error "Не удалось установить Node.js."
        return 1
    }

    if ! command -v node >/dev/null 2>&1 ||
       ! command -v npm >/dev/null 2>&1; then
        log_error "Node.js или npm не установлены."
        return 1
    fi

    major="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || true)"
    minor="$(node -p 'process.versions.node.split(".")[1]' 2>/dev/null || true)"

    if [[ "$major" != "22" ]] ||
       [[ ! "$minor" =~ ^[0-9]+$ ]] ||
       (( minor < 12 )); then
        log_error "Требуется Node.js 22.12 или новее в ветке 22.x. Установлено: $(node --version)"
        return 1
    fi

    log_info "Node.js установлен: $(node --version)"
    log_info "npm установлен: $(npm --version)"
}
# Клонирование закреплённого релиза.
wgdashboard_clone() {
    if [[ -e "$WG_DASHBOARD_DIR" ]]; then
        log_error "Каталог $WG_DASHBOARD_DIR уже существует."
        log_error "Автоматическая перезапись или обновление запрещены."
        return 1
    fi

    git clone --depth 1 --branch "$WG_DASHBOARD_VERSION" \
        https://github.com/WGDashboard/WGDashboard.git \
        "$WG_DASHBOARD_DIR" || {
        log_error "Не удалось клонировать WGDashboard."
        return 1
    }

    if [[ ! -f "$WG_DASHBOARD_SCRIPT" ]]; then
        log_error "Не найден штатный установщик: $WG_DASHBOARD_SCRIPT"
        return 1
    fi

    chmod +x "$WG_DASHBOARD_SCRIPT" || {
        log_error "Не удалось установить право запуска wgd.sh."
        return 1
    }
}

# Удаление из штатного установщика команды изменения прав WireGuard.
# Каталог /etc/amnezia/amneziawg не затрагивается.
wgdashboard_protect_wireguard_permissions() {
    local script="$WG_DASHBOARD_SCRIPT"

    backup_file "$script" || return 1

    python3 - "$script" <<'PY'
import pathlib
import re
import sys

path = pathlib.Path(sys.argv[1])
content = path.read_text()

pattern = re.compile(
    r'(?m)^[ \t]*sudo[ \t]+chmod[ \t]+-R[ \t]+755[ \t]+/etc/wireguard/?[ \t]*$'
)

matches = list(pattern.finditer(content))

if len(matches) != 1:
    print(
        f"[ERROR] Ожидалась ровно одна команда chmod для /etc/wireguard, "
        f"найдено: {len(matches)}."
    )
    sys.exit(1)

content = pattern.sub(
    '# VPS Installer: изменение прав /etc/wireguard отключено.',
    content,
    count=1
)

path.write_text(content)
print("[OK] Изменение прав /etc/wireguard отключено в штатном установщике.")
PY
}

# Запуск официальной установки.
wgdashboard_run_installer() {
    cd "$WG_DASHBOARD_DIR/src" || {
        log_error "Не удалось перейти в каталог WGDashboard/src."
        return 1
    }

    log_info "Запуск штатной установки WGDashboard $WG_DASHBOARD_VERSION."
    log_warn "Установщик может устанавливать Python-зависимости в своём venv."

    if ! bash "$WG_DASHBOARD_SCRIPT" install; then
        log_error "Штатная установка WGDashboard завершилась с ошибкой."
        return 1
    fi

    log_info "Штатный установщик WGDashboard завершил работу."
}


# Первоначальная настройка WGDashboard и администратора.
wgdashboard_configure_initial_settings() {
    local username=""
    local password=""
    local repeat_password=""
    local attempt
    local config_file="$WG_DASHBOARD_DIR/src/wg-dashboard.ini"
    local venv_python="$WG_DASHBOARD_DIR/src/venv/bin/python3"

    echo
    echo "===== ПЕРВОНАЧАЛЬНАЯ НАСТРОЙКА WGDASHBOARD ====="

    if [[ ! -x "$venv_python" ]]; then
        log_error "Python виртуального окружения WGDashboard не найден."
        return 1
    fi

    if ! "$venv_python" -c 'import bcrypt' >/dev/null 2>&1; then
        log_error "Библиотека bcrypt недоступна в виртуальном окружении."
        return 1
    fi

    if [[ -e "$config_file" ]]; then
        log_error "Конфигурация уже существует: $config_file"
        log_error "Автоматическая перезапись запрещена."
        return 1
    fi

    if [[ ! -d "$WG_DASHBOARD_CONFIG" ]]; then
        log_error "Каталог AWG не найден: $WG_DASHBOARD_CONFIG"
        return 1
    fi

    echo "Создаём учётную запись администратора."
    echo "Логин: 3–32 символа, латинские буквы, цифры, точка, дефис или подчёркивание."
    echo "Пароль: любой непустой, не более 72 байт в UTF-8."
    echo

    read -r -p "Логин администратора: " username || return 1

    if [[ -z "$username" ]]; then
        log_error "Логин не может быть пустым."
        return 1
    fi

    for attempt in 1 2 3; do
        password=""
        repeat_password=""

        read -r -s -p "Пароль администратора: " password || return 1
        echo
        read -r -s -p "Повторите пароль: " repeat_password || return 1
        echo

        if [[ "$password" == "$repeat_password" ]]; then
            break
        fi

        echo "[ERROR] Пароли не совпадают."

        if (( attempt == 3 )); then
            unset password repeat_password
            log_error "Превышено количество попыток."
            return 1
        fi
    done

    if ! printf '%s\n%s\n' "$username" "$password" |
        "$venv_python" -c '
import configparser
import bcrypt
import os
import pathlib
import re
import sys
import tempfile

config_path = pathlib.Path(sys.argv[1])
port = sys.argv[2]
awg_path = sys.argv[3]
version = sys.argv[4]

username = sys.stdin.readline().rstrip("\n")
password = sys.stdin.readline().rstrip("\n")

if not re.fullmatch(r"[A-Za-z0-9_.-]{3,32}", username):
    print("[ERROR] Недопустимый формат логина.")
    sys.exit(1)

password_bytes = password.encode("utf-8")

if not 1 <= len(password_bytes) <= 72:
    print("[ERROR] Пароль должен содержать от 1 до 72 байт в UTF-8.")
    sys.exit(1)

if any(ord(ch) < 32 or ord(ch) == 127 for ch in password):
    print("[ERROR] Пароль содержит недопустимые управляющие символы.")
    sys.exit(1)

if config_path.exists():
    print("[ERROR] Конфигурация уже существует. Отказ от перезаписи.")
    sys.exit(1)

hashed = bcrypt.hashpw(password_bytes, bcrypt.gensalt()).decode("ascii")

config = configparser.RawConfigParser()
config.add_section("Account")
config.set("Account", "username", username)
config.set("Account", "password", hashed)

config.add_section("Server")
config.set("Server", "wg_conf_path", "/etc/wireguard")
config.set("Server", "awg_conf_path", awg_path)
config.set("Server", "app_prefix", "/awg-panel")
config.set("Server", "app_ip", "127.0.0.1")
config.set("Server", "app_port", port)
config.set("Server", "auth_req", "true")
config.set("Server", "version", version)

config.add_section("Other")
config.set("Other", "welcome_session", "false")

fd, temporary_path = tempfile.mkstemp(
    prefix=".wg-dashboard.ini.",
    dir=str(config_path.parent)
)

try:
    with os.fdopen(fd, "w", encoding="utf-8") as output:
        config.write(output)
        output.flush()
        os.fsync(output.fileno())

    os.chmod(temporary_path, 0o600)
    os.chown(temporary_path, 0, 0)
    os.replace(temporary_path, config_path)

    check = configparser.RawConfigParser()
    check.read(config_path, encoding="utf-8")

    stored_hash = check.get("Account", "password").encode("ascii")

    if not bcrypt.checkpw(password_bytes, stored_hash):
        raise RuntimeError("Проверка bcrypt-хеша не пройдена")

    if check.get("Server", "app_ip") != "127.0.0.1":
        raise RuntimeError("Некорректный адрес прослушивания")

    if check.get("Server", "app_prefix") != "/awg-panel":
        raise RuntimeError("Некорректный URL-префикс")

    stat = config_path.stat()

    if stat.st_uid != 0 or stat.st_gid != 0 or stat.st_mode & 0o777 != 0o600:
        raise RuntimeError("Некорректные владелец или права конфигурации")

    print("[OK] Конфигурация создана.")
    print("[OK] Пароль сохранён в виде bcrypt-хеша.")
    print("[OK] Проверка введённого пароля пройдена.")
    print("[OK] Права файла: 600 root:root.")

except Exception:
    if os.path.exists(temporary_path):
        os.unlink(temporary_path)
    raise
' "$config_file" "$WG_DASHBOARD_PORT" "$WG_DASHBOARD_CONFIG" "$WG_DASHBOARD_VERSION"; then
        unset password repeat_password
        log_error "Не удалось создать конфигурацию WGDashboard."
        return 1
    fi

    unset password repeat_password

    log_info "Первоначальная конфигурация WGDashboard создана."
    log_info "Администратор: $username"
    log_info "Пароль в открытом виде не сохранялся."
}

# Сохранение признака успешной установки в настройках проекта.
wgdashboard_save_install_flag() {
    local config="$CONFIG_FILE"

    if [[ ! -f "$config" ]]; then
        log_error "Не найден файл настроек: $config"
        return 1
    fi

    if [[ "$(grep -c '^INSTALL_WGDASHBOARD=' "$config")" != "1" ]]; then
        log_error "Не удалось однозначно определить INSTALL_WGDASHBOARD в настройках."
        return 1
    fi

    if grep -Fxq 'INSTALL_WGDASHBOARD="true"' "$config"; then
        log_info "INSTALL_WGDASHBOARD уже установлен в true. Изменения не требуются."
        return 0
    fi

    backup_file "$config" || return 1

    if ! sed -i \
        's/^INSTALL_WGDASHBOARD=.*/INSTALL_WGDASHBOARD="true"/' \
        "$config"; then
        log_error "Не удалось сохранить флаг установки WGDashboard."
        return 1
    fi

    log_info "Флаг INSTALL_WGDASHBOARD сохранён."
}

# Диагностика.

# Создание и проверка systemd, Nginx и запуск WGDashboard
wgdashboard_configure_runtime() {
    local unit="/etc/systemd/system/wg-dashboard.service"
    local port="$WG_DASHBOARD_PORT"
    local temporary_unit
    local attempt
    local http_code

    echo
    echo "===== НАСТРОЙКА СЛУЖБЫ WGDASHBOARD ====="

    [[ -x "$WG_DASHBOARD_SCRIPT" ]] || {
        log_error "Штатный скрипт WGDashboard отсутствует или не исполняемый."
        return 1
    }

    [[ -f "$WG_DASHBOARD_DIR/src/wg-dashboard.ini" ]] || {
        log_error "Конфигурация WGDashboard не найдена."
        return 1
    }

    [[ -f "$WG_DASHBOARD_DIR/src/gunicorn.conf.py" ]] || {
        log_error "Конфигурация Gunicorn не найдена."
        return 1
    }

    [[ -d "$WG_DASHBOARD_DIR/src/venv" ]] || {
        log_error "Python virtualenv WGDashboard не найден."
        return 1
    }

    echo
    echo "===== SYSTEMD UNIT ====="

    if [[ -e "$unit" ]]; then
        for expected in \
            "Type=forking" \
            "User=root" \
            "WorkingDirectory=$WG_DASHBOARD_DIR/src" \
            "PIDFile=$WG_DASHBOARD_DIR/src/gunicorn.pid" \
            "ExecStart=$WG_DASHBOARD_SCRIPT start" \
            "ExecStop=$WG_DASHBOARD_SCRIPT stop"
        do
            if ! grep -Fxq "$expected" "$unit"; then
                log_error "Существующий systemd unit несовместим: $expected"
                log_error "Автоматическая перезапись запрещена."
                return 1
            fi
        done

        echo "[OK] Существующий systemd unit проверен."
    else
        temporary_unit="$(mktemp)"

        cat > "$temporary_unit" <<EOF
[Unit]
Description=WGDashboard
After=network-online.target
Wants=network-online.target

[Service]
Type=forking
User=root
Group=root
WorkingDirectory=$WG_DASHBOARD_DIR/src
PIDFile=$WG_DASHBOARD_DIR/src/gunicorn.pid
ExecStart=$WG_DASHBOARD_SCRIPT start
ExecStop=$WG_DASHBOARD_SCRIPT stop
ExecReload=/bin/kill -HUP \$MAINPID
TimeoutStartSec=120
TimeoutStopSec=60
Restart=on-failure
RestartSec=5
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

        install -o root -g root -m 0644 "$temporary_unit" "$unit"
        rm -f "$temporary_unit"

        echo "[OK] Systemd unit создан."
    fi

    systemd-analyze verify "$unit" || {
        log_error "Проверка systemd unit завершилась ошибкой."
        return 1
    }

    systemctl daemon-reload || {
        log_error "Не удалось перечитать конфигурацию systemd."
        return 1
    }

    echo
    echo "===== ВКЛЮЧЕНИЕ И ЗАПУСК WGDASHBOARD ====="

    systemctl enable wg-dashboard.service || {
        log_error "Не удалось включить WGDashboard в автозагрузку."
        return 1
    }

    systemctl start wg-dashboard.service || {
        log_error "Не удалось запустить WGDashboard."
        journalctl -u wg-dashboard.service -n 40 --no-pager || true
        return 1
    }

    echo
    echo "===== ПРОВЕРКА HTTP ====="

    http_code=""

    for attempt in $(seq 1 15); do
        http_code="$(curl -sS -o /dev/null -w '%{http_code}' \
            --max-time 5 \
            "http://127.0.0.1:$port/awg-panel/" 2>/dev/null || true)"

        if [[ "$http_code" == "200" ]]; then
            break
        fi

        sleep 2
    done

    if [[ "$http_code" != "200" ]]; then
        log_error "WGDashboard не ответил HTTP 200 на локальном адресе."
        systemctl status wg-dashboard.service --no-pager -l || true
        journalctl -u wg-dashboard.service -n 40 --no-pager || true
        return 1
    fi

    echo "[OK] WGDashboard отвечает HTTP $http_code."
    echo "[OK] Адрес: http://127.0.0.1:$port/awg-panel/"

    echo
    echo "===== ПУБЛИКАЦИЯ WGDASHBOARD ЧЕРЕЗ NGINX ====="

    source "$PROJECT_DIR/modules/nginx.sh" || return 1

    nginx_publish_panel "WGDASHBOARD" "$port" || {
        log_error "Не удалось опубликовать WGDashboard через Nginx."
        return 1
    }

    echo "[OK] Автозагрузка включена."
    echo "[OK] Служба запущена."
    echo "[OK] Публикация через Nginx выполнена."

    return 0
}

wgdashboard_diagnostics() {
    echo
    echo "===== ДИАГНОСТИКА WGDASHBOARD ====="

    if [[ -d "$WG_DASHBOARD_DIR" ]]; then
        echo "[OK] Каталог: $WG_DASHBOARD_DIR"
    else
        echo "[--] Каталог WGDashboard отсутствует"
    fi

    if [[ -f "$WG_DASHBOARD_SCRIPT" ]]; then
        echo "[OK] Штатный установщик найден"
    else
        echo "[--] Штатный установщик отсутствует"
    fi

    if command -v node >/dev/null 2>&1; then
        echo "[OK] Node.js: $(node --version)"
    else
        echo "[--] Node.js не установлен"
    fi

    if command -v npm >/dev/null 2>&1; then
        echo "[OK] npm: $(npm --version)"
    else
        echo "[--] npm не установлен"
    fi

    if systemctl is-active --quiet wg-dashboard.service; then
        echo "[OK] wg-dashboard.service активна"
    else
        echo "[--] wg-dashboard.service не активна или отсутствует"
    fi

    if ss -lntH "sport = :$WG_DASHBOARD_PORT" 2>/dev/null | grep -q .; then
        echo "[OK] Порт $WG_DASHBOARD_PORT прослушивается"
    else
        echo "[--] Порт $WG_DASHBOARD_PORT не прослушивается"
    fi

    echo
    echo "Конфигурация AWG:"
    stat -c '%A %U:%G %n' "$WG_DASHBOARD_CONFIG" \
        "$WG_DASHBOARD_CONFIG/awg0.conf" 2>/dev/null || true
}

# Основная установка.
wgdashboard_install() {
    echo
    echo "===== УСТАНОВКА WGDASHBOARD ====="
    echo "Версия:       $WG_DASHBOARD_VERSION"
    echo "Каталог:      $WG_DASHBOARD_DIR"
    echo "Локальный порт: $WG_DASHBOARD_PORT"
    echo "AWG config:   $WG_DASHBOARD_CONFIG"
    echo

    wgdashboard_check_awg || return 1
    wgdashboard_check_port || return 1

    if [[ -d "$WG_DASHBOARD_DIR" ]]; then
        log_error "Каталог WGDashboard уже существует. Автоматическое продолжение запрещено."
        return 1
    fi

    if ! confirm_action "Установить WGDashboard?"; then
        echo "Установка отменена."
        return 0
    fi

    wgdashboard_install_base_dependencies || return 1
    wgdashboard_install_nodejs || return 1
    wgdashboard_clone || return 1
    wgdashboard_protect_wireguard_permissions || return 1
    wgdashboard_run_installer || return 1
    wgdashboard_configure_initial_settings || return 1
    wgdashboard_configure_runtime || return 1
    wgdashboard_save_install_flag || return 1

    echo
    log_info "Установка и запуск WGDashboard завершены."
    wgdashboard_diagnostics
}

# Модуль меню.
wgdashboard_module() {
    echo
    echo "===== МОДУЛЬ WGDASHBOARD ====="

    if [[ -d "$WG_DASHBOARD_DIR" ]]; then
        echo "WGDashboard уже присутствует на сервере."

        if [[ ! -f "$WG_DASHBOARD_DIR/src/wg-dashboard.ini" ]]; then
            echo "Первоначальная настройка ещё не выполнена."
            wgdashboard_configure_initial_settings || return 1
        else
            echo "Конфигурация WGDashboard уже существует."
            echo "Существующие учётные данные будут сохранены."
        fi

        wgdashboard_check_awg || return 1
        wgdashboard_configure_runtime || return 1
        wgdashboard_save_install_flag || return 1

        echo
        log_info "Проверка и запуск WGDashboard завершены."
        wgdashboard_diagnostics
        return 0
    fi

    wgdashboard_install
}
