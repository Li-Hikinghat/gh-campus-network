#!/bin/sh
# Dr.COM (城市热点) webauth auto-login keeper for this campus portal.
# Verified live against http://1.1.1.1:8888/webauth.do
#   1) GET  /webauth.do?<gateway params>          -> JSESSIONID cookie
#   2) POST /webauth.do;JSESSIONID-BOSS-0=<sid>?<gateway params>
#      with userId / passwd / wlanuserip / wlanacname / wlanacip / mac / vlan
#   3) success == captive-portal probe returns 204 instead of 302
# The portal route is pinned via the campus interface, so this works even when
# the default route currently points at the hotspot.
# Credentials are re-read from UCI every cycle, so changing them in
# /etc/config/campus-drcom takes effect within one interval - no restart needed.

NAME=campus-drcom

# 失败现场留档：门户应答每次都写到 /tmp/$NAME.last，而 /tmp 是 tmpfs，
# 下一次登录（哪怕是几小时后的成功登录）就会把它覆盖掉 —— 2026-12-11 那次
# "登录返回 200 但不放行"的原始应答就是这么永久丢失的。所以认证失败时
# 另存一份到 flash，由 wb-blackbox 打包带走。
AUTH_DIR_DEFAULT=/overlay/wb-blackbox/auth
AUTH_DIR_FALLBACK=/tmp/wb-blackbox-auth
AUTH_KEEP=5

# 出口探测结果共享（本脚本是"读方"：周期检查复用 campus-guard 的结果，
# 只有登录后的确认和 once 模式才自己真探，见下面的 probe / probe_shared）
. /usr/libexec/wan-probe.sh 2>/dev/null
. /usr/libexec/lan-gate.sh || exit 1

get() { uci -q get "$NAME.main.$1"; }

load_creds() {
    IFACE=$(get iface);            IFACE=${IFACE:-eth0.2}
    # 跟随 netifd 实际把校园网 L3 挂在哪（eth0.2 或桥接后的 br-campus）
    L3=$(ubus call network.interface.campus status 2>/dev/null \
        | sed -n 's/.*"l3_device": "\([^"]*\)".*/\1/p' | head -1)
    [ -n "$L3" ] && IFACE=$L3
    PORTAL=$(get portal);          PORTAL=${PORTAL:-http://1.1.1.1:8888}
    ACIP=$(get acip);              ACIP=${ACIP:-1.1.1.1}
    ACNAME=$(get acname);          ACNAME=${ACNAME:-hhxy}
    VLAN=$(get vlan);              VLAN=${VLAN:-}
    USERID=$(get user)
    PASSWORD=$(get password)
    # Windows 粘贴带出的 CR 会成为口令的一部分（编码成 %0D），门户只回"登录失败"，
    # 而日志里看起来一切正常 —— 静默且极难查，所以这里直接去掉。
    USERID=$(printf '%s' "$USERID" | tr -d '\r')
    PASSWORD=$(printf '%s' "$PASSWORD" | tr -d '\r')
    # 探测地址统一由 /etc/config/wan-probe 提供（主 + 备），见 wan-probe.sh。
    # 旧选项 campus-drcom.main.check_url 已废弃：两个来源并存时，一旦值不一致，
    # 缓存键就对不上，四个脚本的共享会静默失效 —— 所以只留一个来源。
    if command -v wan_probe_urls >/dev/null 2>&1; then
        CHECK_URLS=$(wan_probe_urls)
    fi
    [ -n "${CHECK_URLS:-}" ] || CHECK_URLS=http://connect.rom.miui.com/generate_204
    INTERVAL=$(get interval);      INTERVAL=${INTERVAL:-60}
    RETURN_URL=$(get return_url);  RETURN_URL=${RETURN_URL:-http://connect.rom.miui.com/}
    ENABLED=$(get enabled);        ENABLED=${ENABLED:-1}
    # 宵禁/夜间断网：在这段时间内不尝试登录（避免整夜重试触发门户风控），
    # 只做连通性探测，时间一到立刻恢复正常节奏。格式 HHMM，留空 = 不启用。
    QUIET_START=$(get quiet_start)
    QUIET_END=$(get quiet_end)
    # 连续失败多少次之后，把重试上限拉长到 30 分钟
    MAX_FAIL=$(get max_fail);      MAX_FAIL=${MAX_FAIL:-8}
}

log() {
    logger -t "$NAME" "$*"
    echo "$(date '+%F %T') $*"
}

# ---- 凭据卫生（2026-12-13）-------------------------------------------------
# 这份脚本是设备上唯一持有校园网口令的地方，口令只允许存在于本进程内存里：
#
#   · **不进 argv**：`--data-urlencode "passwd=$PASSWORD"` 会让口令出现在 curl
#     的 command line 里，同机任意进程 `ps w` 都能读到（busybox ps 不遮挡 argv）。
#     现在改成把表单字段写成 curl 的**配置文件**，用 `-K -` 从管道喂进去：
#     curl 仍然负责 percent-encoding（与 --data-urlencode 同一语义），
#     而 argv 里只剩 URL 和不含凭据的选项。
#   · **不落 /tmp**：配置文件走管道，不生成临时文件；/tmp 里的 .last/.hdr 只有
#     门户的应答，没有请求体。
#   · **不进日志**：syslog 里的账号打码（1341****964），完整学号不再留痕。
#
# 代价：curl 必须支持 `-K -`（7.16+ 一直有）。若哪天真不支持，症状是登录失败、
# http=none —— 那是显式失败，不会把口令退回 argv 悄悄泄露。
mask_id() {
    local _s _n
    _s=$1
    _n=${#_s}
    if [ "$_n" -lt 8 ]; then
        printf '***'
    else
        printf '%s****%s' "$(printf '%s' "$_s" | cut -c1-4)" \
                          "$(printf '%s' "$_s" | cut -c$((_n - 2))-"$_n")"
    fi
}

# curl -K 的引号内转义：反斜杠与双引号
cfg_val() {
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

# 表单：只写进管道，不落盘、不进 argv。参数显式传，不依赖调用者的 local。
post_config() {
    local _ip=$1 _mac=$2
    printf 'data-urlencode = "userId=%s"\n'      "$(cfg_val "$USERID")"
    printf 'data-urlencode = "passwd=%s"\n'      "$(cfg_val "$PASSWORD")"
    printf 'data-urlencode = "wlanuserip=%s"\n'  "$(cfg_val "$_ip")"
    printf 'data-urlencode = "wlanacname=%s"\n'  "$(cfg_val "$ACNAME")"
    printf 'data-urlencode = "wlanacip=%s"\n'    "$(cfg_val "$ACIP")"
    printf 'data-urlencode = "mac=%s"\n'         "$(cfg_val "$_mac")"
    printf 'data-urlencode = "vlan=%s"\n'        "$(cfg_val "$VLAN")"
    printf 'data-urlencode = "pageid=-1"\n'
    printf 'data-urlencode = "url=%s"\n'         "$(cfg_val "$RETURN_URL")"
}

# 留档时擦掉可能被门户回显的凭据字段（有的门户把登录表单原样回吐在错误页里）
redact_secrets() {
    local _f=$1
    [ -s "$_f" ] || return 0
    sed -i -e 's/passwd=[^&"'"'"' ]*/passwd=***/g' \
           -e 's/password=[^&"'"'"' ]*/password=***/g' \
           -e 's/pwd=[^&"'"'"' ]*/pwd=***/g' "$_f" 2>/dev/null
}

# ---- 心跳（2026-12）------------------------------------------------------
# 为什么现在才有：campus-guard / diag-log / wb-blackbox 早就写了 /tmp/<名字>.hb，
# 由 probe-watchdog 每 5 分钟查一次；唯独"真正维持上网"的这个脚本没有心跳，
# 于是它卡死在一次 curl/ubus 里时，procd 看不见（进程还在）、看门狗也看不见
# （它不在名单里）。表现是"一切正常，直到 00:00 门户踢人，然后整夜断网"。
#
# 为什么用 nap 而不是直接 sleep：本脚本退避最长会到 1800s。
# 如果只在循环顶部刷心跳，30 分钟退避期间心跳就会一直过期，看门狗每 5 分钟
# 判一次"卡死"、每 10 分钟重启一次 —— 把好好的进程反复杀掉。
# nap 把一次长睡眠切成 NAP_CHUNK 秒的片，每片刷一次心跳，
# 于是心跳表达的是"循环还在推进"，而不是"循环刚好走完一轮"。
HB=${CAMPUS_DRCOM_HB:-/tmp/$NAME.hb}
NAP_CHUNK=${CAMPUS_DRCOM_NAP_CHUNK:-30}

beat() { date +%s > "$HB" 2>/dev/null; }

nap() {
    _n=${1:-0}
    case "$_n" in ''|*[!0-9]*) _n=0 ;; esac
    beat
    while [ "$_n" -gt 0 ]; do
        if [ "$_n" -gt "$NAP_CHUNK" ]; then _s=$NAP_CHUNK; else _s=$_n; fi
        sleep "$_s"
        _n=$((_n - _s))
        # 还有下一片才刷：最后一片后面紧接着就是循环顶部的 beat
        [ "$_n" -gt 0 ] && beat
    done
}

# "HHMM" -> minutes since midnight (avoids the 08 octal trap in ash)
hhmm_min() {
    local hh mm
    hh=$(echo "$1" | cut -c1-2 | sed 's/^0*//');  [ -z "$hh" ] && hh=0
    mm=$(echo "$1" | cut -c3-4 | sed 's/^0*//');  [ -z "$mm" ] && mm=0
    echo $((hh * 60 + mm))
}

in_quiet_hours() {
    [ -z "$QUIET_START" ] || [ -z "$QUIET_END" ] && return 1
    local now start end
    now=$(hhmm_min "$(date +%H%M)")
    start=$(hhmm_min "$QUIET_START")
    end=$(hhmm_min "$QUIET_END")
    if [ "$start" -le "$end" ]; then
        [ "$now" -ge "$start" ] && [ "$now" -lt "$end" ] && return 0
    else
        { [ "$now" -ge "$start" ] || [ "$now" -lt "$end" ]; } && return 0
    fi
    return 1
}

iface_ip() {
    ip -4 addr show dev "$IFACE" 2>/dev/null \
        | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -1
}

iface_mac() { cat "/sys/class/net/$IFACE/address" 2>/dev/null; }

iface_gw() {
    ubus call network.interface.campus status 2>/dev/null \
        | sed -n 's/.*"nexthop": "\([0-9.]*\)".*/\1/p' | head -1
}

probe() {
    # 强制真探（主备顺序，见 wan-probe.sh）。登录后确认结果（login 里那句）必须用它：
    # 那一刻要回答的是"我刚提交的登录生效了吗"，吃缓存会把 20s 前的 302 当答案。
    if command -v wan_probe_run_fallback >/dev/null 2>&1; then
        wan_probe_run_fallback "$CHECK_URLS" 8
        return
    fi
    curl -s -m 8 -o /dev/null -w '%{http_code}' "${CHECK_URLS%% *}" 2>/dev/null
}

probe_shared() {
    # 周期检查用。和 campus-guard 探的是同一个 URL、同一条默认路由，
    # 20s 内的结果就是同一件事，没必要再发一次请求。
    # 缓存过期（campus-guard 挂了，或它进了 FALLBACK 态不再写）时自动回落真探。
    if command -v wan_probe_shared >/dev/null 2>&1; then
        wan_probe_shared "$CHECK_URLS" 8 35
        return
    fi
    probe
}

# 留档目录：优先 flash（跨重启、跨登录都在），写不进去就退回 tmpfs
auth_dir() {
    local d
    d=$(get auth_dir); d=${d:-$AUTH_DIR_DEFAULT}
    if mkdir -p "$d" 2>/dev/null && [ -w "$d" ]; then
        echo "$d"; return 0
    fi
    mkdir -p "$AUTH_DIR_FALLBACK" 2>/dev/null && echo "$AUTH_DIR_FALLBACK"
}

# 把本次登录的原始应答留档（只在没认证成功时调用）。
# body 是门户原样返回的页面；headers 里的 Location/Set-Cookie 往往才是门户
# 真正的裁决，两个都留，别只留一个。只保留最近 AUTH_KEEP 份，避免磨损 flash。
keep_auth_evidence() {
    local http="$1" pr="$2" tag="$3" dir ts base loc bytes
    dir=$(auth_dir)
    [ -n "$dir" ] || return 0
    ts=$(date +%Y%m%d-%H%M%S)
    tag=${tag:-probe${pr:-000}}
    base="$dir/auth-$ts-$tag"
    bytes=0; loc=none
    if [ -f "/tmp/$NAME.last" ]; then
        bytes=$(wc -c < "/tmp/$NAME.last" 2>/dev/null)
        [ -s "/tmp/$NAME.last" ] && cp "/tmp/$NAME.last" "$base.body" 2>/dev/null
        # 有的门户把登录表单原样回吐在错误页里：留档前先擦掉 passwd/password/pwd
        redact_secrets "$base.body"
    fi
    if [ -s "/tmp/$NAME.hdr" ]; then
        cp "/tmp/$NAME.hdr" "$base.hdr" 2>/dev/null
        redact_secrets "$base.hdr"
        loc=$(sed -n 's/^[Ll]ocation:[[:space:]]*//p' "/tmp/$NAME.hdr" 2>/dev/null | tr -d '\r' | head -1)
        [ -n "$loc" ] || loc=none
    fi
    {
        echo "time=$(date '+%F %T %Z')"
        echo "http=${http:-none} probe=${pr:-timeout} body_bytes=${bytes:-0}"
        echo "iface=$IFACE ip=$(iface_ip) gw=$(iface_gw)"
        echo "portal=$PORTAL acname=$ACNAME vlan=$VLAN"
        echo "location=${loc:-none}"
    } > "$base.meta" 2>&1
    ls -1t "$dir"/auth-*.meta 2>/dev/null | tail -n +$((AUTH_KEEP + 1)) | while read -r f; do
        rm -f "${f%.meta}.body" "${f%.meta}.hdr" "$f" 2>/dev/null
    done
    log "auth evidence kept: $base.meta (http=${http:-none} probe=${pr:-timeout})"
}

# keep the portal reachable through the campus port, whatever the default route is
pin_portal_route() {
    local gw pip
    gw=$(iface_gw)
    pip=$(echo "$PORTAL" | sed -n 's|^https\?://\([0-9.]*\).*|\1|p')
    [ -n "$gw" ] && [ -n "$pip" ] && \
        ip route replace "$pip/32" via "$gw" dev "$IFACE" 2>/dev/null
}

login() {
    local ip mac qs ck sid code p
    lg_revoke || :  # 先撤销转发，再检查参数或尝试登录。登录脚本不签发放行许可。
    ip=$(iface_ip)
    if [ -z "$ip" ]; then
        log "no IPv4 on $IFACE yet, skip"
        return 1
    fi
    if [ -z "$USERID" ] || [ -z "$PASSWORD" ]; then
        log "account/password empty in /etc/config/campus-drcom"
        return 1
    fi
    if [ -z "$VLAN" ]; then
        log "vlan empty in /etc/config/campus-drcom (uci campus-drcom.main.vlan)，从门户 302 的 Location 里取，每栋楼不同"
        return 1
    fi
    mac=$(iface_mac)
    pin_portal_route
    qs="wlanacip=$ACIP&wlanacname=$ACNAME&wlanuserip=$ip&mac=$mac&vlan=$VLAN&url=$RETURN_URL"
    ck=/tmp/$NAME.ck
    rm -f "$ck"

    if ! curl -s -m 10 -c "$ck" -o /dev/null "$PORTAL/webauth.do?$qs"; then
        log "portal unreachable at $PORTAL"
        keep_auth_evidence "" "" portal-down
        return 1
    fi
    sid=$(awk '/JSESSIONID/{print $7}' "$ck" 2>/dev/null | head -1)
    # 会话 id 可能拿不到（门户改版、Cookie 名变了、GET 被中间盒吞了）。
    # 以前这时会拼出 "...webauth.do;JSESSIONID-BOSS-0=?qs" —— 带着空的会话号去登录，
    # 门户回 200 但不放行，日志里只剩"http=200"，最难查。
    # 现在改成：拿不到会话号就走不带 ;JSESSIONID 后缀的入口，并把这件事写进日志与留档。
    url_session="$PORTAL/webauth.do;JSESSIONID-BOSS-0=$sid?$qs"
    if [ -z "$sid" ]; then
        url_session="$PORTAL/webauth.do?$qs"
        log "WARN: no JSESSIONID in cookie jar ($ck), posting to plain webauth.do"
    fi

    # 口令里若有换行，-K 配置会被切成两行、发出去的是半截表单。
    # 宁可明确失败，也不要把半个请求送到门户（那会记成"登录失败"污染退避）。
    if [ "$(printf '%s' "$PASSWORD" | wc -l)" -gt 0 ]; then
        log "password contains a newline; refusing to build the login form"
        return 1
    fi

    code=$(post_config "$ip" "$mac" | curl -s -m 15 -b "$ck" -D /tmp/$NAME.hdr -o /tmp/$NAME.last \
        -w '%{http_code}' -K - "$url_session" 2>/dev/null)

    log "login attempt: user=$(mask_id "$USERID") ip=$ip http=${code:-none}"
    sleep 3
    p=$(probe)
    if [ "$p" = "204" ]; then
        log "authenticated OK (probe 204)"
        rm -f "/tmp/$NAME.hdr"
        return 0
    fi
    log "still blocked after login (probe ${p:-timeout})"
    keep_auth_evidence "$code" "$p"
    return 1
}

# ---- 登录互斥（2026-12）--------------------------------------------------
# 两个入口都会去登录门户：常驻的 `run` 循环每 60s 一次，`campus-guard` 在链路恢复
# 时还会额外拉起一次 `once`。它们互不知情，短时间内对同一账号重复提交登录，
# 门户会回 503 或直接风控（表现就是"登录成功但不放行"）。
# 用一把目录锁把"同一时刻只允许一个登录者"钉死：拿不到锁就跳过本轮，不改退避。
LOCK=${CAMPUS_DRCOM_LOCK:-/tmp/campus-drcom.lock}
LOCK_STALE=180           # 无存活持有者的锁才按时间回收
LOCKED=0

lock_uptime() {
    local up rest
    read -r up rest < /proc/uptime && printf '%s\n' "${up%%.*}"
}

# /proc 第 22 列为启动时刻，区分复用同一 PID 的进程。进程名可能含空格。
lock_start() {
    local line
    read -r line < "/proc/$1/stat" || return 1
    set -- ${line##*) }
    printf '%s\n' "${20:-}"
}

# 子 shell 固定住检查的目录。并发回收后，相对路径仍只指向旧目录。
lock_clean() (
    local dir=$LOCK pid= start= current up now stamp= has_pid=0
    case "$dir" in /*) ;; *) dir=$PWD/$dir ;; esac
    [ ! -L "$dir" ] && cd "$dir" || exit 0
    # 有 flock 时只串行化本目录的检查和清理，随子 shell 退出释放。
    if [ "$1" != drop ] && command -v flock >/dev/null; then
        exec 9<. && flock -n 9 || exit 0
    fi
    [ ! -f pid ] || has_pid=1
    read -r pid start < pid || :
    if [ "$1" = drop ]; then
        [ "$pid" = "$$" ] || exit 0
    else
        case "$pid" in
            ''|0*|*[!0-9]*) ;;
            *) if kill -0 "$pid"; then
                   current=$(lock_start "$pid")
                   [ -n "$start" ] && [ -n "$current" ] && [ "$start" != "$current" ] || exit 0
               fi ;;
        esac
        up=$(lock_uptime)
        now=$up
        read -r stamp < uptime || :
        if [ -z "$up" ] || ! [ "$stamp" -ge 0 ] || [ "$stamp" -gt "$up" ]; then
            # 兼容旧版 ts。空目录可能还没写完，从首次发现起留出保护期。
            now=$(date +%s) || exit 0
            stamp=
            read -r stamp < ts || :
            if ! [ "$stamp" -gt 0 ] || [ "$stamp" -gt "$now" ]; then
                [ ! -L uptime ] && [ ! -L ts ] || exit 0
                if [ -n "$up" ]; then printf '%s\n' "$up" > uptime
                else printf '%s\n' "$now" > ts; fi
                exit 0
            fi
        fi
        [ "$stamp" -lt "$((now - LOCK_STALE))" ] || exit 0
    fi
    # 从未见到 pid 时不要删除它，刚发布的持有者会让 rmdir 安全失败。
    [ "$has_pid" = 0 ] || rm -f pid
    rm -f ts uptime && rmdir "$dir"
) 2>/dev/null

lock_take() {
    [ ! -d "$LOCK" ] || lock_clean stale
    mkdir "$LOCK" 2>/dev/null || return 1
    # 并发 rmdir 只能碰到尚未发布 pid 的空目录，不能覆盖另一持有者。
    ( set -C; printf '%s %s\n' "$$" "$(lock_start "$$")" > "$LOCK/pid" ) 2>/dev/null || return 1
    lock_uptime > "$LOCK/uptime" 2>/dev/null
    date +%s > "$LOCK/ts" 2>/dev/null
    LOCKED=1
}

lock_drop() {
    [ "$LOCKED" = 1 ] && lock_clean drop
    LOCKED=0
}

load_creds

if [ "$1" = "once" ]; then
    if ! lock_take; then
        log "once: another login is in progress, skip"
        exit 0
    fi
    # TERM 必须 exit：只放锁然后继续跑，procd 等 5 秒会发 SIGKILL，
    # 期间旧实例可能还在等 curl，和新实例抢同一个门户会话。
    trap 'lock_drop; exit 0' INT TERM
    trap 'lock_drop' EXIT
    lg_revoke || :
    p=$(probe)
    log "once: probe ${p:-timeout}"
    login && exit 0
    exit 1
fi

force=0
[ "$1" = "force" ] && force=1
backoff=$INTERVAL
fails=0

log "started: iface=$IFACE portal=$PORTAL acname=$ACNAME vlan=$VLAN interval=${INTERVAL}s"
[ -n "$QUIET_START" ] && log "quiet hours: ${QUIET_START}-${QUIET_END} (no login attempts)"
beat

while :; do
    [ ! -d "$LOCK" ] || lock_clean stale
    load_creds
    beat

    if [ "$ENABLED" != "1" ]; then
        lg_revoke || :
        log "disabled in config, idling"
        nap 60
        continue
    fi

    # 接口还没拿到地址（刚开机 / 刚换桥）时，短等重试，不要当成认证失败去退避
    if [ -z "$(iface_ip)" ]; then
        lg_revoke || :
        log "waiting for IPv4 on $IFACE (link not ready yet)"
        nap 10
        continue
    fi

    p=$(probe_shared)
    if [ "$p" = "204" ] && [ "$force" = "0" ]; then
        fails=0
        backoff=$INTERVAL
        nap "$INTERVAL"
        continue
    fi

    lg_revoke || :
    # 宵禁时段：只探测，不登录。校区恢复后下一轮就会正常认证。
    if [ "$force" = "0" ] && in_quiet_hours; then
        log "quiet hours ${QUIET_START}-${QUIET_END}, skip login (probe ${p:-timeout})"
        nap 300
        continue
    fi

    [ "$force" = "1" ] && log "forced login (probe ${p:-timeout})"
    # 拿不到锁说明 campus-guard 拉起的 `once` 正在登录：跳过本轮，
    # 不计失败、不动退避（那不是"登录失败"，是"没轮到"）。
    if ! lock_take; then
        log "login skipped: another login is in progress (lock $LOCK)"
        [ "$backoff" -lt "$INTERVAL" ] && backoff=$INTERVAL
        force=0
        nap "$backoff"
        continue
    fi
    if login; then
        fails=0
        backoff=$INTERVAL
    else
        fails=$((fails + 1))
        backoff=$((backoff * 2))
        [ "$backoff" -gt 600 ] && backoff=600
        # 连续失败太多次（例如断网/宵禁/账号异常），拉长到 30 分钟一次
        if [ "$fails" -ge "$MAX_FAIL" ]; then
            backoff=1800
        fi
        log "next retry in ${backoff}s (consecutive failures: $fails)"
    fi
    # 失败计数给面板看（/tmp 是 tmpfs，重启归零正合适）。
    # 用途：连续失败是"口令被改 / 被门户风控"的第一现象，比"未认证"具体得多。
    printf 'fails=%s ts=%s\n' "$fails" "$(date +%s)" > "/tmp/$NAME.fail" 2>/dev/null
    lock_drop
    force=0
    nap "$backoff"
done
