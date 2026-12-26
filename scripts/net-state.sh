#!/bin/sh
# net-state.sh — "有网 / 没网"的唯一判定口径，所有模块共用
#
# 为什么要有这个文件：探测码（204 / 302 / 000）原先在四个脚本里各抄一份 case，
# 语义已经漂移过几次——`netguard` 曾把 302（线路通、只是没认证）当成"没网"去回滚
# 拓扑；看门狗曾把"探针坏了"当成"网断了"。现在映射收在这一处，新模块只调用，
# 不再自己判断。
#
# 五态（不是二态，因为 302 既不是"有网"也不是"断网"）：
#   online   204        能直连外网（已认证）——只有这个状态允许做"必须出网"的事
#   captive  302 / 200  线路通、被门户劫持（未认证）——能修，不是断网
#   curfew   看门狗标了 curfew：门户仍应答（能认证）但外网连续不通——隐蔽宵禁，重登无用
#   offline  000/超时/无默认路由/看门狗已判 degraded
#   unknown  探测库缺失，或拿不到任何探测地址（此时不要做任何"网坏了"的推断）
#
# 判据顺序（从便宜到贵，能短路就短路）：
#   1) 没有默认路由                         → offline，不花 6 秒去探
#   2) 共享缓存够新（写方每 20s 一轮）        → 直接用，不发请求
#   3) 缓存过期                              → 自己探一次并原子写回缓存
#   4) 看门狗已标异常且本轮码非 204          → 按标记内容判 curfew 或 offline
#                                              （连续 3 次失败的结论比单次码稳）
#
# 库用法：
#   . /usr/libexec/net-state.sh
#   net_state                                  # 之后读 $NET_STATE / $NET_CODE / $NET_SOURCE / $NET_AGE
#   net_is_online && echo 可以出网
#   net_is_linked && echo 线路是活的（online 或 captive；curfew 不算，外网不通）
#   net_wait online 120 || echo 两分钟还没网
#
# 命令行用法：
#   net-state.sh -g                 # 打印状态词；退出码 0=online 1=offline 2=captive 3=unknown 4=curfew
#   net-state.sh -r                 # 只打印原始探测码（204/302/000/noroute）
#   net-state.sh -j                 # JSON：{"state":..,"code":..,"age":..,"source":..}
#   net-state.sh -w captive -t 60   # 等某个状态，超时返回 124
#
# 设计约束：
#   - **只读优先**：能复用共享缓存就不发请求，避免和出口看门狗重复探测。
#   - 自己探时沿用 wan_probe_run_fallback，原子写缓存（`.$$` 再 mv），不与写方抢。
#   - 状态词是给人和脚本看的稳定契约，不要在调用方再做字符串裁剪。

# 被重复 source 时直接返回（ash 里 return 在顶层 source 场景可用）
[ -n "$NET_STATE_LIB" ] && return 0 2>/dev/null
NET_STATE_LIB=1

NET_STATE_CACHE="${NET_STATE_CACHE:-${WAN_PROBE_CACHE:-/tmp/wan-probe.cache}}"
# 缓存新鲜度：写方（出口看门狗）每 12–28s 一轮，40s 内视为可信
NET_STATE_TTL="${NET_STATE_TTL:-40}"
# 自己探时的单次超时
NET_STATE_TIMEOUT="${NET_STATE_TIMEOUT:-6}"

WAN_PROBE_CACHE="$NET_STATE_CACHE"
_net_lib=/usr/libexec/wan-probe.sh
[ -r "$_net_lib" ] && . "$_net_lib"
# 公共库里有"出口看门狗标记文件"的唯一路径定义；有就跟随它，没有就用兜底。
_net_guard_lib=/usr/libexec/net-lib.sh
[ -r "$_net_guard_lib" ] && . "$_net_guard_lib" 2>/dev/null
# 看门狗的降级标记（存在即已连续 3 次失败）
NET_STATE_GUARD="${NET_STATE_GUARD:-${NET_GUARD_STATE:-/tmp/guardian-guard.state}}"

# 码 → 状态。单独成函数，方便测（也给调用方复用自己的判定）
net_classify() {
	case "$1" in
		204)      printf 'online\n' ;;
		302|200)  printf 'captive\n' ;;
		noroute)  printf 'offline\n' ;;
		'')       printf 'unknown\n' ;;
		*)        printf 'offline\n' ;;
	esac
}

# 刷新 $NET_STATE / $NET_CODE / $NET_SOURCE / $NET_AGE。$1 = 缓存 TTL（可选）
net_state() {
	_ttl=${1:-$NET_STATE_TTL}
	NET_STATE=""; NET_CODE=""; NET_SOURCE=""; NET_AGE=""; NET_READY=0

	# 1) 没有默认路由 —— 必然出不去，别浪费一次超时
	if command -v ip >/dev/null 2>&1; then
		ip route show default 2>/dev/null | grep -q . || {
			NET_STATE=offline; NET_CODE=noroute; NET_SOURCE=route
			return 0
		}
	fi

	# 2) 先吃共享缓存
	_code=""; _urls=""
	if command -v wan_probe_urls >/dev/null 2>&1 && command -v wan_probe_get >/dev/null 2>&1; then
		_urls=$(wan_probe_urls 2>/dev/null)
		_key=${_urls%% *}
		if [ -n "$_key" ]; then
			_code=$(wan_probe_get "$_key" "$_ttl" 2>/dev/null) && NET_SOURCE=cache
		fi
	fi
	# 3) 缓存不新鲜 → 自己探一次（原子写回缓存，顺便给别的读方用）
	if [ -z "$_code" ]; then
		if ! command -v wan_probe_shared >/dev/null 2>&1; then
			NET_STATE=unknown; NET_SOURCE=nolib
			return 0
		fi
		[ -n "$_urls" ] || _urls=$(wan_probe_urls 2>/dev/null)
		if [ -z "$_urls" ]; then
			NET_STATE=unknown; NET_SOURCE=nourl
			return 0
		fi
		_code=$(wan_probe_shared "$_urls" "$NET_STATE_TIMEOUT" 0 2>/dev/null)
		NET_SOURCE=probe
		[ -n "$_code" ] || _code=000
	fi

	NET_CODE=$_code
	NET_STATE=$(net_classify "$_code")
	# 缓存年龄要在"可能刚自探过"之后再读，否则自探那轮会报出过期前的旧年龄
	command -v wan_probe_age >/dev/null 2>&1 && NET_AGE=$(wan_probe_age 2>/dev/null)

	# 4) 看门狗已判异常，且当前码不是 204 → 认可它的结论。
	#    标记内容决定结论：curfew（门户可达、外网不通）与 offline（真不通）不能混为一谈。
	if [ "$NET_STATE" != online ] && [ -s "$NET_STATE_GUARD" ]; then
		_guard_word=$(tr -d '\r\n' < "$NET_STATE_GUARD" 2>/dev/null)
		case "$_guard_word" in
			curfew) NET_STATE=curfew ;;
			*)      NET_STATE=offline ;;
		esac
		NET_SOURCE="$NET_SOURCE+guard"
	fi

	[ "$NET_STATE" = online ] && NET_READY=1 || NET_READY=0
	return 0
}

net_is_online() {
	[ -n "$NET_STATE" ] || net_state >/dev/null 2>&1
	[ "$NET_STATE" = online ]
}

# online 或 captive：线路是活的，只是可能没认证。
# curfew 不算：门户虽然活着，但外网不通，拿它当"线路可用"会白跑一轮。
net_is_linked() {
	[ -n "$NET_STATE" ] || net_state >/dev/null 2>&1
	case "$NET_STATE" in online|captive) return 0 ;; esac
	return 1
}

# 等到指定状态。$1 目标状态（默认 online）$2 最长等待秒（默认 60）$3 轮询间隔（默认 5）
# 返回 0 = 等到了；124 = 超时
net_wait() {
	_want=${1:-online}
	_to=${2:-60}
	_gap=${3:-5}
	_end=$(( $(date +%s) + _to ))
	while :; do
		net_state >/dev/null 2>&1
		[ "$NET_STATE" = "$_want" ] && return 0
		[ "$(date +%s)" -ge "$_end" ] && return 124
		sleep "$_gap"
	done
}

# ---- 命令行入口 ----
# 判定"被 source 还是在执行"不能靠 $0 单独扛：busybox ash 里 `(return 0)` 在两种
# 场景都成功，脚本被改名后 $0 也不叫 net-state.sh。两条规则取并集：
#   ① 文件名是 net-state*  → 当命令跑
#   ② 带了已知参数（-g/-j/-r/-w/-h）→ 当命令跑
# 被 source 时应该是 `. /usr/libexec/net-state.sh`（不带参数），自然落在"库模式"。
_cli=0
case "${0##*/}" in net-state*|ns-state*) _cli=1 ;; esac
case "${1:-}" in
	-g|--get|-r|--raw|-j|--json|-w|--wait|-h|--help) _cli=1 ;;
esac
if [ "$_cli" != 1 ]; then
	return 0 2>/dev/null
	exit 0
fi

MODE=get; WANT=online; TO=60
while [ $# -gt 0 ]; do
	case "$1" in
		-g|--get)   MODE=get ;;
		-r|--raw)   MODE=raw ;;
		-j|--json)  MODE=json ;;
		-w|--wait)
			if [ $# -lt 2 ]; then
				echo "net-state.sh: $1 requires STATE" >&2
				exit 64
			fi
			MODE=wait; shift; WANT=$1 ;;
		-t|--timeout)
			if [ $# -lt 2 ]; then
				echo "net-state.sh: $1 requires SECONDS" >&2
				exit 64
			fi
			shift; TO=$1
			case "$TO" in ''|*[!0-9]*)
				echo "net-state.sh: invalid timeout: $TO" >&2
				exit 64 ;;
			esac ;;
		-h|--help)
			sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'
			exit 0 ;;
		*) echo "usage: net-state.sh [-g|-r|-j|-w STATE [-t SEC]]" >&2; exit 64 ;;
	esac
	shift
done

case "$MODE" in
	raw)
		net_state >/dev/null; printf '%s\n' "${NET_CODE:-unknown}"
		;;
	json)
		net_state >/dev/null
		printf '{"state":"%s","code":"%s","age":"%s","source":"%s"}\n' \
			"${NET_STATE:-unknown}" "${NET_CODE:-}" "${NET_AGE:-}" "${NET_SOURCE:-}"
		;;
	wait)
		if net_wait "$WANT" "$TO"; then
			printf '%s\n' "$NET_STATE"
		else
			printf '%s\n' "$NET_STATE"
			exit 124
		fi
		;;
	*)
		net_state >/dev/null
		printf '%s\n' "${NET_STATE:-unknown}"
		case "${NET_STATE:-unknown}" in
			online)  exit 0 ;;
			offline) exit 1 ;;
			captive) exit 2 ;;
			curfew)  exit 4 ;;
			*)       exit 3 ;;
		esac
		;;
esac
