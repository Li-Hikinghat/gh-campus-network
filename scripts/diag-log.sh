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

INTERVAL=${DIAG_INTERVAL:-30}
# 抖动：每轮在 BASE±SPREAD 之间真随机（默认 30±10 → 20–40 s，均值仍是 30）。
# 固定 30 s 的采样是标准指纹：同一目标、同一 URL、精确 30 秒步进，
# 中间盒按周期就能把"这是一台在跑诊断脚本的路由器"挑出来。
# 熵源见 /usr/libexec/urandom.sh；拿不到熵就退固定周期，不退回 $RANDOM。
JITTER=${DIAG_JITTER:-10}
. /usr/libexec/urandom.sh 2>/dev/null
next_gap() {
	_j=""
	if command -v urandom_range >/dev/null 2>&1; then
		_j=$(urandom_range $(( INTERVAL - JITTER )) $(( INTERVAL + JITTER )) 2>/dev/null)
	fi
	case "$_j" in ''|*[!0-9]*) printf '%s\n' "$INTERVAL" ;; *) printf '%s\n' "$_j" ;; esac
}
# 探测地址来自 UCI（/etc/config/wan-probe），主备列表；读不到用库里的默认值
if command -v wan_probe_urls >/dev/null 2>&1; then
    PROBE_URLS=$(wan_probe_urls)
fi
[ -n "${PROBE_URLS:-}" ] || PROBE_URLS=http://connect.rom.miui.com/generate_204

# 2026-12：手机热点备用出口移除后，校园口是唯一出口，
# 旧的"校园口单独探测（p_cam，pinned /32 + 多解析器重解析）"与默认探测走的是
# 同一条路径、同一个 URL —— 只是把同一件事多探了 120 次/小时，故整套去掉。

# 心跳：每轮无条件刷新，probe-watchdog.sh 靠它区分"活着"和"活着但卡死"
HB=/tmp/diag-log.hb

# 出口探测结果共享（只读方）+ 校园口探测（缓存优先，见 wan-probe.sh §4）
. /usr/libexec/wan-probe.sh 2>/dev/null

l3dev() {
    ubus call network.interface.campus status 2>/dev/null \
        | sed -n 's/.*"l3_device": "\([^"]*\)".*/\1/p' | head -1
}
campus_gw() {
    ubus call network.interface.campus status 2>/dev/null \
        | sed -n 's/.*"nexthop": "\([0-9.]*\)".*/\1/p' | head -1
}
iface_ip() {
    ip -4 addr show dev "$1" 2>/dev/null \
        | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -1
}
# 从网桥 FDB 数"桥进校园口的 2.4G 客户端 MAC 数"，就是校园交换机看到的额外 MAC
ra0_macs() {
    brctl showmacs br-campus 2>/dev/null | awk '$1==2 && $3=="no"' | wc -l
}

while :; do
    date +%s > "$HB" 2>/dev/null
    dev=$(l3dev); dev=${dev:-br-campus}
    gw=$(campus_gw)
    ip4=$(iface_ip "$dev")
    defdev=$(ip route show default 2>/dev/null | awk 'NR==1{print $5}')
    defgw=$(ip route show default 2>/dev/null | awk 'NR==1{print $3}')

    # 读方：campus-guard 每 20s 写一次缓存。TTL 要盖住自己抖动的最大间隔，
    # 否则抖动反而变成"每次都自己探"，把省下来的请求又花回去。
    if command -v wan_probe_shared >/dev/null 2>&1; then
        p_def=$(wan_probe_shared "$PROBE_URLS" 6 $(( INTERVAL + JITTER + 5 )))
    else
        p_def=$(curl -s -m 6 -o /dev/null -w '%{http_code}' \
            "${PROBE_URLS%% *}" 2>/dev/null)
    fi
    # 共享缓存的年龄：>25s 说明本轮是自己探的，更大说明写方（campus-guard）可能不转了
    pcage=$(wan_probe_age 2>/dev/null)
    pcage=${pcage:-none}

    dns=$(nslookup www.baidu.com 223.5.5.5 >/dev/null 2>&1 && echo ok || echo fail)
    pid=$(pidof ua3f)
    if [ -n "$pid" ]; then
        fds=$(ls /proc/$pid/fd 2>/dev/null | wc -l)
        ua3f="up/$fds"
    else
        ua3f=DOWN
    fi
    conns=$(wc -l < /proc/net/nf_conntrack 2>/dev/null || echo 0)
    # campus-guard 只写标记、不改路由（2026-12：热点备用出口已移除）
    st=$(cat /tmp/campus-guard.state 2>/dev/null | tr -d '\r\n')
    st=${st:-normal}
    arp=$(ip neigh show "$gw" 2>/dev/null | awk '{print $NF}')
    # 2026-12：去掉 wan=（network.wan 已删除，这个字段只会永远显示 down，属误导）
    # 和 wifi24/wifi5=（无线驱动对 /sys/class/net/*/operstate 一律回 unknown，从来没生效过）
    ppe=$(sed -n 's/^BIND_PPE0=//p' /sys/kernel/debug/hnat/hnat_stats 2>/dev/null)

    wmac=$(ra0_macs)
    gwmac=$(ip neigh show "$gw" 2>/dev/null | awk '{print $5}')
    logger -t diag "wmac=$wmac gwmac=${gwmac:-none} dev=$dev ip=${ip4:-none} def=${defdev:-none} gw=${defgw:-none} arp=${arp:-none} p_def=${p_def:-xxx} pcage=$pcage dns=$dns ua3f=$ua3f ct=$conns st=$st ppe=${ppe:-na}"
    sleep "$(next_gap)"
done
