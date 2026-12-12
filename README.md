# 广航校园网 × ImmortalWrt 实战笔记

> 广州航海学院（下称「广航」）校园网在 OpenWrt/ImmortalWrt 上的**自动认证 + 防共享检测**实践。
> 结论来自一台真机：MTK Filogic 系列运营商定制路由器（双核 Cortex-A53）+ ImmortalWrt 21.02-SNAPSHOT。
>
> **运营商：中国移动已实测通过；电信未验证**，见 §6。
> **本项目由 DSH 助力完成** —— 从抓包定位门户协议、修复 UA3F 崩溃循环，到出口看门狗与 WiFi 排障，全程在对话中逐步验证落地。2026-10。
>
> **许可证 [PolyForm Noncommercial 1.0.0](LICENSE)（禁止商用）**，是 **source-available** 而非 OSI 开源，见 §11。
> **作者保留全部商业权利**（售卖 / 付费服务 / 商业授权 / 双许可），且**不继承**给 fork、衍生作品与下游，见 [`NOTICE`](NOTICE)。
> **免责：仅供个人学习研究，请遵守学校校园网管理规定，风险自负**，见 §7。
>
> 本文只讲「是什么、为什么、踩过什么坑」。**完整部署命令、验证、回滚与操作纪律见 [`SKILL.md`](SKILL.md)**——它同时是给 AI agent 的可执行手册。

---

## ⚠️ 买路由器前必须确认（这一节能帮你省一台路由器的钱）

这套方案的地基只有三件事：**内核里有 nftables（或至少 NFQUEUE）**、**能装包**、**WAN 口是独立网口**。
缺任何一条，UA3F 要么装不上、要么一启动就崩、要么配了等于没配。

### 必须满足（按优先级）

| #   | 能力                                                       | 为什么必须                                  | 怎么验                                           |
| --- | ---------------------------------------------------------- | ------------------------------------------- | ------------------------------------------------ |
| 1   | **nftables**（`CONFIG_NF_TABLES=y`）+ `nft` 命令           | UA3F 3.x 的现代后端，有它就不需要 NFQUEUE   | `which nft && nft list ruleset`                  |
| 2   | **或** NFQUEUE（`CONFIG_NETFILTER_XT_TARGET_NFQUEUE=m/y`） | 老内核的退路：UA3F 的 `desync`/`tcpts` 靠它 | `zcat /proc/config.gz \| grep NFQUEUE`           |
| 3   | `xt_TPROXY` 或 `nft_tproxy`                                | TPROXY 透明代理必需                         | `ls /lib/modules/$(uname -r)/ \| grep -i tproxy` |
| 4   | `ipset`                                                    | UA3F 用 ipset 维护 LAN / 跳过表             | `which ipset`                                    |
| 5   | 能用的包管理器 + 源                                        | 装 UA3F 及其依赖                            | `opkg update` 或 `apk update` **不报错**         |
| 6   | 独立 WAN 口（不是单网口）                                  | 校园网进、LAN 出，物理隔离                  | `cat /etc/board.json` 看 `wan.device`            |

### 加分项

- `CONFIG_NETFILTER_XT_TARGET_TCPOPTSTRIP`：能在转发路径上直接剥 TCP 时间戳，不用像本文这样绕
- 内核 ≥ 5.10（OpenWrt 23.05+ / ImmortalWrt 24.10+），内存 ≥ 256MB（UA3F 二进制就有 15MB）
- **官方主线固件**（OpenWrt / ImmortalWrt 都能 `sysupgrade`，软件源常年可用）

### 千万别买 / 别用

- **MTK 原厂 SDK 固件**：没有 `/etc/config/wireless`，无线配置写在 `/etc/wireless/mediatek/*.dat` 里，改信道/加密必须重启——本文这台就是，血泪
- **"精简版/加速版"固件**：netfilter 模块常被裁掉，UA3F 直接 crash loop
- **21.02 及更老分支**：没有 nftables，软件源基本全 404（本文设备就是 21.02-SNAPSHOT，`opkg update` 全军覆没）
- **单网口设备**：没法同时接校园网和 LAN

> **一句话**：下单前先看参数表；到货 7 天内 SSH 进去跑 `nft list ruleset` 和 `opkg update`，两个都通再留下，不通就退。

---

## 0. 结论速览（急着用就看这段）

| 问题                      | 一句话答案                                                                            |
| ------------------------- | ------------------------------------------------------------------------------------- |
| 学校用什么认证            | **城市热点 Dr.COM（BOSS 版）**，门户 `http://1.1.1.1:8888/`，路径 `/webauth.do`       |
| 能用深澜/ePortal 的工具吗 | **不能**。`/eportal/portal/login` 返回 404，`campus-auth-guardian` 这类插件在这没用   |
| 运营商                    | **移动已实测通过**（账号就是手机号）；**电信未验证**，见 §6                           |
| 认证怎么算成功            | 探测 `http://connect.rom.miui.com/generate_204`：**302 = 被门户劫持，204 = 真的通了**（地址可在 `/etc/config/wan-probe` 改，带备选） |
| 核心组件                  | `campus-drcom`（认证保活）+ `campus-guard`（断线回退）+ `ua3f`（改 UA/TTL）           |
| 最大的坑                  | 把校园口设成唯一默认出口、又没有回退机制 → 门户一挂就全网断（见 4.1）                 |
| 第二大的坑                | UA3F 的 `l3_rewrite_tcpts` 依赖 NFQUEUE，而这固件内核没编 → 无限崩溃循环              |

---

## 1. 广航校园网的实际形态

### 1.1 认证系统

未认证时访问任意 HTTP 会被网关 302 到门户，地址形如：

```
http://1.1.1.1:8888/webauth.do?wlanacip=1.1.1.1&wlanacname=hhxy&wlanuserip=<你的IP>&mac=<你的MAC>&vlan=<楼栋VLAN>&url=<原URL>
```

- `wlanacname=hhxy` —— 航海学院，**这个值是关键**，缺了它会返回「未知网关，请检查接入设备是否配置正确!」
- `vlan=<楼栋VLAN>` —— 业务 VLAN，**每栋楼不同**，四位数字；本文不写具体值，换楼必须重新抓一次跳转
- 门户是 **Dr.COM 城市热点 BOSS**（页面里有 `JSESSIONID-BOSS-0`），不是深澜

### 1.2 认证动作（三步，实测有效）

```sh
# 1) GET 拿会话 → 2) POST 登录（action 里带 ;JSESSIONID-BOSS-0=<sid>）→ 3) 用 204 验证
curl -s -c /tmp/ck "http://1.1.1.1:8888/webauth.do?<上面的参数>"
SID=$(awk '/JSESSIONID/{print $7}' /tmp/ck)
curl -s -b /tmp/ck \
  --data-urlencode "userId=<账号>" --data-urlencode "passwd=<密码>" \
  --data-urlencode "wlanuserip=<你的IP>" --data-urlencode "wlanacname=hhxy" \
  --data-urlencode "wlanacip=1.1.1.1" --data-urlencode "mac=<你的MAC>" \
  --data-urlencode "vlan=<楼栋VLAN>" --data-urlencode "pageid=-1" \
  --data-urlencode "url=http://connect.rom.miui.com/" \
  "http://1.1.1.1:8888/webauth.do;JSESSIONID-BOSS-0=$SID?<上面的参数>"
```

> `userId` 就是账号本身（移动线路实测是手机号，不需要拼 `@cmcc`）。深澜式工具会自动拼成 `,0,<账号>@cmcc` 并请求 `/eportal/portal/login`，那个路径在本校**不存在**。

### 1.3 认证之后

- 校园 DHCP 给的是 `10.x.x.x/19`，网关 `10.x.x.1`，DNS `223.5.5.5 / 114.114.114.114`
- 认证按 **IP+MAC** 绑定；换 IP（重新 DHCP）需要重新认证
- 会话会过期/被踢，所以需要常驻保活
- **每天 00:00 全校统一踢下线**：门户会清掉所有在线会话，重登即可恢复。这是常态、不是故障——`campus-drcom` 下一轮（≤60s）会自动重登，通常只有十几秒断网。**注意**：如果为了"宵禁"开了夜间静默（`quiet_start/quiet_end`），零点被踢后就不会自动重登，要等静默结束——学校夜里不断网就别开（见 4.6）
- **内网设备仍能打开门户页**（`http://1.1.1.1:8888/`）：它提交的登录请求里 `wlanuserip/mac` 是**路由器的**（网关只看得见路由器），等于把会话从路由器身上抢走 → 用 §3.2 的一条规则挡掉

---

## 2. 整体架构

```
        ┌──────────── 电脑 / 手机（LAN 192.168.1.0/24）
        │
   br-lan 192.168.1.1
        │
   ┌────┴─────────────────────────────────────────┐
   │  UA3F (TPROXY :1080)                         │  ← 终结全部 TCP，改 UA、TTL=64、无 TS
   │  campus-drcom  (每 60s 探测，掉线自动重登)    │
   │  campus-guard  (每 20s 探测，只标记不改路由)  │
   └────┬───────────────────────────────────────────┘
        │ eth0.2 (campus)
   校园网 10.x.x
   metric 0（唯一默认出口）
```

- **单出口**：校园口 `campus`（metric 0）就是唯一默认出口；**不再使用手机热点作备用出口**（见 §4.1）
- **看门狗只观察不改路由**：连续 3 次探测失败只写 `/tmp/campus-guard.state` 标 `degraded` 并记日志——没有备用出口时，`ip route del` 掉校园默认路由等于自己制造断网
- **反检测三件套**：UA 改写、TTL=64、出站无 TCP 时间戳（§5）
- **门户屏蔽**：LAN → `1.1.1.1:8888` 一律 REJECT，内网设备打不开登录页（§3.2）

---

## 3. 部署路线图

命令全部在 [`SKILL.md`](SKILL.md) 对应步骤里，这里只给顺序和不能错的地方。

| 步 | 装什么                                   | 不能错的地方                                                                 |
| -- | ---------------------------------------- | ---------------------------------------------------------------------------- |
| 1  | 前置检查                                 | 按开头那张表验；`opkg update` 大面积 404 就放弃在线装包                      |
| 2  | 抓门户参数                               | 别抄 `vlan`，从真实 302 的 `Location` 里取；换楼重抓                         |
| 3  | `campus-drcom`（认证保活）               | 判据只用 `generate_204`；失败指数退避至 600s，连续 8 次后 1800s               |
| 4  | `campus-guard`（出口看门狗，只读）        | **★ 先启动看门狗，再改 metric**；顺序反了就是 4.1 的全网断                    |
| 5  | `ua3f`（多设备共享必需）                 | **`l3_rewrite_tcpts=0`**，设 1 必崩；ipk 要重打包、去掉 nfqueue 依赖         |
| 6  | 反检测收尾                               | `net.ipv4.tcp_timestamps=0` + 封 Teredo（`firewall.dsh`）                     |
| 7  | 可选：WiFi / 透明 AP / 面板 / DNS 钉住 / 黑匣子 / 收敛暴露面 | 见 §3.1 与 §5.2，命令在 SKILL.md 对应步骤                         |

三条红线：

1. **没有看门狗，绝不要把校园口设成唯一默认出口**（4.1 的教训）
2. **认证状态只信 `generate_204`**，不要用 `ping 1.1.1.1`（那是公网 DNS，通不通与门户无关）
3. **已认证状态下不要反复强制登录**，门户会 503 并可能风控

### 3.1 可选增强（都实测过，按需取）

| 增强                    | 解决什么                                                     | 代价 / 前提                                            |
| ----------------------- | ------------------------------------------------------------ | ------------------------------------------------------ |
| **透明 AP**（2.4G 桥到校园口） | 校园 WiFi 慢到没法用，让同学各自认证、不共享账号          | 需端口允许多 MAC；客户端不受 UA3F 保护                 |
| **状态面板**（`monitor/`）     | 软件源死了装不了 `luci-app-statistics`，但要实时 CPU/温度/网速 | 常驻 RSS ≈ 1.8MB，CPU ≈ 0%，JSON 落 `/tmp` 不磨闪存    |
| **DNS 钉住**（`dns-pin.sh`）   | 站点时通时不通，实为解析到的多个边缘 IP 只有部分被黑洞      | 只对 **IP 级封锁**有效，SNI 封锁无效                   |
| **断网黑匣子**（`wb-blackbox`）| 看门狗只管"现在能不能上"，不管"昨晚为什么断"                | 平时不写盘，出错才抓现场；有 ≥100G 分区才归档          |
| **收敛暴露面**（§5.2）         | 一次 nmap 就能看出这是台 `ImmortalWrt` 路由器               | 改完 LuCI 只能从 LAN 访问                              |

**透明 AP 的前置验证**（不做这步后面全是白工）——很多校园网端口做了 MAC 绑定：

```sh
ip link add link eth0.2 name mactest0 type macvlan mode bridge
ip link set mactest0 address aa:bb:cc:dd:ee:55 && ip link set mactest0 up
udhcpc -i mactest0 -n -q -t 3 -T 4 -s /bin/true    # 拿到 10.x.x.x 才可行
ip link del mactest0
```

配套的三个坑：守进程比接口早一步 → 退避 120s，看起来像"开机两分钟没网"（已修）；`apbridge` 用 procd 会 crash loop（已修）；**`netguard` 已删除，别再装**——它把 302（未认证）判成"没网"，开机 180 秒时认证没走完就会覆盖 `network` 并 `apbridge disable`，是写盘级别的持久误伤（详见 §4.1 与 SKILL.md 第 9 步）。

### 3.2 把内网设备挡在门户登录页外（防"抢认证"）

门户按 **IP+MAC** 绑定会话，而网关只看得到路由器。内网设备只要能打开登录页，就能用**别人的账号**登录一次——那一下 `wlanuserip/mac` 仍是路由器的，等于把会话抢走：轻则被顶下线，重则门户 503/风控。未认证时更明显：谁打开浏览器都会弹门户页。

做法是两条规则配合，缺一不可：

1. filter 里一条 `LAN → 1.1.1.1:8888 REJECT`；
2. **一个 include 把门户流量在 `mangle PREROUTING` 就 RETURN 回正常路径**——UA3F 的 TPROXY 在这里就把全部 LAN TCP 转去 `:1080`，包根本到不了 `FORWARD`，只写第 1 条一次都不会命中。

两个必须记住的细节：

- **RETURN 必须带 `-i <LAN 桥>`**：UA3F 自己的上游连接带 `fwmark`，会经 `PREROUTING(in=lo)` 再回来，不加来源限制会把路由器自己访问门户的包也放过 → 认证 POST 超时
- **只封 8888，不封整个 `1.1.1.1`**：`1.1.1.1` 同时是 Cloudflare 的 DNS/DoH，封整段会弄坏内网解析

验证要两条一起看：路由器上 `curl http://1.1.1.1:8888/webauth.do` 仍有 200/302（没误伤 OUTPUT）；内网设备打开同一地址**立即**失败（不是转圈到超时）。

---

## 4. 踩坑清单

### 4.1 ★ 单出口 + 无回退 = 全网断（最惨的一次）

现象：把 campus 设成 metric 0 后，门户开始返回 **503**（已登录状态下又强制登录，触发会话/频率限制），校园口路由还在但没有网，热点只是"备用路由"——**只要 campus 默认路由存在，流量就不会回落**，于是彻底断网，只能断电重启。

对策：① 切 metric 之前先把 `campus-guard` 跑起来；② 认证脚本不要死循环重试，要指数退避（10s → … → 600s）；③ 判据用 `generate_204`，不要用 ping。

**后续（2026-12 实测审计）：所谓"双出口"从来没真的双过。** 备用出口 `apcli0` 长期 `Not-Associated`、`diag` 日志里 `wan=down` 是常态——没人连热点、热点随时关、SSID/密码本来就没配。而旧版看门狗在"连续 3 次探测失败"时会 `ip route del` 掉校园默认路由，赌 metric 20 的热点接管：备用出口不在时，这一刀删的是**唯一默认路由**，不是切换，是全网断，还要等下一轮探测（≥30s）才爬回来。

所以 2026-12 定稿改成**单出口模型**：

- 删掉 `network.wan` / `network.wan6`（`apcli0`）与 `firewall` zone 里的 `wan6` 引用；
- 看门狗退化成**只读观察者**：探测、写缓存、刷心跳、标 `degraded`，**一行路由都不改**；
- 真断了就让它显示为断——查物理链路和 DHCP 租约，链路回来后 netifd 自己会把默认路由放回去。

代价说清楚：**现在没有任何自动切换。** 校园口一断就是全断，恢复时间取决于线路本身，不是脚本。这是拿"不会自己制造断网"换"没有自动接管"——对一台只接校园网的路由器，这个交换是对的；宿舍里还有第二条真实可用的上行（另一根网线 / 真正的热点中继）时，才值得重新引入第二出口。

### 4.2 UA3F 在这台固件上跑不起来的三个原因

| 现象                                          | 根因                                                                   | 处理                    |
| --------------------------------------------- | ---------------------------------------------------------------------- | ----------------------- |
| `Unknown package 'ua3f'`                      | 官方 ipk 外层多套了一层 gzip                                           | 重打包成普通 tar        |
| `cannot find dependency iptables-mod-nfqueue` | 内核 `# CONFIG_NETFILTER_XT_TARGET_NFQUEUE is not set`，且软件源已失效 | 去掉该依赖安装          |
| 每 5 秒崩一次，procd 判定 crash loop          | `l3_rewrite_tcpts`（删 TCP 时间戳）**无条件**初始化 NFQUEUE 辅助模块   | 关 `tcpts`、关 `desync` |

**关键结论**：这台内核里 `TCPOPTSTRIP`、`xt_IPID`、`NET_ACT_PEDIT`、`NET_CLS_BPF` 全都没编，所以**转发路径上改不了 TCP 选项、改不了 IPID**。唯一可行的是"让报文根本不带 TS"——关 `net.ipv4.tcp_timestamps`。

### 4.3 软件源已死

`mirrors.ustc.edu.cn` 上 `21.02-SNAPSHOT` 的 Packages.gz 全部 404，`opkg update` 必然失败。→ 所有包**本地 sideload**，不要指望 `opkg install <名字>`。

### 4.4 城市的门户只认真实跳转参数

直接 `GET /webauth.do` 会得到「未知网关」。必须先从一次真实的未认证访问里**抓 302 的 Location**，拿到 `wlanacname/vlan` 等参数。

### 4.5 别用那个插件

`Yusakisakura/campus-auth-guardian-openwrt` 实现的是**深澜 ePortal** 协议。广航是 **Dr.COM webauth**，`/eportal/portal/login` 404 → 插件永远认证失败，**装它纯属浪费时间**。

### 4.6 宵禁 / 夜间断网（00:00–07:00）

**先分清两种情况**，处理方式完全相反：

| 情况                                   | 现象                            | 该怎么办                                       |
| -------------------------------------- | ------------------------------- | ---------------------------------------------- |
| **只是 00:00 踢下线**（常见）          | 踢完立刻能重登，夜里网是通的    | **什么都不用做**，`campus-drcom` 下一轮自动重登 |
| **整夜断网 / 门户不响应**（真宵禁）    | 到 07:00 前怎么登都上不去        | 开夜间静默，避免整夜反复 POST 密码触发风控      |

夜间静默：

```sh
uci set campus-drcom.main.quiet_start='0000'
uci set campus-drcom.main.quiet_end='0700'
uci commit campus-drcom
```

该时段只探测（约每 5 分钟一次）、不登录，07:00 后第一轮自动恢复；留空即关闭。**代价**：如果学校其实只是零点踢下线、夜里网络可用，开了静默就会让你整夜掉线——所以先观察一晚再决定。

组件在真宵禁期间的行为：`campus-guard` 连续 3 次探测失败（约 60s）标 `degraded` 并记一条日志，之后继续每 20s 探测、不再动路由；`campus-drcom` 退避 10s→600s，连续失败 8 次后拉长到 1800s。

两个补充：

- 单出口下没有"回退"这一步了：夜里有网就有，没网就是没网——脚本不会再额外制造一次断网
- 宵禁期间 DHCP 续租由 netifd 负责，看门狗不插手，所以不会出现"自己把默认路由删掉又加回来"的闪断

### 4.7 其它坑（都在 SKILL.md 里修好了）

| 坑                                                    | 一句话                                                            |
| ----------------------------------------------------- | ----------------------------------------------------------------- |
| 守进程比接口早一步                                    | 把"没有 IP"当失败会退避 120s；要短等重试（`sleep 10; continue`）   |
| `apbridge` 用 procd                                   | 一次性任务 `exit 0` 被反复拉起 → crash loop，改用普通后台任务      |
| 用 `rc.local` 关 WiFi                                 | 执行太早，驱动还没建出 `ra0`，命令静默失败                         |
| busybox 没有亚秒 `sleep`                              | `sleep 0.5` 报错 → 监控采集变死循环空转，CPU 打满                  |
| `awk getline var` 不拆字段                            | 必须 `split(l, a, " ")`，否则内存永远显示 0                        |
| 速率用 `systime()` 算                                 | 整秒粒度，间隔 <1s 时速度差一倍；改用 `/proc/uptime`               |
| 监控接口方向标反                                      | `br-campus` 的 `rx`=下行、`br-lan` 的 `tx`=下行、`ra*` 的 `tx`=下行 |
| `dnsmasq reload` 不重读 `addn-hosts`                  | 只有 `kill -HUP $(pidof dnsmasq)` 有效，校验失败再 `restart` 兜底  |
| UA3F 下 `%{time_connect}` 只有 1–2ms                  | 不能用它判断目标可达，探针必须带 `--resolve` 发完整 HTTPS          |
| 探针用首页 / `manifest.json`                          | 限速线路上"慢"会被判成"死"→ 每轮重钉 + dnsmasq HUP；改 HEAD + 1 KB |
| procd 的 `respawn` 只认"进程退出"                     | 进程还在、循环卡死时它一无所知 → 每轮写心跳 + `probe-watchdog.sh` 兜底 |
| 探测端点自己是单点                                    | `generate_204` 一旦返 404/503，"探针坏了"会被判成"断网"→ 摘路由 / 误回滚拓扑；改主备顺序探测 + UCI 配置 |

---

## 5. 反检测到底覆盖了哪些

| 检测面     | 手段                                            | 状态                                                |
| ---------- | ----------------------------------------------- | --------------------------------------------------- |
| User-Agent | UA3F 改写为 Android 移动端 UA                   | ✅ 已验证                                            |
| TTL        | UA3F `POSTROUTING -j TTL --ttl-set 64`          | ✅ 出站 100% 64                                      |
| TCP 时间戳 | `net.ipv4.tcp_timestamps=0` + UA3F 终结全部 TCP | ✅ SYN 全部无 TS                                     |
| IPID       | 无法改写（内核无 xt_IPID）                      | ⚠️ 实测每条流随机，与普通 Linux 手机一致，判定风险低 |
| UDP/QUIC   | UA3F 只管 TCP，UDP 纯 NAT                       | ⚠️ 唯一的行为破绽（多设备会产生多条 UDP 流）         |
| Teredo     | 已封                                            | ✅                                                   |

抓包实测（90 秒，两个设备在线）：WAN 侧只有一个源 IP、TTL 全 64、291 个 SYN 零时间戳、SYN 窗口全是 64240。

### 5.1 已知漏洞（诚实清单）

打勾的只是"能改的那几项"。以下是**截至 2026-10 仍然存在的破绽**，按被识别的可能性排序。不写清楚这些，后来的人会误以为"配完就隐身了"。

| #   | 破绽                        | 严重度           | 现状（实测/机理）                                                                                                       |
| --- | --------------------------- | ---------------- | ----------------------------------------------------------------------------------------------------------------------- |
| 1   | **UDP 完全不受控**          | 高               | 90 秒实测 **238 条 UDP 流**，典型如笔记本用同一源端口打 42 个公网 IP 的 `3378/udp`（P2P 特征）                          |
| 2   | **HTTPS 的 SNI / 目标域名** | 高               | TLS 端到端，UA3F 只转发字节。校园能看到 `steamcommunity.com` 这类"PC 才会访问"的域名                                    |
| 3   | **IPv6 一旦下发就摊牌**     | 高（目前未发生） | 现在 LAN 只有 `fdba:` ULA；若校园下发公网前缀，**每台设备一个独立 global 地址**，等于直接自报家门                       |
| 4   | **TLS 指纹（JA3/JA4）**     | 中高             | ClientHello 的 cipher/extension 顺序由客户端决定，多设备呈现多种指纹                                                    |
| 5   | **并发连接规模**            | 中               | 90 秒内 **264 个不同目的 IP、300 条 TCP 流**；单台手机很难达到这个量级                                                  |
| 6   | **WAN 侧 DHCP 指纹**        | 中               | busybox `udhcpc` 的 option 55 请求列表是路由器特征，不像 Android                                                        |
| 7   | **应用层行为**              | 中               | 手机 SDK 会做探测（实测向 5 个公网 IP 的 **TCP/7** 建连），笔记本有 P2P 扇出                                             |
| 8   | **IPv4 IPID**               | 中低             | 内核无 `xt_IPID`/`NET_ACT_PEDIT`/`NET_CLS_BPF`，**无法改写**；TCP 侧已因 UA3F 终结统一，残留主要在 UDP                   |
| 9   | **TCP 层 DPI 对抗**         | 中低             | 内核没编 NFQUEUE，`desync`/`tcpts` 全关，做不了 TCP 行为规避                                                            |

**为什么补不全**：UA3F 的本质是「TCP 代理 + HTTP 头改写」，不是「整机虚拟化」。它能让校园看到的 TCP 连接像一台安卓手机，但改变不了 UDP 的存在、TLS 里的域名与指纹、以及"一个 IP 上突然出现多少种服务"这件事本身。

真正彻底的做法只有一条：**把整机流量封进隧道**（WireGuard 到自己的服务器），校园网只看到一条 UDP 流。代价是需要公网服务器、多一跳延迟，部分校园网还会限速/封 UDP 大流量。

自查命令（copy 即可）：UDP 流扇出 `tcpdump -i <WAN> -nn -c 500 'udp' | awk '{print $5}' | sort | uniq -c | sort -rn | head`；TLS 里的 SNI `tcpdump -i <WAN> -nn -A -s0 'tcp port 443' | grep -aoE '[a-z0-9][a-z0-9.-]{3,}\.(com|cn|net|org|io|edu)' | sort -u | head -20`；并发规模 `tcpdump -i <WAN> -nn 'tcp[tcpflags] & tcp-syn != 0' | wc -l`。

### 5.2 别把自己暴露成一台路由器（主动探测面）

前面讲"流量像不像手机"，这一节讲**"端口扫描看你像不像路由器"**——后者更容易被抓，一次 nmap 就够了。

2026-10-22 在一台实际在用的设备上查出来的问题（全部实测）：

| 问题                                                               | 后果                                                                           |
| ------------------------------------------------------------------ | ------------------------------------------------------------------------------ |
| `firewall.@defaults[0].input='ACCEPT'` + `zone wan input='ACCEPT'` | WAN 入站**完全不设防**                                                          |
| uhttpd 监听 `0.0.0.0:80/443`                                       | LuCI 登录页对校园网可见，realm 直接写着 `ImmortalWrt`                          |
| haproxy 监听 `0.0.0.0:81/444/60000`                                | 发行版自带示例配置（后端指向不存在的地址），白开三个口                          |
| wsdd2 监听 `0.0.0.0:3702/5355`                                     | WS-Discovery 里宣告 `vendor:sn,model:<整机型号>/SN_R1` —— **硬件型号直接广播** |
| dnsmasq 监听 `10.x.x.x:53`                                         | 同网段可达 → 变成校园网里的开放解析器                                          |
| DHCP 未设 `hostname`                                               | `dhcp.sh` 默认回落到系统名，把 **`ImmortalWrt`** 报给校园 DHCP                 |
| avahi 在所有接口发 mDNS                                            | 对外宣告 **`ImmortalWrt.local`**                                               |

全部已收敛（命令见 SKILL.md 第 8 步）。验证三行：`zone_wan_input` 结尾必须是 `src_REJECT`；`netstat -lntp` 里不再有 `0.0.0.0` 监听；`ip maddr show dev <WAN> | grep -c 224.0.0.251` 为 0。

**别把 `Allow-Ping` 删掉**：手机也会回 ICMP，一个完全不回 ping 的 IP 反而更可疑。

> 一句话：伪装流量是"别让它觉得你在共享"，收敛端口是"别让它知道你是谁"。后者优先级更高。

### 5.3 证书信任库别放到发霉

路由器本身不解密 TLS，所以 CA 库陈旧**不影响手机电脑**，只影响**路由器自己发起的 HTTPS**（固件/包下载、DoH、脚本里的 API）。但库越旧，"本该不信任却还在信任"的窗口就越大——每当有 CA 因事故被吊销，旧库仍然信任它。

查一眼：`opkg list-installed | grep ca-bundle`，版本里的日期就是信任库快照时间，**超过 18 个月**就该更新。优先靠 `sysupgrade`；不能刷机就 sideload `ca-bundle`/`ca-certificates`（`Architecture: all`，不挑架构）。

两条红线：**别手工往 `/etc/ssl/certs` 塞来路不明的根证书**；**别轻易给 UA3F 开 `--mitm`**——那等于自己造一张 CA，所有终端都要信任它，一旦泄露**全屋流量都可被解密**。

### 5.4 实战：撤销对 eMudhra / emSign 的信任（2026-10）

起因：流传的一则通知说印度 CA **eMudhra** 的中间证书出问题。核实属实，官方自测页 `https://emudhra.we-have-a-problem.com/`。

**为什么路由器的静态信任库必然中招**：链的锚点是 `emSign ECC Root CA - G3`，它就在 2023 年的 `ca-bundle` 里。浏览器靠厂商推送的根证书更新来撤销，**路由器没有这个通道**，只能手工删。

```sh
sh tools/distrust-ca.sh emSign          # 干跑：只列出会被删的证书
sh tools/distrust-ca.sh emSign --apply  # 执行（自动备份，可重复执行）
```

实测（2026-10-22）：`dv-g3b/dv-g3c/ov-g3b/ov-g3c/ev-g3b/ev-g3c-emudhra.…` 从 200 变**验证失败**；baidu / qq / aliyun / mirrors.ustc 不受影响；bundle 140 → 136 张。

**限制**：`*-aaa-emudhra.…` 仍然 200，因为锚点是 `AAA Certificate Services`（Sectigo 老根）——**这个根不能删**，半个互联网挂在它下面。这种交叉签名路径只能等 CA 自己吊销中间证书，而 OpenSSL 默认不查 CRL。

两个操作要点：判断是否还信任**不要 `grep` PEM**（base64 里没有可读名字），要用 `openssl crl2pkcs7 -nocrl -certfile … | openssl pkcs7 -print_certs -noout | grep -i emsign`；固件升级或重装 `ca-bundle` 会把证书装回来，升级后复查一次。

> 处置原则：**先确认锚点是谁**，能删的删，删不得的明确记为已知风险，别为了看起来干净去删一个承担半个互联网的根。

---

## 6. 已知限制 / 未验证

1. **电信线路未验证**：本校移动实测通过（账号=手机号，直接填即可）。电信可能需要账号后缀或门户上选运营商，**需要有人实测后补充**。
2. **防检测还有 9 处已知漏洞**：UDP、HTTPS SNI、IPv6、TLS 指纹、并发规模等，见 §5.1。
3. **门户协议可能变**：学校升级门户后 `wlanacname/vlan/路径` 都可能变，届时重新抓一次 302 即可。
4. **`vlan` 是楼栋相关的**，换宿舍/教学楼要重新抓。
5. **本方案不保证"隐身"**：它只是把能改的信号改掉，并把剩余风险列清楚；够不够用取决于学校实际策略。

---

## 7. 安全与合规

- 校园网账号密码在 `/etc/config/campus-drcom` 里是**明文**（0600，仅 root 可读）。备份、截图、发日志时注意。
- 本方案只解决"自己的设备少走弯路"，**不要**用来给室友开共享、倒卖账号或绕过学校的计费策略。
- 学校明确禁止多设备共享，请遵守校规；本文技术细节仅作学习记录。
- 改动路由器前务必备份 `/etc/config/network`，并保留一条**物理可达**的恢复路径（LAN 口 + 有线）。
- **公开发布不等于学校认可**：仓库里的校名、`wlanacname`、VLAN 等参数只是技术记录。若学校要求下架，请配合删除。
- 许可证禁止商业用途（§11）；转载、二次分发请保留版权声明与许可证全文。

---

## 8. 文件清单

```
gh-campus-network/
├── README.md                      # 本文（原理、结论、坑）
├── SKILL.md                       # 可执行手册（部署命令 / 验证 / 回滚 / 纪律）
├── LICENSE / LICENSE.zh-CN.md     # PolyForm Noncommercial 1.0.0（禁止商用）
├── NOTICE                         # 作者保留商业权利 + 权利不继承
├── .gitignore / .gitattributes    # 排除凭据与产物 / 强制 LF（脚本带 CRLF 到路由器跑不起来）
├── scripts/
│   ├── campus-drcom.sh / .init    # 认证保活（每轮重读配置，改密码无需重启）
│   ├── campus-guard.sh / .init    # 出口看门狗（只读：探测/标 degraded，不改路由）
│   ├── wb-blackbox.sh / .init     # 断网黑匣子（出错时抓现场，可归档到大盘）
│   ├── wan-probe.sh               # 出口探测库：地址来源、主备顺序、结果共享
│   ├── diag-log.sh / .init        # 可选：断网取证采样器（30s 一行，定位完就停）
│   ├── dns-pin.sh                 # 域名钉到"当前可用"的边缘 IP，向面板上报钉住状态
│   ├── dns-pin.conf.example       # 候选 IP 配置样例（host|探测URL|候选IP）
│   ├── wifi24off.init             # 关 2.4G AP（等 ra0 出现再 down）
│   ├── apbridge.init              # 开机把 ra0 挪进 br-campus（一次性任务）
│   ├── firewall.dsh               # 封 Teredo
│   ├── portal-block.dsh           # 门户流量在 UA3F 之前 RETURN，交给 FORWARD 的 REJECT
│   ├── local-toolbox.html         # 本地工具箱（生成 WiFi 密码 / 查真实 UA，浏览器直接开）
│   └── install.sh                 # 一键安装（默认不切换出口）
├── monitor/                       # 状态面板（纯 shell + uhttpd CGI，无外部依赖）
│   ├── monitor-daemon / monitor.init / cgi-monitor / index.html / install.sh
├── reference/
│   ├── portal-protocol.md         # 门户协议与抓包证据
│   └── dns-pin.md                 # DNS 钉住的客户端侧坑、故障注入与回滚
└── tools/
    ├── privacy-audit.py           # 发布前自检：手机号/MAC/内网IP/口令/令牌/私钥/身份证/本地路径
    ├── privacy-check.sh           # 用本机 .privacy-terms 黑名单扫暂存区 + 全部历史
    ├── privacy-allowlist.txt      # 允许的「基础设施地址」清单
    └── distrust-ca.sh             # 按关键字撤销某个 CA（重建 bundle，自动备份）
```

### 8.1 脱敏口径

文档从真实设备整理而来，**账号、密码、MAC、客户端 IP 全部已替换为占位符**：

- 账号/密码从不写入文档，只存在于路由器本地的 `/etc/config/campus-drcom`（0600）
- MAC 统一写 `aa:bb:cc:dd:ee:ff`，客户端 IP 写 `10.x.x.x`，同网段同学的写 `10.y.y.y`
- DHCP 段、网关、探测 IP 一律写 `10.x.x.x/19`、`10.x.x.1`、`<探测IP>`；楼栋 VLAN 写 `<楼栋VLAN>`
- 只有 `192.168.1.1`（OpenWrt 默认 LAN）这类通用地址是原文
- 版权人写作 `gh-campus-network contributors`（匿名）；仓库**不含**打包件、抓包、配置备份

贡献代码或文档前，按 [`SKILL.md`](SKILL.md) 的「提交纪律」跑完两道自检再提交——**这个仓库提交即公开，git 历史不可撤回**。

---

## 9. 变更记录

- 2026-10-21 首版：认证打通、UA3F 修复、双出口看门狗、WiFi 5G 修复、反检测三件套与抓包验证。
- 2026-10-21 新增「买路由器前必须确认的能力清单」与 §5.1 已知漏洞（9 项，附自查命令）。
- 2026-10-21 开源准备：全文脱敏，新增 `LICENSE` 与 `tools/privacy-audit.py`。
- 2026-10-21 新增 §4.6 宵禁 / 夜间断网；`campus-drcom` 增加 `quiet_start`/`quiet_end` 与 `max_fail`。
- 2026-10-22 新增 §5.2 主动探测面：实测 WAN 入站 ACCEPT、LuCI/haproxy/wsdd2/dnsmasq 对校园网可见、DHCP 上报主机名、mDNS 广播 `ImmortalWrt.local`，已全部收敛。
- 2026-10-22 许可证由 MIT 换成 PolyForm Noncommercial 1.0.0，新增 `LICENSE.zh-CN.md` 与 `NOTICE`（商业权利保留且不继承）。
- 2026-10-22 新增 §5.3 证书信任库时效与 §5.4 撤销 eMudhra / emSign（140 → 136 张，6 个测试域名验证失败，AAA 交叉签名链记为已知限制）。
- 2026-10-23 新增状态面板 `monitor/`：纯 shell 采集 + uhttpd CGI + 单文件页面，覆盖 CPU/温度/内存/存储/连接数/速率/eMMC 健康度，并记录四个坑。
- 2026-10-23 新增透明 AP 模式：2.4G 桥接校园口、客户端各自认证，含多 MAC 前置验证、`apbridge`/`netguard` 与三个坑（`netguard` 已于 2026-12-12 移除）。
- 2026-12-07 面板新增 DNS 钉住卡（issue #6）：`x/y 可达IP` 绿/黄、`解绑*直连` 红，超过 20 分钟标「已过时」。
- 2026-12-12 DNS 钉住卡改为只显示状态（`正常`/`直连`），不再显示 `x/y`：短路探测下那个分母恒为 1，读起来像"只剩一个 IP 可达"，而实测同一时刻多数候选都是通的（详见 `reference/dns-pin.md` §4.10）。脚本随之去掉每轮全量探测，节拍统一为 2–6 分钟。
- 2026-12-12 钉住判定加两道闸：**连续 3 轮全不通才回落上游**（前两轮保持钉住、面板显示黄色 `异常`），**IP 池按奖惩自管**（不通 +2、稳定 -1，恒在 2–8 之间，池满改为等量淘汰）。见 `reference/dns-pin.md` §4.11。
- 2026-12-12 校园口探测去掉写死 IP，改为**缓存上次解析成功的地址**（`/tmp/campus-probe.ip`）：缓存能通就不发 DNS，探不通才用多解析器重解析。`campus-guard` 与 `diag-log` 共用这份地址，两个脚本不再各判各的；`diag-log.sh` 一并纳入仓库（此前只在现场）。
- 2026-12-12 DNS 钉住补上"钉之前先判定"的前置链路：`reference/dns-pin.md` §1 重写为三步——明文 UDP 53 与 DoH 对比判**污染**、同 IP 只换 SNI 判**封锁层级**、只有判成 IP 级才继续；新增脱敏实测案例（CDN 后缀放行、主域与 API 域被 SNI 吃，这类域名钉住是**负功**）。§4.4 补 UA3F `mangle OUTPUT` 证据：本机 `curl` 的 `time_connect` 恒在 0.5 ms，判读改看 `rc` 与 `time_appconnect`。
- 2026-12-11 精简 README：部署命令、断网纪律与自检流程统一收进 `SKILL.md`，本文只保留原理与结论；补充「每天 00:00 全校踢下线，重登即可」及它与夜间静默的冲突。
- **2026-12-12 实机审计后的一轮结构性修正（覆盖上面几条里已过时的说法）**：
  - **删除手机热点备用出口**，改单出口模型：`campus` 是唯一默认出口，`network.wan`/`wan6`（`apcli0`）与 zone 里的 `wan6` 引用一并去掉。理由见 §4.1——备用出口长期不存在，而看门狗 `ip route del` 删的是唯一默认路由。
  - **`campus-guard` 退化成只读观察者**：不再删/建默认路由，只标 `/tmp/campus-guard.state=degraded`。`FALLBACK` 命名统一改为 `degraded`（`diag` 的 `st=`、黑匣子的 `degraded-enter` 快照跟着改）。
  - **删除 `netguard`**：把 302（未认证）判成"没网"，开机 180s 时认证没走完就覆盖 `network` + `apbridge disable`，是写盘级误伤。
  - **登录互斥锁** `/tmp/campus-drcom.lock`：常驻 `run` 与 guard 拉起的 `once` 不再可能同时登录（重复登录 = 503 + 风控 + 1800s 退避）。顺带修掉 `sid` 为空时拼出 `JSESSIONID-BOSS-0=` 畸形请求的问题。
  - **`wb-blackbox`**：抓现场冷却改为**全局** 600s（按原因冷却在抖动时等于没有冷却，会每 60s 写 840KB 到闪存）；配额清理的 `while` 加了"必须真的变小"和 200 次硬上限（原来 `rm` 失败就是真死循环）。
  - **`wan-probe.sh` 移除校园口 pinned 探测**（`wan_probe_campus` / `wan_probe_pin` / `wan_probe_resolve` / `/tmp/campus-probe.ip`）：单出口下它与默认探测走同一条路，只是多探 120 次/小时。上一条"校园口探测改成缓存地址"因此作废。**若将来重新引入第二出口，需要从 git 历史取回。**
  - **UA3F 日志级别改 `ERROR`**：`WARN` 下 27.5 小时累积 2.8 万行连接失败（占 8MB 缓冲 77.7%），把真正的故障证据冲掉。
  - 新增 SKILL.md 第 12 步「现场卫生」：空转的服务、`appfilter`/`oafd`（`enable=0` 仍在跑）、三套 DNS 钉住脚本并存、`/tmp` 里忘删的 pcap（占的是 RAM）、`/usr/libexec/*.bak`。
  - **归档链路补齐三处**（原来"脚本说成功、硬盘上找不到"）：① `ARCHIVE_BASE` 要指到电脑上真正浏览的那个子目录（现场是 `/mnt/disk/share`，不是挂载点）；② 盘没挂上时用 `df -P` 挂载点比较拒绝写闪存（路径不存在时 `mkdir -p` 会在 overlay 上造一个同名目录，归档"成功"但吃的是 943MB 闪存）；③ 归档目录额外写一份 `latest.txt`（纯文本 meta + 解包命令），不解压就能看。
  - **黑匣子暖机判据改用系统 uptime**：原来按"本进程启动 180 秒"算，出故障时重启它一下就把眼前这次事故挡在门外（12-12 实测踩到，20:24–20:30 掉认证期间一份现场都没抓）。
  - **`stat` 不存在这个坑**：这台设备的 busybox 没有 `stat`，`stat -c %Y` 会安静返回 0，导致"按目录 mtime 判锁过期"恒判过期、互斥失效。`campus-drcom` 登录锁与 `dns-pin` 的锁都改成写 `$LOCK/ts` 时间戳文件。
  - 新增 SKILL.md 第 13 步（可选）「2.4G 做备用出口」：把 2.4G 的 `apcli0`（MTK 原厂驱动，`ApCli*` 五件套 + 同信道约束）接成 `metric 20` 的第二条上行，**核心是"有条件回退"**——`backup_usable()` 同时验地址、默认路由、真能出网，任一条不满足就退回只读看门狗，绝不删唯一默认路由。默认不启用。
  - `diag-log` 去掉两个从来没生效的字段：`wan=`（`network.wan` 已删，恒为 down）与 `wifi24/wifi5`（驱动对 `operstate` 恒回 `unknown`）。
  - `.gitignore` 增加 API key / 令牌类规则（`*api-key*`、`*apikey*`、`*token*`、`*secret*`、`config.local.*` 等）：调试密钥不进仓库。
  - **实测教训：重启 `ua3f` 会连带掉认证**（不只是断几秒）。透明代理重启 → LAN 长连接全断 → AC 侧会话被清 → `204` 变 `302`；而重新登录常撞门户频率限制（`http=200` 但仍 302），借退避把故障拖成 4–6 分钟。已在 SKILL 第 5 步与纪律表里写清：挑没人用网时改、重启后立刻 `campus-drcom.sh once` 补登录、`http=200 + 302` 两次就停手等窗口。

---

## 10. 友情链接

| 项目               | 地址                                      | 说明                                                    |
| ------------------ | ----------------------------------------- | ------------------------------------------------------- |
| **UA3F**           | https://github.com/SunBK201/UA3F          | 本文的核心组件：HTTP 头重写 / 反共享检测，作者 SunBK201 |
| UA3F Releases      | https://github.com/SunBK201/UA3F/releases | 下载 ipk/apk 的地方；注意先看后缀和架构                 |
| **OpenWrt**        | https://openwrt.org/                      | 上游项目，文档、Wiki、硬件支持列表                      |
| OpenWrt 固件选择器 | https://firmware-selector.openwrt.org/    | 按型号查官方固件，买设备前可以先查"有没有官方支持"      |
| **ImmortalWrt**    | https://immortalwrt.org/                  | 国内常用的 OpenWrt 分支，中文软件包更全                 |
| ImmortalWrt 下载   | https://downloads.immortalwrt.org/        | 按 target 找固件；建议选 24.10 及以上（自带 nftables）  |

> 鸣谢：UA3F 让"宿舍路由器 + 校园网"这件事变得可行；OpenWrt / ImmortalWrt 提供了可折腾的底座。
> 本文档由 DSH 协助整理，献给广航后来的同学——少踩一个坑，就是省一晚上。

---

## 11. 许可证

本项目采用 **[PolyForm Noncommercial License 1.0.0](LICENSE)**，版权人写作 `gh-campus-network contributors`（匿名）。
中文说明见 [`LICENSE.zh-CN.md`](LICENSE.zh-CN.md)，**以英文 `LICENSE` 为准**。

|                                                 | 允许          | 不允许 |
| ----------------------------------------------- | ------------- | ------ |
| 个人学习 / 实验 / 毕设课程作业                  | ✅             |        |
| 学校、公益、公立科研机构内部使用                | ✅             |        |
| 修改、fork、非商业转发（附许可证）              | ✅             |        |
| **作者本人**售卖 / 付费服务 / 商业授权 / 双许可 | ✅（作者保留） |        |
| 其他人的商业使用、付费服务、引流变现            |               | ❌      |
| fork / 衍生作品 / 下游分发者继承商业权利        |               | ❌      |
| 去掉版权声明 / 改换成 MIT、GPL 等               |               | ❌      |

三点必须说清楚：

1. **作者不适用"非商业"限制**。版权人保留全部商业权利：可以售卖、做付费服务、发放商业许可或双许可，也可以整体转让项目。详见 [`NOTICE`](NOTICE)。
2. **"禁止商用"不等于 OSI 开源**。GitHub 上应称为 **source-available**，仓库描述建议写 `source-available · noncommercial`，不要挂 `open-source` 话题标签。
3. **非商业许可与 GPL / MIT 不兼容**。别人不能把本项目代码并入 GPL/MIT 项目；引用 UA3F 等第三方组件时，遵守它们各自的许可证（UA3F 为 MIT）。

**商业权利不继承。** fork、衍生作品、下游分发者及其接收者，只拿到 `LICENSE` 规定的非商业许可，不因持有代码而获得商用资格，也不能把项目改成商业许可。
除版权人本人外，任何主体商用都需另行取得书面授权（当前仓库未提供联系方式）。
