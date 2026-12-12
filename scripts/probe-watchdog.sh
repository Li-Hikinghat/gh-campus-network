#!/bin/sh
# probe-watchdog.sh — 长驻探针的看门狗
#
# 为什么需要它：procd 的 respawn 只认"进程退出"，而且崩够次数就彻底放手。
#   进程崩了       -> procd 秒级拉起（但崩够 retry 次后就不再管）
#   进程活着但卡死 -> procd 完全不知道
# 后者最阴：campus-guard 卡在某次 curl/ubus 里，页面照样能上（没人捣乱就行），
# 可一旦门户踢人，既没人去认证、也没人去回退——故障要等下一次断网才暴露。
#
# 所以两层分工，各管一段：
#   procd        ：秒级重启 + 崩溃风暴刹车（retry 有限，不无限打转）
#   probe-watchdog：分钟级兜底（procd 放手之后仍然能把它救回来）+ 留日志
#
# 判据是"心跳"而不是"进程在不在"：每个长驻探针每轮无条件刷新
# /tmp/<名字>.hb（epoch 秒）。cron 每 5 分钟跑一轮：
#   心跳在 max 秒内          -> 正常
#   心跳过期                 -> 记日志 + restart
#   进程不在                 -> 记日志 + restart
#   心跳文件还没出现         -> 先等（刚启动的正常现象），连续 3 轮都没有才算卡死
#   服务没 enable            -> 不管（那是人主动停的，看门狗不该替它起来）
# 同一服务两次重启至少隔 RESTART_GAP 秒，避免把抖动放大成风暴。
#
# 配置：/etc/probe-watchdog.conf，每行 "服务名 心跳文件 最大年龄秒"，# 开头为注释。
#       文件不存在就用下面的默认值。
#
# 用法：
#   sh /usr/libexec/probe-watchdog.sh        检查一轮（cron 用这个）
#   sh /usr/libexec/probe-watchdog.sh -v     同上，同时打到 stdout（手工排查）

TAG=probe-watchdog
RESTART_GAP=600            # 同一服务两次重启的最小间隔
MISS_LIMIT=3               # 连续几轮没有心跳文件就判定卡死（3 × 5min = 15min）
CONF="${PROBE_WATCHDOG_CONF:-/etc/probe-watchdog.conf}"
VERBOSE=0
[ "${1:-}" = "-v" ] && VERBOSE=1

# 默认监视对象。间隔分别是 20s / 30s / 60s，
# max 取各自间隔的 6–7 倍：容得下一次慢探测，又不会拖太久。
DEFAULTS='campus-guard /tmp/campus-guard.hb 180
diag-log /tmp/diag-log.hb 180
wb-blackbox /tmp/wb-blackbox.hb 420'

say() { logger -t "$TAG" "$*"; [ "$VERBOSE" = 1 ] && printf '%s\n' "$*"; return 0; }

# $1 服务名  $2 心跳文件  $3 心跳最大年龄
check_one() {
	name=$1
	hb=$2
	max=$3
	[ -n "$name" ] || return 0
	# 没 enable 就不归看门狗管
	ls /etc/rc.d/S[0-9]*"$name" >/dev/null 2>&1 || return 0

	running=0
	ubus call service list "{\"name\":\"$name\"}" 2>/dev/null \
		| grep -q '"running": *true' && running=1

	age=""
	if [ -n "$hb" ] && [ -f "$hb" ]; then
		t=$(cat "$hb" 2>/dev/null)
		case "$t" in ''|*[!0-9]*) t=0 ;; esac
		[ "$t" -gt 0 ] && age=$(( $(date +%s) - t ))
	fi

	miss=/tmp/probe-watchdog."$name".miss
	reason=""
	if [ "$running" != 1 ]; then
		reason="进程不在"
	elif [ -n "$age" ] && [ "$age" -gt "$max" ]; then
		reason="心跳 ${age}s 超过 ${max}s"
	elif [ -z "$age" ]; then
		# 心跳文件还没出现：刚启动是正常的，连等几轮再说
		n=$(cat "$miss" 2>/dev/null)
		case "$n" in ''|*[!0-9]*) n=0 ;; esac
		n=$((n + 1))
		printf '%s\n' "$n" > "$miss" 2>/dev/null
		if [ "$n" -lt "$MISS_LIMIT" ]; then
			[ "$VERBOSE" = 1 ] && say "$name 无心跳文件（第 ${n}/${MISS_LIMIT} 轮），再等一轮"
			return 0
		fi
		reason="连续 ${n} 轮没有心跳文件"
	fi

	[ -z "$reason" ] && { rm -f "$miss" 2>/dev/null; return 0; }

	stamp=/tmp/probe-watchdog."$name".stamp
	last=$(cat "$stamp" 2>/dev/null)
	case "$last" in ''|*[!0-9]*) last=0 ;; esac
	now=$(date +%s)
	if [ $((now - last)) -lt "$RESTART_GAP" ]; then
		say "$name 仍异常（$reason），$((now - last))s 前刚重启过，跳过"
		return 0
	fi

	printf '%s\n' "$now" > "$stamp" 2>/dev/null
	rm -f "$miss" 2>/dev/null
	say "RESTART $name：$reason"
	/etc/init.d/"$name" restart >/dev/null 2>&1
	return 0
}

run_list() {
	while read -r n h m; do
		case "$n" in ''|\#*) continue ;; esac
		check_one "$n" "$h" "${m:-300}"
	done
}

if [ -s "$CONF" ]; then
	run_list < "$CONF"
else
	printf '%s\n' "$DEFAULTS" | run_list
fi

[ "$VERBOSE" = 1 ] && say "一轮检查结束"
exit 0
