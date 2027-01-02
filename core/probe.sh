#!/bin/sh
# shellcheck disable=SC3043
# ==============================================================================
# Zapret2-Manager: Fast Network Connectivity & DPI Probe Engine
# Adapted from Asterlike/zapret2UI NetProbe.cs for high performance on OpenWrt
# ==============================================================================

[ -z "${Z2M_DIR:-}" ] && Z2M_DIR="$(cd "$(dirname "$0")/.." >/dev/null 2>&1 && pwd)"
[ -f "${Z2M_DIR}/core/config.sh" ] && . "${Z2M_DIR}/core/config.sh"

probe_check_deps() {
    command -v curl >/dev/null 2>&1 && return 0
    command -v wget >/dev/null 2>&1 && return 0
    return 1
}

# Resolve human-readable category name for target hosts
probe_get_host_category() {
    local h="$1"
    case "${h}" in
        www.youtube.com)    echo "YouTube (Web)" ;;
        m.youtube.com)      echo "YouTube (Mobile)" ;;
        googlevideo.com|redirector.googlevideo.com|manifest.googlevideo.com) echo "YouTube (Видео)" ;;
        youtubei.googleapis.com) echo "YouTube (API)" ;;
        i.ytimg.com)        echo "YouTube (Превью)" ;;
        yt3.ggpht.com)      echo "YouTube (Аватарки)" ;;
        discord.com)        echo "Discord (Web)" ;;
        gateway.discord.gg) echo "Discord (Голос/GW)" ;;
        cdn.discordapp.com) echo "Discord (Медиа)" ;;
        media.discordapp.net) echo "Discord (Медиа CDN)" ;;
        rutracker.org)      echo "РКН / RuTracker" ;;
        x.com)              echo "РКН / Twitter (X)" ;;
        instagram.com)      echo "РКН / Instagram" ;;
        vk.com)             echo "Контроль связи" ;;
        *)                  echo "Веб-сервис" ;;
    esac
}

# Check if resolved IP looks like an ISP spoofed stub or local redirect
probe_is_spoofed_ip() {
    local ip="$1"
    case "${ip}" in
        127.*|0.0.0.0) return 0 ;;
        10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[0-1].*) return 0 ;;
        *) return 1 ;;
    esac
}

# DNS verification before probing
probe_dns_resolve() {
    local host="$1"
    local ip=""
    if command -v nslookup >/dev/null 2>&1; then
        # BusyBox prints "Address 1: 1.2.3.4" while other implementations
        # commonly print "Address: 1.2.3.4". In both cases the IP is last.
        ip=$(nslookup "${host}" 2>/dev/null | awk '
            /^Name:/ { answer = 1; next }
            answer && /^Address/ { print $NF; exit }
        ')
    fi
    if [ -z "${ip}" ] && command -v getent >/dev/null 2>&1; then
        ip=$(getent hosts "${host}" 2>/dev/null | awk '{print $1}')
    fi
    echo "${ip}"
}

# Unified curl probe helper:
# Runs curl with strict timeouts, evaluates curl exit code vs HTTP status,
# checks redirect headers against ISP block stubs (warning.rt.ru, eais.rkn.gov.ru).
# Returns:
#   0 : Success (Reachable, bypass working)
#   1 : Failure (DPI block, timeout, RST, TLS fail, or ISP block stub)
probe_curl_request() {
    local host="$1"
    local port="${2:-443}"
    local timeout="${3:-2}"
    shift 3
    # Optional curl flags are separate arguments, never an eval/string split.
    if [ "$#" -gt 0 ] && [ -z "$1" ]; then shift; fi
    local max_t=$(( timeout + 1 ))

    PROBE_CURL_EXIT=1
    PROBE_BLOCK_PAGE=0
    z2m_prepare_runtime || return 1
    local hdr_file body_file
    hdr_file=$(mktemp "${Z2M_TMP}/curl_hdr.XXXXXX")
    body_file=$(mktemp "${Z2M_TMP}/curl_body.XXXXXX")
    if [ -z "${hdr_file}" ] || [ -z "${body_file}" ]; then
        rm -f "${hdr_file}" "${body_file}" 2>/dev/null
        return 1
    fi

    # Capture HTTP headers and status code
    local http_code
    PROBE_CURL_EXIT=0
    [ -z "${CURL_INTERFACE:-}" ] || set -- "$@" --interface "${CURL_INTERFACE}"
    http_code=$(curl -sS -L --proto '=https' --proto-redir '=https' \
        --connect-timeout "${timeout}" -m "${max_t}" -A "${BROWSER_UA}" \
        "$@" --range 0-8191 --max-filesize 1048576 -D "${hdr_file}" -o "${body_file}" \
        -w "%{http_code}" "https://${host}:${port}/" 2>/dev/null)
    local curl_exit=$?
    if [ "${curl_exit}" -eq 2 ]; then
        # Minimal OpenWrt curl without --proto support: retry without proto restrictions
        http_code=$(curl -sS -L \
            --connect-timeout "${timeout}" -m "${max_t}" -A "${BROWSER_UA}" \
            "$@" --range 0-8191 --max-filesize 1048576 -D "${hdr_file}" -o "${body_file}" \
            -w "%{http_code}" "https://${host}:${port}/" 2>/dev/null)
        curl_exit=$?
    fi
    PROBE_CURL_EXIT="${curl_exit}"

    # Separate curl exit code from HTTP code
    if [ "${curl_exit}" -ne 0 ]; then
        rm -f "${hdr_file}" "${body_file}" 2>/dev/null
        return 1
    fi

    # Check for Russian ISP block page redirects in headers
    if [ -s "${hdr_file}" ]; then
        local loc
        loc=$(grep -i "^Location:" "${hdr_file}" 2>/dev/null | tr -d '\r\n')
        if [ -n "${loc}" ]; then
            if echo "${loc}" | grep -q -i -E "${BLOCK_MARKERS}"; then
                PROBE_BLOCK_PAGE=1
                rm -f "${hdr_file}" "${body_file}" 2>/dev/null
                return 1
            fi
        fi
    fi
    # Some ISP block pages return HTTP 200 and do not redirect.
    if [ "$http_code" = 451 ] || { [ -s "$body_file" ] && grep -qiE "$BLOCK_MARKERS" "$body_file" 2>/dev/null; }; then
        PROBE_BLOCK_PAGE=1
        rm -f "${hdr_file}" "${body_file}" 2>/dev/null
        return 1
    fi
    rm -f "${hdr_file}" "${body_file}" 2>/dev/null

    case "${http_code}" in
        2*|3*|400|401|403|404|405|409|429)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# Fast TLS Handshake & HTTP Reachability Probe
# Uses a small ranged GET with strict timeouts so block-page bodies can be checked.
probe_fast_tls() {
    local host="$1"
    local port="${2:-443}"
    local timeout="${3:-${Z2M_PROBE_TIMEOUT:-2}}"

    if command -v curl >/dev/null 2>&1; then
        probe_curl_request "${host}" "${port}" "${timeout}" ""
        return $?
    elif command -v wget >/dev/null 2>&1; then
        wget -q --spider --timeout="${timeout}" "https://${host}:${port}/" >/dev/null 2>&1 && return 0
    fi
    return 1
}

# TLS 1.2 probe (compatible with mbedTLS, wolfSSL, and OpenSSL curl)
probe_tls12() {
    local host="$1"
    local port="${2:-443}"
    local timeout="${3:-${Z2M_PROBE_TIMEOUT:-2}}"

    if command -v curl >/dev/null 2>&1; then
        probe_curl_request "${host}" "${port}" "${timeout}" --tlsv1.2 --tls-max 1.2
        return $?
    elif command -v openssl >/dev/null 2>&1; then
        printf "" | openssl s_client -servername "${host}" -connect "${host}:${port}" \
            -tls1_2 2>&1 | grep -q "CONNECTED" && return 0
    fi
    return 1
}

# Primary HTTP Reachability Check
probe_http_reach() {
    local host="$1"
    local timeout="${2:-2}"
    probe_fast_tls "${host}" 443 "${timeout}"
}

# ==============================================================================
# Concurrent probing engine
# Every host check is one curl process; they are spawned in parallel background
# jobs and aggregated afterwards, so a full host list costs one probe timeout
# instead of one timeout per host. Z2M_PROBE_PARALLEL=0 restores the strictly
# sequential behaviour for very weak routers.
# ==============================================================================

# Probe every host in $1 (timeout $2) and print "<host> <1|0>" lines.
# Optional $3 selects the probe type: "http" (default) or "tls12".
probe_job_limit() {
    local limit="${Z2M_PROBE_MAX_JOBS:-6}" mem_kb
    case "$limit" in ''|0*|*[!0-9]*) limit=1 ;; esac
    if [ "${Z2M_PROBE_PARALLEL:-1}" != 1 ]; then
        limit=1
    elif [ -r /proc/meminfo ]; then
        mem_kb=$(awk '/MemTotal/ {print $2; exit}' /proc/meminfo 2>/dev/null)
        [ -z "$mem_kb" ] || [ "$mem_kb" -ge 120000 ] || limit=1
    fi
    echo "$limit"
}

probe_domain_status() {
    [ "${Z2M_SHOW_PROBE_DOMAINS:-0}" = 1 ] || return 0
    printf '    [%s] %s\n' "$2" "$1" >&2
}

probe_measure_host() {
    local host="$1" timeout="$2" mode="$3" passed=0 label="$1"
    [ "$mode" != tls12 ] || label="$host (TLS 1.2)"
    probe_domain_status "$label" Тест
    if [ "$mode" = tls12 ]; then
        probe_tls12 "$host" 443 "$timeout" && passed=1
    else
        probe_http_reach "$host" "$timeout" && passed=1
    fi
    if [ "$passed" = 1 ]; then
        probe_domain_status "$label" OK
    else
        probe_domain_status "$label" Сбой
    fi
    [ "$passed" = 1 ]
}

probe_hosts_map() {
    local hosts="$1"
    local timeout="${2:-${Z2M_PROBE_TIMEOUT:-2}}"
    local mode="${3:-http}"
    local h i=0 passed ok dir="" pids="" p
    local max_jobs running=0
    max_jobs=$(probe_job_limit)
    if [ "$max_jobs" -gt 1 ]; then
        z2m_prepare_runtime 2>/dev/null
        dir=$(mktemp -d "${Z2M_TMP}/probe.XXXXXX" 2>/dev/null) || dir=""
    fi

    if [ -n "${dir}" ]; then
        for h in ${hosts}; do
            i=$(( i + 1 ))
            (
                ok=0
                probe_measure_host "$h" "$timeout" "$mode" && ok=1
                printf '%s' "${ok}" > "${dir}/${i}"
            ) &
            pids="${pids} $!"
            running=$(( running + 1 ))
            if [ "${running}" -ge "${max_jobs}" ]; then
                for p in ${pids}; do
                    wait "${p}" 2>/dev/null
                done
                pids=""
                running=0
            fi
        done
        for p in ${pids}; do
            wait "${p}" 2>/dev/null
        done
        i=0
        for h in ${hosts}; do
            i=$(( i + 1 ))
            passed=0
            [ "$(cat "${dir}/${i}" 2>/dev/null)" = "1" ] && passed=1
            echo "${h} ${passed}"
            [ -z "${PROBE_MAP_LOG:-}" ] || printf '%s %s\n' "${h}" "${passed}" >> "${PROBE_MAP_LOG}"
        done
        rm -rf "${dir}"
    else
        for h in ${hosts}; do
            passed=0
            probe_measure_host "$h" "$timeout" "$mode" && passed=1
            echo "${h} ${passed}"
            [ -z "${PROBE_MAP_LOG:-}" ] || printf '%s %s\n' "${h}" "${passed}" >> "${PROBE_MAP_LOG}"
        done
    fi
    return 0
}

# Aggregate host map into "<passed> <total>" (1 point per reachable host).
probe_hosts_count() {
    probe_hosts_map "$@" | awk '{ if ($2 == 1) ok++; total++ } END { print ok + 0, total + 0 }'
}

# Probe list of hosts with instant response
# Returns: "<passed_checks> <total_checks> <weighted_score> <max_weighted_score>"
probe_host_list() {
    local res
    res=$(probe_hosts_count "$@")
    echo "${res} $(( ${res%% *} * 5 )) $(( ${res##* } * 5 ))"
}

# ==============================================================================
# Real YouTube playback probe
# A reachable watch page or CDN root proves nothing: ISPs shape the video
# stream itself, so the only honest check is downloading a block of an actual
# videoplayback response and measuring how much of it arrives.
# Prints: "<0|1> <bytes> <KB/s>"; 1 only when size and speed thresholds pass.
# ==============================================================================
probe_youtube_video() {
    local id="${1:-${Z2M_VIDEO_ID}}" url="" stats cache="" video_host
    command -v curl >/dev/null 2>&1 || { echo "0 0 0"; return 1; }

    # Optional bind interface, kept as real arguments (never a split string).
    set --
    [ -z "${CURL_INTERFACE:-}" ] || set -- --interface "${CURL_INTERFACE}"

    # Autoselect probes the same clip dozens of times. The signed URL stays
    # valid for hours, so reuse it within the run and skip the watch page
    # (1-2 s) on every next measurement. Fresh after 60 minutes.
    z2m_prepare_runtime 2>/dev/null
    [ -n "${Z2M_TMP:-}" ] && cache="${Z2M_TMP}/yt_url_${id}"
    if [ -n "${cache}" ] && [ -s "${cache}" ] \
        && [ -n "$(find "${cache}" -mmin -60 2>/dev/null)" ]; then
        url=$(cat "${cache}" 2>/dev/null)
    fi
    case "${url}" in
        https://*) ;;
        *)
            # The signed stream URL sits in the player response as JSON:
            # escaped slashes and & as \u0026, all on one long line.
            probe_domain_status 'www.youtube.com (поиск видео)' Тест
            url=$(curl -sS -L -m 6 -A "${BROWSER_UA}" "$@" \
                "https://www.youtube.com/watch?v=${id}&bpctr=9999999999&has_verified=1" 2>/dev/null \
                | tr -d '\r' \
                | sed 's|\\u0026|\&|g; s|\\/|/|g' \
                | sed -n 's|.*"\(https://[^"]*googlevideo\.com/videoplayback[^"]*\)".*|\1|p' \
                | head -n 1)
            case "${url}" in
                https://*)
                    probe_domain_status 'www.youtube.com (поиск видео)' OK
                    [ -z "$cache" ] || printf '%s\n' "$url" > "$cache" 2>/dev/null
                    ;;
                *)
                    probe_domain_status 'www.youtube.com (поиск видео)' Сбой
                    echo "0 0 0"
                    return 1
                    ;;
            esac
            ;;
    esac

    # Показываем только домен, чтобы подписанный URL не попал в журнал.
    video_host=${url#https://}
    video_host=${video_host%%/*}
    case "$video_host" in
        *[!A-Za-z0-9.-]*) video_host=googlevideo.com ;;
        *.googlevideo.com|googlevideo.com) ;;
        *) video_host=googlevideo.com ;;
    esac
    probe_domain_status "$video_host (видео)" Тест
    # Partial GET only: the probe must not download more than the gate needs.
    stats=$(curl -sS -L -m "${Z2M_VIDEO_TIMEOUT}" -A "${BROWSER_UA}" "$@" \
        --range "0-$(( Z2M_VIDEO_BYTES - 1 ))" --max-filesize "$Z2M_VIDEO_BYTES" -o /dev/null \
        -w '%{http_code} %{size_download} %{speed_download}' \
        "$url" 2>/dev/null) || {
        probe_domain_status "$video_host (видео)" Сбой
        echo "0 0 0"
        return 1
    }
    local code bytes kbps passed=0
    code=$(printf '%s\n' "${stats}" | awk '{print int($1) + 0}')
    bytes=$(printf '%s\n' "${stats}" | awk '{print int($2) + 0}')
    kbps=$(printf '%s\n' "${stats}" | awk '{print int($3 / 1024) + 0}')

    case "${code}" in
        200|206)
            [ "$bytes" -ge "$Z2M_VIDEO_BYTES" ] && [ "$kbps" -ge "$Z2M_VIDEO_MIN_KBPS" ] && passed=1
            ;;
    esac
    if [ "$passed" = 1 ]; then
        probe_domain_status "$video_host (видео)" OK
    else
        probe_domain_status "$video_host (видео)" Сбой
    fi
    echo "$passed $bytes $kbps"
    [ "$passed" = 1 ]
}

# Probe two host lists concurrently; prints two "weighted" result lines
# (first line for list $1, second line for list $2).
probe_pair() {
    local measure="$1" a="$2" b="$3" timeout="${4:-$Z2M_PROBE_TIMEOUT}"
    local limit dir="" pa pb
    limit=$(probe_job_limit)
    if [ "$limit" -gt 1 ] && z2m_prepare_runtime; then
        dir=$(mktemp -d "$Z2M_TMP/probe2.XXXXXX" 2>/dev/null) || dir=""
    fi
    if [ -z "$dir" ]; then
        "$measure" "$a" "$timeout"
        "$measure" "$b" "$timeout"
        return $?
    fi
    Z2M_PROBE_MAX_JOBS=$(( (limit+1)/2 )) "$measure" "$a" "$timeout" > "$dir/a" &
    pa=$!
    Z2M_PROBE_MAX_JOBS=$(( limit/2 )) "$measure" "$b" "$timeout" > "$dir/b" &
    pb=$!
    wait "$pa" 2>/dev/null
    wait "$pb" 2>/dev/null
    cat "$dir/a" "$dir/b"
    rm -r "$dir"
}

probe_lists2() { probe_pair probe_host_list "$@"; }
probe_counts2() { probe_pair probe_hosts_count "$@"; }

probe_dpi_verdict() {
    local host="$1"
    local port="${2:-443}"

    if ! command -v curl >/dev/null 2>&1; then
        if probe_fast_tls "${host}" "${port}" 3; then
            echo "Clean"
        else
            echo "Unavailable"
        fi
        return 0
    fi

    # Check DNS spoofing first
    local ip
    ip=$(probe_dns_resolve "${host}")
    if [ -n "${ip}" ] && probe_is_spoofed_ip "${ip}"; then
        echo "DNSError"
        return 0
    fi

    # Use the same GET/status/header/body policy as the selection probe.
    PROBE_CURL_EXIT=0
    if probe_curl_request "${host}" "${port}" 3; then
        echo "Clean"
        return 0
    fi
    case "$PROBE_CURL_EXIT" in
        35) echo TLS ;;
        52|56) echo Receive ;;
        28) echo Timeout ;;
        6) echo DNSError ;;
        7) echo NoConnection ;;
        63) echo TooLarge ;;
        *)
            if [ "${PROBE_BLOCK_PAGE:-0}" = 1 ]; then echo Blocked
            else echo Unavailable; fi ;;
    esac
}
