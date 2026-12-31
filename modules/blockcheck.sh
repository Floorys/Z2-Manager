#!/bin/sh
# shellcheck disable=SC3043
# ==============================================================================
# Zapret2-Manager: BlockCheck2 integration (advanced users)
# BlockCheck2 ships inside the zapret2 package. It tries many desync strategies
# against a target domain and prints the ones that actually work. It must run
# with every bypass process stopped, otherwise its results are meaningless.
# ==============================================================================

[ -z "${Z2M_DIR:-}" ] && Z2M_DIR="$(cd "$(dirname "$0")/.." >/dev/null 2>&1 && pwd)"
[ -f "${Z2M_DIR}/core/config.sh" ] && . "${Z2M_DIR}/core/config.sh"
[ -f "${Z2M_DIR}/core/tui.sh" ] && . "${Z2M_DIR}/core/tui.sh"
[ -f "${Z2M_DIR}/core/zapret_service.sh" ] && . "${Z2M_DIR}/core/zapret_service.sh"

# Stable path: the guard wipes its private Z2M_TMP, but the report is useful
# after the run and between menu visits.
BLOCKCHECK_LOG="${BLOCKCHECK_LOG:-/tmp/z2m-blockcheck.log}"

# Locate blockcheck2.sh shipped with zapret2; PATH is only the last resort.
blockcheck_path() {
    local p
    for p in "${ZAPRET2_DIR}/blockcheck2.sh" "/opt/zapret2/blockcheck2.sh" "${Z2M_DIR}/blockcheck2.sh"; do
        [ -f "${p}" ] && { printf '%s\n' "${p}"; return 0; }
    done
    p=$(command -v blockcheck2.sh 2>/dev/null) || p=$(command -v blockcheck2 2>/dev/null) || p=""
    [ -n "${p}" ] && { printf '%s\n' "${p}"; return 0; }
    return 1
}

# Empty string when everything BlockCheck2 needs is present, otherwise a
# human-readable reason (used both for the gate and for the error message).
blockcheck_missing_reason() {
    local script base
    script=$(blockcheck_path) || { echo "скрипт blockcheck2.sh не найден"; return 0; }
    base=$(dirname "${script}")
    [ -d "${base}/blockcheck2.d" ] || { echo "рядом нет каталога blockcheck2.d"; return 0; }
    [ -f "${base}/common/base.sh" ] || { echo "рядом нет common/base.sh"; return 0; }
    command -v curl >/dev/null 2>&1 || { echo "не установлен curl"; return 0; }
    echo ""
}

blockcheck_ready() {
    [ -z "$(blockcheck_missing_reason)" ]
}

# Domains go into a shell variable of blockcheck2, so accept only host/URL
# characters and spaces. Anything else is a typo or an injection attempt.
blockcheck_valid_domains() {
    [ -n "$1" ] || return 1
    [ -z "$(printf '%s' "$1" | tr -d 'A-Za-z0-9./:_ -')" ]
}

# Test IPv6 only when the router actually has an IPv6 default route.
blockcheck_ipvs() {
    if command -v ip >/dev/null 2>&1 && ip -6 route show default 2>/dev/null | grep -q .; then
        echo "4 6"
    else
        echo "4"
    fi
}

# blockcheck2 marks every working strategy with a line starting with "!!!!!".
blockcheck_found_strategies() {
    [ -s "$1" ] || return 1
    grep -E '^!!!!!' "$1" 2>/dev/null | head -n 20
}

# Stop every bypass instance: with nfqws2 alive blockcheck2 tests a filtered
# stream and reports garbage. The transaction guard restores the service state.
blockcheck_stop_service() {
    zapret_stop >/dev/null 2>&1
    sleep "${Z2M_RESTART_SETTLE:-1}"
    ! zapret_is_running
}

blockcheck_worker() {
    local domains="$1" level="$2" script rc bc_pid tail_pid
    script=$(blockcheck_path) || return 1

    tui_info "Останавливаю службу zapret2 (иначе тест недостоверен)..."
    Z2M_DIRTY=1
    if ! blockcheck_stop_service; then
        tui_error "Не удалось остановить zapret2 — тест отменён."
        return 1
    fi

    tui_info "Запускаю BlockCheck2: ${domains} (${level})"
    tui_info "Отчёт пишется в ${BLOCKCHECK_LOG} и показывается ниже."
    echo ""
    : > "${BLOCKCHECK_LOG}"
    # Run blockcheck2 itself in the background, not in a wrapper subshell: a
    # POSIX async subshell ignores SIGINT, so Ctrl+C used to hang in `wait`
    # until the test finished. TERM reaches the shell we started here.
    BATCH=1 TEST=standard DOMAINS="${domains}" IPVS="$(blockcheck_ipvs)" \
    ENABLE_HTTP=1 ENABLE_HTTPS_TLS12=1 ENABLE_HTTPS_TLS13=1 ENABLE_HTTP3=0 \
    REPEATS=1 PARALLEL=0 SCANLEVEL="${level}" \
        sh "${script}" >> "${BLOCKCHECK_LOG}" 2>&1 &
    bc_pid=$!
    tail -n +1 -f "${BLOCKCHECK_LOG}" 2>/dev/null &
    tail_pid=$!

    # The guard restores the service through its EXIT trap, so the worker must
    # stop the child, then exit with the code the guard expects.
    stop_blockcheck() {
        trap '' INT TERM HUP
        kill -TERM "${bc_pid}" 2>/dev/null
        local n=0
        while kill -0 "${bc_pid}" 2>/dev/null; do
            n=$((n + 1))
            if [ "${n}" -ge 5 ]; then
                kill -KILL "${bc_pid}" 2>/dev/null
                break
            fi
            sleep 1
        done
        kill -TERM "${tail_pid}" 2>/dev/null
        exit "$1"
    }
    trap 'stop_blockcheck 143' TERM
    trap 'stop_blockcheck 130' INT

    wait "${bc_pid}" 2>/dev/null
    rc=$?
    kill "${tail_pid}" 2>/dev/null
    wait "${tail_pid}" 2>/dev/null
    # `trap -` would let TERM kill the worker before its EXIT recovery runs.
    trap - TERM INT
    trap 'exit 143' TERM
    trap 'exit 130' INT

    [ -n "${rc}" ] || rc=1
    return "${rc}"
}

blockcheck_print_report() {
    local found
    found=$(blockcheck_found_strategies "${BLOCKCHECK_LOG}")
    if [ -n "${found}" ]; then
        tui_success "Рабочие стратегии (параметры после nfqws2 — готовы к вставке в NFQWS2_OPT):"
        printf '%s%s%s\n' "${GREEN}" "${found}" "${NC}"
    else
        tui_warn "Рабочих стратегий не найдено: либо DPI режет сильнее, либо домен и так открыт без обхода."
    fi
    echo ""
    tui_info "Полный отчёт сохранён: ${BLOCKCHECK_LOG}"
    local answer
    answer=$(tui_prompt "Показать последние 40 строк отчёта? [y/N]" "N")
    case "${answer}" in
        y|Y|yes|YES) tail -n 40 "${BLOCKCHECK_LOG}" ;;
    esac
}

run_blockcheck_menu() {
    tui_banner
    tui_header "BlockCheck2 — глубокий тест DPI (для опытных)"

    local reason script
    reason=$(blockcheck_missing_reason)
    if [ -n "${reason}" ]; then
        tui_error "BlockCheck2 недоступен: ${reason}."
        tui_info "Он входит в пакет zapret2: /opt/zapret2/blockcheck2.sh + /opt/zapret2/blockcheck2.d."
        tui_info "Обновите пакет: главное меню -> 10 (Центр обновлений) или z2m -uz."
        tui_pause
        return 1
    fi
    script=$(blockcheck_path)

    tui_info "Найден: ${script}"
    echo ""
    tui_info "Что это: BlockCheck2 сам перебирает способы обхода DPI и печатает те,"
    tui_info "что реально сработали на вашем провайдере. Настройки он не меняет."
    echo ""
    tui_warn "Служба zapret2 будет остановлена на время теста."
    tui_warn "Интернет пойдёт без обхода: YouTube/Discord могут не открываться — это нормально."
    echo ""

    tui_info "Что проверять?"
    printf "  1. YouTube   (www.youtube.com)\n"
    printf "  2. Discord   (discord.com)\n"
    printf "  3. YouTube + Discord\n"
    printf "  4. Свой домен\n"
    local target domains
    target=$(tui_prompt "Пункт" "1")
    case "${target}" in
        2) domains="discord.com" ;;
        3) domains="www.youtube.com discord.com" ;;
        4) domains=$(tui_prompt "Домен(ы) через пробел" "rutracker.org") ;;
        *) domains="www.youtube.com" ;;
    esac
    if ! blockcheck_valid_domains "${domains}"; then
        tui_error "Недопустимый домен: ${domains}"
        tui_info "Разрешены буквы, цифры, точка, дефис, слэш, двоеточие и пробел."
        tui_pause
        return 1
    fi

    echo ""
    tui_info "Глубина теста:"
    printf "  1. Быстрый     — примерно 2-5 минут\n"
    printf "  2. Стандартный — примерно 10-30 минут\n"
    printf "  3. Полный      — час и больше\n"
    local depth level
    depth=$(tui_prompt "Пункт" "1")
    case "${depth}" in
        2) level="standard" ;;
        3) level="force" ;;
        *) level="quick" ;;
    esac

    echo ""
    local ipvs
    ipvs=$(blockcheck_ipvs)
    tui_info "Домены : ${domains}"
    tui_info "Режим  : ${level}, IP-версии: ${ipvs}"
    local answer
    answer=$(tui_prompt "Запустить? [Y/n]" "Y")
    case "${answer}" in
        n|N|no|NO) tui_info "Отменено."; tui_pause; return 0 ;;
    esac

    local rc was_running=0
    zapret_is_running && was_running=1
    z2m_run_guarded blockcheck_worker "${domains}" "${level}"
    rc=$?
    if [ "${was_running}" -eq 1 ]; then
        if zapret_is_running; then
            tui_info "Служба zapret2 снова запущена."
        else
            tui_warn "Служба zapret2 не поднялась — запустите вручную (меню 1) или z2m -r."
        fi
    else
        tui_info "Служба zapret2 осталась остановленной (как и была)."
    fi

    if [ "${rc}" -ne 0 ]; then
        tui_error "BlockCheck2 завершился с ошибкой (код ${rc}). Последние строки:"
        tail -n 15 "${BLOCKCHECK_LOG}" 2>/dev/null
        tui_pause
        return "${rc}"
    fi

    echo ""
    blockcheck_print_report
    tui_pause
    return 0
}
