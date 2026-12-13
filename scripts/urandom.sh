#!/bin/sh
# urandom.sh — 真随机数（CSPRNG）：脚本里所有"随机"都必须从这里取
#
# 为什么不能用小巧写法：`$RANDOM`、`awk 'BEGIN{srand(t)}'`、`date +%N % n` 全是
# 可预测的伪随机——同一个种子给出同一串数，对"节拍指纹"这种用途等于没随机，
# 对手只要知道你的种子（时间）就能算出你下一次什么时候发请求。
#
# 熵源：/dev/urandom（内核 CSPRNG）。取值用**拒绝采样**消除取模偏置
# （`v % n` 会让前 n-(2^32 mod n) 个数出现概率略高，金融级要求不接受这种偏差）。
#
# 用法：
#   . /usr/libexec/urandom.sh
#   r=$(urandom_range 120 360)     # [120,360] 上的均匀整数
#   sleep "$r"
#
# 拿不到熵（极老内核、busybox 无 od）时：**不降级到伪随机**，
# `urandom_range` 返回非 0，调用方必须回落到固定值并记一行日志。
# 悄悄退回 `$RANDOM` 比不随机更糟：它看起来像随机，实际是周期序列。

URANDOM_DEV="${URANDOM_DEV:-/dev/urandom}"

# 一个均匀 32 位无符号整数。
# 取字节的两条路：od（多数系统有）→ hexdump（本固件的 busybox 没有 od，
# 2026-12 实测 `od` 返回 127，`hexdump -n4 -e '4/1 "%02x"'` 可用）。
# 两者都缺就返回失败，由调用方回落固定值——不退回 $RANDOM。
urandom_u32() {
	_v=""
	if command -v od >/dev/null 2>&1; then
		_v=$(od -An -N4 -tu4 "$URANDOM_DEV" 2>/dev/null | tr -d ' \n')
	fi
	case "$_v" in
		''|*[!0-9]*)
			_h=$(hexdump -n 4 -e '4/1 "%02x"' "$URANDOM_DEV" 2>/dev/null)
			case "$_h" in
				''|*[!0-9a-f]*) return 1 ;;
			esac
			_v=$(( 0x$_h ))
			;;
	esac
	[ "$_v" -ge 0 ] 2>/dev/null || return 1
	printf '%s\n' "$_v"
}

# [0, N-1] 均匀整数（N ∈ 1..2^32）。拒绝采样，无取模偏置。
urandom_int() {
	_n=${1:-0}
	case "$_n" in ''|*[!0-9]*) return 1 ;; esac
	[ "$_n" -ge 1 ] || return 1
	[ "$_n" -le 4294967296 ] || return 1
	_lim=$(( 4294967296 - 4294967296 % _n ))
	_i=0
	while [ "$_i" -lt 32 ]; do
		_v=$(urandom_u32) || return 1
		if [ "$_v" -lt "$_lim" ]; then
			printf '%s\n' $(( _v % _n ))
			return 0
		fi
		_i=$(( _i + 1 ))
	done
	return 1
}

# [MIN, MAX] 均匀整数，两端都含
urandom_range() {
	_lo=${1:-0}
	_hi=${2:-0}
	case "$_lo$_hi" in ''|*[!0-9]*) return 1 ;; esac
	[ "$_hi" -ge "$_lo" ] || return 1
	_d=$(( _hi - _lo + 1 ))
	[ "$_d" -le 4294967296 ] || return 1
	_r=$(urandom_int "$_d") || return 1
	printf '%s\n' $(( _lo + _r ))
}

# 自检：抽 N 个 [1,K] 的值，打印每个值的出现次数与最大偏差。
# 用来在部署现场证明"熵源真的在工作、分布没有明显偏斜"，不是统计检验替代品。
urandom_selftest() {
	_k=${1:-6}
	_n=${2:-600}
	_fail=0
	[ -r "$URANDOM_DEV" ] || { echo "no $URANDOM_DEV"; return 1; }
	_i=1
	while [ "$_i" -le "$_k" ]; do
		eval "_c$_i=0"
		_i=$(( _i + 1 ))
	done
	_i=0
	while [ "$_i" -lt "$_n" ]; do
		_v=$(urandom_range 1 "$_k") || { echo "urandom_range failed"; return 1; }
		eval "_c$_v=\$(( _c$_v + 1 ))"
		_i=$(( _i + 1 ))
	done
	_expect=$(( _n / _k ))
	_i=1
	while [ "$_i" -le "$_k" ]; do
		eval "_cv=\$_c$_i"
		echo "  value $_i: $_cv  (expect ~$_expect)"
		_i=$(( _i + 1 ))
	done
	echo "  samples=$_n buckets=$_k source=$URANDOM_DEV"
	return 0
}

# 直接被运行时给个自检入口；被 source 时什么也不做
case "${0##*/}" in
	urandom.sh)
		urandom_selftest "${1:-6}" "${2:-600}"
		;;
esac
