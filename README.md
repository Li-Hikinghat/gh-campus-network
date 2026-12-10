# 广航校园网 × ImmortalWrt 实战笔记

> 广州航海学院（下称「广航」）校园网在 OpenWrt/ImmortalWrt 上的**自动认证 + 防共享检测**完整实践。
> 全部结论来自一台真机实测：MTK Filogic 系列运营商定制路由器（双核 Cortex-A53）+ ImmortalWrt 21.02-SNAPSHOT。
> 
> **校园网运营商：中国移动（已实测通过）。电信尚不清楚、未验证**，见第 6 节。
> **本项目由 DSH 助力完成** —— 从抓包定位门户协议、修复 UA3F 崩溃循环，到双出口看门狗与 WiFi 排障，全部过程在对话中逐步验证落地。2026-10。
> 
> **许可证：[PolyForm Noncommercial 1.0.0](LICENSE)（禁止商业用途）。** 它是 **source-available**，不是 OSI 定义的开源许可证，详见第 11 节。
> **作者保留全部商业权利**（可自行售卖、付费服务、商业授权/双许可），且该等权利**不继承**给 fork、衍生作品与下游使用者，见 [`NOTICE`](NOTICE)。
> **免责：仅供个人学习研究，请遵守学校校园网管理规定，风险自负。** 见第 7 节。

---

## ⚠️ 买路由器前必须确认（这一节能帮你省一台路由器的钱）

这套方案的地基只有三件事：**内核里有 nftables（或至少 NFQUEUE）**、**能装包**、**WAN 口是独立网口**。
缺任何一条，UA3F 要么装不上、要么一启动就崩、要么配了等于没配。

### 必须满足（按优先级）

| #   | 能力                                                      | 为什么必须                             | 怎么验                                              |
| --- | ------------------------------------------------------- | --------------------------------- | ------------------------------------------------ |
| 1   | **nftables**（`CONFIG_NF_TABLES=y`）+ `nft` 命令            | UA3F 3.x 的现代后端，有它就不需要 NFQUEUE     | `which nft && nft list ruleset`                  |
| 2   | **或** NFQUEUE（`CONFIG_NETFILTER_XT_TARGET_NFQUEUE=m/y`） | 老内核的退路：UA3F 的 `desync`/`tcpts` 靠它 | `zcat /proc/config.gz \| grep NFQUEUE`           |
| 3   | `xt_TPROXY` 或 `nft_tproxy`                              | TPROXY 透明代理必需                     | `ls /lib/modules/$(uname -r)/ \| grep -i tproxy` |
| 4   | `ipset`                                                 | UA3F 用 ipset 维护 LAN / 跳过表         | `which ipset`                                    |
| 5   | 能用的包管理器 + 源                                             | 装 UA3F 及其依赖                       | `opkg update` 或 `apk update` **不报错**             |
| 6   | 独立 WAN 口（不是单网口）                                         | 校园网进、LAN 出，物理隔离                   | `cat /etc/board.json` 看 `wan.device`             |

### 加分项

- `CONFIG_NETFILTER_XT_TARGET_TCPOPTSTRIP`：能在转发路径上直接剥 TCP 时间戳，不用像我们这样绕
- 内核 ≥ 5.10（OpenWrt 23.05+ / ImmortalWrt 24.10+），内存 ≥ 256MB（UA3F 二进制就有 15MB）
- **官方主线固件**（OpenWrt / ImmortalWrt 都能 `sysupgrade`，软件源常年可用）

### 千万别买 / 别用

- **MTK 原厂 SDK 固件**：没有 `/etc/config/wireless`，无线配置写在 `/etc/wireless/mediatek/*.dat` 里，改信道/加密必须重启，升级极其痛苦——本文这台就是，血泪
- **"精简版/加速版"固件**：netfilter 模块常被裁掉，UA3F 直接 crash loop
- **21.02 及更老分支**：没有 nftables，软件源基本全 404（本文设备就是 21.02-SNAPSHOT，`opkg update` 全军覆没）
- **单网口设备**：没法同时接校园网和 LAN

> **一句话**：下单前先看参数表；到货 7 天内 SSH 进去跑 `nft list ruleset` 和 `opkg update`，两个都通再留下，不通就退。

---

## 0. 结论速览（急着用就看这段）

| 问题                | 一句话答案                                                                    |
| ----------------- | ------------------------------------------------------------------------ |
| 学校用什么认证           | **城市热点 Dr.COM（BOSS 版）**，门户 `http://1.1.1.1:8888/`，路径 `/webauth.do`       |
| 能用深澜/ePortal 的工具吗 | **不能**。`/eportal/portal/login` 返回 404，`campus-auth-guardian` 这类插件在这没用    |
| 运营商               | **移动已实测通过**（账号就是手机号）；**电信未验证**，见第 6 节                                    |
| 认证怎么算成功           | 探测 `http://connect.rom.miui.com/generate_204`：**302 = 被门户劫持，204 = 真的通了** |
| 核心组件              | `campus-drcom`（认证保活）+ `campus-guard`（断线回退）+ `ua3f`（改 UA/TTL）             |
| 最大的坑              | 把校园口设成唯一默认出口、又没有回退机制 → 门户一挂就全网断（我们踩过，见 4.1）                              |
| 第二大的坑             | UA3F 的 `l3_rewrite_tcpts` 依赖 NFQUEUE，而这固件内核没编 → 无限崩溃循环                   |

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
# 1) 先 GET 拿会话
curl -s -c /tmp/ck "http://1.1.1.1:8888/webauth.do?<上面的参数>"
SID=$(awk '/JSESSIONID/{print $7}' /tmp/ck)

# 2) POST 登录（注意 action 里带 ;JSESSIONID-BOSS-0=<sid>）
curl -s -b /tmp/ck \
  --data-urlencode "userId=<账号>"     --data-urlencode "passwd=<密码>" \
  --data-urlencode "wlanuserip=<你的IP>" --data-urlencode "wlanacname=hhxy" \
  --data-urlencode "wlanacip=1.1.1.1"  --data-urlencode "mac=<你的MAC>" \
  --data-urlencode "vlan=<楼栋VLAN>"    --data-urlencode "pageid=-1" \
  --data-urlencode "url=http://connect.rom.miui.com/" \
  "http://1.1.1.1:8888/webauth.do;JSESSIONID-BOSS-0=$SID?<上面的参数>"

# 3) 验证：204 才是成功
curl -s -o /dev/null -w '%{http_code}\n' -H 'Host: connect.rom.miui.com' \
  http://<探测IP>/generate_204
```

> 注意：`userId` 就是账号本身（移动线路实测是手机号，不需要自己拼 `@cmcc`）。
> 早期我们用过深澜式工具，它会自动拼成 `,0,<账号>@cmcc` 并请求 `/eportal/portal/login` —— 那个路径在本校**不存在**。

### 1.3 认证之后

- 校园 DHCP 给的是 `10.x.x.x/19`，网关 `10.x.x.1`，DNS `223.5.5.5 / 114.114.114.114`
- 认证按 **IP+MAC** 绑定；换 IP（重新 DHCP）需要重新认证
- 会话会过期/被踢，所以需要常驻保活
- **内网设备仍能打开门户页**（`http://1.1.1.1:8888/`）：它提交的登录请求里 `wlanuserip/mac` 是**路由器的**（网关只看得见路由器），等于把会话从路由器身上抢走 → 用 3.9 节的一条规则挡掉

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
   │  campus-guard  (每 20s 探测，校园线挂了回退)  │
   └────┬───────────────────────┬─────────────────┘
        │ eth0.2 (campus)       │ apcli0 (热点/备用)
   校园网 10.x.x              手机热点 10.y.y.x
   metric 0                      metric 20
```

- **主出口**：校园口 `campus`（metric 0）
- **备用出口**：手机热点 `wan`（metric 20），校园线连续 3 次探测失败时自动接管
- **反检测三件套**：UA 改写、TTL=64、出站无 TCP 时间戳（详见第 5 节）
- **门户屏蔽**：LAN → `1.1.1.1:8888` 一律 REJECT，内网设备打不开登录页（3.9 节）

---

## 3. 部署步骤

### 3.0 前置检查

```sh
cat /etc/openwrt_release                 # 确认是 ImmortalWrt 21.02 / aarch64_cortex-a53
opkg print-architecture                  # 确认架构
cat /etc/board.json | grep -A3 '"wan"'   # 确认物理 WAN 口对应的设备（本机是 eth0.2）
swconfig dev switch0 show | grep -A2 '^Port 0:'   # 确认 WAN 口链路
```

> **本机事实**：物理 WAN 口 = 交换机 port 0 = `eth0.2`。出厂配置里 `eth0.2` 这个设备**根本没被任何 interface 引用**，所以网线插在 WAN 口上完全没反应——这是最先要修的。

### 3.1 建 campus 接口

```sh
uci set network.campus=interface
uci set network.campus.proto='dhcp'
uci set network.campus.device='eth0.2'
uci set network.campus.metric='10'      # 先设 10，确认通了再改 0
uci set network.campus.peerdns='1'
uci commit network

# 并进 wan 防火墙区（否则不 NAT）
uci add_list firewall.@zone[1].network='campus'
uci commit firewall

/etc/init.d/network reload
```

### 3.2 装认证保活

把 `scripts/` 里的文件放到位：

```sh
cp scripts/campus-drcom.sh   /usr/libexec/campus-drcom.sh
cp scripts/campus-drcom.init /etc/init.d/campus-drcom
chmod 755 /usr/libexec/campus-drcom.sh /etc/init.d/campus-drcom

# 配置（密码明文，文件 0600）
touch /etc/config/campus-drcom && chmod 600 /etc/config/campus-drcom
uci set campus-drcom.main=settings
uci set campus-drcom.main.enabled='1'
uci set campus-drcom.main.iface='eth0.2'
uci set campus-drcom.main.portal='http://1.1.1.1:8888'
uci set campus-drcom.main.acip='1.1.1.1'
uci set campus-drcom.main.acname='hhxy'
uci set campus-drcom.main.vlan='<楼栋VLAN>'
uci set campus-drcom.main.user='<账号>'
uci set campus-drcom.main.password='<密码>'
uci set campus-drcom.main.interval='60'
uci commit campus-drcom

/etc/init.d/campus-drcom enable
/etc/init.d/campus-drcom start
```

### 3.3 切主出口 + 装看门狗（**顺序不能反**）

```sh
cp scripts/campus-guard.sh   /usr/libexec/campus-guard.sh
cp scripts/campus-guard.init /etc/init.d/campus-guard
chmod 755 /usr/libexec/campus-guard.sh /etc/init.d/campus-guard
/etc/init.d/campus-guard enable
/etc/init.d/campus-guard start      # 先跑起来，再切 metric

uci set network.campus.metric='0'
uci set network.wan.metric='20'
uci commit network
/etc/init.d/network reload
ip route show default               # 确认 campus 在前
curl -s -o /dev/null -w '%{http_code}\n' https://www.baidu.com   # 200 才算成功
```

### 3.3.1 断网黑匣子（可选，但强烈建议）

看门狗只解决"现在能不能上网"，解决不了"昨晚为什么断"。OpenWrt 的 syslog 默认只在 RAM 里（本机 `log_size=8192`，约 35 小时），一重启全丢。黑匣子只干一件事：**出错那一刻把现场抓下来**。

```sh
cp scripts/wb-blackbox.sh   /usr/libexec/wb-blackbox.sh
cp scripts/wb-blackbox.init /etc/init.d/wb-blackbox
chmod 755 /usr/libexec/wb-blackbox.sh /etc/init.d/wb-blackbox
/etc/init.d/wb-blackbox enable && /etc/init.d/wb-blackbox start
```

行为（**纯观察，不碰路由、防火墙，不重启任何服务；平时不写盘**）：

| 项 | 内容 |
|---|---|
| 触发 | 连续 2 次探测非 204/302 → `probe-xxx`；进 FALLBACK → `fallback-enter`；ua3f 消失 → `ua3f-down`；默认出口换口 → `route-shift-*` |
| 本地留存 | `/overlay/wb-blackbox/last/` 一份，下次出错整体覆盖（约 750KB 原始文本） |
| 内容 | `meta.txt`（原因/时间/启动时刻/负载/出口/UA3F pid/连接数）、`syslog.tail`（最后 3000 行）、`net.txt`、`fw.txt`、`ubus.txt`、`proc.txt`、`dmesg.txt`、`auth.tail` |
| 大盘归档 | 探测到 **≥100G 的独立分区**（`/mnt/*` 等，排除 `/`、`/overlay`、`/tmp`）时，把这份现场 `tar + 高压缩` 追加到 `<盘>/wb-blackbox/wb-blackbox-<时间>-<原因>.tar.{xz,zst,gz}`，**历史不删** |
| 挂载子目录 | 电脑上只挂了盘里的某个子目录（sshfs / SMB 指向 `…/share`）时，日志会落在挂载点之外、看不见。在 `/etc/wb-blackbox.conf` 写 `ARCHIVE_BASE=/mnt/disk/share` 指到那个子目录即可 |
| 配额 | 只有归档目录超过该盘容量的 **2%** 才从最旧的开始删（107G 盘 ≈ 2.1GB，实测 48KB/次 ≈ 4.5 万次） |
| 无大盘 | 维持原逻辑：只留 `last` 一份，覆盖式，不累积 |
| 不做 | 无心跳、无日报、无开机记录——不持续磨损闪存 |
| 优雅拉起 | **默认关闭**。`touch /etc/wb-blackbox.heal` 后，只在 ua3f 进程确实消失时才 `ua3f restart`（此时规则已没了，重启是恢复不是破坏） |

```sh
sh /usr/libexec/wb-blackbox.sh report      # 上一次错误 + 归档盘/配额/最近归档
sh /usr/libexec/wb-blackbox.sh snap 手工    # 立刻抓一次现场（会同时归档）
sh /usr/libexec/wb-blackbox.sh disk        # 只看探测到的归档目录与配额
sh /usr/libexec/wb-blackbox.sh clear       # 清本地留存（归档不动）
```

归档目录优先级：`/etc/wb-blackbox.conf` 的 `ARCHIVE_BASE` > 自动挑 ≥100G 分区根。文件只有一行：

```sh
echo 'ARCHIVE_BASE=/mnt/disk/share' > /etc/wb-blackbox.conf
```

（本机实测：SSHFS 的 Z: 挂的是 `/mnt/disk/share`，不是磁盘根，所以必须指到这一层才看得见日志。）

压缩器自动选择：有 `xz` 用 `xz -9e`，有 `zstd` 用 `zstd -19`，都没有回落 `gzip -9`。本机（ImmortalWrt 21.02，软件源已死）只有 busybox gzip，实测 748KB → 48.6KB（15×）；以后装了 xz 无需改代码，自动升级到约 25×。

开机 180 秒内不判异常（DHCP 还没拿到地址时会误报）；同一原因 10 分钟内不重复抓，避免持续故障刷屏。

**顺手把远程 syslog 关掉**：`log_ip` 指向的主机若没跑收集器，配了也是空转（还多一条 UDP 出站）。删配置即可，`logd` 本来就只带 `-S`，不需要重启（重启会清空当前 ring buffer）：

```sh
uci -q delete system.@system[0].log_ip
uci -q delete system.@system[0].log_port
uci -q delete system.@system[0].log_proto
uci commit system
```

### 3.4 UA3F（可选，但多设备共享必需）

```sh
# 官方 ipk 的坑：外层被 gzip 包了一层，opkg 会报 "Unknown package"
# 需要重打包成普通 tar（三个内部组件字节不变）
# 且依赖 iptables-mod-nfqueue 装不上（内核没编 NFQUEUE），只能去掉该依赖安装
opkg install --force-depends /tmp/ua3f_repacked.ipk

# 关键：关掉 tcpts，否则无限崩溃
uci set ua3f.enabled.enabled='1'
uci set ua3f.main.server_mode='TPROXY'
uci set ua3f.main.port='1080'
uci set ua3f.main.desync_reorder='0'
uci delete ua3f.main.desync_inject
uci set ua3f.main.l3_rewrite_ttl='1'
uci set ua3f.main.l3_rewrite_ttl_value='64'
uci set ua3f.main.l3_rewrite_tcpts='0'      # ★ 必须是 0
uci commit ua3f
/etc/init.d/ua3f restart
```

验证：`logread | grep -i "Rewrite User-Agent"` 能看到改写记录。

### 3.5 反检测三件套

```sh
# 1) TTL 由 UA3F 统一改写为 64（自动）
# 2) 关闭路由器 TCP 时间戳（因为 UA3F 终结了全部 TCP，出站报文都来自路由器协议栈）
echo 'net.ipv4.tcp_timestamps = 0' >> /etc/sysctl.conf
sysctl -w net.ipv4.tcp_timestamps=0
# 3) 顺手封掉 Teredo（Windows 独有，UA 伪装成手机时这是矛盾点）
```

`/etc/firewall.dsh`（注册为 firewall include）：

```sh
iptables -I FORWARD -p udp --dport 3544 -j DROP
iptables -I FORWARD -p udp --sport 3544 -j DROP
iptables -I OUTPUT  -p udp --dport 3544 -j DROP
```

```sh
uci set firewall.dsh_include=include
uci set firewall.dsh_include.type='script'
uci set firewall.dsh_include.path='/etc/firewall.dsh'
uci set firewall.dsh_include.reload='1'
uci commit firewall && /etc/init.d/firewall reload
```

### 3.6 WiFi（本机是 MTK 原厂驱动，坑最多）

**这台固件没有 `/etc/config/wireless`**！配置在：

- `/etc/wireless/l1profile.dat`（总表）
- `/etc/wireless/mediatek/<soc>.dbdc.b0.dat`（2.4G）
- `/etc/wireless/mediatek/<soc>.dbdc.b1.dat`（5G）

`<soc>` 是芯片型号（MTK 原厂固件按 SoC 命名，如 `mt7622`、`mt7986`），用 `ls /etc/wireless/mediatek/` 看实际文件名。

改完必须**重启**才生效（驱动加载时读取）。关键参数：

```
AuthMode=WPA2PSK          # 别用 WPA2/WPA3 混合，部分手机连不上
Channel=149               # 别用自动选信道，会选到 60 等 DFS 信道
AutoChannelSelect=0
VHT_BW=2                  # 80MHz
```

关 2.4G AP（保留 5G AP 和 2.4G STA）：用 `scripts/wifi24off.init`。**不要写进 `/etc/rc.local`**——那时驱动还没建出 `ra0`，命令会静默失败。

### 3.7 造福隔壁宿舍：把 2.4G 做成"透明 AP"，让同学各自认证

**起因：校园网WiFi在我们这层楼只能协商到5MBPS，跟滚木一样，所以顺手开了2.4g频段，作为校园网无线ap节点开放给大家使用。****

适用场景**：你有自己的账号，同学也有各自的账号，大家都想用这台路由器上网，但**不想共享你的账号。

做法是让 2.4G 的 AP 直接桥到校园口（二层桥），客户端从校园 DHCP 拿地址、自己在门户登录：

```
2.4G AP ──┐
          ├── br-campus ── eth0.2 ── 校园网     ← 无 NAT、无 UA3F、各自认证
路由器的校园 IP ┘

5G AP / 以太网 ── br-lan（NAT）── br-campus      ← 仍走你的账号 + UA3F 改写
```

两个频段互不影响：2.4G 是"透明 AP"，5G 和网口还是原来的 NAT + 反检测。

#### 先验证：校园端口允不许多个 MAC

这一步决定方案成不成——很多校园网端口做了 MAC 绑定。**不用动 WiFi、不用动 WAN**，在 `eth0.2` 上开个不同 MAC 的 macvlan 发 DHCP 即可：

```sh
ip link add link eth0.2 name mactest0 type macvlan mode bridge
ip link set mactest0 address aa:bb:cc:dd:ee:55
ip link set mactest0 up
udhcpc -i mactest0 -n -q -t 3 -T 4 -s /bin/true
ip link del mactest0
```

- 拿到 `lease of 10.x.x.x obtained` → 端口允许多 MAC，方案可行；
- 超时无响应 → 端口做了绑定，AP 模式走不通（此时别浪费时间）。

#### 落地步骤

```sh
# 1) 开放 SSID（改 .dat，必须重启才生效；本机 iwpriv 被驱动禁用）
sed -i 's/^SSID1=.*/SSID1=<你的开放SSID>/'   /etc/wireless/mediatek/<soc>.dbdc.b0.dat
sed -i 's/^AuthMode=.*/AuthMode=OPEN/'      /etc/wireless/mediatek/<soc>.dbdc.b0.dat
sed -i 's/^EncrypType=.*/EncrypType=NONE/'  /etc/wireless/mediatek/<soc>.dbdc.b0.dat

# 2) 建桥，把校园口挂上去
uci set network.br_campus=device
uci set network.br_campus.name='br-campus'
uci set network.br_campus.type='bridge'
uci add_list network.br_campus.ports='eth0.2'
uci set network.campus.device='br-campus'
uci commit network

# 3) 守进程自适应接口（见 pitfalls#1），关掉 2.4G 的关闭脚本
uci set campus-drcom.main.iface='br-campus'
uci commit campus-drcom
/etc/init.d/wifi24off disable

# 4) 装开机钩子：把 ra0 从 br-lan 挪到 br-campus
cp scripts/apbridge.init /etc/init.d/apbridge && chmod 755 /etc/init.d/apbridge
/etc/init.d/apbridge enable

# 5) ★ 装自动回退（见 pitfalls#3）
cp /etc/config/network /etc/config/network.good
cp scripts/netguard.init /etc/init.d/netguard && chmod 755 /etc/init.d/netguard
/etc/init.d/netguard enable

reboot
```

开机后应该看到：

```sh
ubus call network.interface.campus status | grep l3_device   # -> "br-campus"
ls /sys/class/net/br-campus/brif/                            # -> eth0.2 ra0
iwinfo ra0 info | head -1                                     # -> ESSID "<你的开放SSID>"
curl -s -o /dev/null -w '%{http_code}\n' http://connect.rom.miui.com/generate_204   # 204
```

再验证"桥后面的客户端能不能拿地址"（不需要真手机）：

```sh
ip link add link br-campus name mtest type macvlan mode bridge
ip link set mtest address aa:bb:cc:dd:ee:66 && ip link set mtest up
udhcpc -i mtest -n -q -t 3 -T 5 -s /bin/true     # 期望拿到 10.x.x.x
ip link del mtest
```

#### 三个必须知道的坑

**坑 1：守进程比接口早一步 → 退避 120 秒，看起来像"断网"**

开机会话日志：

```
13:10:00  campus: lease of 10.x.x.x obtained        ← 接口刚 up
13:10:00  campus-drcom: no IPv4 on eth0.2 yet, skip    ← 它早了一秒
13:10:00  next retry in 120s                           ← 直接退避 2 分钟
```

对策：在守进程循环里把"接口还没 IP"当成**短等**而不是失败（`sleep 10; continue`），别计入退避。修完实测开机 **14 秒**完成认证。

**坑 2：开机钩子用 procd 会 crash loop**

`apbridge` 是一次性任务，干完就 `exit 0`；procd 会不停重拉它，6 次后判定 crash loop。改成 `start() { ( ... ) & }` 的普通后台任务，不要 `procd_open_instance`。

**坑 3：没有回退 = 一次改错就全家断网**

用 `scripts/netguard.init`：开机 3 分钟后若 `generate_204` 仍不是 204，就把 `/etc/config/network.good`（改之前验证过能上网的那份）恢复并 reload。即使人不在、SSH 也不通，路由器也会自己回到能上网的状态。

#### 回退

```sh
cp /etc/config/network.good /etc/config/network
uci set campus-drcom.main.iface='eth0.2'
uci commit campus-drcom; uci commit network
/etc/init.d/apbridge disable
brctl delif br-campus ra0 2>/dev/null
brctl addif br-lan ra0 2>/dev/null
/etc/init.d/network reload
```

#### 注意事项

- **开放 SSID 等于对整栋楼开放**：没账号的人连上也上不了网，但会占你的无线资源；只给熟人用建议加回密码。
- **2.4G 客户端不受 UA3F 保护**：它们是真设备直连校园网，UA/TTL/TS 全是自己的特征。这是 AP 模式的固有属性，也是这个方案的意义所在。
- **依赖"端口允许多 MAC"**：学校一旦做端口安全，2.4G 客户端会集体拿不到地址（5G 和网口不受影响）。
- **桥接流量不过 iptables**：`br_netfilter` 未加载时（`bridge-nf-call-iptables=0`）桥接帧不经过 netfilter，所以 UA3F 不会碰它们；如果哪天这个开关被打开，2.4G 客户端的流量会被 TPROXY 劫持——出问题先查这个。

### 3.8 状态监控面板（可选，不用装任何包）

软件源死了装不了 `luci-app-statistics`，而 shell + uhttpd 已经能做出一块够用的实时面板：

```
/usr/sbin/monitor-daemon   每 1 秒读 /proc、/sys → 写 /tmp/monitor.json（tmpfs，不磨闪存）
/www/cgi-bin/monitor       uhttpd CGI，原样吐出这份 JSON（Cache-Control: no-store）
/www/monitor/index.html    单文件页面，fetch + canvas 画曲线，无任何外部依赖（离线可用）
```

打开 `http://<路由器 LAN IP>/monitor/`。

**面板内容**：CPU 占用/温度/负载、内存、系统存储（`/` 与 `/tmp`）、连接数（conntrack）、
WAN 上下行（含"物理口合计"）、LAN（对客户端方向）、无线 5G/2.4G 各自上下行、累计流量；
如果挂了 eMMC/U 盘，还会多一张卡：**硬盘读写速率、累计读写、已用/剩余容量、eMMC 健康度（磨损档位与寿命状态）**。
底部有**刷新间隔滑块**（1.0–3.0 秒，步进 0.1），选择存在 localStorage；曲线固定保留最近 3 分钟。

#### DNS 钉住卡（装了 `dns-pin.sh` 才有）

用 DNS 钉住（见 `reference/dns-pin.md`）时，面板会多一张卡：每个域名一行，**用字体颜色 + 文字**说清这一轮的状态。数字来自脚本每轮的实测，不是估算：

| 显示 | 颜色 | 含义 |
|---|---|---|
| `5/5 可达IP` | 绿 | 配置的候选全通，当前钉住的 IP 可用 |
| `2/5 可达IP` | 黄 | 只有部分候选能通；`0/N` 表示配置的候选全废、靠 DoH 兜底钉上了一个 |
| `解绑*直连` | 红 | 全部候选都不通，已解除钉住、回落上游解析 |

数据链路很短：`dns-pin.sh` 每轮写 `/tmp/dns-pin.status`（每行一个 JSON）→ 采集器原样拼进 `/tmp/monitor.json` 的 `pin` 字段 → 页面渲染，**不额外发起探测**。没有这个文件（没装钉住）时卡片自动隐藏。

两点容易误判：

- 卡片右上角是**数据新鲜度**。00:00–07:59 脚本静默，超过 20 分钟的数据会标「已过时」并把行调暗——不是面板坏了。
- `x/y` 的 `y` 只数**配置行里的候选**（不含 DoH 补出来的）。为了让数字真实，脚本每轮把候选全探一遍：5 个候选 ≈ 5 次轻量请求 / 2–3 分钟，全不通时最坏 `5 × 6 s` 一轮。候选别列太多。

#### 为什么某些流量"看不到"（重要）

这套面板读的是 `/proc/net/dev` 的接口计数器，**接口方向/选型搞错就会看起来偏低**，实测踩过三个坑：

1. **LAN 卡的方向容易标反**：`br-lan` 的 `rx` 是客户端**发给**路由器（上传），`tx` 才是路由器**发给**客户端（下载）。
   按"rx=下行"标会让下载时的大数字跑到"上传"里，看起来像没流量。现在大数字是 `tx`，标注"↓ 到客户端"。
2. **无线的 `rx/tx` 与直觉相反**：`ra0`/`rax0` 的 `tx` 才是"发给客户端"（下行），`rx` 是"客户端发来"（上行）。
   照 `rx=下行` 写就会出现**"看视频下行 50 KB/s、上行 1 MB/s"**的怪现象。三个接口三套规则，务必逐个核对：
   `br-campus` 的 `rx`=下行、`br-lan` 的 `tx`=下行、`ra*` 的 `tx`=下行。
3. **本地/桥接流量不经过 WAN**：2.4G 客户端是二层桥到校园网、客户端访问路由器自带的共享盘也是本地转发，
   这些都不会出现在 `br-campus` 上。所以另加了**无线 5G/2.4G 卡片**（读 `ra0`/`rax0`），
   它统计的是空口实际吞吐（含 802.11 开销，通常比 IP 层高 10–20%）。

另外 MTK 平台默认开着 **HNAT/WARP 硬件加速**（`hnat_stats` 里 `BIND_PPE0` 不为 0），
被硬件转发的包可能绕过软件接口计数器——WAN 卡里的**"物理口合计"**读的是 `eth0`，用来兜住这部分。

实测标定（PC 单线程下载，IP 层 1742 KB/s）：

| 读数来源 | 值 | 与实测比 |
|---|---|---|
| `eth0`（物理口） | 2101 KB/s | 1.21x |
| `br-campus`（WAN 卡） | 1950 KB/s | 1.12x |
| 面板 WAN | 1905 KB/s | **1.09x** |

结论：路由转发流量面板是准的（±10%）；差得多的场景基本是"看错卡片"或"流量根本没走 WAN"。


安装：

```sh
# 把 monitor/ 目录整个传到路由器，然后
sh monitor/install.sh
```

**实测开销**：常驻进程 RSS ≈ 1.8 MB，CPU 占用 0%（top 里看不到）。

#### 四个坑（都踩过）

1. **busybox 没有亚秒 sleep**：`sleep 0.5` 报 `invalid number`，`usleep` 没编进去，`timeout 0.3` 也只认整秒。
   一开始按 0.5 秒写，`$NAP` 每次都失败 → **采集进程变成死循环空转**，CPU 拉满、`up` 字段不再变化。最终固定 1 秒采样，滑块下限设成 1.0。
2. **`awk` 的 `getline var` 不会拆分字段**：`getline l < "/proc/meminfo"` 之后 `$2` 是空（`$0` 还停留在主输入），内存会一直显示 0。必须 `split(l, arr, " ")`。
3. **速率别用 `systime()` 算**：它只有整秒精度，采样间隔小于 1 秒时 `dt` 会算成 0 或 1，速度直接错一倍。用 `/proc/uptime` 第一列（厘秒精度）作为时间基准。
4. **uhttpd 的 CGI 要放在 `cgi_prefix` 目录并带执行位**：`/www/cgi-bin/monitor` 必须 `chmod 755`，否则 403/500；页面本身则坚决不要引 CDN——宿舍断网时面板就废了。

#### 自定义

- 采集器开头的 `SHARE_DIR`（默认 `/mnt/disk`）指向要显示容量的挂载点，`DEV`（默认 `mmcblk0`）指向要看 I/O 与健康度的块设备；
- 想看别的传感器的温度，把 `/sys/class/thermal/thermal_zone0/temp` 换成对应 zone；
- eMMC 的 `life_time` / `pre_eol_info` 来自 `/sys/block/<dev>/device/`，U 盘和机械盘没有这两个文件，卡片会自动只显示容量与速率。
- DNS 钉住卡的数据来自 `dns-pin.sh`，面板侧没有可调项；要改显示口径就改脚本里的 `status_add`。

#### 回滚

```sh
/etc/init.d/monitor stop; /etc/init.d/monitor disable
rm -f /usr/sbin/monitor-daemon /etc/init.d/monitor /www/cgi-bin/monitor
rm -rf /www/monitor
```

### 3.9 把内网设备挡在门户登录页外（防"抢认证"）

**问题**：门户按 **IP+MAC** 绑定会话，而网关只看得到路由器的 campus IP 和 MAC。内网设备只要能打开 `http://1.1.1.1:8888/` 的登录页，就能在上面提交一次登录——这一下的 `wlanuserip/mac` 仍然是**路由器的**，等于把"这个 IP+MAC 归谁"改写掉：轻则路由器会话被顶掉、要重登，重则门户 503 / 触发风控。未认证时更明显：网关对任意 HTTP 返回 302，宿舍里谁打开浏览器都会弹出门户页。

**做法**：一条 UCI 规则，只拦「LAN 区 → wan 区 / 目的 AC 的门户端口」：

```sh
uci set firewall.block_portal_lan=rule
uci set firewall.block_portal_lan.name='block-portal-from-lan'
uci set firewall.block_portal_lan.src='lan'
uci set firewall.block_portal_lan.dest='wan'
uci set firewall.block_portal_lan.proto='tcp'
uci set firewall.block_portal_lan.dest_ip='1.1.1.1'
uci set firewall.block_portal_lan.dest_port='8888'
uci set firewall.block_portal_lan.target='REJECT'
uci set firewall.block_portal_lan.enabled='1'
uci commit firewall && /etc/init.d/firewall reload
```

`scripts/install.sh` 会自动写这条规则，目的 IP/端口取自 `--portal`（可用 `--acip` 单独覆盖），不需要再手工敲。

**但它单独拦不住（实测）**：UA3F 的 TPROXY 在 `mangle PREROUTING` 就把**全部** LAN TCP 转去 `:1080`（`-A UA3F -p tcp -j TPROXY --on-port 1080`），包根本没走到 `FORWARD`，上面那条 REJECT 一次都不会命中。所以还要挂一个 include：把门户流量 **RETURN** 回正常路径（不是 DROP——RETURN 让包继续走 `FORWARD`，客户端立刻被拒绝，而不是干等超时），认证脚本走 `OUTPUT`，完全不受影响。

```sh
cp scripts/portal-block.dsh /etc/portal-block.dsh && chmod 755 /etc/portal-block.dsh
uci set firewall.portal_block=include
uci set firewall.portal_block.type='script'
uci set firewall.portal_block.path='/etc/portal-block.dsh'
uci set firewall.portal_block.reload='1'
uci commit firewall && /etc/init.d/firewall reload
```

**这条规则必须带 `-i <LAN 桥>`（实测踩的坑）**：UA3F 自己的上游连接带 `fwmark 0x1c9`，会被 `ip rule` 送回 `lo`，再以「目的 `1.1.1.1:8888`」的形式经过 `PREROUTING(in=lo)`。不加来源限制时，RETURN 会把 UA3F 访问门户的连接一起放过，结果是**路由器自己反而打不开门户**、认证 POST 超时。只匹配从 LAN 桥进来的包，既挡住内网设备，又完全不动路由器的 `OUTPUT` 路径。

**为什么只封 8888，不封整个 `1.1.1.1`**：`1.1.1.1` 同时是 Cloudflare 的 DNS/DoH，封整段会连带弄坏内网设备的解析；而门户只在这个 AC 的 8888 上（实测跳转的 `Location` 一直是 `:8888`，见 `reference/portal-protocol.md`）。

**验证（两条必须一起看）**：

```sh
# 1) 路由器自己仍能打开门户 —— 证明没误伤 OUTPUT，认证保活照常
curl -s -o /dev/null -w '%{http_code}\n' http://1.1.1.1:8888/webauth.do   # 200/302，不能是 000
# 2) 在电脑/手机上打开 http://1.1.1.1:8888/ → 立刻"无法访问此网站"，不是转圈到超时
curl -s -m 5 -o /dev/null -w '%{http_code}\n' http://1.1.1.1:8888/        # 期望 000
# 3) 规则确实在（fw3 用前者，fw4 用后者）
iptables -S | grep 8888
iptables -t mangle -S PREROUTING | head -3      # 第一条应是 -d 1.1.1.1 ... --dport 8888 -j RETURN
nft list ruleset | grep -A3 8888
```

**临时放行 / 回滚**：

```sh
# 关掉（规则留着，随时能再打开；mangle 旁路会被 include 一起撤掉）
uci set firewall.block_portal_lan.enabled='0'; uci commit firewall; /etc/init.d/firewall reload
# 彻底删掉：两个 uci 段 + include 文件 + mangle 残留
uci delete firewall.block_portal_lan; uci delete firewall.portal_block; uci commit firewall
rm -f /etc/portal-block.dsh
while iptables -t mangle -C PREROUTING -i br-lan -d 1.1.1.1/32 -p tcp -m tcp --dport 8888 -j RETURN 2>/dev/null; do
    iptables -t mangle -D PREROUTING -i br-lan -d 1.1.1.1/32 -p tcp -m tcp --dport 8888 -j RETURN
done
/etc/init.d/firewall reload
```

**限制（别忽略）**：

- 只影响**经路由器 NAT** 的流量。3.7 节的透明 AP（2.4G 二层桥到 `br-campus`）不受影响——那些客户端本来就该各自认证。
- **`portal-block.dsh` 是必需品，不是可选优化**：UA3F 全量 TPROXY 的情况下只有它会生效；它必须排在 UA3F 的 `PREROUTING` 跳转之前，所以脚本固定插在第 1 位。UA3F 停掉时它仍然留着（无害），REJECT 继续生效。
- AC 换地址/端口时要同步改 `dest_ip`/`dest_port`（连同 `campus-drcom.main.acip`），否则规则会拦空、等于没装。
- 旁路脚本面向 **fw3/iptables**。24.10+（fw4/nftables）上 UCI 规则照样生效，但 `portal-block.dsh` 没有 iptables 会记一条日志后退出——UA3F 若也在跑，需要把它翻译成 nft 规则（未实测，先别在没验证的机器上套）。
- 屏蔽之后内网设备**再也看不到门户页**（包括查套餐、看在线时长、自己下线）：要看就从路由器上 `curl`，或临时按上面的命令关掉规则。
- 会话过期到保活重登之间的几十秒里，内网浏览器会看到"打不开"而不是登录页——这是预期行为，`campus-drcom` 下一轮会自己恢复。

---

## 4. 踩坑清单

### 4.1 ★ 单出口 + 无回退 = 全网断（最惨的一次）

现象：把 campus 设成 metric 0 后，门户开始返回 **503**（因为在已登录状态下又强制登录了一次，触发会话/频率限制），校园口路由还在但没有网，热点只是"备用路由"——**只要 campus 默认路由存在，流量就不会回落**，于是路由器彻底断网，只能断电重启。

教训与对策：

1. 切 metric 之前，**先**把 `campus-guard` 跑起来；
2. 认证脚本**不要**死循环重试，要指数退避（10s → … → 600s）；
3. 认证状态用 `generate_204` 判断，**不要**用 ping 通不通判断（1.1.1.1 是公网 DNS，ping 得通不代表门户可达）。

### 4.2 UA3F 在这台固件上跑不起来的三个原因

| 现象                                            | 根因                                                           | 处理                   |
| --------------------------------------------- | ------------------------------------------------------------ | -------------------- |
| `Unknown package 'ua3f'`                      | 官方 ipk 外层多套了一层 gzip                                          | 重打包成普通 tar           |
| `cannot find dependency iptables-mod-nfqueue` | 内核 `# CONFIG_NETFILTER_XT_TARGET_NFQUEUE is not set`，且软件源已失效 | 去掉该依赖安装              |
| 每 5 秒崩一次，procd 判定 crash loop                  | `l3_rewrite_tcpts`（删 TCP 时间戳）**无条件**初始化 NFQUEUE 辅助模块         | 关 `tcpts`、关 `desync` |

**关键结论**：这台内核里 `TCPOPTSTRIP`、`xt_IPID`、`NET_ACT_PEDIT`、`NET_CLS_BPF` 全都没编，所以**转发路径上改不了 TCP 选项、改不了 IPID**。唯一可行的是"让报文根本不带 TS"——见 3.5。

### 4.3 软件源已死

`mirrors.ustc.edu.cn` 上 `21.02-SNAPSHOT` 的 Packages.gz 全部 404，`opkg update` 必然失败。
→ 所有包必须**本地 sideload**，不要指望 `opkg install <名字>`。

### 4.4 城市的门户只认真实跳转参数

直接 `GET /webauth.do` 会得到「未知网关」。必须先从一次真实的未认证访问里**抓 302 的 Location**，拿到 `wlanacname/vlan` 等参数。

### 4.5 别用那个插件

`Yusakisakura/campus-auth-guardian-openwrt` 实现的是**深澜 ePortal** 协议（`POST /eportal/portal/login?callback=dr1005&user_account=,0,<号>@cmcc...`）。
广航是 **Dr.COM webauth**，该路径 404 → 插件永远认证失败。**装它纯属浪费时间**，我们最后是自己写脚本。

### 4.6 宵禁 / 夜间断网（00:00–07:00）

学校可能在凌晨 0–7 点断网。三个组件在这段时间的行为：

| 组件             | 宵禁期间的行为                                                       |
| -------------- | ------------------------------------------------------------- |
| `campus-guard` | 校园口连续 3 次探测失败（约 60s）→ 自动回退热点；之后每 30s 探测一次，**网络恢复后 1 分钟内自动切回** |
| `campus-drcom` | 指数退避：10s → 20s → … → 600s；连续失败 8 次后拉长到 **1800s**（每半小时一次）      |
| 空闲时            | 只做一次 `generate_204` 探测（约 1KB），不产生多余流量                         |

**唯一的风险点**：如果宵禁只是"踢下线"、门户仍然返回 302，认证脚本会整夜反复 POST 密码（最坏 42 次/夜），可能触发门户风控或账号异常告警。
如果你的学校是这种情况，建议开启**夜间静默**：

```sh
uci set campus-drcom.main.quiet_start='0000'
uci set campus-drcom.main.quiet_end='0700'
uci commit campus-drcom
```

效果：这段时间**只探测、不登录**，日志里会是 `quiet hours 0000-0700, skip login`；07:00 之后第一轮就恢复正常认证，不需要人工干预。留空（默认）即关闭该功能。

两个补充说明：

- 如果夜里手机热点也关了，回退后确实没有出口——但这是"本来就没网"，不是脚本把网络弄坏了；等校园网恢复或热点重新打开，会自动回来。
- 宵禁期间 DHCP 续租可能让 netifd 把校园默认路由重新加回来，`campus-guard` 会在 60s 内再次判定并回退，期间最多闪断 1 分钟——这是可接受的抖动，不要误以为脚本坏了。

### 4.7 ★ 会断网的动作，执行前必须先告知用户

**2026-12 的实况**：为了验证「规则顺序在 UA3F 重启后是否保持」，在用户正用网时执行了 `/etc/init.d/ua3f restart`。UA3F 停止会拆掉 TPROXY 规则、启动再重建，期间**全部 TCP 断**；用户当场掉线，切到手机流量才恢复。

规则（对后来的人和自动化脚本同样适用）：

| 动作                                          | 会断多久               | 要求                                |
| ------------------------------------------- | ------------------ | --------------------------------- |
| `/etc/init.d/ua3f restart`                  | 数秒起；重建失败就一直断       | 先问一句"现在能断吗"，得到明确同意再动              |
| `/etc/init.d/network reload`、改 `network`、改桥 | 5–15 秒，可能丢默认路由     | 同上；改前先 `cp /etc/config/network` 备份 |
| `/etc/init.d/firewall reload`               | 通常 <1 秒，规则写错就断     | 同上；改前 `uci show firewall > /tmp/fw.bak` |
| 改 WiFi `.dat`、重启 WiFi、重启/断电路由器              | 30 秒–2 分钟          | 确认用户不在下载/开会/考试                    |

**能不停机验证的，就不要用重启去验证**：改完只 `firewall reload`，然后看规则计数（`iptables -L <链> -v -n`）+ 从客户端 `curl` 一次，就足以证明改动生效。"重启后是否保持"这类问题，等用户离开或明确同意后再做。

**真断了，先给可粘贴的恢复命令**（例如先 `firewall reload`、UA3F 没跑才拉起、再 `curl` 验证），不要等用户来问；同时说明是自己哪一步导致的。

---

## 5. 反检测到底覆盖了哪些

| 检测面        | 手段                                          | 状态                              |
| ---------- | ------------------------------------------- | ------------------------------- |
| User-Agent | UA3F 改写为 Android 移动端 UA                     | ✅ 已验证                           |
| TTL        | UA3F `POSTROUTING -j TTL --ttl-set 64`      | ✅ 出站 100% 64                    |
| TCP 时间戳    | `net.ipv4.tcp_timestamps=0` + UA3F 终结全部 TCP | ✅ SYN 全部无 TS                    |
| IPID       | 无法改写（内核无 xt_IPID）                           | ⚠️ 实测每条流随机，与普通 Linux 手机一致，判定风险低 |
| UDP/QUIC   | UA3F 只管 TCP，UDP 纯 NAT                       | ⚠️ 唯一的行为破绽（多设备会产生多条 UDP 流）      |
| Teredo     | 已封                                          | ✅                               |

抓包实测（90 秒，两个设备在线）：WAN 侧只有一个源 IP、TTL 全 64、291 个 SYN 零时间戳、SYN 窗口全是 64240。

### 5.1 已知漏洞（诚实清单）

上面打勾的只是"能改的那几项"。以下是**截至 2026-10 仍然存在的破绽**，按被识别的可能性排序。
不写清楚这些，后来的人会误以为"配完就隐身了"。

| #   | 破绽                     | 严重度      | 现状（实测/机理）                                                                                                      | 能不能补                              |
| --- | ---------------------- | -------- | -------------------------------------------------------------------------------------------------------------- | --------------------------------- |
| 1   | **UDP 完全不受控**          | 高        | UA3F 只接管 TCP，UDP 是纯 NAT。90 秒实测 **238 条 UDP 流**，典型如笔记本用同一源端口 `63312` 打 42 个公网 IP 的 `3378/udp`（P2P 特征）           | 只能用隧道整体封装，或别在这条线路上跑 P2P           |
| 2   | **HTTPS 的 SNI / 目标域名** | 高        | TLS 是端到端的，UA3F 只转发字节。校园能看到 `steamcommunity.com`、`windowsupdate.com` 这类"PC 才会访问"的域名                             | 需开 MITM（要装 CA，麻烦且影响安全）或隧道         |
| 3   | **IPv6 一旦下发就摊牌**       | 高（目前未发生） | 现在 LAN 只有 `fdba:` 内网 ULA，所以没泄漏；若校园或路由器给 LAN 下发公网前缀，**每台设备一个独立 global 地址**，等于直接自报家门                             | 需关闭 LAN IPv6 / RA / 前缀委派          |
| 4   | **TLS 指纹（JA3/JA4）**    | 中高       | ClientHello 的 cipher/extension 顺序由客户端 OS+浏览器决定，UA3F 不改。多设备的 ClientHello 会呈现多种指纹                                | 需 MITM，或统一到一个浏览器内核出口              |
| 5   | **并发连接规模**             | 中        | 90 秒内 **264 个不同目的 IP、300 条 TCP 流**；单台手机很难达到这个量级                                                                | 无解，属行为特征；减少设备/减少常驻应用能压低           |
| 6   | **WAN 侧 DHCP 指纹**      | 中        | 路由器用 busybox `udhcpc` 发 DHCP，option 55 请求列表是路由器特征，不像 Android 客户端                                               | 可改（`reqopts`/`vendorid`），**我们没做** |
| 7   | **应用层行为**              | 中        | 手机自带 SDK 会做各种探测（实测抓到手机向 5 个公网 IP 的 **TCP/7** 建连，握手完成后 FIN）；笔记本有 P2P 扇出                                         | 只能在设备侧关应用，路由器看不出是哪个 App           |
| 8   | **IPv4 IPID**          | 中低       | 内核无 `xt_IPID`、无 `NET_ACT_PEDIT`、无 `NET_CLS_BPF`，**无法改写**。实测每条流随机起跳，与普通 Linux 手机一致；TCP 侧已因 UA3F 终结而统一，残留主要在 UDP | 不可修（除非换带 xt_IPID 的固件/内核）          |
| 9   | **TCP 层 DPI 对抗**       | 中低       | 本机内核没编 NFQUEUE，UA3F 的 `desync` / `tcpts` 全关，没法做 TCP 行为规避                                                       | 需换固件（nftables 内核）                 |

**为什么补不全**：UA3F 的本质是「TCP 代理 + HTTP 头改写」，不是「整机虚拟化」。
它能让校园看到的 **TCP 连接**看起来像一台安卓手机，但改变不了：
UDP 的存在、TLS 里的域名与指纹、以及"一个 IP 上突然出现多少种服务"这件事本身。

真正彻底的做法只有一条：**把整机流量封进隧道**（WireGuard 到自己的服务器），校园网只看到一条 UDP 流。
代价是需要一台公网服务器、多一跳延迟，而且部分校园网会限速/封 UDP 大流量。

**自己怎么复查**（copy 即可）：

```sh
# 1) UDP 流数量与扇出（按目的地址统计，看有没有一个端口打一堆 IP）
tcpdump -i <WAN> -nn -c 500 'udp' | awk '{print $5}' | sort | uniq -c | sort -rn | head

# 2) TLS 里的 SNI（ClientHello 是明文，能直接看出访问了哪些站）
tcpdump -i <WAN> -nn -A -s0 'tcp port 443' 2>/dev/null \
  | grep -aoE '[a-z0-9][a-z0-9.-]{3,}\.(com|cn|net|org|io|edu)' | sort -u | head -20

# 3) 并发规模（单位时间内新建多少个 TCP 连接）
tcpdump -i <WAN> -nn 'tcp[tcpflags] & tcp-syn != 0' | wc -l
```

---

### 5.2 别把自己暴露成一台路由器（主动探测面）

前面讲的是"流量像不像手机"，这一节讲**"端口扫描看你像不像路由器"**——后者更容易被抓，而且一次 nmap 就够了。

**2026-10-22 在一台实际在用的设备上查出来的问题**（全部实测）：

| 问题                                                                 | 后果                                                                |
| ------------------------------------------------------------------ | ----------------------------------------------------------------- |
| `firewall.@defaults[0].input='ACCEPT'` + `zone wan input='ACCEPT'` | WAN 入站**完全不设防**，等于防火墙对校园网敞开                                       |
| uhttpd 监听 `0.0.0.0:80/443`                                         | LuCI 登录页对校园网可见，realm 直接写着 `ImmortalWrt`                           |
| haproxy 监听 `0.0.0.0:81/444/60000`                                  | 发行版自带的示例配置（后端指向不存在的 `192.168.1.x`），白白开了三个口                        |
| wsdd2 监听 `0.0.0.0:3702/5355`                                       | WS-Discovery 里宣告 `vendor:sn,model:<整机型号>/SN_R1` —— **硬件型号直接广播** |
| dnsmasq 监听 `10.x.x.x:53`                                         | 同网段可达 → 变成校园网里的开放解析器                                              |
| DHCP 未设 `hostname`                                                 | `dhcp.sh` 默认回落到系统名，把 **`ImmortalWrt`** 报给校园 DHCP                  |
| avahi 在所有接口发 mDNS                                                  | 对外宣告 **`ImmortalWrt.local`**                                      |

对应的加固（已在实际设备上验证；全部可回滚，改前会自动备份 `/etc/config/*.bak.<时间戳>`）：

```sh
# 1) 收紧 WAN 入站（lan 不动，不影响上网）
uci set firewall.@defaults[0].input='REJECT'
uci set firewall.@zone[1].input='REJECT'
uci commit firewall

# 2) LuCI 只绑 LAN
uci set uhttpd.main.listen_http='192.168.1.1:80'
uci set uhttpd.main.listen_https='192.168.1.1:443'
uci commit uhttpd

# 3) 停用 Samba 网络发现（会把型号广播出去）
/etc/init.d/wsdd2 stop; /etc/init.d/wsdd2 disable

# 4) 停用 haproxy（发行版示例配置，无真实后端）
/etc/init.d/haproxy stop; /etc/init.d/haproxy disable

# 5) mDNS 只走 LAN
sed -i '/^\[server\]/a allow-interfaces=br-lan' /etc/avahi/avahi-daemon.conf
/etc/init.d/avahi-daemon restart

# 6) DHCP 不上报主机名（'*' = 不发 hostname 选项）
uci set network.campus.hostname='*'
uci commit network

/etc/init.d/firewall reload
/etc/init.d/uhttpd restart
```

**验证**（三行就够）：

```sh
iptables -S zone_wan_input | tail -1
# -A zone_wan_input ... -j zone_wan_src_REJECT      ← 必须是 REJECT/ DROP

netstat -lntp | awk '/0\.0\.0\.0:|:::/'
# 应该只剩 127.0.0.1 / 192.168.1.1 上的服务，不再有 0.0.0.0:80/443/81/444/3702/5355

ip maddr show dev <WAN接口> | grep -c 224.0.0.251
# 0
```

几点说明：

- **别把 `Allow-Ping` 删掉**：手机也会回 ICMP，一个完全不回 ping 的 IP 反而更可疑。
- dnsmasq 仍然监听在 WAN IP 上（`10.x.x.x:53`），但已经被防火墙挡住；想更彻底可以再把它绑到 LAN。
- 改完 LuCI 只能在 `http://192.168.1.1` 打开；如果你之前用校园网 IP 访问过，记得改书签。
- 这些改动**不影响**认证保活、看门狗、UA3F：实测 `probe=204`、`baidu=200`、UA3F 的 29 条规则完好。

> **一句话**：伪装流量是"别让它觉得你在共享"，收敛端口是"别让它知道你是谁"。后者优先级更高。

### 5.3 证书信任库别放到发霉

5.2 收的是"别被扫到"，这一条收的是"别信错人"。

路由器本身不解密 TLS，所以 CA 库陈旧**不影响手机电脑**，只影响**路由器自己发起的 HTTPS**（固件/包下载、将来的 DoH、脚本里的 API 调用）。但只要你还在这台机器上装东西，它就值得看一眼——**每当有 CA 因安全事故被吊销或从信任库移除，旧库仍然信任它**，库越旧，"本该不信任却还在信任"的窗口就越大。

查一眼（只读）：

```sh
opkg list-installed | grep -E 'ca-bundle|ca-certificates'
# ca-bundle - 20230311-1        ← 版本里的日期 = 信任库快照时间
grep -c 'BEGIN CERTIFICATE' /etc/ssl/certs/ca-certificates.crt
```

判断标准：

- 版本日期 **超过 18 个月** 就该更新；
- 同时看一眼设备上有没有**手工装过**的根证书（抓包/MITM 工具留下的），有就删。

怎么更新：

- 首选 **升级固件**（`sysupgrade` 会带上新库）；
- 不能刷机就手动 sideload `ca-bundle` / `ca-certificates` 的 `.ipk`。这两个包是 `Architecture: all`，不挑架构，从同分支的 packages 源取即可。

两个别做：

- **别手工往 `/etc/ssl/certs` 里塞来路不明的根证书**；
- **别轻易给 UA3F 开 `--mitm`**：那等于自己在路由器上装一张自签 CA，所有终端都要信任它，一旦这张证书泄露，**全屋流量都可被解密**——风险比"库旧了"高一个量级。

> 一句话：库旧不等于马上出事，但它决定了"真出事时你还会不会继续相信骗子"。

### 5.4 实战：撤销对 eMudhra / emSign 的信任（2026-10）

起因：流传的一则通知说印度 CA **eMudhra** 的中间证书出问题。核实后属实——官方说明页在 `https://emudhra.we-have-a-problem.com/`（标题 *eMudhra Intermediate CA Compromise*），页面提供自测：

```sh
curl https://dv-g3b-emudhra.we-have-a-problem.com/
# 返回 "Your client successfully connected to the site. That's bad!"
#   说明你的客户端仍然信任这条链 —— 这是坏消息
```

**为什么路由器的静态信任库必然中招**：这条链是

```
leaf → EM DV TLS CA - G3B → emSign Root TLS CA - G3 → emSign ECC Root CA - G3（锚点）
```

锚点是 `emSign ECC Root CA - G3`，而它就在 2023 年的 `ca-bundle` 里。浏览器靠厂商推送的根证书更新来撤销，**路由器没有这个通道**，所以只能手工删。

移除（一行，自动备份、可回滚）：

```sh
sh tools/distrust-ca.sh emSign          # 干跑：只列出会被删的证书
sh tools/distrust-ca.sh emSign --apply  # 执行
```

实测结果（本机，2026-10-22）：

| 测试域名                                                            | 移除前 | 移除后             |
| --------------------------------------------------------------- | --- | --------------- |
| `dv-g3b/dv-g3c/ov-g3b/ov-g3c/ev-g3b/ev-g3c-emudhra.…`（emSign 链） | 200 | **验证失败（000）** ✅ |
| `*-aaa-emudhra.…`（经 AAA 交叉签名的链）                                 | 200 | **仍然 200** ⚠️   |
| baidu / qq / aliyun / mirrors.ustc                              | 200 | 200             |

移除的 4 张根证书：`emSign ECC Root CA - C3`、`emSign ECC Root CA - G3`、`emSign Root CA - C1`、`emSign Root CA - G1`（bundle 从 140 张降到 136 张）。

**必须知道的限制**：`*-aaa-*` 那批仍然可信，因为它们的锚点是 `AAA Certificate Services`（Sectigo 的老根）。**这个根不能删**——半个互联网的证书都挂在它下面，删了会连带弄坏正常网站。这种"交叉签名"路径只能等 CA 自己吊销中间证书（CRL/OCSP 生效），而 OpenSSL 默认不做 CRL 检查。

两个操作要点：

- **判断是否还信任，不要 `grep` PEM 文件**：PEM 是 base64，里面没有可读的 CA 名字。要用
  `openssl crl2pkcs7 -nocrl -certfile /etc/ssl/certs/ca-certificates.crt | openssl pkcs7 -print_certs -noout | grep -i emsign`
- **固件升级或重装 `ca-bundle` 会把证书装回来**，升级后要复查一次；`tools/distrust-ca.sh` 可以重复执行，已删过的不会再报错。

> 这类"CA 被攻破"的处置原则：**先确认锚点是谁**，能删的删，删不得的（如 AAA）就明确记录为已知风险，别为了看起来干净去删一个承担半个互联网的根。

---

## 6. 已知限制 / 未验证

1. **电信线路未验证**：本校移动实测通过（账号=手机号，直接填即可）。电信可能需要账号后缀（如 `@telecom`）或在门户上选运营商，**需要有人实测后补充本节**。
2. **防检测还有 9 处已知漏洞**：UDP、HTTPS SNI、IPv6、TLS 指纹、并发规模等，详见 **5.1 已知漏洞（诚实清单）**。
3. **门户协议可能变**：学校升级门户后 `wlanacname/vlan/路径` 都可能变，届时重新抓一次 302 即可。
4. **`vlan` 是楼栋相关的**，换宿舍/教学楼要重新抓。
5. **本方案不保证"隐身"**：它只是把能被改的信号改掉，并把剩余风险列清楚；是否够用取决于学校实际用什么策略（这一点只能靠长期观察）。

---

## 7. 安全与合规

- 校园网账号密码在 `/etc/config/campus-drcom` 里是**明文**（0600，仅 root 可读）。备份、截图、发日志时注意。
- 本方案只解决"自己的设备少走弯路"，**不要**用来给室友开共享、倒卖账号或绕过学校的计费策略。
- 学校明确禁止多设备共享，请遵守校规；本文的技术细节仅作学习记录。
- 改动路由器前务必备份 `/etc/config/network`，并保留一条**物理可达**的恢复路径（LAN 口 + 有线）。
- **公开发布不等于学校认可**：仓库里的校名、`wlanacname`、VLAN 等参数只是技术记录。若学校要求下架，请配合删除。
- 许可证禁止商业用途（见第 11 节）；转载、二次分发请保留版权声明与许可证全文。

---

## 8. 文件清单

```
gh-campus-network/
├── README.md                      # 本文
├── SKILL.md                       # 给 AI agent 的可执行手册
├── LICENSE                        # PolyForm Noncommercial 1.0.0（禁止商用）
├── LICENSE.zh-CN.md               # 许可证中文说明（非正式译本）
├── NOTICE                         # 作者保留商业权利 + 权利不继承
├── .gitignore                     # 排除凭据、抓包、备份、打包产物
├── .gitattributes                 # 强制 LF（脚本带 CRLF 到路由器会跑不起来）
├── scripts/
│   ├── campus-drcom.sh            # 认证保活（每轮重读配置，改密码无需重启）
│   ├── campus-drcom.init          # procd 包装
│   ├── campus-guard.sh            # 出口看门狗（3 次失败回退热点，恢复后自动切回）
│   ├── campus-guard.init          # procd 包装
│   ├── wifi24off.init             # 关 2.4G AP（等 ra0 出现再 down）
│   ├── apbridge.init              # 开机把 ra0 挪进 br-campus（一次性任务）
│   ├── netguard.init              # 开机 3 分钟无网 → 自动回退 network.good
│   ├── firewall.dsh               # 封 Teredo
│   ├── portal-block.dsh           # 门户流量在 UA3F 之前 RETURN，交给 FORWARD 的 REJECT
│   ├── dns-pin.sh                 # 把域名钉到"当前可用"的边缘 IP，并上报 x/y 可达性
│   ├── dns-pin.conf.example       # 候选 IP 配置样例（host|探测URL|候选IP）
│   └── install.sh                 # 一键安装（默认不切换出口）
├── reference/
│   └── portal-protocol.md         # 门户协议与抓包证据
├── monitor/                       # 状态监控面板（纯 shell + uhttpd CGI）
│   ├── monitor-daemon             # 1 秒采样 /proc /sys → /tmp/monitor.json
│   ├── monitor.init               # procd 包装
│   ├── cgi-monitor                # 输出 JSON 的 CGI
│   ├── index.html                 # 单文件面板（无外部依赖）
│   └── install.sh                 # 一键安装
└── tools/
    ├── privacy-audit.py           # 发布前自检：手机号/MAC/内网IP/口令/令牌/私钥/身份证/本地路径
    ├── privacy-check.sh           # 用本机 .privacy-terms 黑名单扫暂存区 + 全部历史
    ├── privacy-allowlist.txt      # 允许的「基础设施地址」清单
    └── distrust-ca.sh             # 按关键字撤销某个 CA（重建 bundle，自动备份）
```

### 8.1 脱敏说明（公开发布前已处理）

本文档从真实设备整理而来，**示例中的账号、密码、MAC、客户端 IP 全部已替换为占位符**：

- 账号/密码从不写入文档，只出现在路由器本地的 `/etc/config/campus-drcom`（0600）
- 抓包示例里的 MAC 统一写成 `aa:bb:cc:dd:ee:ff`，客户端 IP 写成 `10.x.x.x`
- 同网段其他同学的 IP 已打码为 `10.y.y.y`
- 校园网 DHCP 段、网关、探测 IP 也一律写成 `10.x.x.x/19`、`10.x.x.1`、`<探测IP>`，不保留真实值
- 只有 `192.168.1.1`（OpenWrt 默认 LAN）这类通用地址是原文
- 版权人写的是 `gh-campus-network contributors`（匿名），没有真名、学号、邮箱、QQ/微信或本机路径
- 仓库里**不含** `.7z` 打包件、抓包文件、路由器配置备份；`.gitignore` 已默认排除

贡献代码或文档前，请先跑一遍自检（发现即返回非 0，可直接进 CI）：

```sh
python3 tools/privacy-audit.py .
# CLEAN — no personal data found
```

**每次提交前都要跑**，规则与完整清单见 `SKILL.md` 的「提交纪律」一节。除了通用模式，还要拦真实值（挂载名、楼栋 VLAN、校园网关、芯片/整机型号）——它们写在**本机** `.privacy-terms` 里（`.gitignore` 已忽略，永不提交），由 `tools/privacy-check.sh` 同时扫暂存区和全部历史：

```sh
sh tools/privacy-check.sh           # OK 才能提交
```

## 9. 变更记录

- 2026-10-21 首版：完成认证打通、UA3F 修复、双出口看门狗、WiFi 5G 修复、反检测三件套与抓包验证。
- 2026-10-21 补充：开头新增「买路由器前必须确认的能力清单」，结尾新增友情链接。
- 2026-10-21 补充：新增 **§5.1 已知漏洞（诚实清单）**——UDP / HTTPS SNI / IPv6 / TLS 指纹 / 并发规模 / DHCP 指纹 / IPID / TCP DPI 共 9 项，附自查命令。
- 2026-10-21 开源准备：全文脱敏（账号/密码/MAC/客户端 IP/第三方 IP），新增 `LICENSE`、`tools/privacy-audit.py` 与自检说明。
- 2026-10-21 补充：新增 **§4.6 宵禁 / 夜间断网**；`campus-drcom` 增加 `quiet_start`/`quiet_end`（夜间静默）与 `max_fail`（连续失败后拉长到 30 分钟）两个选项。
- 2026-10-22 补充：新增 **§5.2 主动探测面**。实测发现 WAN 入站策略是 ACCEPT、LuCI/haproxy/wsdd2/dnsmasq 对校园网可见、DHCP 上报主机名、mDNS 广播 `ImmortalWrt.local`；已全部收敛并验证（UA3F 与认证不受影响）。
- 2026-10-22 发布准备：许可证由 MIT 换成 **PolyForm Noncommercial 1.0.0（禁止商业用途）**，版权人匿名；新增 `LICENSE.zh-CN.md` 与 `.gitignore`；补充合规声明；`tools/privacy-audit.py` 增加访问令牌 / 私钥 / 身份证号检测。
- 2026-10-22 权利补充：新增 [`NOTICE`](NOTICE)，明确**作者保留全部商业权利**（售卖 / 付费服务 / 商业授权 / 双许可 / 转让），且**商业权利不继承**给 fork、衍生作品与下游；`LICENSE` 的 `Required Notice` 同步写入保留声明，随分发自动传播。
- 2026-10-22 补充：新增 **§5.3 证书信任库别放到发霉**——`ca-bundle` 版本超过 18 个月应更新、离线升级方式，以及"别塞来路不明的根证书 / 别轻易开 UA3F MITM"两条红线。
- 2026-10-22 事件处置：新增 **§5.4 撤销 eMudhra / emSign 信任**。实测本机 `curl https://dv-g3b-emudhra.…` 返回 "successfully connected — that's bad!"，说明 2023 年的信任库仍锚定 `emSign ECC Root CA - G3`；已用 `tools/distrust-ca.sh` 删除 4 张 emSign 根证书（140→136），6 个测试域名全部验证失败，正常站点不受影响；经 AAA 交叉签名的链路仍可连，已记录为已知限制。
- 2026-10-23 新增 **§3.8 状态监控面板** 与 `monitor/` 目录：纯 shell 采集 + uhttpd CGI + 单文件页面，不装任何包；覆盖 CPU/温度/负载、内存、存储、连接数、WAN/LAN 速率、累计流量，以及 eMMC 的读写速率、容量、健康度。记录了四个坑：busybox 无亚秒 sleep（写成 0.5s 会空转打满 CPU）、`awk getline` 不拆字段、`systime()` 整秒粒度算速率会错、CGI 执行位与离线依赖。
- 2026-10-23 新增 **§3.7 透明 AP 模式**：2.4G 桥接校园口、客户端各自认证，与 NAT/UA3F 并存互不影响。含多 MAC 前置验证（macvlan 实测拿到校园地址）、落地步骤、桥后客户端的 DHCP 验证，以及三个坑：守进程早于接口导致 120s 退避、apbridge 用 procd 会 crash loop、缺回退导致一次改错全断网（新增 `netguard` 自动回退）。
- 2026-12-07 新增 **面板的 DNS 钉住卡**（issue #6）：`dns-pin.sh` 每轮把候选**全部**探一遍，写 `/tmp/dns-pin.status`（每行一个 JSON），采集器原样拼进 `monitor.json` 的 `pin` 字段，页面按 `x/y 可达IP`（绿/黄）与 `解绑*直连`（红）显示，超过 20 分钟标「已过时」。代价写进了文档：探测次数从每轮 1 次变成候选数，全不通时最坏 `候选数 × 6 s`；手工干跑的 `[DRY] status` 行便于核对，不影响面板数据。

---

## 10. 友情链接

| 项目              | 地址                                        | 说明                                      |
| --------------- | ----------------------------------------- | --------------------------------------- |
| **UA3F**        | https://github.com/SunBK201/UA3F          | 本文的核心组件：HTTP 头重写 / 反共享检测，作者 SunBK201    |
| UA3F Releases   | https://github.com/SunBK201/UA3F/releases | 下载 ipk/apk 的地方；注意先看后缀和架构                |
| **OpenWrt**     | https://openwrt.org/                      | 上游项目，文档、Wiki、硬件支持列表                     |
| OpenWrt 固件选择器   | https://firmware-selector.openwrt.org/    | 按型号查官方固件，买设备前可以先查"有没有官方支持"              |
| **ImmortalWrt** | https://immortalwrt.org/                  | 国内常用的 OpenWrt 分支，中文软件包更全                |
| ImmortalWrt 下载  | https://downloads.immortalwrt.org/        | 按 target 找固件；建议选 24.10 及以上（自带 nftables） |

> 鸣谢：UA3F 让"宿舍路由器 + 校园网"这件事变得可行；OpenWrt / ImmortalWrt 提供了可折腾的底座。
> 本文档由 DSH 协助整理，献给广航后来的同学——少踩一个坑，就是省一晚上。

---

## 11. 许可证

本项目采用 **[PolyForm Noncommercial License 1.0.0](LICENSE)**，版权人写作 `gh-campus-network contributors`（匿名）。
中文说明见 [`LICENSE.zh-CN.md`](LICENSE.zh-CN.md)，**以英文 `LICENSE` 为准**。

|                                | 允许      | 不允许 |
| ------------------------------ | ------- | --- |
| 个人学习 / 实验 / 毕设课程作业             | ✅       |     |
| 学校、公益、公立科研机构内部使用               | ✅       |     |
| 修改、fork、非商业转发（附许可证）            | ✅       |     |
| **作者本人**售卖 / 付费服务 / 商业授权 / 双许可 | ✅（作者保留） |     |
| 其他人的商业使用、付费服务、引流变现             |         | ❌   |
| fork / 衍生作品 / 下游分发者继承商业权利      |         | ❌   |
| 去掉版权声明 / 改换成 MIT、GPL 等         |         | ❌   |

三点必须说清楚：

1. **作者不适用"非商业"限制**。版权人保留全部商业权利：可以售卖、做付费服务、发放商业许可或双许可，也可以整体转让项目。详见 [`NOTICE`](NOTICE)。
2. **"禁止商用"不等于 OSI 开源**。GitHub 上应称为 **source-available**，仓库描述建议写 `source-available · noncommercial`，不要挂 `open-source` 话题标签。
3. **非商业许可与 GPL / MIT 不兼容**。别人不能把本项目代码并入 GPL/MIT 项目；引用 UA3F 等第三方组件时，遵守它们各自的许可证（UA3F 为 MIT）。

**商业权利不继承。** fork、衍生作品、下游分发者及其接收者，只拿到 `LICENSE` 规定的非商业许可，不因持有代码而获得商用资格，也不能把项目改成商业许可。
除版权人本人外，任何主体商用都需另行取得书面授权（当前仓库未提供联系方式）。
