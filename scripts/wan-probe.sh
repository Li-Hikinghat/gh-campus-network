#!/bin/sh
# wan-probe.sh — 出口探测：地址来源 + 主备顺序探测 + 结果共享
#
# 三件事，分开说：
#
# 1) 地址从哪来（wan_probe_urls）
#    主地址 + 备地址，存在 /etc/config/wan-probe（UCI）：
#      uci get wan-probe.main.check_url           主
#      uci get wan-probe.main.check_url_fallback  备（可空）
#    读不到就回落下面的硬编码默认值 —— 这一步不能省：
#    如果因为配置文件缺失导致地址为空，四个脚本会全部探不了，
#    看门狗会把"探针坏了"当成"网断了"，直接把校园路由摘掉。
#
# 2) 怎么探（wan_probe_run / wan_probe_run_fallback）
#    顺序试：主地址先探，**有结论就停**，主地址没结论才探备地址。
#      204        -> 通
#      302 / 200  -> 被门户劫持（有结论，不必再探备选：门户劫持所有 HTTP）
#      其它(000/404/503/…) -> 这个端点本身有问题，试下一个
#    任意一个给出结论就算有结论，两个都没结论才算不通。
#
# 3) 怎么共享（wan_probe_shared / wan_probe_get）
#    写方（campus-guard）用 wan_probe_run*，每轮真探并写缓存；
#    读方（diag-log / wb-blackbox / campus-drcom）用 wan_probe_shared，
#    缓存够新直接复用，过期才自己探。缓存按**主地址**记键。
#
# 用法：
#   . /usr/libexec/wan-probe.sh
#   urls=$(wan_probe_urls)                  # "主 备"
#   code=$(wan_probe_run_fallback "$urls" 6)   # 强制探测 + 写缓存
#   code=$(wan_probe_shared "$urls" 6 25)      # TTL 内复用，否则自己探
#
# 缓存：/tmp/wan-probe.cache   一行  ts|url|code
#   - 按 URL 比对：不同 URL 不共享，避免把 A 的结果当成 B 的
#   - 写方挂了 → 缓存过期 → 读方自动回落到自己探，不会静默失效
#   - 落 /tmp（tmpfs），不磨损闪存

WAN_PROBE_CACHE="${WAN_PROBE_CACHE:-/tmp/wan-probe.cache}"

# 兜底默认值。改地址请改 UCI，不要改这里（这里是"UCI 也读不到"时的最后一道）
WAN_PROBE_DEFAULT="http://connect.rom.miui.com/generate_204"
WAN_PROBE_DEFAULT_FALLBACK="http://connectivitycheck.platform.hicloud.com/generate_204"

# 打印探测地址列表："主 备"，备为空时只有主
wan_probe_urls() {
	_p=$(uci -q get wan-probe.main.check_url 2>/dev/null)
	_f=$(uci -q get wan-probe.main.check_url_fallback 2>/dev/null)
	[ -n "$_p" ] || _p=$WAN_PROBE_DEFAULT
	if [ -n "$_f" ]; then
		printf '%s %s\n' "$_p" "$_f"
	else
		printf '%s\n' "$_p"
	fi
}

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

# 主备顺序探测并写缓存；始终打印最终 code（全都拿不到响应时为 000）
# $1 = 地址列表（空格分隔，"主 备"），$2 = 单次超时
wan_probe_run_fallback() {
	_urls=$1
	_timeout=${2:-6}
	_first=""
	_last="000"

	for _u in $_urls; do
		[ -n "$_first" ] || _first=$_u
		_c=$(curl -s -m "$_timeout" -o /dev/null -w '%{http_code}' "$_u" 2>/dev/null)
		_c=${_c:-000}
		case "$_c" in
			204)    _last=204; break ;;
			302|200) _last=$_c; break ;;
		esac
		# 没结论：记住这个码，继续试下一个
		_last=$_c
	done

	[ -n "$_first" ] || return 1
	printf '%s|%s|%s\n' "$(date +%s)" "$_first" "$_last" > "$WAN_PROBE_CACHE.$$" 2>/dev/null \
		&& mv "$WAN_PROBE_CACHE.$$" "$WAN_PROBE_CACHE"
	printf '%s\n' "$_last"
}

# 单地址版本（兼容旧调用）
wan_probe_run() {
	wan_probe_run_fallback "$1" "${2:-6}"
}

# 缓存够新就复用，否则自己探（$2 超时，$3 TTL 秒）
wan_probe_shared() {
	_key=${1%% *}          # 缓存键 = 主地址（列表的第一个）
	_c=$(wan_probe_get "$_key" "${3:-25}") && { printf '%s\n' "$_c"; return 0; }
	wan_probe_run_fallback "$1" "${2:-6}"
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

# 4) 校园口探测：地址缓存优先，探不通才重新解析
#
#    回退态下默认路由不在校园口，按域名请求会从热点出去——必须先知道一个 IP、
#    钉成 /32，才能从校园口发出去。所以"总得有一个地址"这件事绕不开。
#
#    规则（也就是"多久解析一次"的答案）：
#      · 有缓存 → 直接用缓存地址探，**不解析**
#      · 缓存地址给出 204/302/200 → 有结论，本轮结束（稳态下 0 次 DNS 查询）
#      · 没缓存，或缓存地址探不通 → 多解析器重新解析（223.5.5.5 → 119.29.29.29
#        → 本机 dnsmasq），成功就更新缓存，再用新地址探一次
#
#    为什么不再写死一个 IP 兜底：写死的地址会过期。实测某个硬编码边缘地址已经
#    掉出解析池，而它失败后的表现和"校园口真断"在调用方眼里完全一样（都落进
#    case 的 *) 分支），于是兜底变成静默单点——永远回不到校园口。
#    缓存不同：它天然是本机解析成功过的地址，随网络漂移自动更新。
#
#    缓存：/tmp/campus-probe.ip（tmpfs，不磨闪存；重启后首轮重新解析一次）

WAN_PROBE_IP_CACHE="${WAN_PROBE_IP_CACHE:-/tmp/campus-probe.ip}"
WAN_PROBE_RESOLVERS="${WAN_PROBE_RESOLVERS:-223.5.5.5 119.29.29.29}"

# 钉一条 /32 从校园口出去（$1 IP $2 网关 $3 接口）
wan_probe_pin() {
	ip route replace "$1/32" via "$2" dev "$3" 2>/dev/null
}

# 解析探测目标：$1 主机名。成功打印 IP 并写缓存；失败打印缓存旧值（可能为空）
wan_probe_resolve() {
	_h=$1
	_ip=""
	for _r in $WAN_PROBE_RESOLVERS; do
		_ip=$(nslookup "$_h" "$_r" 2>/dev/null \
			| sed -n 's/^Address [0-9]*: *\([0-9.]*\)/\1/p' | tail -1)
		[ -n "$_ip" ] && break
	done
	# 解析器都不通时再问本机 dnsmasq（它可能还有上游缓存）
	[ -z "$_ip" ] && _ip=$(nslookup "$_h" 2>/dev/null \
		| sed -n 's/^Address [0-9]*: *\([0-9.]*\)/\1/p' | tail -1)
	if [ -n "$_ip" ]; then
		printf '%s\n' "$_ip" > "$WAN_PROBE_IP_CACHE" 2>/dev/null
		printf '%s\n' "$_ip"
		return 0
	fi
	cat "$WAN_PROBE_IP_CACHE" 2>/dev/null
}

# 从校园口探一次，打印 HTTP 码；拿不到地址打印 nodns，没有网关打印 nogw
# $1 主机名 $2 路径 $3 校园口 $4 校园网关 $5 超时
wan_probe_campus() {
	_ch=$1
	_cp=$2
	_cif=$3
	_cgw=$4
	_ct=${5:-6}
	[ -n "$_cgw" ] || { printf 'nogw\n'; return; }

	_c=""
	_cached=$(cat "$WAN_PROBE_IP_CACHE" 2>/dev/null)
	if [ -n "$_cached" ]; then
		wan_probe_pin "$_cached" "$_cgw" "$_cif"
		_c=$(curl -s -m "$_ct" -o /dev/null -w '%{http_code}' \
			-H "Host: $_ch" "http://$_cached$_cp" 2>/dev/null)
		_c=${_c:-000}
		case "$_c" in
			204|302|200) printf '%s\n' "$_c"; return ;;
		esac
	fi

	_ip=$(wan_probe_resolve "$_ch")
	[ -n "$_ip" ] || { printf 'nodns\n'; return; }
	# 解析回来还是刚才那个地址：别把同一个探测重复做一遍
	[ "$_ip" = "$_cached" ] && { printf '%s\n' "${_c:-000}"; return; }

	wan_probe_pin "$_ip" "$_cgw" "$_cif"
	curl -s -m "$_ct" -o /dev/null -w '%{http_code}' \
		-H "Host: $_ch" "http://$_ip$_cp" 2>/dev/null
}
