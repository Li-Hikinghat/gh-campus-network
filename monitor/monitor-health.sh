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
#   3. 探针 captive    -> 未认证，门户在劫持
#   4. campus-guard 的 degraded 标记 -> 连续 3 次探测失败
#   5. 都正常          -> level=ok，页面不显示任何横幅
#
# 只读三个小文件，**不发任何网络请求**：net-state 的结论由 daemon 在后台刷新后
# 落到 NET_JSON，这里只读。放在 1 秒循环里也不会被 curl 阻塞。

GATE_STATE=${GATE_STATE:-/tmp/disguise-gate.state}
GUARD_STATE=${GUARD_STATE:-/tmp/campus-guard.state}
NET_JSON=${NET_JSON:-/tmp/monitor.ns.json}
SINCE_FILE=${SINCE_FILE:-/tmp/monitor.bad_since}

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
    [ -f "$GUARD_STATE" ] && guard=degraded

    level=ok; title=""; detail=""
    if [ "$gate" = closed ]; then
        level=down
        case "$gate_reason" in
        *ua3f进程不在*)
            title="伪装层没在工作，内网已被主动切断"
            detail="UA3F 进程不在运行，内核不再把 TCP 送进伪装。闸门按 fail-closed 阻断内网到校园的转发，避免原始指纹外泄被封号。" ;;
        *)
            title="伪装失效，内网已被主动切断"
            detail="闸门的五条证据没有全部成立：${gate_reason:-（未记录）}。同样是为了不让未伪装的流量出校园口。" ;;
        esac
    elif [ "$net" = offline ]; then
        level=down
        title="校园网断线"
        detail="出口探测没有回应（code=${code:-000}，${age:-?} 秒前的结论）。先查网线与端口。"
    elif [ "$net" = captive ]; then
        level=warn
        title="校园网未认证（被门户拦截）"
        detail="探测返回 ${code:-302}。campus-drcom 正在按退避节奏重试登录，通常 1–2 分钟恢复。"
    elif [ "$guard" = degraded ]; then
        level=warn
        title="校园出口连续探测失败（已标记降级）"
        detail="campus-guard 连续 3 次探测失败才打这个标记；它只观察、不改路由。"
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

    printf '{"level":"%s","title":"%s","detail":"%s","net":"%s","code":"%s","gate":"%s","gate_reason":"%s","guard":"%s","since":%s}' \
        "$level" "$(_jesc "$title")" "$(_jesc "$detail")" \
        "$net" "$code" "$gate" "$(_jesc "$gate_reason")" "$guard" "$since"
}

health_json
