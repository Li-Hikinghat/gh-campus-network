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
# 面板联动：每跑完一轮写 /tmp/dns-pin.status（每行一个 JSON 对象，
#           monitor-daemon 原样拼成 "pin":[...]）。没有这个文件时面板不显示该卡。
#           字段：h=域名 ok=可达候选数 tot=候选总数 st=pinned|unpinned ts=写入时刻
#
# 影响面：只改列出的域名的 A 记录；不碰路由、防火墙、NAT。

CONF="/etc/dns-pin.conf"
HOSTS="/etc/dns-pin.hosts"
STATE="/etc/dns-pin.state"
STATUS="/tmp/dns-pin.status"
LOG="/tmp/dns-pin.log"
LOCK="/tmp/dns-pin.lock"
SKIPDIR="/tmp/dns-pin-skip"
DRY="${DNS_PIN_DRY:-0}"
# 单次探测上限（秒）。线路上有限速时放宽到 12–20，避免把"慢"判成"死"。
PROBE_TIMEOUT="${DNS_PIN_PROBE_TIMEOUT:-8}"

log() {
	echo "$(date '+%F %T') $*" >> "$LOG"
	logger -t dns-pin "$*" 2>/dev/null
	if [ "$(wc -c < "$LOG" 2>/dev/null || echo 0)" -gt 65536 ]; then
		tail -n 200 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
	fi
}

probe() {
	# 必须发完整 HTTPS 请求：只测 TCP 会被透明代理/中间盒骗过
	# 探针要"小"：先 HEAD（只取响应头），不行再 GET 前 1 KB。
	# 用首页 / manifest.json 这类大响应，在被限速的线路上会把"慢"误判成"死"：
	# 实测某线路 GitHub 只有 40–50 KB/s，6 秒超时下必然判不可达，
	# 于是每轮都重钉一次 + 一次 dnsmasq HUP，纯抖动。
	# 只判可达性，不看状态码：403/404/405 同样证明 TLS + HTTP 往返正常。
	curl -sS -I -o /dev/null --connect-timeout 4 --max-time "$PROBE_TIMEOUT" \
		--resolve "$1:443:$3" "$2" >/dev/null 2>&1 && return 0
	curl -sS -o /dev/null --connect-timeout 4 --max-time "$PROBE_TIMEOUT" \
		--range 0-1023 --resolve "$1:443:$3" "$2" >/dev/null 2>&1
}

status_add() {
	# 面板状态行。域名只允许 [A-Za-z0-9._-]（见主循环的校验），写进 JSON 不用转义
	if [ "$DRY" = 1 ]; then
		echo "[DRY] status $1 $2/$3 $4 ${5:-}"
		return
	fi
	# ip 是本轮钉住/待钉的地址，面板上直接显示，省得再去翻 hosts
	printf '{"h":"%s","ok":%s,"tot":%s,"st":"%s","ip":"%s","ts":%s}\n' \
		"$1" "$2" "$3" "$4" "${5:-}" "$(date +%s)" >> "$STATUS.tmp"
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
rm -f "$STATE.tmp" "$HOSTS.tmp" "$STATUS.tmp"
: > "$STATUS.tmp"
mkdir -p "$SKIPDIR" 2>/dev/null

dirty=0

while IFS='|' read -r host url cands; do
	case "$host" in ''|\#*) continue ;; esac
	# 域名要原样写进面板的 JSON，出现别的字符直接跳过（配置写错时给日志，不污染页面）
	case "$host" in
		*[!A-Za-z0-9._-]*) log "skip invalid host: $host"; continue ;;
	esac

	# 候选总数按配置行算；DoH 补出来的 IP 只做兜底，不计入面板的 x/y
	tot=0
	for ip in $cands; do tot=$((tot + 1)); done

	# 缺探测 URL 或没有候选的行走不通，硬跑只会在面板上显示 0/0，直接跳过并记日志
	if [ -z "$url" ] || [ "$tot" = 0 ]; then
		log "skip bad conf line for $host (need probe url and candidates)"
		continue
	fi

	# 全部候选都失败的域名退避 10 分钟，避免持续探测被封的目标。
	# 退避期不探测，面板就保持「解绑*直连」——这正是退避的语义
	skipfile="$SKIPDIR/$host"
	if [ -f "$skipfile" ] && [ "$(date +%s)" -lt "$(cat "$skipfile" 2>/dev/null || echo 0)" ]; then
		status_add "$host" 0 "$tot" unpinned
		continue
	fi

	cur="$(state_get "$host")"
	cur_seen=0
	cur_ok=0
	ok=0
	good=""

	# 全量探测：面板要显示 x/y，每个候选都必须试一次。
	# 这里失败不重试（5 个死 IP 逐个重试能把一轮拖到 1 分钟），
	# 真正决定是否切走的那次探测在下面单独确认。
	for ip in $cands; do
		[ -z "$ip" ] && continue
		[ "$ip" = "$cur" ] && cur_seen=1
		if probe "$host" "$url" "$ip"; then
			ok=$((ok + 1))
			good="$good $ip"
			[ "$ip" = "$cur" ] && cur_ok=1
		fi
	done

	# 钉住的 IP 可能来自 DoH（不在候选里）：单独探，失败再确认一次
	if [ -n "$cur" ] && [ "$cur_seen" = 0 ]; then
		{ probe "$host" "$url" "$cur" || probe "$host" "$url" "$cur"; } && cur_ok=1
	fi
	# 候选里的当前 IP 首探失败时再确认一次，避免单次抖动就切走
	if [ -n "$cur" ] && [ "$cur_seen" = 1 ] && [ "$cur_ok" = 0 ] \
		&& probe "$host" "$url" "$cur"; then
		cur_ok=1
		ok=$((ok + 1))
	fi

	# 当前 IP 可用：保持不动，避免抖动
	if [ -n "$cur" ] && [ "$cur_ok" = 1 ]; then
		rm -f "$skipfile"
		status_add "$host" "$ok" "$tot" pinned "$cur"
		continue
	fi

	[ -n "$cur" ] && log "$host: current $cur unreachable, discovering"

	# 切走前对探通过的候选再确认一次，只有两次都通才换
	found=""
	for ip in $good; do
		[ "$ip" = "$cur" ] && continue
		if probe "$host" "$url" "$ip"; then
			found="$ip"
			break
		fi
	done
	if [ -z "$found" ]; then
		# 候选全废时才问 DoH：它给的是另一批边缘节点，日常不该为它多发请求
		for ip in $(discover "$host"); do
			[ "$ip" = "$cur" ] && continue
			case " $good " in *" $ip "*) continue ;; esac
			if probe "$host" "$url" "$ip"; then
				found="$ip"
				break
			fi
		done
	fi

	if [ -n "$found" ]; then
		rm -f "$skipfile"
		if [ "$DRY" = 1 ]; then
			echo "[DRY] $host -> $found ($ok/$tot 可达)"
		else
			state_set "$host" "$found"
			dirty=1
			log "pinned $host -> $found ($ok/$tot reachable)"
		fi
		status_add "$host" "$ok" "$tot" pinned "$found"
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
		status_add "$host" 0 "$tot" unpinned
	fi
done < "$CONF"

# 只有完整跑完一轮才替换：脚本被中断（信号、OOM）时面板继续显示上一轮，而不是半截数据
[ "$DRY" = 1 ] || mv "$STATUS.tmp" "$STATUS"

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
