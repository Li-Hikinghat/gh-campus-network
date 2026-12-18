# EdgeDNS：评分机制 + 多 A 钉住

> 配套脚本：`scripts/edge-dns.sh`，示例配置：`scripts/edge-dns.conf.example`、`scripts/edge-dns.env.example`。
> 本文描述的是 `scripts/dns-pin.sh` 之外的**另一套** DNS 钉住实现，两者目的相同（把域名钉到能通的边缘 IP），
> 但选路策略、状态字段和落盘文件都不同。**同一台路由器上只跑其中一套**。

## 1. 与 dns-pin 的差别

| 维度 | `dns-pin.sh` | `edge-dns.sh` |
| --- | --- | --- |
| 选路依据 | 可达性优先，池按「不通 +2 / 稳定 -1」奖惩 | 每个地址按「延迟 30% + 速度 70%」打分，按分排序择优 |
| hosts 写法 | 每个域名只写当前钉住的一个地址 | 当前钉住 IP 排第一 + 近期验证过的池内候选写成多条 A（客户端侧多 A 池，默认只放 3600 s 内有成功探测/测速记录的地址） |
| 池大小 | 2–8 | 4–16（`EDNS_POOL_MIN` 默认 4、`EDNS_POOL_MAX` 16，现场可调） |
| 节拍 | 固定随机 120–360 s | 每域名自适应 60–300 s（稳定变慢、切换变快、全不通最快） |
| 测速 | 无 | 每评分轮抽样测速（`--range` 取 16 KB，<512 B 记 0；可配独立测速 URL） |
| 状态字段 | `p` / `ch` / `ct` | `sc` / `iv` / `po` / `v` / `ch` / `cv` |
| 运行期目录 | `/tmp/dns-pin-*` | `/tmp/edge-dns/`（`score`/`round`/`sched`/`iv`/`vol`/`st`/`churn` 等） |
| 状态文件 | `/tmp/dns-pin.status` | `EDNS_STATUS`（默认 `/tmp/edge-dns.status`） |

两者**状态行前 5 个字段相同**（`h`/`st`/`ip`/`n`/`c`），监控面板采集器只做字符串拼接，所以都能直接接面板；
详情页对两套字段做了兼容：池大小读 `p` 或 `po`，`IP更换` 读 dns-pin 的数字 `ch`（累计次数，显示 `X 次/天`）
或 edge-dns 的 `v`（近 1 小时切换次数，显示 `X 次/时`）。注意两套的 `ch` **同名不同义**：
dns-pin 是累计更换次数（数字），edge-dns 是域名变动档（字符串 `low|neutral|high`），详情页按类型区分。

## 2. 评分规则

- **原始分** = 0.30 × 延迟分 + 0.70 × 速度分
  - 延迟分：≤80 ms 满分、≥1200 ms 零分，线性插值；
  - 速度分：8–800 KB/s 对数插值；响应 <512 B 时速度记 0。
- **分组赋分**：池 ≥7 时按名次赋分（好组 100→30，差组 20→0）；池 <7 时用绝对分，有超时记录的封顶 20；
  「未测速且无超时」给中性分 65，不参与排名。
- **测点老化**：测点 1800 s 过期后向 50 收敛；连续成功 ≥3 轮后超时记录逐轮衰减。
- **淘汰规则 1**：每 3 轮打分一次，但只有池数量超过 `POOL_MAX × 80%`（默认 16 池需 ≥13 个）才生效；
  淘汰「有超时记录 且 速度排名后 50%」的地址（跳过当前钉住地址），淘汰后池不得低于 `EDNS_POOL_MIN`（默认 4）。
  小池不再触发规则 1，避免好不容易补到的候选被反复删回下限。
- **修剪规则 2**：池 > `EDNS_POOL_MAX` 时按评分末尾淘汰；若「无超时记录占多数」只淘汰全部有超时记录的再补删末尾若干个，
  两种分支都跳过当前钉住地址。
- **测速失败**：连续 `EDNS_MEAS_FAIL_MAX` 次（默认 3）按记一次超时处理并清零，避免「能探测、测不完」的慢地址永远赖在池里。
- **失败回落**：当前地址不通 → 按评分顺序扫池（短路）。
  - 池内找到替代：钉住并计一次切换（`switch` +50），随后正常扩池 / 溢出修剪。
  - **全池不可达**：持续随机选 DoH 源（腾讯 / 阿里，`/dev/urandom` 独立随机）逐个探测池外新候选；
    找到可用即钉住并把该地址加入池（满池时先顶掉评分最差 1 个，`pool_add_pinned_ip`）；探测不通的新 IP 直接丢弃，
    不写池、不写评分表；本轮结束（不轮换 / 不扩池 / 不评分）。
    新探测池外 IP 数达到池大小 60%（`EDNS_DOH_BUDGET_PCT`，按 `doh_probed_count × 100 < 池大小 × pct` 判定）
    或连续 `EDNS_DOH_NO_NEW_LIMIT`（默认 3）次无新候选应答即停。
  - 连续 3 轮全不通解绑 + 退避 600 s（解绑本身不再额外加变动分）。
- **探测分批冷却**：每批最多探测 3 个不同 IP；一轮需要探测超过 3 个不同 IP 时，批间用 `/dev/urandom`
  真随机冷却 3–7 秒再探下一批（≤3 个不冷却；同一 IP 的二次确认不重复计数）。
- **域名变动分（独立于 IP 质量分）**：只认外部强制变动——故障后找到替代地址 +50（`switch`）；
  池全不可达第 1 轮 +15、连续不可达第 2 轮起每轮 +20（已钉住域名）；删除原「全不通解绑 +30」。
  首次钉住与主动择优不计。1 小时半衰期指数衰减（唯一减分来源），分 `low` / `neutral` / `high` 三档
  （带滞回，档位变化需连续 2 轮确认）。高变档缩池所需稳定轮 ×2（`EDNS_SHRINK_ROUNDS` 默认 4 → 8 轮）、
  失败轮扩池上限 ×2（默认 4 个，仍 ≤ `EDNS_POOL_MAX`）；低变档每连续 1 个稳定轮缩 1 个（需观察满 1 小时，下限仍 `EDNS_POOL_MIN`）；
  未知/新域名按 `neutral` 旧行为。高变扩池上限不影响全池不可达的随机 DoH 搜索。
- **节拍**：每域名独立自适应 60–300 s（`EDNS_IV_MIN=60`、`EDNS_IV_MAX=300`、`EDNS_IV_INIT=120`、`EDNS_IV_STEP=60`）：
  稳定轮 +60 s、切换轮 −60 s、全不通立即压到 60 s。

规则总表与实现细节以 `scripts/edge-dns.sh` 头部注释为准；本仓库只同步脚本与配置样例，不复制上游规则文档。

## 3. 客户端侧多 A 池（只下发验证过的地址）

- `rebuild_hosts` 为每个已钉住域名写 hosts 多 A：**当前钉住 IP 排第一**，其后按池优先级列出
  最近 `EDNS_MULTI_A_MAX_AGE`（默认 3600 s）内有过成功探测/测速记录（`last_probe`）的池内候选。
  从未成功、只有超时记录或测点过期的地址不下发（`0` 关闭年龄上限，回退为全池）。
  这样客户端拿到的每个地址都经过近期可达性验证，可在客户端侧并发/轮转/回退使用 IP 池；
  路由器不必等当前单 IP 失败后再被动重新分配。
- `dnsmasq` 2.85 一次应答返回全部 A 记录，**按查询轮转顺序**（无优先级字段，轮转顺序不可控）——
  因此只把验证过的地址放进池；想让当前 IP 固定优先需要客户端不轮转或另配解析器。
- hosts TTL=0，`kill -HUP $(pidof dnsmasq)` 生效；新增域名可能被旧缓存压住，校验失败时 `restart` 兜底；
- 漂移检测按「期望集合 vs 实际集合」排序后比较（顺序不敏感），验证集合变化（新候选达标/过期）会触发重建；
- 解绑 / 退避期不写 hosts → 自动回落上游解析。
- 全池不可达随机 DoH 搜索找到的可用地址通过 `pool_add_pinned_ip` 进池（满池先淘汰评分最差 1 个），
  不会出现「state 钉着 A、hosts 里没有 A」或池超过 16 的情况。

**客户端差异**：Chrome / Firefox 等浏览器连接失败后会尝试后续 A 记录（但超时等待与 DoH 绕过因客户端而异）；
`curl` 等简单客户端可能只连首地址。由于下发的每条地址都经过近期成功探测/测速验证，首地址通常也可用；
自带 DoH / 私有 DNS 的客户端会完全绕过路由器解析，不在本机制覆盖范围。

## 4. 状态行契约

`$EDNS_STATUS` 每行一个 JSON，前 5 个字段顺序固定，新增字段只追加在末尾：

```json
{"h":"<域名>","st":"pinned|failing|unpinned|silent|offline","ip":"<当前地址>","n":<连续失败轮数>,"c":<本轮实探数>,"sc":<决策分>,"iv":<当前节拍秒>,"po":<池大小>,"v":<近1小时切换次数>,"ch":"low|neutral|high","cv":<变动分>,"ts":<时刻>}
```

- `sc`：当前地址决策分（0–100；负数表示该域名当前不评分）；
- `iv`：该域名当前探测间隔；
- `po`：池内地址数；
- `v`：最近 1 小时窗口内的切换次数（`/tmp/edge-dns/vol/<host>`，重启归零）；
- `ch`：域名变动档（`low` / `neutral` / `high`，独立于单个 IP 的质量分）；
- `cv`：域名变动分（0–100，按 3600 s 半衰期衰减）；
- `st` 除 `pinned` / `failing` / `unpinned` 外，还会写 `silent`（夜间静默）与 `offline`（无网静默）。

## 5. 部署

```sh
cp scripts/edge-dns.sh /usr/libexec/edge-dns.sh && chmod 755 /usr/libexec/edge-dns.sh
cp scripts/edge-dns.conf.example /etc/edge-dns.conf      # 按 §1 的判定结果填种子候选
touch /etc/edge-dns.hosts /etc/edge-dns.state /etc/edge-dns.pool
uci add_list dhcp.@dnsmasq[0].addnhosts='/etc/edge-dns.hosts'
uci commit dhcp
/etc/init.d/dnsmasq reload
echo '* * * * * /usr/libexec/edge-dns.sh' >> /etc/crontabs/root
/etc/init.d/cron restart
EDNS_DRY=1 /usr/libexec/edge-dns.sh    # 干跑：落点前移到 /tmp/edge-dns/dry，不碰线上
/usr/libexec/edge-dns.sh               # 实跑
```

**现场路径与默认值不同时不要改脚本**：写 `/etc/edge-dns.env`，脚本启动会 source 它。
例如沿用现场已有的 `/etc/wb-pin.*` 文件名：

```sh
printf '%s\n' 'EDNS_CONF=/etc/wb-pin.conf' 'EDNS_STATE=/etc/wb-pin.state' \
  'EDNS_HOSTS=/etc/wb-pin.hosts' 'EDNS_POOL=/etc/wb-pin.pool' \
  'EDNS_STATUS=/tmp/dns-pin.status' > /etc/edge-dns.env
```

注意：`EDNS_STATUS` 若指向旧状态文件，面板无需改配置即可读到新数据，但字段含义按 §4 的 `po`/`v` 解释。
现场若在 `/etc/edge-dns.env` 里显式写了 `EDNS_POOL_MIN=2` 或旧版 `EDNS_IV_MAX`，会覆盖脚本新默认值，建议一并改掉或删除。

**与 dns-pin 共存注意**：

1. 同一域名不能同时被两套脚本写 hosts；切换时先注释掉 crontab 里旧脚本那一行，再启用新脚本；
2. 两套脚本的 state / hosts / pool 文件不要共用（字段格式不同，共用会互相破坏）；
3. 旧脚本与旧配置切换前先备份，回滚就是把 crontab 改回去并恢复备份文件。

## 6. 验证

```sh
cat /tmp/edge-dns.status                 # 每行一个域名：st / ip / sc / iv / po / v / ch / cv / ts
awk 'NF==2' /etc/edge-dns.hosts | sort  # 多 A：同一域名应有多行
nslookup <域名> 127.0.0.1               # 返回当前钉住 IP + 近期验证候选（不是全池/坏 IP）
tail -n 30 /tmp/edge-dns.log            # 评分、淘汰、切换、churn、DoH 记录
```

面板：`/monitor/` 的 DNS 钉住卡与详情页（`detail.html`）直接读取状态行；详情页「当前IP池大小」读 `po`，
「IP更换」在 edge-dns 模式下显示近 1 小时切换次数（`X 次/时`），`st=offline` 显示「无网」。

## 7. 已知边界

- **域名级（SNI）封锁**下换地址无效，钉住是负功——放进来之前先按 `reference/dns-pin.md` §1 判封锁层级；
- 测速与探测默认共用 `/robots.txt`，小响应域名（<512 B）速度分恒 0，速度维度失效，需要时在配置第 4 段配独立测速 URL；
- dnsmasq 多 A 轮转顺序不可控，慢地址会拖慢轮转到它的请求，只能靠评分淘汰；
- 状态行没有累计更换次数（只有近 1 小时窗口计数），面板不显示 `X 次/天`；
- 域名变动分只驱动池策略与可观测，不参与单个 IP 的 `raw` / `score` 排序。
- 规则 1 仅在池数量超过上限 80% 时生效；小池（默认 ≤12 个）不会因超时记录被规则 1 缩小；
  有超时记录却测不出速度的地址保持 0 分垫底，不享受未测速中位数保护。
- 探测分批冷却只统计本轮可达性探测的不同 IP 数（测速 `measure` 不计入）；拿不到熵时取冷却区间中点。
