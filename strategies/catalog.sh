#!/bin/sh
# shellcheck disable=SC2034
# ==============================================================================
# Zapret2-Manager: Strategy Catalog
# Port of BuiltIns from Asterlike/zapret2UI PresetService.cs
# ==============================================================================

[ -z "${Z2M_DIR:-}" ] && Z2M_DIR="$(cd "$(dirname "$0")/.." >/dev/null 2>&1 && pwd)"
[ -f "${Z2M_DIR}/core/combo_builder.sh" ] && . "${Z2M_DIR}/core/combo_builder.sh"

CATALOG_COUNT=17

catalog_get_name() {
    case "$1" in
        1) echo "Комбо (рекомендуемый)" ;;
        2) echo "Комбо — отечественный (VK, целевой)" ;;
        3) echo "Комбо — Flowseal ALT10 (двойной fake + ts)" ;;
        4) echo "Комбо — Flowseal ALT11 (fake+ts -> seqovl)" ;;
        5) echo "Комбо — Flowseal (multisplit seqovl)" ;;
        6) echo "Комбо — Flowseal ALT (fake+fakedsplit)" ;;
        7) echo "Комбо — окно (wssize)" ;;
        8) echo "Discord — голос (STUN + IP Discovery)" ;;
        9) echo "Discord — адаптивный (circular, эксперим.)" ;;
        10) echo "YT (эксп.): fake + disorder веер (gVideo)" ;;
        11) echo "YT (эксп.): seqovl 8 по midsld (gVideo)" ;;
        12) echo "YT (эксп.): wssize + disorder (gVideo)" ;;
        13) echo "YT (эксп.): fakeddisorder md5sig (gVideo)" ;;
        14) echo "YT (эксп.): fakeddisorder bad ack (gVideo)" ;;
        15) echo "YT (эксп.): disorder host/sniext (gVideo)" ;;
        16) echo "YT (эксп.): disorder 1,midsld-1 (gVideo)" ;;
        17) echo "YT (эксп.): disorder endhost + md5sig (gVideo)" ;;
        *) echo "Unknown" ;;
    esac
}

catalog_get_tagline() {
    case "$1" in
        1) echo "Универсальная — начните с неё" ;;
        2) echo "Маскировка под VK" ;;
        3) echo "Когда не работают голос и медиа" ;;
        4) echo "Фейк + разрезка внахлёст" ;;
        5) echo "Разрезка запроса (без фейков)" ;;
        6) echo "Фейк + ложная разрезка" ;;
        7) echo "Дробит ответ сервера" ;;
        8) echo "Только голос Discord" ;;
        9) echo "Подбирает способ на ходу" ;;
        10) echo "Эксперим. адаптация v1→v2: Страница и видео — разными правилами" ;;
        11) echo "Эксперим. адаптация v1→v2: Перекрытие по середине домена" ;;
        12) echo "Эксперим. адаптация v1→v2: Дробление окна ответа CDN" ;;
        13) echo "Эксперим. адаптация v1→v2: Ложный разрыв с MD5" ;;
        14) echo "Эксперим. адаптация v1→v2: Ложный разрыв с битым ACK" ;;
        15) echo "Эксперим. адаптация v1→v2: Веер по SNI и хосту" ;;
        16) echo "Эксперим. адаптация v1→v2: Минимальный disorder для CDN" ;;
        17) echo "Эксперим. адаптация v1→v2: Хвост домена + повторы" ;;
        *) echo "" ;;
    esac
}

catalog_get_opt() {
    case "$1" in
        1)
            # 1) RECOMMENDED: Discord hostfakesplit, YouTube hostfakesplit
            local dc="--lua-desync=hostfakesplit:host=www.google.com:tcp_ts=-1000:tcp_md5:repeats=4"
            local yt="--lua-desync=hostfakesplit:host=www.google.com:tcp_ts=-1000:tcp_md5:repeats=4"
            combo_build_args "${dc}" "${yt}" "${dc}"
            ;;
        2)
            # 2) TARGETED DOMESTIC (VK): mask as vk.com for Russian ISPs
            local dc="--lua-desync=hostfakesplit:host=vk.com:tcp_ts=-1000:tcp_md5:repeats=4"
            local yt="--lua-desync=hostfakesplit:host=vk.com:midhost=midsld:disorder_after:tcp_ts=-1000:tcp_md5:repeats=4"
            combo_build_args "${dc}" "${yt}" "${dc}"
            ;;
        3)
            # 3) Flowseal general (ALT10): dual fake + ts
            local dc="--lua-desync=fake:blob=tls_google:tcp_ts=-1000:repeats=6 --lua-desync=fake:blob=tls_vk:tcp_ts=-1000:repeats=6"
            local yt="--lua-desync=fake:blob=tls_google:tcp_ts=-1000:ip_id=zero:repeats=6"
            local voice="--payload=discord_ip_discovery,stun --lua-desync=fake:blob=0x00000000000000000000000000000000:repeats=2"
            combo_build_args "${dc}" "${yt}" "${dc}" "${voice}"
            ;;
        4)
            # 4) Flowseal general (ALT11): fake+ts -> seqovl 681
            local dc="--lua-desync=fake:blob=tls_google:tcp_ts=-1000:repeats=6 --lua-desync=multisplit:pos=1,midsld:seqovl=681:seqovl_pattern=tls_google:optional"
            local yt="--lua-desync=fake:blob=tls_google:tcp_ts=-1000:repeats=6 --lua-desync=multisplit:pos=1,midsld:seqovl=681:seqovl_pattern=tls_google:ip_id=zero:optional"
            local fb="--lua-desync=fake:blob=tls_google:tcp_ts=-1000:repeats=6 --lua-desync=multisplit:pos=1,midsld:seqovl=664:seqovl_pattern=tls_google:optional"
            local voice="--payload=discord_ip_discovery,stun --lua-desync=fake:blob=0x00000000000000000000000000000000:repeats=2"
            combo_build_args "${dc}" "${yt}" "${fb}" "${voice}"
            ;;
        5)
            # 5) Flowseal general: multisplit seqovl
            local dc="--lua-desync=multisplit:pos=2:seqovl=681:seqovl_pattern=tls_google:optional"
            local yt="--lua-desync=multisplit:pos=2:seqovl=681:seqovl_pattern=tls_google:ip_id=zero:optional"
            local fb="--lua-desync=multisplit:pos=2:seqovl=568:seqovl_pattern=tls_google:optional"
            combo_build_args "${dc}" "${yt}" "${fb}"
            ;;
        6)
            # 6) Flowseal ALT: fake+fakedsplit
            local dc="--lua-desync=fake:blob=tls_google:tcp_ts=-1000:repeats=6 --lua-desync=fakedsplit:tcp_ts=-1000"
            combo_build_args "${dc}" "${dc}" "${dc}"
            ;;
        7)
            # 7) wssize bundle: split + forced server window fragmentation
            local dc="--lua-desync=multisplit:pos=2,midsld-2:seqovl=1:seqovl_pattern=tls_google:optional --lua-desync=wssize:wsize=1:scale=6"
            local yt="--lua-desync=fake:blob=tls_google:tcp_md5:tcp_seq=-10000:repeats=6 --lua-desync=multidisorder:pos=1,midsld"
            combo_build_args "${dc}" "${yt}" "${dc}"
            ;;
        8)
            # 8) Standalone Discord Voice fix
            local hostlist_discord="${ZAPRET2_IPSET_DIR}/zapret-hosts-discord.txt"
            local filter_dc=""
            [ -f "${hostlist_discord}" ] && filter_dc="--hostlist=${hostlist_discord}"
            local opt="--ctrack-disable=0 --ipcache-lifetime=8400 --ipcache-hostname=1"
            opt="${opt}$(combo_blob_args)" || return 1
            opt="${opt} --filter-tcp=443-65535 --filter-l7=tls ${filter_dc} --out-range=-d10 --payload=tls_client_hello --lua-desync=multisplit:pos=2,midsld-2:seqovl=1:seqovl_pattern=tls_google:optional"
            opt="${opt} --new --filter-udp=19294-19344,50000-65535 --filter-l7=discord,stun --payload=discord_ip_discovery,stun --lua-desync=fake:blob=0x00000000000000000000000000000000:repeats=2"
            echo "${opt}"
            ;;
        9)
            # 9) Standalone ADAPTIVE Discord (circular)
            local hostlist_discord="${ZAPRET2_IPSET_DIR}/zapret-hosts-discord.txt"
            local filter_dc=""
            [ -f "${hostlist_discord}" ] && filter_dc="--hostlist=${hostlist_discord}"
            local opt="--ctrack-disable=0 --ipcache-lifetime=8400 --ipcache-hostname=1"
            opt="${opt}$(combo_blob_args)" || return 1
            opt="${opt} --filter-tcp=443-65535 --filter-l7=tls ${filter_dc} --in-range=-s5556 --out-range=-d10 --payload=tls_client_hello --lua-desync=circular:fails=2:time=300 --lua-desync=hostfakesplit:host=www.google.com:tcp_ts=-1000:tcp_md5:repeats=4:strategy=1 --lua-desync=fake:blob=tls_google:tcp_ts=-1000:repeats=6:strategy=2 --lua-desync=fake:blob=tls_vk:tcp_ts=-1000:repeats=6:strategy=2 --lua-desync=fake:blob=tls_google:tcp_ts=-1000:repeats=6:strategy=3 --lua-desync=multisplit:pos=1,midsld:seqovl=681:seqovl_pattern=tls_google:strategy=3:optional"
            opt="${opt} --new --filter-udp=443-65535 --filter-l7=quic ${filter_dc} --payload=quic_initial --lua-desync=fake:blob=quic_generic:repeats=11"
            opt="${opt} --new --filter-udp=19294-19344,50000-65535 --filter-l7=discord,stun --lua-desync=fake:blob=quic_generic:repeats=6"
            echo "${opt}"
            ;;
        10)
            # 10) StressOzz Yv/gVideo port: direct fake + disorder fan
            local dc="--lua-desync=hostfakesplit:host=www.google.com:tcp_ts=-1000:tcp_md5:repeats=4"
            local yt="--lua-desync=multidisorder:pos=1,sniext+1,midsld,endhost-1"
            local gv="--lua-desync=fake:blob=tls_google:tls_mod=rnd:badsum:tcp_ack=-66000 --lua-desync=multidisorder:pos=1,2,3,5,105,host+5,sld-1,endsld-5,endsld"
            combo_build_args "${dc}" "${yt}" "${dc}" "" "${gv}"
            ;;
        11)
            # 11) seqovl 8 at midsld for the CDN
            local dc="--lua-desync=hostfakesplit:host=vk.com:tcp_ts=-1000:tcp_md5:repeats=4"
            local yt="--lua-desync=multidisorder:pos=1,sniext+1,midsld"
            local gv="--lua-desync=multisplit:pos=midsld:seqovl=8:seqovl_pattern=tls_google"
            combo_build_args "${dc}" "${yt}" "${dc}" "" "${gv}"
            ;;
        12)
            # 12) window shrink + disorder for the CDN
            local dc="--lua-desync=hostfakesplit:host=www.google.com:tcp_ts=-1000:tcp_md5:repeats=4"
            local yt="--lua-desync=fake:blob=tls_google:tls_mod=rnd,dupsid:tcp_ts=-1000:repeats=6 --lua-desync=multidisorder:pos=1,midsld"
            local gv="--lua-desync=multidisorder:pos=1,midsld --lua-desync=wssize:wsize=1:scale=1"
            combo_build_args "${dc}" "${yt}" "${dc}" "" "${gv}"
            ;;
        13)
            # 13) case A: page gets the classic fake, CDN gets fakeddisorder+md5
            local dc="--lua-desync=hostfakesplit:host=google.com:tcp_ts=-1000:tcp_md5:repeats=4"
            local yt="--lua-desync=fake:blob=tls_google:tls_mod=rnd,dupsid:tcp_ts=-1000:repeats=6 --lua-desync=multidisorder:pos=1,midsld"
            local gv="--lua-desync=fakeddisorder:pos=midsld:tcp_md5"
            combo_build_args "${dc}" "${yt}" "${dc}" "" "${gv}"
            ;;
        14)
            # 14) fakeddisorder with a corrupted ACK for the CDN
            local dc="--lua-desync=hostfakesplit:host=www.google.com:tcp_ts=-1000:tcp_md5:repeats=4"
            local yt="--lua-desync=multidisorder:pos=1,2,3,5,105,host+5,sld-1,endsld-5,endsld"
            local gv="--lua-desync=fakeddisorder:pos=midsld:badsum:tcp_ack=-66000"
            combo_build_args "${dc}" "${yt}" "${dc}" "" "${gv}"
            ;;
        15)
            # 15) host/SNI disorder fan for the CDN
            local dc="--lua-desync=fake:blob=tls_vk:tcp_ts=-1000:repeats=6 --lua-desync=multidisorder:pos=1,midsld"
            local yt="--lua-desync=multidisorder:pos=1,sniext+1,midsld"
            local gv="--lua-desync=fake:blob=tls_google:tls_mod=rnd:badsum:tcp_ack=-66000 --lua-desync=multidisorder:pos=1,sniext+2,host-1,midsld,endsld"
            combo_build_args "${dc}" "${yt}" "${dc}" "" "${gv}"
            ;;
        16)
            # 16) minimal disorder one byte before midsld
            local dc="--lua-desync=hostfakesplit:host=www.google.com:tcp_ts=-1000:tcp_md5:repeats=4"
            local yt="--lua-desync=multidisorder:pos=1,midsld"
            local gv="--lua-desync=multidisorder:pos=1,midsld-1"
            combo_build_args "${dc}" "${yt}" "${dc}" "" "${gv}"
            ;;
        17)
            # 17) endhost split + repeats with MD5 for the CDN
            local dc="--lua-desync=hostfakesplit:host=vk.com:midhost=midsld:disorder_after:tcp_ts=-1000:tcp_md5:repeats=4"
            local yt="--lua-desync=hostfakesplit:host=www.google.com:midhost=midsld:disorder_after:tcp_ts=-1000:tcp_md5:repeats=4"
            local gv="--lua-desync=multidisorder:pos=1,midsld,endhost-1:tcp_md5:repeats=2"
            combo_build_args "${dc}" "${yt}" "${dc}" "" "${gv}"
            ;;
        *)
            echo ""
            ;;
    esac
}
