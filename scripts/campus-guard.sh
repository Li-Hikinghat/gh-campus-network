#!/bin/sh
# Keeps the campus uplink usable — never changes routes; owns the short LAN authentication lease.
#   - campus line answers but portal blocks -> ask the keeper to authenticate
#   - probe keeps failing (3 strikes)       -> mark the state file and say so loudly
#
# 2026-12-22 新增状态字 curfew（隐蔽宵禁）：外网探测连续失败、但门户仍然应答。
# 有些学校夜里只放行认证服务器：登录照常成功，外网全断，会话还会被周期性踢掉。
# 这时"外网不通"和"校园口断了"看起来一样，区别只在门户还活着：
#   degraded  门户也没响应 —— 校园口真的不通，只能报障
#   curfew    门户有响应   —— 能认证，但外网被拦；重复登录没有用，别去催登录
# 判定只发一次门户 HTTP 请求（限频 PORTAL_CHECK_GAP），不做 ping、不做域名解析。
#
# 2026-12 变更（重要）：手机热点备用出口已移除，本脚本不再删/建默认路由。
# 以前是"连续 3 次探测失败就 ip route del 校园默认路由，让热点 metric 20 接管"。
# 但备用出口一旦不存在（没连热点 / 热点关了），这条 ip route del 删掉的就是
# **唯一的默认路由**。现在只撤销 LAN 许可、标记故障和记日志，保留路由。
# 链路回来时 netifd/DHCP 自己会把路由恢复，脚本负责如实报告，不负责改路由。
#
# 2026-12-13 节拍：固定 20 s 改成真随机三段式（稳态 12–28 / 疑似断网 5–10 /
# degraded 20–40），依据是对真实小米设备的实测——它的探测是事件驱动的，
# 空闲时不发；路由器没有事件可等，只能取"不规则 + 失败收紧"这个形状。

CHECK_HOST=connect.rom.miui.com
CHECK_PATH=/generate_204
STATE=/tmp/campus-guard.state   # 存在 = 已标记异常；内容 degraded 或 curfew（纯标记，不影响路由）
# 心跳：每轮无条件刷新，probe-watchdog.sh 靠它区分"活着"和"活着但卡死"
HB=/tmp/campus-guard.hb
# 宵禁标记的写入时刻（uptime 秒）。只用来算保留期，按 uptime 算不受校时影响。
CURFEW_STAMP=/tmp/campus-guard.curfew.stamp
# 节拍：2026-12-13 起不再固定 20 s，改成"手机式"——稳态慢而散、疑似断网时收紧。
# 依据是一台真实小米设备（REDMI，MIUI）在本内网的实测：5 分钟内对
# connect.rom.miui.com 零请求，只有业务流量；它的连通性探测是**事件驱动**
# （联网/亮屏/换网时探），在"已验证"状态下不做固定周期复检。
# 路由器不能真做成事件驱动（没人给它发事件），所以取其"形状"：
#   稳态       12–28 s 真随机（均值约 20，与原来检测延迟相当，但不再是精确步进）
#   连续失败 1–2 次   5–10 s 紧探（手机在疑似断网时也是重试变密）
#   已标 degraded    20–40 s 慢观察（继续盯，但不必密集）
# 想更接近手机（例如稳态 10–30 分钟）也能改：改下面三个区间即可，但必须先提高
# 四个读方的缓存 TTL，否则它们会各自回落到自探，净请求反而变多、结论还可能打架。
GUARD_OK_MIN=${GUARD_OK_MIN:-12}
GUARD_OK_MAX=${GUARD_OK_MAX:-28}
GUARD_FAST_MIN=${GUARD_FAST_MIN:-5}
GUARD_FAST_MAX=${GUARD_FAST_MAX:-10}
GUARD_DEG_MIN=${GUARD_DEG_MIN:-20}
GUARD_DEG_MAX=${GUARD_DEG_MAX:-40}
DEAD_LIMIT=3
AUTH_COOLDOWN=180
# 门户可达性检查：只在"外网探测没有结论"时做，两次之间至少隔 PORTAL_CHECK_GAP 秒
PORTAL_TIMEOUT=${PORTAL_TIMEOUT:-5}
PORTAL_CHECK_GAP=${PORTAL_CHECK_GAP:-60}
# 宵禁标记在 302（会话被踢）上保留多久。超过就按原逻辑清掉，
# 免得"口令被改"这类真问题被一直显示成宵禁。
CURFEW_HOLD=${CURFEW_HOLD:-1800}

LAST_AUTH=0
DEGRADED=0             # 1 = 已标记异常（degraded 或 curfew）
STATE_WORD=""          # 当前标记的内容
last_portal_check=""   # 上一次门户检查的时刻（epoch 秒），空 = 还没查过
portal_state=unknown   # alive / dead / unknown
portal_fresh=0         # 本轮是否真的问了门户（1 = 有新证据）

log() { logger -t campus-guard "$*"; }

# 出口探测结果共享：本脚本是"写方"，每轮真探并写缓存；
# diag-log / wb-blackbox / campus-drcom 是"读方"，直接复用，不再重复请求同一 URL。
. /usr/libexec/wan-probe.sh 2>/dev/null

# 真随机节拍：熵源 /dev/urandom（见 urandom.sh）。
# 拿不到熵就退固定 20 s，**绝不退回 $RANDOM / srand(时间)**——那种"随机"是周期序列。
. /usr/libexec/urandom.sh 2>/dev/null

# 按状态取下一个间隔：degraded 慢、有失败未降级紧、其余稳态
next_gap() {
    _min=$GUARD_OK_MIN; _max=$GUARD_OK_MAX
    if [ "$DEGRADED" = 1 ]; then
        _min=$GUARD_DEG_MIN; _max=$GUARD_DEG_MAX
    elif [ "$dead" -gt 0 ]; then
        _min=$GUARD_FAST_MIN; _max=$GUARD_FAST_MAX
    fi
    _g=""
    if command -v urandom_range >/dev/null 2>&1; then
        _g=$(urandom_range "$_min" "$_max" 2>/dev/null)
    fi
    case "$_g" in
        ''|*[!0-9]*) _g=$GUARD_OK_MIN ;;
    esac
    printf '%s\n' "$_g"
}

# 探测地址来自 UCI（/etc/config/wan-probe），读不到就用库里的默认值。
# 启动时解析一次 —— 改 UCI 后要 /etc/init.d/campus-guard restart 才生效。
if command -v wan_probe_urls >/dev/null 2>&1; then
    PROBE_URLS=$(wan_probe_urls)
else
    PROBE_URLS="http://$CHECK_HOST$CHECK_PATH"
fi

# 门户地址与认证脚本同源（/etc/config/campus-drcom），读不到就用同一个默认值。
# 只取根地址：门户对根路径会回一个跳转页，拿到任何状态码都算"门户还活着"。
PORTAL_URL=$(uci -q get campus-drcom.main.portal 2>/dev/null)
[ -n "$PORTAL_URL" ] || PORTAL_URL=http://1.1.1.1:8888
PORTAL_URL=${PORTAL_URL%/}/

uptime_now() { cut -d. -f1 /proc/uptime 2>/dev/null; }

# 门户是否还应答：一次 HTTP 请求，拿到任何状态码就算活着。
# 不跟随重定向、不走代理、不解析域名（门户是 IP:端口），和探测库同一套约束。
portal_alive() {
    local device=$1 status
    status=$(curl -q -4 --interface "$device" --noproxy '*' -s -m "$PORTAL_TIMEOUT" \
        -o /dev/null -w '%{http_code}' "$PORTAL_URL" 2>/dev/null) || status=000
    case "$status" in
        ''|000) return 1 ;;
    esac
    return 0
}

# 限频的门户检查：没到点就沿用上一次结论，并标记 portal_fresh=0（本轮没有新证据）。
portal_reach() {
    local device=$1 now
    now=$(date +%s)
    portal_fresh=0
    if [ -n "$last_portal_check" ] && [ $((now - last_portal_check)) -lt "$PORTAL_CHECK_GAP" ]; then
        return 0
    fi
    last_portal_check=$now
    portal_fresh=1
    if portal_alive "$device"; then
        portal_state=alive
    else
        portal_state=dead
    fi
    return 0
}

# 宵禁标记是否还在保留期内（按 uptime 算，校时不会让它提前过期）。
curfew_hold_active() {
    local stamp now
    stamp=$(cat "$CURFEW_STAMP" 2>/dev/null)
    now=$(uptime_now)
    case "$stamp" in ''|*[!0-9]*) return 1 ;; esac
    case "$now" in ''|*[!0-9]*) return 1 ;; esac
    [ "$stamp" -le "$now" ] || return 1
    [ $((now - stamp)) -lt "$CURFEW_HOLD" ]
}

clear_mark() {
    DEGRADED=0
    STATE_WORD=""
    rm -f "$STATE" "$CURFEW_STAMP"
}

# 连续失败到阈值后的定性：门户可达 -> curfew，门户无响应 -> degraded。
# 两条都只标记、不动路由；差别在于"重登有没有用"和面板怎么说。
mark_failure() {
    local device=$1 probe_code=$2 word=degraded
    portal_fresh=0
    case "$probe_code" in
        000|'')
            # 外网一点响应都没有（超时/连接被丢）：只有这时"门户还活着"才说明是外网被拦。
            if [ -n "$device" ]; then
                portal_reach "$device"
                [ "$portal_state" = alive ] && word=curfew
            fi
            ;;
        *)
            # 其它结果都不算宵禁：noroute 是没有可用的校园口，门户无从问起；
            # 404/503 这类状态码说明端点自己答了话（外网是通的，是探针坏了），
            # 把它们算成"能认证但外网不通"会把探针故障说成学校的策略。
            ;;
    esac

    if [ "$DEGRADED" != 1 ] || [ "$STATE_WORD" != "$word" ]; then
        DEGRADED=1
        STATE_WORD=$word
        printf '%s\n' "$word" > "$STATE"
        if [ "$word" = curfew ]; then
            uptime_now > "$CURFEW_STAMP"
            log "CURFEW: portal still answers but uplink does not (probe=${probe_code:-timeout}); re-login cannot fix this, keep probing"
        else
            rm -f "$CURFEW_STAMP"
            # 只标记，不动路由。真断了也修不了，如实说清楚，别再自己制造断网。
            log "DEGRADED: campus uplink unreachable (probe=${probe_code:-timeout}); routes untouched, keep probing"
        fi
        return 0
    fi
    # 标记没变：宵禁标记按新证据续期（只有本轮真的问过门户才续）。
    if [ "$word" = curfew ] && [ "$portal_fresh" = 1 ]; then
        uptime_now > "$CURFEW_STAMP"
    fi
}

. /usr/libexec/lan-gate.sh || exit 1
lg_revoke || :
trap 'lg_revoke' EXIT
trap 'exit 0' HUP INT TERM

probe_campus() {
    # 通用缓存可能来自另一条 WAN，只用本轮绑定校园接口的结果续期。
    uplink=$(lg_uplink) || { code=noroute; lg_revoke; return; }
    lg_can_auth || { code=blocked; lg_revoke; return; }
    epoch=$(cat "$LG_EPOCH" 2>/dev/null)
    code=$(wan_probe_run_fallback "$PROBE_URLS" 6 "${uplink%% *}") || code=000
    lg_publish "$code" "$uplink" "$epoch" || :
}

attempt_auth() {
    lg_can_auth || return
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
log "started on $(lg_device campus) (gap ${GUARD_OK_MIN}-${GUARD_OK_MAX}s random, ${GUARD_FAST_MIN}-${GUARD_FAST_MAX}s while failing, ${GUARD_DEG_MIN}-${GUARD_DEG_MAX}s when degraded; ${DEAD_LIMIT} strikes -> DEGRADED or CURFEW, route changes disabled)"
if [ -f "$STATE" ]; then
    DEGRADED=1
    STATE_WORD=$(tr -d '\r\n' < "$STATE" 2>/dev/null)
    case "$STATE_WORD" in
        curfew|degraded) ;;
        *) STATE_WORD=degraded ;;
    esac
    log "started in marked state ($STATE_WORD, stale $STATE from before restart), will keep probing"
fi

while :; do
    date +%s > "$HB" 2>/dev/null

    # 首次失败就撤销转发许可。连续三次只用于诊断标记。
    probe_campus

    case "$code" in
        blocked)
            # 安装、登录中或配置禁用，不把本地暂停误报成断线。
            sleep 3
            continue
            ;;
        204)
            dead=0
            if [ "$DEGRADED" = 1 ]; then
                clear_mark
                log "RECOVERED: campus uplink answers again (probe 204)"
            fi
            ;;
        302|200)
            # 线路是通的，只是被门户劫持 —— 这是"能修"的状态，不是断网
            dead=0
            if [ "$DEGRADED" = 1 ]; then
                # 宵禁期会话会被周期性踢掉：302 只说明"又该登录了"，不是外网恢复。
                # 保留期内不清标记、不催登录（催了也白催，还会白刷门户）；
                # 超期后按原逻辑清掉，把"口令被改"这类真问题还给 captive。
                if [ "$STATE_WORD" = curfew ] && curfew_hold_active; then
                    :
                else
                    clear_mark
                    log "RECOVERED: line answers (probe $code), portal blocks again -> nudge keeper"
                    attempt_auth
                fi
            fi
            ;;
        *)
            dead=$((dead + 1))
            [ "$dead" -le "$DEAD_LIMIT" ] && \
                log "probe=${code:-timeout} strike $dead/$DEAD_LIMIT"
            if [ "$dead" -ge "$DEAD_LIMIT" ]; then
                mark_failure "${uplink%% *}" "$code"
            fi
            ;;
    esac

    sleep "$(next_gap)"
done
