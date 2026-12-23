#!/bin/sh
# edge-dns.sh — 基于规则的边缘智能 DNS 缓存服务模块（EdgeDNS）
#
# 一句话：为若干域名维护一个"边缘 IP 池"，按「延迟 30% + 速度 70%」给池内每个地址
# 打分，只把当前可用的那一个写进 dnsmasq 的 addnhosts；并按域名抖动程度自适应
# 调整探测节拍（最快 60 s = 每次 cron 唤醒都探，最慢 300 s = 5 分钟一轮）。
#
# 它解决的不是"翻墙"，而是：目标站点有多个边缘 IP、封锁/故障只发生在部分 IP 上时，
# 让域名解析落到**能通且快**的那个 IP。只在"换 IP 能改善"的场景下成立——
# 若换哪个边缘 IP 都被断（域名级封锁），钉住只是负功。
#
# 规则总表（打分、淘汰、池扩缩容、节拍、探测与并发、失败回落、落盘介质）见 reference/edge-dns.md。
# 本文件是唯一实现，文档与代码不一致时以代码为准，并请同步两处。
#
# 落点与介质（改 env 只能改路径，不能改介质）：
#   conf / state / hosts / pool → /etc（overlay 闪存）：必须跨重启保留。
#     dnsmasq 的 addnhosts 指向 hosts，启动时该文件不存在就没有任何钉住记录；
#     且重启后要等一轮探测才有新数据，这段窗口内所有域名回落上游解析。
#   score / round / sched / iv / cursor / vol / ok / churn / status / log / lock / skip / fail
#     → /tmp（tmpfs）：重启即清。评分是新会话重新学习的东西，失败计数与稳定轮计数
#     归零正好等于"重新开始数"，面板也不该读到隔夜的旧状态。
#   写入量：状态/池变更轮约 1 KB（hosts ≈255 B + state/pool），评分表在 tmpfs。
#
# 部署：见 README.md「部署」。现场路径与默认值不同时写 /etc/edge-dns.env 覆盖，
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
CHURNDIR="${EDNS_CHURN_DIR:-$RUN/churn}"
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
	dry_dir="${RUN}/dry"
	mkdir -p "$dry_dir" 2>/dev/null
	[ -f "$STATE" ] && cp "$STATE" "$dry_dir/state" 2>/dev/null
	[ -f "$POOL" ] && cp "$POOL" "$dry_dir/pool" 2>/dev/null
	[ -f "$HOSTS" ] && cp "$HOSTS" "$dry_dir/hosts" 2>/dev/null
	: >> "$dry_dir/state"; : >> "$dry_dir/pool"; : >> "$dry_dir/hosts"; : > "$dry_dir/status"
	STATE="$dry_dir/state"; POOL="$dry_dir/pool"; HOSTS="$dry_dir/hosts"
	STATUS="$dry_dir/status"; LOG="$dry_dir/log"
	RUN="$dry_dir"
	SCOREDIR="$RUN/score"; ROUNDDIR="$RUN/round"; SCHEDDIR="$RUN/sched"
	IVDIR="$RUN/iv"; CURSORDIR="$RUN/cursor"; VOLDIR="$RUN/vol"; STDIR="$RUN/st"
	MODEDIR="$RUN/mode"; OKDIR="$RUN/ok"; CHURNDIR="$RUN/churn"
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
# 探测节流：每批最多探测 EDNS_PROBE_BATCH 个不同 IP；超过一批时，批间冷却
# [EDNS_PROBE_COOLDOWN_MIN, EDNS_PROBE_COOLDOWN_MAX] 秒（/dev/urandom 真随机）。
# 一轮内需要探测的 IP 数 ≤ 一批时不触发冷却。冷却记账由父进程统一执行，并发子进程不重复触发。
#
# 探测方式：评分表已有超时记录的地址跳过 HEAD、只做 GET 前 1 KB，curl 返回码 0 即算通
# （不看 HTTP 状态码）；新地址 / 无超时记录维持先 HEAD、失败再 GET 的原流程。
# 扫池并发只作用于可达性探测（probe），测速（measure）始终串行；分档见下方 PROBE_PARALLEL_*。
PROBE_BATCH="${EDNS_PROBE_BATCH:-3}"
PROBE_COOLDOWN_MIN="${EDNS_PROBE_COOLDOWN_MIN:-3}"
PROBE_COOLDOWN_MAX="${EDNS_PROBE_COOLDOWN_MAX:-7}"
# 全池不可达时随机 DoH 搜索：新探测 IP 数上限 = 池大小 × PCT%（达到或超过即停），
# 连续无新候选应答达 NO_NEW_LIMIT 次即停（防应答重复导致空转）。
DOH_BUDGET_PCT="${EDNS_DOH_BUDGET_PCT:-60}"
DOH_NO_NEW_LIMIT="${EDNS_DOH_NO_NEW_LIMIT:-3}"
MEASURE_TIMEOUT="${EDNS_MEASURE_TIMEOUT:-12}"
MEASURE_BYTES="${EDNS_MEASURE_BYTES:-16384}"  # 测速取样体积；见 reference/edge-dns.md §3
MEASURE_BATCH="${EDNS_MEASURE_BATCH:-6}"      # 每评分轮最多测速几个 IP
MEAS_FAIL_MAX="${EDNS_MEAS_FAIL_MAX:-3}"      # 连续测速失败达此次数按记一次超时处理（0 = 关闭）

# ---- 扫池并发分档（只作用于可达性探测 probe；测速 measure 始终串行）----
# 池 ≤ 小池上限：尽量少并发——当前钉住地址与择优单候选确认串行，扫池先串行试首个
# 候选，失败后其余候选每批最多小池批大小个并发。
# 池 > 小池上限：无首候选串行特例，全部候选直接分批并发首探；每批并发数在
# [大池下限, 大池上限] 间取真随机（/dev/urandom），熵读取失败保底大池兜底值，
# 剩余不足一批时不补位、剩几个并发几个；首探通过者回父进程串行二次确认。
PROBE_PARALLEL_SMALL_MAX=11
PROBE_PARALLEL_SMALL_BATCH=3
PROBE_PARALLEL_LARGE_MIN=4
PROBE_PARALLEL_LARGE_MAX=6
PROBE_PARALLEL_LARGE_FALLBACK=4

# ---- 打分（权重固定 3:7，改不着；这里只调刻度）----
LAT_FAST="${EDNS_LAT_FAST:-80}"      # ms，≤此值延迟满分
LAT_SLOW="${EDNS_LAT_SLOW:-1200}"    # ms，≥此值延迟零分
SPD_FAST="${EDNS_SPD_FAST:-800}"     # KB/s，≥此值速度满分
SPD_SLOW="${EDNS_SPD_SLOW:-8}"       # KB/s，≤此值速度零分
W_LAT="${EDNS_W_LAT:-30}"            # 延迟权重（%，固定 30）
W_SPD="${EDNS_W_SPD:-70}"            # 速度权重（%，固定 70）
STALE="${EDNS_STALE:-1800}"          # 测点超过这么久未更新，原始分向中性 50 收敛
SCORE_EVERY="${EDNS_SCORE_EVERY:-3}" # 每 N 轮打分并执行淘汰规则

# ---- 赋分（0–100）。两种模式见 reference/edge-dns.md §3 ----
#   abs  : 直接给原始分（绝对刻度，池子小/全池都慢时用）
#   rank : 名次赋分（池子大且分布正常时用，组内线性）
SCORE_RANK_MIN="${EDNS_SCORE_RANK_MIN:-7}"  # 池 ≥ 此值才可能启用赋分
SPD_BAD="${EDNS_SPD_BAD:-20}"        # KB/s：低于此值并入低段（0–20）
SPD_ALL_SLOW="${EDNS_SPD_ALL_SLOW:-30}" # KB/s：全池都低于此值 → 弃用赋分，改绝对分
RANK_BY="${EDNS_RANK_BY:-raw}"       # 赋分排名的依据：raw（0.3延迟+0.7速度）| speed（纯速度）
NEUTRAL_SCORE="${EDNS_NEUTRAL_SCORE:-65}"   # 未测速且无超时的 IP：给中性分，不参与排名
SCORE_OFF="${EDNS_SCORE_OFF:--1}"    # 不评分状态的哨兵值

# ---- 池 ----
POOL_MIN="${EDNS_POOL_MIN:-4}"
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
SHRINK_ROUNDS="${EDNS_SHRINK_ROUNDS:-4}"
# 客户端侧多 A 池：除当前钉住地址外，只把最近 MULTI_A_MAX_AGE 秒内有过成功探测/测速记录
# 的池内地址一并写入 hosts（从未成功/只有超时/过期的不下发，避免客户端轮转时拿到坏 IP）。
# 0 = 不设年龄上限（回退为下发全部池内地址）。
MULTI_A_MAX_AGE="${EDNS_MULTI_A_MAX_AGE:-3600}"
HOSTS_SYNC_INTERVAL="${EDNS_HOSTS_SYNC_INTERVAL:-3600}"
HOSTS_SYNC_STAMP="${EDNS_HOSTS_SYNC_STAMP:-/tmp/edge-dns/hosts-sync.stamp}"

# ---- 域名变动分（独立于 IP 质量分；只驱动池策略与可观测，不并入 raw/score）----
# 事件只认"外部强制变动"：故障后找到替代地址 = switch；池全不可达按连续轮数计
# unreach_first / unreach_next（已钉住域名）。首次钉住与主动择优（opt_switch）都不计入，
# 避免模块自身择优抖动被当成域名在变；连续全不通解绑本身不再额外加分。
CHURN_ENABLED="${EDNS_CHURN_ENABLED:-1}"                 # 0 = 关闭：全域名按中性档处理
CHURN_HALF_LIFE="${EDNS_CHURN_HALF_LIFE:-3600}"          # 衰减半衰期（秒）
CHURN_WEIGHT_SWITCH="${EDNS_CHURN_WEIGHT_SWITCH:-50}"    # 故障后找到替代：+50
CHURN_WEIGHT_UNREACH_1="${EDNS_CHURN_WEIGHT_UNREACH_1:-15}" # 池全不可达第 1 轮：+15
CHURN_WEIGHT_UNREACH_2="${EDNS_CHURN_WEIGHT_UNREACH_2:-20}" # 连续不可达第 2 轮起：+20
CHURN_HIGH_ENTER="${EDNS_CHURN_HIGH_ENTER:-60}"          # 进高变档（分）
CHURN_HIGH_EXIT="${EDNS_CHURN_HIGH_EXIT:-40}"            # 出高变档（滞回）
CHURN_LOW_ENTER="${EDNS_CHURN_LOW_ENTER:-15}"            # 进低变档（分）
CHURN_LOW_EXIT="${EDNS_CHURN_LOW_EXIT:-25}"              # 出低变档（滞回）
CHURN_DWELL_ROUNDS="${EDNS_CHURN_DWELL_ROUNDS:-2}"       # 档位变化前需连续确认的轮数
CHURN_LOW_MIN_AGE="${EDNS_CHURN_LOW_MIN_AGE:-3600}"      # 至少观察这么久才判低变（秒）
CHURN_HIGH_SHRINK_MULT="${EDNS_CHURN_HIGH_SHRINK_MULT:-2}" # 高变：缩池所需稳定轮 = SHRINK_ROUNDS × 本值
CHURN_LOW_SHRINK_ROUNDS="${EDNS_CHURN_LOW_SHRINK_ROUNDS:-1}" # 低变：每连续 1 个稳定轮缩 1 个
CHURN_HIGH_GROW_MULT="${EDNS_CHURN_HIGH_GROW_MULT:-2}"   # 高变：故障轮单次扩池上限 = POOL_GROW × 本值
CHURN_PROACTIVE="${EDNS_CHURN_PROACTIVE:-0}"             # 1 = 高变且在评分轮时主动 DoH 补充候选（可选）
CHURN_PROACTIVE_TARGET="${EDNS_CHURN_PROACTIVE_TARGET:-8}" # 主动扩池的软目标（仍受 POOL_MAX 硬上限约束）

# ---- 判断 ----
FAIL_ROUNDS="${EDNS_FAIL_ROUNDS:-3}"
BACKOFF="${EDNS_BACKOFF:-600}"
MIN_SCORE="${EDNS_MIN_SCORE:-30}"     # 低于此分不主动切过去（0–100 刻度）
SWITCH_MARGIN="${EDNS_SWITCH_MARGIN:-10}"  # abs 模式：择优需要领先的分差（防抖）
RANK_STEP="${EDNS_RANK_STEP:-2}"      # rank 模式：候选要比当前高至少几个名次
OPT_SWITCH="${EDNS_OPTIMIZE:-1}"      # 1 = 评分轮允许"当前明显更差时"择优换 IP
OPT_CEIL="${EDNS_OPT_CEIL:-85}"       # 当前分 ≥ 此值就不折腾
PRUNE_OVER_PCT="${EDNS_PRUNE_OVER_PCT:-80}" # 规则 1 仅在池数量 > POOL_MAX × 此百分比时生效

# ---- 节拍 ----
IV_MIN="${EDNS_IV_MIN:-60}"      # 最短：每次 cron 唤醒都探
IV_MAX="${EDNS_IV_MAX:-300}"     # 最长：5 分钟一轮（原 1800，实测 30 分钟太久）
IV_INIT="${EDNS_IV_INIT:-120}"   # 新域名起点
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
	awk -v list_text="$1" -v drop_text="$2" 'BEGIN{
		item_count = split(list_text, items, " "); drop_count = split(drop_text, drop_items, " ")
		for (idx = 1; idx <= drop_count; idx++) drop_marker[drop_items[idx]] = 1
		joined = ""
		for (idx = 1; idx <= item_count; idx++) {
			if (items[idx] == "" || (items[idx] in drop_marker)) continue
			joined = (joined == "" ? items[idx] : joined " " items[idx])
		}
		print joined
	}'
}

# 真随机抖动：±N%，取不到熵就返回非 0（由调用方退回无抖动，不退回伪随机）。
# 实现在公共库 /usr/libexec/net-lib.sh 的 net_random_range（拒绝采样、无取模偏置、
# 支持负下界）；这里只留一层薄封装，保留旧名 rnd 以免改动各调用点。
# 公共库缺失或熵源不可用时 rnd 直接失败，行为与"取不到熵"一致：调用方退回无抖动。
[ -r /usr/libexec/net-lib.sh ] && . /usr/libexec/net-lib.sh 2>/dev/null
rnd() { # $1 lo $2 hi → [lo,hi]
	command -v net_random_range >/dev/null 2>&1 || return 1
	net_random_range "$1" "$2"
}

# 数值解析：只接受十进制整数（可带一个前导负号，不评分状态哨兵值为 -1）；
# 拒绝 "1-2"、"-" 这类非数字串
num() { case "$1" in ''|*[!0-9-]*|-|-[!0-9]*|*[0-9]-*) echo "${2:-0}" ;; *) echo "$1" ;; esac; }

# ---- 存储：state / pool ----

state_get() { awk -v host="$1" '$1 == host { print $2; exit }' "$STATE" 2>/dev/null; }

state_set() {
	{
		awk -v host="$1" -v ip="$2" '
			BEGIN { found_existing = 0 }
			$1 == host { print host, ip; found_existing = 1; next }
			NF == 2 { print }
			END { if (!found_existing) print host, ip }
		' "$STATE" 2>/dev/null
	} > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
}

state_del() {
	awk -v host="$1" '$1 != host' "$STATE" > "$STATE.tmp" 2>/dev/null && mv "$STATE.tmp" "$STATE"
}

pool_get() {
	awk -v host="$1" '$1 == host { $1 = ""; sub(/^ +/, ""); print; exit }' "$POOL" 2>/dev/null
}

pool_set() {
	# $1 host $2 "ip ip ..."（空串 = 删掉该行）
	if [ -z "$2" ]; then
		awk -v host="$1" '$1 != host' "$POOL" 2>/dev/null > "$POOL.tmp" && mv "$POOL.tmp" "$POOL"
		return
	fi
	{
		awk -v host="$1" -v pool_text="$2" '
			BEGIN { found_existing = 0 }
			$1 == host { print host, pool_text; found_existing = 1; next }
			NF { print }
			END { if (!found_existing) print host, pool_text }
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
	score_file=$(sc_file "$1")
	[ -f "$score_file" ] || : > "$score_file"
	awk -v ip="$2" '$1 == ip { found_flag = 1 } END { exit !found_flag }' "$score_file" && return 0
	printf '%s 0 0 %d 0 0 0 %s 0 0\n' "$2" "$NEUTRAL_SCORE" "$NOW" >> "$score_file"
}

sc_field() { awk -v ip="$2" -v field_number="$3" '$1 == ip { print $field_number; exit }' "$(sc_file "$1")" 2>/dev/null; }

sc_del() { # host ip
	score_file=$(sc_file "$1"); [ -f "$score_file" ] || return 0
	awk -v ip="$2" '$1 != ip' "$score_file" > "$score_file.tmp" && mv "$score_file.tmp" "$score_file"
}

# 一次 atomic 改行：mode = ok|fail|meas|mfail
sc_upd() { # host ip mode [latency_ms] [speed_kbps]
	score_file=$(sc_file "$1"); [ -f "$score_file" ] || return 0
	awk -v ip="$2" -v update_mode="$3" -v latency_ms="$(num "$4")" -v speed_kbps="$(num "$5")" -v now_epoch="$NOW" \
		-v measure_fail_max="$(num "$MEAS_FAIL_MAX" 3)" '
		$1 == ip {
			latency_ms_old = $2; speed_kbps_old = $3; decision_score = $4; timeouts = $5; successes = $6; last_probe = $7; first_seen = $8; raw_score = $9; measure_fail = $10 + 0
			if (update_mode == "ok")   { successes = successes + 1; last_probe = now_epoch; if (latency_ms > 0) latency_ms_old = latency_ms }
			if (update_mode == "fail") { timeouts = timeouts + 1; successes = 0 }
			# 测速成功同样证明这个地址可达：计入连续成功，否则非当前地址的超时记录
			# 永远等不到 sc_decay（它们平时只测速、不被 ok 探测）
			if (update_mode == "meas") { latency_ms_old = latency_ms; speed_kbps_old = speed_kbps; last_probe = now_epoch; measure_fail = 0; successes = successes + 1 }
			if (update_mode == "mfail") {
				measure_fail = measure_fail + 1
				if (measure_fail_max > 0 && measure_fail >= measure_fail_max) { timeouts = timeouts + 1; measure_fail = 0 }
			}
			if (successes > 999) successes = 999
			if (timeouts > 999) timeouts = 999
			printf "%s %d %d %d %d %d %d %d %d %d\n", $1, latency_ms_old, speed_kbps_old, decision_score, timeouts, successes, last_probe, first_seen, raw_score, measure_fail
			next
		}
		{ print }
	' "$score_file" > "$score_file.tmp" && mv "$score_file.tmp" "$score_file"
}

# 连续成功 ≥3 轮后，超时记录开始逐轮衰减（让"有超时记录"是近期语义，不是终身污点）
sc_decay() {
	score_file=$(sc_file "$1"); [ -f "$score_file" ] || return 0
	awk '{ if ($6 >= 3 && $5 > 0) $5 = $5 - 1; print }' "$score_file" > "$score_file.tmp" && mv "$score_file.tmp" "$score_file"
}

# 单 IP + 已跑到最长间隔 + 无超时：没有比较对象，不测速也不评分
score_is_off() { # host → 0 = 该跳过评分
	host="$1"
	[ "$(wcount "$(pool_get "$host")")" -eq 1 ] || return 1
	current_ip=$(state_get "$host"); [ -n "$current_ip" ] || return 1
	case " $(pool_get "$host") " in *" $current_ip "*) ;; *) return 1 ;; esac
	[ "$(num "$(sc_field "$host" "$current_ip" 5)" 0)" -eq 0 ] || return 1
	[ "$(iv_get "$host")" -ge "$IV_MAX" ] || return 1
	return 0
}

# 决定这一轮用哪种评分方式（结果写 $MODEDIR，供择优读取）
#   abs  : 池 < SCORE_RANK_MIN，或全池实测速度都低于 SPD_ALL_SLOW → 用原始分
#   rank : 其余 → 名次赋分
# **必须在测速之后调用**：模式要看的是本轮新鲜的速度，早一步调用会永远拿到上一轮的值。
score_mode() { # host
	host="$1"; list=$(pool_get "$host"); count=$(wcount "$list")
	score_mode_name=abs
	if [ "$count" -ge "$SCORE_RANK_MIN" ]; then
		# "全池都慢"必须是**测过**才成立：一个都没测过就无从判断，保持赋分（靠超时分组兜底）
		measured_count=0; max_speed=0
		for ip in $list; do
			speed_value=$(num "$(sc_field "$host" "$ip" 3)" 0)
			if [ "$speed_value" -gt 0 ]; then
				measured_count=$((measured_count + 1))
				[ "$speed_value" -gt "$max_speed" ] && max_speed=$speed_value
			fi
		done
		if [ "$measured_count" -gt 0 ] && [ "$max_speed" -lt "$SPD_ALL_SLOW" ]; then
			score_mode_name=abs
		else
			score_mode_name=rank
		fi
	fi
	mkdir -p "$MODEDIR" 2>/dev/null
	echo "$score_mode_name" > "$MODEDIR/$host"
	echo "$score_mode_name"
}

# 打分：先算原始分（0.3×延迟 + 0.7×速度，过期向 50 收敛），再按模式落成决策分。
#   abs ：决策分 = 原始分；有超时记录的封顶 20（与赋分制的低段对齐）
#   rank：好组（无超时且速度 ≥ SPD_BAD）线性 100→30，差组（超时或速度 < SPD_BAD）线性 20→0
#         差组只有一个成员时给 20；好组为空时整池落在 0–20
#         未测速且无超时的 IP 给中性分、不参与排名（否则一进池就垫底，被下一轮淘汰）
sc_score() { # host score_mode
	score_file=$(sc_file "$1"); [ -f "$score_file" ] || return 0
	awk -v lat_fast="$LAT_FAST" -v lat_slow="$LAT_SLOW" -v speed_fast="$SPD_FAST" -v speed_slow="$SPD_SLOW" \
		-v weight_latency="$W_LAT" -v weight_speed="$W_SPD" -v stale_seconds="$STALE" -v now_epoch="$NOW" \
		-v score_mode="$2" -v speed_bad="$SPD_BAD" -v neutral_score="$NEUTRAL_SCORE" \
		-v rank_by="$RANK_BY" -v score_off="$SCORE_OFF" '
		function latency_score(latency) {
			if (latency <= 0) return 50
			if (latency <= lat_fast) return 100
			if (latency >= lat_slow) return 0
			return 100 * (lat_slow - latency) / (lat_slow - lat_fast)
		}
		function speed_score(speed_value) {
			if (speed_value <= 0) return 50
			if (speed_value >= speed_fast) return 100
			if (speed_value <= speed_slow) return 0
			return 100 * (log(speed_value) - log(speed_slow)) / (log(speed_fast) - log(speed_slow))
		}
		function sort_by_key(items, take_count,   idx, inner_idx, swap_value) {
			for (idx = 1; idx <= take_count; idx++) for (inner_idx = idx + 1; inner_idx <= take_count; inner_idx++)
				if (rank_key_list[items[inner_idx]] > rank_key_list[items[idx]]) { swap_value = items[idx]; items[idx] = items[inner_idx]; items[inner_idx] = swap_value }
		}
		function assign_scores(items, take_count, high_score, low_score,   idx, score_value) {
			for (idx = 1; idx <= take_count; idx++) {
				if (take_count <= 1) score_value = high_score
				else score_value = high_score - (high_score - low_score) * (idx - 1) / (take_count - 1)
				decision_score_list[items[idx]] = int(score_value + 0.5)
			}
		}
		{
			count++
			ip_list[count] = $1; latency_list[count] = $2 + 0; speed_list[count] = $3 + 0
			timeout_list[count] = $5 + 0; success_list[count] = $6 + 0; last_probe_list[count] = $7 + 0; first_seen_list[count] = $8; measure_fail_list[count] = $10 + 0
			previous_raw_list[count] = (NF >= 9 && $9 != "") ? $9 + 0 : -1
		}
		END {
			if (count == 0) exit
			for (idx = 1; idx <= count; idx++) {
				raw_score_value = 50
				if (last_probe_list[idx] > 0) {
					raw_score_value = (weight_latency * latency_score(latency_list[idx]) + weight_speed * speed_score(speed_list[idx])) / 100
					if (now_epoch - last_probe_list[idx] > stale_seconds) {
						# 过期收敛必须落在上一次的 raw 上，才能每评分轮再收敛 20%；
						# 从 lat/spd 重算再收敛只是一次性打折，下一轮又回到原值
						base_score = previous_raw_list[idx]
						if (base_score < 0) base_score = raw_score_value
						raw_score_value = base_score + (50 - base_score) / 5
					}
					if (raw_score_value < 0) raw_score_value = 0
					if (raw_score_value > 100) raw_score_value = 100
				}
				raw_score_list[idx] = raw_score_value
				rank_key_list[idx] = (rank_by == "speed") ? speed_list[idx] : raw_score_value
				decision_score_list[idx] = 0
			}
			if (score_mode == "off") {
				for (idx = 1; idx <= count; idx++) decision_score_list[idx] = score_off
			} else if (score_mode == "abs") {
				for (idx = 1; idx <= count; idx++) {
					score_value = int(raw_score_list[idx] + 0.5)
					if (timeout_list[idx] > 0 && score_value > 20) score_value = 20
					decision_score_list[idx] = score_value
				}
			} else {
				good_count = 0; bad_count = 0
				for (idx = 1; idx <= count; idx++) {
					if (speed_list[idx] <= 0 && timeout_list[idx] == 0) { decision_score_list[idx] = neutral_score; continue }
					if (timeout_list[idx] == 0 && speed_list[idx] >= speed_bad) good_group[++good_count] = idx
					else bad_group[++bad_count] = idx
				}
				sort_by_key(good_group, good_count); sort_by_key(bad_group, bad_count)
				assign_scores(good_group, good_count, 100, 30)
				assign_scores(bad_group, bad_count, 20, 0)
			}
			for (idx = 1; idx <= count; idx++)
				printf "%s %d %d %d %d %d %d %d %d %d\n", ip_list[idx], latency_list[idx], speed_list[idx], decision_score_list[idx], timeout_list[idx], success_list[idx], last_probe_list[idx], first_seen_list[idx], int(raw_score_list[idx] + 0.5), measure_fail_list[idx]
		}
	' "$score_file" > "$score_file.tmp" && mv "$score_file.tmp" "$score_file"
}

# 名次（1 = 排名依据最高）。与池大小无关，比"分差"更适合做赋分模式的门槛。
# 排名依据跟随 RANK_BY（raw 用第 9 列原始分，speed 用第 3 列速度），与 sc_score 的排序口径一致。
rank_of() { # host ip
	host="$1"; target_ip="$2"
	if [ "$RANK_BY" = speed ]; then
		target_value=$(num "$(sc_field "$host" "$target_ip" 3)" 0)
	else
		target_value=$(num "$(sc_field "$host" "$target_ip" 9)" 0)
	fi
	rank_value=1
	for other_ip in $(pool_get "$host"); do
		[ "$other_ip" = "$target_ip" ] && continue
		# 未测速且无超时的 IP 在赋分模式里给中性分、不参与排名，这里同样不计入名次
		other_speed=$(num "$(sc_field "$host" "$other_ip" 3)" 0)
		other_timeouts=$(num "$(sc_field "$host" "$other_ip" 5)" 0)
		[ "$other_speed" -le 0 ] && [ "$other_timeouts" -eq 0 ] && continue
		if [ "$RANK_BY" = speed ]; then
			other_value="$other_speed"
		else
			other_value=$(num "$(sc_field "$host" "$other_ip" 9)" 0)
		fi
		[ "$other_value" -gt "$target_value" ] && rank_value=$((rank_value + 1))
	done
	echo "$rank_value"
}

# 为池内每个 IP 补齐评分行，并清掉已离池的记录
sc_sync() {
	for ip in $(pool_get "$1"); do sc_add "$1" "$ip"; done
	score_file=$(sc_file "$1"); [ -f "$score_file" ] || return 0
	pool=" $(pool_get "$1") "
	awk -v pool_text="$pool" 'index(pool_text, " " $1 " ") > 0 { print }' "$score_file" > "$score_file.tmp" && mv "$score_file.tmp" "$score_file"
}

# ---- 排名：取"最差的 take_count 个"（按 metric=score|speed 升序）----
# 未测速且无超时记录的 IP 按同一批的中位数参与，避免"没测过"直接垫底被误杀；
# 有超时记录却测不出速度的地址仍按 0 垫底，不能靠中位数豁免淘汰。
pool_worst() { # host list metric take_count
	host="$1"; list="$2"; metric="$3"; take_count="$(num "$4")"
	[ -z "$list" ] && return 0
	current_ip=$(state_get "$host")
	pairs_text=""
	for ip in $list; do
		[ "$ip" = "$current_ip" ] && continue
		timeout_value=$(num "$(sc_field "$host" "$ip" 5)" 0)
		if [ "$metric" = speed ]; then
			value=$(num "$(sc_field "$host" "$ip" 3)" 0); timestamp=$(num "$(sc_field "$host" "$ip" 4)" "$NEUTRAL_SCORE")
		else
			value=$(num "$(sc_field "$host" "$ip" 4)" "$NEUTRAL_SCORE"); timestamp=$(num "$(sc_field "$host" "$ip" 3)" 0)
		fi
		pairs_text="${pairs_text}${value}:${timestamp}:${timeout_value}:$ip "
	done
	awk -v pairs_text="$pairs_text" -v take_count="$take_count" -v metric_mode="$metric" 'BEGIN{
		count = split(pairs_text, items, " ")
		if (count == 0) exit
		for (idx = 1; idx <= count; idx++) { split(items[idx], parts, ":"); values[idx] = parts[1] + 0; tie_values[idx] = parts[2] + 0; timeout_values[idx] = parts[3] + 0; ip_list[idx] = parts[4] }
		if (metric_mode == "speed") {
			measured_count = 0
			for (idx = 1; idx <= count; idx++) if (values[idx] > 0) { measured_count++; measured_values[measured_count] = values[idx] }
			if (measured_count > 0) {
				for (idx = 1; idx <= measured_count; idx++) for (inner_idx = idx + 1; inner_idx <= measured_count; inner_idx++)
					if (measured_values[inner_idx] < measured_values[idx]) { swap_value = measured_values[idx]; measured_values[idx] = measured_values[inner_idx]; measured_values[inner_idx] = swap_value }
				median = (measured_count % 2) ? measured_values[int(measured_count / 2) + 1] : (measured_values[int(measured_count / 2)] + measured_values[int(measured_count / 2) + 1]) / 2
				for (idx = 1; idx <= count; idx++) if (values[idx] <= 0 && timeout_values[idx] == 0) values[idx] = median
			}
		}
		for (idx = 1; idx <= count; idx++) for (inner_idx = idx + 1; inner_idx <= count; inner_idx++)
			if (values[inner_idx] < values[idx] || (values[inner_idx] == values[idx] && tie_values[inner_idx] < tie_values[idx])) {
				swap_value = values[idx]; values[idx] = values[inner_idx]; values[inner_idx] = swap_value
				swap_value = tie_values[idx]; tie_values[idx] = tie_values[inner_idx]; tie_values[inner_idx] = swap_value
				swap_value = ip_list[idx]; ip_list[idx] = ip_list[inner_idx]; ip_list[inner_idx] = swap_value
			}
		if (take_count > count) take_count = count
		for (idx = 1; idx <= take_count; idx++) printf "%s ", ip_list[idx]
	}'
}

# 池内参与排名的地址数 = 池大小 − 当前钉住的地址（若在池内）。
# pool_worst 内部总是跳过当前地址，take_count 应按这个数量取一半，而不是含 current_ip 的池大小。
pool_cand_count() { # host
	pool_list=$(pool_get "$1"); candidate_count=$(wcount "$pool_list"); current_state=$(state_get "$1")
	if [ -n "$current_state" ]; then
		case " $pool_list " in *" $current_state "*) candidate_count=$((candidate_count - 1)) ;; esac
	fi
	echo "$candidate_count"
}

# 池顺序 = 优先级：当前钉住的排第一，其余按评分降序（同分延迟低者在前）
pool_reorder() {
	host="$1"; list=$(pool_get "$host"); [ -z "$list" ] && return 0
	current_ip=$(state_get "$host")
	pairs_text=""
	for ip in $list; do
		[ "$ip" = "$current_ip" ] && continue
		pairs_text="${pairs_text}$(num "$(sc_field "$host" "$ip" 4)" "$NEUTRAL_SCORE"):$(num "$(sc_field "$host" "$ip" 2)" 9999):$ip "
	done
	updated_list=$(awk -v pairs_text="$pairs_text" -v current_ip="$current_ip" 'BEGIN{
		count = split(pairs_text, items, " ")
		for (idx = 1; idx <= count; idx++) { split(items[idx], parts, ":"); score_list[idx] = parts[1] + 0; latency_list[idx] = parts[2] + 0; ip_list[idx] = parts[3] }
		for (idx = 1; idx <= count; idx++) for (inner_idx = idx + 1; inner_idx <= count; inner_idx++)
			if (score_list[inner_idx] > score_list[idx] || (score_list[inner_idx] == score_list[idx] && latency_list[inner_idx] < latency_list[idx])) {
				swap_value = score_list[idx]; score_list[idx] = score_list[inner_idx]; score_list[inner_idx] = swap_value
				swap_value = latency_list[idx]; latency_list[idx] = latency_list[inner_idx]; latency_list[inner_idx] = swap_value
				swap_value = ip_list[idx]; ip_list[idx] = ip_list[inner_idx]; ip_list[inner_idx] = swap_value
			}
		joined = current_ip
		for (idx = 1; idx <= count; idx++) joined = (joined == "" ? ip_list[idx] : joined " " ip_list[idx])
		print joined
	}')
	[ "$updated_list" = "$list" ] || pool_set "$host" "$updated_list"
}

# ---- 池策略 ----

# 统一淘汰入口：从池里删掉给定地址，同时删评分行（重进池时按中性分重新开始）
pool_drop_set() { # host "ip ip ..."
	[ -z "$2" ] && return 0
	list=$(pool_get "$1")
	updated_list=$(list_minus "$list" "$2")
	[ "$updated_list" = "$list" ] && return 0
	say "pool drop $1: $2"
	pool_set "$1" "$updated_list"
	for ip in $2; do sc_del "$1" "$ip"; done
	hosts_dirty=1
}

pool_expand() { # host [已拿到的 DoH 结果] [no_query]
	host="$1"; list=$(pool_get "$host"); current_ip=$(state_get "$host")
	ips="$2"
	no_query="${3:-0}"
	# 没带结果时自己问：池 ≤ POOL_MULTI_MAX 问两个源（随机顺序），否则只问腾讯。
	# 两个源返回完全一样的 IP 且池 > DUP_RETRY_POOL_MIN 时，向先请求的源再要一次。
	# no_query=1 表示调用方已经问过 DoH（哪怕结果为空也不再重复请求）。
	if [ -z "$ips" ] && [ "$no_query" != 1 ]; then
		pool_count=$(wcount "$list")
		first_source=""; first_answer=""; second_answer=""; query_index=0
		for doh_source in $(doh_sources "$pool_count"); do
			doh_answer="$(doh_query "$doh_source" "$host")"
			query_index=$((query_index + 1))
			if [ "$query_index" = 1 ]; then
				first_source="$doh_source"; first_answer="$doh_answer"
			else
				second_answer="$doh_answer"
			fi
			[ -n "$doh_answer" ] && ips="${ips:+$ips }$doh_answer"
		done
		if [ -n "$second_answer" ] && [ "$pool_count" -gt "$DUP_RETRY_POOL_MIN" ] \
			&& same_ips "$first_answer" "$second_answer"; then
			doh_answer="$(doh_query "$first_source" "$host")"
			[ -n "$doh_answer" ] && ips="${ips:+$ips }$doh_answer"
		fi
	fi
	[ -z "$ips" ] && return 0
	grow_limit="$POOL_GROW"
	if [ "$CHURN_ENABLED" = 1 ] && [ "$(churn_mode_get "$host")" = high ]; then
		grow_limit=$((POOL_GROW * CHURN_HIGH_GROW_MULT))
	fi
	[ "$grow_limit" -lt 1 ] && grow_limit=1
	additions=""; count=0
	for ip in $ips; do
		[ "$count" -ge "$grow_limit" ] && break
		[ "$ip" = "$current_ip" ] && continue
		case " $list " in *" $ip "*) continue ;; esac
		case " $additions " in *" $ip "*) continue ;; esac
		# 硬上限 16：扩张不越界。超过 16 只可能来自配置播种
		[ $(( $(wcount "$list") + $(wcount "$additions") )) -ge "$POOL_MAX" ] && break
		additions="${additions:+$additions }$ip"; count=$((count + 1))
	done
	[ -z "$additions" ] && return 0
	say "pool expand $host +$additions"
	pool_set "$host" "$(echo $list $additions)"
	for ip in $additions; do sc_add "$host" "$ip"; done
	hosts_dirty=1
	log "pool expand $host +$additions -> $(wcount "$(pool_get "$host")")"
}

pool_shrink() { # 稳定轮 −1，下限 POOL_MIN
	host="$1"; list=$(pool_get "$host")
	count=$(wcount "$list"); [ "$count" -le "$POOL_MIN" ] && return 0
	worst_ip=$(echo $(pool_worst "$host" "$list" score 1))
	[ -z "$worst_ip" ] && return 0
	pool_drop_set "$host" "$worst_ip"
	log "pool shrink $host -$worst_ip -> $(wcount "$(pool_get "$host")")"
}

# 把一个新探到可用的地址加入池（用于全池不可达时 DoH 探到的地址）。
# 池满时先淘汰评分最差的一个旧地址腾位，保证池不超过 POOL_MAX 且新钉住地址在池内。
pool_add_pinned_ip() { # host ip
	pin_host="$1"; pin_ip="$2"; pool_list=$(pool_get "$pin_host")
	case " $pool_list " in *" $pin_ip "*) return 0 ;; esac
	pool_count=$(wcount "$pool_list")
	if [ "$pool_count" -ge "$POOL_MAX" ]; then
		drop_ip=$(echo $(pool_worst "$pin_host" "$pool_list" score 1))
		[ -z "$drop_ip" ] && drop_ip=$(printf '%s\n' $pool_list | tail -n 1)
		[ -n "$drop_ip" ] && pool_drop_set "$pin_host" "$drop_ip"
		pool_list=$(pool_get "$pin_host")
	fi
	say "pool add pinned $pin_host +$pin_ip"
	pool_set "$pin_host" "${pool_list:+$pool_list }$pin_ip"
	sc_add "$pin_host" "$pin_ip"
}

# 规则 1（每 SCORE_EVERY 轮）：仅当池数量超过池上限的 80% 时，淘汰
# 「有超时记录 且 速度排名后 50%」的 IP，其余全留
pool_prune_rule1() {
	host="$1"; list=$(pool_get "$host"); count=$(wcount "$list")
	[ "$count" -le 1 ] && return 0
	prune_pct=$(num "$PRUNE_OVER_PCT" 80)
	[ $(( count * 100 )) -gt $(( POOL_MAX * prune_pct )) ] || return 0
	max_drop_count=$(( count - POOL_MIN )); [ "$max_drop_count" -le 0 ] && return 0
	slow_ips=$(pool_worst "$host" "$list" speed $(( $(pool_cand_count "$host") / 2 )))
	drop_ips=""
	for ip in $slow_ips; do
		[ "$(num "$(sc_field "$host" "$ip" 5)" 0)" -gt 0 ] || continue
		[ "$(wcount "$drop_ips")" -ge "$max_drop_count" ] && break
		drop_ips="${drop_ips:+$drop_ips }$ip"
	done
	[ -z "$drop_ips" ] && return 0
	pool_drop_set "$host" "$drop_ips"
	log "prune(rule1) $host dropped [$drop_ips] (timeout & bottom-half speed) -> $(wcount "$(pool_get "$host")")"
}

# 规则 2（池 > POOL_MAX）：按评分末尾淘汰一半；若无超时记录的占多数，
# 则只淘汰全部有超时记录的，并按 OVERFLOW_SHRINK 再补掉几个末尾
pool_prune_overflow() {
	host="$1"; list=$(pool_get "$host"); count=$(wcount "$list")
	[ "$count" -le "$POOL_MAX" ] && return 0
	max_drop_count=$(( count - POOL_MIN )); [ "$max_drop_count" -le 0 ] && return 0
	timeout_count=0
	for ip in $list; do
		[ "$(num "$(sc_field "$host" "$ip" 5)" 0)" -gt 0 ] && timeout_count=$((timeout_count + 1))
	done
	timeout_ips=""; overflow_ips=""
	# 第一支同样跳过当前钉住的地址，否则 current_ip 会被删出池、state 悬空
	current_state_ip=$(state_get "$host")
	if [ $(( timeout_count * 2 )) -lt "$count" ]; then
		for ip in $list; do
			[ "$ip" = "$current_state_ip" ] && continue
			[ "$(num "$(sc_field "$host" "$ip" 5)" 0)" -gt 0 ] && timeout_ips="${timeout_ips:+$timeout_ips }$ip"
		done
		overflow_ips=$(echo $(pool_worst "$host" "$(list_minus "$list" "$timeout_ips")" score "$OVERFLOW_SHRINK"))
	else
		timeout_ips=$(pool_worst "$host" "$list" score $(( $(pool_cand_count "$host") / 2 )))
	fi
	drop_ips=""
	for ip in $timeout_ips $overflow_ips; do
		[ -z "$ip" ] && continue
		[ "$(wcount "$drop_ips")" -ge "$max_drop_count" ] && break
		case " $drop_ips " in *" $ip "*) continue ;; esac
		drop_ips="${drop_ips:+$drop_ips }$ip"
	done
	[ -z "$drop_ips" ] && return 0
	pool_drop_set "$host" "$drop_ips"
	log "prune(overflow) $host n=$count to=$timeout_count dropped [$drop_ips] -> $(wcount "$(pool_get "$host")")"
}

# ---- 节拍：每域名独立的间隔（1 min/次步进，60–300 s）----

iv_get() {
	value=$(cat "$IVDIR/$1" 2>/dev/null)
	echo "$(num "$value" "$IV_INIT")"
}

iv_step() { # host stable|switch|fail
	interval=$(iv_get "$1")
	case "$2" in
		stable) interval=$((interval + IV_STEP)); [ "$interval" -gt "$IV_MAX" ] && interval=$IV_MAX ;;
		switch) interval=$((interval - IV_STEP)); [ "$interval" -lt "$IV_MIN" ] && interval=$IV_MIN ;;
		fail)   interval=$IV_MIN ;;
	esac
	mkdir -p "$IVDIR" 2>/dev/null
	echo "$interval" > "$IVDIR/$1"
	interval_now=$interval
}

# 抖动 ±15%：精确节拍 + 同一 SNI + 同一 TLS 指纹比流量本身更像自动化
sched_next() {
	interval=$(iv_get "$1")
	jitter=$(rnd -15 15 2>/dev/null) || jitter=0
	gap=$(( interval + interval * jitter / 100 ))
	[ "$gap" -lt "$IV_MIN" ] && gap=$IV_MIN
	say "next $1 in ${gap}s"
	mkdir -p "$SCHEDDIR" 2>/dev/null
	echo $(( NOW + gap )) > "$SCHEDDIR/$1"
}

sched_due() { # 0 = 到期该探
	timestamp=$(cat "$SCHEDDIR/$1" 2>/dev/null)
	case "$timestamp" in ''|*[!0-9]*) return 0 ;; esac
	[ "$NOW" -lt "$timestamp" ] && return 1
	return 0
}

# 1 小时窗口内的切换次数（面板看的"抖不抖"）
vol_get() {
	change_count=0; window_start=0
	[ -f "$VOLDIR/$1" ] && read -r change_count window_start < "$VOLDIR/$1" 2>/dev/null
	change_count=$(num "$change_count" 0); window_start=$(num "$window_start" 0)
	[ $(( NOW - window_start )) -gt 3600 ] && { echo 0; return; }
	echo "$change_count"
}

# 窗口起点固定在窗口内第一次切换的时刻；不能每次切换都把起点推到 NOW，
# 否则只要切换间隔小于 1 小时，计数就永远不会过期（变成"历史累计"而不是"最近 1 小时"）
vol_bump() {
	host="$1"
	change_count=0; window_start=0
	[ -f "$VOLDIR/$host" ] && read -r change_count window_start < "$VOLDIR/$host" 2>/dev/null
	change_count=$(num "$change_count" 0); window_start=$(num "$window_start" 0)
	if [ "$window_start" -eq 0 ] || [ $(( NOW - window_start )) -gt 3600 ]; then
		change_count=0
		window_start="$NOW"
	fi
	change_count=$((change_count + 1))
	mkdir -p "$VOLDIR" 2>/dev/null || return 0
	printf '%s %s\n' "$change_count" "$window_start" > "$VOLDIR/$host" 2>/dev/null || true
}

# ---- 域名变动分（tmpfs）：C ∈ [0,100]，指数衰减 + 分档滞回 + 最短驻留 ----
# 文件格式：score updated_at first_seen churn_mode pending_mode pending_count
#   churn_mode ∈ low | neutral | high；未知/新域名从中性起步（行为 = 原现状）
#   仅记录外部强制变动（故障后换到替代、池全不可达按连续轮数）；首次钉住与主动择优不计入

churn_path() { echo "$CHURNDIR/$1"; }

churn_score_now() { # host → 衰减到 NOW 的分数（0–100，一位小数）
	host="$1"; churn_file=$(churn_path "$host")
	if [ ! -f "$churn_file" ]; then echo 0; return 0; fi
	awk -v now="$NOW" -v half_life_seconds="$CHURN_HALF_LIFE" '
		NR == 1 { score_value = $1 + 0; updated_at = $2 + 0 }
		END {
			if (half_life_seconds <= 0) half_life_seconds = 1
			elapsed_seconds = now - updated_at
			if (elapsed_seconds < 0) elapsed_seconds = 0
			decayed_score = score_value * exp(-elapsed_seconds * log(2) / half_life_seconds)
			printf "%.1f\n", decayed_score
		}
	' "$churn_file" 2>/dev/null
}

churn_mode_get() { # host → low|neutral|high
	host="$1"; churn_file=$(churn_path "$host")
	if [ ! -f "$churn_file" ]; then echo neutral; return 0; fi
	churn_mode_value=""
	read -r saved_score saved_updated saved_first churn_mode_value saved_pending saved_count < "$churn_file" 2>/dev/null || true
	case "$churn_mode_value" in
		low|neutral|high) echo "$churn_mode_value" ;;
		*) echo neutral ;;
	esac
}

churn_event() { # host switch|unreach_first|unreach_next
	[ "$CHURN_ENABLED" = 1 ] || return 0
	host="$1"; event_type="$2"
	case "$event_type" in
		switch)        event_weight="$CHURN_WEIGHT_SWITCH" ;;
		unreach_first) event_weight="$CHURN_WEIGHT_UNREACH_1" ;;
		unreach_next)  event_weight="$CHURN_WEIGHT_UNREACH_2" ;;
		*) return 0 ;;
	esac
	churn_file=$(churn_path "$host")
	mkdir -p "$CHURNDIR" 2>/dev/null
	if [ ! -f "$churn_file" ]; then
		printf '0 %s %s neutral neutral 0\n' "$NOW" "$NOW" > "$churn_file"
	fi
	awk -v now="$NOW" -v half_life_seconds="$CHURN_HALF_LIFE" -v event_weight="$event_weight" '
		NR == 1 {
			score_value = $1 + 0; updated_at = $2 + 0; first_seen = $3 + 0
			churn_mode = $4; pending_mode = $5; pending_count = $6 + 0
		}
		END {
			if (half_life_seconds <= 0) half_life_seconds = 1
			elapsed_seconds = now - updated_at
			if (elapsed_seconds < 0) elapsed_seconds = 0
			decayed_score = score_value * exp(-elapsed_seconds * log(2) / half_life_seconds)
			next_score = decayed_score + event_weight
			if (next_score > 100) next_score = 100
			if (next_score < 0) next_score = 0
			printf "%.2f %s %s %s %s %s\n", next_score, now, first_seen, churn_mode, pending_mode, pending_count
		}
	' "$churn_file" > "$churn_file.tmp" && mv "$churn_file.tmp" "$churn_file"
	log "churn $host: $event_type +$event_weight -> $(churn_score_now "$host") mode=$(churn_mode_get "$host")"
}

churn_update() { # host → 每轮衰减并判档（滞回 + 驻留），输出当前档位
	host="$1"
	if [ "$CHURN_ENABLED" != 1 ]; then echo neutral; return 0; fi
	mkdir -p "$CHURNDIR" 2>/dev/null
	churn_file=$(churn_path "$host")
	if [ ! -f "$churn_file" ]; then
		printf '0 %s %s neutral neutral 0\n' "$NOW" "$NOW" > "$churn_file"
	fi
	previous_mode=$(churn_mode_get "$host")
	awk -v now="$NOW" -v half_life_seconds="$CHURN_HALF_LIFE" \
		-v high_enter="$CHURN_HIGH_ENTER" -v high_exit="$CHURN_HIGH_EXIT" \
		-v low_enter="$CHURN_LOW_ENTER" -v low_exit="$CHURN_LOW_EXIT" \
		-v dwell_rounds="$CHURN_DWELL_ROUNDS" -v low_min_age="$CHURN_LOW_MIN_AGE" '
		NR == 1 {
			score_value = $1 + 0; updated_at = $2 + 0; first_seen = $3 + 0
			churn_mode = $4; pending_mode = $5; pending_count = $6 + 0
		}
		END {
			if (churn_mode == "") churn_mode = "neutral"
			if (pending_mode == "") pending_mode = churn_mode
			if (half_life_seconds <= 0) half_life_seconds = 1
			if (dwell_rounds < 1) dwell_rounds = 1
			elapsed_seconds = now - updated_at
			if (elapsed_seconds < 0) elapsed_seconds = 0
			score_value = score_value * exp(-elapsed_seconds * log(2) / half_life_seconds)
			if (score_value > 100) score_value = 100
			if (score_value < 0) score_value = 0
			age_seconds = now - first_seen
			if (churn_mode == "high") {
				if (score_value < high_exit) target_mode = "neutral"
				else target_mode = "high"
			} else if (churn_mode == "low") {
				if (score_value >= high_enter) target_mode = "high"
				else if (score_value > low_exit) target_mode = "neutral"
				else target_mode = "low"
			} else {
				if (score_value >= high_enter) target_mode = "high"
				else if (score_value < low_enter && age_seconds >= low_min_age) target_mode = "low"
				else target_mode = "neutral"
			}
			if (target_mode == churn_mode) {
				pending_mode = churn_mode
				pending_count = 0
			} else {
				if (pending_mode == target_mode) pending_count = pending_count + 1
				else {
					pending_mode = target_mode
					pending_count = 1
				}
				if (pending_count >= dwell_rounds) {
					churn_mode = target_mode
					pending_mode = churn_mode
					pending_count = 0
				}
			}
			printf "%.2f %s %s %s %s %s\n", score_value, now, first_seen, churn_mode, pending_mode, pending_count
		}
	' "$churn_file" > "$churn_file.tmp" && mv "$churn_file.tmp" "$churn_file" || { echo "$previous_mode"; return 0; }
	new_mode=$(churn_mode_get "$host")
	if [ "$previous_mode" != "$new_mode" ]; then
		log "churn $host: mode $previous_mode -> $new_mode (score $(churn_score_now "$host"))"
	fi
	echo "$new_mode"
}

# ---- 探测 ----

probe_cooldown() { # ip
	cooldown_ip="$1"
	case " $ROUND_PROBE_SEEN " in
		*" $cooldown_ip "*) return 0 ;;
	esac
	batch_limit=$(num "$PROBE_BATCH" 3)
	[ "$batch_limit" -lt 1 ] && batch_limit=1
	if [ "$ROUND_PROBE_COUNT" -ge "$batch_limit" ] \
		&& [ $(( ROUND_PROBE_COUNT % batch_limit )) -eq 0 ]; then
		cool_low=$(num "$PROBE_COOLDOWN_MIN" 3)
		cool_high=$(num "$PROBE_COOLDOWN_MAX" 7)
		[ "$cool_high" -lt "$cool_low" ] && cool_high="$cool_low"
		cool_seconds=$(rnd "$cool_low" "$cool_high" 2>/dev/null) || cool_seconds=""
		case "$cool_seconds" in
			''|*[!0-9]*) cool_seconds=$(( (cool_low + cool_high) / 2 )) ;;
		esac
		if [ "$cool_seconds" -gt 0 ]; then
			log "probe cooldown ${cool_seconds}s after $ROUND_PROBE_COUNT ip"
			say "probe cooldown ${cool_seconds}s"
			sleep "$cool_seconds"
		fi
	fi
	ROUND_PROBE_SEEN="${ROUND_PROBE_SEEN:+$ROUND_PROBE_SEEN }$cooldown_ip"
	ROUND_PROBE_COUNT=$(( ROUND_PROBE_COUNT + 1 ))
}

# probe_once: 单地址可达性探测（不做冷却记账；冷却由父进程在派发并发批次前统一走 probe_cooldown）。
# host url ip → 0 通 / 1 不通；成功时全局 probe_ms = TLS 建连耗时（ms）
probe_once() {
	if [ -n "$FAKE" ]; then
		set -- "$1" "$2" "$3" $(awk -v host="$1" -v ip="$3" '$1 == host && $2 == ip { print $3, $4, $5; exit }' "$FAKE" 2>/dev/null)
		probe_ms=$(num "$4" 0)
		[ "$(num "$6" 0)" = 1 ]
		return
	fi
	# 必须发完整 HTTPS：只测 TCP 会被透明代理骗过（time_connect 恒 0.5 ms，见 reference/edge-dns.md §8.4）
	timeout_count=$(num "$(sc_field "$1" "$3" 5)" 0)
	if [ "$timeout_count" -gt 0 ]; then
		# 评分表里已有超时记录的地址：跳过 HEAD，只做 GET 前 1 KB。只看 curl 返回码——
		# 任何 HTTP 响应都算通（rc=0 即可达），rc!=0 才算失败。
		curl_output=$(curl -sS -o /dev/null --connect-timeout 4 --max-time "$PROBE_TIMEOUT" \
			--range 0-1023 -w '%{time_appconnect} %{time_total}' --resolve "$1:443:$3" "$2" 2>/dev/null) || return 1
	else
		# 新地址 / 无超时记录：维持先 HEAD（几百字节响应头）、失败再 GET 前 1 KB；只判可达性，不看状态码
		curl_output=$(curl -sS -I -o /dev/null --connect-timeout 4 --max-time "$PROBE_TIMEOUT" \
			-w '%{time_appconnect} %{time_total}' --resolve "$1:443:$3" "$2" 2>/dev/null) || \
		curl_output=$(curl -sS -o /dev/null --connect-timeout 4 --max-time "$PROBE_TIMEOUT" \
			--range 0-1023 -w '%{time_appconnect} %{time_total}' --resolve "$1:443:$3" "$2" 2>/dev/null) || return 1
	fi
	set -- $curl_output
	probe_ms=$(awk -v appconnect_seconds="${1:-0}" -v total_seconds="${2:-0}" 'BEGIN{ if (appconnect_seconds + 0 > 0) printf "%d", appconnect_seconds * 1000; else printf "%d", total_seconds * 1000 }')
	return 0
}

probe() { # host url ip → 0 通 / 1 不通；成功时 probe_ms = TLS 建连耗时（ms）
	probe_cooldown "$3"
	probe_once "$1" "$2" "$3"
}

# probe_batch_run: 并发探测一批候选（仅可达性），结果逐行输出 "ip reachable probe_ms"。
# $1 host $2 url $3 空格分隔 IP 列表；本批并发数由调用方按池大小定好，父进程已统一走过冷却记账。
# 子进程只把结果写进本批临时目录；批内后台子进程 pid 记入 PROBE_BATCH_PIDS，父进程逐个
# wait 回收后从列表移除，按池顺序读取结果，结束即清理临时文件；中断时由 trap 兜底 kill 残留子进程。
probe_batch_run() {
	batch_host="$1"; batch_url="$2"; batch_ip_list="$3"
	batch_ip_count=$(wcount "$batch_ip_list")
	[ "$batch_ip_count" -eq 0 ] && return 0
	result_dir="$RUN/probe-batch.$$"
	mkdir -p "$result_dir" 2>/dev/null || return 1
	PROBE_BATCH_PIDS=""
	batch_index=0
	for batch_ip in $batch_ip_list; do
		batch_index=$((batch_index + 1))
		(
			if probe_once "$batch_host" "$batch_url" "$batch_ip"; then
				printf '%s 0 %s\n' "$batch_ip" "${probe_ms:-0}" > "$result_dir/$batch_index"
			else
				printf '%s 1 0\n' "$batch_ip" > "$result_dir/$batch_index"
			fi
		) &
		PROBE_BATCH_PIDS="${PROBE_BATCH_PIDS:+$PROBE_BATCH_PIDS }$!"
	done
	while [ -n "$PROBE_BATCH_PIDS" ]; do
		batch_reap_pid=$(printf '%s' "$PROBE_BATCH_PIDS" | awk '{print $1}')
		wait "$batch_reap_pid"
		PROBE_BATCH_PIDS=$(printf '%s' "$PROBE_BATCH_PIDS" | awk -v done_pid="$batch_reap_pid" '{ for (pid_index=1; pid_index<=NF; pid_index++) { field_value = $pid_index; if (field_value != done_pid) printf "%s ", field_value } print "" }')
	done
	result_index=1
	for result_ip in $batch_ip_list; do
		if [ -f "$result_dir/$result_index" ]; then
			cat "$result_dir/$result_index"
		else
			printf '%s 1 0\n' "$result_ip"
		fi
		result_index=$((result_index + 1))
	done
	rm -rf "$result_dir" 2>/dev/null
}

measure() { # host url ip → 0/1；成功时 measure_latency_ms（ms）、measure_speed_kbps（KB/s，按有效传输段折算）
	if [ -n "$FAKE" ]; then
		# 桩行：host ip lat spd ok [meas_ok]；第 6 列可单独控制测速成败（缺省同 ok）
		set -- "$1" "$2" "$3" $(awk -v host="$1" -v ip="$3" '$1 == host && $2 == ip { print $3, $4, $5, $6; exit }' "$FAKE" 2>/dev/null)
		measure_latency_ms=$(num "$4" 0); measure_speed_kbps=$(num "$5" 0)
		measure_ok="${7:-}"
		[ -z "$measure_ok" ] && measure_ok="$6"
		[ "$(num "$measure_ok" 0)" = 1 ]
		return
	fi
	curl_output=$(curl -sS -o /dev/null --connect-timeout 4 --max-time "$MEASURE_TIMEOUT" \
		--range "0-$((MEASURE_BYTES - 1))" \
		-w '%{time_appconnect} %{time_total} %{size_download}' \
		--resolve "$1:443:$3" "$2" 2>/dev/null) || return 1
	set -- $curl_output
	measure_latency_ms=$(awk -v appconnect_seconds="${1:-0}" -v total_seconds="${2:-0}" 'BEGIN{ if (appconnect_seconds + 0 > 0) printf "%d", appconnect_seconds * 1000; else printf "%d", total_seconds * 1000 }')
	# 吞吐只算"握手之后"的那段：total - appconnect。小于 512 B 的响应不足以谈速度
	measure_speed_kbps=$(awk -v appconnect_seconds="${1:-0}" -v total_seconds="${2:-0}" -v download_bytes="${3:-0}" 'BEGIN{
		transfer_seconds = total_seconds - appconnect_seconds; if (transfer_seconds < 0.05) transfer_seconds = 0.05
		if (download_bytes + 0 < 512) { print 0; exit }
		printf "%d", download_bytes / transfer_seconds / 1024
	}')
	return 0
}

doh_query() { # $1 源（tencent|aliyun） $2 域名 → 输出该 DoH 给出的 A 记录（每行一个）
	# 两家应答格式略有差异：doh.pub 的 Question 是数组、alidns 是对象，但 Answer 里
	# 都是 {"name":...,"type":1,"data":"IP"}，只抓 data 为 IPv4 的项即可。
	# alidns 必须用 /resolve（JSON 接口）；/dns-query 只收 wireformat，会报
	# "no 'dns' query parameter found"。
	if [ -n "$DOH_FAKE" ] && [ -f "$DOH_FAKE" ]; then
		counter_file="$DOH_FAKE.cnt.$1.$2"
		query_count=$(num "$(cat "$counter_file" 2>/dev/null)" 0); query_count=$((query_count + 1))
		echo "$query_count" > "$counter_file" 2>/dev/null
		awk -v source="$1" -v host="$2" -v query_number="$query_count" '
			$1 == source && $2 == host {
				matched_count++
				if (matched_count == query_number) { for (idx = 3; idx <= NF; idx++) print $idx; exit }
			}
		' "$DOH_FAKE" 2>/dev/null
		return 0
	fi
	[ "$DISCOVER_OFF" = 1 ] && return 0
	case "$1" in
		aliyun) doh_url="$DOH_ALIYUN?name=$2&type=A" ;;
		*)      doh_url="$DOH?name=$2&type=A" ;;
	esac
	curl -sS --max-time 6 -H 'accept: application/dns-json' "$doh_url" 2>/dev/null \
		| grep -oE '"data":"[0-9]{1,3}(\.[0-9]{1,3}){3}"' \
		| sed 's/.*"data":"//; s/"$//'
}

discover() { # host → 腾讯 DoH 给出的 A 记录（不同解析器视角可能给出不同边缘；兼容单源调用）
	doh_query tencent "$1"
}

doh_pair_order() {
	# 两个 DoH 源的随机请求顺序（先腾讯还是先阿里）。
	# 随机数来自 rnd（/dev/urandom）；拿不到熵时回落固定顺序（先腾讯），不退回伪随机。
	random_pick=$(rnd 0 1 2>/dev/null) || random_pick=""
	case "$random_pick" in
		1) echo "aliyun tencent" ;;
		*) echo "tencent aliyun" ;;
	esac
}

doh_random_source() {
	# 每次请求独立真随机选源（/dev/urandom）；拿不到熵时回落腾讯，不退回伪随机序列
	random_source_pick=$(rnd 0 1 2>/dev/null) || random_source_pick=""
	case "$random_source_pick" in
		1) echo aliyun ;;
		*) echo tencent ;;
	esac
}

doh_other_source() {
	case "$1" in
		aliyun) echo tencent ;;
		*) echo aliyun ;;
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
	first_set="$(printf '%s\n' $1 | sort -u | tr '\n' ' ')"
	second_set="$(printf '%s\n' $2 | sort -u | tr '\n' ' ')"
	[ "$first_set" = "$second_set" ]
}

# 全池不可达：持续向随机 DoH 服务器请求，直到探到一个可用 IP，或本轮新探测的
# 池外 IP 数达到池大小的 DOH_BUDGET_PCT%（默认 60%，按 doh_probed_count*100 < pool*pct 判定）为止。
# 新探测且不通的 IP 直接丢弃，不进入池。结果写全局 found_ip，doh_probed_count 为本轮新探测（已尝试）的池外 IP 数。
doh_probe_until_available() { # host probe_url pool_size
	search_host="$1"; search_url="$2"; search_pool_size="$3"
	budget_pct=$(num "$DOH_BUDGET_PCT" 60)
	no_new_limit=$(num "$DOH_NO_NEW_LIMIT" 3)
	[ "$no_new_limit" -lt 1 ] && no_new_limit=1
	doh_probed_count=0
	no_new_count=0
	found_ip=""
	pool_list=$(pool_get "$search_host")
	source_name=$(doh_random_source)
	while [ -z "$found_ip" ] \
		&& [ $(( doh_probed_count * 100 )) -lt $(( search_pool_size * budget_pct )) ]; do
		answer_list=$(doh_query "$source_name" "$search_host")
		new_in_answer=0
		for candidate_ip in $answer_list; do
			[ $(( doh_probed_count * 100 )) -lt $(( search_pool_size * budget_pct )) ] || break
			[ "$candidate_ip" = "$current_ip" ] && continue
			case " $pool_list " in *" $candidate_ip "*) continue ;; esac
			case " $tried_ips " in *" $candidate_ip "*) continue ;; esac
			tried_ips="${tried_ips:+$tried_ips }$candidate_ip"
			new_in_answer=1
			doh_probed_count=$(( doh_probed_count + 1 ))
			probed_count=$(( probed_count + 1 ))
			if probe "$search_host" "$search_url" "$candidate_ip" \
				&& probe "$search_host" "$search_url" "$candidate_ip"; then
				found_ip="$candidate_ip"
				break
			fi
			# 新探测且不通：直接丢弃，绝不进池
		done
		[ -n "$found_ip" ] && break
		if [ "$new_in_answer" = 1 ]; then
			no_new_count=0
			source_name=$(doh_random_source)
		else
			no_new_count=$(( no_new_count + 1 ))
			[ "$no_new_count" -ge "$no_new_limit" ] && break
			source_name=$(doh_other_source "$source_name")
		fi
	done
	[ -n "$found_ip" ] && log "$search_host: doh found $found_ip (new ip probed $doh_probed_count, pool $search_pool_size)"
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

# 某域名本次应写进 hosts 的地址（一行一个）：当前钉住地址排最前，其后是池内
# 最近 MULTI_A_MAX_AGE 秒内有过成功探测/测速记录的候选（按池内优先级顺序）。
# 从未成功、只有超时记录或测点过期的地址不下发，客户端轮转/回退时不会拿到坏 IP。
hosts_ips_for() { # host current_ip
	host="$1"; current_ip="$2"
	echo "$current_ip"
	pool_ips=$(pool_get "$host")
	[ -z "$pool_ips" ] && return 0
	age_limit=$(num "$MULTI_A_MAX_AGE" 3600)
	score_file=$(sc_file "$host")
	[ -f "$score_file" ] || return 0
	awk -v now="$NOW" -v max_age="$age_limit" -v current_ip="$current_ip" -v pool_ips="$pool_ips" '
		{
			last_probe_value = $7 + 0
			if (last_probe_value > 0 && (max_age <= 0 || now - last_probe_value <= max_age)) recent[$1] = 1
		}
		END {
			count = split(pool_ips, items, " ")
			for (idx = 1; idx <= count; idx++) {
				ip = items[idx]
				if (ip == "" || ip == current_ip) continue
				if (ip in recent) print ip
			}
		}
	' "$score_file" 2>/dev/null
}

# 已钉住的域名：当前钉住地址 + 近期验证过的池内候选，逐行写成同域名多 A（客户端侧池）。
# state 仍记录当前主用 IP，供探测、评分与面板使用。
hosts_lines() {
	while read -r host ip; do
		[ -z "$host" ] && continue
		for each_ip in $(hosts_ips_for "$host" "$ip"); do echo "$each_ip $host"; done
	done < "$STATE"
}

rebuild_hosts() {
	say "rebuild hosts"
	hosts_candidate_file="/tmp/edge-dns.hosts.new.$$"
	{
		echo "# managed by /usr/libexec/edge-dns.sh (multi-A); do not edit"
		hosts_lines
	} > "$hosts_candidate_file" || { rm -f "$hosts_candidate_file"; return 1; }
	if [ -f "$HOSTS" ] && awk 'NR == FNR { old[++old_count] = $0; next } { new[++new_count] = $0 } END { if (old_count != new_count) exit 1; for (i = 1; i <= old_count; i++) if (old[i] != new[i]) exit 1; exit 0 }' "$HOSTS" "$hosts_candidate_file" 2>/dev/null; then
		rm -f "$hosts_candidate_file"
		return 0
	fi
	cp "$hosts_candidate_file" "$HOSTS.tmp" && mv "$HOSTS.tmp" "$HOSTS" || { rm -f "$hosts_candidate_file"; return 1; }
	rm -f "$hosts_candidate_file"
	mkdir -p "${HOSTS_SYNC_STAMP%/*}" 2>/dev/null
	date +%s > "$HOSTS_SYNC_STAMP" 2>/dev/null

	[ "$NO_RELOAD" = 1 ] && return 0
	index=0; stable_rounds=0
	while [ "$index" -lt 3 ]; do
		reload_dns
		sleep 1
		stable_rounds=1
		while read -r host ip; do
			[ -z "$host" ] && continue
			lookup_output=$(nslookup "$host" 127.0.0.1 2>/dev/null)
			for each_ip in $(hosts_ips_for "$host" "$ip"); do
				case "$lookup_output" in *"$each_ip"*) ;; *) stable_rounds=0 ;; esac
			done
		done < "$STATE"
		[ "$stable_rounds" = 1 ] && break
		index=$((index + 1))
	done
	# 新加的域名可能被 dnsmasq 旧缓存压住，HUP 改不动；兜底重启一次
	if [ "$stable_rounds" != 1 ]; then
		/etc/init.d/dnsmasq restart >/dev/null 2>&1
		sleep 2
		log "dnsmasq restart fallback (HUP did not apply)"
	fi
}

# ---- 状态输出 ----

status_emit() { # host status ip fail_rounds probed_count
	current_score=0
	[ -n "${3:-}" ] && current_score=$(num "$(sc_field "$1" "$3" 4)" 0)
	if [ "$CHURN_ENABLED" = 1 ]; then
		churn_mode_value=$(churn_mode_get "$1")
		churn_score_value=$(churn_score_now "$1")
	else
		churn_mode_value=neutral
		churn_score_value=0
	fi
	status_line=$(printf '{"h":"%s","st":"%s","ip":"%s","n":%s,"c":%s,"sc":%s,"iv":%s,"po":%s,"v":%s,"ts":%s,"ch":"%s","cv":%s}' \
		"$1" "$2" "${3:-}" "$(num "${4:-0}")" "$(num "${5:-0}")" "$current_score" \
		"$(iv_get "$1")" "$(wcount "$(pool_get "$1")")" "$(vol_get "$1")" "$NOW" \
		"$churn_mode_value" "$churn_score_value")
	echo "$status_line" >> "$STATUS.tmp"
	mkdir -p "$STDIR" 2>/dev/null
	echo "$status_line" > "$STDIR/$1"
	say "status $1 $2 ${3:-} sc=$current_score iv=$(iv_get "$1") po=$(wcount "$(pool_get "$1")") ch=$churn_mode_value"
}

status_replay() { # 本轮没探到的域名：原样回放上一轮，面板不会少行，ts 也保持真实
	[ -f "$STDIR/$1" ] && cat "$STDIR/$1" >> "$STATUS.tmp"
}

# 静默状态：夜间静默（silent）/ 无网静默（offline）时把 status 全部标成对应状态
# （不探测、不改 hosts/state）。保留当前钉住 IP、评分、节拍、池大小、切换记录与变动档；
# ts 每次刷新，面板分别显示「静默」「无网」。
# 不写 STDIR：静默结束后未到点的域名仍回放上一轮真实状态，不会把 silent/offline 当真实结果回放。
status_silent_all() { # [状态值 silent|offline，默认 silent]
	silent_status="${1:-silent}"
	[ "$DRY" = 1 ] && return 0
	[ -f "$CONF" ] || return 0
	: > "$STATUS.tmp"
	silent_count=0
	while IFS='|' read -r silent_host silent_url silent_cands silent_measure; do
		case "$silent_host" in ''|\#*) continue ;; esac
		case "$silent_host" in *[!A-Za-z0-9._-]*) continue ;; esac
		if [ -z "$silent_url" ] || [ -z "$silent_cands" ]; then continue; fi
		silent_ip=$(state_get "$silent_host")
		silent_score=0
		[ -n "$silent_ip" ] && silent_score=$(num "$(sc_field "$silent_host" "$silent_ip" 4)" 0)
		if [ "$CHURN_ENABLED" = 1 ]; then
			silent_churn_mode=$(churn_mode_get "$silent_host")
			silent_churn_score=$(churn_score_now "$silent_host")
		else
			silent_churn_mode=neutral
			silent_churn_score=0
		fi
		printf '{"h":"%s","st":"%s","ip":"%s","n":0,"c":0,"sc":%s,"iv":%s,"po":%s,"v":%s,"ts":%s,"ch":"%s","cv":%s}\n' \
			"$silent_host" "$silent_status" "${silent_ip:-}" "$silent_score" "$(iv_get "$silent_host")" \
			"$(wcount "$(pool_get "$silent_host")")" "$(vol_get "$silent_host")" "$NOW" \
			"$silent_churn_mode" "$silent_churn_score" >> "$STATUS.tmp"
		silent_count=$((silent_count + 1))
	done < "$CONF"
	if [ "$silent_count" -gt 0 ]; then
		mv "$STATUS.tmp" "$STATUS" 2>/dev/null || true
	else
		rm -f "$STATUS.tmp" 2>/dev/null
	fi
}

# ---- 评分轮 ----

score_maintain() { # host probe_url [measure_url]
	host="$1"; probe_url="$2"; measure_url="${3:-$2}"
	list=$(pool_get "$host"); count=$(wcount "$list")
	[ "$count" -eq 0 ] && return 0
	# 先判"要不要评分"（只看单 IP + 节拍 + 超时，不花流量），再测速，最后才定模式
	if score_is_off "$host"; then
		# 单 IP + 已跑到最长间隔 + 无超时：没有"排名"可言，也没有比较对象。
		# 不测速、不算分，省下每轮一次 16 KB 的取样；一旦出现超时，这里会立刻恢复评分。
		echo off > "$MODEDIR/$host" 2>/dev/null
		sc_score "$host" off
		log "$host: single ip stable at ${IV_MAX}s, scoring paused"
		return 0
	fi
	# 轮转测速：每轮最多尝试 MEASURE_BATCH 个，游标按「已尝试数」推进（失败也推进），
	# 保证测速失败的 IP 不会被跳过、整个池几轮内都过一遍
	cursor=$(num "$(cat "$CURSORDIR/$host" 2>/dev/null)" 0)
	[ "$cursor" -lt 0 ] && cursor=0
	[ "$cursor" -ge "$count" ] && cursor=0
	index=0; measured_count=0
	for ip in $list; do
		index=$((index + 1))
		[ "$index" -le "$cursor" ] && continue
		[ "$measured_count" -ge "$MEASURE_BATCH" ] && break
		measured_count=$((measured_count + 1))
		if measure "$host" "$measure_url" "$ip"; then
			sc_upd "$host" "$ip" meas "$measure_latency_ms" "$measure_speed_kbps"
		else
			# 测速失败不改分，但连续失败达 MEAS_FAIL_MAX 次按一次超时记录处理
			sc_upd "$host" "$ip" mfail
		fi
	done
	mkdir -p "$CURSORDIR" 2>/dev/null
	echo $(( (cursor + measured_count) % count )) > "$CURSORDIR/$host"
	score_mode_name=$(score_mode "$host")     # 测速之后才定模式：要看本轮新鲜的速度
	sc_decay "$host"
	sc_score "$host" "$score_mode_name"
	pool_prune_rule1 "$host"
	pool_prune_overflow "$host"
	pool_reorder "$host"
	[ "$OPT_SWITCH" = 1 ] && opt_switch "$host" "$probe_url" "$score_mode_name"
	return 0
}

# 择优：只在评分轮、且当前确实更差时换。门槛按模式分开——
#   abs  ：分差 ≥ SWITCH_MARGIN（绝对刻度下分差有意义）
#   rank ：名次差 ≥ RANK_STEP（赋分下分差随池大小缩放，用名次才稳）
# 两模式都要求候选无超时记录：别为了"分高"换到一个正在超时的地址上。
opt_switch() { # host probe_url score_mode
	host="$1"; probe_url="$2"; score_mode_name="$3"; current_ip=$(state_get "$host")
	[ -z "$current_ip" ] && return 0
	current_score_value=$(num "$(sc_field "$host" "$current_ip" 4)" 0)
	[ "$current_score_value" -lt 0 ] && return 0        # 不评分状态，不折腾
	best_ip=""
	if [ "$score_mode_name" = rank ]; then
		current_rank=$(rank_of "$host" "$current_ip")
		[ "$current_rank" -le 1 ] && return 0
		required_rank=$((current_rank - RANK_STEP))
		for ip in $(pool_get "$host"); do
			[ "$ip" = "$current_ip" ] && continue
			[ "$(num "$(sc_field "$host" "$ip" 5)" 0)" -gt 0 ] && continue
			[ "$(rank_of "$host" "$ip")" -le "$required_rank" ] && { best_ip=$ip; break; }
		done
	else
		[ "$current_score_value" -ge "$OPT_CEIL" ] && return 0
		best_score=$((current_score_value + SWITCH_MARGIN))
		for ip in $(pool_get "$host"); do
			[ "$ip" = "$current_ip" ] && continue
			[ "$(num "$(sc_field "$host" "$ip" 5)" 0)" -gt 0 ] && continue
			candidate_score=$(num "$(sc_field "$host" "$ip" 4)" 0)
			[ "$candidate_score" -ge "$MIN_SCORE" ] || continue
			[ "$candidate_score" -gt "$best_score" ] && { best_score=$candidate_score; best_ip=$ip; }
		done
	fi
	[ -z "$best_ip" ] && return 0
	probe "$host" "$probe_url" "$best_ip" || return 0
	probe "$host" "$probe_url" "$best_ip" || return 0   # 二次确认：一次超时不等于这个地址死了
	optimize_new_ip="$best_ip"
	say "optimize $host: $current_ip($current_score_value) -> $best_ip"
	state_set "$host" "$best_ip"
	sc_upd "$host" "$best_ip" ok "$probe_ms"
	hosts_dirty=1
	log "optimize $host: $current_ip($current_score_value) -> $best_ip"
	iv_step "$host" switch
	vol_bump "$host"
	pool_reorder "$host"
}

# ---- 一轮：单个域名 ----

round_one() { # host probe_url [measure_url]
	host="$1"; probe_url="$2"; measure_url="${3:-$2}"
	current_ip=$(state_get "$host")
	probed_count=0
	[ -n "$current_ip" ] && probed_count=1
	optimize_new_ip=""
	ROUND_PROBE_SEEN=""
	ROUND_PROBE_COUNT=0
	all_dead_round=0

	ROUND=$(( $(num "$(cat "$ROUNDDIR/$host" 2>/dev/null)" 0) + 1 ))
	mkdir -p "$ROUNDDIR" 2>/dev/null
	echo "$ROUND" > "$ROUNDDIR/$host"
	is_score_round=0
	[ $(( ROUND % SCORE_EVERY )) -eq 0 ] && is_score_round=1
	# 每轮一次：衰减变动分并按滞回/驻留更新档位（中性档行为与未引入变动分前一致）
	churn_mode_now=$(churn_update "$host")

	# ① 当前地址通 → 稳定轮：失败计数清零；高变档延长缩池节流，低变档更快缩池
	if [ -n "$current_ip" ] && probe "$host" "$probe_url" "$current_ip"; then
		sc_upd "$host" "$current_ip" ok "$probe_ms"
		fail_set "$host" 0
		iv_step "$host" stable
		pending_status=pinned
		required_stable_rounds="$SHRINK_ROUNDS"
		if [ "$CHURN_ENABLED" = 1 ]; then
			case "$churn_mode_now" in
				high) required_stable_rounds=$((SHRINK_ROUNDS * CHURN_HIGH_SHRINK_MULT)) ;;
				low)  required_stable_rounds="$CHURN_LOW_SHRINK_ROUNDS" ;;
			esac
		fi
		[ "$required_stable_rounds" -lt 1 ] && required_stable_rounds=1
		previous_stable_rounds=$(ok_get "$host")
		stable_rounds=$((previous_stable_rounds + 1))
		if [ "$stable_rounds" -ge "$required_stable_rounds" ]; then
			pool_shrink "$host"
			ok_set "$host" 0
		else
			ok_set "$host" "$stable_rounds"
		fi
		# 可选（默认关）：高变域名且当前地址可用的评分轮，向 DoH 主动补候选
		if [ "$is_score_round" = 1 ] && [ "$CHURN_PROACTIVE" = 1 ] \
			&& [ "$churn_mode_now" = high ] \
			&& [ "$(wcount "$(pool_get "$host")")" -lt "$CHURN_PROACTIVE_TARGET" ]; then
			pool_expand "$host"
		fi
	else
		# 不是稳定轮：连续稳定计数归零（缩池要求"连续" required_stable_rounds 个稳定轮）
		ok_set "$host" 0
		[ -n "$current_ip" ] && log "$host: current $current_ip unreachable, scan pool ($(wcount "$(pool_get "$host")"))"
		[ -n "$current_ip" ] && { sc_upd "$host" "$current_ip" fail; }
		found_ip=""
		pool_list=$(pool_get "$host")
		pool_total=$(wcount "$pool_list")
		candidate_list=$(list_minus "$pool_list" "$current_ip")
		if [ "$pool_total" -le "$PROBE_PARALLEL_SMALL_MAX" ]; then
			# 小池：首候选串行试（含二次顺序确认）；失败后其余候选每批最多 3 个并发
			first_candidate=$(printf '%s' "$candidate_list" | awk '{print $1}')
			rest_candidates=$(printf '%s' "$candidate_list" | awk '{ $1=""; sub(/^ +/, ""); print }')
			if [ -n "$first_candidate" ]; then
				probed_count=$((probed_count + 1))
				if probe "$host" "$probe_url" "$first_candidate" \
					&& probe "$host" "$probe_url" "$first_candidate"; then
					found_ip="$first_candidate"
				else
					sc_upd "$host" "$first_candidate" fail
				fi
			fi
		else
			# 大池：无串行特例，全部候选直接按随机 4–6 分批并发首探；通过者回父进程串行二次确认
			rest_candidates="$candidate_list"
		fi
		while [ -z "$found_ip" ] && [ -n "$rest_candidates" ]; do
			rest_count=$(wcount "$rest_candidates")
			if [ "$pool_total" -le "$PROBE_PARALLEL_SMALL_MAX" ]; then
				batch_size="$PROBE_PARALLEL_SMALL_BATCH"
				[ "$batch_size" -gt "$rest_count" ] && batch_size="$rest_count"
			else
				batch_size=$(rnd "$PROBE_PARALLEL_LARGE_MIN" "$PROBE_PARALLEL_LARGE_MAX" 2>/dev/null) || batch_size=""
				case "$batch_size" in
					''|*[!0-9]*) batch_size="$PROBE_PARALLEL_LARGE_FALLBACK" ;;
				esac
				[ "$batch_size" -gt "$rest_count" ] && batch_size="$rest_count"
			fi
			batch_ips=$(printf '%s' "$rest_candidates" | awk -v take="$batch_size" '{ for (idx=1; idx<=take && idx<=NF; idx++) printf "%s ", $idx; print "" }')
			rest_candidates=$(printf '%s' "$rest_candidates" | awk -v take="$batch_size" '{ for (idx=take+1; idx<=NF; idx++) printf "%s ", $idx; print "" }')
			# 父进程统一走冷却记账（批内并发子进程不再各自触发冷却 / 睡眠）
			for cooldown_ip in $batch_ips; do probe_cooldown "$cooldown_ip"; done
			probed_count=$((probed_count + $(wcount "$batch_ips")))
			batch_results=$(probe_batch_run "$host" "$probe_url" "$batch_ips")
			# 按池顺序归集首轮结果：先过首轮的候选逐个二次确认，确认通过即定为替代地址
			batch_reachable=""; batch_failed=""
			for result_ip in $batch_ips; do
				result_line=$(printf '%s\n' "$batch_results" | awk -v want="$result_ip" '$1 == want { print; exit }')
				result_status=$(printf '%s' "$result_line" | awk '{print $2}')
				if [ "$result_status" = 0 ]; then
					batch_reachable="${batch_reachable:+$batch_reachable }$result_ip"
				else
					batch_failed="${batch_failed:+$batch_failed }$result_ip"
				fi
			done
			for fail_ip in $batch_failed; do sc_upd "$host" "$fail_ip" fail; done
			for reachable_ip in $batch_reachable; do
				if probe "$host" "$probe_url" "$reachable_ip"; then
					found_ip="$reachable_ip"
					break
				fi
				sc_upd "$host" "$reachable_ip" fail
			done
		done

		if [ -n "$found_ip" ]; then
			# 当前地址不通但池内找到替代（并非全池不可达）
			previous_pin="$current_ip"    # 空 = 首次钉住（不计变动）；非空 = 故障后换地址（计外部变动）
			sc_add "$host" "$found_ip"
			sc_upd "$host" "$found_ip" ok "$probe_ms"
			state_set "$host" "$found_ip"
			hosts_dirty=1; current_ip=$found_ip
			fail_set "$host" 0
			iv_step "$host" switch
			vol_bump "$host"
			[ -n "$previous_pin" ] && churn_event "$host" switch
			log "pinned $host -> $found_ip"
			pending_status=pinned
			pool_expand "$host"
			pool_prune_overflow "$host"
		else
			# 全池不可达：持续向随机 DoH 请求，直到找到可用 IP 或新探测 IP 数
			# 达到池大小的 60%；新探测且不通的 IP 直接丢弃，本轮动作到此结束（不轮换/不扩池/不评分）
			tried_ips=""
			pool_size=$(wcount "$(pool_get "$host")")
			log "$host: pool all unreachable ($pool_size ip), random DoH search"
			doh_probe_until_available "$host" "$probe_url" "$pool_size"
			if [ -n "$found_ip" ]; then
				previous_pin="$current_ip"
				pool_add_pinned_ip "$host" "$found_ip"
				sc_upd "$host" "$found_ip" ok "$probe_ms"
				state_set "$host" "$found_ip"
				hosts_dirty=1; current_ip=$found_ip
				fail_set "$host" 0
				iv_step "$host" switch
				vol_bump "$host"
				[ -n "$previous_pin" ] && churn_event "$host" switch
				log "pinned $host -> $found_ip (doh, new probed $doh_probed_count)"
				pending_status=pinned
			else
				fail_rounds_now=$(( $(fail_get "$host") + 1 ))
				iv_step "$host" fail
				if [ -n "$current_ip" ]; then
					if [ "$fail_rounds_now" -eq 1 ]; then
						churn_event "$host" unreach_first
					else
						churn_event "$host" unreach_next
					fi
				fi
				if [ "$fail_rounds_now" -ge "$FAIL_ROUNDS" ]; then
					# 继续指着一个死 IP 比回落到上游更糟：只解绑这一个域名
					echo $(( NOW + BACKOFF )) > "$SKIPDIR/$host" 2>/dev/null
					state_del "$host"
					hosts_dirty=1
					log "ALL-FAIL $host after $fail_rounds_now rounds: unpinned, fallback upstream; backoff ${BACKOFF}s"
					pending_status=unpinned
					fail_set "$host" 0
				else
					fail_set "$host" "$fail_rounds_now"
					log "$host: all candidates failed ($fail_rounds_now/$FAIL_ROUNDS), keep pinned $current_ip (tried $probed_count)"
					pending_status=failing
					pending_fail_rounds=$fail_rounds_now
				fi
			fi
			all_dead_round=1
		fi
	fi

	# ② 评分轮：测速 → 打分 → 淘汰 → 重排（→ 择优）
	# 全池不可达轮的动作已在 ① 结束，不再进入测速评分
	[ "$is_score_round" = 1 ] && [ "$all_dead_round" != 1 ] && score_maintain "$host" "$probe_url" "$measure_url"
	[ -n "$optimize_new_ip" ] && current_ip=$optimize_new_ip

	# ③ 出状态 + 排下一次
	case "$pending_status" in
		pinned)   status_emit "$host" pinned "$current_ip" 0 0 ;;
		failing)  status_emit "$host" failing "$current_ip" "$pending_fail_rounds" "$probed_count" ;;
		unpinned) status_emit "$host" unpinned "" 0 0 ;;
	esac
	sched_next "$host"
}

# ---- 前置：锁、静默、有网 ----

# 残留锁：进程被强杀会留下目录，之后所有运行都直接退出（"脚本再也不干活"）。
# busybox 没有 stat 读不了目录 mtime，时间戳写进 $LOCK/ts；超 10 分钟视为残留。
if [ -d "$LOCK" ]; then
	lock_timestamp=$(cat "$LOCK/ts" 2>/dev/null)
	lock_timestamp=$(num "$lock_timestamp" 0)
	[ "$lock_timestamp" -eq 0 ] && lock_timestamp=$(date +%s)
	[ $(( $(date +%s) - lock_timestamp )) -gt 600 ] && rm -rf "$LOCK" 2>/dev/null
fi
mkdir "$LOCK" 2>/dev/null && { date +%s > "$LOCK/ts" 2>/dev/null; } || exit 0
trap '
	for batch_kill_pid in $PROBE_BATCH_PIDS; do kill "$batch_kill_pid" 2>/dev/null; done
	rm -rf "$LOCK" "$RUN/probe-batch.$$" 2>/dev/null
	PROBE_BATCH_PIDS=""
' EXIT INT TERM HUP

# 夜间静默（默认关；需要"整夜零周期流量"时设 EDNS_NIGHT_QUIET=00-07，见 reference/edge-dns.md 与 scripts/edge-dns.env.example）
if [ -n "$NIGHT_QUIET" ]; then
	current_hour="$(date +%H)"
	quiet_start_hour=${NIGHT_QUIET%-*}; quiet_end_hour=${NIGHT_QUIET#*-}
	quiet_start_hour=$(num "$quiet_start_hour" 0); quiet_end_hour=$(num "$quiet_end_hour" 0)
	if [ "$quiet_start_hour" -le "$quiet_end_hour" ]; then
		[ "$current_hour" -ge "$quiet_start_hour" ] && [ "$current_hour" -le "$quiet_end_hour" ] && { status_silent_all silent; exit 0; }
	else
		{ [ "$current_hour" -ge "$quiet_start_hour" ] || [ "$current_hour" -le "$quiet_end_hour" ]; } && { status_silent_all silent; exit 0; }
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
		status_silent_all offline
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
	"$SKIPDIR" "$FAILDIR" "$OKDIR" "$CHURNDIR" 2>/dev/null
rm -f "$STATE.tmp" "$HOSTS.tmp" "$POOL.tmp" "$STATUS.tmp"
: > "$STATUS.tmp"

hosts_dirty=0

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
		seed_list=$(printf '%s\n' $cands | head -n "$SEED_MAX" | tr '\n' ' ')
		seed_list=$(echo $seed_list)
		pool_set "$host" "$seed_list"
		for ip in $seed_list; do sc_add "$host" "$ip"; done
		log "pool seeded $host ($(wcount "$seed_list") ip)"
		say "pool seeded $host ($(wcount "$seed_list") ip)"
	fi
	[ -f "$IVDIR/$host" ] || echo "$IV_INIT" > "$IVDIR/$host"
	# 自愈：旧版本曾把 DoH 发现的 found 只写进 state 而不进 pool；当前钉住的地址必须在池内，
	# 否则 hosts（按池生成）会漏掉它，客户端解析不到当前地址
	pinned_now=$(state_get "$host")
	if [ -n "$pinned_now" ]; then
		case " $(pool_get "$host") " in
			*" $pinned_now "*) ;;
			*)
				pool_set "$host" "$pinned_now $(pool_get "$host")"
				sc_add "$host" "$pinned_now"
				hosts_dirty=1
				log "pool heal $host +$pinned_now (pinned ip missing from pool)"
				;;
		esac
	fi
	sc_sync "$host" 2>/dev/null

	# 退避期不探测：面板保持「直连」，这是退避的语义，不是"此刻刚探过"
	skip_file="$SKIPDIR/$host"
	timestamp=$(cat "$skip_file" 2>/dev/null)
	if [ -n "$timestamp" ] && [ "$NOW" -lt "$(num "$timestamp" 0)" ]; then
		status_emit "$host" unpinned "" 0 0
		continue
	fi
	[ -n "$timestamp" ] && rm -f "$skip_file" 2>/dev/null

	# 节拍：没到点就回放上一轮状态，不动 hosts、不探测
	sched_due "$host" || { status_replay "$host"; continue; }

	round_one "$host" "$url" "$murl"
done < "$CONF"

# 只有完整跑完一轮才替换：脚本被中断时面板继续显示上一轮，而不是半截数据
mv "$STATUS.tmp" "$STATUS"

# 清理 conf 里已删除的域名
if [ -s "$STATE" ]; then
	cp "$STATE" "$STATE.scan"
	while read -r host ip; do
		[ -z "$host" ] && continue
		if ! grep -q "^$host|" "$CONF" 2>/dev/null; then
			state_del "$host"; hosts_dirty=1
			rm -f "$OKDIR/$host"
			log "unpinned $host (removed from conf)"
		fi
	done < "$STATE.scan"
	rm -f "$STATE.scan"
fi
if [ -s "$POOL" ]; then
	cp "$POOL" "$POOL.scan"
	while read -r host second_field; do
		[ -z "$host" ] && continue
		if ! grep -q "^$host|" "$CONF" 2>/dev/null; then
			pool_set "$host" ""
			rm -f "$FAILDIR/$host" "$SKIPDIR/$host" "$OKDIR/$host" "$SCOREDIR/$host" "$SCHEDDIR/$host" \
				"$IVDIR/$host" "$ROUNDDIR/$host" "$CURSORDIR/$host" "$VOLDIR/$host" "$STDIR/$host" \
				"$CHURNDIR/$host" "$MODEDIR/$host"
			log "pool dropped $host (removed from conf)"
		fi
	done < "$POOL.scan"
	rm -f "$POOL.scan"
fi

# hosts 与 state/pool 不一致时重建（防手工改文件造成漂移）
# 期望内容 = 每个已钉住域名 × 池内全部 IP，按排序后集合比较（顺序不敏感）
# 本轮自己改过池/state（hosts_dirty=1）时 hosts 本来就待重建，不再误报成外部漂移
if [ "$hosts_dirty" != 1 ] && [ -s "$STATE" ]; then
	if ! awk 'NR == FNR { state_ip[$1] = $2; next } NF == 2 { seen_host[$2] = 1; if ($1 == state_ip[$2]) current_seen[$2] = 1 } END { for (host in state_ip) if (!(host in seen_host) || !(host in current_seen)) exit 1; for (host in seen_host) if (!(host in state_ip)) exit 1; exit 0 }' "$STATE" "$HOSTS" 2>/dev/null; then
		hosts_dirty=1
		log "hosts/pool mismatch: state drift detected"
	else
		expected_hosts="$(hosts_lines | sort)"
		actual_hosts="$(awk 'NF == 2' "$HOSTS" 2>/dev/null | sort)"
		if [ "$expected_hosts" != "$actual_hosts" ]; then
			last_hosts_sync=$(cat "$HOSTS_SYNC_STAMP" 2>/dev/null)
			case "$last_hosts_sync" in ''|*[!0-9]*) last_hosts_sync=0 ;; esac
			if [ $((NOW - last_hosts_sync)) -ge "$HOSTS_SYNC_INTERVAL" ]; then
				hosts_dirty=1
				log "hosts/pool mismatch: candidates changed -> rate-limited rebuild"
			fi
		fi
	fi
fi

if [ "$hosts_dirty" = 1 ]; then
	rebuild_hosts
	log "hosts rebuilt"
fi

exit 0
