# DNS 钉住：适用范围、坑与验证

> 本文是 2026-12 在一台 ImmortalWrt 21.02 上的实测总结。
> 目标不是"翻墙"，而是**在目标站点有多个边缘 IP、且封锁只发生在部分 IP 上时，让域名解析落到能通的那个 IP**。
> 配套脚本：`scripts/dns-pin.sh`，示例配置：`scripts/dns-pin.conf.example`。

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

判据盯 `rc` 和 `%{time_appconnect}`，不要盯 `time_connect`（见 §4.4）：`rc=28` 且 `tls=0.000000` = 连上了但握手没走完，是典型 SNI 被吃；`rc=0` 即使 HTTP 状态是 403/404/500 也证明**整条 TLS + HTTP 往返是通的**。

实测经验：CDN 主站常是 IP 级（一批边缘节点里有的黑洞、有的正常），站点前端/API 常是 SNI 级（TCP 能连、TLS 被 RST 或静默丢包）。同一个站点不同子域可能分属两类——先测再配。

### 1.3 第三步：只有判成 IP 级才往下走

判成 SNI 级就停手——钉住只是把客户端指向同一个会被拦的 SNI，除了增加维护成本没有任何收益。部署、自愈、回滚见 §3 起。

**2026-12 实测案例（脱敏，SNI 级）**：某站点 CDN 后缀未被拦、主域与 API 域被拦。同一台机器、同一个边缘 IP、同一分钟：

| SNI | 结果 |
|---|---|
| `k.<cdn 后缀>` | `rc=0`，HTTP 404，TLS 0.149 s |
| `static.<cdn 后缀>` | `rc=0`，HTTP 500，TLS 0.267 s |
| `<主域>` | `rc=28` 超时，TLS 从未建立 |
| `api.<主域>` | `rc=28` 超时，TLS 从未建立 |

同期 DNS 侧：主域、API 域、登录域三个都被投毒，CDN 域解析正常。**结论：IP 是真的、可达的，被拦的是 SNI。** 这种组合下把 DoH 的真实 IP 钉进 hosts 不会有任何改善——客户端 ClientHello 里的 SNI 仍然是主域，一样被吃。能通只能改变 SNI 与落点本身（本地反代 / 代理），不是 DNS 能解决的问题。

反过来这也解释了"为什么本机装个带本地反代的加速器就能用、而路由器上改 DNS 没用"：前者动了 SNI 与落点，后者只动了 A 记录。


## 2. 原理与边界

- 只改 **A 记录**：客户端仍然直连目标，TLS 证书仍是目标站签发的，不装 CA、不解密流量。
- 只在**解析层**生效：设备必须真的用这台路由器当 DNS。客户端自带 DoH、或本机有第二个解析器/加速器时，可能被绕过（见 §5）。
- 不改善带宽：它只解决"连不上/连到死 IP"，不解决"跨境链路慢"。
- **只在"有网"时工作**（2026-12-13 起）：前置闸走 `/usr/libexec/net-state.sh`，`online` 之外（`captive` 被门户劫持、`offline`、`unknown`）一律跳过本轮。原因是断网/未认证时探针必然全灭，会被读成"这些 IP 都死了"——白换地址、白写闪存、白 HUP dnsmasq，连续 3 轮还会把所有域名一起解绑。跳过时**不动 `status`**，面板靠"超 20 分钟"标出数据已过时。临时关掉：`DNS_PIN_REQUIRE_NET=0`。

## 3. 部署（四步）

```sh
# 1) 脚本与配置
cp dns-pin.sh /usr/libexec/dns-pin.sh && chmod 755 /usr/libexec/dns-pin.sh
cp net-state.sh /usr/libexec/net-state.sh && chmod 755 /usr/libexec/net-state.sh   # 前置闸；缺了则自动不判网
cp urandom.sh /usr/libexec/urandom.sh && chmod 755 /usr/libexec/urandom.sh         # 真随机节拍；缺了退固定 180s
cp dns-pin.conf.example /etc/dns-pin.conf      # 按 §1 的结果填候选
touch /etc/dns-pin.hosts

# 2) 让 dnsmasq 读这个 hosts 文件
uci add_list dhcp.@dnsmasq[0].addnhosts='/etc/dns-pin.hosts'
uci commit dhcp
/etc/init.d/dnsmasq reload     # 生成新配置；文件内容的后续变更由脚本 HUP 处理

# 3) 定时自愈（每轮 2–6 分钟；被封锁的域名会自动退避 10 分钟）
echo '* * * * * /usr/libexec/dns-pin.sh' >> /etc/crontabs/root   # 每分钟唤醒，脚本内部节流
/etc/init.d/cron restart

# 4) 干跑 + 实跑
DNS_PIN_DRY=1 /usr/libexec/dns-pin.sh
/usr/libexec/dns-pin.sh
cat /etc/dns-pin.state /etc/dns-pin.hosts
```

验收：`nslookup <host> 127.0.0.1` 只返回钉住的那个 IP；客户端 `nslookup <host>` 同样；停掉目标 IP（见 §6）后能在**下一个探测轮次**（2–6 分钟）内自动切走。
装了监控面板的，`/monitor/` 上那张 DNS 钉住卡应与手工探测结果一致（见 §4.10）。

## 4. 七个坑（都踩过）

### 4.1 `ubus call dnsmasq reload` 可能不存在

某些固件返回 `Command failed: Method not found`。脚本里如果写成
`ubus call dnsmasq reload || /etc/init.d/dnsmasq reload`，第一条必失败，第二条在**配置未变化**时也不会重启进程。

### 4.2 `/etc/init.d/dnsmasq reload` 不重读 addn-hosts

实测：往 addn-hosts 里加一条新记录后 `reload`，查询不到；`restart` 才能查到。
只有 `kill -HUP $(pidof dnsmasq)` 会重读 hosts 文件。

### 4.3 新加入的域名可能被旧缓存压住

即使 HUP，若该域名在加入钉住之前已经被解析过（dnsmasq 缓存里有 CNAME/A 链），新加的 hosts 记录可能不生效。
脚本的处理：HUP 后逐条校验，**校验失败就 restart 一次兜底**。这是必须的，否则会出现"配置文件对、客户端拿到的还是旧值"。

### 4.4 只测 TCP 会被透明代理骗过

开了 UA3F（TPROXY 透明代理）时，本机所有 TCP 都由它终结再重发，`curl -w '%{time_connect}'` 量到的是**到路由器的距离**，不是到目标的 RTT。
所以探针必须发**完整 HTTPS 请求**（`--resolve` + 真 URL），不能只看 connect 是否成功。

这个失真不止影响精度，会让人**把"UA3F 上游失败"误判成"线路不通"**。UA3F 的挂载点不止 PREROUTING：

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


### 4.5 TTL=0 是好事，也是代价

hosts 记录经 dnsmasq 返回时 TTL=0：变更立即生效（客户端不缓存），代价是每次连接都查一次 DNS。
本地解析实测中位 1.5 ms，可以忽略；但如果上游解析很慢，TTL=0 会放大延迟。

### 4.6 busybox 的几个坑

- `pgrep -x` 不可靠（可能直接不识别），判断进程用 `pidof`。
- `sleep 0.3` 不支持小数，只能整秒。
- `date +%s%N` 不返回纳秒，计时用 `time` 或外部工具。
- `diff <(...)` 不支持进程替换，先解包到 /tmp 再比。

### 4.7 并发与抖动

cron 与手动执行可能撞车：用 `mkdir` 锁。切换要"当前 IP 可用就不动"，否则每次探测都重建 hosts，DNS 抖动。

### 4.8 全部候选都失败时，不要继续指着死 IP

两种处理方式，实测差别很大：

| 处理 | 结果 |
|---|---|
| 保留最后可用值 + 退避 30 分钟 | 客户端在这 30 分钟里**必然连不上**，因为钉住的是一个已经死掉的 IP |
| **解除该域名的钉住**（回落到上游解析）+ 退避 10 分钟 | 最坏情况与"没做钉住"一样，最好情况上游已经换到可用 IP |

脚本现在的做法是后者：只解绑这一个域名，其它域名不受影响；退避 10 分钟后重新探测。
注意这不是"清空整个 hosts 文件"——那会一次影响所有域名。

另外，探测 URL 要选轻量端点（`/robots.txt`、`/health` 这类），不要用首页：
首页大、还依赖子资源，容易把"能连但慢"误判成"不可达"。

**统一用 `https://<host>/robots.txt`**。理由：静态、几百字节、几乎所有站点都有，
且不依赖业务接口——业务接口改版或下线会让探针变成 404 / 超时，那是"配置过期"，
不是"线路坏了"，两者在日志里很难区分。实测过的反例：某站 `https://<host>/v3/config`
返回 404，探针却一直"通过"（只看 exit code），等于从未真正验活。

**探针大小是个真问题，不是洁癖**。2026-12 实测：某线路对 GitHub 限速到 40–50 KB/s，
原来用 `https://github.com/manifest.json` 做探针，`--max-time 6` 下必然超时 → 判"不可达" →
换 IP → 6 分钟后新 IP 同样超时 → 再换回来。日志表现为每 6 分钟一轮
`current X unreachable` + `pinned Y` + `hosts rebuilt`，伴随一次 `dnsmasq` SIGHUP。
问题不在 IP，在探针：三个候选 IP 实测都是"TLS 0.1–0.5 秒、吞吐 40–50 KB/s"。

现在 `probe()` 改成**先 HEAD，失败再 GET 前 1 KB**，并且只判可达性、不看状态码
（403/404/405 同样证明 TLS + HTTP 往返正常）。同一条线路同一 IP：
`HEAD /robots.txt` 0.18 秒返回，`GET /manifest.json` 6 秒超时。
超时可用 `DNS_PIN_PROBE_TIMEOUT`（默认 8 秒）调整。

判断依据：**探针只回答"这条路径现在能不能完成一次 HTTPS 往返"**，
不要让它顺带回答"内容对不对""速度够不够"——那两个问题会把钉住逻辑拖进抖动。

### 4.9 节拍：抖动、夜间静默、残留锁

**抖动**。固定 2 分钟一次，量并不大（每域名约 30 次/小时），但"精确节拍 + 同一 SNI + 同一 TLS 指纹"比流量本身更像自动化。
做法：cron 每分钟唤醒，脚本内部用时间戳门控，间隔是 **真随机 120–360 s**（`/usr/libexec/urandom.sh`，熵源 `/dev/urandom`；不用 `awk srand(时间)`，种子可预测等于没有随机）；到点才真正探测，没到点直接退出（一次 `date` 的开销）。
降频的代价要认清：钉住的 IP 死了之后，最坏要等一个完整间隔才换。实测 23 小时里只有 github / steam 会换 IP（各 71 / 87 次），其余域名零变更——所以间隔取 2–6 分钟只影响这两个本来就抖的域名。

**夜间静默**。00:00–07:59 直接退出：不探测、不切换。这个时段失效就让它失效，08:00 第一轮再修。
代价是夜间故障要等到早上；好处是整夜没有任何周期性流量。

**无网静默**（2026-12-13 起）。`net-state.sh` 判成非 `online` 就跳过本轮：不探测、不动 hosts、不动 status，节拍照常推进到下一个 2–6 分钟。同一状态连续出现只记一行日志（`/tmp/dns-pin.netstate` 记住上次状态），网恢复时补一行 `resume`。这解决的是"断网期间把 6 个域名全部判死"——那种情况下探测失败与地址好坏无关。

**残留锁**。`mkdir` 锁在进程被强杀（OOM、`kill -9`、手动中断）时会留下目录，之后所有运行都会直接退出，表现为"脚本再也不干活"。
脚本会检查锁目录的 mtime，超过 10 分钟视为残留并清理。

### 4.10 面板上的 DNS 钉住卡只报状态

装了监控面板（`monitor/`，见 `README.md` §3.1）后，`/monitor/` 会多一张 **DNS 钉住** 卡（没装 `dns-pin.sh` 时这张卡不出现）。每行一个域名 + 当前钉住的地址，右侧只有一个状态词：

| 显示 | 颜色 | 含义 |
|---|---|---|
| `正常` | 绿 | 当前钉住的地址本轮探测通过 |
| `异常` | 黄 | 新旧候选全不通，但还没到连续阈值，仍钉着旧地址（悬停看「新旧 N 个IP全不可达qwq」，N 是本轮实探地址数） |
| `直连` | 红 | 已解除钉住，回落上游解析（并退避 10 分钟） |

**为什么不显示"几个 IP 可达"**。这个分母只有两种取值方式，两种都是坏信息：

- **探全部候选**：每轮多花 3–4 次请求，在限速线路上还更容易把"慢"判成"死"；换来的数字没人会据此做决定。
- **短路探测**（找到能用的就停）：稳态下恒等于 `1/1`，看着像"只剩一个 IP 可达"。2026-12 实测同一时刻：面板全是 `1/1`，而 github 的 4 个候选里 3 个可达、workbuddy 的 3 个候选全部可达。这不是显示 bug，是计数口径——旧版把 `tot` 记成"本轮实探数"，新版干脆不记。

**唯一的例外是全不通那一轮。** 这一轮必然把所有候选都探过（没有能短路的目标），所以"实探数"就是真值，不是被短路压扁的分母。状态字段 `c` 记的就是这个数，悬停显示成「新旧 N 个IP全不可达qwq」——它回答的是"到底试了几个"，不是"几个能通"。反过来说，`c` 只在 `st=failing` 时有意义，其余状态写 0；面板读到 `c=0`（比如老固件留下的状态行）就退回不带数字的说法。

所以状态文件只留状态（外加全不通时的实探数）。要明细就手工探一轮：

```sh
for ip in <候选1> <候选2> <候选3>; do
  curl -sSI -o /dev/null -m 8 --connect-timeout 4 \
    --resolve <host>:443:$ip https://<host>/robots.txt \
    && echo "$ip OK" || echo "$ip FAIL"
done
```

几个必须知道的点：

- **状态文件契约**：`/tmp/dns-pin.status`，每行 `{"h":域名,"st":"pinned|failing|unpinned","ip":当前地址,"n":连续失败轮数,"c":本轮实探地址数,"p":当前IP池大小,"ch":IP更换次数,"ct":最近更换/首次钉住时刻,"ts":时刻}`。采集器只做字符串拼接（`"pin":[<原样>]`），不解析——写坏一行只坏这一行，不会让整个面板白屏。`p`/`ch`/`ct` 是 2026-12-16 新增的附加字段，旧状态行没有它们时详情页显示 `—`。
- **`ip` 字段是给详情页用的**：有它就不用在面板上再翻 `hosts` 才知道钉到了哪个地址。`st=unpinned` 时为空，详情页显示 `—`；主面板卡片不显示 IP。
- **老版本兼容**：v2 的状态行还带 `ok`/`tot`，面板已不读这两个字段，残留不影响显示。
- **只有完整跑完一轮才整体替换**：脚本被中断（信号、OOM）时面板继续显示上一轮，而不是半截数据。
- **夜间静默会被标出来**：00:00–07:59 不运行，面板对超过 20 分钟的数据标「已过时」并把行调暗。这不是故障，08:00 第一轮跑完就恢复。
- 手动看状态：`cat /tmp/dns-pin.status`；干跑时 `DNS_PIN_DRY=1 /usr/libexec/dns-pin.sh` 会把 `[DRY] status <域名> <pinned|unpinned> <ip>` 打到 stdout，不覆盖面板数据。

### 4.11 连续失败才回落，IP 池按奖惩自管

**一轮全不通就解绑，是抖动的放大器。** 实测同一天：某个 CDN 域名在两个边缘地址之间来回跳两次；`github.com` 17:05 被判「全不通」→ 解绑 → 17:19 又钉回**同一个 IP**。原因很简单：一次 8 秒超时不足以证明"这个地址死了"，而解绑的代价是把域名交给上游解析——上游大概率还给你同一批地址。

现在的判定改成三级：

| 连续全不通轮数 | 动作 | 面板 |
|---|---|---|
| 1–2 | 保持钉住旧地址不动，计数 +1 | `异常`（黄），`n` 递增 |
| ≥3 | `state_del` + 退避 600 秒 + 计数清零 | `直连`（红） |
| 任意一轮恢复 | 计数清零 | `正常`（绿） |

计数落在 `/tmp/dns-pin-fail/<host>`（tmpfs）：不磨闪存，重启归零——重启后重新数一遍正好是想要的行为。阈值 `DNS_PIN_FAIL_ROUNDS` 可调。

**IP 池：不通就长，稳定就缩。** 池子是 `/etc/dns-pin.pool`，每行 `域名 ip ip ...`，顺序即探测优先级。首次见到域名时用 conf 的候选播种，之后 conf 只提供探测 URL，不再回读候选。

| 本轮结果 | 动作 | 边界 |
|---|---|---|
| 当前地址通（稳定轮） | 每**连续 2 个**稳定轮删池尾 1 个（跳过当前地址）；中途出现不通轮则连续计数归零 | 下限 2 |
| 当前地址不通、找到替代 | 换地址 + 补 2 个 DoH 新地址 | 上限 8 |
| 全部不通 | 同样补 2 个 + 计数 +1 | 上限 8 |

**DoH 多源（池 ≤ 3 时）**：池子小的时候扩池改问两个 DoH 源——腾讯 `doh.pub` 与阿里 `dns.alidns.com/resolve`（alidns 必须用 `/resolve` 的 JSON 接口，`/dns-query` 只收 wireformat）。顺序由 `/usr/libexec/urandom.sh` 的 `urandom_range` 随机决定；先问第一个源，它给出的地址里只要有一个探通（`found` 非空）就短路，不再请求第二个源；两个源都问了仍全不通时，两边的应答一起交给 `pool_expand` 进池。池 > 3 时保持单源（腾讯）。阈值用 `DNS_PIN_POOL_MULTI_MAX`（默认 3）调。**重复应答重试**：两个源都返回了、且返回的 IP 去重排序后完全相同（等于只拿到一个候选）且当前池 > `DNS_PIN_DUP_RETRY_POOL_MIN`（默认 3）时，向先请求的那个源再请求一次——DoH 会轮换应答，通常能拿到另一个边缘地址。

**缩池节流**：稳定轮不再每轮都删池尾，而是连续计数到 `DNS_PIN_SHRINK_ROUNDS`（默认 2）才删 1 个并清零；计数落在 `/tmp/dns-pin-ok/<host>`（tmpfs），任何一轮当前地址不通就归零。这样失败轮刚扩进池的地址至少能活过两个稳定轮，而不是 2–6 分钟后就被缩掉。

四个实现细节，都是踩过才写对的：

- **淘汰和追加必须一次算完**。分两步做（先删尾、再追加）时，第二个新地址会把刚追加的第一个当成"池尾"挤掉，实际每轮只进 1 个。桩测里 `+2` 变成 `+1` 就是这么来的。
- **满 8 后不再增长，改为等量淘汰**。只封顶不淘汰的话，8 个地址全死时池子会永久卡住，而"全死"恰恰是最需要换一批地址的时候。
- **淘汰永远跳过当前钉住的地址**。否则缩池可能把正在生效的那条删掉，下一轮又得重新找。
- **多源只在池小的时候用，且探到可用即停**。两个 DoH 都问会让每次不通轮多一次请求；第一个源已经能给出可用地址时不再问第二个，既有更多候选可扩池，也不给限速线路添无谓流量。

代价要认：池 ≤ 3 的「不通轮」最多多一次 DoH 查询（两源应答重复且池 > 3 时再多一次重试）；池子越大单轮探测次数越多（8 个 × 8 秒最坏 64 秒），靠锁保证不叠轮，日志里会出现"隔一轮才更新"。边界都能用环境变量改：`DNS_PIN_POOL_MIN` / `DNS_PIN_POOL_MAX` / `DNS_PIN_POOL_GROW` / `DNS_PIN_POOL_MULTI_MAX` / `DNS_PIN_DUP_RETRY_POOL_MIN` / `DNS_PIN_SHRINK_ROUNDS`。

### 4.12 落点：哪些在闪存、哪些在 tmpfs

整条链路只有两类文件，混了会在排障时找错地方：

| 类别 | 文件 | 介质 | 重启后 | 为什么这么放 |
|---|---|---|---|---|
| 需跨重启保留 | `conf` / `state` / `hosts` / `pool` | `/etc`（overlay） | 保留 | `dnsmasq` 启动时 `addnhosts` 指向 `hosts`，文件不在就没有钉住记录；且重启后要等 2–6 分钟才有首轮探测，这段窗口内全部域名回落上游 |
| 一次性 | `status` / `log` / `lock` / `sched` / `skip` / `fail` / `ok` | `/tmp`（tmpfs） | 清空 | 失败计数与稳定轮计数归零正好等于"重新开始数"；面板不会读到隔夜的旧状态 |

`/etc/dns-pin.env` **只改路径、不改介质**：把 `state` 指到 `/etc/wb-pin.*` 仍在 overlay 上。

写入量（2026-12 现场，6 域名实测）：1.8 次重建/小时、单次约 1 KB（`hosts` ≈255 B + 必要时 `state`/`pool`）→ **不足 50 KB/天**；稳定域名零写入（某域名连续 15 小时未变）。为省这点写入把 `state` 迁到 `/tmp` 不划算——换来的代价是重启后几十分钟内所有域名回落上游解析。

> 常见误引：把 `README.md` 里 monitor 面板的"JSON 落 `/tmp` 不磨闪存"当成 dns-pin 的状态落点。脚本第 36–39 行默认值本来就是 `/etc/dns-pin.*`，从来没有"状态落 /tmp"的注释。

## 5. 客户端侧的两个隐形坑

### 5.1 第二个解析器会绕过钉住

Windows 上如果存在第二个 DNS（例如热点/ICS 虚拟网卡残留 `192.168.137.2`），解析可能走它，路由器钉住完全看不到效果。
判别：向一个**不存在的 IP** 发 DNS 查询，如果还能收到应答，说明链路上有拦截/改写（路由器的 `REDIRECT --to-ports 53` 也会造成这个现象，要结合源地址判断）。

### 5.2 加速器的 DNS 优选会盖掉钉住

游戏加速器（网易 UU、外星仔等）常带"DNS 优选"：驱动层拦截特定域名，返回它自己的 IP 列表。
表现：路由器本地查是 A，客户端查是另一批 B。此时本方法对那批域名无效，两者互斥——要么关加速器，要么让它接管。

### 5.3 IPv6 DNS 造成 2 秒白等

路由器通过 RA/DHCPv6 把 ULA（如 `fdba:xxxx::1`）作为 DNS 下发，但客户端到该地址不通时，Windows 每次解析先等 IPv6 超时（2 s）再回落 IPv4。
判别：客户端 `ping -6 <ULA>` 不通，但路由器 `ping6 <客户端 ULA>` 通。
修复（只停 DNS 通告，保留地址自动配置）：

```sh
uci set dhcp.lan.ra_dns='0'
uci set dhcp.lan.dhcpv6='disabled'
uci commit dhcp && /etc/init.d/odhcpd restart
```

已经缓存的旧 DNS 条目要等客户端重启/重连 Wi-Fi 才消失；期间用 `Resolve-DnsName` 测，耗时应已回到毫秒级。

## 6. 故障注入测试（验证自愈）

```sh
# 把某个域名的钉住改成不可达地址（只改这一行），HUP 生效后再跑脚本
HOST=target.example.com
sed -i "s#^[0-9.]* $HOST\$#192.0.2.1 $HOST#" /etc/dns-pin.hosts
kill -HUP "$(pidof dnsmasq)"
nslookup "$HOST" 127.0.0.1          # 应返回 192.0.2.1
time /usr/libexec/dns-pin.sh        # 第 1 轮：应切回可用 IP（池里还有别的地址）
nslookup "$HOST" 127.0.0.1          # 应恢复
```

要验证「连续三轮才解绑」，得让**池里所有地址**都不可达——把 `state` 和 `pool` 里的地址全换成 `192.0.2.x` 再连跑三次：

```sh
cat /tmp/dns-pin.status             # 第 1、2 次：st=failing，n=1、2；state 仍有旧地址
cat /tmp/dns-pin.status             # 第 3 次：st=unpinned，state 行消失，/tmp/dns-pin-skip/<host> 出现
```

上面 `time` 测的是**手工跑一轮**的耗时：超时 3 s 约 7–10 s，超时 8 s 约 20–30 s（当前地址要连探两次才认死，再逐个探候选）。
定时任务的实际自愈窗口由节拍决定（2–6 分钟，见 §4.9），不是这个数字。

## 7. 回滚

```sh
uci del_list dhcp.@dnsmasq[0].addnhosts='/etc/dns-pin.hosts'
uci commit dhcp
sed -i '/dns-pin\.sh/d' /etc/crontabs/root
/etc/init.d/cron restart
rm -f /etc/dns-pin.hosts /etc/dns-pin.state /usr/libexec/dns-pin.sh
kill -HUP "$(pidof dnsmasq)"
```

改动前先 `sysupgrade -b /root/backup-$(date +%Y%m%d).tar.gz`，并把备份取回本机；恢复用 `sysupgrade -r`。

## 8. 适用清单（实测结论，脱敏）

| 目标类型 | 封锁层级 | 换 IP 有效 | 备注 |
|---|---|---|---|
| CDN 主站（多边缘、部分 IP 黑洞） | IP 级 | ✅ | 典型场景；不同解析器给出的边缘不同 |
| 站点 API/前端（TLS 被 RST） | SNI 级 | ❌ | 只能代理 |
| 静态资源 CDN | 通常正常 | — | 无需处理 |
| 被 DNS 污染的域名 | 污染 + 可能 SNI | ⚠️ | 需先拿到真实 IP；仍可能被 SNI 吃掉（§1.3 实测案例） |
| CDN 后缀放行、主域被拦 | SNI 级 | ❌ | 同一 IP 换 SNI 即见分晓，钉住是负功 |

> 判断依据始终是 §1 的控制变量实验，不要凭"时通时不通"猜。
> 结论有时效：名单更新、CDN 换边缘都会改判，做过就记日期。
