#!/bin/sh
# shellcheck disable=SC3043
# Catalog selection shares one transaction and one scoring policy in every mode.
[ -z "${Z2M_DIR:-}" ] && Z2M_DIR="$(cd "$(dirname "$0")/.." >/dev/null 2>&1 && pwd)"
. "${Z2M_DIR}/core/config.sh"
. "${Z2M_DIR}/core/tui.sh"
. "${Z2M_DIR}/core/probe.sh"
. "${Z2M_DIR}/core/zapret_service.sh"
. "${Z2M_DIR}/strategies/catalog.sh"
. "${Z2M_DIR}/strategies/flowseal.sh"

run_strategy_autoselect() {
    z2m_run_guarded catalog_autoselect "${ALL_PROBE_HOSTS}" "Автоподбор из каталога"
}

run_test_youtube_only() {
    z2m_run_guarded catalog_autoselect "${YOUTUBE_PROBE_HOSTS}" "Подбор для YouTube"
}

run_test_discord_only() {
    z2m_run_guarded catalog_autoselect "${DISCORD_PROBE_HOSTS}" "Подбор для Discord"
}

# The video stream only exists for the YouTube suites; Discord-only runs skip it.
catalog_has_video() {
    case " $1 " in
        *youtube*|*googlevideo*) return 0 ;;
    esac
    return 1
}

# Candidate numbering: 1..CATALOG_COUNT are the regular catalog, the following
# numbers are the Flowseal 2.0 domain-profile pack.
autoselect_candidate_name() {
    local idx="$1"
    if [ "${idx}" -gt "${CATALOG_COUNT}" ]; then
        printf 'Flowseal 2.0 — %s' "$(flowseal_get_name "$(( idx - CATALOG_COUNT ))")"
    else
        catalog_get_name "${idx}"
    fi
}

# Sum the two repeats, avoiding integer-average ties and false perfect results.
catalog_measure() {
    local hosts="$1" first second video v_ok=0 v_kbps=0 use=0
    local first_ok=0 video_pid="" video_file="${Z2M_TMP:-/tmp}/video.$$"
    catalog_has_video "${hosts}" && use=1

    first=$(probe_host_list "${hosts}")
    first_ok=$(echo "${first}" | awk '{print $1 + 0}')

    # A strategy that passed no host at all is dead: skip the second round and
    # the video check instead of spending another timeout on a known zero.
    if [ "${first_ok}" -gt 0 ]; then
        # The stream check runs alongside the second host round, so its 2-6 s
        # do not add to the candidate's total time.
        if [ "${use}" -eq 1 ]; then
            ( probe_youtube_video > "${video_file}" 2>/dev/null ) &
            video_pid=$!
        fi
        sleep "${Z2M_PROBE_REPEAT_DELAY:-1}"
        second=$(probe_host_list "${hosts}")
    else
        second="${first}"
    fi

    if [ -n "${video_pid}" ]; then
        wait "${video_pid}" 2>/dev/null
        video=$(cat "${video_file}" 2>/dev/null)
        rm -f "${video_file}" 2>/dev/null
        v_ok=$(echo "${video}" | awk '{print $1 + 0}')
        v_kbps=$(echo "${video}" | awk '{print $3 + 0}')
    fi

    printf '%s\n%s\n' "${first}" "${second}" | awk -v vok="${v_ok}" -v vkb="${v_kbps}" -v use="${use}" '
        { ok += $1; total += $2; score += $3; maximum += $4 }
        END {
            # The stream is the goal, so it counts as two checks on the same
            # 5-point scale: a strategy that opens only the page must not look
            # perfect next to one that actually plays video.
            if (use == 1) {
                total += 2; maximum += 10
                if (vok == 1) { ok += 2; score += 10 }
            }
            print ok + 0, total + 0, score + 0, maximum + 0, vok + 0, vkb + 0
        }'
}

# The best YouTube/googlevideo pair found in the pre-pass (raw fragments).
AUTOSELECT_YT_FRAGS=""
AUTOSELECT_YT_IDX=0

# Build the opt for a catalog entry, swapping in the selected YouTube pair.
autoselect_build_opt() {
    local idx="$1" frag dc yt fb voice gv
    if [ "${idx}" -gt "${CATALOG_COUNT}" ]; then
        flowseal_get_opt "$(( idx - CATALOG_COUNT ))"
        return $?
    fi
    if [ -z "${AUTOSELECT_YT_FRAGS}" ]; then
        catalog_get_opt "${idx}"
        return $?
    fi
    frag=$(catalog_get_fragments "${idx}")
    if [ -z "${frag}" ]; then
        catalog_get_opt "${idx}"
        return $?
    fi
    dc=$(printf '%s\n' "${frag}" | sed -n 1p)
    fb=$(printf '%s\n' "${frag}" | sed -n 3p)
    voice=$(printf '%s\n' "${frag}" | sed -n 4p)
    yt=$(printf '%s\n' "${AUTOSELECT_YT_FRAGS}" | sed -n 2p)
    gv=$(printf '%s\n' "${AUTOSELECT_YT_FRAGS}" | sed -n 5p)
    combo_build_args "${dc}" "${yt}" "${fb}" "${voice}" "${gv}"
}

# Pre-pass: test the YouTube pack on the YouTube suite and keep the fragments
# of the winner. The general sweep then puts this pair into every combo, so the
# best Discord/fallback is combined with the best YouTube part instead of
# inheriting whatever YouTube profile a combo happened to carry.
autoselect_pick_youtube() {
    local i=10 best=-1 best_score=0 res score opt
    tui_info "Выбираю лучшую YouTube-связку (страница + googlevideo)..."
    while [ "${i}" -le "${CATALOG_COUNT}" ]; do
        opt=$(catalog_get_opt "${i}")
        if [ -n "${opt}" ] && zapret_set_opt "${opt}" >/dev/null 2>&1; then
            res=$(catalog_measure "${YOUTUBE_PROBE_HOSTS}")
            score=$(echo "${res}" | awk '{print $3 + 0}')
            if [ "${score}" -gt "${best_score}" ]; then
                best_score="${score}"
                best="${i}"
            fi
            printf "\r\033[K%b[..] YouTube-часть: %s (%s очков)%b" \
                "${YELLOW}" "$(catalog_get_name "${i}")" "${score}" "${NC}"
        fi
        i=$((i + 1))
    done
    printf "\r\033[K"
    if [ "${best}" -gt 0 ] && [ "${best_score}" -gt 0 ]; then
        AUTOSELECT_YT_IDX="${best}"
        AUTOSELECT_YT_FRAGS=$(catalog_get_fragments "${best}")
        tui_success "YouTube-часть: #${best} «$(catalog_get_name "${best}")» (${best_score} очков) будет подставлена во все комбинации."
    else
        tui_warn "YouTube-связку выбрать не удалось — каждая комбинация останется со своей."
    fi
}

catalog_autoselect() {
    local hosts="$1" title="$2"
    tui_banner
    tui_header "${title}"
    if ! zapret_is_installed; then
        tui_error "Пакет zapret2 не установлен!"
        tui_pause
        return 1
    fi
    if ! probe_check_deps; then
        tui_error "Не найдены curl или wget — проверка доступа в интернет невозможна!"
        tui_pause
        return 1
    fi
    zapret_sync_fake_blobs || { tui_error "Не удалось синхронизировать файлы фейков!"; tui_pause; return 1; }
    zapret_sync_hostlists 0 || { tui_error "Не удалось синхронизировать списки хостов!"; tui_pause; return 1; }

    local baseline result base_ok base_total base_score base_fail base_vok base_vkbps
    tui_info "Проверка вашей текущей стратегии (2 повтора)..."
    if catalog_has_video "${hosts}"; then
        tui_info "YouTube: дополнительно качается реальный поток видео (${Z2M_VIDEO_BYTES} байт, порог ${Z2M_VIDEO_MIN_KBPS} КБ/с)."
    fi
    baseline=$(catalog_measure "${hosts}")
    base_ok=$(echo "${baseline}" | awk '{print $1 + 0}')
    base_total=$(echo "${baseline}" | awk '{print $2 + 0}')
    base_score=$(echo "${baseline}" | awk '{print $3 + 0}')
    base_fail=$(echo "${baseline}" | awk '{print ($2 - $1) + 0}')
    base_vok=$(echo "${baseline}" | awk '{print $5 + 0}')
    base_vkbps=$(echo "${baseline}" | awk '{print $6 + 0}')
    local total_candidates=$(( CATALOG_COUNT + ${FLOWSEAL_COUNT:-0} ))
    tui_info "Текущая стратегия: доступно ${base_ok}/${base_total} (ошибок: ${base_fail})"
    [ "${FLOWSEAL_COUNT:-0}" -eq 0 ] ||
        tui_info "В переборе ${total_candidates} стратегий: каталог (${CATALOG_COUNT}) + Flowseal 2.0 (${FLOWSEAL_COUNT})."
    if catalog_has_video "${hosts}"; then
        if [ "${base_vok}" -eq 1 ]; then
            tui_success "Видео YouTube: поток идёт (${base_vkbps} КБ/с)."
        else
            tui_warn "Видео YouTube: поток НЕ идёт (${base_vkbps} КБ/с) — открывается только сайт."
        fi
    fi
    # General selection: when the suite covers both Discord and YouTube, pick
    # the best YouTube pair first and splice it into every candidate below.
    AUTOSELECT_YT_FRAGS=""
    AUTOSELECT_YT_IDX=0
    case " ${hosts} " in
        *discord*)
            catalog_has_video "${hosts}" && autoselect_pick_youtube
            ;;
    esac
    tui_print_result_table_header

    local best_idx=0 best_score=-1 best_fail=999 best_ok=0 best_total=0 i=1
    local name opt ok total score maximum fail apply_failed=0
    local res_file="${Z2M_TMP}/results.$$"
    : > "${res_file}" 2>/dev/null

    while [ "${i}" -le "${total_candidates}" ]; do
        name=$(autoselect_candidate_name "${i}")
        opt=$(autoselect_build_opt "${i}")
        printf "\r\033[K%b[..] Тест: %s [%s/%s]%b" "${YELLOW}" "${name}" "${i}" "${total_candidates}" "${NC}"
        if [ -z "${opt}" ] || ! zapret_set_opt "${opt}"; then
            printf "\r\033[K"
            tui_warn "${name}: не удалось применить; предыдущая конфигурация восстановлена."
            apply_failed=$((apply_failed + 1))
            i=$((i + 1))
            continue
        fi
        result=$(catalog_measure "${hosts}")
        ok=$(echo "${result}" | awk '{print $1 + 0}')
        total=$(echo "${result}" | awk '{print $2 + 0}')
        score=$(echo "${result}" | awk '{print $3 + 0}')
        maximum=$(echo "${result}" | awk '{print $4 + 0}')
        fail=$((total - ok))
        printf "\r\033[K"
        tui_print_result_row "${name}" "${ok}" "${fail}" "${total}"
        printf "%s|%s|%s|%s|%s|%s\n" "${i}" "${name}" "${ok}" "${total}" "${score}" "${fail}" >> "${res_file}"
        if [ "${score}" -gt "${best_score}" ] || {
            [ "${score}" -eq "${best_score}" ] && [ "${fail}" -lt "${best_fail}" ];
        }; then
            best_idx="${i}"; best_score="${score}"; best_fail="${fail}"
            best_ok="${ok}"; best_total="${total}"
        fi
        if [ "${maximum}" -gt 0 ] && [ "${score}" -eq "${maximum}" ] && [ "${fail}" -eq 0 ]; then
            if [ "${Z2M_EARLY_EXIT:-0}" = "1" ] || [ "${Z2M_NONINTERACTIVE:-0}" = "1" ]; then
                tui_success "Найдена оптимальная стратегия (${name}) с результатом 100%!"
                break
            fi
        fi
        i=$((i + 1))
    done
    if [ "${apply_failed}" -gt 0 ]; then
        tui_warn "${apply_failed} стратегий не применились (nfqws2 не запустился). Причина: logread | grep nfqws"
    fi
    if [ "${best_score}" -le 0 ]; then
        rm -f "${res_file}" 2>/dev/null
        tui_error "Ни одна стратегия не прошла проверки. Возвращаем исходную конфигурацию."
        tui_pause
        return 1
    fi

    local best_name
    best_name=$(autoselect_candidate_name "${best_idx}")
    echo ""
    tui_success "Лучший результат: #${best_idx} «${best_name}» (${best_ok}/${best_total}, ошибок: ${best_fail})."

    # Equal results also retain the user's configuration by default.
    if [ "${best_score}" -lt "${base_score}" ] || {
        [ "${best_score}" -eq "${base_score}" ] && [ "${best_fail}" -ge "${base_fail}" ];
    }; then
        tui_warn "Ваша текущая стратегия уже даёт ${base_ok}/${base_total} (ошибок: ${base_fail}) — замена не даст улучшения."
        local answer
        answer=$(tui_prompt "Всё равно выбрать и применить лучшую из перебранных? [y/N]" "N")
        case "${answer}" in
            y|Y|yes|YES) ;;
            *)
                rm -f "${res_file}" 2>/dev/null
                tui_info "Сохраняем текущую конфигурацию."
                tui_pause
                return 0
                ;;
        esac
    fi

    local chosen_idx="${best_idx}"
    if [ "${Z2M_NONINTERACTIVE:-0}" != "1" ] && [ -s "${res_file}" ]; then
        echo ""
        tui_header "Итоги тестирования и выбор стратегии"
        local r_idx r_name r_ok r_tot r_sc r_fl
        while IFS='|' read -r r_idx r_name r_ok r_tot r_sc r_fl; do
            if [ "${r_idx}" = "${best_idx}" ]; then
                printf "  %b%2s. %s [%s/%s доступно] <- Лучшая%b\n" \
                    "${GREEN}${BOLD}" "${r_idx}" "$(tui_pad "${r_name}" 42)" "${r_ok}" "${r_tot}" "${NC}"
            else
                printf "  %2s. %s [%s/%s доступно]\n" \
                    "${r_idx}" "$(tui_pad "${r_name}" 42)" "${r_ok}" "${r_tot}"
            fi
        done < "${res_file}"
        printf "   0. Отмена (оставить текущие настройки)\n\n"
        local user_pick
        user_pick=$(tui_prompt "Выберите номер стратегии для применения" "${best_idx}")
        case "${user_pick}" in
            0)
                rm -f "${res_file}" 2>/dev/null
                tui_info "Выбор отменен. Исходная конфигурация сохранена."
                tui_pause
                return 0
                ;;
            ''|*[!0-9]*)
                chosen_idx="${best_idx}"
                ;;
            *)
                if [ "${user_pick}" -ge 1 ] && [ "${user_pick}" -le "${total_candidates}" ] &&
                   grep -q "^${user_pick}[|]" "${res_file}"; then
                    chosen_idx="${user_pick}"
                else
                    tui_warn "Стратегия #${user_pick} не тестировалась. Применяется рекомендованная (${best_idx})."
                    chosen_idx="${best_idx}"
                fi
                ;;
        esac
    fi
    rm -f "${res_file}" 2>/dev/null

    opt=$(autoselect_build_opt "${chosen_idx}")
    zapret_set_opt "${opt}" || return 1
    z2m_transaction_commit
    tui_success "Применена стратегия: $(autoselect_candidate_name "${chosen_idx}")"
    if [ "${chosen_idx}" -le "${CATALOG_COUNT}" ] && [ "${AUTOSELECT_YT_IDX:-0}" -gt 0 ]; then
        tui_info "YouTube-часть взята из #${AUTOSELECT_YT_IDX} «$(catalog_get_name "${AUTOSELECT_YT_IDX}")»."
    fi
    if catalog_has_video "${hosts}"; then
        local live_video live_ok live_kbps
        live_video=$(probe_youtube_video)
        live_ok=$(echo "${live_video}" | awk '{print $1 + 0}')
        live_kbps=$(echo "${live_video}" | awk '{print $3 + 0}')
        if [ "${live_ok}" -eq 1 ]; then
            tui_success "Видео YouTube воспроизводится (${live_kbps} КБ/с)."
        else
            tui_error "Видео YouTube НЕ воспроизводится (${live_kbps} КБ/с): стратегия открывает сайт, но не поток."
            tui_info "Это не лечится перебором TLS-стратегий. Включите блок QUIC (z2m -q, меню 5, UDP 443), чтобы плеер ушёл на TCP, и повторите."
        fi
    fi
    tui_info "Проверены TCP/TLS; голосовой UDP-трафик проверяйте в Discord."
    tui_pause
}

run_test_current_strategy() {
    tui_banner
    tui_header "Проверка текущей стратегии"
    zapret_is_running || tui_warn "Служба zapret2 остановлена."
    tui_info "Параметры: $(zapret_get_opt)"
    if ! probe_check_deps; then
        tui_error "Не найдены curl или wget — проверка доступа в интернет невозможна!"
        tui_pause
        return 1
    fi
    tui_info "Опрос контрольных доменов (HTTP и TLS 1.2)..."
    printf '%s %s %s %s\n' "$(tui_pad "Хост" 28)" "$(tui_pad "Категория" 20)" "$(tui_pad "HTTP Доступ" 12)" "TLS 1.2"
    printf '%b-------------------------------------------------------------------------%b\n' "${DGRAY}" "${NC}"
    local http_map tls_map h http_res tls_res http_str tls_str
    http_map=$(probe_hosts_map "${DIAGNOSTIC_HOSTS}")
    tls_map=$(probe_hosts_map "${DIAGNOSTIC_HOSTS}" "${Z2M_PROBE_TIMEOUT:-2}" tls12)
    for h in ${DIAGNOSTIC_HOSTS}; do
        http_res=$(echo "${http_map}" | awk -v h="${h}" '$1 == h { print $2 }')
        tls_res=$(echo "${tls_map}" | awk -v h="${h}" '$1 == h { print $2 }')
        if [ "${http_res}" = "1" ]; then
            http_str="${GREEN}$(tui_pad "OK" 12)${NC}"
        else
            http_str="${RED}$(tui_pad "Блок" 12)${NC}"
        fi
        if [ "${tls_res}" = "1" ]; then
            tls_str="${GREEN}OK${NC}"
        else
            tls_str="${RED}Сбой${NC}"
        fi
        printf '%s %s %b %b\n' "$(tui_pad "${h}" 28)" "$(tui_pad "$(probe_get_host_category "${h}")" 20)" "${http_str}" "${tls_str}"
    done
    echo ""
    local video v_ok v_kbps
    video=$(probe_youtube_video)
    v_ok=$(echo "${video}" | awk '{print $1 + 0}')
    v_kbps=$(echo "${video}" | awk '{print $3 + 0}')
    printf "%bПоток видео YouTube:%b " "${BOLD}" "${NC}"
    if [ "${v_ok}" -eq 1 ]; then
        printf "%bOK%b (%s КБ/с)\n" "${GREEN}" "${NC}" "${v_kbps}"
    else
        printf "%bНЕТ%b (%s КБ/с) — страница открывается, ролик не играет\n" "${RED}" "${NC}" "${v_kbps}"
    fi
    tui_pause
}
