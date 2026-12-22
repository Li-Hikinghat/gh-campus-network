#!/bin/sh
# disguise-gate.sh — 伪装闸门（fail-closed）
#
# LAN 入口默认丢弃。只有校园口认证许可和本地处理许可同时有效时，
# 才交回系统防火墙。登录/探测走本机 OUTPUT，透明二层 AP 不在此范围。
# arm 供 fw3 和安装脚本使用，只建阻断规则，不签发许可。
# 判定只有 procd 常驻的 run 一个入口；不要再用 cron 并行调判定（两套评估
# 同时改内核状态会互相打架，旧版的 once 每分钟自检已于 2026-12-22 删除）。
NAME=disguise-gate
TAG=disguise-gate
. /usr/libexec/lan-gate.sh || exit 1
HB=/tmp/disguise-gate.hb
STATE=/tmp/disguise-gate.state
LOCK=/tmp/disguise-gate.lock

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
    # 回放前先清空两条链：旧实现只追加不清空，每恢复一次就多出一份重复规则。
    iptables -t mangle -F UA3F 2>/dev/null
    iptables -t mangle -F UA3F_OUTPUT 2>/dev/null
    # 去重 PREROUTING / OUTPUT 的跳转：先删掉所有 -j UA3F / -j UA3F_OUTPUT 的规则，
    # 再由快照补一条。快照里这两行没有引号、字段固定，按读出的字段逐个删。
    iptables -t mangle -S PREROUTING 2>/dev/null |
        sed -n 's/^-A PREROUTING \(.*-j UA3F\)$/\1/p' |
        while IFS= read -r _rule; do
            [ -n "$_rule" ] && iptables -t mangle -D PREROUTING $_rule 2>/dev/null
        done
    iptables -t mangle -S OUTPUT 2>/dev/null |
        sed -n 's/^-A OUTPUT \(.*-j UA3F_OUTPUT\)$/\1/p' |
        while IFS= read -r _rule; do
            [ -n "$_rule" ] && iptables -t mangle -D OUTPUT $_rule 2>/dev/null
        done
    while IFS= read -r _l; do
        case "$_l" in
        '-N '*) iptables -t mangle -N "${_l#-N }" 2>/dev/null ;;
        '-A '*) iptables -t mangle $_l 2>/dev/null ;;
        esac
    done < "$SNAP"
    return 0
}

gate_is_open() {
    lg_check && lg_authorized && ipset test "$LG_READY" "$LG_IP" >/dev/null 2>&1
}

report_state() {   # $1=open|closed  $2=reason
    {
        printf 'gate=%s proc=%s pre=%s out=%s tproxy=%s port=%s wan=%s\n' \
            "$1" "$V_PROC" "$V_PRE" "$V_OUT" "$V_TP" "$V_PORT" "$(lg_device campus)"
        printf '%s\n' "$2"
    } > "$STATE" 2>/dev/null
}

reason_of() { sed -n '2p' "$STATE" 2>/dev/null; }

# 一轮判定 + 落闸；回显 1=开 0=关
evaluate() {
    lg_lan || :
    if ! lg_check && ! lg_arm; then
        lg_revoke || :
        report_state error '无法确认 LAN 阻断规则，请断开校园出口并检查防火墙'
        log "$(reason_of)"
        echo 0
        return
    fi
    if ! lg_authorized; then
        ipset flush "$LG_READY" 2>/dev/null
        if [ -n "$LG_IP" ] && ipset test "$LG_AUTH" "$LG_IP" >/dev/null 2>&1; then
            lg_revoke || :
        fi
        report_state closed '认证未确认或已过期，等待校园口重新验证'
        lg_update_panel
        echo 0
        return
    fi
    ipset flush "$LG_PANEL" 2>/dev/null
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

    if [ "$_ok" = 1 ] && lg_authorized &&
       ipset add "$LG_READY" "$LG_NET" timeout 25 -exist && gate_is_open; then
        report_state open "$_why"
        [ -s "$SNAP" ] || snapshot_take
        echo 1
    else
        ipset flush "$LG_READY" 2>/dev/null
        [ "$_ok" != 1 ] || _why='认证或本机处理许可未生效'
        report_state closed "$_why"
        echo 0
    fi
}

# ---- 单轮 / 状态 -------------------------------------------------------
case "${1:-run}" in
arm)
    if lg_arm; then
        report_state closed '认证待重新确认，已重建阻断规则'
        exit 0
    fi
    report_state error '无法确认 LAN 阻断规则'
    exit 1
    ;;
check)
    lg_lan && lg_check
    exit $?
    ;;
status)
    lg_lan || :
    verify
    printf 'lan: %s  rules: %s  auth: %s\n' "$LG_IF" "$(lg_check && echo ok || echo missing)" "$(lg_authorized && echo online || echo unconfirmed)"
    printf 'probe: proc=%s pre=%s out=%s tproxy=%s port=%s\n' \
        "$V_PROC" "$V_PRE" "$V_OUT" "$V_TP" "$V_PORT"
    printf 'gate:  %s\n' "$(gate_is_open && echo open || echo closed)"
    printf 'last decision: %s\n' "$(reason_of)"
    exit 0
    ;;
run|"") ;;
*)
    printf 'usage: %s [run|arm|check|status]\n' "$0" >&2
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

# 即使进程被强制结束，内核也会独立回收处理许可。
trap 'ipset flush "$LG_READY"; ipset flush "$LG_PANEL"; rm -rf "$LOCK"' EXIT

prev=""
last_func=0
log "started: lan=$(lg_device lan) port=$PORT interval=${INTERVAL}s (fail-closed)"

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
            log "GATE OPEN：校园口在线，处理许可有效 -> $_why"
        else
            log "GATE CLOSED：$_why"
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
