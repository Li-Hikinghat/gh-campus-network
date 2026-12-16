#!/bin/sh
# dns-pin.sh — 把指定域名钉到"当前可用"的 IP，并定时自愈
#
# 用途：目标站点是 IP 级封锁（同一 SNI 换 IP 结果不同）时，
#       用本脚本把 DNS 的 A 记录改写到可用的边缘 IP。
#       域名级（SNI）封锁无效——判定方法见 reference/dns-pin.md。
#
# 前置：只在"有网"时工作，判据走 /usr/libexec/net-state.sh（online 才继续）。
#       无网 / 被门户劫持（captive）时直接跳过本轮，节拍会排到下一个周期；
#       跳过时把 status 全部标成 silent（面板显示「静默」，不探测、不动 hosts/state）。
#       临时关掉这道闸：DNS_PIN_REQUIRE_NET=0（不建议，断网时会白换地址）。
#
# 部署：见 SKILL.md 第 11 步。现场路径与默认值不同时，写 /etc/dns-pin.env 覆盖
#       （DNS_PIN_CONF / DNS_PIN_STATE / DNS_PIN_HOSTS / DNS_PIN_POOL），
#       不要直接改脚本里的默认值，否则下次同步会把改动冲掉。
#
# 落点与介质（别弄混，改 env 只改路径不改介质）：
#   conf / state / hosts / pool → /etc（overlay 闪存）：必须跨重启保留。
#     dnsmasq 的 addnhosts 指向 hosts，启动时该文件不存在就没有钉住记录；
#     且重启后要等 2–6 分钟才有第一轮探测，这段窗口内所有域名都回落上游解析。
#   status / log / lock / sched / skip / fail / ok → /tmp（tmpfs）：重启即清，
#     失败计数与稳定轮计数归零正好等于"重新开始数"，面板也不会读到隔夜的旧状态。
#   写入量：变更轮约 1 KB（hosts ≈255 B + 必要时 state/pool），
#     按现场节奏（1–2 次重建/小时）不足 50 KB/天，对 943 MB overlay 属噪声级。
#     所以不要为了"省写入"把 state 迁到 /tmp——代价是重启后几十分钟的回落窗口。
#
# 手动跑一次看结果：DNS_PIN_DRY=1 /usr/libexec/dns-pin.sh
#
# 面板联动：每跑完一轮写 /tmp/dns-pin.status（每行一个 JSON 对象，
#           monitor-daemon 原样拼成 "pin":[...]）。没有这个文件时面板不显示该卡。
#           字段：h=域名 st=pinned|failing|unpinned|silent ip=当前地址 n=连续失败轮数
#                 c=本轮实际探测过的地址数（只有 failing 有意义，其它状态为 0） ts=时刻
#                 p=当前IP池大小 ch=IP更换次数（首次钉住不算） ct=最近更换/首次钉住时刻
#
# 四个状态：
#   pinned   当前钉住的地址探测通过
#   failing  全部候选都不通，但还没到「连续 FAIL_ROUNDS 轮」的阈值，仍钉着旧地址
#   unpinned 已解除钉住，回落上游解析，并退避 BACKOFF 秒
#   silent   夜间静默 / 无网静默，本轮未探测（保留当前 IP、池大小与更换记录，不改 hosts/state）
#
# IP 池（奖惩机制）：/etc/dns-pin.pool 每行 `域名 ip ip ...`，首次见到域名时用
#   conf 候选播种，之后由脚本自己长/缩：
#     当前地址不通的轮次 → 从 DoH 发现的新地址里取 POOL_GROW 个进池，上限 POOL_MAX
#       池 ≤ POOL_MULTI_MAX（默认 3）时用两个 DoH 源（腾讯 doh.pub / 阿里 dns.alidns.com，
#       顺序由 urandom.sh 随机决定）：先问第一个源，探到可用地址就不再问第二个源；
#       两个源都问了仍全不通时，两边的应答一起进池。池 > POOL_MULTI_MAX 时只问腾讯。
#       若两个源返回的 IP 完全一样（去重排序后相同）且池 > DUP_RETRY_POOL_MIN（默认 3），
#       向先请求的那个源再请求一次（DoH 轮换应答，通常能拿到另一个边缘地址）。
#     当前地址通的稳定轮次 → 每连续 SHRINK_ROUNDS（默认 2）个稳定轮删池尾（跳过当前
#       地址）1 个，下限 POOL_MIN；中间只要出现一次不通轮，连续计数归零
#     池满时不再增长，改为轮换（新地址替换池尾非当前项）——否则 8 个全死会卡住
#
# 只报状态，不报"几个候选可达"：那个分母要么逼着每轮把池子全探一遍，要么因短路
# 探测恒等于 1/1（看着像"只剩一个 IP 可达"，实际是假信息）。见 reference/dns-pin.md §4.10。
# 例外只有一个：全不通那一轮必然把所有候选都探过（没有可短路的目标），此时计数是
# 真实值，写成 c 供面板显示"新旧 N 个IP全不可达"。这是实探数，不是"可达分母"。
#
# 影响面：只改列出的域名的 A 记录；不碰路由、防火墙、NAT。

[ -r /etc/dns-pin.env ] && . /etc/dns-pin.env

CONF="${DNS_PIN_CONF:-/etc/dns-pin.conf}"
HOSTS="${DNS_PIN_HOSTS:-/etc/dns-pin.hosts}"
STATE="${DNS_PIN_STATE:-/etc/dns-pin.state}"
POOL="${DNS_PIN_POOL:-/etc/dns-pin.pool}"
STATUS="${DNS_PIN_STATUS:-/tmp/dns-pin.status}"
LOG="${DNS_PIN_LOG:-/tmp/dns-pin.log}"
LOCK="${DNS_PIN_LOCK:-/tmp/dns-pin.lock}"
SCHED="${DNS_PIN_SCHED:-/tmp/dns-pin-sched}"
SKIPDIR="${DNS_PIN_SKIPDIR:-/tmp/dns-pin-skip}"
FAILDIR="${DNS_PIN_FAILDIR:-/tmp/dns-pin-fail}"
OKDIR="${DNS_PIN_OKDIR:-/tmp/dns-pin-ok}"
CHANGEDIR="${DNS_PIN_CHANGEDIR:-/tmp/dns-pin-change}"
# 记住上一次判定到的网络状态，让"无网跳过"只在状态变化时记一行日志
NET_LIFE="${DNS_PIN_NETSTATE:-/tmp/dns-pin.netstate}"
DRY="${DNS_PIN_DRY:-0}"
# 单次探测上限（秒）。线路上有限速时放宽到 12–20，避免把"慢"判成"死"。
PROBE_TIMEOUT="${DNS_PIN_PROBE_TIMEOUT:-8}"
# 奖惩机制的边界：池 2–8 个地址，失败轮 +2，每 SHRINK_ROUNDS 个稳定轮 -1
POOL_MAX="${DNS_PIN_POOL_MAX:-8}"
POOL_MIN="${DNS_PIN_POOL_MIN:-2}"
POOL_GROW="${DNS_PIN_POOL_GROW:-2}"
# 池 ≤ 这个数时，DoH 发现/扩池改用多源（腾讯 + 阿里，随机顺序，短路）
POOL_MULTI_MAX="${DNS_PIN_POOL_MULTI_MAX:-3}"
# 两个 DoH 源返回完全相同的 IP 时，池 > 这个数才向先请求的源再要一次
DUP_RETRY_POOL_MIN="${DNS_PIN_DUP_RETRY_POOL_MIN:-3}"
# 连续几个稳定轮才缩池 1 个
SHRINK_ROUNDS="${DNS_PIN_SHRINK_ROUNDS:-2}"
# 连续几轮全部不通才回落上游；退避多久再试
FAIL_ROUNDS="${DNS_PIN_FAIL_ROUNDS:-3}"
BACKOFF="${DNS_PIN_BACKOFF:-600}"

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

doh_query() {
	# $1 源（tencent|aliyun） $2 域名 → 输出该 DoH 给出的 A 记录（每行一个）
	# 两家应答格式略有差异：doh.pub 的 Question 是数组、alidns 是对象，但 Answer 里
	# 都是 {"name":...,"type":1,"data":"IP"}，只抓 data 为 IPv4 的项即可。
	# alidns 必须用 /resolve（JSON 接口）；/dns-query 只收 wireformat，会报
	# "no 'dns' query parameter found"。
	case "$1" in
		aliyun) _url="https://dns.alidns.com/resolve?name=$2&type=A" ;;
		*)      _url="https://doh.pub/dns-query?name=$2&type=A" ;;
	esac
	curl -sS --max-time 6 -H 'accept: application/dns-json' "$_url" 2>/dev/null \
		| grep -oE '"data":"[0-9]{1,3}(\.[0-9]{1,3}){3}"' \
		| sed 's/.*"data":"//; s/"$//'
}

discover() {
	# 兼容单源调用：腾讯 doh.pub
	doh_query tencent "$1"
}

doh_pair_order() {
	# 两个 DoH 源的随机请求顺序（先腾讯还是先阿里）。
	# 随机数必须来自 /usr/libexec/urandom.sh（CSPRNG，拒绝采样）；拿不到熵时
	# 回落固定顺序（先腾讯），不退回 $RANDOM / awk srand。
	_r=""
	if [ -r /usr/libexec/urandom.sh ]; then
		. /usr/libexec/urandom.sh
		_r=$(urandom_range 0 1 2>/dev/null)
	fi
	case "$_r" in
		1) echo "aliyun tencent" ;;
		*) echo "tencent aliyun" ;;
	esac
}

doh_sources() {
	# $1 当前池大小：池 ≤ POOL_MULTI_MAX 用两个源（随机顺序），否则只问腾讯
	if [ "$1" -le "$POOL_MULTI_MAX" ]; then
		doh_pair_order
	else
		echo tencent
	fi
}

same_ips() {
	# $1 $2 两个 IP 列表：去重排序后完全相同才返回 0（"两个源返回了一样的 IP"）
	[ -n "$1" ] && [ -n "$2" ] || return 1
	_a="$(printf '%s\n' $1 | sort -u | tr '\n' ' ')"
	_b="$(printf '%s\n' $2 | sort -u | tr '\n' ' ')"
	[ "$_a" = "$_b" ]
}

try_doh_ips() {
	# $1 host $2 url $3 "ip ip ..."：逐个探测池外且非当前的地址（短路 + 二次确认）。
	# 同一轮里已探过的地址（如两个 DoH 源返回同一个 IP）不重复探测；tried 由主循环初始化。
	# 找到可用地址写入主循环的全局 found 并返回 0；probed 同步累加。
	for ip in $3; do
		case " $pool " in *" $ip "*) continue ;; esac
		[ "$ip" = "$cur" ] && continue
		case " $tried " in *" $ip "*) continue ;; esac
		tried="${tried:+$tried }$ip"
		probed=$((probed + 1))
		probe "$1" "$2" "$ip" || continue
		probe "$1" "$2" "$ip" && { found="$ip"; return 0; }
	done
	return 1
}

status_add() {
	# $1 host $2 st $3 当前地址 $4 连续失败轮数 $5 本轮实探地址数（仅 failing 有意义）
	# 域名只允许 [A-Za-z0-9._-]（见主循环的校验），写进 JSON 不用转义
	# 额外字段：p=当前 IP 池大小，ch=IP 更换次数（首次钉住不算），ct=最近一次更换/首次钉住时刻
	if [ "$DRY" = 1 ]; then
		echo "[DRY] status $1 $2 ${3:-} ${4:-0} ${5:-0}"
		return
	fi
	_psz="$(pool_count "$(pool_get "$1")")"
	# 老版本升级后没有更换记录的已钉住域名：用当前地址补一条基线，ch=0
	if [ -n "${3:-}" ] && [ ! -f "$CHANGEDIR/$1" ]; then
		change_record "$1" "$3"
	fi
	_ch=0; _ct=0
	if [ -f "$CHANGEDIR/$1" ]; then
		read -r _ch _ct _cip < "$CHANGEDIR/$1" 2>/dev/null
	fi
	case "$_ch" in ''|*[!0-9]*) _ch=0 ;; esac
	case "$_ct" in ''|*[!0-9]*) _ct=0 ;; esac
	printf '{"h":"%s","st":"%s","ip":"%s","n":%s,"c":%s,"p":%s,"ch":%s,"ct":%s,"ts":%s}\n' \
		"$1" "$2" "${3:-}" "${4:-0}" "${5:-0}" "${_psz:-0}" "$_ch" "$_ct" "$(date +%s)" >> "$STATUS.tmp"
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

# ---- IP 池：每行 `域名 ip ip ...`，顺序即优先级 ----

pool_get() {
	awk -v h="$1" '$1 == h { $1 = ""; sub(/^ +/, ""); print; exit }' "$POOL" 2>/dev/null
}

pool_set() {
	# $1 host $2 "ip ip ..."（空串 = 删掉该行）
	if [ -z "$2" ]; then
		awk -v h="$1" '$1 != h' "$POOL" 2>/dev/null > "$POOL.tmp" && mv "$POOL.tmp" "$POOL"
		return
	fi
	{
		awk -v h="$1" -v l="$2" '
			BEGIN { done = 0 }
			$1 == h { print h, l; done = 1; next }
			NF { print }
			END { if (!done) print h, l }
		' "$POOL" 2>/dev/null
	} > "$POOL.tmp" && mv "$POOL.tmp" "$POOL"
}

pool_count() {
	n=0
	for i in $1; do n=$((n + 1)); done
	echo "$n"
}

pool_drop_last() {
	# $1 list $2 cur → 去掉"最后一个不是 cur 的项"，保留顺序
	awk -v l="$1" -v c="$2" '
		BEGIN {
			k = split(l, a, " ")
			drop = 0
			for (i = k; i >= 1; i--) if (a[i] != c) { drop = i; break }
			out = ""
			for (i = 1; i <= k; i++) {
				if (i == drop) continue
				out = (out == "" ? a[i] : out " " a[i])
			}
			print out
		}'
}

pool_add() {
	# $1 host $2 ip：去重追加
	list="$(pool_get "$1")"
	case " $list " in *" $2 "*) return 0 ;; esac
	if [ -z "$list" ]; then
		pool_set "$1" "$2"
	else
		pool_set "$1" "$list $2"
	fi
}

pool_shrink() {
	# 稳定轮：删池尾 1 个（跳过当前钉住的地址），下限 POOL_MIN
	list="$(pool_get "$1")"
	[ -z "$list" ] && return 0
	[ "$(pool_count "$list")" -le "$POOL_MIN" ] && return 0
	cur="$(state_get "$1")"
	new="$(pool_drop_last "$list" "$cur")"
	[ -n "$new" ] || return 0
	pool_set "$1" "$new"
	log "pool shrink $1 -> $new"
}

pool_expand() {
	# 不通轮：补最多 POOL_GROW 个新地址，上限 POOL_MAX；满了就从池尾淘汰等量的旧地址。
	# 淘汰和追加必须一次算完：分两步做的话，第二个新地址会把刚加进去的第一个挤掉。
	# $1 host $2（可选）本轮已经拿到的 DoH 结果，避免重复请求
	# 没带结果时自己问：池 ≤ POOL_MULTI_MAX 问两个源（随机顺序），否则只问腾讯。
	# 两个源返回完全一样的 IP 且池 > DUP_RETRY_POOL_MIN 时，向先请求的源再要一次。
	list="$(pool_get "$1")"
	cur="$(state_get "$1")"
	ips="$2"
	if [ -z "$ips" ]; then
		_pc="$(pool_count "$list")"
		_first_src=""; _first_ans=""; _second_ans=""; _qn=0
		for _src in $(doh_sources "$_pc"); do
			_ans="$(doh_query "$_src" "$1")"
			_qn=$((_qn + 1))
			if [ "$_qn" = 1 ]; then
				_first_src="$_src"; _first_ans="$_ans"
			else
				_second_ans="$_ans"
			fi
			[ -n "$_ans" ] && ips="${ips:+$ips }$_ans"
		done
		if [ -n "$_second_ans" ] && [ "$_pc" -gt "$DUP_RETRY_POOL_MIN" ] \
			&& same_ips "$_first_ans" "$_second_ans"; then
			_ans="$(doh_query "$_first_src" "$1")"
			[ -n "$_ans" ] && ips="${ips:+$ips }$_ans"
		fi
	fi
	[ -z "$ips" ] && return 0

	add=""
	n=0
	for ip in $ips; do
		[ "$n" -ge "$POOL_GROW" ] && break
		[ "$ip" = "$cur" ] && continue
		case " $list " in *" $ip "*) continue ;; esac
		case " $add " in *" $ip "*) continue ;; esac
		add="${add:+$add }$ip"
		n=$((n + 1))
	done
	[ -z "$add" ] && return 0

	pool_set "$1" "$(awk -v l="$list" -v a="$add" -v c="$cur" -v max="$POOL_MAX" '
		BEGIN {
			k = split(l, L, " "); m = split(a, A, " ")
			excess = k + m - max
			if (excess < 0) excess = 0
			# 从池尾往前淘汰，跳过当前钉住的地址
			for (i = k; i >= 1 && excess > 0; i--)
				if (L[i] != c) { drop[i] = 1; excess-- }
			out = ""
			for (i = 1; i <= k; i++) {
				if (drop[i]) continue
				out = (out == "" ? L[i] : out " " L[i])
			}
			for (i = 1; i <= m; i++) out = (out == "" ? A[i] : out " " A[i])
			print out
		}')"
	log "pool expand $1 -> $(pool_get "$1") (+$n)"
}

# ---- 连续失败计数（tmpfs，重启归零，正好等于"重新开始数"）----

fail_get() {
	cat "$FAILDIR/$1" 2>/dev/null || echo 0
}

fail_set() {
	echo "$2" > "$FAILDIR/$1" 2>/dev/null
}

# ---- 连续稳定轮计数（tmpfs）：每 SHRINK_ROUNDS 轮才缩池 1 个 ----

ok_get() {
	cat "$OKDIR/$1" 2>/dev/null || echo 0
}

ok_set() {
	echo "$2" > "$OKDIR/$1" 2>/dev/null
}

# ---- IP 更换记录（tmpfs）：/tmp/dns-pin-change/<host> 存 "更换次数 最近时刻 当前IP" ----
# 首次钉住只记基线（0 次）；之后钉到不同 IP 才 +1。重启归零，与失败计数口径一致。
change_record() {
	# $1 host $2 new_ip
	_f="$CHANGEDIR/$1"
	_c=0; _t=0; _old=""
	if [ -f "$_f" ]; then
		read -r _c _t _old < "$_f" 2>/dev/null
	fi
	case "$_c" in ''|*[!0-9]*) _c=0 ;; esac
	case "$_t" in ''|*[!0-9]*) _t=0 ;; esac
	if [ -z "$_old" ]; then
		_c=0; _t="$(date +%s)"; _old="$2"
	elif [ "$_old" != "$2" ]; then
		_c=$((_c + 1)); _t="$(date +%s)"; _old="$2"
	fi
	printf '%s %s %s\n' "$_c" "$_t" "$_old" > "$_f" 2>/dev/null
}

# 静默状态：夜间静默 / 无网静默时把 status 全部标成 silent（不探测、不改 hosts/state）。
# 保留当前钉住 IP、池大小与更换记录，ts 每次静默检查刷新，面板显示「静默」而不是旧状态。
status_silent_all() {
	[ "$DRY" = 1 ] && return 0
	[ -f "$CONF" ] || return 0
	mkdir -p "$CHANGEDIR" 2>/dev/null
	_now="$(date +%s)"
	_n=0
	: > "$STATUS.tmp"
	while IFS='|' read -r _host _url _cands; do
		case "$_host" in ''|\#*) continue ;; esac
		case "$_host" in *[!A-Za-z0-9._-]*) continue ;; esac
		_ip="$(state_get "$_host")"
		_psz="$(pool_count "$(pool_get "$_host")")"
		_ch=0; _ct=0
		if [ -f "$CHANGEDIR/$_host" ]; then
			read -r _ch _ct _cip < "$CHANGEDIR/$_host" 2>/dev/null
		fi
		case "$_ch" in ''|*[!0-9]*) _ch=0 ;; esac
		case "$_ct" in ''|*[!0-9]*) _ct=0 ;; esac
		printf '{"h":"%s","st":"silent","ip":"%s","n":0,"c":0,"p":%s,"ch":%s,"ct":%s,"ts":%s}\n' \
			"$_host" "${_ip:-}" "${_psz:-0}" "$_ch" "$_ct" "$_now" >> "$STATUS.tmp"
		_n=$((_n + 1))
	done < "$CONF"
	if [ "$_n" -gt 0 ]; then
		mv "$STATUS.tmp" "$STATUS"
	else
		rm -f "$STATUS.tmp"
	fi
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
# 残留锁：busybox 没有 stat，读不了目录 mtime（会取到 0，算出的 age 恒为极大值，
# 于是任何人的锁都会被判成过期、互斥失效）。改成把时间戳写进 $LOCK/ts。
if [ -d "$LOCK" ]; then
	_t=$(cat "$LOCK/ts" 2>/dev/null)
	case "$_t" in ''|*[!0-9]*) _t=0 ;; esac
	[ "$_t" -eq 0 ] && _t=$(date +%s)          # 老版本留下的空锁目录：给一次宽限
	age=$(( $(date +%s) - _t ))
	[ "$age" -gt 600 ] && rm -rf "$LOCK" 2>/dev/null
fi
mkdir "$LOCK" 2>/dev/null && { date +%s > "$LOCK/ts" 2>/dev/null; } || exit 0
# 手工打断（Ctrl-C / kill）也要清锁：否则残留锁会让它在 600s 内一声不响地空转。
# SIGPIPE 捕不到——所以过期判定（600s）仍然必须有，不能只靠这个 trap。
trap 'rm -rf "$LOCK" 2>/dev/null' EXIT INT TERM HUP

# 夜间静默：00:00–07:59 不探测。此间失效就保持失效，08:00 后第一轮再修。
# 静默期间状态统一标成 silent（面板显示「静默」），不探测、不改 hosts/state。
h="$(date +%H)"
case "$h" in
	00|01|02|03|04|05|06|07) status_silent_all; exit 0 ;;
esac

# 抖动：跑完一轮后 2–6 分钟内不再运行。
# cron 每分钟唤醒，靠这里判断是否到点，避免固定节拍被识别。
mkdir -p "$SCHED" 2>/dev/null
now="$(date +%s)"
if [ -f "$SCHED/next" ] && [ "$now" -lt "$(cat "$SCHED/next" 2>/dev/null || echo 0)" ]; then
	exit 0
fi
# 2–6 分钟真随机（cron 每分钟唤醒，实际间隔 120–360 秒）。
# 不能用 awk srand(时间)：种子可预测 = 序列可预测，"随机节拍"就失去意义。
# 熵源与无偏采样见 /usr/libexec/urandom.sh；拿不到熵时退固定 180 s（不退回伪随机）。
gap=""
if [ -r /usr/libexec/urandom.sh ]; then
	. /usr/libexec/urandom.sh
	gap=$(urandom_range 120 360 2>/dev/null)
fi
case "$gap" in
	''|*[!0-9]*)
		gap=180
		log "urandom unavailable, fixed 180s cadence"
		;;
esac
echo $((now + gap)) > "$SCHED/next"

# 前置：有网才干活（2026-12-13 新增）。
# 断网 / 未认证时探测只会把"没网"记成"这些 IP 死了"：白换地址、白写闪存、
# 白 HUP dnsmasq；连续 3 轮还会把所有域名一起解绑，等网回来再一轮轮钉回去。
# 判据统一走 /usr/libexec/net-state.sh（四态：online/captive/offline/unknown），
# 只有 online 才继续——captive（被门户劫持）和 offline 一样不能出网。
# 跳过时把 status 全部标成 silent（面板显示「静默」），不探测、不动 hosts/state；
# 网恢复后下一轮照常探测并写回真实状态。
if [ "${DNS_PIN_REQUIRE_NET:-1}" = 1 ] && [ -r /usr/libexec/net-state.sh ]; then
	. /usr/libexec/net-state.sh
	net_state >/dev/null 2>&1
	if [ "$NET_STATE" != online ]; then
		if [ "$(cat "$NET_LIFE" 2>/dev/null)" != "$NET_STATE" ]; then
			log "skip round: network ${NET_STATE}${NET_CODE:+ (code=$NET_CODE)}; retry next cycle"
			printf '%s\n' "$NET_STATE" > "$NET_LIFE" 2>/dev/null
		fi
		status_silent_all
		exit 0
	fi
	if [ -f "$NET_LIFE" ]; then
		rm -f "$NET_LIFE" 2>/dev/null
		log "resume: network online again, probing"
	fi
fi

[ -f "$CONF" ] || { log "missing $CONF"; exit 1; }
[ -f "$STATE" ] || : > "$STATE"
[ -f "$POOL" ] || : > "$POOL"
rm -f "$STATE.tmp" "$HOSTS.tmp" "$POOL.tmp" "$STATUS.tmp"
: > "$STATUS.tmp"
mkdir -p "$SKIPDIR" "$FAILDIR" "$OKDIR" "$CHANGEDIR" 2>/dev/null

dirty=0

while IFS='|' read -r host url cands; do
	case "$host" in ''|\#*) continue ;; esac
	# 域名要原样写进面板的 JSON，出现别的字符直接跳过（配置写错时给日志，不污染页面）
	case "$host" in
		*[!A-Za-z0-9._-]*) log "skip invalid host: $host"; continue ;;
	esac

	# 缺探测 URL 或没有候选的行走不通，硬跑只会让面板显示一条永远"直连"的记录
	if [ -z "$url" ] || [ -z "$cands" ]; then
		log "skip bad conf line for $host (need probe url and candidates)"
		continue
	fi

	# 首次见到该域名：用 conf 候选播种工作池（超过 POOL_MAX 只取前几个）
	# 播种这一轮不算"稳定轮"，不缩池——否则种子刚灌进去就被削掉一个
	seeded=0
	pool="$(pool_get "$host")"
	if [ -z "$pool" ]; then
		pool="$(printf '%s\n' $cands | head -n "$POOL_MAX" | tr '\n' ' ')"
		pool="${pool% }"
		[ "$DRY" = 1 ] || pool_set "$host" "$pool"
		log "pool seeded $host: $pool"
		seeded=1
	fi

	# 退避期不探测：面板保持「直连」，这是退避的语义，不是此刻刚探过
	skipfile="$SKIPDIR/$host"
	if [ -f "$skipfile" ] && [ "$(date +%s)" -lt "$(cat "$skipfile" 2>/dev/null || echo 0)" ]; then
		status_add "$host" unpinned "" 0
		continue
	fi

	cur="$(state_get "$host")"
	# 本轮实际探测过的地址数（去重，含旧地址）。全不通那一轮没有可短路的目标，
	# 所以最终值就是"新旧一共试了几个 IP"，面板直接拿它当 N。
	probed=0
	[ -n "$cur" ] && probed=1

	# ① 当前地址通 → 稳定轮：失败计数清零；连续 SHRINK_ROUNDS 个稳定轮才缩池 1 个
	if [ -n "$cur" ] && { probe "$host" "$url" "$cur" || probe "$host" "$url" "$cur"; }; then
		rm -f "$skipfile"
		fail_set "$host" 0
		if [ "$DRY" != 1 ] && [ "$seeded" != 1 ]; then
			_ok=$(ok_get "$host")
			case "$_ok" in ''|*[!0-9]*) _ok=0 ;; esac
			ok=$((_ok + 1))
			if [ "$ok" -ge "$SHRINK_ROUNDS" ]; then
				pool_shrink "$host"
				ok_set "$host" 0
			else
				ok_set "$host" "$ok"
			fi
		fi
		status_add "$host" pinned "$cur" 0
		continue
	fi

	# ② 当前地址不通 → 在池里按序找替代（短路 + 二次确认）
	# 不是稳定轮：连续稳定计数归零（缩池要求"连续" SHRINK_ROUNDS 个稳定轮）
	[ "$DRY" = 1 ] || ok_set "$host" 0
	[ -n "$cur" ] && log "$host: current $cur unreachable, discovering"
	found=""
	for ip in $pool; do
		[ "$ip" = "$cur" ] && continue
		probed=$((probed + 1))
		probe "$host" "$url" "$ip" || continue
		probe "$host" "$url" "$ip" && { found="$ip"; break; }
	done

	# 池全废才问 DoH：它给的是另一批边缘节点，顺带喂给奖惩机制。
	# 池 ≤ POOL_MULTI_MAX 时用多源（腾讯/阿里随机顺序）：第一个源给出的地址里只要
	# 有一个可用（found 非空）就不再请求第二个源；两个源都问了仍全不通时，
	# 两边的应答都记进 doh 交给 pool_expand。
	# 两个源返回完全一样的 IP 且池 > DUP_RETRY_POOL_MIN：向先请求的源再请求一次。
	doh=""
	tried=""
	if [ -z "$found" ]; then
		_pc="$(pool_count "$pool")"
		_first_src=""; _first_ans=""; _second_ans=""; _qn=0
		for src in $(doh_sources "$_pc"); do
			ans="$(doh_query "$src" "$host")"
			_qn=$((_qn + 1))
			if [ "$_qn" = 1 ]; then
				_first_src="$src"; _first_ans="$ans"
			else
				_second_ans="$ans"
			fi
			[ -z "$ans" ] && continue
			doh="${doh:+$doh }$ans"
			try_doh_ips "$host" "$url" "$ans" && break
		done
		if [ -z "$found" ] && [ -n "$_second_ans" ] && [ "$_pc" -gt "$DUP_RETRY_POOL_MIN" ] \
			&& same_ips "$_first_ans" "$_second_ans"; then
			ans="$(doh_query "$_first_src" "$host")"
			if [ -n "$ans" ]; then
				doh="${doh:+$doh }$ans"
				try_doh_ips "$host" "$url" "$ans"
			fi
		fi
	fi

	# ②-a 抖动轮：换地址 + 池扩 2
	if [ -n "$found" ]; then
		rm -f "$skipfile"
		if [ "$DRY" = 1 ]; then
			echo "[DRY] $host -> $found"
		else
			state_set "$host" "$found"
			change_record "$host" "$found"
			dirty=1
			log "pinned $host -> $found"
		fi
		fail_set "$host" 0
		[ "$DRY" = 1 ] || pool_expand "$host" "$doh"
		status_add "$host" pinned "$found" 0
		continue
	fi

	# ②-b 全不通：连续 FAIL_ROUNDS 轮才回落上游，前几轮仍钉着旧地址
	n=$(( $(fail_get "$host") + 1 ))
	if [ "$n" -ge "$FAIL_ROUNDS" ]; then
		echo "[FAIL] $host: no candidate reachable ($n rounds)"
		if [ "$DRY" = 1 ]; then
			echo "[DRY] unpin $host (all candidates failed)"
		else
			# 继续指着一个死 IP 比回落到上游更糟：解除该域名的钉住
			state_del "$host"
			dirty=1
			log "ALL-FAIL $host after $n rounds: unpinned, fallback to upstream; back off ${BACKOFF}s"
		fi
		echo $(( $(date +%s) + BACKOFF )) > "$skipfile"
		fail_set "$host" 0
		status_add "$host" unpinned "" 0
	else
		# 还没到阈值：保持钉住不动，面板显示「异常」而不是「正常」
		echo "[FAIL] $host: no candidate reachable ($n/$FAIL_ROUNDS)"
		[ "$DRY" = 1 ] || fail_set "$host" "$n"
		log "$host: all candidates failed ($n/$FAIL_ROUNDS), keep pinned $cur (tried $probed ips)"
		status_add "$host" failing "$cur" "$n" "$probed"
	fi
	[ "$DRY" = 1 ] || pool_expand "$host" "$doh"
done < "$CONF"

# 只有完整跑完一轮才替换：脚本被中断（信号、OOM）时面板继续显示上一轮，而不是半截数据
[ "$DRY" = 1 ] || mv "$STATUS.tmp" "$STATUS"

# 清理 conf 里已删除的域名：state（避免残留钉住）、pool、失败计数
if [ "$DRY" != 1 ] && [ -s "$STATE" ]; then
	cp "$STATE" "$STATE.scan"
	while read -r h ip; do
		[ -z "$h" ] && continue
		if ! grep -q "^$h|" "$CONF" 2>/dev/null; then
			state_del "$h"
			rm -f "$OKDIR/$h"
			dirty=1
			log "unpinned $h (removed from conf)"
		fi
	done < "$STATE.scan"
	rm -f "$STATE.scan"
fi
if [ "$DRY" != 1 ] && [ -s "$POOL" ]; then
	cp "$POOL" "$POOL.scan"
	while read -r h rest; do
		[ -z "$h" ] && continue
		if ! grep -q "^$h|" "$CONF" 2>/dev/null; then
			pool_set "$h" ""
			rm -f "$FAILDIR/$h" "$SKIPDIR/$h" "$OKDIR/$h" "$CHANGEDIR/$h"
			log "pool dropped $h (removed from conf)"
		fi
	done < "$POOL.scan"
	rm -f "$POOL.scan"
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
