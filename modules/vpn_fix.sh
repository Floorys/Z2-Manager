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
# from a community recipe. The "zero" preset keeps the readme example
# for DPI boxes that only need the flow to be marked early.
#
# В common входят UDP-порты Proton VPN и порты из прежних версий менеджера.
# В режиме auto через nfqws2 проходит весь UDP-трафик, что повышает нагрузку на процессор.
# ==============================================================================

[ -z "${Z2M_DIR:-}" ] && Z2M_DIR="$(cd "$(dirname "$0")/.." >/dev/null 2>&1 && pwd)"
[ -f "${Z2M_DIR}/core/config.sh" ] && . "${Z2M_DIR}/core/config.sh"
[ -f "${Z2M_DIR}/core/tui.sh" ] && . "${Z2M_DIR}/core/tui.sh"
[ -f "${Z2M_DIR}/core/zapret_service.sh" ] && . "${Z2M_DIR}/core/zapret_service.sh"

VPN_WG_BLOB_ALIAS="z2m_wireguard_init"
VPN_WG_QUIC_ALIAS="z2m_wireguard_quic"
VPN_WG_LEGACY_BLOB_ALIAS="wireguard_init"
VPN_WG_ZERO_BLOB="0x00000000000000000000000000000000"
VPN_WG_COMMON_PORTS="80,88,443,500,1194,1224,4500,5060,51820"
VPN_WG_DEFAULT_SPEC="${VPN_WG_DEFAULT_SPEC:-common}"
VPN_WG_DEFAULT_MODE="${VPN_WG_DEFAULT_MODE:-real}"

# Installed copy first, repository copy for tests and raw updates.
vpn_wg_blob_path() {
    local f size tool name bytes header len
    case "${1:-real}" in
        real) name=wireguard_initiation.bin; bytes=148; header='\0001\0000\0000\0000'; len=4 ;;
        # У этого образца QUIC Initial заголовок начинается с C3 00 00 00 01.
        quic) name=flowseal_quic_initial_www_google_com.bin; bytes=1200; header='\0303\0000\0000\0000\0001'; len=5 ;;
        *) return 2 ;;
    esac
    for tool in wc cmp; do
        command -v "$tool" >/dev/null 2>&1 || {
            tui_error "Для проверки файла WireGuard нужна команда $tool."
            return 1
        }
    done
    for f in "${ZAPRET2_FAKE_DIR}/$name" "${Z2M_DIR}/fake/$name"; do
        [ -f "$f" ] && [ -r "$f" ] || continue
        size=$(wc -c < "$f") || continue
        [ "$size" -eq "$bytes" ] || continue
        # В OpenWrt по умолчанию нет od. Передаём нулевые байты напрямую в cmp.
        if printf '%b' "$header" | cmp -s -n "$len" - "$f"; then
            printf '%s\n' "${f}"
            return 0
        fi
    done
    tui_error "Нужен исправный $name ($bytes байт). Проверьте $ZAPRET2_FAKE_DIR и $Z2M_DIR/fake."
    return 1
}

vpn_wg_has_base_strategy() {
    printf '%s\n' "$1" | grep -Eq '(^|[[:space:]])--filter-[^[:space:]]+'
}

vpn_wg_mode() {
    vpn_wg_scan_profiles "${1-$(zapret_get_opt)}" mode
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
            for p in $(printf '%s' "$VPN_WG_COMMON_PORTS" | tr ',' ' '); do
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
        quic)
            # В zapret cutoff=n2 исключает второй пакет, в zapret2 граница -n1 включительна.
            printf '%s' "${filter}--filter-l7=wireguard --payload=wireguard_initiation --out-range=-n1 --lua-desync=fake:blob=${VPN_WG_QUIC_ALIAS}:repeats=4"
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
    local opt="$1" profile="$2" globals
    # current_strategy_label сравнивает строку целиком, включая двойные пробелы.
    case "$opt" in
        --filter-*) printf '%s --new %s\n' "$profile" "$opt" ;;
        *" --filter-"*)
            globals=${opt%% --filter-*}
            printf '%s %s --new %s\n' "$globals" "$profile" "${opt#"$globals "}"
            ;;
        *) printf '%s%s%s\n' "$opt" "${opt:+ }" "$profile" ;;
    esac
}

# Add a WireGuard profile to an NFQWS2_OPT line (idempotent).
vpn_wg_add_profile() {
    local opt="$1" spec="${2:-${VPN_WG_DEFAULT_SPEC}}" mode="${3:-${VPN_WG_DEFAULT_MODE}}" profile file alias
    profile=$(vpn_wg_profile "${spec}" "${mode}") || return 2
    [ "$(vpn_wg_mode "$opt")" = off ] || { printf '%s\n' "$opt"; return 0; }
    if [ "$mode" != zero ]; then
        alias="$VPN_WG_BLOB_ALIAS"
        [ "$mode" != quic ] || alias="$VPN_WG_QUIC_ALIAS"
        file=$(vpn_wg_blob_path "$mode") || return 1
        case " ${opt} " in
            *" --blob=$alias:@$file "*) ;;
            *" --blob=$alias:"*) tui_error "Имя $alias уже занято в текущей стратегии."; return 1 ;;
            *) opt="--blob=$alias:@$file${opt:+ ${opt}}" ;;
        esac
    fi
    vpn_wg_prepend_profile "${opt}" "${profile}"
}

vpn_wg_remove_profile() {
    vpn_wg_scan_profiles "$1" remove
}

# Меню и удаление должны распознавать одни и те же профили в границах --new.
vpn_wg_scan_profiles() {
    Z2M_OPT="$1" Z2M_WG_ALIAS="$VPN_WG_BLOB_ALIAS" Z2M_WG_QUIC="$VPN_WG_QUIC_ALIAS" \
        Z2M_WG_LEGACY="$VPN_WG_LEGACY_BLOB_ALIAS" Z2M_WG_ZERO="$VPN_WG_ZERO_BLOB" LC_ALL=C awk -v action="$2" '
        function managed(p, name, range, repeats) {
            return index(p, " --filter-l7=wireguard ") && index(p, " --payload=wireguard_initiation") &&
                index(p, " --out-range=-n" range " ") &&
                index(p, " --lua-desync=fake:blob=" name ":repeats=" repeats " ")
        }
        BEGIN {
            real = ENVIRON["Z2M_WG_ALIAS"]
            legacy = ENVIRON["Z2M_WG_LEGACY"]
            quic = ENVIRON["Z2M_WG_QUIC"]
            zero = ENVIRON["Z2M_WG_ZERO"]
            opt = ENVIRON["Z2M_OPT"]
            start = match(opt, /(^|[ \t])--filter-/)
            global = start > 1 ? substr(opt, 1, start - 1) : ""
            body = substr(opt, length(global) + 1)
            sub(/^[ \t]/, "", body)
            profiles = split(body, profile, /[ \t]--new[ \t]/)
            mode = "off"
            out = ""
            for (i = 1; i <= profiles; i++) {
                p = " " profile[i] " "
                gsub(/\t/, " ", p)
                if (managed(p, quic, 1, 4)) { mode = "quic"; drop[quic] = 1 }
                else if (managed(p, real, 2, 11)) { mode = "real"; drop[real] = 1 }
                else if (managed(p, legacy, 2, 11)) { mode = "real"; drop[legacy] = 1 }
                else if (managed(p, zero, 2, 2)) mode = "zero"
                else out = out (out == "" ? "" : " --new ") profile[i]
            }
            if (action == "mode") { print mode; exit }
            if (mode == "off") { print ENVIRON["Z2M_OPT"]; exit }
            for (name in drop)
                if (!index(out, ":blob=" name))
                    gsub("--blob=" name ":@[^ ]+ *", "", global)
            print global (global != "" && out != "" ? " " : "") out
        }'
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
        real|zero|quic) ;;
        *) tui_error "Неизвестный режим VPN-пресета: ${mode}"; return 2 ;;
    esac

    opt=$(vpn_wg_remove_profile "$(zapret_get_opt)")
    if ! vpn_wg_has_base_strategy "${opt}"; then
        tui_error "Сначала примените базовую стратегию Zapret2, затем добавьте к ней WireGuard."
        return 1
    fi
    new_opt=$(vpn_wg_add_profile "$opt" "$spec" "$mode") || return 1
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
    printf "  common — частые UDP-порты, включая Proton VPN (%s)\n" "$VPN_WG_COMMON_PORTS" >&2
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

    tui_info "Профиль добавляет ложные пакеты в начале соединения WireGuard UDP."
    tui_info "В Proton VPN выберите WireGuard UDP и переподключитесь после применения."
    tui_info "Если порт сервера известен, укажите его. Иначе начните с common."
    if command -v quic_is_blocked >/dev/null 2>&1 && quic_is_blocked; then
        tui_warn "Блок QUIC в меню 5 запрещает UDP 443 из LAN, включая WireGuard на этом порту."
    fi
    echo ""

    case "$(vpn_wg_mode)" in
        real) tui_success "Сейчас: реальный handshake-фейк (рекомендуется)." ;;
        zero) tui_info "Сейчас: нулевой фейк (пример из readme zapret2)." ;;
        quic) tui_success "Сейчас: QUIC-фейк перед первым пакетом WireGuard UDP." ;;
        *) tui_info "Сейчас: WireGuard-профиль выключен." ;;
    esac
    echo ""
    printf "  1. Включить: реальный handshake-фейк (рекомендуется)\n"
    printf "     %b148-байтный initiation, repeats=11, только первые 2 пакета%b\n" "${DGRAY}" "${NC}"
    printf "  2. Включить: нулевой фейк (пример из readme zapret2)\n"
    printf "  3. Выключить (убрать профиль, блоб и вернуть UDP-порты)\n"
    printf "  4. Показать текущий NFQWS2_OPT\n"
    printf "  5. Включить: QUIC-фейк перед первым пакетом WireGuard UDP (4 повтора)\n"
    printf "  0. Назад\n\n"

    local choice spec mode rc
    choice=$(tui_prompt "Выберите действие" "0")
    case "${choice}" in
        1|2|5)
            mode=real
            [ "$choice" != 2 ] || mode=zero
            [ "$choice" != 5 ] || mode=quic
            spec=$(vpn_wg_prompt_spec) || return 1
            z2m_run_guarded vpn_wg_apply "$spec" "$mode"
            ;;
        3)
            z2m_run_guarded vpn_wg_disable
            ;;
        4)
            echo ""
            zapret_get_opt
            ;;
        *)
            return 0
            ;;
    esac
    rc=$?
    tui_pause
    return "$rc"
}
