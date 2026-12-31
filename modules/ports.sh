#!/bin/sh
# ==============================================================================
# Zapret2-Manager: Ports Configuration Module
# Manages NFQWS2_PORTS_TCP and NFQWS2_PORTS_UDP in UCI / OpenWrt
# ==============================================================================

[ -z "${Z2M_DIR:-}" ] && Z2M_DIR="$(cd "$(dirname "$0")/.." >/dev/null 2>&1 && pwd)"
[ -f "${Z2M_DIR}/core/config.sh" ] && . "${Z2M_DIR}/core/config.sh"
[ -f "${Z2M_DIR}/core/tui.sh" ] && . "${Z2M_DIR}/core/tui.sh"
[ -f "${Z2M_DIR}/core/zapret_service.sh" ] && . "${Z2M_DIR}/core/zapret_service.sh"

quic_owned_rule() {
    [ "$(uci -q get firewall.z2m_block_quic.name)" = Z2M-Block-QUIC ] &&
        [ "$(uci -q get firewall.z2m_block_quic.proto)" = udp ] &&
        [ "$(uci -q get firewall.z2m_block_quic.dest_port)" = 443 ] &&
        [ "$(uci -q get firewall.z2m_block_quic.src)" = lan ] &&
        [ "$(uci -q get firewall.z2m_block_quic.dest)" = wan ] &&
        [ "$(uci -q get firewall.z2m_block_quic.target)" = REJECT ]
}

quic_is_blocked() {
    command -v uci >/dev/null 2>&1 && quic_owned_rule &&
        [ "$(uci -q get firewall.z2m_block_quic.enabled)" != 0 ]
}

quic_reload() {
    /etc/init.d/firewall reload >/dev/null 2>&1
}

quic_change() (
    local section=firewall.z2m_block_quic key backup
    command -v uci >/dev/null 2>&1 || exit 1
    if uci -q get "$section" >/dev/null 2>&1; then
        quic_owned_rule || { tui_error "Правило изменено вручную. Оставляю его без изменений."; exit 1; }
    elif [ "$1" = off ]; then
        exit 0
    fi
    backup=$(mktemp "$Z2M_TMP/firewall.XXXXXX") || exit 1
    uci export firewall > "$backup" && [ -s "$backup" ] || { rm -f "$backup"; exit 1; }
    trap 'exit 1' INT TERM HUP
    trap '
        trap "" INT TERM HUP
        if uci import firewall < "$backup" && uci commit firewall && quic_reload; then
            rm -f "$backup"
        else
            tui_error "Не удалось восстановить firewall. Копия $backup"
        fi
    ' EXIT
    if [ "$1" = off ]; then
        uci delete "$section" || exit 1
    else
        uci set "$section=rule" || exit 1
        for key in name=Z2M-Block-QUIC src=lan dest=wan proto=udp dest_port=443 target=REJECT enabled=1; do
            uci set "$section.$key" || exit 1
        done
    fi
    uci commit firewall && quic_reload || exit 1
    trap - EXIT
    rm -f "$backup"
)

quic_block_enable() { z2m_with_lock quic_change on; }
quic_block_disable() { z2m_with_lock quic_change off; }

quic_block_toggle() {
    if quic_is_blocked; then
        tui_info "Отключаем блокировку QUIC..."
        if quic_block_disable; then
            tui_success "Блокировка QUIC отключена."
        else
            tui_error "Не удалось отключить блокировку QUIC в firewall."
        fi
    else
        local ans
        ans=$(tui_prompt "UDP 443 будет заблокирован для всех устройств LAN. Включить? [y/N]" "N")
        case "${ans}" in
            y|Y|yes|YES) ;;
            *)
                tui_info "Отменено."
                tui_pause
                return 0
                ;;
        esac
        tui_info "Включаем блокировку QUIC (REJECT UDP 443)..."
        if quic_block_enable; then
            tui_success "Правило Z2M для UDP 443 включено."
        else
            tui_error "Не удалось включить блокировку QUIC в firewall."
        fi
    fi
    tui_pause
}

run_ports_menu() {
    while true; do
        tui_banner
        tui_header "Настройка перехватываемых портов TCP и UDP"

        local cur_tcp cur_udp
        cur_tcp=$(zapret_get_ports_tcp)
        cur_udp=$(zapret_get_ports_udp)

        local quic_stat="${YELLOW}Правило Z2M выключено${NC}"
        if quic_is_blocked; then
            quic_stat="${GREEN}Правило Z2M включено${NC}"
        fi

        printf "  %bТекущие порты TCP:%b %b%s%b\n" "${BOLD}" "${NC}" "${CYAN}" "${cur_tcp}" "${NC}"
        printf "  %bТекущие порты UDP:%b %b%s%b\n" "${BOLD}" "${NC}" "${CYAN}" "${cur_udp}" "${NC}"
        printf "  %bБлокировка QUIC  :%b %b\n" "${BOLD}" "${NC}" "${quic_stat}"
        printf "%b  -------------------------------------------------------------------%b\n\n" "${DGRAY}" "${NC}"

        printf "  1. Установить рекомендуемые порты (Web + Discord Voice + Cloudflare)\n"
        printf "     %bTCP: %s%b\n" "${DGRAY}" "${DEFAULT_PORTS_TCP}" "${NC}"
        printf "     %bUDP: %s%b\n\n" "${DGRAY}" "${DEFAULT_PORTS_UDP}" "${NC}"

        printf "  2. Установить расширенные порты для игр и медиа (Xtreme Gaming)\n"
        printf "     %bTCP: 80,443,2053,2083,2087,2096,8443,25565,27015-27030%b\n" "${DGRAY}" "${NC}"
        printf "     %bUDP: 443,19294-19344,27015-27030,50000-65535%b\n\n" "${DGRAY}" "${NC}"

        printf "  3. Задать порты TCP вручную\n"
        printf "  4. Задать порты UDP вручную\n"
        printf "  5. Сбросить на минимальные стандартные порты (80,443 / 443)\n"
        printf "  6. Переключить блокировку QUIC (ускорение YouTube без задержек)\n"
        printf "  0. Назад в главное меню\n\n"

        local choice
        choice=$(tui_prompt "Выберите действие" "1")

        case "${choice}" in
            1)
                tui_info "Применение рекомендуемых портов..."
                if zapret_set_ports "${DEFAULT_PORTS_TCP}" "${DEFAULT_PORTS_UDP}"; then
                    tui_success "Рекомендуемые порты успешно установлены!"
                else
                    tui_error "Не удалось применить порты или перезапустить Zapret2."
                fi
                tui_pause
                ;;
            2)
                tui_info "Применение расширенных игровых портов..."
                if zapret_set_ports "80,443,2053,2083,2087,2096,8443,25565,27015-27030" "443,19294-19344,27015-27030,50000-65535"; then
                    tui_success "Расширенные игровые порты успешно установлены!"
                else
                    tui_error "Не удалось применить порты или перезапустить Zapret2."
                fi
                tui_pause
                ;;
            3)
                tui_banner
                tui_header "Ввод портов TCP"
                printf "Текущие порты TCP: %b%s%b\n\n" "${CYAN}" "${cur_tcp}" "${NC}"
                local new_tcp
                new_tcp=$(tui_prompt "Введите список портов TCP через запятую" "${cur_tcp}")
                if [ -n "${new_tcp}" ]; then
                    if zapret_set_ports "${new_tcp}" "${cur_udp}"; then
                        tui_success "Порты TCP обновлены!"
                    else
                        tui_error "Некорректный список портов или ошибка перезапуска Zapret2."
                    fi
                fi
                tui_pause
                ;;
            4)
                tui_banner
                tui_header "Ввод портов UDP"
                printf "Текущие порты UDP: %b%s%b\n\n" "${CYAN}" "${cur_udp}" "${NC}"
                local new_udp
                new_udp=$(tui_prompt "Введите список портов UDP через запятую" "${cur_udp}")
                if [ -n "${new_udp}" ]; then
                    if zapret_set_ports "${cur_tcp}" "${new_udp}"; then
                        tui_success "Порты UDP обновлены!"
                    else
                        tui_error "Некорректный список портов или ошибка перезапуска Zapret2."
                    fi
                fi
                tui_pause
                ;;
            5)
                tui_info "Сброс портов на минимальные (80,443 / 443); стратегия больше не будет их расширять..."
                if zapret_set_ports "80,443" "443"; then
                    tui_success "Порты сброшены и зафиксированы."
                else
                    tui_error "Не удалось сбросить порты."
                fi
                tui_pause
                ;;
            6)
                quic_block_toggle
                ;;
            0)
                break
                ;;
            *)
                tui_warn "Неверный пункт меню."
                sleep 1
                ;;
        esac
    done
}
