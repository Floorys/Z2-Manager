#!/bin/sh
# shellcheck disable=SC3043
# ==============================================================================
# Zapret2-Manager: Zapret2 Service & UCI Integration Layer
# Interacts natively with 1andrevich/zapret2-openwrt and custom installations
# ==============================================================================

[ -z "${Z2M_DIR:-}" ] && Z2M_DIR="$(cd "$(dirname "$0")/.." >/dev/null 2>&1 && pwd)"
[ -f "${Z2M_DIR}/core/config.sh" ] && . "${Z2M_DIR}/core/config.sh"

zapret_is_installed() {
    [ -f "${ZAPRET2_INIT}" ] && return 0
    [ -f "/etc/init.d/zapret" ] && return 0
    [ -f "${ZAPRET2_SYNC}" ] && return 0
    [ -f "${ZAPRET2_BIN}" ] && return 0
    [ -f "${UCI_CONFIG}" ] && return 0
    command -v nfqws2 >/dev/null 2>&1 && return 0
    command -v nfqws >/dev/null 2>&1 && return 0
    if command -v opkg >/dev/null 2>&1; then
        opkg list-installed 2>/dev/null | grep -qiE "^zapret2? " && return 0
    fi
    if command -v apk >/dev/null 2>&1; then
        apk info -e zapret2 2>/dev/null && return 0
    fi
    return 1
}

# A crashed daemon can stay as a zombie: it still answers pidof/pgrep but can
# neither be stopped nor filter traffic. Counting it as "running" made the
# manager report success and made every rollback look like a failure.
zapret_is_running() {
    local p state
    for p in $(pidof nfqws2 2>/dev/null) $(pgrep nfqws2 2>/dev/null) \
             $(pidof nfqws 2>/dev/null) $(pgrep nfqws 2>/dev/null); do
        if [ ! -r "/proc/${p}/stat" ]; then
            return 0
        fi
        state=$(sed 's/.*) //' "/proc/${p}/stat" 2>/dev/null | awk '{print $1}')
        [ "${state}" != "Z" ] && return 0
    done
    return 1
}

zapret_status() {
    if zapret_is_running; then
        echo "running"
        return 0
    else
        echo "stopped"
        return 3
    fi
}

# Detect installed Zapret2 package / binary version
zapret_get_installed_version() {
    local ver=""
    if command -v opkg >/dev/null 2>&1; then
        ver=$(opkg status zapret2 2>/dev/null | grep -i '^Version:' | awk '{print $2}')
        [ -z "${ver}" ] && ver=$(opkg list-installed zapret2 2>/dev/null | awk '{print $3}')
    fi
    if [ -z "${ver}" ] && command -v apk >/dev/null 2>&1; then
        ver=$(apk info -v zapret2 2>/dev/null | sed 's/^zapret2-//; s/-r[0-9]*$//')
        [ -z "${ver}" ] && ver=$(apk list -I zapret2 2>/dev/null | awk '{print $1}' | sed 's/^zapret2-//; s/-r[0-9]*$//')
    fi
    if [ -z "${ver}" ]; then
        local bin=""
        if [ -x "/opt/zapret2/nfq2/nfqws2" ]; then
            bin="/opt/zapret2/nfq2/nfqws2"
        elif [ -x "/opt/zapret2/nfqws2" ]; then
            bin="/opt/zapret2/nfqws2"
        elif command -v nfqws2 >/dev/null 2>&1; then
            bin="$(command -v nfqws2)"
        fi
        if [ -n "${bin}" ]; then
            ver=$("${bin}" --version 2>/dev/null | grep -i 'github version' | awk '{print $3}' | tr -d 'v')
        fi
    fi
    if [ -z "${ver}" ] && [ -f "${ZAPRET2_DIR}/version" ]; then
        ver=$(tr -d '\r\n ' < "${ZAPRET2_DIR}/version" 2>/dev/null)
    fi
    echo "${ver}" | sed 's/^v//'
}

# Starting the daemon must not touch autostart: one is "run now", the other is
# "run on boot". NFQWS2_ENABLE is the package's "daemon allowed" gate, so it is
# set here; run_on_boot stays untouched.
zapret_start() {
    zapret_set_daemon_enabled 1

    if [ -f "${ZAPRET2_SYNC}" ]; then
        chmod +x "${ZAPRET2_SYNC}" 2>/dev/null
        "${ZAPRET2_SYNC}" >/dev/null 2>&1 || return 1
    fi

    local init_script=""
    if [ -x "${ZAPRET2_INIT}" ]; then
        init_script="${ZAPRET2_INIT}"
    elif [ -x "/etc/init.d/zapret" ]; then
        init_script="/etc/init.d/zapret"
    fi

    if [ -n "${init_script}" ]; then
        "${init_script}" start >/dev/null 2>&1 || return 1
    fi

    # Poll for running status up to 5 seconds
    local i=0
    while [ "$i" -lt 5 ]; do
        if zapret_is_running; then
            return 0
        fi
        sleep 1
        i=$(( i + 1 ))
    done
    return 1
}

zapret_stop() {
    # Forbid the daemon so a concurrent init restart cannot bring it back.
    # Autostart (run_on_boot) is controlled separately.
    zapret_set_daemon_enabled 0

    local init_script=""
    if [ -x "${ZAPRET2_INIT}" ]; then
        init_script="${ZAPRET2_INIT}"
    elif [ -x "/etc/init.d/zapret" ]; then
        init_script="/etc/init.d/zapret"
    fi

    if [ -n "${init_script}" ]; then
        "${init_script}" stop >/dev/null 2>&1 || return 1
    fi

    # Poll for stopped status up to 5 seconds (success = process is gone)
    local i=0
    while [ "$i" -lt 5 ]; do
        if ! zapret_is_running; then
            return 0
        fi
        sleep 1
        i=$(( i + 1 ))
    done

    # If init script failed to stop background daemons, kill them cleanly
    if zapret_is_running; then
        killall nfqws2 nfqws 2>/dev/null
        sleep 1
        if zapret_is_running; then
            killall -9 nfqws2 nfqws 2>/dev/null
        fi
    fi

    if ! zapret_is_running; then
        return 0
    fi
    return 1
}

zapret_restart() {
    # A previous "stop" closes the package's daemon gate (NFQWS2_ENABLE=0).
    # Restart means "run it again": reopen the gate, leave autostart untouched.
    zapret_set_daemon_enabled 1

    if [ -f "${ZAPRET2_SYNC}" ]; then
        chmod +x "${ZAPRET2_SYNC}" 2>/dev/null
        "${ZAPRET2_SYNC}" >/dev/null 2>&1 || return 1
    fi

    local init_script=""
    if [ -x "${ZAPRET2_INIT}" ]; then
        init_script="${ZAPRET2_INIT}"
    elif [ -x "/etc/init.d/zapret" ]; then
        init_script="/etc/init.d/zapret"
    fi

    if [ -n "${init_script}" ]; then
        "${init_script}" restart >/dev/null 2>&1 || return 1
    fi

    # Poll for running status up to 5 seconds
    local i=0
    while [ "$i" -lt 5 ]; do
        if zapret_is_running; then
            return 0
        fi
        sleep 1
        i=$(( i + 1 ))
    done
    return 1
}

zapret_get_opt() {
    local val=""
    if command -v uci >/dev/null 2>&1 && [ -f "${UCI_CONFIG}" ]; then
        val="$(uci -q get "${UCI_SECTION}.NFQWS2_OPT")"
    fi
    if [ -z "${val}" ] && [ -f "${ZAPRET2_CONFIG}" ]; then
        val="$(grep "^NFQWS2_OPT=" "${ZAPRET2_CONFIG}" 2>/dev/null | cut -d'=' -f2- | sed 's/^"//; s/"$//')"
    fi
    echo "${val}"
}

# NFQWS2_OPT is written into a double-quoted shell assignment in
# /opt/zapret2/config, which the zapret2 init wrapper sources. Reject anything
# that could execute or break out of that assignment instead of escaping it.
zapret_opt_is_safe() {
    case "$1" in
        ''|*'"'*|*'$'*|*'`'*|*\\*) return 1 ;;
    esac
    # A newline would make every grep-based reader see a truncated value.
    [ "$(printf '%s' "$1" | wc -l)" -eq 0 ] || return 1
    # CR/tab are not metacharacters, but they corrupt the argument on the way
    # to nfqws2. BusyBox tr does not expand [:cntrl:], so name them explicitly.
    [ "$(printf '%s' "$1" | tr -d '\t\r')" = "$1" ]
}

# Write NFQWS2_OPT safely to /opt/zapret2/config
# - Handles multiline values by discarding continuation lines up to the closing quote
# - Passes replacement value via ENVIRON to prevent awk -v backslash unescaping
zapret_write_opt_to_config() {
    local opt_val="$1"
    [ -f "${ZAPRET2_CONFIG}" ] || return 0

    # Reject shell metacharacters instead of silently changing a user value.
    zapret_opt_is_safe "${opt_val}" || return 1
    z2m_prepare_runtime || return 1
    local tmp_cfg
    tmp_cfg=$(mktemp "${Z2M_TMP}/cfg.XXXXXX") || return 1

    Z2M_NEW_OPT="${opt_val}" awk '
        BEGIN {
            found = 0
            in_q = 0
            q_char = ""
        }
        {
            if (in_q) {
                if (index($0, q_char) > 0) {
                    in_q = 0
                }
                next
            }
            if ($0 ~ /^[[:space:]]*(export[[:space:]]+)?NFQWS2_OPT=/) {
                found = 1
                prefix = ""
                if ($0 ~ /^[[:space:]]*export/) {
                    prefix = "export "
                }
                print prefix "NFQWS2_OPT=\"" ENVIRON["Z2M_NEW_OPT"] "\""
                rest = substr($0, index($0, "=") + 1)
                sub(/^[[:space:]]+/, "", rest)
                first_char = substr(rest, 1, 1)
                if (first_char == "\"" || first_char == "\x27") {
                    q_char = first_char
                    val = substr(rest, 2)
                    if (index(val, q_char) == 0) {
                        in_q = 1
                    }
                }
                next
            }
            print
        }
        END {
            if (!found) {
                print "NFQWS2_OPT=\"" ENVIRON["Z2M_NEW_OPT"] "\""
            }
        }
    ' "${ZAPRET2_CONFIG}" > "${tmp_cfg}" && cat "${tmp_cfg}" > "${ZAPRET2_CONFIG}"
    local write_rc=$?
    rm -f "${tmp_cfg}" 2>/dev/null
    return "${write_rc}"
}

# Write NFQWS2_ENABLE safely to /opt/zapret2/config
zapret_write_enable_to_config() {
    local enable_val="$1"
    [ -f "${ZAPRET2_CONFIG}" ] || return 0
    z2m_prepare_runtime || return 1
    local tmp_cfg
    tmp_cfg=$(mktemp "${Z2M_TMP}/cfg_en.XXXXXX") || return 1

    Z2M_NEW_ENABLE="${enable_val}" awk '
        BEGIN { found = 0 }
        /^[[:space:]]*(export[[:space:]]+)?NFQWS2_ENABLE=/ {
            found = 1
            prefix = ""
            if ($0 ~ /^[[:space:]]*export/) prefix = "export "
            print prefix "NFQWS2_ENABLE=\"" ENVIRON["Z2M_NEW_ENABLE"] "\""
            next
        }
        { print }
        END {
            if (!found) {
                print "NFQWS2_ENABLE=\"" ENVIRON["Z2M_NEW_ENABLE"] "\""
            }
        }
    ' "${ZAPRET2_CONFIG}" > "${tmp_cfg}" && cat "${tmp_cfg}" > "${ZAPRET2_CONFIG}"
    local write_rc=$?
    rm -f "${tmp_cfg}" 2>/dev/null
    return "${write_rc}"
}

# The package gates the daemon itself with NFQWS2_ENABLE (standard_mode_nfqws
# refuses to start when it is 0), while autostart on boot is gated by
# run_on_boot. Keep them separate: a one-off start or a strategy apply must be
# able to run the daemon without turning autostart back on.
zapret_set_daemon_enabled() {
    local enable="${1:-1}"
    local rc=0
    if command -v uci >/dev/null 2>&1 && [ -f "${UCI_CONFIG}" ]; then
        uci set "${UCI_SECTION}.NFQWS2_ENABLE=${enable}" || rc=1
        uci commit zapret2 2>/dev/null || rc=1
    fi
    if [ -f "${ZAPRET2_CONFIG}" ]; then
        zapret_write_enable_to_config "${enable}" || rc=1
    fi
    [ "${rc}" -eq 0 ] || return 1
    return 0
}

# Synchronize autostart state across OpenWrt UCI and /opt/zapret2/config.
# The zapret2 init wrapper decides "enabled" by zapret2.config.run_on_boot, so
# that key is written too: writing only NFQWS2_ENABLE left the service enabled
# for the package's boot/hotplug hooks and the manager's own "disable" was
# silently ignored.
zapret_set_enabled() {
    local enable="${1:-1}"
    local rc=0

    if command -v uci >/dev/null 2>&1 && [ -f "${UCI_CONFIG}" ]; then
        uci set "${UCI_SECTION}.run_on_boot=${enable}" || rc=1
        uci set "${UCI_SECTION}.NFQWS2_ENABLE=${enable}" || rc=1
        uci set "${UCI_SECTION}.enabled=${enable}" 2>/dev/null || true
        uci commit zapret2 2>/dev/null || rc=1
    fi

    if [ -f "${ZAPRET2_CONFIG}" ]; then
        zapret_write_enable_to_config "${enable}" || rc=1
    fi

    [ "${rc}" -eq 0 ] || return 1
    return 0
}

# Check if the service is allowed to start on boot. run_on_boot is authoritative:
# NFQWS2_ENABLE may be left at 1 by the package while the user disabled boot
# start, and the init.d symlink alone does not express the package's veto.
zapret_is_enabled() {
    local uci_val=""
    if command -v uci >/dev/null 2>&1 && [ -f "${UCI_CONFIG}" ]; then
        uci_val="$(uci -q get "${UCI_SECTION}.run_on_boot")"
        [ -z "${uci_val}" ] && uci_val="$(uci -q get "${UCI_SECTION}.NFQWS2_ENABLE")"
        [ -z "${uci_val}" ] && uci_val="$(uci -q get "${UCI_SECTION}.enabled")"
    fi
    if [ -n "${uci_val}" ]; then
        [ "${uci_val}" = "1" ] && return 0
        return 1
    fi
    if [ -f "${ZAPRET2_CONFIG}" ]; then
        local cfg_val
        cfg_val="$(grep "^NFQWS2_ENABLE=" "${ZAPRET2_CONFIG}" 2>/dev/null | cut -d'=' -f2- | tr -d '"\r\n ')"
        if [ -n "${cfg_val}" ]; then
            [ "${cfg_val}" = "1" ] && return 0
            return 1
        fi
    fi
    if [ -x "${ZAPRET2_INIT}" ]; then
        "${ZAPRET2_INIT}" enabled 2>/dev/null && return 0
    elif [ -x "/etc/init.d/zapret" ]; then
        /etc/init.d/zapret enabled 2>/dev/null && return 0
    fi
    return 1
}

# The zapret2 init wrapper sources /opt/zapret2/config on every invocation.
# An interrupted package update or a manual cleanup can leave it missing
# ("Wrong main config"), after which every strategy apply fails. Recreate it
# from config.default and pull the user's values back from UCI.
zapret_ensure_config() {
    [ -f "${ZAPRET2_CONFIG}" ] && return 0
    [ -f "${ZAPRET2_CONFIG_DEF}" ] || return 1
    cp -f "${ZAPRET2_CONFIG_DEF}" "${ZAPRET2_CONFIG}" || return 1
    if [ -f "${ZAPRET2_SYNC}" ]; then
        chmod +x "${ZAPRET2_SYNC}" 2>/dev/null
        "${ZAPRET2_SYNC}" >/dev/null 2>&1 || true
    fi
    return 0
}

# Snapshot both representations and the original service state. Never guess the
# backup format from its contents: arbitrary user options can contain any text.
zapret_backup_config() {
    z2m_prepare_runtime || return 1
    # A snapshot without a config must not make a later rollback delete it.
    zapret_ensure_config || true
    local backup_file
    backup_file=$(mktemp -d "${Z2M_TMP}/snapshot.XXXXXX") || return 1
    zapret_status > "${backup_file}/status"
    if command -v uci >/dev/null 2>&1 && [ -f "${UCI_CONFIG}" ]; then
        if ! uci export zapret2 > "${backup_file}/uci" 2>/dev/null; then
            rm -r "${backup_file}"
            return 1
        fi
    fi
    if [ -f "${ZAPRET2_CONFIG}" ]; then
        cp -p "${ZAPRET2_CONFIG}" "${backup_file}/config" || { rm -r "${backup_file}"; return 1; }
    fi
    [ -f "${backup_file}/uci" ] || [ -f "${backup_file}/config" ] || {
        rm -r "${backup_file}"; return 1;
    }
    local custom="${ZAPRET2_DIR}/init.d/openwrt/custom.d/50-script.sh"
    if [ -e "${custom}" ] || [ -L "${custom}" ]; then
        cp -Pp "${custom}" "${backup_file}/custom" || { rm -r "${backup_file}"; return 1; }
    fi
    if [ -d "${ZAPRET2_DIR}/.z2m-discord" ]; then
        cp -Rp "${ZAPRET2_DIR}/.z2m-discord" "${backup_file}/discord-state" || {
            rm -r "${backup_file}"; return 1;
        }
    fi
    if [ -f "${ZAPRET2_DIR}/.z2m-doh-fix" ]; then
        cp -p "${ZAPRET2_DIR}/.z2m-doh-fix" "${backup_file}/doh-fix" || {
            rm -r "${backup_file}"; return 1;
        }
    fi
    if [ -f "${ZAPRET2_DIR}/.z2m-flowseal-gamefilter" ]; then
        cp -p "${ZAPRET2_DIR}/.z2m-flowseal-gamefilter" "${backup_file}/flowseal-gamefilter" || {
            rm -r "${backup_file}"; return 1;
        }
    fi
    if [ -f "${ZAPRET2_DIR}/.z2m-ports-manual" ]; then
        cp -p "${ZAPRET2_DIR}/.z2m-ports-manual" "${backup_file}/ports-manual" || {
            rm -r "${backup_file}"; return 1;
        }
    fi
    if [ -f "${ZAPRET2_DIR}/.z2m-vpn-ports" ]; then
        cp -p "${ZAPRET2_DIR}/.z2m-vpn-ports" "${backup_file}/vpn-ports" || {
            rm -r "${backup_file}"; return 1;
        }
    fi
    echo "${backup_file}"
}

# Last service/daemon log lines. A failed start is almost always explained
# here ("unsupported argument", "file not found", OOM kill), so print them
# instead of leaving the user with a bare "rollback incomplete". Only the first
# failure of a run is printed: a 17-strategy sweep must not become a log dump.
zapret_log_hint() {
    [ "${Z2M_LOG_HINT_SHOWN:-0}" = 1 ] && return 0
    command -v logread >/dev/null 2>&1 || return 0
    local lines
    # LuCI logs "accepted login ... /admin/services/zapret2/settings" through
    # uhttpd as daemon.err; it mentions zapret only in the URL and is not a
    # service error. Filter it so the hint shows the actual nfqws message.
    lines=$(logread 2>/dev/null | grep -iE 'nfqws|zapret' \
        | grep -viE 'luci:|/admin/services/zapret' | tail -n 6)
    [ -n "${lines}" ] || return 0
    Z2M_LOG_HINT_SHOWN=1
    # Progress lines have no trailing newline; drop the current line first.
    printf '\r\033[K%s\n' "${lines}" >&2
}

# Stop using the current custom script before replacing it, so its firewall
# cleanup still runs. Keep the snapshot if any part of recovery fails.
zapret_restore_config() {
    local backup_file="$1"
    [ -d "${backup_file}" ] && [ -f "${backup_file}/status" ] || return 1
    local rc=0 failed=""
    zapret_stop || { rc=1; failed="${failed} stop"; }
    if [ -f "${backup_file}/uci" ]; then
        uci import zapret2 < "${backup_file}/uci" 2>/dev/null || { rc=1; failed="${failed} uci-import"; }
        uci commit zapret2 2>/dev/null || { rc=1; failed="${failed} uci-commit"; }
    fi
    if [ -f "${backup_file}/config" ]; then
        cp -p "${backup_file}/config" "${ZAPRET2_CONFIG}" || { rc=1; failed="${failed} config"; }
    else
        # The snapshot was taken without a config file. Deleting the live one
        # would leave the whole service unbootable, so recreate it instead.
        zapret_ensure_config || { rc=1; failed="${failed} config-missing"; }
    fi
    local custom="${ZAPRET2_DIR}/init.d/openwrt/custom.d/50-script.sh"
    rm -f "${custom}" || { rc=1; failed="${failed} custom"; }
    if [ -e "${backup_file}/custom" ] || [ -L "${backup_file}/custom" ]; then
        mkdir -p "${custom%/*}" && cp -Pp "${backup_file}/custom" "${custom}" || { rc=1; failed="${failed} custom"; }
    fi
    if [ -d "${ZAPRET2_DIR}/.z2m-discord" ]; then
        rm -r "${ZAPRET2_DIR}/.z2m-discord" || { rc=1; failed="${failed} discord"; }
    fi
    if [ -d "${backup_file}/discord-state" ]; then
        cp -Rp "${backup_file}/discord-state" "${ZAPRET2_DIR}/.z2m-discord" || { rc=1; failed="${failed} discord"; }
    fi
    rm -f "${ZAPRET2_DIR}/.z2m-doh-fix" || { rc=1; failed="${failed} doh"; }
    if [ -f "${backup_file}/doh-fix" ]; then
        cp -p "${backup_file}/doh-fix" "${ZAPRET2_DIR}/.z2m-doh-fix" || { rc=1; failed="${failed} doh"; }
    fi
    rm -f "${ZAPRET2_DIR}/.z2m-flowseal-gamefilter" || { rc=1; failed="${failed} flowseal-gamefilter"; }
    if [ -f "${backup_file}/flowseal-gamefilter" ]; then
        cp -p "${backup_file}/flowseal-gamefilter" "${ZAPRET2_DIR}/.z2m-flowseal-gamefilter" || {
            rc=1; failed="${failed} flowseal-gamefilter";
        }
    fi
    rm -f "${ZAPRET2_DIR}/.z2m-ports-manual" || { rc=1; failed="${failed} ports-manual"; }
    if [ -f "${backup_file}/ports-manual" ]; then
        cp -p "${backup_file}/ports-manual" "${ZAPRET2_DIR}/.z2m-ports-manual" || {
            rc=1; failed="${failed} ports-manual";
        }
    fi
    rm -f "${ZAPRET2_DIR}/.z2m-vpn-ports" || { rc=1; failed="${failed} vpn-ports"; }
    if [ -f "${backup_file}/vpn-ports" ]; then
        cp -p "${backup_file}/vpn-ports" "${ZAPRET2_DIR}/.z2m-vpn-ports" || {
            rc=1; failed="${failed} vpn-ports";
        }
    fi
    if [ "$(cat "${backup_file}/status")" = running ]; then
        # nfqws2 can need a moment after a crash; one retry covers a slow start
        # without leaving the user with a stopped service and a scary message.
        if ! zapret_start; then
            sleep 2
            zapret_start || { rc=1; failed="${failed} start"; }
        fi
    fi
    # sync_config may regenerate this file during start. Restore exact bytes too.
    if [ -f "${backup_file}/config" ]; then
        cp -p "${backup_file}/config" "${ZAPRET2_CONFIG}" || { rc=1; failed="${failed} config-final"; }
    fi
    if [ "${rc}" -eq 0 ]; then
        rm -r "${backup_file}"
        return 0
    fi
    printf 'Откат не завершён (шаги:%s). Резервная копия: %s\n' "${failed}" "${backup_file}" >&2
    zapret_log_hint
    return 1
}

# One worker per workflow, never nested workers. The parent forwards signals and
# waits for EXIT recovery to finish before returning to the interactive menu.
# A signal exits the worker, rather than returning into a mutating function.

# /proc start time (field 22) of a PID; empty when /proc is unavailable.
# Protects against PID reuse after a reboot or long uptime.
z2m_proc_starttime() {
    [ -r "/proc/$1/stat" ] || return 0
    # comm may contain spaces: drop everything up to its closing bracket first.
    sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | awk '{ print $20 }'
}

# The lock holder is alive only if its recorded PID still exists and was not
# reused by another process. A lock without a recorded PID is a leftover from
# a crashed run or an older manager version and is always treated as stale.
z2m_lock_holder_alive() {
    local lock_dir="$1" pid start cur comm
    pid=$(cat "${lock_dir}/pid" 2>/dev/null)
    case "${pid}" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "${pid}" 2>/dev/null || return 1
    cur=$(z2m_proc_starttime "${pid}")
    start=$(cat "${lock_dir}/start" 2>/dev/null)
    [ -n "${start}" ] && [ -n "${cur}" ] && [ "${start}" != "${cur}" ] && return 1
    if [ -r "/proc/${pid}/cmdline" ]; then
        comm=$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null)
        case "${comm}" in
            *zapret*|*z2m*|*zsm*|*sh*|*ash*|*bash*) ;;
            *) return 1 ;;
        esac
    fi
    return 0
}

z2m_run_guarded() {
    [ "${Z2M_GUARDED:-0}" = 1 ] && { "$@"; return $?; }
    z2m_prepare_runtime || return 1
    local runtime="${Z2M_TMP}" saved_traps worker rc signal_rc=0 backup work trap_file
    trap_file="${runtime}/traps.$$"
    trap > "${trap_file}" 2>/dev/null
    saved_traps=$(cat "${trap_file}" 2>/dev/null)
    rm -f "${trap_file}" 2>/dev/null
    mkdir "${runtime}/operation.lock" 2>/dev/null || {
        local lock_pid
        lock_pid=$(cat "${runtime}/operation.lock/pid" 2>/dev/null)
        if [ "${lock_pid}" = "$$" ]; then
            # The lock was left by a previous interrupted command in THIS very shell session.
            # A single-threaded shell cannot be running another operation concurrently.
            rm -r "${runtime}/operation.lock" 2>/dev/null
        elif z2m_lock_holder_alive "${runtime}/operation.lock"; then
            if [ -t 0 ] && [ "${Z2M_NONINTERACTIVE:-0}" != "1" ]; then
                local holder_cmd=""
                [ -r "/proc/${lock_pid}/cmdline" ] && \
                    holder_cmd=$(tr '\0' ' ' < "/proc/${lock_pid}/cmdline" 2>/dev/null)
                printf 'Обнаружена активная блокировка: %s/operation.lock (PID %s)\n' "${runtime}" "${lock_pid}" >&2
                [ -z "${holder_cmd}" ] || printf 'Держит: %s\n' "${holder_cmd}" >&2
                local ans
                ans=$(tui_prompt "Снять блокировку принудительно? Старый процесс продолжит работу [y/N]" "N")
                case "${ans}" in
                    y|Y|yes|YES)
                        rm -r "${runtime}/operation.lock" 2>/dev/null
                        ;;
                    *)
                        return 1
                        ;;
                esac
            else
                printf 'Другая операция уже выполняется: %s/operation.lock (PID %s)\n' \
                    "${runtime}" "${lock_pid}" >&2
                return 1
            fi
        else
            # Holder died (SIGKILL, closed terminal, power loss): the lock is stale.
            printf 'Обнаружена блокировка от завершённого процесса — удаляю: %s/operation.lock\n' \
                "${runtime}" >&2
            rm -r "${runtime}/operation.lock" 2>/dev/null
        fi
        mkdir "${runtime}/operation.lock" 2>/dev/null || {
            printf 'Другая операция уже выполняется: %s/operation.lock\n' "${runtime}" >&2
            return 1
        }
    }
    printf '%s\n' "$$" > "${runtime}/operation.lock/pid"
    z2m_proc_starttime "$$" > "${runtime}/operation.lock/start" 2>/dev/null
    work=$(mktemp -d "${runtime}/operation.XXXXXX") || {
        rm -r "${runtime}/operation.lock" 2>/dev/null; return 1;
    }
    local Z2M_TMP="${work}"
    export Z2M_TMP
    backup=$(zapret_backup_config) || {
        rm -r "${work}" "${runtime}/operation.lock" 2>/dev/null; return 1;
    }
    trap 'signal_rc=130; [ -z "${worker:-}" ] || kill -TERM "${worker}" 2>/dev/null' INT
    trap 'signal_rc=143; [ -z "${worker:-}" ] || kill -TERM "${worker}" 2>/dev/null' TERM
    trap 'signal_rc=129; [ -z "${worker:-}" ] || kill -HUP "${worker}" 2>/dev/null' HUP
    (
        export Z2M_GUARDED=1
        Z2M_TRANSACTION_COMMITTED=0
        trap 'exit 143' TERM
        trap 'exit 129' HUP
        trap 'exit 130' INT
        trap 'z2m_guard_finish "$?"' EXIT
        "$@"
        exit $?
    ) <&9 &
    worker=$!
    [ "${signal_rc}" -eq 0 ] || kill -TERM "${worker}" 2>/dev/null
    # wait can itself be interrupted. Do not let the parent resume early.
    while :; do
        wait "${worker}"
        rc=$?
        kill -0 "${worker}" 2>/dev/null || break
    done
    rm -r "${runtime}/operation.lock" 2>/dev/null
    trap - INT TERM HUP
    eval "${saved_traps}"
    if [ -f "${work}/recovery-failed" ]; then
        rc=1
    else
        rm -r "${work}" 2>/dev/null
        [ "${signal_rc}" -eq 0 ] || rc="${signal_rc}"
    fi
    return "${rc}"
} 9<&0

z2m_guard_finish() {
    local rc="$1"
    trap - EXIT
    trap '' INT TERM HUP
    if [ "${Z2M_TRANSACTION_COMMITTED:-0}" -ne 1 ]; then
        if ! zapret_restore_config "${backup}"; then
            : > "${Z2M_TMP}/recovery-failed"
            rc=1
        fi
    fi
    exit "${rc}"
}

z2m_transaction_commit() {
    Z2M_TRANSACTION_COMMITTED=1
}

# Repair corrupted /opt/zapret2/config caused by unescaped nested double quotes
zapret_repair_config() {
    if [ -f "${ZAPRET2_CONFIG}" ]; then
        if ! sh -n "${ZAPRET2_CONFIG}" 2>/dev/null; then
            local raw_opt
            raw_opt=$(zapret_get_opt | tr -d '"')
            [ -z "${raw_opt}" ] && raw_opt=$(grep "^NFQWS2_OPT=" "${ZAPRET2_CONFIG}" 2>/dev/null | sed 's/^NFQWS2_OPT=//' | tr -d '"')
            zapret_write_opt_to_config "${raw_opt}"
        fi
    fi
}

zapret_get_ports_tcp() {
    local val=""
    if command -v uci >/dev/null 2>&1 && [ -f "${UCI_CONFIG}" ]; then
        val="$(uci -q get "${UCI_SECTION}.NFQWS2_PORTS_TCP")"
        [ -z "${val}" ] && val="$(uci -q get zapret.config.NFQWS_PORTS_TCP)"
    fi
    if [ -z "${val}" ] && [ -f "${ZAPRET2_CONFIG}" ]; then
        val="$(grep "^NFQWS2_PORTS_TCP=" "${ZAPRET2_CONFIG}" 2>/dev/null | cut -d'=' -f2- | tr -d '"')"
        [ -z "${val}" ] && val="$(grep "^NFQWS_PORTS_TCP=" "${ZAPRET2_CONFIG}" 2>/dev/null | cut -d'=' -f2- | tr -d '"')"
    fi
    echo "${val:-80,443}"
}

zapret_get_ports_udp() {
    local val=""
    if command -v uci >/dev/null 2>&1 && [ -f "${UCI_CONFIG}" ]; then
        val="$(uci -q get "${UCI_SECTION}.NFQWS2_PORTS_UDP")"
        [ -z "${val}" ] && val="$(uci -q get zapret.config.NFQWS_PORTS_UDP)"
    fi
    if [ -z "${val}" ] && [ -f "${ZAPRET2_CONFIG}" ]; then
        val="$(grep "^NFQWS2_PORTS_UDP=" "${ZAPRET2_CONFIG}" 2>/dev/null | cut -d'=' -f2- | tr -d '"')"
        [ -z "${val}" ] && val="$(grep "^NFQWS_PORTS_UDP=" "${ZAPRET2_CONFIG}" 2>/dev/null | cut -d'=' -f2- | tr -d '"')"
    fi
    echo "${val:-443}"
}

zapret_get_ports_tcp_keepalive() {
    local val=""
    if command -v uci >/dev/null 2>&1 && [ -f "${UCI_CONFIG}" ]; then
        val="$(uci -q get "${UCI_SECTION}.NFQWS2_PORTS_TCP_KEEPALIVE")"
    fi
    if [ -z "${val}" ] && [ -f "${ZAPRET2_CONFIG}" ]; then
        val="$(grep "^NFQWS2_PORTS_TCP_KEEPALIVE=" "${ZAPRET2_CONFIG}" 2>/dev/null | cut -d'=' -f2- | tr -d '"')"
    fi
    [ "${val}" = "0" ] && val=""
    echo "${val}"
}

# Write NFQWS2_PORTS_TCP_KEEPALIVE to UCI and the flat config. An empty value
# (also stored as 0 in UCI, like the package default) disables keepalive.
zapret_write_ports_tcp_keepalive() {
    local val="$1" rc=0
    [ -z "${val}" ] || zapret_validate_ports "${val}" || return 2
    if command -v uci >/dev/null 2>&1 && [ -f "${UCI_CONFIG}" ]; then
        if [ -n "${val}" ]; then
            uci set "${UCI_SECTION}.NFQWS2_PORTS_TCP_KEEPALIVE=${val}" || rc=1
        else
            uci set "${UCI_SECTION}.NFQWS2_PORTS_TCP_KEEPALIVE=0" || rc=1
        fi
        uci commit zapret2 2>/dev/null || rc=1
    fi
    if [ -f "${ZAPRET2_CONFIG}" ]; then
        z2m_prepare_runtime || return 1
        local tmp_keepalive
        tmp_keepalive=$(mktemp "${Z2M_TMP}/keepalive.XXXXXX") || return 1
        Z2M_KEEPALIVE="${val}" awk '
            BEGIN {
                line = "NFQWS2_PORTS_TCP_KEEPALIVE=\"" ENVIRON["Z2M_KEEPALIVE"] "\""
                seen = 0
            }
            /^NFQWS2_PORTS_TCP_KEEPALIVE=/ { print line; seen = 1; next }
            { print }
            END { if (!seen) print line }
        ' "${ZAPRET2_CONFIG}" > "${tmp_keepalive}" &&
            cat "${tmp_keepalive}" > "${ZAPRET2_CONFIG}" || rc=1
        rm -f "${tmp_keepalive}" 2>/dev/null
    fi
    return "${rc}"
}

zapret_set_ports() {
    zapret_validate_ports "${1:-${DEFAULT_PORTS_TCP}}" || return 2
    zapret_validate_ports "${2:-${DEFAULT_PORTS_UDP}}" || return 2
    if [ "${Z2M_GUARDED:-0}" != 1 ]; then
        z2m_run_guarded zapret_apply_ports "$@"
        return $?
    fi
    local ports_backup
    ports_backup=$(zapret_backup_config) || return 1
    if zapret_set_ports_raw "$@"; then
        rm -r "${ports_backup}"
        return 0
    fi
    zapret_restore_config "${ports_backup}" || exit 1
    return 1
}

zapret_apply_ports() {
    zapret_set_ports "$@" || return $?
    z2m_transaction_commit
}

zapret_set_ports_raw() {
    local tcp_ports="$1"
    local udp_ports="$2"

    [ -z "${tcp_ports}" ] && tcp_ports="${DEFAULT_PORTS_TCP}"
    [ -z "${udp_ports}" ] && udp_ports="${DEFAULT_PORTS_UDP}"

    zapret_validate_ports "${tcp_ports}" || return 2
    zapret_validate_ports "${udp_ports}" || return 2

    local rc=0 wrote=0

    if command -v uci >/dev/null 2>&1 && [ -f "${UCI_CONFIG}" ]; then
        uci set "${UCI_SECTION}.NFQWS2_PORTS_TCP=${tcp_ports}" || rc=1
        uci set "${UCI_SECTION}.NFQWS2_PORTS_UDP=${udp_ports}" || rc=1
        wrote=1
        uci commit zapret2 2>/dev/null || rc=1
    fi

    if [ -f "${ZAPRET2_CONFIG}" ]; then
        wrote=1
        local tmp_ports
        z2m_prepare_runtime || return 1
        tmp_ports=$(mktemp "${Z2M_TMP}/ports.XXXXXX") || return 1
        Z2M_TCP="${tcp_ports}" Z2M_UDP="${udp_ports}" awk '
            BEGIN {
                tcp = "NFQWS2_PORTS_TCP=\"" ENVIRON["Z2M_TCP"] "\""
                udp = "NFQWS2_PORTS_UDP=\"" ENVIRON["Z2M_UDP"] "\""
                old_tcp = "NFQWS_PORTS_TCP=\"" ENVIRON["Z2M_TCP"] "\""
                old_udp = "NFQWS_PORTS_UDP=\"" ENVIRON["Z2M_UDP"] "\""
                seen_tcp = seen_udp = 0
            }
            /^NFQWS2_PORTS_TCP=/ { print tcp; seen_tcp = 1; next }
            /^NFQWS2_PORTS_UDP=/ { print udp; seen_udp = 1; next }
            /^NFQWS_PORTS_TCP=/ { print old_tcp; next }
            /^NFQWS_PORTS_UDP=/ { print old_udp; next }
            { print }
            END {
                if (!seen_tcp) print tcp
                if (!seen_udp) print udp
            }
        ' "${ZAPRET2_CONFIG}" > "${tmp_ports}" && cat "${tmp_ports}" > "${ZAPRET2_CONFIG}" || rc=1
        rm -f "${tmp_ports}" 2>/dev/null
    fi

    [ "${rc}" -eq 0 ] && [ "${wrote}" -eq 1 ] || return 1
    # From now on these are the user's explicit ports: do not "fix" them on the
    # next strategy apply (see zapret_ensure_full_ports).
    : > "${ZAPRET2_DIR}/.z2m-ports-manual" 2>/dev/null
    zapret_restart
}

# Validate a comma-separated list of ports and inclusive ranges.
zapret_validate_ports() {
    local ports="$1"
    [ -n "${ports}" ] || return 1
    echo "${ports}" | awk -F, '
        NF == 0 { exit 1 }
        {
            for (i = 1; i <= NF; i++) {
                if ($i !~ /^[0-9]+(-[0-9]+)?$/) exit 1
                split($i, p, "-")
                if (p[1] < 1 || p[1] > 65535) exit 1
                if (p[2] != "" && (p[2] < p[1] || p[2] > 65535)) exit 1
            }
        }
    '
}

zapret_ensure_full_ports() {
    local cur_tcp cur_udp changed=0
    local rc=0 wrote=0
    # A manual choice (menu 5) is authoritative, even if it is the minimal set.
    [ -f "${ZAPRET2_DIR}/.z2m-ports-manual" ] && return 0
    cur_tcp=$(zapret_get_ports_tcp)
    cur_udp=$(zapret_get_ports_udp)

    # If TCP is only standard 80,443, expand it to include Cloudflare/Alt HTTPS
    if [ "${cur_tcp}" = "80,443" ] || [ -z "${cur_tcp}" ]; then
        cur_tcp="${DEFAULT_PORTS_TCP}"
        changed=1
    fi

    # If UDP is only 443 or old partial range, expand it to include Discord voice and media
    if [ "${cur_udp}" = "443" ] || [ -z "${cur_udp}" ] || [ "${cur_udp}" = "443,19294-19344,50000-50100" ]; then
        cur_udp="${DEFAULT_PORTS_UDP}"
        changed=1
    fi

    if [ "${changed}" -eq 1 ]; then
        if command -v uci >/dev/null 2>&1 && [ -f "${UCI_CONFIG}" ]; then
            uci set "${UCI_SECTION}.NFQWS2_PORTS_TCP=${cur_tcp}" || rc=1
            uci set "${UCI_SECTION}.NFQWS2_PORTS_UDP=${cur_udp}" || rc=1
            wrote=1
            uci commit zapret2 2>/dev/null || rc=1
        fi
        if [ -f "${ZAPRET2_CONFIG}" ]; then
            wrote=1
            local tmp_ports
            z2m_prepare_runtime || return 1
            tmp_ports=$(mktemp "${Z2M_TMP}/ports.XXXXXX") || return 1
            Z2M_TCP="${cur_tcp}" Z2M_UDP="${cur_udp}" awk '
                BEGIN {
                    tcp = "NFQWS2_PORTS_TCP=\"" ENVIRON["Z2M_TCP"] "\""
                    udp = "NFQWS2_PORTS_UDP=\"" ENVIRON["Z2M_UDP"] "\""
                    old_tcp = "NFQWS_PORTS_TCP=\"" ENVIRON["Z2M_TCP"] "\""
                    old_udp = "NFQWS_PORTS_UDP=\"" ENVIRON["Z2M_UDP"] "\""
                    seen_tcp = seen_udp = 0
                }
                /^NFQWS2_PORTS_TCP=/ { print tcp; seen_tcp = 1; next }
                /^NFQWS2_PORTS_UDP=/ { print udp; seen_udp = 1; next }
                /^NFQWS_PORTS_TCP=/ { print old_tcp; next }
                /^NFQWS_PORTS_UDP=/ { print old_udp; next }
                { print }
                END {
                    if (!seen_tcp) print tcp
                    if (!seen_udp) print udp
                }
            ' "${ZAPRET2_CONFIG}" > "${tmp_ports}" && cat "${tmp_ports}" > "${ZAPRET2_CONFIG}" || rc=1
            rm -f "${tmp_ports}" 2>/dev/null
        fi
        [ "${rc}" -eq 0 ] && [ "${wrote}" -eq 1 ] || return 1
    fi
    return 0
}

# Apply new NFQWS2_OPT to OpenWrt UCI and restart service
# Safely writes without sed corruption (&, quotes, slashes) and pauses for stabilization
zapret_set_opt() {
    [ -n "${1:-}" ] || return 2
    zapret_opt_is_safe "$1" || return 2
    if [ "${Z2M_GUARDED:-0}" != 1 ]; then
        z2m_run_guarded zapret_apply_opt "$@"
        return $?
    fi
    local opt_backup
    opt_backup=$(zapret_backup_config) || return 1
    if zapret_set_opt_raw "$@"; then
        rm -r "${opt_backup}"
        return 0
    fi
    # Show why nfqws2 refused the strategy before rolling it back: the reason
    # lives in syslog, not in the exit code.
    zapret_log_hint
    zapret_restore_config "${opt_backup}" || exit 1
    return 1
}

zapret_apply_opt() {
    zapret_set_opt "$@" || return $?
    z2m_transaction_commit
}

zapret_set_opt_raw() {
    local new_opt="$1"
    local keepalive_tcp="${2-__unset__}"
    [ -n "${new_opt}" ] || return 2
    zapret_opt_is_safe "${new_opt}" || return 2
    local rc=0

    # Without the flat config nothing can start: fail here instead of writing a
    # half-config and letting the init script report "Wrong main config".
    zapret_ensure_config || return 1

    # The daemon may have been disabled by "stop": allow it again for this
    # apply without touching autostart on boot.
    zapret_set_daemon_enabled 1 || rc=1

    # Automatically ensure full ports are active so Discord and Web traffic are intercepted
    zapret_ensure_full_ports || return 1

    # WS (wssize_first_retry) needs full TCP interception for port 443. The
    # optional second argument lets the caller set/clear it atomically with the
    # option; callers that do not pass it keep the existing value untouched.
    if [ "${keepalive_tcp}" != "__unset__" ] &&
       [ "${keepalive_tcp}" != "$(zapret_get_ports_tcp_keepalive)" ]; then
        zapret_write_ports_tcp_keepalive "${keepalive_tcp}" || rc=1
    fi

    if command -v uci >/dev/null 2>&1 && [ -f "${UCI_CONFIG}" ]; then
        uci set "${UCI_SECTION}.NFQWS2_OPT=${new_opt}" || rc=1
        uci commit zapret2 2>/dev/null || rc=1
    fi

    # Also update /opt/zapret2/config safely using zapret_write_opt_to_config
    zapret_write_opt_to_config "${new_opt}" || rc=1

    [ "${rc}" -eq 0 ] || return 1

    # Restart service and let nfqws2 arm its rules before probing.
    # The settle time is tunable (Z2M_RESTART_SETTLE, default 1s).
    zapret_restart || return 1
    sleep "${Z2M_RESTART_SETTLE:-1}"
    zapret_is_running
}

# Synchronize and install bundled fake blobs into /opt/zapret2/files/fake
zapret_sync_fake_blobs() {
    local src_dir="${Z2M_DIR}/fake"
    local dst_dir="${ZAPRET2_FAKE_DIR}"

    mkdir -p "${dst_dir}" 2>/dev/null || return 1

    if [ -d "${src_dir}" ]; then
        for f in "${src_dir}"/*.bin; do
            [ -f "${f}" ] || continue
            cp -f "${f}" "${dst_dir}/" 2>/dev/null || return 1
        done
        chmod 644 "${dst_dir}"/*.bin 2>/dev/null || true
    fi
    return 0
}

# Synchronize bundled hostlists into /opt/zapret2/ipset
zapret_sync_hostlists() {
    local src_dir="${Z2M_DIR}/lists"
    local dst_dir="${ZAPRET2_IPSET_DIR}"
    local force="${1:-0}"

    mkdir -p "${dst_dir}" 2>/dev/null || return 1

    if [ -d "${src_dir}" ]; then
        for f in "${src_dir}"/*.txt; do
            [ -f "${f}" ] || continue
            [ "${force}" = "1" ] || [ ! -f "${dst_dir}/${f##*/}" ] || continue
            # Exclusions are edited by the user; a forced sync must not eat them.
            if [ "${force}" = "1" ]; then
                case "${f##*/}" in zapret-hosts-user-exclude.txt) continue ;; esac
            fi
            cp -f "${f}" "${dst_dir}/" 2>/dev/null || return 1
        done
        chmod 644 "${dst_dir}"/*.txt 2>/dev/null || true
    fi
    return 0
}

# Synchronize bundled custom scripts into /opt/zapret2/init.d/openwrt/custom.d
zapret_sync_custom_scripts() {
    local src_file="${Z2M_DIR}/templates/50-script.sh"
    local dst_dir="${ZAPRET2_DIR}/init.d/openwrt/custom.d"

    mkdir -p "${dst_dir}" 2>/dev/null

    # Installation/bootstrap must never replace an existing user script.
    if [ -f "${src_file}" ] && [ ! -e "${dst_dir}/50-script.sh" ] && [ ! -L "${dst_dir}/50-script.sh" ]; then
        cp -f "${src_file}" "${dst_dir}/50-script.sh" 2>/dev/null
        chmod 755 "${dst_dir}/50-script.sh" 2>/dev/null || true
    fi
    return 0
}
