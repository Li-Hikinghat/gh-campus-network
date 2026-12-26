#!/bin/sh
# net-guardian.sh — 看护脚本：一个文件四个角色
#
# 角色（第一个参数，缺一不可）：
#   guard  出口看门狗。绑定校园口探测、续期 LAN 认证许可、标记 degraded / curfew；
#          只标记、不改路由。服务：/etc/init.d/guardian-guard
#   gate   伪装闸门（fail-closed）。进程 / mangle 规则 / 监听端口三重证明，
#          证不出来就在 FORWARD 落 DROP。服务：/etc/init.d/guardian-gate
#   box    断网黑匣子。只读取证，出错时抓现场，可归档到大盘。服务：/etc/init.d/guardian-box
#   check  进程看门狗。查 procd 状态与心跳文件，卡死或退出就恢复。
#          cron 每 5 分钟一轮 + 开机 75 秒补一轮（/etc/init.d/guardian-check）
#
# 用法：
#   /usr/libexec/net-guardian.sh guard                        # 常驻（init 拉起）
#   /usr/libexec/net-guardian.sh gate  [run|arm|check|status]
#   /usr/libexec/net-guardian.sh box   [run|snap 原因|report|disk|clear]
#   /usr/libexec/net-guardian.sh check [-v|--check]           # -v 执行恢复，--check 只读
#
# 公共函数在 /usr/libexec/net-lib.sh（网络信息 / 真随机节拍 / 心跳 / 探测兜底），
# 四个角色都 source 它。角色之间不共享变量：心跳、状态、锁、配置路径都带自己的
# 角色前缀，改名时按角色一眼能对上。
#
# 为什么合成一个文件：四个角色原本各自抄了一份"取校园口设备名 / 写心跳 /
# 探测兜底 / 真随机区间"，改一处要记得改四处。现在公共部分收在 net-lib.sh，
# 角色部分收在这里；启动入口仍是四个 init.d 服务，开机顺序与独立重启都保持原样
# —— 合并看门狗不能让它顺手把闸门和出口看门狗一起重启（那会断内网）。

ROLE=${1:-}
case "$ROLE" in
    guard|gate|box|check) shift ;;
    *)
        printf 'usage: %s {guard|gate|box|check} [参数]\n' "$0" >&2
        exit 2
        ;;
esac

if [ -r /usr/libexec/net-lib.sh ]; then
    . /usr/libexec/net-lib.sh
else
    printf '缺少 /usr/libexec/net-lib.sh\n' >&2
    exit 1
fi

# =====================================================================
# 角色 guard —— 出口看门狗
# =====================================================================
# Keeps the campus uplink usable — never changes routes; owns the short LAN
# authentication lease.
#   - campus line answers but portal blocks -> ask the keeper to authenticate
#   - probe keeps failing (3 strikes)       -> mark the state file and say so loudly
#
# 状态字 curfew（隐蔽宵禁）：外网探测连续失败、但门户仍然应答。
# 有些学校夜里只放行认证服务器：登录照常成功，外网全断，会话还会被周期性踢掉。
# 这时"外网不通"和"校园口断了"看起来一样，区别只在门户还活着：
#   degraded  门户也没响应 —— 校园口真的不通，只能报障
#   curfew    门户有响应   —— 能认证，但外网被拦；重复登录没有用，别去催登录
# 判定只发一次门户 HTTP 请求（限频），不做 ping、不做域名解析。
#
# 2026-12 变更（重要）：手机热点备用出口已移除，本角色不再删/建默认路由。
# 以前是"连续 3 次探测失败就 ip route del 校园默认路由，让热点 metric 20 接管"。
# 但备用出口一旦不存在（没连热点 / 热点关了），这条 ip route del 删掉的就是
# **唯一的默认路由**。现在只撤销 LAN 许可、标记故障和记日志，保留路由。
# 链路回来时 netifd/DHCP 自己会把路由恢复，本角色负责如实报告，不负责改路由。
#
# 节拍：真随机三段式（稳态 12–28 / 疑似断网 5–10 / degraded 20–40），
# 依据是对真实小米设备的实测——它的探测是事件驱动的，空闲时不发；
# 路由器没有事件可等，只能取"不规则 + 失败收紧"这个形状。

# 存在 = 已标记异常；内容 degraded 或 curfew（纯标记，不影响路由）
GUARD_STATE=$NET_GUARD_STATE
# lg_can_auth 被挡住的原因（install-hold / auth-lock / disabled / offload）；
# 不存在 = 许可链路畅通。面板与日志靠它回答"看门狗为什么没在工作"。
GUARD_BLOCK_FILE=/tmp/guardian-guard.blocked
guard_last_block=""
# 心跳：每轮无条件刷新，进程看门狗靠它区分"活着"和"活着但卡死"
GUARD_HEARTBEAT=/tmp/guardian-guard.hb
# 宵禁标记的写入时刻（uptime 秒）。只用来算保留期，按 uptime 算不受校时影响。
GUARD_CURFEW_STAMP=/tmp/guardian-guard.curfew.stamp
GUARD_OK_MIN=${GUARDIAN_GUARD_OK_MIN:-12}
GUARD_OK_MAX=${GUARDIAN_GUARD_OK_MAX:-28}
GUARD_FAST_MIN=${GUARDIAN_GUARD_FAST_MIN:-5}
GUARD_FAST_MAX=${GUARDIAN_GUARD_FAST_MAX:-10}
GUARD_DEG_MIN=${GUARDIAN_GUARD_DEG_MIN:-20}
GUARD_DEG_MAX=${GUARDIAN_GUARD_DEG_MAX:-40}
GUARD_DEAD_LIMIT=3
GUARD_AUTH_COOLDOWN=180
# 门户可达性检查：只在"外网探测没有结论"时做，两次之间至少隔一个间隔
GUARD_PORTAL_TIMEOUT=${GUARDIAN_GUARD_PORTAL_TIMEOUT:-5}
GUARD_PORTAL_CHECK_GAP=${GUARDIAN_GUARD_PORTAL_CHECK_GAP:-60}
# 宵禁标记在 302（会话被踢）上保留多久。超过就按原逻辑清掉，
# 免得"口令被改"这类真问题被一直显示成宵禁。
GUARD_CURFEW_HOLD=${GUARDIAN_GUARD_CURFEW_HOLD:-1800}

guard_last_auth=0
guard_marked=0               # 1 = 已标记异常（degraded 或 curfew）
guard_mark_word=""           # 当前标记的内容
guard_last_portal_check=""   # 上一次门户检查的时刻（epoch 秒），空 = 还没查过
guard_portal_state=unknown   # alive / dead / unknown
guard_portal_fresh=0         # 本轮是否真的问了门户（1 = 有新证据）
guard_dead=0
guard_uplink=""
guard_probe_code=""
guard_revoke_epoch=""

# 统一日志级别：debug / info / notice / warn / err；事件名形如 guard.xxx / gate.xxx / box.xxx
guard_log() { # guard_log <level> <event> <message...>
    local guard_log_level=$1 guard_log_event=$2
    shift 2
    net_log guardian-guard "$guard_log_level" "$guard_log_event" "$*"
}

# 按状态取下一个间隔：已标异常慢、有失败未标异常紧、其余稳态。
# 拿不到熵就退稳态下限，**绝不退回 $RANDOM / srand(时间)**——那种"随机"是周期序列。
guard_next_gap() {
    local gap_min=$GUARD_OK_MIN gap_max=$GUARD_OK_MAX gap_value
    if [ "$guard_marked" = 1 ]; then
        gap_min=$GUARD_DEG_MIN; gap_max=$GUARD_DEG_MAX
    elif [ "$guard_dead" -gt 0 ]; then
        gap_min=$GUARD_FAST_MIN; gap_max=$GUARD_FAST_MAX
    fi
    if gap_value=$(net_random_range "$gap_min" "$gap_max" 2>/dev/null); then
        printf '%s\n' "$gap_value"
        return 0
    fi
    # 熵源不可用：回落固定间隔，并限频记一条告警（不能悄悄退化成精确节拍）
    if net_log_gate /tmp/guardian-guard.rnd-gate fallback 3600; then
        guard_log warn guard.random_fallback "entropy source unavailable, falling back to fixed ${gap_min}s interval"
    fi
    printf '%s\n' "$gap_min"
}

# 门户是否还应答：一次 HTTP 请求，拿到任何状态码就算活着。
# 不跟随重定向、不走代理、不解析域名（门户是 IP:端口），和探测库同一套约束。
guard_portal_alive() {
    local device=${1:-} status
    status=$(curl -q -4 --interface "$device" --noproxy '*' -s -m "$GUARD_PORTAL_TIMEOUT" \
        -o /dev/null -w '%{http_code}' "$GUARD_PORTAL_URL" 2>/dev/null) || status=000
    case "$status" in
        ''|000) return 1 ;;
    esac
    return 0
}

# 限频的门户检查：没到点就沿用上一次结论，并标记"本轮没有新证据"。
guard_portal_reach() {
    local device=${1:-} now_epoch
    now_epoch=$(date +%s)
    guard_portal_fresh=0
    if [ -n "$guard_last_portal_check" ] &&
       [ $((now_epoch - guard_last_portal_check)) -lt "$GUARD_PORTAL_CHECK_GAP" ]; then
        return 0
    fi
    guard_last_portal_check=$now_epoch
    guard_portal_fresh=1
    if guard_portal_alive "$device"; then
        guard_portal_state=alive
    else
        guard_portal_state=dead
    fi
    return 0
}

# 宵禁标记是否还在保留期内（按 uptime 算，校时不会让它提前过期）。
guard_curfew_hold_active() {
    local stamp_value now_uptime
    stamp_value=$(cat "$GUARD_CURFEW_STAMP" 2>/dev/null)
    now_uptime=$(net_uptime_seconds)
    case "$stamp_value" in ''|*[!0-9]*) return 1 ;; esac
    case "$now_uptime" in ''|*[!0-9]*) return 1 ;; esac
    [ "$stamp_value" -le "$now_uptime" ] || return 1
    [ $((now_uptime - stamp_value)) -lt "$GUARD_CURFEW_HOLD" ]
}

guard_clear_mark() {
    guard_marked=0
    guard_mark_word=""
    rm -f "$GUARD_STATE" "$GUARD_CURFEW_STAMP"
}

# 连续失败到阈值后的定性：门户可达 -> curfew，门户无响应 -> degraded。
# 两条都只标记、不动路由；差别在于"重登有没有用"和面板怎么说。
guard_mark_failure() {
    local device=${1:-} probe_code=${2:-} word=degraded
    guard_portal_fresh=0
    case "$probe_code" in
        000|'')
            # 外网一点响应都没有（超时/连接被丢）：只有这时"门户还活着"才说明是外网被拦。
            if [ -n "$device" ]; then
                guard_portal_reach "$device"
                [ "$guard_portal_state" = alive ] && word=curfew
            fi
            ;;
        *)
            # 其它结果都不算宵禁：noroute 是没有可用的校园口，门户无从问起；
            # 404/503 这类状态码说明端点自己答了话（外网是通的，是探针坏了），
            # 把它们算成"能认证但外网不通"会把探针故障说成学校的策略。
            ;;
    esac

    if [ "$guard_marked" != 1 ] || [ "$guard_mark_word" != "$word" ]; then
        guard_marked=1
        guard_mark_word=$word
        printf '%s\n' "$word" > "$GUARD_STATE"
        if [ "$word" = curfew ]; then
            net_uptime_seconds > "$GUARD_CURFEW_STAMP"
            guard_log warn guard.curfew "CURFEW: portal still answers but uplink does not (probe=${probe_code:-timeout}); re-login cannot fix this, keep probing"
        else
            rm -f "$GUARD_CURFEW_STAMP"
            # 只标记，不动路由。真断了也修不了，如实说清楚，别再自己制造断网。
            guard_log warn guard.degraded "DEGRADED: campus uplink unreachable (probe=${probe_code:-timeout}); routes untouched, keep probing"
        fi
        return 0
    fi
    # 标记没变：宵禁标记按新证据续期（只有本轮真的问过门户才续）。
    if [ "$word" = curfew ] && [ "$guard_portal_fresh" = 1 ]; then
        net_uptime_seconds > "$GUARD_CURFEW_STAMP"
    fi
}

guard_probe_campus() {
    # 通用缓存可能来自另一条 WAN，只用本轮绑定校园接口的结果续期。
    # 这里**故意**不用 net-lib 的裸 curl 兜底：签发认证许可必须绑校园口，
    # 探测库缺失时宁可判失败（000），也不能从别的出口探到 204 就放行。
    guard_uplink=$(lg_uplink) || { guard_probe_code=noroute; lg_revoke; return; }
    lg_can_auth || { guard_probe_code=blocked; lg_revoke; return; }
    guard_revoke_epoch=$(cat "$LG_EPOCH" 2>/dev/null)
    guard_probe_code=$(wan_probe_run_fallback "$GUARD_PROBE_URLS" 6 "${guard_uplink%% *}") || guard_probe_code=000
    lg_publish "$guard_probe_code" "$guard_uplink" "$guard_revoke_epoch" || :
}

guard_attempt_auth() {
    local now_epoch
    lg_can_auth || return
    # 只有"从异常恢复、但门户还在劫持"时才催一次登录：
    # 常驻 keeper 自己每 60s 会试，这里只负责在它退避到 1800s 时补一脚。
    # 真正的互斥在 campus-drcom.sh 里（/tmp/campus-drcom.lock），这里不重复加锁。
    now_epoch=$(date +%s)
    [ $((now_epoch - guard_last_auth)) -lt "$GUARD_AUTH_COOLDOWN" ] && return
    guard_last_auth=$now_epoch
    guard_log info guard.nudge_auth "campus line alive but blocked -> asking keeper to authenticate"
    /usr/libexec/campus-drcom.sh once >/dev/null 2>&1
}

guard_main() {
    . /usr/libexec/lan-gate.sh || { echo 'guardian-guard: 缺少 /usr/libexec/lan-gate.sh' >&2; exit 1; }
    rm -f "$GUARD_BLOCK_FILE"
    lg_revoke || :
    trap 'lg_revoke' EXIT
    trap 'exit 0' HUP INT TERM

    # 探测地址来自 UCI（/etc/config/wan-probe），读不到就用库里的默认值。
    # 启动时解析一次 —— 改 UCI 后要 /etc/init.d/guardian-guard restart 才生效。
    GUARD_PROBE_URLS=$(net_probe_addresses)
    # 门户地址与认证脚本同源（/etc/config/campus-drcom），读不到就用同一个默认值。
    # 只取根地址：门户对根路径会回一个跳转页，拿到任何状态码都算"门户还活着"。
    GUARD_PORTAL_URL=$(uci -q get campus-drcom.main.portal 2>/dev/null)
    [ -n "$GUARD_PORTAL_URL" ] || GUARD_PORTAL_URL=http://1.1.1.1:8888
    GUARD_PORTAL_URL=${GUARD_PORTAL_URL%/}/

    guard_log notice guard.started "started on $(lg_device campus) (gap ${GUARD_OK_MIN}-${GUARD_OK_MAX}s random, ${GUARD_FAST_MIN}-${GUARD_FAST_MAX}s while failing, ${GUARD_DEG_MIN}-${GUARD_DEG_MAX}s when degraded; ${GUARD_DEAD_LIMIT} strikes -> DEGRADED or CURFEW, route changes disabled)"
    if [ -f "$GUARD_STATE" ]; then
        guard_marked=1
        guard_mark_word=$(tr -d '\r\n' < "$GUARD_STATE" 2>/dev/null)
        case "$guard_mark_word" in
            curfew|degraded) ;;
            *) guard_mark_word=degraded ;;
        esac
        guard_log notice guard.resume_marked "started in marked state ($guard_mark_word, stale $GUARD_STATE from before restart), will keep probing"
    fi

    while :; do
        net_write_heartbeat "$GUARD_HEARTBEAT"

        # 首次失败就撤销转发许可。连续三次只用于诊断标记。
        guard_probe_campus

        if [ "$guard_probe_code" != blocked ] && [ -n "$guard_last_block" ]; then
            guard_log info guard.unblocked "auth permit path unblocked (was $guard_last_block)"
            guard_last_block=""
            rm -f "$GUARD_BLOCK_FILE"
        fi

        case "$guard_probe_code" in
            blocked)
                # 安装、登录中或配置禁用，不把本地暂停误报成断线。
                # 但"为什么不工作"必须留痕：原因变化时写状态文件 + 记一条日志。
                lg_auth_block_reason || :
                if [ "$LG_AUTH_REASON" != "$guard_last_block" ]; then
                    guard_last_block=$LG_AUTH_REASON
                    printf '%s\n' "$guard_last_block" > "$GUARD_BLOCK_FILE" 2>/dev/null
                    case "$guard_last_block" in
                        install-hold) guard_log info guard.blocked "install hold active; waiting for installer to finish" ;;
                        auth-lock)    guard_log info guard.blocked "login lock held by campus-drcom; waiting" ;;
                        disabled)     guard_log warn guard.blocked "disabled in config (campus-drcom.main.enabled); watchdog idling" ;;
                        offload)      guard_log warn guard.blocked "flow offload/HNAT enabled; refusing to issue auth permit" ;;
                        *)            guard_log info guard.blocked "blocked ($guard_last_block)" ;;
                    esac
                fi
                sleep 3
                continue
                ;;
            204)
                guard_dead=0
                if [ "$guard_marked" = 1 ]; then
                    guard_clear_mark
                    guard_log notice guard.recovered "RECOVERED: campus uplink answers again (probe 204)"
                fi
                ;;
            302|200)
                # 线路是通的，只是被门户劫持 —— 这是"能修"的状态，不是断网
                guard_dead=0
                if [ "$guard_marked" = 1 ]; then
                    # 宵禁期会话会被周期性踢掉：302 只说明"又该登录了"，不是外网恢复。
                    # 保留期内不清标记、不催登录（催了也白催，还会白刷门户）；
                    # 超期后按原逻辑清掉，把"口令被改"这类真问题还给 captive。
                    if [ "$guard_mark_word" = curfew ] && guard_curfew_hold_active; then
                        :
                    else
                        guard_clear_mark
                        guard_log notice guard.recovered "RECOVERED: line answers (probe $guard_probe_code), portal blocks again -> nudge keeper"
                        guard_attempt_auth
                    fi
                fi
                ;;
            *)
                guard_dead=$((guard_dead + 1))
                [ "$guard_dead" -le "$GUARD_DEAD_LIMIT" ] && \
                    guard_log info guard.strike "probe=${guard_probe_code:-timeout} strike $guard_dead/$GUARD_DEAD_LIMIT"
                if [ "$guard_dead" -ge "$GUARD_DEAD_LIMIT" ]; then
                    guard_mark_failure "${guard_uplink%% *}" "$guard_probe_code"
                fi
                ;;
        esac

        sleep "$(guard_next_gap)"
    done
}

# =====================================================================
# 角色 gate —— 伪装闸门（fail-closed）
# =====================================================================
# LAN 入口默认丢弃。只有校园口认证许可和本地处理许可同时有效时，
# 才交回系统防火墙。登录/探测走本机 OUTPUT，透明二层 AP 不在此范围。
# arm 供 fw3 和安装脚本使用，只建阻断规则，不签发许可。
# 判定只有 procd 常驻的 run 一个入口；不要再用 cron 并行调判定（两套评估
# 同时改内核状态会互相打架，旧版的 once 每分钟自检已于 2026-12-22 删除）。

GATE_TAG=guardian-gate
GATE_HEARTBEAT=/tmp/guardian-gate.hb
GATE_STATE=/tmp/guardian-gate.state
GATE_LOCK=/tmp/guardian-gate.lock
GATE_FUNC_BODY=/tmp/guardian-gate.func

GATE_PORT=${GUARDIAN_GATE_PORT:-1080}
GATE_INTERVAL=${GUARDIAN_GATE_INTERVAL:-15}
GATE_FUNC_EVERY=${GUARDIAN_GATE_FUNC_EVERY:-300}
GATE_FUNC_URL=${GUARDIAN_GATE_FUNC_URL:-http://ua-check.stagoh.com/}
# UA3F 的 mangle 规则快照。ua3f 只在启动时建一次规则，而 fw3 每次 reload
# 都会整表重写 mangle —— 开机时 "ifup of campus" 触发的那次、以及你手工改
# 任何防火墙规则触发的那次，都会把 UA3F 的链连根拔掉（2026-12-13 实测）。
# 有了快照，闸门可以自己把规则补回去，不用重启 ua3f（那会连带掉认证 4–6 分钟）。
GATE_SNAP=${GUARDIAN_GATE_SNAP:-/etc/ua3f.mangle.snapshot}
GATE_RESTORE_STAMP=/tmp/guardian-gate.restored

gate_verify_proc=0
gate_verify_prerouting=0
gate_verify_output=0
gate_verify_tproxy=0
gate_verify_port=0

gate_log() { # gate_log <level> <event> <message...>
    local gate_log_level=$1 gate_log_event=$2
    shift 2
    net_log "$GATE_TAG" "$gate_log_level" "$gate_log_event" "$*"
}

# 端口是否在 LISTEN。优先 /proc（不起子进程），netstat 兜底。
# /proc/net/tcp 格式：sl local_address rem_address st ...
#   本地端口是十六进制，st 字段 0A = TCP_LISTEN
gate_listen_on_port() {
    local port_hex
    port_hex=$(printf '%04X' "${1:-}" 2>/dev/null)
    [ -n "$port_hex" ] || return 1
    if [ -r /proc/net/tcp ]; then
        if awk -v wanted_port="$port_hex" '
            FNR > 1 { split($2, address_parts, ":"); if (address_parts[2] == wanted_port && $4 == "0A") found = 1 }
            END     { exit !found }
        ' /proc/net/tcp /proc/net/tcp6 2>/dev/null; then
            return 0
        fi
    fi
    [ -n "$(netstat -lnt 2>/dev/null | grep -E "[:.]${1:-}[[:space:]]")" ] && return 0
    return 1
}

# 三重证明的"进程 + 规则 + 端口"。只看表内容，不发包、不改状态。
gate_verify() {
    local mangle_rules
    gate_verify_proc=0
    gate_verify_prerouting=0
    gate_verify_output=0
    gate_verify_tproxy=0
    gate_verify_port=0

    pidof ua3f >/dev/null 2>&1 && gate_verify_proc=1

    mangle_rules=$(iptables -t mangle -S 2>/dev/null)
    # 精确锚定结尾，避免 '-j UA3F_OUTPUT' 被误当成 '-j UA3F'
    printf '%s\n' "$mangle_rules" | grep -q -- '-A PREROUTING .*-j UA3F$'     && gate_verify_prerouting=1
    printf '%s\n' "$mangle_rules" | grep -q -- '-A OUTPUT .*-j UA3F_OUTPUT$' && gate_verify_output=1
    # TPROXY 目的端口必须与 ua3f 监听一致，否则"规则在、但送错了地方"
    printf '%s\n' "$mangle_rules" | grep -q -- "--on-port $GATE_PORT"        && gate_verify_tproxy=1

    gate_listen_on_port "$GATE_PORT" && gate_verify_port=1

    [ "$gate_verify_proc$gate_verify_prerouting$gate_verify_output$gate_verify_tproxy$gate_verify_port" = "11111" ]
}

gate_why() {
    local reason_text=""
    [ "$gate_verify_proc" = 1 ]       || reason_text="$reason_text ua3f进程不在"
    [ "$gate_verify_prerouting" = 1 ] || reason_text="$reason_text PREROUTING无UA3F跳转"
    [ "$gate_verify_output" = 1 ]     || reason_text="$reason_text OUTPUT无UA3F_OUTPUT跳转"
    [ "$gate_verify_tproxy" = 1 ]     || reason_text="$reason_text 无--on-port $GATE_PORT的TPROXY规则"
    [ "$gate_verify_port" = 1 ]       || reason_text="$reason_text $GATE_PORT端口未监听"
    [ -n "$reason_text" ] || reason_text="全部通过（五条均成立）"
    printf '%s' "${reason_text# }"
}

# 功能自检（可选，默认关闭）
# 为什么默认关：它依赖一个外网回显服务，文案一变就会被判成"伪装失效"，
# 进而关闸断网。规则+进程+端口已回答"内核会不会把 LAN 的包送进 ua3f"，
# 而"送进去之后有没有改写"只能靠抓包，靠外网回显不可靠。
# 想在"规则全过但怀疑改写没生效"时兜底：GUARDIAN_GATE_FUNC=1 再重启本服务。
gate_func_check() {   # 0=通过 1=确认失败 2=无法判定（不参与判定）
    local func_status
    func_status=$(curl -s -m 8 -o "$GATE_FUNC_BODY" -w '%{http_code}' "$GATE_FUNC_URL" 2>/dev/null)
    [ "$func_status" = "204" ] || return 2
    [ -s "$GATE_FUNC_BODY" ] || return 2
    grep -qiE 'ua3f|fff' "$GATE_FUNC_BODY" 2>/dev/null && return 0
    return 1
}

# ---- UA3F 规则快照 / 恢复 ----------------------------------------------
# 只在"证明通过"时存：那份规则是 ua3f 自己写进去并且确实能用的。
# 存的是可回放的原始 `iptables -S` 行，恢复时逐条重放（不依赖 iptables-restore
# 的 --noflush 语义，各版本行为不一致）。
gate_snapshot_take() {
    {
        iptables -t mangle -S UA3F 2>/dev/null
        iptables -t mangle -S UA3F_OUTPUT 2>/dev/null
        iptables -t mangle -S PREROUTING 2>/dev/null | grep -e '-j UA3F$'
        iptables -t mangle -S OUTPUT 2>/dev/null | grep -e '-j UA3F_OUTPUT$'
    } > "$GATE_SNAP.tmp" 2>/dev/null && mv "$GATE_SNAP.tmp" "$GATE_SNAP" 2>/dev/null
}

# 60 秒内只尝试一次：如果恢复完仍然不达标（例如 ua3f 改了端口、快照过期），
# 不能每 15 秒往里灌一遍，否则规则会越堆越多。
gate_restore_guard_ok() {
    local now_epoch last_restore_epoch
    now_epoch=$(date +%s)
    last_restore_epoch=$(cat "$GATE_RESTORE_STAMP" 2>/dev/null)
    case "$last_restore_epoch" in ''|*[!0-9]*) last_restore_epoch=0 ;; esac
    [ $((now_epoch - last_restore_epoch)) -lt 60 ] && return 1
    printf '%s\n' "$now_epoch" > "$GATE_RESTORE_STAMP" 2>/dev/null
    return 0
}

# 进程已经活了多久（秒，内核 uptime 口径，不受 NTP 步进影响）
gate_proc_age() {
    local start_ticks uptime_seconds
    [ -n "${1:-}" ] && [ -r "/proc/$1/stat" ] || return 1
    start_ticks=$(cut -d' ' -f22 "/proc/$1/stat" 2>/dev/null)
    uptime_seconds=$(net_uptime_seconds)
    case "$start_ticks" in ''|*[!0-9]*) return 1 ;; esac
    echo $(( uptime_seconds - start_ticks / 100 ))
}

gate_snapshot_restore() {
    local jump_rule snapshot_line
    [ -s "$GATE_SNAP" ] || return 1
    # ipset 必须先存在，否则 match-set 规则灌不进去，只会留下一半的链
    ipset list -n 2>/dev/null | grep -qx UA3F_LAN || return 1
    ipset list -n 2>/dev/null | grep -qx UA3F_SKIP_IPSET || return 1
    # 回放前先清空两条链：旧实现只追加不清空，每恢复一次就多出一份重复规则。
    iptables -t mangle -F UA3F 2>/dev/null
    iptables -t mangle -F UA3F_OUTPUT 2>/dev/null
    # 去重 PREROUTING / OUTPUT 的跳转：先删掉所有 -j UA3F / -j UA3F_OUTPUT 的规则，
    # 再由快照补一条。快照里这两行没有引号、字段固定，按读出的字段逐个删。
    iptables -t mangle -S PREROUTING 2>/dev/null |
        sed -n 's/^-A PREROUTING \(.*-j UA3F\)$/\1/p' |
        while IFS= read -r jump_rule; do
            [ -n "$jump_rule" ] && iptables -t mangle -D PREROUTING $jump_rule 2>/dev/null
        done
    iptables -t mangle -S OUTPUT 2>/dev/null |
        sed -n 's/^-A OUTPUT \(.*-j UA3F_OUTPUT\)$/\1/p' |
        while IFS= read -r jump_rule; do
            [ -n "$jump_rule" ] && iptables -t mangle -D OUTPUT $jump_rule 2>/dev/null
        done
    while IFS= read -r snapshot_line; do
        case "$snapshot_line" in
        '-N '*) iptables -t mangle -N "${snapshot_line#-N }" 2>/dev/null ;;
        '-A '*) iptables -t mangle $snapshot_line 2>/dev/null ;;
        esac
    done < "$GATE_SNAP"
    return 0
}

gate_is_open() {
    lg_check && lg_authorized && ipset test "$LG_READY" "$LG_IP" >/dev/null 2>&1
}

gate_report_state() {   # $1=open|closed|error  $2=reason
    {
        printf 'gate=%s proc=%s pre=%s out=%s tproxy=%s port=%s wan=%s\n' \
            "$1" "$gate_verify_proc" "$gate_verify_prerouting" "$gate_verify_output" \
            "$gate_verify_tproxy" "$gate_verify_port" "$(lg_device campus)"
        printf '%s\n' "$2"
    } > "$GATE_STATE" 2>/dev/null
}

gate_reason_of() { sed -n '2p' "$GATE_STATE" 2>/dev/null; }

# 一轮判定 + 落闸；回显 1=开 0=关
gate_evaluate() {
    local gate_ok gate_reason ua3f_age
    lg_lan || :
    if ! lg_check && ! lg_arm; then
        lg_revoke || :
        gate_report_state error '无法确认 LAN 阻断规则，请断开校园出口并检查防火墙'
        gate_log err gate.rules_missing "$(gate_reason_of)"
        echo 0
        return
    fi
    if ! lg_authorized; then
        ipset flush "$LG_READY" 2>/dev/null
        if [ -n "$LG_IP" ] && ipset test "$LG_AUTH" "$LG_IP" >/dev/null 2>&1; then
            lg_revoke || :
        fi
        gate_report_state closed '认证未确认或已过期，等待校园口重新验证'
        lg_update_panel
        echo 0
        return
    fi
    ipset flush "$LG_PANEL" 2>/dev/null
    gate_verify

    # ua3f 还活着、但三条链整体消失 = 规则被人冲掉了。
    # 这是唯一值得自动修的情形：修它不需要重启 ua3f，也就不掉认证。
    # 但必须等 ua3f 已经跑了 20 秒以上 —— 刚启动那几秒它正在自己建规则，
    # 这时候补一份旧快照只会灌进重复规则。
    if [ "$gate_verify_proc" = 1 ] && [ "$gate_verify_prerouting" = 0 ] &&
       [ "$gate_verify_output" = 0 ] && [ "$gate_verify_tproxy" = 0 ]; then
        ua3f_age=$(gate_proc_age "$(pidof ua3f 2>/dev/null | awk '{print $1}')")
        if { [ -z "$ua3f_age" ] || [ "$ua3f_age" -ge 20 ]; } &&
           gate_restore_guard_ok && gate_snapshot_restore; then
            gate_log warn gate.mangle_restored "UA3F 的 mangle 链不见了（进程已运行 ${ua3f_age:-?}s）-> 已按 $GATE_SNAP 重放恢复"
            gate_verify
        fi
    fi

    if [ "$gate_verify_proc$gate_verify_prerouting$gate_verify_output$gate_verify_tproxy$gate_verify_port" = "11111" ]; then
        gate_ok=1
        gate_reason="三重证明通过（进程/PREROUTING/OUTPUT/TPROXY/监听）"
        if [ "${1:-0}" = "1" ] && [ "${GUARDIAN_GATE_FUNC:-0}" = "1" ]; then
            gate_func_check
            case $? in
                1) gate_ok=0; gate_reason="功能自检失败：规则全过，但回显不含伪装标识" ;;
                0) gate_reason="三重证明 + 功能自检通过" ;;
                *) gate_reason="三重证明通过（功能自检无法判定，已忽略）" ;;
            esac
        fi
    else
        gate_ok=0
        gate_reason=$(gate_why)
    fi

    if [ "$gate_ok" = 1 ] && lg_authorized &&
       ipset add "$LG_READY" "$LG_NET" timeout 25 -exist && gate_is_open; then
        gate_report_state open "$gate_reason"
        [ -s "$GATE_SNAP" ] || gate_snapshot_take
        echo 1
    else
        ipset flush "$LG_READY" 2>/dev/null
        [ "$gate_ok" != 1 ] || gate_reason='认证或本机处理许可未生效'
        gate_report_state closed "$gate_reason"
        echo 0
    fi
}

gate_main() {
    local lock_pid previous_result last_func_epoch now_epoch run_func_check
    local evaluate_result gate_reason boot_uptime next_interval

    . /usr/libexec/lan-gate.sh || { echo 'guardian-gate: 缺少 /usr/libexec/lan-gate.sh' >&2; exit 1; }

    case "${1:-run}" in
    arm)
        if lg_arm; then
            gate_report_state closed '认证待重新确认，已重建阻断规则'
            exit 0
        fi
        gate_report_state error '无法确认 LAN 阻断规则'
        exit 1
        ;;
    check)
        lg_lan && lg_check
        exit $?
        ;;
    status)
        lg_lan || :
        gate_verify
        printf 'lan: %s  rules: %s  auth: %s\n' "$LG_IF" \
            "$(lg_check && echo ok || echo missing)" \
            "$(lg_authorized && echo online || echo unconfirmed)"
        printf 'probe: proc=%s pre=%s out=%s tproxy=%s port=%s\n' \
            "$gate_verify_proc" "$gate_verify_prerouting" "$gate_verify_output" \
            "$gate_verify_tproxy" "$gate_verify_port"
        printf 'gate:  %s\n' "$(gate_is_open && echo open || echo closed)"
        printf 'last decision: %s\n' "$(gate_reason_of)"
        exit 0
        ;;
    run|"") ;;
    *)
        printf 'usage: %s gate [run|arm|check|status]\n' "$0" >&2
        exit 1
        ;;
    esac

    # ---- 长驻 ----
    # 单实例：锁里记 PID，按"那个 PID 还在不在"判活。
    # 不用"锁目录的年龄"—— procd 被 SIGKILL 之后立刻重启时，年龄还很小，
    # 新实例会误判"另一个实例在跑"然后退出，于是白白空窗 2 分钟。
    if ! mkdir "$GATE_LOCK" 2>/dev/null; then
        lock_pid=$(cat "$GATE_LOCK/pid" 2>/dev/null)
        case "$lock_pid" in ''|*[!0-9]*) lock_pid=0 ;; esac
        if [ "$lock_pid" -gt 0 ] && [ "$lock_pid" != "$$" ] && [ -d "/proc/$lock_pid" ]; then
            gate_log info gate.duplicate_instance "another instance (pid $lock_pid) is running, exit"
            exit 0
        fi
        rm -rf "$GATE_LOCK" 2>/dev/null
        mkdir "$GATE_LOCK" 2>/dev/null
    fi
    echo $$ > "$GATE_LOCK/pid" 2>/dev/null

    # 即使进程被强制结束，内核也会独立回收处理许可。
    trap 'ipset flush "$LG_READY"; ipset flush "$LG_PANEL"; rm -rf "$GATE_LOCK"' EXIT

    previous_result=""
    last_func_epoch=0
    gate_log notice gate.started "started: lan=$(lg_device lan) port=$GATE_PORT interval=${GATE_INTERVAL}s (fail-closed)"

    while :; do
        net_write_heartbeat "$GATE_HEARTBEAT"

        now_epoch=$(date +%s)
        run_func_check=0
        if [ "${GUARDIAN_GATE_FUNC:-0}" = "1" ] &&
           [ $((now_epoch - last_func_epoch)) -ge "$GATE_FUNC_EVERY" ]; then
            run_func_check=1
            last_func_epoch=$now_epoch
        fi

        evaluate_result=$(gate_evaluate "$run_func_check")

        if [ "$evaluate_result" != "$previous_result" ]; then
            gate_reason=$(gate_reason_of)
            if [ "$evaluate_result" = "1" ]; then
                gate_log notice gate.open "GATE OPEN：校园口在线，处理许可有效 -> $gate_reason"
            else
                # 一行一条：原因写在同一行里，状态文件里的换行也压成空格
                gate_log warn gate.closed "GATE CLOSED：$(printf '%s' "$gate_reason" | tr '\n' ' ')（认证与探测走 OUTPUT 不受影响；每 ${GATE_INTERVAL}s 重证一次，恢复后自动开闸）"
            fi
            previous_result=$evaluate_result
        fi

        # 开机快节拍：ua3f 的 mangle 规则是**二进制启动后自己建的**（init 脚本里一条
        # iptables 都没有），所以 S40 的闸门几乎必然先于规则落地，第一次判定一定是"关"。
        # 若照样按 15s 走，开机会白等最多 15 秒才有网。这里只在"仍在开机窗口且闸门还关着"
        # 时用 3s 轮询，一旦开过一次就回到正常节拍（中途掉闸仍按 15s，不刷 iptables）。
        next_interval=$GATE_INTERVAL
        if [ "$evaluate_result" != "1" ]; then
            boot_uptime=$(net_uptime_seconds)
            case "$boot_uptime" in ''|*[!0-9]*) boot_uptime=99999 ;; esac
            [ "$boot_uptime" -lt 180 ] && next_interval=3
        fi
        sleep "$next_interval"
    done
}

# =====================================================================
# 角色 box —— 断网黑匣子（只读取证）
# =====================================================================
# 设计原则：只读、不碰网络配置、不重启任何服务。
#   - 平时不写盘，只在内存里判异常（无心跳、无日报、无开机记录）
#   - 一旦判定断网/服务消失，抓一次现场到 /overlay/guardian-box/last（覆盖式）
#   - 若机器上有 ≥100G 的独立分区，再把这份现场打成高压缩比包追加到那块盘，
#     历史不删；只有该目录超过磁盘容量的 2% 时才删最旧的
#   - 盘在电脑上只挂了子目录时，用 /etc/guardian-box.conf 的 BOX_ARCHIVE_BASE 指过去
#
# /etc/guardian-box.conf 里可写的键（都带角色前缀）：
#   BOX_ARCHIVE_BASE  BOX_INTERVAL  BOX_TAIL_LINES  BOX_WARMUP
#   BOX_SNAP_COOLDOWN  BOX_MIN_DISK_KB  BOX_QUOTA_PCT  BOX_HEAL_FLAG
#
# 优雅拉起（默认关闭，需显式开启）：
#   touch /etc/guardian-box.heal   -> ua3f 进程消失时自动重启它
#   rm /etc/guardian-box.heal      -> 回到纯观察

BOX_DIR=/overlay/guardian-box
BOX_LAST=$BOX_DIR/last
# campus-drcom 在认证失败时把门户原始应答留在这里（body/headers/meta），
# 它不在 BOX_LAST 里，所以不会被下一次 snapshot 的 rm -rf 抹掉。
BOX_AUTH_DIR=$BOX_DIR/auth
BOX_AUTH_DIR_TMP=/tmp/guardian-box-auth
BOX_INTERVAL=60
BOX_TAIL_LINES=3000
BOX_WARMUP=180
BOX_SNAP_COOLDOWN=600
BOX_HEAL_FLAG=/etc/guardian-box.heal
BOX_HEARTBEAT=/tmp/guardian-box.hb
BOX_ARCHIVE_DIR_NAME=guardian-box

# 大盘判定：容量 ≥ 100G（单位 KB），配额 = 该盘容量的 2%
BOX_MIN_DISK_KB=$((100 * 1024 * 1024))
BOX_QUOTA_PCT=2

# 归档根目录：留空 = 自动挑 ≥100G 的分区根；
# 若这块盘在电脑上只挂了某个子目录（如 sshfs 挂 /mnt/disk/share），
# 就在 /etc/guardian-box.conf 里写 ARCHIVE_BASE=/mnt/disk/share，日志才看得见。
BOX_ARCHIVE_BASE=""

box_log() { # box_log <level> <event> <message...>
    local box_log_level=$1 box_log_event=$2
    shift 2
    net_log guardian-box "$box_log_level" "$box_log_event" "$*"
}

# 已留档的认证失败现场份数（两个目录都算）
box_auth_count() {
    local evidence_count=0 auth_source_dir
    for auth_source_dir in "$BOX_AUTH_DIR" "$BOX_AUTH_DIR_TMP"; do
        [ -d "$auth_source_dir" ] || continue
        evidence_count=$((evidence_count + $(ls -1 "$auth_source_dir"/auth-*.meta 2>/dev/null | wc -l)))
    done
    echo "$evidence_count"
}

# ---------------- 大盘探测 ----------------
# 输出：<挂载点> <总KB> <可用KB>；没有则空
box_big_disk() {
    df -P -k 2>/dev/null | awk -v min_kb="$BOX_MIN_DISK_KB" '
        NR > 1 && $1 ~ /^\/dev\// && $2 + 0 >= min_kb {
            mount_point = $6
            if (mount_point == "/" || mount_point == "/rom" || mount_point == "/overlay" ||
                mount_point == "/tmp" || mount_point == "/boot") next
            if (mount_point ~ /^\/(proc|sys|dev)/) next
            print $6, $2, $4
        }' | sort -k3 -nr | head -1
}

# 归档目标：优先用 ARCHIVE_BASE，否则自动挑大盘。输出：<目录> <该文件系统总KB> <可用KB>
box_archive_target() {
    local base_mountpoint root_mountpoint
    if [ -n "$BOX_ARCHIVE_BASE" ]; then
        [ -d "$BOX_ARCHIVE_BASE" ] || mkdir -p "$BOX_ARCHIVE_BASE" 2>/dev/null
        if [ -d "$BOX_ARCHIVE_BASE" ] && [ -w "$BOX_ARCHIVE_BASE" ]; then
            # 盘没挂上时这个路径会退化成 overlay 上的普通目录，归档就悄悄写进闪存了。
            # 用 df 的挂载点识别这种退化——宁可这次不归档，也别默默吃闪存。
            # （这台设备的 busybox 没有 stat，不能比设备号，只能比 mountpoint）
            base_mountpoint=$(df -P "$BOX_ARCHIVE_BASE" 2>/dev/null | awk 'NR==2{print $6}')
            root_mountpoint=$(df -P / 2>/dev/null | awk 'NR==2{print $6}')
            if [ -n "$base_mountpoint" ] && [ "$base_mountpoint" = "$root_mountpoint" ]; then
                box_log warn box.archive_same_fs "ARCHIVE: $BOX_ARCHIVE_BASE 与 / 同文件系统（盘没挂上？），本次不归档"
                return 1
            fi
            set -- $(df -P -k "$BOX_ARCHIVE_BASE" 2>/dev/null | awk 'NR==2{print $2, $4}')
            [ -n "${1:-}" ] && { echo "$BOX_ARCHIVE_BASE $1 $2"; return 0; }
        fi
    fi
    box_big_disk
}

# 归档用压缩器：有 xz 用 xz -9e，有 zstd 用 zstd -19，都没有就 gzip -9
box_comp_cmd() {
    if command -v xz >/dev/null 2>&1; then echo "xz -9e -c|tar.xz"
    elif command -v zstd >/dev/null 2>&1; then echo "zstd -19 -q -c|tar.zst"
    else echo "gzip -9 -c|tar.gz"
    fi
}

# 配额：目录超过大盘容量 BOX_QUOTA_PCT% 就删最旧的归档
box_enforce_quota() {
    local archive_dir=$1 total_kb=$2 keep_name=${3:-}
    local quota_kb used_kb delete_count oldest_name used_before
    quota_kb=$((total_kb * BOX_QUOTA_PCT / 100))
    used_kb=$(du -sk "$archive_dir" 2>/dev/null | awk '{print $1}')
    used_kb=${used_kb:-0}
    [ "$used_kb" -le "$quota_kb" ] && return 0
    box_log notice box.quota_prune "QUOTA: $archive_dir ${used_kb}KB > ${quota_kb}KB, pruning oldest"
    # 这里以前是 `while [ used -gt quota ]` + 静默 `rm -f`：
    # rm 一旦失败（只读挂载、文件被占、盘掉线），used 每轮都不变、old 每轮都是同一个，
    # 就是一个真正的死循环；看门狗 420s 后把它重启，重启后照样卡。
    # 现在两条刹车：每轮必须真的变小，否则退出；再加一个硬上限兜底。
    delete_count=0
    while [ "$used_kb" -gt "$quota_kb" ]; do
        # 最新摘要指向的文件不能删，即使单份归档就超了配额。
        oldest_name=$(ls -1t "$archive_dir" 2>/dev/null | grep "^$BOX_ARCHIVE_DIR_NAME-" | grep -Fvx "$keep_name" | tail -1)
        [ -z "$oldest_name" ] && break
        delete_count=$((delete_count + 1))
        if [ "$delete_count" -gt 200 ]; then
            box_log warn box.quota_stuck "QUOTA: gave up after 200 deletes, ${used_kb}KB still > ${quota_kb}KB"
            break
        fi
        used_before=$used_kb
        rm -f "$archive_dir/$oldest_name" 2>/dev/null || box_log warn box.quota_rm_failed "QUOTA: rm failed: $oldest_name"
        used_kb=$(du -sk "$archive_dir" 2>/dev/null | awk '{print $1}')
        used_kb=${used_kb:-0}
        if [ "$used_kb" -ge "$used_before" ]; then
            box_log warn box.quota_stuck "QUOTA: $oldest_name not removable (${used_before}KB -> ${used_kb}KB), stop pruning"
            break
        fi
    done
}

# 子 shell 内独立清理临时文件，不影响采集循环的变量和信号处理。
box_archive() (
    archive_reason=$1
    set -- $(box_archive_target)
    if [ -z "${1:-}" ]; then
        box_log info box.archive_skipped "ARCHIVE SKIPPED: 没有可用的归档盘（本地那份在 $BOX_LAST，仍然可查）"
        exit 1
    fi
    archive_dir="$1/$BOX_ARCHIVE_DIR_NAME"
    total_kb=$2
    box_archive_failed() {
        box_log warn box.archive_failed "ARCHIVE FAILED ($1): $archive_reason"
        exit 1
    }
    mkdir -p "$archive_dir" && [ -w "$archive_dir" ] || box_archive_failed "目录不可写"
    comp_spec=$(box_comp_cmd) || box_archive_failed "选择压缩器"
    compressor=${comp_spec%|*}
    extension=${comp_spec#*|}
    case "$extension" in
        tar.xz)  unpack_cmd='xz -dc' ;;
        tar.zst) unpack_cmd='zstd -q -dc' ;;
        tar.gz)  unpack_cmd='gunzip -c' ;;
        *) box_archive_failed "未知格式 $extension" ;;
    esac
    stamp_time=$(date +%Y%m%d-%H%M%S) || box_archive_failed "时间戳"
    archive_path="$archive_dir/$BOX_ARCHIVE_DIR_NAME-$stamp_time-$archive_reason.$extension"
    [ ! -e "$archive_path" ] || box_archive_failed "已有同名归档"
    archive_tmp="$archive_dir/.archive.$$"
    summary_path="$archive_dir/.latest.$$"
    raw_tar=$(mktemp "/tmp/$BOX_ARCHIVE_DIR_NAME.XXXXXX") || box_archive_failed "创建临时 tar"
    trap 'rm -f "$raw_tar" "$archive_tmp" "$summary_path"' EXIT
    trap 'exit 1' HUP INT TERM

    # ash 的管道默认只返回最后一个命令的状态，分步执行才能识别 tar 中途失败。
    # /tmp 是内存盘。回读时复用同一文件，避免再占一份 tar 的空间。
    box_scrub_dir "$BOX_LAST" || box_archive_failed "快照脱敏"
    [ -s "$BOX_LAST/meta.txt" ] || box_archive_failed "缺少 meta.txt"
    tar -C "$BOX_LAST" -cf "$raw_tar" . || box_archive_failed "tar"
    digest=$(sha256sum < "$raw_tar") || box_archive_failed "计算校验和"
    $compressor < "$raw_tar" > "$archive_tmp" && [ -s "$archive_tmp" ] || box_archive_failed "压缩 $compressor"
    $unpack_cmd < "$archive_tmp" > "$raw_tar" || box_archive_failed "解压 $extension"
    actual_digest=$(sha256sum < "$raw_tar") && [ "$actual_digest" = "$digest" ] || box_archive_failed "校验和不一致"
    meta_text=$(tar -xOf "$raw_tar" ./meta.txt) && [ -n "$meta_text" ] || box_archive_failed "读取包内 meta.txt"

    # 两个临时文件都准备好以后再发布，任何失败都保留上一份摘要。
    archive_bytes=$(wc -c < "$archive_tmp") || box_archive_failed "读取归档大小"
    archive_name=${archive_path##*/}
    printf 'archive  : %s\nbytes    : %s\nwritten  : %s\n\n%s\n\n%s\n%s\n' \
        "$archive_name" "$archive_bytes" "$(date '+%F %T %Z')" "$meta_text" \
        "解包全部: $unpack_cmd < '$archive_name' | tar -xf -" \
        "只看日志: $unpack_cmd < '$archive_name' | tar -xOf - ./syslog.tail | less" \
        > "$summary_path" || box_archive_failed "写入摘要"
    mv "$archive_tmp" "$archive_path" || box_archive_failed "发布归档"
    [ ! -d "$archive_dir/latest.txt" ] && mv "$summary_path" "$archive_dir/latest.txt" ||
        box_archive_failed "归档已保存为 $archive_name，发布摘要失败"
    box_log info box.archived "ARCHIVED $archive_reason -> $archive_path ($archive_bytes bytes)"
    box_enforce_quota "$archive_dir" "$total_kb" "$archive_name"
)

# ---- 归档前擦除（2026-12-13）-----------------------------------------------
# 归档盘通常是 SMB / SSHFS 共享，写到那儿等于给全内网留一份可读副本。而现场快照里
# 有两类东西不适合出门：门户错误页回显的 passwd 字段，以及登录会话的 JSESSIONID。
# 所以落 BOX_LAST 之前统一擦一遍（只动文本文件），归档时再擦一次兜住旧快照。
box_scrub_dir() {
    local scrub_target=$1 scrub_file
    [ -d "$scrub_target" ] || return 0
    for scrub_file in "$scrub_target"/meta.txt "$scrub_target"/net.txt "$scrub_target"/fw.txt \
                     "$scrub_target"/ubus.txt "$scrub_target"/proc.txt "$scrub_target"/dmesg.txt \
                     "$scrub_target"/syslog.tail "$scrub_target"/auth.tail \
                     "$scrub_target"/auth/*.body "$scrub_target"/auth/*.hdr; do
        [ -s "$scrub_file" ] || continue
        # 账户名与密码统一交给 net_redact_creds；本处只额外擦 JSESSIONID 会话号。
        net_redact_creds "$scrub_file" || return 1
        sed -i -e 's/JSESSIONID[=:][^;"'"'"' ]*/JSESSIONID=***/g' "$scrub_file" 2>/dev/null || return 1
    done
    return 0
}

# ---------------- 现场快照（本地覆盖式）----------------
box_snapshot() {
    local snapshot_reason=$1 snapshot_tmp previous_dir auth_source_dir campus_device
    snapshot_tmp="$BOX_DIR/.tmp.$$"
    rm -rf "$snapshot_tmp"
    mkdir -p "$snapshot_tmp" || return 1

    campus_device=$(net_iface_device campus)
    {
        echo "reason=$snapshot_reason"
        echo "captured=$(date '+%Y-%m-%d %H:%M:%S %Z')"
        echo "uptime=$(net_uptime_seconds)s"
        echo "boot=$(date -d "@$(( $(date +%s) - $(net_uptime_seconds) ))" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
        echo "loadavg=$(cut -d' ' -f1-3 /proc/loadavg)"
        echo "defdev=$(net_default_device) defgw=$(net_default_gateway)"
        echo "l3dev=$campus_device ifip=$(net_iface_ipv4 "$campus_device")"
        echo "guard_state=$(net_guard_mark)"
        echo "ua3f_pid=$(pidof ua3f)"
        echo "conntrack=$(net_conntrack_count)"
        echo "auth_evidence=$(box_auth_count)"
    } > "$snapshot_tmp/meta.txt" 2>&1

    logread 2>/dev/null | tail -n "$BOX_TAIL_LINES" > "$snapshot_tmp/syslog.tail" 2>&1

    {
        echo "### ip route"; ip route show 2>&1
        echo; echo "### ip -4 addr"; ip -4 addr show 2>&1
        echo; echo "### ip neigh"; ip neigh show 2>&1
    } > "$snapshot_tmp/net.txt" 2>&1

    {
        echo "### mangle PREROUTING"; iptables -t mangle -S PREROUTING 2>&1
        echo; echo "### mangle UA3F (counters)"; iptables -t mangle -L UA3F -v -n 2>&1 | head -40
        echo; echo "### filter FORWARD"; iptables -S FORWARD 2>&1 | head -40
        echo; echo "### nat POSTROUTING"; iptables -t nat -S POSTROUTING 2>&1 | head -20
    } > "$snapshot_tmp/fw.txt" 2>&1

    {
        echo "### campus"; ubus call network.interface.campus status 2>&1
        echo; echo "### wan"; ubus call network.interface.wan status 2>&1
    } > "$snapshot_tmp/ubus.txt" 2>&1

    {
        echo "### ps"; ps w 2>&1
        echo; echo "### free"; free 2>&1
        echo; echo "### df"; df -h 2>&1
        echo; echo "### ua3f fds"; ls /proc/"$(pidof ua3f)"/fd 2>/dev/null | wc -l
    } > "$snapshot_tmp/proc.txt" 2>&1

    dmesg 2>/dev/null | tail -n 200 > "$snapshot_tmp/dmesg.txt" 2>&1
    logread 2>/dev/null | grep -E "ua3f|campus-drcom|guardian-guard" | tail -n 200 \
        > "$snapshot_tmp/auth.tail" 2>&1

    # 认证失败现场：campus-drcom 留档的门户原始应答（body + headers + meta）。
    # 没有它就只能看到"http=200 probe=000"，看不到 AC 到底回了什么。
    for auth_source_dir in "$BOX_AUTH_DIR" "$BOX_AUTH_DIR_TMP"; do
        [ -d "$auth_source_dir" ] || continue
        mkdir -p "$snapshot_tmp/auth" 2>/dev/null
        cp "$auth_source_dir"/auth-*.meta "$auth_source_dir"/auth-*.hdr \
           "$auth_source_dir"/auth-*.body "$snapshot_tmp/auth"/ 2>/dev/null
    done
    [ -d "$snapshot_tmp/auth" ] && [ -z "$(ls -A "$snapshot_tmp/auth" 2>/dev/null)" ] &&
        rmdir "$snapshot_tmp/auth" 2>/dev/null

    if [ ! -s "$snapshot_tmp/meta.txt" ] || ! box_scrub_dir "$snapshot_tmp"; then
        rm -rf "$snapshot_tmp"
        box_log err box.snapshot_failed "SNAPSHOT FAILED: 无法生成或脱敏快照"
        return 1
    fi
    # 本地落盘失败时不能把上一次的现场当成这次的归档。
    previous_dir="$BOX_DIR/.prev.$$"
    if [ -d "$BOX_LAST" ] && ! mv "$BOX_LAST" "$previous_dir"; then
        rm -rf "$snapshot_tmp"
        box_log err box.snapshot_failed "SNAPSHOT FAILED: 无法移开旧快照"
        return 1
    fi
    if ! mv "$snapshot_tmp" "$BOX_LAST"; then
        [ ! -d "$previous_dir" ] || mv "$previous_dir" "$BOX_LAST"
        box_log err box.snapshot_failed "SNAPSHOT FAILED: 无法发布快照"
        return 1
    fi
    rm -rf "$previous_dir"
    box_log notice box.snapshot "SNAPSHOT $snapshot_reason -> $BOX_LAST"

    # 大盘存在则追加一份压缩归档（本地那份照样覆盖，不占地方）
    box_archive "$snapshot_reason"
}

# ---------------- 主循环 ----------------
box_run_loop() {
    local warmed_up=0 warmup_waited=0 probe_fail_streak=0
    local previous_guard_marked=0 previous_ua3f_up=1 previous_default_device=""
    local last_snapshot_epoch=0 last_snapshot_reason=""
    local target_line target_total_kb target_free_kb
    local now_epoch system_uptime campus_device campus_gateway default_device
    local ua3f_pid ua3f_state guard_mark probe_code snapshot_reason

    target_line=$(box_archive_target)
    if [ -n "$target_line" ]; then
        set -- $target_line
        target_total_kb=${2:-0}
        target_free_kb=${3:-0}
        box_log notice box.started "started; archive base=$1 ($((target_total_kb / 1024 / 1024))G total, $((target_free_kb / 1024 / 1024))G free)"
    else
        box_log notice box.started "started; no archive target, local overwrite only"
    fi

    while :; do
        now_epoch=$(date +%s)
        # 心跳：每轮无条件刷新，进程看门狗靠它区分"活着"和"活着但卡死"
        net_write_heartbeat "$BOX_HEARTBEAT"
        # 采样前按系统运行时间判定暖机，进程重启不重置，校时也不会让暖机提前结束。
        # 若读不到 uptime，只累计已经完成的 sleep 时间。
        if [ "$warmed_up" -eq 0 ]; then
            system_uptime=$(net_uptime_seconds)
            case "$system_uptime" in ''|*[!0-9]*) system_uptime=$warmup_waited ;; esac
            [ "$system_uptime" -ge "$BOX_WARMUP" ] && warmed_up=1
        fi

        campus_device=$(net_iface_device campus)
        campus_device=${campus_device:-br-campus}
        campus_gateway=$(net_iface_gateway campus)
        default_device=$(net_default_device)
        ua3f_pid=$(pidof ua3f)
        ua3f_state=down
        [ -n "$ua3f_pid" ] && ua3f_state=up
        guard_mark=$(net_guard_mark)

        probe_code=$(net_probe_shared_code "$BOX_PROBE_URLS" 6 35)
        probe_code=${probe_code:-000}

        if [ "$warmed_up" -eq 1 ]; then
            snapshot_reason=""
            case "$probe_code" in
                204|302|200) probe_fail_streak=0 ;;
                *)
                    probe_fail_streak=$((probe_fail_streak + 1))
                    [ "$probe_fail_streak" -ge 2 ] && snapshot_reason="probe-$probe_code"
                    ;;
            esac

            [ "$guard_mark" = degraded ] && [ "$previous_guard_marked" -eq 0 ] && snapshot_reason=degraded-enter
            [ "$ua3f_state" = down ] && [ "$previous_ua3f_up" -eq 1 ] && snapshot_reason=ua3f-down
            [ -n "$default_device" ] && [ -n "$previous_default_device" ] &&
                [ "$default_device" != "$previous_default_device" ] &&
                snapshot_reason="route-shift-$previous_default_device-to-$default_device"

            if [ -n "$snapshot_reason" ]; then
                # 冷却必须是**全局**的，不能按原因分别算：
                # 抖动时 probe-000 和 route-shift-xxx 会交替出现，两条原因不同 ->
                # 按原因冷却等于没有冷却 -> 每 60s 往闪存写一份 840KB 的现场。
                if [ "$last_snapshot_epoch" -gt 0 ] &&
                   [ $((now_epoch - last_snapshot_epoch)) -lt "$BOX_SNAP_COOLDOWN" ]; then
                    :
                else
                    box_snapshot "$snapshot_reason"
                    last_snapshot_epoch=$now_epoch
                    last_snapshot_reason=$snapshot_reason
                fi
            fi

            # 优雅拉起：仅在显式开启且进程确实消失时动作
            if [ "$ua3f_state" = down ] && [ -f "$BOX_HEAL_FLAG" ]; then
                # 拉起动作每轮检查都做；日志按限频只留一行，避免每 60s 刷同一条
                if net_log_gate "/tmp/guardian-box.heal-gate" heal 600; then
                    box_log warn box.heal "HEAL: ua3f down, restarting"
                fi
                /etc/init.d/ua3f restart >/dev/null 2>&1
            fi

            # 暖机后才更新边沿基线，首次采样仍存在的故障不会被开机状态吞掉。
            previous_guard_marked=$([ "$guard_mark" = degraded ] && echo 1 || echo 0)
            previous_ua3f_up=$([ "$ua3f_state" = up ] && echo 1 || echo 0)
            previous_default_device=$default_device
        fi

        if sleep "$BOX_INTERVAL" && [ "$warmed_up" -eq 0 ]; then
            warmup_waited=$((warmup_waited + BOX_INTERVAL))
        fi
    done
}

# ---------------- 报表 ----------------
box_report() {
    local target_line archive_base total_kb avail_kb archive_dir
    echo "=== 上一次错误（本地 /overlay）==="
    if [ -d "$BOX_LAST" ]; then
        cat "$BOX_LAST/meta.txt" 2>/dev/null
        echo
        ls -la "$BOX_LAST"
    else
        echo "没有留存错误（一切正常）"
    fi

    echo
    echo "=== 归档盘 ==="
    target_line=$(box_archive_target)
    if [ -z "$target_line" ]; then
        echo "未发现 ≥100G 分区（也没配 BOX_ARCHIVE_BASE），仅本地覆盖，无归档"
        return
    fi
    set -- $target_line
    archive_base=$1
    total_kb=$2
    avail_kb=$3
    archive_dir="$archive_base/$BOX_ARCHIVE_DIR_NAME"
    [ -n "$BOX_ARCHIVE_BASE" ] && echo "来源: BOX_ARCHIVE_BASE（/etc/guardian-box.conf）"
    echo "盘: $archive_base  容量: $((total_kb / 1024 / 1024))G  可用: $((avail_kb / 1024 / 1024))G"
    echo "配额(${BOX_QUOTA_PCT}%): $((total_kb * BOX_QUOTA_PCT / 100 / 1024))MB"
    if [ -d "$archive_dir" ]; then
        echo "归档数: $(ls -1 "$archive_dir" 2>/dev/null | grep -c "^$BOX_ARCHIVE_DIR_NAME-")  占用: $(du -sh "$archive_dir" 2>/dev/null | awk '{print $1}')"
        ls -lht "$archive_dir" 2>/dev/null | head -8
    else
        echo "归档目录尚未创建"
    fi
}

box_main() {
    # 探测地址来自 UCI（/etc/config/wan-probe）；读不到就用库里的默认值。
    # 这里是"主 备"列表，不是单个 URL —— 主地址没结论时才会用到备地址。
    BOX_PROBE_URLS=$(net_probe_addresses)
    # 可调项来自 /etc/guardian-box.conf（键名带角色前缀，见文件头）。
    [ -f /etc/guardian-box.conf ] && . /etc/guardian-box.conf
    # 升级兼容：旧版 wb-blackbox 的配置键没有角色前缀，这里一次性映射，
    # 避免升级后旧配置静默失效。安装脚本会把键名改过来，这里只兜手动升级。
    if [ -n "${ARCHIVE_BASE:-}${INTERVAL:-}${TAIL_LINES:-}${WARMUP:-}${SNAP_COOLDOWN:-}${MIN_DISK_KB:-}${QUOTA_PCT:-}${HEAL_FLAG:-}" ]; then
        box_log warn box.legacy_config "配置里还有旧键名（wb-blackbox 时代），本次按旧值生效；请改成 BOX_* 或重跑安装脚本"
    fi
    BOX_ARCHIVE_BASE=${BOX_ARCHIVE_BASE:-${ARCHIVE_BASE:-}}
    BOX_INTERVAL=${BOX_INTERVAL:-${INTERVAL:-60}}
    BOX_TAIL_LINES=${BOX_TAIL_LINES:-${TAIL_LINES:-3000}}
    BOX_WARMUP=${BOX_WARMUP:-${WARMUP:-180}}
    BOX_SNAP_COOLDOWN=${BOX_SNAP_COOLDOWN:-${SNAP_COOLDOWN:-600}}
    BOX_MIN_DISK_KB=${BOX_MIN_DISK_KB:-${MIN_DISK_KB:-$((100 * 1024 * 1024))}}
    BOX_QUOTA_PCT=${BOX_QUOTA_PCT:-${QUOTA_PCT:-2}}
    BOX_HEAL_FLAG=${BOX_HEAL_FLAG:-${HEAL_FLAG:-/etc/guardian-box.heal}}
    unset ARCHIVE_BASE INTERVAL TAIL_LINES WARMUP SNAP_COOLDOWN MIN_DISK_KB QUOTA_PCT HEAL_FLAG

    case "${1:-run}" in
        snap)   box_snapshot "${2:-manual}" ;;
        report) box_report ;;
        disk)   box_archive_target ;;
        clear)  rm -rf "$BOX_LAST" "$BOX_DIR"/.tmp.* "$BOX_AUTH_DIR" "$BOX_AUTH_DIR_TMP" 2>/dev/null
                echo "cleared (archives kept)" ;;
        *)      box_run_loop ;;
    esac
}

# =====================================================================
# 角色 check —— 进程看门狗
# =====================================================================
# procd 负责秒级拉起，开机补检和每 5 分钟的 cron 负责查卡死、重试耗尽。
# /etc/guardian-check.conf 每行：服务名 心跳文件 最大年龄秒。留空用默认表。
# -v 记录并执行恢复；--check 只读检查，不写日志、状态或调用恢复命令。

CHECK_TAG=guardian-check
CHECK_RESTART_GAP=600
CHECK_MISS_LIMIT=3
CHECK_CONF="${GUARDIAN_CHECK_CONF:-/etc/guardian-check.conf}"
CHECK_VERBOSE=0
CHECK_READ_ONLY=0
check_uptime=""

CHECK_DEFAULTS='guardian-guard /tmp/guardian-guard.hb 180
diag-log /tmp/diag-log.hb 180
guardian-box /tmp/guardian-box.hb 420
campus-drcom /tmp/campus-drcom.hb 120
guardian-gate /tmp/guardian-gate.hb 180
monitor /tmp/monitor.json 60'

check_say() { # check_say <level> <event> <message...>
    local check_log_level=$1 check_log_event=$2
    shift 2
    [ "$CHECK_READ_ONLY" = 1 ] || net_log "$CHECK_TAG" "$check_log_level" "$check_log_event" "$*"
    [ "$CHECK_VERBOSE" = 0 ] || printf '%s\n' "$*"
}

check_is_number() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac; }

# ubus 无响应或 JSON 损坏时没有足够证据判断进程死亡，留到下一轮。
check_load_service() {
    check_service_json=$(ubus call service list "{\"name\":\"$check_service_name\"}" 2>/dev/null) &&
        [ -n "$check_service_json" ] && jsonfilter -s "$check_service_json" -e '@' >/dev/null 2>&1
}

check_field() {
    jsonfilter -s "$check_service_json" \
        -e "@['$check_service_name'].instances['$1'].$2" 2>/dev/null
}

# 只用 uptime 计算冷却。旧版本 stamp 是 epoch，数值大于 uptime 时自动忽略。
check_recover() {
    local key=$1 action=$2 reason=$3 stamp_file last_uptime return_code
    stamp_file="/tmp/$CHECK_TAG.$key.stamp"
    last_uptime=$(cat "$stamp_file" 2>/dev/null)
    if check_is_number "$last_uptime" && [ "$last_uptime" -le "$check_uptime" ] &&
       [ $((check_uptime - last_uptime)) -lt "$CHECK_RESTART_GAP" ]; then
        check_say info check.cooldown "$key 仍异常（$reason），$((check_uptime - last_uptime))s 前已恢复过，跳过"
        return 0
    fi
    if [ "$CHECK_READ_ONLY" = 1 ]; then
        check_say info check.readonly "$key 需要 $action（$reason），仅检查"
        return 0
    fi
    check_say notice check.recover "$action $key：$reason"
    # jump 用 procd reload 重新提交实例定义，不走会清空闸门状态的 stop_service。
    /etc/init.d/"$check_service_name" "$action" </dev/null >/dev/null 2>&1
    return_code=$?
    if [ "$return_code" -ne 0 ]; then
        check_say err check.recover_failed "$key $action 失败（rc=$return_code），下轮重试"
        return 0
    fi
    if ! check_load_service || [ "$(check_field "$check_instance" running)" != true ]; then
        check_say warn check.recover_unconfirmed "$key 未确认运行，下轮重试"
        return 0
    fi
    printf '%s\n' "$check_uptime" > "$stamp_file"
    rm -f "/tmp/$CHECK_TAG.$key.miss"
}

# epoch 心跳兼容旧进程。记录观察时间，绝不替服务写心跳。
# 同一个样本重复出现时，按单调时间累计年龄，校时最多宽限一轮。
check_heartbeat_age() {
    local heartbeat_value now_epoch age_value sample_file
    local old_uptime old_heartbeat old_age old_now start_ticks elapsed
    if [ "$check_service_name" = monitor ] && [ "${check_heartbeat_file##*/}" = monitor.json ]; then
        heartbeat_value=$(jsonfilter -i "$check_heartbeat_file" -e '@.up' 2>/dev/null)
        # 面板按秒取整，读取快照后再取 uptime，允许不足一秒的取整差。
        now_epoch=$(net_uptime_seconds)
        check_is_number "$heartbeat_value" && check_is_number "$now_epoch" &&
            [ "$heartbeat_value" -le $((now_epoch + 1)) ] || return 1
        age_value=$((now_epoch - heartbeat_value))
        [ "$age_value" -ge 0 ] || age_value=0
        echo "$age_value"
        return 0
    fi
    heartbeat_value=$(cat "$check_heartbeat_file" 2>/dev/null)
    check_is_number "$heartbeat_value" && [ "$heartbeat_value" -gt 0 ] || return 1
    now_epoch=$(date +%s)
    age_value=$((now_epoch - heartbeat_value))
    sample_file="/tmp/$CHECK_TAG.$check_service_name.sample"
    if [ -s "$sample_file" ] &&
       read -r old_uptime old_heartbeat old_age old_now < "$sample_file" &&
       check_is_number "$old_uptime" && check_is_number "$old_age" &&
       check_is_number "$old_now" && [ "$check_uptime" -ge "$old_uptime" ]; then
        elapsed=$((check_uptime - old_uptime))
        if [ "$old_heartbeat" = "$heartbeat_value" ]; then
            age_value=$((old_age + elapsed))
        elif [ $((now_epoch - old_now - elapsed)) -gt 5 ] && [ "$age_value" -gt "$check_max_age" ]; then
            age_value=0
        fi
    fi
    # 首轮校时或进程刚重启，旧心跳可能早于该 PID 出生时间。
    # 进程本身已经活过阈值时，不能仅因它还年轻就掩盖真实卡死。
    if [ "$age_value" -gt "$check_max_age" ] && check_is_number "$check_pid" &&
       [ -r "/proc/$check_pid/stat" ]; then
        start_ticks=$(awk '{sub(/^.*\) /, ""); print $20}' "/proc/$check_pid/stat" 2>/dev/null)
        if check_is_number "$start_ticks" &&
           [ $((check_uptime - start_ticks / 100)) -le "$check_max_age" ]; then
            age_value=0
        fi
    fi
    [ "$age_value" -ge 0 ] || age_value=0
    [ "$CHECK_READ_ONLY" = 1 ] ||
        printf '%s %s %s %s\n' "$check_uptime" "$heartbeat_value" "$age_value" "$now_epoch" > "$sample_file"
    echo "$age_value"
}

check_one() {
    local check_service_name=$1 check_heartbeat_file=$2 check_max_age=$3
    local check_instance=instance1 check_service_json check_pid
    local running_flag age_value miss_file miss_count enabled_value
    case "$check_service_name" in ''|*[!a-zA-Z0-9_.-]*) return 0 ;; esac
    check_is_number "$check_max_age" || { check_say warn check.bad_config "$check_service_name 心跳阈值无效"; return 0; }
    ls /etc/rc.d/S[0-9][0-9]"$check_service_name" >/dev/null 2>&1 || return 0
    case "$check_service_name" in
        campus-drcom)
            enabled_value=$(uci -q get campus-drcom.main.enabled 2>/dev/null)
            if [ -n "$enabled_value" ] && ! net_enabled "$enabled_value"; then
                return 0
            fi ;;
        monitor) [ ! -e /tmp/monitor-stopped ] || return 0 ;;
    esac
    check_load_service || { check_say warn check.no_ubus "$check_service_name 无法读取 procd 状态，跳过"; return 0; }
    running_flag=$(check_field "$check_instance" running)
    if [ -z "$running_flag" ]; then
        check_instance=main
        running_flag=$(check_field "$check_instance" running)
    fi
    if [ "$running_flag" != true ]; then
        # 服务完全未注册时，重启后 procd 会重新分配默认的 instance1。
        [ -n "$running_flag" ] || check_instance=instance1
        check_recover "$check_service_name" restart '主进程不在'
        return 0
    fi
    check_pid=$(check_field "$check_instance" pid)
    miss_file="/tmp/$CHECK_TAG.$check_service_name.miss"
    if age_value=$(check_heartbeat_age); then
        [ "$CHECK_READ_ONLY" = 1 ] || rm -f "$miss_file"
        if [ "$age_value" -gt "$check_max_age" ]; then
            check_recover "$check_service_name" restart "心跳 ${age_value}s 超过 ${check_max_age}s"
            return 0
        fi
        [ "$CHECK_VERBOSE" = 0 ] || check_say debug check.ok "$check_service_name 主进程运行中，心跳 ${age_value}s"
    else
        miss_count=$(cat "$miss_file" 2>/dev/null)
        check_is_number "$miss_count" || miss_count=0
        miss_count=$((miss_count + 1))
        [ "$CHECK_READ_ONLY" = 1 ] || printf '%s\n' "$miss_count" > "$miss_file"
        if [ "$miss_count" -ge "$CHECK_MISS_LIMIT" ]; then
            check_recover "$check_service_name" restart "连续 $miss_count 轮无有效心跳"
            return 0
        fi
        [ "$CHECK_VERBOSE" = 0 ] || check_say debug check.partial_heartbeat "$check_service_name 无有效心跳（$miss_count/$CHECK_MISS_LIMIT）"
    fi
    # 仅新版注册的可选跳转实例需要兜底。未装面板、LAN 尚未就绪时没有 jump。
    if [ "$check_service_name" = guardian-gate ] && [ "$(check_field jump running)" = false ] &&
       [ ! -e /tmp/monitor-stopped ] && [ -s /www/monitor/index.html ] &&
       [ -x /www/cgi-bin/monitor ] && [ -x /usr/libexec/monitor-jump/jump ]; then
        check_instance=jump
        check_recover "$check_service_name.jump" reload '跳转进程不在'
    fi
}

check_run_list() {
    local service_name heartbeat_file max_age rest
    while read -r service_name heartbeat_file max_age rest; do
        case "$service_name" in ''|\#*) continue ;; esac
        check_one "$service_name" "$heartbeat_file" "${max_age:-300}"
    done
}

check_main() {
    case "${1:-}" in
        --check) CHECK_READ_ONLY=1; CHECK_VERBOSE=1 ;;
        -v) CHECK_VERBOSE=1 ;;
        '') ;;
        *) echo 'usage: net-guardian.sh check [-v|--check]' >&2; exit 2 ;;
    esac
    check_uptime=$(net_uptime_seconds)
    check_is_number "$check_uptime" && command -v jsonfilter >/dev/null 2>&1 ||
        { check_say err check.missing_tools '缺少 uptime 或 jsonfilter，本轮跳过'; exit 1; }
    if [ -s "$CHECK_CONF" ]; then
        check_run_list < "$CHECK_CONF"
    else
        printf '%s\n' "$CHECK_DEFAULTS" | check_run_list
    fi
    exit 0
}

# =====================================================================
# 入口
# =====================================================================
case "$ROLE" in
    guard) guard_main ;;
    gate)  gate_main "$@" ;;
    box)   box_main "$@" ;;
    check) check_main "$@" ;;
esac
