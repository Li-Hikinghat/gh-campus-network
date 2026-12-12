#!/bin/sh
# Keeps the campus uplink usable — **observe only, never touches routes**.
#   - campus line answers but portal blocks -> ask the keeper to authenticate
#   - probe keeps failing (3 strikes)       -> mark DEGRADED and say so loudly
#
# 2026-12 变更（重要）：手机热点备用出口已移除，本脚本不再删/建默认路由。
# 以前是"连续 3 次探测失败就 ip route del 校园默认路由，让热点 metric 20 接管"。
# 但备用出口一旦不存在（没连热点 / 热点关了），这条 ip route del 删掉的就是
# **唯一的默认路由**——不是"接管"，是全网断。现在只标记状态 + 记日志：
# 链路回来时 netifd/DHCP 自己会把路由恢复，脚本负责如实报告，不负责改路由。

CHECK_HOST=connect.rom.miui.com
CHECK_PATH=/generate_204
CAMPUS_IF=eth0.2          # 每轮会被 netifd 的实际 l3_device 覆盖
STATE=/tmp/campus-guard.state   # 存在 = degraded（纯标记，不影响路由）
# 心跳：每轮无条件刷新，probe-watchdog.sh 靠它区分"活着"和"活着但卡死"
HB=/tmp/campus-guard.hb
INTERVAL=20
DEAD_LIMIT=3
AUTH_COOLDOWN=180

LAST_AUTH=0
DEGRADED=0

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

l3dev() {
    ubus call network.interface.campus status 2>/dev/null \
        | sed -n 's/.*"l3_device": "\([^"]*\)".*/\1/p' | head -1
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

attempt_auth() {
    # 只有"从 degraded 恢复、但门户还在劫持"时才催一次登录：
    # 常驻 keeper 自己每 60s 会试，这里只负责在它退避到 1800s 时补一脚。
    # 真正的互斥在 campus-drcom.sh 里（/tmp/campus-drcom.lock），这里不重复加锁。
    local now
    now=$(date +%s)
    [ $((now - LAST_AUTH)) -lt $AUTH_COOLDOWN ] && return
    LAST_AUTH=$now
    log "campus line alive but blocked -> asking keeper to authenticate"
    /usr/libexec/campus-drcom.sh once >/dev/null 2>&1
}

dead=0
log "started on $(l3dev):${CAMPUS_IF} (interval ${INTERVAL}s, degraded after ${DEAD_LIMIT} strikes, route changes disabled)"
if [ -f "$STATE" ]; then
    DEGRADED=1
    log "started in DEGRADED state (stale $STATE from before restart), will keep probing"
fi

while :; do
    date +%s > "$HB" 2>/dev/null

    # 跟随 netifd 实际把校园网 L3 挂在哪（eth0.2 或桥接后的 br-campus）
    L3=$(l3dev)
    [ -n "$L3" ] && CAMPUS_IF=$L3

    code=$(probe_default)

    case "$code" in
        204)
            dead=0
            if [ "$DEGRADED" = 1 ]; then
                DEGRADED=0; rm -f "$STATE"
                log "RECOVERED: campus uplink answers again (probe 204)"
            fi
            ;;
        302|200)
            # 线路是通的，只是被门户劫持 —— 这是"能修"的状态，不是断网
            dead=0
            if [ "$DEGRADED" = 1 ]; then
                DEGRADED=0; rm -f "$STATE"
                log "RECOVERED: line answers (probe $code), portal blocks again -> nudge keeper"
                attempt_auth
            fi
            ;;
        *)
            dead=$((dead + 1))
            [ "$dead" -le "$DEAD_LIMIT" ] && \
                log "probe=${code:-timeout} strike $dead/$DEAD_LIMIT"
            if [ "$dead" -ge "$DEAD_LIMIT" ] && [ "$DEGRADED" != 1 ]; then
                DEGRADED=1; echo degraded > "$STATE"
                # 只标记，不动路由。真断了也修不了，如实说清楚，别再自己制造断网。
                log "DEGRADED: campus uplink unreachable (probe=${code:-timeout}); routes untouched, keep probing"
            fi
            ;;
    esac

    sleep "$INTERVAL"
done
