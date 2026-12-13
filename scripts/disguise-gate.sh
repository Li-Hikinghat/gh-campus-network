#!/bin/sh
# disguise-gate.sh — 伪装闸门（fail-closed）
#
# 要防的到底是什么
# ----------------
# UA3F 失效时有两种互斥的坏结局，只有一种是致命的：
#
#   A) TPROXY 规则还在、进程没了
#      -> 包被转到没人监听的 :1080，连接直接黑洞化。
#         难看，但**不漏**：校园口看不到任何原始包。
#
#   B) TPROXY 规则不在了（开机比 ua3f 早、ua3f 重启窗口、mangle 被 flush）
#      -> LAN 的原始 TCP 直接出校园口。
#         同一个 IP 上同时出现 Windows / Linux / 手机 多种指纹 = 多设备，
#         校园网关据此封号 5 分钟。**这才是要防的那一个。**
#
# 所以本脚本不去"猜"UA3F 好不好，而是去"证"：
#   进程在 + mangle 三条关键规则在 + :1080 在 LISTEN  = 证明成立 -> 开闸
#   任何一条证不出来                                  = 关闸
#
# 关闸 = FORWARD 上的独立链 DISGUISE_GATE 落一条 DROP，LAN -> 校园 的转发全丢。
# 代价是内网断网，收益是**绝不外泄原始指纹**。这是有意的取舍：封号只能干等，
# 断网自己看得见、也能立刻登路由器查。而且 campus-guard / campus-drcom 走
# OUTPUT，闸门关着**不会**把探测和认证一起弄挂。
#
# 极性：链底恒为 DROP，健康时才在链首插 ACCEPT。
# 于是 firewall reload（链被重建、ACCEPT 丢失）之后的窗口是 fail-closed，
# 而不是 fail-open —— 少漏一个包，就少一次封号。
#
# 明确不做的两件事（都是刻意的）：
#   1. 不自动重启 ua3f。`/etc/init.d/ua3f restart` 会连带掉认证 4–6 分钟（实测），
#      为了修"规则丢了"而制造一次真实掉线，不划算。闸门只负责不漏，修复交给人。
#   2. 不管透明 AP。ra0 二层桥进 br-campus（bridge-nf-call-iptables=0），
#      那里的客户端不经过本机路由路径，按 README §3 的设计"各自认证、
#      不受 UA3F 保护"。本闸门覆盖的是 br-lan 的路由客户端。
#
# 用法：
#   sh /usr/libexec/disguise-gate.sh run     长驻（procd 拉起）
#   sh /usr/libexec/disguise-gate.sh once    判一轮并按结果落闸（fw3 include 用）
#   sh /usr/libexec/disguise-gate.sh status  打印当前判定细节

NAME=disguise-gate
TAG=disguise-gate
# 链名/钩子都可用环境变量覆盖：只为"在真机上安全地验证关闸/开闸"，
# 用不存在的 LAN_IF（如 br-test）跑一遍，钩子永不命中真实流量。
CHAIN=${DISGUISE_GATE_CHAIN:-DISGUISE_GATE}
CHAIN6=${DISGUISE_GATE_CHAIN6:-${CHAIN}6}
HB=/tmp/disguise-gate.hb
STATE=/tmp/disguise-gate.state
LOCK=/tmp/disguise-gate.lock

LAN_IF=${DISGUISE_GATE_LAN_IF:-br-lan}
WAN_IF=${DISGUISE_GATE_WAN_IF:-br-campus}
PORT=${DISGUISE_GATE_PORT:-1080}
INTERVAL=${DISGUISE_GATE_INTERVAL:-15}
FUNC_EVERY=${DISGUISE_GATE_FUNC_EVERY:-300}
FUNC_URL=${DISGUISE_GATE_FUNC_URL:-http://ua-check.stagoh.com/}
# UA3F 的 mangle 规则快照。ua3f 只在启动时建一次规则，而 fw3 每次 reload
# 都会整表重写 mangle —— 开机时 "ifup of campus" 触发的那次、以及你手工改
# 任何防火墙规则触发的那次，都会把 UA3F 的链连根拔掉（2026-12-13 实测）。
# 有了快照，闸门可以自己把规则补回去，不用重启 ua3f（那会连带掉认证 4–6 分钟）。
SNAP=${DISGUISE_GATE_SNAP:-/etc/ua3f.mangle.snapshot}
RESTORE_STAMP=/tmp/disguise-gate.restored

V_PROC=0; V_PRE=0; V_OUT=0; V_TP=0; V_PORT=0

beat() { date +%s > "$HB" 2>/dev/null; }
log()  { logger -t "$TAG" "$*"; }

# 端口是否在 LISTEN。优先 /proc（不起子进程），netstat 兜底。
# /proc/net/tcp 格式：sl local_address rem_address st ...
#   本地端口是十六进制，st 字段 0A = TCP_LISTEN
listen_on_port() {
    _p=$(printf '%04X' "$1" 2>/dev/null)
    [ -n "$_p" ] || return 1
    if [ -r /proc/net/tcp ]; then
        if awk -v p="$_p" '
            FNR > 1 { split($2, a, ":"); if (a[2] == p && $4 == "0A") f = 1 }
            END     { exit !f }
        ' /proc/net/tcp /proc/net/tcp6 2>/dev/null; then
            return 0
        fi
    fi
    [ -n "$(netstat -lnt 2>/dev/null | grep -E "[:.]$1[[:space:]]")" ] && return 0
    return 1
}

# 三重证明的"进程 + 规则 + 端口"。只看表内容，不发包、不改状态。
verify() {
    V_PROC=0; V_PRE=0; V_OUT=0; V_TP=0; V_PORT=0

    pidof ua3f >/dev/null 2>&1 && V_PROC=1

    _m=$(iptables -t mangle -S 2>/dev/null)
    # 精确锚定结尾，避免 '-j UA3F_OUTPUT' 被误当成 '-j UA3F'
    printf '%s\n' "$_m" | grep -q -- '-A PREROUTING .*-j UA3F$'     && V_PRE=1
    printf '%s\n' "$_m" | grep -q -- '-A OUTPUT .*-j UA3F_OUTPUT$' && V_OUT=1
    # TPROXY 目的端口必须与 ua3f 监听一致，否则"规则在、但送错了地方"
    printf '%s\n' "$_m" | grep -q -- "--on-port $PORT"             && V_TP=1

    listen_on_port "$PORT" && V_PORT=1

    [ "$V_PROC$V_PRE$V_OUT$V_TP$V_PORT" = "11111" ]
}

why() {
    _r=""
    [ "$V_PROC" = 1 ] || _r="$_r ua3f进程不在"
    [ "$V_PRE"  = 1 ] || _r="$_r PREROUTING无UA3F跳转"
    [ "$V_OUT"  = 1 ] || _r="$_r OUTPUT无UA3F_OUTPUT跳转"
    [ "$V_TP"   = 1 ] || _r="$_r 无--on-port $PORT的TPROXY规则"
    [ "$V_PORT" = 1 ] || _r="$_r $PORT端口未监听"
    [ -n "$_r" ] || _r="全部通过（五条均成立）"
    printf '%s' "${_r# }"
}

# 功能自检（可选，默认关闭）
# 为什么默认关：它依赖一个外网回显服务，文案一变就会被判成"伪装失效"，
# 进而关闸断网。规则+进程+端口已回答"内核会不会把 LAN 的包送进 ua3f"，
# 而"送进去之后有没有改写"只能靠抓包，靠外网回显不可靠。
# 想在"规则全过但怀疑改写没生效"时兜底：DISGUISE_GATE_FUNC=1 再重启本服务。
func_check() {   # 0=通过 1=确认失败 2=无法判定（不参与判定）
    _c=$(curl -s -m 8 -o /tmp/$NAME.func -w '%{http_code}' "$FUNC_URL" 2>/dev/null)
    [ "$_c" = "204" ] || return 2
    [ -s /tmp/$NAME.func ] || return 2
    grep -qiE 'ua3f|fff' /tmp/$NAME.func 2>/dev/null && return 0
    return 1
}

# 校园口的 L3 设备名：桥接模式是 br-campus，未桥接时是 eth0.2。
# 写死一个名字会在换桥之后静默失效（-o 不匹配 = 闸门形同不存在），
# 所以每轮跟 netifd 的实际值走 —— 与 campus-guard / campus-drcom 同一个做法。
l3dev() {
    ubus call network.interface.campus status 2>/dev/null \
        | sed -n 's/.*"l3_device": "\([^"]*\)".*/\1/p' | head -1
}

# ---- UA3F 规则快照 / 恢复 ----------------------------------------------
# 只在"证明通过"时存：那份规则是 ua3f 自己写进去并且确实能用的。
# 存的是可回放的原始 `iptables -S` 行，恢复时逐条重放（不依赖 iptables-restore
# 的 --noflush 语义，各版本行为不一致）。
snapshot_take() {
    {
        iptables -t mangle -S UA3F 2>/dev/null
        iptables -t mangle -S UA3F_OUTPUT 2>/dev/null
        iptables -t mangle -S PREROUTING 2>/dev/null | grep -e '-j UA3F$'
        iptables -t mangle -S OUTPUT 2>/dev/null | grep -e '-j UA3F_OUTPUT$'
    } > "$SNAP.tmp" 2>/dev/null && mv "$SNAP.tmp" "$SNAP" 2>/dev/null
}

# 60 秒内只尝试一次：如果恢复完仍然不达标（例如 ua3f 改了端口、快照过期），
# 不能每 15 秒往里灌一遍，否则规则会越堆越多。
restore_guard_ok() {
    _n=$(date +%s)
    _l=$(cat "$RESTORE_STAMP" 2>/dev/null)
    case "$_l" in ''|*[!0-9]*) _l=0 ;; esac
    [ $((_n - _l)) -lt 60 ] && return 1
    printf '%s\n' "$_n" > "$RESTORE_STAMP" 2>/dev/null
    return 0
}

# 进程已经活了多久（秒，内核 uptime 口径，不受 NTP 步进影响）
proc_age() {
    [ -n "$1" ] && [ -r "/proc/$1/stat" ] || return 1
    _s=$(cut -d' ' -f22 "/proc/$1/stat" 2>/dev/null)
    _u=$(cut -d. -f1 /proc/uptime 2>/dev/null)
    case "$_s" in ''|*[!0-9]*) return 1 ;; esac
    echo $(( _u - _s / 100 ))
}

snapshot_restore() {
    [ -s "$SNAP" ] || return 1
    # ipset 必须先存在，否则 match-set 规则灌不进去，只会留下一半的链
    ipset list -n 2>/dev/null | grep -qx UA3F_LAN || return 1
    ipset list -n 2>/dev/null | grep -qx UA3F_SKIP_IPSET || return 1
    while IFS= read -r _l; do
        case "$_l" in
        '-N '*) iptables -t mangle -N "${_l#-N }" 2>/dev/null ;;
        '-A '*) iptables -t mangle $_l 2>/dev/null ;;
        esac
    done < "$SNAP"
    return 0
}

chain_ensure() {    if ! iptables -n -L "$CHAIN" >/dev/null 2>&1; then
        iptables -N "$CHAIN" 2>/dev/null
        iptables -A "$CHAIN" -j DROP 2>/dev/null
    fi
    iptables -n -L "$CHAIN" >/dev/null 2>&1 || return 1

    # 链底必须是 DROP
    iptables -C "$CHAIN" -j DROP 2>/dev/null || iptables -A "$CHAIN" -j DROP 2>/dev/null

    WAN_IF_NOW=$(l3dev)
    [ -n "$WAN_IF_NOW" ] || WAN_IF_NOW=$WAN_IF

    # 清掉指向旧设备的残留 hook：换桥/换口之后老规则不再命中，但会越积越多，
    # 而且下次 `iptables -S` 排障时会让人以为闸门挂在两个出口上。
    for _d in $(iptables -S FORWARD 2>/dev/null \
            | sed -n "s/^-A FORWARD -i $LAN_IF -o \([^ ]*\) -j $CHAIN\$/\1/p"); do
        [ "$_d" = "$WAN_IF_NOW" ] || \
            iptables -D FORWARD -i "$LAN_IF" -o "$_d" -j "$CHAIN" 2>/dev/null
    done

    # 挂到 FORWARD 最前面：必须早于 optun 的双向 ACCEPT 与 fw3 的 zone 规则
    iptables -C FORWARD -i "$LAN_IF" -o "$WAN_IF_NOW" -j "$CHAIN" 2>/dev/null || \
        iptables -I FORWARD 1 -i "$LAN_IF" -o "$WAN_IF_NOW" -j "$CHAIN" 2>/dev/null

    # IPv6 镜像：当前校区口无 IPv6 L3，平时不命中；
    # 哪天校园口下发 IPv6，它保证闸门同样 fail-closed。
    if command -v ip6tables >/dev/null 2>&1; then
        ip6tables -n -L "$CHAIN6" >/dev/null 2>&1 || {
            ip6tables -N "$CHAIN6" 2>/dev/null
            ip6tables -A "$CHAIN6" -j DROP 2>/dev/null
        }
        ip6tables -C "$CHAIN6" -j DROP 2>/dev/null || ip6tables -A "$CHAIN6" -j DROP 2>/dev/null
        ip6tables -C FORWARD -i "$LAN_IF" -o "$WAN_IF_NOW" -j "$CHAIN6" 2>/dev/null || \
            ip6tables -I FORWARD 1 -i "$LAN_IF" -o "$WAN_IF_NOW" -j "$CHAIN6" 2>/dev/null
    fi
    return 0
}

gate_set() {
    case "$1" in
    open)
        iptables -C "$CHAIN" -j ACCEPT 2>/dev/null || \
            iptables -I "$CHAIN" 1 -j ACCEPT 2>/dev/null
        if command -v ip6tables >/dev/null 2>&1; then
            ip6tables -C "$CHAIN6" -j ACCEPT 2>/dev/null || \
                ip6tables -I "$CHAIN6" 1 -j ACCEPT 2>/dev/null
        fi
        ;;
    closed)
        while iptables -C "$CHAIN" -j ACCEPT 2>/dev/null; do
            iptables -D "$CHAIN" -j ACCEPT 2>/dev/null || break
        done
        if command -v ip6tables >/dev/null 2>&1; then
            while ip6tables -C "$CHAIN6" -j ACCEPT 2>/dev/null; do
                ip6tables -D "$CHAIN6" -j ACCEPT 2>/dev/null || break
            done
        fi
        ;;
    esac
}

gate_is_open() { iptables -C "$CHAIN" -j ACCEPT 2>/dev/null; }

report_state() {   # $1=open|closed  $2=reason
    {
        printf 'gate=%s proc=%s pre=%s out=%s tproxy=%s port=%s wan=%s\n' \
            "$1" "$V_PROC" "$V_PRE" "$V_OUT" "$V_TP" "$V_PORT" "${WAN_IF_NOW:-$WAN_IF}"
        printf '%s\n' "$2"
    } > "$STATE" 2>/dev/null
}

reason_of() { sed -n '2p' "$STATE" 2>/dev/null; }

# 一轮判定 + 落闸；回显 1=开 0=关
evaluate() {
    if ! chain_ensure; then
        {
            printf 'gate=closed chain=missing\n'
            printf 'DISGUISE_GATE 链建不出来（iptables 不可用？）——此时无闸可落，尽快人工处理\n'
        } > "$STATE" 2>/dev/null
        echo 0
        return
    fi
    verify

    # ua3f 还活着、但三条链整体消失 = 规则被人冲掉了。
    # 这是唯一值得自动修的情形：修它不需要重启 ua3f，也就不掉认证。
    # 但必须等 ua3f 已经跑了 20 秒以上 —— 刚启动那几秒它正在自己建规则，
    # 这时候补一份旧快照只会灌进重复规则。
    if [ "$V_PROC" = 1 ] && [ "$V_PRE" = 0 ] && [ "$V_OUT" = 0 ] && [ "$V_TP" = 0 ]; then
        _pa=$(proc_age "$(pidof ua3f 2>/dev/null | awk '{print $1}')")
        if { [ -z "$_pa" ] || [ "$_pa" -ge 20 ]; } && restore_guard_ok && snapshot_restore; then
            log "UA3F 的 mangle 链不见了（进程已运行 ${_pa:-?}s）-> 已按 $SNAP 重放恢复"
            verify
        fi
    fi

    if [ "$V_PROC$V_PRE$V_OUT$V_TP$V_PORT" = "11111" ]; then
        _ok=1; _why="三重证明通过（进程/PREROUTING/OUTPUT/TPROXY/监听）"
        if [ "${1:-0}" = "1" ] && [ "${DISGUISE_GATE_FUNC:-0}" = "1" ]; then
            func_check
            case $? in
                1) _ok=0; _why="功能自检失败：规则全过，但回显不含伪装标识" ;;
                0) _why="三重证明 + 功能自检通过" ;;
                *) _why="三重证明通过（功能自检无法判定，已忽略）" ;;
            esac
        fi
    else
        _ok=0; _why=$(why)
    fi

    if [ "$_ok" = 1 ]; then
        gate_set open
        report_state open "$_why"
        # 没有快照就先存一份（新装 / 换过 ua3f 配置后第一次健康时）
        [ -s "$SNAP" ] || snapshot_take
        echo 1
    else
        gate_set closed
        report_state closed "$_why"
        echo 0
    fi
}

# ---- 单轮 / 状态 -------------------------------------------------------
case "${1:-run}" in
once)
    evaluate "${2:-0}" >/dev/null
    gate_is_open
    exit $?
    ;;
status)
    chain_ensure
    verify
    printf 'hook:  %s\n' "$(iptables -S FORWARD 2>/dev/null | grep -- "$CHAIN" | head -2 | tr '\n' ' ')"
    printf 'chain: %s\n' "$(iptables -S "$CHAIN" 2>/dev/null | tr '\n' ' ')"
    printf 'probe: proc=%s pre=%s out=%s tproxy=%s port=%s\n' \
        "$V_PROC" "$V_PRE" "$V_OUT" "$V_TP" "$V_PORT"
    printf 'gate:  %s\n' "$(gate_is_open && echo open || echo closed)"
    printf 'reason: %s\n' "$(why)"
    exit 0
    ;;
run|"") ;;
*)
    printf 'usage: %s [run|once|status]\n' "$0" >&2
    exit 1
    ;;
esac

# ---- 长驻 --------------------------------------------------------------
# 单实例：锁里记 PID，按"那个 PID 还在不在"判活。
# 不用"锁目录的年龄"—— procd 被 SIGKILL 之后立刻重启时，年龄还很小，
# 新实例会误判"另一个实例在跑"然后退出，于是白白空窗 2 分钟。
if ! mkdir "$LOCK" 2>/dev/null; then
    _op=$(cat "$LOCK/pid" 2>/dev/null)
    case "$_op" in ''|*[!0-9]*) _op=0 ;; esac
    if [ "$_op" -gt 0 ] && [ "$_op" != "$$" ] && [ -d "/proc/$_op" ]; then
        log "another instance (pid $_op) is running, exit"
        exit 0
    fi
    rm -rf "$LOCK" 2>/dev/null
    mkdir "$LOCK" 2>/dev/null
fi
echo $$ > "$LOCK/pid" 2>/dev/null

# 只挂 EXIT，**不挂 TERM**：ash 的 trap 要等当前前台命令（sleep）结束才执行，
# 会把 SIGTERM 拖成"5 秒后又吃一个 SIGKILL"（实测 procd 日志里全是
# "not stopped on SIGTERM, sending SIGKILL instead"）。不挂 TERM 就恢复默认行为
# ——立刻死，procd 满意；锁目录靠下面的 PID 判活收尸。
# EXIT 里必须留一行日志：这个进程退出后闸门会停在最后状态（关着就是全内网断），
# 而 procd 对"退出码 0"是不 respawn 的。没有这行日志，出了事只能靠猜。
trap 'rm -rf "$LOCK"; logger -t "$TAG" "EXIT：守护进程退出（rc=$?），闸门停留在最后状态；由 probe-watchdog 或 cron 接手"' EXIT

prev=""
last_func=0
log "started: lan=$LAN_IF wan=$WAN_IF port=$PORT interval=${INTERVAL}s (fail-closed)"

while :; do
    beat

    now=$(date +%s)
    do_func=0
    if [ "${DISGUISE_GATE_FUNC:-0}" = "1" ] && [ $((now - last_func)) -ge "$FUNC_EVERY" ]; then
        do_func=1
        last_func=$now
    fi

    r=$(evaluate "$do_func")

    if [ "$r" != "$prev" ]; then
        _why=$(reason_of)
        if [ "$r" = "1" ]; then
            log "GATE OPEN：伪装链路已证明生效 -> $_why"
        else
            log "GATE CLOSED：伪装不可证 -> 已阻断 $LAN_IF -> $WAN_IF 的转发，原始流量不外泄。原因：$_why"
            log "  认证与探测走 OUTPUT，不受影响；每 ${INTERVAL}s 重证一次，恢复后自动开闸"
        fi
        prev=$r
    fi

    # 开机快节拍：ua3f 的 mangle 规则是**二进制启动后自己建的**（init 脚本里一条
    # iptables 都没有），所以 S40 的闸门几乎必然先于规则落地，第一次判定一定是"关"。
    # 若照样按 15s 走，开机会白等最多 15 秒才有网。这里只在"仍在开机窗口且闸门还关着"
    # 时用 3s 轮询，一旦开过一次就回到正常节拍（中途掉闸仍按 15s，不刷 iptables）。
    _iv=$INTERVAL
    if [ "$r" != "1" ]; then
        _up=$(cut -d. -f1 /proc/uptime 2>/dev/null)
        case "$_up" in ''|*[!0-9]*) _up=99999 ;; esac
        [ "$_up" -lt 180 ] && _iv=3
    fi
    sleep "$_iv"
done
