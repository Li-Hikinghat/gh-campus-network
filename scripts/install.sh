#!/bin/sh
# 广航校园网自动认证 —— 一键安装（默认只安装，不切换出口）
#
# 用法:
#   sh install.sh <账号> <密码> --vlan <楼栋VLAN> [--switch] [--iface eth0.2]
#                 [--acname hhxy] [--acip 1.1.1.1] [--portal http://1.1.1.1:8888]
#
#   --vlan     必填。从门户跳转的 302 Location 里取（`vlan=` 后面那串四位数字），
#              每栋楼不同，本文档不写具体值
#   --switch   安装并验证通过后，把校园口切成默认出口（会同时启用看门狗）
#   --acip     AC（网关）地址；不给就取 --portal 里的 IP，再退回 1.1.1.1
#
# 不带 --switch 时只建接口（metric 10）、装服务、不改变现有上网路径。
# 会额外写一条防火墙规则：LAN → AC:门户端口 一律 REJECT，防止内网设备打开
# 门户页、用别的账号"抢认证"（关掉见文末，只影响内网设备，不影响认证脚本）。

set -u

USERID=""
PASSWD=""
SWITCH=0
IFACE=eth0.2
ACNAME=hhxy
ACIP=1.1.1.1
ACIP_SET=0
VLAN=""
PORTAL=http://1.1.1.1:8888

usage() {
    sed -n '2,13p' "$0"
    exit 1
}

while [ $# -gt 0 ]; do
    case "$1" in
        --switch) SWITCH=1; shift ;;
        --iface)  IFACE=$2; shift 2 ;;
        --acname) ACNAME=$2; shift 2 ;;
        --acip)   ACIP=$2; ACIP_SET=1; shift 2 ;;
        --vlan)   VLAN=$2; shift 2 ;;
        --portal) PORTAL=$2; shift 2 ;;
        -h|--help) usage ;;
        *) if [ -z "$USERID" ]; then USERID=$1
           elif [ -z "$PASSWD" ]; then PASSWD=$1
           else usage; fi
           shift ;;
    esac
done

[ -n "$USERID" ] && [ -n "$PASSWD" ] || usage
[ -n "$VLAN" ] || { printf '\n!! 缺少 --vlan：从门户跳转的 302 Location 里取（vlan= 后面那串数字），每栋楼不同\n' >&2; exit 1; }

# 门户地址是唯一来源：--acip 显式给了就听它的，否则用 --portal 里的 IP。
# （campus-drcom 与防火墙规则必须指向同一个 AC，否则要么认证失败、要么规则拦空）
if [ "$ACIP_SET" = "0" ]; then
    PIP=$(echo "$PORTAL" | sed -n 's|^[a-zA-Z][a-zA-Z0-9+.-]*://\([0-9][0-9.]*\).*|\1|p')
    [ -n "$PIP" ] && ACIP=$PIP
fi
PPORT=$(echo "$PORTAL" | sed -n 's|^[a-zA-Z][a-zA-Z0-9+.-]*://[^/:]*:\([0-9][0-9]*\).*|\1|p')
PPORT=${PPORT:-8888}

HERE=$(cd "$(dirname "$0")" && pwd)
TS=$(date +%s)

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
die() { printf '\n!! %s\n' "$*" >&2; exit 1; }

say "环境检查"
[ -f /etc/openwrt_release ] || die "这不是 OpenWrt 系统"
. /etc/openwrt_release
echo "  $DISTRIB_DESCRIPTION ($DISTRIB_TARGET / $DISTRIB_ARCH)"
command -v uci >/dev/null || die "缺少 uci"
[ -d "/sys/class/net/$IFACE" ] || die "接口 $IFACE 不存在，请用 --iface 指定物理 WAN 口（board.json 里 wan.device）"

say "备份 /etc/config/network"
cp -p /etc/config/network "/etc/config/network.bak.$TS"
# network 里可能有 PPPoE 账号口令；备份留在 /etc/config 就会跟着 sysupgrade
# 和"配置导出"一起走，所以副本也按凭据文件对待，确认没问题后删掉。
chmod 600 "/etc/config/network.bak.$TS"
echo "  -> /etc/config/network.bak.$TS（600，确认无误后删除）"

say "安装脚本"
cp "$HERE/campus-drcom.sh"   /usr/libexec/campus-drcom.sh
cp "$HERE/campus-guard.sh"   /usr/libexec/campus-guard.sh
cp "$HERE/campus-drcom.init" /etc/init.d/campus-drcom
cp "$HERE/campus-guard.init" /etc/init.d/campus-guard
cp "$HERE/wb-blackbox.sh"    /usr/libexec/wb-blackbox.sh
cp "$HERE/wb-blackbox.init"  /etc/init.d/wb-blackbox
cp "$HERE/wan-probe.sh"      /usr/libexec/wan-probe.sh
cp "$HERE/probe-watchdog.sh" /usr/libexec/probe-watchdog.sh
cp "$HERE/probe-watchdog.init" /etc/init.d/probe-watchdog
cp "$HERE/portal-block.dsh"  /etc/portal-block.dsh
# 伪装闸门（fail-closed）：没有它，UA3F 失效时 LAN 的原始流量会直接出校园口
cp "$HERE/disguise-gate.sh"   /usr/libexec/disguise-gate.sh
cp "$HERE/disguise-gate.init" /etc/init.d/disguise-gate
cp "$HERE/disguise-gate.dsh"  /etc/disguise-gate.dsh
cp "$HERE/boot-order.sh"      /usr/libexec/boot-order.sh
chmod 755 /usr/libexec/campus-drcom.sh /usr/libexec/campus-guard.sh \
          /usr/libexec/wb-blackbox.sh /usr/libexec/wan-probe.sh \
          /usr/libexec/probe-watchdog.sh /usr/libexec/disguise-gate.sh \
          /usr/libexec/boot-order.sh \
          /etc/init.d/campus-drcom /etc/init.d/campus-guard \
          /etc/init.d/wb-blackbox /etc/init.d/probe-watchdog \
          /etc/init.d/disguise-gate \
          /etc/portal-block.dsh /etc/disguise-gate.dsh

say "写入凭据（0600，明文）"
touch /etc/config/campus-drcom
chmod 600 /etc/config/campus-drcom
uci -q set campus-drcom.main=settings
uci -q set campus-drcom.main.enabled='1'
uci -q set campus-drcom.main.iface="$IFACE"
uci -q set campus-drcom.main.portal="$PORTAL"
uci -q set campus-drcom.main.acip="$ACIP"
uci -q set campus-drcom.main.acname="$ACNAME"
uci -q set campus-drcom.main.vlan="$VLAN"
uci -q set campus-drcom.main.user="$USERID"
uci -q set campus-drcom.main.password="$PASSWD"
uci -q commit campus-drcom
# commit 之后必须再设一次：uci 落盘是重写文件，权限可能被带回默认值。
# 这就是"明明 chmod 过、审计还是报明文可读"的常见原因。
chmod 600 /etc/config/campus-drcom
echo "  user=$USERID  acip=$ACIP  acname=$ACNAME  vlan=$VLAN"

say "写探测地址（/etc/config/wan-probe，主 + 备）"
# 探测地址只在这一处：campus-guard / campus-drcom / wb-blackbox / diag-log 都读它。
# 以前是四个脚本各自硬编码，换地址要改代码；现在 uci set 一行就行。
# 已存在就不覆盖 —— 重装时保留用户改过的地址。
if [ ! -f /etc/config/wan-probe ]; then
    # 必须先 touch：uci 对这个构建来说，"set 一个还不存在的配置"会报
    # "Entry not found" 而不是自动建文件（campus-drcom 那边也是同样的写法）
    touch /etc/config/wan-probe
    uci -q set wan-probe.main=settings
    uci -q set wan-probe.main.check_url='http://connect.rom.miui.com/generate_204'
    uci -q set wan-probe.main.check_url_fallback='http://connectivitycheck.platform.hicloud.com/generate_204'
    uci -q commit wan-probe
    echo "  已写入默认：主 miui / 备 hicloud"
else
    echo "  已存在，保留原值："
    uci -q show wan-probe | sed 's/^/    /'
fi
echo "  改地址：uci set wan-probe.main.check_url='http://…/generate_204'; uci commit wan-probe"
echo "  改完要 /etc/init.d/campus-guard restart（长驻脚本启动时只读一次）"

say "建 campus 接口（先 metric 10，不抢默认路由）"
uci -q set network.campus=interface
uci -q set network.campus.proto='dhcp'
uci -q set network.campus.device="$IFACE"
uci -q set network.campus.metric='10'
uci -q set network.campus.peerdns='1'
uci -q commit network

say "并入 wan 防火墙区"
if ! uci -q get firewall.@zone[1].network | grep -qw campus; then
    uci add_list firewall.@zone[1].network='campus'
    uci commit firewall
    echo "  已加入"
else
    echo "  已在 wan 区"
fi

say "屏蔽内网设备访问门户登录页"
# 为什么要拦：内网设备（NAT 后面）能打开 1.1.1.1:8888 的登录页，就可能在上面
# 用别的账号再认证一次；门户按 IP+MAC 绑定，而它只看得见路由器的 IP/MAC，
# 这一下会把会话从路由器身上抢走（或被门户判成 503/风控）。
# 只拦「转发到 AC 的门户端口」：认证脚本走 OUTPUT、1.1.1.1 的 53/443 都不动。
uci -q set firewall.block_portal_lan=rule
uci -q set firewall.block_portal_lan.name='block-portal-from-lan'
uci -q set firewall.block_portal_lan.src='lan'
uci -q set firewall.block_portal_lan.dest='wan'
uci -q set firewall.block_portal_lan.proto='tcp'
uci -q set firewall.block_portal_lan.dest_ip="$ACIP"
uci -q set firewall.block_portal_lan.dest_port="$PPORT"
uci -q set firewall.block_portal_lan.target='REJECT'
uci -q set firewall.block_portal_lan.enabled='1'
# UA3F 在 mangle PREROUTING 就把全部 TCP 转去 :1080，FORWARD 根本看不到门户流量，
# 所以再挂一个 include：把门户流量 RETURN 回正常路径，让上面的 REJECT 命中。
uci -q set firewall.portal_block=include
uci -q set firewall.portal_block.type='script'
uci -q set firewall.portal_block.path='/etc/portal-block.dsh'
uci -q set firewall.portal_block.reload='1'
# 伪装闸门也挂成 include：fw3 每次 reload 都会把自建链清掉，
# 只靠开机建一次的话，reload 之后闸门就静默消失（fail-open）。
uci -q set firewall.disguise_gate=include
uci -q set firewall.disguise_gate.type='script'
uci -q set firewall.disguise_gate.path='/etc/disguise-gate.dsh'
uci -q set firewall.disguise_gate.reload='1'
uci -q commit firewall
echo "  LAN -> $ACIP:$PPORT  REJECT（含 UA3F 前置旁路）"
echo "  想让内网设备自己认证（或要看门户）就关掉："
echo "    uci set firewall.block_portal_lan.enabled='0'; uci commit firewall; /etc/init.d/firewall reload"

say "关闭空转服务的开机自启"
# 这些服务装了、也 enable 过，但开机拉起来立刻退出（或根本起不来）：
# 每次开机都在尝试、每次都在失败；排障时还会被当成"已部署"，误导判断。
# 只 disable（删 /etc/rc.d 的符号链接），不卸载、不动二进制。
IDLE_SVCS='mosdns tailscale zerotier shadowsocks-libev miniupnpd msd_lite p910nd wechatpush nettest'
DISABLED_LIST=""
for s in $IDLE_SVCS; do
    [ -x "/etc/init.d/$s" ] || continue
    if ls /etc/rc.d/S[0-9]*"$s" >/dev/null 2>&1; then
        if /etc/init.d/"$s" disable >/dev/null 2>&1; then
            echo "  disabled $s"
            DISABLED_LIST="$DISABLED_LIST $s"
        else
            echo "  !! 停用 $s 失败"
        fi
    else
        echo "  skip     $s（本来就没启用）"
    fi
done
if [ -n "$DISABLED_LIST" ]; then
    echo "  要恢复其中某个：/etc/init.d/<名字> enable"
    echo "  本次停用：$DISABLED_LIST"
fi

say "应用网络"
nohup /etc/init.d/network reload >/tmp/install_net.log 2>&1 &
sleep 12

say "应用防火墙（含上面的门户屏蔽规则）"
/etc/init.d/firewall reload
if iptables -S 2>/dev/null | grep -q -- "--dport $PPORT"; then
    echo "  规则已生效（iptables 里能看到 --dport $PPORT）"
else
    echo "  未能在 iptables 里确认（非 fw3/iptables 后端）；请核对 nft list ruleset | grep $PPORT"
fi
if iptables -t mangle -S PREROUTING 2>/dev/null | grep -q -- "--dport $PPORT"; then
    echo "  门户旁路已在 PREROUTING（排在 UA3F 之前）"
fi

say "启动伪装闸门（fail-closed）"
# 顺序：firewall reload（include 建链，链底 DROP）→ 闸门进程判一轮 → 证明通过才开闸
/etc/init.d/disguise-gate enable >/dev/null 2>&1
/etc/init.d/disguise-gate restart >/dev/null 2>&1
sleep 3
sh /usr/libexec/disguise-gate.sh status 2>/dev/null | sed 's/^/  /'
if iptables -C DISGUISE_GATE -j ACCEPT 2>/dev/null; then
    echo "  闸门已开：UA3F 三重证明通过，LAN 正常转发"
else
    echo "  !! 闸门处于关闭态 —— LAN 现在上不了校园网"
    echo "     这不是故障，是「伪装不可证就不放行」的预期行为。查原因："
    echo "     sh /usr/libexec/disguise-gate.sh status"
fi

say "启动认证保活"
/etc/init.d/campus-drcom enable >/dev/null 2>&1
/etc/init.d/campus-drcom restart >/dev/null 2>&1
sleep 8
if pgrep -f campus-drcom.sh >/dev/null; then echo "  campus-drcom: running"; else echo "  campus-drcom: NOT running"; fi

say "启动黑匣子（只读采样，不动网络）"
# 只在出错时抓一次现场到 /overlay/wb-blackbox/last，平时不写盘；
# 不碰路由/防火墙，不重启任何服务，断网也能事后查因。
/etc/init.d/wb-blackbox enable >/dev/null 2>&1
/etc/init.d/wb-blackbox restart >/dev/null 2>&1
sleep 2
if pgrep -f wb-blackbox.sh >/dev/null; then echo "  wb-blackbox: running"; else echo "  wb-blackbox: NOT running"; fi
echo "  看现场: sh /usr/libexec/wb-blackbox.sh report"

say "装探针看门狗（cron 每 5 分钟 + 开机 75s 补一轮）"
# procd 只认"进程退出"，认不出"进程还在、循环卡死"——这一块靠心跳文件补。
#
# 闸门额外挂一条每分钟的 once：闸门是 fail-closed 的，它自己的进程一旦死掉，
# 链就停在最后状态（关着 = 全内网断），而 procd 对"退出码 0"是不 respawn 的。
# 这条 cron 让"闸门状态"每分钟跟一次现实，进程死不死都不会把内网焊死。
CRON_WD='*/5 * * * * /usr/libexec/probe-watchdog.sh'
CRON_GATE='* * * * * /usr/libexec/disguise-gate.sh once'
( crontab -l 2>/dev/null | grep -vE 'probe-watchdog\.sh|disguise-gate\.sh'
  echo "$CRON_WD"
  echo "$CRON_GATE" ) | crontab -
if crontab -l 2>/dev/null | grep -q 'probe-watchdog\.sh'; then
    echo "  已写入 crontab（看门狗 5min / 闸门自检 1min）"
else
    echo "  !! crontab 写入失败，看门狗不会自动跑"
fi
# 开机补一轮：cron 在 S50 才起，第一轮实际落在开机后 0–5 分钟的随机位置，
# 最坏情况是"服务起不来，5 分钟后才被发现"。这个 init 在开机 75s 补判一次。
/etc/init.d/probe-watchdog enable >/dev/null 2>&1
echo "  看管对象：campus-guard / diag-log / wb-blackbox / campus-drcom / disguise-gate"
echo "  手工查一轮: sh /usr/libexec/probe-watchdog.sh -v"

say "认证结果"
logread | grep campus-drcom | tail -5

CIP=$(ip -4 addr show dev "$IFACE" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -1)
if [ -z "$CIP" ]; then
    echo "  !! $IFACE 还没拿到地址，检查网线/端口；先不继续"
    exit 1
fi
echo "  校园口地址: $CIP"

if [ "$SWITCH" = "1" ]; then
    say "切换默认出口（带看门狗）"
    /etc/init.d/campus-guard enable >/dev/null 2>&1
    /etc/init.d/campus-guard restart >/dev/null 2>&1
    sleep 3
    # 单出口模型（2026-12）：没有手机热点备用出口，校园口就是唯一默认出口。
    # 所以这里不再改 wan.metric —— 那需要另一个真实存在的出口。
    uci -q set network.campus.metric='0'
    uci -q commit network
    nohup /etc/init.d/network reload >/tmp/install_switch.log 2>&1 &
    sleep 14
    ip route show default | head -3
    code=$(curl -s -m 8 -o /dev/null -w '%{http_code}' https://www.baidu.com)
    echo "  baidu=$code"
    if [ "$code" = "200" ]; then
        echo "  切换成功"
    else
        echo "  !! 校园口没有给出可用出口（baidu=$code）"
        echo "     现在没有备用出口可回退：先确认网线插在 $IFACE、门户能认证，再重试。"
        echo "     要临时恢复其它上网方式，插回原来的 WAN 口并在 LuCI 里重建该接口。"
        exit 1
    fi
else
    echo
    echo "  未切换出口（campus 仍是 metric 10）。确认认证正常后执行："
    echo "    /etc/init.d/campus-guard enable && /etc/init.d/campus-guard start"
    echo "    uci set network.campus.metric='0'; uci commit network"
    echo "    /etc/init.d/network reload"
fi

say "统一开机顺序"
# 顺序散在 6 个 init 里，且 ua3f 是 opkg 装的 —— 一次升级就把 START=99 写回去，
# 于是开机时 LAN 的原始流量会先于伪装出网。这里强制一遍（幂等，升级后可重跑）。
sh /usr/libexec/boot-order.sh 2>/dev/null | sed 's/^/  /'

say "完成"
echo "  日志: logread | grep -E 'campus-drcom|campus-guard|disguise-gate'"
echo "  回滚: uci set network.campus.metric='10'; uci commit network; /etc/init.d/network reload"
echo "  门户屏蔽: uci set firewall.block_portal_lan.enabled='0'; uci commit firewall; /etc/init.d/firewall reload"
echo "  闸门强制开（不推荐）: uci set firewall.disguise_gate=''; uci commit firewall; iptables -F DISGUISE_GATE; iptables -A DISGUISE_GATE -j ACCEPT"
