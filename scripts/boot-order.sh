#!/bin/sh
# boot-order.sh — 开机顺序的唯一出处（幂等，随时可重跑）
#
# 为什么需要专门一个脚本：开机顺序散在 6 个 init 文件里，改一次要记得
# `disable && enable` 才会重命名 /etc/rc.d 的符号链接；UA3F 是 opkg 装的，
# 一次升级就把 START=99 写回去，闸门瞬间失效（LAN 的原始流量会先于 ua3f
# 出网，正是要防的 B 类窗口）。所以把"顺序"收成一处，升级后重跑一次即可。
#
# 目标顺序（数字小的先起）：
#   19 firewall      —— include 在这里把闸门建好（链底 DROP = 默认关）
#   20 network
#   40 disguise-gate —— 闸门进程尽早武装；此时闸门是关的（fail-closed）
#   93 diag-log
#   94 probe-watchdog—— 看门狗先武装，75s 后才开火
#   95 campus-guard  —— 先起看门狗
#   96 campus-drcom  —— 再起认证保活
#   99 ua3f          —— **必须放在最后**，见下面这段
#
# 为什么 ua3f 不能再提前（2026-12-13 实测踩过）：
#   ua3f 的 mangle 规则是它**二进制启动时自己建的**（init 脚本里一条 iptables 都没有），
#   而 fw3 **每次 reload 都会整表重写 mangle**。开机时 br-campus 拿到 DHCP 会触发
#   `Reloading firewall due to ifup of campus` —— 实测落在开机后 14 秒左右。
#   当时把 ua3f 提到 39，规则 7 秒建好、14 秒被冲掉，内网直接断（闸门按设计拦住了，
#   但也把 LAN 一起关了），只能手工重启 ua3f 才恢复。
#   留在 99 就排在那次 reload 之后，规则能活下来 —— 这是这台设备上验证过几周的排法。
#   真要提前，前提是先让闸门具备"按快照重放规则"的能力（已实现），
#   否则不要动这个数字。
#
# 用法：sh /usr/libexec/boot-order.sh [--dry-run]

DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

say() { printf '%s\n' "$*"; }

set_start() {
    _name=$1
    _n=$2
    _f="/etc/init.d/$_name"
    if [ ! -f "$_f" ]; then
        say "skip  $_name（未安装）"
        return 0
    fi
    _cur=$(sed -n 's/^START=//p' "$_f" 2>/dev/null | head -1)

    # 只动"本来就开着"的服务：改 START 不该顺手把一个 disabled 的服务打开。
    # （campus-guard 是否启用是 install.sh 带不带 --switch 决定的，不归这里管）
    _enabled=0
    ls /etc/rc.d/S[0-9]*"$_name" >/dev/null 2>&1 && _enabled=1

    _sname=$(printf 'S%02d%s' "$_n" "$_name")

    if [ "$DRY" = 1 ]; then
        say "would $_name  START=${_cur:-?} -> $_n（enabled=$_enabled，目标链接 $_sname）"
        return 0
    fi

    if [ "$_cur" != "$_n" ]; then
        sed -i "s/^START=.*/START=$_n/" "$_f" || { say "FAIL  $_name 改写失败"; return 1; }
    fi

    # 清掉"名字不对"的旧 S 链接 —— 这一步**每次都要跑**，不能放在"START 没变就返回"
    # 的后面：dup 一旦形成，第二次运行看到 START 已对就早退，脏链接会永远留着。
    # 别指望 enable 会替你删：这个版本（21.02 的 rc.common）的 enable 只建不删，
    # 于是会变成 S39ua3f 与 S99ua3f 并存 —— 开机时同一个服务被拉起两次。
    # 只动 S 链接，K（停止）链接保持原样。
    for _i in /etc/rc.d/S[0-9]*"$_name"; do
        [ -L "$_i" ] || continue
        [ "${_i##*/}" = "$_sname" ] || { rm -f "$_i"; say "rm    $_i（重复/错位的 S 链接）"; }
    done

    # 启用着的服务，确保目标链接在位（enable 会按 START/STOP 重建，幂等）
    if [ "$_enabled" = 1 ]; then
        /etc/init.d/"$_name" enable >/dev/null 2>&1
    fi

    if [ "$_cur" = "$_n" ]; then
        say "ok    $_name  START=$_n"
    else
        say "set   $_name  START=${_cur:-?} -> $_n（enabled=$_enabled）"
    fi
    return 0
}

say "== 开机顺序 =="
set_start disguise-gate 40
set_start diag-log      93
set_start probe-watchdog 94
set_start campus-guard  95
set_start campus-drcom  96
set_start ua3f          99

if [ "$DRY" = 0 ]; then
    say
    say "== /etc/rc.d 现状 =="
    ls -1 /etc/rc.d/ 2>/dev/null \
        | grep -E '^S[0-9]+(ua3f|disguise-gate|diag-log|probe-watchdog|campus-guard|campus-drcom)$' \
        | sed 's/^/  /'
    say
    say "新增的顺序要下次开机才生效；本次想生效见 README「伪装闸门」一节的切换步骤。"
fi
