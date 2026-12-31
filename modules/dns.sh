#!/bin/sh
# ==============================================================================
# Zapret2-Manager: DNS & DoH Management Module
# DNS leak prevention and DNS-over-HTTPS configuration for OpenWrt
# ==============================================================================

[ -z "${Z2M_DIR:-}" ] && Z2M_DIR="$(cd "$(dirname "$0")/.." >/dev/null 2>&1 && pwd)"
[ -f "${Z2M_DIR}/core/config.sh" ] && . "${Z2M_DIR}/core/config.sh"
[ -f "${Z2M_DIR}/core/tui.sh" ] && . "${Z2M_DIR}/core/tui.sh"
[ -f "${Z2M_DIR}/core/probe.sh" ] && . "${Z2M_DIR}/core/probe.sh"
[ -f "${Z2M_DIR}/core/combo_builder.sh" ] && . "${Z2M_DIR}/core/combo_builder.sh"
[ -f "${Z2M_DIR}/core/zapret_service.sh" ] && . "${Z2M_DIR}/core/zapret_service.sh"

get_current_dns() {
    local dns_list=""
    if [ -f /tmp/resolv.conf.auto ]; then
        dns_list=$(grep "^nameserver" /tmp/resolv.conf.auto 2>/dev/null | awk '{print $2}' | tr '\n' ' ')
    fi
    if [ -z "${dns_list}" ] && [ -f /etc/resolv.conf ]; then
        dns_list=$(grep "^nameserver" /etc/resolv.conf 2>/dev/null | awk '{print $2}' | tr '\n' ' ')
    fi
    echo "${dns_list:-127.0.0.1}"
}

is_doh_running() {
    if pidof https-dns-proxy >/dev/null 2>&1 || pgrep https-dns-proxy >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

run_dns_menu() {
    while true; do
        tui_banner
        tui_header "Меню настройки DNS и DNS-over-HTTPS (DoH)"

        local cur_dns
        cur_dns=$(get_current_dns)
        printf "  %bТекущие DNS:%b %b%s%b\n" "${BOLD}" "${NC}" "${CYAN}" "${cur_dns}" "${NC}"

        local doh_status="${RED}Не активен${NC}"
        if is_doh_running; then
            doh_status="${GREEN}Работает (https-dns-proxy)${NC}"
        fi
        printf "  %bСтатус DoH :%b %b\n" "${BOLD}" "${NC}" "${doh_status}"

        local doh_fix_mode doh_fix_badge
        doh_fix_mode=$(doh_fix_get_mode)
        case "${doh_fix_mode}" in
            auto)
                local active_doh
                active_doh=$(combo_get_uci_doh_domains)
                doh_fix_badge="${GREEN}Включен (авто: ${active_doh:-пресеты})${NC}"
                ;;
            all)
                doh_fix_badge="${GREEN}Включен (все серверы + активный)${NC}"
                ;;
            *)
                doh_fix_badge="${YELLOW}Отключен${NC}"
                ;;
        esac
        printf "  %bФикс DoH   :%b %b\n" "${BOLD}" "${NC}" "${doh_fix_badge}"
        printf "%b  -------------------------------------------------------------------%b\n\n" "${DGRAY}" "${NC}"

        printf "  1. Проверить DNS на подмену (DNS Poisoning / заглушка РКН)\n"
        printf "  2. Настроить DNS-over-HTTPS (DoH: Google, Quad9, Xbox, Malw...)\n"
        printf "  3. Установить безопасные DNS в dnsmasq (без шифрования)\n"
        printf "  4. Отключить DoH и сбросить DNS на стандартные провайдера\n"
        printf "  5. Фикс блокировки DoH в Zapret2 (обход DPI для DoH-серверов)\n"
        printf "  0. Назад в главное меню\n\n"

        local choice
        choice=$(tui_prompt "Выберите действие" "0")

        case "${choice}" in
            1)
                _check_dns_poisoning
                ;;
            2)
                z2m_with_lock _setup_doh
                ;;
            3)
                z2m_with_lock _set_secure_dnsmasq
                ;;
            4)
                z2m_with_lock _disable_doh
                ;;
            5)
                run_doh_fix_menu
                ;;
            0)
                break
                ;;
            *)
                tui_warn "Неверный выбор"
                sleep 1
                ;;
        esac
    done
}

_check_dns_poisoning() {
    tui_banner
    tui_header "Проверка DNS на вмешательство провайдера"
    tui_info "Тестируем резолв заблокированных доменов через текущий DNS..."

    local test_domain="rutracker.org"
    local ip
    ip=$(probe_dns_resolve "${test_domain}")

    echo ""
    if [ -n "${ip}" ]; then
        printf "  Домен %s разрешен в IP: %b%s%b\n" "${test_domain}" "${CYAN}" "${ip}" "${NC}"
        if probe_is_spoofed_ip "${ip}"; then
            tui_error "ВНИМАНИЕ: Обнаружена подмена DNS провайдером (DNS Spoofing / Локальная заглушка)!"
            tui_warn "Рекомендуется включить DNS-over-HTTPS (DoH) для обхода перехвата DNS."
        else
            tui_success "DNS-ответ выглядит реальным. Прямая подмена не зафиксирована."
        fi
    else
        tui_warn "Не удалось разрешить домен ${test_domain}."
    fi
    tui_pause
}

# Replace plain upstream DNS servers while preserving domain-scoped (/domain/ip) split-DNS entries.
dns_set_dnsmasq_servers() {
    local keep_split="$1"
    shift
    local existing="" entry="" kept=""
    if [ "${keep_split}" = "1" ]; then
        if ! existing=$(uci -q get 'dhcp.@dnsmasq[0].server' 2>/dev/null); then
            uci -q get 'dhcp.@dnsmasq[0]' >/dev/null 2>&1 || return 1
        fi
        for entry in ${existing}; do
            case "${entry}" in
                /*) kept="${kept} ${entry}" ;;
            esac
        done
    fi
    if [ -n "$existing" ]; then
        uci -q delete 'dhcp.@dnsmasq[0].server' || return 1
    fi
    for entry in ${kept}; do
        uci add_list "dhcp.@dnsmasq[0].server=${entry}" || return 1
    done
    for entry in "$@"; do
        [ -n "${entry}" ] || continue
        uci add_list "dhcp.@dnsmasq[0].server=${entry}" || return 1
    done
}

# Update the primary resolver in place; otherwise use the exact new section ID.
dns_configure_doh_section() {
    local bootstrap="$1" url="$2" section
    if uci -q get 'https-dns-proxy.@https-dns-proxy[0]' >/dev/null 2>&1; then
        section='https-dns-proxy.@https-dns-proxy[0]'
    else
        section=$(uci add https-dns-proxy https-dns-proxy) || return 1
        [ -n "${section}" ] || return 1
        section="https-dns-proxy.${section}"
    fi
    DNS_DOH_SECTION="${section}"
    uci set "${section}.bootstrap_dns=${bootstrap}" &&
        uci set "${section}.resolver_url=${url}" &&
        uci set "${section}.url_prefix=${url}" &&
        uci set "${section}.listen_addr=127.0.0.1" &&
        uci set "${section}.listen_port=5053"
}

dns_service() {
    "/etc/init.d/$1" "$2" >/dev/null 2>&1
}

dns_restore() {
    local rc=0
    trap '' INT TERM HUP
    if [ -f "$backup/installing" ] && [ -x /etc/init.d/https-dns-proxy ]; then
        dns_service https-dns-proxy stop || :
        dns_service https-dns-proxy disable || rc=1
    fi
    if [ -s "$backup/https-dns-proxy" ]; then
        dns_service https-dns-proxy stop || :
        uci import https-dns-proxy < "$backup/https-dns-proxy" &&
            uci commit https-dns-proxy || rc=1
        dns_service https-dns-proxy "$boot" || rc=1
        if [ "$running" = 1 ]; then dns_service https-dns-proxy restart || rc=1; fi
    fi
    uci import dhcp < "$backup/dhcp" && uci commit dhcp &&
        dns_service dnsmasq restart || rc=1
    if [ "$rc" = 0 ]; then
        rm -r "$backup"
        tui_warn "Изменение отменено. Прежняя конфигурация DNS восстановлена."
    else
        tui_error "Восстановление DNS не завершено. Копии сохранены в $backup"
    fi
}

dns_change() (
    local mode="$1" first="${2:-}" second="${3:-}" boot=disable running=0 noresolv=1 backup
    command -v uci >/dev/null 2>&1 || exit 1
    backup=$(mktemp -d "$Z2M_TMP/dns.XXXXXX") || exit 1
    trap 'rm -r "$backup"' EXIT
    uci export dhcp > "$backup/dhcp" && [ -s "$backup/dhcp" ] || exit 1
    if [ -x /etc/init.d/https-dns-proxy ] || [ -f /etc/config/https-dns-proxy ]; then
        uci export https-dns-proxy > "$backup/https-dns-proxy" &&
            [ -s "$backup/https-dns-proxy" ] || exit 1
        is_doh_running && running=1
        dns_service https-dns-proxy enabled && boot=enable
    fi
    trap 'exit 1' INT TERM HUP
    trap dns_restore EXIT
    if [ "$mode" = doh ]; then
        if ! command -v https-dns-proxy >/dev/null 2>&1; then
            : > "$backup/installing" || exit 1
            if command -v apk >/dev/null 2>&1; then
                apk add https-dns-proxy || exit 1
            else
                opkg update && opkg install https-dns-proxy || exit 1
            fi
        fi
        dns_configure_doh_section "$first" "$second" && uci commit https-dns-proxy &&
            dns_service https-dns-proxy enable && dns_service https-dns-proxy restart || exit 1
        first=127.0.0.1#5053 second=""
    else
        if [ -s "$backup/https-dns-proxy" ]; then
            if [ "$running" = 1 ]; then dns_service https-dns-proxy stop || exit 1; fi
            dns_service https-dns-proxy disable || exit 1
        fi
        [ "$mode" != reset ] || noresolv=0
    fi
    dns_set_dnsmasq_servers 1 "$first" "$second" &&
        uci set "dhcp.@dnsmasq[0].noresolv=$noresolv" && uci commit dhcp &&
        dns_service dnsmasq restart || exit 1
    sleep 2
    if [ "$mode" = doh ]; then is_doh_running || exit 1; fi
    if command -v nslookup >/dev/null 2>&1; then
        nslookup openwrt.org 127.0.0.1 >/dev/null 2>&1 || exit 1
    fi
    if [ "$mode" = doh ] && doh_fix_is_enabled; then doh_fix_refresh || exit 1; fi
    trap - EXIT
    rm -r "$backup"
)

_setup_doh() {
    tui_banner
    tui_header "Выбор провайдера DNS-over-HTTPS (DoH)"
    printf "  %b1.%b Google DNS      %b(https://dns.google/dns-query | 8.8.8.8)%b\n" "${BOLD}" "${NC}" "${DGRAY}" "${NC}"
    printf "  %b2.%b Quad9 DNS       %b(https://dns.quad9.net/dns-query | 9.9.9.9, без цензуры)%b\n" "${BOLD}" "${NC}" "${DGRAY}" "${NC}"
    printf "  %b3.%b Xbox / Comss    %b(https://dns.comss.one/dns-query | обход гео-блоков)%b\n" "${BOLD}" "${NC}" "${DGRAY}" "${NC}"
    printf "  %b4.%b DNS.ru / Yandex %b(https://common.dot.dns.yandex.net/dns-query | быстрый RU)%b\n" "${BOLD}" "${NC}" "${DGRAY}" "${NC}"
    printf "  %b5.%b Cloudflare DNS  %b(https://cloudflare-dns.com/dns-query | 1.1.1.1)%b\n" "${BOLD}" "${NC}" "${DGRAY}" "${NC}"
    printf "  %b6.%b AdGuard DNS     %b(https://dns.adguard.com/dns-query | блокировка рекламы)%b\n" "${BOLD}" "${NC}" "${DGRAY}" "${NC}"
    printf "  %b7.%b Malw.link DNS   %b(https://dns.malw.link/dns-query | обход гео-блоков в РФ)%b\n" "${BOLD}" "${NC}" "${DGRAY}" "${NC}"
    printf "  %b8.%b Xbox-DNS.ru     %b(https://xbox-dns.ru/dns-query | консоли и гео-блоки)%b\n" "${BOLD}" "${NC}" "${DGRAY}" "${NC}"
    printf "  %b9.%b ControlD Free   %b(https://freedns.controld.com/p0 | без цензуры)%b\n" "${BOLD}" "${NC}" "${DGRAY}" "${NC}"
    printf " %b10.%b Пользовательский DoH URL\n" "${BOLD}" "${NC}"
    printf "  %b0.%b Отмена\n\n" "${BOLD}" "${NC}"

    local p_choice
    p_choice=$(tui_prompt "Выберите провайдера" "1")
    local doh_url=""
    local doh_name=""
    local bootstrap_ips=""

    case "${p_choice}" in
        1)
            doh_url="https://dns.google/dns-query"
            doh_name="Google DNS"
            bootstrap_ips="8.8.8.8,8.8.4.4"
            ;;
        2)
            doh_url="https://dns.quad9.net/dns-query"
            doh_name="Quad9 DNS"
            bootstrap_ips="9.9.9.9,149.112.112.112"
            ;;
        3)
            doh_url="https://dns.comss.one/dns-query"
            doh_name="Xbox DNS (Comss.one)"
            bootstrap_ips="95.216.208.204,188.138.8.199"
            ;;
        4)
            doh_url="https://common.dot.dns.yandex.net/dns-query"
            doh_name="DNS.ru / Yandex DNS"
            bootstrap_ips="77.88.8.8,77.88.8.1"
            ;;
        5)
            doh_url="https://cloudflare-dns.com/dns-query"
            doh_name="Cloudflare DNS"
            bootstrap_ips="1.1.1.1,1.0.0.1"
            ;;
        6)
            doh_url="https://dns.adguard.com/dns-query"
            doh_name="AdGuard DNS"
            bootstrap_ips="94.140.14.14,94.140.15.15"
            ;;
        7)
            doh_url="https://dns.malw.link/dns-query"
            doh_name="Malw.link DNS"
            bootstrap_ips="179.254.166.171,77.88.8.8"
            ;;
        8)
            doh_url="https://xbox-dns.ru/dns-query"
            doh_name="Xbox-DNS.ru"
            bootstrap_ips="111.88.96.57,77.88.8.8"
            ;;
        9)
            doh_url="https://freedns.controld.com/p0"
            doh_name="ControlD Free DNS"
            bootstrap_ips="76.76.2.0,76.76.10.0"
            ;;
        10)
            doh_url=$(tui_prompt "Введите полный DoH URL" "https://dns.google/dns-query")
            doh_name="Custom DoH"
            bootstrap_ips="8.8.8.8,1.1.1.1"
            ;;
        0)
            return
            ;;
        *)
            tui_warn "Неверный выбор"
            sleep 1
            return
            ;;
    esac

    case "${doh_url}" in
        *[[:space:]]*|http://*|'' )
            tui_error "DoH URL должен начинаться с https:// и не содержать пробелов."
            tui_pause
            return 1
            ;;
        https://*) ;;
        *)
            tui_error "DoH URL должен начинаться с https:// и не содержать пробелов."
            tui_pause
            return 1
            ;;
    esac

    if ! command -v uci >/dev/null 2>&1; then
        tui_error "UCI не найден; настройка DNS отменена."
        tui_pause
        return 1
    fi

    if dns_change doh "$bootstrap_ips" "$doh_url"; then
        tui_success "DoH ($doh_name) настроен."
    else
        tui_error "Не удалось применить DoH. Переход на обычный DNS без шифрования доступен отдельно в меню."
        tui_pause
        return 1
    fi
    tui_pause
}

_set_secure_dnsmasq() {
    tui_banner
    tui_header "Выбор безопасных DNS для dnsmasq"
    printf "  %b1.%b Google DNS      %b(8.8.8.8, 8.8.4.4)%b\n" "${BOLD}" "${NC}" "${DGRAY}" "${NC}"
    printf "  %b2.%b Quad9 DNS       %b(9.9.9.9, 149.112.112.112)%b\n" "${BOLD}" "${NC}" "${DGRAY}" "${NC}"
    printf "  %b3.%b Xbox / Comss    %b(95.216.208.204, 188.138.8.199)%b\n" "${BOLD}" "${NC}" "${DGRAY}" "${NC}"
    printf "  %b4.%b DNS.ru / Yandex %b(77.88.8.8, 77.88.8.1)%b\n" "${BOLD}" "${NC}" "${DGRAY}" "${NC}"
    printf "  %b5.%b Cloudflare DNS  %b(1.1.1.1, 1.0.0.1)%b\n" "${BOLD}" "${NC}" "${DGRAY}" "${NC}"
    printf "  %b6.%b AdGuard DNS     %b(94.140.14.14, 94.140.15.15)%b\n" "${BOLD}" "${NC}" "${DGRAY}" "${NC}"
    printf "  %b0.%b Отмена\n\n" "${BOLD}" "${NC}"

    local s_choice
    s_choice=$(tui_prompt "Выберите DNS" "1")
    local d1="8.8.8.8" d2="8.8.4.4" d_name="Google DNS"

    case "${s_choice}" in
        1) d1="8.8.8.8"; d2="8.8.4.4"; d_name="Google DNS" ;;
        2) d1="9.9.9.9"; d2="149.112.112.112"; d_name="Quad9 DNS" ;;
        3) d1="95.216.208.204"; d2="188.138.8.199"; d_name="Xbox DNS (Comss)" ;;
        4) d1="77.88.8.8"; d2="77.88.8.1"; d_name="DNS.ru / Yandex DNS" ;;
        5) d1="1.1.1.1"; d2="1.0.0.1"; d_name="Cloudflare DNS" ;;
        6) d1="94.140.14.14"; d2="94.140.15.15"; d_name="AdGuard DNS" ;;
        0) return ;;
        *) tui_warn "Неверный выбор"; sleep 1; return ;;
    esac

    if is_doh_running; then
        local stop_doh
        stop_doh=$(tui_prompt "Сейчас активен https-dns-proxy. Остановить его, чтобы dnsmasq использовал выбранные DNS? [y/N]" "N")
        case "${stop_doh}" in
            y|Y|yes|YES) ;;
            *) tui_info "Оставлено как есть."; tui_pause; return 0 ;;
        esac
    fi
    if dns_change plain "$d1" "$d2"; then
        tui_success "$d_name установлен в dnsmasq."
    else
        tui_error "Не удалось применить DNS."
        tui_pause
        return 1
    fi
    tui_pause
}

_disable_doh() {
    if dns_change reset; then
        tui_success "DNS сброшен на параметры провайдера."
    else
        tui_error "Не удалось сбросить DNS."
        tui_pause
        return 1
    fi
    tui_pause
}

doh_fix_apply() {
    local mode="${1:-auto}"
    case "${mode}" in
        auto|all) ;;
        *) return 2 ;;
    esac
    z2m_run_guarded doh_fix_apply_worker "${mode}"
}

doh_fix_previous_profile() {
    local file previous
    file=$(doh_fix_state_file)
    [ -f "$file" ] || return 0
    previous=$(sed -n '2p' "$file")
    # Legacy state files only recorded the mode.
    if [ -n "$previous" ]; then printf '%s\n' "$previous"
    else doh_fix_build_profile; fi
}

doh_fix_apply_worker() {
    local mode="${1:-auto}"
    zapret_is_installed || { tui_error "Zapret2 не установлен."; return 1; }
    local state_file domains doh_profile cur_opt new_opt
    state_file=$(doh_fix_state_file)
    mkdir -p "${ZAPRET2_DIR}" 2>/dev/null || return 1
    local previous
    previous=$(doh_fix_previous_profile) || return 1

    domains=$(doh_fix_resolve_domains "${mode}")
    doh_profile=$(doh_fix_build_profile "${mode}")
    cur_opt=$(zapret_get_opt)
    [ -n "$doh_profile" ] || return 1
    new_opt=$(combo_patch_doh_opt "$cur_opt" "$doh_profile" "$previous") || return 1
    Z2M_DIRTY=1
    printf '%s\n%s\n' "$mode" "$doh_profile" > "$state_file" || return 1
    [ -n "${new_opt}" ] || return 1

    zapret_set_opt "${new_opt}" || return 1
    z2m_transaction_commit
    tui_success "Фикс DoH применён (${mode}): ${domains}"
    return 0
}

doh_fix_remove() {
    z2m_run_guarded doh_fix_remove_worker
}

doh_fix_remove_worker() {
    zapret_is_installed || { tui_error "Zapret2 не установлен."; return 1; }
    local state_file cur_opt new_opt
    state_file=$(doh_fix_state_file)
    [ -f "$state_file" ] || return 0
    local previous
    previous=$(doh_fix_previous_profile) || return 1
    cur_opt=$(zapret_get_opt) || return 1
    new_opt=$(combo_patch_doh_opt "$cur_opt" "" "$previous") || return 1
    Z2M_DIRTY=1
    rm -f "$state_file" || return 1
    if [ -n "${new_opt}" ] && [ "${new_opt}" != "${cur_opt}" ]; then
        zapret_set_opt "${new_opt}" || return 1
    fi
    z2m_transaction_commit
    tui_success "Фикс DoH отключён."
    return 0
}

doh_fix_refresh() {
    local mode
    mode=$(doh_fix_get_mode)
    [ "${mode}" != "off" ] || return 0
    doh_fix_apply "${mode}" >/dev/null 2>&1
}

doh_fix_check_servers() {
    tui_banner
    tui_header "Проверка доступности DoH-серверов (HTTPS / TCP 443)"
    if ! probe_check_deps; then
        tui_error "Не найдены curl или wget — проверка невозможна."
        tui_pause
        return 1
    fi

    local list
    list=$(doh_fix_resolve_domains "all" | tr ',' ' ')
    local h
    for h in ${list}; do
        if probe_fast_tls "${h}" 443 3; then
            tui_success "${h}: доступен"
        else
            tui_warn "${h}: заблокирован или недоступен"
        fi
    done
    echo ""
    tui_info "Активный DoH в https-dns-proxy: $(combo_get_uci_doh_domains || echo "не настроен")"
    tui_pause
}

run_doh_fix_menu() {
    local choice
    while :; do
        tui_banner
        local mode active domains
        mode=$(doh_fix_get_mode)
        active=$(combo_get_uci_doh_domains)
        domains=$(doh_fix_resolve_domains "${mode}")
        tui_header "Фикс блокировки DoH в Zapret2"
        printf "  %bРежим фикса  :%b %s\n" "${BOLD}" "${NC}" "${mode}"
        printf "  %bАктивный DoH :%b %s\n" "${BOLD}" "${NC}" "${active:-не настроен в https-dns-proxy}"
        [ -n "${domains}" ] && printf "  %bДомены фикса :%b %s\n" "${BOLD}" "${NC}" "${domains}"
        printf "%b  -------------------------------------------------------------------%b\n\n" "${DGRAY}" "${NC}"

        printf "  1. Включить авто-фикс под текущий DoH (читает https-dns-proxy)\n"
        printf "  2. Включить фикс для всех гео-анблок и популярных DoH\n"
        printf "     %b(comss.one, xbox-dns.ru, malw.link, controld, quad9, google, cf)%b\n" "${DGRAY}" "${NC}"
        printf "  3. Проверить доступность DoH-серверов сейчас\n"
        printf "  4. Отключить фикс DoH\n"
        printf "  0. Назад\n\n"

        choice=$(tui_prompt "Выберите действие" "0")
        case "${choice}" in
            1)
                doh_fix_apply "auto" && tui_pause || tui_pause
                ;;
            2)
                doh_fix_apply "all" && tui_pause || tui_pause
                ;;
            3)
                doh_fix_check_servers
                ;;
            4)
                doh_fix_remove && tui_pause || tui_pause
                ;;
            0)
                return 0
                ;;
            *)
                tui_warn "Неверный выбор"
                sleep 1
                ;;
        esac
    done
}
