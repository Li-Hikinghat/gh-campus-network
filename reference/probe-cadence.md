# 探测节拍：实测值、依据与"为什么不能照抄手机"

> 2026-12-13 实测记录。起因是路由器上有一批"固定周期"的探测（20 s / 30 s / 1 min），
> 精确步进本身就是指纹；而手机类设备不是这么干的。这份文档把两边都量了一遍，
> 并说明为什么最终只取了手机的"形状"而不是"频率"。

## 1. 路由器侧（部署后实测）

| 来源 | 旧节拍 | 现节拍 | 实测样本 | 依据 |
|---|---|---|---|---|
| `net-guardian.sh guard` | 固定 20 s | **12–28 s 真随机**（失败 5–10 s，degraded 20–40 s） | 缓存时间戳差：23、27、17、17 s | 去指纹；故障时收紧，见 §3 |
| `diag-log.sh` | 固定 30 s | **30±10 s 真随机** | 日志时间：27、39、36 s | 同上 |
| `edge-dns.sh` | 早期 `dns-pin.sh` 用 `awk srand(时间)` 取 2–6 分钟（已删除） | **每域名自适应 60–300 s**（初始 120，稳定 +60，切换 −60，全不通压到 60）；批量探测之间 3–7 s 真随机冷却；扫池按池大小分档并发（小池首候选串行、其余每批最多 3 个；大池全部候选直接分批、每批 4–6 真随机），测速不并发 | — | 节拍随结果自适应；随机只用于冷却、并发批大小与 DoH 选源（`/dev/urandom`） |
| `ntpd` | 64 s → 1024 s 退避 | 不变 | 4 个源 | 协议自带退避，本来就是不规则 |

"真随机"的实现：`scripts/urandom.sh`，熵源 `/dev/urandom`（内核 CSPRNG），
取整用**拒绝采样**消除取模偏置。本固件**没有 `od`**（返回 127），所以字节读取走
`hexdump -n 4 -e '4/1 "%02x"'`；两者都缺时返回失败，调用方回落固定值并记日志——
**不退回 `$RANDOM` / `awk srand()`**，那只是看起来随机。

## 2. 小米设备侧（真实设备实测）

对象：本内网的一台 REDMI 手机（MIUI），挂在 5G（`rax0` / `br-lan`）；MAC 与内网地址已隐去。

方法：路由器上 `tcpdump` 只抓该设备 MAC 的 `tcp port 80` 与 `udp/tcp 53`，不动配置、不装探针。

| 窗口 | 抓到的东西 | 对 `connect.rom.miui.com` 的探测 |
|---|---|---|
| 12:59–13:27（约 19 分钟，HTTP） | 5 个请求：`dns.weixin.qq.com.cn` ×2、`samphire.gshdw.cyou`、`dispatch.mgslb.com`、`api.tw06.xlmc.sec.miui.com` | **0 次** |
| 13:08–13:13（5 分钟，DNS+HTTP） | 1 个 DNS 查询：`resolver.msg.xiaomi.net` | **0 次** |
| 12:51 起 143 秒（两个 miui 边缘 IP 的 80 端口） | 1 个 SYN，来自**一台笔记本**（内网地址已隐去），路径 `/generate_204`，一次 204 | 手机 0 次 |

结论：**这台真实小米设备在"网络已验证"状态下不做固定周期的连通性探测**。
它的探测是**事件驱动**的（联网、亮屏、切换网络、认证状态变化时触发），
空闲时只有业务流量（微信 DNS、广告、安全 API），间隔毫无规律。

旁证：采集窗口里唯一一次 `generate_204` 来自一台笔记本，而且只发生一次——
说明"周期性 generate_204"更多是路由器侧脚本的习惯，不是终端设备的常态。

## 3. 为什么不能照抄"事件驱动"

路由器没有手机那样的触发源。手机的探测由"用户亮屏""切网"这类事件驱动；
路由器要回答的是"现在这条上行还活着吗"，没有事件可等——只能自己定时问。

完全照抄的代价可以直接算出来：

- 四个脚本共用一次探测（guard 是唯一写方），读方的缓存 TTL 现在是 35–45 s。
  guard 若改成 10 分钟一轮，`diag-log` / `net-guardian.sh box` / `campus-drcom` 会全部缓存未命中，
  **各自回落到自己探**：对外请求从 180 次/小时变成 180+120+60 次/小时——**净增加**，
  而且三份结论可能不一致（谁先谁后不同），排障时无法判断谁对。
- 故障分辨力下降：连续 3 次失败才标 `degraded`，间隔 10 分钟时最坏要 30 分钟才定性，
  黑匣子/诊断日志在这半小时里只会记录"看起来还行"。

所以最终取的是手机的**行为形状**：

```
稳态（连续成功）        12–28 s 随机    ← 不再有精确步进，检测延迟与原来的 20 s 相当
连续失败 1–2 次         5–10 s 随机     ← 手机在疑似断网时也是重试变密
已标 degraded           20–40 s 随机    ← 继续盯，但不做无意义的密集探测
```

想更接近手机（例如稳态 10–30 分钟）也能配：`GUARDIAN_GUARD_OK_MIN` / `GUARDIAN_GUARD_OK_MAX` 等四个区间
都可以用环境变量覆盖，**但必须同时提高四个读方的 TTL**，否则触发上面那条"净增加"。

## 4. 副作用与已同步的调整

- `campus-drcom` 与 `net-guardian.sh box` 的缓存 TTL：25 → **35 s**。guard 的最大间隔是 28 s，
  留 7 s 余量；否则抖动会变成"读方每次都自己探"，把省下的请求花回去。
- `net-state.sh` 的缓存 TTL 仍是 40 s，覆盖 guard 的最大间隔。
- `diag-log` 的 TTL 改成 `INTERVAL + JITTER + 5 = 45 s`，跟着自己的抖动区间走。
- 外网**毫无响应**（`000`）时，`net-guardian.sh guard` 每 60 s 另发一次门户可达性请求，
  用来区分"真断网"（`degraded`）和"能认证但外网不通"（`curfew`）；有结论的轮次不发，
  间隔可用 `GUARDIAN_GUARD_PORTAL_CHECK_GAP` 调整。

## 5. 复现

```sh
# 看 guard 的真实间隔（缓存时间戳只在探测时变化）
tcpdump -i br-lan -n -c1 2>/dev/null >/dev/null; \
  for i in 1 2 3 4 5 6; do cut -d'|' -f1 /tmp/wan-probe.cache; sleep 15; done

# 看 diag 的日志间隔
logread | grep 'user.notice diag ' | tail -8 | awk '{print $4, $5}'

# 验证熵源与分布（300 次抽样）
for i in $(seq 1 300); do . /usr/libexec/urandom.sh; urandom_range 120 360; done | sort -n | \
  awk '{a[NR]=$1} END{print "min",a[1],"p50",a[int(NR/2)],"max",a[NR]}'

# 抓一台终端的连通性探测（换成它的 MAC）
tcpdump -i br-lan -n -tt -A 'ether host <MAC> and tcp port 80' | grep -E 'Host: |generate_204'
```

**抓包收尾必须验证，不然会留孤儿进程**（2026-12-13 实测踩到，3 个 tcpdump 挂了 10 分钟）：

- busybox 的 `tcpdump` 对 `kill -INT`/`pkill -INT` 不一定响应，用 `kill -TERM`，两秒后还在就 `kill -KILL`；
- 收尾后用 `pidof tcpdump` 确认**为空**，别只看 `pkill` 的退出码；
- 输出文件已被删而进程还在写时，写的是已 unlink 的 inode——`/tmp` 是 tmpfs，**等于在漏内存**，`df -k /tmp` 一删文件看不出来，得看 `free`；
- 顺手把外层 `bash -c '...tcpdump... > file'` 也一起杀掉，否则它会留着继续拉起子进程。
