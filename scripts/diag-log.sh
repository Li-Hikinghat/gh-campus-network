#!/bin/sh
# diag-log.sh — 断网取证采样器：每 INTERVAL 秒把链路/服务状态记一行到 syslog。
# 远程 syslog 打开后会同时落到外部主机，重启也不丢。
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
# 探测地址来自 UCI（/etc/config/wan-probe），主备列表；读不到用库里的默认值
if command -v wan_probe_urls >/dev/null 2>&1; then
    PROBE_URLS=$(wan_probe_urls)
fi
[ -n "${PROBE_URLS:-}" ] || PROBE_URLS=http://connect.rom.miui.com/generate_204

# 校园口探测用的主机/路径：和 campus-guard 同源（都从 PROBE_URLS 推），
# 否则两个脚本会对"校园口是否活着"给出不同结论。
CAM_URL=${PROBE_URLS%% *}
CAM_HOST=$(printf '%s' "$CAM_URL" | sed 's|^[^:]*://||; s|/.*||')
CAM_PATH=$(printf '%s' "$CAM_URL" | sed 's|^[^:]*://[^/]*||')
[ -n "$CAM_HOST" ] || CAM_HOST=connect.rom.miui.com
[ -n "$CAM_PATH" ] || CAM_PATH=/generate_204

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
sta_count() {
    cat "/sys/class/net/$1/operstate" 2>/dev/null || echo na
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

    # 读方：campus-guard 每 20s 写一次缓存，25s 内直接复用
    if command -v wan_probe_shared >/dev/null 2>&1; then
        p_def=$(wan_probe_shared "$PROBE_URLS" 6 25)
    else
        p_def=$(curl -s -m 6 -o /dev/null -w '%{http_code}' \
            "${PROBE_URLS%% *}" 2>/dev/null)
    fi
    # 共享缓存的年龄：>25s 说明本轮是自己探的，更大说明写方（campus-guard）可能不转了
    pcage=$(wan_probe_age 2>/dev/null)
    pcage=${pcage:-none}

    # 校园口探测：地址走 /tmp/campus-probe.ip 缓存，和 campus-guard 共用
    p_cam=nogw
    if [ -n "$gw" ] && command -v wan_probe_campus >/dev/null 2>&1; then
        p_cam=$(wan_probe_campus "$CAM_HOST" "$CAM_PATH" "$dev" "$gw" 6)
    fi
    pcip=$(cat /tmp/campus-probe.ip 2>/dev/null)

    dns=$(nslookup www.baidu.com 223.5.5.5 >/dev/null 2>&1 && echo ok || echo fail)
    pid=$(pidof ua3f)
    if [ -n "$pid" ]; then
        fds=$(ls /proc/$pid/fd 2>/dev/null | wc -l)
        ua3f="up/$fds"
    else
        ua3f=DOWN
    fi
    conns=$(wc -l < /proc/net/nf_conntrack 2>/dev/null || echo 0)
    st=normal
    [ -f /tmp/campus-guard.state ] && st=FALLBACK
    w24=$(sta_count ra0); w5=$(sta_count rax0)
    arp=$(ip neigh show "$gw" 2>/dev/null | awk '{print $NF}')
    wan=$(ubus call network.interface.wan status 2>/dev/null | grep -q '"up": *true' && echo up || echo down)
    ppe=$(sed -n 's/^BIND_PPE0=//p' /sys/kernel/debug/hnat/hnat_stats 2>/dev/null)

    wmac=$(ra0_macs)
    gwmac=$(ip neigh show "$gw" 2>/dev/null | awk '{print $5}')
    logger -t diag "wmac=$wmac gwmac=${gwmac:-none} dev=$dev ip=${ip4:-none} def=${defdev:-none} gw=${defgw:-none} arp=${arp:-none} p_def=${p_def:-xxx} pcage=$pcage p_cam=$p_cam pcip=${pcip:-none} dns=$dns ua3f=$ua3f ct=$conns st=$st wan=$wan ppe=${ppe:-na} wifi24=$w24 wifi5=$w5"
    sleep "$INTERVAL"
done
