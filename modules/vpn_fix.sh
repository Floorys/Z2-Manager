#!/bin/sh
# shellcheck disable=SC3043,SC2034
# ==============================================================================
# Zapret2-Manager: VPN anti-DPI presets (WireGuard)
# EXPERIMENTAL: solo-tested, not validated across ISPs or router models.
# zapret cannot hide the VPN server's IP and cannot make a banned tunnel work.
# It can only confuse a DPI that recognises WireGuard by its handshake packet.
#
# The upstream zapret2 readme sends a 16-byte zero blob. A signature-based DPI
# checks the 148-byte handshake initiation (type 1, reserved 0), so a short zero
# datagram does not look like WireGuard at all. The "real" preset uses the
# upstream capture files/fake/wireguard_initiation.bin and the repeats/cutoff
# from the working community recipe. The "zero" preset keeps the readme example
# for DPI boxes that only need the flow to be marked early.
# ==============================================================================

[ -z "${Z2M_DIR:-}" ] && Z2M_DIR="$(cd "$(dirname "$0")/.." >/dev/null 2>&1 && pwd)"
[ -f "${Z2M_DIR}/core/config.sh" ] && . "${Z2M_DIR}/core/config.sh"
[ -f "${Z2M_DIR}/core/tui.sh" ] && . "${Z2M_DIR}/core/tui.sh"
[ -f "${Z2M_DIR}/core/zapret_service.sh" ] && . "${Z2M_DIR}/core/zapret_service.sh"

VPN_WG_BLOB_ALIAS="wireguard_init"
VPN_WG_ZERO_BLOB="0x00000000000000000000000000000000"
VPN_WG_DEFAULT_PORT="${VPN_WG_DEFAULT_PORT:-51820}"
VPN_WG_DEFAULT_MODE="${VPN_WG_DEFAULT_MODE:-real}"

# Installed copy first, repository copy for tests and raw updates.
vpn_wg_blob_path() {
    local f
    for f in "${ZAPRET2_FAKE_DIR}/wireguard_initiation.bin" \
             "${Z2M_DIR}/fake/wireguard_initiation.bin"; do
        if [ -f "${f}" ]; then
            printf '%s\n' "${f}"
            return 0
        fi
    done
    return 1
}

vpn_wg_blob_arg() {
    local f
    f=$(vpn_wg_blob_path) || return 1
    printf '%s' "--blob=${VPN_WG_BLOB_ALIAS}:@${f}"
}

# Which preset is currently active: real, zero or off.
vpn_wg_mode() {
    case "$(zapret_get_opt)" in
        *"--blob=${VPN_WG_BLOB_ALIAS}:@"*) printf '%s\n' "real" ;;
        *"--filter-l7=wireguard"*) printf '%s\n' "zero" ;;
        *) printf '%s\n' "off" ;;
    esac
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

vpn_wg_profile() {
    local port="$1" mode="${2:-${VPN_WG_DEFAULT_MODE}}"
    case "${mode}" in
        real)
            printf '%s' "--filter-udp=${port} --filter-l7=wireguard --payload=wireguard_initiation --out-range=-n2 --lua-desync=fake:blob=${VPN_WG_BLOB_ALIAS}:repeats=11"
            ;;
        zero)
            printf '%s' "--filter-udp=${port} --filter-l7=wireguard --payload=wireguard_initiation,wireguard_cookie --out-range=-n2 --lua-desync=fake:blob=${VPN_WG_ZERO_BLOB}:repeats=2"
            ;;
        *)
            return 2
            ;;
    esac
}

# Append a WireGuard profile to an NFQWS2_OPT line (idempotent).
vpn_wg_add_profile() {
    local opt="$1" port="${2:-${VPN_WG_DEFAULT_PORT}}" mode="${3:-${VPN_WG_DEFAULT_MODE}}" profile blob
    profile=$(vpn_wg_profile "${port}" "${mode}") || return 2
    if [ "${mode}" = "real" ]; then
        blob=$(vpn_wg_blob_arg) || return 1
        case " ${opt} " in
            *" --blob=${VPN_WG_BLOB_ALIAS}:@"*) ;;
            *) opt="${blob}${opt:+ ${opt}}" ;;
        esac
    fi
    case " ${opt} " in
        *" --filter-l7=wireguard "*) printf '%s\n' "${opt}" ;;
        *)
            if [ -n "${opt}" ]; then
                printf '%s --new %s\n' "${opt}" "${profile}"
            else
                printf '%s\n' "${profile}"
            fi
            ;;
    esac
}

# Drop the blob definition so disabling the preset cannot leave nfqws2 pointing
# at a file that a later package update may remove.
vpn_wg_strip_blob() {
    printf '%s\n' "$1" | sed 's/--blob=wireguard_init:@[^ ]*//g' | tr -s ' ' | sed 's/^ //; s/ $//'
}

# Remove every profile that carries the WireGuard filter.
vpn_wg_remove_profile() {
    local opt="$1" without
    without=$(Z2M_OPT="${opt}" LC_ALL=C awk 'BEGIN {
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
    }')
    vpn_wg_strip_blob "${without}"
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
    local port="${1:-${VPN_WG_DEFAULT_PORT}}" mode="${2:-${VPN_WG_DEFAULT_MODE}}" opt new_opt
    case "${port}" in
        ''|*[!0-9]*) tui_error "Некорректный порт: ${port}"; return 2 ;;
    esac
    if [ "${port}" -lt 1 ] || [ "${port}" -gt 65535 ]; then
        tui_error "Порт вне диапазона 1-65535."
        return 2
    fi
    case "${mode}" in
        real|zero) ;;
        *) tui_error "Неизвестный режим VPN-пресета: ${mode}"; return 2 ;;
    esac

    if [ "${mode}" = "real" ] && ! vpn_wg_blob_path >/dev/null; then
        tui_warn "Реальный WireGuard-блоб не найден — использую нулевой фейк."
        mode="zero"
    fi

    tui_info "Добавляю порт ${port}/udp в перехват..."
    if ! vpn_wg_enable_port "${port}"; then
        tui_error "Не удалось добавить порт ${port}/udp в перехватываемые."
        return 1
    fi
    opt=$(zapret_get_opt)
    opt=$(vpn_wg_remove_profile "${opt}")
    new_opt=$(vpn_wg_add_profile "${opt}" "${port}" "${mode}") || {
        tui_error "Не удалось собрать профиль."
        return 1
    }
    tui_info "Применяю WireGuard-профиль (${mode})..."
    zapret_set_opt "${new_opt}" || return 1
    z2m_transaction_commit
    tui_success "WireGuard-профиль добавлен (порт ${port}/udp, режим ${mode})."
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

vpn_wg_prompt_port() {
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
    printf '%s\n' "${port}"
}

run_vpn_menu() {
    tui_banner
    tui_header "VPN: обход блокировки WireGuard (экспериментально)"

    tui_info "Что это: перед настоящим handshake отправляется фейковый, чтобы DPI"
    tui_info "не опознал туннель по сигнатуре WireGuard."
    tui_info "Настройки VPN/сервера не меняются, сам VPN не поднимается."
    echo ""
    tui_warn "Не поможет, если провайдер блокирует IP сервера или весь протокол."
    tui_info "OpenVPN поверх TCP 443 обычно уже покрыт обычной TLS-стратегией."
    echo ""

    case "$(vpn_wg_mode)" in
        real) tui_success "Сейчас: реальный handshake-фейк (рекомендуется)." ;;
        zero) tui_info "Сейчас: нулевой фейк (пример из readme zapret2)." ;;
        *) tui_info "Сейчас: WireGuard-профиль выключен." ;;
    esac
    echo ""
    printf "  1. Включить: реальный handshake-фейк (рекомендуется)\n"
    printf "     %b148-байтный initiation, repeats=11, только первые 2 пакета%b\n" "${DGRAY}" "${NC}"
    printf "  2. Включить: нулевой фейк (пример из readme zapret2)\n"
    printf "  3. Выключить (убрать профиль и блоб)\n"
    printf "  4. Показать текущий NFQWS2_OPT\n"
    printf "  0. Назад\n\n"

    local choice
    choice=$(tui_prompt "Выберите действие" "0")
    case "${choice}" in
        1)
            local port
            port=$(vpn_wg_prompt_port) || return 1
            z2m_run_guarded vpn_wg_apply "${port}" real
            tui_pause
            ;;
        2)
            local port
            port=$(vpn_wg_prompt_port) || return 1
            z2m_run_guarded vpn_wg_apply "${port}" zero
            tui_pause
            ;;
        3)
            z2m_run_guarded vpn_wg_disable
            tui_pause
            ;;
        4)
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
