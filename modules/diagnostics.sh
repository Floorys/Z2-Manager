#!/bin/sh
# ==============================================================================
# Zapret2-Manager: Diagnostics Module
# Comprehensive network reachability, DPI signature detection, and service status
# ==============================================================================

[ -z "${Z2M_DIR:-}" ] && Z2M_DIR="$(cd "$(dirname "$0")/.." >/dev/null 2>&1 && pwd)"
[ -f "${Z2M_DIR}/core/config.sh" ] && . "${Z2M_DIR}/core/config.sh"
[ -f "${Z2M_DIR}/core/tui.sh" ] && . "${Z2M_DIR}/core/tui.sh"
[ -f "${Z2M_DIR}/core/probe.sh" ] && . "${Z2M_DIR}/core/probe.sh"
[ -f "${Z2M_DIR}/core/zapret_service.sh" ] && . "${Z2M_DIR}/core/zapret_service.sh"

run_diagnostics() {
    tui_banner
    tui_header "Диагностика сетевой доступности и DPI блокировок"

    local interrupted=0
    cleanup_diag() {
        echo ""
        tui_warn "Диагностика прервана пользователем."
        trap - INT TERM
        interrupted=1
    }
    trap cleanup_diag INT TERM

    printf "%bСтатус службы Zapret2:%b " "${BOLD}" "${NC}"
    if zapret_is_running; then
        local pids
        pids=$(pidof nfqws2 2>/dev/null || pgrep nfqws2 2>/dev/null || pidof nfqws 2>/dev/null)
        printf "%bЗапущена (PID: %s)%b\n" "${GREEN}" "${pids}" "${NC}"
    else
        printf "%bОстановлена%b\n" "${RED}" "${NC}"
    fi

    local cur_opt
    cur_opt=$(zapret_get_opt)
    local short_opt
    short_opt=$(printf "%.50s" "${cur_opt}")
    [ ${#cur_opt} -gt 50 ] && short_opt="${short_opt}..."
    printf "%bАктивный NFQWS2_OPT :%b %b%s%b\n\n" "${BOLD}" "${NC}" "${CYAN}" "${short_opt:-по умолчанию}" "${NC}"

    tui_header "1. Проверка доступности доменов (набор как в Zapret-Manager)"
    printf "%b%-26s %s %s %-14s%b\n" "${BOLD}" "Хост" "$(tui_pad "Категория" 20)" "$(tui_pad "Статус" 11)" "DPI Вердикт" "${NC}"
    printf "%b-------------------------------------------------------------------------%b\n" "${DGRAY}" "${NC}"

    local total_hosts=0
    local ok_hosts=0

    for host in ${DIAGNOSTIC_HOSTS}; do
        if [ "${interrupted}" -eq 1 ]; then
            tui_pause
            return 0
        fi

        total_hosts=$(( total_hosts + 1 ))
        local cat_name
        cat_name=$(probe_get_host_category "${host}")

        # Live progress indicator only on interactive terminals
        [ -t 1 ] && printf "%-26s %s %b[...] Тест%b\r" "${host}" "$(tui_pad "${cat_name}" 20)" "${YELLOW}" "${NC}"

        local is_ok=0
        if probe_http_reach "${host}" 2; then
            is_ok=1
            ok_hosts=$(( ok_hosts + 1 ))
        fi

        if [ "${interrupted}" -eq 1 ]; then
            tui_pause
            return 0
        fi

        local dpi_verdict
        if [ "${is_ok}" -eq 1 ]; then
            # A successful HTTP GET already proves the SNI passes this DPI:
            # no need to run a second probe for the verdict.
            dpi_verdict="Clean"
        else
            dpi_verdict=$(probe_dpi_verdict "${host}")
        fi
        local dpi_col="${YELLOW}"
        case "${dpi_verdict}" in
            Clean) dpi_col="${GREEN}" ;;
            Receive|TLS) dpi_col="$RED" ;;
            Timeout) dpi_col="$MAGENTA" ;;
            DNSError) dpi_col="${YELLOW}" ;;
            NoConnection) dpi_col="${DGRAY}" ;;
            *) dpi_col="${RED}" ;;
        esac

        printf "\r\033[K%-26s %s " "${host}" "$(tui_pad "${cat_name}" 20)"
        if [ "${is_ok}" -eq 1 ]; then
            printf "%b%s%b " "${GREEN}" "$(tui_pad "[+] Доступ" 11)" "${NC}"
        else
            printf "%b%s%b " "${RED}" "$(tui_pad "[-] Сбой" 11)" "${NC}"
        fi
        printf "%b%-14s%b\n" "${dpi_col}" "${dpi_verdict}" "${NC}"
    done

    trap - INT TERM

    echo ""
    printf "  %bИтог проверки:%b доступно %b%s%b из %b%s%b сервисов.\n" \
        "${BOLD}" "${NC}" "${GREEN}" "${ok_hosts}" "${NC}" "${BOLD}" "${total_hosts}" "${NC}"

    if [ "${ok_hosts}" -eq "${total_hosts}" ]; then
        tui_success "Все сервисы доступны без признаков блокировок!"
    elif [ "${ok_hosts}" -ge 7 ]; then
        tui_info "Большинство сервисов доступно. Часть проверок не прошла."
    else
        tui_warn "Многие хосты недоступны. Проверьте соединение и DNS."
    fi

    echo ""
    tui_header "2. Реальный поток видео YouTube"
    local video v_ok v_kbps
    video=$(probe_youtube_video)
    v_ok=$(echo "${video}" | awk '{print $1 + 0}')
    v_kbps=$(echo "${video}" | awk '{print $3 + 0}')
    if [ "${v_ok}" -eq 1 ]; then
        printf "  %bOK%b: скачано %s байт, средняя скорость %s КБ/с — ролик должен играть.\n" \
            "${GREEN}" "${NC}" "${Z2M_VIDEO_BYTES}" "${v_kbps}"
    else
        printf "  %bПроверка видео не прошла%b (%s КБ/с). Возможны ошибка сети, недоступная ссылка или отсутствие curl.\n" "$RED" "$NC" "$v_kbps"
    fi

    tui_header "3. Что показали проверки"
    printf '%s\n' \
        '  Clean — проверка прошла.' \
        '  Blocked — HTTP 451 или признаки страницы ограничения доступа.' \
        '  TLS — ошибка согласования TLS. Receive — ошибка приёма данных.' \
        '  Timeout — истекло время ожидания. NoConnection — соединение не установлено.' \
        '  DNSError — ошибка DNS или локальный адрес в ответе.' \
        '  TooLarge — ответ превысил лимит. Unavailable — проверка не прошла.' \
        '  По одной ошибке нельзя установить, кто и почему прервал соединение.'

    tui_pause
}
