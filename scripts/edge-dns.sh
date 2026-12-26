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
# 规则总表（打分、淘汰、池扩缩容、节拍、失败回落、落盘介质）见 reference/edge-dns.md。
# 本文件是唯一实现，文档与代码不一致时以代码为准，并请同步两处。
#
# 探测口径：有超时记录的地址跳过 HEAD、只做 GET（curl 返回码 0 即算可通，不看状态码）；
# 其余地址保持 HEAD→GET。扫池按池大小分叉并发：小池首候选串行、其后每批最多 3 个并发；
# 大池每批并发数 4–6 真随机；并发只作用于可达性探测，测速始终串行，评分表由父进程统一更新。
#
# 落点与介质（改 env 只能改路径，不能改介质）：
#   conf / state / hosts / pool → /etc（overlay 闪存）：必须跨重启保留。
#     dnsmasq 的 addnhosts 指向 hosts，启动时该文件不存在就没有任何钉住记录；
#     且重启后要等一轮探测才有新数据，这段窗口内所有域名回落上游解析。
#   record / status / log / lock → /tmp（tmpfs）：重启即清。每个节点键（域名 / 域名@6）
#     的节拍、轮数、稳定轮、失败计数、退避、评分、切换、变动分与状态回放合并在
#     $RUN/record/<节点键> 单个记录文件里；评分是新会话重新学习的东西，失败计数与
#     稳定轮计数归零正好等于"重新开始数"，面板也不该读到隔夜的旧状态。
#     旧版按字段分目录的运行期目录会在启动时清理。
#   写入量：状态/池变更轮约 1 KB（hosts ≈255 B + state/pool），记录与评分表在 tmpfs。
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
LOG_MAX_BYTES="${EDNS_LOG_MAX_BYTES:-262144}"  # 文件日志单文件上限（默认 256KB），超过滚动为 .1，最多留两份
LOCK="${EDNS_LOCK:-/tmp/edge-dns.lock}"
SKIPDIR="${EDNS_SKIP_DIR:-$RUN/skip}"
FAILDIR="${EDNS_FAILDIR:-/tmp/edge-dns-fail}"
NETLIFE="${EDNS_NETSTATE:-$RUN/netstate}"
STACK_FILE="${EDNS_STACK_FILE:-/etc/edge-dns.stack}"
STFAMDIR="${EDNS_STFAM_DIR:-$RUN/stfam}"
RECDIR="${EDNS_REC_DIR:-$RUN/record}"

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
	[ -f "$STACK_FILE" ] && cp "$STACK_FILE" "$dry_dir/stack" 2>/dev/null
	: >> "$dry_dir/state"; : >> "$dry_dir/pool"; : >> "$dry_dir/hosts"; : > "$dry_dir/status"
	STATE="$dry_dir/state"; POOL="$dry_dir/pool"; HOSTS="$dry_dir/hosts"
	STATUS="$dry_dir/status"; LOG="$dry_dir/log"
	RUN="$dry_dir"
	SCOREDIR="$RUN/score"; ROUNDDIR="$RUN/round"; SCHEDDIR="$RUN/sched"
	IVDIR="$RUN/iv"; CURSORDIR="$RUN/cursor"; VOLDIR="$RUN/vol"; STDIR="$RUN/st"
	MODEDIR="$RUN/mode"; OKDIR="$RUN/ok"; CHURNDIR="$RUN/churn"
	SKIPDIR="$RUN/skip"; FAILDIR="$RUN/fail"; LOCK="$RUN/lock"; NETLIFE="$RUN/netstate"
	STACK_FILE="$dry_dir/stack"; STFAMDIR="$RUN/stfam"; RECDIR="$RUN/record"
fi

RECDIR="${RECDIR:-$RUN/record}"
SCORE_SCRATCH="${EDNS_SCRATCH_FILE:-$RUN/.scratch.$$}"
SCORE_SCRATCH_OUT="${SCORE_SCRATCH}.out"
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
# 一轮内需要探测的 IP 数 ≤ 一批时不触发冷却。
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
DOH_SEED_MAX="${EDNS_DOH_SEED_MAX:-4}"   # conf 候选留空时首次自动问 DoH 建池的上限（conf 候选播种仍用 SEED_MAX）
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
# （IPv6 用节点键 host@6 匹配，例如 `a.example@6 2001:db8::1 40 500 1`）
FAKE="${EDNS_FAKE:-}"
# DoH 测试桩：每行 `源 域名 ip ip ...`；同源同域名的第 n 次调用取第 n 行
DOH_FAKE="${EDNS_DOH_FAKE:-}"
DISCOVER_OFF="${EDNS_NO_DISCOVER:-0}"   # 1 = 不问 DoH（离线测试用）

# ---- 地址族与 IPv6 ----
# 网络栈检测：首次开机与每天 04:00 各一次；IPv6 不可用时按指数退避重试，
# 最长 EDNS_IPV6_DETECT_BACKOFF_MAX 秒（默认 30 天=2592000）一次。
IPV6_ENABLED="${EDNS_IPV6:-1}"       # 1 = 启用 IPv6（AAAA）维护；0 = 仅 IPv4
STACK_FAKE="${EDNS_STACK_FAKE:-}"    # 测试桩：ipv4|ipv6|dual|none（空=真实探测）
STACK_FORCE_DETECT="${EDNS_STACK_FORCE_DETECT:-0}" # 1 = 立即重新检测（测试/排障）
IPV6_DETECT_BACKOFF_BASE="${EDNS_IPV6_DETECT_BACKOFF_BASE:-600}"
IPV6_DETECT_BACKOFF_MAX="${EDNS_IPV6_DETECT_BACKOFF_MAX:-2592000}"


NOW=$(date +%s)

# 统一日志：一行一条，带级别与事件名。
#   log_at <debug|info|notice|warn|err> <event> <message...>
# 文件日志写 "$LOG"（超过 LOG_MAX_BYTES 滚动一份 .1，总占用有界）；
# syslog 只在实跑时写（EDNS_DRY=1 干跑绝不写 syslog，否则线上面板会混入干跑结论）。
log_at() {
	log_at_level="$1"; log_at_event="$2"; shift 2
	printf '%s %s event=%s %s\n' "$(date '+%F %T')" "$log_at_level" "$log_at_event" "$*" >> "$LOG" 2>/dev/null
	if [ "$DRY" != 1 ]; then
		logger -t edge-dns -p "user.$log_at_level" "event=$log_at_event level=$log_at_level ts=$(date +%s) $*" 2>/dev/null
	fi
	log_at_size=$(wc -c < "$LOG" 2>/dev/null || echo 0)
	if [ "$(num "$log_at_size" 0)" -gt "$LOG_MAX_BYTES" ]; then
		mv -f "$LOG" "$LOG.1" 2>/dev/null
		: > "$LOG" 2>/dev/null
	fi
	return 0
}

# 兼容旧调用：默认 info 级
log() { log_at info edge.event "$@"; }

# 日志限频闸门：同一事件在 interval 秒内只记一次（用于每轮都会碰到的状态句）。
#   log_gate <key> <interval> → 0 = 本次应记录；1 = 抑制
log_gate() {
	log_gate_file="$RUN/.loggate.$1"
	log_gate_now=$(date +%s)
	log_gate_last=$(cat "$log_gate_file" 2>/dev/null)
	case "$log_gate_last" in ''|*[!0-9]*) log_gate_last=0 ;; esac
	[ $((log_gate_now - log_gate_last)) -ge "$2" ] || return 1
	mkdir -p "$RUN" 2>/dev/null
	printf '%s\n' "$log_gate_now" > "$log_gate_file" 2>/dev/null
	return 0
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

# ---- B1 原型存储层：每个节点键一个记录文件 + 内存缓存 ----
# 文件格式：每行 `key value...`；score 段放在最后（score 行后全是评分行，无前缀）。
# 所有读写走 shell 内建（read/printf 重定向），不再按字段 fork cat/awk/echo。
record_host=""; record_loaded=0; record_dirty=0
record_newline="
"
record_reset_fields() {
	iv_val="$IV_INIT"; sched_val=""; round_val=0; ok_val=0; fail_val=0; skip_val=""
	cursor_val=0; mode_val=""; vol_count=0; vol_window=0
	churn_score=0; churn_updated=0; churn_first=0; churn_mode=neutral; churn_pending=neutral; churn_count=0
	status4_line=""; status6_line=""; status_json=""; score_data=""
}
record_score_from_file() {
	score_data=""
	[ -f "$1" ] || return 0
	while IFS= read -r record_score_line; do
		score_data="${score_data}${record_score_line}
"
	done < "$1"
}
record_load() {
	record_host="$1"; record_loaded=0; record_dirty=0
	record_reset_fields
	record_file="$RECDIR/$1"
	[ -f "$record_file" ] || return 0
	record_loaded=1
	record_in_score=0
	while IFS= read -r record_line; do
		if [ "$record_in_score" = 1 ]; then
			score_data="${score_data}${record_line}
"
			continue
		fi
		record_key="${record_line%% *}"
		record_rest="${record_line#* }"
		case "$record_key" in
			score) record_in_score=1 ;;
			iv) iv_val="$record_rest" ;;
			sched) sched_val="$record_rest" ;;
			round) round_val="$record_rest" ;;
			ok) ok_val="$record_rest" ;;
			fail) fail_val="$record_rest" ;;
			skip) skip_val="$record_rest" ;;
			cursor) cursor_val="$record_rest" ;;
			mode) mode_val="$record_rest" ;;
			vol) set -- $record_rest; vol_count="${1:-0}"; vol_window="${2:-0}" ;;
			churn) set -- $record_rest; churn_score="${1:-0}"; churn_updated="${2:-0}"; churn_first="${3:-0}"; churn_mode="${4:-neutral}"; churn_pending="${5:-neutral}"; churn_count="${6:-0}" ;;
			st4) status4_line="$record_rest" ;;
			st6) status6_line="$record_rest" ;;
			st) status_json="$record_rest" ;;
		esac
	done < "$record_file"
}
record_save() {
	[ -n "$record_host" ] || return 0
	[ "$record_dirty" = 1 ] || return 0
	record_file="$RECDIR/$record_host"
	{
		printf 'iv %s\n' "$iv_val"
		[ -n "$sched_val" ] && printf 'sched %s\n' "$sched_val"
		printf 'round %s\n' "$round_val"
		printf 'ok %s\n' "$ok_val"
		printf 'fail %s\n' "$fail_val"
		[ -n "$skip_val" ] && printf 'skip %s\n' "$skip_val"
		printf 'cursor %s\n' "$cursor_val"
		[ -n "$mode_val" ] && printf 'mode %s\n' "$mode_val"
		printf 'vol %s %s\n' "$vol_count" "$vol_window"
		printf 'churn %s %s %s %s %s %s\n' "$churn_score" "$churn_updated" "$churn_first" "$churn_mode" "$churn_pending" "$churn_count"
		[ -n "$status4_line" ] && printf 'st4 %s\n' "$status4_line"
		[ -n "$status6_line" ] && printf 'st6 %s\n' "$status6_line"
		[ -n "$status_json" ] && printf 'st %s\n' "$status_json"
		[ -n "$score_data" ] && printf 'score\n%s' "$score_data"
	} > "$record_file" 2>/dev/null
	record_dirty=0
}
record_use() {
	[ "$1" = "$record_host" ] && return 0
	record_save
	record_load "$1"
}
record_delete() {
	for record_delete_key in "$1" "${1}@6"; do
		if [ "$record_host" = "$record_delete_key" ]; then record_host=""; record_loaded=0; record_dirty=0; fi
		rm -f "$RECDIR/$record_delete_key" 2>/dev/null
	done
}

# ---- 地址族节点键 ----
# IPv4 节点键沿用域名本身（state/pool/score/sched 等文件与旧版本兼容）；
# IPv6 节点键为 `域名@6`，同一套探测/评分/淘汰/切换逻辑按节点键独立运行，
# 对外状态行与 hosts 写回时再还原成真实域名。
node_is_ipv6() { case "$1" in *@6) return 0 ;; esac; return 1; }

node_hostname() {
	case "$1" in
		*@6) printf '%s\n' "${1%@6}" ;;
		*)   printf '%s\n' "$1" ;;
	esac
}

node_key_for_family() { # host 4|6
	case "$2" in
		6|ipv6) printf '%s@6\n' "$1" ;;
		*)      printf '%s\n' "$1" ;;
	esac
}

# 当前网络栈检测结果是否允许把该地址族写入 hosts / 对外生效
node_family_active() { # node_key
	if node_is_ipv6 "$1"; then
		[ "${STACK_IPV6_ACTIVE:-0}" = 1 ]
	else
		[ "${STACK_IPV4_ACTIVE:-1}" = 1 ]
	fi
}

candidate_matches_node() { # node_key candidate_ip
	[ -n "$2" ] || return 1
	if node_is_ipv6 "$1"; then
		case "$2" in *:*) ;; *) return 1 ;; esac
		case "$2" in *[!0-9A-Fa-f:.]*) return 1 ;; esac
		return 0
	fi
	case "$2" in *[!0-9.]*) return 1 ;; esac
	return 0
}

# 从 conf 第 3 段筛出属于该地址族的候选（v4 走旧行为，v6 仅取含冒号的地址）
family_candidates() { # node_key "ip ip ..."
	family_candidate_list=""
	for candidate_ip in $2; do
		candidate_matches_node "$1" "$candidate_ip" || continue
		case " $family_candidate_list " in
			*" $candidate_ip "*) continue ;;
		esac
		family_candidate_list="${family_candidate_list:+$family_candidate_list }$candidate_ip"
	done
	[ -n "$family_candidate_list" ] && printf '%s\n' $family_candidate_list
	return 0
}

# ---- 存储：state / pool ----

state_cache_host=""; state_cache_val=""; pool_cache_host=""; pool_cache_val=""

state_get() {
	if [ "$1" = "$state_cache_host" ]; then printf '%s\n' "$state_cache_val"; return 0; fi
	awk -v host="$1" '$1 == host { print $2; exit }' "$STATE" 2>/dev/null
}
state_prime() { # 主 shell 里一次载入某节点钉住地址，避免反复 fork awk
	state_cache_host="$1"
	state_cache_val=$(awk -v h="$1" '$1 == h { print $2; exit }' "$STATE" 2>/dev/null)
}

state_set() {
	{
		awk -v host="$1" -v ip="$2" '
			BEGIN { found_existing = 0 }
			$1 == host { print host, ip; found_existing = 1; next }
			NF == 2 { print }
			END { if (!found_existing) print host, ip }
		' "$STATE" 2>/dev/null
	} > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
	state_cache_host="$1"; state_cache_val="$2"
}

state_del() {
	awk -v host="$1" '$1 != host' "$STATE" > "$STATE.tmp" 2>/dev/null && mv "$STATE.tmp" "$STATE"
	if [ "$1" = "$state_cache_host" ]; then state_cache_val=""; fi
}

pool_get() {
	if [ "$1" = "$pool_cache_host" ]; then printf '%s\n' "$pool_cache_val"; return 0; fi
	awk -v host="$1" '$1 == host { $1 = ""; sub(/^ +/, ""); print; exit }' "$POOL" 2>/dev/null
}
pool_prime() { # 主 shell 里一次载入某节点 IP 池，避免反复 fork awk
	pool_cache_host="$1"
	pool_cache_val=$(awk -v h="$1" '$1 == h { $1 = ""; sub(/^ +/, ""); print; exit }' "$POOL" 2>/dev/null)
}

pool_set() {
	# $1 host $2 "ip ip ..."（空串 = 删掉该行）
	if [ -z "$2" ]; then
		awk -v host="$1" '$1 != host' "$POOL" 2>/dev/null > "$POOL.tmp" && mv "$POOL.tmp" "$POOL"
		pool_cache_host="$1"; pool_cache_val=""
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
	pool_cache_host="$1"; pool_cache_val="$2"
}

# ---- 存储：评分表（每域名一个文件，tmpfs）----

sc_file() { echo "$SCOREDIR/$1"; }

# 行格式：ip lat_ms spd_kbps score timeouts succ last_probe first_seen raw meas_fail
#   score = 决策分（0–100；负数表示该域名当前不评分）
#   raw   = 原始分（0–100，只由延迟/速度决定，**不含**超时罚分）
#   meas_fail = 连续测速失败次数（达到 MEAS_FAIL_MAX 时按记一次超时并清零）
sc_add() { # host ip
	record_use "$1"
	case "$score_data" in
		"$2 "*|*"$record_newline$2 "*) return 0 ;;
	esac
	score_data="${score_data}$2 0 0 ${NEUTRAL_SCORE} 0 0 0 ${NOW} 0 0${record_newline}"
	record_dirty=1
}

sc_field() { # host ip n
	record_use "$1"
	score_field_ip="$2"; score_field_column="$3"
	score_field_remaining="$score_data"
	while [ -n "$score_field_remaining" ]; do
		score_field_line="${score_field_remaining%%"$record_newline"*}"
		if [ "$score_field_line" = "$score_field_remaining" ]; then score_field_remaining=""; else score_field_remaining="${score_field_remaining#*"$record_newline"}"; fi
		[ -n "$score_field_line" ] || continue
		set -- $score_field_line
		if [ "$1" = "$score_field_ip" ]; then
			shift
			score_field_index=1
			for score_field_value in "$@"; do
				score_field_index=$((score_field_index + 1))
				if [ "$score_field_index" -eq "$score_field_column" ]; then printf '%s\n' "$score_field_value"; return 0; fi
			done
			return 0
		fi
	done
	return 0
}

sc_del() { # host ip
	record_use "$1"; [ -n "$score_data" ] || return 0
	printf '%s' "$score_data" > "$SCORE_SCRATCH"
	awk -v ip="$2" '$1 != ip' "$SCORE_SCRATCH" > "$SCORE_SCRATCH_OUT" && record_score_from_file "$SCORE_SCRATCH_OUT" && record_dirty=1
}

# 一次 atomic 改行：mode = ok|fail|meas|mfail
sc_upd() { # host ip mode [lat] [spd]
	record_use "$1"
	[ -n "$score_data" ] || return 0
	score_update_ip="$2"; score_update_mode="$3"; score_update_latency=$(num "$4"); score_update_speed=$(num "$5")
	score_update_meas_fail_max=$(num "$MEAS_FAIL_MAX" 3)
	score_update_output=""; score_update_remaining="$score_data"
	while [ -n "$score_update_remaining" ]; do
		score_update_line="${score_update_remaining%%"$record_newline"*}"
		if [ "$score_update_line" = "$score_update_remaining" ]; then score_update_remaining=""; else score_update_remaining="${score_update_remaining#*"$record_newline"}"; fi
		[ -n "$score_update_line" ] || continue
		set -- $score_update_line
		if [ "$1" = "$score_update_ip" ]; then
			score_update_latency_previous="$2"; score_update_speed_previous="$3"; score_update_score="$4"; score_update_timeouts="$5"; score_update_successes="$6"
			score_update_last_probe="$7"; score_update_first_seen="$8"; score_update_raw="$9"; score_update_meas_fail="${10}"; score_update_meas_fail=$(num "$score_update_meas_fail" 0)
			case "$score_update_mode" in
				ok)   score_update_successes=$((score_update_successes + 1)); score_update_last_probe="$NOW"; [ "$score_update_latency" -gt 0 ] && score_update_latency_previous="$score_update_latency" ;;
				fail) score_update_timeouts=$((score_update_timeouts + 1)); score_update_successes=0 ;;
				meas) score_update_latency_previous="$score_update_latency"; score_update_speed_previous="$score_update_speed"; score_update_last_probe="$NOW"; score_update_meas_fail=0; score_update_successes=$((score_update_successes + 1)) ;;
				mfail) score_update_meas_fail=$((score_update_meas_fail + 1)); if [ "$score_update_meas_fail_max" -gt 0 ] && [ "$score_update_meas_fail" -ge "$score_update_meas_fail_max" ]; then score_update_timeouts=$((score_update_timeouts + 1)); score_update_meas_fail=0; fi ;;
			esac
			[ "$score_update_successes" -gt 999 ] && score_update_successes=999
			[ "$score_update_timeouts" -gt 999 ] && score_update_timeouts=999
			score_update_line="$1 $score_update_latency_previous $score_update_speed_previous $score_update_score $score_update_timeouts $score_update_successes $score_update_last_probe $score_update_first_seen $score_update_raw $score_update_meas_fail"
		fi
		score_update_output="${score_update_output}${score_update_line}${record_newline}"
	done
	score_data="$score_update_output"; record_dirty=1
}

# 连续成功 ≥3 轮后，超时记录开始逐轮衰减（让"有超时记录"是近期语义，不是终身污点）
sc_decay() {
	record_use "$1"; [ -n "$score_data" ] || return 0
	score_decay_output=""; score_decay_remaining="$score_data"
	while [ -n "$score_decay_remaining" ]; do
		score_decay_line="${score_decay_remaining%%"$record_newline"*}"
		if [ "$score_decay_line" = "$score_decay_remaining" ]; then score_decay_remaining=""; else score_decay_remaining="${score_decay_remaining#*"$record_newline"}"; fi
		[ -n "$score_decay_line" ] || continue
		set -- $score_decay_line
		if [ "${6:-0}" -ge 3 ] && [ "${5:-0}" -gt 0 ]; then
			score_decay_line="$1 $2 $3 $4 $(($5 - 1)) $6 $7 $8 $9 ${10}"
		fi
		score_decay_output="${score_decay_output}${score_decay_line}${record_newline}"
	done
	score_data="$score_decay_output"; record_dirty=1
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

# 决定这一轮用哪种评分方式（结果写入节点记录的 mode 字段，供择优读取）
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
	record_use "$host"; mode_val="$score_mode_name"; record_dirty=1; SCORE_MODE_RESULT="$score_mode_name"
	echo "$score_mode_name"
}

# 打分：先算原始分（0.3×延迟 + 0.7×速度，过期向 50 收敛），再按模式落成决策分。
#   abs ：决策分 = 原始分；有超时记录的封顶 20（与赋分制的低段对齐）
#   rank：好组（无超时且速度 ≥ SPD_BAD）线性 100→30，差组（超时或速度 < SPD_BAD）线性 20→0
#         差组只有一个成员时给 20；好组为空时整池落在 0–20
#         未测速且无超时的 IP 给中性分、不参与排名（否则一进池就垫底，被下一轮淘汰）
sc_score() { # host mode
	record_use "$1"; [ -n "$score_data" ] || return 0; printf '%s' "$score_data" > "$SCORE_SCRATCH"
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
		function speed_score(v) {
			if (v <= 0) return 50
			if (v >= speed_fast) return 100
			if (v <= speed_slow) return 0
			return 100 * (log(v) - log(speed_slow)) / (log(speed_fast) - log(speed_slow))
		}
		function sort_by_key(items, take_count,   idx, inner_idx, swap_value) {
			for (idx = 1; idx <= take_count; idx++) for (inner_idx = idx + 1; inner_idx <= take_count; inner_idx++)
				if (rank_key_list[items[inner_idx]] > rank_key_list[items[idx]]) { swap_value = items[idx]; items[idx] = items[inner_idx]; items[inner_idx] = swap_value }
		}
		function assign_scores(items, take_count, high_score, low_score,   idx, v) {
			for (idx = 1; idx <= take_count; idx++) {
				if (take_count <= 1) v = high_score
				else v = high_score - (high_score - low_score) * (idx - 1) / (take_count - 1)
				decision_score_list[items[idx]] = int(v + 0.5)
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
					v = int(raw_score_list[idx] + 0.5)
					if (timeout_list[idx] > 0 && v > 20) v = 20
					decision_score_list[idx] = v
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
	' "$SCORE_SCRATCH" > "$SCORE_SCRATCH_OUT" && record_score_from_file "$SCORE_SCRATCH_OUT" && record_dirty=1
}

# 名次（1 = 排名依据最高）。与池大小无关，比"分差"更适合做赋分模式的门槛。
# 排名依据跟随 RANK_BY（raw 用第 9 列原始分，speed 用第 3 列速度），与 sc_score 的 srt 口径一致。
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
	record_use "$1"; [ -n "$score_data" ] || return 0
	score_sync_pool=" $(pool_get "$1") "
	score_sync_output=""; score_sync_remaining="$score_data"
	while [ -n "$score_sync_remaining" ]; do
		score_sync_line="${score_sync_remaining%%"$record_newline"*}"
		if [ "$score_sync_line" = "$score_sync_remaining" ]; then score_sync_remaining=""; else score_sync_remaining="${score_sync_remaining#*"$record_newline"}"; fi
		[ -n "$score_sync_line" ] || continue
		score_sync_ip="${score_sync_line%% *}"
		case "$score_sync_pool" in
			*" $score_sync_ip "*) score_sync_output="${score_sync_output}${score_sync_line}${record_newline}" ;;
		esac
	done
	score_data="$score_sync_output"; record_dirty=1
}

# ---- 排名：取"最差的 k 个"（按 metric=score|speed 升序）----
# 未测速且无超时记录的 IP 按同一批的中位数参与，避免"没测过"直接垫底被误杀；
# 有超时记录却测不出速度的地址仍按 0 垫底，不能靠中位数豁免淘汰。
pool_worst() { # host list metric k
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
		pairs_text="${pairs_text}${value};${timestamp};${timeout_value};$ip "
	done
	awk -v pairs_text="$pairs_text" -v take_count="$take_count" -v metric_mode="$metric" 'BEGIN{
		count = split(pairs_text, items, " ")
		if (count == 0) exit
		for (idx = 1; idx <= count; idx++) { split(items[idx], parts, ";"); values[idx] = parts[1] + 0; tie_values[idx] = parts[2] + 0; timeout_values[idx] = parts[3] + 0; ip_list[idx] = parts[4] }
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
# pool_worst 内部总是跳过当前地址，k 应按这个数量取一半，而不是含 cur 的池大小。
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
		pairs_text="${pairs_text}$(num "$(sc_field "$host" "$ip" 4)" "$NEUTRAL_SCORE");$(num "$(sc_field "$host" "$ip" 2)" 9999);$ip "
	done
	updated_list=$(awk -v pairs_text="$pairs_text" -v current_ip="$current_ip" 'BEGIN{
		count = split(pairs_text, items, " ")
		for (idx = 1; idx <= count; idx++) { split(items[idx], parts, ";"); score_list[idx] = parts[1] + 0; latency_list[idx] = parts[2] + 0; ip_list[idx] = parts[3] }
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
		candidate_matches_node "$host" "$ip" || continue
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
	log_at debug edge.pool_expand "pool expand $host +$additions -> $(wcount "$(pool_get "$host")")"
}

pool_shrink() { # 稳定轮 −1，下限 POOL_MIN
	host="$1"; list=$(pool_get "$host")
	count=$(wcount "$list"); [ "$count" -le "$POOL_MIN" ] && return 0
	worst_ip=$(echo $(pool_worst "$host" "$list" score 1))
	[ -z "$worst_ip" ] && return 0
	pool_drop_set "$host" "$worst_ip"
	log_at debug edge.pool_shrink "pool shrink $host -$worst_ip -> $(wcount "$(pool_get "$host")")"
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
	log_at debug edge.pool_prune "prune(rule1) $host dropped [$drop_ips] (timeout & bottom-half speed) -> $(wcount "$(pool_get "$host")")"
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
	# 第一支同样跳过当前钉住的地址，否则 cur 会被删出池、state 悬空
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
	log_at debug edge.pool_prune "prune(overflow) $host n=$count to=$timeout_count dropped [$drop_ips] -> $(wcount "$(pool_get "$host")")"
}

# ---- 节拍：每域名独立的间隔（1 min/次步进，60–300 s）----

iv_get() {
	record_use "$1"
	echo "$(num "$iv_val" "$IV_INIT")"
}

iv_step() { # host stable|switch|fail
	record_use "$1"
	interval=$(num "$iv_val" "$IV_INIT")
	case "$2" in
		stable) interval=$((interval + IV_STEP)); [ "$interval" -gt "$IV_MAX" ] && interval=$IV_MAX ;;
		switch) interval=$((interval - IV_STEP)); [ "$interval" -lt "$IV_MIN" ] && interval=$IV_MIN ;;
		fail)   interval=$IV_MIN ;;
	esac
	iv_val="$interval"
	record_dirty=1
	interval_now=$interval
}

# 抖动 ±15%：精确节拍 + 同一 SNI + 同一 TLS 指纹比流量本身更像自动化
sched_next() {
	record_use "$1"
	interval=$(num "$iv_val" "$IV_INIT")
	if ! jitter=$(rnd -15 15 2>/dev/null); then
		jitter=0
		if log_gate rnd_fallback 3600; then
			log_at warn edge.random_fallback "rnd unavailable (check /usr/libexec/net-lib.sh and $URANDOM_DEV), using fixed cadence without jitter"
		fi
	fi
	gap=$(( interval + interval * jitter / 100 ))
	[ "$gap" -lt "$IV_MIN" ] && gap=$IV_MIN
	say "next $1 in ${gap}s"
	sched_val=$(( NOW + gap ))
	record_dirty=1
}

sched_due() { # 0 = 到期该探
	record_use "$1"
	timestamp="$sched_val"
	case "$timestamp" in ''|*[!0-9]*) return 0 ;; esac
	[ "$NOW" -lt "$timestamp" ] && return 1
	return 0
}

# 1 小时窗口内的切换次数（面板看的"抖不抖"）
vol_get() {
	record_use "$1"
	change_count=$(num "$vol_count" 0); window_start=$(num "$vol_window" 0)
	[ $(( NOW - window_start )) -gt 3600 ] && { echo 0; return; }
	echo "$change_count"
}

# 窗口起点固定在窗口内第一次切换的时刻；不能每次切换都把起点推到 NOW，
# 否则只要切换间隔小于 1 小时，计数就永远不会过期（变成"历史累计"而不是"最近 1 小时"）
vol_bump() {
	host="$1"
	record_use "$host"
	change_count=$(num "$vol_count" 0); window_start=$(num "$vol_window" 0)
	if [ "$window_start" -eq 0 ] || [ $(( NOW - window_start )) -gt 3600 ]; then
		change_count=0
		window_start="$NOW"
	fi
	change_count=$((change_count + 1))
	vol_count="$change_count"; vol_window="$window_start"
	record_dirty=1
}

# ---- 域名变动分（tmpfs）：C ∈ [0,100]，指数衰减 + 分档滞回 + 最短驻留 ----
# 文件格式：score updated_at first_seen churn_mode pending_mode pending_count
#   churn_mode ∈ low | neutral | high；未知/新域名从中性起步（行为 = 原现状）
#   仅记录外部强制变动（故障后换到替代、池全不可达按连续轮数）；首次钉住与主动择优不计入

churn_path() { echo "$CHURNDIR/$1"; }

churn_score_now() { # host → 衰减到 NOW 的分数（0–100，一位小数）
	record_use "$1"
	[ "$churn_updated" = 0 ] && { echo 0; return 0; }
	awk -v now="$NOW" -v half_life_seconds="$CHURN_HALF_LIFE" -v sv="$churn_score" -v up="$churn_updated" '
		BEGIN {
			if (half_life_seconds <= 0) half_life_seconds = 1
			elapsed_seconds = now - up
			if (elapsed_seconds < 0) elapsed_seconds = 0
			decayed_score = sv * exp(-elapsed_seconds * log(2) / half_life_seconds)
			printf "%.1f\n", decayed_score
		}' 2>/dev/null
}

churn_mode_get() { # host → low|neutral|high
	record_use "$1"
	case "$churn_mode" in
		low|neutral|high) echo "$churn_mode" ;;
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
	record_use "$host"
	[ "$churn_updated" = 0 ] && { churn_updated="$NOW"; churn_first="$NOW"; }
	out=$(awk -v now="$NOW" -v half_life_seconds="$CHURN_HALF_LIFE" -v event_weight="$event_weight" \
		-v f_score="$churn_score" -v f_updated="$churn_updated" -v f_first="$churn_first" \
		-v f_mode="$churn_mode" -v f_pending="$churn_pending" -v f_count="$churn_count" '
		BEGIN {
			if (half_life_seconds <= 0) half_life_seconds = 1
			elapsed_seconds = now - f_updated
			if (elapsed_seconds < 0) elapsed_seconds = 0
			decayed_score = f_score * exp(-elapsed_seconds * log(2) / half_life_seconds)
			next_score = decayed_score + event_weight
			if (next_score > 100) next_score = 100
			if (next_score < 0) next_score = 0
			printf "%.2f %s %s %s %s %s\n", next_score, now, f_first, f_mode, f_pending, f_count
		}')
	set -- $out
	churn_score="$1"; churn_updated="$2"; churn_first="$3"; churn_mode="$4"; churn_pending="$5"; churn_count="$6"
	record_dirty=1
	log_at debug edge.churn_event "churn $host: $event_type +$event_weight -> $(churn_score_now "$host") mode=$(churn_mode_get "$host")"
}

churn_update() { # host → 每轮衰减并判档（滞回 + 驻留），输出当前档位
	host="$1"
	if [ "$CHURN_ENABLED" != 1 ]; then CHURN_MODE_RESULT=neutral; echo neutral; return 0; fi
	record_use "$host"
	[ "$churn_updated" = 0 ] && { churn_updated="$NOW"; churn_first="$NOW"; churn_mode=neutral; churn_pending=neutral; churn_count=0; churn_score=0; }
	previous_mode="$churn_mode"
	out=$(awk -v now="$NOW" -v half_life_seconds="$CHURN_HALF_LIFE" \
		-v high_enter="$CHURN_HIGH_ENTER" -v high_exit="$CHURN_HIGH_EXIT" \
		-v low_enter="$CHURN_LOW_ENTER" -v low_exit="$CHURN_LOW_EXIT" \
		-v dwell_rounds="$CHURN_DWELL_ROUNDS" -v low_min_age="$CHURN_LOW_MIN_AGE" \
		-v f_score="$churn_score" -v f_updated="$churn_updated" -v f_first="$churn_first" \
		-v f_mode="$churn_mode" -v f_pending="$churn_pending" -v f_count="$churn_count" '
		BEGIN {
			score_value = f_score + 0; updated_at = f_updated + 0; first_seen = f_first + 0
			churn_mode = f_mode; pending_mode = f_pending; pending_count = f_count + 0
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
		}') || { CHURN_MODE_RESULT="$previous_mode"; echo "$previous_mode"; return 0; }
	set -- $out
	churn_score="$1"; churn_updated="$2"; churn_first="$3"; churn_mode="$4"; churn_pending="$5"; churn_count="$6"
	record_dirty=1
	new_mode="$churn_mode"
	if [ "$previous_mode" != "$new_mode" ]; then
		log_at debug edge.churn_mode "churn $host: mode $previous_mode -> $new_mode (score $(churn_score_now "$host"))"
	fi
	CHURN_MODE_RESULT="$new_mode"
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
			log_at debug edge.probe_cooldown "probe cooldown ${cool_seconds}s after $ROUND_PROBE_COUNT ip"
			say "probe cooldown ${cool_seconds}s"
			sleep "$cool_seconds"
		fi
	fi
	ROUND_PROBE_SEEN="${ROUND_PROBE_SEEN:+$ROUND_PROBE_SEEN }$cooldown_ip"
	ROUND_PROBE_COUNT=$(( ROUND_PROBE_COUNT + 1 ))
}

# probe_once: 单地址可达性探测（不做冷却记账；冷却由父进程在派发并发批次前统一走 probe_cooldown）。
# host url ip → 0 通 / 1 不通；成功时全局 probe_ms = TLS 建连耗时（ms）
probe_once() { # node_key url ip
	if [ -n "$FAKE" ]; then
		set -- "$1" "$2" "$3" $(awk -v host="$1" -v ip="$3" '$1 == host && $2 == ip { print $3, $4, $5; exit }' "$FAKE" 2>/dev/null)
		probe_ms=$(num "$4" 0)
		[ "$(num "$6" 0)" = 1 ]
		return
	fi
	probe_hostname=$(node_hostname "$1")
	probe_family_flag=""
	probe_resolve_address="$3"
	if node_is_ipv6 "$1"; then
		probe_family_flag="-6"
		probe_resolve_address="[$3]"
	fi
	# 必须发完整 HTTPS：只测 TCP 会被透明代理骗过（time_connect 恒 0.5 ms，见 reference/edge-dns.md §8.4）
	timeout_count=$(num "$(sc_field "$1" "$3" 5)" 0)
	if [ "$timeout_count" -gt 0 ]; then
		# 评分表里已有超时记录的地址：跳过 HEAD，只做 GET 前 1 KB。只看 curl 返回码——
		# 任何 HTTP 响应都算通（rc=0 即可达），rc!=0 才算失败。
		curl_output=$(curl $probe_family_flag -sS -o /dev/null --connect-timeout 4 --max-time "$PROBE_TIMEOUT" \
			--range 0-1023 -w '%{time_appconnect} %{time_total}' --resolve "$probe_hostname:443:$probe_resolve_address" "$2" 2>/dev/null) || return 1
	else
		# 新地址 / 无超时记录：维持先 HEAD（几百字节响应头）、失败再 GET 前 1 KB；只判可达性，不看状态码
		curl_output=$(curl $probe_family_flag -sS -I -o /dev/null --connect-timeout 4 --max-time "$PROBE_TIMEOUT" \
			-w '%{time_appconnect} %{time_total}' --resolve "$probe_hostname:443:$probe_resolve_address" "$2" 2>/dev/null) || \
		curl_output=$(curl $probe_family_flag -sS -o /dev/null --connect-timeout 4 --max-time "$PROBE_TIMEOUT" \
			--range 0-1023 -w '%{time_appconnect} %{time_total}' --resolve "$probe_hostname:443:$probe_resolve_address" "$2" 2>/dev/null) || return 1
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

measure() { # node_key url ip → 0/1；成功时 M_LAT（ms）、M_SPD（KB/s，按有效传输段折算）
	if [ -n "$FAKE" ]; then
		# 桩行：host ip lat spd ok [meas_ok]；第 6 列可单独控制测速成败（缺省同 ok）
		set -- "$1" "$2" "$3" $(awk -v host="$1" -v ip="$3" '$1 == host && $2 == ip { print $3, $4, $5, $6; exit }' "$FAKE" 2>/dev/null)
		measure_latency_ms=$(num "$4" 0); measure_speed_kbps=$(num "$5" 0)
		measure_ok="${7:-}"
		[ -z "$measure_ok" ] && measure_ok="$6"
		[ "$(num "$measure_ok" 0)" = 1 ]
		return
	fi
	measure_hostname=$(node_hostname "$1")
	measure_family_flag=""
	measure_resolve_address="$3"
	if node_is_ipv6 "$1"; then
		measure_family_flag="-6"
		measure_resolve_address="[$3]"
	fi
	curl_output=$(curl $measure_family_flag -sS -o /dev/null --connect-timeout 4 --max-time "$MEASURE_TIMEOUT" \
		--range "0-$((MEASURE_BYTES - 1))" \
		-w '%{time_appconnect} %{time_total} %{size_download}' \
		--resolve "$measure_hostname:443:$measure_resolve_address" "$2" 2>/dev/null) || return 1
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

doh_query() { # $1 源（tencent|aliyun） $2 节点键（IPv6 为 域名@6） → 输出该 DoH 给出的对应地址族记录（每行一个）
	# 两家应答格式略有差异：doh.pub 的 Question 是数组、alidns 是对象，但 Answer 里
	# 都是 {"name":...,"type":1,"data":"IP"}；IPv4 抓 data 为 IPv4 的项，IPv6 抓含冒号的项。
	# alidns 必须用 /resolve（JSON 接口）；/dns-query 只收 wireformat，会报
	# "no 'dns' query parameter found"。
	doh_record_key="$2"
	doh_lookup_hostname=$(node_hostname "$doh_record_key")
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
	if node_is_ipv6 "$doh_record_key"; then
		doh_record_type="AAAA"
	else
		doh_record_type="A"
	fi
	case "$1" in
		aliyun) doh_url="$DOH_ALIYUN?name=$doh_lookup_hostname&type=$doh_record_type" ;;
		*)      doh_url="$DOH?name=$doh_lookup_hostname&type=$doh_record_type" ;;
	esac
	if node_is_ipv6 "$doh_record_key"; then
		curl -sS --max-time 6 -H 'accept: application/dns-json' "$doh_url" 2>/dev/null \
			| grep -oE '"data":"[0-9A-Fa-f:]*:[0-9A-Fa-f:]*"' \
			| sed 's/.*"data":"//; s/"$//'
	else
		curl -sS --max-time 6 -H 'accept: application/dns-json' "$doh_url" 2>/dev/null \
			| grep -oE '"data":"[0-9]{1,3}(\.[0-9]{1,3}){3}"' \
			| sed 's/.*"data":"//; s/"$//'
	fi
}

discover() { # node_key → 腾讯 DoH 给出的对应地址族记录（不同解析器视角可能给出不同边缘；兼容单源调用）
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

# 首次启用：conf 候选留空的域名（如出厂预置清单）自动问 DoH 建池，免手填候选 IP。
# 按正常流程询问 doh_sources 给出的全部源，合并去重保序，最多输出 DOH_SEED_MAX 个 IP（每行一个）；无应答时不输出。
pool_seed_from_doh() { # node_key
	pool_seed_key="$1"
	pool_seed_ips=""
	for pool_seed_source in $(doh_sources 0); do
		pool_seed_answer="$(doh_query "$pool_seed_source" "$pool_seed_key")"
		[ -n "$pool_seed_answer" ] || continue
		for pool_seed_ip in $pool_seed_answer; do
			[ "$(wcount "$pool_seed_ips")" -ge "$DOH_SEED_MAX" ] && break
			candidate_matches_node "$pool_seed_key" "$pool_seed_ip" || continue
			case " $pool_seed_ips " in
				*" $pool_seed_ip "*) continue ;;
			esac
			pool_seed_ips="${pool_seed_ips:+$pool_seed_ips }$pool_seed_ip"
		done
	done
	[ -n "$pool_seed_ips" ] && printf '%s\n' $pool_seed_ips
	return 0
}

# 全池不可达：持续向随机 DoH 服务器请求，直到探到一个可用 IP，或本轮新探测的
# 池外 IP 数达到池大小的 DOH_BUDGET_PCT%（默认 60%，按 doh_probed_count*100 < pool*pct 判定）为止。
# 新探测且不通的 IP 直接丢弃，不进入池。结果写全局 found，doh_probed_count 为本轮新探测（已尝试）的池外 IP 数。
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
			candidate_matches_node "$search_host" "$candidate_ip" || continue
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

fail_get() { record_use "$1"; echo "$(num "$fail_val" 0)"; }
fail_set() { record_use "$1"; fail_val="$2"; record_dirty=1; }

ok_get() { record_use "$1"; echo "$(num "$ok_val" 0)"; }
ok_set() { record_use "$1"; ok_val="$2"; record_dirty=1; }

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
	record_use "$host"
	echo "$current_ip"
	pool_ips=$(pool_get "$host")
	[ -z "$pool_ips" ] && return 0
	age_limit=$(num "$MULTI_A_MAX_AGE" 3600)
	[ -n "$score_data" ] || return 0
	awk -v data="$score_data" -v now="$NOW" -v max_age="$age_limit" -v current_ip="$current_ip" -v pool_ips="$pool_ips" '
		BEGIN {
			score_line_count = split(data, score_rows, "\n")
			for (row_index = 1; row_index <= score_line_count; row_index++) {
				split(score_rows[row_index], score_columns, " ")
				last_probe_value = score_columns[7] + 0
				if (last_probe_value > 0 && (max_age <= 0 || now - last_probe_value <= max_age)) recent[score_columns[1]] = 1
			}
			count = split(pool_ips, items, " ")
			for (idx = 1; idx <= count; idx++) {
				ip = items[idx]
				if (ip == "" || ip == current_ip) continue
				if (ip in recent) print ip
			}
		}' 2>/dev/null
}

# 已钉住的域名：当前钉住地址 + 近期验证过的池内候选，逐行写成同域名多 A/AAAA（客户端侧池）。
# state 仍记录当前主用 IP，供探测、评分与面板使用。
hosts_lines() {
	while read -r state_key state_ip; do
		[ -z "$state_key" ] && continue
		node_family_active "$state_key" || continue
		state_hostname=$(node_hostname "$state_key")
		pool_prime "$state_key"
		for advertised_ip in $(hosts_ips_for "$state_key" "$state_ip"); do
			echo "$advertised_ip $state_hostname"
		done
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
		while read -r verify_key verify_ip; do
			[ -z "$verify_key" ] && continue
			node_family_active "$verify_key" || continue
			verify_hostname=$(node_hostname "$verify_key")
			if node_is_ipv6 "$verify_key"; then
				lookup_output=$(nslookup -type=AAAA "$verify_hostname" 127.0.0.1 2>/dev/null)
			else
				lookup_output=$(nslookup "$verify_hostname" 127.0.0.1 2>/dev/null)
			fi
			for expected_ip in $(hosts_ips_for "$verify_key" "$verify_ip"); do
				case "$lookup_output" in *"$expected_ip"*) ;; *) stable_rounds=0 ;; esac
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
# 每地址族先把状态片段写入节点记录的 st4 / st6 字段，再按域名合成一行 JSON：
# 前 12 个字段是旧面板契约（顺序不变，IPv4 节点或单栈 IPv6 时代表当前主族），
# IPv6 字段统一追加在末尾（st6/ip6/n6/c6/sc6/iv6/po6/v6/ts6/ch6/cv6）。

status_emit() { # node_key st ip n c
	status_node_key="$1"; status_state="$2"; status_ip="${3:-}"; status_n="${4:-0}"; status_c="${5:-0}"
	record_use "$status_node_key"
	status_emit_score=0
	[ -n "$status_ip" ] && status_emit_score=$(num "$(sc_field "$status_node_key" "$status_ip" 4)" 0)
	if [ "$CHURN_ENABLED" = 1 ]; then
		status_emit_churn_mode=$(churn_mode_get "$status_node_key")
		status_emit_churn_score=$(churn_score_now "$status_node_key")
	else
		status_emit_churn_mode=neutral
		status_emit_churn_score=0
	fi
	if node_is_ipv6 "$status_node_key"; then
		status_emit_family=6
	else
		status_emit_family=4
	fi
	status_emit_hostname=$(node_hostname "$status_node_key")
	status_emit_line="$status_state ${status_ip:--} $(num "$status_n" 0) $(num "$status_c" 0) $status_emit_score $(iv_get "$status_node_key") $(wcount "$(pool_get "$status_node_key")") $(vol_get "$status_node_key") $NOW $status_emit_churn_mode $status_emit_churn_score"
	if [ "$status_emit_family" = 6 ]; then
		status6_line="$status_emit_line"
	else
		status4_line="$status_emit_line"
	fi
	record_dirty=1
	say "status $status_node_key $status_state ${status_ip:-} sc=$status_emit_score iv=$(iv_get "$status_node_key") po=$(wcount "$(pool_get "$status_node_key")") ch=$status_emit_churn_mode"
}

status_replay() { # 本轮没探到的域名：原样回放上一轮，面板不会少行，ts 也保持真实
	record_use "$1"
	[ -n "$status_json" ] && printf '%s\n' "$status_json" >> "$STATUS.tmp"
}

# 把 IPv4/IPv6 两份片段合成一行 JSON，写入 STATUS.tmp 并保存到节点记录的 st 字段供下一轮回放
status_publish() { # host
	status_publish_host="$1"
	record_use "$status_publish_host"
	status4_st=off; status4_ip="-"; status4_n=0; status4_c=0
	status4_sc=0; status4_iv="$(iv_get "$status_publish_host")"; status4_po=0
	status4_v="$(vol_get "$status_publish_host")"; status4_ts="$NOW"
	status4_ch=neutral; status4_cv=0.0
	status6_st=off; status6_ip="-"; status6_n=0; status6_c=0
	status6_sc=0; status6_iv="$(iv_get "${status_publish_host}@6")"; status6_po=0
	status6_v="$(vol_get "${status_publish_host}@6")"; status6_ts="$NOW"
	status6_ch=neutral; status6_cv=0.0
	if [ -n "$status4_line" ]; then
		set -- $status4_line
		status4_st="${1:-off}"; status4_ip="${2:--}"; status4_n="${3:-0}"; status4_c="${4:-0}"; status4_sc="${5:-0}"
		status4_iv="${6:-0}"; status4_po="${7:-0}"; status4_v="${8:-0}"; status4_ts="${9:-$NOW}"; status4_ch="${10:-neutral}"; status4_cv="${11:-0.0}"
	fi
	if [ "$STACK_IPV6_ACTIVE" = 1 ]; then
		record_use "${status_publish_host}@6"
		if [ -n "$status6_line" ]; then
			set -- $status6_line
			status6_st="${1:-off}"; status6_ip="${2:--}"; status6_n="${3:-0}"; status6_c="${4:-0}"; status6_sc="${5:-0}"
			status6_iv="${6:-0}"; status6_po="${7:-0}"; status6_v="${8:-0}"; status6_ts="${9:-$NOW}"; status6_ch="${10:-neutral}"; status6_cv="${11:-0.0}"
		fi
		record_use "$status_publish_host"
	elif [ "$STACK_IPV6_ACTIVE" != 1 ]; then
		status6_st=off; status6_ip="-"; status6_n=0; status6_c=0; status6_sc=0
		status6_iv="$(iv_get "${status_publish_host}@6")"; status6_po=0; status6_v=0
		status6_ts="$NOW"; status6_ch=neutral; status6_cv=0.0
	fi
	[ "$status4_ip" = "-" ] && status4_ip=""
	[ "$status6_ip" = "-" ] && status6_ip=""
	if [ "$STACK_IPV4_ACTIVE" = 1 ] || [ "$STACK_IPV6_ACTIVE" != 1 ]; then
		status_base_st="$status4_st"; status_base_ip="$status4_ip"; status_base_n="$status4_n"; status_base_c="$status4_c"
		status_base_sc="$status4_sc"; status_base_iv="$status4_iv"; status_base_po="$status4_po"; status_base_v="$status4_v"
		status_base_ts="$status4_ts"; status_base_ch="$status4_ch"; status_base_cv="$status4_cv"
	else
		status_base_st="$status6_st"; status_base_ip="$status6_ip"; status_base_n="$status6_n"; status_base_c="$status6_c"
		status_base_sc="$status6_sc"; status_base_iv="$status6_iv"; status_base_po="$status6_po"; status_base_v="$status6_v"
		status_base_ts="$status6_ts"; status_base_ch="$status6_ch"; status_base_cv="$status6_cv"
	fi
	status_published_line=$(printf '{"h":"%s","st":"%s","ip":"%s","n":%s,"c":%s,"sc":%s,"iv":%s,"po":%s,"v":%s,"ts":%s,"ch":"%s","cv":%s,"st6":"%s","ip6":"%s","n6":%s,"c6":%s,"sc6":%s,"iv6":%s,"po6":%s,"v6":%s,"ts6":%s,"ch6":"%s","cv6":%s}' \
		"$status_publish_host" "$status_base_st" "$status_base_ip" "$(num "$status_base_n" 0)" "$(num "$status_base_c" 0)" \
		"$(num "$status_base_sc" 0)" "$(num "$status_base_iv" 0)" "$(num "$status_base_po" 0)" "$(num "$status_base_v" 0)" \
		"$(num "$status_base_ts" 0)" "$status_base_ch" "$status_base_cv" \
		"$status6_st" "$status6_ip" "$(num "$status6_n" 0)" "$(num "$status6_c" 0)" "$(num "$status6_sc" 0)" \
		"$(num "$status6_iv" 0)" "$(num "$status6_po" 0)" "$(num "$status6_v" 0)" "$(num "$status6_ts" 0)" \
		"$status6_ch" "$status6_cv")
	echo "$status_published_line" >> "$STATUS.tmp"
	status_json="$status_published_line"
	record_dirty=1
}

# 静默状态：夜间静默（silent）/ 无网静默（offline）时把 status 全部标成对应状态
# （不探测、不改 hosts/state）。保留当前钉住 IP、评分、节拍、池大小、切换记录与变动档；
# ts 每次刷新，面板分别显示「静默」「无网」。
# 不写节点记录的 st 字段：静默结束后未到点的域名仍回放上一轮真实状态，不会把 silent/offline 当真实结果回放。
status_silent_all() { # [状态值 silent|offline，默认 silent]
	silent_status="${1:-silent}"
	[ "$DRY" = 1 ] && return 0
	[ -f "$CONF" ] || return 0
	awk -v config_file="$CONF" -v state_file="$STATE" -v pool_file="$POOL" \
		-v record_directory="$RECDIR" -v current_time="$NOW" \
		-v snap_status="$silent_status" -v initial_interval="$IV_INIT" \
		-v churn_enabled="$CHURN_ENABLED" -v churn_half_life="$CHURN_HALF_LIFE" \
		-v ipv4_active="${STACK_IPV4_ACTIVE:-1}" -v ipv6_active="${STACK_IPV6_ACTIVE:-0}" '
	function split_fields(input_text, output_fields,    working_text) {
		working_text = input_text
		sub(/^[ \t]+/, "", working_text)
		sub(/[ \t]+$/, "", working_text)
		if (working_text == "") return 0
		gsub(/[ \t]+/, " ", working_text)
		return split(working_text, output_fields, " ")
	}
	function integer_value(input_text, default_value,    working_text) {
		working_text = input_text
		sub(/^[ \t]+/, "", working_text)
		sub(/[ \t]+$/, "", working_text)
		if (working_text ~ /^-?[0-9]+$/) return working_text + 0
		return default_value + 0
	}
	function load_state_and_pool(    input_line, fields, field_count, state_key) {
		if (state_file != "") {
			while ((getline input_line < state_file) > 0) {
				field_count = split_fields(input_line, fields)
				if (field_count >= 2 && !(fields[1] in state_ip_by_key)) state_ip_by_key[fields[1]] = fields[2]
			}
			close(state_file)
		}
		if (pool_file != "") {
			while ((getline input_line < pool_file) > 0) {
				field_count = split_fields(input_line, fields)
				if (field_count >= 1 && !(fields[1] in pool_count_by_key)) pool_count_by_key[fields[1]] = field_count - 1
			}
			close(pool_file)
		}
	}
	function load_record(record_key, wanted_ip,    record_path, input_line, fields, field_count, line_key, line_rest, space_index, record_opened, in_score_section, found_score) {
		record_interval = initial_interval
		record_volume_count = 0
		record_volume_window = 0
		record_churn_score = "0"
		record_churn_updated = "0"
		record_churn_mode = "neutral"
		record_score_value = 0
		record_opened = 0
		in_score_section = 0
		found_score = 0
		record_path = record_directory "/" record_key
		while ((getline input_line < record_path) > 0) {
			record_opened = 1
			if (input_line == "") continue
			if (in_score_section) {
				if (!found_score && wanted_ip != "") {
					field_count = split_fields(input_line, fields)
					if (field_count >= 4 && fields[1] == wanted_ip) {
						record_score_value = integer_value(fields[4], 0)
						found_score = 1
					}
				}
				continue
			}
			space_index = index(input_line, " ")
			if (space_index > 0) {
				line_key = substr(input_line, 1, space_index - 1)
				line_rest = substr(input_line, space_index + 1)
			} else {
				line_key = input_line
				line_rest = ""
			}
			if (line_key == "score") {
				in_score_section = 1
				continue
			}
			if (line_key == "iv") {
				record_interval = line_rest
			} else if (line_key == "vol") {
				field_count = split_fields(line_rest, fields)
				if (field_count >= 1) record_volume_count = fields[1]
				if (field_count >= 2) record_volume_window = fields[2]
			} else if (line_key == "churn") {
				field_count = split_fields(line_rest, fields)
				if (field_count >= 1) record_churn_score = fields[1]
				if (field_count >= 2) record_churn_updated = fields[2]
				if (field_count >= 4) record_churn_mode = fields[4]
			}
		}
		if (record_opened) close(record_path)
		record_interval = integer_value(record_interval, initial_interval)
		record_volume_count = integer_value(record_volume_count, 0)
		record_volume_window = integer_value(record_volume_window, 0)
	}
	function churn_decay_value(updated_value, score_value,    half_life_seconds, elapsed_seconds, decayed_score) {
		if (churn_enabled + 0 != 1) return "0"
		if (updated_value == "0" || updated_value == "" || updated_value !~ /^-?[0-9]+$/) return "0"
		half_life_seconds = churn_half_life + 0
		if (half_life_seconds <= 0) half_life_seconds = 1
		elapsed_seconds = current_time - (updated_value + 0)
		if (elapsed_seconds < 0) elapsed_seconds = 0
		decayed_score = (score_value + 0) * exp(-elapsed_seconds * log(2) / half_life_seconds)
		return sprintf("%.1f", decayed_score)
	}
	function normalize_churn_mode(candidate_mode) {
		if (candidate_mode == "low" || candidate_mode == "neutral" || candidate_mode == "high") return candidate_mode
		return "neutral"
	}
	BEGIN {
		load_state_and_pool()
		while ((getline config_line < config_file) > 0) {
			split(config_line, config_fields, "|")
			host_name = config_fields[1]
			probe_url = config_fields[2]
			if (host_name == "" || substr(host_name, 1, 1) == "#" || host_name ~ /[^A-Za-z0-9._-]/ || probe_url == "") continue

			ipv4_pinned_ip = (host_name in state_ip_by_key) ? state_ip_by_key[host_name] : ""
			load_record(host_name, ipv4_pinned_ip)
			ipv4_score = (ipv4_pinned_ip != "") ? record_score_value : 0
			if (churn_enabled + 0 == 1) {
				ipv4_churn_mode = normalize_churn_mode(record_churn_mode)
				ipv4_churn_value = churn_decay_value(record_churn_updated, record_churn_score)
			} else {
				ipv4_churn_mode = "neutral"
				ipv4_churn_value = "0"
			}
			ipv4_interval = integer_value(record_interval, initial_interval)
			ipv4_pool_count = (host_name in pool_count_by_key) ? pool_count_by_key[host_name] : 0
			ipv4_volume_count = integer_value(record_volume_count, 0)
			ipv4_volume_window = integer_value(record_volume_window, 0)
			ipv4_switches = ((current_time - ipv4_volume_window) > 3600) ? 0 : ipv4_volume_count

			ipv6_pinned_ip = ""
			ipv6_score = 0
			ipv6_churn_mode = "neutral"
			ipv6_churn_value = "0"
			ipv6_status = "off"
			ipv6_record_key = host_name "@6"
			if (ipv6_active + 0 == 1) ipv6_pinned_ip = (ipv6_record_key in state_ip_by_key) ? state_ip_by_key[ipv6_record_key] : ""
			load_record(ipv6_record_key, ipv6_pinned_ip)
			ipv6_interval = integer_value(record_interval, initial_interval)
			ipv6_pool_count = (ipv6_record_key in pool_count_by_key) ? pool_count_by_key[ipv6_record_key] : 0
			ipv6_volume_count = integer_value(record_volume_count, 0)
			ipv6_volume_window = integer_value(record_volume_window, 0)
			ipv6_switches = ((current_time - ipv6_volume_window) > 3600) ? 0 : ipv6_volume_count
			if (ipv6_active + 0 == 1) {
				ipv6_score = (ipv6_pinned_ip != "") ? record_score_value : 0
				if (churn_enabled + 0 == 1) {
					ipv6_churn_mode = normalize_churn_mode(record_churn_mode)
					ipv6_churn_value = churn_decay_value(record_churn_updated, record_churn_score)
				}
				ipv6_status = snap_status
			}

			if (ipv4_active + 0 == 1 || ipv6_active + 0 != 1) {
				base_pinned_ip = ipv4_pinned_ip
				base_score = ipv4_score
				base_churn_mode = ipv4_churn_mode
				base_churn_value = ipv4_churn_value
			} else {
				base_pinned_ip = ipv6_pinned_ip
				base_score = ipv6_score
				base_churn_mode = ipv6_churn_mode
				base_churn_value = ipv6_churn_value
			}

			printf "{\"h\":\"%s\",\"st\":\"%s\",\"ip\":\"%s\",\"n\":0,\"c\":0,\"sc\":%s,\"iv\":%s,\"po\":%s,\"v\":%s,\"ts\":%s,\"ch\":\"%s\",\"cv\":%s,\"st6\":\"%s\",\"ip6\":\"%s\",\"n6\":0,\"c6\":0,\"sc6\":%s,\"iv6\":%s,\"po6\":%s,\"v6\":%s,\"ts6\":%s,\"ch6\":\"%s\",\"cv6\":%s}\n", \
				host_name, snap_status, base_pinned_ip, base_score, \
				ipv4_interval, ipv4_pool_count, ipv4_switches, current_time, base_churn_mode, base_churn_value, \
				ipv6_status, ipv6_pinned_ip, ipv6_score, ipv6_interval, \
				ipv6_pool_count, ipv6_switches, current_time, ipv6_churn_mode, ipv6_churn_value
		}
		close(config_file)
	}
	' > "$STATUS.tmp" 2>/dev/null
	if [ -s "$STATUS.tmp" ]; then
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
		record_use "$host"; mode_val=off; record_dirty=1
		sc_score "$host" off
		if log_gate "$host.single_stable" 3600; then
			log_at info edge.single_stable "$host: single ip stable at ${IV_MAX}s, scoring paused"
		fi
		return 0
	fi
	# 轮转测速：每轮最多尝试 MEASURE_BATCH 个，游标按「已尝试数」推进（失败也推进），
	# 保证测速失败的 IP 不会被跳过、整个池几轮内都过一遍
	record_use "$host"; cursor=$(num "$cursor_val" 0)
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
	cursor_val=$(( (cursor + measured_count) % count )); record_dirty=1
	score_mode "$host" >/dev/null; score_mode_name="$SCORE_MODE_RESULT"     # 测速之后才定模式：要看本轮新鲜的速度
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
opt_switch() { # host url mode
	host="$1"; probe_url="$2"; mode="$3"; current_ip=$(state_get "$host")
	[ -z "$current_ip" ] && return 0
	current_score_value=$(num "$(sc_field "$host" "$current_ip" 4)" 0)
	[ "$current_score_value" -lt 0 ] && return 0        # 不评分状态，不折腾
	best_ip=""
	if [ "$mode" = rank ]; then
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
	log_at notice edge.optimize "optimize $host: $current_ip($current_score_value) -> $best_ip"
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

	record_use "$host"
	ROUND=$(( $(num "$round_val" 0) + 1 ))
	round_val=$ROUND
	record_dirty=1
	is_score_round=0
	[ $(( ROUND % SCORE_EVERY )) -eq 0 ] && is_score_round=1
	# 每轮一次：衰减变动分并按滞回/驻留更新档位（中性档行为与未引入变动分前一致）
	churn_update "$host" >/dev/null; churn_mode_now="$CHURN_MODE_RESULT"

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
					''|*[!0-9]*)
						batch_size="$PROBE_PARALLEL_LARGE_FALLBACK"
						if log_gate rnd_fallback 3600; then
							log_at warn edge.random_fallback "rnd unavailable (check /usr/libexec/net-lib.sh and $URANDOM_DEV), using fallback batch size $batch_size"
						fi
						;;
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
			log_at notice edge.pinned "pinned $host -> $found_ip"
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
				log_at notice edge.pinned "pinned $host -> $found_ip (doh, new probed $doh_probed_count)"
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
					record_use "$host"; skip_val=$(( NOW + BACKOFF )); record_dirty=1
					state_del "$host"
					hosts_dirty=1
					log_at warn edge.all_fail "ALL-FAIL $host after $fail_rounds_now rounds: unpinned, fallback upstream; backoff ${BACKOFF}s"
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

# ---- 网络栈检测（IPv4 单栈 / IPv6 单栈 / 双栈）----
# 状态文件（默认 /etc/edge-dns.stack，overlay 闪存）：一行 `mode next_detect_ts fail_count`
#   mode ∈ ipv4 | ipv6 | dual | none
# 首次开机（tmpfs 运行标记 stack.booted 不存在）立即检测；检测到 IPv6 后下一次排在每天 04:00；
# 检测不到 IPv6（或探测失败）按指数退避重试：base、2×base、4×base…上限最大 30 天一次。
stack_apply_mode() { # mode
	STACK_MODE="$1"
	STACK_IPV4_ACTIVE=0
	STACK_IPV6_ACTIVE=0
	case "$STACK_MODE" in
		ipv4) STACK_IPV4_ACTIVE=1 ;;
		ipv6) [ "$IPV6_ENABLED" = 1 ] && STACK_IPV6_ACTIVE=1 ;;
		dual)
			STACK_IPV4_ACTIVE=1
			[ "$IPV6_ENABLED" = 1 ] && STACK_IPV6_ACTIVE=1
			;;
	esac
}

stack_load() {
	STACK_MODE=""
	STACK_NEXT_DETECT=0
	STACK_FAIL_COUNT=0
	if [ -f "$STACK_FILE" ]; then
		read -r STACK_MODE STACK_NEXT_DETECT STACK_FAIL_COUNT < "$STACK_FILE" 2>/dev/null || true
	fi
	case "$STACK_MODE" in
		ipv4|ipv6|dual|none) ;;
		*) STACK_MODE="" ;;
	esac
	STACK_NEXT_DETECT=$(num "$STACK_NEXT_DETECT" 0)
	STACK_FAIL_COUNT=$(num "$STACK_FAIL_COUNT" 0)
	stack_apply_mode "$STACK_MODE"
}

stack_save() {
	stack_file_dir="${STACK_FILE%/*}"
	[ "$stack_file_dir" != "$STACK_FILE" ] && mkdir -p "$stack_file_dir" 2>/dev/null
	printf '%s %s %s\n' "$STACK_MODE" "$STACK_NEXT_DETECT" "$STACK_FAIL_COUNT" > "$STACK_FILE.tmp" 2>/dev/null \
		&& mv "$STACK_FILE.tmp" "$STACK_FILE" 2>/dev/null
}

stack_detect_due() {
	[ "$STACK_FORCE_DETECT" = 1 ] && return 0
	[ -f "$RUN/stack.booted" ] || return 0
	[ -z "$STACK_MODE" ] && return 0
	[ "$NOW" -ge "$(num "$STACK_NEXT_DETECT" 0)" ] && return 0
	return 1
}

# 下一个本地 04:00 的 epoch 秒（基于当前时区的时分秒换算，不依赖 busybox date -d）
stack_next_four_am() {
	stack_hour=$(date +%H); stack_hour=${stack_hour#0}; [ -z "$stack_hour" ] && stack_hour=0
	stack_minute=$(date +%M); stack_minute=${stack_minute#0}; [ -z "$stack_minute" ] && stack_minute=0
	stack_second=$(date +%S); stack_second=${stack_second#0}; [ -z "$stack_second" ] && stack_second=0
	stack_seconds_today=$(( stack_hour * 3600 + stack_minute * 60 + stack_second ))
	stack_target_seconds=14400
	if [ "$stack_seconds_today" -lt "$stack_target_seconds" ]; then
		stack_delta_seconds=$(( stack_target_seconds - stack_seconds_today ))
	else
		stack_delta_seconds=$(( 86400 - stack_seconds_today + stack_target_seconds ))
	fi
	echo $(( NOW + stack_delta_seconds ))
}

stack_detect_once() {
	if [ -n "$STACK_FAKE" ]; then
		case "$STACK_FAKE" in
			ipv4|ipv6|dual|none) echo "$STACK_FAKE" ;;
			*) echo none ;;
		esac
		return 0
	fi
	stack_has_ipv4=0
	stack_has_ipv6=0
	if ip -4 route show default 2>/dev/null | grep -q '^default' \
		&& ip -4 addr show scope global 2>/dev/null | grep -q 'inet '; then
		stack_has_ipv4=1
	fi
	if ip -6 route show default 2>/dev/null | grep -q '^default' \
		&& ip -6 addr show scope global 2>/dev/null | grep -q 'inet6 '; then
		stack_has_ipv6=1
	fi
	if [ "$stack_has_ipv4" = 1 ] && [ "$stack_has_ipv6" = 1 ]; then
		echo dual
	elif [ "$stack_has_ipv6" = 1 ]; then
		echo ipv6
	elif [ "$stack_has_ipv4" = 1 ]; then
		echo ipv4
	else
		echo none
	fi
}

stack_detect_run() {
	previous_mode="$STACK_MODE"
	detected_mode=$(stack_detect_once)
	stack_apply_mode "$detected_mode"
	case "$detected_mode" in
		ipv6|dual)
			STACK_FAIL_COUNT=0
			STACK_NEXT_DETECT=$(stack_next_four_am)
			;;
		*)
			STACK_FAIL_COUNT=$(( $(num "$STACK_FAIL_COUNT" 0) + 1 ))
			stack_backoff_base=$(num "$IPV6_DETECT_BACKOFF_BASE" 600)
			[ "$stack_backoff_base" -lt 1 ] && stack_backoff_base=1
			stack_backoff_max=$(num "$IPV6_DETECT_BACKOFF_MAX" 2592000)
			[ "$stack_backoff_max" -lt "$stack_backoff_base" ] && stack_backoff_max="$stack_backoff_base"
			stack_backoff="$stack_backoff_base"
			stack_attempt=1
			while [ "$stack_attempt" -lt "$STACK_FAIL_COUNT" ] && [ "$stack_backoff" -lt "$stack_backoff_max" ]; do
				stack_backoff=$(( stack_backoff * 2 ))
				[ "$stack_backoff" -gt "$stack_backoff_max" ] && stack_backoff="$stack_backoff_max"
				stack_attempt=$(( stack_attempt + 1 ))
			done
			STACK_NEXT_DETECT=$(( NOW + stack_backoff ))
			;;
	esac
	stack_save
	mkdir -p "$RUN" 2>/dev/null
	: > "$RUN/stack.booted"
	previous_ipv6_active=0
	case "$previous_mode" in ipv6|dual) [ "$IPV6_ENABLED" = 1 ] && previous_ipv6_active=1 ;; esac
	if [ "$previous_ipv6_active" != "$STACK_IPV6_ACTIVE" ]; then
		STACK_CHANGED=1
	fi
	log "stack detect: $detected_mode (previous ${previous_mode:-unset}), next check in $(( STACK_NEXT_DETECT - NOW ))s, fail_count=$STACK_FAIL_COUNT"
}

# ---- 命令行参数 ----
CHECK_CONFIG=0
case "${1:-}" in
	--check-config) CHECK_CONFIG=1 ;;
	--version) printf 'edge-dns.sh — EdgeDNS module (gh-campus-network)\n'; exit 0 ;;
	-h|--help)
		printf 'usage: %s [--check-config|--version]\n' "$0"
		printf '  (无参数)       执行一轮探测与维护（cron 调用）\n'
		printf '  --check-config 只读校验配置并打印生效参数，不改任何文件\n'
		exit 0
		;;
	'') ;;
	*) printf 'usage: %s [--check-config|--version]\n' "$0" >&2; exit 2 ;;
esac

# 只读配置自检：打印生效参数并检查明显写错的数值/conf 行；有任何错误返回非 0。
check_config() {
	cc_errors=0
	cc_fail() { printf 'ERROR: %s\n' "$*"; cc_errors=$((cc_errors + 1)); }
	cc_num() { # name value min max
		case "$2" in ''|*[!0-9]*) cc_fail "$1=$2 is not a non-negative integer"; return 1 ;; esac
		if [ -n "$3" ] && [ "$2" -lt "$3" ]; then cc_fail "$1=$2 < min $3"; return 1; fi
		if [ -n "$4" ] && [ "$2" -gt "$4" ]; then cc_fail "$1=$2 > max $4"; return 1; fi
		return 0
	}
	cc_num PROBE_TIMEOUT "$PROBE_TIMEOUT" 1 60
	cc_num PROBE_BATCH "$PROBE_BATCH" 1 256
	cc_num PROBE_COOLDOWN_MIN "$PROBE_COOLDOWN_MIN" 0 60
	cc_num PROBE_COOLDOWN_MAX "$PROBE_COOLDOWN_MAX" 0 120
	cc_num DOH_BUDGET_PCT "$DOH_BUDGET_PCT" 1 100
	cc_num DOH_NO_NEW_LIMIT "$DOH_NO_NEW_LIMIT" 1 20
	cc_num MEASURE_TIMEOUT "$MEASURE_TIMEOUT" 1 120
	cc_num MEASURE_BATCH "$MEASURE_BATCH" 1 64
	cc_num MEAS_FAIL_MAX "$MEAS_FAIL_MAX" 0 20
	cc_num SCORE_EVERY "$SCORE_EVERY" 1 100000
	cc_num FAIL_ROUNDS "$FAIL_ROUNDS" 1 100
	cc_num BACKOFF "$BACKOFF" 1 86400
	cc_num POOL_MIN "$POOL_MIN" 1 64
	cc_num POOL_MAX "$POOL_MAX" 1 64
	cc_num POOL_GROW "$POOL_GROW" 1 64
	cc_num SEED_MAX "$SEED_MAX" 1 64
	cc_num DOH_SEED_MAX "$DOH_SEED_MAX" 1 64
	cc_num OVERFLOW_SHRINK "$OVERFLOW_SHRINK" 1 64
	cc_num SHRINK_ROUNDS "$SHRINK_ROUNDS" 1 100
	cc_num MULTI_A_MAX_AGE "$MULTI_A_MAX_AGE" 0 86400
	cc_num HOSTS_SYNC_INTERVAL "$HOSTS_SYNC_INTERVAL" 0 86400
	cc_num LOG_MAX_BYTES "$LOG_MAX_BYTES" 1024 10485760
	[ "$POOL_MIN" -le "$POOL_MAX" ] 2>/dev/null || cc_fail "POOL_MIN=$POOL_MIN > POOL_MAX=$POOL_MAX"
	[ "$PROBE_COOLDOWN_MIN" -le "$PROBE_COOLDOWN_MAX" ] 2>/dev/null ||
		cc_fail "PROBE_COOLDOWN_MIN=$PROBE_COOLDOWN_MIN > PROBE_COOLDOWN_MAX=$PROBE_COOLDOWN_MAX"
	printf 'edge-dns check-config\n'
	printf '  paths: conf=%s hosts=%s state=%s pool=%s run=%s stack=%s\n' \
		"$CONF" "$HOSTS" "$STATE" "$POOL" "$RUN" "$STACK_FILE"
	printf '  probe: timeout=%ss batch=%s cooldown=%s-%ss parallel=small<=%s(%s)/large=%s-%s(fallback %s)\n' \
		"$PROBE_TIMEOUT" "$PROBE_BATCH" "$PROBE_COOLDOWN_MIN" "$PROBE_COOLDOWN_MAX" \
		"$PROBE_PARALLEL_SMALL_MAX" "$PROBE_PARALLEL_SMALL_BATCH" \
		"$PROBE_PARALLEL_LARGE_MIN" "$PROBE_PARALLEL_LARGE_MAX" "$PROBE_PARALLEL_LARGE_FALLBACK"
	printf '  pool: min=%s max=%s grow=%s seed=%s doh_seed=%s overflow_shrink=%s multi_max=%s\n' \
		"$POOL_MIN" "$POOL_MAX" "$POOL_GROW" "$SEED_MAX" "$DOH_SEED_MAX" "$OVERFLOW_SHRINK" "$POOL_MULTI_MAX"
	printf '  score: every=%s weights=%s:%s neutral=%s rank_min=%s measure_batch=%s\n' \
		"$SCORE_EVERY" "$W_LAT" "$W_SPD" "$NEUTRAL_SCORE" "$SCORE_RANK_MIN" "$MEASURE_BATCH"
	printf '  fail: rounds=%s backoff=%ss\n' "$FAIL_ROUNDS" "$BACKOFF"
	printf '  ipv6: enabled=%s backoff=%s-%ss\n' "$IPV6_ENABLED" "$IPV6_DETECT_BACKOFF_BASE" "$IPV6_DETECT_BACKOFF_MAX"
	printf '  hosts: multi_a_max_age=%s sync_interval=%ss\n' "$MULTI_A_MAX_AGE" "$HOSTS_SYNC_INTERVAL"
	if [ ! -r "$CONF" ]; then
		cc_fail "conf not readable: $CONF"
	else
		cc_good=0; cc_bad=0
		while IFS='|' read -r cc_host cc_url cc_cands cc_measure; do
			case "$cc_host" in ''|\#*) continue ;; esac
			case "$cc_host" in
				*[!A-Za-z0-9._-]*) cc_fail "invalid host in conf: $cc_host"; cc_bad=$((cc_bad + 1)); continue ;;
			esac
			if [ -z "$cc_url" ]; then
				cc_fail "bad conf line for $cc_host (need probe url)"; cc_bad=$((cc_bad + 1)); continue
			fi
			if [ -n "$cc_cands" ]; then
				for cc_ip in $cc_cands; do
					case "$cc_ip" in
						*[!0-9a-fA-F:.]*) cc_fail "$cc_host: invalid candidate ip $cc_ip"; cc_bad=$((cc_bad + 1)) ;;
					esac
				done
			fi
			cc_good=$((cc_good + 1))
		done < "$CONF"
		printf '  conf: %s (%s hosts, %s bad lines)\n' "$CONF" "$cc_good" "$cc_bad"
	fi
	printf 'result: %s error(s)\n' "$cc_errors"
	[ "$cc_errors" -eq 0 ]
}

# 未知 EDNS_* 环境变量提醒：值写错变量名时旧版静默忽略，这里记一条 warn（不中断运行）。
warn_unknown_edns_env() {
	unknown_env_check=$(env 2>/dev/null | sed -n 's/^\(EDNS_[A-Z0-9_]*\)=.*/\1/p' | sort -u)
	[ -n "$unknown_env_check" ] || return 0
	known_env_check=$(sed -n 's/.*\(EDNS_[A-Z0-9_]*\).*/\1/p' "$0" 2>/dev/null | sort -u)
	for unknown_env_key in $unknown_env_check; do
		printf '%s\n' "$known_env_check" | grep -qx "$unknown_env_key" ||
			log_at warn edge.unknown_env "unknown environment variable $unknown_env_key ignored (typo?)"
	done
}

if [ "$CHECK_CONFIG" = 1 ]; then
	check_config
	exit $?
fi
warn_unknown_edns_env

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

trap '
	for batch_kill_pid in $PROBE_BATCH_PIDS; do kill "$batch_kill_pid" 2>/dev/null; done
	rm -rf "$LOCK" "$RUN/probe-batch.$$" 2>/dev/null
	PROBE_BATCH_PIDS=""
' EXIT INT TERM HUP

# 先读缓存的网络栈结果（检测本身在确认有网之后执行），夜间/无网静默也要用它区分 v4/v6 字段
stack_load

# 夜间静默（默认关；需要"整夜零周期流量"时设 EDNS_NIGHT_QUIET=00-07，见 reference/edge-dns.md §6.2）
if [ -n "$NIGHT_QUIET" ]; then
	h="$(date +%H)"
	lo=${NIGHT_QUIET%-*}; hi=${NIGHT_QUIET#*-}
	lo=$(num "$lo" 0); hi=$(num "$hi" 0)
	if [ "$lo" -le "$hi" ]; then
		[ "$h" -ge "$lo" ] && [ "$h" -le "$hi" ] && { status_silent_all silent; exit 0; }
	else
		{ [ "$h" -ge "$lo" ] || [ "$h" -le "$hi" ]; } && { status_silent_all silent; exit 0; }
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
		   ip route 2>/dev/null | grep -q '^default' || \
		   ip -6 route show default 2>/dev/null | grep -q '^default'; then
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

# 处理单个地址族节点（IPv4 节点键=域名，IPv6 节点键=域名@6）。
# 首次播撒/自愈/退避/DoH 建池/节拍/探测评分与旧版完全一致，只是全部按节点键隔离。
process_node() { # host node_key probe_url config_cands measure_url
	process_host="$1"; process_key="$2"; process_url="$3"; process_cands="$4"; process_measure_url="$5"
	pool_prime "$process_key"
	state_prime "$process_key"

	# 首次见到：用 conf 中属于该地址族的候选播种；超过 SEED_MAX 只取前几个，超出 POOL_MAX 的交给溢出规则
	if [ -z "$(pool_get "$process_key")" ] && [ -n "$process_cands" ]; then
		process_seed=$(family_candidates "$process_key" "$process_cands" | head -n "$SEED_MAX" | tr '\n' ' ')
		process_seed=$(echo $process_seed)
		if [ -n "$process_seed" ]; then
			pool_set "$process_key" "$process_seed"
			for process_ip in $process_seed; do sc_add "$process_key" "$process_ip"; done
			log "pool seeded $process_key ($(wcount "$process_seed") ip)"
			say "pool seeded $process_key ($(wcount "$process_seed") ip)"
		fi
	fi
	record_use "$process_key"
	# 自愈：当前钉住的地址必须在池内，否则 hosts（按池生成）会漏掉它
	process_pinned=$(state_get "$process_key")
	if [ -n "$process_pinned" ]; then
		case " $(pool_get "$process_key") " in
			*" $process_pinned "*) ;;
			*)
				pool_set "$process_key" "$process_pinned $(pool_get "$process_key")"
				sc_add "$process_key" "$process_pinned"
				hosts_dirty=1
				log "pool heal $process_key +$process_pinned (pinned ip missing from pool)"
				;;
		esac
	fi
	sc_sync "$process_key" 2>/dev/null

	# 退避期不探测：面板保持「直连」，这是退避的语义，不是"此刻刚探过"
	process_skip_until="$skip_val"
	if [ -n "$process_skip_until" ] && [ "$NOW" -lt "$(num "$process_skip_until" 0)" ]; then
		status_emit "$process_key" unpinned "" 0 0
		HOST_UPDATED=1
		return 0
	fi
	[ -n "$process_skip_until" ] && { skip_val=""; record_dirty=1; }

	# 首次见到且 conf 候选留空：按正常流程向 DoH 双源询问解析建池
	# （去重后最多 DOH_SEED_MAX 个）；各源都没有该地址族记录不算错误，按直连展示，
	# 下一轮按正常节拍再问（不设额外退避）
	if [ -z "$(pool_get "$process_key")" ]; then
		process_seed=$(pool_seed_from_doh "$process_key" | head -n "$DOH_SEED_MAX" | tr '\n' ' ')
		process_seed=$(echo $process_seed)
		if [ -n "$process_seed" ]; then
			pool_set "$process_key" "$process_seed"
			for process_ip in $process_seed; do sc_add "$process_key" "$process_ip"; done
			log "pool seeded $process_key ($(wcount "$process_seed") ip)"
			say "pool seeded $process_key ($(wcount "$process_seed") ip)"
		else
			if node_is_ipv6 "$process_key"; then
				process_record_name="AAAA"
			else
				process_record_name="A"
			fi
			log_at warn edge.pool_seed_empty "pool seed empty $process_key (DoH sources gave no $process_record_name record; unpinned)"
			status_emit "$process_key" unpinned "" 0 0
			sched_next "$process_key"
			HOST_UPDATED=1
			return 0
		fi
	fi

	# 节拍：没到点就保持上一轮片段，不动 hosts、不探测
	sched_due "$process_key" || return 0

	round_one "$process_key" "$process_url" "$process_measure_url"
	HOST_UPDATED=1
	return 0
}

[ -f "$CONF" ] || {
	if log_gate missing_conf 3600; then
		log_at err edge.missing_conf "missing $CONF"
	fi
	exit 1
}
[ -f "$STATE" ] || : > "$STATE"
[ -f "$POOL" ] || : > "$POOL"
mkdir -p "$RECDIR" 2>/dev/null
# 旧版按字段分目录的运行期状态（tmpfs）不再使用，启动时清理；
# 只删位于本次运行目录内的旧目录，避免误删自定义到别处的路径。
for legacy_runtime_dir in "$SCOREDIR" "$ROUNDDIR" "$SCHEDDIR" "$IVDIR" "$CURSORDIR" "$VOLDIR" \
	"$STDIR" "$MODEDIR" "$OKDIR" "$CHURNDIR" "$SKIPDIR" "$STFAMDIR"; do
	case "$legacy_runtime_dir" in
		"$RUN"/*)
			[ -d "$legacy_runtime_dir" ] && rm -rf "$legacy_runtime_dir" 2>/dev/null
			;;
	esac
done
if [ "$FAILDIR" = "/tmp/edge-dns-fail" ] && [ -d "$FAILDIR" ]; then
	rm -rf "$FAILDIR" 2>/dev/null
fi
rm -f "$SCORE_SCRATCH" "$SCORE_SCRATCH_OUT" 2>/dev/null
rm -f "$STATE.tmp" "$HOSTS.tmp" "$POOL.tmp" "$STATUS.tmp"
: > "$STATUS.tmp"

hosts_dirty=0
STACK_CHANGED=0
# 首次开机 / 每天 04:00 / 退避到点才重新检测网络栈；其余轮次复用上次结果
if stack_detect_due; then
	stack_detect_run
fi
[ "$STACK_CHANGED" = 1 ] && hosts_dirty=1

while IFS='|' read -r config_host config_url config_cands config_measure_url; do
	case "$config_host" in ''|\#*) continue ;; esac
	# 域名要原样写进面板 JSON，出现别的字符直接跳过（配置写错时记日志，不污染页面）
	case "$config_host" in *[!A-Za-z0-9._-]*)
		if log_gate invalid_host 3600; then
			log_at warn edge.invalid_host "skip invalid host: $config_host"
		fi
		continue
		;;
	esac
	# 探测 URL 必填；候选 IP 可留空（出厂预置清单只写域名|探测URL，首次见到时自动问 DoH 建池）
	if [ -z "$config_url" ]; then
		if log_gate bad_conf_line 3600; then
			log_at warn edge.bad_conf_line "skip bad conf line for $config_host (need probe url)"
		fi
		continue
	fi
	# 首次启用时域名多（预置清单 900+），一轮可能超过残留锁的 10 分钟窗口；
	# 每处理一个域名刷新锁时间戳，避免下一分钟 cron 把运行中的锁误判成残留锁后并发接管
	date +%s > "$LOCK/ts" 2>/dev/null

	HOST_UPDATED=0
	[ "$STACK_CHANGED" = 1 ] && HOST_UPDATED=1
	host_node_keys=""
	[ "$STACK_IPV4_ACTIVE" = 1 ] && host_node_keys="$config_host"
	[ "$STACK_IPV6_ACTIVE" = 1 ] && host_node_keys="${host_node_keys:+$host_node_keys }${config_host}@6"
	if [ -z "$host_node_keys" ]; then
		status_emit "$config_host" unpinned "" 0 0
		HOST_UPDATED=1
	else
		for host_node_key in $host_node_keys; do
			process_node "$config_host" "$host_node_key" "$config_url" "$config_cands" "$config_measure_url"
		done
	fi
	if [ "$HOST_UPDATED" = 1 ]; then
		status_publish "$config_host"
	else
		status_replay "$config_host"
	fi
done < "$CONF"
record_save

# 只有完整跑完一轮才替换：脚本被中断时面板继续显示上一轮，而不是半截数据
mv "$STATUS.tmp" "$STATUS"

# 清理 conf 里已删除的域名
if [ -s "$STATE" ]; then
	cp "$STATE" "$STATE.scan"
	while read -r h ip; do
		[ -z "$h" ] && continue
		scan_hostname=$(node_hostname "$h")
		if ! grep -q "^$scan_hostname|" "$CONF" 2>/dev/null; then
			state_del "$h"; hosts_dirty=1
			record_delete "$h"
			log "unpinned $h (removed from conf)"
		fi
	done < "$STATE.scan"
	rm -f "$STATE.scan"
fi
if [ -s "$POOL" ]; then
	cp "$POOL" "$POOL.scan"
	while read -r h rest; do
		[ -z "$h" ] && continue
		scan_hostname=$(node_hostname "$h")
		if ! grep -q "^$scan_hostname|" "$CONF" 2>/dev/null; then
			pool_set "$h" ""
			record_delete "$h"
			log "pool dropped $h (removed from conf)"
		fi
	done < "$POOL.scan"
	rm -f "$POOL.scan"
fi
# 配置里删掉的域名：清掉它残留的记录文件（v4/v6 都清，避免重新加入时显示旧状态）
if [ -d "$RECDIR" ]; then
	for state_fragment_file in "$RECDIR"/*; do
		[ -f "$state_fragment_file" ] || continue
		state_fragment_host="${state_fragment_file##*/}"
		case "$state_fragment_host" in *@6) state_fragment_host=${state_fragment_host%@6} ;; esac
		grep -q "^$state_fragment_host|" "$CONF" 2>/dev/null || rm -f "$state_fragment_file"
	done
fi

# hosts 与 state/pool 不一致时重建（防手工改文件造成漂移）
# 期望内容 = 每个已钉住域名 × 池内全部 IP，按排序后集合比较（顺序不敏感）
# 本轮自己改过池/state（hosts_dirty=1）时 hosts 本来就待重建，不再误报成外部漂移
if [ "$hosts_dirty" != 1 ] && [ -s "$STATE" ]; then
	if ! awk -v ipv4_active="${STACK_IPV4_ACTIVE:-1}" -v ipv6_active="${STACK_IPV6_ACTIVE:-0}" '
		NR == FNR {
			node_key = $1; hostname = node_key
			is_ipv6_node = sub(/@6$/, "", hostname)
			if (is_ipv6_node && ipv6_active != 1) next
			if (!is_ipv6_node && ipv4_active != 1) next
			state_pair[hostname SUBSEP $2] = 1
			next
		}
		NF == 2 { hosts_pair[$2 SUBSEP $1] = 1 }
		END {
			for (pair in state_pair) if (!(pair in hosts_pair)) exit 1
			for (pair in hosts_pair) if (!(pair in state_pair)) exit 1
			exit 0
		}' "$STATE" "$HOSTS" 2>/dev/null; then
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

record_save
rm -f "$SCORE_SCRATCH" "$SCORE_SCRATCH_OUT" 2>/dev/null
exit 0
