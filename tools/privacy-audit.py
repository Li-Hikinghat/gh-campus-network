#!/usr/bin/env python3
"""Pre-publish privacy audit for this repo.

Scans text files (and Git history with --history) for things that should not
be committed:
phone numbers, MAC addresses, private IPv4/IPv6 addresses, secret assignments,
local paths, e-mail addresses, API tokens, private keys and ID-card numbers.

Usage:
    python3 tools/privacy-audit.py [repo-root] [--verbose|--quiet] [--history]

Env:
    PRIVACY_ROOT  仓库根目录（未给位置参数时生效，CI 可统一用环境变量指定）

Exit code 1 when anything is found, so it can be used in CI.
默认**不回显匹配到的真实值**（只输出 文件:行号 + 词种），公共仓库的 CI 日志
不会因为命中而再泄一次；只有显式加 --verbose 才打印原始值。
--history 额外扫描 `git log --all -p`（含提交信息与曾提交后删除的内容）。
"""
import os
import re
import subprocess
import sys

VERBOSE = "--verbose" in sys.argv
QUIET = "--quiet" in sys.argv or not VERBOSE  # 默认不回显真实值
HISTORY = "--history" in sys.argv
_POS = [a for a in sys.argv[1:] if not a.startswith("--")]
ROOT = _POS[0] if _POS else (
    os.environ.get("PRIVACY_ROOT")
    or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
)

PHONE_RE = re.compile(r"(?<!\d)(?:\+?86[-\s]?)?1[3-9]\d[-\s.]?\d{4}[-\s.]?\d{4}(?!\d)")
ID_CARD_RE = re.compile(r"(?<!\d)(?:\d{17}[\dXx]|\d{15})(?!\d)")
MAC_RE = re.compile(
    r"(?<![0-9A-Fa-f:._-])(?:"
    r"(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}"
    r"|(?:[0-9A-Fa-f]{4}\.){2}[0-9A-Fa-f]{4}"
    r")(?![0-9A-Fa-f:._-])"
)
PRIVATE_IPV4_RE = re.compile(
    r"(?<![\d.])(?:"
    r"10\.\d{1,3}\.\d{1,3}\.\d{1,3}"
    r"|192\.168\.\d{1,3}\.\d{1,3}"
    r"|172\.(?:1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}"
    r"|100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}"
    r")(?![\d.])"
)
PRIVATE_IPV6_RE = re.compile(
    r"(?<![0-9A-Fa-f:])f[cd][0-9a-f]{2}:[0-9a-f:]{2,}(?![0-9A-Fa-f:])",
    re.I,
)
LOCAL_PATH_RE = re.compile(
    r"(?<![A-Za-z0-9_])(?:"
    r"[A-Za-z]:[\\/]{1,2}(?:Users|file)[\\/]{1,2}[A-Za-z0-9._-]+"
    r"|/(?:home|Users)/[A-Za-z0-9._-]+"
    r")"
)
TOKEN_RE = re.compile(
    r"(?<![A-Za-z0-9_])(?:"
    r"gh[pousr]_[A-Za-z0-9]{20,}"
    r"|github_pat_[A-Za-z0-9_]{20,}"
    r"|sk-[A-Za-z0-9_-]{20,}"
    r"|AIza[0-9A-Za-z_-]{30,}"
    r"|AKIA[0-9A-Z]{16}"
    r"|eyJ[A-Za-z0-9_-]{4,}\.eyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}"
    r"|xox[baprs]-[A-Za-z0-9-]{10,}"
    r")(?![A-Za-z0-9_])"
)
PRIVATE_KEY_RE = re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----")
EMAIL_RE = re.compile(r"[\w.+-]+@(?:[\w-]+\.)+[A-Za-z]{2,}")

PATTERNS = {
    "手机号": PHONE_RE,
    "身份证号": ID_CARD_RE,
    "MAC 地址": MAC_RE,
    "内网 IP": PRIVATE_IPV4_RE,
    "IPv6 内网地址": PRIVATE_IPV6_RE,
    "本地用户目录": LOCAL_PATH_RE,
    "邮箱": EMAIL_RE,
    "访问令牌": TOKEN_RE,
    "私钥": PRIVATE_KEY_RE,
}

SECRET_KEY_WORDS = {
    "password", "passwd", "passphrase", "pwd", "pass", "psk", "secret",
    "token", "credential", "credentials", "sessionid", "session_key", "sessionkey",
}
SECRET_ASSIGN_RE = re.compile(
    r"(?P<key>[\"']?[A-Za-z_][A-Za-z0-9_.-]*[\"']?)[ \t]*(?::=|=>|=|:)"
    r"(?:[ \t]+(?![A-Za-z_][A-Za-z0-9_.-]*[ \t]*[=:]))?"
    r"(?P<value>\"(?:[^\"\\\n]|\\.)*\"|'(?:[^'\\\n]|\\.)*'|`[^`\n]*`|[^\s`'\",;<>*&]+)",
    re.M,
)

# values that are clearly placeholders / not secrets
ALLOW = re.compile(
    r"^(?:x+|\*+|\.\.\.|<.*>|\$[\w{}(). ]+|\{\{.*\}\}|ff+|aa+|none|null|true|false|"
    r"your[_-]?\w*|CHANGEME|TODO)$",
    re.I)

SKIP_DIRS = {".git", "target"}
# 本机黑名单：故意保存真实值，但被 .gitignore 忽略、永不提交，不参与扫描
SKIP_FILES = {".privacy-terms"}

# 校验和文件里的长十六进制串常被误判成手机号/身份证号（纯数字巧合），先打码再匹配
HEX_LONG = re.compile(r"\b[0-9a-fA-F]{32,}\b")

ALLOWLIST_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "privacy-allowlist.txt")


def load_allowlist():
    values = set()
    if not os.path.exists(ALLOWLIST_PATH):
        return values
    with open(ALLOWLIST_PATH, encoding="utf-8") as fh:
        for line in fh:
            line = line.split("#", 1)[0].strip()
            if line:
                values.add(line.lower())
    return values


ALLOWED_VALUES = load_allowlist()


def allowed(label, value):
    stripped = value.strip()
    if stripped.lower() in ALLOWED_VALUES:
        return True
    if ALLOW.match(stripped):
        return True
    if label == "密钥赋值":
        if len(stripped) < 3 or not re.search(r"[A-Za-z0-9]", stripped):
            return True
        if re.match(r"%[-+ #0-9.]*[a-zA-Z]", stripped):
            return True
        if "***" in stripped:
            return True
    if label == "邮箱":
        if stripped.lower().endswith("@users.noreply.github.com"):
            return True
    if label in ("内网 IP", "IPv6 内网地址"):
        if ".x." in stripped or ".y." in stripped:
            return True
        if stripped.startswith(("192.0.2.", "198.51.100.", "203.0.113.")):
            return True
    if label == "本地用户目录":
        if "<" in stripped or ">" in stripped or stripped.endswith("...") or stripped.endswith(".."):
            return True
    if label == "MAC 地址":
        normalized = stripped.lower().replace("-", ":").replace(".", "")
        if normalized.startswith(("aa:bb:cc", "00:00:00", "ff:ff:ff", "aabbcc", "000000", "ffffff")):
            return True
    return False


def key_is_secret(key):
    key = key.strip("\"'")
    spaced = re.sub(r"(?<=[a-z0-9])(?=[A-Z])", "_", key)
    parts = [part.lower() for part in re.split(r"[^A-Za-z0-9]+", spaced) if part]
    if any(part in SECRET_KEY_WORDS for part in parts):
        return True
    if "key" in parts and any(part in ("api", "access", "secret", "private") for part in parts):
        return True
    return False


def decode_file(data):
    if data.startswith((b"\xff\xfe", b"\xfe\xff")):
        try:
            return data.decode("utf-16")
        except UnicodeDecodeError:
            pass
    # 无 BOM 的 UTF-16 常见于 Windows 工具：ASCII 区间每隔一个字节是 0
    sample = data[:200]
    if len(sample) >= 4:
        even_zero = sum(1 for index in range(0, len(sample) - 1, 2) if sample[index] == 0)
        odd_zero = sum(1 for index in range(1, len(sample), 2) if sample[index] == 0)
        half = max(1, len(sample) // 2)
        if odd_zero > half * 0.6 and even_zero < half * 0.1:
            try:
                return data.decode("utf-16-le")
            except UnicodeDecodeError:
                pass
        if even_zero > half * 0.6 and odd_zero < half * 0.1:
            try:
                return data.decode("utf-16-be")
            except UnicodeDecodeError:
                pass
    return data.decode("utf-8", errors="replace")


def iter_text_items(text):
    """按行返回 (category, line_no, start_col, value)。"""
    scan_text = HEX_LONG.sub("<hash>", text)
    lines = scan_text.splitlines()
    for line_no, line in enumerate(lines, 1):
        for match in SECRET_ASSIGN_RE.finditer(line):
            key = match.group("key")
            if not key_is_secret(key):
                continue
            raw_token = match.group("value")
            quoted = len(raw_token) >= 2 and raw_token[0] == raw_token[-1] and raw_token[0] in "\"'`"
            raw_value = raw_token.strip()
            if quoted:
                raw_value = raw_value[1:-1]
            if "(" in raw_value:
                continue
            if not quoted and raw_value[:1].isupper():
                next_char = line[match.end("value"):match.end("value") + 1]
                if next_char in (",", ")", "}", ";") or raw_value == "String":
                    continue
            if raw_value and not allowed("密钥赋值", raw_value):
                yield ("密钥赋值", line_no, match.start("value"), raw_value)
        for label, rx in PATTERNS.items():
            for match in rx.finditer(line):
                value = match.group(0)
                if allowed(label, value):
                    continue
                yield (label, line_no, match.start(), value)


def scan_text(text, display_name):
    hits = []
    lines = text.splitlines()
    for label, line_no, column, value in iter_text_items(text):
        source = lines[line_no - 1].strip() if 0 < line_no <= len(lines) else ""
        hits.append((display_name, line_no, label, value, source, column))
    return hits


def git_output(*args):
    try:
        proc = subprocess.run(
            ["git", "-C", ROOT, *args],
            capture_output=True, encoding="utf-8", errors="replace",
        )
    except OSError as exc:
        print("无法执行 git: %s" % exc)
        return None
    if proc.returncode != 0:
        print("无法读取 Git 历史：%s" % proc.stderr.strip())
        return None
    return proc.stdout


def git_blob(blob_id):
    try:
        proc = subprocess.run(
            ["git", "-C", ROOT, "cat-file", "blob", blob_id],
            capture_output=True,
        )
    except OSError:
        return b""
    return proc.stdout if proc.returncode == 0 else b""


def scan_history():
    text = git_output("log", "--all", "-p")
    if text is None:
        return [("git", 1, "错误", "", "", 0)]
    hits = scan_text(text, "git历史")
    objects = git_output("cat-file", "--batch-all-objects", "--batch-check=%(objectname) %(objecttype)")
    if objects is None:
        return hits
    blob_ids = []
    for row in objects.splitlines():
        fields = row.split()
        if len(fields) == 2 and fields[1] == "blob":
            blob_ids.append(fields[0])
    for blob_id in blob_ids:
        data = git_blob(blob_id)
        if b"\x00" not in data:
            continue
        hits.extend(scan_text(decode_file(data), "git历史:blob:%s" % blob_id[:10]))
    return hits


def main():
    hits = []
    for dirpath, dirs, files in os.walk(ROOT):
        dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
        for name in files:
            if name in SKIP_FILES:
                continue
            path = os.path.join(dirpath, name)
            try:
                data = open(path, "rb").read()
            except OSError:
                continue
            text = decode_file(data)
            rel = os.path.relpath(path, ROOT)
            hits.extend(scan_text(text, rel))
    if HISTORY:
        hits.extend(scan_history())

    hits.sort(key=lambda item: (item[0], item[1], item[2], item[3], item[4]))

    if not hits:
        print("CLEAN — no personal data found")
        return 0

    if QUIET:
        # 默认/CI：只输出 文件:行 [词种]，不回显任何原值；--verbose 才显示原值与来源行。
        print("FOUND %d hit(s) in %d file(s)（默认不回显匹配值；--verbose 查看）"
              % (len(hits), len({h[0] for h in hits})))
        for f, ln, label, _value, _line, _col in hits:
            print("  %s:%d [%s]" % (f, ln, label))
        return 1

    print("FOUND %d hit(s):\n" % len(hits))
    last = None
    for f, ln, label, value, line, _col in hits:
        if f != last:
            print("--- %s" % f)
            last = f
        print("  L%-4d [%s] %s" % (ln, label, value))
        print("        %s" % line[:110])
    return 1


if __name__ == "__main__":
    sys.exit(main())
