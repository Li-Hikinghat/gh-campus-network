# 对外接口契约：状态文件、命令行、安装摘要与隐私工具

[返回项目首页](../README.md) · [日志约定](logging.md) · [目录树](../TREE.md)

本文件列出会被面板、cron、`logread`、外部告警或其他脚本依赖的接口；改动这些字段或退出码前先改本文与测试。

## 1. `edge-dns.status`

默认路径 `/tmp/edge-dns.status`（`EDNS_STATUS` 可改），每行一个域名的 JSON，完整运行完一轮后整体原子替换；中断时保留上一轮。

```json
{"h":"<域名>","st":"pinned|failing|unpinned|silent|offline","ip":"<当前地址>","n":0,"c":1,"sc":-1,"iv":120,"po":4,"v":0,"ts":0,"ch":"neutral","cv":0,"st6":"","ip6":"","n6":0,"c6":0,"sc6":-1,"iv6":120,"po6":0,"v6":0,"ts6":0,"ch6":"neutral","cv6":0}
```

- 前 12 个字段顺序不可变：`h`、`st`、`ip`、`n`、`c`、`sc`、`iv`、`po`、`v`、`ts`、`ch`、`cv`；新增字段只能追加在末尾。
- IPv6 字段追加在末尾：`st6`、`ip6`、`n6`、`c6`、`sc6`、`iv6`、`po6`、`v6`、`ts6`、`ch6`、`cv6`；无 IPv6 活动时 `st6` / `ip6` 为空、数值为 0。
- `st` 词表固定为 `pinned`（正常）/ `failing`（异常）/ `unpinned`（直连）/ `silent`（夜间静默）/ `offline`（无网静默），面板不认识的 `st` 会按直连渲染。

## 2. `net-state.sh`

状态字：`online` / `captive` / `curfew` / `offline` / `unknown`。`curfew` 表示能认证但外网被拦（隐蔽宵禁）。

| 用法 | 输出 / 行为 | 退出码 |
| --- | --- | --- |
| `net-state.sh` 或 `-g` | 打印状态字 | `online`=0、`offline`=1、`captive`=2、`unknown`=3、`curfew`=4 |
| `-r` / `--raw` | 打印探测 HTTP 状态码 | 0 |
| `-j` / `--json` | 打印 `{"state","code","age","source"}` | 0 |
| `-w <状态> [-t <秒>]` | 等到指定状态打印当前状态；超时退出 124 | 0 / 124 |
| `-h` / `--help` | 帮助到 stdout | 0 |
| 参数缺失或非法（如 `-w` 缺状态、`-t` 非数字） | 错误到 stderr | 64 |

## 3. `edge-dns.sh`

| 用法 | 行为 | 退出码 |
| --- | --- | --- |
| 无参数 | 跑一轮探测与维护（cron 每分钟） | 0（缺配置为 1） |
| `--check-config` | 只读校验数值上下限、conf 行格式并打印生效参数 | 0 全部通过，非 0 有错误 |
| `--version` | 打印模块标识 | 0 |
| `-h` / `--help` | 用法到 stdout | 0 |
| 未知参数 | 用法到 stderr | 2 |

## 4. `install.sh`

- 用法：`sh install.sh <账号> <密码> --vlan <VLAN> [--switch] [--dry-run] [--iface ...] [--acname ...] [--acip ...] [--portal ...]`。
- `-h/--help` 退出 0；缺少参数、未知选项、多余位置参数退出 64；运行期失败退出 1。
- `--dry-run` 只做只读检查并打印计划（账号仅首字符 + `***`，密码 `***`），**不写任何文件**（安装摘要也丢到 `/dev/null`）。
- 实跑写结构化摘要 `/tmp/campusnet-install-summary`（`INSTALL_SUMMARY` 可改），每行：

  ```text
  step=<名称> status=<ok|failed|skipped> ts=<epoch> <详情>
  ```

  步骤名依次覆盖 `start`、`env-check`、`backup`、`install-scripts`、`gate-arm`、`credentials`、`portal-block`、`campus-drcom`、`route-switch`、`complete`；任意 `die` 追加 `step=failed status=failed`。
- `scripts/firewall.dsh`（封 Teredo UDP 3544）**不在安装器内自动安装**，安装结束会提示；手工步骤见 `SKILL.md` 对应章节。
- 安装输出与摘要中：账号首字符打码，密码永不输出；`vlan` / `acip` / `acname` 按项目口径可回显。

## 5. 布尔开关语义

`enabled` 统一判定：`1`、`true`、`yes`、`on`、`enabled`（大小写不敏感）为启用，其余为关闭。`net-lib.sh` 的 `net_enabled`、`campus-drcom`、`guardian-check`、`lan-gate` 共用同一语义；init 的 `config_get_bool` 接受同一组写法。

## 6. 隐私门禁工具

- `python3 tools/privacy-audit.py [--verbose|--quiet] [--history]`：按规则扫仓库；默认只输出 `文件:行 [标签]`、不回显匹配值，`--verbose` 才显示原值；支持 `PRIVACY_ROOT` 环境变量指定根目录。`--history` 同时扫描 `git log --all -p`（含提交信息）与历史中的二进制 blob。扫描覆盖手机号（含分隔符与 `+86`）、18/15 位身份证号、MAC（`:`、`-` 与点分，放行 `AA-BB-CC-DD-EE-FF` 等占位写法）、内网 IPv4/IPv6、本地用户目录、邮箱、密钥赋值（含引号与下划线前缀键名）、访问令牌与私钥；不按扩展名或 `tools/` 跳过文件，支持 UTF-16 文本。期望输出 `CLEAN`。
- `sh tools/privacy-check.sh [--staged] [--verbose]`：按本地黑名单 `.privacy-terms` 扫暂存区与全部历史，大小写不敏感并兼容 CRLF；暂存区和历史中的二进制 blob 也会单独扫描。默认只输出 `文件:行 [黑名单]`（二进制 blob 为 `blob:<短哈希> [黑名单]`），不回显真实值；`--verbose` 才附加命中行内容。缺黑名单时本地 `SKIP` 并退出 0；设置 `PRIVACY_REQUIRE_TERMS=1`（CI 用）时 fail-closed 退出 1。未知参数退出 2。
- CI 同时运行两套隐私检查：`.github/workflows/privacy.yml` 固定从旧提交取出旧版工具继续作为必需拦截项（旧版 `privacy-audit.py`、`privacy-patterns.txt` 历史/提交信息扫描与旧版 `privacy-check.sh` 自检）；`.github/workflows/privacy-observe.yml` 从 Rust 仓库拉取并构建共享的 `campusnet-privacy` 程序运行新版审计（含历史）与自检，只输出结果和步骤摘要、不阻止合并，并把审计输出和运行信息保存为 `privacy-observe-result` artifact（保留 90 天）。

## 7. 隐私口径（当前项目约定）

- 日志、安装输出、黑匣子快照中**只隐藏账号名与密码**。
- `vlan=`、`acip=`、`acname=`、校园内网 IP、网关 MAC 等拓扑信息允许回显、允许记录到黑匣子；黑匣子仍会擦除 `passwd=` / `password=` / `pwd=` / `JSESSIONID=` 等凭据字段。
- 账号在日志/摘要中只保留首字符（如 `1***`）；密码任何形式都不输出（包括 `--dry-run`）。