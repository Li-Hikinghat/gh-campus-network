#!/bin/sh
# wb-blackbox.sh — 断网黑匣子（只读取证）
#
# 设计原则：只读、不碰网络配置、不重启任何服务。
#   - 平时不写盘，只在内存里判异常（无心跳、无日报、无开机记录）
#   - 一旦判定断网/服务消失，抓一次现场到 /overlay/wb-blackbox/last（覆盖式）
#   - 若机器上有 ≥100G 的独立分区，再把这份现场打成高压缩比包追加到那块盘，
#     历史不删；只有该目录超过磁盘容量的 2% 时才删最旧的
#   - 盘在电脑上只挂了子目录时，用 /etc/wb-blackbox.conf 的 ARCHIVE_BASE 指过去
#
# 用法：
#   sh /usr/libexec/wb-blackbox.sh              运行循环（init 拉起）
#   sh /usr/libexec/wb-blackbox.sh snap 原因     手工抓一次现场
#   sh /usr/libexec/wb-blackbox.sh report       看上一次错误 + 归档情况
#   sh /usr/libexec/wb-blackbox.sh clear        清掉本地留存（归档不动）
#   sh /usr/libexec/wb-blackbox.sh disk         打印探测到的大盘与配额
#
# 优雅拉起（默认关闭，需显式开启）：
#   touch /etc/wb-blackbox.heal   -> ua3f 进程消失时自动重启它
#   rm /etc/wb-blackbox.heal      -> 回到纯观察

DIR=/overlay/wb-blackbox
LAST=$DIR/last
# campus-drcom 在认证失败时把门户原始应答留在这里（body/headers/meta），
# 它不在 LAST 里，所以不会被下一次 snapshot 的 rm -rf 抹掉。
AUTH_DIR=$DIR/auth
AUTH_DIR_TMP=/tmp/wb-blackbox-auth
INTERVAL=60
TAIL_LINES=3000
WARMUP=180
SNAP_COOLDOWN=600
HEAL_FLAG=/etc/wb-blackbox.heal
HB=/tmp/wb-blackbox.hb

# 出口探测结果共享（只读方，见 wan-probe.sh）
. /usr/libexec/wan-probe.sh 2>/dev/null

# 探测地址来自 UCI（/etc/config/wan-probe）；读不到就用库里的默认值。
# 这里是"主 备"列表，不是单个 URL —— 主地址没结论时才会用到备地址。
if command -v wan_probe_urls >/dev/null 2>&1; then
    PROBE_URL=$(wan_probe_urls)
fi
[ -n "${PROBE_URL:-}" ] || PROBE_URL=http://connect.rom.miui.com/generate_204

# 大盘判定：容量 ≥ 100G（单位 KB），配额 = 该盘容量的 2%
MIN_DISK_KB=$((100 * 1024 * 1024))
QUOTA_PCT=2

# 归档根目录：留空 = 自动挑 ≥100G 的分区根；
# 若这块盘在电脑上只挂了某个子目录（如 sshfs 挂 /mnt/disk/share），
# 就在 /etc/wb-blackbox.conf 里写 ARCHIVE_BASE=/mnt/disk/share，日志才看得见。
ARCHIVE_BASE=""
[ -f /etc/wb-blackbox.conf ] && . /etc/wb-blackbox.conf

log() { logger -t blackbox "$*"; }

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
defdev() {
    ip route show default 2>/dev/null | awk 'NR==1{print $5}'
}
defgw() {
    ip route show default 2>/dev/null | awk 'NR==1{print $3}'
}
probe() {
    # 读方：campus-guard 每 20s 会把结果写进共享缓存，这里 25s 内直接复用，
    # 免得三个守护脚本各探一次同一个 generate_204（见 wan-probe.sh）
    command -v wan_probe_shared >/dev/null 2>&1 && {
        wan_probe_shared "$PROBE_URL" 6 35
        return
    }
    curl -s -m 6 -o /dev/null -w '%{http_code}' "${PROBE_URL%% *}" 2>/dev/null
}
ct_count() { wc -l < /proc/net/nf_conntrack 2>/dev/null || echo 0; }

# 已留档的认证失败现场份数（两个目录都算）
auth_count() {
    local n=0 ad
    for ad in "$AUTH_DIR" "$AUTH_DIR_TMP"; do
        [ -d "$ad" ] || continue
        n=$((n + $(ls -1 "$ad"/auth-*.meta 2>/dev/null | wc -l)))
    done
    echo "$n"
}

# ---------------- 大盘探测 ----------------
# 输出：<挂载点> <总KB> <可用KB>；没有则空
big_disk() {
    df -P -k 2>/dev/null | awk -v min="$MIN_DISK_KB" '
        NR > 1 && $1 ~ /^\/dev\// && $2 + 0 >= min {
            mp = $6
            if (mp == "/" || mp == "/rom" || mp == "/overlay" || mp == "/tmp" || mp == "/boot") next
            if (mp ~ /^\/(proc|sys|dev)/) next
            print $6, $2, $4
        }' | sort -k3 -nr | head -1
}

# 归档目标：优先用 ARCHIVE_BASE，否则自动挑大盘。输出：<目录> <该文件系统总KB> <可用KB>
archive_target() {
    if [ -n "$ARCHIVE_BASE" ]; then
        [ -d "$ARCHIVE_BASE" ] || mkdir -p "$ARCHIVE_BASE" 2>/dev/null
        if [ -d "$ARCHIVE_BASE" ] && [ -w "$ARCHIVE_BASE" ]; then
            # 盘没挂上时这个路径会退化成 overlay 上的普通目录，归档就悄悄写进闪存了。
            # 用 df 的挂载点识别这种退化——宁可这次不归档，也别默默吃闪存。
            # （这台设备的 busybox 没有 stat，不能比设备号，只能比 mountpoint）
            _bmp=$(df -P "$ARCHIVE_BASE" 2>/dev/null | awk 'NR==2{print $6}')
            _rmp=$(df -P / 2>/dev/null | awk 'NR==2{print $6}')
            if [ -n "$_bmp" ] && [ "$_bmp" = "$_rmp" ]; then
                log "ARCHIVE: $ARCHIVE_BASE 与 / 同文件系统（盘没挂上？），本次不归档"
                return 1
            fi
            set -- $(df -P -k "$ARCHIVE_BASE" 2>/dev/null | awk 'NR==2{print $2, $4}')
            [ -n "$1" ] && { echo "$ARCHIVE_BASE $1 $2"; return 0; }
        fi
    fi
    big_disk
}

# 归档用压缩器：有 xz 用 xz -9e，有 zstd 用 zstd -19，都没有就 gzip -9
comp_cmd() {
    if command -v xz >/dev/null 2>&1; then echo "xz -9e -c|tar.xz"
    elif command -v zstd >/dev/null 2>&1; then echo "zstd -19 -q -c|tar.zst"
    else echo "gzip -9 -c|tar.gz"
    fi
}

# 配额：目录超过大盘容量 QUOTA_PCT% 就删最旧的归档
enforce_quota() {
    adir="$1"; total_kb="$2"
    quota=$((total_kb * QUOTA_PCT / 100))
    used=$(du -sk "$adir" 2>/dev/null | awk '{print $1}')
    used=${used:-0}
    [ "$used" -le "$quota" ] && return 0
    log "QUOTA: $adir ${used}KB > ${quota}KB, pruning oldest"
    # 这里以前是 `while [ used -gt quota ]` + 静默 `rm -f`：
    # rm 一旦失败（只读挂载、文件被占、盘掉线），used 每轮都不变、old 每轮都是同一个，
    # 就是一个真正的死循环；看门狗 420s 后把它重启，重启后照样卡。
    # 现在两条刹车：每轮必须真的变小，否则退出；再加一个硬上限兜底。
    n=0
    while [ "$used" -gt "$quota" ]; do
        # 最新摘要指向的文件不能删，即使单份归档就超了配额。
        old=$(ls -1t "$adir" 2>/dev/null | grep '^wb-blackbox-' | grep -Fvx "$3" | tail -1)
        [ -z "$old" ] && break
        n=$((n + 1))
        if [ "$n" -gt 200 ]; then
            log "QUOTA: gave up after 200 deletes, ${used}KB still > ${quota}KB"
            break
        fi
        before=$used
        rm -f "$adir/$old" 2>/dev/null || log "QUOTA: rm failed: $old"
        used=$(du -sk "$adir" 2>/dev/null | awk '{print $1}')
        used=${used:-0}
        if [ "$used" -ge "$before" ]; then
            log "QUOTA: $old not removable (${before}KB -> ${used}KB), stop pruning"
            break
        fi
    done
}

# 子 shell 内独立清理临时文件，不影响采集循环的变量和信号处理。
archive() (
    reason=$1
    set -- $(archive_target)
    if [ -z "${1:-}" ]; then
        log "ARCHIVE SKIPPED: 没有可用的归档盘（本地那份在 $LAST，仍然可查）"
        exit 1
    fi
    adir="$1/wb-blackbox"; total_kb=$2
    archive_failed() {
        log "ARCHIVE FAILED ($1): $reason"
        exit 1
    }
    mkdir -p "$adir" && [ -w "$adir" ] || archive_failed "目录不可写"
    spec=$(comp_cmd) || archive_failed "选择压缩器"
    comp=${spec%|*}
    ext=${spec#*|}
    case "$ext" in
        tar.xz)  unpack='xz -dc' ;;
        tar.zst) unpack='zstd -q -dc' ;;
        tar.gz)  unpack='gunzip -c' ;;
        *) archive_failed "未知格式 $ext" ;;
    esac
    ts=$(date +%Y%m%d-%H%M%S) || archive_failed "时间戳"
    out="$adir/wb-blackbox-$ts-$reason.$ext"
    [ ! -e "$out" ] || archive_failed "已有同名归档"
    tmp="$adir/.archive.$$"
    summary="$adir/.latest.$$"
    raw=$(mktemp /tmp/wb-blackbox.XXXXXX) || archive_failed "创建临时 tar"
    trap 'rm -f "$raw" "$tmp" "$summary"' EXIT
    trap 'exit 1' HUP INT TERM

    # ash 的管道默认只返回最后一个命令的状态，分步执行才能识别 tar 中途失败。
    # /tmp 是内存盘。回读时复用同一文件，避免再占一份 tar 的空间。
    scrub_dir "$LAST" || archive_failed "快照脱敏"
    [ -s "$LAST/meta.txt" ] || archive_failed "缺少 meta.txt"
    tar -C "$LAST" -cf "$raw" . || archive_failed "tar"
    digest=$(sha256sum < "$raw") || archive_failed "计算校验和"
    $comp < "$raw" > "$tmp" && [ -s "$tmp" ] || archive_failed "压缩 $comp"
    $unpack < "$tmp" > "$raw" || archive_failed "解压 $ext"
    actual=$(sha256sum < "$raw") && [ "$actual" = "$digest" ] || archive_failed "校验和不一致"
    meta=$(tar -xOf "$raw" ./meta.txt) && [ -n "$meta" ] || archive_failed "读取包内 meta.txt"

    # 两个临时文件都准备好以后再发布，任何失败都保留上一份摘要。
    bytes=$(wc -c < "$tmp") || archive_failed "读取归档大小"
    name=${out##*/}
    printf 'archive  : %s\nbytes    : %s\nwritten  : %s\n\n%s\n\n%s\n%s\n' \
        "$name" "$bytes" "$(date '+%F %T %Z')" "$meta" \
        "解包全部: $unpack < '$name' | tar -xf -" \
        "只看日志: $unpack < '$name' | tar -xOf - ./syslog.tail | less" \
        > "$summary" || archive_failed "写入摘要"
    mv "$tmp" "$out" || archive_failed "发布归档"
    [ ! -d "$adir/latest.txt" ] && mv "$summary" "$adir/latest.txt" || archive_failed "归档已保存为 $name，发布摘要失败"
    log "ARCHIVED $reason -> $out ($bytes bytes)"
    enforce_quota "$adir" "$total_kb" "$name"
)

# ---- 归档前擦除（2026-12-13）-----------------------------------------------
# 归档盘通常是 SMB / SSHFS 共享，写到那儿等于给全内网留一份可读副本。而现场快照里
# 有两类东西不适合出门：门户错误页回显的 passwd 字段，以及登录会话的 JSESSIONID。
# 所以落 $LAST 之前统一擦一遍（只动文本文件），归档时再擦一次兜住旧快照。
scrub_dir() {
    local _d _f
    _d=$1
    [ -d "$_d" ] || return 0
    for _f in "$_d"/meta.txt "$_d"/net.txt "$_d"/fw.txt "$_d"/ubus.txt \
              "$_d"/proc.txt "$_d"/dmesg.txt "$_d"/syslog.tail "$_d"/auth.tail \
              "$_d"/auth/*.body "$_d"/auth/*.hdr; do
        [ -s "$_f" ] || continue
        sed -i -e 's/passwd=[^&"'"'"' ]*/passwd=***/g' \
               -e 's/password=[^&"'"'"' ]*/password=***/g' \
               -e 's/pwd=[^&"'"'"' ]*/pwd=***/g' \
               -e 's/JSESSIONID[=:][^;"'"'"' ]*/JSESSIONID=***/g' "$_f" 2>/dev/null || return 1
    done
    return 0
}

# ---------------- 现场快照（本地覆盖式）----------------
snapshot() {
    reason="$1"
    tmp="$DIR/.tmp.$$"
    rm -rf "$tmp"; mkdir -p "$tmp" || return 1

    {
        echo "reason=$reason"
        echo "captured=$(date '+%Y-%m-%d %H:%M:%S %Z')"
        echo "uptime=$(cut -d. -f1 /proc/uptime)s"
        echo "boot=$(date -d "@$(( $(date +%s) - $(cut -d. -f1 /proc/uptime) ))" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
        echo "loadavg=$(cut -d' ' -f1-3 /proc/loadavg)"
        echo "defdev=$(defdev) defgw=$(defgw)"
        echo "l3dev=$(l3dev) ifip=$(iface_ip "$(l3dev)")"
        echo "guard_state=$(cat /tmp/campus-guard.state 2>/dev/null || echo normal)"
        echo "ua3f_pid=$(pidof ua3f)"
        echo "conntrack=$(ct_count)"
        echo "auth_evidence=$(auth_count)"
    } > "$tmp/meta.txt" 2>&1

    logread 2>/dev/null | tail -n "$TAIL_LINES" > "$tmp/syslog.tail" 2>&1

    {
        echo "### ip route"; ip route show 2>&1
        echo; echo "### ip -4 addr"; ip -4 addr show 2>&1
        echo; echo "### ip neigh"; ip neigh show 2>&1
    } > "$tmp/net.txt" 2>&1

    {
        echo "### mangle PREROUTING"; iptables -t mangle -S PREROUTING 2>&1
        echo; echo "### mangle UA3F (counters)"; iptables -t mangle -L UA3F -v -n 2>&1 | head -40
        echo; echo "### filter FORWARD"; iptables -S FORWARD 2>&1 | head -40
        echo; echo "### nat POSTROUTING"; iptables -t nat -S POSTROUTING 2>&1 | head -20
    } > "$tmp/fw.txt" 2>&1

    {
        echo "### campus"; ubus call network.interface.campus status 2>&1
        echo; echo "### wan"; ubus call network.interface.wan status 2>&1
    } > "$tmp/ubus.txt" 2>&1

    {
        echo "### ps"; ps w 2>&1
        echo; echo "### free"; free 2>&1
        echo; echo "### df"; df -h 2>&1
        echo; echo "### ua3f fds"; ls /proc/"$(pidof ua3f)"/fd 2>/dev/null | wc -l
    } > "$tmp/proc.txt" 2>&1

    dmesg 2>/dev/null | tail -n 200 > "$tmp/dmesg.txt" 2>&1
    logread 2>/dev/null | grep -E "ua3f|campus-drcom|campus-guard" | tail -n 200 > "$tmp/auth.tail" 2>&1

    # 认证失败现场：campus-drcom 留档的门户原始应答（body + headers + meta）。
    # 没有它就只能看到"http=200 probe=000"，看不到 AC 到底回了什么。
    for ad in "$AUTH_DIR" "$AUTH_DIR_TMP"; do
        [ -d "$ad" ] || continue
        mkdir -p "$tmp/auth" 2>/dev/null
        cp "$ad"/auth-*.meta "$ad"/auth-*.hdr "$ad"/auth-*.body "$tmp/auth"/ 2>/dev/null
    done
    [ -d "$tmp/auth" ] && [ -z "$(ls -A "$tmp/auth" 2>/dev/null)" ] && rmdir "$tmp/auth" 2>/dev/null

    if [ ! -s "$tmp/meta.txt" ] || ! scrub_dir "$tmp"; then
        rm -rf "$tmp"
        log "SNAPSHOT FAILED: 无法生成或脱敏快照"
        return 1
    fi
    # 本地落盘失败时不能把上一次的现场当成这次的归档。
    prev="$DIR/.prev.$$"
    if [ -d "$LAST" ] && ! mv "$LAST" "$prev"; then
        rm -rf "$tmp"
        log "SNAPSHOT FAILED: 无法移开旧快照"
        return 1
    fi
    if ! mv "$tmp" "$LAST"; then
        [ ! -d "$prev" ] || mv "$prev" "$LAST"
        log "SNAPSHOT FAILED: 无法发布快照"
        return 1
    fi
    rm -rf "$prev"
    log "SNAPSHOT $reason -> $LAST"

    # 大盘存在则追加一份压缩归档（本地那份照样覆盖，不占地方）
    archive "$reason"
}

# ---------------- 主循环 ----------------
run_loop() {
    warmed_up=0
    warmup_waited=0
    fail=0
    prev_guard=0
    prev_ua3f=1
    prev_dev=""
    last_snap_ts=0
    last_snap_reason=""

    d=$(archive_target)
    if [ -n "$d" ]; then
        set -- $d
        _tb=${2:-0}; _fb=${3:-0}
        log "started; archive base=$1 ($((_tb / 1024 / 1024))G total, $((_fb / 1024 / 1024))G free)"
    else
        log "started; no archive target, local overwrite only"
    fi

    while :; do
        now=$(date +%s)
        # 心跳：每轮无条件刷新，probe-watchdog.sh 靠它区分"活着"和"活着但卡死"
        printf '%s\n' "$now" > "$HB" 2>/dev/null
        # 采样前按系统运行时间判定暖机，进程重启不重置，校时也不会让暖机提前结束。
        # 若读不到 uptime，只累计已经完成的 sleep 时间。
        if [ "$warmed_up" -eq 0 ]; then
            sys_up=$(cut -d. -f1 /proc/uptime 2>/dev/null)
            case "$sys_up" in ''|*[!0-9]*) sys_up=$warmup_waited ;; esac
            [ "$sys_up" -ge "$WARMUP" ] && warmed_up=1
        fi

        dev=$(l3dev); dev=${dev:-br-campus}
        gw=$(campus_gw)
        dd=$(defdev)
        pid=$(pidof ua3f)
        ua3f=down; [ -n "$pid" ] && ua3f=up
        st=$(cat /tmp/campus-guard.state 2>/dev/null | tr -d "\r\n"); st=${st:-normal}

        code=$(probe)
        code=${code:-000}

        if [ "$warmed_up" -eq 1 ]; then
            snap=""
            case "$code" in
                204|302|200) fail=0 ;;
                *)
                    fail=$((fail + 1))
                    [ "$fail" -ge 2 ] && snap="probe-$code"
                    ;;
            esac

            [ "$st" = degraded ] && [ "$prev_guard" -eq 0 ] && snap=degraded-enter
            [ "$ua3f" = down ] && [ "$prev_ua3f" -eq 1 ] && snap=ua3f-down
            [ -n "$dd" ] && [ -n "$prev_dev" ] && [ "$dd" != "$prev_dev" ] && snap="route-shift-$prev_dev-to-$dd"

            if [ -n "$snap" ]; then
                # 冷却必须是**全局**的，不能按原因分别算：
                # 抖动时 probe-000 和 route-shift-xxx 会交替出现，两条原因不同 ->
                # 按原因冷却等于没有冷却 -> 每 60s 往闪存写一份 840KB 的现场。
                if [ "$last_snap_ts" -gt 0 ] && [ $((now - last_snap_ts)) -lt "$SNAP_COOLDOWN" ]; then
                    :
                else
                    snapshot "$snap"
                    last_snap_ts=$now
                    last_snap_reason=$snap
                fi
            fi

            # 优雅拉起：仅在显式开启且进程确实消失时动作
            if [ "$ua3f" = down ] && [ -f "$HEAL_FLAG" ]; then
                log "HEAL: ua3f down, restarting"
                /etc/init.d/ua3f restart >/dev/null 2>&1
            fi

            # 暖机后才更新边沿基线，首次采样仍存在的故障不会被开机状态吞掉。
            prev_guard=$([ "$st" = degraded ] && echo 1 || echo 0)
            prev_ua3f=$([ "$ua3f" = up ] && echo 1 || echo 0)
            prev_dev=$dd
        fi

        if sleep "$INTERVAL" && [ "$warmed_up" -eq 0 ]; then
            warmup_waited=$((warmup_waited + INTERVAL))
        fi
    done
}

# ---------------- 报表 ----------------
report() {
    echo "=== 上一次错误（本地 /overlay）==="
    if [ -d "$LAST" ]; then
        cat "$LAST/meta.txt" 2>/dev/null
        echo
        ls -la "$LAST"
    else
        echo "没有留存错误（一切正常）"
    fi

    echo
    echo "=== 归档盘 ==="
    d=$(archive_target)
    if [ -z "$d" ]; then
        echo "未发现 ≥100G 分区（也没配 ARCHIVE_BASE），仅本地覆盖，无归档"
        return
    fi
    set -- $d
    base=$1; total_kb=$2; avail_kb=$3
    adir="$base/wb-blackbox"
    [ -n "$ARCHIVE_BASE" ] && echo "来源: ARCHIVE_BASE（/etc/wb-blackbox.conf）"
    echo "盘: $base  容量: $((total_kb / 1024 / 1024))G  可用: $((avail_kb / 1024 / 1024))G"
    echo "配额(${QUOTA_PCT}%): $((total_kb * QUOTA_PCT / 100 / 1024))MB"
    if [ -d "$adir" ]; then
        echo "归档数: $(ls -1 "$adir" 2>/dev/null | grep -c '^wb-blackbox-')  占用: $(du -sh "$adir" 2>/dev/null | awk '{print $1}')"
        ls -lht "$adir" 2>/dev/null | head -8
    else
        echo "归档目录尚未创建"
    fi
}

case "$1" in
    snap)   snapshot "${2:-manual}" ;;
    report) report ;;
    disk)   archive_target ;;
    clear)  rm -rf "$LAST" "$DIR"/.tmp.* "$AUTH_DIR" "$AUTH_DIR_TMP" 2>/dev/null; echo "cleared (archives kept)" ;;
    *)      run_loop ;;
esac
