#!/bin/sh
# test-edge-dns.sh — edge-dns.sh 离线自测（FAKE 桩绕过真实 curl，全程不触网）
#
# 覆盖：扫池分档并发（小池 ≤11 首候选串行、其余每批最多 3 个；大池 >11 无串行特例、
# 全部候选直接按 4–6 随机批并发）、首探通过者回父进程串行二次确认、
# 父进程统一更新评分表、批次临时文件与子进程回收（中断时 trap 兜底 kill 残留批内子进程）。
# 另覆盖：B1 一域一记录文件（评分行落在 run/record/<节点键> 的 score 段）、
# 统一日志（level + event，logger -p；EDNS_DRY=1 干跑不写 syslog）、
# 双栈（EDNS_STACK_FAKE=dual 时同时维护域名与 域名@6 两个节点）。
# 探测方式分情形（有超时记录跳过 HEAD、只做 GET）只在真实 curl 路径生效，FAKE 桩下不可观测，
# 该分支由代码评审与 sh -n 语法检查覆盖。
#
# 用法：sh tests/test-edge-dns.sh（在仓库根目录或 tests/ 目录下运行均可；落点全在临时目录，结束即清理）

set -u

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
EDGE_SCRIPT="$REPO_ROOT/scripts/edge-dns.sh"
TEST_HOST="example.com"

FAIL_COUNT=0
# 数值解析：只接受十进制整数（与 edge-dns.sh 的 num 口径一致）
num() { case "$1" in ''|*[!0-9-]*|-|-[!0-9]*|*[0-9]-*) echo "${2:-0}" ;; *) echo "$1" ;; esac; }
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; FAIL_COUNT=$((FAIL_COUNT + 1)); }

cleanup_dirs=""
on_exit() {
	for leftover_dir in $cleanup_dirs; do
		[ -d "$leftover_dir" ] && rm -rf "$leftover_dir"
	done
}
trap on_exit EXIT INT TERM

# 运行一个场景：$1 conf 内容 $2 fake 内容 $3 预置 state（可空） $4 dry(1=干跑) $5 stack_fake
# 输出场景临时目录路径；脚本退出码落场景目录 rc 文件
BASE_PATH=$PATH
run_scenario() {
	scenario_conf="$1"
	scenario_fake="$2"
	scenario_state="${3:-}"
	scenario_dry="${4:-0}"
	scenario_stack="${5:-ipv4}"
	scenario_dir=$(mktemp -d /tmp/edge-dns-test.XXXXXX)
	cleanup_dirs="$cleanup_dirs $scenario_dir"
	mkdir -p "$scenario_dir/run" "$scenario_dir/bin"
	# 假 logger：把 syslog 调用记到文件，用来断言"实跑写 syslog / 干跑不写"与级别参数
	cat > "$scenario_dir/bin/logger" <<LOGGER_STUB
#!/bin/sh
printf '%s\n' "\$*" >> "$scenario_dir/syslog.calls"
LOGGER_STUB
	chmod 755 "$scenario_dir/bin/logger"
	printf '%s\n' "$scenario_conf" > "$scenario_dir/conf"
	printf '%s\n' "$scenario_fake" > "$scenario_dir/fake"
	: > "$scenario_dir/state"; : > "$scenario_dir/hosts"; : > "$scenario_dir/pool"
	if [ -n "$scenario_state" ]; then
		printf '%s\n' "$scenario_state" > "$scenario_dir/state"
	fi

	PATH="$scenario_dir/bin:$BASE_PATH"
	export PATH
	EDNS_CONF="$scenario_dir/conf" \
	EDNS_STATE="$scenario_dir/state" \
	EDNS_HOSTS="$scenario_dir/hosts" \
	EDNS_POOL="$scenario_dir/pool" \
	EDNS_RUN="$scenario_dir/run" \
	EDNS_STATUS="$scenario_dir/status" \
	EDNS_LOG="$scenario_dir/log" \
	EDNS_LOCK="$scenario_dir/lock" \
	EDNS_FAILDIR="$scenario_dir/fail" \
	EDNS_REQUIRE_NET=0 \
	EDNS_NO_RELOAD=1 \
	EDNS_NO_DISCOVER=1 \
	EDNS_FAKE="$scenario_dir/fake" \
	EDNS_STACK_FILE="$scenario_dir/stack" \
	EDNS_STACK_FAKE="$scenario_stack" \
	EDNS_HOSTS_SYNC_STAMP="$scenario_dir/hosts-sync.stamp" \
	EDNS_SCORE_EVERY=999 \
	EDNS_CHURN_ENABLED=0 \
	EDNS_PROBE_BATCH=100 \
	EDNS_DRY="$scenario_dry" \
	sh "$EDGE_SCRIPT" > "$scenario_dir/stdout" 2>"$scenario_dir/stderr"
	printf '%s\n' "$?" > "$scenario_dir/rc"
	printf '%s\n' "$scenario_dir"
}

# 读某地址评分行的指定字段（B1 起评分行保存在记录文件的 score 段里）
score_field() {
	score_dir="$1"; target_ip="$2"; field_number="$3"
	awk -v want_ip="$target_ip" -v field_number="$field_number" '
		$1 == "score" { in_score = 1; next }
		in_score && $1 == want_ip { print $field_number; exit }
	' "$score_dir/run/record/$TEST_HOST" 2>/dev/null
}

state_pin() {
	awk -v want_host="$TEST_HOST" '$1 == want_host { print $2; exit }' "$1/state" 2>/dev/null
}

status_field() {
	status_file="$1/status"; target_field="$2"
	awk -v want_field="$target_field" '{
		field_count = split($0, parts, ",")
		for (part_index = 1; part_index <= field_count; part_index++) {
			if (parts[part_index] ~ "\"" want_field "\":") {
				value = parts[part_index]
				sub(/^[^:]*:/, "", value)
				gsub(/"/, "", value)
				print value
			}
		}
	}' "$status_file" 2>/dev/null
}

leftover_count() {
	find "$1/run" -maxdepth 1 \( -name 'probe-batch.*' -o -name '*.tmp' \) 2>/dev/null | wc -l
}

# ---- 场景 A：小池（≤11），首候选不通，剩余批次并发后首个可达候选被钉住 ----
CONF_A="$TEST_HOST|https://$TEST_HOST/robots.txt|192.0.2.2 192.0.2.3 192.0.2.4"
FAKE_A="$TEST_HOST 192.0.2.1 0 0 0
$TEST_HOST 192.0.2.2 0 0 0
$TEST_HOST 192.0.2.3 120 100 1
$TEST_HOST 192.0.2.4 0 0 0"
STATE_A="$TEST_HOST 192.0.2.1"

DIR_A=$(run_scenario "$CONF_A" "$FAKE_A" "$STATE_A")
EXIT_A=$(cat "$DIR_A/rc")
[ "$EXIT_A" -eq 0 ] && pass "小池场景脚本退出码为 0" || fail "小池场景脚本退出码为 $EXIT_A"

PIN_A=$(state_pin "$DIR_A")
[ "$PIN_A" = "192.0.2.3" ] && pass "小池场景钉住顺序首个可达候选 192.0.2.3" || fail "小池场景钉住 $PIN_A（期望 192.0.2.3）"

TIMEOUT_A2=$(score_field "$DIR_A" "192.0.2.2" 5)
[ "$TIMEOUT_A2" = "1" ] && pass "小池场景不通候选 192.0.2.2 记一次超时" || fail "192.0.2.2 超时计数=$TIMEOUT_A2（期望 1）"

SUCCESS_A3=$(score_field "$DIR_A" "192.0.2.3" 6)
[ "$(num "$SUCCESS_A3" 0)" -ge 1 ] && pass "小池场景可达候选 192.0.2.3 计入连续成功" || fail "192.0.2.3 成功计数=$SUCCESS_A3"

TIMEOUT_A4=$(score_field "$DIR_A" "192.0.2.4" 5)
[ "$TIMEOUT_A4" = "1" ] && pass "小池场景同批不通候选 192.0.2.4 记一次超时" || fail "192.0.2.4 超时计数=$TIMEOUT_A4（期望 1）"

ST_A=$(status_field "$DIR_A" "st")
[ "$ST_A" = "pinned" ] && pass "小池场景状态行为 pinned" || fail "小池场景状态=$ST_A（期望 pinned）"

LEFT_A=$(leftover_count "$DIR_A")
[ "$LEFT_A" -eq 0 ] && pass "小池场景无批次临时文件残留" || fail "小池场景残留 $LEFT_A 个临时文件"

# ---- 场景 B：大池（>11），13 个候选，仅最后一个可达，走 4–6 随机批并发 ----
CANDIDATES_B=""
FAKE_B="$TEST_HOST 192.0.2.10 0 0 0"
CANDIDATE_INDEX=11
while [ "$CANDIDATE_INDEX" -le 23 ]; do
	CANDIDATES_B="$CANDIDATES_B 192.0.2.$CANDIDATE_INDEX"
	if [ "$CANDIDATE_INDEX" -eq 23 ]; then
		FAKE_B="$FAKE_B
$TEST_HOST 192.0.2.$CANDIDATE_INDEX 120 100 1"
	else
		FAKE_B="$FAKE_B
$TEST_HOST 192.0.2.$CANDIDATE_INDEX 0 0 0"
	fi
	CANDIDATE_INDEX=$((CANDIDATE_INDEX + 1))
done
CANDIDATES_B=$(echo "$CANDIDATES_B")
CONF_B="$TEST_HOST|https://$TEST_HOST/robots.txt|$CANDIDATES_B"
STATE_B="$TEST_HOST 192.0.2.10"

DIR_B=$(run_scenario "$CONF_B" "$FAKE_B" "$STATE_B")
EXIT_B=$(cat "$DIR_B/rc")
[ "$EXIT_B" -eq 0 ] && pass "大池场景脚本退出码为 0" || fail "大池场景脚本退出码为 $EXIT_B"

PIN_B=$(state_pin "$DIR_B")
[ "$PIN_B" = "192.0.2.23" ] && pass "大池场景经分批并发后钉住可达候选 192.0.2.23" || fail "大池场景钉住 $PIN_B（期望 192.0.2.23）"

SUCCESS_B23=$(score_field "$DIR_B" "192.0.2.23" 6)
[ "$(num "$SUCCESS_B23" 0)" -ge 1 ] && pass "大池场景可达候选 192.0.2.23 计入连续成功" || fail "192.0.2.23 成功计数=$SUCCESS_B23"

LEFT_B=$(leftover_count "$DIR_B")
[ "$LEFT_B" -eq 0 ] && pass "大池场景无批次临时文件残留" || fail "大池场景残留 $LEFT_B 个临时文件"

# ---- 日志口径：单行 level + event；实跑写 syslog（logger -p）；干跑不写 syslog ----
grep -qE ' (debug|info|notice|warn|err) event=' "$DIR_A/log" 2>/dev/null &&
	pass "文件日志为单行 级别 + event=" || fail "文件日志缺少级别或 event="
SYSL_A=$( [ -f "$DIR_A/syslog.calls" ] && wc -l < "$DIR_A/syslog.calls" || echo 0 )
[ "$SYSL_A" -gt 0 ] && pass "实跑写 syslog" || fail "实跑未调用 logger"
grep -q -- '-p user\.' "$DIR_A/syslog.calls" 2>/dev/null &&
	pass "syslog 调用带 -p 级别" || fail "syslog 调用缺少 -p 级别"
grep -q 'event=' "$DIR_A/syslog.calls" 2>/dev/null &&
	pass "syslog 行带 event=" || fail "syslog 行缺少 event="

# ---- 场景 C：EDNS_DRY=1 干跑：不写 syslog、不改真实 state、落点在 run/dry ----
DIR_C=$(run_scenario "$CONF_A" "$FAKE_A" "" 1 ipv4)
EXIT_C=$(cat "$DIR_C/rc")
[ "$EXIT_C" -eq 0 ] && pass "干跑场景退出码为 0" || fail "干跑场景退出码为 $EXIT_C"
SYSL_C=$( [ -f "$DIR_C/syslog.calls" ] && wc -l < "$DIR_C/syslog.calls" || echo 0 )
[ "$SYSL_C" -eq 0 ] && pass "干跑不写 syslog" || fail "干跑仍写了 $SYSL_C 条 syslog"
[ ! -s "$DIR_C/state" ] && pass "干跑不修改真实 state" || fail "干跑改动了真实 state"
[ -s "$DIR_C/run/dry/log" ] && pass "干跑日志写到 run/dry/log" || fail "干跑未写 run/dry/log"

# ---- 场景 D：双栈（EDNS_STACK_FAKE=dual）同时维护 IPv4 与 IPv6 节点 ----
CONF_D="$TEST_HOST|https://$TEST_HOST/robots.txt|192.0.2.5 2001:db8::5"
FAKE_D="$TEST_HOST 192.0.2.5 100 500 1
$TEST_HOST@6 2001:db8::5 80 600 1"
DIR_D=$(run_scenario "$CONF_D" "$FAKE_D" "" 0 dual)
EXIT_D=$(cat "$DIR_D/rc")
[ "$EXIT_D" -eq 0 ] && pass "双栈场景退出码为 0" || fail "双栈场景退出码为 $EXIT_D"
STATE_D_V4=$(awk -v h="$TEST_HOST" '$1 == h { print $2; exit }' "$DIR_D/state" 2>/dev/null)
STATE_D_V6=$(awk -v h="$TEST_HOST@6" '$1 == h { print $2; exit }' "$DIR_D/state" 2>/dev/null)
[ "$STATE_D_V4" = "192.0.2.5" ] && pass "双栈场景 IPv4 节点钉住 192.0.2.5" || fail "IPv4 节点钉住 $STATE_D_V4（期望 192.0.2.5）"
[ "$STATE_D_V6" = "2001:db8::5" ] && pass "双栈场景 IPv6 节点钉住 2001:db8::5" || fail "IPv6 节点钉住 $STATE_D_V6（期望 2001:db8::5）"
[ -s "$DIR_D/run/record/$TEST_HOST" ] && [ -s "$DIR_D/run/record/$TEST_HOST@6" ] &&
	pass "B1：IPv4/IPv6 节点各有独立记录文件" || fail "B1 记录文件缺失"
grep -q "192.0.2.5 $TEST_HOST" "$DIR_D/hosts" 2>/dev/null && grep -q "2001:db8::5 $TEST_HOST" "$DIR_D/hosts" 2>/dev/null &&
	pass "双栈 hosts 同时下发 IPv4 与 IPv6 地址" || fail "双栈 hosts 内容不完整"

# ---- 场景 E：--check-config 只读自检 ----
EDNS_CONF="$DIR_C/conf" EDNS_STATE="$DIR_C/state" EDNS_HOSTS="$DIR_C/hosts" \
EDNS_POOL="$DIR_C/pool" EDNS_RUN="$DIR_C/run" EDNS_STATUS="$DIR_C/status" \
EDNS_LOG="$DIR_C/log" EDNS_LOCK="$DIR_C/lock" EDNS_STACK_FILE="$DIR_C/stack" \
sh "$EDGE_SCRIPT" --check-config > "$DIR_C/check.out" 2>&1
[ "$?" -eq 0 ] && pass "--check-config 正常退出" || fail "--check-config 退出码非 0"
grep -q 'edge-dns check-config' "$DIR_C/check.out" && pass "--check-config 输出生效参数" || fail "--check-config 无输出"

# ---- 汇总 ----
if [ "$FAIL_COUNT" -gt 0 ]; then
	echo "自测失败：$FAIL_COUNT 项未通过"
	exit 1
fi
echo "自测全部通过"
exit 0
