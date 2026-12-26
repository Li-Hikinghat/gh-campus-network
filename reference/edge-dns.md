# EdgeDNS：DNS 钉住（评分 + 多 A）规则、坑与验证

> 本文是 2026-12 在一台 ImmortalWrt 21.02 上的实测总结。
> 目标不是"翻墙"，而是**在目标站点有多个边缘 IP、且封锁只发生在部分 IP 上时，让域名解析落到能通的那个 IP**。
> 配套脚本：`scripts/edge-dns.sh`，示例配置：`scripts/edge-dns.conf.example`、`scripts/edge-dns.env.example`。

## 1. 先判定：污染、IP 黑洞、还是 SNI 封锁（不判定就动手，大概率白做）

三者现象都是"打不开"，修法却相反——判错一次，做的是**负功**。顺序固定：先判污染，再判封锁层级，最后才决定要不要钉。

### 1.1 第一步：判"污染"——明文 UDP 53 与加密 DoH 对比

投毒只发生在明文 DNS 链路上。同一台机器、同一时刻，两条路径分别解析同一个域名：

```sh
h=target.example.com
# 明文（走校园网出口，可能被投毒）
nslookup "$h" 127.0.0.1 | awk '/^Address/{printf "%s ",$3}'; echo
# 加密（链路改不了应答内容）
curl -s "https://doh.pub/dns-query?name=$h&type=A" -H 'accept: application/dns-json' \
  | sed -n 's/.*"data":"\([0-9.]*\)".*/\1/p' | tr '\n' ' '; echo
```

| 现象 | 结论 | 下一步 |
|---|---|---|
| 两列一致 | 未被污染 | 跳到 §1.2，卡点在可达性或 SNI |
| 两列不同，且明文应答落在**无关大站网段** | **投毒** | 用 DoH 的结果当候选，但**必须**过 §1.2 |
| 明文无应答/超时 | 链路阻断或解析器故障 | 先修解析器，别急着钉 |

判读经验：投毒应答常落在 Facebook（`69.171.x` / `31.13.x`）、Twitter（`104.244.4x.x`）这类与目标毫无关系的段上，且会**跨域名串位**——查 A 域名返回的却是 B 域名的真地址。看到"域名与 IP 归属明显不匹配"，基本就是投毒，不要当成上游解析器抽风重试。

**投毒 ≠ 钉住能救。拿到真实 IP 只完成了一半**，另一半在 §1.2。

### 1.2 第二步：判"封锁层级"——同 IP 只换 SNI

用**同一个 IP、只换 SNI**做控制变量。`curl --resolve`（或 `--connect-to`）能在保持 SNI/Host 不变的前提下改目的地：

```sh
IP=<DoH 拿到的真实 IP>
for sni in target.example.com cdn.example.net; do
  curl -sSI -o /dev/null -m 8 --connect-timeout 5 \
    --resolve "$sni:443:$IP" "https://$sni/robots.txt" \
    -w "$sni code=%{http_code} tls=%{time_appconnect}\n" || echo "$sni 失败 rc=$?"
done
```

（不用 `openssl s_client`：busybox 固件上常常没有 `timeout`，会卡住；curl 自带超时，且顺带验了证书是否属于该域名。）

| 现象 | 结论 | 本方法 |
|---|---|---|
| 同 SNI、换 IP 结果不同 | **IP 级封锁** | ✅ 有效 |
| 同 IP、换 SNI 结果不同 | **域名级（SNI）封锁** | ❌ 无效，只能代理 |
| 所有 IP、所有 SNI 都不通 | 整域封锁/路由不可达 | ❌ 无效 |

判据盯 `rc` 和 `%{time_appconnect}`，不要盯 `time_connect`（见 §8.4）：`rc=28` 且 `tls=0.000000` = 连上了但握手没走完，是典型 SNI 被吃；`rc=0` 即使 HTTP 状态是 403/404/500 也证明**整条 TLS + HTTP 往返是通的**。

实测经验：CDN 主站常是 IP 级（一批边缘节点里有的黑洞、有的正常），站点前端/API 常是 SNI 级（TCP 能连、TLS 被 RST 或静默丢包）。同一个站点不同子域可能分属两类——先测再配。

### 1.3 第三步：只有判成 IP 级才往下走

判成 SNI 级就停手——钉住只是把客户端指向同一个会被拦的 SNI，除了增加维护成本没有任何收益。

**2026-12 实测案例（脱敏，SNI 级）**：某站点 CDN 后缀未被拦、主域与 API 域被拦。同一台机器、同一个边缘 IP、同一分钟：

| SNI | 结果 |
|---|---|
| `k.<cdn 后缀>` | `rc=0`，HTTP 404，TLS 0.149 s |
| `static.<cdn 后缀>` | `rc=0`，HTTP 500，TLS 0.267 s |
| `<主域>` | `rc=28` 超时，TLS 从未建立 |
| `api.<主域>` | `rc=28` 超时，TLS 从未建立 |

同期 DNS 侧：主域、API 域、登录域三个都被投毒，CDN 域解析正常。**结论：IP 是真的、可达的，被拦的是 SNI。** 这种组合下把 DoH 的真实 IP 钉进 hosts 不会有任何改善——客户端 ClientHello 里的 SNI 仍然是主域，一样被吃。能通只能改变 SNI 与落点本身（本地反代 / 代理），不是 DNS 能解决的问题。

## 2. 原理与边界

- 只改 **A 记录**：客户端仍然直连目标，TLS 证书仍是目标站签发的，不装 CA、不解密流量。
- 只在**解析层**生效：设备必须真的用这台路由器当 DNS。客户端自带 DoH、或本机有第二个解析器/加速器时，可能被绕过（见 §9）。
- 不改善带宽：它只解决"连不上/连到死 IP"，不解决"跨境链路慢"。
- **只在"有网"时工作**：前置闸走 `/usr/libexec/net-state.sh`，`online` 之外（`captive` 被门户劫持、`offline`、`unknown`、`curfew`）一律跳过本轮。原因是断网/未认证时探针必然全灭，会被读成"这些 IP 都死了"——白换地址、白写闪存、白 HUP dnsmasq，连续 3 轮还会把所有域名一起解绑。跳过时把 `status` 全部标成 `offline`（面板显示「无网」，不探测、不动 hosts/state，保留当前 IP 与池信息）。临时关掉：`EDNS_REQUIRE_NET=0`。
- 选路策略：每个地址按「延迟 30% + 速度 70%」打分，按分排序择优；hosts 写「当前钉住 IP + 近期验证过的候选」多条 A（客户端侧多 A 池）。

## 3. 评分与池规则

- **原始分** = 0.30 × 延迟分 + 0.70 × 速度分
  - 延迟分：≤80 ms 满分、≥1200 ms 零分，线性插值；
  - 速度分：8–800 KB/s 对数插值；响应 <512 B 时速度记 0。
- **分组赋分**：池 ≥7 时按名次赋分（好组 100→30，差组 20→0）；池 <7 时用绝对分，有超时记录的封顶 20；
  「未测速且无超时」给中性分 65，不参与排名。
- **测点老化**：测点 1800 s 过期后向 50 收敛；连续成功 ≥3 轮后超时记录逐轮衰减。
- **淘汰规则 1**：每 3 轮打分一次，但只有池数量超过 `POOL_MAX × 80%`（默认 16 池需 ≥13 个）才生效；
  淘汰「有超时记录 且 速度排名后 50%」的地址（跳过当前钉住地址），淘汰后池不得低于 `EDNS_POOL_MIN`（默认 4）。
- **修剪规则 2**：池 > `EDNS_POOL_MAX` 时按评分末尾淘汰；若「无超时记录占多数」只淘汰全部有超时记录的再补删末尾若干个，两种分支都跳过当前钉住地址。
- **测速失败**：连续 `EDNS_MEAS_FAIL_MAX` 次（默认 3）按记一次超时处理并清零。
- **失败回落**：当前地址不通 → 按评分顺序扫池（短路）。
  - 池内找到替代：钉住并计一次切换（`switch` +50），随后正常扩池 / 溢出修剪。
  - **全池不可达**：持续随机选 DoH 源（腾讯 / 阿里，`/dev/urandom` 独立随机）逐个探测池外新候选；找到可用即钉住并把该地址加入池（满池时先顶掉评分最差 1 个）；探测不通的新 IP 直接丢弃，本轮结束（不轮换 / 不扩池 / 不评分）。新探测池外 IP 数达到池大小 60%（`EDNS_DOH_BUDGET_PCT`）或连续 `EDNS_DOH_NO_NEW_LIMIT`（默认 3）次无新候选应答即停。
  - 连续 `EDNS_FAIL_ROUNDS`（默认 3）轮全不通解绑 + 退避 `EDNS_BACKOFF`（默认 600 s）。
- **探测分批冷却**：每批最多探测 `EDNS_PROBE_BATCH`（默认 3）个不同 IP；超过一批时，批间用 `/dev/urandom` 真随机冷却 3–7 秒（`EDNS_PROBE_COOLDOWN_MIN/MAX`）再探下一批。冷却记账由父进程统一执行，并发子进程不重复触发。
- **探测方式**：评分表已有超时记录的地址跳过 HEAD，只做 GET 前 1 KB；curl 返回码 0 即算通（不看 HTTP 状态码，任何 HTTP 响应都算可达），返回码非 0 才算失败。新地址 / 无超时记录维持先 HEAD、失败再 GET 前 1 KB 的原流程。
- **扫池并发**：并发只用于可达性探测，测速（`measure`）始终串行。池 ≤11 时尽量少并发：当前钉住地址与择优单候选确认串行，扫池先串行试首个候选，失败后其余候选每批最多 3 个并发；池 >11 时不设首候选串行特例，全部候选直接分批并发，每批并发数在 4–6 之间由 `/dev/urandom` 真随机取（熵读取失败保底 4），剩余不足一批不补位、剩几个并发几个；首探通过者回父进程串行二次确认。子进程只回传可达性与握手耗时，评分表一律由父进程统一更新；批次临时文件用完即清理；批内子进程由父进程逐个 wait 回收，INT/TERM/HUP 中断时 trap 先 kill 尚未回收的批内子进程再清理临时目录，避免孤儿进程。
- **域名变动分**：只认外部强制变动——故障后找到替代地址 +50（`switch`）；池全不可达第 1 轮 +15、连续不可达第 2 轮起每轮 +20（已钉住域名）。首次钉住与主动择优不计。1 小时半衰期指数衰减，分 `low` / `neutral` / `high` 三档（带滞回，档位变化需连续 2 轮确认）。高变档缩池所需稳定轮 ×2（`EDNS_SHRINK_ROUNDS` 默认 4 → 8 轮）、失败轮扩池上限 ×2；低变档每连续 1 个稳定轮缩 1 个（需观察满 1 小时）。
- **节拍**：每域名独立自适应 60–300 s（`EDNS_IV_MIN=60`、`EDNS_IV_MAX=300`、`EDNS_IV_INIT=120`、`EDNS_IV_STEP=60`）：稳定轮 +60 s、切换轮 −60 s、全不通立即压到 60 s。
- **池默认值**：`EDNS_POOL_MIN=4`、`EDNS_POOL_MAX=16`、`EDNS_POOL_GROW=2`、`EDNS_POOL_MULTI_MAX` 默认跟随 `EDNS_POOL_MAX`（16）、`EDNS_SHRINK_ROUNDS=4`、`EDNS_DUP_RETRY_POOL_MIN=3`。
- **DoH 源**：池 ≤ `EDNS_POOL_MULTI_MAX` 时随机用腾讯 `doh.pub` 与阿里 `dns.alidns.com/resolve` 双源；第一个源给出的地址探通就短路。两源应答去重排序后完全相同且池 > `EDNS_DUP_RETRY_POOL_MIN` 时，向先请求的源再要一次。
- **首次启用自动建池**：`edge-dns.conf` 的候选列可以留空（`域名|探测URL`），首次见到该域名时按地址族分别向 DoH 询问 A / AAAA 记录，合并去重后最多取 `EDNS_DOH_SEED_MAX`（默认 4）个地址播种；配置里写了候选仍按原逻辑播种（上限 `EDNS_SEED_MAX=24`）。DoH 源没有给出任何可用地址时该域名本轮保持直连并记一条告警（`edge.pool_seed_empty`）。
- **地址族与 IPv6**：`EDNS_IPV6=1`（默认）且检测到 IPv6 时，每个域名同时维护 IPv4 节点（节点键即域名）与 IPv6 节点（节点键 `域名@6`），AAAA 候选走与 IPv4 相同的探测、评分、淘汰与切换规则；`EDNS_IPV6=0` 时只跑 IPv4 且不做网络栈检测。网络栈在首次开机与每天 04:00 各检测一次（结果为 `ipv4` / `ipv6` / `dual` / `none`，写入 overlay 的 `EDNS_STACK_FILE`，默认 `/etc/edge-dns.stack`）；没有 IPv6 时按 `EDNS_IPV6_DETECT_BACKOFF_BASE`（默认 600 s）起始指数退避、封顶 `EDNS_IPV6_DETECT_BACKOFF_MAX`（默认 2592000 s = 30 天），避免不支持 IPv6 的线路反复无效检测。

规则总表与实现细节以 `scripts/edge-dns.sh` 头部注释为准。

## 4. 客户端侧多 A 池（只下发验证过的地址）

- `rebuild_hosts` 为每个已钉住域名写 hosts 多 A/AAAA：**当前钉住 IP 排第一**，其后按池优先级列出最近 `EDNS_MULTI_A_MAX_AGE`（默认 3600 s）内有过成功探测/测速记录的池内候选。从未成功、只有超时记录或测点过期的地址不下发（`0` 关闭年龄上限，回退为全池）。双栈时 IPv4 节点写 A、IPv6 节点（`域名@6`）写 AAAA；未激活的地址族不写 hosts。
- `dnsmasq` 一次应答返回全部 A 记录，按查询轮转顺序（无优先级字段，轮转顺序不可控）——所以只把验证过的地址放进池。
- hosts TTL=0，`kill -HUP $(pidof dnsmasq)` 生效；新增域名可能被旧缓存压住，校验失败时 `restart` 兜底。
- 漂移检测按「期望集合 vs 实际集合」排序后比较（顺序不敏感）。`state` 与 hosts 不一致（被手改）立即重建；只是候选集合变化（新候选达标 / 过期）时节流到每 `EDNS_HOSTS_SYNC_INTERVAL`（默认 3600 s）重建一次，避免每轮候选进出都重写 hosts + HUP。
- 解绑 / 退避期不写 hosts → 自动回落上游解析。

**客户端差异**：Chrome / Firefox 等浏览器连接失败后会尝试后续 A 记录；`curl` 等简单客户端可能只连首地址。自带 DoH / 私有 DNS 的客户端会完全绕过路由器解析，不在本机制覆盖范围。

## 5. 状态行契约

`$EDNS_STATUS`（默认 `/tmp/edge-dns.status`）每行一个 JSON，前 5 个字段顺序固定，新增字段只追加在末尾：

```json
{"h":"<域名>","st":"pinned|failing|unpinned|silent|offline","ip":"<当前地址>","n":<连续失败轮数>,"c":<本轮实探数>,"sc":<决策分>,"iv":<当前节拍秒>,"po":<池大小>,"v":<近1小时切换次数>,"ts":<时刻>,"ch":"low|neutral|high","cv":<变动分>,"st6":"pinned|failing|unpinned","ip6":"<当前 IPv6 地址>","n6":<连续失败轮数>,"c6":<本轮实探数>,"sc6":<决策分>,"iv6":<当前节拍秒>,"po6":<池大小>,"v6":<近1小时切换次数>,"ts6":<时刻>,"ch6":"low|neutral|high","cv6":<变动分>}
```

- 前 12 个字段（`h` 到 `cv`）是 IPv4 / 原有字段，顺序不可变；IPv6 字段统一追加在末尾（`st6`/`ip6`/`n6`/`c6`/`sc6`/`iv6`/`po6`/`v6`/`ts6`/`ch6`/`cv6`），语义与对应 IPv4 字段一致；无 IPv6 活动时 `st6` 为空、`ip6` 为空、数值字段为 0。
- `sc`：当前地址决策分（0–100；负数表示该域名当前不评分）；
- `iv`：该域名当前探测间隔；
- `po`：池内地址数；
- `v`：最近 1 小时窗口内的切换次数（重启归零）；详情页「IP更换」显示 `X 次/时`；
- `ch`：域名变动档（`low` / `neutral` / `high`，独立于单个 IP 的质量分）；
- `cv`：域名变动分（0–100，按 3600 s 半衰期衰减）；
- `st` 除 `pinned` / `failing` / `unpinned` 外，还会写 `silent`（夜间静默，`EDNS_NIGHT_QUIET` 开启时）与 `offline`（无网静默）。
- 面板只显示状态，不显示"几个 IP 可达"：探全部候选会多花请求，短路探测的计数又恒为 `1/1`，都会误导。`c` 只在 `st=failing`（全不通、没有可短路目标）时有意义。
- 只有完整跑完一轮才整体替换状态文件；脚本中断时面板继续显示上一轮。

要明细就手工探一轮（只测不改）：

```sh
for ip in <候选1> <候选2> <候选3>; do
  curl -sSI -o /dev/null -m 8 --connect-timeout 4 \
    --resolve <host>:443:$ip https://<host>/robots.txt \
    && echo "$ip OK" || echo "$ip FAIL"
done
```

## 6. 部署

```sh
cp scripts/edge-dns.sh /usr/libexec/edge-dns.sh && chmod 755 /usr/libexec/edge-dns.sh
cp scripts/edge-dns.conf.example /etc/edge-dns.conf      # 按 §1 的判定结果填种子候选
touch /etc/edge-dns.hosts /etc/edge-dns.state /etc/edge-dns.pool
uci add_list dhcp.@dnsmasq[0].addnhosts='/etc/edge-dns.hosts'
uci commit dhcp
/etc/init.d/dnsmasq reload
( crontab -l 2>/dev/null | grep -v '/usr/libexec/edge-dns\.sh'
  echo '* * * * * /usr/libexec/edge-dns.sh' ) | crontab -   # 先清旧行，重复执行也只有一条
/etc/init.d/cron restart
EDNS_DRY=1 /usr/libexec/edge-dns.sh    # 干跑：落点前移到 /tmp/edge-dns/dry，不碰线上
/usr/libexec/edge-dns.sh               # 实跑
```

**现场路径与默认值不同时不要改脚本**：写 `/etc/edge-dns.env`，脚本启动会 source 它。例如沿用现场已有的 `/etc/wb-pin.*` 文件名：

```sh
printf '%s\n' 'EDNS_CONF=/etc/wb-pin.conf' 'EDNS_STATE=/etc/wb-pin.state' \
  'EDNS_HOSTS=/etc/wb-pin.hosts' 'EDNS_POOL=/etc/wb-pin.pool' \
  'EDNS_STATUS=/tmp/dns-pin.status' > /etc/edge-dns.env
```

注意：`EDNS_STATUS` 若指向旧状态文件，面板无需改配置即可读到新数据；状态行里 `po` 是池大小、`v` 是近 1 小时切换次数，IPv6 字段追加在末尾。可调项全在 `scripts/edge-dns.env.example`（按“运维可调 / 内部与排障 / 离线测试桩”三栏列出全部 `EDNS_*` 变量，CI 校验示例与脚本变量集合一致）；`scripts/edge-dns.conf.example` 只给通用占位域名，不列现场清单。

**配置自检**：`edge-dns.sh --check-config` 只读校验数值上下限、`POOL_MIN ≤ POOL_MAX`、`COOLDOWN_MIN ≤ MAX`、conf 是否存在及每行域名/URL/候选 IP 格式，打印生效参数并以非 0 退出码标出错误；设置未知的 `EDNS_*` 变量名时启动会记一条 `edge.unknown_env` 告警（不中断运行）。`--version` 打印模块标识，`-h/--help` 打印用法并以 0 退出；未知参数以 2 退出。

## 7. 验证

```sh
cat /tmp/edge-dns.status                 # 每行一个域名：st / ip / sc / iv / po / v / ch / cv / ts
awk 'NF==2' /etc/edge-dns.hosts | sort  # 多 A：同一域名应有多行
nslookup <域名> 127.0.0.1               # 返回当前钉住 IP + 近期验证候选（不是全池/坏 IP）
tail -n 30 /tmp/edge-dns.log            # 评分、淘汰、切换、churn、DoH 记录（单行：时间 级别 event= 正文；满 256 KB 滚动为 .1）
```

日志约定：文件日志 `/tmp/edge-dns.log` 每行 `YYYY-MM-DD HH:MM:SS <级别> event=<事件> <正文>`，超过 `EDNS_LOG_MAX_BYTES`（默认 262144 字节）滚动为 `.1`、最多保留两份；syslog 只在实跑时写（`EDNS_DRY=1` 干跑绝不写 syslog），格式 `event=<事件> level=<级别> ts=<epoch> <正文>`，级别为 `debug/info/notice/warn/err`；批量过程（`pool expand/prune/churn`、`probe cooldown`）为 `debug`，关键切换（`pinned`/`optimize`）为 `notice`，`ALL-FAIL`/空建池为 `warn`，缺配置为 `err`；`single ip stable` 与 `rnd` 熵源退化限频 3600 s 记一次。运行期按域记录文件在 `$EDNS_RUN/record/<节点键>`（IPv4 节点键为域名、IPv6 为 `域名@6`；`score` 段在文件末尾，评分行无前缀），重启即清。

面板：`/monitor/` 的 DNS 钉住卡与详情页（`detail.html`）直接读取状态行；详情页「当前IP池大小」读 `po`，「IP更换」显示近 1 小时切换次数（`X 次/时`），`st=offline` 显示「无网」。

## 8. 坑（都踩过）

### 8.1 `ubus call dnsmasq reload` 可能不存在

某些固件返回 `Command failed: Method not found`，不要把它当主路径。

### 8.2 `/etc/init.d/dnsmasq reload` 不重读 addn-hosts

实测：往 addn-hosts 里加一条新记录后 `reload`，查询不到；`restart` 才能查到。只有 `kill -HUP $(pidof dnsmasq)` 会重读 hosts 文件。

### 8.3 新加入的域名可能被旧缓存压住

即使 HUP，若该域名在加入钉住之前已经被解析过（dnsmasq 缓存里有 CNAME/A 链），新加的 hosts 记录可能不生效。脚本的处理：HUP 后逐条校验，**校验失败就 restart 一次兜底**。

### 8.4 只测 TCP 会被透明代理骗过

开了 UA3F（TPROXY 透明代理）时，本机所有 TCP 都由它终结再重发，`curl -w '%{time_connect}'` 量到的是**到路由器的距离**，不是到目标的 RTT。所以探针必须发**完整 HTTPS 请求**（`--resolve` + 真 URL），不能只看 connect 是否成功。

```sh
iptables -t mangle -S | grep UA3F
# -A PREROUTING -p tcp -j UA3F
# -A OUTPUT     -p tcp -j UA3F_OUTPUT     ← 路由器本机发出的连接也被本地终结
```

2026-12 实测：路由器上跑 `curl`，即使目标在境外，`%{time_connect}` 恒在 **0.5 ms** 量级。判读只看 `rc` 与 `%{time_appconnect}`：

| 观测 | 含义 |
|---|---|
| `rc=0`（哪怕 HTTP 403/404/500） | 解析 + 连接 + TLS + HTTP 全程走通 |
| `rc=28` 且 `tls=0.000000` | 连上了但握手没开始/被吃；**别据此说 IP 不可达** |
| `rc=35` | 握手阶段被中断（多为 SNI 命中后 RST） |

要真实 RTT 就从 LAN 内另一台机器测，或接受"UA3F 在路径上"这个前提，只做通/不通判断。

### 8.5 TTL=0 是好事，也是代价

hosts 记录经 dnsmasq 返回时 TTL=0：变更立即生效（客户端不缓存），代价是每次连接都查一次 DNS。本地解析实测中位 1.5 ms，可以忽略；但如果上游解析很慢，TTL=0 会放大延迟。

### 8.6 busybox 的几个坑

- `pgrep -x` 不可靠（可能直接不识别），判断进程用 `pidof`。
- `sleep 0.3` 不支持小数，只能整秒。
- `date +%s%N` 不返回纳秒，计时用 `time` 或外部工具。
- `diff <(...)` 不支持进程替换，先解包到 /tmp 再比。
- 没有 `stat` 的固件上不要用 `mtime` 判断锁是否过期，改为写时间戳文件。

### 8.7 并发与抖动

cron 与手动执行可能撞车：用 `mkdir` 锁。切换要"当前 IP 可用就不动"，否则每次探测都重建 hosts，DNS 抖动。扫池并发只作用于可达性探测，分档见 §3「扫池并发」；测速不并发，避免同池多连接争抢限速线路。

### 8.8 探针必须小，超时要可调

`GET 首页` / `manifest.json` 在被限速的线路上（实测 40–50 KB/s）会在超时内跑不完，被误判成"不可达"，于是每轮重钉一次 + 一次 dnsmasq HUP，形成抖动。无超时记录的地址 `probe()` 是**先 HEAD、失败再 GET 前 1 KB**；已有超时记录的地址跳过 HEAD、只做 GET 前 1 KB；两种路径都只判可达性、不看状态码，超时用 `EDNS_PROBE_TIMEOUT`（默认 8 s）调。

### 8.9 连续失败才回落

一轮全不通就解绑，会让抖动站点在失效时反复「解绑 → 回落上游 → 再钉回」。现在要求**连续 3 轮**全部候选不可达才解绑 + 退避 600 秒；前两轮保持钉住旧地址不动，面板显示「异常」。阈值用 `EDNS_FAIL_ROUNDS` 调。

### 8.10 落点：哪些在闪存、哪些在 tmpfs

| 类别 | 文件 | 介质 | 重启后 |
|---|---|---|---|
| 需跨重启保留 | `conf` / `state` / `hosts` / `pool` / `stack` | `/etc`（overlay） | 保留 |
| 一次性 | `status` / `log`（及 `.1`） / `lock` / `fail` / `record/`（一域一文件，含评分段） / `.loggate.*` 等运行期文件 | `/tmp/edge-dns/`（tmpfs） | 清空 |

`stack` 是网络栈检测结果（`mode next_detect_ts fail_count`），放 overlay 才不会每次重启都重新探测。`/etc/edge-dns.env` 只改路径、不改介质：把 `state` 指到 `/etc/wb-pin.*` 仍在 overlay 上。别为了省写入把 `state` 迁到 `/tmp`——代价是重启后所有域名一起回落上游解析，直到下一轮探测。

## 9. 客户端侧三个隐形坑

### 9.1 第二个解析器会绕过钉住

Windows 上如果存在第二个 DNS（例如热点/ICS 虚拟网卡残留 `192.168.137.2`），解析可能走它，路由器钉住完全看不到效果。判别：向一个**不存在的 IP** 发 DNS 查询，如果还能收到应答，说明链路上有拦截/改写。

### 9.2 加速器的 DNS 优选会盖掉钉住

游戏加速器（网易 UU、外星仔等）常带"DNS 优选"：驱动层拦截特定域名，返回它自己的 IP 列表。表现：路由器本地查是 A，客户端查是另一批 B。此时本方法对那批域名无效，两者互斥——要么关加速器，要么让它接管。

### 9.3 IPv6 DNS 造成 2 秒白等

路由器通过 RA/DHCPv6 把 ULA（如 `fdba:xxxx::1`）作为 DNS 下发，但客户端到该地址不通时，Windows 每次解析先等 IPv6 超时（2 s）再回落 IPv4。判别：客户端 `ping -6 <ULA>` 不通，但路由器 `ping6 <客户端 ULA>` 通。修复（只停 DNS 通告，保留地址自动配置）：

```sh
uci set dhcp.lan.ra_dns='0'
uci set dhcp.lan.dhcpv6='disabled'
uci commit dhcp && /etc/init.d/odhcpd restart
```

已经缓存的旧 DNS 条目要等客户端重启/重连 Wi-Fi 才消失。

## 10. 故障注入测试（验证自愈）

```sh
# 把某个域名钉住的地址改成不可达地址（state 与 hosts 都改），HUP 生效后再跑脚本
HOST=target.example.com
sed -i "s#^$HOST .*#$HOST 192.0.2.1#" /etc/edge-dns.state
sed -i "s#^[0-9.]* $HOST\$#192.0.2.1 $HOST#" /etc/edge-dns.hosts
kill -HUP "$(pidof dnsmasq)"
nslookup "$HOST" 127.0.0.1          # 应返回 192.0.2.1
time /usr/libexec/edge-dns.sh        # 第 1 轮：池里还有别的地址，应切回可用 IP
nslookup "$HOST" 127.0.0.1          # 应恢复
```

要验证「连续三轮才解绑」，得让**池里所有地址**都不可达——把 `state` 和 `pool` 里的地址全换成 `192.0.2.x` 再连跑三次：

```sh
cat /tmp/edge-dns.status             # 第 1、2 次：st=failing，n=1、2；state 仍有旧地址
cat /tmp/edge-dns.status             # 第 3 次：st=unpinned，state 行消失
```

## 11. 回滚

```sh
uci del_list dhcp.@dnsmasq[0].addnhosts='/etc/edge-dns.hosts'
uci commit dhcp
sed -i '/edge-dns\.sh/d' /etc/crontabs/root
/etc/init.d/cron restart
rm -f /etc/edge-dns.hosts /etc/edge-dns.state /etc/edge-dns.pool /usr/libexec/edge-dns.sh
kill -HUP "$(pidof dnsmasq)"
```

改动前先 `sysupgrade -b /root/backup-$(date +%Y%m%d).tar.gz`，并把备份取回本机；恢复用 `sysupgrade -r`。

## 12. 适用清单（实测结论，脱敏）

| 目标类型 | 封锁层级 | 换 IP 有效 | 备注 |
|---|---|---|---|
| CDN 主站（多边缘、部分 IP 黑洞） | IP 级 | ✅ | 典型场景；不同解析器给出的边缘不同 |
| 站点 API/前端（TLS 被 RST） | SNI 级 | ❌ | 只能代理 |
| 静态资源 CDN | 通常正常 | — | 无需处理 |
| 被 DNS 污染的域名 | 污染 + 可能 SNI | ⚠️ | 需先拿到真实 IP；仍可能被 SNI 吃掉（§1.3 实测案例） |
| CDN 后缀放行、主域被拦 | SNI 级 | ❌ | 同一 IP 换 SNI 即见分晓，钉住是负功 |

> 判断依据始终是 §1 的控制变量实验，不要凭"时通时不通"猜。
> 结论有时效：名单更新、CDN 换边缘都会改判，做过就记日期。