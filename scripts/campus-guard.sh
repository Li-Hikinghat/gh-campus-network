#!/bin/sh
# Keeps the campus uplink usable:
#   - campus line answers but portal blocks  -> let the keeper authenticate
#   - campus line stops answering (3 strikes) -> drop its default route so the
#     hotspot (metric 20) takes over; keep probing and restore when it is back.
# Only the campus default route is touched; config stays unchanged.

CHECK_HOST=connect.rom.miui.com
CHECK_PATH=/generate_204
CAMPUS_IF=eth0.2          # 每轮会被 netifd 的实际 l3_device 覆盖
STATE=/tmp/campus-guard.state
# 心跳：每轮无条件刷新，probe-watchdog.sh 靠它区分"活着"和"活着但卡死"
HB=/tmp/campus-guard.hb
INTERVAL=20
FALLBACK_INTERVAL=30
DEAD_LIMIT=3
AUTH_COOLDOWN=180

LAST_AUTH=0

log() { logger -t campus-guard "$*"; }

# 出口探测结果共享：本脚本是"写方"，每轮真探并写缓存；
# diag-log / wb-blackbox / campus-drcom 是"读方"，直接复用，不再重复请求同一 URL。
. /usr/libexec/wan-probe.sh 2>/dev/null

# 探测地址来自 UCI（/etc/config/wan-probe），读不到就用库里的默认值。
# 启动时解析一次 —— 改 UCI 后要 /etc/init.d/campus-guard restart 才生效。
if command -v wan_probe_urls >/dev/null 2>&1; then
    PROBE_URLS=$(wan_probe_urls)
else
    PROBE_URLS="http://$CHECK_HOST$CHECK_PATH"
fi
CHECK_URL=${PROBE_URLS%% *}
CHECK_HOST=$(printf '%s' "$CHECK_URL" | sed 's|^[^:]*://||; s|/.*||')
CHECK_PATH=$(printf '%s' "$CHECK_URL" | sed 's|^[^:]*://[^/]*||')
[ -n "$CHECK_HOST" ] || CHECK_HOST=connect.rom.miui.com
[ -n "$CHECK_PATH" ] || CHECK_PATH=/generate_204

campus_gw() {
    ubus call network.interface.campus status 2>/dev/null \
        | sed -n 's/.*"nexthop": "\([0-9.]*\)".*/\1/p' | head -1
}

probe_default() {
    # 必须每轮真探（看门狗判据不能吃缓存），顺手把结果写给其它脚本。
    # 主地址没结论时才探备地址，见 wan-probe.sh 的 wan_probe_run_fallback。
    command -v wan_probe_run_fallback >/dev/null 2>&1 && {
        wan_probe_run_fallback "$PROBE_URLS" 6
        return
    }
    curl -s -m 6 -o /dev/null -w '%{http_code}' "$CHECK_URL" 2>/dev/null
}

# probe the campus port even when it is not the default route
# 地址解析与缓存都在 wan-probe.sh 里（wan_probe_campus）：缓存优先，探不通才重解析。
# 这样 campus-guard 和 diag-log 用同一份地址、同一套判定，日志不会互相打架。
probe_campus() {
    local gw
    gw=$(campus_gw)
    if command -v wan_probe_campus >/dev/null 2>&1; then
        wan_probe_campus "$CHECK_HOST" "$CHECK_PATH" "$CAMPUS_IF" "$gw" 6
        return
    fi
    # wan-probe.sh 缺失时的退路（不缓存，行为等同旧版）
    [ -z "$gw" ] && { echo nogw; return; }
    pip=$(nslookup "$CHECK_HOST" 223.5.5.5 2>/dev/null \
        | sed -n 's/^Address [0-9]*: *\([0-9.]*\)/\1/p' | tail -1)
    if [ -z "$pip" ]; then
        pip=$(nslookup "$CHECK_HOST" 2>/dev/null \
            | sed -n 's/^Address [0-9]*: *\([0-9.]*\)/\1/p' | tail -1)
    fi
    [ -z "$pip" ] && { echo nodns; return; }
    ip route replace "$pip/32" via "$gw" dev "$CAMPUS_IF" 2>/dev/null
    curl -s -m 6 -o /dev/null -w '%{http_code}' \
        -H "Host: $CHECK_HOST" "http://$pip$CHECK_PATH"
}

attempt_auth() {
    local now
    now=$(date +%s)
    [ $((now - LAST_AUTH)) -lt $AUTH_COOLDOWN ] && return
    LAST_AUTH=$now
    log "campus line alive but blocked -> asking keeper to authenticate"
    /usr/libexec/campus-drcom.sh once >/dev/null 2>&1
}

do_fallback() {
    local gw
    gw=$(campus_gw)
    [ -n "$gw" ] && ip route del default via "$gw" dev "$CAMPUS_IF" 2>/dev/null
    echo fallback > "$STATE"
    log "FALLBACK: campus line unreachable, hotspot takes over"
}

do_restore() {
    local gw
    gw=$(campus_gw)
    [ -n "$gw" ] && ip route replace default via "$gw" dev "$CAMPUS_IF" 2>/dev/null
    rm -f "$STATE"
    log "RESTORE: campus uplink is primary again"
}

dead=0
log "started on $CAMPUS_IF (interval ${INTERVAL}s, fallback after ${DEAD_LIMIT} strikes)"

while :; do
    date +%s > "$HB" 2>/dev/null

    # 跟随 netifd 实际把校园网 L3 挂在哪（eth0.2 或桥接后的 br-campus）
    L3=$(ubus call network.interface.campus status 2>/dev/null \
        | sed -n 's/.*"l3_device": "\([^"]*\)".*/\1/p' | head -1)
    [ -n "$L3" ] && CAMPUS_IF=$L3

    if [ -f "$STATE" ]; then
        code=$(probe_campus)
        case "$code" in
            204) do_restore; dead=0 ;;
            302|200) attempt_auth ;;
            *) : ;;
        esac
        sleep "$FALLBACK_INTERVAL"
    else
        code=$(probe_default)
        case "$code" in
            204)
                dead=0
                ;;
            302|200)
                # line is alive, portal is hijacking; keeper deals with the login
                dead=0
                ;;
            *)
                dead=$((dead + 1))
                log "probe=${code:-timeout} strike $dead/$DEAD_LIMIT"
                if [ "$dead" -ge "$DEAD_LIMIT" ] && \
                   ip route show default 2>/dev/null | grep -q "dev $CAMPUS_IF"; then
                    do_fallback
                    dead=0
                fi
                ;;
        esac
        sleep "$INTERVAL"
    fi
done
