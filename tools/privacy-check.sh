#!/bin/sh
# privacy-check.sh — 用本地黑名单扫暂存区与全部历史
#
# 黑名单文件 .privacy-terms（已被 .gitignore 忽略，永不提交）：
#   一行一个真实值，# 开头是注释，大小写不敏感。
#   放真实挂载名、楼栋 VLAN、校园网关、芯片型号、整机型号、手机号等。
#
# 用法：
#   sh tools/privacy-check.sh            扫暂存区 + 全部历史
#   sh tools/privacy-check.sh --staged   只扫暂存区（pre-commit 用，快）
#
# 退出码 1 表示命中，可直接用于 pre-commit。

set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TERMS="$ROOT/.privacy-terms"

[ -f "$TERMS" ] || {
    echo "SKIP: 没有 $TERMS（本地黑名单），只依赖 privacy-audit.py"
    exit 0
}

# 过滤注释与空行
LIST="/tmp/.privacy-terms.$$"
grep -vE '^[[:space:]]*(#|$)' "$TERMS" > "$LIST" 2>/dev/null

if [ ! -s "$LIST" ]; then
    echo "SKIP: 黑名单为空"
    exit 0
fi

# 拼成 egrep 的交替模式（转义正则元字符）
PAT=$(sed -e 's/[][\.*^$()+?{}|]/\\&/g' "$LIST" | paste -sd'|' -)
rm -f "$LIST"
[ -n "$PAT" ] || { echo "SKIP: 模式为空"; exit 0; }

cd "$ROOT" || exit 1
rc=0

echo "== 暂存区 =="
if git diff --cached -U0 2>/dev/null | grep -E "^\+" | grep -inE "$PAT"; then
    echo "!! 暂存区命中黑名单"
    rc=1
else
    echo "OK"
fi

if [ "${1:-}" = "--staged" ]; then
    exit $rc
fi

echo "== 全部历史 =="
hits=$(git log --all -p 2>/dev/null | grep -icE "$PAT")
if [ "${hits:-0}" -gt 0 ]; then
    echo "!! 历史命中 $hits 处（改工作区没用，需要重写历史）"
    git log --all -p 2>/dev/null | grep -inE "$PAT" | head -5
    rc=1
else
    echo "OK"
fi

exit $rc
