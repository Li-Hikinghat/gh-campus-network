#!/bin/sh
# 校园网自动认证 —— 一键安装（默认只安装，不切换出口）
#
# 用法:
#   sh install.sh <账号> <密码> --vlan <楼栋VLAN> [--switch] [--dry-run]
#                 [--iface eth0.2] [--acname hhxy] [--acip 1.1.1.1] [--portal http://1.1.1.1:8888]
#
#   --vlan     必填。从门户跳转的 302 Location 里取（`vlan=` 后面那串四位数字），
#              每栋楼不同，本文档不写具体值
#   --switch   启动看门狗后试切校园口，验证失败则恢复切换前的路由设置
#   --dry-run  只做只读检查并打印将要执行的步骤（凭据打码），不写任何文件/配置
#   --acip     AC（网关）地址；不给就取 --portal 里的 IP，再退回 1.1.1.1
#
# 不带 --switch 时保留已有接口设置，新建接口不接收默认路由。
# 两种安装方式都会阻断未认证的 LAN 外发，包括其他 WAN。请从有线 LAN 操作。

set -u

USERID=""
PASSWD=""
SWITCH=0
IFACE=""
ACNAME=hhxy
ACIP=1.1.1.1
ACIP_SET=0
VLAN=""
PORTAL=http://1.1.1.1:8888
DRY_RUN=0

usage() {
    sed -n '2,14p' "$0"
    exit "${1:-0}"
}

require_value() { # require_value <option> <count-of-remaining-args>
    [ "$2" -ge 2 ] || { echo "install.sh: $1 requires a value" >&2; usage 64; }
}

while [ $# -gt 0 ]; do
    case "$1" in
        --switch) SWITCH=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --iface)  require_value "$1" $#; IFACE=$2; shift 2 ;;
        --acname) require_value "$1" $#; ACNAME=$2; shift 2 ;;
        --acip)   require_value "$1" $#; ACIP=$2; ACIP_SET=1; shift 2 ;;
        --vlan)   require_value "$1" $#; VLAN=$2; shift 2 ;;
        --portal) require_value "$1" $#; PORTAL=$2; shift 2 ;;
        -h|--help) usage 0 ;;
        -*) echo "install.sh: unknown option: $1" >&2; usage 64 ;;
        *) if [ -z "$USERID" ]; then USERID=$1
           elif [ -z "$PASSWD" ]; then PASSWD=$1
           else echo "install.sh: too many arguments" >&2; usage 64; fi
           shift ;;
    esac
done

{ [ -n "$USERID" ] && [ -n "$PASSWD" ]; } || { echo "install.sh: 缺少账号或密码" >&2; usage 64; }
[ -n "$VLAN" ] || { printf '\n!! 缺少 --vlan：从门户跳转的 302 Location 里取（vlan= 后面那串数字），每栋楼不同\n' >&2; exit 64; }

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

# 结构化安装摘要：每步一行 step=... status=... ts=...（不含账号明文/密码）
# 干跑不写任何文件（摘要丢到 /dev/null），只有实跑才落 /tmp/campusnet-install-summary。
if [ "$DRY_RUN" = 1 ]; then
    SUMMARY=${INSTALL_SUMMARY:-/dev/null}
else
    SUMMARY=${INSTALL_SUMMARY:-/tmp/campusnet-install-summary}
fi
summary_step() { # summary_step <step> <status|ok|failed|skipped> [detail]
    printf 'step=%s status=%s ts=%s %s\n' "$1" "$2" "$(date +%s)" "${3:-}" >> "$SUMMARY" 2>/dev/null
}
mask_id() {
    mask_src=${1:-}
    if [ -z "$mask_src" ]; then printf '(empty)'
    else printf '%s***' "$(printf '%s' "$mask_src" | cut -c1)"; fi
}
die() {
    printf '\n!! %s\n' "$*" >&2
    summary_step failed failed "$*"
    exit 1
}
: > "$SUMMARY" 2>/dev/null
summary_step start ok "iface=${IFACE:-auto} vlan=$VLAN user=$(mask_id "$USERID") switch=$SWITCH dry_run=$DRY_RUN"

say "环境检查"
[ -f /etc/openwrt_release ] || die "这不是 OpenWrt 系统"
. /etc/openwrt_release
echo "  $DISTRIB_DESCRIPTION ($DISTRIB_TARGET / $DISTRIB_ARCH)"
for cmd in uci ubus ip curl fw3 iptables ipset; do
    command -v "$cmd" >/dev/null || die "缺少 $cmd，无法建立 LAN 阻断规则"
done
if [ -d /proc/sys/net/ipv6 ]; then
    command -v ip6tables >/dev/null || die "IPv6 已启用，但缺少 ip6tables"
fi
for lib in wan-probe.sh urandom.sh net-state.sh net-lib.sh lan-gate.sh monitor-jump.sh \
           net-guardian.sh guardian-gate.init guardian-check.init guardian-guard.init \
           guardian-box.init guardian-gate.dsh; do
    [ -s "$HERE/$lib" ] || die "缺少 $lib，请上传完整的 scripts/ 目录"
done
. "$HERE/lan-gate.sh" || die "无法读取 LAN 阻断规则"
lg_check_offload || die "检测到流量分载或 HNAT，已有连接可能绕开阻断。请先核对加速设置"
lg_lan && [ "$LG_IF" = "$(lg_device lan)" ] || die "无法确认当前 LAN 接口和 IPv4 地址"
pending=$(uci -q changes firewall) || die "无法读取 firewall 配置"
[ -z "$pending" ] || die "firewall 有待应用的改动，请先处理后再安装"

# 不把 LuCI 尚未应用的改动一起提交，也不把已有的桥接接口改回物理口。
pending=$(uci -q changes network) || die "无法读取 network 配置"
[ -z "$pending" ] || die "network 有待应用的改动，请先处理后再安装"
if section=$(uci -q get network.campus); then
    [ "$section" = interface ] || die "network.campus 已被其他类型的配置占用"
    device=$(uci -q get network.campus.device || uci -q get network.campus.ifname) || die "无法确定已有 campus 设备"
    [ -n "$device" ] || die "已有 campus 未指定设备"
    [ -z "$IFACE" ] || [ "$IFACE" = "$device" ] || die "campus 已使用 $device，拒绝改为 $IFACE"
    IFACE=$device
    NEW_CAMPUS=0
else
    IFACE=${IFACE:-eth0.2}
    NEW_CAMPUS=1
fi
[ -d "/sys/class/net/$IFACE" ] || die "接口 $IFACE 不存在，请核对校园口设备"
summary_step env-check ok "iface=$IFACE campus=$( [ "$NEW_CAMPUS" = 1 ] && echo new || echo existing ) user=$(mask_id "$USERID") vlan=$VLAN acip=$ACIP acname=$ACNAME portal=$PORTAL"

if [ "$DRY_RUN" = 1 ]; then
    say "干跑（--dry-run）：只做只读检查，不修改任何文件/配置"
    echo "  campus 接口: $IFACE（$([ "$NEW_CAMPUS" = 1 ] && echo 新建 || echo 保留现有)）"
    echo "  凭据: user=$(mask_id "$USERID") password=***（写入 /etc/config/campus-drcom，0600）"
    echo "  门户/AC: portal=$PORTAL acip=$ACIP acname=$ACNAME vlan=$VLAN"
    echo "  将安装脚本到 /usr/libexec 与 /etc/init.d（campus-drcom、guardian-*）"
    echo "  将写 wan-probe 探测地址（若 /etc/config/wan-probe 不存在）"
    echo "  将设置 firewall.block_portal_lan（$ACIP:$PPORT REJECT）与 guardian_gate include"
    echo "  将禁用空转服务开机自启（已装的）"
    [ "$SWITCH" = 1 ] && echo "  将试切默认出口到 $IFACE（带看门狗，失败自动回滚）" || echo "  不切换默认出口"
    echo "  将写 cron 看门狗条目: */5 * * * * /usr/libexec/net-guardian.sh check"
    echo "  可选: scripts/firewall.dsh 封 Teredo 不在安装器内，手工步骤见 SKILL.md"
    summary_step dry-run ok "no files changed"
    exit 0
fi

say "备份 /etc/config/network"
cp -p /etc/config/network "/etc/config/network.bak.$TS" || die "备份 network 失败"
# network 里可能有 PPPoE 账号口令；备份留在 /etc/config 就会跟着 sysupgrade
# 和"配置导出"一起走，所以副本也按凭据文件对待，确认没问题后删掉。
chmod 600 "/etc/config/network.bak.$TS" || die "无法限制备份文件权限"
echo "  -> /etc/config/network.bak.$TS（600，确认无误后删除）"
summary_step backup ok "file=/etc/config/network.bak.$TS"

say "安装脚本"
install_script() {
    cp "$HERE/$1" "$2" && chmod 755 "$2" || die "安装 $1 失败"
}
mkdir -p /usr/libexec/monitor-jump || die "无法创建跳转站点目录"
install_script monitor-jump.sh /usr/libexec/monitor-jump/jump
for lib in wan-probe.sh urandom.sh net-state.sh net-lib.sh boot-order.sh lan-gate.sh; do
    install_script "$lib" "/usr/libexec/$lib"
done
install_script campus-drcom.sh /usr/libexec/campus-drcom.sh
install_script campus-drcom.init /etc/init.d/campus-drcom
# 四个看护角色（闸门 / 进程看门狗 / 出口看门狗 / 黑匣子）合并成一个脚本，
# 但开机顺序和独立重启还得保留，所以各配一个薄 init.d 包装。
install_script net-guardian.sh /usr/libexec/net-guardian.sh
for svc in guardian-gate guardian-check guardian-guard guardian-box; do
    install_script "$svc.init" "/etc/init.d/$svc"
done
install_script portal-block.dsh /etc/portal-block.dsh
install_script guardian-gate.dsh /etc/guardian-gate.dsh
summary_step install-scripts ok "libexec=/usr/libexec init=/etc/init.d"

say "迁移旧看护服务（四个看门狗已合并改名）"
# 旧名服务和新名服务会抢同一份 ipset 许可、各写各的心跳文件，必须先停再删。
# 顺序：停旧服务 → 换 fw3 include → 搬数据与配置 → 删旧文件。
# 任何一步失败都只影响"旧文件还留着"，不会出现"旧闸门停了、新闸门还没建"的空档：
# 下面的"先阻断 LAN 外发"紧接着就会 arm 新闸门。
for old_service in disguise-gate campus-guard wb-blackbox probe-watchdog; do
    if [ -x "/etc/init.d/$old_service" ]; then
        /etc/init.d/"$old_service" stop >/dev/null 2>&1
        /etc/init.d/"$old_service" disable >/dev/null 2>&1
        rm -f "/etc/init.d/$old_service"
        echo "  已停用并删除 /etc/init.d/$old_service"
    fi
    rm -f /etc/rc.d/*"$old_service" "/usr/libexec/$old_service.sh" 2>/dev/null
done
if uci -q get firewall.disguise_gate >/dev/null 2>&1; then
    uci -q delete firewall.disguise_gate && uci -q commit firewall &&
        echo "  已删除旧的 firewall.disguise_gate include"
fi
rm -f /etc/disguise-gate.dsh

# 数据与配置改名：只在新名字不存在时搬，避免覆盖已有内容
move_once() {
    if [ -f "$1" ] && [ ! -e "$2" ]; then
        mv "$1" "$2" && echo "  已迁移 $1 -> $2"
    fi
    return 0
}
[ -d /overlay/wb-blackbox ] && [ ! -d /overlay/guardian-box ] &&
    mv /overlay/wb-blackbox /overlay/guardian-box && echo "  已迁移 /overlay/wb-blackbox -> /overlay/guardian-box"
move_once /etc/wb-blackbox.conf /etc/guardian-box.conf
move_once /etc/wb-blackbox.heal /etc/guardian-box.heal
move_once /etc/probe-watchdog.conf /etc/guardian-check.conf
# 旧配置键没有角色前缀，改名后会被新脚本忽略，这里一并改成 BOX_*
if [ -f /etc/guardian-box.conf ]; then
    sed -i \
        -e 's/^ARCHIVE_BASE=/BOX_ARCHIVE_BASE=/' \
        -e 's/^INTERVAL=/BOX_INTERVAL=/' \
        -e 's/^TAIL_LINES=/BOX_TAIL_LINES=/' \
        -e 's/^WARMUP=/BOX_WARMUP=/' \
        -e 's/^SNAP_COOLDOWN=/BOX_SNAP_COOLDOWN=/' \
        -e 's/^MIN_DISK_KB=/BOX_MIN_DISK_KB=/' \
        -e 's/^QUOTA_PCT=/BOX_QUOTA_PCT=/' \
        -e 's/^HEAL_FLAG=\/etc\/wb-blackbox\.heal/BOX_HEAL_FLAG=\/etc\/guardian-box.heal/' \
        -e 's/^HEAL_FLAG=/BOX_HEAL_FLAG=/' \
        /etc/guardian-box.conf
fi
if [ "$(uci -q get campus-drcom.main.auth_dir)" = /overlay/wb-blackbox/auth ]; then
    uci -q set campus-drcom.main.auth_dir=/overlay/guardian-box/auth
    uci -q commit campus-drcom
    echo "  已更新 campus-drcom 的留档目录"
fi
# 归档目录与归档文件名跟着改名（电脑上看到的名字也一起换）
if [ -f /etc/guardian-box.conf ]; then
    archive_base=$(sed -n 's/^BOX_ARCHIVE_BASE=//p' /etc/guardian-box.conf | tail -1 | tr -d "\"'\r")
    if [ -n "$archive_base" ] && [ -d "$archive_base/wb-blackbox" ] && [ ! -d "$archive_base/guardian-box" ]; then
        mv "$archive_base/wb-blackbox" "$archive_base/guardian-box" &&
            echo "  已迁移归档目录 $archive_base/wb-blackbox -> guardian-box"
    fi
    if [ -n "$archive_base" ] && [ -d "$archive_base/guardian-box" ]; then
        for old_archive in "$archive_base"/guardian-box/wb-blackbox-*; do
            [ -e "$old_archive" ] || continue
            new_archive="$archive_base/guardian-box/guardian-box-${old_archive##*/wb-blackbox-}"
            [ -e "$new_archive" ] && continue
            mv "$old_archive" "$new_archive"
        done
        [ -f "$archive_base/guardian-box/latest.txt" ] &&
            sed -i 's/wb-blackbox-/guardian-box-/g' "$archive_base/guardian-box/latest.txt" 2>/dev/null
        echo "  已改名归档文件"
    fi
fi
# /tmp 里的旧心跳、旧状态、旧锁：改名后没人再读，留着只会误导排查
rm -f /tmp/campus-guard.* /tmp/wb-blackbox.* /tmp/disguise-gate.* /tmp/probe-watchdog.* 2>/dev/null

say "先阻断 LAN 外发，保留路由器认证和 LAN 管理"
# 先挂钩再改网络。失败时保留暂停标记，重跑成功后才允许重新探测。
: > "$LG_HOLD" || die "无法暂停放行"
/usr/libexec/net-guardian.sh gate arm || die "无法建立 LAN 阻断规则，请先断开校园出口并检查防火墙依赖"
uci -q set firewall.guardian_gate=include &&
uci -q set firewall.guardian_gate.type='script' &&
uci -q set firewall.guardian_gate.path='/etc/guardian-gate.dsh' &&
uci -q set firewall.guardian_gate.enabled='1' &&
uci -q set firewall.guardian_gate.reload='1' &&
uci -q commit firewall || die "无法保存 LAN 阻断规则"
summary_step gate-arm ok "include=/etc/guardian-gate.dsh"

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
echo "  user=$(mask_id "$USERID")  acip=$ACIP  acname=$ACNAME  vlan=$VLAN"
summary_step credentials ok "user=$(mask_id "$USERID") file=/etc/config/campus-drcom"

say "写探测地址（/etc/config/wan-probe，主 + 备）"
# 探测地址只在这一处：出口看门狗 / campus-drcom / 黑匣子 / diag-log 都读它。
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
echo "  改完要 /etc/init.d/guardian-guard restart（长驻脚本启动时只读一次）"

if [ "$NEW_CAMPUS" = 1 ]; then
    say "新建 campus 接口（不接收默认路由）"
    # 单靠 metric 10 仍会抢在 metric 20 的 WAN 前面。
    uci -q set network.campus=interface &&
    uci -q set network.campus.proto='dhcp' &&
    uci -q set network.campus.device="$IFACE" &&
    uci -q set network.campus.defaultroute='0' &&
    uci -q commit network || {
        uci -q revert network.campus
        die "创建 campus 失败，未应用网络"
    }
else
    say "保留现有 campus 接口配置（$IFACE）"
fi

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
uci -q commit firewall || die "保存防火墙配置失败"
echo "  LAN -> $ACIP:$PPORT  REJECT（独立于未认证时的全出口阻断）"
summary_step portal-block ok "rule=block_portal_lan dest=$ACIP:$PPORT"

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

if [ "$NEW_CAMPUS" = 1 ]; then
    say "应用新接口"
    /etc/init.d/network reload >/tmp/install_net.log 2>&1 || die "网络重载失败，见 /tmp/install_net.log"
    sleep 12
fi

say "应用防火墙并检查 LAN 阻断规则"
check_gate() {
    /usr/libexec/net-guardian.sh gate check && return 0
    /usr/libexec/net-guardian.sh gate arm || die "LAN 阻断规则缺失，请断开校园出口并检查防火墙"
    die "重载后阻断规则缺失，已重新阻断，请检查 fw3 include"
}
/etc/init.d/firewall reload || { check_gate; die "防火墙重载失败"; }
check_gate
/etc/init.d/guardian-gate enable && /etc/init.d/guardian-gate restart || die "启动闸门失败"
echo "  LAN 外发暂停，等待安装完成后重新确认校园口认证和本机处理状态"

say "启动认证保活"
/etc/init.d/campus-drcom enable >/dev/null 2>&1
/etc/init.d/campus-drcom restart >/dev/null 2>&1
sleep 8
if pgrep -f campus-drcom.sh >/dev/null; then echo "  campus-drcom: running"; summary_step campus-drcom ok running; else echo "  campus-drcom: NOT running"; summary_step campus-drcom failed not_running; fi

say "启动黑匣子（只读采样，不动网络）"
# 只在出错时抓一次现场到 /overlay/guardian-box/last，平时不写盘；
# 不碰路由/防火墙，不重启任何服务，断网也能事后查因。
/etc/init.d/guardian-box enable >/dev/null 2>&1
/etc/init.d/guardian-box restart >/dev/null 2>&1
sleep 2
if pgrep -f 'net-guardian.sh box' >/dev/null; then echo "  guardian-box: running"; else echo "  guardian-box: NOT running"; fi
echo "  看现场: sh /usr/libexec/net-guardian.sh box report"

say "装进程看门狗（cron 每 5 分钟 + 开机 75s 补一轮）"
# procd 只认"进程退出"，认不出"进程还在、循环卡死"——这一块靠心跳文件补。
#
# 闸门只有 procd 常驻的 run 一个评估入口。旧版会再写一条每分钟的
# `disguise-gate.sh once` 自检；两套评估并发时撞 iptables 锁会误关闸，
# 已移除（同时顺手把旧机子上的残留行过滤掉）。进程死了由上面的看门狗兜底。
CRON_WD='*/5 * * * * /usr/libexec/net-guardian.sh check'
( crontab -l 2>/dev/null | grep -vE 'probe-watchdog\.sh|disguise-gate\.sh|net-guardian\.sh'
  echo "$CRON_WD" ) | crontab -
if crontab -l 2>/dev/null | grep -q 'net-guardian\.sh check'; then
    echo "  已写入 crontab（看门狗 5min）"
else
    echo "  !! crontab 写入失败，看门狗不会自动跑"
fi
# 开机补一轮：cron 在 S50 才起，第一轮实际落在开机后 0–5 分钟的随机位置，
# 最坏情况是"服务起不来，5 分钟后才被发现"。这个 init 在开机 75s 补判一次。
/etc/init.d/guardian-check enable >/dev/null 2>&1
echo "  看管对象：guardian-guard / diag-log / guardian-box / campus-drcom / guardian-gate"
echo "  手工查一轮: sh /usr/libexec/net-guardian.sh check -v"

say "认证结果"
logread | grep campus-drcom | tail -5

CIP=$(ip -4 addr show dev "$IFACE" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -1)
if [ -z "$CIP" ]; then
    echo "  !! $IFACE 还没拿到地址，检查网线/端口；先不继续"
    exit 1
fi
echo "  校园口地址: $CIP"

# 只恢复本次试切涉及的两个选项。原来没有设置的选项要删除，不能猜一个 metric。
restore_option() {
    if [ -n "$2" ]; then
        uci -q set "$1=$2"
    elif uci -q get "$1" >/dev/null; then
        uci -q delete "$1"
    fi
}

rollback_switch() {
    trap - EXIT
    trap '' HUP INT TERM
    if [ "$ROUTE_CHANGED" = 1 ]; then
        if restore_option network.campus.metric "$OLD_METRIC" &&
           restore_option network.campus.defaultroute "$OLD_DEFAULT" &&
           uci -q commit network && /etc/init.d/network reload >/tmp/install_rollback.log 2>&1; then
            echo "  已恢复切换前的 campus 路由设置，请确认原线路可用。" >&2
        else
            echo "  !! 自动回滚失败，请从 LAN 核对当前路由和 /etc/config/network.bak.$TS" >&2
        fi
    fi
    if [ "$GUARD_RUNNING" = 0 ]; then
        /etc/init.d/guardian-guard stop || echo "  !! 停止看门狗失败" >&2
    fi
    exit 1
}

guard_running() {
    ubus call service list '{"name":"guardian-guard"}' 2>/dev/null | grep -q '"running": *true'
}

if [ "$SWITCH" = 1 ]; then
    say "试切默认出口（带看门狗）"
    pending=$(uci -q changes network) || die "无法读取 network 配置"
    [ -z "$pending" ] || die "有新的 network 改动，取消切换"
    OLD_METRIC=$(uci -q get network.campus.metric)
    OLD_DEFAULT=$(uci -q get network.campus.defaultroute)
    ROUTE_CHANGED=0
    GUARD_RUNNING=0
    guard_running && GUARD_RUNNING=1
    trap rollback_switch EXIT
    trap 'exit 1' HUP INT TERM
    # 升级时也必须加载新版探测逻辑，旧进程不会签发认证许可。
    /etc/init.d/guardian-guard restart || die "看门狗启动失败，取消切换"
    sleep 3
    guard_running || die "看门狗未运行，取消切换"
    check_gate

    ROUTE_CHANGED=1
    uci -q set network.campus.metric='0' &&
    uci -q set network.campus.defaultroute='1' &&
    uci -q commit network || die "写入路由设置失败"
    /etc/init.d/network reload >/tmp/install_switch.log 2>&1 || die "网络重载失败，见 /tmp/install_switch.log"
    sleep 14
    # 另一条 WAN 也可能返回 200。默认路由和实际发请求的接口都必须是校园口。
    default_dev=$(ip -4 route show default | awk 'NR==1 {for (i=1;i<NF;i++) if ($i=="dev") {print $(i+1); exit}}')
    [ "$default_dev" = "$IFACE" ] || die "当前默认出口为 ${default_dev:-无}，预期为 $IFACE"
    code=$(curl -4 --interface "$IFACE" --noproxy '*' -s -m 8 -o /dev/null -w '%{http_code}' https://www.baidu.com) &&
        [ "$code" = 200 ] || die "校园口联网检查失败（HTTP ${code:-000}）"
    guard_running || die "看门狗已退出"
    check_gate
    /etc/init.d/guardian-guard enable || die "看门狗自启设置失败"
    trap - EXIT HUP INT TERM
    echo "  切换成功，默认出口为 $IFACE"
    summary_step route-switch ok "iface=$IFACE"
else
    /etc/init.d/guardian-guard enable && /etc/init.d/guardian-guard restart || die "看门狗启动失败"
    sleep 3
    guard_running || die "看门狗未运行"
    check_gate
    echo "  未切换出口。若校园口不是默认出口，LAN 将保持阻断。"
    summary_step route-switch skipped "no --switch"
fi
# 只解除安装暂停，不直接放行。两份许可必须从头取得。
lg_revoke && rm -f "$LG_HOLD" || die "无法结束安装暂停，请检查 ipset 和临时目录"

say "统一开机顺序"
# 顺序散在 6 个 init 里，且 ua3f 是 opkg 装的 —— 一次升级就把 START=99 写回去，
# 于是开机时 LAN 的原始流量会先于伪装出网。这里强制一遍（幂等，升级后可重跑）。
sh /usr/libexec/boot-order.sh 2>/dev/null | sed 's/^/  /'

say "完成"
echo "  日志: logread | grep -E 'campus-drcom|guardian-guard|guardian-gate'"
echo "  网络配置备份: /etc/config/network.bak.$TS（手动回滚前请确认原线路仍可用）"
echo "  查看认证和转发状态: sh /usr/libexec/net-guardian.sh gate status"
echo "  未认证时只在面板可用时引导普通 HTTP 到 /monitor/，否则丢弃 LAN 外发。"
echo "  可选加固: scripts/firewall.dsh（封 Teredo UDP 3544）不会自动装，手工步骤见 SKILL.md"
echo "  安装摘要: $SUMMARY"
summary_step complete ok "summary=$SUMMARY"
