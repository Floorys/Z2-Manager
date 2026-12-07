#!/bin/sh
# shellcheck disable=SC3043,SC2034
# ==============================================================================
# Zapret2-Manager: VPN anti-DPI preset (WireGuard)
# zapret cannot hide the VPN server's IP and cannot make a banned tunnel work.
# It can only confuse a DPI that recognises WireGuard by its handshake packet:
# nfqws2 knows the "wireguard" payload type, so a fake datagram is sent before
# the real initiation. This is exactly what the upstream example does.
# ==============================================================================

[ -z "${Z2M_DIR:-}" ] && Z2M_DIR="$(cd "$(dirname "$0")/.." >/dev/null 2>&1 && pwd)"
[ -f "${Z2M_DIR}/core/config.sh" ] && . "${Z2M_DIR}/core/config.sh"
[ -f "${Z2M_DIR}/core/tui.sh" ] && . "${Z2M_DIR}/core/tui.sh"
[ -f "${Z2M_DIR}/core/zapret_service.sh" ] && . "${Z2M_DIR}/core/zapret_service.sh"

# Upstream zapret2 recipe: zero-blob fake before the WireGuard handshake.
VPN_WG_PROFILE="--filter-l7=wireguard --payload=wireguard_initiation,wireguard_cookie --lua-desync=fake:blob=0x00000000000000000000000000000000:repeats=2"
VPN_WG_DEFAULT_PORT="${VPN_WG_DEFAULT_PORT:-51820}"

# Is the WireGuard profile already part of the current strategy?
vpn_wg_present() {
    case "$(zapret_get_opt)" in
        *"--filter-l7=wireguard"*) return 0 ;;
    esac
    return 1
}

# Is <port> covered by a comma-separated port/range list?
vpn_port_covered() {
    local port="$1" spec="$2" item a b
    [ -n "${spec}" ] || return 1
    for item in $(printf '%s' "${spec}" | tr ',' ' '); do
        case "${item}" in
            *-*)
                a="${item%-*}"
                b="${item#*-}"
                case "${a}${b}" in *[!0-9]*) continue ;; esac
                [ "${port}" -ge "${a}" ] 2>/dev/null && [ "${port}" -le "${b}" ] 2>/dev/null && return 0
                ;;
            *)
                [ "${item}" = "${port}" ] && return 0
                ;;
        esac
    done
    return 1
}

# Append the WireGuard profile to an NFQWS2_OPT line (idempotent).
vpn_wg_add_profile() {
    local opt="$1"
    case " ${opt} " in
        *" --filter-l7=wireguard "*) printf '%s\n' "${opt}" ;;
        *) printf '%s --new %s\n' "${opt}" "${VPN_WG_PROFILE}" ;;
    esac
}

# Remove every profile that carries the WireGuard filter.
vpn_wg_remove_profile() {
    local opt="$1"
    Z2M_OPT="${opt}" LC_ALL=C awk 'BEGIN {
        rest = ENVIRON["Z2M_OPT"]
        n = 0
        while (length(rest) > 0) {
            idx = index(rest, " --new ")
            if (idx > 0) { seg = substr(rest, 1, idx - 1); rest = substr(rest, idx + 7) }
            else { seg = rest; rest = "" }
            if (seg ~ /--filter-l7=wireguard/) continue
            segs[++n] = seg
        }
        out = (n > 0 ? segs[1] : "")
        for (i = 2; i <= n; i++) out = out " --new " segs[i]
        print out
        exit
    }'
}

vpn_wg_enable_port() {
    local port="$1" udp
    udp=$(zapret_get_ports_udp)
    if vpn_port_covered "${port}" "${udp}"; then
        return 0
    fi
    zapret_set_ports "$(zapret_get_ports_tcp)" "${udp},${port}"
}

vpn_wg_apply() {
    local port="${1:-${VPN_WG_DEFAULT_PORT}}" opt new_opt
    tui_info "Добавляю порт ${port}/udp в перехват..."
    if ! vpn_wg_enable_port "${port}"; then
        tui_error "Не удалось добавить порт ${port}/udp в перехватываемые."
        return 1
    fi
    opt=$(zapret_get_opt)
    new_opt=$(vpn_wg_add_profile "${opt}")
    tui_info "Применяю WireGuard-профиль..."
    zapret_set_opt "${new_opt}" || return 1
    z2m_transaction_commit
    tui_success "WireGuard-профиль добавлен (порт ${port}/udp)."
    return 0
}

vpn_wg_disable() {
    local opt new_opt
    opt=$(zapret_get_opt)
    new_opt=$(vpn_wg_remove_profile "${opt}")
    if [ "${new_opt}" = "${opt}" ]; then
        tui_info "WireGuard-профиль не был включён."
        return 0
    fi
    if [ -z "${new_opt}" ]; then
        tui_error "После удаления не осталось ни одной стратегии — отмена."
        return 1
    fi
    zapret_set_opt "${new_opt}" || return 1
    z2m_transaction_commit
    tui_success "WireGuard-профиль удалён. Порт в перехвате оставлен."
    return 0
}

run_vpn_menu() {
    tui_banner
    tui_header "VPN: обход блокировки WireGuard (экспериментально)"

    tui_info "Что это: перед первым пакетом WireGuard (handshake) отправляется"
    tui_info "фейковый датаграм, чтобы DPI не опознал туннель по сигнатуре."
    tui_info "Настройки VPN/сервера не меняются, сам VPN не поднимается."
    echo ""
    tui_warn "Не поможет, если провайдер блокирует IP сервера или весь протокол."
    tui_info "OpenVPN поверх TCP 443 обычно уже покрыт обычной TLS-стратегией."
    echo ""

    if vpn_wg_present; then
        tui_success "Сейчас: WireGuard-профиль включён."
    else
        tui_info "Сейчас: WireGuard-профиль выключен."
    fi
    echo ""
    printf "  1. Включить (добавить профиль и порт в перехват)\n"
    printf "  2. Выключить (убрать профиль)\n"
    printf "  3. Показать текущий NFQWS2_OPT\n"
    printf "  0. Назад\n\n"

    local choice
    choice=$(tui_prompt "Выберите действие" "0")
    case "${choice}" in
        1)
            local port
            port=$(tui_prompt "Порт WireGuard/UDP" "${VPN_WG_DEFAULT_PORT}")
            case "${port}" in
                ''|*[!0-9]*) tui_error "Некорректный порт: ${port}"; tui_pause; return 1 ;;
            esac
            if [ "${port}" -lt 1 ] || [ "${port}" -gt 65535 ]; then
                tui_error "Порт вне диапазона 1-65535."
                tui_pause
                return 1
            fi
            z2m_run_guarded vpn_wg_apply "${port}"
            tui_pause
            ;;
        2)
            z2m_run_guarded vpn_wg_disable
            tui_pause
            ;;
        3)
            echo ""
            zapret_get_opt
            echo ""
            tui_pause
            ;;
        *)
            return 0
            ;;
    esac
}
