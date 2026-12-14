#!/bin/sh
# procd 负责秒级拉起，开机补检和每 5 分钟的 cron 负责查卡死、重试耗尽。
# /etc/probe-watchdog.conf 每行：服务名 心跳文件 最大年龄秒。留空用默认表。
# -v 记录并执行恢复；--check 只读检查，不写日志、状态或调用恢复命令。
TAG=probe-watchdog
RESTART_GAP=600
MISS_LIMIT=3
CONF="${PROBE_WATCHDOG_CONF:-/etc/probe-watchdog.conf}"
VERBOSE=0
CHECK=0
case "${1:-}" in
	--check) CHECK=1; VERBOSE=1 ;;
	-v) VERBOSE=1 ;;
	'') ;;
	*) echo 'usage: probe-watchdog.sh [-v|--check]' >&2; exit 2 ;;
esac

DEFAULTS='campus-guard /tmp/campus-guard.hb 180
diag-log /tmp/diag-log.hb 180
wb-blackbox /tmp/wb-blackbox.hb 420
campus-drcom /tmp/campus-drcom.hb 120
disguise-gate /tmp/disguise-gate.hb 180
monitor /tmp/monitor.json 60'

say() {
	[ "$CHECK" = 1 ] || logger -t "$TAG" "$*"
	[ "$VERBOSE" = 0 ] || printf '%s\n' "$*"
}
number() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; }

# ubus 无响应或 JSON 损坏时没有足够证据判断进程死亡，留到下一轮。
load_service() {
	svc=$(ubus call service list "{\"name\":\"$name\"}" 2>/dev/null) &&
		[ -n "$svc" ] && jsonfilter -s "$svc" -e '@' >/dev/null 2>&1
}
field() { jsonfilter -s "$svc" -e "@['$name'].instances['$1'].$2" 2>/dev/null; }

# 只用 uptime 计算冷却。旧版本 stamp 是 epoch，数值大于 uptime 时自动忽略。
recover() {
	local key="$1" action="$2" reason="$3" stamp last rc
	stamp=/tmp/probe-watchdog.$key.stamp
	last=$(cat "$stamp" 2>/dev/null)
	if number "$last" && [ "$last" -le "$up" ] && [ $((up - last)) -lt "$RESTART_GAP" ]; then
		say "$key 仍异常（$reason），$((up - last))s 前已恢复过，跳过"
		return 0
	fi
	if [ "$CHECK" = 1 ]; then say "$key 需要 $action（$reason），仅检查"; return 0; fi
	say "$action $key：$reason"
	# jump 用 procd reload 重新提交实例定义，不走会清空闸门状态的 stop_service。
	/etc/init.d/"$name" "$action" </dev/null >/dev/null 2>&1
	rc=$?
	if [ "$rc" -ne 0 ]; then
		say "$key $action 失败（rc=$rc），下轮重试"
		return 0
	fi
	if ! load_service || [ "$(field "$instance" running)" != true ]; then
		say "$key 未确认运行，下轮重试"
		return 0
	fi
	printf '%s\n' "$up" > "$stamp"
	rm -f "/tmp/probe-watchdog.$key.miss"
}

# epoch 心跳兼容旧进程。记录观察时间，绝不替服务写心跳。
# 同一个样本重复出现时，按单调时间累计年龄，校时最多宽限一轮。
heartbeat_age() {
	local t now age prev old_up old_t old_age old_now start elapsed
	if [ "$name" = monitor ] && [ "${hb##*/}" = monitor.json ]; then
		t=$(jsonfilter -i "$hb" -e '@.up' 2>/dev/null)
		# 面板按秒取整，读取快照后再取 uptime，允许不足一秒的取整差。
		now=$(cut -d. -f1 /proc/uptime 2>/dev/null)
		number "$t" && number "$now" && [ "$t" -le $((now + 1)) ] || return 1
		age=$((now - t))
		[ "$age" -ge 0 ] || age=0
		echo "$age"; return 0
	fi
	t=$(cat "$hb" 2>/dev/null)
	number "$t" && [ "$t" -gt 0 ] || return 1
	now=$(date +%s)
	age=$((now - t))
	prev=/tmp/probe-watchdog.$name.sample
	if [ -s "$prev" ] && read -r old_up old_t old_age old_now < "$prev" &&
		number "$old_up" && number "$old_age" && number "$old_now" && [ "$up" -ge "$old_up" ]; then
		elapsed=$((up - old_up))
		if [ "$old_t" = "$t" ]; then
			age=$((old_age + elapsed))
		elif [ $((now - old_now - elapsed)) -gt 5 ] && [ "$age" -gt "$max" ]; then
			age=0
		fi
	fi
	# 首轮校时或进程刚重启，旧心跳可能早于该 PID 出生时间。
	# 进程本身已经活过阈值时，不能仅因它还年轻就掩盖真实卡死。
	if [ "$age" -gt "$max" ] && number "$pid" && [ -r "/proc/$pid/stat" ]; then
		start=$(awk '{sub(/^.*\) /, ""); print $20}' "/proc/$pid/stat" 2>/dev/null)
		if number "$start" && [ $((up - start / 100)) -le "$max" ]; then age=0; fi
	fi
	[ "$age" -ge 0 ] || age=0
	[ "$CHECK" = 1 ] || printf '%s %s %s %s\n' "$up" "$t" "$age" "$now" > "$prev"
	echo "$age"
}

check_one() {
	local name="$1" hb="$2" max="$3" instance=instance1 svc running pid age miss count enabled
	case "$name" in ''|*[!a-zA-Z0-9_.-]*) return 0 ;; esac
	number "$max" || { say "$name 心跳阈值无效"; return 0; }
	ls /etc/rc.d/S[0-9][0-9]"$name" >/dev/null 2>&1 || return 0
	case "$name" in
		campus-drcom)
			enabled=$(uci -q get campus-drcom.main.enabled 2>/dev/null)
			case "$enabled" in 0|off|false|no|disabled) return 0 ;; esac ;;
		monitor) [ ! -e /tmp/gh-monitor-stopped ] || return 0 ;;
	esac
	load_service || { say "$name 无法读取 procd 状态，跳过"; return 0; }
	running=$(field "$instance" running)
	if [ -z "$running" ]; then instance=main; running=$(field "$instance" running); fi
	if [ "$running" != true ]; then
		# 服务完全未注册时，重启后 procd 会重新分配默认的 instance1。
		[ -n "$running" ] || instance=instance1
		recover "$name" restart '主进程不在'; return 0
	fi
	pid=$(field "$instance" pid)
	miss=/tmp/probe-watchdog.$name.miss
	if age=$(heartbeat_age); then
		[ "$CHECK" = 1 ] || rm -f "$miss"
		if [ "$age" -gt "$max" ]; then
			recover "$name" restart "心跳 ${age}s 超过 ${max}s"; return 0
		fi
		[ "$VERBOSE" = 0 ] || say "$name 主进程运行中，心跳 ${age}s"
	else
		count=$(cat "$miss" 2>/dev/null)
		number "$count" || count=0
		count=$((count + 1))
		[ "$CHECK" = 1 ] || printf '%s\n' "$count" > "$miss"
		if [ "$count" -ge "$MISS_LIMIT" ]; then
			recover "$name" restart "连续 $count 轮无有效心跳"; return 0
		fi
		[ "$VERBOSE" = 0 ] || say "$name 无有效心跳（$count/$MISS_LIMIT）"
	fi
	# 仅新版注册的可选跳转实例需要兜底。未装面板、LAN 尚未就绪时没有 jump。
	if [ "$name" = disguise-gate ] && [ "$(field jump running)" = false ] &&
		[ ! -e /tmp/gh-monitor-stopped ] && [ -s /www/monitor/index.html ] &&
		[ -x /www/cgi-bin/monitor ] && [ -x /usr/libexec/gh-monitor-jump/jump ]; then
		instance=jump
		recover "$name.jump" reload '跳转进程不在'
	fi
}

run_list() {
	while read -r n h m rest; do
		case "$n" in ''|\#*) continue ;; esac
		check_one "$n" "$h" "${m:-300}"
	done
}

up=$(cut -d. -f1 /proc/uptime 2>/dev/null)
number "$up" && command -v jsonfilter >/dev/null 2>&1 || { say '缺少 uptime 或 jsonfilter，本轮跳过'; exit 1; }
if [ -s "$CONF" ]; then
	run_list < "$CONF"
else
	printf '%s\n' "$DEFAULTS" | run_list
fi
exit 0
