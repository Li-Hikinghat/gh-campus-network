# DNS 钉住：适用范围、坑与验证

> 本文是 2026-12 在一台 ImmortalWrt 21.02 上的实测总结。
> 目标不是"翻墙"，而是**在目标站点有多个边缘 IP、且封锁只发生在部分 IP 上时，让域名解析落到能通的那个 IP**。
> 配套脚本：`scripts/dns-pin.sh`，示例配置：`scripts/dns-pin.conf.example`。

## 1. 先判定封锁层级（不判定就动手，大概率白做）

用**同一个 IP、只换 SNI**做控制变量。`curl --connect-to` 可以在保持 SNI/Host 不变的前提下改目的地：

```sh
IP=203.0.113.10
for sni in target.example.com cdn.example.net; do
  curl -sS -o /dev/null --connect-timeout 5 --max-time 8 \
    --connect-to "$sni:443:$IP:443" "https://$sni/" \
    && echo "$sni OK" || echo "$sni 失败"
done
```

（不用 `openssl s_client`：busybox 固件上常常没有 `timeout`，会卡住；curl 自带超时，且顺带验了证书是否属于该域名。）

| 现象 | 结论 | 本方法 |
|---|---|---|
| 同 SNI、换 IP 结果不同 | **IP 级封锁** | ✅ 有效 |
| 同 IP、换 SNI 结果不同 | **域名级（SNI）封锁** | ❌ 无效，只能代理 |
| 所有 IP、所有 SNI 都不通 | 整域封锁/路由不可达 | ❌ 无效 |

实测经验：CDN 主站常是 IP 级（一批边缘节点里有的黑洞、有的正常），站点前端/API 常是 SNI 级（TCP 能连、TLS 被 RST）。同一个站点不同子域可能分属两类——先测再配。

## 2. 原理与边界

- 只改 **A 记录**：客户端仍然直连目标，TLS 证书仍是目标站签发的，不装 CA、不解密流量。
- 只在**解析层**生效：设备必须真的用这台路由器当 DNS。客户端自带 DoH、或本机有第二个解析器/加速器时，可能被绕过（见 §5）。
- 不改善带宽：它只解决"连不上/连到死 IP"，不解决"跨境链路慢"。

## 3. 部署（四步）

```sh
# 1) 脚本与配置
cp dns-pin.sh /usr/libexec/dns-pin.sh && chmod 755 /usr/libexec/dns-pin.sh
cp dns-pin.conf.example /etc/dns-pin.conf      # 按 §1 的结果填候选
touch /etc/dns-pin.hosts

# 2) 让 dnsmasq 读这个 hosts 文件
uci add_list dhcp.@dnsmasq[0].addnhosts='/etc/dns-pin.hosts'
uci commit dhcp
/etc/init.d/dnsmasq reload     # 生成新配置；文件内容的后续变更由脚本 HUP 处理

# 3) 定时自愈（2 分钟一次；被封锁的域名会自动退避 30 分钟）
echo '* * * * * /usr/libexec/dns-pin.sh' >> /etc/crontabs/root   # 每分钟唤醒，脚本内部节流
/etc/init.d/cron restart

# 4) 干跑 + 实跑
DNS_PIN_DRY=1 /usr/libexec/dns-pin.sh
/usr/libexec/dns-pin.sh
cat /etc/dns-pin.state /etc/dns-pin.hosts
```

验收：`nslookup <host> 127.0.0.1` 只返回钉住的那个 IP；客户端 `nslookup <host>` 同样；停掉目标 IP（见 §6）后能在十几秒内自动切走。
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

开了 UA3F（TPROXY 透明代理）时，本机所有 TCP 都由它终结再重发，`curl -w '%{time_connect}'` 量到的是**到路由器的距离（1–2 ms）**，不是到目标的 RTT。
所以探针必须发**完整 HTTPS 请求**（`--resolve` + 真 URL），不能只看 connect 是否成功。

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
做法：cron 每分钟唤醒，脚本内部用时间戳门控，间隔在 **2–6 分钟**之间随机；到点才真正探测，没到点直接退出（一次 `date` 的开销）。
降频的代价要认清：钉住的 IP 死了之后，最坏要等一个完整间隔才换。实测 23 小时里只有 github / steam 会换 IP（各 71 / 87 次），其余域名零变更——所以间隔取 2–6 分钟只影响这两个本来就抖的域名。

**夜间静默**。00:00–07:59 直接退出：不探测、不切换。这个时段失效就让它失效，08:00 第一轮再修。
代价是夜间故障要等到早上；好处是整夜没有任何周期性流量。

**残留锁**。`mkdir` 锁在进程被强杀（OOM、`kill -9`、手动中断）时会留下目录，之后所有运行都会直接退出，表现为"脚本再也不干活"。
脚本会检查锁目录的 mtime，超过 10 分钟视为残留并清理。

### 4.10 面板上的「x/y 可达 IP」是逐候选探测换来的

装了监控面板（`monitor/`，见 `README.md` §3.1）后，`/monitor/` 会多一张 **DNS 钉住** 卡（没装 `dns-pin.sh` 时这张卡不出现）。每行一个域名，颜色和文字都由本轮实测决定：

| 显示 | 颜色 | 含义 |
|---|---|---|
| `5/5 可达IP` | 绿 | 配置的候选全部能通，当前钉住的 IP 可用 |
| `2/5 可达IP` | 黄 | 只有部分候选能通（这里正是钉住发挥作用的场景），或钉住的 IP 是靠 DoH 兜底拿到的（会是 `0/N`） |
| `解绑*直连` | 红 | 全部候选都不通，该域名已解除钉住、回落上游解析 |

几个必须知道的点：

- **状态文件契约**：`/tmp/dns-pin.status`，每行一个 JSON 对象 `{"h":域名,"ok":可达数,"tot":实探数,"st":"pinned|unpinned","ip":钉住的IP,"ts":时刻}`。采集器只做字符串拼接（`"pin":[<原样>]`），不解析——所以脚本写坏一行，坏的是这一行，不会让整个面板白屏。面板每行左边显示 `域名 · IP`，右边显示 x/y，悬停看本轮实探明细。
- **`ip` 字段是给面板用的**：有它就不用在面板上再翻 `hosts` 才知道钉到了哪个地址。
- **`tot` 的含义取决于实现**：`dns-pin.sh`（探全部候选）的 `tot` 是配置候选数；现场那版 `wb-dns-pin-v3.sh` 找到可用 IP 就停，`tot` 是**本轮实探数**（通常是 1），所以显示 `1/1` 属正常，不是"只有 1 个候选"。
- **`tot` 只数配置行里的候选**，不含 DoH 补出来的；`ok` 是本轮真的探通的个数。要拿到这个数字，脚本必须**把每个候选都探一遍**——原来"当前 IP 通了就跳过"的做法省了 4 次请求，但也就没有 x/y。
- **代价**：探测次数从每域名每轮 1 次变成候选数（5 个候选 ≈ 5 次轻量请求，约每 2–3 分钟一轮）。候选全不通时最坏 `候选数 × 6 s`，一轮可能跑 30 秒以上：`mkdir` 锁会让重叠的下一轮直接退出，不会叠加，但日志里会看到"隔一轮才更新"。接受不了就把候选列砍到 3 个以内，或把 `--max-time` 调小。
- **切走仍然要二次确认**：全量探测只用来计数和挑候选，真正决定切换的那次会再确认一遍（当前 IP 首探失败也会再确认一次），避免单次抖动就换 IP。
- **状态文件**：`/tmp/dns-pin.status`，每行一个 JSON 对象（`h`/`ok`/`tot`/`st`/`ts`），落在 tmpfs，不写闪存。只有**完整跑完一轮**才整体替换；脚本被中断时面板继续显示上一轮，而不是半截数据。
- **夜间静默会被标出来**：00:00–07:59 不运行，面板对超过 20 分钟的数据标「已过时」并把行调暗。这不是故障，08:00 第一轮跑完就恢复。
- 手动看状态：`cat /tmp/dns-pin.status`；干跑时 `DNS_PIN_DRY=1` 会把 `[DRY] status <域名> <x>/<y> <pinned|unpinned>` 打到 stdout，不覆盖面板数据。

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
time /usr/libexec/dns-pin.sh        # 应切回可用 IP
nslookup "$HOST" 127.0.0.1          # 应恢复
```

探测超时 3 s 时，自愈约 7 s；超时 8 s 时约 18 s。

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
| 被 DNS 污染的域名 | 污染 + 可能 SNI | ⚠️ | 需先拿到真实 IP；仍可能被 RST |

> 判断依据始终是 §1 的控制变量实验，不要凭"时通时不通"猜。
