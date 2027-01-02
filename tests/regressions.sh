#!/bin/sh
# Sourced by run.sh. Every scenario runs in a subshell and only touches TMP_ROOT.
. "${ROOT}/modules/autoselect.sh"
. "${ROOT}/modules/generator.sh"
. "${ROOT}/modules/discord_fix.sh"
. "${ROOT}/modules/dns.sh"
. "${ROOT}/strategies/flowseal.sh"

fixture() {
    CASE_DIR=$(mktemp -d "${TMP_ROOT}/case.XXXXXX") || exit 1
    sh -c 'echo "$PPID"' > "${CASE_DIR}/pid"
    read -r CASE_PID < "${CASE_DIR}/pid"
    ZAPRET2_DIR="${CASE_DIR}/zapret2"
    ZAPRET2_CONFIG="${ZAPRET2_DIR}/config"
    ZAPRET2_IPSET_DIR="${ZAPRET2_DIR}/ipset"
    ZAPRET2_FAKE_DIR="${ZAPRET2_DIR}/files/fake"
    ZAPRET2_SYNC="${CASE_DIR}/no-sync"
    ZAPRET2_INIT="${CASE_DIR}/no-init"
    UCI_CONFIG="${CASE_DIR}/no-uci"
    CUSTOM_D_DIR="${ZAPRET2_DIR}/init.d/openwrt/custom.d"
    CUSTOM_SCRIPT_50="${CUSTOM_D_DIR}/50-script.sh"
    Z2M_TMP="${CASE_DIR}/runtime"
    Z2M_NONINTERACTIVE=1
    Z2M_GUARDED=0
    FAIL_RESTART=0 FAIL_AT=0 FAIL_RESTORE=0 SIGNAL_AT=0 SIGNAL_NAME=TERM
    mkdir -p "${CUSTOM_D_DIR}" "${Z2M_TMP}"
    printf 'NFQWS2_OPT="original"\nNFQWS2_PORTS_TCP="80,443"\nNFQWS2_PORTS_UDP="443"\nDISABLE_CUSTOM="1"\n' > "${ZAPRET2_CONFIG}"
    cp "${ZAPRET2_CONFIG}" "${CASE_DIR}/original"
    echo running > "${CASE_DIR}/status"
    echo 0 > "${CASE_DIR}/restarts"
    sleep() { :; }
    tui_banner() { :; }
    tui_header() { :; }
    tui_info() { :; }
    tui_warn() { :; }
    tui_error() { :; }
    tui_success() { :; }
    tui_pause() { :; }
    tui_print_result_table_header() { :; }
    tui_print_result_row() { :; }
    zapret_is_installed() { return 0; }
    zapret_is_running() { [ "$(cat "${CASE_DIR}/status")" = running ]; }
    zapret_stop() { echo stopped > "${CASE_DIR}/status"; }
    zapret_start() {
        [ "${FAIL_RESTORE}" -eq 0 ] || return 1
        echo running > "${CASE_DIR}/status"
    }
    zapret_restart() {
        local n
        n=$(( $(cat "${CASE_DIR}/restarts") + 1 ))
        echo "${n}" > "${CASE_DIR}/restarts"
        if [ "${SIGNAL_AT}" -eq "${n}" ]; then
            kill -"${SIGNAL_NAME}" "${CASE_PID}"
            # Keep the worker alive until the parent forwards the signal.
            command sleep 0.1
        fi
        if [ "${FAIL_RESTART}" -eq 1 ] || [ "${FAIL_AT}" -eq "${n}" ]; then
            echo stopped > "${CASE_DIR}/status"
            return 1
        fi
        echo running > "${CASE_DIR}/status"
    }
}

rollback_failed_apply() (
    fixture
    [ "${1:-running}" = running ] || echo stopped > "${CASE_DIR}/status"
    FAIL_RESTART=1
    ! zapret_set_opt candidate || return 1
    cmp -s "${ZAPRET2_CONFIG}" "${CASE_DIR}/original" &&
        [ "$(cat "${CASE_DIR}/status")" = "${1:-running}" ] &&
        [ ! -e "${Z2M_TMP}/operation.lock" ]
)
check "failed apply restores options, ports and running state" rollback_failed_apply running
check "failed apply restores originally stopped state" rollback_failed_apply stopped

rollback_failed_ports() (
    fixture
    FAIL_RESTART=1
    ! zapret_set_ports "80,8443" "443,9000" || return 1
    cmp -s "${ZAPRET2_CONFIG}" "${CASE_DIR}/original"
)
check "failed port change restores full configuration" rollback_failed_ports

successful_ports() (
    fixture
    zapret_set_ports "80,8443" "443,9000" &&
        [ "$(zapret_get_ports_tcp)" = 80,8443 ] && [ "$(zapret_get_ports_udp)" = 443,9000 ]
)
check "successful manual port change commits the new values" successful_ports

invalid_apply_is_readonly() (
    fixture
    zapret_set_opt 'bad"quote'
    [ "$?" -eq 2 ] || return 1
    zapret_set_ports '70000' '443'
    [ "$?" -eq 2 ] && cmp -s "${ZAPRET2_CONFIG}" "${CASE_DIR}/original" &&
        [ "$(cat "${CASE_DIR}/restarts")" -eq 0 ]
)
check "invalid options/ports fail before service changes" invalid_apply_is_readonly

shell_metacharacters_rejected() (
    fixture
    local bad
    for bad in 'x"y' 'x$(id)' 'x`id`' 'x\y' "$(printf 'x\ny')" "$(printf 'x\ry')"; do
        zapret_set_opt "${bad}"
        [ "$?" -eq 2 ] || return 1
    done
    cmp -s "${ZAPRET2_CONFIG}" "${CASE_DIR}/original" &&
        [ "$(cat "${CASE_DIR}/restarts")" -eq 0 ]
)
check "options with shell metacharacters are rejected before any change" shell_metacharacters_rejected

force_sync_keeps_user_exclusions() (
    fixture
    mkdir -p "${ZAPRET2_IPSET_DIR}"
    printf 'my.example\n' > "${ZAPRET2_IPSET_DIR}/zapret-hosts-user-exclude.txt"
    printf 'stale.example\n' > "${ZAPRET2_IPSET_DIR}/zapret-hosts-youtube.txt"
    zapret_sync_hostlists 1 || return 1
    grep -qx 'my.example' "${ZAPRET2_IPSET_DIR}/zapret-hosts-user-exclude.txt" &&
        ! grep -qx 'stale.example' "${ZAPRET2_IPSET_DIR}/zapret-hosts-youtube.txt"
)
check "forced hostlist sync keeps user exclusions" force_sync_keeps_user_exclusions

rollback_preserves_backup() (
    fixture
    FAIL_RESTART=1 FAIL_RESTORE=1
    ! zapret_set_opt candidate || return 1
    find "${Z2M_TMP}" -name recovery-failed | grep -q . &&
        find "${Z2M_TMP}" -name config | grep -q .
)
check "failed recovery retains snapshots for manual restoration" rollback_preserves_backup

snapshot_exact_config() (
    fixture
    printf 'export NFQWS2_OPT="first\nsecond"\nOTHER="literal \\$value"\n' > "${ZAPRET2_CONFIG}"
    cp "${ZAPRET2_CONFIG}" "${CASE_DIR}/original"
    local saved
    saved=$(zapret_backup_config) || return 1
    echo damaged > "${ZAPRET2_CONFIG}"
    zapret_restore_config "${saved}" && cmp -s "${ZAPRET2_CONFIG}" "${CASE_DIR}/original"
)
check "snapshot preserves multiline/exported flat config byte-for-byte" snapshot_exact_config

snapshot_uci_and_flat() (
    fixture
    UCI_CONFIG="${CASE_DIR}/uci"
    printf "package zapret2\nconfig zapret2 'config'\noption NFQWS2_OPT 'original'\n" > "${UCI_CONFIG}"
    cp "${UCI_CONFIG}" "${CASE_DIR}/original-uci"
    uci() {
        case "$1" in
            export) cat "${UCI_CONFIG}" ;;
            import) cat > "${UCI_CONFIG}" ;;
            commit) return 0 ;;
            *) return 1 ;;
        esac
    }
    local saved
    saved=$(zapret_backup_config) || return 1
    echo damaged > "${UCI_CONFIG}"
    echo damaged > "${ZAPRET2_CONFIG}"
    zapret_restore_config "${saved}" &&
        cmp -s "${UCI_CONFIG}" "${CASE_DIR}/original-uci" &&
        cmp -s "${ZAPRET2_CONFIG}" "${CASE_DIR}/original"
)
check "snapshot restores both UCI and flat config" snapshot_uci_and_flat

vpn_state_snapshot_roundtrip() (
    fixture
    local state backup
    state="${ZAPRET2_DIR}/.z2m-vpn-ports"
    printf '443|443,51820\n' > "${state}" || return 1
    backup=$(zapret_backup_config) || return 1
    printf '80|80,51820\n' > "${state}" || return 1
    zapret_restore_config "${backup}" &&
        [ "$(cat "${state}")" = '443|443,51820' ]
)
check "transaction snapshot restores WireGuard UDP port state" vpn_state_snapshot_roundtrip

selector_fixture() {
    CATALOG_COUNT=1
    FLOWSEAL_COUNT=0
    catalog_get_name() { echo candidate; }
    catalog_get_opt() { echo candidate; }
    probe_youtube_video() { echo '1 262144 800'; }
    probe_host_list() {
        if grep -q 'NFQWS2_OPT="original"' "${ZAPRET2_CONFIG}"; then
            echo '0 1 0 5'
        else
            echo '1 1 5 5'
        fi
    }
}

generator_fixture() {
    CANDIDATES_COUNT=1
    get_candidate_name() { echo candidate; }
    get_candidate_tls() { echo safe; }
    is_gateway_friendly() { return 0; }
    combo_build_single_test_args() { echo single; }
    combo_build_args() { echo "pair:$1:$2"; }
    probe_http_reach() { return 0; }
    probe_fast_tls() { return 0; }
    probe_youtube_video() { echo '1 262144 800'; }
    probe_host_list() {
        if grep -q 'NFQWS2_OPT="original"' "${ZAPRET2_CONFIG}"; then
            echo '0 3 0 15'
        else
            echo '3 3 15 15'
        fi
    }
}

cancel_workflow() (
    fixture
    selector_fixture
    SIGNAL_AT="$2" SIGNAL_NAME="${3:-TERM}"
    [ "$1" != run_strategy_generator ] || generator_fixture
    "$1" >/dev/null 2>&1
    local rc=$?
    case "${SIGNAL_NAME}" in INT) [ "${rc}" -eq 130 ] ;; HUP) [ "${rc}" -eq 129 ] ;; *) [ "${rc}" -eq 143 ] ;; esac || return 1
    cmp -s "${ZAPRET2_CONFIG}" "${CASE_DIR}/original" &&
        [ "$(cat "${CASE_DIR}/status")" = running ] &&
        [ ! -e "${Z2M_TMP}/operation.lock" ]
)
for mode in run_strategy_autoselect run_test_youtube_only run_test_discord_only; do
    check "${mode}: signal during first apply rolls back and fails CLI" cancel_workflow "${mode}" 1
    check "${mode}: signal during final apply rolls back" cancel_workflow "${mode}" 3
done
check "generator: signal during first apply rolls back" cancel_workflow run_strategy_generator 1
check "generator: signal during final apply rolls back" cancel_workflow run_strategy_generator 3
check "Ctrl+C returns 130 after complete recovery" cancel_workflow run_strategy_autoselect 1 INT
check "SIGHUP returns 129 after complete recovery" cancel_workflow run_strategy_autoselect 2 HUP

failed_final_apply() (
    fixture
    selector_fixture
    FAIL_AT="$2"
    [ "$1" != run_strategy_generator ] || generator_fixture
    ! "$1" >/dev/null 2>&1 && cmp -s "${ZAPRET2_CONFIG}" "${CASE_DIR}/original"
)
check "selector final restart failure restores the workflow's original config" failed_final_apply run_strategy_autoselect 3
check "generator final restart failure restores the workflow's original config" failed_final_apply run_strategy_generator 3

selector_keeps_baseline() (
    fixture
    selector_fixture
    probe_host_list() {
        if grep -q 'NFQWS2_OPT="original"' "${ZAPRET2_CONFIG}"; then
            echo '2 3 10 15'
        else
            echo "1 3 ${CANDIDATE_SCORE:-5} 15"
        fi
    }
    CANDIDATE_SCORE="$1"
    "$2" >/dev/null 2>&1 && cmp -s "${ZAPRET2_CONFIG}" "${CASE_DIR}/original"
)
for mode in run_strategy_autoselect run_test_youtube_only run_test_discord_only; do
    check "${mode}: worse result keeps baseline by default" selector_keeps_baseline 5 "${mode}"
    check "${mode}: equal result keeps baseline by default" selector_keeps_baseline 10 "${mode}"
done

selector_scores_video_stream() (
    fixture
    probe_host_list() { echo '3 3 15 15'; }
    probe_youtube_video() { echo '1 262144 800'; }
    local out
    out=$(catalog_measure "www.youtube.com")
    [ "$(echo "${out}" | awk '{print $1, $2, $3, $4}')" = "8 8 40 40" ] || return 1
    probe_youtube_video() { echo '0 1024 8'; }
    out=$(catalog_measure "www.youtube.com")
    [ "$(echo "${out}" | awk '{print $1, $2, $3, $4, $5}')" = "6 8 30 40 0" ]
)
check "catalog counts a playable stream as a full check and a throttled one as a failure" selector_scores_video_stream

generator_fallback() (
    fixture
    generator_fixture
    CANDIDATES_COUNT=2
    get_candidate_tls() { if [ "$1" = 1 ]; then echo unsafe; else echo safe; fi; }
    is_gateway_friendly() { [ "$1" = safe ]; }
    probe_http_reach() { grep -q 'NFQWS2_OPT="unsafe"' "${ZAPRET2_CONFIG}"; }
    probe_fast_tls() { probe_http_reach; }
    combo_build_single_test_args() { echo "$1"; }
    probe_host_list() {
        case "$(zapret_get_opt)" in
            pair:unsafe:unsafe) echo '2 3 10 15' ;;
            *) echo '0 3 0 15' ;;
        esac
    }
    run_strategy_generator >/dev/null 2>&1 && [ "$(zapret_get_opt)" = pair:unsafe:unsafe ]
)
check "generator falls back to working non-GW candidate, ignoring zero scores" generator_fallback

generator_all_pairs() (
    fixture
    generator_fixture
    CANDIDATES_COUNT=3
    get_candidate_tls() { echo "c$1"; }
    combo_build_single_test_args() { echo "$1"; }
    # Do not allow Pass 1 to claim a perfect universal candidate.
    probe_fast_tls() { return 1; }
    probe_http_reach() {
        case "$1" in discord.com|www.youtube.com) return 0 ;; *) return 1 ;; esac
    }
    probe_host_list() {
        case "$(zapret_get_opt)" in
            pair:c3:c3) echo '2 3 10 15' ;;
            pair:*) echo '1 3 5 15' ;;
            *) echo '0 3 0 15' ;;
        esac
    }
    run_strategy_generator >/dev/null 2>&1 &&
        [ "$(zapret_get_opt)" = pair:c3:c3 ] &&
        [ "$(cat "${CASE_DIR}/restarts")" -eq 13 ]
)
check "generator tests all nine pairs including the third Discord candidate" generator_all_pairs

generator_prefers_video_candidate() (
    fixture
    generator_fixture
    CANDIDATES_COUNT=2
    get_candidate_tls() { echo "c$1"; }
    combo_build_single_test_args() { echo "$1"; }
    # Both candidates open the page; only c2 actually streams video.
    probe_youtube_video() {
        case "$(zapret_get_opt)" in
            *c2*) echo '1 262144 800' ;;
            *) echo '0 0 0' ;;
        esac
    }
    run_strategy_generator >/dev/null 2>&1 &&
        [ "$(zapret_get_opt)" = "pair:c2:c2" ]
)
check "generator does not pick a candidate whose page works but video does not" generator_prefers_video_candidate

# ---------------------------------------------------------------------------
# BlockCheck2 integration (advanced menu)
# ---------------------------------------------------------------------------

blockcheck_path_finds_package_script() (
    fixture
    : > "${ZAPRET2_DIR}/blockcheck2.sh"
    mkdir -p "${ZAPRET2_DIR}/blockcheck2.d" "${ZAPRET2_DIR}/common"
    : > "${ZAPRET2_DIR}/common/base.sh"
    [ "$(blockcheck_path)" = "${ZAPRET2_DIR}/blockcheck2.sh" ] && blockcheck_ready
)
check "BlockCheck2 is discovered in the zapret2 package with its dependencies" blockcheck_path_finds_package_script

blockcheck_missing_deps_reported() (
    fixture
    : > "${ZAPRET2_DIR}/blockcheck2.sh"
    [ "$(blockcheck_path)" = "${ZAPRET2_DIR}/blockcheck2.sh" ] || return 1
    blockcheck_ready && return 1
    blockcheck_missing_reason | grep -q "blockcheck2.d"
)
check "BlockCheck2 without test definitions is reported instead of run" blockcheck_missing_deps_reported

blockcheck_domain_filter() (
    blockcheck_valid_domains "www.youtube.com discord.com" &&
        blockcheck_valid_domains "rutracker.org/forum/index.php" &&
        ! blockcheck_valid_domains "evil; rm -rf /" &&
        ! blockcheck_valid_domains 'a$(id)'
)
check "BlockCheck2 target domains reject shell metacharacters" blockcheck_domain_filter

blockcheck_reads_strategy_lines() (
    fixture
    printf '%s\n' \
        'pktws_check_https_tls12: nfqws2 strategy for ipv4 www.youtube.com not found' \
        '!!!!! pktws_check_https_tls12: working strategy found for ipv4 www.youtube.com : nfqws2 --lua-desync=fake:blob=tls_google:repeats=6 !!!!!' \
        > "${CASE_DIR}/bc.log"
    blockcheck_found_strategies "${CASE_DIR}/bc.log" | grep -q -- '--lua-desync=fake:blob=tls_google'
)
check "BlockCheck2 report exposes the working strategy lines" blockcheck_reads_strategy_lines

blockcheck_worker_propagates_failure() (
    fixture
    BLOCKCHECK_LOG="${CASE_DIR}/bc.log"
    mkdir -p "${ZAPRET2_DIR}/blockcheck2.d" "${ZAPRET2_DIR}/common"
    : > "${ZAPRET2_DIR}/common/base.sh"
    printf '#!/bin/sh\necho fake blockcheck\nexit 7\n' > "${ZAPRET2_DIR}/blockcheck2.sh"
    ! blockcheck_worker "www.youtube.com" "quick" >/dev/null 2>&1 || return 1
    [ -s "${CASE_DIR}/bc.log" ]
)
check "BlockCheck2 failure code is not masked by the log redirect" blockcheck_worker_propagates_failure

blockcheck_menu_restores_service() (
    fixture
    BLOCKCHECK_LOG="${CASE_DIR}/bc.log"
    Z2M_NONINTERACTIVE=1
    mkdir -p "${ZAPRET2_DIR}/blockcheck2.d" "${ZAPRET2_DIR}/common"
    : > "${ZAPRET2_DIR}/common/base.sh"
    printf '#!/bin/sh\necho "!!!!! pktws: working strategy found for ipv4 x : nfqws2 --lua-desync=fake !!!!!"\necho done\n' \
        > "${ZAPRET2_DIR}/blockcheck2.sh"
    run_blockcheck_menu >/dev/null 2>&1 || return 1
    [ "$(cat "${CASE_DIR}/status")" = running ] && grep -q 'done' "${CASE_DIR}/bc.log"
)
check "BlockCheck2 menu stops zapret2, runs the test and restores the service" blockcheck_menu_restores_service

# ---------------------------------------------------------------------------
# Custom strategy lab
# ---------------------------------------------------------------------------

custom_strategy_names_parsed() (
    names=$(custom_strategy_desync_names \
        '--filter-tcp=443 --lua-desync=fake:blob=tls_google --lua-desync=multisplit:pos=1' \
        | tr '\n' ' ')
    [ "${names% }" = "fake multisplit" ]
)
check "custom strategy lab reads every --lua-desync function name" custom_strategy_names_parsed

custom_strategy_unknown_flagged() (
    fixture
    mkdir -p "${ZAPRET2_DIR}/lua"
    printf '%s\n' 'function fake(ctx, desync)' > "${ZAPRET2_DIR}/lua/zapret-antidpi.lua"
    [ "$(custom_strategy_unknown_functions '--lua-desync=fake:blob=x')" = "" ] || return 1
    [ "$(custom_strategy_unknown_functions '--lua-desync=fake:blob=x --lua-desync=bogus')" = "bogus" ]
)
check "custom strategy lab flags a desync function missing from the Lua modules" custom_strategy_unknown_flagged

custom_strategy_wrap_fragment() (
    fixture
    local frag full
    frag='--lua-desync=fake:blob=tls_google:repeats=6'
    full=$(custom_strategy_normalize "${frag}") || return 1
    echo "${full}" | grep -q -- '--filter-tcp=443-65535' &&
        echo "${full}" | grep -q -F -- "${frag}" &&
        [ "$(custom_strategy_normalize '--filter-tcp=443 --lua-desync=drop')" = '--filter-tcp=443 --lua-desync=drop' ]
)
check "custom strategy lab wraps a TLS fragment and keeps a full NFQWS2_OPT line" custom_strategy_wrap_fragment

custom_strategy_keep() (
    fixture
    catalog_measure() {
        if grep -q 'NFQWS2_OPT="original"' "${ZAPRET2_CONFIG}"; then
            echo '2 3 10 15 0 0'
        else
            echo '3 3 15 15 1 800'
        fi
    }
    zapret_set_opt() {
        printf 'NFQWS2_OPT="%s"\n' "$1" > "${ZAPRET2_CONFIG}"
        echo running > "${CASE_DIR}/status"
        return 0
    }
    tui_prompt() { echo y; }
    custom_strategy_worker "custom-args" >/dev/null 2>&1 || return 1
    grep -q 'NFQWS2_OPT="custom-args"' "${ZAPRET2_CONFIG}"
)
check "custom strategy lab applies the strategy when the user keeps it" custom_strategy_keep

# ---------------------------------------------------------------------------
# Concurrent probing engine
# ---------------------------------------------------------------------------

probe_parallel_counts() (
    Z2M_TMP="${TMP_ROOT}/runtime"
    FAKE_HTTP_CODE=200 FAKE_BODY=clean
    export FAKE_HTTP_CODE FAKE_BODY
    [ "$(probe_host_list 'a.example.org b.example.org c.example.org')" = "3 3 15 15" ]
)
check "parallel probe host list aggregates every host" probe_parallel_counts

probe_parallel_fails_closed() (
    Z2M_TMP="${TMP_ROOT}/runtime"
    FAKE_HTTP_CODE=451 FAKE_BODY=clean
    export FAKE_HTTP_CODE FAKE_BODY
    [ "$(probe_host_list 'a.example.org b.example.org')" = "0 2 0 10" ]
)
check "parallel probe reports blocked hosts as failures" probe_parallel_fails_closed

probe_sequential_fallback() (
    Z2M_TMP="${TMP_ROOT}/runtime"
    Z2M_PROBE_PARALLEL=0
    FAKE_HTTP_CODE=200 FAKE_BODY=clean
    export FAKE_HTTP_CODE FAKE_BODY
    [ "$(probe_host_list 'a.example.org b.example.org')" = "2 2 10 10" ]
)
check "sequential probe fallback keeps the same output format" probe_sequential_fallback

probe_domain_progress() (
    fixture
    Z2M_SHOW_PROBE_DOMAINS=1
    probe_job_limit() { echo "$job_limit"; }
    probe_http_reach() {
        grep -Fxq "    [Тест] $1" "$CASE_DIR/progress" || return 1
        [ "$1" = a.example.org ]
    }
    local job_limit
    for job_limit in 1 2; do
        probe_hosts_map 'a.example.org b.example.org' > "$CASE_DIR/map" 2> "$CASE_DIR/progress" || return 1
        [ "$(cat "$CASE_DIR/map")" = "$(printf 'a.example.org 1\nb.example.org 0')" ] || return 1
        grep -Fxq '    [OK] a.example.org' "$CASE_DIR/progress" &&
            grep -Fxq '    [Тест] b.example.org' "$CASE_DIR/progress" &&
            grep -Fxq '    [Сбой] b.example.org' "$CASE_DIR/progress" || return 1
    done
)
check "Домены видны до запроса и после него, формат счётчиков сохранён" probe_domain_progress

probe_parallel_is_concurrent() (
    Z2M_TMP="${TMP_ROOT}/runtime"
    PROBE_SLEEP=1 FAKE_HTTP_CODE=200 FAKE_BODY=clean
    export PROBE_SLEEP FAKE_HTTP_CODE FAKE_BODY
    local start end
    start=$(date +%s)
    probe_host_list 'a.example.org b.example.org c.example.org' > /dev/null
    end=$(date +%s)
    [ $(( end - start )) -le 2 ]
)
check "parallel probes overlap instead of queueing" probe_parallel_is_concurrent

probe_lists_two_concurrent() (
    Z2M_TMP="${TMP_ROOT}/runtime"
    FAKE_HTTP_CODE=200 FAKE_BODY=clean
    export FAKE_HTTP_CODE FAKE_BODY
    local out
    out=$(probe_lists2 'a.example.org b.example.org' 'c.example.org')
    [ "$(echo "${out}" | sed -n 1p)" = "2 2 10 10" ] &&
        [ "$(echo "${out}" | sed -n 2p)" = "1 1 5 5" ]
)
check "probe_lists2 measures two host lists concurrently" probe_lists_two_concurrent

video_probe_requires_stream() (
    Z2M_TMP="${TMP_ROOT}/runtime"
    Z2M_VIDEO_BYTES=262144 Z2M_VIDEO_MIN_KBPS=100
    curl() {
        case "$*" in
            *videoplayback*)
                printf '%s %s %s' "${CASE_HTTP:-206}" "${CASE_BYTES:-262144}" "${CASE_SPEED:-204800}" ;;
            *)
                printf '%s' '..."url":"https:\/\/rr1---sn-x.googlevideo.com\/videoplayback?abc=1\u0026range=0-1","x":1...' ;;
        esac
    }
    CASE_HTTP=206 CASE_BYTES=262144 CASE_SPEED=204800
    [ "$(probe_youtube_video)" = "1 262144 200" ] || return 1
    CASE_HTTP=206 CASE_BYTES=102400 CASE_SPEED=8192
    [ "$(probe_youtube_video)" = "0 102400 8" ] || return 1
    CASE_HTTP=403 CASE_BYTES=0 CASE_SPEED=0
    [ "$(probe_youtube_video)" = "0 0 0" ] || return 1
    CASE_HTTP=206 CASE_BYTES=262144 CASE_SPEED=0
    [ "$(probe_youtube_video)" = "0 262144 0" ] || return 1
    Z2M_SHOW_PROBE_DOMAINS=1
    CASE_SPEED=204800
    rm -f "${Z2M_TMP}/yt_url_${Z2M_VIDEO_ID}"
    [ "$(probe_youtube_video 2> "${TMP_ROOT}/video-progress")" = "1 262144 200" ] &&
        grep -Fxq '    [Тест] www.youtube.com (поиск видео)' "${TMP_ROOT}/video-progress" &&
        grep -Fxq '    [OK] rr1---sn-x.googlevideo.com (видео)' "${TMP_ROOT}/video-progress" &&
        ! grep -Eq 'videoplayback|abc=' "${TMP_ROOT}/video-progress"
)
check "video probe needs a complete, fast stream rather than a reachable page" video_probe_requires_stream

discord_does_not_delete_foreign() (
    fixture
    echo foreign > "${CUSTOM_SCRIPT_50}"
    echo stun-script > "${CUSTOM_D_DIR}/50-stun4all.sh"
    echo backup > "${CUSTOM_D_DIR}/50-script.sh.bak"
    ! discord_fix_apply >/dev/null 2>&1 || return 1
    ! discord_fix_remove >/dev/null 2>&1 || return 1
    [ "$(cat "${CUSTOM_SCRIPT_50}")" = foreign ] &&
        [ "$(cat "${CUSTOM_D_DIR}/50-stun4all.sh")" = stun-script ] &&
        [ "$(cat "${CUSTOM_D_DIR}/50-script.sh.bak")" = backup ]
)
check "Discord fix refuses foreign scripts and never deletes wildcard matches" discord_does_not_delete_foreign

discord_restores_foreign() (
    fixture
    echo foreign > "${CUSTOM_SCRIPT_50}"
    chmod 700 "${CUSTOM_SCRIPT_50}"
    tui_prompt() { echo y; }
    discord_fix_apply >/dev/null 2>&1 || return 1
    [ "$(zapret_get_ports_tcp)" = 80,443 ] && [ "$(zapret_get_ports_udp)" = 443 ] || return 1
    discord_fix_remove >/dev/null 2>&1 &&
        [ "$(cat "${CUSTOM_SCRIPT_50}")" = foreign ] &&
        [ "$(discord_fix_custom_value)" = 1 ]
)
check "Discord fix preserves ports and restores confirmed replacement on removal" discord_restores_foreign

discord_failed_restart() (
    fixture
    echo foreign > "${CUSTOM_SCRIPT_50}"
    tui_prompt() { echo y; }
    FAIL_RESTART=1
    ! discord_fix_apply >/dev/null 2>&1 || return 1
    [ "$(cat "${CUSTOM_SCRIPT_50}")" = foreign ] &&
        cmp -s "${ZAPRET2_CONFIG}" "${CASE_DIR}/original" &&
        [ ! -d "${ZAPRET2_DIR}/.z2m-discord" ]
)
check "Discord failed restart restores original script and configuration" discord_failed_restart

discord_modified_owned() (
    fixture
    discord_fix_apply >/dev/null 2>&1 || return 1
    echo '# user edit' >> "${CUSTOM_SCRIPT_50}"
    cp "${CUSTOM_SCRIPT_50}" "${CASE_DIR}/edited"
    ! discord_fix_remove >/dev/null 2>&1 && cmp -s "${CUSTOM_SCRIPT_50}" "${CASE_DIR}/edited"
)
check "Discord removal refuses a user-edited managed script" discord_modified_owned

guard_restores_traps_and_stdin() (
    fixture
    local answer flag=0
    reader() { read -r answer; [ "${answer}" = yes ]; }
    trap 'flag=1' TERM
    z2m_run_guarded reader <<'INPUT' || return 1
yes
INPUT
    kill -TERM "${CASE_PID}"
    [ "${flag}" -eq 1 ]
)
check "guard preserves interactive stdin and restores caller signal traps" guard_restores_traps_and_stdin

guard_rejects_concurrent_operation() (
    fixture
    mkdir "${Z2M_TMP}/operation.lock"
    sh -c 'while :; do sleep 1; done' &
    local other_pid=$!
    printf '%s\n' "${other_pid}" > "${Z2M_TMP}/operation.lock/pid"
    z2m_proc_starttime "${other_pid}" > "${Z2M_TMP}/operation.lock/start" 2>/dev/null
    local ret=0
    zapret_set_opt candidate >/dev/null 2>&1 || ret=1
    kill "${other_pid}" 2>/dev/null
    wait "${other_pid}" 2>/dev/null
    [ "${ret}" -eq 1 ] && cmp -s "${ZAPRET2_CONFIG}" "${CASE_DIR}/original"
)
check "an existing operation lock prevents concurrent changes" guard_rejects_concurrent_operation

guard_removes_self_stale_lock() (
    fixture
    mkdir "${Z2M_TMP}/operation.lock"
    printf '%s\n' "$$" > "${Z2M_TMP}/operation.lock/pid"
    zapret_set_opt candidate >/dev/null 2>&1 &&
        [ "$(zapret_get_opt)" = candidate ] &&
        [ ! -e "${Z2M_TMP}/operation.lock" ]
)
check "a leftover lock with current shell PID is removed and operation proceeds" guard_removes_self_stale_lock

guard_removes_stale_lock() (
    fixture
    mkdir "${Z2M_TMP}/operation.lock"
    printf '999999\n' > "${Z2M_TMP}/operation.lock/pid"
    printf '1\n' > "${Z2M_TMP}/operation.lock/start"
    zapret_set_opt candidate >/dev/null 2>&1 &&
        [ "$(zapret_get_opt)" = candidate ] &&
        [ ! -e "${Z2M_TMP}/operation.lock" ]
)
check "a lock left by a dead process is removed and the operation proceeds" guard_removes_stale_lock

guard_removes_legacy_empty_lock() (
    fixture
    mkdir "${Z2M_TMP}/operation.lock"
    zapret_set_opt candidate >/dev/null 2>&1 &&
        [ "$(zapret_get_opt)" = candidate ] &&
        [ ! -e "${Z2M_TMP}/operation.lock" ]
)
check "a legacy lock without a PID is removed and the operation proceeds" guard_removes_legacy_empty_lock

# Keep the actual service functions for checks against failing executable hooks.
REAL_ZAPRET_START=$(sed -n '/^zapret_start() {/,/^}/p' "${ROOT}/core/zapret_service.sh")
REAL_ZAPRET_RESTART=$(sed -n '/^zapret_restart() {/,/^}/p' "${ROOT}/core/zapret_service.sh")
service_rejects_failed_hook() (
    fixture
    eval "${REAL_ZAPRET_START}"
    eval "${REAL_ZAPRET_RESTART}"
    ZAPRET2_INIT="${CASE_DIR}/init"
    printf '#!/bin/sh\nexit 1\n' > "${ZAPRET2_INIT}"
    chmod +x "${ZAPRET2_INIT}"
    # A leftover running process must not turn an init error into success.
    ! zapret_start && ! zapret_restart
)
check "start/restart reject failed init hooks even with a leftover process" service_rejects_failed_hook

service_rejects_failed_sync() (
    fixture
    eval "${REAL_ZAPRET_RESTART}"
    ZAPRET2_SYNC="${CASE_DIR}/sync"
    printf '#!/bin/sh\nexit 1\n' > "${ZAPRET2_SYNC}"
    chmod +x "${ZAPRET2_SYNC}"
    ! zapret_restart
)
check "restart reports sync_config failure rather than success" service_rejects_failed_sync

restart_reopens_daemon_gate() (
    fixture
    eval "${REAL_ZAPRET_RESTART}"
    printf 'NFQWS2_ENABLE="0"\nNFQWS2_OPT="original"\n' > "${ZAPRET2_CONFIG}"
    cat > "${ZAPRET2_INIT}" <<EOF
#!/bin/sh
[ "\$1" = "restart" ] || exit 1
grep -q '^NFQWS2_ENABLE="1"' "${ZAPRET2_CONFIG}" || exit 1
echo running > "${CASE_DIR}/status"
EOF
    chmod +x "${ZAPRET2_INIT}"
    echo stopped > "${CASE_DIR}/status"
    zapret_restart
)
check "restart after stop reopens the daemon gate instead of failing" restart_reopens_daemon_gate

status_exit_codes() (
    fixture
    zapret_is_running() { return 0; }
    [ "$(zapret_status)" = running ] || return 1
    zapret_status >/dev/null 2>&1 || return 1
    zapret_is_running() { return 1; }
    [ "$(zapret_status)" = stopped ] || return 1
    zapret_status >/dev/null 2>&1
    [ "$?" -eq 3 ]
)
check "status prints running/stopped and exits 0/3" status_exit_codes

manual_ports_are_not_expanded() (
    fixture
    zapret_set_ports "80,443" "443" || return 1
    zapret_set_opt "candidate" || return 1
    [ "$(zapret_get_ports_tcp)" = "80,443" ] && [ "$(zapret_get_ports_udp)" = "443" ]
)
check "manually set ports survive the next strategy apply" manual_ports_are_not_expanded

doh_uses_correct_section() (
    fixture
    local existing="$1"
    uci() {
        [ "${1:-}" != -q ] || shift
        case "$1" in
            get) [ "${existing}" = yes ] ;;
            add) echo cfg123 ;;
            set) printf '%s\n' "$2" >> "${CASE_DIR}/uci-writes" ;;
            *) return 1 ;;
        esac
    }
    dns_configure_doh_section '8.8.8.8' 'https://dns.google/dns-query' || return 1
    local expected='https-dns-proxy.cfg123'
    [ "${existing}" != yes ] || expected='https-dns-proxy.@https-dns-proxy[0]'
    [ "$(wc -l < "${CASE_DIR}/uci-writes" | tr -d ' ')" -eq 5 ] &&
        grep -Fq "${expected}.resolver_url=https://dns.google/dns-query" "${CASE_DIR}/uci-writes"
)
check "DoH updates primary section without deleting or appending empty resolvers" doh_uses_correct_section yes
check "DoH uses UCI's returned section ID when creating a resolver" doh_uses_correct_section no

dpi_blocked() (
    Z2M_TMP="${TMP_ROOT}/runtime"
    FAKE_HTTP_CODE="$1" FAKE_BODY="$2"
    export FAKE_HTTP_CODE FAKE_BODY
    [ "$(probe_dpi_verdict example.org)" = Blocked ]
)
check "DPI verdict detects HTTP 451 rather than Clean" dpi_blocked 451 clean
check "DPI verdict detects HTTP 200 block pages" dpi_blocked 200 blocked

tls12_flags() (
    Z2M_TMP="${TMP_ROOT}/runtime"
    FAKE_HTTP_CODE=200 FAKE_BODY=clean
    CURL_ARGS="${TMP_ROOT}/tls12-args"
    export CURL_ARGS FAKE_HTTP_CODE FAKE_BODY
    probe_tls12 example.org 443 1 || return 1
    grep -qx -- --tlsv1.2 "${CURL_ARGS}" &&
        grep -qx -- --tls-max "${CURL_ARGS}" && grep -qx '1.2' "${CURL_ARGS}"
)
check "TLS 1.2 probe sets both minimum and maximum using separate arguments" tls12_flags

combo_http_profile() (
    fixture
    local args single
    args=$(combo_build_args safe safe) || return 1
    single=$(combo_build_single_test_args safe) || return 1
    echo "${args}" | grep -q -- '--filter-tcp=80 --filter-l7=http' &&
        echo "${single}" | grep -q -- '--filter-tcp=80 --filter-l7=http' &&
        echo "${single}" | grep -q -- '--blob=tls_sber:'
)
check "combo and standalone rules include HTTP 80 and all candidate blobs" combo_http_profile

combo_gvideo_profile() (
    fixture
    mkdir -p "${ZAPRET2_IPSET_DIR}"
    : > "${ZAPRET2_IPSET_DIR}/zapret-hosts-youtube.txt"
    : > "${ZAPRET2_IPSET_DIR}/zapret-hosts-discord.txt"
    local args
    args=$(combo_build_args dc yt dc "" '--lua-desync=fakeddisorder:pos=midsld') || return 1
    echo "${args}" | grep -q -- '--hostlist-domains=googlevideo.com' || return 1
    echo "${args}" | grep -q -- '--lua-desync=fakeddisorder:pos=midsld' || return 1
    # The CDN profile must be evaluated before the YouTube hostlist profile.
    echo "${args}" | awk '{
        gv = 0
        for (i = 1; i <= NF; i++) {
            if ($i ~ /hostlist-domains=googlevideo\.com/) gv = i
            if ($i ~ /zapret-hosts-youtube\.txt/ && gv > 0) ok = 1
        }
        exit !ok
    }'
)
check "googlevideo gets its own TLS profile before the YouTube hostlist" combo_gvideo_profile

catalog_youtube_pack() (
    fixture
    mkdir -p "${ZAPRET2_IPSET_DIR}"
    : > "${ZAPRET2_IPSET_DIR}/zapret-hosts-youtube.txt"
    [ "${CATALOG_COUNT}" -eq 17 ] || return 1
    local i=10 opt
    while [ "${i}" -le 17 ]; do
        opt=$(catalog_get_opt "${i}") || return 1
        [ -n "${opt}" ] || return 1
        case "${opt}" in *'"'*) return 1 ;; esac
        echo "${opt}" | grep -q -- '--hostlist-domains=googlevideo.com' || return 1
        echo "${opt}" | grep -q -- '--lua-desync=' || return 1
        i=$((i + 1))
    done
    return 0
)
check "catalog ships eight YouTube/googlevideo strategies with a separate CDN profile" catalog_youtube_pack

catalog_fragments_capture() (
    fixture
    mkdir -p "${ZAPRET2_IPSET_DIR}"
    : > "${ZAPRET2_IPSET_DIR}/zapret-hosts-youtube.txt"
    local frag
    frag=$(catalog_get_fragments 1) || return 1
    printf '%s\n' "${frag}" | sed -n 1p | grep -q 'hostfakesplit' || return 1
    # entry 10 carries its own googlevideo fragment on the fifth line
    frag=$(catalog_get_fragments 10) || return 1
    [ -n "$(printf '%s\n' "${frag}" | sed -n 5p)" ]
)
check "catalog exposes per-entry fragments for mixing" catalog_fragments_capture

autoselect_keeps_base_separate_from_youtube_addon() (
    fixture
    mkdir -p "${ZAPRET2_IPSET_DIR}"
    : > "${ZAPRET2_IPSET_DIR}/zapret-hosts-youtube.txt"
    local base profile combo
    base=$(catalog_get_opt 1) || return 1
    [ "$(autoselect_build_opt 1)" = "${base}" ] || return 1
    profile=$(autoselect_youtube_addon_profile 10) || return 1
    combo=$(flowseal_compose_opt "${base}" "$(combo_blob_args)" "${profile}") || return 1
    echo "${combo}" | grep -q -- '--hostlist-domains=googlevideo.com' || return 1
    echo "${combo}" | grep -q -- '--lua-desync=fake:blob=tls_google' || return 1
    case "${combo}" in
        *'--filter-tcp=443 --hostlist-domains=googlevideo.com'*' --new --filter-tcp=80'*) return 0 ;;
    esac
    return 1
)
check "autoselect keeps base candidates separate and prepends a Googlevideo add-on" autoselect_keeps_base_separate_from_youtube_addon

autoselect_fast_shortlist_and_domain_report() (
    fixture
    local quick="${CASE_DIR}/quick" shortlist="${CASE_DIR}/shortlist" report="${CASE_DIR}/domains" out
    printf '1|a|1|4|5|3\n2|b|4|4|20|0\n3|c|3|4|15|1\n4|d|2|4|10|2\n' > "${quick}"
    autoselect_write_shortlist "${quick}" "${shortlist}" 2 || return 1
    [ "$(tr '\n' ' ' < "${shortlist}")" = '2 3 ' ] || return 1
    printf 'www.youtube.com 1\nwww.youtube.com 1\ngateway.discord.gg 0\n' > "${report}"
    out=$(autoselect_print_domain_report "${report}" 'www.youtube.com gateway.discord.gg')
    echo "${out}" | grep -q 'www.youtube.com.*OK (2/2)' || return 1
    echo "${out}" | grep -q 'gateway.discord.gg.*Нет ответа (0/1)'
)
check "autoselect shortlists by fast score and reports per-domain results" autoselect_fast_shortlist_and_domain_report

autoselect_includes_flowseal() (
    fixture
    selector_fixture
    FLOWSEAL_COUNT=1
    flowseal_get_name() { echo "test-flowseal"; }
    flowseal_get_opt() { echo "flowseal-opt"; }
    probe_host_list() {
        case "$(zapret_get_opt)" in
            flowseal-opt) echo '3 3 15 15' ;;
            original) echo '0 3 0 15' ;;
            *) echo '1 3 5 15' ;;
        esac
    }
    probe_youtube_video() { echo '1 262144 800'; }
    run_strategy_autoselect >/dev/null 2>&1 || return 1
    [ "$(zapret_get_opt)" = "flowseal-opt" ]
)
check "autoselect includes Flowseal 2.0 candidates and can select one" autoselect_includes_flowseal

flowseal_selector_fixture() {
    fixture
    Z2M_NONINTERACTIVE=0
    probe_check_deps() { return 0; }
    zapret_sync_fake_blobs() { :; }
    zapret_sync_hostlists() { :; }
    probe_hosts_map() { echo 'www.youtube.com 1'; }
    probe_youtube_video() { echo '1 262144 900'; }
    tui_prompt() {
        case "$1" in
            *GameFilter*) echo 2 ;;
            *) echo "$selection" ;;
        esac
    }
}

flowseal_selector_ranking() (
    flowseal_selector_fixture
    local selection=2
    catalog_get_opt() { echo wrong >> "$CASE_DIR/catalog"; return 1; }
    flowseal_get_opt() { echo "--filter-tcp=443 --hostlist-domains=test-$1.example"; }
    zapret_set_opt() {
        printf '%s\n' "$1" > "$CASE_DIR/active"
        printf '%s\n' "$2" > "$CASE_DIR/keepalive"
    }
    autoselect_fast_measure() {
        printf '%s\n' "$(cat "$CASE_DIR/active")" >> "$CASE_DIR/quick"
        case "$(cat "$CASE_DIR/active")" in
            *test-24.example) echo '4 4 20' ;;
            *) echo '3 4 15' ;;
        esac
    }
    catalog_measure() {
        [ -f "$CASE_DIR/active" ] || { echo '4 4 20 20 1 4000'; return; }
        local opt mode
        opt=$(cat "$CASE_DIR/active")
        mode=$(flowseal_ws_mode_for_opt "$opt")
        printf '%s\n' "$mode" >> "$CASE_DIR/modes"
        case "$opt/$mode" in
            *test-24.example/ws-disorder2) echo '4 4 20 20 1 2600' ;;
            *test-24.example/ws-fake) echo '4 4 20 20 1 2100' ;;
            */ws-disorder) echo '2 4 10 20 0 9900' ;;
            *) echo '4 4 20 20 1 900' ;;
        esac
    }
    run_flowseal_autoselect > "$CASE_DIR/report" 2>&1 || { cat "$CASE_DIR/report"; return 1; }
    [ ! -e "$CASE_DIR/catalog" ] && [ "$(wc -l < "$CASE_DIR/quick")" -eq 24 ] || return 1
    for mode in off ws-fake ws-disorder ws-disorder2; do
        [ "$(grep -cx "$mode" "$CASE_DIR/modes")" -eq 4 ] || return 1
    done
    grep -q '2600 КБ/с.*лучший' "$CASE_DIR/report" &&
        grep -q '16\. .*КБ/с' "$CASE_DIR/report" &&
        grep -q 'test-24.example' "$CASE_DIR/active" &&
        [ "$(flowseal_ws_mode_for_opt "$(cat "$CASE_DIR/active")")" = ws-fake ] &&
        [ "$(cat "$CASE_DIR/keepalive")" = 443 ] && [ "$(flowseal_gamefilter_mode)" = udp ] &&
        [ "$CATALOG_COUNT" -eq 17 ]
)
check "Подбор Flowseal проверяет 24 сборки и 16 сочетаний, сохраняет выбранную строку даже при лучшей исходной скорости" flowseal_selector_ranking

flowseal_selector_rollback() (
    flowseal_selector_fixture
    local selection="$1"
    FLOWSEAL_COUNT=1
    catalog_measure() { echo '4 4 20 20 1 900'; }
    zapret_write_ports_tcp_keepalive 8443 || return 1
    cp "$ZAPRET2_CONFIG" "$CASE_DIR/before" || return 1
    if [ "$selection" = 0 ]; then
        run_flowseal_autoselect > "$CASE_DIR/report" 2>&1 || return 1
    else
        probe_youtube_video() { echo '0 0 0'; }
        ! run_flowseal_autoselect > "$CASE_DIR/report" 2>&1 || return 1
    fi
    grep -q 'лучший результат' "$CASE_DIR/report" &&
        cmp -s "$CASE_DIR/before" "$ZAPRET2_CONFIG" &&
        [ ! -f "$ZAPRET2_DIR/.z2m-flowseal-gamefilter" ] &&
        [ ! -f "$ZAPRET2_DIR/.z2m-ports-manual" ] &&
        [ ! -f "$ZAPRET2_DIR/.z2m-ws-keepalive" ]
)
check "Отмена подбора Flowseal возвращает стратегию, GameFilter, порты и keepalive" flowseal_selector_rollback 0
check "Сбой видео при итоговой проверке Flowseal отменяет все изменения" flowseal_selector_rollback 2

# ---------------------------------------------------------------------------
# Flowseal 2.0 domain-profile pack
# ---------------------------------------------------------------------------

flowseal_pack_shape() (
    fixture
    mkdir -p "${ZAPRET2_FAKE_DIR}" "${ZAPRET2_IPSET_DIR}"
    cp "${ROOT}/fake/"*.bin "${ZAPRET2_FAKE_DIR}/" || return 1
    cp "${ROOT}/lists/"*.txt "${ZAPRET2_IPSET_DIR}/" || return 1
    : > "${ZAPRET2_IPSET_DIR}/zapret-hosts-user.txt"
    : > "${ZAPRET2_IPSET_DIR}/zapret-hosts-user-exclude.txt"
    : > "${ZAPRET2_IPSET_DIR}/zapret-ip-exclude.txt"
    [ "${FLOWSEAL_COUNT}" -eq 24 ] || return 1
    [ "${FLOWSEAL_VERSION}" = "2.0.0" ] || return 1
    [ "$(flowseal_get_name 1)" = "general" ] || return 1
    [ "$(flowseal_get_name 11)" = "general (ALT10)" ] || return 1
    flowseal_get_opt 0 >/dev/null 2>&1 && return 1
    flowseal_get_opt 25 >/dev/null 2>&1 && return 1

    local i=0 name opt tok path
    set -f
    : > "${CASE_DIR}/ops"
    while [ "${i}" -lt "${FLOWSEAL_COUNT}" ]; do
        i=$(( i + 1 ))
        name=$(flowseal_get_name "${i}") || return 1
        opt=$(flowseal_get_opt "${i}") || return 1
        case "${name}" in general*) ;; *) return 1 ;; esac
        [ -n "${opt}" ] || return 1
        zapret_opt_is_safe "${opt}" || return 1
        case "${opt}" in
            *'%'*|*'--wf-'*|*'--name='*|*'--lua-desync=wssize'*) return 1 ;;
        esac
        printf '%s\n' "${opt}" | grep -Fq -- "--hostlist=${ZAPRET2_IPSET_DIR}/zapret-hosts-flowseal-general.txt" || return 1
        printf '%s\n' "${opt}" | grep -Fq -- "--hostlist-exclude=${ZAPRET2_IPSET_DIR}/zapret-hosts-flowseal-exclude.txt" || return 1
        printf '%s\n' "${opt}" | grep -Fq -- "--ipset=${ZAPRET2_IPSET_DIR}/zapret-ipflowseal-all.txt" || return 1
        printf '%s\n' "${opt}" | grep -Fq -- '--filter-tcp=12 ' || return 1
        for tok in ${opt}; do
            case "${tok}" in
                --lua-init=@*) path="${tok#--lua-init=@}"; [ -f "${path}" ] || return 1 ;;
                --blob=*:@*) path="${tok#*:@}"; [ -f "${path}" ] || return 1 ;;
                --hostlist=*|--hostlist-exclude=*|--ipset=*|--ipset-exclude=*)
                    path="${tok#*=}"; [ -f "${path}" ] || return 1 ;;
            esac
        done
        case "${opt}" in
            *quic_upgrade*) printf '%s\n' "${opt}" | grep -Fq -- '--lua-init=@' || return 1 ;;
        esac
        printf '%s\n' "${opt}" | sha256sum >> "${CASE_DIR}/ops"
    done
    [ "$(sort -u "${CASE_DIR}/ops" | wc -l | tr -d ' ')" -eq 24 ]
)
check "Flowseal 2.0 pack ships 24 unique, cleaned, self-contained options" flowseal_pack_shape

flowseal_pack_apply_roundtrip() (
    fixture
    local opt
    opt=$(flowseal_get_opt 11) || return 1
    zapret_set_opt "${opt}" || return 1
    [ "$(zapret_get_opt)" = "${opt}" ] || return 1
    FAIL_RESTART=1
    ! zapret_set_opt "--filter-tcp=443 --lua-desync=fake:blob=tls_google" || return 1
    [ "$(zapret_get_opt)" = "${opt}" ] &&
        [ "$(cat "${CASE_DIR}/status")" = running ]
)
check "Flowseal option applies through the transaction and rolls back on failure" flowseal_pack_apply_roundtrip

flowseal_gamefilter_modes() (
    fixture
    local opt tcp udp all
    # В general есть оба веб-профиля IP TLS и IP Quic, а в ALT5 отсутствует IP TLS.
    opt=$(flowseal_get_opt 1) || return 1
    tcp=$(flowseal_patch_gamefilter_opt "${opt}" tcp) || return 1
    udp=$(flowseal_patch_gamefilter_opt "${opt}" udp) || return 1
    all=$(flowseal_patch_gamefilter_opt "${opt}" all) || return 1
    printf '%s\n' "$all" | grep -Fq -- '--filter-udp=443 --ipset=' || return 1
    printf '%s\n' "$all" | grep -Fq -- '--filter-tcp=80,443,8443 --ipset=' || return 1
    [ "$(flowseal_patch_gamefilter_opt "$all" off)" = "$opt" ] || return 1
    printf '%s\n' "${tcp}" | grep -Fq -- '--filter-tcp=1024-65535' || return 1
    printf '%s\n' "${tcp}" | grep -Fq -- '--filter-udp=12 ' || return 1
    printf '%s\n' "${udp}" | grep -Fq -- '--filter-tcp=12 ' || return 1
    printf '%s\n' "${udp}" | grep -Fq -- '--filter-udp=1024-65535' || return 1
    printf '%s\n' "${all}" | grep -Fq -- '--filter-tcp=1024-65535' || return 1
    printf '%s\n' "${all}" | grep -Fq -- '--filter-udp=1024-65535'
)
check "Flowseal GameFilter modes update only the matching IP profiles" flowseal_gamefilter_modes

flowseal_gamefilter_saved_mode_expands_profile() (
    fixture
    local state opt
    state=$(flowseal_gamefilter_state_file)
    printf 'tcp|80,443|443|80,443,1024-65535|443|0\n' > "${state}" || return 1
    opt=$(flowseal_get_opt 6) || return 1
    printf '%s\n' "${opt}" | grep -Fq -- "--filter-tcp=1024-65535 --ipset=${ZAPRET2_IPSET_DIR}/zapret-ipflowseal-all.txt" || return 1
    printf '%s\n' "${opt}" | grep -Fq -- "--filter-udp=12 --ipset=${ZAPRET2_IPSET_DIR}/zapret-ipflowseal-all.txt"
)
check "Flowseal reads saved GameFilter mode when expanding profiles" flowseal_gamefilter_saved_mode_expands_profile

flowseal_gamefilter_transaction() (
    fixture
    mkdir -p "${ZAPRET2_FAKE_DIR}" "${ZAPRET2_IPSET_DIR}"
    cp "${ROOT}/fake/"*.bin "${ZAPRET2_FAKE_DIR}/" || return 1
    cp "${ROOT}/lists/"*.txt "${ZAPRET2_IPSET_DIR}/" || return 1
    DEFAULT_PORTS_TCP='80,443'
    DEFAULT_PORTS_UDP='443'
    local opt state original
    opt=$(flowseal_get_opt 6) || return 1
    zapret_set_opt "${opt}" "" || return 1
    original="${CASE_DIR}/flowseal-original"
    cp "${ZAPRET2_CONFIG}" "${original}" || return 1
    state=$(flowseal_gamefilter_state_file)
    FAIL_RESTART=1
    ! flowseal_apply_gamefilter_mode tcp || return 1
    [ ! -f "${state}" ] && cmp -s "${ZAPRET2_CONFIG}" "${original}" || return 1
    FAIL_RESTART=0
    flowseal_apply_gamefilter_mode tcp || return 1
    [ "$(flowseal_gamefilter_mode)" = tcp ] || return 1
    printf '%s\n' "$(zapret_get_opt)" | grep -Fq -- '--filter-tcp=1024-65535' || return 1
    [ "$(zapret_get_ports_tcp)" = '80,443,1024-65535' ] || return 1
    flowseal_apply_gamefilter_mode off || return 1
    [ "$(flowseal_gamefilter_mode)" = off ] &&
        [ "$(zapret_get_ports_tcp)" = '80,443' ] &&
        [ "$(zapret_get_ports_udp)" = '443' ] &&
        [ ! -f "${ZAPRET2_DIR}/.z2m-ports-manual" ]
)
check "Flowseal GameFilter adds required capture ports and restores originals transactionally" flowseal_gamefilter_transaction

flowseal_gamefilter_keeps_manual_ports() (
    fixture
    mkdir -p "${ZAPRET2_FAKE_DIR}" "${ZAPRET2_IPSET_DIR}"
    cp "${ROOT}/fake/"*.bin "${ZAPRET2_FAKE_DIR}/" || return 1
    cp "${ROOT}/lists/"*.txt "${ZAPRET2_IPSET_DIR}/" || return 1
    local opt
    opt=$(flowseal_get_opt 6) || return 1
    zapret_set_opt "${opt}" "" || return 1
    flowseal_apply_gamefilter_mode tcp || return 1
    zapret_set_ports_raw '80,443,5555' '443,9000' || return 1
    flowseal_apply_gamefilter_mode off || return 1
    [ "$(zapret_get_ports_tcp)" = '80,443,5555' ] &&
        [ "$(zapret_get_ports_udp)" = '443,9000' ] &&
        [ -f "${ZAPRET2_DIR}/.z2m-ports-manual" ]
)
check "GameFilter disable preserves port changes made manually while active" flowseal_gamefilter_keeps_manual_ports

flowseal_ws_apply_remove_rollback() (
    fixture
    mkdir -p "${ZAPRET2_FAKE_DIR}" "${ZAPRET2_IPSET_DIR}"
    cp "${ROOT}/fake/"*.bin "${ZAPRET2_FAKE_DIR}/" || return 1
    cp "${ROOT}/lists/"*.txt "${ZAPRET2_IPSET_DIR}/" || return 1
    local base opt
    # У ALT9 есть собственный профиль с теми же позициями, что и у WS disorder2.
    base=$(flowseal_get_opt 10) || return 1
    zapret_set_opt "${base}" "" || return 1
    flowseal_apply_ws_mode ws-disorder || return 1
    opt=$(zapret_get_opt)
    [ "$(flowseal_ws_mode_for_opt "$opt")" = ws-disorder ] || return 1
    printf '%s\n' "${opt}" | grep -Fq -- '--lua-desync=wssize_first_retry' || return 1
    printf '%s\n' "${opt}" | grep -Fq -- '--filter-tcp=443 --hostlist-domains=googlevideo.com' || return 1
    [ "$(zapret_get_ports_tcp_keepalive)" = 443 ] || return 1
    FAIL_RESTART=1
    ! flowseal_apply_ws_mode off || return 1
    [ "$(zapret_get_ports_tcp_keepalive)" = 443 ] || return 1
    printf '%s\n' "$(zapret_get_opt)" | grep -Fq -- '--lua-desync=wssize_first_retry' || return 1
    FAIL_RESTART=0
    flowseal_apply_ws_mode off || return 1
    ! flowseal_opt_uses_ws_keepalive "$(zapret_get_opt)" || return 1
    [ -z "$(zapret_get_ports_tcp_keepalive)" ]
)
check "YouTube WS prepends its profile, sets keepalive and rolls back on disable failure" flowseal_ws_apply_remove_rollback

# ---------------------------------------------------------------------------
# VPN (WireGuard) anti-DPI preset
# ---------------------------------------------------------------------------

vpn_port_ranges() (
    vpn_port_covered 443 "443,50000-65535" || return 1
    # 51820 is inside the stock 50000-65535 range, so it is already intercepted
    vpn_port_covered 51820 "443,50000-65535" || return 1
    vpn_port_covered 41000 "443,50000-65535" && return 1
    vpn_port_covered 19300 "19294-19344" || return 1
    vpn_port_covered 31000 "19294-19344,50000-65535" && return 1
    ! vpn_port_covered 65536 "0-65535"
)
check "VPN preset checks whether the WireGuard port is intercepted" vpn_port_ranges

vpn_profile_add_remove() (
    local opt with without
    opt="--blob=tls_google:@/tmp/tls.bin --filter-udp=1-65535 --payload=all --lua-desync=drop --new --filter-tcp=443 --filter-l7=tls --payload=tls_client_hello --lua-desync=multisplit:pos=1"
    with=$(vpn_wg_add_profile "${opt}" 51820 real) || return 1
    echo "${with}" | grep -q -- '--blob=z2m_wireguard_init:@' || return 1
    echo "${with}" | grep -q -- '--blob=tls_google:@/tmp/tls.bin' || return 1
    echo "${with}" | grep -q -- '--filter-udp=51820' || return 1
    echo "${with}" | grep -q -- '--filter-l7=wireguard' || return 1
    echo "${with}" | grep -q -- 'wireguard_initiation' || return 1
    echo "${with}" | grep -q -- 'repeats=11' || return 1
    printf '%s\n' "${with}" | awk '{ wg=index($0,"--filter-l7=wireguard"); broad=index($0,"--filter-udp=1-65535"); exit !(wg && broad && wg < broad) }' || return 1
    [ "$(vpn_wg_add_profile "${with}" 51820 real)" = "${with}" ] || return 1
    without=$(vpn_wg_remove_profile "${with}")
    [ "${without}" = "${opt}" ]
)
check "VPN preset adds and removes the real WireGuard profile idempotently" vpn_profile_add_remove

vpn_user_wireguard_profile_preserved() (
    local opt with without
    opt="--blob=user_wg_init:@/tmp/user-wg.bin --blob=tls_google:@/tmp/tls.bin --filter-l7=wireguard --payload=wireguard_initiation --out-range=-n2 --lua-desync=fake:blob=user_wg_init:repeats=11 --new --filter-tcp=443 --filter-l7=tls --payload=tls_client_hello --lua-desync=multisplit:pos=1"
    with=$(vpn_wg_add_profile "${opt}" common real) || return 1
    without=$(vpn_wg_remove_profile "${with}")
    [ "${without}" = "${opt}" ]
)
check "VPN preset removal preserves user WireGuard rules and global blobs" vpn_user_wireguard_profile_preserved

vpn_blob_path_rejects_invalid_copy() (
    fixture
    od() { return 127; }
    mkdir -p "${ZAPRET2_FAKE_DIR}"
    local installed="$ZAPRET2_FAKE_DIR/wireguard_initiation.bin" bundled="$Z2M_DIR/fake/wireguard_initiation.bin"
    cp "$bundled" "$installed" && [ "$(vpn_wg_blob_path)" = "$installed" ] || return 1
    printf '\001\000\000\001' | dd of="$installed" conv=notrunc 2>/dev/null || return 1
    [ "$(vpn_wg_blob_path)" = "$bundled" ] || return 1
    dd if="$bundled" of="$installed" bs=147 count=1 2>/dev/null || return 1
    [ "$(vpn_wg_blob_path)" = "$bundled" ]
)
check "WireGuard проверяет обе копии без od и отклоняет файл с неверным заголовком или длиной" vpn_blob_path_rejects_invalid_copy

vpn_menu_common() (
    fixture
    od() { return 127; }
    quic_is_blocked() { return 0; }
    tui_warn() { echo "$1"; }
    tui_prompt() { if [ "$2" = 0 ]; then echo 1; else echo "$2"; fi; }
    zapret_write_opt_to_config '--filter-tcp=443' || return 1
    local bundled_dir="$Z2M_DIR"
    Z2M_DIR="$CASE_DIR/missing"
    ! run_vpn_menu >/dev/null 2>&1 && [ "$(cat "$CASE_DIR/restarts")" = 0 ] &&
        [ "$(zapret_get_ports_udp)" = 443 ] || return 1
    Z2M_DIR="$bundled_dir"
    run_vpn_menu > "$CASE_DIR/menu" 2>&1 && grep -q 'UDP 443' "$CASE_DIR/menu" &&
        [ "$(vpn_wg_mode)" = real ] &&
        [ "$(zapret_get_ports_udp)" = '443,80,88,500,1194,1224,4500,5060,51820' ]
)
check "Меню WireGuard сообщает об отсутствии файла до перезапуска и применяет common для Proton VPN без od" vpn_menu_common

vpn_quic_menu_cycle() (
    fixture
    local base opt selection=5
    # Двойной пробел встречается в каталоге и важен для определения названия.
    base='--blob=quic_google:@/tmp/user.bin --filter-udp=443 --filter-l7=quic  --payload=quic_initial --lua-desync=fake:blob=quic_google:repeats=4'
    zapret_write_opt_to_config "$base" || return 1
    tui_prompt() { if [ "$2" = 0 ]; then echo "$selection"; else echo "$2"; fi; }
    run_vpn_menu >/dev/null 2>&1 && [ "$(vpn_wg_mode)" = quic ] || return 1
    opt=$(zapret_get_opt)
    echo "$opt" | grep -Fq -- "--blob=z2m_wireguard_quic:@$Z2M_DIR/fake/flowseal_quic_initial_www_google_com.bin " || return 1
    echo "$opt" | grep -Fq -- "--filter-udp=$VPN_WG_COMMON_PORTS --filter-l7=wireguard --payload=wireguard_initiation --out-range=-n1 --lua-desync=fake:blob=z2m_wireguard_quic:repeats=4 --new --filter-udp=443 " || return 1
    run_vpn_menu >/dev/null 2>&1 && [ "$(zapret_get_opt)" = "$opt" ] || return 1
    selection=1
    run_vpn_menu >/dev/null 2>&1 && [ "$(vpn_wg_mode)" = real ] || return 1
    case "$(zapret_get_opt)" in *z2m_wireguard_quic*) return 1 ;; esac
    selection=5
    run_vpn_menu >/dev/null 2>&1 && [ "$(zapret_get_opt)" = "$opt" ] || return 1
    selection=3
    run_vpn_menu >/dev/null 2>&1 && [ "$(vpn_wg_mode)" = off ] &&
        [ "$(zapret_get_opt)" = "$base" ] && [ "$(zapret_get_ports_udp)" = 443 ]
)
check "Пункт 5 включает QUIC-фейк для WireGuard, переключается без дублей и сохраняет исходную стратегию и порты" vpn_quic_menu_cycle

vpn_quic_invalid_blob() (
    fixture
    local file=flowseal_quic_initial_www_google_com.bin
    mkdir -p "$ZAPRET2_FAKE_DIR"
    cp "$Z2M_DIR/fake/$file" "$ZAPRET2_FAKE_DIR/$file" || return 1
    [ "$(vpn_wg_blob_path quic)" = "$ZAPRET2_FAKE_DIR/$file" ] || return 1
    printf '\000' | dd of="$ZAPRET2_FAKE_DIR/$file" conv=notrunc 2>/dev/null || return 1
    [ "$(vpn_wg_blob_path quic)" = "$Z2M_DIR/fake/$file" ] || return 1
    zapret_write_opt_to_config '--filter-tcp=443' || return 1
    Z2M_DIR="$CASE_DIR/missing"
    ! vpn_wg_apply common quic >/dev/null 2>&1 && [ "$(cat "$CASE_DIR/restarts")" = 0 ] &&
        [ "$(zapret_get_ports_udp)" = 443 ] && [ "$(zapret_get_opt)" = '--filter-tcp=443' ]
)
check "WireGuard проверяет заголовок QUIC и при отсутствии исправной копии сохраняет настройки" vpn_quic_invalid_blob

vpn_apply_requires_base_strategy() (
    fixture
    local udp_before
    udp_before=$(zapret_get_ports_udp)
    zapret_get_opt() { echo '--blob=tls_google:@/tmp/tls.bin'; }
    ! vpn_wg_apply common real >/dev/null 2>&1 || return 1
    cmp -s "${ZAPRET2_CONFIG}" "${CASE_DIR}/original" &&
        [ "$(zapret_get_ports_udp)" = "${udp_before}" ] &&
        [ ! -f "${ZAPRET2_DIR}/.z2m-vpn-ports" ] &&
        [ ! -f "${ZAPRET2_DIR}/.z2m-ports-manual" ]
)
check "VPN preset requires a base strategy before changing ports or globals" vpn_apply_requires_base_strategy

vpn_zero_profile() (
    local profile
    profile=$(vpn_wg_profile 51820 zero) || return 1
    echo "${profile}" | grep -q -- 'wireguard_initiation,wireguard_cookie' || return 1
    echo "${profile}" | grep -q -- 'repeats=2' || return 1
    echo "${profile}" | grep -q -- '--filter-udp=51820'
)
check "VPN zero preset keeps the upstream readme shape" vpn_zero_profile

vpn_port_specs() (
    local profile merged
    profile=$(vpn_wg_profile auto real) || return 1
    echo "${profile}" | grep -q -- '--filter-udp' && return 1
    echo "${profile}" | grep -q -- 'filter-l7=wireguard' || return 1
    profile=$(vpn_wg_profile common real) || return 1
    echo "${profile}" | grep -q -- "--filter-udp=${VPN_WG_COMMON_PORTS}" || return 1
    merged=$(vpn_wg_ports_for_spec common "443") || return 1
    [ "${merged}" = "443,80,88,500,1194,1224,4500,5060,51820" ] || return 1
    merged=$(vpn_wg_ports_for_spec common "80-500,1194,1224,4500,5060,50000-65535") || return 1
    [ "$merged" = "80-500,1194,1224,4500,5060,50000-65535" ] || return 1
    merged=$(vpn_wg_ports_for_spec auto "443") || return 1
    [ "${merged}" = "1-65535" ]
)
check "VPN port specs support auto, common and a single port" vpn_port_specs

vpn_prompt_spec_stdout() (
    Z2M_NONINTERACTIVE=1
    local spec
    spec=$(vpn_wg_prompt_spec 2>/dev/null)
    [ "${spec}" = "common" ]
)
check "VPN prompt returns only the chosen port spec on stdout" vpn_prompt_spec_stdout

vpn_auto_mode_restores_ports() (
    fixture
    zapret_write_opt_to_config '--filter-tcp=443 --payload=tls_client_hello --lua-desync=multisplit:pos=1' || return 1
    zapret_get_ports_tcp() { echo "80,443"; }
    zapret_get_ports_udp() { cat "${CASE_DIR}/udp" 2>/dev/null || echo "443"; }
    zapret_set_ports() { printf '%s\n' "$2" > "${CASE_DIR}/udp"; }
    zapret_set_opt() { printf 'NFQWS2_OPT="%s"\n' "$1" > "${ZAPRET2_CONFIG}"; }
    vpn_wg_apply auto real >/dev/null 2>&1 || return 1
    [ "$(cat "${CASE_DIR}/udp")" = "1-65535" ] || return 1
    grep -q 'filter-l7=wireguard' "${ZAPRET2_CONFIG}" || return 1
    grep -q -- '--filter-udp' "${ZAPRET2_CONFIG}" && return 1
    vpn_wg_disable >/dev/null 2>&1 || return 1
    [ "$(cat "${CASE_DIR}/udp")" = "443" ]
)
check "VPN auto mode intercepts all UDP and disable restores the old list" vpn_auto_mode_restores_ports

vpn_apply_enables_port() (
    fixture
    zapret_write_opt_to_config '--filter-tcp=443 --payload=tls_client_hello --lua-desync=multisplit:pos=1' || return 1
    zapret_get_ports_tcp() { echo "80,443"; }
    zapret_get_ports_udp() { echo "443"; }
    zapret_set_ports() { printf '%s\n' "$2" > "${CASE_DIR}/ports"; }
    zapret_set_opt() { printf 'NFQWS2_OPT="%s"\n' "$1" > "${ZAPRET2_CONFIG}"; }
    vpn_wg_apply 51820 >/dev/null 2>&1 || return 1
    grep -q '51820' "${CASE_DIR}/ports" || return 1
    grep -q 'filter-l7=wireguard' "${ZAPRET2_CONFIG}" || return 1
    grep -q 'wireguard_initiation.bin' "${ZAPRET2_CONFIG}" || return 1
    grep -q 'repeats=11' "${ZAPRET2_CONFIG}"
)
check "VPN preset adds the real blob and the WireGuard port to the intercepted UDP list" vpn_apply_enables_port

vpn_cycle_restores_ports_and_manual_marker() (
    fixture
    local marker opt
    marker="${ZAPRET2_DIR}/.z2m-ports-manual"
    opt='--filter-tcp=443 --payload=tls_client_hello --lua-desync=multisplit:pos=1'
    printf 'NFQWS2_ENABLE="1"\n' >> "${ZAPRET2_CONFIG}" || return 1
    zapret_write_opt_to_config "${opt}" || return 1
    cp "${ZAPRET2_CONFIG}" "${CASE_DIR}/original" || return 1
    [ ! -f "${marker}" ] || return 1
    z2m_run_guarded vpn_wg_apply common real >/dev/null 2>&1 || return 1
    [ -f "${marker}" ] || return 1
    z2m_run_guarded vpn_wg_disable >/dev/null 2>&1 || return 1
    [ ! -f "${marker}" ] &&
        [ "$(zapret_get_ports_udp)" = '443' ] &&
        [ ! -f "${ZAPRET2_DIR}/.z2m-vpn-ports" ] &&
        cmp -s "${ZAPRET2_CONFIG}" "${CASE_DIR}/original"
)
check "WireGuard apply and disable restore UDP ports and manual-port state" vpn_cycle_restores_ports_and_manual_marker

vpn_apply_rollback_restores_state() (
    fixture
    zapret_write_opt_to_config '--filter-tcp=443 --payload=tls_client_hello --lua-desync=multisplit:pos=1' || return 1
    cp "${ZAPRET2_CONFIG}" "${CASE_DIR}/original" || return 1
    FAIL_AT=2
    ! z2m_run_guarded vpn_wg_apply common real >/dev/null 2>&1 || return 1
    [ ! -f "${ZAPRET2_DIR}/.z2m-vpn-ports" ] &&
        [ ! -f "${ZAPRET2_DIR}/.z2m-ports-manual" ] &&
        cmp -s "${ZAPRET2_CONFIG}" "${CASE_DIR}/original" &&
        [ "$(cat "${CASE_DIR}/status")" = running ]
)
check "failed WireGuard apply rolls back its UDP state and ports" vpn_apply_rollback_restores_state

vpn_disable_rollback_restores_state() (
    fixture
    local state opt applied
    applied='80,443,1194,5060,51820'
    opt=$(vpn_wg_add_profile '--filter-tcp=443 --payload=tls_client_hello --lua-desync=multisplit:pos=1' common real) || return 1
    printf 'NFQWS2_OPT="%s"\nNFQWS2_PORTS_TCP="80,443"\nNFQWS2_PORTS_UDP="%s"\nDISABLE_CUSTOM="1"\n' \
        "${opt}" "${applied}" > "${ZAPRET2_CONFIG}" || return 1
    cp "${ZAPRET2_CONFIG}" "${CASE_DIR}/original" || return 1
    state=$(vpn_wg_ports_state_file)
    printf '443|%s\n' "${applied}" > "${state}" || return 1
    FAIL_AT=2
    ! z2m_run_guarded vpn_wg_disable >/dev/null 2>&1 || return 1
    cmp -s "${ZAPRET2_CONFIG}" "${CASE_DIR}/original" &&
        [ "$(cat "${state}")" = "443|${applied}" ] &&
        [ "$(cat "${CASE_DIR}/status")" = running ]
)
check "failed WireGuard disable keeps its profile and UDP restore marker" vpn_disable_rollback_restores_state

vpn_disable_requires_base_strategy() (
    fixture
    local opt state applied
    applied='80,443,1194,5060,51820'
    opt=$(vpn_wg_add_profile '--blob=tls_google:@/tmp/tls.bin' common real) || return 1
    printf 'NFQWS2_OPT="%s"\nNFQWS2_PORTS_TCP="80,443"\nNFQWS2_PORTS_UDP="%s"\nDISABLE_CUSTOM="1"\n' \
        "${opt}" "${applied}" > "${ZAPRET2_CONFIG}" || return 1
    state=$(vpn_wg_ports_state_file)
    printf '443|%s|0\n' "${applied}" > "${state}" || return 1
    cp "${ZAPRET2_CONFIG}" "${CASE_DIR}/original" || return 1
    ! vpn_wg_disable >/dev/null 2>&1 || return 1
    cmp -s "${ZAPRET2_CONFIG}" "${CASE_DIR}/original" &&
        [ "$(cat "${state}")" = "443|${applied}|0" ] &&
        [ ! -f "${ZAPRET2_DIR}/.z2m-ports-manual" ] &&
        [ "$(cat "${CASE_DIR}/status")" = running ]
)
check "WireGuard disable refuses to remove the only strategy" vpn_disable_requires_base_strategy

vpn_reapply_keeps_manual_ports() (
    fixture
    local udp_file state
    udp_file="${CASE_DIR}/udp"
    zapret_write_opt_to_config '--filter-tcp=443 --payload=tls_client_hello --lua-desync=multisplit:pos=1' || return 1
    printf '443\n' > "${udp_file}"
    zapret_get_ports_tcp() { echo '80,443'; }
    zapret_get_ports_udp() { cat "${udp_file}"; }
    zapret_set_ports() { printf '%s\n' "$2" > "${udp_file}"; }
    zapret_set_opt() { zapret_write_opt_to_config "$1"; }
    vpn_wg_apply common real >/dev/null 2>&1 || return 1
    printf '12000\n' > "${udp_file}"
    vpn_wg_apply common real >/dev/null 2>&1 || return 1
    state=$(vpn_wg_ports_state_file)
    [ "$(cut -d'|' -f1 "${state}")" = '12000' ] || return 1
    vpn_wg_disable >/dev/null 2>&1 || return 1
    [ "$(cat "${udp_file}")" = '12000' ]
)
check "WireGuard reapply preserves manually changed UDP ports" vpn_reapply_keeps_manual_ports

service_enable_toggle() (
    fixture
    UCI_CONFIG="${CASE_DIR}/uci_cfg"
    : > "${UCI_CONFIG}"
    uci() {
        case "$1" in
            set)
                local key="${2%%=*}" val="${2#*=}"
                echo "${key}=${val}" >> "${UCI_CONFIG}"
                ;;
            -q)
                grep -E "^${3}=" "${UCI_CONFIG}" 2>/dev/null | tail -n1 | cut -d'=' -f2-
                ;;
            commit) ;;
        esac
    }
    zapret_set_enabled 0 || return 1
    ! zapret_is_enabled || return 1
    grep -q 'NFQWS2_ENABLE="0"' "${ZAPRET2_CONFIG}" || return 1
    grep -q 'zapret2.config.run_on_boot=0' "${UCI_CONFIG}" || return 1
    # run_on_boot is authoritative: a stale NFQWS2_ENABLE=1 must not look enabled
    echo 'zapret2.config.NFQWS2_ENABLE=1' >> "${UCI_CONFIG}"
    ! zapret_is_enabled || return 1
    zapret_set_enabled 1 || return 1
    zapret_is_enabled || return 1
    grep -q 'zapret2.config.run_on_boot=1' "${UCI_CONFIG}" || return 1
    grep -q 'NFQWS2_ENABLE="1"' "${ZAPRET2_CONFIG}"
)
check "zapret_set_enabled writes run_on_boot and it beats a stale NFQWS2_ENABLE" service_enable_toggle

service_run_is_not_enable() {
    ! sed -n '/^zapret_start() {/,/^}/p' "${ROOT}/core/zapret_service.sh" | grep -q 'zapret_set_enabled'
    ! sed -n '/^zapret_stop() {/,/^}/p' "${ROOT}/core/zapret_service.sh" | grep -q 'zapret_set_enabled'
    ! sed -n '/^zapret_set_opt_raw() {/,/^}/p' "${ROOT}/core/zapret_service.sh" | grep -q 'zapret_set_enabled'
}
check "start, stop and strategy apply never flip the autostart flag" service_run_is_not_enable

service_daemon_flag_is_separate() (
    fixture
    UCI_CONFIG="${CASE_DIR}/uci_cfg"
    : > "${UCI_CONFIG}"
    uci() {
        case "$1" in
            set)
                local key="${2%%=*}" val="${2#*=}"
                echo "${key}=${val}" >> "${UCI_CONFIG}"
                ;;
            -q)
                grep -E "^${3}=" "${UCI_CONFIG}" 2>/dev/null | tail -n1 | cut -d'=' -f2-
                ;;
            commit) ;;
        esac
    }
    zapret_set_daemon_enabled 0 || return 1
    grep -q 'NFQWS2_ENABLE=0' "${UCI_CONFIG}" || return 1
    ! grep -q 'run_on_boot=' "${UCI_CONFIG}" || return 1
    grep -q 'NFQWS2_ENABLE="0"' "${ZAPRET2_CONFIG}"
)
check "start/stop toggle the daemon without touching autostart" service_daemon_flag_is_separate

config_recreated_from_default() (
    fixture
    ZAPRET2_CONFIG_DEF="${CASE_DIR}/config.default"
    cp "${ZAPRET2_CONFIG}" "${ZAPRET2_CONFIG_DEF}"
    rm -f "${ZAPRET2_CONFIG}"
    zapret_ensure_config || return 1
    [ -f "${ZAPRET2_CONFIG}" ] && grep -q 'NFQWS2_OPT=' "${ZAPRET2_CONFIG}"
)
check "missing zapret2 config is recreated from config.default" config_recreated_from_default

config_restore_never_deletes() (
    fixture
    ZAPRET2_CONFIG_DEF="${CASE_DIR}/config.default"
    cp "${ZAPRET2_CONFIG}" "${ZAPRET2_CONFIG_DEF}"
    local saved
    saved=$(zapret_backup_config) || return 1
    [ -f "${saved}/config" ] || return 1
    rm -f "${ZAPRET2_CONFIG}"
    zapret_restore_config "${saved}" || return 1
    [ -f "${ZAPRET2_CONFIG}" ]
)
check "rollback never leaves the service without a flat config" config_restore_never_deletes

log_hint_printed_once() (
    fixture
    logread() { echo "nfqws2: unknown option --lua-desync"; }
    Z2M_LOG_HINT_SHOWN=0
    zapret_log_hint 2>"${CASE_DIR}/hint1"
    zapret_log_hint 2>"${CASE_DIR}/hint2"
    [ -s "${CASE_DIR}/hint1" ] && [ ! -s "${CASE_DIR}/hint2" ]
)
check "service log hint is printed once per run, not per strategy" log_hint_printed_once

log_hint_skips_luci_noise() (
    fixture
    logread() {
        echo 'Sun Dec 20 23:39:14 2026 daemon.err uhttpd[2980]: [info] luci: accepted login on /admin/services/zapret2/settings for root from 192.168.10.118'
        echo 'Sun Dec 20 23:39:15 2026 daemon.err nfqws2[1234]: unknown option --lua-desync'
    }
    Z2M_LOG_HINT_SHOWN=0
    zapret_log_hint 2>"${CASE_DIR}/hint"
    ! grep -q 'accepted login' "${CASE_DIR}/hint" &&
        grep -q 'nfqws2' "${CASE_DIR}/hint"
)
check "service log hint shows nfqws errors without LuCI access-log noise" log_hint_skips_luci_noise

test_current_strategy_renders_ok() (
    fixture
    DIAGNOSTIC_HOSTS="test.host"
    probe_check_deps() { return 0; }
    probe_hosts_map() { echo "test.host 1"; }
    local out
    out=$(Z2M_NONINTERACTIVE=1 run_test_current_strategy 2>&1)
    echo "${out}" | grep -q "test.host.*OK.*OK"
)
check "run_test_current_strategy correctly displays OK status for accessible hosts" test_current_strategy_renders_ok

test_quic_block_toggle() (
    . "$ROOT/modules/ports.sh"
    fixture
    quic_reload() { [ "${reload_failure:-0}" = 0 ]; }
    local uci_state="${CASE_DIR}/uci_state"
    : > "${uci_state}"
    uci() {
        case "$1" in
            -q) shift ;;
        esac
        case "$1" in
            get)
                local match
                match=$(awk -v k="$2=" 'index($0, k) == 1 { print; exit }' "${uci_state}" 2>/dev/null)
                [ -n "${match}" ] || return 1
                printf '%s\n' "${match#*=}"
                ;;
            set)
                local pair="$2"
                local key="${pair%%=*}"
                local val="${pair#*=}"
                awk -v k="${key}=" 'index($0, k) != 1' "${uci_state}" > "${uci_state}.tmp" 2>/dev/null || :
                printf "%s=%s\n" "${key}" "${val}" >> "${uci_state}.tmp"
                mv "${uci_state}.tmp" "${uci_state}"
                ;;
            delete)
                local key="$2"
                awk -v k="${key}" 'index($0, k) != 1' "${uci_state}" > "${uci_state}.tmp" 2>/dev/null || :
                mv "${uci_state}.tmp" "${uci_state}"
                ;;
            export) cat "$uci_state" ;;
            import) cat > "$uci_state" ;;
            commit) return 0 ;;
            *) return 0 ;;
        esac
    }

    echo 'firewall.block_quic=rule' > "$uci_state"
    # Initially not blocked
    quic_is_blocked && return 1

    # Enable block
    quic_block_enable || return 1
    quic_is_blocked || return 1
    grep -q "firewall.z2m_block_quic.target=REJECT" "${uci_state}" || return 1

    # Disable block
    quic_block_disable || return 1
    quic_is_blocked && return 1
    grep -qx "firewall.block_quic=rule" "$uci_state" || return 1

    # Never adopt foreign rules, even if they have the old display name.
    printf 'firewall.@rule[0]=rule\nfirewall.@rule[1]=rule\nfirewall.@rule[1].name=Block-QUIC\nfirewall.@rule[1].target=REJECT\n' > "${uci_state}"
    cp "$uci_state" "$CASE_DIR/before"
    quic_block_disable && cmp -s "$CASE_DIR/before" "$uci_state" || return 1
    reload_failure=1
    ! quic_block_enable && cmp -s "$CASE_DIR/before" "$uci_state"
)
check "quic_block_enable and disable correctly manage firewall rule via UCI" test_quic_block_toggle

flat_config_ignores_uci_when_missing() (
    fixture
    uci() { echo "wrong-uci-value"; }
    printf 'NFQWS2_OPT="flat-opt"\nNFQWS2_PORTS_TCP="80,8443"\nNFQWS2_PORTS_UDP="443,9000"\n' > "${ZAPRET2_CONFIG}"
    [ "$(zapret_get_opt)" = "flat-opt" ] &&
        [ "$(zapret_get_ports_tcp)" = "80,8443" ] &&
        [ "$(zapret_get_ports_udp)" = "443,9000" ]
)
check "flat config readers ignore uci when UCI_CONFIG does not exist" flat_config_ignores_uci_when_missing

generator_youtube_dynamic_max() (
    fixture
    generator_fixture
    CANDIDATES_COUNT=2
    DISCORD_PROBE_HOSTS="d1 d2 d3"
    YOUTUBE_PROBE_HOSTS="y1 y2 y3 y4"
    get_candidate_tls() { echo "c$1"; }
    combo_build_single_test_args() { echo "$1"; }
    probe_http_reach() {
        # c1 fails y4 (6/8 YouTube), c2 passes all 4/4 YouTube (8/8)
        if grep -q 'NFQWS2_OPT="c1"' "${ZAPRET2_CONFIG}" && [ "$1" = "y4" ]; then
            return 1
        fi
        return 0
    }
    probe_fast_tls() { probe_http_reach "$1"; }
    run_strategy_generator >/dev/null 2>&1 &&
        [ "$(zapret_get_opt)" = "pair:c2:c2" ]
)
check "generator Pass 1 uses dynamic YouTube host count before claiming 100%" generator_youtube_dynamic_max

dns_preserves_split_servers() (
    fixture
    local list="/ru/77.88.8.8 /su/77.88.8.1 127.0.0.1#5054"
    : > "${CASE_DIR}/dns-writes"
    uci() {
        [ "${1:-}" != -q ] || shift
        case "$1" in
            get) printf '%s\n' "${list}" ;;
            delete) list="" ;;
            add_list)
                printf '%s\n' "${2#*=}" >> "${CASE_DIR}/dns-writes"
                ;;
            *) return 1 ;;
        esac
    }
    dns_set_dnsmasq_servers 1 "127.0.0.1#5053" || return 1
    grep -Fxq '/ru/77.88.8.8' "${CASE_DIR}/dns-writes" &&
        grep -Fxq '/su/77.88.8.1' "${CASE_DIR}/dns-writes" &&
        grep -Fxq '127.0.0.1#5053' "${CASE_DIR}/dns-writes" &&
        ! grep -Fxq '127.0.0.1#5054' "${CASE_DIR}/dns-writes"
)
check "dns_set_dnsmasq_servers preserves split-DNS entries while updating upstreams" dns_preserves_split_servers

update_all_no_exec() (
    fixture
    zapret_run_update() { return 0; }
    run_self_update() {
        [ "${1:-}" = "--no-exec" ]
    }
    run_update_all >/dev/null 2>&1
)
check "run_update_all invokes run_self_update with --no-exec" update_all_no_exec

mktemp_templates_are_portable() (
    x6="XXXXXX"
    if find "${ROOT}" -name '*.sh' -exec grep -l -E "mktemp.*\.${x6}\." {} \; 2>/dev/null | grep -q .; then
        return 1
    fi
    return 0
)
check "mktemp templates end with XXXXXX (BusyBox rejects a suffix)" mktemp_templates_are_portable

manifest_covers_repo() (
    [ -f "${ROOT}/MANIFEST" ] || return 1
    if [ -d "${ROOT}/.git" ] && command -v git >/dev/null 2>&1; then
        local tracked
        tracked=$(git -C "${ROOT}" ls-files 2>/dev/null) || return 1
        [ -n "${tracked}" ] || return 1
        printf '%s\n' "${tracked}" | while IFS= read -r f; do
            grep -qxF "${f}" "${ROOT}/MANIFEST" || exit 1
        done || return 1
    fi
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        [ -f "$ROOT/$f" ] || return 1
        [ -z "${tracked:-}" ] || printf '%s\n' "$tracked" | grep -Fxq "$f" || return 1
    done < "${ROOT}/MANIFEST"
)
check "MANIFEST covers the repository for the raw update fallback" manifest_covers_repo

tui_pad_utf8_width() (
    local a b
    a=$(tui_pad "Комбо" 10)
    b=$(tui_pad "Hello" 10)
    [ "$(printf '%s' "${a}" | LC_ALL=C awk '{gsub(/[\200-\277]/,""); print length($0)}')" -eq 10 ] &&
        [ "$(printf '%s' "${b}" | LC_ALL=C awk '{gsub(/[\200-\277]/,""); print length($0)}')" -eq 10 ]
)
check "tui_pad aligns Cyrillic and ASCII strings to identical character width" tui_pad_utf8_width

doh_fix_auto_and_lifecycle() (
    fixture
    uci() {
        case "$1" in
            show)
                printf "https-dns-proxy.@https-dns-proxy[0]=https-dns-proxy\n"
                printf "https-dns-proxy.@https-dns-proxy[0].resolver_url='https://dns.malw.link/dns-query'\n"
                printf "https-dns-proxy.@https-dns-proxy[1].url_prefix='https://dns.comss.one:443/dns-query'\n"
                ;;
            *) return 1 ;;
        esac
    }
    local base_opt
    base_opt=$(combo_build_args safe safe) || return 1
    zapret_set_opt "${base_opt}" >/dev/null 2>&1 || return 1

    # Enable auto DoH fix: detects malw.link and comss.one from UCI
    doh_fix_apply auto >/dev/null 2>&1 || return 1
    [ "$(doh_fix_get_mode)" = "auto" ] || return 1
    local opt1
    opt1=$(zapret_get_opt)
    echo "${opt1}" | grep -Fq -- '--hostlist-domains=dns.malw.link,dns.comss.one' || return 1
    echo "${opt1}" | grep -Fq -- 'hostfakesplit:host=common.dot.dns.yandex.net:midhost=midsld:badsum:tcp_ack=-66000' || return 1

    # Switch to all: replaces DoH profile idempotently (no duplicate --hostlist-domains)
    doh_fix_apply all >/dev/null 2>&1 || return 1
    [ "$(doh_fix_get_mode)" = "all" ] || return 1
    local opt2 count
    opt2=$(zapret_get_opt)
    count=$(printf '%s\n' "${opt2}" | grep -o -- '--hostlist-domains=' | wc -l | tr -d ' ')
    [ "${count}" -eq 1 ] || return 1
    echo "${opt2}" | grep -Fq -- 'xbox-dns.ru' || return 1
    combo_build_args safe safe | grep -Fq -- '--hostlist-domains=' || return 1

    # Remove DoH fix: restores original profiles without DoH rule
    doh_fix_remove >/dev/null 2>&1 || return 1
    [ "$(doh_fix_get_mode)" = "off" ] || return 1
    [ "$(zapret_get_opt)" = "${base_opt}" ]
)
check "DoH fix auto-detects UCI resolvers, updates idempotently, and removes cleanly" doh_fix_auto_and_lifecycle

doh_fix_rollback_on_failure() (
    fixture
    uci() {
        case "$1" in
            show) printf "https-dns-proxy.@https-dns-proxy[0].resolver_url='https://dns.quad9.net/dns-query'\n" ;;
            *) return 1 ;;
        esac
    }
    FAIL_RESTART=1
    ! doh_fix_apply auto >/dev/null 2>&1 || return 1
    [ "$(doh_fix_get_mode)" = "off" ] &&
        cmp -s "${ZAPRET2_CONFIG}" "${CASE_DIR}/original"
)
check "DoH fix rolls back state file and config when restart fails" doh_fix_rollback_on_failure

z2m_remote_version_check() (
    fixture
    zapret_get_installed_version() { echo "1.0.8"; }
    zapret_get_latest_version() { echo "1.0.8"; }
    z2m_get_latest_version() { echo "9.9.9"; }
    run_check_updates_cli | grep -Fq "Доступно обновление до v9.9.9!"
)
check "run_check_updates_cli detects newer Z2-Manager version on GitHub" z2m_remote_version_check

shell_syntax() {
    find "${ROOT}" -name '*.sh' -exec sh -n {} \; > "${TMP_ROOT}/syntax-log" 2>&1
    [ ! -s "${TMP_ROOT}/syntax-log" ]
}
check "all shell files pass sh -n" shell_syntax

abrupt_worker_preserves_snapshot() (
    fixture
    abrupt() { echo temporary > "$ZAPRET2_CONFIG"; exec sh -c 'exit 1'; }
    ! z2m_run_guarded abrupt >/dev/null 2>&1 || return 1
    cmp -s "$CASE_DIR/original" "$Z2M_TMP"/operation.*/snapshot.*/config &&
        [ ! -e "$Z2M_TMP/operation.lock" ]
)
check "unexpected worker death keeps the original snapshot" abrupt_worker_preserves_snapshot

noop_keeps_service() (
    fixture
    zapret_stop() { : > "$CASE_DIR/stopped"; }
    z2m_run_guarded true && ! z2m_run_guarded false && [ ! -e "$CASE_DIR/stopped" ]
)
check "early exits without changes never interrupt the service" noop_keeps_service

flat_config_safe_edits() (
    fixture
    printf 'export NFQWS2_OPT="first\nsecond"\nUSER_KEY=42\n' > "$ZAPRET2_CONFIG"
    [ "$(zapret_get_opt)" = "first second" ] || return 1
    zapret_write_opt_to_config new && [ "$(zapret_get_opt)" = new ] || return 1
    grep -qx 'USER_KEY=42' "$ZAPRET2_CONFIG" || return 1
    printf 'NFQWS2_OPT="unfinished\nUSER_KEY=42\n' > "$ZAPRET2_CONFIG"
    cp "$ZAPRET2_CONFIG" "$CASE_DIR/bad"
    zapret_stop() { : > "$CASE_DIR/stopped"; }
    ! zapret_set_opt new 2>/dev/null && [ ! -e "$CASE_DIR/stopped" ] &&
        ! zapret_write_opt_to_config new &&
        cmp -s "$CASE_DIR/bad" "$ZAPRET2_CONFIG" &&
        cmp -s "$CASE_DIR/bad" "$ZAPRET2_CONFIG".broken.*
)
check "multiline exported options round trip and malformed files are preserved" flat_config_safe_edits

single_uci_commit() (
    fixture
    : > "$UCI_CONFIG"
    uci() {
        case "$1" in
            -q) grep -F "$3=" "$UCI_CONFIG" | tail -1 | cut -d= -f2- ;;
            set) echo "$2" >> "$UCI_CONFIG" ;;
            commit) echo "$2" >> "$CASE_DIR/commits" ;;
            *) return 1 ;;
        esac
    }
    eval "$REAL_ZAPRET_RESTART"
    zapret_set_opt_raw candidate 8443 &&
        [ "$(cat "$CASE_DIR/commits")" = zapret2 ] &&
        [ "$(zapret_get_opt)" = candidate ]
)
check "one apply batches UCI changes into one commit" single_uci_commit

ws_preserves_user_settings() (
    fixture
    zapret_write_opt_to_config '--filter-tcp=80' || return 1
    zapret_write_ports_tcp_keepalive 8443 || return 1
    flowseal_apply_ws_mode off && [ "$(zapret_get_ports_tcp_keepalive)" = 8443 ] &&
        [ "$(cat "$CASE_DIR/restarts")" = 0 ] || return 1
    flowseal_apply_ws_mode ws-disorder && flowseal_apply_ws_mode off &&
        [ "$(zapret_get_ports_tcp_keepalive)" = 8443 ] || return 1
    flowseal_apply_ws_mode ws-disorder && zapret_write_ports_tcp_keepalive 9000 &&
        flowseal_apply_ws_mode off && [ "$(zapret_get_ports_tcp_keepalive)" = 9000 ]
)
check "WS preserves previous and manually edited keepalive values" ws_preserves_user_settings

gamefilter_off_after_replace() (
    fixture
    DEFAULT_PORTS_TCP=80,443 DEFAULT_PORTS_UDP=443
    zapret_set_opt "$(flowseal_get_opt 6)" "" && flowseal_apply_gamefilter_mode tcp &&
        zapret_set_opt '--filter-tcp=80' "" && flowseal_apply_gamefilter_mode off &&
        [ "$(flowseal_gamefilter_mode)" = off ] && [ "$(zapret_get_ports_tcp)" = 80,443 ] &&
        [ "$(zapret_get_opt)" = '--filter-tcp=80' ]
)
check "GameFilter releases old ports after the profile was replaced" gamefilter_off_after_replace

vpn_scope_and_tcp_edits() (
    fixture
    zapret_write_opt_to_config '--filter-tcp=443' || return 1
    z2m_run_guarded vpn_wg_apply auto zero && z2m_run_guarded vpn_wg_apply 51820 zero &&
        [ "$(zapret_get_ports_udp)" = '443,51820' ] || return 1
    zapret_set_ports 80,443,9000 443,51820 && z2m_run_guarded vpn_wg_disable &&
        zapret_set_opt '--filter-tcp=443' &&
        [ "$(zapret_get_ports_udp)" = 443 ] && [ "$(zapret_get_ports_tcp)" = 80,443,9000 ] &&
        [ -f "$ZAPRET2_DIR/.z2m-ports-manual" ]
)
check "narrowing VPN scope releases old ports and respects manual TCP edits" vpn_scope_and_tcp_edits

doh_ignores_foreign_rules() (
    fixture
    local original='--filter-tcp=443 --filter-l7=tls --hostlist-domains=example.org --new --filter-tcp=80'
    zapret_write_opt_to_config "$original" && doh_fix_remove &&
        [ "$(zapret_get_opt)" = "$original" ] || return 1
    doh_fix_apply auto && doh_fix_remove && [ "$(zapret_get_opt)" = "$original" ]
)
check "DoH removal leaves unrelated domain rules alone" doh_ignores_foreign_rules

dns_failed_restart() (
    fixture
    local config="$CASE_DIR/dhcp"
    echo saved > "$config"
    uci() {
        [ "$1" != -q ] || shift
        case "$1" in
            get|export) cat "$config" ;;
            delete) : > "$config" ;;
            add_list) echo "$2" >> "$config" ;;
            import) cat > "$config" ;;
            commit|set) return 0 ;;
            *) return 1 ;;
        esac
    }
    dns_service() { [ "$(cat "$config")" = saved ]; }
    ! dns_change plain 192.0.2.1 192.0.2.2 && [ "$(cat "$config")" = saved ]
)
check "DNS restart failure restores the old upstream list" dns_failed_restart

failed_final_probe() (
    fixture
    selector_fixture
    if [ "$1" = run_strategy_generator ]; then
        generator_fixture
        probe_host_list() {
            if [ "$(cat "$CASE_DIR/restarts")" = 2 ]; then echo '3 3 15 15'
            else echo '0 3 0 15'; fi
        }
    else
        probe_hosts_map() {
            if [ -n "${PROBE_MAP_LOG:-}" ]; then echo "example.org 0"; else echo "example.org 1"; fi
        }
    fi
    ! "$1" >/dev/null 2>&1 && [ "$(cat "$CASE_DIR/restarts")" = 3 ] &&
        cmp -s "$CASE_DIR/original" "$ZAPRET2_CONFIG"
)
check "selector rolls back a failed final probe" failed_final_probe run_strategy_autoselect
check "generator rolls back a failed final probe" failed_final_probe run_strategy_generator

probe_shared_budget() (
    fixture
    probe_host_list() { echo "$Z2M_PROBE_MAX_JOBS"; }
    probe_job_limit() { echo "$Z2M_PROBE_MAX_JOBS"; }
    Z2M_PROBE_MAX_JOBS=5
    [ "$(probe_lists2 a b | tr '\n' ' ')" = '3 2 ' ] || return 1
    Z2M_PROBE_MAX_JOBS=1
    [ "$(probe_lists2 a b | tr '\n' ' ')" = '1 1 ' ]
)
check "two simultaneous lists split a single concurrency budget" probe_shared_budget

probe_error_labels() (
    fixture
    probe_dns_resolve() { echo 192.0.2.1; }
    curl() { return "$error"; }
    error=28
    [ "$(probe_dpi_verdict example.org)" = Timeout ] || return 1
    error=35
    [ "$(probe_dpi_verdict example.org)" = TLS ]
)
check "timeout and TLS errors do not claim a specific cause" probe_error_labels

deploy_failure_preserves_working_copy() (
    fixture
    local src="$CASE_DIR/release" live="$CASE_DIR/manager" bin="$CASE_DIR/bin"
    mkdir -p "$src/core" "$live" "$bin"
    printf 'MANIFEST\ncore/config.sh\nzapret2-manager.sh\n' > "$src/MANIFEST"
    echo 'version=2' > "$src/core/config.sh"
    echo original > "$live/version"
    echo previous > "$bin/z2m"
    echo 'if' > "$src/zapret2-manager.sh"
    ! manager_deploy "$src" "$live" "$bin" 2>/dev/null || return 1
    [ "$(cat "$live/version")" = original ] && [ "$(cat "$bin/z2m")" = previous ] || return 1
    # Fail verification after the swap, while one wrapper is already new.
    printf 'case "$0" in */manager/*) exit 1 ;; esac\n' > "$src/zapret2-manager.sh"
    ! manager_deploy "$src" "$live" "$bin" || return 1
    [ "$(cat "$live/version")" = original ] && [ "$(cat "$bin/z2m")" = previous ] &&
        [ ! -e "$bin/zsm" ] || return 1
    echo 'echo new' > "$src/zapret2-manager.sh"
    manager_deploy "$src" "$live" "$bin" &&
        [ "$("$bin/z2m" --help)" = new ] && [ "$("$bin/zsm" --help)" = new ]
)
check "staging and wrapper failures preserve the previous manager" deploy_failure_preserves_working_copy

verify_release_assets() (
    fixture
    local pkg="$CASE_DIR/file.ipk" expected
    printf package > "$pkg"
    expected=$(sha256sum "$pkg")
    jsonfilter() { [ "$4" = '@.assets[@.name="file.ipk"].digest' ] && echo "sha256:${expected%% *}"; }
    updater_verify_asset dummy file.ipk "$pkg" || return 1
    echo changed >> "$pkg"
    ! updater_verify_asset dummy file.ipk "$pkg" || return 1
    echo local > "$CASE_DIR/zapret2-1andrevich.pub"
    ! updater_apk_key dummy "$CASE_DIR" &&
        [ "$(cat "$CASE_DIR/zapret2-1andrevich.pub")" = local ] &&
        ! manager_path_valid '../invalid' && ! manager_path_valid '/absolute'
)
check "mismatched release data and unexpected signing keys fail closed" verify_release_assets

update_failure_rolls_back() (
    fixture
    local failure="$1"
    zapret_sync_fake_blobs() { return 0; }
    zapret_sync_hostlists() { return 0; }
    [ "$failure" != restart ] || FAIL_RESTART=1
    zapret_get_installed_version() { echo 1.0; }
    zapret_detect_system_arch() { SYSTEM_PKG_MGR=opkg SYSTEM_PKG_EXT=ipk SYSTEM_ARCH=test ARCH_CANDIDATES=test; }
    updater_download() { printf package > "$2"; }
    jsonfilter() {
        local digest
        digest=$(printf package | sha256sum)
        echo "sha256:${digest%% *}"
    }
    opkg() {
        [ "$1" = install ] || return 0
        echo changed > "$ZAPRET2_CONFIG"
        : > "$CASE_DIR/attempted"
        [ "$failure" != install ]
    }
    ! zapret_run_update 2.0 0 1 >/dev/null 2>&1 &&
        [ -f "$CASE_DIR/attempted" ] && cmp -s "$CASE_DIR/original" "$ZAPRET2_CONFIG" &&
        [ "$(cat "$CASE_DIR/status")" = running ] || return 1
    [ "$failure" = install ] || [ "$(cat "$CASE_DIR/restarts")" = 1 ]
)
for failure in install restart version; do
    check "failed update ($failure) restores settings and service" update_failure_rolls_back "$failure"
done

update_rc_numeric() (
    vercmp 1.0.6-rc10 1.0.6-rc2
    [ "$?" = 1 ]
)
check "prerelease sequence numbers are compared numerically" update_rc_numeric
