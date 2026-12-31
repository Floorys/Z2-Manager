#!/bin/sh
# Flowseal 2.0 helpers: YouTube WS blocks, option composition and GameFilter state.
# shellcheck disable=SC3043

[ -z "${Z2M_DIR:-}" ] && Z2M_DIR="$(cd "$(dirname "$0")/.." >/dev/null 2>&1 && pwd)"
[ -f "${Z2M_DIR}/core/config.sh" ] && . "${Z2M_DIR}/core/config.sh"
[ -f "${Z2M_DIR}/strategies/flowseal.sh" ] && . "${Z2M_DIR}/strategies/flowseal.sh"

flowseal_ws_mode_label() {
    case "${1:-}" in
        off) echo "Без WS" ;;
        ws-fake) echo "WS fake + disorder" ;;
        ws-disorder) echo "WS disorder" ;;
        ws-disorder2) echo "WS disorder2" ;;
        *) return 1 ;;
    esac
}

flowseal_ws_profile_raw() {
    local actions
    case "${1:-ws-disorder}" in
        ws-fake)
            actions="--lua-desync=fake:blob=gz:tcp_seq=-10000:tcp_ack=-66000:ip_id=zero:repeats=5 --lua-desync=multidisorder:pos=1,midsld:ip_id=zero"
            ;;
        ws-disorder)
            actions="--lua-desync=multidisorder:pos=1,midsld-1:ip_id=zero"
            ;;
        ws-disorder2)
            actions="--lua-desync=multidisorder:pos=1,sld+2,midsld+2,endhost-3:ip_id=zero"
            ;;
        *)
            return 1
            ;;
    esac
    printf '%s' "--filter-tcp=443 --hostlist-domains=googlevideo.com --payload=all --in-range=-s1 --lua-desync=wssize_first_retry --lua-desync=wssize_compensate --in-range=x --lua-desync=wssize:wsize=1:scale=1 --payload=tls_client_hello ${actions}"
}

flowseal_ws_globals_raw() {
    printf '%s' '--ipcache-hostname=1 --lua-init=@%LUA%/flowseal-wssize-compensate.lua --lua-init=@%LUA%/flowseal-wssize-retry.lua'
    [ "${1:-ws-disorder}" = "ws-fake" ] && printf ' %s' '--blob=gz:0x00000000'
    return 0
}

flowseal_ws_profile() {
    flowseal_expand_paths "$(flowseal_ws_profile_raw "${1:-ws-disorder}")"
}

flowseal_ws_globals() {
    flowseal_expand_paths "$(flowseal_ws_globals_raw "${1:-ws-disorder}")"
}

flowseal_with_ws() {
    local base="$1" mode="$2" profile globals
    [ "$mode" != off ] || { printf '%s\n' "$base"; return 0; }
    profile=$(flowseal_ws_profile "$mode") || return 1
    globals=$(flowseal_ws_globals "$mode") || return 1
    flowseal_compose_opt "$base" "$globals" "$profile"
}

flowseal_opt_uses_ws_keepalive() {
    case "${1:-}" in
        *'--lua-desync=wssize_first_retry'*) return 0 ;;
    esac
    return 1
}

# Flowseal's WS block needs full TCP capture on 443; other strategies can clear
# the keepalive that an earlier WS test may have set.
flowseal_keepalive_for_opt() {
    if flowseal_opt_uses_ws_keepalive "${1:-}"; then
        echo 443
    else
        echo ""
    fi
}

# Put a profile block before the base profiles. NFQWS2 uses the first matching
# profile, so this is required for YouTube WS even though it is conceptually an
# "additional block at the end" of the config builder.
flowseal_compose_opt() {
    local base="$1" extra_globals="${2:-}" prepend_profiles="${3:-}"
    local token globals="" body="" seen_profile=0 blob_alias

    [ -n "${base}" ] || return 1
    local IFS=' '
    set -f
    for token in ${base}; do
        if [ "${seen_profile}" -eq 0 ]; then
            case "${token}" in
                --filter-*) seen_profile=1 ;;
            esac
        fi
        if [ "${seen_profile}" -eq 0 ]; then
            globals="${globals} ${token}"
        else
            body="${body} ${token}"
        fi
    done
    if [ "${seen_profile}" -ne 1 ]; then
        set +f
        return 1
    fi
    for token in ${extra_globals}; do
        case "${token}" in
            --blob=*:*)
                blob_alias="${token#--blob=}"
                blob_alias="${blob_alias%%:*}"
                case " ${globals} " in
                    *" --blob=${blob_alias}:"*) continue ;;
                esac
                ;;
        esac
        case " ${globals} " in
            *" ${token} "*) continue ;;
        esac
        globals="${globals} ${token}"
    done
    set +f

    if [ -n "${prepend_profiles}" ]; then
        printf '%s' "${globals# } ${prepend_profiles} --new ${body# }"
    else
        printf '%s' "${globals# } ${body# }"
    fi
}

flowseal_gamefilter_state_file() {
    echo "${ZAPRET2_DIR}/.z2m-flowseal-gamefilter"
}

flowseal_gamefilter_mode() {
    local file data mode
    file=$(flowseal_gamefilter_state_file)
    if [ -f "${file}" ]; then
        data=$(tr -d '\r\n' < "${file}" 2>/dev/null)
        mode="${data%%|*}"
        case "${mode}" in
            off|tcp|udp|all) echo "${mode}"; return 0 ;;
        esac
    fi
    echo off
}

flowseal_gamefilter_state_field() {
    local file
    file=$(flowseal_gamefilter_state_file)
    [ -f "${file}" ] && cut -d'|' -f"$1" "${file}" 2>/dev/null
}

flowseal_ws_ready() {
    [ -f "${Z2M_DIR}/lua/flowseal-wssize-compensate.lua" ] &&
    [ -f "${Z2M_DIR}/lua/flowseal-wssize-retry.lua" ] &&
    grep -q '^function wssize_compensate' "${Z2M_DIR}/lua/flowseal-wssize-compensate.lua" &&
    grep -q '^function wssize_first_retry' "${Z2M_DIR}/lua/flowseal-wssize-retry.lua"
}

flowseal_opt_has_gamefilter() {
    case "${1:-}" in
        *"--ipset=${ZAPRET2_IPSET_DIR}/zapret-ipflowseal-all.txt"*) return 0 ;;
    esac
    return 1
}

flowseal_patch_gamefilter_opt() {
    local opt="$1" mode="$2" tcp=12 udp=12 pending="" token out="" found=0 proto range
    case "${mode}" in
        off) ;;
        tcp) tcp=1024-65535 ;;
        udp) udp=1024-65535 ;;
        all) tcp=1024-65535; udp=1024-65535 ;;
        *) return 2 ;;
    esac
    local IFS=' '
    set -f
    for token in ${opt}; do
        if [ -n "${pending}" ]; then
            case "${token}" in
                "--ipset=${ZAPRET2_IPSET_DIR}/zapret-ipflowseal-all.txt")
                    case "${pending}" in
                        --filter-tcp=*) proto=tcp; range="${tcp}" ;;
                        --filter-udp=*) proto=udp; range="${udp}" ;;
                    esac
                    out="${out} --filter-${proto}=${range}"
                    found=1
                    pending=""
                    ;;
                *) out="${out} ${pending}"; pending="" ;;
            esac
        fi
        case "${token}" in
            # У IP Quic и IP TLS тот же ipset, свои порты они сохраняют.
            --filter-tcp=12|--filter-udp=12|--filter-tcp=1024-65535|--filter-udp=1024-65535) pending="${token}" ;;
            *) out="${out} ${token}" ;;
        esac
    done
    [ -z "${pending}" ] || out="${out} ${pending}"
    set +f
    [ "${found}" -eq 1 ] || return 1
    printf '%s\n' "${out# }"
}

flowseal_add_gamefilter_ports() {
    case ",${1}," in
        *,1024-65535,*|*,1-65535,*) printf '%s\n' "$1" ;;
        *) printf '%s\n' "${1},1024-65535" ;;
    esac
}

flowseal_write_gamefilter_mode() {
    local mode="$1" orig_tcp="$2" orig_udp="$3" active_tcp="$4" active_udp="$5" manual="$6"
    local file tmp rc
    file=$(flowseal_gamefilter_state_file)
    [ "${mode}" != off ] || { rm -f "${file}"; return $?; }
    case "${mode}" in tcp|udp|all) ;; *) return 2 ;; esac
    zapret_validate_ports "${orig_tcp}" && zapret_validate_ports "${orig_udp}" &&
        zapret_validate_ports "${active_tcp}" && zapret_validate_ports "${active_udp}" || return 2
    case "${manual}" in 0|1) ;; *) return 2 ;; esac
    mkdir -p "${ZAPRET2_DIR}" || return 1
    tmp=$(mktemp "${file}.XXXXXX") || return 1
    printf '%s|%s|%s|%s|%s|%s\n' "${mode}" "${orig_tcp}" "${orig_udp}" \
        "${active_tcp}" "${active_udp}" "${manual}" > "${tmp}" && mv -f "${tmp}" "${file}"
    rc=$?
    [ "${rc}" -eq 0 ] || rm -f "${tmp}"
    return "${rc}"
}

# В подборе режим действует на всех кандидатов до общего подтверждения или отката.
flowseal_prepare_gamefilter_ports() {
    local mode="$1" current_mode cur_tcp cur_udp orig_tcp orig_udp active_tcp active_udp
    local original_manual manual_marker restore_ports=0 marker_file
    case "${mode}" in off|tcp|udp|all) ;; *) return 2 ;; esac
    current_mode=$(flowseal_gamefilter_mode)
    [ "$mode" != off ] || [ "$current_mode" != off ] || return 0
    cur_tcp=$(zapret_get_ports_tcp)
    cur_udp=$(zapret_get_ports_udp)
    marker_file="${ZAPRET2_DIR}/.z2m-ports-manual"
    if [ "${current_mode}" != off ]; then
        orig_tcp=$(flowseal_gamefilter_state_field 2)
        orig_udp=$(flowseal_gamefilter_state_field 3)
        active_tcp=$(flowseal_gamefilter_state_field 4)
        active_udp=$(flowseal_gamefilter_state_field 5)
        original_manual=$(flowseal_gamefilter_state_field 6)
        if [ "$cur_tcp" != "$active_tcp" ] || [ -z "$orig_tcp" ]; then
            orig_tcp="$cur_tcp"
            original_manual=1
        fi
        if [ "$cur_udp" != "$active_udp" ] || [ -z "$orig_udp" ]; then
            orig_udp="$cur_udp"
            original_manual=1
        fi
    else
        orig_tcp="${cur_tcp}"; orig_udp="${cur_udp}"
        original_manual=0
        [ ! -f "${marker_file}" ] || original_manual=1
    fi

    Z2M_DIRTY=1
    if [ "${mode}" = off ]; then
        if [ "$cur_tcp" != "$orig_tcp" ] || [ "$cur_udp" != "$orig_udp" ]; then
            restore_ports=1
        fi
        flowseal_write_gamefilter_mode off "" "" "" "" "" || return 1
        if [ "${restore_ports}" -eq 1 ]; then
            zapret_set_ports_raw "${orig_tcp}" "${orig_udp}" || return 1
        fi
        if [ "$original_manual" = 1 ]; then
            : > "$marker_file" || return 1
        else
            rm -f "$marker_file" || return 1
        fi
        return 0
    fi

    active_tcp="${orig_tcp}"; active_udp="${orig_udp}"
    case "${mode}" in tcp|all) active_tcp=$(flowseal_add_gamefilter_ports "${active_tcp}") ;; esac
    case "${mode}" in udp|all) active_udp=$(flowseal_add_gamefilter_ports "${active_udp}") ;; esac
    if [ "${cur_tcp}" != "${active_tcp}" ] || [ "${cur_udp}" != "${active_udp}" ]; then
        zapret_set_ports_raw "${active_tcp}" "${active_udp}" || return 1
    fi
    flowseal_write_gamefilter_mode "${mode}" "${orig_tcp}" "${orig_udp}" \
        "${active_tcp}" "${active_udp}" "${original_manual}"
}

flowseal_apply_gamefilter_mode_raw() {
    local mode="$1" cur_opt new_opt
    cur_opt=$(zapret_get_opt)
    if flowseal_opt_has_gamefilter "$cur_opt"; then
        new_opt=$(flowseal_patch_gamefilter_opt "$cur_opt" "$mode") || return 1
    elif [ "$mode" = off ]; then
        new_opt="$cur_opt"
    else
        tui_error "Текущая стратегия не содержит профилей GameFilter."
        return 1
    fi
    flowseal_prepare_gamefilter_ports "$mode" || return 1
    if [ "$cur_opt" != "$new_opt" ]; then
        zapret_set_opt "$new_opt" "$(flowseal_keepalive_for_opt "$new_opt")" || return 1
    fi
    z2m_transaction_commit
}

flowseal_apply_gamefilter_mode() {
    case "${1:-}" in off|tcp|udp|all) ;; *) return 2 ;; esac
    z2m_run_guarded flowseal_apply_gamefilter_mode_raw "$1"
}

flowseal_remove_ws_profile() {
    Z2M_WS_OPT="$1" awk '
        function add_profile(value) {
            if (value == "" || value ~ /--lua-desync=wssize_first_retry/) return
            if (out != "") out = out " --new " value
            else out = (globals == "" ? "" : globals " ") value
        }
        BEGIN {
            count = split(ENVIRON["Z2M_WS_OPT"], token, /[ \t]+/)
            for (i = 1; i <= count; i++) {
                if (token[i] == "") continue
                if (token[i] == "--new") {
                    if (started) profile[++profiles] = current
                    current = ""
                    started = 1
                    continue
                }
                if (!started && token[i] ~ /^--filter-/) {
                    started = 1
                    current = token[i]
                } else if (started) {
                    current = current (current == "" ? "" : " ") token[i]
                } else {
                    globals = globals (globals == "" ? "" : " ") token[i]
                }
            }
            if (started && current != "") profile[++profiles] = current
            for (i = 1; i <= profiles; i++) add_profile(profile[i])

            need_gz = out ~ /--lua-desync=[^ ]*blob=gz/
            count = split(out, token, /[ \t]+/)
            clean = ""
            for (i = 1; i <= count; i++) {
                if (token[i] == "") continue
                if (token[i] ~ /^--lua-init=@.*flowseal-wssize-(compensate|retry)\.lua$/) continue
                if (!need_gz && token[i] ~ /^--blob=gz:/) continue
                clean = clean (clean == "" ? "" : " ") token[i]
            }
            print clean
        }
    '
}

flowseal_ws_mode_for_opt() {
    local opt="${1:-}"
    flowseal_opt_uses_ws_keepalive "$opt" || { echo off; return 0; }
    # В ALT9, ALT13 и ALT14 похожие параметры встречаются и за пределами блока WS.
    opt=${opt#*--lua-desync=wssize_first_retry}
    case "${opt%% --new *}" in
        *'--lua-desync=fake:blob=gz'*) echo ws-fake ;;
        *'pos=1,sld+2,midsld+2,endhost-3'*) echo ws-disorder2 ;;
        *) echo ws-disorder ;;
    esac
}

flowseal_apply_ws_mode_raw() {
    local mode="$1" cur_opt base_opt new_opt
    case "${mode}" in off|ws-fake|ws-disorder|ws-disorder2) ;; *) return 2 ;; esac
    cur_opt=$(zapret_get_opt)
    if [ "${mode}" = off ] && ! flowseal_opt_uses_ws_keepalive "${cur_opt}"; then
        [ -f "$ZAPRET2_DIR/.z2m-ws-keepalive" ] || return 0
        Z2M_DIRTY=1
        if [ -n "${cur_opt}" ]; then
            zapret_set_opt "${cur_opt}" "" || return 1
        else
            zapret_ws_keepalive "" && zapret_restart || return 1
        fi
        z2m_transaction_commit
        return 0
    fi
    base_opt="$cur_opt"
    if flowseal_opt_uses_ws_keepalive "$cur_opt"; then
        base_opt=$(flowseal_remove_ws_profile "$cur_opt") || return 1
    fi
    if [ "${mode}" != off ]; then
        flowseal_ws_ready || {
            tui_error "Lua-модули YouTube WS отсутствуют или неполные." 2>/dev/null
            return 1
        }
    fi
    new_opt=$(flowseal_with_ws "$base_opt" "$mode") || return 1
    zapret_set_opt "${new_opt}" "$(flowseal_keepalive_for_opt "${new_opt}")" || return 1
    z2m_transaction_commit
}

flowseal_apply_ws_mode() {
    case "${1:-}" in off|ws-fake|ws-disorder|ws-disorder2) ;; *) return 2 ;; esac
    z2m_run_guarded flowseal_apply_ws_mode_raw "$1"
}

flowseal_prompt_gamefilter() {
    local sel
    tui_info "Текущий режим GameFilter — $(flowseal_gamefilter_mode). Перехват портов 1024–65535 может повысить нагрузку." >&2
    printf '  1. TCP\n  2. UDP\n  3. TCP + UDP\n  4. Выключить\n  0. Назад\n\n' >&2
    sel=$(tui_prompt "Выберите режим GameFilter" "0")
    case "$sel" in
        1) echo tcp ;;
        2) echo udp ;;
        3) echo all ;;
        4) echo off ;;
        *) return 1 ;;
    esac
}

flowseal_gamefilter_menu() {
    local current opt
    opt=$(zapret_get_opt)
    if ! flowseal_opt_has_gamefilter "$opt" && [ "$(flowseal_gamefilter_mode)" = off ]; then
        tui_warn "Сначала выберите Flowseal: в главном меню пункт 3 → F, затем сборку 1–24. После этого откройте G — GameFilter."
        tui_pause
        return 0
    fi
    tui_header "Flowseal GameFilter — экспериментально"
    current=$(flowseal_prompt_gamefilter) || return 0
    if flowseal_apply_gamefilter_mode "${current}"; then
        tui_success "GameFilter: ${current}."
    else
        tui_error "Не удалось применить режим GameFilter; прежняя конфигурация восстановлена."
    fi
    tui_pause
}

flowseal_ws_menu() {
    local current sel mode
    current=$(flowseal_ws_mode_for_opt "$(zapret_get_opt)")
    tui_header "YouTube WS — экспериментально"
    tui_warn "Режимы WS меняют TCP keepalive на 443 и могут увеличить нагрузку на слабый роутер."
    tui_info "Текущий режим: ${current}."
    printf '  1. WS fake + disorder\n  2. WS disorder\n  3. WS disorder2\n  4. Выключить WS\n  0. Назад\n\n'
    sel=$(tui_prompt "Выберите профиль YouTube WS" "0")
    case "${sel}" in
        1) mode=ws-fake ;;
        2) mode=ws-disorder ;;
        3) mode=ws-disorder2 ;;
        4) mode=off ;;
        *) return 0 ;;
    esac
    if flowseal_apply_ws_mode "${mode}"; then
        tui_success "YouTube WS: ${mode}."
    else
        tui_error "Не удалось применить YouTube WS; прежняя конфигурация восстановлена."
    fi
    tui_pause
}
