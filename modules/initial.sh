#!/usr/bin/env bash

# Настройка русской локали
configure_locale() {
    echo
    echo "===== НАСТРОЙКА РУССКОЙ ЛОКАЛИ ====="

    if ! dpkg -s locales >/dev/null 2>&1; then
        echo "Пакет locales не установлен."
        if ! confirm_action "Установить пакет locales?"; then
            echo "Операция отменена."
            return 0
        fi

        if ! apt-get install -y locales; then
            log_error "Не удалось установить locales"
            return 1
        fi
    fi

    # Проверяем наличие записи в locale.gen
    if grep -Eq '^[[:space:]]*ru_RU.UTF-8[[:space:]]+UTF-8' /etc/locale.gen; then
        echo "[OK] Русская локаль уже включена в locale.gen"
    elif grep -Eq '^[#[:space:]]*ru_RU.UTF-8[[:space:]]+UTF-8' /etc/locale.gen; then
        sed -i -E \
            '/^[#[:space:]]*ru_RU\.UTF-8[[:space:]]+UTF-8/s/^#?[[:space:]]*/ru_RU.UTF-8 UTF-8/' \
            /etc/locale.gen
        echo "[OK] Запись ru_RU.UTF-8 активирована"
    else
        echo "ru_RU.UTF-8 UTF-8" >> /etc/locale.gen
        echo "[OK] Запись ru_RU.UTF-8 добавлена"
    fi

    # Генерируем локаль
    if ! locale-gen ru_RU.UTF-8; then
        log_error "Ошибка генерации русской локали"
        return 1
    fi

    # Назначаем системную локаль
    if ! update-locale LANG=ru_RU.UTF-8; then
        log_error "Не удалось назначить системную локаль"
        return 1
    fi

    log_info "Системная локаль установлена: ru_RU.UTF-8"

    echo
    echo "Текущая конфигурация:"
    cat /etc/default/locale
    echo
    echo "Новая локаль будет применена в новых сеансах."
}

# Настройка общей истории Bash и MC
configure_bash_history() {
    local bashrc="/root/.bashrc"
    local marker_start="# >>> VPS-INSTALLER: BASH HISTORY >>>"
    local marker_end="# <<< VPS-INSTALLER: BASH HISTORY <<<"
    local start_count end_count backup_file temp_file

    echo
    echo "===== ОБЩАЯ ИСТОРИЯ BASH И MC ====="

    touch "$bashrc"

    start_count=$(grep -Fxc "$marker_start" "$bashrc" || true)
    end_count=$(grep -Fxc "$marker_end" "$bashrc" || true)

    # Проверяем целостность ранее добавленного блока
    if [[ "$start_count" != "$end_count" ]] ||
       (( start_count > 1 )); then
        log_error "Обнаружены некорректные маркеры в $bashrc"
        echo "Автоматическое изменение отменено."
        return 1
    fi

    # Резервная копия перед изменением
    backup_file="$BACKUP_DIR/root-bashrc-$(date +%Y%m%d-%H%M%S).bak"
    mkdir -p "$BACKUP_DIR"
    cp -a "$bashrc" "$backup_file"

    # Временный файл создаётся рядом с .bashrc для атомарной замены
    temp_file=$(mktemp "$(dirname "$bashrc")/.bashrc.vps-installer.XXXXXX") || {
        log_error "Не удалось создать временный файл для $bashrc"
        return 1
    }

    # Удаляем только предыдущий блок установщика
    if (( start_count == 1 )); then
        if ! awk -v start="$marker_start" -v end="$marker_end" '
            $0 == start { inside=1; next }
            $0 == end   { inside=0; next }
            !inside     { print }
        ' "$bashrc" > "$temp_file"; then
            rm -f "$temp_file"
            log_error "Не удалось подготовить содержимое $bashrc"
            return 1
        fi
    else
        if ! cat "$bashrc" > "$temp_file"; then
            rm -f "$temp_file"
            log_error "Не удалось скопировать содержимое $bashrc"
            return 1
        fi
    fi

    # Добавляем актуальный блок
    if ! cat >> "$temp_file" <<'BLOCK'

# >>> VPS-INSTALLER: BASH HISTORY >>>

# Общая история команд между терминалом и MC
HISTFILE=/root/.bash_history
HISTSIZE=10000
HISTFILESIZE=20000

# Не перезаписывать историю при выходе
shopt -s histappend

# Синхронизация истории между открытыми терминалами
__vps_installer_history_sync() {
    history -a
    history -n
}

# Не добавлять обработчик повторно при повторной загрузке .bashrc
case ";${PROMPT_COMMAND:-};" in
    *";__vps_installer_history_sync;"*) ;;
    *)
        PROMPT_COMMAND="${PROMPT_COMMAND:+$PROMPT_COMMAND; }__vps_installer_history_sync"
        ;;
esac

# <<< VPS-INSTALLER: BASH HISTORY <<<
BLOCK
    then
        rm -f "$temp_file"
        log_error "Не удалось добавить блок настроек истории"
        return 1
    fi

    # Сохраняем владельца, группу, права и доступные файловые атрибуты
    if ! cp --attributes-only --preserve=all -- "$bashrc" "$temp_file"; then
        rm -f "$temp_file"
        log_error "Не удалось сохранить атрибуты $bashrc"
        return 1
    fi

    # Атомарно заменяем исходный файл
    if ! mv -f -- "$temp_file" "$bashrc"; then
        rm -f "$temp_file"
        log_error "Не удалось атомарно обновить $bashrc"
        return 1
    fi

    log_info "Настройки общей истории Bash добавлены в $bashrc"

    echo "[OK] Общая история Bash настроена."
    echo "[OK] История будет синхронизироваться между терминалами."
    echo "[OK] Настройки применятся в новых сеансах Bash."
    echo
    echo "Резервная копия: $backup_file"
}


# Установка Midnight Commander
install_midnight_commander() {
    echo
    echo "===== УСТАНОВКА MIDNIGHT COMMANDER ====="

    if dpkg-query -W -f='${Status}' mc 2>/dev/null | grep -q "install ok installed"; then
        if command -v mc >/dev/null 2>&1; then
            echo "[OK] Midnight Commander уже установлен."
            echo "Версия: $(mc --version | head -n 1)"
            return 0
        fi

        log_error "Пакет mc установлен, но команда mc не найдена."
        echo "[ERROR] Обнаружено несоответствие состояния пакета."
        echo "Автоматическая переустановка не выполняется."
        return 1
    fi

    echo "Midnight Commander не установлен."
    echo
    echo "Предварительный план установки:"
    echo "--------------------------------"

    if ! apt-get -s install mc; then
        log_error "Не удалось сформировать план установки mc"
        return 1
    fi

    echo "--------------------------------"
    echo
    if ! confirm_action "Установить Midnight Commander?"; then
        echo "Установка отменена."
        return 0
    fi

    log_info "Начата установка Midnight Commander"

    if apt-get install -y mc; then
        if command -v mc >/dev/null 2>&1; then
            log_info "Midnight Commander успешно установлен"
            echo
            echo "[OK] Midnight Commander установлен."
            mc --version | head -n 1
            return 0
        fi
    fi

    log_error "Ошибка установки Midnight Commander"
    return 1
}

# Единый реестр начальной настройки.
initial_setup_registry() {
    INITIAL_SETUP_LABELS=(
        "Настроить русскую локаль"
        "Настроить общую историю Bash и MC"
        "Установить Midnight Commander"
    )

    INITIAL_SETUP_ACTIONS=(
        configure_locale
        configure_bash_history
        install_midnight_commander
    )
}

# Пакетное выполнение начальной настройки.
# Используется как меню, так и комплексной установкой.
initial_setup_all() {
    local index
    local failed=0

    initial_setup_registry

    if [[ "${#INITIAL_SETUP_LABELS[@]}" -ne "${#INITIAL_SETUP_ACTIONS[@]}" ]]; then
        echo "[ERROR] Реестр начальной настройки повреждён: количество названий и действий не совпадает."
        return 1
    fi

    echo
    echo "===== ВЫПОЛНЕНИЕ ВСЕХ ПУНКТОВ НАЧАЛЬНОЙ НАСТРОЙКИ ====="

    for index in "${!INITIAL_SETUP_ACTIONS[@]}"; do
        echo
        echo "===== ${INITIAL_SETUP_LABELS[$index]} ====="

        if "${INITIAL_SETUP_ACTIONS[$index]}"; then
            echo "[OK] Пункт выполнен."
        else
            echo "[ERROR] Пункт завершился с ошибкой."
            failed=1
        fi
    done

    echo
    if (( failed == 0 )); then
        echo "[OK] Все пункты начальной настройки выполнены."
    else
        echo "[WARN] Начальная настройка завершена с ошибками."
    fi

    return "$failed"
}

# Меню начальной настройки.
initial_setup_module() {
    local choice
    local index
    local menu_number
    local all_number
    local matched

    initial_setup_registry

    while true; do
        echo
        echo "================================"
        echo "       НАЧАЛЬНАЯ НАСТРОЙКА"
        echo "================================"

        for index in "${!INITIAL_SETUP_LABELS[@]}"; do
            menu_number=$((index + 1))
            echo "${menu_number}. ${INITIAL_SETUP_LABELS[$index]}"
        done

        all_number=$((${#INITIAL_SETUP_ACTIONS[@]} + 1))

        echo "${all_number}. Выполнить все пункты"
        echo "0. Вернуться назад"
        echo "================================"

        read_menu_choice "Выбери действие: "
        choice="$MENU_CHOICE"

        if [[ "$choice" == "0" ]]; then
            return 0
        fi

        if [[ "$choice" == "$all_number" ]]; then
            initial_setup_all
            pause_screen
            continue
        fi

        matched=0

        for index in "${!INITIAL_SETUP_ACTIONS[@]}"; do
            menu_number=$((index + 1))

            if [[ "$choice" == "$menu_number" ]]; then
                matched=1
                "${INITIAL_SETUP_ACTIONS[$index]}"
                pause_screen
                break
            fi
        done

        if (( matched == 0 )); then
            echo "Неверный пункт меню."
        fi
    done
}
