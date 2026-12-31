#!/bin/sh
# ==============================================================================
# Zapret2-Manager: Updates & Package Management Module
# Handles update checks and upgrades for Zapret2 (1andrevich/zapret2-openwrt)
# and self-updates for Zapret2-Manager (Floorys/Z2-Manager)
# ==============================================================================

if [ -z "${Z2M_DIR:-}" ] || [ ! -d "${Z2M_DIR}/core" ]; then
    if [ -d "/opt/zapret2-manager/core" ]; then
        Z2M_DIR="/opt/zapret2-manager"
    elif [ -f "$(dirname "$0")/core/config.sh" ]; then
        Z2M_DIR="$(cd "$(dirname "$0")" >/dev/null 2>&1 && pwd)"
    elif [ -f "$(dirname "$0")/../core/config.sh" ]; then
        Z2M_DIR="$(cd "$(dirname "$0")/.." >/dev/null 2>&1 && pwd)"
    else
        Z2M_DIR="/opt/zapret2-manager"
    fi
fi
export Z2M_DIR
[ -f "${Z2M_DIR}/core/config.sh" ] && . "${Z2M_DIR}/core/config.sh"
[ -f "${Z2M_DIR}/core/tui.sh" ] && . "${Z2M_DIR}/core/tui.sh"
[ -f "${Z2M_DIR}/core/zapret_service.sh" ] && . "${Z2M_DIR}/core/zapret_service.sh"

# POSIX-compliant version comparison
# Returns:
#   0 : v1 == v2
#   1 : v1 > v2
#   2 : v1 < v2
vercmp() {
    local v1 v2 suffix1 suffix2
    # OpenWrt package revisions (-rN) do not change the upstream application
    # version and therefore compare equal to the corresponding release tag.
    v1=$(echo "$1" | sed 's/^v//; s/-r[0-9][0-9]*$//')
    v2=$(echo "$2" | sed 's/^v//; s/-r[0-9][0-9]*$//')
    [ "$v1" = "$v2" ] && return 0

    local i=1
    while [ "$i" -le 6 ]; do
        local p1 p2
        p1=$(echo "$v1" | cut -d. -f"$i")
        p2=$(echo "$v2" | cut -d. -f"$i")

        [ -z "$p1" ] && [ -z "$p2" ] && break
        [ -z "$p1" ] && p1=0
        [ -z "$p2" ] && p2=0

        p1=$(echo "$p1" | sed 's/[^0-9].*//')
        p2=$(echo "$p2" | sed 's/[^0-9].*//')
        [ -z "$p1" ] && p1=0
        [ -z "$p2" ] && p2=0

        if [ "$p1" -gt "$p2" ] 2>/dev/null; then
            return 1
        elif [ "$p1" -lt "$p2" ] 2>/dev/null; then
            return 2
        fi
        i=$(( i + 1 ))
    done
    suffix1=$(echo "${v1}" | sed 's/^[0-9.]*//')
    suffix2=$(echo "${v2}" | sed 's/^[0-9.]*//')
    [ "${suffix1}" = "${suffix2}" ] && return 0
    [ -z "${suffix1}" ] && return 1
    [ -z "${suffix2}" ] && return 2

    if [ "${suffix1%[0-9]}" != "$suffix1" ] && [ "${suffix2%[0-9]}" != "$suffix2" ]; then
        local prefix
        prefix=$(printf '%s' "$suffix1" | sed 's/[0-9]*$//')
        if [ "$prefix" = "$(printf '%s' "$suffix2" | sed 's/[0-9]*$//')" ]; then
            [ "${suffix1#"$prefix"}" -gt "${suffix2#"$prefix"}" ] && return 1
            [ "${suffix1#"$prefix"}" -lt "${suffix2#"$prefix"}" ] && return 2
        fi
    fi
    if [ "$(printf '%s\n%s\n' "${suffix1}" "${suffix2}" | LC_ALL=C sort | head -n1)" = "${suffix1}" ]; then
        return 2
    fi
    return 1
}

# Fetch latest Zapret2 release tag from GitHub (1andrevich/zapret2-openwrt)
zapret_get_latest_version() {
    local repo="${ZAPRET2_UPSTREAM_REPO:-1andrevich/zapret2-openwrt}"
    local tag=""

    # 1. Try redirect location from GitHub web releases/latest (avoids GitHub API 60 req/hr limits)
    if command -v curl >/dev/null 2>&1; then
        tag=$(curl -fsSI --proto '=https' --proto-redir '=https' --connect-timeout 5 -m 10 "https://github.com/${repo}/releases/latest" 2>/dev/null | grep -i "^location:" | sed 's/.*tag\///' | tr -d '\r\n ')
    fi
    if [ -z "${tag}" ] && command -v wget >/dev/null 2>&1; then
        tag=$(wget -S --spider --timeout=10 "https://github.com/${repo}/releases/latest" 2>&1 | grep -i "location:" | sed 's/.*tag\///' | tr -d '\r\n ')
    fi

    # 2. Fallback to GitHub REST API
    if [ -z "${tag}" ]; then
        if command -v curl >/dev/null 2>&1; then
            tag=$(curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 5 -m 10 "https://api.github.com/repos/${repo}/releases/latest" 2>/dev/null | grep '"tag_name":' | head -n1 | cut -d: -f2 | tr -d ' ",\r\n')
        elif command -v wget >/dev/null 2>&1; then
            tag=$(wget -qO- --timeout=10 "https://api.github.com/repos/${repo}/releases/latest" 2>/dev/null | grep '"tag_name":' | head -n1 | cut -d: -f2 | tr -d ' ",\r\n')
        fi
    fi

    echo "${tag}" | sed 's/^v//'
}

# Fetch latest Zapret2-Manager version from GitHub main branch (core/config.sh)
z2m_get_latest_version() {
    local repo="${Z2M_GITHUB_REPO:-Floorys/Z2-Manager}"
    local url="https://raw.githubusercontent.com/${repo}/main/core/config.sh"
    local ver=""

    if command -v curl >/dev/null 2>&1; then
        ver=$(curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 5 -m 8 "${url}" 2>/dev/null | sed -n 's/^Z2M_VERSION=["'\'']\([^"'\'']*\)["'\''].*/\1/p' | head -n1)
    fi
    if [ -z "${ver}" ] && command -v wget >/dev/null 2>&1; then
        ver=$(wget -qO- --timeout=8 "${url}" 2>/dev/null | sed -n 's/^Z2M_VERSION=["'\'']\([^"'\'']*\)["'\''].*/\1/p' | head -n1)
    fi
    echo "${ver}" | sed 's/^v//'
}

# Detect system architecture, package manager, and generate candidate list
zapret_detect_system_arch() {
    # 1. Package manager
    if command -v apk >/dev/null 2>&1; then
        SYSTEM_PKG_MGR="apk"
        SYSTEM_PKG_EXT="apk"
    elif command -v opkg >/dev/null 2>&1; then
        SYSTEM_PKG_MGR="opkg"
        SYSTEM_PKG_EXT="ipk"
    else
        SYSTEM_PKG_MGR="opkg"
        SYSTEM_PKG_EXT="ipk"
    fi

    # 2. Architecture
    SYSTEM_ARCH=""
    if [ "${SYSTEM_PKG_MGR}" = "opkg" ]; then
        SYSTEM_ARCH="$(opkg print-architecture 2>/dev/null | grep -v -E 'all|noarch' | sort -k3,3n | tail -n1 | awk '{print $2}')"
    fi
    if [ -z "${SYSTEM_ARCH}" ] && [ "${SYSTEM_PKG_MGR}" = "apk" ]; then
        SYSTEM_ARCH="$(apk --print-arch 2>/dev/null)"
    fi
    if [ -z "${SYSTEM_ARCH}" ] && [ -f /etc/os-release ]; then
        # shellcheck disable=SC1091
        . /etc/os-release 2>/dev/null
        SYSTEM_ARCH="${OPENWRT_ARCH:-}"
    fi
    if [ -z "${SYSTEM_ARCH}" ] && [ -f /etc/openwrt_release ]; then
        SYSTEM_ARCH="$(grep '^DISTRIB_ARCH=' /etc/openwrt_release 2>/dev/null | cut -d"'" -f2)"
    fi
    if [ -z "${SYSTEM_ARCH}" ]; then
        SYSTEM_ARCH="$(uname -m 2>/dev/null)"
    fi
    [ -z "${SYSTEM_ARCH}" ] && SYSTEM_ARCH="unknown"

    # 3. Candidates
    ARCH_CANDIDATES="${SYSTEM_ARCH}"
    case "${SYSTEM_ARCH}" in
        x86_64*)
            ARCH_CANDIDATES="x86_64"
            ;;
        i386*|i486*|i586*|i686*)
            ARCH_CANDIDATES="${SYSTEM_ARCH} i386_pentium4 i386_pentium-mmx"
            ;;
        aarch64*)
            [ "${SYSTEM_ARCH}" != "aarch64_generic" ] && ARCH_CANDIDATES="${SYSTEM_ARCH} aarch64_generic"
            ;;
        mipsel*)
            [ "${SYSTEM_ARCH}" != "mipsel_24kc" ] && ARCH_CANDIDATES="${SYSTEM_ARCH} mipsel_24kc mipsel_24kc_24kf mipsel_74kc mipsel_mips32"
            ;;
        mips*)
            [ "${SYSTEM_ARCH}" != "mips_24kc" ] && ARCH_CANDIDATES="${SYSTEM_ARCH} mips_24kc mips_4kec mips_mips32"
            ;;
        arm*cortex-a7*)
            ARCH_CANDIDATES="${SYSTEM_ARCH} arm_cortex-a7_neon-vfpv4 arm_cortex-a7_vfpv4 arm_cortex-a7"
            ;;
        arm*cortex-a9*)
            ARCH_CANDIDATES="${SYSTEM_ARCH} arm_cortex-a9_vfpv3-d16 arm_cortex-a9_neon arm_cortex-a9"
            ;;
        arm*cortex-a15*)
            ARCH_CANDIDATES="${SYSTEM_ARCH} arm_cortex-a15_neon-vfpv4"
            ;;
        arm*cortex-a53*)
            ARCH_CANDIDATES="${SYSTEM_ARCH} aarch64_cortex-a53 aarch64_generic"
            ;;
        arm*cortex-a8*)
            ARCH_CANDIDATES="${SYSTEM_ARCH} arm_cortex-a8_vfpv3 arm_cortex-a8"
            ;;
        arm*cortex-a5*)
            ARCH_CANDIDATES="${SYSTEM_ARCH} arm_cortex-a5_vfpv4 arm_cortex-a5"
            ;;
        arm*)
            ARCH_CANDIDATES="${SYSTEM_ARCH} arm_cortex-a7_neon-vfpv4 arm_cortex-a7 arm_arm1176jzf-s_vfp"
            ;;
        riscv64*)
            ARCH_CANDIDATES="${SYSTEM_ARCH} riscv64_riscv64"
            ;;
        powerpc*|ppc*)
            ARCH_CANDIDATES="${SYSTEM_ARCH} powerpc_8540 powerpc_464fp"
            ;;
    esac
}

# Download a file using curl or wget with retries and timeout
# Last human-readable download error, shown instead of "check your internet".
UPDATER_LAST_ERROR=""

updater_download() {
    local url="$1"
    local dest="$2"
    local part="${dest}.part.$$" errfile="${Z2M_TMP:-/tmp}/dl.$$.err" rc=1

    UPDATER_LAST_ERROR=""
    rm -f "${dest}" "${part}" "${errfile}" 2>/dev/null
    if command -v curl >/dev/null 2>&1; then
        # --retry covers transient GitHub 5xx/resets; the error file keeps the
        # real reason (TLS, 404, timeout) instead of hiding it in /dev/null.
        if curl -fsSL --retry 2 --retry-delay 1 \
            --proto '=https' --proto-redir '=https' \
            --connect-timeout 8 -m 60 "${url}" -o "${part}" 2>"${errfile}"; then
            [ -s "$part" ] && mv -f "$part" "$dest" || return 1
            rm -f "${errfile}" 2>/dev/null
            return 0
        fi
        UPDATER_LAST_ERROR=$(tail -n 2 "${errfile}" 2>/dev/null | tr '\n' ' ')
    fi
    if [ ! -s "${dest}" ] && command -v wget >/dev/null 2>&1; then
        if wget -q --timeout=30 -O "${part}" "${url}" 2>"${errfile}"; then
            [ -s "$part" ] && mv -f "$part" "$dest" || return 1
            rm -f "${errfile}" 2>/dev/null
            return 0
        fi
        [ -n "${UPDATER_LAST_ERROR}" ] || UPDATER_LAST_ERROR=$(tail -n 2 "${errfile}" 2>/dev/null | tr '\n' ' ')
    fi
    rm -f "${part}" "${errfile}" 2>/dev/null
    [ -s "${dest}" ]
}

# Last-resort self-update path: raw.githubusercontent.com serves repository
# files without the github.com -> codeload.github.com redirect that some ISPs
# reset. MANIFEST lists every tracked path; each file is fetched separately.
updater_download_raw_tree() {
    local dest="$1" repo="$2" raw manifest path
    command -v curl >/dev/null 2>&1 || return 1
    raw="https://raw.githubusercontent.com/${repo}/main"
    manifest=$(curl -fsSL --proto '=https' --connect-timeout 8 -m 20 "${raw}/MANIFEST" 2>/dev/null) || return 1
    [ -n "${manifest}" ] || return 1
    mkdir -p "${dest}" || return 1
    printf '%s\n' "${manifest}" | while IFS= read -r path; do
        case "${path}" in ''|'#'*) continue ;; esac
        manager_path_valid "$path" || exit 1
        mkdir -p "$dest/$(dirname "$path")" || exit 1
        curl -fsSL --proto '=https' --connect-timeout 8 -m 30 \
            "${raw}/${path}" -o "${dest}/${path}" 2>/dev/null || exit 1
    done || return 1
    [ -f "${dest}/zapret2-manager.sh" ]
}

updater_sha256() {
    local actual
    [ "${#2}" = 64 ] && [ -s "$1" ] || return 1
    actual=$(sha256sum "$1") || return 1
    [ "${actual%% *}" = "$2" ]
}

updater_verify_asset() {
    local digest
    case "$2" in ''|*[!A-Za-z0-9._+-]*) return 1 ;; esac
    digest=$(jsonfilter -i "$1" -e "@.assets[@.name=\"$2\"].digest") || return 1
    case "$digest" in
        sha256:*) updater_sha256 "$3" "${digest#sha256:}" ;;
        *) return 1 ;;
    esac
}

updater_apk_key() {
    # Pinned from the upstream v1.0.9 release. A key rotation needs explicit review.
    local expected=484f670f1c3b12367d5a0648e065e3b6c0cb7fcb996fb05da08369ef0a9b8336
    local dir="${2:-/etc/apk/keys}" name=zapret2-1andrevich.pub key
    if [ -e "$dir/$name" ]; then
        updater_sha256 "$dir/$name" "$expected"
        return $?
    fi
    mkdir -p "$dir" || return 1
    key=$(mktemp "$dir/.z2m-key.XXXXXX") || return 1
    if updater_download "$1/$name" "$key" && updater_sha256 "$key" "$expected" &&
        chmod 644 "$key" && ln "$key" "$dir/$name"; then
        rm -f "$key"
        return 0
    fi
    rm -f "$key"
    return 1
}

zapret_run_update() {
    z2m_with_lock zapret_update_locked "$@"
}

zapret_update_locked() (
    local target_ver="$1"
    local force="$2"
    local non_interactive="$3"

    tui_banner
    tui_header "🛡️ Обновление пакета Zapret2 (1andrevich/zapret2-openwrt)"

    tui_info "Определение текущей и последней версии Zapret2..."
    local cur_ver
    cur_ver=$(zapret_get_installed_version)

    if [ -z "${target_ver}" ]; then
        target_ver=$(zapret_get_latest_version)
    fi

    if [ -z "${target_ver}" ]; then
        tui_error "Не удалось получить информацию о последней версии Zapret2 из GitHub."
        tui_warn "Проверьте подключение к интернету или укажите версию вручную."
        return 1
    fi

    echo ""
    printf "  %bТекущая версия Zapret2 :%b %b%s%b\n" "${BOLD}" "${NC}" "${CYAN}" "${cur_ver:-не установлена}" "${NC}"
    printf "  %bЦелевая версия Zapret2 :%b %bv%s%b\n\n" "${BOLD}" "${NC}" "${GREEN}" "${target_ver}" "${NC}"

    if [ -n "${cur_ver}" ] && [ "${force}" != "1" ]; then
        vercmp "${cur_ver}" "${target_ver}"
        local cmp_res=$?
        if [ "${cmp_res}" -eq 0 ]; then
            tui_success "У вас уже установлена актуальная версия Zapret2 (v${cur_ver})!"
            if [ "${non_interactive}" = "1" ]; then
                return 0
            fi
            local ans
            ans=$(tui_prompt "Выполнить принудительную переустановку? (y/N)" "N")
            case "${ans}" in
                y|Y|yes|YES) ;;
                *) return 0 ;;
            esac
        elif [ "${cmp_res}" -eq 1 ]; then
            tui_warn "Установленная версия (v${cur_ver}) новее целевой версии (v${target_ver})!"
            if [ "${non_interactive}" = "1" ]; then
                return 0
            fi
            local ans
            ans=$(tui_prompt "Выполнить откат/переустановку? (y/N)" "N")
            case "${ans}" in
                y|Y|yes|YES) ;;
                *) return 0 ;;
            esac
        fi
    fi

    zapret_detect_system_arch
    printf "%bℹ Архитектура устройства: %b%s%b | Менеджер: %b%s%b%b\n" \
        "${CYAN}" "${GREEN}" "${SYSTEM_ARCH}" "${NC}" "${GREEN}" "${SYSTEM_PKG_MGR}" "${NC}" "${NC}"

    z2m_prepare_runtime || return 1
    local tmp_dir
    tmp_dir=$(mktemp -d "${Z2M_TMP}/zapret2_update.XXXXXX") || {
        tui_error "Не удалось создать временный каталог обновления."
        return 1
    }

    local service_was_running=0 service_was_enabled=0
    zapret_is_running && service_was_running=1
    # run_on_boot is what the package trusts; the postinst sets it back to 1,
    # so the user's autostart choice is captured and restored explicitly.
    zapret_is_enabled && service_was_enabled=1
    local repo="$ZAPRET2_UPSTREAM_REPO" tag tag_clean="${target_ver#v}"
    local release="" metadata="$tmp_dir/release.json" snapshot="" asset cand
    local pkg_downloaded="$tmp_dir/zapret2.$SYSTEM_PKG_EXT"
    local luci_pkg="$tmp_dir/luci-app-zapret2.$SYSTEM_PKG_EXT"
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    trap '
        trap "" INT TERM HUP
        if [ -n "$snapshot" ]; then zapret_restore_config "$snapshot" || :; fi
        rm -r "$tmp_dir"
    ' EXIT
    case "$tag_clean" in ''|*[!A-Za-z0-9._+-]*) exit 1 ;; esac
    command -v sha256sum >/dev/null 2>&1 || { tui_error "Нет sha256sum. Установка отменена."; exit 1; }
    if [ "$SYSTEM_PKG_MGR" = opkg ] && ! command -v jsonfilter >/dev/null 2>&1; then
        tui_error "Для сверки IPK с релизом GitHub нужен jsonfilter."
        exit 1
    fi
    for tag in "v$tag_clean" "$tag_clean"; do
        if [ "$SYSTEM_PKG_MGR" = opkg ]; then
            updater_download "https://api.github.com/repos/$repo/releases/tags/$tag" "$metadata" || continue
        fi
        for cand in $ARCH_CANDIDATES; do
            asset="zapret2_$cand.$SYSTEM_PKG_EXT"
            release="https://github.com/$repo/releases/download/$tag"
            if updater_download "$release/$asset" "$pkg_downloaded"; then break 2; fi
        done
    done
    if [ ! -s "$pkg_downloaded" ]; then
        tui_error "Пакет или данные релиза для $SYSTEM_ARCH недоступны."
        exit 1
    fi
    if [ "$SYSTEM_PKG_MGR" = opkg ]; then
        updater_verify_asset "$metadata" "$asset" "$pkg_downloaded" || {
            tui_error "Не удалось подтвердить SHA-256 пакета $asset. Установка отменена."
            exit 1
        }
    else
        updater_apk_key "$release" || { tui_error "Ключ APK не соответствует доверенному отпечатку или недоступен."; exit 1; }
    fi
    set -- "$pkg_downloaded"
    if updater_download "$release/${luci_pkg##*/}" "$luci_pkg"; then
        if [ "$SYSTEM_PKG_MGR" = opkg ]; then
            updater_verify_asset "$metadata" "${luci_pkg##*/}" "$luci_pkg" || {
                tui_error "Не удалось подтвердить SHA-256 пакета LuCI."
                exit 1
            }
        fi
        set -- "$@" "$luci_pkg"
    fi

    zapret_repair_config || exit 1
    if [ -f "$UCI_CONFIG" ] || [ -f "$ZAPRET2_CONFIG" ]; then
        snapshot=$(zapret_backup_config) || exit 1
    elif [ "$service_was_running" = 1 ]; then
        tui_error "Нельзя сохранить настройки работающей службы. Обновление отменено."
        exit 1
    else
        service_was_enabled=1
    fi
    if [ "$service_was_running" = 1 ]; then zapret_stop || exit 1; fi
    tui_info "Установка $asset через $SYSTEM_PKG_MGR..."
    if [ "$SYSTEM_PKG_MGR" = apk ]; then
        apk add --upgrade --force-non-repository "$@" || exit 1
    else
        opkg update >/dev/null 2>&1
        opkg install --force-reinstall "$@" || exit 1
    fi

    # Восстановление интеграций Zapret2-Manager
    tui_info "Синхронизация компонентов и скриптов Zapret2-Manager..."
    zapret_repair_config && zapret_sync_fake_blobs && zapret_sync_hostlists 0 || exit 1
    if [ -f "$ZAPRET2_SYNC" ]; then "$ZAPRET2_SYNC" >/dev/null 2>&1 || exit 1; fi
    if [ -f "$ZAPRET2_INIT" ]; then
        zapret_set_enabled "$service_was_enabled" || exit 1
        if [ "$service_was_enabled" = 1 ]; then
            "$ZAPRET2_INIT" enable >/dev/null 2>&1 || exit 1
        else
            "$ZAPRET2_INIT" disable >/dev/null 2>&1 || exit 1
        fi
    fi

    if [ "${service_was_running}" -eq 1 ]; then
        tui_info "Запуск обновленной службы Zapret2..."
        if ! zapret_restart; then
            tui_error "Пакет установлен, но обновлённую службу не удалось запустить."
            return 1
        fi
    else
        if zapret_is_running && ! zapret_stop; then
            tui_error "Не удалось восстановить остановленное состояние службы после обновления."
            return 1
        fi
        tui_info "До обновления служба была остановлена; её состояние сохранено."
    fi


    local new_installed_ver
    new_installed_ver=$(zapret_get_installed_version)
    if [ -z "${new_installed_ver}" ]; then
        tui_error "Пакетный менеджер завершился без ошибки, но версия Zapret2 не определяется."
        return 1
    fi
    vercmp "${new_installed_ver}" "${target_ver}"
    local installed_cmp=$?
    if [ "${installed_cmp}" -ne 0 ]; then
        tui_error "После установки обнаружена версия v${new_installed_ver}, ожидалась v${target_ver}."
        return 1
    fi

    echo ""
    if [ "${service_was_running}" -eq 1 ] && zapret_is_running; then
        local new_pid
        new_pid=$(pidof nfqws2 2>/dev/null || pgrep nfqws2 2>/dev/null || pidof nfqws 2>/dev/null)
        printf "%b✔ Zapret2 успешно обновлен до версии %bv%s%b!%b\n" \
            "${GREEN}" "${GREEN}" "${new_installed_ver:-${target_ver}}" "${NC}" "${NC}"
        tui_info "Служба запущена и перехватывает трафик (PID: ${new_pid})."
    elif [ "${service_was_running}" -eq 0 ]; then
        tui_success "Zapret2 обновлён до v${new_installed_ver:-${target_ver}}; служба оставлена остановленной."
    else
        tui_error "Пакет установлен, но процесс nfqws2 не запущен."
        return 1
    fi

    if [ -n "$snapshot" ]; then
        local done_snapshot="$snapshot"
        snapshot=""
        rm -r "$done_snapshot"
    fi
    [ "$non_interactive" != "1" ] && tui_pause
    exit 0
)

manager_path_valid() {
    case "/$1/" in *//*|*/../*|*/./*|*[!A-Za-z0-9._/-]*) return 1 ;; esac
}

# Both the installer and the updater keep the live tree until all checks pass.
manager_deploy() (
    local src="$1" target="${2:-/opt/zapret2-manager}" bin="${3:-/usr/bin}"
    local stage wrappers="" path cmd swapped=0 installed=0
    [ -s "$src/MANIFEST" ] && [ -d "$bin" ] && [ ! -L "$target" ] || exit 1
    mkdir -p "${target%/*}" || exit 1
    stage=$(mktemp -d "$target.stage.XXXXXX") || exit 1
    trap 'exit 1' INT TERM HUP
    trap '
        trap "" INT TERM HUP
        if [ "$installed" = 0 ] && [ "$swapped" = 1 ]; then
            if [ -d "$target" ] && [ ! -e "$stage/new" ]; then
                mv "$target" "$stage/new" || exit 1
            fi
            if [ -d "$stage/old" ]; then
                mv "$stage/old" "$target" || { tui_error "Сохранена прежняя версия в $stage/old"; exit 1; }
            fi
            for cmd in z2m zsm; do
                if [ -e "$wrappers/old-$cmd" ] || [ -L "$wrappers/old-$cmd" ]; then
                    mv -f "$wrappers/old-$cmd" "$bin/$cmd" || exit 1
                elif [ ! -e "$wrappers/$cmd" ]; then
                    rm -f "$bin/$cmd"
                fi
            done
        fi
        rm -r "$stage"
        [ -z "$wrappers" ] || rm -r "$wrappers"
    ' EXIT
    mkdir "$stage/new" || exit 1
    while IFS= read -r path || [ -n "$path" ]; do
        case "$path" in ""|"#"*) continue ;; esac
        manager_path_valid "$path" && [ -f "$src/$path" ] && [ ! -L "$src/$path" ] || exit 1
        case "$path" in */*) mkdir -p "$stage/new/${path%/*}" || exit 1 ;; esac
        case "$path" in
            *.sh)
                sed 's/\r$//' "$src/$path" > "$stage/new/$path" &&
                    sh -n "$stage/new/$path" && chmod 755 "$stage/new/$path" || exit 1 ;;
            *) cp "$src/$path" "$stage/new/$path" || exit 1 ;;
        esac
    done < "$src/MANIFEST"
    [ -s "$stage/new/core/config.sh" ] &&
        sh "$stage/new/zapret2-manager.sh" --help >/dev/null || exit 1
    wrappers=$(mktemp -d "$bin/.z2m.XXXXXX") || exit 1
    for cmd in z2m zsm; do
        [ ! -d "$bin/$cmd" ] || exit 1
        printf '#!/bin/sh\nexec /bin/sh "%s/zapret2-manager.sh" "$@"\n' "$target" > "$wrappers/$cmd" &&
            chmod 755 "$wrappers/$cmd" || exit 1
        if [ -e "$bin/$cmd" ] || [ -L "$bin/$cmd" ]; then
            cp -Pp "$bin/$cmd" "$wrappers/old-$cmd" || exit 1
        fi
    done
    swapped=1
    if [ -d "$target" ]; then mv "$target" "$stage/old" || exit 1; fi
    mv "$stage/new" "$target" || exit 1
    for cmd in z2m zsm; do
        mv -f "$wrappers/$cmd" "$bin/$cmd" && "$bin/$cmd" --help >/dev/null || exit 1
    done
    installed=1
    exit 0
)

# Self-update Zapret2-Manager from GitHub repository (Floorys/Z2-Manager)
run_self_update() {
    local no_exec=0
    if [ "${1:-}" = "--no-exec" ]; then
        no_exec=1
        shift
    fi

    z2m_with_lock manager_update_locked || return 1
    if [ "$no_exec" = 0 ] && [ "${Z2M_NONINTERACTIVE:-0}" != 1 ]; then
        exec /bin/sh /opt/zapret2-manager/zapret2-manager.sh "$@"
    fi
    return 0
}

manager_update_locked() {
    tui_banner
    tui_header "Обновление Zapret2-Manager"
    local repo="${Z2M_GITHUB_REPO:-Floorys/Z2-Manager}"
    tui_info "Загрузка актуальной версии из репозитория ${repo}..."

    z2m_prepare_runtime || return 1
    local tmp_tar
    # BusyBox mktemp requires the template to END with XXXXXX; a suffix after
    # the X block ("...XXXXXX.tar.gz") fails with EINVAL on OpenWrt.
    tmp_tar=$(mktemp "${Z2M_TMP}/z2m_update.XXXXXX")
    local tmp_dir
    tmp_dir=$(mktemp -d "${Z2M_TMP}/z2m_extracted.XXXXXX")
    if [ -z "${tmp_tar}" ] || [ -z "${tmp_dir}" ]; then
        tui_error "Не удалось создать временные файлы обновления."
        rm -rf "${tmp_tar}" "${tmp_dir}" 2>/dev/null
        return 1
    fi

    # github.com redirects the archive to codeload.github.com, which some ISPs
    # block or reset even when the rest of GitHub works. Try the redirect
    # target and the API tarball directly before giving up.
    local archive_urls downloaded=0 url src_folder=""
    archive_urls="https://github.com/${repo}/archive/refs/heads/main.tar.gz"
    archive_urls="${archive_urls} https://codeload.github.com/${repo}/tar.gz/refs/heads/main"
    archive_urls="${archive_urls} https://api.github.com/repos/${repo}/tarball/main"
    for url in ${archive_urls}; do
        if updater_download "${url}" "${tmp_tar}"; then
            downloaded=1
            break
        fi
    done

    if [ "${downloaded}" -eq 1 ]; then
        tui_info "Распаковка новой версии..."
        if ! tar -xzf "${tmp_tar}" -C "${tmp_dir}" 2>/dev/null; then
            tui_error "Архив скачан, но не распаковывается: ${UPDATER_LAST_ERROR:-битый архив}."
            rm -rf "${tmp_tar}" "${tmp_dir}" 2>/dev/null
            return 1
        fi
        src_folder=$(find "${tmp_dir}" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -n1)
    else
        tui_warn "Архив GitHub недоступен (${UPDATER_LAST_ERROR:-нет ответа}). Пробую пофайловую загрузку с raw.githubusercontent.com..."
        if updater_download_raw_tree "${tmp_dir}/Z2-Manager-main" "${repo}"; then
            src_folder="${tmp_dir}/Z2-Manager-main"
        fi
    fi

    if [ -z "${src_folder}" ] || [ ! -f "${src_folder}/zapret2-manager.sh" ]; then
        tui_error "Не удалось скачать обновление. Ошибка загрузки: ${UPDATER_LAST_ERROR:-нет ответа от GitHub}."
        tui_info "Проверьте вручную: curl -v -L https://github.com/${repo}/archive/refs/heads/main.tar.gz -o /tmp/z2m.tar.gz"
        rm -rf "${tmp_tar}" "${tmp_dir}" 2>/dev/null
        return 1
    fi

    # Never replace the running installation with syntactically broken scripts.
    if ! manager_deploy "$src_folder"; then
        tui_error "Не удалось установить и проверить менеджер."
        rm -rf "$tmp_tar" "$tmp_dir"
        return 1
    fi
    rm -rf "$tmp_tar" "$tmp_dir"
    tui_success "Zapret2-Manager успешно обновлён."
    return 0
}

run_update_all() {
    z2m_with_lock update_all_locked
}

update_all_locked() {
    tui_banner
    tui_header "Полное обновление: Zapret2 + Zapret2-Manager"
    tui_info "Шаг 1 из 2: Обновление пакета Zapret2..."
    if ! zapret_run_update "" "0" "1"; then
        tui_error "Обновление Zapret2 завершилось ошибкой; самообновление менеджера отменено."
        return 1
    fi

    echo ""
    tui_info "Шаг 2 из 2: Обновление Zapret2-Manager..."
    sleep 1
    run_self_update --no-exec
}

# CLI output for quick check command (z2m -cu / z2m --check-update)
run_check_updates_cli() {
    printf "%b=== Проверка обновлений Zapret2-Manager ===%b\n\n" "${BOLD}" "${NC}"

    local cur_zap latest_zap
    cur_zap=$(zapret_get_installed_version)
    latest_zap=$(zapret_get_latest_version)

    printf "  %bZapret2 (1andrevich/zapret2-openwrt):%b\n" "${BOLD}" "${NC}"
    printf "    Установлена : %s\n" "${cur_zap:-не установлена}"
    printf "    Актуальная  : %s\n" "${latest_zap:-не удалось получить}"

    if [ -n "${cur_zap}" ] && [ -n "${latest_zap}" ]; then
        vercmp "${cur_zap}" "${latest_zap}"
        local cmp=$?
        if [ "$cmp" -eq 2 ]; then
            printf "    Статус      : %b%bДоступно обновление до v%s!%b (запустите: z2m -uz)\n" "${GREEN}" "${BOLD}" "${latest_zap}" "${NC}"
        elif [ "$cmp" -eq 0 ]; then
            printf "    Статус      : %bУстановлена актуальная версия ✔%b\n" "${GREEN}" "${NC}"
        else
            printf "    Статус      : %bУстановлена тестовая версия (новее релиза)%b\n" "${YELLOW}" "${NC}"
        fi
    elif [ -z "${cur_zap}" ] && [ -n "${latest_zap}" ]; then
        printf "    Статус      : %bПакет не установлен%b (запустите: z2m -uz для установки v%s)\n" "${RED}" "${NC}" "${latest_zap}"
    fi
    echo ""

    local latest_z2m
    latest_z2m=$(z2m_get_latest_version)
    printf "  %bZapret2-Manager (Floorys/Z2-Manager):%b\n" "${BOLD}" "${NC}"
    printf "    Установлена : v%s\n" "${Z2M_VERSION}"
    printf "    Актуальная  : %s\n" "${latest_z2m:-не удалось получить}"
    if [ -n "${latest_z2m}" ]; then
        vercmp "${Z2M_VERSION}" "${latest_z2m}"
        local z2m_cmp=$?
        if [ "${z2m_cmp}" -eq 2 ]; then
            printf "    Статус      : %b%bДоступно обновление до v%s!%b (запустите: z2m -u)\n" "${GREEN}" "${BOLD}" "${latest_z2m}" "${NC}"
        elif [ "${z2m_cmp}" -eq 0 ]; then
            printf "    Статус      : %bУстановлена актуальная версия ✔%b\n" "${GREEN}" "${NC}"
        else
            printf "    Статус      : %bЛокальная версия новее GitHub%b\n" "${YELLOW}" "${NC}"
        fi
    fi
    echo ""
}

# Interactive Update Center Menu
run_updates_menu() {
    while true; do
        tui_banner
        tui_header "Центр обновлений (Zapret2 и Z2-Manager)"

        local model owrt_ver
        model="$(cat /tmp/sysinfo/model 2>/dev/null || grep -i 'machine' /proc/cpuinfo 2>/dev/null | cut -d: -f2 | sed 's/^[ \t]*//')"
        [ -z "${model}" ] && model="OpenWrt"
        owrt_ver="$(grep '^DISTRIB_RELEASE=' /etc/openwrt_release 2>/dev/null | cut -d"'" -f2)"
        [ -z "${owrt_ver}" ] && owrt_ver="OpenWrt"

        zapret_detect_system_arch

        local cur_zap latest_zap latest_z2m
        cur_zap=$(zapret_get_installed_version)
        tui_info "Проверка актуальных версий Zapret2 и Z2-Manager на GitHub..."
        latest_zap=$(zapret_get_latest_version)
        latest_z2m=$(z2m_get_latest_version)

        tui_banner
        tui_header "Центр обновлений (Zapret2 и Z2-Manager)"

        printf "  %bУстройство      :%b %b%s%b (%s)\n" "${BOLD}" "${NC}" "${CYAN}" "${model}" "${NC}" "${owrt_ver}"
        printf "  %bАрхитектура     :%b %b%s%b (%s)\n" "${BOLD}" "${NC}" "${GREEN}" "${SYSTEM_ARCH}" "${NC}" "${SYSTEM_PKG_MGR}"

        local zap_status_badge=""
        local can_update_zapret=0
        if [ -z "${cur_zap}" ]; then
            zap_status_badge="${RED}Не установлена${NC}"
            can_update_zapret=1
        elif [ -z "${latest_zap}" ]; then
            zap_status_badge="${CYAN}v${cur_zap}${NC} ${DGRAY}(проверка сети не удалась)${NC}"
        else
            vercmp "${cur_zap}" "${latest_zap}"
            local c=$?
            if [ "$c" -eq 2 ]; then
                zap_status_badge="${YELLOW}v${cur_zap}${NC} -> ${GREEN}${BOLD}[Доступно обновление v${latest_zap}]${NC}"
                can_update_zapret=1
            elif [ "$c" -eq 0 ]; then
                zap_status_badge="${GREEN}v${cur_zap}${NC} ${GREEN}(Актуальная версия [+])${NC}"
            else
                zap_status_badge="${CYAN}v${cur_zap}${NC} ${YELLOW}(Тестовая / новее релиза)${NC}"
            fi
        fi

        local z2m_status_badge=""
        local can_update_z2m=0
        if [ -z "${latest_z2m}" ]; then
            z2m_status_badge="${CYAN}v${Z2M_VERSION}${NC} ${DGRAY}(проверка сети не удалась)${NC}"
        else
            vercmp "${Z2M_VERSION}" "${latest_z2m}"
            local zc=$?
            if [ "${zc}" -eq 2 ]; then
                z2m_status_badge="${YELLOW}v${Z2M_VERSION}${NC} -> ${GREEN}${BOLD}[Доступно обновление v${latest_z2m}]${NC}"
                can_update_z2m=1
            elif [ "${zc}" -eq 0 ]; then
                z2m_status_badge="${GREEN}v${Z2M_VERSION}${NC} ${GREEN}(Актуальная версия [+])${NC}"
            else
                z2m_status_badge="${CYAN}v${Z2M_VERSION}${NC} ${YELLOW}(Локальная новее GitHub)${NC}"
            fi
        fi

        printf "  %bZapret2         :%b %b\n" "${BOLD}" "${NC}" "${zap_status_badge}"
        printf "  %bZapret2-Manager :%b %b\n" "${BOLD}" "${NC}" "${z2m_status_badge}"
        printf "%b  -------------------------------------------------------------------%b\n\n" "${DGRAY}" "${NC}"

        if [ "${can_update_zapret}" -eq 1 ]; then
            printf "  %b1.%b %b%bОбновить Zapret2 до v%s%b  %b(скачать и установить пакет от 1andrevich)%b\n" \
                "${BOLD}" "${NC}" "${GREEN}" "${BOLD}" "${latest_zap:-latest}" "${NC}" "${DGRAY}" "${NC}"
        else
            printf "  %b1.%b Переустановить Zapret2 v%s     %b(принудительная переустановка пакета)%b\n" \
                "${BOLD}" "${NC}" "${latest_zap:-latest}" "${DGRAY}" "${NC}"
        fi
        if [ "${can_update_z2m}" -eq 1 ]; then
            printf "  %b2.%b %b%bОбновить Zapret2-Manager до v%s%b %b(самообновление с GitHub)%b\n" \
                "${BOLD}" "${NC}" "${GREEN}" "${BOLD}" "${latest_z2m}" "${NC}" "${DGRAY}" "${NC}"
        else
            printf "  %b2.%b Обновить Zapret2-Manager        %b(самообновление менеджера с GitHub)%b\n" "${BOLD}" "${NC}" "${DGRAY}" "${NC}"
        fi
        printf "  %b3.%b Обновить всё                    %b(Zapret2 + Zapret2-Manager в один шаг)%b\n" "${BOLD}" "${NC}" "${DGRAY}" "${NC}"
        printf "  %b4.%b Повторить проверку обновлений\n" "${BOLD}" "${NC}"
        printf "  %b0.%b Назад в главное меню\n\n" "${BOLD}" "${NC}"

        local choice
        choice=$(tui_prompt "Выберите действие" "1")
        case "${choice}" in
            1)
                zapret_run_update "${latest_zap}" "1" "0" || tui_pause
                ;;
            2)
                run_self_update "$@" || tui_pause
                ;;
            3)
                run_update_all || tui_pause
                ;;
            4)
                continue
                ;;
            0)
                break
                ;;
            *)
                tui_warn "Неверный пункт меню."
                sleep 1
                ;;
        esac
    done
}
