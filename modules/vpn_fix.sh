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

VPN_WG_BLOB_ALIAS="z2m_wireguard_init"
VPN_WG_LEGACY_BLOB_ALIAS="wireguard_init"
VPN_WG_ZERO_BLOB="0x00000000000000000000000000000000"
VPN_WG_COMMON_PORTS="80,443,1194,5060,51820"
VPN_WG_DEFAULT_SPEC="${VPN_WG_DEFAULT_SPEC:-common}"
VPN_WG_DEFAULT_MODE="${VPN_WG_DEFAULT_MODE:-real}"

# Installed copy first, repository copy for tests and raw updates.
vpn_wg_blob_path() {
    local f size header
    for f in "${ZAPRET2_FAKE_DIR}/wireguard_initiation.bin" \
             "${Z2M_DIR}/fake/wireguard_initiation.bin"; do
        [ -f "${f}" ] || continue
        size=$(wc -c < "${f}" 2>/dev/null | tr -d '[:space:]')
        [ "${size}" = 148 ] || continue
        header=$(od -An -N4 -tu1 "${f}" 2>/dev/null | awk '{$1=$1; print}')
        if [ "${header}" = '1 0 0 0' ]; then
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

vpn_wg_has_managed_profile() {
    case "$1" in
        *'--filter-l7=wireguard'*'--payload=wireguard_initiation'*'--out-range=-n2'*"--lua-desync=fake:blob=${VPN_WG_BLOB_ALIAS}:repeats=11"*|\
        *'--filter-l7=wireguard'*'--payload=wireguard_initiation'*'--out-range=-n2'*"--lua-desync=fake:blob=${VPN_WG_LEGACY_BLOB_ALIAS}:repeats=11"*|\
        *'--filter-l7=wireguard'*'--payload=wireguard_initiation,wireguard_cookie'*'--out-range=-n2'*"--lua-desync=fake:blob=${VPN_WG_ZERO_BLOB}:repeats=2"*)
            return 0
            ;;
    esac
    return 1
}

vpn_wg_has_base_strategy() {
    printf '%s\n' "$1" | grep -Eq '(^|[[:space:]])--filter-[^[:space:]]+'
}

# Which manager preset is currently active: real, zero or off.
vpn_wg_mode() {
    local opt
    opt=$(zapret_get_opt)
    vpn_wg_has_managed_profile "${opt}" || { printf '%s\n' off; return 0; }
    case "${opt}" in
        *"--lua-desync=fake:blob=${VPN_WG_BLOB_ALIAS}:repeats=11"*|\
        *"--lua-desync=fake:blob=${VPN_WG_LEGACY_BLOB_ALIAS}:repeats=11"*) printf '%s\n' real ;;
        *) printf '%s\n' zero ;;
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

# Insert the handshake matcher before any existing profile so a broader UDP
# rule cannot win NFQWS2's first-match selection.
vpn_wg_prepend_profile() {
    local opt="$1" profile="$2" token globals="" body="" started=0
    local IFS=' '
    set -f
    for token in ${opt}; do
        if [ "${started}" -eq 0 ]; then
            case "${token}" in --filter-*) started=1 ;; esac
        fi
        if [ "${started}" -eq 0 ]; then
            globals="${globals}${globals:+ }${token}"
        else
            body="${body}${body:+ }${token}"
        fi
    done
    set +f
    if [ -n "${body}" ]; then
        printf '%s%s%s --new %s\n' "${globals}" "${globals:+ }" "${profile}" "${body}"
    else
        printf '%s%s%s\n' "${globals}" "${globals:+ }" "${profile}"
    fi
}

# Add a WireGuard profile to an NFQWS2_OPT line (idempotent).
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
    vpn_wg_has_managed_profile "${opt}" && { printf '%s\n' "${opt}"; return 0; }
    vpn_wg_prepend_profile "${opt}" "${profile}"
}

# Drop the blob definition so disabling the preset cannot leave nfqws2 pointing
# at a file that a later package update may remove.
vpn_wg_strip_blob() {
    local opt="$1"
    if ! printf '%s\n' "${opt}" | grep -Fq -- "--lua-desync=fake:blob=${VPN_WG_BLOB_ALIAS}"; then
        opt=$(printf '%s\n' "${opt}" | sed "s|--blob=${VPN_WG_BLOB_ALIAS}:@[^ ]*||g")
    fi
    if [ "${2:-0}" = 1 ] && ! printf '%s\n' "$opt" | grep -Fq -- "--lua-desync=fake:blob=$VPN_WG_LEGACY_BLOB_ALIAS"; then
        opt=$(printf '%s\n' "${opt}" | sed "s|--blob=${VPN_WG_LEGACY_BLOB_ALIAS}:@[^ ]*||g")
    fi
    printf '%s\n' "${opt}" | tr -s ' ' | sed 's/^ //; s/ $//'
}

# Remove only manager-generated profiles; preserve user-defined WireGuard rules.
vpn_wg_remove_profile() {
    local opt="$1" without
    without=$(Z2M_OPT="${opt}" Z2M_WG_ALIAS="${VPN_WG_BLOB_ALIAS}" \
        Z2M_WG_LEGACY="${VPN_WG_LEGACY_BLOB_ALIAS}" Z2M_WG_ZERO="${VPN_WG_ZERO_BLOB}" LC_ALL=C awk '
        function is_manager(p) {
            return index(p, "--filter-l7=wireguard") &&
                index(p, "--payload=wireguard_initiation") && index(p, "--out-range=-n2") &&
                (index(p, "--lua-desync=fake:blob=" ENVIRON["Z2M_WG_ALIAS"] ":repeats=11") ||
                 index(p, "--lua-desync=fake:blob=" ENVIRON["Z2M_WG_LEGACY"] ":repeats=11") ||
                 index(p, "--lua-desync=fake:blob=" ENVIRON["Z2M_WG_ZERO"] ":repeats=2"))
        }
        BEGIN {
            count = split(ENVIRON["Z2M_OPT"], token, /[ \t]+/)
            global = current = ""
            started = profiles = 0
            for (i = 1; i <= count; i++) {
                if (token[i] == "") continue
                if (!started && token[i] !~ /^--filter-/) {
                    global = global (global == "" ? "" : " ") token[i]
                    continue
                }
                started = 1
                if (token[i] == "--new") {
                    if (current != "") profile[++profiles] = current
                    current = ""
                } else {
                    current = current (current == "" ? "" : " ") token[i]
                }
            }
            if (current != "") profile[++profiles] = current
            out = global
            kept = 0
            for (i = 1; i <= profiles; i++) {
                if (is_manager(profile[i])) continue
                if (kept++) out = out " --new " profile[i]
                else out = out (out == "" ? "" : " ") profile[i]
            }
            print out
        }')
    if [ "$without" = "$opt" ]; then
        printf '%s\n' "$opt"
    elif printf '%s\n' "$opt" | grep -Fq -- "--lua-desync=fake:blob=$VPN_WG_LEGACY_BLOB_ALIAS:repeats=11"; then
        vpn_wg_strip_blob "$without" 1
    else
        vpn_wg_strip_blob "$without"
    fi
}

# Remember the UDP list before the preset changes it, so disable can restore it.
vpn_wg_ports_state_file() {
    printf '%s\n' "${ZAPRET2_DIR}/.z2m-vpn-ports"
}

vpn_wg_ports_state_save() {
    local f orig="$1" applied="$2" manual="$3" tmp
    f=$(vpn_wg_ports_state_file)
    zapret_validate_ports "${orig}" && zapret_validate_ports "${applied}" || return 2
    case "${manual}" in 0|1) ;; *) return 2 ;; esac
    mkdir -p "${ZAPRET2_DIR}" 2>/dev/null || return 1
    tmp=$(mktemp "${f}.XXXXXX") || return 1
    if printf '%s|%s|%s\n' "${orig}" "${applied}" "${manual}" > "${tmp}" && mv -f "${tmp}" "${f}"; then
        return 0
    fi
    rm -f "${tmp}" 2>/dev/null
    return 1
}

vpn_wg_ports_restore() {
    local f cur state orig applied manual marker
    f=$(vpn_wg_ports_state_file)
    [ -f "${f}" ] || return 0
    state=$(cat "${f}" 2>/dev/null)
    orig="${state%%|*}"
    state="${state#*|}"
    applied="${state%%|*}"
    manual="${state#*|}"
    case "${manual}" in 0|1) ;; *) manual=1 ;; esac
    marker="${ZAPRET2_DIR}/.z2m-ports-manual"
    cur=$(zapret_get_ports_udp)
    [ ! -s "$marker" ] || manual=1
    if [ -n "${orig}" ] && [ "${cur}" = "${applied}" ]; then
        zapret_set_ports "$(zapret_get_ports_tcp)" "${orig}" || return 1
        tui_info "Вернул UDP-порты: ${orig}"
        if [ "${manual}" = 1 ]; then : > "${marker}" || return 1
        else rm -f "${marker}" || return 1
        fi
    elif [ -n "${orig}" ]; then
        tui_info "UDP-порты менялись вручную — оставляю ${cur}."
        : > "${marker}" || return 1
    fi
    rm -f "$f" || return 1
    return 0
}

vpn_wg_apply() {
    local spec="${1:-${VPN_WG_DEFAULT_SPEC}}" mode="${2:-${VPN_WG_DEFAULT_MODE}}" opt new_opt cur_udp new_udp state state_rest state_orig state_applied state_manual orig_udp orig_manual marker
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
        tui_error "Рабочий WireGuard-блоб не найден или повреждён (нужен 148-байтный initiation). Выберите нулевой режим отдельно или восстановите файл."
        return 1
    fi

    opt=$(vpn_wg_remove_profile "$(zapret_get_opt)")
    if ! vpn_wg_has_base_strategy "${opt}"; then
        tui_error "Сначала примените базовую стратегию Zapret2, затем добавьте к ней WireGuard."
        return 1
    fi
    cur_udp=$(zapret_get_ports_udp)
    orig_udp="${cur_udp}"
    marker="${ZAPRET2_DIR}/.z2m-ports-manual"
    orig_manual=0
    [ ! -f "${marker}" ] || orig_manual=1
    state=$(cat "$(vpn_wg_ports_state_file)" 2>/dev/null)
    if [ -n "${state}" ]; then
        state_orig="${state%%|*}"
        state_rest="${state#*|}"
        state_applied="${state_rest%%|*}"
        case "${state_rest}" in *'|'*) state_manual="${state_rest#*|}" ;; *) state_manual=1 ;; esac
        case "${state_manual}" in 0|1) orig_manual="${state_manual}" ;; *) orig_manual=1 ;; esac
        if [ "${state_orig}" != "${state}" ] && [ "${state_applied}" != "${state}" ] &&
           [ "${cur_udp}" = "${state_applied}" ]; then
            orig_udp="${state_orig}"
        else
            orig_udp="${cur_udp}"
            orig_manual=1
        fi
    fi
    [ ! -s "$marker" ] || orig_manual=1
    new_udp=$(vpn_wg_ports_for_spec "$spec" "$orig_udp") || {
        tui_error "Не удалось собрать список UDP-портов."
        return 2
    }
    if [ "${new_udp}" != "${cur_udp}" ]; then
        tui_info "Перехват UDP: ${new_udp}"
        if ! zapret_set_ports "$(zapret_get_ports_tcp)" "${new_udp}"; then
            tui_error "Не удалось применить UDP-порты."
            return 1
        fi
        if ! vpn_wg_ports_state_save "${orig_udp}" "${new_udp}" "${orig_manual}"; then
            tui_error "Не удалось сохранить UDP-порты для последующего восстановления."
            zapret_set_ports "$(zapret_get_ports_tcp)" "${cur_udp}" || tui_error "Не удалось вернуть прежний список UDP-портов."
            return 1
        fi
    fi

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
    if ! vpn_wg_has_base_strategy "${new_opt}"; then
        tui_error "После удаления не осталось базовой стратегии — сначала примените её, затем повторите отключение. Конфигурация сохранена."
        return 1
    fi
    # Apply even when the profile was already absent: the restored UDP list must
    # reach the service via a restart.
    zapret_set_opt "${new_opt}" || return 1
    vpn_wg_ports_restore || return 1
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
