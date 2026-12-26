# 日志约定：在哪看、有多大、怎么筛

[返回项目首页](../README.md) · [目录树](../TREE.md) · [接口契约](interfaces.md)

本仓库所有常驻脚本与一次性脚本统一走同一套日志口径：**一条事件一行**，带级别与事件名，禁止 `logger` + `echo` 双写。本文是日志字段、级别、tag、落点与保留策略的单一出处。

## 1. 统一字段

syslog（`logger`）：

```text
event=<snake_case> level=<debug|info|notice|warn|err> ts=<epoch> <正文>
```

文件日志（`edge-dns` 的 `/tmp/edge-dns.log`）：

```text
YYYY-MM-DD HH:MM:SS <级别> event=<snake_case> <正文>
```

- `event=` 用于外部规则与排障精确匹配；正文保留原有英文关键词（如 `authenticated OK`、`ALL-FAIL`、`GATE OPEN`、`GATE CLOSED`）兼容现场 grep。
- `level` 与 `logger -p user.<level>` 一致，可被 syslog/远程日志按优先级分流。
- 交互终端（`[ -t 1 ]`）直接运行时回显一行；procd 下只写 syslog 一个通道（`campus-drcom` 的 init 已设 `stdout 0`，不再由 procd 二次转发）。
- 脚本内部统一通过公共函数输出：`net-lib.sh` 的 `net_log <tag> <level> <event> <message...>`；`edge-dns.sh` 因脱离 `net-lib.sh` 独立运行，用自带的 `log_at <level> <event> <message...>`。

## 2. 级别约定

| 级别 | 用途 | 例子 |
| --- | --- | --- |
| `debug` | 高频调试采样、批量过程 | `diag.sample`、`edge.probe_cooldown`、`edge.pool_expand`、`edge.pool_prune`、`edge.churn_event` |
| `info` | 正常状态变化 | `drcom.started`、`drcom.login_attempt`、`guard.strike`、`edge.single_stable` |
| `notice` | 恢复 / 成功 / 关键切换 | `drcom.auth_ok`、`guard.recovered`、`gate.open`、`edge.pinned`、`edge.optimize` |
| `warn` | 可恢复异常 | `drcom.auth_blocked`、`guard.degraded`、`guard.curfew`、`gate.closed`、`edge.all_fail`、`edge.random_fallback` |
| `err` | 门禁 / 配置 / 登录致命失败 | `drcom.no_credentials`、`drcom.no_vlan`、`gate.rules_missing`、`edge.missing_conf` |

## 3. tag 与落点

| tag | 写入方 | 说明 |
| --- | --- | --- |
| `campus-drcom` | `scripts/campus-drcom.sh` | 认证保活；`event=drcom.*` |
| `guardian-guard` | `net-guardian.sh guard` | 出口看门狗；`event=guard.*`，blocked 原因另写 `/tmp/guardian-guard.blocked` |
| `guardian-gate` | `net-guardian.sh gate` | 伪装闸门；`event=gate.*`（`GATE OPEN/CLOSED` 为单行） |
| `guardian-box` | `net-guardian.sh box` | 断网黑匣子；`event=box.*`，`HEAL` 限频 600 s |
| `guardian-check` | `net-guardian.sh check` | 进程看门狗；`event=check.*` |
| `diag` | `scripts/diag-log.sh` | 可选取证采样，`level=debug`、`event=diag.sample` |
| `edge-dns` | `scripts/edge-dns.sh` | `event=edge.*`；同时写文件日志 `/tmp/edge-dns.log`（干跑不写 syslog） |
| `apbridge` / `wifi24off` / `portal-block` / `lan-gate` | 对应钩子与 `guardian-gate.dsh` | 一次性或事件驱动 |
| `monitor` | `monitor/monitor-daemon` | 面板采集器失败限频日志 |
| `campusnet-install` | `scripts/install.sh` 摘要（文件） | 不写 syslog，见 [interfaces.md](interfaces.md) |

**文件日志与轮转**：`/tmp/edge-dns.log` 单文件上限 `EDNS_LOG_MAX_BYTES`（默认 262144 字节 = 256 KB），超过后滚动为 `/tmp/edge-dns.log.1`，最多保留两份（上限约 512 KB）；运行期按域记录与评分在 `$EDNS_RUN/record/`（tmpfs，重启清空）。`edge-dns` 写 syslog 只在实跑时发生，`EDNS_DRY=1` 干跑只写 `$EDNS_RUN/dry/log`。

## 4. 限频与去重

- `net_log_gate <状态文件> <当前状态> [间隔秒，默认 600]`：状态变化立即记，状态不变时每 10 分钟最多提醒一次；用于 `campus-drcom` 的等待 IPv4 / 禁用待机 / 免登录时段 / 登录锁跳过，`guardian-box` 的 `HEAL`（600 s）。
- `edge-dns.sh` 的 `log_gate <键> <间隔秒>`：`single ip stable` 与 `rnd` 熵源退化 3600 s 记一次；`missing conf`、非法 hosts、坏配置行 3600 s 记一次；`probe cooldown` 降为 `debug` 且不再每批重复记。
- `guardian-guard` 在认证被阻止时不刷屏：只在 `blocked` 原因变化时记一条 `guard.blocked`（原因：`install-hold` / `auth-lock` / `disabled` / `offload`），解除时记 `guard.unblocked`；原因同时写 `/tmp/guardian-guard.blocked` 供面板读取。
- `campus-drcom` 不再 logger + echo 双写；procd 的 `stdout` 改为 0，同一事件只出现一条。

## 5. 容量与排障影响

- OpenWrt 的 `logd` 环形缓冲默认约 **8 MB**：高频日志会把关键故障冲掉。`diag-log` 是可选取证工具，定位完建议停用（`/etc/init.d/diag-log stop && /etc/init.d/diag-log disable`）；它的采样为 `user.debug`，可按优先级过滤。
- 长期留存请用远程 syslog 或定期保存 `logread`；`edge-dns` 文件日志受大小上限约束，不会吃满 tmpfs。
- 常用查询：
  - `logread | grep 'event=drcom.auth_ok'`
  - `logread | grep 'user.err'`
  - `logread | grep 'guardian-gate' | tail -20`
  - `tail -f /tmp/edge-dns.log`
  - `sh /usr/libexec/edge-dns.sh --check-config`

## 6. 日志里的隐私口径

- **不出现**账号明文与密码（登录日志里账号首字符打码，密码永不打印；门户回显表单在留档前擦除 `passwd=` / `password=` / `pwd=`）。
- 按项目当前口径，VLAN、`acip`、`acname`、校园内网 IP、网关 MAC 等拓扑字段允许回显，也允许黑匣子快照记录；它们不属于日志脱敏范围。
- 提交前的隐私门禁见 [interfaces.md](interfaces.md) 的隐私工具一节：`privacy-check.sh` 默认只输出 `文件:行 [黑名单]`，不回显命中值，CI 用 `PRIVACY_REQUIRE_TERMS=1` fail-closed。