#!/bin/sh
# ==============================================================================
# Zapret2-Manager: Fast OpenWrt Router Installer
# Repository: Floorys/Z2-Manager
# ==============================================================================

if [ "$(id -u 2>/dev/null)" -ne 0 ]; then
    printf "\033[1;31mОшибка: скрипт установки должен быть запущен с правами администратора (root)!\033[0m\n" >&2
    exit 1
fi

GREEN="\033[1;32m"
RED="\033[1;31m"
CYAN="\033[1;36m"
YELLOW="\033[1;33m"
BOLD="\033[1m"
NC="\033[0m"

INSTALL_DIR="/opt/zapret2-manager"

printf "%b\n" "${CYAN}================================================================${NC}"
printf "%b\n" "${CYAN}             Установка Zapret2-Manager на OpenWrt               ${NC}"
printf "%b\n" "${CYAN}================================================================${NC}"

# 1. Проверка OpenWrt
if [ ! -f /etc/openwrt_release ] && ! grep -q -E "^ID=['\"]?openwrt['\"]?$" /etc/os-release 2>/dev/null; then
    printf "%b\n" "${RED}Ошибка: данный скрипт предназначен только для OpenWrt!${NC}" >&2
    exit 1
fi

# 2. Проверка наличия утилит загрузки (curl или wget)
if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    printf "%b\n" "${RED}Ошибка: в системе не найдены ни curl, ни wget!${NC}" >&2
    printf "%b\n" "${YELLOW}Для работы инсталлятора требуется утилита загрузки по сети.${NC}" >&2
    printf "Установите необходимые пакеты командой:\n" >&2
    printf "  opkg update && opkg install curl ca-bundle libustream-mbedtls\n" >&2
    printf "или для OpenWrt с apk:\n" >&2
    printf "  apk add curl ca-certificates\n" >&2
    exit 1
fi

# 3. Определение менеджера пакетов (apk или opkg)
if command -v apk >/dev/null 2>&1; then
    PKG_MGR="apk"
elif command -v opkg >/dev/null 2>&1; then
    PKG_MGR="opkg"
else
    printf "%b\n" "${RED}Ошибка: менеджер пакетов (opkg/apk) не найден!${NC}" >&2
    exit 1
fi

# 4. Определение модели устройства, версии OpenWrt и архитектуры
ROUTER_MODEL="$(cat /tmp/sysinfo/model 2>/dev/null)"
[ -z "${ROUTER_MODEL}" ] && ROUTER_MODEL="$(grep -i 'machine' /proc/cpuinfo 2>/dev/null | cut -d: -f2 | sed 's/^[ \t]*//')"
[ -z "${ROUTER_MODEL}" ] && ROUTER_MODEL="$(grep -i 'Hardware' /proc/cpuinfo 2>/dev/null | cut -d: -f2 | sed 's/^[ \t]*//')"
[ -z "${ROUTER_MODEL}" ] && ROUTER_MODEL="OpenWrt Router"

OWRT_REL="$(grep '^DISTRIB_RELEASE=' /etc/openwrt_release 2>/dev/null | cut -d"'" -f2)"
if [ -z "${OWRT_REL}" ] && [ -f /etc/os-release ]; then
    OWRT_REL="$(. /etc/os-release 2>/dev/null; echo "${VERSION_ID:-Unknown}")"
fi
[ -z "${OWRT_REL}" ] && OWRT_REL="Unknown"

# Определение целевой архитектуры процессора
ARCH=""
if [ "${PKG_MGR}" = "opkg" ]; then
    ARCH="$(opkg print-architecture 2>/dev/null | grep -v -E 'all|noarch' | sort -k3,3n | tail -n1 | awk '{print $2}')"
fi
if [ -z "${ARCH}" ] && [ "${PKG_MGR}" = "apk" ]; then
    ARCH="$(apk --print-arch 2>/dev/null)"
fi
if [ -z "${ARCH}" ] && [ -f /etc/os-release ]; then
    ARCH="$(. /etc/os-release 2>/dev/null; echo "${OPENWRT_ARCH:-}")"
fi
if [ -z "${ARCH}" ] && [ -f /etc/openwrt_release ]; then
    ARCH="$(grep '^DISTRIB_ARCH=' /etc/openwrt_release 2>/dev/null | cut -d"'" -f2)"
fi
if [ -z "${ARCH}" ]; then
    ARCH="$(uname -m 2>/dev/null)"
fi
[ -z "${ARCH}" ] && ARCH="unknown"

printf "  Устройство    : %b%s%b\n" "${GREEN}" "${ROUTER_MODEL}" "${NC}"
printf "  Версия OpenWrt: %b%s%b\n" "${GREEN}" "${OWRT_REL}" "${NC}"
printf "  Архитектура   : %b%s%b\n" "${GREEN}" "${ARCH}" "${NC}"
printf "  Менеджер ПО   : %b%s%b\n" "${GREEN}" "${PKG_MGR}" "${NC}"
printf "%b\n" "${CYAN}----------------------------------------------------------------${NC}"

# Подготовка изолированной временной папки для установки
TMP_WORK_DIR=$(mktemp -d /tmp/z2m_install.XXXXXX) || exit 1
cleanup_install() {
    rm -rf "${TMP_WORK_DIR}" 2>/dev/null
}
trap cleanup_install EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Download the manager first so both install paths share validation and activation.
install_download() {
    dl_url="$1"
    dl_dst="$2"
    dl_tmp="${dl_dst}.part.$$"
    rm -f "${dl_dst}" "${dl_tmp}" 2>/dev/null
    if command -v curl >/dev/null 2>&1; then
        if curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 8 -m 60 "${dl_url}" -o "${dl_tmp}" 2>/dev/null; then
            mv -f "${dl_tmp}" "${dl_dst}"
        else
            rm -f "${dl_tmp}" 2>/dev/null
        fi
    fi
    if [ ! -s "${dl_dst}" ] && command -v wget >/dev/null 2>&1; then
        if wget -q --timeout=30 -O "${dl_tmp}" "${dl_url}" 2>/dev/null; then
            mv -f "${dl_tmp}" "${dl_dst}"
        else
            rm -f "${dl_tmp}" 2>/dev/null
        fi
    fi
    [ -s "${dl_dst}" ]
}

SCRIPT_SOURCE_DIR="$(cd "$(dirname "$0")" >/dev/null 2>&1 && pwd)"
[ -z "${SCRIPT_SOURCE_DIR}" ] && SCRIPT_SOURCE_DIR="."

if [ ! -f "$SCRIPT_SOURCE_DIR/zapret2-manager.sh" ]; then
    # Загрузка и распаковка с GitHub (Floorys/Z2-Manager)
    DOWNLOAD_TAR="${TMP_WORK_DIR}/z2m_repo.tar.gz"
    TMP_UNPACK="${TMP_WORK_DIR}/unpack"
    mkdir -p "${TMP_UNPACK}" 2>/dev/null

    printf "%b\n" "${CYAN}Загружаем Z2-Manager с GitHub (Floorys/Z2-Manager)...${NC}"
    REPO_URL="https://github.com/Floorys/Z2-Manager/archive/refs/heads/main.tar.gz"

    if ! install_download "${REPO_URL}" "${DOWNLOAD_TAR}"; then
        ZIP_URL="https://github.com/Floorys/Z2-Manager/archive/refs/heads/main.zip"
        DOWNLOAD_ZIP="${TMP_WORK_DIR}/z2m_repo.zip"
        if install_download "${ZIP_URL}" "${DOWNLOAD_ZIP}" && command -v unzip >/dev/null 2>&1; then
            unzip -q -o "$DOWNLOAD_ZIP" -d "$TMP_UNPACK" 2>/dev/null || exit 1
        fi
    else
        if ! tar -tzf "${DOWNLOAD_TAR}" >/dev/null 2>&1 || ! tar -xzf "${DOWNLOAD_TAR}" -C "${TMP_UNPACK}" 2>/dev/null; then
            printf "%b\n" "${RED}Ошибка: архив Z2-Manager поврежден или не распаковывается!${NC}" >&2
            exit 1
        fi
    fi

    EXTRACTED_DIR="$(find "${TMP_UNPACK}" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | head -n1)"
    if [ -z "${EXTRACTED_DIR}" ] || [ ! -f "${EXTRACTED_DIR}/zapret2-manager.sh" ]; then
        printf "%b\n" "${RED}Ошибка распаковки: zapret2-manager.sh не найден в архиве!${NC}" >&2
        exit 1
    fi

    SCRIPT_SOURCE_DIR="$EXTRACTED_DIR"
fi

Z2M_DIR="$SCRIPT_SOURCE_DIR"
export Z2M_DIR
[ -s "$Z2M_DIR/MANIFEST" ] && [ -s "$Z2M_DIR/modules/updater.sh" ] &&
    sh -n "$Z2M_DIR/modules/updater.sh" && sh "$Z2M_DIR/zapret2-manager.sh" --help >/dev/null || exit 1
. "$Z2M_DIR/modules/updater.sh"
install_manager() {
    if ! zapret_is_installed && [ ! -f "$ZAPRET2_CONFIG" ]; then
        zapret_run_update "" 0 1 || return 1
    fi
    zapret_sync_fake_blobs && zapret_sync_hostlists 0 || return 1
    manager_deploy "$Z2M_DIR" "$INSTALL_DIR"
}
if ! z2m_with_lock install_manager; then
    tui_error "Установка не завершена. Проверьте свободное место и сообщения выше."
    exit 1
fi

echo ""
printf "%b\n" "${GREEN}================================================================${NC}"
printf "%b\n" "${GREEN}       Zapret2-Manager успешно установлен!                     ${NC}"
printf "%b\n" "${GREEN}================================================================${NC}"
printf "Для запуска интерактивного меню введите команду:  %b%sz2m%b  (или %b%szsm%b)\n" "${BOLD}" "${YELLOW}" "${NC}" "${BOLD}" "${YELLOW}" "${NC}"
printf "Для автоподбора лучшей стратегии:                %b%sz2m -a%b\n" "${BOLD}" "${YELLOW}" "${NC}"
printf "Для двухпроходного генератора Asterlike:         %b%sz2m -g%b\n" "${BOLD}" "${YELLOW}" "${NC}"
printf "Для проверки YouTube:                            %b%sz2m -yt%b\n" "${BOLD}" "${YELLOW}" "${NC}"
printf "Для проверки Discord:                            %b%sz2m -dc%b\n" "${BOLD}" "${YELLOW}" "${NC}"
printf "Для центра обновлений (Zapret2 и Z2M):           %b%sz2m -u%b\n" "${BOLD}" "${YELLOW}" "${NC}"
printf "Для быстрого обновления пакета Zapret2:          %b%sz2m -uz%b\n" "${BOLD}" "${YELLOW}" "${NC}"
printf "Для проверки обновлений:                         %b%sz2m -cu%b\n" "${BOLD}" "${YELLOW}" "${NC}"
echo ""
