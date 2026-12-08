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
#
# The UDP port is often unknown: ProtonVPN uses 51820 in stock configs but the
# app can pick another port. "common" covers frequent VPN ports, "auto" queues
# all UDP and lets --filter-l7=wireguard pick the handshakes (CPU-heavy).
# ==============================================================================

[ -z "${Z2M_DIR:-}" ] && Z2M_DIR="$(cd "$(dirname "$0")/.." >/dev/null 2>&1 && pwd)"
[ -f "${Z2M_DIR}/core/config.sh" ] && . "${Z2M_DIR}/core/config.sh"
[ -f "${Z2M_DIR}/core/tui.sh" ] && . "${Z2M_DIR}/core/tui.sh"
[ -f "${Z2M_DIR}/core/zapret_service.sh" ] && . "${Z2M_DIR}/core/zapret_service.sh"

VPN_WG_BLOB_ALIAS="wireguard_init"
VPN_WG_ZERO_BLOB="0x00000000000000000000000000000000"
VPN_WG_COMMON_PORTS="80,443,1194,5060,51820"
VPN_WG_DEFAULT_SPEC="${VPN_WG_DEFAULT_SPEC:-common}"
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

# Build the UDP intercept list for a spec: auto, common or a single port.
vpn_wg_ports_for_spec() {
    local spec="$1" udp="$2" p
    case "${spec}" in
        auto)
            printf '%s\n' "1-65535"
            ;;
        common)
            for p in 80 443 1194 5060 51820; do
                vpn_port_covered "${p}" "${udp}" || udp="${udp:+${udp},}${p}"
            done
            printf '%s\n' "${udp}"
            ;;
        ''|*[!0-9]*)
            return 2
            ;;
        *)
            vpn_port_covered "${spec}" "${udp}" || udp="${udp:+${udp},}${spec}"
            printf '%s\n' "${udp}"
            ;;
    esac
}

vpn_wg_profile() {
    local spec="$1" mode="${2:-${VPN_WG_DEFAULT_MODE}}" filter=""
    case "${spec}" in
        auto) ;;
        common) filter="--filter-udp=${VPN_WG_COMMON_PORTS}" ;;
        ''|*[!0-9]*) return 2 ;;
        *) filter="--filter-udp=${spec}" ;;
    esac
    [ -n "${filter}" ] && filter="${filter} "
    case "${mode}" in
        real)
            printf '%s' "${filter}--filter-l7=wireguard --payload=wireguard_initiation --out-range=-n2 --lua-desync=fake:blob=${VPN_WG_BLOB_ALIAS}:repeats=11"
            ;;
        zero)
            printf '%s' "${filter}--filter-l7=wireguard --payload=wireguard_initiation,wireguard_cookie --out-range=-n2 --lua-desync=fake:blob=${VPN_WG_ZERO_BLOB}:repeats=2"
            ;;
        *)
            return 2
            ;;
    esac
}

# Append a WireGuard profile to an NFQWS2_OPT line (idempotent).
vpn_wg_add_profile() {
    local opt="$1" spec="${2:-${VPN_WG_DEFAULT_SPEC}}" mode="${3:-${VPN_WG_DEFAULT_MODE}}" profile blob
    profile=$(vpn_wg_profile "${spec}" "${mode}") || return 2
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

# Remember the UDP list before the preset changes it, so disable can restore it.
vpn_wg_ports_state_file() {
    printf '%s\n' "${ZAPRET2_DIR}/.z2m-vpn-ports"
}

vpn_wg_ports_state_save() {
    local f orig="$1" applied="$2" old
    f=$(vpn_wg_ports_state_file)
    if [ -f "${f}" ]; then
        old=$(cat "${f}" 2>/dev/null)
        [ -n "${old}" ] && orig="${old%%|*}"
    fi
    mkdir -p "${ZAPRET2_DIR}" 2>/dev/null
    printf '%s|%s\n' "${orig}" "${applied}" > "${f}" 2>/dev/null
}

vpn_wg_ports_restore() {
    local f cur state orig applied
    f=$(vpn_wg_ports_state_file)
    [ -f "${f}" ] || return 0
    state=$(cat "${f}" 2>/dev/null)
    orig="${state%%|*}"
    applied="${state#*|}"
    cur=$(zapret_get_ports_udp)
    if [ -n "${orig}" ] && [ "${cur}" = "${applied}" ]; then
        zapret_set_ports "$(zapret_get_ports_tcp)" "${orig}" || return 1
        tui_info "Вернул UDP-порты: ${orig}"
    elif [ -n "${orig}" ]; then
        tui_info "UDP-порты менялись вручную — оставляю ${cur}."
    fi
    rm -f "${f}" 2>/dev/null
    return 0
}

vpn_wg_apply() {
    local spec="${1:-${VPN_WG_DEFAULT_SPEC}}" mode="${2:-${VPN_WG_DEFAULT_MODE}}" opt new_opt cur_udp new_udp
    case "${spec}" in
        auto|common) ;;
        '') spec="${VPN_WG_DEFAULT_SPEC}" ;;
        *[!0-9]*) tui_error "Некорректный порт: ${spec}"; return 2 ;;
        *)
            if [ "${spec}" -lt 1 ] || [ "${spec}" -gt 65535 ]; then
                tui_error "Порт вне диапазона 1-65535."
                return 2
            fi
            ;;
    esac
    case "${mode}" in
        real|zero) ;;
        *) tui_error "Неизвестный режим VPN-пресета: ${mode}"; return 2 ;;
    esac

    if [ "${mode}" = "real" ] && ! vpn_wg_blob_path >/dev/null; then
        tui_warn "Реальный WireGuard-блоб не найден — использую нулевой фейк."
        mode="zero"
    fi

    cur_udp=$(zapret_get_ports_udp)
    new_udp=$(vpn_wg_ports_for_spec "${spec}" "${cur_udp}") || {
        tui_error "Не удалось собрать список UDP-портов."
        return 2
    }
    if [ "${new_udp}" != "${cur_udp}" ]; then
        tui_info "Перехват UDP: ${new_udp}"
        if ! zapret_set_ports "$(zapret_get_ports_tcp)" "${new_udp}"; then
            tui_error "Не удалось применить UDP-порты."
            return 1
        fi
        vpn_wg_ports_state_save "${cur_udp}" "${new_udp}" || tui_warn "Не удалось сохранить исходные UDP-порты."
    fi

    opt=$(zapret_get_opt)
    opt=$(vpn_wg_remove_profile "${opt}")
    new_opt=$(vpn_wg_add_profile "${opt}" "${spec}" "${mode}") || {
        tui_error "Не удалось собрать профиль."
        return 1
    }
    tui_info "Применяю WireGuard-профиль (${mode}, порт: ${spec})..."
    zapret_set_opt "${new_opt}" || return 1
    z2m_transaction_commit
    tui_success "WireGuard-профиль добавлен (${mode}, порт: ${spec})."
    return 0
}

vpn_wg_disable() {
    local opt new_opt
    opt=$(zapret_get_opt)
    new_opt=$(vpn_wg_remove_profile "${opt}")
    if [ "${new_opt}" = "${opt}" ]; then
        tui_info "WireGuard-профиль не был включён."
    fi
    if [ -z "${new_opt}" ]; then
        tui_error "После удаления не осталось ни одной стратегии — отмена."
        return 1
    fi
    vpn_wg_ports_restore || tui_warn "Не удалось вернуть исходные UDP-порты."
    # Apply even when the profile was already absent: the restored UDP list must
    # reach the service via a restart.
    zapret_set_opt "${new_opt}" || return 1
    z2m_transaction_commit
    tui_success "WireGuard-профиль удалён."
    return 0
}

vpn_wg_prompt_spec() {
    local spec
    # stdout is captured by $(vpn_wg_prompt_spec); only the chosen spec may go
    # there. Hints must go to stderr or they become part of the value.
    tui_info "Порт можно не знать:" >&2
    printf "  common — частые порты Proton/VPN: %s (по умолчанию)\n" "${VPN_WG_COMMON_PORTS}" >&2
    printf "  auto   — все UDP, WireGuard ловится по сигнатуре (тяжелее для CPU)\n" >&2
    printf "  число  — конкретный порт\n" >&2
    spec=$(tui_prompt "Порт WireGuard/UDP (common/auto/число)" "common")
    case "${spec}" in
        ''|common|auto)
            [ -n "${spec}" ] || spec="common"
            ;;
        *[!0-9]*)
            tui_error "Некорректный порт: ${spec}"
            tui_pause
            return 1
            ;;
        *)
            if [ "${spec}" -lt 1 ] || [ "${spec}" -gt 65535 ]; then
                tui_error "Порт вне диапазона 1-65535."
                tui_pause
                return 1
            fi
            ;;
    esac
    printf '%s\n' "${spec}"
}

run_vpn_menu() {
    tui_banner
    tui_header "VPN: обход блокировки WireGuard (экспериментально)"

    tui_info "Что это: перед настоящим handshake отправляется фейковый, чтобы DPI"
    tui_info "не опознал туннель по сигнатуре WireGuard."
    tui_info "Настройки VPN/сервера не меняются, сам VPN не поднимается."
    echo ""
    tui_warn "Не поможет, если провайдер блокирует IP сервера или весь протокол."
    tui_info "ProtonVPN обычно 51820/udp; точный порт можно не указывать."
    tui_info "Proton Stealth (TCP/TLS 443) — это не WireGuard UDP, пресет не поможет."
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
    printf "  3. Выключить (убрать профиль, блоб и вернуть UDP-порты)\n"
    printf "  4. Показать текущий NFQWS2_OPT\n"
    printf "  0. Назад\n\n"

    local choice
    choice=$(tui_prompt "Выберите действие" "0")
    case "${choice}" in
        1)
            local spec
            spec=$(vpn_wg_prompt_spec) || return 1
            z2m_run_guarded vpn_wg_apply "${spec}" real
            tui_pause
            ;;
        2)
            local spec
            spec=$(vpn_wg_prompt_spec) || return 1
            z2m_run_guarded vpn_wg_apply "${spec}" zero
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
