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
. "${Z2M_DIR}/modules/flowseal_extra.sh"

run_strategy_autoselect() {
    z2m_run_guarded catalog_autoselect "${ALL_PROBE_HOSTS}" "Автоподбор из каталога"
}

run_flowseal_autoselect() {
    # Локальная нумерация 1–24 совпадает с меню ручного выбора Flowseal.
    local CATALOG_COUNT=0
    z2m_run_guarded catalog_autoselect "$ALL_PROBE_HOSTS" "Подбор только Flowseal" flowseal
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
        printf 'Flowseal 2.0 — %s [экспериментально]' "$(flowseal_get_name "$(( idx - CATALOG_COUNT ))")"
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
        local limit
        limit=$(probe_job_limit)
        if [ "$use" = 1 ] && [ "$limit" -gt 1 ]; then
            ( probe_youtube_video > "$video_file" 2>/dev/null ) &
            video_pid=$!
            limit=$((limit-1))
        fi
        sleep "$Z2M_PROBE_REPEAT_DELAY"
        second=$(Z2M_PROBE_MAX_JOBS="$limit" probe_host_list "$hosts")
        if [ "$use" = 1 ] && [ -z "$video_pid" ]; then video=$(probe_youtube_video); fi
    else
        second="${first}"
    fi

    if [ -n "${video_pid}" ]; then
        wait "${video_pid}" 2>/dev/null
        video=$(cat "${video_file}" 2>/dev/null)
        rm -f "${video_file}" 2>/dev/null
    fi
    if [ -n "${video:-}" ]; then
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

# Build a catalog or Flowseal base option. YouTube add-ons are selected only
# after this base has won the full-host screening.
autoselect_build_opt() {
    local idx="$1"
    if [ "${idx}" -gt "${CATALOG_COUNT}" ]; then
        flowseal_get_opt "$(( idx - CATALOG_COUNT ))"
        return $?
    fi
    catalog_get_opt "${idx}"
}

autoselect_fast_hosts() {
    local hosts="$1" out="" h count=0
    case " ${hosts} " in
        *www.youtube.com*|*googlevideo*) out="www.youtube.com youtubei.googleapis.com" ;;
    esac
    case " ${hosts} " in
        *discord.com*|*gateway.discord.gg*)
            out="${out}${out:+ }discord.com gateway.discord.gg"
            ;;
    esac
    if [ -z "${out}" ]; then
        for h in ${hosts}; do
            out="${out}${out:+ }${h}"
            count=$((count + 1))
            [ "${count}" -lt 4 ] || break
        done
    fi
    printf '%s\n' "${out}"
}

autoselect_fast_measure() {
    probe_hosts_map "$1" "${Z2M_PROBE_TIMEOUT:-2}" | awk '
        { total++; if ($2 == 1) ok++ }
        END { print ok + 0, total + 0, (ok + 0) * 5 }
    '
}

autoselect_write_shortlist() {
    local quick_file="$1" shortlist_file="$2" max="$3"
    LC_ALL=C sort -t '|' -k5,5nr -k6,6n -k1,1n "${quick_file}" |
        awk -F'|' -v max="${max}" 'NR <= max { print $1 }' > "${shortlist_file}"
}

autoselect_print_domain_report() {
    local file="$1" hosts="$2" h stats ok total verdict
    [ -s "${file}" ] || { tui_warn "Отчёт по доменам недоступен."; return 0; }
    echo ""
    tui_header "Результат по доменам"
    for h in ${hosts}; do
        stats=$(awk -v host="${h}" '$1 == host { total++; if ($2 == 1) ok++ } END { print ok + 0, total + 0 }' "${file}")
        ok=$(echo "${stats}" | awk '{print $1 + 0}')
        total=$(echo "${stats}" | awk '{print $2 + 0}')
        if [ "${total}" -eq 0 ]; then verdict="не проверен"
        elif [ "${ok}" -eq "${total}" ]; then verdict="OK (${ok}/${total})"
        elif [ "${ok}" -eq 0 ]; then verdict="Нет ответа ($ok/$total)"
        else verdict="Нестабильно (${ok}/${total})"
        fi
        printf '  %-32s — %s\n' "${h}" "${verdict}"
    done
}

autoselect_youtube_addon_profile() {
    local idx="$1" frag
    frag=$(catalog_get_fragments "${idx}") || return 1
    frag=$(printf '%s\n' "${frag}" | sed -n '5p')
    [ -n "${frag}" ] || return 1
    printf '%s\n' "--filter-tcp=443 --hostlist-domains=googlevideo.com --payload=tls_client_hello ${frag}"
}

autoselect_pick_youtube_addon() {
    local base_opt="$1" hosts="$2" base_video base_ok base_kbps best_ok best_kbps
    local try_ws=0 tested=0 answer profile globals opt video vok kbps i mode name best_opt="$1" best_name="без блока"
    catalog_has_video "${hosts}" || return 0

    if [ "${Z2M_NONINTERACTIVE:-0}" != 1 ]; then
        answer=$(tui_prompt "Проверить три YouTube WS режима? Они включают TCP keepalive на 443 и могут нагрузить роутер [y/N]" "N")
        case "${answer}" in y|Y|yes|YES) try_ws=1 ;; esac
    fi
    base_video=$(probe_youtube_video)
    base_ok=$(echo "${base_video}" | awk '{print $1 + 0}')
    base_kbps=$(echo "${base_video}" | awk '{print $3 + 0}')
    best_ok="${base_ok}"; best_kbps="${base_kbps}"
    tui_info "Базовая YouTube-проверка: ${base_kbps} КБ/с; выбираю отдельный Googlevideo профиль только при необходимости."

    if [ "${base_ok}" -ne 1 ]; then
        tui_info "Проверяю 8 отдельных Googlevideo-профилей после выбора базовой стратегии..."
        i=10
        while [ "${i}" -le 17 ]; do
            profile=$(autoselect_youtube_addon_profile "${i}") || { i=$((i + 1)); continue; }
            globals=$(combo_blob_args) || return 1
            opt=$(flowseal_compose_opt "${base_opt}" "${globals}" "${profile}") || { i=$((i + 1)); continue; }
            name="Googlevideo: $(catalog_get_name "${i}")"
            if zapret_set_opt "${opt}" "$(flowseal_keepalive_for_opt "${opt}")" >/dev/null 2>&1; then
                tested=1
                video=$(probe_youtube_video)
                vok=$(echo "${video}" | awk '{print $1 + 0}')
                kbps=$(echo "${video}" | awk '{print $3 + 0}')
                printf '  %-50s — %s КБ/с%s\n' "${name}" "${kbps}" "$([ "${vok}" -eq 1 ] && echo ' (видео OK)' || echo '')"
                if [ "${vok}" -gt "${best_ok}" ] || {
                    [ "${vok}" -eq "${best_ok}" ] && [ "${kbps}" -gt "${best_kbps}" ];
                }; then
                    best_ok="${vok}"; best_kbps="${kbps}"; best_opt="${opt}"; best_name="${name}"
                fi
            else
                printf '  %-50s — не применился\n' "${name}"
            fi
            i=$((i + 1))
        done
    fi

    if [ "${try_ws}" -eq 1 ]; then
        flowseal_ws_ready || {
            tui_warn "Lua-модули YouTube WS недоступны; эти режимы пропускаю."
            try_ws=0
        }
    fi
    if [ "${try_ws}" -eq 1 ]; then
        tui_warn "Тестирую YouTube WS с NFQWS2_PORTS_TCP_KEEPALIVE=443; на слабом роутере возможен рост нагрузки."
        for mode in ws-fake ws-disorder ws-disorder2; do
            opt=$(flowseal_with_ws "$base_opt" "$mode") || continue
            if zapret_set_opt "${opt}" 443 >/dev/null 2>&1; then
                tested=1
                video=$(probe_youtube_video)
                vok=$(echo "${video}" | awk '{print $1 + 0}')
                kbps=$(echo "${video}" | awk '{print $3 + 0}')
                name="YouTube WS: $(flowseal_ws_mode_label "${mode}")"
                printf '  %-50s — %s КБ/с%s\n' "${name}" "${kbps}" "$([ "${vok}" -eq 1 ] && echo ' (видео OK)' || echo '')"
                if [ "${vok}" -gt "${best_ok}" ] || {
                    [ "${vok}" -eq "${best_ok}" ] && [ "${kbps}" -gt "${best_kbps}" ];
                }; then
                    best_ok="${vok}"; best_kbps="${kbps}"; best_opt="${opt}"; best_name="${name}"
                fi
            else
                printf '  %-50s — не применился\n' "YouTube WS: $(flowseal_ws_mode_label "${mode}")"
            fi
        done
    fi

    if [ "${best_opt}" != "${base_opt}" ]; then
        [ "$(zapret_get_opt)" = "${best_opt}" ] ||
            zapret_set_opt "${best_opt}" "$(flowseal_keepalive_for_opt "${best_opt}")" || return 1
        tui_success "YouTube-блок: ${best_name} (${best_kbps} КБ/с)."
    else
        if [ "${tested}" -eq 1 ] && [ "$(zapret_get_opt)" != "${base_opt}" ]; then
            zapret_set_opt "${base_opt}" "$(flowseal_keepalive_for_opt "${base_opt}")" || return 1
        fi
        tui_info "Отдельный YouTube-блок не улучшил результат; оставлена базовая стратегия."
    fi
}

autoselect_flowseal_finalists() {
    local hosts="$1" shortlist="$2" results="$3" base_vok="$4" gf="$5"
    local idx name base mode opt ok total score maximum vok kbps fail row=0 choice line mark
    local ranked="$results.ranked"
    while IFS= read -r idx; do
        name=$(flowseal_get_name "$idx") || return 1
        base=$(flowseal_get_opt "$idx") || return 1
        for mode in off ws-fake ws-disorder ws-disorder2; do
            printf '  #%s %s · %s — ' "$idx" "$name" "$(flowseal_ws_mode_label "$mode")"
            opt=$(flowseal_with_ws "$base" "$mode") || return 1
            if ! zapret_set_opt "$opt" "$(flowseal_keepalive_for_opt "$opt")"; then
                tui_warn "Не удалось применить, пропускаю."
                printf '%s|%s|-1|0|0|0|0|0\n' "$idx" "$mode" >> "$results" || return 1
                continue
            fi
            read -r ok total score maximum vok kbps <<EOF
$(catalog_measure "$hosts")
EOF
            printf '%s/%s, %s КБ/с\n' "$ok" "$total" "$kbps"
            printf '%s|%s|%s|%s|%s|%s|%s|%s\n' "$idx" "$mode" "$vok" "$score" "$((total-ok))" "$kbps" "$ok" "$total" >> "$results" || return 1
        done
    done < "$shortlist"
    # Приоритет у рабочего видео, затем у баллов, числа ошибок и скорости.
    LC_ALL=C sort -t '|' -k3,3nr -k4,4nr -k5,5n -k6,6nr -k1,1n -k2,2 "$results" > "$ranked" || return 1
    tui_header "Итоги Flowseal · GameFilter $gf"
    printf '  №   Сборка Flowseal                   YouTube WS          Успехи   Видео\n'
    while IFS='|' read -r idx mode vok score fail kbps ok total; do
        name="#$idx $(flowseal_get_name "$idx")"
        mode=$(tui_pad "$(flowseal_ws_mode_label "$mode")" 18)
        if [ "$score" -eq 0 ]; then
            mark="нет ответа"
            [ "$vok" != -1 ] || mark="сбой запуска"
            printf '  —   %-32s  %s  %s\n' "$name" "$mode" "$mark"
            continue
        fi
        row=$((row+1))
        mark=""
        [ "$vok" = 1 ] || mark=" · видео не прошло"
        [ "$row" != 1 ] || mark="$mark  ← лучший результат"
        printf ' %2s.  %-32s  %s  %5s  %5s КБ/с%s\n' "$row" "$name" "$mode" "$ok/$total" "$kbps" "$mark"
    done < "$ranked"
    if [ "$row" = 0 ]; then
        tui_error "Ни один вариант Flowseal не прошёл проверку. Возвращаю исходные настройки."
        return 1
    fi
    printf '  0.  Отмена и возврат исходных настроек\n'
    while :; do
        choice=$(tui_prompt "Выберите строку для применения (1–$row) или 0 для отмены" "0")
        case "$choice" in
            0) tui_info "Отменено. Возвращаю исходные настройки."; return 0 ;;
            ''|*[!0-9]*) ;;
            *) [ "$choice" -ge 1 ] 2>/dev/null && [ "$choice" -le "$row" ] && break ;;
        esac
        tui_warn "Укажите номер строки из таблицы."
    done
    line=$(sed -n "${choice}p" "$ranked") || return 1
    idx=${line%%|*}
    mode=${line#*|}; mode=${mode%%|*}
    base=$(flowseal_get_opt "$idx") || return 1
    opt=$(flowseal_with_ws "$base" "$mode") || return 1
    zapret_set_opt "$opt" "$(flowseal_keepalive_for_opt "$opt")" || return 1
    tui_info "Выбрано #$idx $(flowseal_get_name "$idx") · GameFilter $gf · $(flowseal_ws_mode_label "$mode")"
    autoselect_finish "$hosts" "$base_vok"
}

catalog_autoselect() {
    local hosts="$1" title="$2" scope="${3:-all}" gf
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
    if [ "$scope" = flowseal ]; then
        flowseal_ws_ready || { tui_error "Для подбора нужны оба Lua-модуля YouTube WS. Обновите Z2-Manager."; return 1; }
        tui_info "Проверю $FLOWSEAL_COUNT сборки Flowseal. У четырёх лидеров сравню три режима YouTube WS и вариант без WS."
        tui_warn "WS включает TCP keepalive на порту 443. Нагрузка может вырасти. Проверка сайтов и видео не измеряет качество связи в игре."
        gf=$(flowseal_prompt_gamefilter) || return 0
    fi
    zapret_sync_fake_blobs || { tui_error "Не удалось синхронизировать файлы фейков!"; tui_pause; return 1; }
    zapret_sync_hostlists 0 || { tui_error "Не удалось синхронизировать списки хостов!"; tui_pause; return 1; }

    local baseline result base_ok base_total base_score base_fail base_vok base_vkbps
    tui_info "Проверка текущей конфигурации (2 повтора)..."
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
    if [ "$scope" = flowseal ]; then
        tui_info "Только Flowseal · GameFilter $gf. До выбора результата изменения временные."
        flowseal_prepare_gamefilter_ports "$gf" || { tui_error "Не удалось настроить порты GameFilter."; return 1; }
    elif [ "${FLOWSEAL_COUNT:-0}" -gt 0 ]; then
        tui_info "В переборе ${total_candidates} стратегий: каталог (${CATALOG_COUNT}) + Flowseal 2.0 (${FLOWSEAL_COUNT})."
    fi
    if catalog_has_video "${hosts}"; then
        if [ "${base_vok}" -eq 1 ]; then
            tui_success "Видео YouTube: поток идёт (${base_vkbps} КБ/с)."
        else
            tui_warn "Проверка видео не прошла ($base_vkbps КБ/с)."
        fi
    fi
    local fast_hosts quick_file shortlist_file res_file map_dir
    fast_hosts=$(autoselect_fast_hosts "${hosts}")
    quick_file="${Z2M_TMP}/quick-results.$$"
    shortlist_file="${Z2M_TMP}/shortlist.$$"
    res_file="${Z2M_TMP}/results.$$"
    map_dir="${Z2M_TMP}/domains.$$"
    mkdir -p "${map_dir}" || return 1
    : > "${quick_file}"; : > "${res_file}"
    tui_info "Быстрый проход: ${fast_hosts}. Повторные проверки и видео — только у четырёх лидеров."

    local i=1 name opt quick fast_ok fast_total fast_score fast_fail apply_failed=0
    while [ "${i}" -le "${total_candidates}" ]; do
        name=$(autoselect_candidate_name "${i}")
        opt=$(autoselect_build_opt "${i}")
        printf "\r\033[K%b[..] Быстрый тест: %s [%s/%s]%b" "${YELLOW}" "${name}" "${i}" "${total_candidates}" "${NC}"
        if [ -z "${opt}" ] || ! zapret_set_opt "${opt}" "$(flowseal_keepalive_for_opt "${opt}")"; then
            printf "\r\033[K"
            tui_warn "${name}: не удалось применить; предыдущая конфигурация восстановлена."
            apply_failed=$((apply_failed + 1))
            i=$((i + 1))
            continue
        fi
        quick=$(autoselect_fast_measure "${fast_hosts}")
        fast_ok=$(echo "${quick}" | awk '{print $1 + 0}')
        fast_total=$(echo "${quick}" | awk '{print $2 + 0}')
        fast_score=$(echo "${quick}" | awk '{print $3 + 0}')
        fast_fail=$((fast_total - fast_ok))
        printf '%s|%s|%s|%s|%s|%s\n' \
            "${i}" "${name}" "${fast_ok}" "${fast_total}" "${fast_score}" "${fast_fail}" >> "${quick_file}"
        printf "\r\033[K%b[..] Быстрый проход: %s [%s/%s] доступно%b" \
            "${YELLOW}" "${name}" "${fast_ok}" "${fast_total}" "${NC}"
        i=$((i + 1))
    done
    if [ "${apply_failed}" -gt 0 ]; then
        tui_warn "${apply_failed} стратегий не применились (nfqws2 не запустился). Причина: logread | grep nfqws"
    fi
    printf "\r\033[K"
    [ -s "${quick_file}" ] || {
        tui_error "Ни одна стратегия не применилась. Возвращаем исходную конфигурацию."
        tui_pause
        return 1
    }

    local shortlist_size=4 candidate_count
    candidate_count=$(wc -l < "${quick_file}" | tr -d ' ')
    [ "${candidate_count}" -le "${shortlist_size}" ] || candidate_count="${shortlist_size}"
    autoselect_write_shortlist "${quick_file}" "${shortlist_file}" "${candidate_count}"
    if [ "$scope" = flowseal ]; then
        autoselect_flowseal_finalists "$hosts" "$shortlist_file" "$res_file" "$base_vok" "$gf"
        return $?
    fi
    tui_print_result_table_header

    local best_idx=0 best_score=-1 best_fail=999 best_ok=0 best_total=0
    local score maximum fail map_file saved_map_log="${PROBE_MAP_LOG:-}"
    while IFS= read -r i; do
        [ -n "${i}" ] || continue
        name=$(autoselect_candidate_name "${i}")
        opt=$(autoselect_build_opt "${i}")
        printf "\r\033[K%b[..] Точная проверка: %s%b" "${YELLOW}" "${name}" "${NC}"
        if [ -z "${opt}" ] || ! zapret_set_opt "${opt}" "$(flowseal_keepalive_for_opt "${opt}")"; then
            printf "\r\033[K"
            tui_warn "${name}: не удалось применить; предыдущая конфигурация восстановлена."
            apply_failed=$((apply_failed + 1))
            continue
        fi
        map_file="${map_dir}/${i}.log"
        : > "${map_file}"
        PROBE_MAP_LOG="${map_file}"; export PROBE_MAP_LOG
        result=$(catalog_measure "${hosts}")
        if [ -n "${saved_map_log}" ]; then PROBE_MAP_LOG="${saved_map_log}"; export PROBE_MAP_LOG
        else unset PROBE_MAP_LOG
        fi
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
        if [ "${maximum}" -gt 0 ] && [ "${score}" -eq "${maximum}" ] && [ "${fail}" -eq 0 ] &&
           { [ "${Z2M_EARLY_EXIT:-0}" = "1" ] || [ "${Z2M_NONINTERACTIVE:-0}" = "1" ]; }; then
            tui_success "Найдена оптимальная стратегия (${name}) с результатом 100%!"
            break
        fi
    done < "${shortlist_file}"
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
    autoselect_print_domain_report "${map_dir}/${best_idx}.log" "${hosts}"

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
    zapret_set_opt "${opt}" "$(flowseal_keepalive_for_opt "${opt}")" || return 1
    tui_success "Применена базовая стратегия: $(autoselect_candidate_name "${chosen_idx}")"
    autoselect_pick_youtube_addon "${opt}" "${hosts}" || return 1
    autoselect_finish "$hosts" "$base_vok"
}

autoselect_finish() {
    local hosts="$1" base_vok="$2"
    local final_map_file="${map_dir}/final.log" saved_map_log="${PROBE_MAP_LOG:-}" final_map
    : > "${final_map_file}"
    PROBE_MAP_LOG="${final_map_file}"; export PROBE_MAP_LOG
    final_map=$(probe_hosts_map "${hosts}")
    if [ -n "${saved_map_log}" ]; then PROBE_MAP_LOG="${saved_map_log}"; export PROBE_MAP_LOG
    else unset PROBE_MAP_LOG
    fi
    autoselect_print_domain_report "$final_map_file" "$hosts"
    if ! printf '%s\n' "$final_map" | awk '$2 == 1 {ok=1} END {exit !ok}'; then
        tui_error "Ни один хост не прошёл итоговую проверку. Возвращаю исходные настройки."
        return 1
    fi
    if catalog_has_video "${hosts}"; then
        local live_video live_ok live_kbps
        live_video=$(probe_youtube_video)
        live_ok=$(echo "${live_video}" | awk '{print $1 + 0}')
        live_kbps=$(echo "${live_video}" | awk '{print $3 + 0}')
        if [ "${live_ok}" -eq 1 ]; then
            tui_success "Видео YouTube воспроизводится (${live_kbps} КБ/с)."
        else
            tui_warn "Итоговая проверка видео не прошла ($live_kbps КБ/с). Причина неизвестна."
            if [ "$base_vok" = 1 ]; then
                tui_error "До подбора видео проходило проверку. Возвращаю исходные настройки."
                return 1
            fi
        fi
    fi
    tui_info "Проверены TCP/TLS; голосовой UDP-трафик проверяйте в Discord."
    z2m_transaction_commit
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
