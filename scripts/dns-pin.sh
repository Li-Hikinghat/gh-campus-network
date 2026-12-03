#!/bin/sh
# dns-pin.sh — 把指定域名钉到"当前可用"的 IP，并定时自愈
#
# 用途：目标站点是 IP 级封锁（同一 SNI 换 IP 结果不同）时，
#       用本脚本把 DNS 的 A 记录改写到可用的边缘 IP。
#       域名级（SNI）封锁无效——判定方法见 reference/dns-pin.md。
#
# 部署：
#   cp dns-pin.sh /usr/libexec/dns-pin.sh && chmod 755 /usr/libexec/dns-pin.sh
#   cp dns-pin.conf.example /etc/dns-pin.conf   # 按需改候选
#   touch /etc/dns-pin.hosts
#   uci add_list dhcp.@dnsmasq[0].addnhosts='/etc/dns-pin.hosts'
#   uci commit dhcp
#   /etc/init.d/dnsmasq reload      # 生成新配置（文件内容的后续变更由本脚本 HUP 处理）
#   echo '* * * * * /usr/libexec/dns-pin.sh' >> /etc/crontabs/root   # 脚本自己按 2–3 分钟抖动节流
#   /etc/init.d/cron restart
#
# 手动跑一次看结果：DNS_PIN_DRY=1 /usr/libexec/dns-pin.sh
#
# 影响面：只改列出的域名的 A 记录；不碰路由、防火墙、NAT。

CONF="/etc/dns-pin.conf"
HOSTS="/etc/dns-pin.hosts"
STATE="/etc/dns-pin.state"
LOG="/tmp/dns-pin.log"
LOCK="/tmp/dns-pin.lock"
SKIPDIR="/tmp/dns-pin-skip"
DRY="${DNS_PIN_DRY:-0}"

log() {
	echo "$(date '+%F %T') $*" >> "$LOG"
	logger -t dns-pin "$*" 2>/dev/null
	if [ "$(wc -c < "$LOG" 2>/dev/null || echo 0)" -gt 65536 ]; then
		tail -n 200 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
	fi
}

probe() {
	# 必须发完整 HTTPS 请求：只测 TCP 会被透明代理/中间盒骗过
	curl -sS -o /dev/null --connect-timeout 3 --max-time 6 \
		--resolve "$1:443:$3" "$2" >/dev/null 2>&1
}

discover() {
	# 可选：从 DoH 补充候选（不同解析器视角可能给出不同边缘节点）
	curl -sS --max-time 6 -H 'accept: application/dns-json' \
		"https://doh.pub/dns-query?name=$1&type=A" 2>/dev/null \
		| grep -oE '"data":"[0-9]{1,3}(\.[0-9]{1,3}){3}"' \
		| sed 's/.*"data":"//; s/"$//'
}

state_get() {
	awk -v h="$1" '$1 == h { print $2; exit }' "$STATE" 2>/dev/null
}

state_set() {
	{
		awk -v h="$1" -v i="$2" '
			BEGIN { done = 0 }
			$1 == h { print h, i; done = 1; next }
			NF == 2 { print }
			END { if (!done) print h, i }
		' "$STATE" 2>/dev/null
	} > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
}

state_del() {
	awk -v h="$1" '$1 != h' "$STATE" > "$STATE.tmp" 2>/dev/null && mv "$STATE.tmp" "$STATE"
}

reload_dns() {
	# 关键：本类固件 ubus 没有 dnsmasq.reload；/etc/init.d/dnsmasq reload
	# 在配置未变时也不重读 addn-hosts。只有 SIGHUP 一定生效。
	pid="$(pidof dnsmasq 2>/dev/null)"
	if [ -n "$pid" ]; then
		kill -HUP $pid 2>/dev/null
	else
		/etc/init.d/dnsmasq restart >/dev/null 2>&1
	fi
}

rebuild_hosts() {
	{
		echo "# managed by /usr/libexec/dns-pin.sh; do not edit"
		awk 'NF == 2 { print $2, $1 }' "$STATE"
	} > "$HOSTS.tmp" && mv "$HOSTS.tmp" "$HOSTS"

	i=0
	ok=0
	while [ "$i" -lt 3 ]; do
		reload_dns
		sleep 1
		ok=1
		while read -r h ip; do
			[ -z "$h" ] && continue
			nslookup "$h" 127.0.0.1 2>/dev/null | grep -q "$ip" || ok=0
		done < "$STATE"
		[ "$ok" = 1 ] && break
		i=$((i + 1))
	done

	# 新加的域名可能被 dnsmasq 旧缓存压住，HUP 改不动；兜底重启一次
	if [ "$ok" != 1 ]; then
		/etc/init.d/dnsmasq restart >/dev/null 2>&1
		sleep 2
		log "dnsmasq restart fallback (HUP did not apply)"
	fi
}

# 锁：崩溃可能留下残留目录，超过 10 分钟视为失效并清掉
if [ -d "$LOCK" ]; then
	age=$(( $(date +%s) - $(stat -c %Y "$LOCK" 2>/dev/null || echo 0) ))
	[ "$age" -gt 600 ] && rmdir "$LOCK" 2>/dev/null
fi
mkdir "$LOCK" 2>/dev/null || exit 0
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

# 夜间静默：00:00–07:59 不探测。此间失效就保持失效，08:00 后第一轮再修。
h="$(date +%H)"
case "$h" in
	00|01|02|03|04|05|06|07) exit 0 ;;
esac

# 抖动：跑完一轮后 120–180 秒内不再运行。
# cron 每分钟唤醒，靠这里判断是否到点，避免固定节拍被识别。
SCHED=/tmp/dns-pin-sched
mkdir -p "$SCHED" 2>/dev/null
now="$(date +%s)"
if [ -f "$SCHED/next" ] && [ "$now" -lt "$(cat "$SCHED/next" 2>/dev/null || echo 0)" ]; then
	exit 0
fi
# 2 或 3 分钟随机（cron 每分钟唤醒，实际间隔 120–180 秒）
mins="$(awk -v s="$now" 'BEGIN { srand(s); printf "%d", 2 + int(rand() * 2) }')"
echo $((now + mins * 60)) > "$SCHED/next"

[ -f "$CONF" ] || { log "missing $CONF"; exit 1; }
[ -f "$STATE" ] || : > "$STATE"
rm -f "$STATE.tmp" "$HOSTS.tmp"
mkdir -p "$SKIPDIR" 2>/dev/null

dirty=0

while IFS='|' read -r host url cands; do
	case "$host" in ''|\#*) continue ;; esac

	# 全部候选都失败的域名退避 30 分钟，避免持续探测被封的目标
	skipfile="$SKIPDIR/$host"
	if [ -f "$skipfile" ] && [ "$(date +%s)" -lt "$(cat "$skipfile" 2>/dev/null || echo 0)" ]; then
		continue
	fi

	cur="$(state_get "$host")"

	# 当前 IP 可用：保持不动，避免抖动
	if [ -n "$cur" ] && { probe "$host" "$url" "$cur" || probe "$host" "$url" "$cur"; }; then
		rm -f "$skipfile"
		continue
	fi

	[ -n "$cur" ] && log "$host: current $cur unreachable, discovering"

	found=""
	for ip in $cands $(discover "$host"); do
		[ "$ip" = "$cur" ] && continue
		if probe "$host" "$url" "$ip" || probe "$host" "$url" "$ip"; then
			found="$ip"
			break
		fi
	done

	if [ -n "$found" ]; then
		rm -f "$skipfile"
		if [ "$DRY" = 1 ]; then
			echo "[DRY] $host -> $found"
		else
			state_set "$host" "$found"
			dirty=1
			log "pinned $host -> $found"
		fi
	else
		echo "[FAIL] $host: no candidate reachable"
		if [ "$DRY" = 1 ]; then
			echo "[DRY] unpin $host (all candidates failed)"
		else
			# 继续指着一个死 IP 比回落到上游更糟：解除该域名的钉住
			state_del "$host"
			dirty=1
			log "ALL-FAIL $host: unpinned, fallback to upstream; back off 10m"
		fi
		echo $(( $(date +%s) + 600 )) > "$skipfile"
	fi
done < "$CONF"

# 清理配置里已删除的域名，避免残留钉住
if [ -s "$STATE" ]; then
	cp "$STATE" "$STATE.scan"
	while read -r h ip; do
		[ -z "$h" ] && continue
		if ! grep -q "^$h|" "$CONF" 2>/dev/null; then
			if [ "$DRY" = 1 ]; then
				echo "[DRY] unpin $h"
			else
				state_del "$h"
				dirty=1
				log "unpinned $h (removed from conf)"
			fi
		fi
	done < "$STATE.scan"
	rm -f "$STATE.scan"
fi

# hosts 与 state 不一致时重建（防止手工改文件造成漂移）
if [ "$DRY" != 1 ] && [ -s "$STATE" ]; then
	while read -r h ip; do
		[ -z "$h" ] && continue
		line="$(awk -v h="$h" '$2 == h { print $1; exit }' "$HOSTS" 2>/dev/null)"
		if [ "$line" != "$ip" ]; then
			dirty=1
			log "hosts/state mismatch for $h ($line != $ip)"
			break
		fi
	done < "$STATE"
fi

if [ "$dirty" = 1 ] && [ "$DRY" != 1 ]; then
	rebuild_hosts
	log "hosts rebuilt and dnsmasq reloaded"
fi

exit 0
