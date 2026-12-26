#!/bin/sh
# monitor-health.sh — "为什么没网"的唯一判定处
#
# 给 monitor-daemon 用，也可以单独跑来看结论：
#   sh /usr/libexec/monitor-health.sh          # 打印一行 JSON
#
# 判定顺序（先命中先返回）。这几件事会同时成立，而用户最需要知道的是最上游那个：
#   1. 伪装闸门关着     -> 内网被主动切断。**最反直觉的一种**：路由器自己有网
#                          （探测走 OUTPUT），客户端全上不了，看起来像"网络坏了"。
#   2. 探针 offline    -> 校园网链路断
#   3. 探针 captive    -> 未认证，门户在劫持（连续失败 3 次以上会点明"口令被改/风控"）
#   4. 探针 curfew     -> 门户仍应答（能认证）但外网连续不通：隐蔽宵禁，重登无用
#   5. 出口看门狗的标记 -> 连续 3 次探测失败（degraded 或 curfew）
#   6. 都正常          -> level=ok，页面不显示任何横幅
#
# **额外输出 `cred`（与上面六条独立）**：凭据文件权限/属主不合格时的说明。
# 它不进"为什么没网"的横幅 —— 把安全问题混进"上不了网"会让口径变糊。页面在
# 顶部单出一行小提示；为空则不显示。
#
# 只读三个小文件，**不发任何网络请求**：net-state 的结论由 daemon 在后台刷新后
# 落到 NET_JSON，这里只读。放在 1 秒循环里也不会被 curl 阻塞。

GATE_STATE=${GATE_STATE:-/tmp/guardian-gate.state}
GUARD_STATE=${GUARD_STATE:-/tmp/guardian-guard.state}
GUARD_BLOCK_FILE=${GUARD_BLOCK_FILE:-/tmp/guardian-guard.blocked}
NET_JSON=${NET_JSON:-/tmp/monitor.ns.json}
SINCE_FILE=${SINCE_FILE:-/tmp/monitor.bad_since}
FAIL_FILE=${FAIL_FILE:-/tmp/campus-drcom.fail}

# 凭据类配置：口径是"审计看得到的就是这里"，所以列为显式清单而不是扫 /etc/config。
# 用 `ls -l` 而不是 stat —— 这台固件的 busybox 没有 stat（见 campus-drcom 锁注释）。
CRED_FILES=${CRED_FILES:-/etc/config/campus-drcom /etc/config/campus-auth-guardian}

# 输出"哪一条不合格"，合格就输出空。只报，不改 —— 改权限会牵动认证，由人来动。
cred_problem() {
    local f perm owner
    for f in $CRED_FILES; do
        [ -f "$f" ] || continue
        perm=$(ls -l "$f" 2>/dev/null | cut -c1-10)
        owner=$(ls -l "$f" 2>/dev/null | awk '{print $3}')
        case "$perm" in
        -rw-------) [ "$owner" = root ] || echo "$f 属主 $owner（应 root）" ;;
        *) echo "$f 权限 $perm（应 -rw-------）" ;;
        esac
    done
}

# JSON 字符串转义：反斜杠、双引号、换行
_jesc() {
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr -d '\r\n'
}

# 从 net-state 的一行 JSON 里取一个字段
_pick() {
    printf '%s' "$1" | sed -n "s/.*\"$2\":\"\([^\"]*\)\".*/\1/p" | head -1
}

health_json() {
    _ns=$(cat "$NET_JSON" 2>/dev/null)
    net=$(_pick "$_ns" state); [ -n "$net" ] || net=unknown
    code=$(_pick "$_ns" code)
    age=$(_pick "$_ns" age)

    gate=""; gate_reason=""
    if [ -s "$GATE_STATE" ]; then
        gate=$(sed -n 's/^gate=\([a-z]*\).*/\1/p' "$GATE_STATE" 2>/dev/null | head -1)
        gate_reason=$(sed -n '2p' "$GATE_STATE" 2>/dev/null)
    fi
    guard=""
    if [ -s "$GUARD_STATE" ]; then
        # 标记内容由出口看门狗写：degraded（真不通）或 curfew（能认证但外网不通）。
        guard=$(tr -d '\r\n' < "$GUARD_STATE" 2>/dev/null)
    fi
    # 出口看门狗为什么没在工作（认证许可链路被哪一项挡住）：空 = 正常
    guard_block=""
    if [ -s "$GUARD_BLOCK_FILE" ]; then
        guard_block=$(tr -d '\r\n' < "$GUARD_BLOCK_FILE" 2>/dev/null)
        case "$guard_block" in
            install-hold) guard_block_label="安装脚本正在执行（LAN 放行暂停中）" ;;
            auth-lock)    guard_block_label="认证脚本正在登录（登录互斥锁占用）" ;;
            disabled)     guard_block_label="配置里已关闭 campus-drcom.main.enabled" ;;
            offload)      guard_block_label="检测到流量分载/HNAT，拒绝签发认证许可" ;;
            *)            guard_block_label="$guard_block" ;;
        esac
    fi

    # 登录连续失败：口令被改、账号被门户风控、或密码里混进了换行/引号，
    # 都会表现成"未认证"而不是"断网"。把这个计数接进 detail，省得去翻日志。
    fails=0; fage=""
    if [ -s "$FAIL_FILE" ]; then
        fails=$(sed -n 's/^fails=\([0-9]*\).*/\1/p' "$FAIL_FILE" | head -1)
        fts=$(sed -n 's/.*ts=\([0-9]*\).*/\1/p' "$FAIL_FILE" | head -1)
        case "$fails" in ''|*[!0-9]*) fails=0 ;; esac
        case "$fts" in ''|*[!0-9]*) fts=0 ;; esac
        [ "$fts" -gt 0 ] && fage=$(( $(date +%s) - fts ))
    fi

    cred=$(cred_problem)

    level=ok; title=""; detail=""
    if [ "$gate" = error ]; then
        level=down
        title="无法确认内网阻断规则"
        detail="请先断开校园出口，再检查防火墙和依赖。"
    elif [ "$gate" = closed ] && [ "${gate_reason#认证}" != "$gate_reason" ]; then
        level=down
        title="校园网认证尚未确认，内网已暂停外发"
        detail="$gate_reason。可继续在局域网查看本页。"
        if [ "$fails" -ge 1 ] && [ -n "$fage" ] && [ "$fage" -lt 1800 ]; then
            detail="$detail 最近记录连续登录失败 $fails 次。"
        fi
    elif [ "$gate" = closed ]; then
        level=down
        case "$gate_reason" in
        *ua3f进程不在*)
            title="伪装层没在工作，内网已被主动切断"
            detail="UA3F 进程不在运行，内核不再把 TCP 送进伪装。闸门按 fail-closed 阻断内网到校园的转发，避免原始指纹外泄被封号。" ;;
        *)
            title="伪装失效，内网已被主动切断"
            detail="闸门的五条证据没有全部成立：${gate_reason:-（未记录）}。同样是为了不让未伪装的流量出校园口。" ;;
        esac
    elif [ "$net" = curfew ]; then
        level=down
        title="已认证但外网不通（疑似隐蔽宵禁）"
        detail="门户仍在应答、登录可以成功，但外网探测连续没有回应（code=${code:-000}，${age:-?} 秒前的结论）。学校可能只在特定时段放行认证服务器：这时重复登录没有用，脚本会继续探测，外网恢复后自动解除。白天长时间不恢复，再查校园网上游。"
    elif [ "$net" = offline ]; then
        level=down
        title="校园网断线"
        detail="出口探测没有回应（code=${code:-000}，${age:-?} 秒前的结论）。先查网线与端口。"
    elif [ "$net" = captive ]; then
        level=warn
        if [ "$fails" -ge 3 ] && [ -n "$fage" ] && [ "$fage" -lt 1800 ]; then
            title="校园网未认证，登录连续失败"
            detail="探测返回 ${code:-302}，campus-drcom 已连续失败 ${fails} 次（最近一次 ${fage} 秒前）。先确认口令没被改、账号没被门户风控；口令里的换行/引号也会让表单发不出去（日志有 'refusing to build' 就是这种）。"
        else
            title="校园网未认证（被门户拦截）"
            detail="探测返回 ${code:-302}。campus-drcom 正在按退避节奏重试登录，通常 1–2 分钟恢复。"
        fi
    elif [ "$guard" = curfew ]; then
        level=warn
        title="已认证但外网不通（疑似隐蔽宵禁）"
        detail="出口看门狗已标记隐蔽宵禁：门户可达、外网连续探测失败。重登无用，脚本继续探测，恢复后自动解除。"
    elif [ "$guard" = degraded ]; then
        level=warn
        title="校园出口连续探测失败（已标记降级）"
        detail="出口看门狗连续 3 次探测失败才打这个标记。认证许可单独判定，默认路由不变。"
    fi

    # 看门狗被挡住（install-hold/auth-lock/disabled/offload）：正常时升级成一条 warn，
    # 已有别的故障时把它附在 detail 末尾，不抢"为什么没网"的主结论。
    if [ -n "$guard_block" ]; then
        if [ "$level" = ok ]; then
            level=warn
            title="出口看门狗暂停工作"
            detail="认证许可链路被挡住：${guard_block_label}。"
        else
            detail="$detail（出口看门狗暂停：${guard_block_label}）"
        fi
    fi

    # 故障起始时间：只在"正常 -> 异常"那一刻记一次，用来显示"已持续多久"。
    # 落文件而不是只在内存里，是为了 daemon 重启后不把持续时间归零。
    if [ "$level" = ok ]; then
        printf '0\n' > "$SINCE_FILE" 2>/dev/null
        since=0
    else
        since=$(cat "$SINCE_FILE" 2>/dev/null)
        case "$since" in ''|*[!0-9]*) since=0 ;; esac
        if [ "$since" = 0 ]; then
            since=$(date +%s)
            printf '%s\n' "$since" > "$SINCE_FILE" 2>/dev/null
        fi
    fi

    printf '{"level":"%s","title":"%s","detail":"%s","net":"%s","code":"%s","gate":"%s","gate_reason":"%s","guard":"%s","cred":"%s","since":%s}' \
        "$level" "$(_jesc "$title")" "$(_jesc "$detail")" \
        "$net" "$code" "$gate" "$(_jesc "$gate_reason")" "$guard" "$(_jesc "$cred")" "$since"
}

health_json
