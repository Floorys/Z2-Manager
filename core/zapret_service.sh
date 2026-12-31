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
    zapret_set_daemon_enabled 1 || return 1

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
    zapret_set_daemon_enabled 0 || return 1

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

    # Never signal unrelated instances by process name.
    if ! zapret_is_running; then
        return 0
    fi
    return 1
}

zapret_restart() {
    # A previous "stop" closes the package's daemon gate (NFQWS2_ENABLE=0).
    # Restart means "run it again": reopen the gate, leave autostart untouched.
    zapret_set_daemon_enabled 1 || return 1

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
    if command -v uci >/dev/null 2>&1 && [ -f "$UCI_CONFIG" ]; then
        val=$(uci -q get "$UCI_SECTION.NFQWS2_OPT")
        if [ -n "$val" ]; then printf '%s\n' "$val"; return 0; fi
    fi
    [ -f "$ZAPRET2_CONFIG" ] || return 0
    # Read literal assignments without executing the router configuration.
    awk '
        !q && /^[[:space:]]*(export[[:space:]]+)?NFQWS2_OPT=/ {
            sub(/^[^=]*=[[:space:]]*/, "")
            q = substr($0,1,1)
            if (q != "\"" && q != "\047") { value=$0; q=""; next }
            value=""; $0=substr($0,2)
        }
        q {
            end=index($0,q)
            if (end) { $0=substr($0,1,end-1); q="" }
            sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "")
            if (length($0)) value=value (length(value) ? " " : "") $0
        }
        END { if (q) exit 1; print value }
    ' "$ZAPRET2_CONFIG"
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
# Keep permissions and symlinks. Rename on the target filesystem only after validation.
zapret_edit_config() {
    local target tmp rc=1
    target=$(readlink -f "$ZAPRET2_CONFIG") || return 1
    sh -n "$target" 2>/dev/null || return 1
    tmp=$(mktemp "$target.XXXXXX") || return 1
    if cp -p "$target" "$tmp" && awk "$@" "$target" > "$tmp" &&
        sh -n "$tmp" && mv -f "$tmp" "$target"; then
        rc=0
    fi
    [ "$rc" = 0 ] || rm -f "$tmp"
    return "$rc"
}

zapret_write_opt_to_config() {
    local opt_val="$1"
    [ -f "${ZAPRET2_CONFIG}" ] || return 0

    # Reject shell metacharacters instead of silently changing a user value.
    zapret_opt_is_safe "${opt_val}" || return 1
    Z2M_NEW_OPT="$opt_val" zapret_edit_config '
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
            if (in_q) exit 1
            if (!found) {
                print "NFQWS2_OPT=\"" ENVIRON["Z2M_NEW_OPT"] "\""
            }
        }
    '
}

# Write NFQWS2_ENABLE safely to /opt/zapret2/config
zapret_write_enable_to_config() {
    local enable_val="$1"
    [ -f "${ZAPRET2_CONFIG}" ] || return 0
    Z2M_NEW_ENABLE="$enable_val" zapret_edit_config '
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
    '
}

# The package gates the daemon itself with NFQWS2_ENABLE (standard_mode_nfqws
# refuses to start when it is 0), while autostart on boot is gated by
# run_on_boot. Keep them separate: a one-off start or a strategy apply must be
# able to run the daemon without turning autostart back on.
zapret_set_daemon_enabled() {
    local enable="${1:-1}"
    if command -v uci >/dev/null 2>&1 && [ -f "$UCI_CONFIG" ]; then
        if [ "$(uci -q get "$UCI_SECTION.NFQWS2_ENABLE")" != "$enable" ]; then
            uci set "$UCI_SECTION.NFQWS2_ENABLE=$enable" || return 1
            [ "${defer_zapret_commit:-0}" = 1 ] || uci commit zapret2 || return 1
        fi
    fi
    if [ -f "$ZAPRET2_CONFIG" ] && ! grep -Fxq "NFQWS2_ENABLE=\"$enable\"" "$ZAPRET2_CONFIG"; then
        zapret_write_enable_to_config "$enable" || return 1
    fi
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
    local status=stopped
    zapret_is_running && status=running
    printf '%s\n' "$status" > "$backup_file/status" || { rm -r "$backup_file"; return 1; }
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
    local item
    for item in doh-fix flowseal-gamefilter ports-manual vpn-ports ws-keepalive; do
        [ -f "$ZAPRET2_DIR/.z2m-$item" ] || continue
        cp -p "$ZAPRET2_DIR/.z2m-$item" "$backup_file/$item" || {
            rm -r "$backup_file"; return 1;
        }
    done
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
    local item
    for item in doh-fix flowseal-gamefilter ports-manual vpn-ports ws-keepalive; do
        if [ -f "$backup_file/$item" ]; then
            cp -p "$backup_file/$item" "$ZAPRET2_DIR/.z2m-$item" || { rc=1; failed="$failed $item"; }
        else
            rm -f "$ZAPRET2_DIR/.z2m-$item" || { rc=1; failed="$failed $item"; }
        fi
    done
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

# Use the kernel lock where available. On minimal systems publish a complete PID
# record atomically, so a second invocation cannot mistake a new lock for a stale one.
z2m_with_lock() {
    if [ "${Z2M_LOCKED:-0}" = 1 ]; then "$@"; return $?; fi
    z2m_prepare_runtime || return 1
    z2m_locked_call "$@" 8>>"$Z2M_TMP/operation.flock"
}

z2m_locked_call() {
    local lock="$Z2M_TMP/operation.lock" owner pid="" start="" current rc
    if command -v flock >/dev/null 2>&1; then
        flock -n 8 || { printf 'Другая операция уже выполняется.\n' >&2; return 1; }
    fi
    if [ -d "$lock" ]; then
        # Older releases used a directory with separate PID and start files.
        pid=$(cat "$lock/pid" 2>/dev/null)
        start=$(cat "$lock/start" 2>/dev/null)
    elif [ -f "$lock" ]; then
        read -r pid start < "$lock" || return 1
    fi
    if [ -e "$lock" ]; then
        case "$pid" in
            ''|*[!0-9]*) ;;
            *)
                if [ "$pid" != "$$" ] && kill -0 "$pid" 2>/dev/null; then
                    current=$(z2m_proc_starttime "$pid")
                    if [ -z "$current" ] || [ -z "$start" ] || [ "$current" = "$start" ]; then
                        printf 'Другая операция уже выполняется (PID %s).\n' "$pid" >&2
                        return 1
                    fi
                fi ;;
        esac
        if [ -d "$lock" ]; then
            rm -f "$lock/pid" "$lock/start" && rmdir "$lock" || return 1
        else
            rm -f "$lock" || return 1
        fi
    fi
    owner=$(mktemp "$Z2M_TMP/owner.XXXXXX") || return 1
    if ! printf '%s %s\n' "$$" "$(z2m_proc_starttime "$$")" > "$owner" ||
        ! ln "$owner" "$lock" 2>/dev/null; then
        rm -f "$owner"
        return 1
    fi
    rm -f "$owner"
    local Z2M_LOCKED=1
    "$@" 8>&-
    rc=$?
    rm -f "$lock"
    return "$rc"
}

z2m_run_guarded() {
    if [ "${Z2M_GUARDED:-0}" = 1 ]; then "$@"; return $?; fi
    z2m_with_lock z2m_guard_worker "$@"
}

z2m_guard_worker() {
    local runtime="$Z2M_TMP" saved_traps worker rc signal_rc=0 backup work
    zapret_repair_config || return 1
    work=$(mktemp -d "$runtime/operation.XXXXXX") || return 1
    trap > "$work/traps"
    saved_traps=$(cat "$work/traps")
    local Z2M_TMP="${work}"
    export Z2M_TMP
    backup=$(zapret_backup_config) || {
        rm -r "$work" 2>/dev/null; return 1;
    }
    trap 'signal_rc=130; [ -z "${worker:-}" ] || kill -TERM "${worker}" 2>/dev/null' INT
    trap 'signal_rc=143; [ -z "${worker:-}" ] || kill -TERM "${worker}" 2>/dev/null' TERM
    trap 'signal_rc=129; [ -z "${worker:-}" ] || kill -HUP "${worker}" 2>/dev/null' HUP
    (
        export Z2M_GUARDED=1
        Z2M_TRANSACTION_COMMITTED=0
        Z2M_DIRTY=0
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
    trap - INT TERM HUP
    eval "${saved_traps}"
    if [ ! -f "$work/finished" ]; then
        printf 'Операция прервана. Сохранены данные восстановления в %s\n' "$work" >&2
        : > "$work/recovery-failed"
        rc=1
    elif [ -f "$work/recovery-failed" ]; then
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
    if [ "$Z2M_DIRTY" = 1 ] && [ "$Z2M_TRANSACTION_COMMITTED" != 1 ]; then
        if ! zapret_restore_config "${backup}"; then
            : > "${Z2M_TMP}/recovery-failed" || exit 1
            rc=1
        fi
    fi
    : > "$Z2M_TMP/finished" || rc=1
    exit "$rc"
}

z2m_transaction_commit() {
    Z2M_TRANSACTION_COMMITTED=1
}

# Preserve ambiguous input rather than guessing which settings belong to a value.
zapret_repair_config() {
    [ -f "$ZAPRET2_CONFIG" ] || return 0
    sh -n "$ZAPRET2_CONFIG" 2>/dev/null && return 0
    # An unclosed quote makes the boundary between the option and the next key ambiguous.
    local copy
    copy=$(mktemp "$ZAPRET2_CONFIG.broken.XXXXXX") || return 1
    cp -p "$ZAPRET2_CONFIG" "$copy" || return 1
    printf 'Конфигурация повреждена. Исходный файл не изменён. Копия %s\n' "$copy" >&2
    return 1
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
        [ "${defer_zapret_commit:-0}" = 1 ] || uci commit zapret2 || rc=1
    fi
    if [ -f "${ZAPRET2_CONFIG}" ]; then
        Z2M_KEEPALIVE="$val" zapret_edit_config '
            BEGIN {
                line = "NFQWS2_PORTS_TCP_KEEPALIVE=\"" ENVIRON["Z2M_KEEPALIVE"] "\""
                seen = 0
            }
            /^NFQWS2_PORTS_TCP_KEEPALIVE=/ { print line; seen = 1; next }
            { print }
            END { if (!seen) print line }
        ' || rc=1
    fi
    return "${rc}"
}

# Only restore values we changed. An intervening manual edit wins.
zapret_ws_keepalive() {
    local desired="$1" file="$ZAPRET2_DIR/.z2m-ws-keepalive" cur previous
    cur=$(zapret_get_ports_tcp_keepalive)
    if [ -n "$desired" ]; then
        [ "$cur" != "$desired" ] || return 0
        printf '%s\n' "$cur" > "$file" || return 1
        zapret_write_ports_tcp_keepalive "$desired"
    elif [ -f "$file" ]; then
        read -r previous < "$file" || return 1
        if [ "$cur" = 443 ] && [ "$cur" != "$previous" ]; then
            zapret_write_ports_tcp_keepalive "$previous" || return 1
        fi
        rm -f "$file"
    fi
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
    # Distinguish an explicit edit from a temporary port expansion by a preset.
    echo manual > "$ZAPRET2_DIR/.z2m-ports-manual" || return 1
    z2m_transaction_commit
}

zapret_set_ports_raw() {
    Z2M_DIRTY=1
    local tcp_ports="$1"
    local udp_ports="$2"

    [ -z "${tcp_ports}" ] && tcp_ports="${DEFAULT_PORTS_TCP}"
    [ -z "${udp_ports}" ] && udp_ports="${DEFAULT_PORTS_UDP}"

    zapret_validate_ports "${tcp_ports}" || return 2
    zapret_validate_ports "${udp_ports}" || return 2

    zapret_write_ports "$tcp_ports" "$udp_ports" || return 1
    : > "$ZAPRET2_DIR/.z2m-ports-manual" || return 1
    zapret_restart
}

zapret_write_ports() {
    local tcp_ports="$1" udp_ports="$2" rc=0 wrote=0
    if command -v uci >/dev/null 2>&1 && [ -f "${UCI_CONFIG}" ]; then
        uci set "${UCI_SECTION}.NFQWS2_PORTS_TCP=${tcp_ports}" || rc=1
        uci set "${UCI_SECTION}.NFQWS2_PORTS_UDP=${udp_ports}" || rc=1
        wrote=1
        [ "${defer_zapret_commit:-0}" = 1 ] || uci commit zapret2 || rc=1
    fi

    if [ -f "${ZAPRET2_CONFIG}" ]; then
        wrote=1
        Z2M_TCP="$tcp_ports" Z2M_UDP="$udp_ports" zapret_edit_config '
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
        ' || rc=1
    fi
    [ "$rc" -eq 0 ] && [ "$wrote" -eq 1 ]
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

    [ "$changed" = 0 ] || zapret_write_ports "$cur_tcp" "$cur_udp"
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
    Z2M_DIRTY=1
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
    local rc=0 defer_zapret_commit=1

    # Without the flat config nothing can start: fail here instead of writing a
    # half-config and letting the init script report "Wrong main config".
    zapret_ensure_config || return 1

    # The daemon may have been disabled by "stop": allow it again for this
    # apply without touching autostart on boot.
    zapret_set_daemon_enabled 1 || return 1

    # Automatically ensure full ports are active so Discord and Web traffic are intercepted
    zapret_ensure_full_ports || return 1

    # WS (wssize_first_retry) needs full TCP interception for port 443. The
    # optional second argument lets the caller set/clear it atomically with the
    # option; callers that do not pass it keep the existing value untouched.
    if [ "$keepalive_tcp" != "__unset__" ]; then
        zapret_ws_keepalive "$keepalive_tcp" || return 1
    elif [ -f "$ZAPRET2_DIR/.z2m-ws-keepalive" ]; then
        case "$new_opt" in
            *--lua-desync=wssize_first_retry*) ;;
            *) zapret_ws_keepalive "" || return 1 ;;
        esac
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
    defer_zapret_commit=0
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
            [ -f "$dst_dir/${f##*/}" ] || cp "$f" "$dst_dir/" || return 1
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
