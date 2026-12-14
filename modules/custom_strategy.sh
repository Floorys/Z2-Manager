#!/bin/sh
# shellcheck disable=SC3043
# ==============================================================================
# Zapret2-Manager: custom strategy lab (advanced users)
# nfqws2 strategies are plain argument strings (--filter-*, --payload=*,
# --lua-desync=name:args, ...). This module lets an experienced user paste such
# a line, validates the Lua desync names against the installed zapret2 modules,
# measures the result with the same probes as autoselect (hosts + real video)
# and applies it only if the user keeps the result. Everything runs inside a
# transaction: a rejected or broken strategy is rolled back automatically.
# ==============================================================================

[ -z "${Z2M_DIR:-}" ] && Z2M_DIR="$(cd "$(dirname "$0")/.." >/dev/null 2>&1 && pwd)"
[ -f "${Z2M_DIR}/core/config.sh" ] && . "${Z2M_DIR}/core/config.sh"
[ -f "${Z2M_DIR}/core/tui.sh" ] && . "${Z2M_DIR}/core/tui.sh"
[ -f "${Z2M_DIR}/core/probe.sh" ] && . "${Z2M_DIR}/core/probe.sh"
[ -f "${Z2M_DIR}/core/combo_builder.sh" ] && . "${Z2M_DIR}/core/combo_builder.sh"
[ -f "${Z2M_DIR}/core/zapret_service.sh" ] && . "${Z2M_DIR}/core/zapret_service.sh"
[ -f "${Z2M_DIR}/modules/autoselect.sh" ] && . "${Z2M_DIR}/modules/autoselect.sh"

# Directory with the zapret2 Lua modules that implement --lua-desync functions.
custom_strategy_lua_dir() {
    local d
    for d in "${ZAPRET2_DIR}/lua" "/opt/zapret2/lua"; do
        [ -d "${d}" ] && { printf '%s\n' "${d}"; return 0; }
    done
    return 1
}

# Unique desync function names used in a strategy string.
custom_strategy_desync_names() {
    printf '%s\n' "$1" | awk '{
        n = split($0, a, " ")
        for (i = 1; i <= n; i++) {
            if (a[i] !~ /^--lua-desync=/) continue
            name = a[i]
            sub(/^--lua-desync=/, "", name)
            sub(/:.*/, "", name)
            if (name != "" && !seen[name]++) print name
        }
    }'
}

# Names that are not defined by any installed zapret2 Lua module. An empty
# result means either everything is known or the Lua sources are unavailable
# (older package) — the caller must not treat "no data" as an error.
custom_strategy_unknown_functions() {
    local dir name bad=""
    dir=$(custom_strategy_lua_dir) || return 0
    # An empty lua directory means "cannot validate", not "everything unknown".
    ls "${dir}"/*.lua >/dev/null 2>&1 || return 0
    for name in $(custom_strategy_desync_names "$1"); do
        case "${name}" in
            *[!A-Za-z0-9_]*) bad="${bad} ${name}"; continue ;;
        esac
        grep -q -E "^function[[:space:]]+${name}[[:space:]]*\(" "${dir}"/*.lua 2>/dev/null \
            || bad="${bad} ${name}"
    done
    printf '%s\n' "${bad# }"
}

# A bare TLS fragment (--lua-desync=... / --payload=...) is wrapped into the
# full manager profile; a complete NFQWS2_OPT line is used as is.
custom_strategy_normalize() {
    case " $1 " in
        *" --filter-"*|*" --new "*) printf '%s\n' "$1" ;;
        *) combo_build_args "$1" "$1" ;;
    esac
}

custom_strategy_worker() {
    local args="$1"
    local base base_ok base_total base_score base_vok base_vkbps
    local cand cand_ok cand_total cand_score cand_vok cand_vkbps answer

    tui_info "Измеряю вашу текущую стратегию (2 повтора + видео)..."
    base=$(catalog_measure "${ALL_PROBE_HOSTS}")
    base_ok=$(echo "${base}" | awk '{print $1 + 0}')
    base_total=$(echo "${base}" | awk '{print $2 + 0}')
    base_score=$(echo "${base}" | awk '{print $3 + 0}')
    base_vok=$(echo "${base}" | awk '{print $5 + 0}')
    base_vkbps=$(echo "${base}" | awk '{print $6 + 0}')

    tui_info "Применяю новую стратегию..."
    if ! zapret_set_opt "${args}"; then
        tui_error "nfqws2 не принял эти параметры (служба не запустилась). Конфигурация не изменена."
        return 1
    fi

    tui_info "Измеряю новую стратегию (2 повтора + видео)..."
    cand=$(catalog_measure "${ALL_PROBE_HOSTS}")
    cand_ok=$(echo "${cand}" | awk '{print $1 + 0}')
    cand_total=$(echo "${cand}" | awk '{print $2 + 0}')
    cand_score=$(echo "${cand}" | awk '{print $3 + 0}')
    cand_vok=$(echo "${cand}" | awk '{print $5 + 0}')
    cand_vkbps=$(echo "${cand}" | awk '{print $6 + 0}')

    local base_video cand_video
    [ "${base_vok}" -eq 1 ] && base_video="OK (${base_vkbps} КБ/с)" \
        || base_video="НЕТ (${base_vkbps} КБ/с)"
    [ "${cand_vok}" -eq 1 ] && cand_video="OK (${cand_vkbps} КБ/с)" \
        || cand_video="НЕТ (${cand_vkbps} КБ/с)"

    echo ""
    tui_info "Было : ${base_ok}/${base_total}, видео: ${base_video}"
    tui_info "Стало: ${cand_ok}/${cand_total}, видео: ${cand_video}"
    echo ""

    if [ "${cand_score}" -le "${base_score}" ]; then
        tui_warn "Результат не лучше текущей стратегии."
    else
        tui_success "Результат лучше текущей стратегии."
    fi

    answer=$(tui_prompt "Оставить новую стратегию? [y/N]" "N")
    case "${answer}" in
        y|Y|yes|YES)
            z2m_transaction_commit
            tui_success "Стратегия сохранена в NFQWS2_OPT."
            ;;
        *)
            tui_info "Откат: возвращаю прежнюю стратегию и состояние службы."
            ;;
    esac
    return 0
}

run_custom_strategy_menu() {
    tui_banner
    tui_header "Своя стратегия: проверка и применение (для опытных)"

    local cur
    cur=$(zapret_get_opt)
    tui_info "Текущая стратегия:"
    printf '%s\n\n' "${cur:-<пусто>}"

    tui_info "Вставьте параметры nfqws2. Можно:"
    tui_info "  - фрагмент для TLS: --lua-desync=fake:blob=tls_google:repeats=6"
    tui_info "  - или целую строку NFQWS2_OPT с --filter- / --new"
    tui_info "Строка проверится теми же пробами, что автоподбор: хосты + реальное видео."
    echo ""

    local line
    line=$(tui_prompt "Параметры стратегии" "")
    if [ -z "${line}" ]; then
        tui_info "Отменено."
        tui_pause
        return 0
    fi
    if ! zapret_opt_is_safe "${line}"; then
        tui_error "В строке есть символы, которые ломают или выполняют /opt/zapret2/config: \" \$ \` \\ и перевод строки."
        tui_pause
        return 1
    fi

    local args unknown go ok
    args=$(custom_strategy_normalize "${line}") || {
        tui_error "Не удалось собрать полную стратегию (проверьте fake-блобы)."
        tui_pause
        return 1
    }
    unknown=$(custom_strategy_unknown_functions "${args}")
    if [ -n "${unknown}" ]; then
        tui_warn "Не найдены в установленных Lua-модулях zapret2: ${unknown}"
        tui_info "Это опечатка или функция из другой версии — nfqws2 может не запуститься."
        go=$(tui_prompt "Всё равно проверить? [y/N]" "N")
        case "${go}" in
            y|Y|yes|YES) ;;
            *) tui_info "Отменено."; tui_pause; return 0 ;;
        esac
    fi

    echo ""
    tui_info "Итоговая строка (${#args} символов):"
    printf '%s\n\n' "${args}"
    ok=$(tui_prompt "Применить на время теста? Текущая стратегия будет заменена [Y/n]" "Y")
    case "${ok}" in
        n|N|no|NO) tui_info "Отменено."; tui_pause; return 0 ;;
    esac

    local rc
    z2m_run_guarded custom_strategy_worker "${args}"
    rc=$?
    if [ "${rc}" -ne 0 ]; then
        tui_error "Тест прерван или откат не удался (код ${rc}). Проверьте: z2m -s"
    fi
    tui_pause
}
