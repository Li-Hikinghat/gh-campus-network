#!/bin/sh
# edge-dns.sh — 基于规则的边缘智能 DNS 缓存服务模块（EdgeDNS）
#
# 一句话：为若干域名维护一个"边缘 IP 池"，按「延迟 30% + 速度 70%」给池内每个地址
# 打分，只把当前可用的那一个写进 dnsmasq 的 addnhosts；并按域名抖动程度自适应
# 调整探测节拍（最快 60 s = 每次 cron 唤醒都探，最慢 1800 s = 半小时一轮）。
#
# 它解决的不是"翻墙"，而是：目标站点有多个边缘 IP、封锁/故障只发生在部分 IP 上时，
# 让域名解析落到**能通且快**的那个 IP。只在"换 IP 能改善"的场景下成立——
# 若换哪个边缘 IP 都被断（域名级封锁），钉住只是负功。
#
# 规则总表（打分、淘汰、池扩缩容、节拍、失败回落、落盘介质）见 reference/rules.md。
# 本文件是唯一实现，文档与代码不一致时以代码为准，并请同步两处。
#
# 落点与介质（改 env 只能改路径，不能改介质）：
#   conf / state / hosts / pool → /etc（overlay 闪存）：必须跨重启保留。
#     dnsmasq 的 addnhosts 指向 hosts，启动时该文件不存在就没有任何钉住记录；
#     且重启后要等一轮探测才有新数据，这段窗口内所有域名回落上游解析。
#   score / round / sched / iv / cursor / vol / ok / status / log / lock / skip / fail
#     → /tmp（tmpfs）：重启即清。评分是新会话重新学习的东西，失败计数与稳定轮计数
#     归零正好等于"重新开始数"，面板也不该读到隔夜的旧状态。
#   写入量：状态/池变更轮约 1 KB（hosts ≈255 B + state/pool），评分表在 tmpfs。
#
# 部署：见 README.md「安装」。现场路径与默认值不同时写 /etc/edge-dns.env 覆盖，
#       不要直接改脚本里的默认值——否则下次同步就被冲掉。
#
# 手动跑一次看结果：EDNS_DRY=1 /usr/libexec/edge-dns.sh
#   干跑把所有落点前移到 $RUN/dry，**行为与实跑一致**（池、评分、评分轮、节拍都会走一遍），
#   只是不碰 /etc、不覆盖线上 status、不动 dnsmasq。输出的 [DRY] 行就是这一轮会做的决定。
#
# 面板联动：每轮写 $STATUS（每行一个 JSON 对象）。外部面板只把行原样拼接、不解析字段，
#   所以前 5 个字段的顺序必须稳定（h/st/ip/n/c），新增字段只能追加在末尾。
#   路径可用 EDNS_STATUS 覆盖。

[ -r /etc/edge-dns.env ] && . /etc/edge-dns.env

# ---- 路径 ----
CONF="${EDNS_CONF:-/etc/edge-dns.conf}"
HOSTS="${EDNS_HOSTS:-/etc/edge-dns.hosts}"
STATE="${EDNS_STATE:-/etc/edge-dns.state}"
POOL="${EDNS_POOL:-/etc/edge-dns.pool}"
RUN="${EDNS_RUN:-/tmp/edge-dns}"
SCOREDIR="${EDNS_SCORE_DIR:-$RUN/score}"
ROUNDDIR="${EDNS_ROUND_DIR:-$RUN/round}"
SCHEDDIR="${EDNS_SCHED_DIR:-$RUN/sched}"
IVDIR="${EDNS_IV_DIR:-$RUN/iv}"
CURSORDIR="${EDNS_CURSOR_DIR:-$RUN/cursor}"
VOLDIR="${EDNS_VOL_DIR:-$RUN/vol}"
STDIR="${EDNS_ST_DIR:-$RUN/st}"
MODEDIR="${EDNS_MODE_DIR:-$RUN/mode}"
OKDIR="${EDNS_OK_DIR:-$RUN/ok}"
STATUS="${EDNS_STATUS:-/tmp/edge-dns.status}"
LOG="${EDNS_LOG:-/tmp/edge-dns.log}"
LOCK="${EDNS_LOCK:-/tmp/edge-dns.lock}"
SKIPDIR="${EDNS_SKIP_DIR:-$RUN/skip}"
FAILDIR="${EDNS_FAILDIR:-/tmp/edge-dns-fail}"
NETLIFE="${EDNS_NETSTATE:-$RUN/netstate}"

# ---- 开关 ----
DRY="${EDNS_DRY:-0}"

# 干跑：把 state / hosts / pool / status / log 与全部运行期目录搬到 $RUN/dry。
# 这样奖惩逻辑照常跑（否则池是空的，干跑只能看到"全不通"，等于没验），
# 但写入落在 tmpfs 的副本上，不会污染线上状态，也不会 HUP dnsmasq。
if [ "$DRY" = 1 ]; then
	_d="${RUN}/dry"
	mkdir -p "$_d" 2>/dev/null
	[ -f "$STATE" ] && cp "$STATE" "$_d/state" 2>/dev/null
	[ -f "$POOL" ] && cp "$POOL" "$_d/pool" 2>/dev/null
	[ -f "$HOSTS" ] && cp "$HOSTS" "$_d/hosts" 2>/dev/null
	: >> "$_d/state"; : >> "$_d/pool"; : >> "$_d/hosts"; : > "$_d/status"
	STATE="$_d/state"; POOL="$_d/pool"; HOSTS="$_d/hosts"
	STATUS="$_d/status"; LOG="$_d/log"
	RUN="$_d"
	SCOREDIR="$RUN/score"; ROUNDDIR="$RUN/round"; SCHEDDIR="$RUN/sched"
	IVDIR="$RUN/iv"; CURSORDIR="$RUN/cursor"; VOLDIR="$RUN/vol"; STDIR="$RUN/st"
	MODEDIR="$RUN/mode"; OKDIR="$RUN/ok"
	SKIPDIR="$RUN/skip"; FAILDIR="$RUN/fail"; LOCK="$RUN/lock"; NETLIFE="$RUN/netstate"
fi

REQUIRE_NET="${EDNS_REQUIRE_NET:-1}"
NO_RELOAD="${EDNS_NO_RELOAD:-0}"    # 1 = 不动 dnsmasq（非路由器上跑测试用）
[ "$DRY" = 1 ] && NO_RELOAD=1       # 干跑绝不碰 dnsmasq
NIGHT_QUIET="${EDNS_NIGHT_QUIET:-}" # 例 00-07；空 = 不静默（本模块默认常开）
DOH="${EDNS_DOH:-https://doh.pub/dns-query}"                   # 腾讯 DoH（主源）
DOH_ALIYUN="${EDNS_DOH_ALIYUN:-https://dns.alidns.com/resolve}" # 阿里 DoH（第二源，池 ≤ POOL_MULTI_MAX 时启用）

# ---- 探测 ----
PROBE_TIMEOUT="${EDNS_PROBE_TIMEOUT:-8}"
MEASURE_TIMEOUT="${EDNS_MEASURE_TIMEOUT:-12}"
MEASURE_BYTES="${EDNS_MEASURE_BYTES:-16384}"  # 测速取样体积；见 rules.md §2.2
MEASURE_BATCH="${EDNS_MEASURE_BATCH:-6}"      # 每评分轮最多测速几个 IP
MEAS_FAIL_MAX="${EDNS_MEAS_FAIL_MAX:-3}"      # 连续测速失败达此次数按记一次超时处理（0 = 关闭）

# ---- 打分（权重固定 3:7，改不着；这里只调刻度）----
LAT_FAST="${EDNS_LAT_FAST:-80}"      # ms，≤此值延迟满分
LAT_SLOW="${EDNS_LAT_SLOW:-1200}"    # ms，≥此值延迟零分
SPD_FAST="${EDNS_SPD_FAST:-800}"     # KB/s，≥此值速度满分
SPD_SLOW="${EDNS_SPD_SLOW:-8}"       # KB/s，≤此值速度零分
W_LAT="${EDNS_W_LAT:-30}"            # 延迟权重（%，固定 30）
W_SPD="${EDNS_W_SPD:-70}"            # 速度权重（%，固定 70）
STALE="${EDNS_STALE:-1800}"          # 测点超过这么久未更新，原始分向中性 50 收敛
SCORE_EVERY="${EDNS_SCORE_EVERY:-3}" # 每 N 轮打分并执行淘汰规则

# ---- 赋分（0–100）。两种模式见 rules.md §3 ----
#   abs  : 直接给原始分（绝对刻度，池子小/全池都慢时用）
#   rank : 名次赋分（池子大且分布正常时用，组内线性）
SCORE_RANK_MIN="${EDNS_SCORE_RANK_MIN:-7}"  # 池 ≥ 此值才可能启用赋分
SPD_BAD="${EDNS_SPD_BAD:-20}"        # KB/s：低于此值并入低段（0–20）
SPD_ALL_SLOW="${EDNS_SPD_ALL_SLOW:-30}" # KB/s：全池都低于此值 → 弃用赋分，改绝对分
RANK_BY="${EDNS_RANK_BY:-raw}"       # 赋分排名的依据：raw（0.3延迟+0.7速度）| speed（纯速度）
NEUTRAL_SCORE="${EDNS_NEUTRAL_SCORE:-65}"   # 未测速且无超时的 IP：给中性分，不参与排名
SCORE_OFF="${EDNS_SCORE_OFF:--1}"    # 不评分状态的哨兵值

# ---- 池 ----
POOL_MIN="${EDNS_POOL_MIN:-2}"
POOL_MAX="${EDNS_POOL_MAX:-16}"
POOL_GROW="${EDNS_POOL_GROW:-2}"
SEED_MAX="${EDNS_SEED_MAX:-24}"
OVERFLOW_SHRINK="${EDNS_OVERFLOW_SHRINK:-4}"
# 池 ≤ 这个数时，DoH 发现/扩池用双源（腾讯 + 阿里，随机顺序，短路）。
# 默认跟随池上限（16）：所有池大小都双源；调小（如 3）可恢复"只有小池双源"
POOL_MULTI_MAX="${EDNS_POOL_MULTI_MAX:-$POOL_MAX}"
# 两个 DoH 源返回完全相同的 IP 时，池 > 这个数才向先请求的源再要一次
DUP_RETRY_POOL_MIN="${EDNS_DUP_RETRY_POOL_MIN:-3}"
# 连续几个稳定轮才缩池 1 个（中途出现不通轮则计数归零）
SHRINK_ROUNDS="${EDNS_SHRINK_ROUNDS:-2}"

# ---- 判断 ----
FAIL_ROUNDS="${EDNS_FAIL_ROUNDS:-3}"
BACKOFF="${EDNS_BACKOFF:-600}"
MIN_SCORE="${EDNS_MIN_SCORE:-30}"     # 低于此分不主动切过去（0–100 刻度）
SWITCH_MARGIN="${EDNS_SWITCH_MARGIN:-10}"  # abs 模式：择优需要领先的分差（防抖）
RANK_STEP="${EDNS_RANK_STEP:-2}"      # rank 模式：候选要比当前高至少几个名次
OPT_SWITCH="${EDNS_OPTIMIZE:-1}"      # 1 = 评分轮允许"当前明显更差时"择优换 IP
OPT_CEIL="${EDNS_OPT_CEIL:-85}"       # 当前分 ≥ 此值就不折腾

# ---- 节拍 ----
IV_MIN="${EDNS_IV_MIN:-60}"      # 最短：每次 cron 唤醒都探
IV_MAX="${EDNS_IV_MAX:-1800}"    # 最长：半小时一轮
IV_INIT="${EDNS_IV_INIT:-300}"   # 新域名起点
IV_STEP="${EDNS_IV_STEP:-60}"    # 步进：1 分钟/次

# 测试桩：EDNS_FAKE 指向一个文件，每行 `host ip lat_ms spd_kbps ok(0|1)`
FAKE="${EDNS_FAKE:-}"
# DoH 测试桩：每行 `源 域名 ip ip ...`；同源同域名的第 n 次调用取第 n 行
DOH_FAKE="${EDNS_DOH_FAKE:-}"
DISCOVER_OFF="${EDNS_NO_DISCOVER:-0}"   # 1 = 不问 DoH（离线测试用）

NOW=$(date +%s)

log() {
	echo "$(date '+%F %T') $*" >> "$LOG"
	logger -t edge-dns "$*" 2>/dev/null
	if [ "$(wc -c < "$LOG" 2>/dev/null || echo 0)" -gt 65536 ]; then
		tail -n 200 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
	fi
}

say() { [ "$DRY" = 1 ] && echo "[DRY] $*"; return 0; }

# ---- 小工具 ----

# 词计数（IP 列表用）
wcount() { set -- $1; echo $#; }

# $1 list $2 要减掉的子集
list_minus() {
	awk -v l="$1" -v d="$2" 'BEGIN{
		n = split(l, A, " "); m = split(d, D, " ")
		for (i = 1; i <= m; i++) drop[D[i]] = 1
		out = ""
		for (i = 1; i <= n; i++) {
			if (A[i] == "" || (A[i] in drop)) continue
			out = (out == "" ? A[i] : out " " A[i])
		}
		print out
	}'
}

# 真随机抖动：±N%，取不到熵就返回非 0（由调用方退回无抖动，不退回伪随机）
rnd() { # $1 lo $2 hi → [lo,hi]
	v=""
	if command -v od >/dev/null 2>&1; then
		v=$(od -An -N2 -tu2 /dev/urandom 2>/dev/null | tr -d ' \n')
	fi
	case "$v" in
		''|*[!0-9]*)
			v=$(hexdump -n 2 -e '2/1 "%02x"' /dev/urandom 2>/dev/null)
			case "$v" in ''|*[!0-9a-f]*) return 1 ;; esac
			v=$((0x$v))
			;;
	esac
	echo $(( $1 + v % ($2 - $1 + 1) ))
}

# 数值解析：只接受十进制整数（可带一个前导负号，不评分状态哨兵值为 -1）；
# 拒绝 "1-2"、"-" 这类非数字串
num() { case "$1" in ''|*[!0-9-]*|-|-[!0-9]*|*[0-9]-*) echo "${2:-0}" ;; *) echo "$1" ;; esac; }

# ---- 存储：state / pool ----

state_get() { awk -v h="$1" '$1 == h { print $2; exit }' "$STATE" 2>/dev/null; }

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

# ---- 存储：评分表（每域名一个文件，tmpfs）----

sc_file() { echo "$SCOREDIR/$1"; }

# 行格式：ip lat_ms spd_kbps score timeouts succ last_probe first_seen raw meas_fail
#   score = 决策分（0–100；负数表示该域名当前不评分）
#   raw   = 原始分（0–100，只由延迟/速度决定，**不含**超时罚分）
#   meas_fail = 连续测速失败次数（达到 MEAS_FAIL_MAX 时按记一次超时并清零）
sc_add() { # host ip
	mkdir -p "$SCOREDIR" 2>/dev/null
	f=$(sc_file "$1")
	[ -f "$f" ] || : > "$f"
	awk -v i="$2" '$1 == i { f = 1 } END { exit !f }' "$f" && return 0
	printf '%s 0 0 %d 0 0 0 %s 0 0\n' "$2" "$NEUTRAL_SCORE" "$NOW" >> "$f"
}

sc_field() { awk -v i="$2" -v n="$3" '$1 == i { print $n; exit }' "$(sc_file "$1")" 2>/dev/null; }

sc_del() { # host ip
	f=$(sc_file "$1"); [ -f "$f" ] || return 0
	awk -v i="$2" '$1 != i' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}

# 一次 atomic 改行：mode = ok|fail|meas|mfail
sc_upd() { # host ip mode [lat] [spd]
	f=$(sc_file "$1"); [ -f "$f" ] || return 0
	awk -v ip="$2" -v md="$3" -v lat="$(num "$4")" -v spd="$(num "$5")" -v now="$NOW" \
		-v mfmax="$(num "$MEAS_FAIL_MAX" 3)" '
		$1 == ip {
			lat0 = $2; spd0 = $3; sc = $4; to = $5; su = $6; lp = $7; fs = $8; raw = $9; mf = $10 + 0
			if (md == "ok")   { su = su + 1; lp = now; if (lat > 0) lat0 = lat }
			if (md == "fail") { to = to + 1; su = 0 }
			if (md == "meas") { lat0 = lat; spd0 = spd; lp = now; mf = 0 }
			if (md == "mfail") {
				mf = mf + 1
				if (mfmax > 0 && mf >= mfmax) { to = to + 1; mf = 0 }
			}
			if (su > 999) su = 999
			if (to > 999) to = 999
			printf "%s %d %d %d %d %d %d %d %d %d\n", $1, lat0, spd0, sc, to, su, lp, fs, raw, mf
			next
		}
		{ print }
	' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}

# 连续成功 ≥3 轮后，超时记录开始逐轮衰减（让"有超时记录"是近期语义，不是终身污点）
sc_decay() {
	f=$(sc_file "$1"); [ -f "$f" ] || return 0
	awk '{ if ($6 >= 3 && $5 > 0) $5 = $5 - 1; print }' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}

# 单 IP + 已跑到最长间隔 + 无超时：没有比较对象，不测速也不评分
score_is_off() { # host → 0 = 该跳过评分
	h="$1"
	[ "$(wcount "$(pool_get "$h")")" -eq 1 ] || return 1
	cur=$(state_get "$h"); [ -n "$cur" ] || return 1
	[ "$(num "$(sc_field "$h" "$cur" 5)" 0)" -eq 0 ] || return 1
	[ "$(iv_get "$h")" -ge "$IV_MAX" ] || return 1
	return 0
}

# 决定这一轮用哪种评分方式（结果写 $MODEDIR，供择优读取）
#   abs  : 池 < SCORE_RANK_MIN，或全池实测速度都低于 SPD_ALL_SLOW → 用原始分
#   rank : 其余 → 名次赋分
# **必须在测速之后调用**：模式要看的是本轮新鲜的速度，早一步调用会永远拿到上一轮的值。
score_mode() { # host
	h="$1"; list=$(pool_get "$h"); n=$(wcount "$list")
	mode=abs
	if [ "$n" -ge "$SCORE_RANK_MIN" ]; then
		# "全池都慢"必须是**测过**才成立：一个都没测过就无从判断，保持赋分（靠超时分组兜底）
		nmeas=0; maxspd=0
		for ip in $list; do
			s=$(num "$(sc_field "$h" "$ip" 3)" 0)
			if [ "$s" -gt 0 ]; then
				nmeas=$((nmeas + 1))
				[ "$s" -gt "$maxspd" ] && maxspd=$s
			fi
		done
		if [ "$nmeas" -gt 0 ] && [ "$maxspd" -lt "$SPD_ALL_SLOW" ]; then
			mode=abs
		else
			mode=rank
		fi
	fi
	mkdir -p "$MODEDIR" 2>/dev/null
	echo "$mode" > "$MODEDIR/$h"
	echo "$mode"
}

# 打分：先算原始分（0.3×延迟 + 0.7×速度，过期向 50 收敛），再按模式落成决策分。
#   abs ：决策分 = 原始分；有超时记录的封顶 20（与赋分制的低段对齐）
#   rank：好组（无超时且速度 ≥ SPD_BAD）线性 100→30，差组（超时或速度 < SPD_BAD）线性 20→0
#         差组只有一个成员时给 20；好组为空时整池落在 0–20
#         未测速且无超时的 IP 给中性分、不参与排名（否则一进池就垫底，被下一轮淘汰）
sc_score() { # host mode
	f=$(sc_file "$1"); [ -f "$f" ] || return 0
	awk -v lf="$LAT_FAST" -v ls="$LAT_SLOW" -v sf="$SPD_FAST" -v sl="$SPD_SLOW" \
		-v wl="$W_LAT" -v ws="$W_SPD" -v stale="$STALE" -v now="$NOW" \
		-v mode="$2" -v spdbad="$SPD_BAD" -v neutral="$NEUTRAL_SCORE" \
		-v rankby="$RANK_BY" -v off="$SCORE_OFF" '
		function Lscore(l) {
			if (l <= 0) return 50
			if (l <= lf) return 100
			if (l >= ls) return 0
			return 100 * (ls - l) / (ls - lf)
		}
		function Sscore(v) {
			if (v <= 0) return 50
			if (v >= sf) return 100
			if (v <= sl) return 0
			return 100 * (log(v) - log(sl)) / (log(sf) - log(sl))
		}
		function srt(A, k,   i, j, t) {
			for (i = 1; i <= k; i++) for (j = i + 1; j <= k; j++)
				if (KEY[A[j]] > KEY[A[i]]) { t = A[i]; A[i] = A[j]; A[j] = t }
		}
		function asg(A, k, hi, lo,   i, v) {
			for (i = 1; i <= k; i++) {
				if (k <= 1) v = hi
				else v = hi - (hi - lo) * (i - 1) / (k - 1)
				SC[A[i]] = int(v + 0.5)
			}
		}
		{
			n++
			IP[n] = $1; LAT[n] = $2 + 0; SPD[n] = $3 + 0
			TO[n] = $5 + 0; SU[n] = $6 + 0; LP[n] = $7 + 0; SEE[n] = $8; MF[n] = $10 + 0
		}
		END {
			if (n == 0) exit
			for (i = 1; i <= n; i++) {
				r = 50
				if (LP[i] > 0) {
					r = (wl * Lscore(LAT[i]) + ws * Sscore(SPD[i])) / 100
					if (now - LP[i] > stale) r = r + (50 - r) / 5
					if (r < 0) r = 0
					if (r > 100) r = 100
				}
				RAW[i] = r
				KEY[i] = (rankby == "speed") ? SPD[i] : r
				SC[i] = 0
			}
			if (mode == "off") {
				for (i = 1; i <= n; i++) SC[i] = off
			} else if (mode == "abs") {
				for (i = 1; i <= n; i++) {
					v = int(RAW[i] + 0.5)
					if (TO[i] > 0 && v > 20) v = 20
					SC[i] = v
				}
			} else {
				ng = 0; nb = 0
				for (i = 1; i <= n; i++) {
					if (SPD[i] <= 0 && TO[i] == 0) { SC[i] = neutral; continue }
					if (TO[i] == 0 && SPD[i] >= spdbad) G[++ng] = i
					else B[++nb] = i
				}
				srt(G, ng); srt(B, nb)
				asg(G, ng, 100, 30)
				asg(B, nb, 20, 0)
			}
			for (i = 1; i <= n; i++)
				printf "%s %d %d %d %d %d %d %d %d %d\n", IP[i], LAT[i], SPD[i], SC[i], TO[i], SU[i], LP[i], SEE[i], int(RAW[i] + 0.5), MF[i]
		}
	' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}

# 名次（1 = 原始分最高）。与池大小无关，比"分差"更适合做赋分模式的门槛。
rank_of() { # host ip
	h="$1"; ip="$2"
	r=$(num "$(sc_field "$h" "$ip" 9)" 0)
	n=1
	for x in $(pool_get "$h"); do
		[ "$x" = "$ip" ] && continue
		# 未测速且无超时的 IP 在赋分模式里给中性分、不参与排名，这里同样不计入名次
		_xs=$(num "$(sc_field "$h" "$x" 3)" 0); _xt=$(num "$(sc_field "$h" "$x" 5)" 0)
		[ "$_xs" -le 0 ] && [ "$_xt" -eq 0 ] && continue
		[ "$(num "$(sc_field "$h" "$x" 9)" 0)" -gt "$r" ] && n=$((n + 1))
	done
	echo "$n"
}

# 为池内每个 IP 补齐评分行，并清掉已离池的记录
sc_sync() {
	for ip in $(pool_get "$1"); do sc_add "$1" "$ip"; done
	f=$(sc_file "$1"); [ -f "$f" ] || return 0
	pool=" $(pool_get "$1") "
	awk -v p="$pool" 'index(p, " " $1 " ") > 0 { print }' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}

# ---- 排名：取"最差的 k 个"（按 metric=score|speed 升序）----
# 未测得（0）的 IP 按同一批的中位数参与，避免"没测过"直接垫底被误杀。
pool_worst() { # host list metric k
	h="$1"; list="$2"; metric="$3"; k="$(num "$4")"
	[ -z "$list" ] && return 0
	cur=$(state_get "$h")
	pairs=""
	for ip in $list; do
		[ "$ip" = "$cur" ] && continue
		if [ "$metric" = speed ]; then
			v=$(num "$(sc_field "$h" "$ip" 3)" 0); t=$(num "$(sc_field "$h" "$ip" 4)" "$NEUTRAL_SCORE")
		else
			v=$(num "$(sc_field "$h" "$ip" 4)" "$NEUTRAL_SCORE"); t=$(num "$(sc_field "$h" "$ip" 3)" 0)
		fi
		pairs="${pairs}${v}:${t}:$ip "
	done
	awk -v p="$pairs" -v k="$k" -v md="$metric" 'BEGIN{
		n = split(p, A, " ")
		if (n == 0) exit
		for (i = 1; i <= n; i++) { split(A[i], B, ":"); V[i] = B[1] + 0; T[i] = B[2] + 0; I[i] = B[3] }
		if (md == "speed") {
			nm = 0
			for (i = 1; i <= n; i++) if (V[i] > 0) { nm++; M[nm] = V[i] }
			if (nm > 0) {
				for (i = 1; i <= nm; i++) for (j = i + 1; j <= nm; j++)
					if (M[j] < M[i]) { x = M[i]; M[i] = M[j]; M[j] = x }
				med = (nm % 2) ? M[int(nm / 2) + 1] : (M[int(nm / 2)] + M[int(nm / 2) + 1]) / 2
				for (i = 1; i <= n; i++) if (V[i] <= 0) V[i] = med
			}
		}
		for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++)
			if (V[j] < V[i] || (V[j] == V[i] && T[j] < T[i])) {
				x = V[i]; V[i] = V[j]; V[j] = x
				x = T[i]; T[i] = T[j]; T[j] = x
				x = I[i]; I[i] = I[j]; I[j] = x
			}
		if (k > n) k = n
		for (i = 1; i <= k; i++) printf "%s ", I[i]
	}'
}

# 池内参与排名的地址数 = 池大小 − 当前钉住的地址（若在池内）。
# pool_worst 内部总是跳过当前地址，k 应按这个数量取一半，而不是含 cur 的池大小。
pool_cand_count() { # host
	_l=$(pool_get "$1"); _n=$(wcount "$_l"); _c=$(state_get "$1")
	if [ -n "$_c" ]; then
		case " $_l " in *" $_c "*) _n=$((_n - 1)) ;; esac
	fi
	echo "$_n"
}

# 池顺序 = 优先级：当前钉住的排第一，其余按评分降序（同分延迟低者在前）
pool_reorder() {
	h="$1"; list=$(pool_get "$h"); [ -z "$list" ] && return 0
	cur=$(state_get "$h")
	pairs=""
	for ip in $list; do
		[ "$ip" = "$cur" ] && continue
		pairs="${pairs}$(num "$(sc_field "$h" "$ip" 4)" "$NEUTRAL_SCORE"):$(num "$(sc_field "$h" "$ip" 2)" 9999):$ip "
	done
	new=$(awk -v p="$pairs" -v c="$cur" 'BEGIN{
		n = split(p, A, " ")
		for (i = 1; i <= n; i++) { split(A[i], B, ":"); S[i] = B[1] + 0; L[i] = B[2] + 0; I[i] = B[3] }
		for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++)
			if (S[j] > S[i] || (S[j] == S[i] && L[j] < L[i])) {
				x = S[i]; S[i] = S[j]; S[j] = x
				x = L[i]; L[i] = L[j]; L[j] = x
				x = I[i]; I[i] = I[j]; I[j] = x
			}
		out = c
		for (i = 1; i <= n; i++) out = (out == "" ? I[i] : out " " I[i])
		print out
	}')
	[ "$new" = "$list" ] || pool_set "$h" "$new"
}

# ---- 池策略 ----

# 统一淘汰入口：从池里删掉给定地址，同时删评分行（重进池时按中性分重新开始）
pool_drop_set() { # host "ip ip ..."
	[ -z "$2" ] && return 0
	list=$(pool_get "$1")
	new=$(list_minus "$list" "$2")
	[ "$new" = "$list" ] && return 0
	say "pool drop $1: $2"
	pool_set "$1" "$new"
	for ip in $2; do sc_del "$1" "$ip"; done
}

pool_expand() { # host [已拿到的 DoH 结果]
	h="$1"; list=$(pool_get "$h"); cur=$(state_get "$h")
	ips="$2"
	# 没带结果时自己问：池 ≤ POOL_MULTI_MAX 问两个源（随机顺序），否则只问腾讯。
	# 两个源返回完全一样的 IP 且池 > DUP_RETRY_POOL_MIN 时，向先请求的源再要一次。
	if [ -z "$ips" ]; then
		_pc=$(wcount "$list")
		_first_src=""; _first_ans=""; _second_ans=""; _qn=0
		for _src in $(doh_sources "$_pc"); do
			_ans="$(doh_query "$_src" "$h")"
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
			_ans="$(doh_query "$_first_src" "$h")"
			[ -n "$_ans" ] && ips="${ips:+$ips }$_ans"
		fi
	fi
	[ -z "$ips" ] && return 0
	add=""; n=0
	for ip in $ips; do
		[ "$n" -ge "$POOL_GROW" ] && break
		[ "$ip" = "$cur" ] && continue
		case " $list " in *" $ip "*) continue ;; esac
		case " $add " in *" $ip "*) continue ;; esac
		# 硬上限 16：扩张不越界。要"换血"走 pool_rotate，超过 16 只可能来自配置播种
		[ $(( $(wcount "$list") + $(wcount "$add") )) -ge "$POOL_MAX" ] && break
		add="${add:+$add }$ip"; n=$((n + 1))
	done
	[ -z "$add" ] && return 0
	say "pool expand $h +$add"
	pool_set "$h" "$(echo $list $add)"
	for ip in $add; do sc_add "$h" "$ip"; done
	log "pool expand $h +$add -> $(wcount "$(pool_get "$h")")"
}

pool_shrink() { # 稳定轮 −1，下限 POOL_MIN
	h="$1"; list=$(pool_get "$h")
	n=$(wcount "$list"); [ "$n" -le "$POOL_MIN" ] && return 0
	worst=$(echo $(pool_worst "$h" "$list" score 1))
	[ -z "$worst" ] && return 0
	pool_drop_set "$h" "$worst"
	log "pool shrink $h -$worst -> $(wcount "$(pool_get "$h")")"
}

# 满额且还要换血（全不通时）：砍掉评分最差的一半，给新地址腾位置。
# 只封顶不淘汰的话，池满且全死会永久卡住，模块卡在"每轮全不通"。
pool_rotate() { # host
	h="$1"; list=$(pool_get "$h"); n=$(wcount "$list")
	[ "$n" -lt "$POOL_MAX" ] && return 0
	allow=$(( n - POOL_MIN )); [ "$allow" -le 0 ] && return 0
	drops=$(pool_worst "$h" "$list" score $(( n / 2 )))
	drops=$(echo $drops)
	[ -z "$drops" ] && return 0
	pool_drop_set "$h" "$drops"
	log "pool rotate $h -[$drops] (full & all dead) -> $(wcount "$(pool_get "$h")")"
}

# 规则 1（每 SCORE_EVERY 轮）：淘汰「有超时记录 且 速度排名后 50%」的 IP，其余全留
pool_prune_rule1() {
	h="$1"; list=$(pool_get "$h"); n=$(wcount "$list")
	[ "$n" -le 1 ] && return 0
	allow=$(( n - POOL_MIN )); [ "$allow" -le 0 ] && return 0
	slow=$(pool_worst "$h" "$list" speed $(( $(pool_cand_count "$h") / 2 )))
	drops=""
	for ip in $slow; do
		[ "$(num "$(sc_field "$h" "$ip" 5)" 0)" -gt 0 ] || continue
		[ "$(wcount "$drops")" -ge "$allow" ] && break
		drops="${drops:+$drops }$ip"
	done
	[ -z "$drops" ] && return 0
	pool_drop_set "$h" "$drops"
	log "prune(rule1) $h dropped [$drops] (timeout & bottom-half speed) -> $(wcount "$(pool_get "$h")")"
}

# 规则 2（池 > POOL_MAX）：按评分末尾淘汰一半；若无超时记录的占多数，
# 则只淘汰全部有超时记录的，并按 OVERFLOW_SHRINK 再补掉几个末尾
pool_prune_overflow() {
	h="$1"; list=$(pool_get "$h"); n=$(wcount "$list")
	[ "$n" -le "$POOL_MAX" ] && return 0
	allow=$(( n - POOL_MIN )); [ "$allow" -le 0 ] && return 0
	to_n=0
	for ip in $list; do
		[ "$(num "$(sc_field "$h" "$ip" 5)" 0)" -gt 0 ] && to_n=$((to_n + 1))
	done
	first=""; extra=""
	# 第一支同样跳过当前钉住的地址，否则 cur 会被删出池、state 悬空
	_cur=$(state_get "$h")
	if [ $(( to_n * 2 )) -lt "$n" ]; then
		for ip in $list; do
			[ "$ip" = "$_cur" ] && continue
			[ "$(num "$(sc_field "$h" "$ip" 5)" 0)" -gt 0 ] && first="${first:+$first }$ip"
		done
		extra=$(echo $(pool_worst "$h" "$(list_minus "$list" "$first")" score "$OVERFLOW_SHRINK"))
	else
		first=$(pool_worst "$h" "$list" score $(( $(pool_cand_count "$h") / 2 )))
	fi
	drops=""
	for ip in $first $extra; do
		[ -z "$ip" ] && continue
		[ "$(wcount "$drops")" -ge "$allow" ] && break
		case " $drops " in *" $ip "*) continue ;; esac
		drops="${drops:+$drops }$ip"
	done
	[ -z "$drops" ] && return 0
	pool_drop_set "$h" "$drops"
	log "prune(overflow) $h n=$n to=$to_n dropped [$drops] -> $(wcount "$(pool_get "$h")")"
}

# ---- 节拍：每域名独立的间隔（1 min/次步进，60–1800 s）----

iv_get() {
	v=$(cat "$IVDIR/$1" 2>/dev/null)
	echo "$(num "$v" "$IV_INIT")"
}

iv_step() { # host stable|switch|fail
	iv=$(iv_get "$1")
	case "$2" in
		stable) iv=$((iv + IV_STEP)); [ "$iv" -gt "$IV_MAX" ] && iv=$IV_MAX ;;
		switch) iv=$((iv - IV_STEP)); [ "$iv" -lt "$IV_MIN" ] && iv=$IV_MIN ;;
		fail)   iv=$IV_MIN ;;
	esac
	mkdir -p "$IVDIR" 2>/dev/null
	echo "$iv" > "$IVDIR/$1"
	IV_NOW=$iv
}

# 抖动 ±15%：精确节拍 + 同一 SNI + 同一 TLS 指纹比流量本身更像自动化
sched_next() {
	iv=$(iv_get "$1")
	j=$(rnd -15 15 2>/dev/null) || j=0
	gap=$(( iv + iv * j / 100 ))
	[ "$gap" -lt "$IV_MIN" ] && gap=$IV_MIN
	say "next $1 in ${gap}s"
	mkdir -p "$SCHEDDIR" 2>/dev/null
	echo $(( NOW + gap )) > "$SCHEDDIR/$1"
}

sched_due() { # 0 = 到期该探
	t=$(cat "$SCHEDDIR/$1" 2>/dev/null)
	case "$t" in ''|*[!0-9]*) return 0 ;; esac
	[ "$NOW" -lt "$t" ] && return 1
	return 0
}

# 1 小时窗口内的切换次数（面板看的"抖不抖"）
vol_get() {
	c=0; t=0
	[ -f "$VOLDIR/$1" ] && read -r c t < "$VOLDIR/$1" 2>/dev/null
	c=$(num "$c" 0); t=$(num "$t" 0)
	[ $(( NOW - t )) -gt 3600 ] && { echo 0; return; }
	echo "$c"
}

vol_bump() {
	c=$(( $(vol_get "$1") + 1 ))
	mkdir -p "$VOLDIR" 2>/dev/null || return 0
	printf '%s %s\n' "$c" "$NOW" > "$VOLDIR/$1" 2>/dev/null || true
}

# ---- 探测 ----

probe() { # host url ip → 0 通 / 1 不通；成功时 P_MS = TLS 建连耗时（ms）
	if [ -n "$FAKE" ]; then
		set -- "$1" "$2" "$3" $(awk -v h="$1" -v i="$3" '$1 == h && $2 == i { print $3, $4, $5; exit }' "$FAKE" 2>/dev/null)
		P_MS=$(num "$4" 0)
		[ "$(num "$6" 0)" = 1 ]
		return
	fi
	# 必须发完整 HTTPS：只测 TCP 会被透明代理骗过（time_connect 恒 0.5 ms，见 rules.md §2.1）
	# 先 HEAD（几百字节响应头），失败再 GET 前 1 KB；只判可达性，不看状态码
	_w=$(curl -sS -I -o /dev/null --connect-timeout 4 --max-time "$PROBE_TIMEOUT" \
		-w '%{time_appconnect} %{time_total}' --resolve "$1:443:$3" "$2" 2>/dev/null) || \
	_w=$(curl -sS -o /dev/null --connect-timeout 4 --max-time "$PROBE_TIMEOUT" \
		--range 0-1023 -w '%{time_appconnect} %{time_total}' --resolve "$1:443:$3" "$2" 2>/dev/null) || return 1
	set -- $_w
	P_MS=$(awk -v a="${1:-0}" -v t="${2:-0}" 'BEGIN{ if (a + 0 > 0) printf "%d", a * 1000; else printf "%d", t * 1000 }')
	return 0
}

measure() { # host url ip → 0/1；成功时 M_LAT（ms）、M_SPD（KB/s，按有效传输段折算）
	if [ -n "$FAKE" ]; then
		# 桩行：host ip lat spd ok [meas_ok]；第 6 列可单独控制测速成败（缺省同 ok）
		set -- "$1" "$2" "$3" $(awk -v h="$1" -v i="$3" '$1 == h && $2 == i { print $3, $4, $5, $6; exit }' "$FAKE" 2>/dev/null)
		M_LAT=$(num "$4" 0); M_SPD=$(num "$5" 0)
		_mok="${7:-}"
		[ -z "$_mok" ] && _mok="$6"
		[ "$(num "$_mok" 0)" = 1 ]
		return
	fi
	_w=$(curl -sS -o /dev/null --connect-timeout 4 --max-time "$MEASURE_TIMEOUT" \
		--range "0-$((MEASURE_BYTES - 1))" \
		-w '%{time_appconnect} %{time_total} %{size_download}' \
		--resolve "$1:443:$3" "$2" 2>/dev/null) || return 1
	set -- $_w
	M_LAT=$(awk -v a="${1:-0}" -v t="${2:-0}" 'BEGIN{ if (a + 0 > 0) printf "%d", a * 1000; else printf "%d", t * 1000 }')
	# 吞吐只算"握手之后"的那段：total - appconnect。小于 512 B 的响应不足以谈速度
	M_SPD=$(awk -v c="${1:-0}" -v t="${2:-0}" -v s="${3:-0}" 'BEGIN{
		d = t - c; if (d < 0.05) d = 0.05
		if (s + 0 < 512) { print 0; exit }
		printf "%d", s / d / 1024
	}')
	return 0
}

doh_query() { # $1 源（tencent|aliyun） $2 域名 → 输出该 DoH 给出的 A 记录（每行一个）
	# 两家应答格式略有差异：doh.pub 的 Question 是数组、alidns 是对象，但 Answer 里
	# 都是 {"name":...,"type":1,"data":"IP"}，只抓 data 为 IPv4 的项即可。
	# alidns 必须用 /resolve（JSON 接口）；/dns-query 只收 wireformat，会报
	# "no 'dns' query parameter found"。
	if [ -n "$DOH_FAKE" ] && [ -f "$DOH_FAKE" ]; then
		_cf="$DOH_FAKE.cnt.$1.$2"
		_n=$(num "$(cat "$_cf" 2>/dev/null)" 0); _n=$((_n + 1))
		echo "$_n" > "$_cf" 2>/dev/null
		awk -v s="$1" -v h="$2" -v n="$_n" '
			$1 == s && $2 == h {
				c++
				if (c == n) { for (i = 3; i <= NF; i++) print $i; exit }
			}
		' "$DOH_FAKE" 2>/dev/null
		return 0
	fi
	[ "$DISCOVER_OFF" = 1 ] && return 0
	case "$1" in
		aliyun) _url="$DOH_ALIYUN?name=$2&type=A" ;;
		*)      _url="$DOH?name=$2&type=A" ;;
	esac
	curl -sS --max-time 6 -H 'accept: application/dns-json' "$_url" 2>/dev/null \
		| grep -oE '"data":"[0-9]{1,3}(\.[0-9]{1,3}){3}"' \
		| sed 's/.*"data":"//; s/"$//'
}

discover() { # host → 腾讯 DoH 给出的 A 记录（不同解析器视角可能给出不同边缘；兼容单源调用）
	doh_query tencent "$1"
}

doh_pair_order() {
	# 两个 DoH 源的随机请求顺序（先腾讯还是先阿里）。
	# 随机数来自 rnd（/dev/urandom）；拿不到熵时回落固定顺序（先腾讯），不退回伪随机。
	_r=$(rnd 0 1 2>/dev/null) || _r=""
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
	# 同一轮里已探过的地址（如两个 DoH 源返回同一个 IP）不重复探测；tried 由 round_one 初始化。
	# 找到可用地址写入全局 found 并返回 0；probed 同步累加。
	_h="$1"; _u="$2"; _list="$(pool_get "$_h")"
	for ip in $3; do
		case " $_list " in *" $ip "*) continue ;; esac
		[ "$ip" = "$cur" ] && continue
		case " $tried " in *" $ip "*) continue ;; esac
		tried="${tried:+$tried }$ip"
		probed=$((probed + 1))
		probe "$_h" "$_u" "$ip" || continue
		probe "$_h" "$_u" "$ip" && { found="$ip"; return 0; }
	done
	return 1
}

# ---- 失败计数与稳定轮计数（tmpfs，重启归零 = 重新开始数）----

fail_get() { echo "$(num "$(cat "$FAILDIR/$1" 2>/dev/null)" 0)"; }
fail_set() { mkdir -p "$FAILDIR" 2>/dev/null; echo "$2" > "$FAILDIR/$1"; }

ok_get() { echo "$(num "$(cat "$OKDIR/$1" 2>/dev/null)" 0)"; }
ok_set() { mkdir -p "$OKDIR" 2>/dev/null; echo "$2" > "$OKDIR/$1" 2>/dev/null; }

# ---- dnsmasq 生效 ----

reload_dns() {
	[ "$NO_RELOAD" = 1 ] && return 0
	# 某些固件 ubus 没有 dnsmasq.reload；/etc/init.d/dnsmasq reload 在配置未变时
	# 也不重读 addn-hosts。只有 SIGHUP 一定生效。
	pid="$(pidof dnsmasq 2>/dev/null)"
	if [ -n "$pid" ]; then
		kill -HUP $pid 2>/dev/null
	else
		/etc/init.d/dnsmasq restart >/dev/null 2>&1
	fi
}

# 已钉住的域名：把池内全部 IP 都写成 A 记录（同域名多行），客户端解析到多条 A 后可自行回退；
# state 仍记录当前主用 IP，供探测、评分与面板使用
hosts_lines() {
	while read -r h ip; do
		[ -z "$h" ] && continue
		pl=$(pool_get "$h")
		[ -z "$pl" ] && pl="$ip"
		for _x in $pl; do echo "$_x $h"; done
	done < "$STATE"
}

rebuild_hosts() {
	say "rebuild hosts"
	{
		echo "# managed by /usr/libexec/edge-dns.sh (multi-A); do not edit"
		hosts_lines
	} > "$HOSTS.tmp" && mv "$HOSTS.tmp" "$HOSTS"

	[ "$NO_RELOAD" = 1 ] && return 0
	i=0; ok=0
	while [ "$i" -lt 3 ]; do
		reload_dns
		sleep 1
		ok=1
		while read -r h ip; do
			[ -z "$h" ] && continue
			pl=$(pool_get "$h"); [ -z "$pl" ] && pl="$ip"
			_out=$(nslookup "$h" 127.0.0.1 2>/dev/null)
			for _x in $pl; do
				case "$_out" in *"$_x"*) ;; *) ok=0 ;; esac
			done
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

# ---- 状态输出 ----

status_emit() { # host st ip n c
	sc=0
	[ -n "${3:-}" ] && sc=$(num "$(sc_field "$1" "$3" 4)" 0)
	line=$(printf '{"h":"%s","st":"%s","ip":"%s","n":%s,"c":%s,"sc":%s,"iv":%s,"po":%s,"v":%s,"ts":%s}' \
		"$1" "$2" "${3:-}" "$(num "${4:-0}")" "$(num "${5:-0}")" "$sc" \
		"$(iv_get "$1")" "$(wcount "$(pool_get "$1")")" "$(vol_get "$1")" "$NOW")
	echo "$line" >> "$STATUS.tmp"
	mkdir -p "$STDIR" 2>/dev/null
	echo "$line" > "$STDIR/$1"
	say "status $1 $2 ${3:-} sc=$sc iv=$(iv_get "$1") po=$(wcount "$(pool_get "$1")")"
}

status_replay() { # 本轮没探到的域名：原样回放上一轮，面板不会少行，ts 也保持真实
	[ -f "$STDIR/$1" ] && cat "$STDIR/$1" >> "$STATUS.tmp"
}

# ---- 评分轮 ----

score_maintain() { # host probe_url [measure_url]
	h="$1"; u="$2"; mu="${3:-$2}"
	list=$(pool_get "$h"); n=$(wcount "$list")
	[ "$n" -eq 0 ] && return 0
	# 先判"要不要评分"（只看单 IP + 节拍 + 超时，不花流量），再测速，最后才定模式
	if score_is_off "$h"; then
		# 单 IP + 已跑到最长间隔 + 无超时：没有"排名"可言，也没有比较对象。
		# 不测速、不算分，省下每轮一次 16 KB 的取样；一旦出现超时，这里会立刻恢复评分。
		echo off > "$MODEDIR/$h" 2>/dev/null
		sc_score "$h" off
		log "$h: single ip stable at ${IV_MAX}s, scoring paused"
		return 0
	fi
	# 轮转测速：每轮最多尝试 MEASURE_BATCH 个，游标按「已尝试数」推进（失败也推进），
	# 保证测速失败的 IP 不会被跳过、整个池几轮内都过一遍
	c=$(num "$(cat "$CURSORDIR/$h" 2>/dev/null)" 0)
	[ "$c" -ge "$n" ] && c=0
	i=0; k=0
	for ip in $list; do
		i=$((i + 1))
		[ "$i" -le "$c" ] && continue
		[ "$k" -ge "$MEASURE_BATCH" ] && break
		k=$((k + 1))
		if measure "$h" "$mu" "$ip"; then
			sc_upd "$h" "$ip" meas "$M_LAT" "$M_SPD"
		else
			# 测速失败不改分，但连续失败达 MEAS_FAIL_MAX 次按一次超时记录处理
			sc_upd "$h" "$ip" mfail
		fi
	done
	mkdir -p "$CURSORDIR" 2>/dev/null
	echo $(( (c + k) % n )) > "$CURSORDIR/$h"
	mode=$(score_mode "$h")     # 测速之后才定模式：要看本轮新鲜的速度
	sc_decay "$h"
	sc_score "$h" "$mode"
	pool_prune_rule1 "$h"
	pool_prune_overflow "$h"
	pool_reorder "$h"
	[ "$OPT_SWITCH" = 1 ] && opt_switch "$h" "$u" "$mode"
	return 0
}

# 择优：只在评分轮、且当前确实更差时换。门槛按模式分开——
#   abs  ：分差 ≥ SWITCH_MARGIN（绝对刻度下分差有意义）
#   rank ：名次差 ≥ RANK_STEP（赋分下分差随池大小缩放，用名次才稳）
# 两模式都要求候选无超时记录：别为了"分高"换到一个正在超时的地址上。
opt_switch() { # host url mode
	h="$1"; u="$2"; mode="$3"; cur=$(state_get "$h")
	[ -z "$cur" ] && return 0
	cs=$(num "$(sc_field "$h" "$cur" 4)" 0)
	[ "$cs" -lt 0 ] && return 0        # 不评分状态，不折腾
	best=""
	if [ "$mode" = rank ]; then
		cr=$(rank_of "$h" "$cur")
		[ "$cr" -le 1 ] && return 0
		want=$((cr - RANK_STEP))
		for ip in $(pool_get "$h"); do
			[ "$ip" = "$cur" ] && continue
			[ "$(num "$(sc_field "$h" "$ip" 5)" 0)" -gt 0 ] && continue
			[ "$(rank_of "$h" "$ip")" -le "$want" ] && { best=$ip; break; }
		done
	else
		[ "$cs" -ge "$OPT_CEIL" ] && return 0
		bs=$((cs + SWITCH_MARGIN))
		for ip in $(pool_get "$h"); do
			[ "$ip" = "$cur" ] && continue
			[ "$(num "$(sc_field "$h" "$ip" 5)" 0)" -gt 0 ] && continue
			s=$(num "$(sc_field "$h" "$ip" 4)" 0)
			[ "$s" -ge "$MIN_SCORE" ] || continue
			[ "$s" -gt "$bs" ] && { bs=$s; best=$ip; }
		done
	fi
	[ -z "$best" ] && return 0
	probe "$h" "$u" "$best" || return 0
	probe "$h" "$u" "$best" || return 0   # 二次确认：一次超时不等于这个地址死了
	OPT_NEW="$best"
	say "optimize $h: $cur($cs) -> $best"
	state_set "$h" "$best"
	sc_upd "$h" "$best" ok "$P_MS"
	dirty=1
	log "optimize $h: $cur($cs) -> $best"
	iv_step "$h" switch
	vol_bump "$h"
	pool_reorder "$h"
}

# ---- 一轮：单个域名 ----

round_one() { # host probe_url [measure_url]
	h="$1"; u="$2"; mu="${3:-$2}"
	cur=$(state_get "$h")
	probed=0
	[ -n "$cur" ] && probed=1
	OPT_NEW=""

	ROUND=$(( $(num "$(cat "$ROUNDDIR/$h" 2>/dev/null)" 0) + 1 ))
	mkdir -p "$ROUNDDIR" 2>/dev/null
	echo "$ROUND" > "$ROUNDDIR/$h"
	score_now=0
	[ $(( ROUND % SCORE_EVERY )) -eq 0 ] && score_now=1

	# ① 当前地址通 → 稳定轮：失败计数清零；每连续 SHRINK_ROUNDS 个稳定轮才缩池 1 个
	if [ -n "$cur" ] && probe "$h" "$u" "$cur"; then
		sc_upd "$h" "$cur" ok "$P_MS"
		fail_set "$h" 0
		iv_step "$h" stable
		status_pending=pinned
		_ok=$(ok_get "$h")
		ok=$((_ok + 1))
		if [ "$ok" -ge "$SHRINK_ROUNDS" ]; then
			pool_shrink "$h"
			ok_set "$h" 0
		else
			ok_set "$h" "$ok"
		fi
	else
		# 不是稳定轮：连续稳定计数归零（缩池要求"连续" SHRINK_ROUNDS 个稳定轮）
		ok_set "$h" 0
		[ -n "$cur" ] && log "$h: current $cur unreachable, scan pool ($(wcount "$(pool_get "$h")"))"
		[ -n "$cur" ] && { sc_upd "$h" "$cur" fail; }
		found=""
		for ip in $(pool_get "$h"); do
			[ "$ip" = "$cur" ] && continue
			probed=$((probed + 1))
			if probe "$h" "$u" "$ip" && { probe "$h" "$u" "$ip"; }; then
				found=$ip; sc_upd "$h" "$ip" ok "$P_MS"; break
			fi
			sc_upd "$h" "$ip" fail
		done
		# 池全废才问 DoH：它给的是另一批边缘节点，顺带喂给奖惩机制。
		# 池 ≤ POOL_MULTI_MAX 时用多源（腾讯/阿里随机顺序）：第一个源给出的地址里只要
		# 有一个可用（found 非空）就不再请求第二个源；两个源都问了仍全不通时，
		# 两边的应答都记进 doh 交给 pool_expand。
		# 两个源返回完全一样的 IP 且池 > DUP_RETRY_POOL_MIN：向先请求的源再请求一次。
		doh=""
		tried=""
		if [ -z "$found" ]; then
			_pc=$(wcount "$(pool_get "$h")")
			_first_src=""; _first_ans=""; _second_ans=""; _qn=0
			for src in $(doh_sources "$_pc"); do
				ans="$(doh_query "$src" "$h")"
				_qn=$((_qn + 1))
				if [ "$_qn" = 1 ]; then
					_first_src="$src"; _first_ans="$ans"
				else
					_second_ans="$ans"
				fi
				[ -z "$ans" ] && continue
				doh="${doh:+$doh }$ans"
				try_doh_ips "$h" "$u" "$ans" && break
			done
			if [ -z "$found" ] && [ -n "$_second_ans" ] && [ "$_pc" -gt "$DUP_RETRY_POOL_MIN" ] \
				&& same_ips "$_first_ans" "$_second_ans"; then
				ans="$(doh_query "$_first_src" "$h")"
				if [ -n "$ans" ]; then
					doh="${doh:+$doh }$ans"
					try_doh_ips "$h" "$u" "$ans"
				fi
			fi
		fi

		if [ -n "$found" ]; then
			sc_add "$h" "$found"
			sc_upd "$h" "$found" ok "$P_MS"
			state_set "$h" "$found"
			dirty=1; cur=$found
			fail_set "$h" 0
			iv_step "$h" switch
			vol_bump "$h"
			log "pinned $h -> $found"
			status_pending=pinned
			pool_expand "$h" "$doh"
			pool_prune_overflow "$h"
		else
			n=$(( $(fail_get "$h") + 1 ))
			iv_step "$h" fail
			if [ "$n" -ge "$FAIL_ROUNDS" ]; then
				# 继续指着一个死 IP 比回落到上游更糟：只解绑这一个域名
				echo $(( NOW + BACKOFF )) > "$SKIPDIR/$h" 2>/dev/null
				state_del "$h"
				dirty=1
				log "ALL-FAIL $h after $n rounds: unpinned, fallback upstream; backoff ${BACKOFF}s"
				status_pending=unpinned
				fail_set "$h" 0
			else
				fail_set "$h" "$n"
				log "$h: all candidates failed ($n/$FAIL_ROUNDS), keep pinned $cur (tried $probed)"
				status_pending=failing
				FAIL_N=$n
			fi
			# 全不通更要换一批：满额先轮换（砍最差一半）再补，否则池满会卡死
			pool_rotate "$h"
			pool_expand "$h" "$doh"
			pool_prune_overflow "$h"
		fi
	fi

	# ② 评分轮：测速 → 打分 → 淘汰 → 重排（→ 择优）
	[ "$score_now" = 1 ] && score_maintain "$h" "$u" "$mu"
	[ -n "$OPT_NEW" ] && cur=$OPT_NEW

	# ③ 出状态 + 排下一次
	case "$status_pending" in
		pinned)   status_emit "$h" pinned "$cur" 0 0 ;;
		failing)  status_emit "$h" failing "$cur" "$FAIL_N" "$probed" ;;
		unpinned) status_emit "$h" unpinned "" 0 0 ;;
	esac
	sched_next "$h"
}

# ---- 前置：锁、静默、有网 ----

# 残留锁：进程被强杀会留下目录，之后所有运行都直接退出（"脚本再也不干活"）。
# busybox 没有 stat 读不了目录 mtime，时间戳写进 $LOCK/ts；超 10 分钟视为残留。
if [ -d "$LOCK" ]; then
	_t=$(cat "$LOCK/ts" 2>/dev/null)
	_t=$(num "$_t" 0)
	[ "$_t" -eq 0 ] && _t=$(date +%s)
	[ $(( $(date +%s) - _t )) -gt 600 ] && rm -rf "$LOCK" 2>/dev/null
fi
mkdir "$LOCK" 2>/dev/null && { date +%s > "$LOCK/ts" 2>/dev/null; } || exit 0
trap 'rm -rf "$LOCK" 2>/dev/null' EXIT INT TERM HUP

# 夜间静默（默认关；需要"整夜零周期流量"时设 EDNS_NIGHT_QUIET=00-07，见 rules.md §6.2）
if [ -n "$NIGHT_QUIET" ]; then
	h="$(date +%H)"
	lo=${NIGHT_QUIET%-*}; hi=${NIGHT_QUIET#*-}
	lo=$(num "$lo" 0); hi=$(num "$hi" 0)
	if [ "$lo" -le "$hi" ]; then
		[ "$h" -ge "$lo" ] && [ "$h" -le "$hi" ] && exit 0
	else
		{ [ "$h" -ge "$lo" ] || [ "$h" -le "$hi" ]; } && exit 0
	fi
fi

# 有网才干活：断网/未认证时探测只会把"没网"记成"这些 IP 都死了"——
# 白换地址、白写闪存、白 HUP dnsmasq，连续几轮还会把所有域名一起解绑。
# 优先用共享的 net-state.sh；没有就用本地零流量判据（只看默认路由）。
if [ "$REQUIRE_NET" = 1 ]; then
	if [ -r /usr/libexec/net-state.sh ]; then
		. /usr/libexec/net-state.sh
		net_state >/dev/null 2>&1
		state="$NET_STATE"
	else
		if ip route show default 2>/dev/null | grep -q default || \
		   ip route 2>/dev/null | grep -q '^default'; then
			state=online
		else
			state=offline
		fi
	fi
	if [ "$state" != online ]; then
		if [ "$(cat "$NETLIFE" 2>/dev/null)" != "$state" ]; then
			log "skip round: network $state; retry next cycle"
			mkdir -p "$RUN" 2>/dev/null
			printf '%s\n' "$state" > "$NETLIFE" 2>/dev/null
		fi
		exit 0
	fi
	if [ -f "$NETLIFE" ]; then
		rm -f "$NETLIFE" 2>/dev/null
		log "resume: network online again, probing"
	fi
fi

# ---- 主循环 ----

[ -f "$CONF" ] || { log "missing $CONF"; exit 1; }
[ -f "$STATE" ] || : > "$STATE"
[ -f "$POOL" ] || : > "$POOL"
mkdir -p "$SCOREDIR" "$ROUNDDIR" "$SCHEDDIR" "$IVDIR" "$CURSORDIR" "$VOLDIR" "$STDIR" "$MODEDIR" \
	"$SKIPDIR" "$FAILDIR" "$OKDIR" 2>/dev/null
rm -f "$STATE.tmp" "$HOSTS.tmp" "$POOL.tmp" "$STATUS.tmp"
: > "$STATUS.tmp"

dirty=0

while IFS='|' read -r host url cands murl; do
	case "$host" in ''|\#*) continue ;; esac
	# 域名要原样写进面板 JSON，出现别的字符直接跳过（配置写错时记日志，不污染页面）
	case "$host" in *[!A-Za-z0-9._-]*) log "skip invalid host: $host"; continue ;; esac
	if [ -z "$url" ] || [ -z "$cands" ]; then
		log "skip bad conf line for $host (need probe url and candidates)"
		continue
	fi

	# 首次见到：用 conf 候选播种；超过 SEED_MAX 只取前几个，超出 POOL_MAX 的交给溢出规则
	if [ -z "$(pool_get "$host")" ]; then
		seed=$(printf '%s\n' $cands | head -n "$SEED_MAX" | tr '\n' ' ')
		seed=$(echo $seed)
		pool_set "$host" "$seed"
		for ip in $seed; do sc_add "$host" "$ip"; done
		log "pool seeded $host ($(wcount "$seed") ip)"
		say "pool seeded $host ($(wcount "$seed") ip)"
	fi
	[ -f "$IVDIR/$host" ] || echo "$IV_INIT" > "$IVDIR/$host"
	sc_sync "$host" 2>/dev/null

	# 退避期不探测：面板保持「直连」，这是退避的语义，不是"此刻刚探过"
	skipf="$SKIPDIR/$host"
	t=$(cat "$skipf" 2>/dev/null)
	if [ -n "$t" ] && [ "$NOW" -lt "$(num "$t" 0)" ]; then
		status_emit "$host" unpinned "" 0 0
		continue
	fi
	[ -n "$t" ] && rm -f "$skipf" 2>/dev/null

	# 节拍：没到点就回放上一轮状态，不动 hosts、不探测
	sched_due "$host" || { status_replay "$host"; continue; }

	round_one "$host" "$url" "$murl"
done < "$CONF"

# 只有完整跑完一轮才替换：脚本被中断时面板继续显示上一轮，而不是半截数据
mv "$STATUS.tmp" "$STATUS"

# 清理 conf 里已删除的域名
if [ -s "$STATE" ]; then
	cp "$STATE" "$STATE.scan"
	while read -r h ip; do
		[ -z "$h" ] && continue
		if ! grep -q "^$h|" "$CONF" 2>/dev/null; then
			state_del "$h"; dirty=1
			rm -f "$OKDIR/$h"
			log "unpinned $h (removed from conf)"
		fi
	done < "$STATE.scan"
	rm -f "$STATE.scan"
fi
if [ -s "$POOL" ]; then
	cp "$POOL" "$POOL.scan"
	while read -r h rest; do
		[ -z "$h" ] && continue
		if ! grep -q "^$h|" "$CONF" 2>/dev/null; then
			pool_set "$h" ""
			rm -f "$FAILDIR/$h" "$SKIPDIR/$h" "$OKDIR/$h" "$SCOREDIR/$h" "$SCHEDDIR/$h" \
				"$IVDIR/$h" "$ROUNDDIR/$h" "$CURSORDIR/$h" "$VOLDIR/$h" "$STDIR/$h"
			log "pool dropped $h (removed from conf)"
		fi
	done < "$POOL.scan"
	rm -f "$POOL.scan"
fi

# hosts 与 state/pool 不一致时重建（防手工改文件造成漂移）
# 期望内容 = 每个已钉住域名 × 池内全部 IP，按排序后集合比较（顺序不敏感）
if [ -s "$STATE" ]; then
	_exp="$(hosts_lines | sort)"
	_act="$(awk 'NF == 2' "$HOSTS" 2>/dev/null | sort)"
	if [ "$_exp" != "$_act" ]; then
		dirty=1
		log "hosts/pool mismatch: hosts drift detected"
	fi
fi

if [ "$dirty" = 1 ]; then
	rebuild_hosts
	log "hosts rebuilt"
fi

exit 0
