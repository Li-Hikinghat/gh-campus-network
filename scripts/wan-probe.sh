#!/bin/sh
# wan-probe.sh — 出口探测结果共享，避免多个守护脚本重复探测同一目标
#
# 背景：campus-guard(20s)、diag-log(30s)、wb-blackbox(60s) 各自探同一个
#       http://connect.rom.miui.com/generate_204，合计 360 次/小时，
#       而结果本来就该是同一个。这里把"探"和"用"拆开：
#         写方（探针进程，通常是 campus-guard）用 wan_probe_run，每次都真探并写缓存；
#         读方用 wan_probe_shared，缓存够新就直接复用，过期才自己探。
#
# 用法：
#   . /usr/libexec/wan-probe.sh
#   code=$(wan_probe_run    "http://host/path" 6)        # 强制探测 + 写缓存
#   code=$(wan_probe_shared "http://host/path" 6 25)     # TTL 内复用，否则自己探
#
# 缓存：/tmp/wan-probe.cache   一行  ts|url|code
#   - 按 URL 比对：不同 URL 不共享，避免把 A 的结果当成 B 的
#   - 写方挂了 → 缓存过期 → 读方自动回落到自己探，不会静默失效
#   - 落 /tmp（tmpfs），不磨损闪存

WAN_PROBE_CACHE="${WAN_PROBE_CACHE:-/tmp/wan-probe.cache}"

# 只读缓存：命中打印 code 并返回 0；未命中 / URL 不符 / 过期返回 1
wan_probe_get() {
	[ -f "$WAN_PROBE_CACHE" ] || return 1
	IFS='|' read -r _ts _url _code < "$WAN_PROBE_CACHE" 2>/dev/null || return 1
	case "$_ts" in ''|*[!0-9]*) return 1 ;; esac
	[ "$_url" = "$1" ] || return 1
	[ -n "$_code" ] || return 1
	[ $(( $(date +%s) - _ts )) -le "${2:-25}" ] || return 1
	printf '%s\n' "$_code"
}

# 强制探测并写缓存；始终打印 code（拿不到响应时为 000）
wan_probe_run() {
	_code=$(curl -s -m "${2:-6}" -o /dev/null -w '%{http_code}' "$1" 2>/dev/null)
	_code=${_code:-000}
	printf '%s|%s|%s\n' "$(date +%s)" "$1" "$_code" > "$WAN_PROBE_CACHE.$$" 2>/dev/null \
		&& mv "$WAN_PROBE_CACHE.$$" "$WAN_PROBE_CACHE"
	printf '%s\n' "$_code"
}

# 缓存够新就复用，否则自己探（第三个参数是 TTL 秒）
wan_probe_shared() {
	_c=$(wan_probe_get "$1" "${3:-25}") && { printf '%s\n' "$_c"; return 0; }
	wan_probe_run "$1" "${2:-6}"
}

# 缓存年龄（秒）。读方用它判断"写方还在转吗"——
# 探测码只说明链路好坏，缓存年龄才说明 campus-guard 这个进程是不是卡死了。
# 无缓存 / 格式不对时返回 1。
wan_probe_age() {
	[ -f "$WAN_PROBE_CACHE" ] || return 1
	IFS='|' read -r _ts _ < "$WAN_PROBE_CACHE" 2>/dev/null || return 1
	case "$_ts" in ''|*[!0-9]*) return 1 ;; esac
	printf '%s\n' $(( $(date +%s) - _ts ))
}
