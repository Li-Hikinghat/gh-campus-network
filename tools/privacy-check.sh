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
#   sh tools/privacy-check.sh --verbose  命中时附加命中行（默认只报 文件:行 [黑名单]）
#
# 环境变量：
#   PRIVACY_REQUIRE_TERMS=1  黑名单缺失/为空时直接失败（fail-closed，CI 用）
#   PRIVACY_CHECK_VERBOSE=1  等价于 --verbose
#
# 退出码 1 表示命中（或 PRIVACY_REQUIRE_TERMS=1 时缺少黑名单），可直接用于 pre-commit。

set -u

STAGED_ONLY=0
VERBOSE=${PRIVACY_CHECK_VERBOSE:-0}
REQUIRE_TERMS=${PRIVACY_REQUIRE_TERMS:-0}

for option in "$@"; do
    case "$option" in
        --staged) STAGED_ONLY=1 ;;
        --verbose) VERBOSE=1 ;;
        -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
        *) echo "unknown option: $option" >&2; exit 2 ;;
    esac
done

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TERMS="$ROOT/.privacy-terms"

missing_terms() {
    if [ "$REQUIRE_TERMS" = 1 ]; then
        echo "FAIL: $1（PRIVACY_REQUIRE_TERMS=1 要求黑名单必须可用）" >&2
        exit 1
    fi
    echo "SKIP: $1，只依赖 privacy-audit.py"
    exit 0
}

[ -f "$TERMS" ] || missing_terms "没有 $TERMS（本地黑名单）"

# 过滤注释与空行
LIST="/tmp/.privacy-terms.$$"
grep -vE '^[[:space:]]*(#|$)' "$TERMS" > "$LIST" 2>/dev/null

if [ ! -s "$LIST" ]; then
    rm -f "$LIST"
    missing_terms "黑名单为空"
fi

# 拼成 egrep 的交替模式（转义正则元字符）
PAT=$(sed -e 's/[][\.*^$()+?{}|]/\\&/g' "$LIST" | paste -sd'|' -)
rm -f "$LIST"
[ -n "$PAT" ] || missing_terms "模式为空"

cd "$ROOT" || exit 1
exit_code=0

echo "== 暂存区 =="
STAGED_OUT="/tmp/.privacy-staged.$$"
# 从 unified=0 diff 解析新增行的真实文件与行号；默认只输出「文件:行 [黑名单]」，
# 避免公共 CI 日志里把命中值再泄露一次；--verbose 才在标签后追加命中行内容。
git diff --cached --unified=0 --no-color --no-ext-diff --diff-filter=ACMR 2>/dev/null | \
PRIVACY_PAT="$PAT" PRIVACY_VERBOSE="$VERBOSE" awk '
BEGIN {
    pattern = tolower(ENVIRON["PRIVACY_PAT"])
    verbose = ENVIRON["PRIVACY_VERBOSE"]
    current_file = ""
    new_line = 0
}
/^\+\+\+ / {
    path = substr($0, 5)
    if (path == "/dev/null") {
        current_file = ""
    } else {
        sub(/^b\//, "", path)
        current_file = path
    }
    next
}
/^@@ / {
    if (match($0, /\+[0-9]+/)) {
        new_line = substr($0, RSTART + 1, RLENGTH - 1) + 0
    }
    next
}
{
    first_char = substr($0, 1, 1)
    if (first_char == "+") {
        content = substr($0, 2)
        if (current_file != "" && new_line > 0 && tolower(content) ~ pattern) {
            output = current_file ":" new_line " [黑名单]"
            if (verbose == "1") {
                output = output " " content
            }
            print output
        }
        new_line++
    } else if (first_char == " ") {
        new_line++
    }
}' > "$STAGED_OUT" 2>/dev/null || true
staged_hits=$(wc -l < "$STAGED_OUT" 2>/dev/null | tr -d ' ')
if [ "${staged_hits:-0}" -gt 0 ]; then
    echo "!! 暂存区命中黑名单：$staged_hits 处"
    if [ "$VERBOSE" = 1 ]; then
        head -20 "$STAGED_OUT"
    else
        head -20 "$STAGED_OUT"
    fi
    exit_code=1
else
    echo "OK"
fi
rm -f "$STAGED_OUT"

if [ "$STAGED_ONLY" = 1 ]; then
    exit $exit_code
fi

echo "== 全部历史 =="
HIST_OUT="/tmp/.privacy-history.$$"
git log --all -p 2>/dev/null | grep -nE "$PAT" > "$HIST_OUT" 2>/dev/null || true
history_hits=$(wc -l < "$HIST_OUT" 2>/dev/null | tr -d ' ')
if [ "${history_hits:-0}" -gt 0 ]; then
    echo "!! 历史命中 $history_hits 处（改工作区没用，需要重写历史；内容已隐藏）"
    if [ "$VERBOSE" = 1 ]; then
        head -5 "$HIST_OUT"
    else
        cut -d: -f1 "$HIST_OUT" | head -20 | sed -e 's/^/log:/' -e 's/$/ [黑名单]/'
    fi
    exit_code=1
else
    echo "OK"
fi
rm -f "$HIST_OUT"

exit $exit_code