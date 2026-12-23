#!/bin/sh
# net-lib.sh — 各脚本共用的公共函数（网络信息 / 真随机节拍 / 心跳 / 探测兜底）
#
# 为什么抽出来：出口看门狗、伪装闸门、断网黑匣子、进程看门狗、认证保活、
# 取证采样器、edge-dns 原本各自抄了一份"取校园口设备名 / 取网关 / 取 IPv4 /
# 写心跳 / 真随机区间 / 探测兜底"。抄一次就多一处漂移 —— 同一个 ubus 解析
# 曾在三个文件里写成三种写法。现在只在这里实现一份，调用方一律 source 本文件。
#
# 用法：
#   . /usr/libexec/net-lib.sh
#   device=$(net_iface_device campus)
#   net_write_heartbeat /tmp/xxx.hb
#   sleep "$(net_random_gap 12 28 20)"
#   code=$(net_probe_shared_code "$urls" 6 35)
#
# 依赖（缺失时降级，不静默改成别的行为）：
#   /usr/libexec/wan-probe.sh  探测地址来源、主备顺序、结果共享
#   /usr/libexec/urandom.sh    真随机数（拒绝采样，无取模偏置）
# 缺 urandom.sh 时 net_random_* 返回非 0，由调用方回落固定值 —— **不退回伪随机**。
# 缺 wan-probe.sh 时 net_probe_* 退化成一次裸 curl（不写共享缓存）。

[ -n "${NET_LIB_LOADED:-}" ] && return 0 2>/dev/null
NET_LIB_LOADED=1

[ -r /usr/libexec/wan-probe.sh ] && . /usr/libexec/wan-probe.sh 2>/dev/null
[ -r /usr/libexec/urandom.sh ] && . /usr/libexec/urandom.sh 2>/dev/null

# 出口看门狗写的标记文件（degraded / curfew）。所有读方从这里取路径，
# 改名时只改这一处。
NET_GUARD_STATE="${NET_GUARD_STATE:-/tmp/guardian-guard.state}"
# 探测库缺失时的兜底地址（与 wan-probe.sh 的默认值保持一致）。
NET_PROBE_FALLBACK_URL="http://connect.rom.miui.com/generate_204"

# ---------------- 网络信息 ----------------

# UCI 接口名（campus / lan / wan）→ 实际 L3 设备名
net_iface_device() {
    ubus call "network.interface.${1:-}" status 2>/dev/null |
        sed -n 's/.*"l3_device":[[:space:]]*"\([^"]*\)".*/\1/p' | head -1
}

# UCI 接口名 → 该接口的下一跳网关
net_iface_gateway() {
    ubus call "network.interface.${1:-}" status 2>/dev/null |
        sed -n 's/.*"nexthop":[[:space:]]*"\([0-9.]*\)".*/\1/p' | head -1
}

# 设备名 → 第一个 IPv4 地址（不含掩码）
net_iface_ipv4() {
    ip -4 addr show dev "${1:-}" 2>/dev/null |
        sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -1
}

net_default_device() { ip route show default 2>/dev/null | awk 'NR==1{print $5}'; }

net_default_gateway() { ip route show default 2>/dev/null | awk 'NR==1{print $3}'; }

net_conntrack_count() { wc -l < /proc/net/nf_conntrack 2>/dev/null || echo 0; }

# 系统运行秒数（内核口径，不受 NTP 校时影响）
net_uptime_seconds() { cut -d. -f1 /proc/uptime 2>/dev/null; }

# 出口看门狗的标记：没有标记时打印 normal
# 用 cat 而不是重定向：文件不存在时 cat 自己报错（可静音），重定向失败是 shell 报错（静不掉）
net_guard_mark() {
    local mark
    mark=$(cat "$NET_GUARD_STATE" 2>/dev/null | tr -d '\r\n')
    printf '%s\n' "${mark:-normal}"
}

# ---------------- 心跳 ----------------

# 写 epoch 秒心跳。进程看门狗靠"心跳年龄"区分"活着"和"活着但卡死"。
net_write_heartbeat() {
    [ -n "${1:-}" ] || return 1
    date +%s > "$1" 2>/dev/null
}

# ---------------- 真随机区间 ----------------

# 只接受十进制整数（可带一个前导负号）
net_is_integer() {
    case "${1:-}" in
        ''|'-') return 1 ;;
        -*) case "${1#-}" in ''|*[!0-9]*) return 1 ;; esac ;;
        *[!0-9]*) return 1 ;;
    esac
    return 0
}

# [最小, 最大] 上的均匀整数（两端都含，可为负）。
# 熵源不可用 / 参数不合法时返回非 0 且**不输出** —— 调用方自行回落，
# 绝不退回 $RANDOM 或 srand(时间) 那种周期序列。
net_random_range() {
    local low=${1:-} high=${2:-} span offset
    net_is_integer "$low" || return 1
    net_is_integer "$high" || return 1
    [ "$high" -ge "$low" ] || return 1
    span=$(( high - low + 1 ))
    [ "$span" -ge 1 ] || return 1
    [ "$span" -le 4294967296 ] || return 1
    command -v urandom_int >/dev/null 2>&1 || return 1
    offset=$(urandom_int "$span" 2>/dev/null) || return 1
    net_is_integer "$offset" || return 1
    printf '%s\n' $(( low + offset ))
}

# 取随机间隔；拿不到熵就打印第 3 个参数（兜底值）。永远返回 0。
net_random_gap() {
    local gap_value
    gap_value=$(net_random_range "${1:-}" "${2:-}" 2>/dev/null) || gap_value=${3:-}
    printf '%s\n' "$gap_value"
}

# ---------------- 探测 ----------------

# 打印"主 备"探测地址列表；探测库缺失时退回单一默认地址。
net_probe_addresses() {
    if command -v wan_probe_urls >/dev/null 2>&1; then
        wan_probe_urls
        return 0
    fi
    printf '%s\n' "${WAN_PROBE_DEFAULT:-$NET_PROBE_FALLBACK_URL}"
}

# 强制真探（主备顺序）并写共享缓存。$1 地址列表，$2 单次超时。
# 出口看门狗**不用**这个兜底：它必须绑校园口探测才能签发认证许可，
# 裸 curl 可能从另一条出口探到 204，那会把许可发给错的链路。
net_probe_force_code() {
    if command -v wan_probe_run_fallback >/dev/null 2>&1; then
        wan_probe_run_fallback "${1:-}" "${2:-6}"
        return
    fi
    curl -s -m "${2:-6}" -o /dev/null -w '%{http_code}' "${1%% *}" 2>/dev/null
}

# 读方：缓存够新直接复用，过期才自己探。$1 地址列表，$2 超时，$3 缓存 TTL 秒。
net_probe_shared_code() {
    if command -v wan_probe_shared >/dev/null 2>&1; then
        wan_probe_shared "${1:-}" "${2:-6}" "${3:-35}"
        return
    fi
    curl -s -m "${2:-6}" -o /dev/null -w '%{http_code}' "${1%% *}" 2>/dev/null
}
