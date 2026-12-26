#!/bin/sh
# 只管理路由型 LAN 的出站权限。由出口看门狗、伪装闸门（net-guardian.sh 的
# guard / gate 角色）和认证服务共用。
# 两份独立的内核许可。任何一方停更，数据包都不能靠上次的放行状态出网。
LG_AUTH=LAN_GATE_AUTH
LG_READY=LAN_GATE_READY
LG_PANEL=LAN_GATE_PANEL
LG_PORT=18081
LG_HOLD=/tmp/lan-gate-installing
LG_EPOCH=/tmp/lan-gate-revoked

# xtables-legacy 拿不到锁会直接报错退出，命令输出与"规则不存在"无法区分。
# 并发调用（常驻判定、firewall reload 的 arm、安装脚本）时不能让抢锁失败被
# 当成规则缺失，所以 iptables / ip6tables 一律等锁 2 秒再执行。
iptables() { command iptables -w 2 "$@"; }
ip6tables() { command ip6tables -w 2 "$@"; }

lg_device() {
    ubus call "network.interface.$1" status 2>/dev/null |
        sed -n 's/.*"l3_device":[[:space:]]*"\([^"]*\)".*/\1/p' | head -1
}

lg_lan() {
    LG_IF=$(lg_device lan)
    LG_IF=${LG_IF:-br-lan}
    LG_NET=$(ip -4 addr show dev "$LG_IF" 2>/dev/null | sed -n 's/.*inet \([0-9.]\+\/[0-9]\+\).*/\1/p' | head -1)
    LG_IP=${LG_NET%/*}
    [ -n "$LG_IP" ] && [ "$LG_NET" != "$LG_IP/0" ]
}

# 只认当前校园口及它的 IPv4 地址。不能用通用 WAN 缓存或另一个出口的 204 授权。
lg_uplink() {
    local dev addr route
    dev=$(lg_device campus)
    [ -n "$dev" ] || return 1
    route=$(ip -4 route show default 2>/dev/null | awk 'NR==1 {for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}')
    [ "$dev" = "$route" ] || return 1
    addr=$(ip -4 addr show dev "$dev" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -1)
    [ -n "$addr" ] && printf '%s %s\n' "$dev" "$addr"
}

lg_revoke() {
    # 让登录、重载之前已经发出的探测不能在它们结束后重新授权。
    printf '%s %s\n' "$$" "$(cut -d' ' -f1 /proc/uptime)" > "$LG_EPOCH"
    ipset flush "$LG_AUTH" 2>/dev/null || {
        ipset flush "$LG_READY" 2>/dev/null
        return 1
    }
    ipset flush "$LG_READY" 2>/dev/null
}

# 已卸载到快速转发路径的连接不一定经过 iptables，不能依靠清空集合撤销。
lg_check_offload() {
    local option
    for option in flow_offloading flow_offloading_hw; do
        case "$(uci -q get "firewall.@defaults[0].$option")" in
            1|on|yes|true|enabled) return 1 ;;
        esac
    done
    if [ -r /sys/kernel/debug/hnat/hook_toggle ]; then
        grep -qi 'enabled' /sys/kernel/debug/hnat/hook_toggle && return 1
    fi
    return 0
}

# 认证许可为什么被挡住：ok / install-hold / auth-lock / disabled / offload。
# 结果放在 LG_AUTH_REASON 里，不 fork 子 shell；看门狗用它把"看门狗为何没工作"写出来。
lg_auth_block_reason() {
    LG_AUTH_REASON=ok
    if [ -e "$LG_HOLD" ]; then
        LG_AUTH_REASON=install-hold
    elif [ -d "${CAMPUS_DRCOM_LOCK:-/tmp/campus-drcom.lock}" ]; then
        LG_AUTH_REASON=auth-lock
    elif ! lg_enabled_value "$(uci -q get campus-drcom.main.enabled)"; then
        LG_AUTH_REASON=disabled
    elif ! lg_check_offload; then
        LG_AUTH_REASON=offload
    fi
    [ "$LG_AUTH_REASON" = ok ]
}

lg_enabled_value() {
    case "$(printf '%s' "${1:-}" | tr 'A-Z' 'a-z')" in
        1|true|yes|on|enabled) return 0 ;;
    esac
    return 1
}

lg_can_auth() {
    lg_auth_block_reason
}

# 仅出口看门狗在绑定校园口的真探测后调用。最长正常间隔 28 秒。
lg_publish() {
    if [ "$1" = 204 ] && [ -n "$2" ] && [ -n "$3" ] && lg_can_auth && lg_lan &&
       [ "$2" = "$(lg_uplink)" ] && [ "$3" = "$(cat "$LG_EPOCH" 2>/dev/null)" ] &&
       printf '%s\n' "$2" > /tmp/lan-gate-uplink &&
       ipset add "$LG_AUTH" "$LG_NET" timeout 40 -exist &&
       [ "$3" = "$(cat "$LG_EPOCH" 2>/dev/null)" ] && lg_can_auth; then
        return 0
    fi
    lg_revoke
    return 1
}

lg_authorized() {
    local current
    lg_can_auth && [ -n "$LG_IP" ] && current=$(lg_uplink) &&
        [ "$current" = "$(cat /tmp/lan-gate-uplink 2>/dev/null)" ] &&
        ipset test "$LG_AUTH" "$LG_IP" >/dev/null 2>&1
}

# 失败时先封住转发。raw 比透明代理更早，保留本机管理、DHCP 和 IPv6 邻居发现。
lg_insert() {
    local cmd table hook
    cmd=$1; table=$2; hook=$3; shift 3
    "$cmd" -t "$table" -C "$hook" "$@" 2>/dev/null ||
        "$cmd" -t "$table" -I "$hook" 1 "$@"
}

# 只移除本项目创建的临时规则，保留管理员已有的 DROP。
lg_hold_rule() {
    local action table hook
    action=$1; table=$2; hook=$3
    set -- -i "$LG_IF"
    if [ "$table" = raw ]; then
        set -- "$@" -m addrtype ! --dst-type LOCAL,BROADCAST
    fi
    iptables -t "$table" "$action" "$hook" "$@" -m comment --comment LAN_GATE_HOLD -j DROP
}

lg_block() {
    lg_hold_rule -C filter FORWARD 2>/dev/null || lg_hold_rule -I filter FORWARD || return 1
    lg_hold_rule -C raw PREROUTING 2>/dev/null || lg_hold_rule -I raw PREROUTING
}

lg_ipv6() {
    # 没有独立的 IPv6 登录证明，IPv4 放行不授权 IPv6。
    [ -d /proc/sys/net/ipv6 ] || return 0
    lg_insert ip6tables filter FORWARD -i "$LG_IF" -j DROP &&
        lg_insert ip6tables raw PREROUTING -i "$LG_IF" ! -d ff02::/16 -m addrtype ! --dst-type LOCAL -j DROP
}

lg_chain() {
    local table chain
    table=$1; chain=$2
    iptables -t "$table" -N "$chain" 2>/dev/null || iptables -t "$table" -F "$chain" || return 1
    if [ "$table" = raw ]; then
        iptables -t raw -A "$chain" -m addrtype --dst-type LOCAL,BROADCAST -j RETURN || return 1
        # 仅为本机的 HTTP 引导留入口。转发链没有这条例外，重定向失败也不能出网。
        iptables -t raw -A "$chain" -p tcp --dport 80 -m set ! --match-set "$LG_AUTH" src \
            -m set --match-set "$LG_PANEL" src -j RETURN || return 1
    fi
    iptables -t "$table" -A "$chain" -m set --match-set "$LG_AUTH" src \
        -m set --match-set "$LG_READY" src -j RETURN &&
        iptables -t "$table" -A "$chain" -j DROP
}

# 仅移动本项目的钩子。重排时由临时 DROP 或空的面板许可兜底。
lg_first() {
    local table hook tag
    table=$1; hook=$2; tag=$3; shift 3
    if iptables -t "$table" -C "$hook" "$@" 2>/dev/null; then
        case "$(iptables -t "$table" -S "$hook" 1 2>/dev/null)" in
            *"$tag"*) return 0 ;;
        esac
        iptables -t "$table" -D "$hook" "$@" || return 1
    fi
    iptables -t "$table" -I "$hook" 1 "$@"
}

lg_redirect() {
    # 只结束 mangle 本表的处理，仍必须经过 NAT 和 INPUT/FORWARD。
    set -- -i "$LG_IF" -p tcp --dport 80 -m addrtype ! --dst-type LOCAL,BROADCAST \
        -m set ! --match-set "$LG_AUTH" src -m set --match-set "$LG_PANEL" src
    lg_first nat PREROUTING "$LG_PANEL" "$@" -j REDIRECT --to-ports "$LG_PORT" &&
        lg_first mangle PREROUTING "$LG_PANEL" "$@" -j ACCEPT
}

lg_check() {
    if [ -d /proc/sys/net/ipv6 ]; then
        ip6tables -C FORWARD -i "$LG_IF" -j DROP 2>/dev/null &&
            ip6tables -t raw -C PREROUTING -i "$LG_IF" ! -d ff02::/16 -m addrtype ! --dst-type LOCAL -j DROP 2>/dev/null || return 1
    fi
    iptables -t raw -C PREROUTING -i "$LG_IF" -j LAN_GATE_IN 2>/dev/null &&
        iptables -t raw -C LAN_GATE_IN -j DROP 2>/dev/null &&
        iptables -C FORWARD -i "$LG_IF" -j LAN_GATE_FWD 2>/dev/null &&
        iptables -C INPUT -i "$LG_IF" -m addrtype ! --dst-type LOCAL,BROADCAST -j LAN_GATE_FWD 2>/dev/null &&
        iptables -C LAN_GATE_FWD -j DROP 2>/dev/null &&
        ! lg_hold_rule -C filter FORWARD 2>/dev/null &&
        ! lg_hold_rule -C raw PREROUTING 2>/dev/null
}

lg_arm() {
    local setname
    lg_lan || :  # 开机时 LAN 还没有地址，仍要按接口名挂钩
    lg_revoke || :
    lg_block || return 1
    lg_ipv6 || return 1
    for setname in "$LG_AUTH" "$LG_READY" "$LG_PANEL"; do
        ipset create "$setname" hash:net family inet timeout 40 -exist && ipset flush "$setname" || return 1
    done
    # INPUT 补拦被透明代理接收的非本机数据。真正重定向到本机的包已变为 LOCAL。
    lg_chain raw LAN_GATE_IN && lg_chain filter LAN_GATE_FWD &&
        lg_first filter FORWARD LAN_GATE_FWD -i "$LG_IF" -j LAN_GATE_FWD &&
        lg_first filter INPUT LAN_GATE_FWD -i "$LG_IF" -m addrtype ! --dst-type LOCAL,BROADCAST -j LAN_GATE_FWD &&
        lg_first raw PREROUTING LAN_GATE_IN -i "$LG_IF" -j LAN_GATE_IN || return 1
    lg_hold_rule -D raw PREROUTING && lg_hold_rule -D filter FORWARD && lg_check
}

# 本机检查不跟随重定向，不能拿路由器登录页、旧快照或外站响应当作面板。
lg_http() {
    curl -q -4 --interface "$LG_IF" --noproxy '*' -fs -m 2 "$@"
}

lg_panel_ok() {
    local target status age sample now path
    [ ! -e /tmp/monitor-stopped ] && [ -n "$LG_IP" ] &&
        [ -s /www/monitor/index.html ] && [ -x /www/cgi-bin/monitor ] &&
        [ -s /tmp/monitor.json ] && [ -x /usr/libexec/monitor-jump/jump ] || return 1
    target="http://$LG_IP/monitor/"
    status=$(lg_http -o /dev/null -w '%{http_code}' "$target") || return 1
    [ "$status" = 200 ] || return 1
    sample=$(lg_http "http://$LG_IP/cgi-bin/monitor") || return 1
    sample=$(printf '%s' "$sample" | sed -n 's/^{"t":[0-9]*,"up":\([0-9]*\),.*/\1/p')
    now=$(cut -d. -f1 /proc/uptime)
    case "$sample:$now" in :*|*:|*[!0-9:]*) return 1 ;; esac
    age=$((now - sample))
    [ "$age" -ge -1 ] && [ "$age" -le 10 ] || return 1
    for path in / /generate_204; do
        status=$(lg_http -o /dev/null -w '%{http_code} %{redirect_url}' "http://$LG_IP:$LG_PORT$path") || return 1
        [ "$status" = "302 $target" ] || return 1
    done
}

lg_update_panel() {
    # 停用可能发生在 HTTP 自检途中。写入后再次确认，避免覆盖 stop_service 的撤销。
    if lg_panel_ok && lg_redirect && ipset add "$LG_PANEL" "$LG_NET" timeout 25 -exist &&
       [ ! -e /tmp/monitor-stopped ]; then
        return 0
    fi
    ipset flush "$LG_PANEL" 2>/dev/null
}
