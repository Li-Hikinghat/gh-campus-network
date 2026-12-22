---
name: campus-network
description: 在 OpenWrt/ImmortalWrt 上为校园网做自动认证与防共享检测（Dr.COM webauth + UA3F）。当用户提到校园网认证、Dr.COM 认证、UA3F 崩溃、路由器认证后断网、内网设备能打开 1.1.1.1:8888 门户页 / 被人抢认证、或路由器自己有网而所有客户端上不了网（伪装闸门 fail-closed 关闸）时使用。
---

# 校园网自动认证（OpenWrt）

本 skill 是**可执行手册**：面向一台已能 SSH 的 OpenWrt/ImmortalWrt 路由器，把校园网的 [Dr.COM](https://Dr.COM) 认证、UA3F 反检测一次性配好。

部署命令、验证、回滚与路由器操作纪律全在这里；仓库提交纪律见 `AGENTS.md`；`README.md` 只讲原理、实测结论与踩坑记录；脚本在 `scripts/`。

## 操作纪律（先读：违反一次就可能让人当场断网）



* **未认证时的流量阻断**。开机、重载、正在登录、登录失败、认证未确认或过期时，必须默认丢弃路由型 LAN 的外发流量，禁止改走备用 WAN。保留路由器本机认证、探测及 LAN 管理。唯一的浏览器引导例外是把普通 HTTP 就地转向可用的本机 `/monitor/`。面板未安装、停用或检查失败时丢弃，不跳转。禁止为引导放通外网或拦截 TLS。恢复转发须同时确认校园口在线和本机处理服务正常，详见第 6.5 步。

* **任何会中断转发 / 认证的动作，执行前必须先告知用户并取得同意**，并说清三件事：会断多久、为什么必须现在做、怎么回退。

* **优先只读验证**。先查看 `sh /usr/libexec/disguise-gate.sh status` 和规则计数。防火墙重载会撤销许可，恢复转发要等校园口重新验证和本机处理服务检查通过。重载或重启前都要征得同意。

* 用户正在用网时（在跟你对话、在下载、在上课）默认不动；先约时间。

* **备份最多只留两份**：脚本、配置等任何备份，同一目标最多保留两份，多的一律删除（保留最新两份）。新建备份前先清旧的，别攒成一堆。详见选做 E ⑥。



| 动作                                          | 会断多久                                   | 要求                                                                  |
| ------------------------------------------- | -------------------------------------- | ------------------------------------------------------------------- |
| `/etc/init.d/ua3f restart`                  | 数秒断流，**且通常会连带掉认证（实测 4–6 分钟）**；重建失败就一直断 | 先问 "现在能断吗"，得到明确同意再动；重启后要主动补一次登录（见第 5 步）                             |
| `/etc/init.d/network reload`、改 `network`、改桥 | 5–15 秒，可能丢默认路由                         | 同上；改前先 `cp /etc/config/network /etc/config/network.bak.$(date +%s)` |
| `/etc/init.d/firewall reload`               | LAN 暂停至重新验证通过，可能持续数十秒或更久               | 同上，改前 `uci show firewall > /tmp/fw.bak`                             |
| 改 WiFi `.dat`、重启 WiFi、重启 / 断电路由器            | 30 秒–2 分钟                              | 确认用户不在下载 / 开会 / 考试                                                  |

**真断了怎么办**：立刻给可粘贴的恢复命令（先 `firewall reload`、UA3F 没跑才拉起、再 `curl` 验证），并说明是自己哪一步导致的；不要等用户来问。

> 出处：2026-12 在实机上为了验证 "UA3F 重启后规则顺序是否保持"，当着用户的面执行了 
>
> `ua3f restart`
>
> ，用户当场掉线并切到手机流量。
>
> **结论：这类验证等用户同意或离场后再做。**

## 功能清单与变更核验（每次改动后必做）

路由器上留存的项目清单在 `/etc/feature-ledger`，一行一个。**所有项目都要列出来**（无论装没装），格式为 `项目序号_项目名_安装状态_谁主张安装的_Y-M-D`，例如 `1_edge-dns.sh_已安装_agent_2026-12-22`。



* `项目序号`：从 1 开始连续编号。

* `项目名`：项目对应的脚本或模块文件名（如 `edge-dns.sh`、`campus-drcom.sh`）；没有独立脚本的配置类项目用简短中文名（如 `5G-WiFi修复`、`单出口默认路由`）。名称本身不要带下划线。

* `安装状态`：只写 `已安装` 或 `不安装`。

* `谁主张安装的`：只写 `用户` 或 `agent`，记最初提出要安装这个项目的那一方。

* `Y-M-D`：写成年 - 月 - 日（如 `2026-12-22`）。已安装项目取首次在路由器上生效的日期，不安装项目取确认不安装的日期。

* 各字段之间用下划线 `_` 连接；除以上字段外不写路径、参数或实现内容。

* 新增项目上线后追加一行；已有项目状态变化时只改对应行的安装状态和日期，不删行，保证清单始终覆盖所有项目。

* 每次改动路由器之后，必须照这份清单逐条核实每个 `已安装` 项目仍然存在且工作正常，再交付结果；有缺失先恢复或修复，不能只汇报本次新增项。`不安装` 的项目不用核验。

* 用户要求删除功能时，把对应项目的安装状态改成 `不安装` 并更新日期，不要写 “已删除”“已停用” 之类的记录。

## 合规说明（本仓库所有模块通用）

所有模块只做一件事：让**自己的设备**和已有的合法网络服务正常通信。出站请求全部使用常规公开协议（HTTP/HTTPS、DNS，以及 DHCP/PPPoE/802.11 这类标准链路协议），目的地只有下表这几类，没有第三方中转、代理池、境外跳板，也没有来源不明的 "加速服务"。



| 目的地                                                                                | 用途                                                              | 协议                             | 出现位置                                                                                 |
| ---------------------------------------------------------------------------------- | --------------------------------------------------------------- | ------------------------------ | ------------------------------------------------------------------------------------ |
| 腾讯云 DNSPod `doh.pub`                                                               | 取真实 A 记录做候选（绕开本地投毒）                                             | DoH（RFC 8484，HTTPS 443）        | `edge-dns.sh`                                                                        |
| 阿里云公共 DNS `dns.alidns.com`                                                         | 第二 DoH 源（池 ≤ `EDNS_POOL_MULTI_MAX` 时与 `doh.pub` 随机顺序请求，探到可用即短路） | DoH（HTTPS 443，`/resolve` JSON） | `edge-dns.sh`                                                                        |
| 阿里云公共 DNS `223.5.5.5`                                                              | 判本地 DNS 是否被投毒 / 线路是否断                                           | DNS（UDP 53）                    | `diag-log.sh`                                                                        |
| 校内门户 `http://1.1.1.1:8888/`                                                        | 用**自己的**账号做认证；外网无响应时判门户是否仍应答                                    | HTTP                           | `campus-drcom.sh`、`campus-guard.sh`                                                  |
| `connect.rom.miui.com` / `connectivitycheck.platform.hicloud.com` 的 `generate_204` | 判认证是否真的通了（只认 204）                                               | HTTP                           | `campus-drcom.sh`、`campus-guard.sh`、`wan-probe.sh`、`probe-watchdog.sh`、`diag-log.sh` |
| 自己在 `edge-dns.conf` 里列出的目标站点                                                       | 只判可达性                                                           | HTTPS HEAD，必要时前 1 KB           | `edge-dns.sh`                                                                        |
| `ua-check.stagoh.com`（UA3F 项目自带的检测页，可改 `DISGUISE_GATE_FUNC_URL`）                   | 确认 UA 改写真的生效                                                    | HTTP                           | `disguise-gate.sh`                                                                   |

**明确不做**：不做端口扫描 / 爆破 / 漏洞利用 / DoS；不下载、不解析、不存储业务内容（探测只取响应头，必要时前 1 KB）；不采集、不上传任何用户数据（诊断只落本机 `/tmp` 与 `/www/monitor/`，不出网）；不绕过计费策略；不涉及任何第三方非法连接与请求。

**自查方式**（都是只读）：`sh /usr/libexec/wb-blackbox.sh report` 看真实出站连接与失败原因；`nft list ruleset` 看有没有预期外的放行；`/www/monitor/` 面板看流量走向。表里每一行都可以在这三处对上，不用凭文档相信。

> 一句话：
>
> **常规合法协议 + 大陆境内合法 DNS 服务商（腾讯云 / 阿里云）+ 目标站点本身，不涉及任何第三方非法连接与请求。**

## 第 0 步（最重要）：先确认这台设备 "配不配"

**在动手之前先跑这一组检查。任何一项不满足，后面的步骤都会白做 —— 要么 UA3F 装不上，要么一启动就崩，要么反检测形同虚设。**

如果是帮人选购，先用这张表筛设备；如果是已有设备，7 天退换期内验完再决定留不留。



```
# 1) 有没有 nftables（UA3F 3.x 的首选后端）
which nft && nft list ruleset >/dev/null && echo "nftables: OK" || echo "nftables: MISSING"

# 2) 没有 nftables 的话，必须至少有 NFQUEUE
zcat /proc/config.gz 2>/dev/null | grep -E 'CONFIG_NF_TABLES=|CONFIG_NETFILTER_XT_TARGET_NFQUEUE'

# 3) TPROXY（透明代理必需）
ls /lib/modules/$(uname -r)/ 2>/dev/null | grep -iE 'tproxy' || \
    { which nft >/dev/null && nft list ruleset >/dev/null 2>&1 && echo "tproxy via nft: 需 nft_tproxy 模块"; }

# 4) ipset（UA3F 依赖）
which ipset || echo "ipset: MISSING"

# 5) 包管理器和源（装依赖用）
opkg update 2>&1 | tail -3      # 或 apk update
```

判定表：



| 检查结果                                               | 结论                                                                                 |
| -------------------------------------------------- | ---------------------------------------------------------------------------------- |
| 有 nftables + nft\_tproxy                           | ✅ 理想，UA3F 用 nft 后端，`tcpts` 也能用                                                     |
| 无 nftables 但有 `CONFIG_NETFILTER_XT_TARGET_NFQUEUE` | ⚠️ 可用，但 `tcpts`/`desync` 会依赖 NFQUEUE，仍需谨慎                                          |
| 两者都没有（本文设备就是）                                      | ❌ UA3F 只能以 `tcpts=0`、`desync=0` 运行；TCP 时间戳只能靠 `sysctl net.ipv4.tcp_timestamps=0` 绕 |
| `opkg update` 大面积 404                              | ❌ 所有包只能本地 sideload，方案会麻烦很多                                                         |
| 没有独立 WAN 口 / 没有 `nft` 也没有 `iptables`               | ❌ 不建议继续                                                                            |

附加筛选条件（避免重复踩坑）：



* **避开 MTK 原厂 SDK 固件**：没有 `/etc/config/wireless`，无线配置在 `/etc/wireless/mediatek/*.dat`，改参数要重启

* **避开 "精简 / 加速" 固件**：netfilter 模块常被裁掉，UA3F 必崩

* **避开 21.02 及更老分支**：无 nftables，软件源普遍 404

* **内存：最少 128 MB，推荐 256 MB 及以上**：UA3F 二进制 15MB，全量模块＋1100 并发连接实测占用 88–98 MB；128 MB 勉强能跑（余量只剩几 MB，长时间运行风险高），96 MB 会 OOM

## 何时使用



* 用户想让路由器 / 软路由自动登录校园网

* 认证成功后路由器断网、或校园网被 "多设备检测" 限制

* 每天 00:00 左右掉线一次，怀疑脚本坏了（见第 3 步：正常现象，会自动重登）

* 内网设备（手机 / 电脑）能打开 `1.1.1.1:8888` 门户页，担心被别人的账号 "抢认证"（第 3 步末）

* UA3F 装不上 / 一启动就崩 / 反复重启

* 5G WiFi 能搜到但手机连不上超时

* 无线校园网速度低到无法使用

* 某个站点 / 服务时通时不通，换一个 IP 就能通（疑似 IP 级封锁，见选做 D）

## 环境假设（先核实，不要假设）



```
cat /etc/openwrt_release          # ImmortalWrt 21.02-SNAPSHOT / aarch64_cortex-a53
opkg print-architecture           # aarch64_cortex-a53
cat /etc/board.json               # 找 '"wan"' → device 字段（本机 eth0.2）
swconfig dev switch0 show | grep -A2 '^Port 0:'
```

若 `opkg update` 失败（大概率，官方已删 21.02-SNAPSHOT 源），**不要重试**：所有包走本地 sideload。

若检查没问题，向用户索要路由器地址，root 账户密码；同时让用户想好 WIFI 名字与密码，并检查这两个密码是否大于 6 位且大于两种字符，若不满足，则提醒用户使用 skill 配套 local-toolbox.html 进行生成

## 第 1 步：确认门户参数（不要抄，要抓）

未认证时触发一次跳转，拿 302 的 Location：



```
# 确保默认路由暂时走校园口，或给探测 IP 加一条指向校园网关的 host 路由
ip route replace <探测IP>/32 via <校园网关> dev eth0.2
curl -s -D - -o /dev/null -H 'Host: connect.rom.miui.com' http://<探测IP>/
```

期望看到：



```
Location: http://1.1.1.1:8888/webauth.do?wlanacip=1.1.1.1&wlanacname=hhxy&wlanuserip=<IP>&mac=<MAC>&vlan=<VLAN>&url=...
```



* `wlanacname` 必须是 `hhxy`（缺了会返回 "未知网关"）

* `vlan` 与楼栋有关（四位数字，每栋不同，本文不写具体值），换楼要重抓

* 门户是 [Dr.COM](https://Dr.COM)**&#x20;城市热点 BOSS**，`/eportal/portal/login` 一定 404

## 第 2 步：判断认证状态（唯一可信判据）



```
curl -s -o /dev/null -w '%{http_code}\n' http://connect.rom.miui.com/generate_204
# 204 = 已认证可上网；302 = 被门户劫持（需认证）；000/timeout = 链路不通
```

**永远不要用&#x20;**`ping 1.1.1.1`**&#x20;判断**—— 那是公网 DNS，通不通与门户无关，会误判。

### [connect.rom.miui.com](https://connect.rom.miui.com)是什么？

小米 MIUI 的联网检测端点（Android 的 captive portal 检测机制），`Server: MiFE`。设计上**只回状态码、不回内容**：真通给 `204 No Content`，被强制门户拦截时给 `302`。根路径 `/` 是 404，它没有可浏览的页面。

选它当判据的理由：204/302/000 正好对应 "通 / 被劫持 / 断"，而 `ping` 给不了 HTTP 层信息；国内可达（解析到 `111.13.x.x` 移动 IDC），不像 Google 的 `connectivitycheck.gstatic.com` 那样时好时坏。

局限：**它是明文 HTTP**，链路上的中间盒（校园 AC 就是）理论上能伪造 204。所以它只回答 "现在能不能上网"，回答不了 "TLS 层能不能到某个站点"—— 后者归 `edge-dns` 那套 `--resolve + HTTPS` 探针管，两者不能互相替代。

### 主备 + 统一配置（别让它变成单点）

这个端点挂了会连带出问题：所有脚本都会把 "探针坏了" 当成 "网断了"——`campus-guard` 会记 3 次 strike 并标 DEGRADED，`campus-drcom` 会去重登录。所以探测改成**主备顺序短路**，地址统一收在 UCI：



```
# 唯一来源。四个脚本（campus-guard / campus-drcom / wb-blackbox / diag-log）都读这里
uci set wan-probe.main.check_url='http://connect.rom.miui.com/generate_204'
uci set wan-probe.main.check_url_fallback='http://connectivitycheck.platform.hicloud.com/generate_204'
uci commit wan-probe
/etc/init.d/campus-guard restart    # 长驻脚本启动时只读一次
```

判定顺序（`wan_probe_run_fallback`）：



| 主地址返回            | 动作                                      |
| ---------------- | --------------------------------------- |
| `204`            | 通，**不再探备地址**                            |
| `302` / `200`    | 被门户劫持，**不再探备地址**（门户劫持所有 HTTP，多探一次没有新信息） |
| 其它（000/404/503…） | 这个端点自己有问题 → 探备地址，用备地址的结论                |

任意一个给出结论就算有结论，两个都没结论才算不通。缓存按**主地址**记键，读方拿到的就是这次综合结论。

实测（把主地址指到黑洞 `127.0.0.1:9`）：缓存仍写 `url=127.0.0.1:9 code=204`，`campus-guard` 一条 strike 都没记 —— 说明备地址真的顶上了。

> 建配置前必须 
>
> `touch /etc/config/wan-probe`
>
> 。这版 uci 对 "set 一个还不存在的配置" 会报 
>
> `Entry not found`
>
>  而不是自动建文件（
>
> `campus-drcom`
>
>  那边也是同样的写法，别以为 
>
> `uci set`
>
>  能凭空造文件）。
> 旧的 
>
> `campus-drcom.main.check_url`
>
>  已废弃：两个来源并存时，一旦值不一致，缓存键就对不上，四个脚本的共享会静默失效。

## 第 3 步：装认证保活



```
mkdir -p /usr/libexec
cp scripts/wan-probe.sh scripts/urandom.sh scripts/net-state.sh scripts/lan-gate.sh /usr/libexec/ || exit 1
chmod 755 /usr/libexec/wan-probe.sh /usr/libexec/urandom.sh /usr/libexec/net-state.sh /usr/libexec/lan-gate.sh || exit 1
# 手动部署时先完成第 6.5 步的阻断规则，再启动认证、接入校园口或变更默认路由。
cp scripts/campus-drcom.sh /usr/libexec/campus-drcom.sh
cp scripts/campus-drcom.init /etc/init.d/campus-drcom
chmod 755 /usr/libexec/campus-drcom.sh /etc/init.d/campus-drcom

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
uci commit campus-drcom

/etc/init.d/campus-drcom enable && /etc/init.d/campus-drcom start
logread | grep campus-drcom        # 期望 "authenticated OK (probe 204)"
```

脚本行为：GET 拿 JSESSIONID → POST `userId/passwd/wlanuserip/wlanacname/wlanacip/mac/vlan/pageid/url` → 用 204 判定；失败指数退避至 600s，连续失败 8 次后拉长到 1800s；**每轮重读 UCI**，所以用户改密码无需重启服务。

**登录必须互斥（**`/tmp/campus-drcom.lock`**）。** 有两个入口会去登录：常驻 `run` 循环（60s）和 `campus-guard` 在链路恢复时拉起的 `once`。它们互不知情，短时间内对同一账号重复提交，门户会回 503 或直接风控 —— 表现就是 "登录返回 200 但不放行"，然后进入 1800s 退避，**断网时间被自己拉长**。现在用一把目录锁钉死 "同一时刻只有一个登录者"：



* 拿不到锁 → 记一行 `login skipped: another login is in progress`，**不计失败、不动退避**（那不是登录失败，是没轮到）；

* 锁超过 180s 视为持有者已死（登录最长路径约 40s），自动 `rmdir` 后重取，不会因为一次 OOM 永久卡住；

* `once` 拿不到锁直接 `exit 0`，让 guard 下一轮再说。

顺带把**空会话号**这条路堵了：`sid` 为空时以前会拼出 `webauth.do;JSESSIONID-BOSS-0=?qs`（带着空的会话号去登录，门户回 200 但不放行，日志里只剩 `http=200`，最难查）。现在拿不到会话号就改走不带 `;JSESSIONID` 后缀的入口，并显式记一条 `WARN: no JSESSIONID`。

**不定期 00:00 全校统一踢下线**：门户清掉所有在线会话。表现是 `generate_204` 由 204 变 302、日志出现 `still blocked after login`、`campus-guard` 可能短暂标 `degraded`。**这是正常现象，不要排障、不要重启服务**——`campus-drcom` 下一轮（≤60s）自动重登，通常只断十几秒。向用户解释一句即可，别去动 `ua3f`/`network`。若学校属于 "认证成功但外网不通" 的隐蔽宵禁型，看门狗会标 `curfew`（见第 4 步），那同样不是故障。

**只有确认 "整夜都登不上" 才开夜间静默**（只是零点踢下线的话，见上一条，别开）：



```
uci set campus-drcom.main.quiet_start='0000'
uci set campus-drcom.main.quiet_end='0700'
uci commit campus-drcom
```

该时段只探测（约每 5 分钟一次）、不登录；07:00 后第一轮自动恢复认证。留空即关闭。

**代价必须跟用户讲清楚**：如果学校其实只是零点踢下线、夜里网络可用，开了静默会让人**整夜掉线**，用户会以为是脚本坏了。先观察一晚再决定。

**顺手堵住 "内网设备抢认证"**（推荐）：内网设备只要能打开 `1.1.1.1:8888` 的登录页，就能在上面用别的账号再登录一次。门户按 **IP+MAC** 绑定，而网关只看得见路由器的 IP/MAC—— 这一下等于把会话从路由器身上抢走（或被门户判成 503 / 风控）。两条配合才拦得住：filter 里一条 REJECT + 一个 include 让门户流量在 UA3F 之前旁路；认证脚本走的 OUTPUT 和 `1.1.1.1` 的 53/443（Cloudflare DNS/DoH）都不动：



```
uci set firewall.block_portal_lan=rule
uci set firewall.block_portal_lan.name='block-portal-from-lan'
uci set firewall.block_portal_lan.src='lan'
uci set firewall.block_portal_lan.dest='wan'
uci set firewall.block_portal_lan.proto='tcp'
uci set firewall.block_portal_lan.dest_ip='1.1.1.1'
uci set firewall.block_portal_lan.dest_port='8888'
uci set firewall.block_portal_lan.target='REJECT'
uci set firewall.block_portal_lan.enabled='1'

# ★ 必须：UA3F 在 mangle PREROUTING 把全部 TCP 转去 :1080，包到不了 FORWARD
cp scripts/portal-block.dsh /etc/portal-block.dsh && chmod 755 /etc/portal-block.dsh
uci set firewall.portal_block=include
uci set firewall.portal_block.type='script'
uci set firewall.portal_block.path='/etc/portal-block.dsh'
uci set firewall.portal_block.reload='1'
uci commit firewall && /etc/init.d/firewall reload
```

在闸门已开时验证门户屏蔽。路由器访问门户仍能收到 200 或 302，内网设备访问同一地址应被拒绝。检查 `iptables -t mangle -S PREROUTING` 时，门户端口的 `RETURN` 应排在透明代理入口之前。面板的 HTTP 引导规则可以排在它前面。未认证时，客户端访问门户端口会被直接丢弃，可能等到超时。

关掉：`uci set firewall.block_portal_lan.enabled='0'; uci commit firewall; /etc/init.d/firewall reload`（会把 mangle 旁路一起撤掉）。彻底撤销：删 `firewall.block_portal_lan` 与 `firewall.portal_block` 两段、`rm /etc/portal-block.dsh`、删掉 `mangle PREROUTING` 里那条 8888 RETURN，再重载防火墙。

注意三点：只影响经路由器 NAT 的流量，选做 B 的透明 AP（二层桥）客户端不受影响；AC 地址 / 端口换了要同步 `dest_ip`/`dest_port`（`campus-drcom.main.acip` 一起改）；没有 UA3F 的机器上 include 仍然无害（RETURN 之后照常 REJECT）。

## 第 4 步：单出口看门狗（顺序强制）

使用 `scripts/install.sh` 时，新建接口默认设置 `defaultroute=0`，已有接口保留原配置。传入 `--switch` 才会试切并验证出口。以下为手动部署示例，请按实际设备调整接口名，已有桥接配置时保留原设备。



```
cp scripts/campus-guard.sh /usr/libexec/campus-guard.sh
cp scripts/campus-guard.init /etc/init.d/campus-guard
chmod 755 /usr/libexec/campus-guard.sh /etc/init.d/campus-guard
/etc/init.d/campus-guard enable && /etc/init.d/campus-guard start   # ★ 先看门狗

uci set network.campus=interface
uci set network.campus.proto='dhcp'
uci set network.campus.device='eth0.2'
uci set network.campus.defaultroute='1'    # 允许 campus 接收默认路由
uci set network.campus.metric='0'          # 唯一默认出口
uci commit network
uci add_list firewall.@zone[1].network='campus'; uci commit firewall
/etc/init.d/network reload

ip route show default                        # 只有 campus 一条
curl -s -o /dev/null -w '%{http_code}\n' https://www.baidu.com   # 200
```

**红线：没有看门狗之前，绝对不要把 campus 设成唯一默认出口。** 曾因此全网断，只能断电重启。

**单出口模型（2026-12 定稿）**：手机热点不再做备用出口。原因是一份实机审计暴露出来的：



* 备用出口 `apcli0` 长期 `Not-Associated`（没人连、热点随时关），`diag` 日志里 `wan=down` 是常态；

* 而旧版看门狗在 "连续 3 次探测失败" 时会 `ip route del` 掉校园默认路由，赌 "metric 20 的热点接管"。备用出口不在时，这一刀删掉的就是**唯一的默认路由**—— 不是接管，是全网断，而且要等 `campus-guard` 下一轮探测恢复（≥30 秒）才能自己爬回来；

* 换句话说，那个 "双出口" 从来没真正双过，只是给断网多准备了一条路径。

看门狗不改路由。它负责更新认证许可，另写缓存、心跳和故障标记。**本轮未确认在线就撤销许可**，无需等到第 3 次失败。只有本轮绑定校园口并返回 `204` 才能续期。



| 探测结果             | 看门狗动作                                                                                                |
| ---------------- | ---------------------------------------------------------------------------------------------------- |
| `204`            | `dead=0`；若之前有标记就清掉并记 `RECOVERED`                                                                     |
| `302` / `200`    | `dead=0`（线路通、只是被门户劫持）；从 `degraded` 回来时顺便催一次登录；从 `curfew` 回来时先看保留期（见下）                                |
| 其它（000/404/503…） | `dead+1`；前 3 次记 `strike n/3`；第 3 次起定性：外网**毫无响应**（`000`）且门户仍应答 → 写 `curfew`，否则写 `degraded`；之后保持沉默继续探测 |

`/tmp/campus-guard.state` 只剩 "标记" 作用：`diag-log` 的 `st=` 字段、`wb-blackbox` 的 `degraded-enter` 快照、`net-state.sh` 的状态词都读它。**看到&#x20;**`st=degraded`**&#x20;表示校园口真的不通了，脚本不会去动路由，也不会假装修好了。**

`curfew`**（隐蔽宵禁，2026-12-22 新增）**：有些学校在特定时段只放行认证服务器 —— 登录照常成功，外网全断，会话还会被周期性踢掉。这时探测码是 `000`，和 "校园口断了" 一模一样，区别只在**门户还应答**。所以第 3 次失败起，看门狗会按限频（默认 60 秒）发一次门户 HTTP 请求来定性：



* 门户有应答 → 写 `curfew`：能认证但外网不通。**不催登录**（催了也白催，还会白刷门户）；标记在 `302`（会话被踢）上保留一段时间（默认 30 分钟，按 uptime 算、有新证据就续期），外网恢复（`204`）才清。

* 门户也没响应 → 写 `degraded`，和以前一样。

* `404` / `503` 这类 "端点自己答了话" 的结果一律算 `degraded`：外网其实是通的，是探针坏了，不能说成学校的策略。

它只是**状态码**，不改登录节奏：认证脚本照旧按自己的退避重试。要不要在夜里彻底静默，仍按上面 "只有确认整夜都登不上才开夜间静默" 那条自己决定。

真断了怎么办：查物理链路和 DHCP 租约（`ip -4 addr show br-campus`、`ip route show default`），链路回来后 netifd 自己会把默认路由放回去，脚本下一轮就记 `RECOVERED`。**不要**手工 `ip route add default` 硬顶 —— 那是临时遮住症状。

**四个守护脚本共用一次探测**（`scripts/wan-probe.sh`）。`campus-guard`(12–28s 随机)、`diag-log`(30±10s 随机)、`wb-blackbox`(60s)、`campus-drcom`(60s) 原本各探一次同一个 `generate_204`，合计 420 次 / 小时，而结果本来就该是同一个。现在把 "探" 和 "用" 拆开：



| 角色 | 谁                                       | 调用                              | 行为                                      |
| -- | --------------------------------------- | ------------------------------- | --------------------------------------- |
| 写方 | `campus-guard`                          | `wan_probe_run_fallback URLS 6` | **每轮真探**（主备顺序）并写 `/tmp/wan-probe.cache` |
| 读方 | `diag-log`、`wb-blackbox`、`campus-drcom` | `wan_probe_shared URLS 6 25`    | 缓存 ≤25s 直接复用，过期才自己探                     |



* 参数是**地址列表**不是单个 URL：`urls=$(wan_probe_urls)`，值形如 `"主 备"`（见第 2 步）

* 缓存按**主地址**比对，不同主地址不共享（避免把 A 的结果当 B 的）

* 写方挂了 → 缓存过期 → 读方自动回落到自己探，**不会静默失效**

* 实测：缓存时间戳在 **12–28 s 之间不规则跳动**（只有 guard 在写），三个读方都不再发请求

* `campus-drcom`**&#x20;只让 "周期检查" 共享**。两处必须真探，吃缓存会答错题：


  * `login()` 里那句 `p=$(probe)`：问的是 "我刚提交的登录生效了吗"，缓存里是上一轮的 302

  * `campus-drcom.sh once`：一次性判定，没有 "上一轮" 可复用

  * 其余场景和 guard 探的是同一个 URL、同一条默认路由，一轮之内的结果就是同一件事

* 判定共享是否真生效：看缓存时间戳的步进是否都落在 guard 的随机区间里（12–28 s）。**出现 5–10 s 的密集段**说明 guard 正在连续失败重试；步进变成固定 20/40/60 的整齐交替，则说明某个读方也在写

**"有网 / 没网" 的判定收在一个文件里**（`scripts/net-state.sh`，2026-12-13 新增）。上面统一了 "探一次"，但 "码 → 结论" 原先还是各写各的，历史上真出过两次事故：`netguard` 把 302 当断网去回滚拓扑、看门狗把 "探针坏了" 当 "网断了" 摘路由。现在把结论也收成一处，五个状态：



| 状态        | 触发                                     | 含义             | 谁能拿它做判断       |
| --------- | -------------------------------------- | -------------- | ------------- |
| `online`  | `204`                                  | 线路通、已认证        | 任何 "必须出网" 的事  |
| `captive` | `302` / `200`                          | 线路通、被门户劫持      | **不能**出网，要催登录 |
| `curfew`  | guard 已标 `curfew`（门户可达、外网无响应）          | 能认证但外网不通（隐蔽宵禁） | **不能**出网，重登无用 |
| `offline` | `000`/ 超时 / 无默认路由 /guard 已标 `degraded` | 真不通            | 只能报障          |
| `unknown` | 探测库缺失、无探测地址                            | 判不了            | **什么推断都不要做**  |



```
/usr/libexec/net-state.sh -g        # online / captive / curfew / offline / unknown（退 0/2/4/1/3）
/usr/libexec/net-state.sh -j        # {"state":"online","code":"204","age":"3","source":"cache"}
```



```
. /usr/libexec/net-state.sh
net_state                                # 刷新；之后读 $NET_STATE / $NET_CODE / $NET_SOURCE
net_is_online && do_it                   # 只认 online
net_wait online 120 || echo "还没网"      # 等，超时 124
```



* **不要自己&#x20;**`curl generate_204`：多一个探测器就多一份 "探针坏了"，而且会和 `campus-guard` 的结论打架 —— 打架时没法判断谁对。

* 判据顺序是 "先便宜后贵"：无默认路由直接判 → 缓存 ≤40s 直接用 → 过期才自己探（原子写回缓存）。

* `unknown` 不触发任何动作。它持续出现说明 UCI 探测地址或 `wan-probe.sh` 坏了，要单独修，别让下游各自兜底。

* 完整契约（五态理由、变量表、新增模块写法、已知边界）见 `reference/net-state.md`。

* **节拍为什么要随机**、以及一台真实小米设备实测下来 "根本不做周期探测" 的证据，见 `reference/probe-cadence.md`。

* 已接入的模块：`edge-dns.sh`（非 `online` 直接跳过本轮，状态标 `offline`，面板保持显示「无网」）。

装完这一套后，路由器上 "持续对外探测" 的进程就是下面这些（排查异常流量时按这张表对）：



| 进程                | 间隔                                   | 目标                                                | 用途            |
| ----------------- | ------------------------------------ | ------------------------------------------------- | ------------- |
| `campus-guard.sh` | 12–28s 真随机（失败 5–10s，degraded 20–40s） | `generate_204`（主备顺序，主挂才探备）；外网无响应时每 60s 一次门户可达性    | 出口看门狗（**写方**） |
| `diag-log.sh`     | 30±10s 真随机                           | 复用缓存 + `nslookup www.baidu.com 223.5.5.5`         | 诊断日志（可选）      |
| `campus-drcom.sh` | 60s（失败退避至 1800s）                     | 复用缓存（登录后确认、`once` 才真探）                            | 认证保活          |
| `wb-blackbox.sh`  | 60s                                  | 复用缓存                                              | 故障取证触发        |
| `edge-dns.sh`     | cron 1min / 每域名自适应 60–300s（夜间静默默认关）  | 各域名 `https://<host>/robots.txt`（HEAD）；**无网时 0 次** | DNS 钉住        |
| `ntpd`            | 64s→1024s 退避                         | 腾讯 / 阿里 / 国家授时 NTP                                | 时钟            |

合计约 540 次 / 小时（guard 180 + diag 120 + edge-dns 各域名每 1–5 分钟一轮 + ntpd 15）；**断网期间 edge-dns 这一档归零**。外网无响应期间，看门狗每 60 秒多一次门户可达性请求（最多 60 次 / 小时），恢复后归零。

`net-state.sh` 自身不发周期性请求：缓存 ≤40s 直接用，只有写方卡死时才会补一次（≤1 次 / 轮）。

> **已删除：校园口独立探测（**
>
> `p_cam`
>
> **&#x20;/&#x20;**
>
> `/tmp/campus-probe.ip`
>
> **&#x20;/&#x20;**
>
> `wan_probe_campus`
>
> **）。**
> 那套东西存在的唯一理由是 " 回退态下默认路由不在校园口，必须把探测 IP 钉成 
>
> `/32`
>
>  才能从校园口发出去 "。
> 单出口模型下默认路由一直在校园口，这条探测和 
>
> `p_def`
>
>  走的是同一条路径、同一个 URL，
> 只是把同一件事多探了 120 次 / 小时。
>
> `wan_probe_pin`
>
>  / 
>
> `wan_probe_resolve`
>
>  / 
>
> `WAN_PROBE_IP_CACHE`
> 一并移除。
>
> **如果以后重新引入第二出口，需要从 git 历史取回这一节**
>
> （它解决的问题很真实：
> 写死 IP 兜底会变成静默单点，因为 "地址过期" 和 "校园口真断" 在 
>
> `case`
>
>  里长得一样）。

**探针自己会不会挂？** 会。而且要分四种，应对完全不同：



| 故障形态                                         | 谁负责                 | 恢复时间         | 不修的后果                                    |
| -------------------------------------------- | ------------------- | ------------ | ---------------------------------------- |
| 进程**退出**                                     | procd `respawn`     | 秒级           | 崩溃后没人管                                   |
| 崩溃**够多次**后 procd 放手                          | `probe-watchdog.sh` | ≤5 分钟        | 服务永久躺着，网络 "看着正常" 直到下次断网                  |
| 进程还在但**循环卡死**                                | `probe-watchdog.sh` | ≤5 分钟        | 门户一踢人就没救，且日志里毫无异常                        |
| **探测端点本身挂了**（`connect.rom.miui.com` 404/503） | 主备顺序探测              | ≤28s（下一轮就切备） | 探针坏被判成 "断网"：记假 strike、keeper 反复重登录白刷门户风控 |

最后一条最阴：进程全活着、日志全正常，但判断依据本身失效了。**进程健康不等于判据健康**—— 这也是为什么探测地址必须有备选，且地址要能从 UCI 改（见第 2 步）。

`respawn 3600 5 5` 里的 `retry 5` 是**故意留的刹车**：一个 `while :` 循环真崩了会立刻反复崩，改成 `retry 0` 就变成每秒一次无限重启，烧 CPU 刷日志。所以 procd 负责止血，看门狗负责兜底：



```
cp scripts/probe-watchdog.sh /usr/libexec/probe-watchdog.sh
cp scripts/probe-watchdog.init /etc/init.d/probe-watchdog
chmod 755 /usr/libexec/probe-watchdog.sh /etc/init.d/probe-watchdog
( crontab -l 2>/dev/null | grep -v 'probe-watchdog\.sh'
  echo '*/5 * * * * /usr/libexec/probe-watchdog.sh' ) | crontab -
/etc/init.d/probe-watchdog enable          # 开机 75s 补一轮（cron 要等开机后 0–5 分钟）
sh /usr/libexec/probe-watchdog.sh --check   # 只读检查；-v 会实际执行恢复
```

判据是**心跳**不是 "进程在不在"—— 每个长驻探针每轮无条件刷新 `/tmp/<名字>.hb`（epoch 秒），`diag` 日志里 `pcage=` 就是共享缓存的年龄，用来从读方视角看写方还活着没：



* `pcage` ≤25 → 复用了缓存，写方正常

* `pcage` 明显更大 → 这行是自己探的，写方可能卡住了

默认检查 `campus-guard`（180s）、`diag-log`（180s）、`wb-blackbox`（420s）、`campus-drcom`（120s）、`disguise-gate`（180s）和 `monitor`（60s）。面板复用 `/tmp/monitor.json` 的 `up` 字段。自定义 `/etc/probe-watchdog.conf` 会替换默认列表，每行写 `服务名 心跳文件 最大年龄秒`。



* 依赖 `jsonfilter` 读取 procd 的主实例。已注册的 `jump` 实例单独检查，异常时仅请求 `reload` 并复核它的运行状态。

* 跳过未启用的服务、UCI 禁用的 `campus-drcom` 和有停用标记的面板。连续 3 轮没有有效心跳才尝试恢复仍在运行的进程。

* 看门狗用系统运行时间计算同一心跳的年龄，不改写进程心跳。恢复命令成功且 procd 确认目标实例运行后才计入 10 分钟冷却。命令失败或未确认运行时，下轮重试。

> `campus-drcom`
>
>  是 2026-12 补进来的：它才是真正维持上网的进程，此前既没心跳也不在名单里 —— 它卡死时 procd 看不见（进程还在）、看门狗也看不见，表现是 "一切正常，直到门户踢人，然后整夜断网"。它退避最长 1800s，所以
>
> **不能直接&#x20;**
>
> `sleep`
>
> （心跳会一直过期，被 10 分钟节流反复误杀），脚本里改用 
>
> `nap`
>
>  分片睡眠，每 30s 刷一次心跳 —— 心跳表达的是 "循环还在推进"，而不是 "循环刚好走完一轮"。

**看门狗只解决 "现在能不能上网"，不解决 "昨晚为什么断"。** 装个黑匣子：



```
cp scripts/wb-blackbox.sh /usr/libexec/wb-blackbox.sh
cp scripts/wb-blackbox.init /etc/init.d/wb-blackbox
chmod 755 /usr/libexec/wb-blackbox.sh /etc/init.d/wb-blackbox
/etc/init.d/wb-blackbox enable && /etc/init.d/wb-blackbox start
```

只读取证：平时不写盘，出错时抓 `meta/syslog.tail(3000行)/net/fw/ubus/proc/dmesg/auth` 到 `/overlay/wb-blackbox/last`（覆盖式）。有 ≥100G 分区时再 `tar + xz|zstd|gzip` 追加到该盘，历史不删，超该盘 2% 才删最旧。`report` / `snap` / `disk` / `clear` 四个子命令。

**抓现场冷却必须是全局的（**`SNAP_COOLDOWN`**&#x20;600s），不能按原因分别算。** 抖动时 `probe-000` 和 `route-shift-xxx` 会交替出现，两条原因不同 → 按原因冷却等于没有冷却 → 每 60 秒往闪存写一份 840KB 的现场，半小时就是 25MB 闪存写入。

**归档必须落在 "你电脑上真看得见" 的那个目录里。** 三件事一起做，缺一个就会出现 "脚本说归档成功、你翻遍硬盘找不到"：



1. `ARCHIVE_BASE`**&#x20;指到共享根下的子目录**，而不是挂载点本身。例：硬盘挂在 `/mnt/disk`，但电脑上浏览的是共享里的 `disk` 文件夹 → 写 `/etc/wb-blackbox.conf`：`ARCHIVE_BASE=/mnt/disk/share`（现场就是这个情形，写成 `/mnt/disk` 会落在共享根，PC 侧看不到）。验证方式不是猜，是 `sh /usr/libexec/wb-blackbox.sh disk` 看它到底往哪写，再去 PC 上对一遍。

2. **盘没挂上时必须拒绝写。** 路径不存在时 `mkdir -p` 会在 overlay 上建出一个同名目录，归档 "成功" 但写进了 943MB 的闪存。判据用 `df -P` 的挂载点：`[ "$(df -P "$ARCHIVE_BASE"|awk 'NR==2{print $6}')" = "$(df -P /|awk 'NR==2{print $6}')" ]` 就说明退化了，本次不归档并记一条日志。（**别用&#x20;**`stat -c %d`**&#x20;比设备号**—— 这台设备的 busybox 根本没有 `stat`。）

3. **查看归档目录中的&#x20;**`latest.txt`。它记录最近一次成功归档的文件名、大小、现场摘要和解包命令。归档时 `/tmp` 需能容纳一份未压缩的 tar，并需有 `mktemp`、`sha256sum` 和相应的解压工具。脚本回读压缩包，比对解压前后两份 tar 的 SHA-256，读取包内 `meta.txt`，发布归档和摘要后才记录 `ARCHIVED`。若只更新摘要失败，已校验的归档仍在，旧摘要保留，日志中会写明新文件名。

**暖机判据要用 "系统运行时长"，不是 "本进程启动时长"。** `WARMUP=180` 本意是躲开开机时 DHCP 没完成的误报，但如果写成 `now - boot_ts`，出故障时有人（看门狗或你自己）把黑匣子重启一次，它就重新数 180 秒 —— 正好把眼前这次事故挡在门外。2026-12-12 实测踩到：20:23 重启，20:24–20:30 那次掉认证全程落在它自己的暖机期里，一份现场都没抓到。改成 `[ "$(cut -d. -f1 /proc/uptime)" -ge "$WARMUP" ]` 即可，系统早就跑够了就直接判。

**配额清理不能有无界&#x20;**`while`**。** 删最旧归档那段以前是 `while [used -gt quota]` + 静默 `rm -f`：`rm` 一旦失败（只读挂载、文件被占、盘掉线），`used` 不变、`old` 还是同一个文件，就是真正的死循环；而看门狗 420s 后重启它，重启后照样卡。现在每轮都检查 "有没有真的变小"，不再变小就退出，另加 200 次硬上限。

包里的 `auth/` 是**认证失败现场**：`campus-drcom` 每次登录都把门户应答写到 `/tmp/campus-drcom.last`，而 `/tmp` 是 tmpfs、下一次登录（哪怕几小时后的成功登录）就覆盖 —— 结果只剩日志里一句 `http=200 probe=000`，永远看不到 AC 到底回了什么。所以认证没成功时它会另存 `body`（门户原始页面）+ `hdr`（`Location`/`Set-Cookie` 往往才是真正的裁决）+ `meta` 到 `/overlay/wb-blackbox/auth/`，只留最近 5 份，由黑匣子一起打包。**排查 "登录成功但不放行" 时先看&#x20;**`auth/*.hdr`**&#x20;的&#x20;**`Location`**。**

**必看：归档目录可能不在你能看到的地方。** 电脑上 "挂载路由器盘" 通常是 SSHFS/SMB 挂**盘里的某个子目录**，不是磁盘根。实例：Windows `Z:` = `\\sshfs\user@192.168.1.1`，实际根是 `/mnt/disk/share`，而脚本默认往 `/mnt/disk/wb-blackbox` 写 —— 比挂载点高一层，用户在 Z 盘里永远看不到日志，还会误判成 "没装 / 没生效"。

先确认挂载点对的是哪一层 —— 拿一个你 Z 盘上能看到的文件名，到路由器上找它：



```
find /mnt -maxdepth 3 -name 'sample-file.7z' 2>/dev/null
# 输出 /mnt/disk/share/sample-file.7z
# → 挂载根就是 /mnt/disk/share，ARCHIVE_BASE 填这个目录
```

然后用 `/etc/wb-blackbox.conf` 指过去（只有一行，优先于自动探测）：



```
echo 'ARCHIVE_BASE=/mnt/disk/share' > /etc/wb-blackbox.conf
sh /usr/libexec/wb-blackbox.sh disk      # 确认输出就是挂载点
sh /usr/libexec/wb-blackbox.sh snap test # 抓一次，在电脑上应立刻看到 .tar.gz
```

同类坑：`/overlay` 是 overlayfs 的 upper 目录，SSHFS 下 `/overlay/wb-blackbox` 和合并视图里的 `/wb-blackbox` 是同一份，别以为存了两处。

## 第 5 步：UA3F（多设备共享必需）

已知约束：本机内核 `# CONFIG_NETFILTER_XT_TARGET_NFQUEUE is not set`；官方 ipk 外层是 gzip，opkg 不认；依赖 `iptables-mod-nfqueue` 装不上。



```
# 1) 重打包成普通 tar（内部 debian-binary/control.tar.gz/data.tar.gz 字节不变）
# 2) 去掉 control 里的 iptables-mod-nfqueue 依赖
opkg install --force-depends /tmp/ua3f_repacked.ipk

uci set ua3f.enabled.enabled='1'
uci set ua3f.main.server_mode='TPROXY'
uci set ua3f.main.port='1080'
uci set ua3f.main.desync_reorder='0'
uci delete ua3f.main.desync_inject
uci set ua3f.main.l3_rewrite_ttl='1'
uci set ua3f.main.l3_rewrite_ttl_value='64'
uci set ua3f.main.l3_rewrite_tcpts='0'     # ★ 设 1 必然 crash loop（NFQUEUE）
uci commit ua3f && /etc/init.d/ua3f restart
```

验证：`logread | grep "Rewrite User-Agent"`；`iptables -t mangle -S UA3F | tail` 应见 TPROXY → :1080。

UA3F 停止时会自己清规则（29 条），不会留下指向死端口的断网隐患。

对于 UA，不推荐填成 FFF，建议用户去 skill 配套 local-toolbox.html 脚本或 [https://useragent.buyaocha.com/](https://useragent.buyaocha.com/) 查询自己的真实 UA，再填写。

**日志级别要设成&#x20;**`ERROR`**，不要用&#x20;**`WARN`**（2026-12 实测教训）。** UA3F 在 `WARN` 下会把**每一条**连接失败都写一行（`msg=base.Connect ... dial tcp x.x.x.x:443: connect: connection timed out`）。校园网侧本来就有一堆目标不可达，实测 27.5 小时积累了 **2.8 万行**，占 logd 8MB 环形缓冲的 **77.7%**—— 缓冲只够留 27.5 小时，真正要看的那一行（登录失败、`DEGRADED`、`RECOVERED`）半小时内就被冲掉，黑匣子抓的 `syslog.tail(3000 行)` 里同样是 78% 噪声。



```
uci set ua3f.main.log_level='ERROR'
uci commit ua3f && /etc/init.d/ua3f restart     # 需要重启 UA3F，会断几秒 TCP
```

验证：\`logread | grep -c 'ua3f

$$'` åºå¨ä¸å°æ¶ååºæ¬ä¸åå¢é¿ï¼`logread | tail -5` ä»æ¯æ­£å¸¸ä¸å¡æ¥å¿ã
 **éå¯ UA3F ä¼è¿å¸¦æè®¤è¯ââè¿ä¸æ¯"æ­å ç§"é£ä¹ç®åï¼2026-12-12 å®æµï¼ã** éæä»£çä¸éå¯ï¼LAN ä¾§ææé¿è¿æ¥è¢«éç½®ï¼AC é£è¾¹çèµ·æ¥å°±æ¯å®¢æ·ç«¯èµ°äºï¼ä¼è¯è¢«æ¸æï¼äºæ¯ `generate_204` ä» 204 å 302ï¼éè¦éæ°ç»å½ãèéæ°ç»å½åå¸¸å¸¸æä¸é¨æ·çé¢çéå¶ï¼
 ```
20:26:24 login attempt: user=*** http=200     \# http=200 ä¹ä¸ä»£è¡¨æ¾è¡
20:26:27 still blocked after login (probe 302)
20:26:27 next retry in 240s (consecutive failures: 2)   \# éé¿ææéæå° 4 åé
20:30:27 login attempt: user=*** http=200
20:30:30 authenticated OK (probe 204) ```

æä»¥æ¹ `log_level` è¿ç±»å¿é¡»éå¯ ua3f çåæ°æ¶ï¼
 1. ææ²¡äººå¨ç¨ç½çæ¶åï¼`logread | grep diag | tail -1` ç `ct=` è¿æ¥æ°ï¼å ç¾ä»¥ä¸å°±æ¯æäººå¨ç¨ï¼ï¼ 2. éå¯å**ç«å»**è¡¥ä¸æ¬¡ç»å½ï¼å«ç­å¾ªç¯èªå·±è½¬ï¼`/usr/libexec/campus-drcom.sh once`ï¼ 3. 30 ç§ååçä¸æ¬¡ `curl -s -o /dev/null -w '%{http_code}' http://connect.rom.miui.com/generate_204`ï¼ä¸æ¯ 204 å°±å `once` ä¸æ¬¡ï¼ 4. ä¸¤æ¬¡é½æ¯ `http=200 + probe 302` å°±åæï¼ç­é¨æ·çé¢ççªå£è¿å»ï¼å åéï¼ï¼å«åæå¨æââè¶æè¶ä¹ã
 **ç»è®ºï¼è½ä¸æ¹ ua3f åæ°å°±å«æ¹ã** æ¥å¿åªå£°çä»£ä»·æ¯"çä¸å°æé"ï¼éå¯ ua3f çä»£ä»·æ¯"äº²æå¶é ä¸æ¬¡æé"ã

\## ç¬¬ 6 æ­¥ï¼åæ£æµæ¶å°¾
 ```sh
echo 'net.ipv4.tcp_timestamps = 0' >> /etc/sysctl.conf   \# UA3F ç»ç»å¨é¨ TCPï¼åºç«å³æ  TS
sysctl -w net.ipv4.tcp_timestamps=0
cp scripts/firewall.dsh /etc/firewall.dsh && chmod 755 /etc/firewall.dsh
uci set firewall.dsh_include=include; uci set firewall.dsh_include.type='script'
uci set firewall.dsh_include.path='/etc/firewall.dsh'; uci set firewall.dsh_include.reload='1'
uci commit firewall && /etc/init.d/firewall reload ```

éªè¯ï¼`tcpdump -i <wan> -c 5 -nn -vv 'tcp[tcpflags]&tcp-syn!=0'` éä¸åºåºç° `timestamp`ï¼ä¸ TTL=64ã
IPID æ æ³æ¹åï¼åæ ¸æ  `xt_IPID`/`NET_ACT_PEDIT`ï¼ï¼å®æµæ¯æ¡æµéæºï¼ä¸æ®éææºä¸è´ï¼å¯æ¥åã

\## ç¬¬ 6.5 æ­¥ï¼ä¼ªè£é¸é¨ï¼UA3F å¤±æå°±æ­ç½ï¼å«è®©åå§æçº¹åºé¨ï¼

ä¸»å®è£èæ¬å¨åæ´ç½ç»ä¹ååé»æ­ LANãæå¨é¨ç½²è¯·å¨ç¬¬ 3 æ­¥å¤å¶æ¢æµåºååå®ææ¬èï¼åçº§æ¶åæ­¥æ´æ°è®¤è¯æå¡ãçé¨çåé¸é¨ãä¿çæçº¿ç®¡çééãæ è®ºæ¯å¦ä¼ å¥ `--switch`ï¼åªè¦æ ¡å­å£æ²¡ææä¸ºé»è®¤åºå£ï¼è·¯ç±å LAN å°±æ æ³åºç½ã

ä»æ¯æåä¸ª `lan` æ¥å£çä¸» IPv4 ç½æ®µå `fw3`ãéè¦ `ipset` ç `hash:net` è¶æ¶æ¯æï¼ä»¥å `iptables` ç `raw`ã`addrtype`ã`set` å `comment` æ¨¡åãç³»ç»å¯ç¨ IPv6 æ¶è¿éè¦ `ip6tables`ãå®è£åç¡®è®¤æ²¡æç»è¿é²ç«å¢çæµéåè½½æ HNATãèæ¬æ£æµå°å·²å¯ç¨çåè½½éç½®æ HNAT å¼å³ä¼ä¸­æ­¢ï¼ä½æ£æµèå´ä¸è¦çææåååºä»¶ã
 ```sh
mkdir -p /usr/libexec/monitor-jump
cp scripts/monitor-jump.sh /usr/libexec/monitor-jump/jump || exit 1
chmod 755 /usr/libexec/monitor-jump/jump
cp scripts/disguise-gate.sh   /usr/libexec/disguise-gate.sh
cp scripts/disguise-gate.init /etc/init.d/disguise-gate
cp scripts/disguise-gate.dsh  /etc/disguise-gate.dsh
chmod 755 /usr/libexec/disguise-gate.sh /etc/init.d/disguise-gate /etc/disguise-gate.dsh

\# åå»ºç«é»æ­è§åï¼åæ³¨åéè½½é©å­ãéè½½åè¦éæ°éªè¯ï¼ä¸è½æ²¿ç¨æ§è®¸å¯ã
/usr/libexec/disguise-gate.sh arm || exit 1
uci set firewall.disguise_gate=include
uci set firewall.disguise_gate.enabled='1'
uci set firewall.disguise_gate.type='script'
uci set firewall.disguise_gate.path='/etc/disguise-gate.dsh'
uci set firewall.disguise_gate.reload='1'
uci commit firewall

/etc/init.d/firewall reload                  \# include å»ºé¾ï¼é¾åº DROP = é»è®¤å³ï¼
/etc/init.d/disguise-gate enable
/etc/init.d/disguise-gate restart
sleep 3
sh /usr/libexec/disguise-gate.sh status      \# äºæ¡è¯æ + é¸é¨å¼/å³ ```

ç¨ `status` çæè¿ä¸æ¬¡å¤å® `last decision` åå½åè®¸å¯ã`rules: missing` è¡¨ç¤ºæ æ³ç¡®è®¤é»æ­ï¼åºåæ­å¼æ ¡å­åºå£åææ¥ã`auth: unconfirmed` æ `gate: closed` è¡¨ç¤ºæä¸æ¾è¡ãæ­£å¸¸è½¬åéè¦ `rules: ok`ã`auth: online` å `gate: open` åæ¶æç«ã
 `campus-guard` ç»å®å½åæ ¡å­å£æ¢æµãåªæåºå£ãå°ååç»å½ç¶æå¨æ¬è½®åä¿æä¸è´ï¼ä¸ `generate_204` è¿å `204`ï¼æç»ä¸» LAN ç½æ®µç»­æ 40 ç§ãè¿ä¸ªç»ææ¯èç½å¤æ®ï¼æ æ³è¯æé¨æ·ä¸ç»å½çè´¦å·èº«ä»½ã`disguise-gate` å¯¹æ¬æºå¤çæå¡çæ£æ¥å¦è¡ç»­æ 25 ç§ãä¸¤é¡¹é½éè¿æäº¤ååæé²ç«å¢å¤çãæ¢æµæé´éï¼çå®æçº¿å°é»æ­ä¹é´å¯è½æå»¶è¿ã

äºæ¡è¯æç¼ºä¸ä¸å¯ï¼é½åªçæ¬å°è¡¨ï¼ä¸ååï¼
 1. `pidof ua3f` 2. `mangle PREROUTING` æ `-j UA3F`ï¼éå®è¡å°¾ï¼ä¸ä¼æ `UA3F_OUTPUT` ç®è¿æ¥ï¼ 3. `mangle OUTPUT` æ `-j UA3F_OUTPUT`ï¼æ¬æºåºç«ä¹è¦æ¹åï¼å¦åé² Linux æçº¹ï¼ 4. å­å¨ `--on-port 1080` ç TPROXY è§å 5. `:1080` å¨ `LISTEN`ï¼è¯» `/proc/net/tcp*`ï¼
 **æªè®¤è¯æ¶çæµéé»æ­**ç± `lan-gate.sh` ç®¡çã`raw PREROUTING` å¨éæä»£çåæ£æ¥ LAN å¤åï¼`FORWARD` å `INPUT` è¡¥æ¦ãå½ä¸¤ä¸ªè®¸å¯é½æææ¶ï¼è§åè¿ååé²ç«å¢ç»§ç»­å¤çãéè½½åæ¸ç©ºæ§è®¸å¯ãè·¯ç±å¨æ¬æºçè®¤è¯åç®¡çæµéä»å¯ç¨ã

æªç¡®è®¤è®¤è¯æ¶ï¼é¸é¨æ£æ¥æ¬æº `/monitor/`ã`/cgi-bin/monitor`ãééæ¶é´åç¬ç«è·³è½¬ç«ç¹ãä»æ£æ¥éè¿åï¼ææ LAN åå¾å¤é¨ç TCP 80 å¼å° LAN å°åç `18081` ç«¯å£ãç¬ç«ç uhttpd åªæä¾è·³è½¬ CGIï¼GET å HEAD è¿å `302`ï¼ç®æ åºå®ä¸º `http://<LAN å°å>/monitor/`ï¼ä¸å¸¦åç½åãè·³è½¬ä¾èµ `REDIRECT` æ¨¡åãé¢æ¿æªè£ãæ°æ®è¶è¿ 10 ç§æªæ´æ°æèªæ£å¤±è´¥æ¶ï¼æ¤éå¼å¯¼å¹¶ä¸¢å¼å¤åãå¼å¯¼è®¸å¯æé¿ 25 ç§ã

ææºæçµèååºæ®é HTTP èç½æ¢æµæ¶ï¼ç³»ç»å¯è½å¼¹åºé¢æ¿ãHTTPSãQUICãä»ä½¿ç¨å å¯æ¢æµææ æ³è§£æååçè®¾å¤æ æ³é è¿ä¸ªæºå¶èªå¨è·³è½¬ï¼å¯ç´æ¥è®¿é® LAN å°åã
 **两个兜底机制**（都是 2026-12-13 一次真实断网换来的）：
 ```bash
 # ① 规则快照自愈：UA3F 的链整体消失、但进程还在 -> 按快照补回去，不重启 ua3f
 ls -la /etc/ua3f.mangle.snapshot        # 健康时自动生成，29 行
 # ② 进程看门狗：probe-watchdog 每 5 分钟检查运行状态和心跳，主进程不在就重启
 crontab -l | grep probe-watchdog        # 只有 */5 * * * * /usr/libexec/probe-watchdog.sh ```

**闸门只保留 procd 常驻的 `run` 一个评估入口。** 旧版另装过一条 `* * * * * /usr/libexec/disguise-gate.sh once` 的 cron 自检：它和常驻进程的判定并发执行，iptables 抢不到 xtables 锁时报错，被当成“规则缺失” → `lg_arm` → `lg_revoke` 清空两份许可 → 闸门关闭 15–35 秒，客户端就弹出“登录到 WLAN 网络”。2026-12-22 起删除该 cron 行和 `once` 子命令，守护进程退出后的兜底改由 `probe-watchdog` 承担（发现主进程不在或心跳过期就重启，最坏约 5 分钟）。`lan-gate.sh` 里所有 `iptables` / `ip6tables` 调用统一带 `-w 2`，并发时等锁而不是把抢锁失败当成规则缺失。

å½å¤©è¸©çåï¼é¸é¨å®æ¤è¿ç¨éé»éåº â é¾åå¨ `DROP` â åç½é»äº 9 åéï¼`gate: closed` ä½ `reason: å¨é¨éè¿`ã**çå°"è¯ä¸åºæ¥å´å³ç"æ"å¨éè¿å´å³ç"ï¼åçè¿ç¨å¨ä¸å¨**ï¼`pidof -s` æ²¡æå°± `/etc/init.d/disguise-gate restart`ã

ä¸æ¡è¦è®°ä½çï¼
 - **å³é¸ä¸å½±åè®¤è¯**ï¼`campus-guard`/`campus-drcom` èµ° `OUTPUT`ï¼ä¸ç»è¿ `FORWARD`ãé¸é¨å³çæ¶è®¤è¯ç§å¸¸ãæ¥å¿ç§å¸¸ï¼åªæ¯åç½è®¾å¤ä¸ä¸äºç½ã - **ç»ä¸èªå¨éå¯ ua3f**ï¼é£ä¼è¿å¸¦æè®¤è¯ 4â6 åéãä¿®ä¸ä¸ª"è§åä¸¢äº"ä¸å¼å¾å¶é ä¸æ¬¡çå®æçº¿ã - **éç¨èå´**ä¸ºè·¯ç±å LANãæªè®¤è¯æ¶ UDP å QUIC ä¹ä¸¢å¼ãå½åæ²¡æ IPv6 è®¤è¯å¤æ®ï¼IPv6 å¤åå§ç»é»æ­ãç´æ¥æ¡¥å¥æ ¡å­ç½çéæ AP ä¸ç»è¿æ­¤é¸é¨ã

åæ»åè¯·åæ­å¼æ ¡å­åºå£ï¼éè¿æçº¿ LAN æ¢å¤é¨ç½²åå¤ä»½çç½ç»ãé²ç«å¢ãè®¡åä»»å¡åæå¡éç½®ãä»æ¢å¤é»è®¤è·¯ç±å¹¶ä¸ä¼æ¤é LAN é»æ­ãä¸è¦ç¨æ¸ç©ºè§åæå¼ºå¶æ¾è¡æ¥æ¢å¤èç½ã

\## ç¬¬ 6.6 æ­¥ï¼å¼æºé¡ºåºï¼ä¸å¤å®ä¹ï¼åçº§åéè·ï¼

é¡ºåºä¸ç»ä¸ä¼åºä¸¤ä¸ªçé®é¢ï¼**ua3f èµ·å¾æ¯è½¬åæ**ï¼å¼æºé£å ç§åå§æµéåºç½ï¼ã**çé¨çæ¯è¢«çç®¡çè¿ç¨èµ·å¾æ**ï¼èµ·ä¸æ¥æ¶è¦ç­ 5 åéï¼ã
 ```sh
cp scripts/boot-order.sh /usr/libexec/boot-order.sh && chmod 755 /usr/libexec/boot-order.sh
sh /usr/libexec/boot-order.sh --dry-run     \# åçä¼æ¹ä»ä¹
sh /usr/libexec/boot-order.sh               \# æ§è¡ ```

ç®æ é¡ºåºï¼`disguise-gate(40) â diag-log(93) â probe-watchdog(94) â campus-guard(95) â campus-drcom(96) â ua3f(99)`ã
 **ua3f å¿é¡»çå¨ 99ï¼ä¸è¦æåã** 2026-12-13 å®æµï¼æå®æå° 39 ä¹åï¼å¼æº 20 åéåç½å¨æ­ââä¸æ¯ fw3 reload å²æäºè§åï¼åç¬éªè¯è¿ reload ä¸æ¸ UA3F é¾ï¼ï¼èæ¯ **ua3f å¨ S39 å¤ªæ©ãèªå·±æ²¡æè§åå»ºåºæ¥**ï¼å¼æº +7 s æ¶ 1080 è¿æ²¡çå¬ï¼ä¹åè¿ç¨èµ·æ¥äºä½ mangle éå§ç»æ²¡æå®çé¾ï¼ãS99 æå¨é£æ¬¡ `ifup of campus` è§¦åç reload ä¹åï¼è§åè½æ´»ä¸æ¥ã

çè¦è®© ua3f æ´æ©ï¼åææ¯é¸é¨å·²ç»å·å¤æå¿«ç§éæ¾è§åçè½åï¼`/etc/ua3f.mangle.snapshot`ï¼è§ç¬¬ 6.5 æ­¥ï¼ï¼å¹¶ä¸è¦æ¥å"è§åç¼ºå¤±æ¶é¸é¨ä¼æåç½ä¸èµ·å³æ"è¿ä¸ªåæã
 **UA3F æ¯ opkg è£çï¼ä¸æ¬¡ `opkg upgrade` å°±æ `START=99` ååå»**ï¼äºæ¯ LAN çåå§æµéä¼åäºä¼ªè£åºç½ãåçº§ UA3F ä¹å**å¿é¡»éè·ä¸æ¬¡**è¿ä¸ªèæ¬ãå®å¹ç­ï¼åªæ¹ `START` å¹¶éå»º `rc.d` ç¬¦å·é¾æ¥ï¼`--dry-run` å¯ä»¥åçã

èæ¬åªå¨"æ¬æ¥å°± enable ç"çæå¡ââæ¹é¡ºåºä¸ä¼é¡ºææä¸ä¸ª disabled çæå¡æå¼ã

\## ç¬¬ 7 æ­¥ï¼WiFiï¼MTK ååé©±å¨ææè¿äºé®é¢ï¼

æ¬æºæ²¡æ `/etc/config/wireless`ï¼éç½®å¨ `/etc/wireless/mediatek/<soc>.dbdc.b{0,1}.dat`ï¼`<soc>` ç¨ `ls /etc/wireless/mediatek/` çï¼å¦ `mt7622`ï¼ï¼æ¹å®**å¿é¡»éå¯**ã
 ```
AuthMode=WPA2PSK        \# æ··å WPA2/WPA3 ä¼è®©é¨åææº"è½æå°ãè¿ä¸ä¸"
Channel=149             \# èªå¨éä¿¡éä¼è½å° 60 ç­ DFS ä¿¡éï¼åæ ·è¿ä¸ä¸
AutoChannelSelect=0 ```

å³ 2.4G APï¼`scripts/wifi24off.init`ï¼ç­ `ra0` åºç°å `ifconfig ra0 down`ï¼ã **ä¸è¦å `/etc/rc.local`**ââæ§è¡å¤ªæ©ï¼é©±å¨è¿æ²¡å»ºåº `ra0`ï¼å½ä»¤éé»å¤±è´¥ã

\## ç¬¬ 8 æ­¥ï¼å­æ®å«çï¼å£ä»¤æ¯ææï¼ä½å¯ä»¥åªåçå¨åå­éï¼

å¤é¨å®¡è®¡æ¥è¿ä¸æ¡"æ ¡å­ç½è´¦å·å£ä»¤ææå­æ¾"ï¼`/etc/config/campus-*` éç `user` + `password`ï¼ã**è¿æ¡ä¸è½é åå¸è§£å³**ï¼Dr.COM æ¯ææåºç­ï¼ç½å³æ¯æ¬¡æ ¡éªé½è¦å¯éå£ä»¤ãè½ä¿®çæ¯æ´é²é¢ï¼ååå¤ï¼
 | é¢              | ç°ç¶ / åæ³                                                                                                                                                                                                                           | | --------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | | **è¿ç¨ argv**   | `--data-urlencode "passwd=$PASSWORD"` ä¼è®©å£ä»¤åºç°å¨ curl ç command line éï¼åæºä»»æè¿ç¨ `ps w` å¯è§ï¼busybox ps ä¸é®æ¡ï¼ãç°å¨æ¹ææè¡¨ååæ curl éç½®æä»¶ã`curl -K -` ä»**ç®¡é**åï¼ä»ç± curl å percent-encodingï¼argv åªå© URL | | **ç£ç / /tmp** | éç½®æä»¶èµ°ç®¡éï¼ä¸è½çï¼`/tmp/$NAME.last`ã`.hdr` åªæé¨æ·åºç­ï¼æ²¡æè¯·æ±ä½                                                                                                                                                            | | **æ¥å¿**        | è´¦å·æç ï¼`1341****964`ï¼ï¼å®æ´å­¦å·ä¸è¿ syslogï¼é¨æ·åæ¾ç `passwd=` å¨çæ¡£åæ¦æ                                                                                                                                                     | | **å¤ä»½ / å½æ¡£** | `/etc/config` å¿ç¶è¿ sysupgrade å¤ä»½ã`backup.tar.gz`ãLuCI å¯¼åºï¼`wb-blackbox` å½æ¡£å°å±äº«ç = å¨åç½å¯è¯»ãæä»¥å½æ¡£å `scrub_dir` æ¦ `passwd/password/pwd/JSESSIONID`ï¼å¯¼åºç `backup.tar.gz` ç¨å®å³å                                 |
 ```sh
\# æéï¼å¿é¡»å¨ uci commit ä¹åè®¾ï¼commit ä¼éåæä»¶ãå¯è½å¸¦åé»è®¤å¼
uci commit campus-drcom && chmod 600 /etc/config/campus-drcom
ls -l /etc/config/campus-drcom        \# ææ -rw------- root root

\# è¯ä¼ªä¸ï¼argv éä¸è¯¥ååºç°å£ä»¤ï¼é¿é©»è¿ç¨è·è¿ä¸è½®åæ¥ï¼
ps w | grep -c 'passwd='              \# ææ 0
\# è¯ä¼ªäºï¼é¢æ¿ä¸è¯¥æ¥å­æ®é®é¢
sh /usr/libexec/monitor-health.sh | sed -n 's/.*"cred":"<span data-type="inline-math" data-value="W14iXSo="></span>".*/\1/p'   \# ææç©º
\# è¯ä¼ªä¸ï¼æè¿ä¸æ¬¡ç»å½æ¥å¿éè´¦å·å·²æç 
logread | grep 'login attempt' | tail -3 ```
 **é¢æ¿ä¸å¤ä¸è¡"å­æ®"æç¤º**ï¼`monitor-health.sh` ç `cred` å­æ®µï¼ä¸"ä¸ºä»ä¹æ²¡ç½"çæ¨ªå¹**åå¼**ï¼ï¼`/etc/config/campus-drcom` æ `/etc/config/campus-auth-guardian` çæéä¸æ¯ `-rw-------`ãæå±ä¸»ä¸æ¯ root å°±æ¾ç¤ºãç¨ `ls -l` å¤ï¼ä¸ä¾èµ `stat`ï¼busybox æ²¡æ `stat`ï¼è§éå E â¤ï¼ã**åªæ¥ä¸æ¹**ââæ¹æéä¼çµå¨è®¤è¯ï¼ç±äººå³å®ã
 **è¿ç»­ç»å½å¤±è´¥ä¼ç¹æåå **ï¼`campus-drcom` æ¯è½®æ `fails=` åè¿ `/tmp/campus-drcom.fail`ï¼æªè®¤è¯æ¶è¥ â¥3 æ¬¡ä¸æ¯ 30 åéåï¼æ¨ªå¹ç´æ¥å"ç»å½è¿ç»­å¤±è´¥ N æ¬¡ï¼åç¡®è®¤å£ä»¤æ²¡è¢«æ¹ãè´¦å·æ²¡è¢«é£æ§ï¼"ï¼èä¸æ¯ç¬¼ç»ç"æªè®¤è¯"ã

ä¸æ¡è¾¹çï¼å«è¶çæ¿è¯ºï¼
 - **root è½è¯»ï¼è¿æ¯åè®®å³å®ç**ãæ¬æ­¥åªä¿è¯"é¤ root ä¹å¤çè¿ç¨ãæ¥å¿ãå¤ä»½ãå±äº«ç"æ¿ä¸å°ã - **å£ä»¤éä¸è½ææ¢è¡**ãæ¢è¡ä¼æ `-K` éç½®åæä¸¤è¡ãååºåæªè¡¨åï¼èæ¬ç°å¨ç´æ¥æç»å¹¶è®° `password contains a newline`ï¼çå°è¿è¡å°±æ¯å£ä»¤éæ··äºæ¢è¡/ç²è´´å¸¦åºç `\r`ã - **ç¬¬ä¸æ¹æä»¶ååé£é©**ï¼å®¡è®¡éç `/etc/config/campus-auth-guardian` å±äºæ·±æ¾ ePortal æä»¶ï¼è¯¥æ ¡å­ç½æ¯ Dr.COMï¼`/eportal/portal/login` 404ï¼ãåç¡®è®¤å®ææ²¡æå¨è·ï¼`ps w | grep -i guardian`ï¼ï¼**æ²¡è·å°±å¸æ**ââæ¯å åºä¸ä¸ªæ°¸ä¸æåçéç½®å½»åºï¼ä½å£ä»¤ç§æ ·è¦æ¢ã

\## èµæºå ç¨ï¼å®æµï¼éè£ååçï¼

åç¨æ·è¯´æéè£ä»£ä»·æ¶ç¨è¿ç»æ°æ®ãå¨éç¦»ç OpenWrt 21.02 ç¯å¢ééæ¨¡åå®è£å®æµï¼å¨å­ï¼è£å°éªå­ä¸çæä»¶ï¼æ°å¢éç½®çå®éå­èæ°ï¼ä¸å« 4K åå¯¹é½ï¼ï¼åå­ï¼å¸¸é©»è¿ç¨ RSSï¼1 MB = 1024 KBï¼ï¼éåºä»¶çæ¬ä¸è¿æ¥æ°å°å¹æµ®å¨ã
 | æ¨¡å | ç±»å« | å¨å­ | å¸¸é©»åå­ï¼RSSï¼ | | --- | --- | --- | --- | | UA3Fï¼å¤é¨ ipkï¼22 ä¸ªæä»¶ï¼ | ç²¾ç® | 15.20 MB | 20.9 MBï¼ç©ºé²ï¼éè¿æ¥æ°å¢é¿ï¼è§ä¸ï¼ | | campus-drcom.shï¼å« init.dï¼ | ç²¾ç® | 20.5 KB | 1.0 MBï¼ç»å½ç¬é´å« curl â3.5 MBï¼ | | èªå¨è®¤è¯ä¾èµåºï¼lan-gate.sh 8.7ï¼wan-probe.sh 4.7ï¼ | ç²¾ç® | 13.4 KB | 0 | | éç½®ä¸èªå¯ï¼campus-drcomãwan-probe ç uci ä¸ rc.d é¾æ¥ï¼ | ç²¾ç® | â0.4 KB | 0 | | campus-guard.shï¼å« init.dï¼ | èªå®ä¹ | 13.0 KB | 1.0 MBï¼å« curl å³°å¼ 3.5 MBï¼ | | wb-blackbox.shï¼å« init.dï¼ | èªå®ä¹ | 18.8 KB | 1.0 MBï¼æå¿«ç§æ¶ â1.8 MBï¼ | | disguise-gate.shï¼è·³è½¬ uhttpd | èªå®ä¹ | 14.1 KB | 1.6 MBï¼èæ¬ 1.0ï¼uhttpd 0.6ï¼ | | probe-watchdog.shï¼å« init.dï¼ | èªå®ä¹ | 7.3 KB | 0ï¼cron æ¯ 5 åéï¼è¿è¡ç¬é´ â1.5 MBï¼ | | å¶ä½å¬å±åºä¸é©å­ï¼urandom / net-state / boot-order / portal-block.dsh / firewall.dshï¼ | èªå®ä¹ | 18.6 KB | 0 | | å¶ä½éç½®ä¸èªå¯ï¼crontabãrc.dãnetworkãsysctl å¢éï¼ | èªå®ä¹ | â0.4 KB | 0 | | ç¶æé¢æ¿ monitorï¼6 ä¸ªæä»¶ï¼ | å¯éï¼éå Cï¼ | 60.9 KB | 0.9 MBï¼è½®è¯¢å³°å¼ â3.3 MBï¼ | | edge-dns.shï¼éç½® | å¯éï¼éå Dï¼ | 76.2 KB | 0ï¼cron æ¯åéï¼åè½®å³°å¼ â3 MBï¼è¿è¡æ hosts/pool/state å¦ 1â3 KBï¼ | | diag-log.shï¼å« init.dï¼ | å¯éï¼æ­ç½åè¯ï¼ | 5.3 KB | 0.9 MBï¼å³°å¼ â2 MBï¼ | | wifi24off.init | å¯éï¼ç¬¬ 7 æ­¥æéï¼ | 0.9 KB | 0ï¼å¼æºä¸æ¬¡æ§ï¼ | | apbridge.init | å¯éï¼éå Bï¼ | 1.4 KB | 0ï¼å¼æºä¸æ¬¡æ§ï¼ |

ä¸ç§æ¨¡å¼åè®¡ï¼
 | æ¨¡å¼ | å¨å­ | å¸¸é©»åå­ | å£å¾ | | --- | --- | --- | --- | | ç²¾ç®ï¼ä»è£å¿è¦åå®¹ï¼ | â15.24 MB | â21.9 MB | UA3Fï¼èªå¨è®¤è¯æå°éï¼campus-drcom.sh ï¼ å®ç´æ¥ source ç lan-gate.shãwan-probe.sh ï¼ å¯¹åºéç½®ä¸èªå¯ï¼ä¸å«çé¨çãé»å£å­ãä¼ªè£é¸é¨ãå¶ä½å¬å±åºä¸é©å­ | | å¨é | â15.45 MB | â27.3 MB | ç²¾ç®ï¼è¡¨åâèªå®ä¹âä¸âå¯éâå¨é¨é¡¹ç®ï¼wifi24off/apbridge äºéä¸ï¼æä»¶é½è®¡å¥ï¼éå A/E/G ä¸æ¹å¸¸é©»ï¼B/F äºæ¥ä¸é½ä¸å¸¸é©»ï¼ | | ç¨æ·èªå®ä¹ | 15.24 MBï¼æéå¢é | 21.9 MBï¼æéå¢é | ç²¾ç®ï¼æä¸è¡¨éé¡¹ç¸å ï¼çé¨çãé»å£å­ãé¸é¨ç­åç¬¬ 0â8 æ­¥é¡¹ç®ä¹æå¢ééè£ï¼ |
 - èªå®ä¹å¢éï¼çé¨ç +13.0 KB / +1.0 MBï¼é»å£å­ +18.8 KB / +1.0 MBï¼ä¼ªè£é¸é¨ +14.1 KB / +1.6 MBï¼probe-watchdog +7.3 KB / 0ï¼å¶ä½å¬å±åºä¸é©å­ +18.6 KB / 0ï¼å¶ä½éç½® +0.4 KB / 0ï¼é¢æ¿ +60.9 KB / +0.9 MBï¼edge-dns +76.2 KB / 0ï¼diag-log +5.3 KB / +0.9 MBï¼wifi24off æ apbridge +1 KB å·¦å³ / 0ã - ä¾ï¼è¡¥é½åç¬¬ 0â8 æ­¥å®æ´æ ¸å¿ï¼çé¨çï¼é»å£å­ï¼ä¼ªè£é¸é¨ï¼probe-watchdogï¼å¶ä½å¬å±åºä¸éç½®ï¼â15.31 MB å¨å­ã25.5 MB åå­ï¼ç²¾ç®ï¼é¢æ¿ï¼edge-dns â15.37 MB å¨å­ã22.8 MB åå­ã - ç²¾ç®ä¸ºä»ä¹è¿çä¸¤ä»½åºï¼campus-drcom.sh å¯å¨å³ `. /usr/libexec/lan-gate.sh || exit 1`ï¼ç¼ºäºç´æ¥éåºï¼wan-probe.sh ç¼ºå¤±æ¶åéèæ¬åç¡¬ç¼ç æ¢æµå°åãå®æµä»æè¿åé¡¹çæå°ç»åå¯æ­£å¸¸å¸¸é©»ï¼RSS 1,024 KBï¼ã - åå­éå¹¶åè¿æ¥æ°å¢é¿ï¼UA3F HTTP ä»£çæ¨¡å¼ï¼keep-alive é¿è¿æ¥å®æµï¼ï¼0 æ¡çº¦ 21 MBã10 æ¡ 22.8 MBã100 æ¡ 27â28 MBã500 æ¡ 41â42 MBã1000 æ¡ 54â55 MBã2000 æ¡ 72 MBï¼å¹³åçº¦ 25â35 KB/è¿æ¥ï¼ãè¿æ¥å¨é¨æ­å¼å RSS 2 åéåä¸åè½ï¼fd å·²åå°åºçº¿ï¼ï¼æå³°å¼é¢çåå­ã - è·¨çæ¬å¨éå ç¨ï¼QEMU x86_64 éç¦»å®æµï¼å« OpenWrt ç³»ç»ä¸åæ ¸ï¼1100 æ¡å¹¶åè¿æ¥ï¼ï¼21.02.7 â88 MBã22.03.7 â94 MBã23.05.6 â93 MBã24.10.8 â98 MBã25.12.7 â97 MBï¼ç©ºé²æ¶ â55â66 MBï¼UA3F 1100 è¿æ¥ RSS â47â49 MBã128 MB è½è·å®ï¼25.12 ä»å© â3 MB å¯ç¨ï¼24.10 çº¦ 6 MBï¼ï¼96 MB å®æµ OOMã**è·¯ç±å¨åå­è¦æ±ï¼æå° 128 MBï¼æ¨è 256 MB åä»¥ä¸ã** æ°çæ¬åªæµåå­å ç¨ï¼æªéªè¯ä»åºèæ¬å¨ fw4/nftables ä¸çå¼å®¹æ§ã - è¿è¡æè¿ä¼å¨éªå­çå°éæ°æ®ï¼wb-blackbox æè¿ä¸æ¬¡å¿«ç§çº¦ 48 KBãè®¤è¯å¤±è´¥çæ¡£æ¯ä»½å  KBãedge-dns hosts/pool/state 1â3 KBï¼`/tmp` ä¸çç¶æãç¼å­é½å¨åå­ï¼ä¸è®¡éªå­ã - ä»åºéç install.shãlocal-toolbox.htmlãtools/ ä¸è£å°è·¯ç±å¨ç³»ç»ç®å½ï¼PC ä¾§æä¸æ¬¡æ§å·¥å·ï¼ï¼ä¸è®¡å¥ã

\## éååå®¹
 > **æ¬ç« å¨é¨æ¯éåï¼ä¸æ¯å¿è£é¡¹ã** ç¬¬ 0â8 æ­¥èµ°å®ï¼èªå¨è®¤è¯ãUA3F ä¼ªè£åä¼ªè£é¸é¨å·²ç»å¯ç¨ââ**æ¬ç« ä¸é¡¹é½ä¸è£ä¹è½æ­£å¸¸ä¸ç½**ã > éååè½ä¹é´å¯è½äºç¸å²çªï¼**ä¸è½å¨è£**ï¼è§ä¸è¡¨ä¸"å·²ç¥å²çª"ï¼ã > **å¨æååä¸»å¨é®ç¨æ·è¦è£åªäº**ï¼åè¯´æ"ä¸è£ä¹è½ç¨"ï¼åæç¨æ·ç¹ééé¡¹é¨ç½²ï¼ç¨æ·æ²¡éçä¸åï¼ä¸è¦é»è®¤æ¿ç¨æ·è£ä»»ä½ä¸é¡¹ã
 | éåè     | åå®¹                 | åç¼å·ï¼æ¹çåï¼ | ä½ç¨ / ä»£ä»·ä¸å²çª                                                                                                | | ---------- | -------------------- | ---------------- | ---------------------------------------------------------------------------------------------------------------- | | **éå A** | æ¶ææ´é²é¢ï¼å»ºè®®åï¼ | ç¬¬ 8 æ­¥          | æ¶æ WAN å¥ç«ä¸ `0.0.0.0` çå¬ï¼æ¹ firewall/uhttpdï¼æ¹å®ç®¡çå¥å£åªå© LAN å°å                                    | | **éå B** | 2.4G åéæ AP       | ç¬¬ 9 æ­¥          | è®©åå­¦åèªè®¤è¯ï¼2.4G å®¢æ·ç«¯æ¯äºå±æ¡¥å¥æ ¡å­ç½ï¼**ç»è¿ UA3F ä¸ä¼ªè£é¸é¨**ï¼ä¸éå F å±ç¨ 2.4G å°é¢                   | | **éå C** | ç¶æé¢æ¿             | ç¬¬ 10 æ­¥         | åªè¯»çæ§ä¸æ­ç½æ¨ªå¹ï¼ä¾èµ uhttpdï¼ä¸éå A æ¹çå¬å°åå¼å®¹                                                         | | **éå D** | DNS éä½             | ç¬¬ 11 æ­¥         | æååéå°è½éç IPï¼ç»éå C å ä¸å¼ å¡ï¼éå E â¢ çæ¸çä»¥å®ä¸ºå                                                  | | **éå E** | ç°åºå«ç             | ç¬¬ 12 æ­¥         | æ¸çç©ºè½¬æå¡ãåºå¼èæ¬ã`/tmp` åå¾ï¼ä¼ `disable` æå¡ï¼è£ååçæ¸å                                             | | **éå F** | 2.4G åå¤ç¨åºå£      | ç¬¬ 13 æ­¥         | ææºç­ç¹/å¦ä¸å° AP å½å¤ä»½ä¸è¡ï¼**é»è®¤ä¸å**ï¼ä½èæªå®è£ï¼ï¼å®æçé¨çæ¹å"å¯æé»è®¤è·¯ç±"ï¼ä¸ç¬¬ 4 æ­¥ååºå£æ¨¡åå²çª | | **éå G** | CA ä¿¡ä»»åºæ´æ°ä¸æ¤ä¿¡  | ï¼åç¬¬ 8 æ­¥åï¼  | æ´æ°æ ¹è¯ä¹¦ãæ¤ä¿¡ emSignï¼åªå½±åè·¯ç±å¨æ¬æº HTTPSï¼ä¸ééå¯æå¡                                                    |
 **å·²ç¥å²çªï¼ä¸è½å¨è£ï¼æéæ 1â2 é¡¹ï¼**ï¼
 - **éå B â éå F**ï¼é½æ¹ 2.4G ç `.dat`ãå±ç¨åä¸å°é¢ãSTA è¿ä¸ç­ç¹æ¶ä¼ææ´ä¸ª 2.4G åå°ç­ç¹ä¿¡éï¼`ra0` ä¸ç AP å®¢æ·ç«¯éä½éè¿ä¸æ¬¡ï¼ä¸¤ä¸ªé½åè¦åå¯¹é½ä¿¡éå¹¶æ¥åéè¿ã - **éå B â ä¸»çº¿åæ£æµ**ï¼éæ AP ç 2.4G å®¢æ·ç«¯ç´æ¥äºå±æ¡¥å¥æ ¡å­ç½ï¼ä¸ç»è¿ UA3Fãä¹ä¸åä¼ªè£é¸é¨é»æ­ââè¿é¨åè®¾å¤ç­äºæ¾å¼ä¼ªè£ä¿æ¤ã - **éå F â ç¬¬ 4 æ­¥ååºå£æ¨¡å**ï¼ä½èæªå®è£ï¼ï¼F ç»çé¨çå "æ¡ä»¶åé"ï¼`backup_usable` ä¸ºçæå é»è®¤è·¯ç±ï¼ï¼ä¸"ç»å¯¹ä¸è¦åï¼è®©çé¨çå» `ip route del` é»è®¤è·¯ç±"ç´æ¥å²çªï¼æ²¡æå¸¸å¼ä¸éªè¯è¿è½åºç½çå¤ä»½ä¸è¡æ¶ä¸è¦åã - **éå A çåç½®æ³¨æ**ï¼A æ uhttpd ç»å° LAN å°åãWAN å¥ç«æ¹ `REJECT`ï¼åå® A åç®¡çå¥å£ä¸é¢æ¿ï¼éå Cï¼é½åªè½ä» LAN è®¿é®ï¼åç¡®è®¤ç®¡çééä»å¨ãå½ä»¤éç LAN å°åä¸å®éç½æ®µä¸è´ï¼ä¸ç®å²çªï¼ä½é¡ºåºä¸åå A åå C æ´é¡ºï¼ã - **éå G** ä¸å¶å®é¡¹æ å²çªï¼å¯åç¬åï¼ä½å®ä¼å æ 46 ä¸ªå·¦å³ Mozilla æ¸ççæ§æ ¹ï¼åªå½±åè·¯ç±å¨æ¬æºåºç« HTTPSï¼ååå¤ä»½ãååå¤æ¥æ¢æµã

\##\# éå Aï¼æ¶ææ´é²é¢ï¼å»ºè®®åï¼

ä¼ªè£åªè§£å³"æµéåä¸åææº"ï¼**ä¸æ¸¸ç«¯å£æ«æè§£å³"ä½ æ¯ä¸æ¯ä¸å°è·¯ç±å¨"**ãåæ¥ä¸éï¼
 ```sh
iptables -S zone_wan_input | tail -2          \# ç»å°¾æ¯ ACCEPT å°±è¯´æ WAN å¥ç«æç
netstat -lntp | awk '/0\.0\.0\.0:|:::/'       \# 0.0.0.0 ä¸çæå¡ = å¯¹æ ¡å­ç½å¯è§
uci show firewall | grep -E "input=" | head   \# defaults / wan zone ç input ç­ç¥
uci -q get network.campus.hostname            \# ç©º = ä¼ä¸æ¥ç³»ç»åï¼ImmortalWrtï¼ ```

åªè¦ `zone_wan_input` ä»¥ `src_ACCEPT` ç»å°¾ï¼å°±æä¸é¢å¨é¨æ¶æï¼æ¹ååå¤ä»½ `/etc/config/{firewall,uhttpd,network}`ï¼ï¼
 ```sh
uci set firewall.@defaults[0].input='REJECT'
uci set firewall.@zone[1].input='REJECT'
uci commit firewall

uci set uhttpd.main.listen_http='192.168.1.1:80'
uci set uhttpd.main.listen_https='192.168.1.1:443'
uci commit uhttpd

/etc/init.d/wsdd2 stop   ; /etc/init.d/wsdd2 disable      \# WS-Discovery ä¼å¹¿æ­ç¡¬ä»¶åå·
/etc/init.d/haproxy stop ; /etc/init.d/haproxy disable    \# åè¡çç¤ºä¾éç½®ï¼çº¯å ç«¯å£

sed -i '/^\[server$$

/a allow-interfaces=br-lan' /etc/avahi/avahi-daemon.conf

/etc/init.d/avahi-daemon restart                          # 否则 mDNS 宣告 ImmortalWrt.local

uci set network.campus.hostname='*'                       # '*' = 不发 hostname 选项

uci commit network

/etc/init.d/firewall reload && /etc/init.d/uhttpd restart



````

**不要**删 `Allow-Ping`：手机也回 ICMP，完全不回 ping 反而更可疑。dnsmasq 仍监听 WAN IP 但已被防火墙挡住，需要的话再绑 LAN。

验证：`zone_wan_input` 结尾应为 `src_REJECT`；`0.0.0.0` 监听应消失（只剩 `192.168.1.1` / `127.0.0.1`）；`ip maddr show dev <WAN> | grep -c 224.0.0.251` 为 0。
改完确认 `probe=204`、`baidu=200`、UA3F 规则数不变。

### 选做 B：2.4G 做透明 AP，让同学各自认证

场景：校园网WiFi速度太低，无法使用，用户想把自己的路由器当 AP，让有校园账号的人连 2.4G 后**各自在门户登录**，不共享账号、不走本机 NAT/UA3F。

**先验证端口允许多 MAC**（不做这步后面全是白工）：

```sh
ip link add link eth0.2 name mactest0 type macvlan mode bridge
ip link set mactest0 address aa:bb:cc:dd:ee:55
ip link set mactest0 up
udhcpc -i mactest0 -n -q -t 3 -T 4 -s /bin/true    # 拿到 10.x.x.x 才可行
ip link del mactest0
````

拿到租约后再动手，**顺序不能反**：



```
# 1) 先让守进程/看门狗自适应接口（脚本已读 ubus l3_device，无需改）
# 2) 开放 SSID（.dat，必须重启生效；多数 MTK 固件 iwpriv 被禁）
sed -i 's/^SSID1=.*/SSID1=<开放SSID>/'      /etc/wireless/mediatek/<soc>.dbdc.b0.dat
sed -i 's/^AuthMode=.*/AuthMode=OPEN/'     /etc/wireless/mediatek/<soc>.dbdc.b0.dat
sed -i 's/^EncrypType=.*/EncrypType=NONE/' /etc/wireless/mediatek/<soc>.dbdc.b0.dat

# 3) 建桥
uci set network.br_campus=device; uci set network.br_campus.name='br-campus'
uci set network.br_campus.type='bridge'; uci add_list network.br_campus.ports='eth0.2'
uci set network.campus.device='br-campus'; uci commit network

# 4) 钩子（apbridge 是硬性要求；netguard 已废弃，见 pitfalls 第 3 条）
cp scripts/apbridge.init /etc/init.d/apbridge && chmod 755 /etc/init.d/apbridge && /etc/init.d/apbridge enable
cp /etc/config/network /etc/config/network.good      # 只作手工回滚用，不再有脚本自动回滚
/etc/init.d/netguard disable 2>/dev/null; rm -f /etc/init.d/netguard /etc/rc.d/*netguard
/etc/init.d/wifi24off disable
reboot
```

验收：`l3_device=br-campus`、`br-campus` 成员含 `eth0.2 ra0`、`iwinfo ra0` 显示开放 SSID、`generate_204=204`；

再用 macvlan 挂在 `br-campus` 上跑 `udhcpc`，能拿到 `10.x.x.x` 就说明桥后面的客户端可用。

**三个必踩的坑（都已修，别改回去）**：



1. **守进程比接口早一步** → 它把 "没有 IP" 当失败，退避 120 秒，表现为 "开机后两分钟没网"。

   必须在循环里 `if [ -z "$(iface_ip)" ]; then sleep 10; continue; fi`。

2. **apbridge 不能用 procd**：一次性任务 `exit 0` 会被反复拉起，6 次后 crash loop。用 `start() { ( ... ) & }`。

3. **不要装&#x20;**`netguard`**（2026-12 已删除，遇到旧文档要删掉这一步）**。它原来的想法是 " 开机 3 分钟仍无网就恢复 `network.good`"，但判据是 `probe = 204` 才算正常 ——**302（线路通、只是还没认证）也被判成没网**。开机 180 秒时认证没走完（DHCP 慢、门户改版、账号异常、正好撞上 00:00 踢下线）就会触发：`cp network.good → network` + `apbridge disable` + 把 `campus-drcom.iface` 改回 `eth0.2`，全是**写盘级别的持久修改**，下次开机也不会自己恢复；而 `apbridge` 的 `stop()` 是空的，`ra0` 不会被移回 `br-lan`，"回退" 只回退了一半。

   → 正确做法：**开机失败就让它显示为失败**，人上去看一眼；真要兜底，判据必须是 "真的不通"（`000/timeout`），且只 `logger` 不写盘。

回退：



```
cp /etc/config/network.good /etc/config/network
uci set campus-drcom.main.iface='eth0.2'; uci commit campus-drcom; uci commit network
/etc/init.d/apbridge disable
brctl delif br-campus ra0 2>/dev/null; brctl addif br-lan ra0 2>/dev/null
/etc/init.d/network reload
```

**提醒用户**：开放 SSID = 对整栋楼开放；2.4G 客户端不受 UA3F 保护（这正是 AP 模式的意义）；一旦学校做端口 MAC 绑定，2.4G 客户端会集体失效。

### 选做 C：装一个不占资源的状态面板

用户常问 "能不能看实时 CPU / 温度 / 网速"。软件源已死，`luci-app-statistics` 装不了，**不要尝试 opkg**—— 用自带的 uhttpd 就能做：



```
# 上传整个 monitor/。若未装主程序，同级 scripts/ 也需包含 wan-probe.sh 和 net-state.sh。
sh monitor/install.sh
# 打开 http://<LAN IP>/monitor/
```

结构：`monitor-daemon`（1 秒采样 → `/tmp/monitor.json`）+ `/www/cgi-bin/monitor`（CGI 吐 JSON）+ `/www/monitor/index.html`（单文件页面，无外部依赖）。

**面板有这些卡**：CPU（占用 / 温度 / 负载）、内存、系统存储、连接数、WAN（含 "物理口合计"）、

LAN（对客户端方向）、无线 5G/2.4G（各自上下行）、累计流量；有 eMMC/U 盘时再加硬盘卡（读写速率、容量、健康度）。

装了 DNS 钉住（选做 D）时还会多一张 **DNS 钉住** 卡：按服务 / 主域合并成若干行，右侧只有状态 ——`正常` 绿、`异常` 黄、`直连` 红、`静默` 灰，超过 20 分钟没更新标「已过时」；标题旁「详情」进入独立详情页。

#### 断网原因横幅

页面顶部有一条**只在异常时出现**的横幅：大字号写 "为什么上不了网"，下面一行是判据细节，右下角带 "已持续 X 分・闸门 open/closed・探测 204・守卫 normal"。恢复正常后**自动消失**，也可以点右侧 `×` 手动关掉（只关这一次；原因变了或进入新一轮故障会再弹）。

判定不在前端做，全部在 `/usr/libexec/monitor-health.sh` 里，页面只负责显示。**这样 "为什么没网" 只有一处口径**—— 面板、`sh /usr/libexec/monitor-health.sh` 手工排查、以后要加的告警，看到的都是同一句话。

判定顺序（先命中先返回，因为下面几件事经常同时成立，用户最需要的是最上游那个）：



| 优先级 | 条件                              | 横幅                                  |
| --- | ------------------------------- | ----------------------------------- |
| 1   | 闸门 `gate=error` 或 `gate=closed` | 分别提示无法确认阻断规则、认证尚未确认或本机处理服务异常        |
| 2   | 探针 `offline`                    | 校园网断线（带 code 与结论年龄）                 |
| 3   | 探针 `captive`                    | 校园网未认证，campus-drcom 正在退避重试          |
| 4   | 探针 `curfew`                     | 已认证但外网不通（疑似隐蔽宵禁），重登无用               |
| 5   | `campus-guard` 有异常标记            | 出口连续 3 次探测失败（`degraded` 或 `curfew`） |
| 6   | 都正常                             | 不显示                                 |

闸门状态优先显示。路由器本机仍能发起探测，但上游也可能断线。请结合横幅和出口探测结果判断原因。

两个实现细节，改的时候别踩：



* **必须显式写&#x20;**`.banner[hidden]{display:none}`。`.banner{display:flex}` 是作者样式，会盖掉 `[hidden]` 的默认 `display:none`，否则 "隐藏" 之后页面上留一个空的红色框（实测踩过，截图里一眼就能看出来）。

* `net-state`**&#x20;要在后台刷**：它在缓存过期时会自己 curl 一次，直接在 1 秒循环里调会把整个采集卡住（现象：`up` 字段不动、页面全变 "—"）。做法是 `( sh net-state.sh -j > tmp && mv ... ) &`，健康判定只读上一次的结果。

**六个必踩的坑**：



1. **不要用亚秒 sleep**：busybox 的 `sleep` 不认小数，`usleep` 往往没编进去，`timeout 0.3` 也只认整秒。

   写 `sleep 0.5` 会每次都失败 → 循环变成死转，CPU 打满且 JSON 不再更新（现象：`up` 字段卡住不动）。固定 1 秒最稳。

2. `awk`**&#x20;的&#x20;**`getline var`**&#x20;不拆字段**：`getline l < "/proc/meminfo"` 后 `$2` 是空的（`$0` 仍是主输入）。必须 `split(l, a, " ")` —— 否则内存永远显示 0。

3. **速率用&#x20;**`/proc/uptime`**&#x20;计时**，不要 `systime()`：后者整秒粒度，采样间隔 <1s 时 `dt` 会被算成 0 或 1，速度直接差一倍。

4. **CGI 要执行位、页面要能离线**：`/www/cgi-bin/monitor` 必须 `chmod 755`；页面别引任何 CDN，宿舍断网时面板就白屏了。

5. **接口方向极容易标反**（用户第一个反馈几乎都是 "速度不对"）：

* WAN（`br-campus`）：`rx` = 下行，`tx` = 上行；

* LAN（`br-lan`）：`rx` = **客户端发给路由器（上行）**，`tx` = **路由器发给客户端（下行）**；

* 无线（`ra0`/`rax0`）：`tx` = **AP 发给客户端（下行）**，`rx` = 客户端发来（上行）。

  三个接口的方向规则各不相同，照抄必错。实测现象：看视频时 "下行 50 KB/s、上行 1 MB/s"，就是把无线 tx/rx 标反了。

1. **JSON 嵌套别写错**：`phys`/`wifi` 必须是顶层字段；曾经把它们夹在 `"net":{...}` 里面，前端取 `d.wifi` 全是 undefined，卡片一直是 "—"。

**看不见的流量**：`br-campus` 只统计**经过路由**的流量。2.4G 客户端是二层桥到校园网、客户端访问路由器本机服务也是本地转发，

这些在 WAN 卡上永远是 0 或很低 —— 所以才有独立的**无线卡**（读 `ra0`/`rax0`）和**物理口合计**（读 `eth0`，兜住 MTK HNAT/WARP 硬件加速那部分）。

**标定结果**（PC 单线程下载，IP 层 1742 KB/s）：`eth0` 2101（1.21x）、`br-campus` 1950（1.12x）、面板 1905（**1.09x**）。

即路由转发的流量面板是准的（±10%）；差很多就是 "看错卡片" 或 "流量没走 WAN"。

**开销**：RSS ≈ 1 MB，CPU ≈ 0%。JSON 落在 `/tmp`（tmpfs），不磨损闪存。

**扩展**：采集器顶部的 `DEV`（看哪块盘的 I/O 与健康度，默认 `mmcblk0`）和 `SHARE_DIR`（要显示容量的挂载点）改一下即可套用到 U 盘 / 机械盘；eMMC 的 `life_time`/`pre_eol_info` 只在 `/sys/block/<dev>/device/` 存在时才显示。

### 选做 D：DNS 钉住 —— 把域名指到 "当前能通的那个 IP"

某些站点在校园网里时通时不通，不一定是整站被封，而是**解析结果里有多个边缘 IP，只有一部分被黑洞**。

这时把 DNS 的 A 记录改写到可用的那个 IP 即可，客户端不用装任何东西。**先判定封锁层级，再动手**：

> **完整判定流程见&#x20;**
>
> `reference/edge-dns.md`
>
> **&#x20;§1**
>
> ：先用明文 UDP 53 与加密 DoH 对比，确认到底是
>
> **投毒**
>
> 还是 IP 黑洞（投毒只能靠换解析，且换到真实 IP 后未必能通）；再用同 IP 换 SNI 确认是 
>
> **IP 级**
>
> 还是 
>
> **SNI 级**
>
> 封锁。判成 SNI 级就停手 —— 钉住无效，只能改 SNI 或走代理。
> 2026-12 实测过 "CDN 后缀放行、主域与 API 域被 SNI 阻断" 的组合：同一 IP、同一分钟，
>
> `k.<cdn后缀>`
>
>  秒回 404，
>
> `<主域>`
>
>  直接超时。这类域名钉住是负功。



```
# 同一个 IP，只换 SNI（curl 的 --connect-to 可以在保持 SNI/Host 不变的前提下改目的地）
IP=203.0.113.10
for sni in target.example.com cdn.example.net; do
  curl -sS -o /dev/null --connect-timeout 5 --max-time 8 \
    --connect-to "$sni:443:$IP:443" "https://$sni/" \
    && echo "$sni OK" || echo "$sni 失败"
done
```



| 现象               | 结论             | 本方法       |
| ---------------- | -------------- | --------- |
| 同 SNI、换 IP 结果不同  | **IP 级封锁**     | ✅ 有效      |
| 同 IP、换 SNI 被 RST | **域名级（SNI）封锁** | ❌ 无效，只能代理 |

**量具提醒**：UA3F 同时挂在 `mangle OUTPUT` 上（`-A OUTPUT -p tcp -j UA3F_OUTPUT`），路由器本机跑 `curl` 量到的 `%{time_connect}` 恒在 0.5 ms 量级，那是到 UA3F 的距离。判读只看 `rc` 与 `%{time_appconnect}`。

部署（脚本 `scripts/edge-dns.sh`，示例配置 `scripts/edge-dns.conf.example`）：



```
cp scripts/edge-dns.sh /usr/libexec/edge-dns.sh && chmod 755 /usr/libexec/edge-dns.sh
cp scripts/edge-dns.conf.example /etc/edge-dns.conf   # 按上面的测试结果填种子候选
touch /etc/edge-dns.hosts /etc/edge-dns.state /etc/edge-dns.pool   # 池子首轮由脚本用 conf 候选播种
uci add_list dhcp.@dnsmasq[0].addnhosts='/etc/edge-dns.hosts'
uci commit dhcp
/etc/init.d/dnsmasq reload                            # 生成新配置
( crontab -l 2>/dev/null | grep -v '/usr/libexec/edge-dns\.sh'
  echo '* * * * * /usr/libexec/edge-dns.sh' ) | crontab -   # 每分钟唤醒，按每域名 60–300 秒自适应节拍探测（先清旧行，重复执行也只有一条）
/etc/init.d/cron restart
EDNS_DRY=1 /usr/libexec/edge-dns.sh                    # 干跑：落点前移到 /tmp/edge-dns/dry，不碰线上
/usr/libexec/edge-dns.sh                               # 实跑
```

**现场路径和默认值不一样时，不要改脚本**：写 `/etc/edge-dns.env`，脚本启动会 source 它（`EDNS_CONF` / `EDNS_STATE` / `EDNS_HOSTS` / `EDNS_POOL` / `EDNS_STATUS` 等，全部可调项见 `scripts/edge-dns.env.example`）。改脚本本身的话，下次从仓库同步就把改动冲掉了。



```
printf '%s\n' 'EDNS_CONF=/etc/wb-pin.conf' 'EDNS_STATE=/etc/wb-pin.state' \
  'EDNS_HOSTS=/etc/wb-pin.hosts' 'EDNS_POOL=/etc/wb-pin.pool' \
  'EDNS_STATUS=/tmp/dns-pin.status' > /etc/edge-dns.env
```

**五个必须知道的坑**：



1. `ubus call dnsmasq reload` 在某些固件不存在（`Method not found`），别把它当主路径。

2. `/etc/init.d/dnsmasq reload` 在配置未变时**不重读** `addn-hosts`；只有 `kill -HUP $(pidof dnsmasq)` 有效。

3. 新加入的域名可能被 dnsmasq 旧缓存压住，HUP 也改不动 → 校验失败必须 `restart` 兜底，否则会出现 "配置文件对、客户端拿到旧值"。

4. 开了 UA3F 时本机所有 TCP 都被它终结，`%{time_connect}` 只有 1–2 ms（到路由器的距离），**不能用它判断目标可达**；探针必须带 `--resolve` 发完整 HTTPS。

5. **探针必须小**：`GET 首页` / `manifest.json` 在被限速的线路上（实测 40–50 KB/s）会在超时内跑不完，被误判成 "不可达"，于是每轮重钉一次 + 一次 dnsmasq HUP，形成抖动。`probe()` 是**先 HEAD、失败再 GET 前 1 KB**，只判可达性不看状态码；超时用 `EDNS_PROBE_TIMEOUT`（默认 8 s）调。同一 IP 实测：`HEAD /robots.txt` 0.18 s，`GET /manifest.json` 6 s 超时。

**选路与池**：每个地址按「延迟 30% + 速度 70%」打分择优；hosts 写当前钉住 IP + 近期验证过的候选（多 A，默认 3600 s 内成功过的才下发）。池默认 4–16（`EDNS_POOL_MIN` / `EDNS_POOL_MAX`）；连续 3 轮全不通才解绑 + 退避 600 秒（`EDNS_FAIL_ROUNDS` / `EDNS_BACKOFF`），前两轮保持钉住旧地址不动，面板显示「异常」。DoH 默认双源，池 ≤ `EDNS_POOL_MULTI_MAX` 时随机顺序用腾讯 `doh.pub` 与阿里 `dns.alidns.com/resolve`，探到可用即短路。完整规则与池裁剪见 `reference/edge-dns.md` §3–§4。

**节拍**：cron 每分钟唤醒，每域名独立自适应 60–300 s（初始 120，稳定 +60，切换 −60，全不通压到 60）；批量探测之间用 `/dev/urandom` 真随机冷却 3–7 秒；夜间静默默认关，需要时设 `EDNS_NIGHT_QUIET=00-07`（状态标 `silent`）。锁超过 10 分钟视为残留自动清理。

**面板联动**：脚本每轮写 `$EDNS_STATUS`（默认 `/tmp/edge-dns.status`，每行一个 JSON），监控面板直接读它，只显示状态：



| 状态         | 面板      | 含义                                               |
| ---------- | ------- | ------------------------------------------------ |
| `pinned`   | `正常`（绿） | 当前钉住的地址探测通过                                      |
| `failing`  | `异常`（黄） | 新旧候选全不通，但还没到连续阈值，仍钉着旧地址（悬停看「新旧 N 个 IP 全不可达 qwq」） |
| `unpinned` | `直连`（红） | 已解绑，回落上游解析（并退避）                                  |
| `silent`   | `静默`（灰） | 夜间静默，本轮未探测                                       |
| `offline`  | `无网`（灰） | 前置闸判非 `online`，本轮未探测                             |

**别在面板上显示 "几个 IP 可达"**。这个分母只有两种取值方式，两种都是坏信息：探全部候选 → 每轮多花 3–4 次请求，

在限速线路上还更容易把 "慢" 判成 "死"；短路探测（找到能用的就停）→ 稳态恒为 `1/1`，用户会读成 "只剩一个 IP 可达"，

而实测同一时刻多数候选地址都是通的。要明细就手工探一轮，命令见 `reference/edge-dns.md` §5。

**唯一的例外是全不通那一轮**：这一轮没有可短路的目标，所有候选必然都被探过，所以 "实探数" 是真值、不是被压扁的分母，

才允许显示成「新旧 N 个 IP 全不可达 qwq」。字段是状态行里的 `c`，只在 `st=failing` 时有值。

在 "没调阈值" 和 "到底试了几个" 之间，面板只回答后者 ——"还差几轮" 仍留在日志里（`all candidates failed (n/3)`）。

**客户端侧还有三个隐形坑**（第二个解析器绕过钉住、加速器的 DNS 优选覆盖、IPv6 DNS 白等 2 秒），

以及故障注入测试和回滚命令，见 `reference/edge-dns.md` §9–§11。

### 选做 E：现场卫生 —— 把 "装过但没用" 的东西收掉

一台跑了大半年的路由器，真正拖后腿的往往不是主链路，是这些沉积物。**每一条都只读就能查，删之前先看一眼。**

**① 装了但根本没在跑的服务**（有 `rc.d` 链接、有 uci 配置、没有进程）：



```
for s in mosdns zerotier tailscale shadowsocks-libev miniupnpd msd_lite nettest wechatpush; do
    printf '%-20s link=%s proc=%s\n' "$s" \
      "$([ -e /etc/rc.d/S??$s ] && echo Y || echo n)" "$(pidof $s || echo -)"
done
ubus call service list '{}' | grep -E '^\s{1,8}"[a-z0-9_-]+": \{$'
```

`ubus` 里只剩一个名字、`instances` 是空对象的，就是 "开机跑一遍就退" 的。要么 `disable`、要么查为什么起不来 ——**别让它们留着冒充 "已部署"**。

一次收掉（只删 `rc.d` 符号链接，不卸载、不动二进制；想恢复 `enable` 一条就行）：



```
for s in mosdns tailscale zerotier shadowsocks-libev miniupnpd msd_lite p910nd wechatpush nettest; do
    [ -x /etc/init.d/$s ] || continue
    if ls /etc/rc.d/S[0-9]*$s >/dev/null 2>&1; then
        /etc/init.d/$s disable >/dev/null 2>&1 && echo "disabled $s"
    else
        echo "skip     $s（本来就没启用）"
    fi
done
ls -1 /etc/rc.d/ | sed 's/^[SK][0-9]*//' | sort -u | head -40   # 复查还剩哪些 S 链接
```

`install.sh` 里也是同一个列表（`IDLE_SVCS`），装的时候就顺手停掉。这条清单来自一台真实设备的 `ubus call service list` + `ps` 交叉比对，**不是照着包名猜的**——`miniupnpd` 停了之后 `zone_wan_input` 里那条 `-j MINIUPNPD` 会指向空链，无害。

**②&#x20;**`appfilter`**&#x20;/&#x20;**`oafd`**：关着的功能还在吃资源**



```
uci -q get appfilter.global.enable      # 0 = 功能是关的
pidof oafd                              # 但进程还在跑
```

这台固件的 `/etc/init.d/appfilter` 只负责把 `oafd` 拉起来，**不读&#x20;**`enable`—— 所以 "关了" 只是 UI 上说关了。不用它就直接收掉：



```
/etc/init.d/appfilter stop; /etc/init.d/appfilter disable
```

> 顺手纠正一个容易搞错的判断：
>
> `appfilter.global.disable_hnat='1'`
>
>  
>
> **不代表硬件加速真的被关**
>
> 。要确认看这两个：
> `cat /sys/kernel/debug/hnat/hook_toggle`
>
> （应为 
>
> `enabled`
>
> ）和 
>
> `head -6 /sys/kernel/debug/hnat/hnat_entry`
>
> （有活跃 NAPT 表项就是真在用）。
> `BIND_PPE0`
>
>  是
>
> **当前绑定条目数**
>
> ，不是累计计数，空闲时 0–20 都正常，别拿它当 "加速没生效" 的证据。

**③ 只留一套 DNS 钉住脚本**

仓库已统一为 `edge-dns.sh`（旧的 `dns-pin.sh` 已删除）。现场若还留着旧文件 / 旧任务，属于死文件或冲突源，而 "改错文件" 是这类部署最常见的翻车点：



```
crontab -l | grep -E 'dns-pin|edge-dns'                 # 谁在跑
ls -la /usr/libexec/*dns-pin* /usr/libexec/*edge-dns*   # 谁还在
rm -f /usr/libexec/wb-dns-pin.sh /usr/libexec/wb-dns-pin-v3.sh /usr/libexec/dns-pin.sh
```

同理，`/etc/edge-dns.env` 改写路径时注意**介质不是一回事**：`state` / `hosts` / `pool` 从默认的 `/etc/edge-dns.*` 换成 `/etc/wb-pin.*` 只是**改名，仍在 overlay（闪存）**，这是刻意的 ——`dnsmasq` 的 `addnhosts` 指向 `hosts` 文件，启动时文件不存在要么告警要么就没有任何钉住记录；且重启后要等一个探测轮次（最长 5 分钟）才有第一轮探测，这段窗口内所有域名都回落上游解析。

真正落在 tmpfs 的只有运行期文件：`/tmp/edge-dns/` 下的 `status` / `log` / `lock` / `sched` / `skip` / `fail` / `score` / `round` / `iv` / `vol` / `churn` 等，重启即清，失败计数归零正好等于 "重新开始数"。

写入量实测（2026-12 现场）：1.8 次重建 / 小时、单次约 1 KB（`hosts` ≈255 B + 必要时 `state`/`pool`）→ **约 45 次 / 天、50 KB / 天以内**，对 943 MB overlay 属噪声级。**不必为了省写入把&#x20;**`state`**&#x20;迁到&#x20;**`/tmp`，代价是重启后几十分钟的回落窗口。

> " 落 
>
> `/tmp`
>
>  不磨闪存 "这句话只适用于 panel 的 JSON 和运行期文件。别把它写成"edge-dns 的 state 在 /tmp"—— 默认值本来就是 
>
> `/etc/edge-dns.*`
>
> 。

**④ 抓包与临时文件：最占内存的往往是&#x20;**`/tmp`**&#x20;里忘了删的 pcap**



```
du -sh /tmp/* 2>/dev/null | sort -rn | head -10        # busybox 的 sort 没有 -h，用 -rn
ls -la /tmp/*.pcap* /tmp/*.log 2>/dev/null
cat /tmp/*.pid 2>/dev/null                             # 抓包进程还在吗（不在就是废弃物，直接删）
```

`/tmp` 是 tmpfs，**占的是 RAM**：一份 27MB 的 pcap 就等于少 27MB 可用内存，重启才释放。抓包脚本（`tcpdump -C 10 -W 4`）写满 4×10MB 就停，但文件会留在那儿。

`/root/ipid` 这类 "一次性实验" 的产物在闪存上，不会自己消失 —— 不留就删。



```
rm -f /tmp/mid-*.pcap* /tmp/midcap.* /tmp/midlogread.* /tmp/midstate.log
rm -rf /root/ipid
```

**⑤ 这台设备的 busybox 没有&#x20;**`stat`

`stat` 找不到时 `$(stat -c %Y f 2>/dev/null || echo 0)` 会安静地返回 `0`，算出来的 "年龄" 永远是 "从 1970 年到现在"。任何 "用目录 mtime 判断锁是否过期" 的写法都会因此恒判过期、互斥形同虚设。要时间戳就写文件：进锁时 `date +%s > "$LOCK/ts"`，判断时读它。



```
command -v stat || echo "没有 stat：别用 mtime 做过期判断"
```

**⑥ 备份文件：最多只留两份，多的一律删除**

任何备份——脚本备份（`/usr/libexec/*.bak*`、`/etc/init.d/*.bak*`）、配置备份（`/etc/config/*.bak*`）、手工改名的 `*.bak` / `*.bak-日期`——同一份文件**最多保留两份**，超出的一律删除，永远只留最新的两份。每次新建备份前先看一眼目录，超过两份就先删旧的。

```
ls -lt /usr/libexec/*.bak* /etc/init.d/*.bak* /etc/config/*.bak* 2>/dev/null   # 按时间看，同一目标只留最新两份
```

`/etc/config/network.bak.*` 这类配置备份是本地回滚点，不要全删——按上面的上限留最新两份；`network.good` 这种没有时间戳的固定回滚点不算备份，别动。

### 选做 F：2.4G 做备用出口（手机热点 / 另一台 AP 当备份上行）



* (作者未实装此功能)\~\~ 第 4 步已经把 "没有备用出口" 定成常态，因为一份实机审计证明了：一个 "名义上存在、实际上从没连上过" 的备用出口，比没有更危险 —— 它会诱使看门狗去删唯一默认路由。\~\~ 这一章讲的是**真要做的话，怎么做到不出事**。

#### F.1 什么时候值得做



| 情况                                                    | 结论                                             |
| ----------------------------------------------------- | ---------------------------------------------- |
| 宿舍里有一台**常开**的路由器 / 热点，你知道它的 SSID 和密码，且它自己走的是流量卡或另一条宽带 | 值得做，但要接受下面的代价                                  |
| 手机热点，人在才开                                             | **别做**。它 90% 的时间不在，看门狗会把 "它不在" 当成 "可以摘主路由" 的理由 |
| 只想 "断网时别彻底没网"                                         | 先看 §4.1：单出口 + 老老实实报错，比一个假的备份出口安全               |

#### F.2 硬件前提（ / MTK 原厂驱动）

这台机器是**双频双并发**，两个频段各自都能同时跑 AP + STA：



| 射频         | AP 口   | STA 口     | 说明                     |
| ---------- | ------ | --------- | ---------------------- |
| 2.4G（`b0`） | `ra0`  | `apcli0`  | 选做 B 的透明 AP 就占着 `ra0`  |
| 5G（`b1`）   | `rax0` | `apclix0` | 5G 做 STA 时，5G AP 与它同信道 |

先确认现状（**不要凭型号猜**）：



```
iwinfo | grep -E '^[a-z]|Mode|ESSID'      # ra0/rax0=Master，apcli0/apclix0=Client
iwconfig apcli0                            # Not-Associated = 现在没连任何东西
ls /etc/wireless/*/                        # MTK 原厂驱动的配置在 .dat，不在 uci wireless
```

> `uci show wireless`
>
> **&#x20;是空的，这很正常。**
>
>  MTK 原厂驱动不读 uci，改 WiFi 要改 
>
> `.dat`
>
>  再 
>
> `wifi reload`
>
> 。

**关键约束：同一个射频的 AP 和 STA 必须同信道。** `ra0` 当前在 ch1（2.4G），而手机热点多半在 ch6/ch11。STA 连上去时驱动会把整个 2.4G 射频切到热点那个信道，**挂在&#x20;**`ra0`**&#x20;上的客户端会集体重连一次**；如果 `.dat` 里把 `Channel` 写死成 ch1，STA 也可能根本连不上。所以要么把 `Channel=0`（自动跟随），要么手工对齐。

#### F.3 步骤一：打开 STA（`ApCli*` 五件套）



```
# 2.4G 的那份 dat（b0）；5G 是 b1，文件名按机型可能是 .dat / .b0.dat
DAT=$(ls /etc/wireless/*/*dbdc*b0*.dat 2>/dev/null | head -1); echo "$DAT"
cp "$DAT" "$DAT.bak.$(date +%s)"

sed -i \
  -e 's/^ApCliEnable=.*/ApCliEnable=1/' \
  -e "s|^ApCliSsid=.*|ApCliSsid=YOUR_BACKUP_SSID|" \
  -e 's/^ApCliAuthMode=.*/ApCliAuthMode=WPA2PSK/' \
  -e 's/^ApCliEncrypType=.*/ApCliEncrypType=AES/' \
  -e "s|^ApCliWPAPSK=.*|ApCliWPAPSK=YOUR_BACKUP_PASSWORD|" \
  -e 's/^Channel=.*/Channel=0/' \
  "$DAT"

wifi reload            # 会断 WiFi 十秒左右；有线不受影响
```

要连的是 **WPA3 热点**就把 `ApCliAuthMode` 改成 `WPA3PSK`、`ApCliEncrypType` 改 `GCMP`（`iwinfo apcli0` 那行 `Encryption:` 会告诉你驱动支持什么）。BSSID 不确定就留空，让驱动自己扫。

**验证（做不到这三条，后面全部不要做）：**



```
iwconfig apcli0 | grep -E 'ESSID|Access Point|Link Quality'   # 要 Associated + 信号非 0
```

#### F.4 步骤二：建第二个出口（`metric 20`）



```
uci set network.wan=interface
uci set network.wan.proto='dhcp'
uci set network.wan.device='apcli0'
uci set network.wan.metric='20'          # 只在 campus 不可用时才被选中
uci set network.wan.hostname='*'
uci commit network

uci add_list firewall.@zone[1].network='wan'
uci commit firewall
/etc/init.d/firewall reload
/etc/init.d/network reload               # 5–15 秒，会断网，挑没人在用的时候
```

#### F.5 步骤三：证明 "它真的能出去"（本章的核心）



```
ubus call network.interface.wan status | grep -E '"up"|"address"|"nexthop"'
ip route show default                     # 应该看到两条：campus(0) 和 apcli0(20)
# 用备份口单独发一次请求：把它自己的 IP 当源地址
BIP=$(ip -4 addr show apcli0 | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -1)
curl -s -m 8 --interface "$BIP" -o /dev/null -w 'backup_probe=%{http_code}\n' \
     http://connectivitycheck.platform.hicloud.com/generate_204
```

`backup_probe` 必须是 `204`（备选端点也可以，只要不是 `000`）。**只看到 "有 IP、有路由" 不算数**—— 热点的 "已连接但没流量"（没有 SIM 流量、需要网页认证、限速为 0）在这一步全都现形。

#### F.6 步骤四：只有 "备份确实在" 时才允许回退（条件回退）

把第 4 步的只读看门狗**有条件地**升回 "能摘路由"，但加一条硬前提：**先确认备份口自己有地址、有默认路由**。做不到就退回只读模式，不动路由。



```
# 追加到 campus-guard.sh 顶部
BACKUP_IF=${BACKUP_IF:-apcli0}

backup_usable() {
    local bip
    bip=$(ip -4 addr show dev "$BACKUP_IF" 2>/dev/null \
          | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -1)
    [ -n "$bip" ] || return 1
    ip route show default 2>/dev/null | grep -q "dev $BACKUP_IF" || return 1
    # 最后一道：真的能出去（这一步多花 3 秒，换掉一次全网断）
    [ "$(curl -s -m 6 --interface "$bip" -o /dev/null -w '%{http_code}' \
         http://connectivitycheck.platform.hicloud.com/generate_204)" = "204" ]
}
```

然后把主循环里 "标 degraded" 那一支换成（2026-12-22 起这一支的定性收进了 `mark_failure`，改之前先读函数里的注释）：



```
        *)
            dead=$((dead + 1))
            if [ "$dead" -ge "$DEAD_LIMIT" ] && [ "$DEGRADED" != 1 ]; then
                if backup_usable; then
                    gw=$(ubus call network.interface.campus status 2>/dev/null \
                         | sed -n 's/.*"nexthop": "\([0-9.]*\)".*/\1/p' | head -1)
                    [ -n "$gw" ] && ip route del default via "$gw" dev "$CAMPUS_IF" 2>/dev/null
                    DEGRADED=1; echo degraded > "$STATE"
                    log "FAILOVER: campus down, backup $BACKUP_IF takes over"
                else
                    # 备份不可用：只标记，绝不删唯一默认路由
                    DEGRADED=1; echo degraded > "$STATE"
                    log "DEGRADED: campus down and backup $BACKUP_IF NOT usable; routes untouched"
                fi
            fi
            ;;
```

恢复分支（探测回 204 / 302）里补一句把主路由放回去：



```
            if [ "$DEGRADED" = 1 ]; then
                gw=$(ubus call network.interface.campus status 2>/dev/null \
                     | sed -n 's/.*"nexthop": "\([0-9.]*\)".*/\1/p' | head -1)
                [ -n "$gw" ] && ip route replace default via "$gw" dev "$CAMPUS_IF" 2>/dev/null
                DEGRADED=0; rm -f "$STATE"
                log "RECOVERED: campus uplink is primary again"
            fi
```

**这三行是整个方案的安全性所在**：`backup_usable` 为假时，脚本宁可什么都不做 —— 因为你已经知道 "删了唯一默认路由" 长什么样了（§4.1）。

#### F.7 回滚



```
uci -q delete network.wan; uci -q commit network
uci -q del_list firewall.@zone[1].network='wan'; uci -q commit firewall
sed -i 's/^ApCliEnable=.*/ApCliEnable=0/' "$DAT" && wifi reload
/etc/init.d/firewall reload; /etc/init.d/network reload
```

#### F.8 已知代价（做之前先认）



* **2.4G 只剩一个信道**：AP 和 STA 共用，切信道时 `ra0` 上的客户端会重连；2.4G 吞吐本来就只有百兆级，做上行会更挤。

* **手机热点做备份 = 限速 + 掉线**：运营商热点可能有限速、锁屏断流，`backup_usable` 会频繁判假，结果是 "看着配了、实际从没接管过"—— 这正是第 4 步被删掉的那个假象。

* **多 MAC 风险**：备份口出去的是路由器自己的 MAC，与校园网无冲突；但如果 2.4G 客户端同时桥在 `br-campus`（选做 B），校园交换机看到的 MAC 数不变，反而更安全。

* `network reload`**&#x20;会把主路由加回来**：netifd 重载后 campus 的 metric 0 默认路由会回来，看门狗下一轮重新判定 —— 至少闪断一次，属正常。

* **别用它做负载均衡**：两条 default 路由不会分流，只有 metric 决定优先级。"双出口" 在这里只等于 "备份"。

### 选做 G：CA 信任库更新与撤信（更新根证书 / 撤信 emSign）

只影响**路由器自己发起**的 HTTPS（`edge-dns.sh` 的探测、DoH、手工 `curl` / `wget`），不影响手机电脑（它们用自己的信任库）。探测全正常时也值得做：旧 bundle 里的根会陆续过期，钉住域名换到新根时 `curl` 校验失败会被 `edge-dns.sh` 当成 "这个 IP 不可达"，进而误判、换 IP 甚至解绑。**全程不断网，不需要重启任何服务。**

**先看版本**（版本号里的日期 > 18 个月就该更新）：



```
opkg list-installed | grep -E '^ca-(bundle|certificates) '
grep -c 'BEGIN CERTIFICATE' /etc/ssl/certs/ca-certificates.crt
```

**更新**：优先 `sysupgrade`；不能刷机就 sideload 新版 `ca-bundle` / `ca-certificates`（`Architecture: all`，不挑架构）。老分支（如 21.02）的软件源多半已 404（`opkg update` 走不通），去较新的 ImmortalWrt `releases/packages-24.10/<arch>/base/` 取 `.ipk`（25.12 起是 `.apk`，opkg 不认；23.05 的包更旧，只能备选）：



```
# 1) 备份（回滚用）：打包整个 /etc/ssl，并拉回本地留一份（/tmp 重启即清）
tar -czf /tmp/ssl-certs-bak-$(date +%Y%m%d).tgz -C /etc ssl

# 2) 上传两个 ipk 到 /tmp 后本地安装（不走源，依赖只有 libc，不需要 --force-depends）
opkg install /tmp/ca-bundle_<版本>_all.ipk /tmp/ca-certificates_<版本>_all.ipk
```



* 新版 ipk 与 21.02 的 opkg 兼容（标准 `debian-binary + control.tar.gz + data.tar.gz`，无 conffiles，`postinst` / `prerm` 是默认脚本），装完直接覆盖文件。

* 装完根数可能比旧版**少**（Mozilla 在 2025–2026 清理了一批老根：Entrust、DigiCert 老根、AAA 等），属正常；被删的旧根只影响路由器本机出站，当前在用的探测目标实测都正常。

* 已启动的长驻程序（Go 写的代理 / 穿透工具等）在启动时就把证书池读进内存：更新不会让它们报错，新根要等它们下次重启才生效，不必为此重启。

* 若旧包文件里有已被手工删掉的证书（例如之前撤信删过的），opkg 清理旧文件时会报 `unlinking ... failed: No such file or directory`，属正常；看最后有 `Configuring ...` 且 `rc=0` 即可。

**撤信 emSign（每次更新后都要复查）**：新版包仍带 emSign 根（2026-10 的 eMudhra/emSign 事件），升级会把它们装回来 —— 不重跑撤信，之前的止血就白做了：



```
# 1) 先确认锚点是谁 —— 不要 grep PEM，base64 里没有可读名字
openssl crl2pkcs7 -nocrl -certfile /etc/ssl/certs/ca-certificates.crt \
  | openssl pkcs7 -print_certs -noout | grep -i emsign

# 2) 干跑 → 执行（自动备份 bundle，可重复执行；会删匹配的 .crt 及 hash 软链）
sh tools/distrust-ca.sh emSign
sh tools/distrust-ca.sh emSign --apply

# 3) 验证：bundle 里 emSign 计数应为 0，且证书校验必须失败
openssl crl2pkcs7 -nocrl -certfile /etc/ssl/certs/ca-certificates.crt \
  | openssl pkcs7 -print_certs -noout | grep -c '^subject=.*emSign'   # 期望 0
curl -sS https://dv-g3b-emudhra.we-have-a-problem.com/                # 必须失败
```

**两条红线**：**不要手工往&#x20;**`/etc/ssl/certs`**&#x20;塞来路不明的根证书**；**不要轻易给 UA3F 开&#x20;**`--mitm`—— 那等于自己造一张 CA，所有终端都要信任它。

**别为了 "干净" 去删交叉签名的老根**（如 `AAA Certificate Services`）—— 半个互联网挂在它下面。

经它签发的中间 CA 只能等 CA 自己吊销，OpenSSL 默认不查 CRL，这种情况如实记为已知风险。

固件升级或重装 `ca-bundle` 会把证书装回来，升级后复查一次。

**回滚**：`tar -xzf /tmp/ssl-certs-bak-<日期>.tgz -C /` 覆盖回 `/etc/ssl` 即可（本地那份备份长期有效）。

## 验收清单

先在隔离的测试 LAN 验证以下三种状态，勿在用户正在使用的网络上强制退出认证。



* [ ] 未认证且面板可用时，从 LAN 客户端打开普通 HTTP 网页，`302` 的目标仅含路由器 LAN 地址和 `/monitor/`。HTTPS、QUIC 和其他外发流量被丢弃。路由器管理仍可用。

* [ ] 未安装面板、采集停止或跳转端口不可用时，待下一轮检查后重试。HTTP 也应超时，无 `Location`，外网侧看不到测试流量。再检查已有连接、备用 WAN 和重载后的行为。

* [ ] 校园口恢复在线且本机处理正常后，`sh /usr/libexec/disguise-gate.sh status` 显示 `rules: ok`、`auth: online`、`gate: open`。新建 HTTP 连接不再跳转。

* [ ] `generate_204` = 204

* [ ] `ip route show default` 首条是校园口

* [ ] `https://www.baidu.com` 200

* [ ] `pgrep -f campus-drcom`、`campus-guard`、`ua3f` 都在

* [ ] `iptables -S FORWARD | grep 3544` 有 DROP

* [ ] 闸门已开时，内网设备访问门户端口被拒绝，路由器访问同一地址仍有响应。门户的 `RETURN` 规则应排在透明代理入口之前。

* [ ] 抓包：单一源 IP、TTL 全 64、SYN 无 TS

* [ ] `zone_wan_input` 结尾是 `src_REJECT`，`0.0.0.0` 上无管理端口暴露（选做 A）

* [ ] `network.campus.hostname='*'`，`ip maddr show dev <WAN>` 不含 `224.0.0.251`

* [ ] `ca-bundle` 版本日期不超过 18 个月，`/etc/ssl/certs` 里没有手工塞进去的根证书（选做 G）

* [ ] 已知被攻破的 CA 已撤销：`curl https://dv-g3b-emudhra.we-have-a-problem.com/` 必须**失败**（选做 G）

* [ ] **已向用户说明剩余破绽**（UDP / HTTPS SNI / IPv6 / TLS 指纹 / 并发规模，见 `README.md` §5.1），不要让用户误以为已经 "隐身"

* [ ] 若做了 AP 模式（选做 B）：`l3_device=br-campus`、成员含 `eth0.2 ra0`、桥后 macvlan 能拿到校园 IP、`netguard`**&#x20;不存在**（`ls /etc/init.d/netguard` 应报 No such file）

* [ ] 若装了监控（选做 C）：`/cgi-bin/monitor` 返回 200 且 JSON 里 `up` 在变化，`monitor-daemon` 的 CPU 时间不疯涨（没空转）

* [ ] **凭据**：`ls -l /etc/config/campus-drcom` 是 `-rw------- root root`（`uci commit` 之后再确认一次）；`ps w | grep -c 'passwd='` 为 0；`monitor-health.sh` 的 `cred` 为空（第 8 步）

* [ ] 若装了监控（选做 C）：**方向核对过**—— 播放视频时 "无线 5G 下行" 和 "WAN 下行" 应同时上涨，而不是只有 "上行" 涨

* [ ] 若做了 DNS 钉住（选做 D）：`nslookup <host> 127.0.0.1` 返回当前钉住 IP（多 A：还含近期验证过的候选），客户端查同一域名结果一致

* [ ] 若做了 DNS 钉住（选做 D）：`/monitor/` 的 DNS 钉住卡与 `cat /tmp/edge-dns.status`（或 `EDNS_STATUS` 指向的文件）一致；断网域名显示红色 `直连` 而不是继续装成绿

* [ ] 若做了 DNS 钉住（选做 D）：注入不可达 IP 后能在**下一个探测轮次**（60–300 秒）内自愈；**单轮全不通不会立刻解绑**（面板显示黄色 `异常`，`n` 递增），连续 3 轮才变红 `直连`，且只解绑该域名

* [ ] 若做了 DNS 钉住（选做 D）：`cat /etc/edge-dns.pool` 每个域名 4–16 个地址（`EDNS_POOL_MIN`–`EDNS_POOL_MAX`）；抖动域名的池子会变大、稳定域名的池子会缩到 4 个后停住

* [ ] 若做了 DNS 钉住（选做 D）：改动前做过 `sysupgrade -b` 备份，并验证过 `sysupgrade -r` 能恢复

* [ ] **已告知用户**：每天 00:00 会被统一踢下线一次，属正常，脚本 ≤60s 自动重登（若开了夜间静默则要等静默结束）

* [ ] 若学校属于 "认证成功但外网不通" 的隐蔽宵禁型：夜间 `cat /tmp/campus-guard.state` 为 `curfew`、`sh /usr/libexec/net-state.sh -g` 输出 `curfew`，面板横幅写 "已认证但外网不通（疑似隐蔽宵禁）"；外网恢复后标记自动清除

* [ ] 断电重启后以上全部自动恢复

* [ ] 若装了黑匣子：`sh /usr/libexec/wb-blackbox.sh disk` 输出的目录，就是电脑上挂载点能看到的那一层（不是高一层的磁盘根）

## 回滚

`--switch` 失败时，安装脚本会尝试恢复试切前的 `metric` 和 `defaultroute`，原先未设置的选项会删除。新建的 `campus` 接口会保留，默认路由仍关闭。此操作不撤销服务安装、计划任务或防火墙修改。

**仅切回原 WAN 不会恢复客户端转发。** 校园口不再是默认出口时，闸门会继续阻断 LAN 外发。安装失败也可能保留暂停标记。

如需恢复原网络，先保留有线 LAN 管理通道并断开校园出口，确认原 WAN 可用。对照安装前的备份恢复网络、防火墙、计划任务和服务配置。用 `ip -4 route show default` 核对出口，分别检查路由器和客户端能否联网。不要靠清空防火墙规则或强制放行来恢复联网。

## 绝对不要做



* **没告知用户就做会断网的操作**（`ua3f restart`、`network reload`、改桥、重启路由器；见开头「操作纪律」）

* 把每天 00:00 的踢下线当成故障去重启 `ua3f` / `network`（下一轮会自己重登）

* 在没确认是 "整夜断网" 的情况下打开夜间静默（会让人整夜掉线）

* 在没有看门狗时把校园口设为唯一默认出口

* 让看门狗去 `ip route del` 默认路由（没有备用出口时，那等于自己制造断网）

* 在已认证状态下反复强制登录（门户会 503，并可能风控）

* 用 `ping 1.1.1.1` 判断认证状态

* 在没确认 `ra0` 存在时用 `rc.local` 关 WiFi

* 修改用户的账号密码、SSH/LuCI 认证配置

* 恢复出厂设置（配置全丢）

## 友情链接



* **UA3F**（核心组件）：[https://github.com/SunBK201/UA3F](https://github.com/SunBK201/UA3F)

* **UA3F Releases**（下载 ipk/apk，注意后缀与架构）：[https://github.com/SunBK201/UA3F/releases](https://github.com/SunBK201/UA3F/releases)

* **OpenWrt**（上游、Wiki、硬件支持）：[https://openwrt.org/](https://openwrt.org/)

* **OpenWrt 固件选择器**（买设备前查是否有官方支持）：[https://firmware-selector.openwrt.org/](https://firmware-selector.openwrt.org/)

* **ImmortalWrt**（国内常用分支）：[https://immortalwrt.org/](https://immortalwrt.org/)

* **ImmortalWrt 下载**（建议 24.10+，自带 nftables）：[https://downloads.immortalwrt.org/](https://downloads.immortalwrt.org/)

* ’隐宵禁‘ 的内容来自 [QinJackson](https://qinjackson.github.io/posts/campus-network-openwrt/#561-%E5%85%88%E5%88%A4%E6%96%AD%E4%BD%A0%E4%BB%AC%E5%AD%A6%E6%A0%A1%E5%B1%9E%E4%BA%8E%E5%93%AA%E4%B8%80%E7%A7%8D) ，已获得原作者授权，此部分内容禁止商用

> 本文由 DeepSeek Flsh 1017/1214 协助整理。若门户改版导致参数变化，先看 
>
> `reference/portal-protocol.md`
>
>  的抓包证据，再重新抓一次 302 的 Location。