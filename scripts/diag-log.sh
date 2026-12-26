#!/bin/sh
# diag-log.sh — 断网取证采样器：每 INTERVAL±JITTER 秒把链路/服务状态记一行到 syslog。
# 远程 syslog 打开后会同时落到外部主机，重启也不丢。
# 周期带真随机抖动（/dev/urandom），避免"精确 30 秒步进"成为识别指纹。
#
# 这是**可选的取证工具**，不是保活组件：定位完问题就该停掉
#   /etc/init.d/diag-log stop && /etc/init.d/diag-log disable
# 它只读采样、不碰路由/防火墙，也不会改任何配置。
#
# 用法：
#   cp scripts/diag-log.sh /usr/libexec/diag-log.sh && chmod 755 /usr/libexec/diag-log.sh
#   cp scripts/diag-log.init /etc/init.d/diag-log && chmod 755 /etc/init.d/diag-log
#   /etc/init.d/diag-log enable && /etc/init.d/diag-log start
#   logread | grep 'diag ' | tail -5
#   DIAG_INTERVAL=10 /usr/libexec/diag-log.sh      # 前台跑一轮看输出
#   依赖 /usr/libexec/net-lib.sh（公共函数，它顺带 source urandom.sh 与 wan-probe.sh）

INTERVAL=${DIAG_INTERVAL:-30}
# 抖动：每轮在 BASE±SPREAD 之间真随机（默认 30±10 → 20–40 s，均值仍是 30）。
# 固定 30 s 的采样是标准指纹：同一目标、同一 URL、精确 30 秒步进，
# 中间盒按周期就能把"这是一台在跑诊断脚本的路由器"挑出来。
# 熵源见 /usr/libexec/urandom.sh；拿不到熵就退固定周期，不退回 $RANDOM。
JITTER=${DIAG_JITTER:-10}

# 公共函数（网络信息 / 真随机节拍 / 心跳 / 探测兜底）在 /usr/libexec/net-lib.sh
. /usr/libexec/net-lib.sh || { echo '缺少 /usr/libexec/net-lib.sh' >&2; exit 1; }

next_gap() {
    gap_value=$(net_random_range $(( INTERVAL - JITTER )) $(( INTERVAL + JITTER )) 2>/dev/null) || {
        if net_log_gate /tmp/diag-log.rnd-gate fallback 3600; then
            net_log diag warn diag.random_fallback "entropy source unavailable, falling back to fixed ${INTERVAL}s interval"
        fi
        gap_value=$INTERVAL
    }
    printf '%s\n' "$gap_value"
}

# 探测地址来自 UCI（/etc/config/wan-probe），主备列表；读不到用库里的默认值
PROBE_URLS=$(net_probe_addresses)

# 2026-12：手机热点备用出口移除后，校园口是唯一出口，
# 旧的"校园口单独探测（p_cam，pinned /32 + 多解析器重解析）"与默认探测走的是
# 同一条路径、同一个 URL —— 只是把同一件事多探了 120 次/小时，故整套去掉。

# 心跳：每轮无条件刷新，进程看门狗（net-guardian.sh check）靠它区分"活着"和"活着但卡死"
HB=/tmp/diag-log.hb

# 从网桥 FDB 数"桥进校园口的 2.4G 客户端 MAC 数"，就是校园交换机看到的额外 MAC
ra0_macs() {
    brctl showmacs br-campus 2>/dev/null | awk '$1==2 && $3=="no"' | wc -l
}

while :; do
    net_write_heartbeat "$HB"
    campus_device=$(net_iface_device campus); campus_device=${campus_device:-br-campus}
    campus_gateway=$(net_iface_gateway campus)
    campus_ipv4=$(net_iface_ipv4 "$campus_device")
    default_device=$(net_default_device)
    default_gateway=$(net_default_gateway)

    # 读方：出口看门狗每 12–28s 写一次缓存。TTL 要盖住自己抖动的最大间隔，
    # 否则抖动反而变成"每次都自己探"，把省下来的请求又花回去。
    probe_code=$(net_probe_shared_code "$PROBE_URLS" 6 $(( INTERVAL + JITTER + 5 )))
    # 共享缓存的年龄：>25s 说明本轮是自己探的，更大说明写方（出口看门狗）可能不转了
    probe_cache_age=$(wan_probe_age 2>/dev/null)
    probe_cache_age=${probe_cache_age:-none}

    dns_status=$(nslookup www.baidu.com 223.5.5.5 >/dev/null 2>&1 && echo ok || echo fail)
    ua3f_pid=$(pidof ua3f)
    if [ -n "$ua3f_pid" ]; then
        ua3f_fd_count=$(ls /proc/$ua3f_pid/fd 2>/dev/null | wc -l)
        ua3f_status="up/$ua3f_fd_count"
    else
        ua3f_status=DOWN
    fi
    conntrack_count=$(net_conntrack_count)
    # 出口看门狗只写标记、不改路由（2026-12：热点备用出口已移除）
    guard_mark=$(net_guard_mark)
    gateway_neigh_state=$(ip neigh show "$campus_gateway" 2>/dev/null | awk '{print $NF}')
    # 2026-12：去掉 wan=（network.wan 已删除，这个字段只会永远显示 down，属误导）
    # 和 wifi24/wifi5=（无线驱动对 /sys/class/net/*/operstate 一律回 unknown，从来没生效过）
    ppe_bind_count=$(sed -n 's/^BIND_PPE0=//p' /sys/kernel/debug/hnat/hnat_stats 2>/dev/null)

    bridge_client_mac_count=$(ra0_macs)
    gateway_mac=$(ip neigh show "$campus_gateway" 2>/dev/null | awk '{print $5}')
    # 高频调试采样：统一走 net_log，level=debug（logread -p notice 即可过滤掉这批噪声）
    net_log diag debug diag.sample "wmac=$bridge_client_mac_count gwmac=${gateway_mac:-none} dev=$campus_device ip=${campus_ipv4:-none} def=${default_device:-none} gw=${default_gateway:-none} arp=${gateway_neigh_state:-none} p_def=${probe_code:-xxx} pcage=$probe_cache_age dns=$dns_status ua3f=$ua3f_status ct=$conntrack_count st=$guard_mark ppe=${ppe_bind_count:-na}"
    sleep "$(next_gap)"
done
