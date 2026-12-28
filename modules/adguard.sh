#!/usr/bin/env bash

ADGUARD_VERSION="v1.0.3"
ADGUARD_SHA256="a0c599480f511178abec1fe1c05a7a7656a9772611618f1968243bd62ccabd2e"

ADGUARD_DIR="/opt/AdGuardHome"
ADGUARD_BINARY="$ADGUARD_DIR/AdGuardHome"
ADGUARD_CONFIG_DIR="/etc/AdGuardHome"
ADGUARD_CONFIG="$ADGUARD_CONFIG_DIR/AdGuardHome.yaml"
ADGUARD_WORK_DIR="/var/lib/AdGuardHome"
ADGUARD_INSTALL_MARKER="$ADGUARD_DIR/.vps-installer-managed"
ADGUARD_SERVICE="AdGuardHome.service"
ADGUARD_UNIT="/etc/systemd/system/$ADGUARD_SERVICE"

ADGUARD_WEB_PORT="${ADGUARD_WEB_PORT:-3001}"
ADGUARD_DNS_PORT="${ADGUARD_DNS_PORT:-53}"

adguard_install_marker_valid() {
    local expected="$1"

    [[ -f "$ADGUARD_INSTALL_MARKER" &&
       ! -L "$ADGUARD_INSTALL_MARKER" ]] || return 1

    python3 - "$ADGUARD_INSTALL_MARKER" "$expected" <<'PY_MARKER'
from pathlib import Path
import sys

try:
    actual = Path(sys.argv[1]).read_bytes()
except OSError:
    raise SystemExit(1)

expected = (sys.argv[2] + "\n").encode()
raise SystemExit(0 if actual == expected else 1)
PY_MARKER
}

# Получение единственного IPv4 активного AWG-интерфейса.
adguard_get_awg_ip() {
    local -a addresses=()

    if ! systemctl is-active --quiet awg-quick@awg0.service; then
        log_error "AWG-интерфейс awg0 не активен."
        return 1
    fi

    mapfile -t addresses < <(
        ip -o -4 addr show dev awg0 scope global |
        awk '{split($4,a,"/"); print a[1]}'
    )

    if ((${#addresses[@]} != 1)); then
        log_error "Ожидался один IPv4-адрес awg0, обнаружено: ${#addresses[@]}."
        return 1
    fi

    if ! [[ "${addresses[0]}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        log_error "Некорректный IPv4-адрес интерфейса awg0."
        return 1
    fi

    ADGUARD_AWG_IP="${addresses[0]}"
    log_info "Обнаружен IPv4 AWG: $ADGUARD_AWG_IP"
}

# Проверка портов.
# Проверка портов.
adguard_check_ports() {
    local port protocol sockets line local_addr

    for port in "$ADGUARD_WEB_PORT" "$ADGUARD_DNS_PORT"; do
        if ! [[ "$port" =~ ^[0-9]+$ ]] ||
           ((10#$port < 1 || 10#$port > 65535)); then
            log_error "Некорректный порт AdGuard: $port"
            return 1
        fi
    done

    if [[ "$ADGUARD_WEB_PORT" == "$ADGUARD_DNS_PORT" ]]; then
        log_error "Порты WEB и DNS не должны совпадать."
        return 1
    fi

    if [[ ! -d "$ADGUARD_DIR" ]] &&
       ss -H -lnt "sport = :$ADGUARD_WEB_PORT" 2>/dev/null | grep -q .; then
        log_error "TCP-порт WEB $ADGUARD_WEB_PORT уже занят."
        return 1
    fi

    if [[ ! -f "$ADGUARD_CONFIG" ]]; then
        for protocol in tcp udp; do
            if [[ "$protocol" == tcp ]]; then
                sockets="$(ss -H -lnt "sport = :$ADGUARD_DNS_PORT" 2>/dev/null)" || return 1
            else
                sockets="$(ss -H -lnu "sport = :$ADGUARD_DNS_PORT" 2>/dev/null)" || return 1
            fi

            while IFS= read -r line; do
                [[ -z "$line" ]] && continue
                local_addr="$(awk '{print $4}' <<< "$line")"

                case "$local_addr" in
                    "$ADGUARD_AWG_IP:$ADGUARD_DNS_PORT" | \
                    "0.0.0.0:$ADGUARD_DNS_PORT" | \
                    \*:"$ADGUARD_DNS_PORT" | \
                    \[::\]:"$ADGUARD_DNS_PORT" | \
                    :::"$ADGUARD_DNS_PORT")
                        log_error "DNS $protocol порт уже занят: $local_addr"
                        return 1
                        ;;
                esac
            done <<< "$sockets"
        done
    fi
}


# Загрузка и проверка официального релиза.

# Маркеры подтверждают принадлежность каталогов установщику.
ADGUARD_CONFIG_MARKER="$ADGUARD_CONFIG_DIR/.vps-installer-managed"
ADGUARD_WORK_MARKER="$ADGUARD_WORK_DIR/.vps-installer-managed"

# Создание или проверка каталога, принадлежащего VPS Installer.
adguard_prepare_managed_dir() {
    local dir="$1"
    local marker="$2"
    local expected="$3"
    local temp_marker=""
    local created_dir="false"

    if [[ -e "$dir" || -L "$dir" ]]; then
        if [[ ! -d "$dir" || -L "$dir" ]]; then
            log_error "Путь существует, но не является обычным каталогом: $dir"
            return 1
        fi

        if [[ ! -f "$marker" || -L "$marker" ]] ||
           ! python3 - "$marker" "$expected" <<'PY_ADGUARD_MARKER'
from pathlib import Path
import sys

path = Path(sys.argv[1])
expected = (sys.argv[2] + "\n").encode()

try:
    content = path.read_bytes()
except OSError:
    raise SystemExit(1)

if content != expected:
    raise SystemExit(1)
PY_ADGUARD_MARKER
        then
            log_error "Каталог не подтверждён точным маркером VPS Installer: $dir"
            log_error "Изменение существующего каталога запрещено."
            return 1
        fi
    else
        if ! mkdir -m 750 -- "$dir"; then
            log_error "Не удалось создать каталог: $dir"
            return 1
        fi
        created_dir="true"

        if ! temp_marker="$(mktemp "$dir/.vps-installer-marker.XXXXXX")"; then
            rmdir -- "$dir" 2>/dev/null || true
            log_error "Не удалось создать временный маркер каталога: $dir"
            return 1
        fi

        if ! printf '%s\n' "$expected" > "$temp_marker" ||
           ! chmod 600 "$temp_marker" ||
           ! mv -- "$temp_marker" "$marker"; then
            rm -f -- "$temp_marker"

            if [[ "$created_dir" == "true" ]]; then
                rmdir -- "$dir" 2>/dev/null || true
            fi

            log_error "Не удалось создать маркер каталога: $dir"
            return 1
        fi
    fi

    chmod 750 "$dir" || return 1
    chmod 600 "$marker" || return 1
    chown root:root "$dir" "$marker" || return 1
}

# Загрузка и проверка официального релиза.
adguard_download() {
    local archive
    local url
    local stage
    local version_output
    local expected_marker="VPS_INSTALLER_ADGUARD_VERSION=$ADGUARD_VERSION"

    if [[ -e "$ADGUARD_DIR" || -L "$ADGUARD_DIR" ]]; then
        if [[ ! -d "$ADGUARD_DIR" ||
              -L "$ADGUARD_DIR" ||
              ! -f "$ADGUARD_BINARY" ||
              -L "$ADGUARD_BINARY" ||
              ! -x "$ADGUARD_BINARY" ]] ||
           ! adguard_install_marker_valid "$expected_marker"; then
            log_error "Каталог AdGuard существует, но не подтверждён маркером VPS Installer."
            log_error "Автоматическая перезапись запрещена."
            return 1
        fi

        log_info "Найдена ранее распакованная установка VPS Installer."
    else
        if [[ -e "$ADGUARD_CONFIG_DIR" || -L "$ADGUARD_CONFIG_DIR" ||
              -e "$ADGUARD_WORK_DIR" || -L "$ADGUARD_WORK_DIR" ]]; then
            log_error "Обнаружены существующие каталоги AdGuard без маркеров установки."
            log_error "Автоматическое присвоение или изменение этих данных запрещено."
            return 1
        fi

        archive="$(mktemp /tmp/adguard-home.XXXXXX.tar.gz)" || return 1
        url="https://github.com/AdguardTeam/AdGuardHome/releases/download/$ADGUARD_VERSION/AdGuardHome_linux_amd64.tar.gz"

        log_info "Загрузка AdGuard Home $ADGUARD_VERSION"

        if ! curl -fL --retry 3 --connect-timeout 20 "$url" -o "$archive"; then
            rm -f "$archive"
            log_error "Не удалось загрузить архив AdGuard Home."
            return 1
        fi

        if ! echo "$ADGUARD_SHA256  $archive" | sha256sum -c -; then
            rm -f "$archive"
            log_error "SHA256 архива не совпадает. Установка отменена."
            return 1
        fi

        stage="$(mktemp -d /opt/.AdGuardHome.stage.XXXXXX)" || {
            rm -f "$archive"
            return 1
        }

        if ! tar -xzf "$archive" --strip-components=2 -C "$stage"; then
            rm -f "$archive"
            rm -rf -- "$stage"
            log_error "Не удалось распаковать архив во временный каталог."
            return 1
        fi
        rm -f "$archive"

        if [[ ! -f "$stage/AdGuardHome" || ! -x "$stage/AdGuardHome" ]]; then
            rm -rf -- "$stage"
            log_error "В архиве отсутствует исполняемый файл AdGuardHome."
            return 1
        fi

        if ! version_output="$("$stage/AdGuardHome" --version 2>&1)"; then
            rm -rf -- "$stage"
            log_error "Не удалось проверить версию распакованного бинарного файла."
            return 1
        fi

        if [[ "$version_output" != *"$ADGUARD_VERSION"* ]]; then
            rm -rf -- "$stage"
            log_error "Версия бинарного файла не совпадает с ожидаемой: $ADGUARD_VERSION."
            return 1
        fi

        if ! printf '%s\n' "$expected_marker" > "$stage/.vps-installer-managed"; then
            rm -rf -- "$stage"
            return 1
        fi

        chmod 600 "$stage/.vps-installer-managed" || {
            rm -rf -- "$stage"
            return 1
        }
        chown -R root:root "$stage" || {
            rm -rf -- "$stage"
            return 1
        }

        if ! mv -- "$stage" "$ADGUARD_DIR"; then
            rm -rf -- "$stage"
            log_error "Не удалось атомарно перенести установку в $ADGUARD_DIR."
            return 1
        fi

        log_info "Бинарный файл AdGuard Home установлен."
    fi

    if [[ ! -f "$ADGUARD_BINARY" ||
          -L "$ADGUARD_BINARY" ||
          ! -x "$ADGUARD_BINARY" ]] ||
       ! adguard_install_marker_valid "$expected_marker"; then
        log_error "Не пройдена проверка бинарного файла или маркера установки."
        return 1
    fi

    adguard_prepare_managed_dir \
        "$ADGUARD_CONFIG_DIR" \
        "$ADGUARD_CONFIG_MARKER" \
        "VPS_INSTALLER_ADGUARD_CONFIG_VERSION=$ADGUARD_VERSION" || return 1

    adguard_prepare_managed_dir \
        "$ADGUARD_WORK_DIR" \
        "$ADGUARD_WORK_MARKER" \
        "VPS_INSTALLER_ADGUARD_WORK_VERSION=$ADGUARD_VERSION" || return 1

    log_info "Файлы и каталоги AdGuard Home готовы."
}

# Первоначальная настройка через официальный API мастера.
adguard_initial_configure() {
    local response
    local check_response
    local http_code
    local pid
    local username
    local password
    local password_repeat
    local payload

    if [[ -e "$ADGUARD_CONFIG" || -L "$ADGUARD_CONFIG" ]]; then
        if [[ ! -f "$ADGUARD_CONFIG" ||
              -L "$ADGUARD_CONFIG" ||
              ! -s "$ADGUARD_CONFIG" ]]; then
            log_error "Существующая конфигурация AdGuard не является обычным непустым файлом."
            log_error "Автоматическое продолжение первоначальной настройки запрещено."
            return 1
        fi

        log_info "Конфигурация уже существует. Первоначальная настройка пропущена."
        return 0
    fi

    echo
    echo "===== ПЕРВОНАЧАЛЬНАЯ НАСТРОЙКА ADGUARD HOME ====="
    echo "WEB: http://127.0.0.1:$ADGUARD_WEB_PORT"
    echo "DNS: $ADGUARD_AWG_IP:$ADGUARD_DNS_PORT"
    echo

    read -r -p "Имя администратора AdGuard: " username

    if [[ -z "$username" || ${#username} -gt 128 ]]; then
        log_error "Некорректное имя администратора."
        return 1
    fi

    read -r -s -p "Пароль администратора: " password
    echo
    read -r -s -p "Повтори пароль: " password_repeat
    echo

    if [[ -z "$password" || "$password" != "$password_repeat" ]]; then
        unset password password_repeat
        log_error "Пароли пустые или не совпадают."
        return 1
    fi


    unset password_repeat

    "$ADGUARD_BINARY" \
        --config "$ADGUARD_CONFIG" \
        --work-dir "$ADGUARD_WORK_DIR" \
        --web-addr "127.0.0.1:$ADGUARD_WEB_PORT" \
        --no-check-update \
        > /var/log/adguard-home-initial.log 2>&1 &

    pid=$!

    response="$(mktemp)" || {
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        unset password
        return 1
    }

    check_response="$(mktemp)" || {
        rm -f "$response"
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        unset password
        return 1
    }

    local ready=0
    local attempt

    for attempt in {1..30}; do
        if ! kill -0 "$pid" 2>/dev/null; then
            break
        fi

        if curl -fsS --max-time 2 \
            "http://127.0.0.1:$ADGUARD_WEB_PORT/control/install/get_addresses" \
            -o "$response"; then
            ready=1
            break
        fi

        sleep 1
    done

    if ((ready == 0)); then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        rm -f "$response" "$check_response"
        unset password
        log_error "Мастер первоначальной настройки не запустился."
        return 1
    fi

    # Проверка выбранных адресов через API.
    payload="$(python3 - "$ADGUARD_AWG_IP" "$ADGUARD_WEB_PORT" "$ADGUARD_DNS_PORT" <<'PY'
import json
import sys

awg_ip, web_port, dns_port = sys.argv[1:]
print(json.dumps({
    "web": {
        "ip": "127.0.0.1",
        "port": int(web_port),
        "autofix": False
    },
    "dns": {
        "ip": awg_ip,
        "port": int(dns_port),
        "autofix": False
    },
    "set_static_ip": False,
    "language": "ru"
}))
PY
)" || {
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        rm -f "$response" "$check_response"
        unset password
        return 1
    }

    http_code="$(curl -sS --max-time 15 \
        -o "$check_response" -w '%{http_code}' \
        -H 'Content-Type: application/json' \
        -X POST \
        --data "$payload" \
        "http://127.0.0.1:$ADGUARD_WEB_PORT/control/install/check_config")" || http_code="000"

    if [[ "$http_code" != "200" ]] ||
       ! python3 - "$check_response" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as response_file:
        data = json.load(response_file)

    if not isinstance(data, dict):
        raise SystemExit(1)

    for key in ("web", "dns"):
        section = data.get(key)

        if not isinstance(section, dict):
            raise SystemExit(1)

        if "status" not in section or section["status"] != "":
            raise SystemExit(1)

except Exception:
    raise SystemExit(1)
PY
    then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        rm -f "$response" "$check_response"
        unset password
        log_error "AdGuard отклонил выбранные сетевые настройки."
        return 1
    fi

    # Секреты передаются через временный файл с правами 600.
    payload="$(mktemp "$ADGUARD_CONFIG_DIR/.configure.XXXXXX")" || {
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        rm -f "$response" "$check_response"
        unset password
        return 1
    }

    if ! chmod 600 "$payload"; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        rm -f "$payload" "$response" "$check_response"
        unset password
        log_error "Не удалось защитить временный файл конфигурации AdGuard."
        return 1
    fi

    if ! printf '%s\0' \
        "$username" "$password" "$ADGUARD_AWG_IP" \
        "$ADGUARD_WEB_PORT" "$ADGUARD_DNS_PORT" |
        python3 -c '
import json
import sys

values = sys.stdin.buffer.read().split(b"\0")
if len(values) != 6 or values[-1] != b"":
    raise SystemExit("[ERROR] Некорректный набор входных параметров.")

username, password, awg_ip, web_port, dns_port = [
    value.decode("utf-8") for value in values[:-1]
]

data = {
    "web": {"ip": "127.0.0.1", "port": int(web_port)},
    "dns": {"ip": awg_ip, "port": int(dns_port)},
    "username": username,
    "password": password,
    "language": "ru"
}

with open(sys.argv[1], "w", encoding="utf-8") as f:
    json.dump(data, f)
' "$payload"; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        rm -f "$payload" "$response" "$check_response"
        unset password
        log_error "Не удалось сформировать конфигурацию AdGuard."
        return 1
    fi

    unset password

    http_code="$(curl -sS --max-time 30 \
        -o "$check_response" -w '%{http_code}' \
        -H 'Content-Type: application/json' \
        --data-binary "@$payload" \
        "http://127.0.0.1:$ADGUARD_WEB_PORT/control/install/configure")" || http_code="000"

    rm -f "$payload" "$response"

    if [[ "$http_code" != "200" ]]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        rm -f "$check_response"
        log_error "Не удалось сохранить конфигурацию AdGuard. HTTP $http_code"
        return 1
    fi

    # API штатно завершает процесс после сохранения настроек.
    for attempt in {1..20}; do
        if ! kill -0 "$pid" 2>/dev/null; then
            break
        fi
        sleep 1
    done

    if kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi

    rm -f "$check_response"

    if [[ ! -s "$ADGUARD_CONFIG" ]]; then
        log_error "AdGuard не создал конфигурационный файл."
        return 1
    fi

    chmod 600 "$ADGUARD_CONFIG" || return 1
    chown root:root "$ADGUARD_CONFIG" || return 1

    log_info "Первоначальная конфигурация AdGuard сохранена."
}

# Проверка критически важных параметров YAML.
# Удаление IPv6 bootstrap DNS из первоначальной конфигурации.


adguard_remove_ipv6_bootstrap() {
    if [[ ! -s "$ADGUARD_CONFIG" || -L "$ADGUARD_CONFIG" ]]; then
        log_error "Конфигурация AdGuard отсутствует или является ссылкой."
        return 1
    fi

    if ! python3 - "$ADGUARD_CONFIG" <<'PY_ADGUARD_BOOTSTRAP_ATOMIC'
from pathlib import Path
import os
import stat
import sys
import tempfile

path = Path(sys.argv[1])

targets = {
    "2606:4700:4700::1001",
    "2606:4700:4700::1111",
}

if path.is_symlink() or not path.is_file():
    raise SystemExit("[ERROR] Конфигурация должна быть обычным файлом.")

original_stat = path.stat()
text = path.read_text(encoding="utf-8")
lines = text.splitlines()

dns_sections = [
    i for i, line in enumerate(lines)
    if line == "dns:"
]

if len(dns_sections) != 1:
    raise SystemExit("[ERROR] Раздел dns отсутствует или продублирован.")

dns_start = dns_sections[0] + 1
dns_end = dns_start

while dns_end < len(lines):
    line = lines[dns_end]
    if line and not line.startswith(" "):
        break
    dns_end += 1

bootstrap_sections = [
    i for i in range(dns_start, dns_end)
    if lines[i] == "  bootstrap_dns:"
]

if len(bootstrap_sections) == 0:
    print("[OK] Раздел dns.bootstrap_dns отсутствует. Обработка не требуется.")
    raise SystemExit(0)

if len(bootstrap_sections) != 1:
    raise SystemExit("[ERROR] Раздел dns.bootstrap_dns продублирован.")

start = bootstrap_sections[0]
end = start + 1

while end < dns_end:
    line = lines[end]
    if line and not line.startswith("    "):
        break
    end += 1

section_lines = lines[start + 1:end]
found = {address: 0 for address in targets}

for line in section_lines:
    stripped = line.strip()

    if not stripped or stripped.startswith("#"):
        continue

    if not line.startswith("    - "):
        raise SystemExit(
            "[ERROR] Неожиданный формат списка dns.bootstrap_dns."
        )

    value = stripped[2:].strip().strip('"').strip("'")

    if value in targets:
        found[value] += 1

    if value.startswith("2606:4700:4700::") and value not in targets:
        raise SystemExit(
            f"[ERROR] Неизвестный IPv6 bootstrap-адрес: {value}"
        )

for address, count in found.items():
    if count > 1:
        raise SystemExit(f"[ERROR] Дублируется bootstrap-адрес: {address}")

new_section = [
    line for line in section_lines
    if line.strip().strip('"').strip("'") not in {
        "- " + address for address in targets
    }
]

if new_section == section_lines:
    print("[OK] IPv6 bootstrap-адреса уже отсутствуют.")
    raise SystemExit(0)

new_lines = lines[:start + 1] + new_section + lines[end:]
new_text = "\n".join(new_lines) + "\n"

fd, temp_name = tempfile.mkstemp(
    prefix=".AdGuardHome.yaml.",
    dir=str(path.parent)
)

try:
    with os.fdopen(fd, "w", encoding="utf-8") as temp:
        temp.write(new_text)
        temp.flush()
        os.fsync(temp.fileno())
        os.fchmod(temp.fileno(), stat.S_IMODE(original_stat.st_mode))
        os.fchown(temp.fileno(), original_stat.st_uid, original_stat.st_gid)

    os.replace(temp_name, path)

    dir_fd = os.open(path.parent, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    try:
        os.fsync(dir_fd)
    finally:
        os.close(dir_fd)

except Exception:
    try:
        os.unlink(temp_name)
    except FileNotFoundError:
        pass
    raise

print("[OK] IPv6 bootstrap-адреса атомарно удалены.")
PY_ADGUARD_BOOTSTRAP_ATOMIC
    then
        log_error "Не удалось безопасно обработать IPv6 bootstrap DNS."
        return 1
    fi

    chmod 600 "$ADGUARD_CONFIG" || return 1
    chown root:root "$ADGUARD_CONFIG" || return 1
}

adguard_validate_config_structure() {
    local expected_ip="$1"

    python3 - "$ADGUARD_CONFIG" "$expected_ip" \
        "$ADGUARD_WEB_PORT" "$ADGUARD_DNS_PORT" <<'PY_ADGUARD_VALIDATE_STRICT'
from pathlib import Path
import sys

path = Path(sys.argv[1])
expected_ip, web_port, dns_port = sys.argv[2:5]

if path.is_symlink() or not path.is_file():
    raise SystemExit("[ERROR] Конфигурация должна быть обычным файлом.")

text = path.read_text(encoding="utf-8")
lines = text.splitlines()

def top_section(name):
    indexes = [
        i for i, line in enumerate(lines)
        if line == name + ":"
    ]

    if len(indexes) != 1:
        raise SystemExit(
            f"[ERROR] Раздел {name} отсутствует или продублирован."
        )

    start = indexes[0] + 1
    end = start

    while end < len(lines):
        line = lines[end]
        if line and not line.startswith(" "):
            break
        end += 1

    return lines[start:end]

def scalar_values(section, key):
    prefix = "  " + key + ":"
    result = []

    for line in section:
        if line.startswith(prefix):
            result.append(line[len(prefix):].strip())

    return result

http_lines = top_section("http")
dns_lines = top_section("dns")

http_addresses = scalar_values(http_lines, "address")
if http_addresses != [f"127.0.0.1:{web_port}"]:
    raise SystemExit(
        f"[ERROR] http.address должен быть 127.0.0.1:{web_port}."
    )

dns_ports = scalar_values(dns_lines, "port")
if dns_ports != [dns_port]:
    raise SystemExit("[ERROR] Неожиданный dns.port.")

def list_section(section, key):
    marker = "  " + key + ":"
    indexes = [i for i, line in enumerate(section) if line == marker]

    if len(indexes) != 1:
        raise SystemExit(
            f"[ERROR] Параметр dns.{key} отсутствует или продублирован."
        )

    start = indexes[0] + 1
    end = start

    while end < len(section):
        line = section[end]
        if line and not line.startswith("    "):
            break
        end += 1

    values = []
    for line in section[start:end]:
        stripped = line.strip()
        if not stripped:
            continue
        if not stripped.startswith("- "):
            raise SystemExit(
                f"[ERROR] Неожиданный формат dns.{key}."
            )
        values.append(stripped[2:].strip().strip('"').strip("'"))

    return values

bind_hosts = list_section(dns_lines, "bind_hosts")
if bind_hosts != [expected_ip]:
    raise SystemExit(
        "[ERROR] dns.bind_hosts должен содержать только текущий AWG IP "
        + expected_ip + ". Получено: " + repr(bind_hosts)
    )

upstreams = list_section(dns_lines, "upstream_dns")
if "https://cloudflare-dns.com/dns-query" not in upstreams:
    raise SystemExit(
        "[ERROR] В dns.upstream_dns отсутствует ожидаемый Cloudflare DoH."
    )

for line in lines:
    if "2606:4700:4700::" in line:
        raise SystemExit(
            "[ERROR] В конфигурации остался IPv6 bootstrap-адрес."
        )

print("[OK] Разделы http и dns уникальны.")
print("[OK] WEB привязан только к 127.0.0.1.")
print("[OK] DNS привязан только к текущему AWG IPv4.")
print("[OK] DNS-порт и dns.upstream_dns проверены.")
PY_ADGUARD_VALIDATE_STRICT
}

adguard_validate_config() {
    local expected_ip="$ADGUARD_AWG_IP"

    if [[ ! -s "$ADGUARD_CONFIG" || -L "$ADGUARD_CONFIG" ]]; then
        log_error "Конфигурация AdGuard отсутствует или является ссылкой."
        return 1
    fi

    if ! adguard_validate_config_structure "$expected_ip"; then
        log_error "Первичная структурная проверка конфигурации AdGuard не пройдена."
        return 1
    fi

    # Проверка может мигрировать YAML, поэтому не запускаем её на работающей службе.
    if ! systemctl is-active --quiet "$ADGUARD_SERVICE"; then
        if ! "$ADGUARD_BINARY" \
            --config "$ADGUARD_CONFIG" \
            --work-dir "$ADGUARD_WORK_DIR" \
            --check-config; then
            log_error "Проверка конфигурации AdGuard завершилась ошибкой."
            return 1
        fi

        if ! adguard_validate_config_structure "$expected_ip"; then
            log_error "Конфигурация изменилась после --check-config и не прошла повторную проверку."
            return 1
        fi
    fi

    chmod 600 "$ADGUARD_CONFIG" || return 1
    chown root:root "$ADGUARD_CONFIG" || return 1
}

# Создание контролируемой systemd-службы.
adguard_install_service() {
    local temp_unit
    local unit_owner
    local unit_mode

    temp_unit="$(mktemp /etc/systemd/system/AdGuardHome.service.XXXXXX)" || return 1

    if ! cat > "$temp_unit" <<EOF
[Unit]
Description=AdGuard Home DNS server
After=network-online.target awg-quick@awg0.service
Wants=network-online.target
Requires=awg-quick@awg0.service

[Service]
Type=simple
User=root
Group=root
WorkingDirectory=$ADGUARD_DIR
ExecStart=$ADGUARD_BINARY --config $ADGUARD_CONFIG --work-dir $ADGUARD_WORK_DIR --no-check-update
Restart=on-failure
RestartSec=5
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
    then
        rm -f "$temp_unit"
        log_error "Не удалось сформировать временный unit-файл AdGuard."
        return 1
    fi

    if ! chmod 644 "$temp_unit"; then
        rm -f "$temp_unit"
        return 1
    fi

    if [[ -e "$ADGUARD_UNIT" || -L "$ADGUARD_UNIT" ]]; then
        if [[ ! -f "$ADGUARD_UNIT" || -L "$ADGUARD_UNIT" ]]; then
            rm -f "$temp_unit"
            log_error "Путь службы AdGuard не является обычным файлом."
            log_error "Символические ссылки и другие типы файлов запрещены."
            return 1
        fi

        unit_owner="$(stat -c '%U:%G' "$ADGUARD_UNIT")" || {
            rm -f "$temp_unit"
            return 1
        }
        unit_mode="$(stat -c '%a' "$ADGUARD_UNIT")" || {
            rm -f "$temp_unit"
            return 1
        }

        if [[ "$unit_owner" != "root:root" || "$unit_mode" != "644" ]]; then
            rm -f "$temp_unit"
            log_error "У существующей службы AdGuard неправильный владелец или права."
            log_error "Требуется root:root и режим 644. Автоматическое исправление запрещено."
            return 1
        fi

        if ! cmp -s "$temp_unit" "$ADGUARD_UNIT"; then
            rm -f "$temp_unit"
            log_error "Существующая служба AdGuard отличается от ожидаемой."
            log_error "Автоматическая перезапись чужой службы запрещена."
            return 1
        fi

        rm -f "$temp_unit"
        log_info "Найдена ранее созданная служба с ожидаемой конфигурацией."
    else
        if ! mv "$temp_unit" "$ADGUARD_UNIT"; then
            rm -f "$temp_unit"
            log_error "Не удалось установить unit-файл AdGuard."
            return 1
        fi
    fi

    systemctl daemon-reload || return 1
    systemctl enable --now "$ADGUARD_SERVICE" || {
        log_error "Не удалось включить и запустить службу AdGuard."
        return 1
    }

    log_info "Служба AdGuard Home установлена и запущена."
}

# Проверка слушающих сокетов.
adguard_verify_listeners() {
    local attempt web_ok=0 tcp_ok=0 udp_ok=0
    local line local_addr protocol sockets

    for attempt in {1..20}; do
        if ss -H -lnt "sport = :$ADGUARD_WEB_PORT" 2>/dev/null |
            awk -v e="127.0.0.1:$ADGUARD_WEB_PORT" '$4 == e {f=1} END {exit !f}'; then
            web_ok=1
        fi

        if ss -H -lnt "sport = :$ADGUARD_DNS_PORT" 2>/dev/null |
            awk -v e="$ADGUARD_AWG_IP:$ADGUARD_DNS_PORT" '$4 == e {f=1} END {exit !f}'; then
            tcp_ok=1
        fi

        if ss -H -lnu "sport = :$ADGUARD_DNS_PORT" 2>/dev/null |
            awk -v e="$ADGUARD_AWG_IP:$ADGUARD_DNS_PORT" '$4 == e {f=1} END {exit !f}'; then
            udp_ok=1
        fi

        if ((web_ok && tcp_ok && udp_ok)); then
            break
        fi
        sleep 1
    done

    if ((!web_ok || !tcp_ok || !udp_ok)); then
        log_error "Не удалось подтвердить все необходимые сокеты."
        ss -lntup | grep -E "AdGuardHome|:$ADGUARD_DNS_PORT|:$ADGUARD_WEB_PORT" || true
        return 1
    fi

    # WEB-порт разрешён только на loopback IPv4.
    sockets="$(ss -H -lnt "sport = :$ADGUARD_WEB_PORT" 2>/dev/null)" || return 1

    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        local_addr="$(awk '{print $4}' <<< "$line")"

        if [[ "$local_addr" != "127.0.0.1:$ADGUARD_WEB_PORT" ]]; then
            log_error "Недопустимый WEB listener: $local_addr"
            return 1
        fi
    done <<< "$sockets"

    # На DNS-порту разрешены AWG и loopback systemd-resolved.
    for protocol in tcp udp; do
        if [[ "$protocol" == tcp ]]; then
            sockets="$(ss -H -lnt "sport = :$ADGUARD_DNS_PORT" 2>/dev/null)" || return 1
        else
            sockets="$(ss -H -lnu "sport = :$ADGUARD_DNS_PORT" 2>/dev/null)" || return 1
        fi

        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            local_addr="$(awk '{print $4}' <<< "$line")"

            case "$local_addr" in
                "$ADGUARD_AWG_IP:$ADGUARD_DNS_PORT" | \
                127.*:"$ADGUARD_DNS_PORT" | \
                127.*%*:"$ADGUARD_DNS_PORT" | \
                \[::1\]:"$ADGUARD_DNS_PORT" | \
                \[::1\]%*:"$ADGUARD_DNS_PORT")
                    ;;
                *)
                    log_error "Недопустимый DNS listener ($protocol): $local_addr"
                    return 1
                    ;;
            esac
        done <<< "$sockets"
    done

    log_info "WEB слушает 127.0.0.1:$ADGUARD_WEB_PORT."
    log_info "DNS TCP/UDP слушает $ADGUARD_AWG_IP:$ADGUARD_DNS_PORT."
    log_info "Посторонние DNS listeners не обнаружены."
}


# Сохранение флага установки.
adguard_save_install_flag() {
    local current

    if [[ ! -f "$CONFIG_FILE" || -L "$CONFIG_FILE" || ! -s "$CONFIG_FILE" ]]; then
        log_error "settings.conf отсутствует, пуст или является символической ссылкой."
        return 1
    fi

    current="$(grep -c '^INSTALL_ADGUARD=' "$CONFIG_FILE" || true)"

    if [[ "$current" != "1" ]]; then
        log_error "В settings.conf ожидалась ровно одна строка INSTALL_ADGUARD."
        return 1
    fi

    if grep -Fxq 'INSTALL_ADGUARD="true"' "$CONFIG_FILE"; then
        return 0
    fi

    backup_file "$CONFIG_FILE" || return 1

    python3 - "$CONFIG_FILE" <<'PY'
import os
import re
import stat
import sys
import tempfile
from pathlib import Path

path = Path(sys.argv[1])

try:
    st = os.lstat(path)
    if not stat.S_ISREG(st.st_mode):
        raise RuntimeError("settings.conf не является обычным файлом.")

    content = path.read_bytes()

    assignments = re.findall(
        rb'(?m)^INSTALL_ADGUARD=.*$',
        content
    )
    if len(assignments) != 1:
        raise RuntimeError(
            "Ожидалась ровно одна строка INSTALL_ADGUARD."
        )

    pattern = rb'(?m)^INSTALL_ADGUARD="false"(?=\r?$)'
    if len(re.findall(pattern, content)) != 1:
        raise RuntimeError(
            'Ожидалась ровно одна строка INSTALL_ADGUARD="false".'
        )

    updated = re.sub(
        pattern,
        b'INSTALL_ADGUARD="true"',
        content,
        count=1
    )

    fd, temp_path = tempfile.mkstemp(
        prefix=f".{path.name}.",
        dir=str(path.parent)
    )

    try:
        os.fchown(fd, st.st_uid, st.st_gid)
        os.fchmod(fd, stat.S_IMODE(st.st_mode))

        with os.fdopen(fd, "wb") as stream:
            fd = -1
            stream.write(updated)
            stream.flush()
            os.fsync(stream.fileno())

        os.replace(temp_path, path)

        dir_fd = os.open(
            path.parent,
            os.O_RDONLY | getattr(os, "O_DIRECTORY", 0)
        )
        try:
            os.fsync(dir_fd)
        finally:
            os.close(dir_fd)

    finally:
        if fd >= 0:
            os.close(fd)
        if os.path.exists(temp_path):
            os.unlink(temp_path)

except Exception as exc:
    raise SystemExit(f"[ERROR] Не удалось сохранить флаг: {exc}")
PY
}


# Диагностика.
adguard_diagnostics() {
    echo
    echo "===== ДИАГНОСТИКА ADGUARD HOME ====="

    if systemctl is-active --quiet "$ADGUARD_SERVICE"; then
        echo "[OK] Служба активна."
    else
        echo "[ОШИБКА] Служба не активна."
    fi

    if systemctl is-enabled --quiet "$ADGUARD_SERVICE"; then
        echo "[OK] Автозапуск включён."
    else
        echo "[ОШИБКА] Автозапуск не включён."
    fi

    echo
    echo "Версия:"
    "$ADGUARD_BINARY" --version 2>/dev/null || true

    echo
    echo "Сокеты:"
    ss -lntup | grep -E "AdGuardHome|:$ADGUARD_WEB_PORT|:$ADGUARD_DNS_PORT" || true

    echo
    echo "Конфигурация:"
    stat -c '%A %U:%G %n' "$ADGUARD_CONFIG" 2>/dev/null || true

    echo
    echo "DNS:"
    echo "Адрес AWG: ${ADGUARD_AWG_IP:-не определён}"
    echo "DNS-порт:  $ADGUARD_DNS_PORT"
    echo "WEB-порт:  $ADGUARD_WEB_PORT"
}

# Основная установка и повторная проверка.
adguard_install() {
    local expected_marker="VPS_INSTALLER_ADGUARD_VERSION=$ADGUARD_VERSION"

    echo
    echo "===== УСТАНОВКА ADGUARD HOME ====="
    echo "Версия:       $ADGUARD_VERSION"
    echo "Каталог:      $ADGUARD_DIR"
    echo "WEB:          127.0.0.1:$ADGUARD_WEB_PORT"
    echo "DNS:          AWG IPv4:$ADGUARD_DNS_PORT"
    echo "Upstream:     https://cloudflare-dns.com/dns-query"
    echo

    adguard_get_awg_ip || return 1
    adguard_check_ports || return 1

    # Не принимаем неизвестную службу, если каталог установщика отсутствует.
    if [[ ! -e "$ADGUARD_DIR" && ( -e "$ADGUARD_UNIT" || -L "$ADGUARD_UNIT" ) ]]; then
        log_error "Обнаружена служба AdGuard без подтверждённого каталога VPS Installer."
        log_error "Автоматическое изменение такой службы запрещено."
        return 1
    fi

    # Существующий каталог принимается только при точном маркере и бинарном файле.
    if [[ -e "$ADGUARD_DIR" || -L "$ADGUARD_DIR" ]]; then
        if [[ ! -d "$ADGUARD_DIR" ||
              -L "$ADGUARD_DIR" ||
              ! -f "$ADGUARD_BINARY" ||
              -L "$ADGUARD_BINARY" ||
              ! -x "$ADGUARD_BINARY" ]] ||
           ! adguard_install_marker_valid "$expected_marker"; then
            log_error "Каталог AdGuard существует, но не подтверждён VPS Installer."
            log_error "Автоматическое продолжение или перезапись запрещены."
            return 1
        fi
        log_info "Подтверждена ранее начатая установка VPS Installer."
    fi

    if ! confirm_action "Установить или продолжить установку AdGuard Home?"; then
        echo "Установка отменена."
        return 0
    fi

    adguard_download || return 1
    adguard_initial_configure || return 1
    adguard_remove_ipv6_bootstrap || return 1
    adguard_validate_config || return 1
    adguard_install_service || return 1
    adguard_verify_listeners || return 1

    source "$PROJECT_DIR/modules/nginx.sh" || return 1
    nginx_publish_panel ADGUARD "$ADGUARD_WEB_PORT" || return 1

    adguard_save_install_flag || return 1

    echo
    log_info "Установка AdGuard Home и публикация панели завершены."
    adguard_diagnostics
}

# Модуль меню.
adguard_module() {
    echo
    echo "===== МОДУЛЬ ADGUARD HOME ====="

    adguard_install
}
