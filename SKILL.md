---
name: guanghang-campus-network
description: 在 OpenWrt/ImmortalWrt 上为广航（广州航海学院）校园网做自动认证、双出口回退与防共享检测（Dr.COM webauth + UA3F）。当用户提到广航校园网、Dr.COM 认证、UA3F 崩溃、路由器认证后断网，或内网设备能打开 1.1.1.1:8888 门户页/被人抢认证时使用。
---

# 广航校园网自动认证（OpenWrt）

本 skill 是**可执行手册**：面向一台已能 SSH 的 OpenWrt/ImmortalWrt 路由器，把广航校园网的 Dr.COM 认证、双出口回退、UA3F 反检测一次性配好。
部署命令、验证、回滚、纪律全在这里；`README.md` 只讲原理、实测结论与踩坑记录；脚本在 `scripts/`。

## 操作纪律（先读：违反一次就可能让人当场断网）

- **任何会中断转发/认证的动作，执行前必须先告知用户并取得同意**，并说清三件事：会断多久、为什么必须现在做、怎么回退。
- **能不停机验证的，别用重启验证**：改完只 `firewall reload` → 看规则计数（`iptables -L <链> -v -n`）→ 从客户端 `curl` 一次，足够证明生效；"重启后是否保持"这类问题等用户离开或明确同意再做。
- 用户正在用网时（在跟你对话、在下载、在上课）默认不动；先约时间。

| 动作                                             | 会断多久                 | 要求                                                                      |
| ------------------------------------------------ | ------------------------ | ------------------------------------------------------------------------- |
| `/etc/init.d/ua3f restart`                       | 数秒起；重建失败就一直断 | 先问"现在能断吗"，得到明确同意再动                                        |
| `/etc/init.d/network reload`、改 `network`、改桥 | 5–15 秒，可能丢默认路由  | 同上；改前先 `cp /etc/config/network /etc/config/network.bak.$(date +%s)` |
| `/etc/init.d/firewall reload`                    | 通常 <1 秒，规则写错就断 | 同上；改前 `uci show firewall > /tmp/fw.bak`                              |
| 改 WiFi `.dat`、重启 WiFi、重启/断电路由器       | 30 秒–2 分钟             | 确认用户不在下载/开会/考试                                                |

**真断了怎么办**：立刻给可粘贴的恢复命令（先 `firewall reload`、UA3F 没跑才拉起、再 `curl` 验证），并说明是自己哪一步导致的；不要等用户来问。

> 出处：2026-12 在实机上为了验证"UA3F 重启后规则顺序是否保持"，当着用户的面执行了 `ua3f restart`，用户当场掉线并切到手机流量。**结论：这类验证等用户同意或离场后再做。**

## 提交纪律（每次 commit 前必做）

**这个仓库是公开的（`github.com/Li-Hikinghat/gh-campus-network`），提交即公开，而且 git 历史不可撤回。** 一次疏忽，真实参数就永久留在 `git log` 里；事后改工作区**没用**，只能重写全部历史 + `force push`，GitHub 上旧对象还可能被缓存。

提交前逐条过：

| 类别             | 占位写法                                | 真实值绝不能进                   |
| ---------------- | --------------------------------------- | -------------------------------- |
| 楼栋 VLAN        | `<楼栋VLAN>`                            | 四位数字，每栋不同               |
| 校园网 IP        | `10.x.x.x`、`10.x.x.1`、`<探测IP>`      | DHCP 段、网关、解析到的探测地址  |
| 设备/芯片        | `<soc>.dbdc.b0.dat`、`MTK Filogic 系列` | 具体型号、整机型号               |
| 挂载点           | `/mnt/disk`                             | 含房间号/姓名的共享盘名          |
| 账号密码         | `<账号>`、`<密码>`                      | 手机号即账号，绝不写入           |
| 客户端 IP / MAC  | `10.x.x.x`、`aa:bb:cc:dd:ee:ff`         | 本人或同网段同学的               |
| 本机路径         | —                                       | `C:/Users/<name>`、`D:/file/...` |
| 令牌/私钥/身份证 | —                                       | 任何形式                         |

**注意：真实值本身也不能写进文档**，哪怕是以"举例说这里曾经是 xxx"的形式——那样等于又泄一次。要拦具体值，用一个**只在本地存在**的黑名单：

```sh
# 一次性：把真实值写进本地黑名单（已被 .gitignore 忽略，永不提交）
cat > .privacy-terms <<'EOF'
<把真实挂载名、VLAN、网关、芯片型号、整机型号一行一个粘进来>
EOF

# 提交前跑这两条，必须全过
python3 tools/privacy-audit.py     # 期望 CLEAN
sh tools/privacy-check.sh          # 期望 OK（同时扫暂存区和全部历史）
```

装成钩子，让它自动挡：

```sh
cat > .git/hooks/pre-commit <<'EOF'
#!/bin/sh
python3 tools/privacy-audit.py || { echo "!! 有敏感信息，提交已阻止"; exit 1; }
sh tools/privacy-check.sh || { echo "!! 命中本地黑名单，提交已阻止"; exit 1; }
EOF
chmod +x .git/hooks/pre-commit
```

**已经提交了才发现**：不要只改文件再提交一次（旧值还在历史里）。用 `git filter-branch -f --tree-filter '<替换脚本>' -- --all`，然后依次 `git update-ref -d refs/original/*` → `git reflog expire --expire=now --all` → `git gc --prune=now`，最后 `git push --force`。少任何一步，`git log --all -p | grep` 都还能搜到。

> 出处：2026-12 这个仓库把真实挂载名、楼栋 VLAN、校园网关、芯片型号、整机型号一起推到了公开仓库，最终靠 19 个提交全量重写才清掉。

## 第 0 步（最重要）：先确认这台设备"配不配"

**在动手之前先跑这一组检查。任何一项不满足，后面的步骤都会白做——要么 UA3F 装不上，要么一启动就崩，要么反检测形同虚设。**
如果是帮人选购，先用这张表筛设备；如果是已有设备，7 天退换期内验完再决定留不留。

```sh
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

| 检查结果                                              | 结论                                                                                             |
| ----------------------------------------------------- | ------------------------------------------------------------------------------------------------ |
| 有 nftables + nft_tproxy                              | ✅ 理想，UA3F 用 nft 后端，`tcpts` 也能用                                                         |
| 无 nftables 但有 `CONFIG_NETFILTER_XT_TARGET_NFQUEUE` | ⚠️ 可用，但 `tcpts`/`desync` 会依赖 NFQUEUE，仍需谨慎                                             |
| 两者都没有（本文设备就是）                            | ❌ UA3F 只能以 `tcpts=0`、`desync=0` 运行；TCP 时间戳只能靠 `sysctl net.ipv4.tcp_timestamps=0` 绕 |
| `opkg update` 大面积 404                              | ❌ 所有包只能本地 sideload，方案会麻烦很多                                                        |
| 没有独立 WAN 口 / 没有 `nft` 也没有 `iptables`        | ❌ 不建议继续                                                                                     |

附加筛选条件（避免重复踩坑）：

- **避开 MTK 原厂 SDK 固件**：没有 `/etc/config/wireless`，无线配置在 `/etc/wireless/mediatek/*.dat`，改参数要重启
- **避开"精简/加速"固件**：netfilter 模块常被裁掉，UA3F 必崩
- **避开 21.02 及更老分支**：无 nftables，软件源普遍 404
- **内存 ≥ 256MB**：UA3F 二进制 15MB，运行时还要 ipsets

## 何时使用

- 用户是广航（广州航海学院）学生，想让路由器/软路由自动登录校园网
- 认证成功后路由器断网、或校园网被"多设备检测"限制
- 每天 00:00 左右掉线一次，怀疑脚本坏了（见第 3 步：正常现象，会自动重登）
- 内网设备（手机/电脑）能打开 `1.1.1.1:8888` 门户页，担心被别人的账号"抢认证"（第 3 步末）
- UA3F 装不上 / 一启动就崩 / 反复重启
- 5G WiFi 能搜到但手机连不上超时
- 无线校园网速度低到无法使用
- 某个站点/服务时通时不通，换一个 IP 就能通（疑似 IP 级封锁，见第 11 步）

## 环境假设（先核实，不要假设）

```sh
cat /etc/openwrt_release          # ImmortalWrt 21.02-SNAPSHOT / aarch64_cortex-a53
opkg print-architecture           # aarch64_cortex-a53
cat /etc/board.json               # 找 '"wan"' → device 字段（本机 eth0.2）
swconfig dev switch0 show | grep -A2 '^Port 0:'
```

若 `opkg update` 失败（大概率，官方已删 21.02-SNAPSHOT 源），**不要重试**：所有包走本地 sideload。

若检查没问题，向用户索要路由器地址，root账户密码；同时让用户想好WIFI名字与密码，并检查这两个密码是否大于6位且大于两种字符，若不满足，则提醒用户使用skill配套 local-toolbox.html 进行生成

## 第 1 步：确认门户参数（不要抄，要抓）

未认证时触发一次跳转，拿 302 的 Location：

```sh
# 确保默认路由暂时走校园口，或给探测 IP 加一条指向校园网关的 host 路由
ip route replace <探测IP>/32 via <校园网关> dev eth0.2
curl -s -D - -o /dev/null -H 'Host: connect.rom.miui.com' http://<探测IP>/
```

期望看到：

```
Location: http://1.1.1.1:8888/webauth.do?wlanacip=1.1.1.1&wlanacname=hhxy&wlanuserip=<IP>&mac=<MAC>&vlan=<VLAN>&url=...
```

- `wlanacname` 必须是 `hhxy`（缺了会返回"未知网关"）
- `vlan` 与楼栋有关（四位数字，每栋不同，本文不写具体值），换楼要重抓
- 门户是 **Dr.COM 城市热点 BOSS**，`/eportal/portal/login` 一定 404

## 第 2 步：判断认证状态（唯一可信判据）

```sh
curl -s -o /dev/null -w '%{http_code}\n' http://connect.rom.miui.com/generate_204
# 204 = 已认证可上网；302 = 被门户劫持（需认证）；000/timeout = 链路不通
```

**永远不要用 `ping 1.1.1.1` 判断**——那是公网 DNS，通不通与门户无关，会误判。

### connect.rom.miui.com是什么？

小米 MIUI 的联网检测端点（Android 的 captive portal 检测机制），`Server: MiFE`。设计上**只回状态码、不回内容**：真通给 `204 No Content`，被强制门户拦截时给 `302`。根路径 `/` 是 404，它没有可浏览的页面。

选它当判据的理由：204/302/000 正好对应"通/被劫持/断"，而 `ping` 给不了 HTTP 层信息；国内可达（解析到 `111.13.x.x` 移动 IDC），不像 Google 的 `connectivitycheck.gstatic.com` 那样时好时坏。

局限：**它是明文 HTTP**，链路上的中间盒（校园 AC 就是）理论上能伪造 204。所以它只回答"现在能不能上网"，回答不了"TLS 层能不能到某个站点"——后者归 `dns-pin` 那套 `--resolve + HTTPS` 探针管，两者不能互相替代。

### 主备 + 统一配置（别让它变成单点）

这个端点挂了会连带出问题：`netguard` 会把"探针坏了"判成"没网"，开机时误回滚拓扑；`campus-guard` 3 次 strike 后摘掉校园默认路由。所以探测改成**主备顺序短路**，地址统一收在 UCI：

```sh
# 唯一来源。四个脚本（campus-guard / campus-drcom / wb-blackbox / netguard）都读这里
uci set wan-probe.main.check_url='http://connect.rom.miui.com/generate_204'
uci set wan-probe.main.check_url_fallback='http://connectivitycheck.platform.hicloud.com/generate_204'
uci commit wan-probe
/etc/init.d/campus-guard restart    # 长驻脚本启动时只读一次
```

判定顺序（`wan_probe_run_fallback`）：

| 主地址返回           | 动作                                                                  |
| -------------------- | --------------------------------------------------------------------- |
| `204`                | 通，**不再探备地址**                                                  |
| `302` / `200`        | 被门户劫持，**不再探备地址**（门户劫持所有 HTTP，多探一次没有新信息） |
| 其它（000/404/503…） | 这个端点自己有问题 → 探备地址，用备地址的结论                         |

任意一个给出结论就算有结论，两个都没结论才算不通。缓存按**主地址**记键，读方拿到的就是这次综合结论。

实测（把主地址指到黑洞 `127.0.0.1:9`）：缓存仍写 `url=127.0.0.1:9 code=204`，`campus-guard` 一条 strike 都没记——说明备地址真的顶上了。

> 建配置前必须 `touch /etc/config/wan-probe`。这版 uci 对"set 一个还不存在的配置"会报 `Entry not found` 而不是自动建文件（`campus-drcom` 那边也是同样的写法，别以为 `uci set` 能凭空造文件）。
>
> 旧的 `campus-drcom.main.check_url` 已废弃：两个来源并存时，一旦值不一致，缓存键就对不上，四个脚本的共享会静默失效。

## 第 3 步：装认证保活

```sh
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

**不定期 00:00 全校统一踢下线**：门户清掉所有在线会话。表现是 `generate_204` 由 204 变 302、日志出现 `still blocked after login`、`campus-guard` 可能短暂回退热点。**这是正常现象，不要排障、不要重启服务**——`campus-drcom` 下一轮（≤60s）自动重登，通常只断十几秒。向用户解释一句即可，别去动 `ua3f`/`network`。

**只有确认"整夜都登不上"才开夜间静默**（只是零点踢下线的话，见上一条，别开）：

```sh
uci set campus-drcom.main.quiet_start='0000'
uci set campus-drcom.main.quiet_end='0700'
uci commit campus-drcom
```

该时段只探测（约每 5 分钟一次）、不登录；07:00 后第一轮自动恢复认证。留空即关闭。
**代价必须跟用户讲清楚**：如果学校其实只是零点踢下线、夜里网络可用，开了静默会让人**整夜掉线**，用户会以为是脚本坏了。先观察一晚再决定。

**顺手堵住"内网设备抢认证"**（推荐）：内网设备只要能打开 `1.1.1.1:8888` 的登录页，就能在上面用别的账号再登录一次。门户按 **IP+MAC** 绑定，而网关只看得见路由器的 IP/MAC——这一下等于把会话从路由器身上抢走（或被门户判成 503/风控）。两条配合才拦得住：filter 里一条 REJECT + 一个 include 让门户流量在 UA3F 之前旁路；认证脚本走的 OUTPUT 和 `1.1.1.1` 的 53/443（Cloudflare DNS/DoH）都不动：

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

# ★ 必须：UA3F 在 mangle PREROUTING 把全部 TCP 转去 :1080，包到不了 FORWARD
cp scripts/portal-block.dsh /etc/portal-block.dsh && chmod 755 /etc/portal-block.dsh
uci set firewall.portal_block=include
uci set firewall.portal_block.type='script'
uci set firewall.portal_block.path='/etc/portal-block.dsh'
uci set firewall.portal_block.reload='1'
uci commit firewall && /etc/init.d/firewall reload
```

验证（三条一起看才算对）：路由器上 `curl -s -o /dev/null -w '%{http_code}\n' http://1.1.1.1:8888/webauth.do` 仍有 200/302；内网设备打开 `http://1.1.1.1:8888/` **立即**失败（不是转圈到超时）；`iptables -t mangle -S PREROUTING | head -3` 第一条是 `-d 1.1.1.1 ... --dport 8888 -j RETURN`。
关掉：`uci set firewall.block_portal_lan.enabled='0'; uci commit firewall; /etc/init.d/firewall reload`（会把 mangle 旁路一起撤掉）。彻底撤销：删 `firewall.block_portal_lan` 与 `firewall.portal_block` 两段、`rm /etc/portal-block.dsh`、删掉 `mangle PREROUTING` 里那条 8888 RETURN，再重载防火墙。
注意三点：只影响经路由器 NAT 的流量，第 9 步的透明 AP（二层桥）客户端不受影响；AC 地址/端口换了要同步 `dest_ip`/`dest_port`（`campus-drcom.main.acip` 一起改）；没有 UA3F 的机器上 include 仍然无害（RETURN 之后照常 REJECT）。

## 第 4 步：双出口 + 看门狗（顺序强制）

```sh
cp scripts/campus-guard.sh /usr/libexec/campus-guard.sh
cp scripts/campus-guard.init /etc/init.d/campus-guard
chmod 755 /usr/libexec/campus-guard.sh /etc/init.d/campus-guard
/etc/init.d/campus-guard enable && /etc/init.d/campus-guard start   # ★ 先看门狗

uci set network.campus=interface
uci set network.campus.proto='dhcp'
uci set network.campus.device='eth0.2'
uci set network.campus.metric='0'          # 校园主出口
uci set network.wan.metric='20'            # 热点备用
uci commit network
uci add_list firewall.@zone[1].network='campus'; uci commit firewall
/etc/init.d/network reload

ip route show default                        # campus 在前
curl -s -o /dev/null -w '%{http_code}\n' https://www.baidu.com   # 200
```

**红线：没有看门狗之前，绝对不要把 campus 设成唯一默认出口。** 曾因此全网断，只能断电重启。

看门狗逻辑：默认出口探测连续 3 次非 204/302 → `ip route del` 掉 campus 默认路由（热点接管）→ 每 30s 用 pinned 路由探测校园口，恢复 204 后自动切回。

**四个守护脚本共用一次探测**（`scripts/wan-probe.sh`）。`campus-guard`(20s)、`diag-log`(30s)、`wb-blackbox`(60s)、`campus-drcom`(60s) 原本各探一次同一个 `generate_204`，合计 420 次/小时，而结果本来就该是同一个。现在把"探"和"用"拆开：

```sh
cp scripts/wan-probe.sh /usr/libexec/wan-probe.sh && chmod 755 /usr/libexec/wan-probe.sh
```

| 角色 | 谁                                        | 调用                            | 行为                                                |
| ---- | ----------------------------------------- | ------------------------------- | --------------------------------------------------- |
| 写方 | `campus-guard`                            | `wan_probe_run_fallback URLS 6` | **每轮真探**（主备顺序）并写 `/tmp/wan-probe.cache` |
| 读方 | `diag-log`、`wb-blackbox`、`campus-drcom` | `wan_probe_shared URLS 6 25`    | 缓存 ≤25s 直接复用，过期才自己探                    |

- 参数是**地址列表**不是单个 URL：`urls=$(wan_probe_urls)`，值形如 `"主 备"`（见第 2 步）
- 缓存按**主地址**比对，不同主地址不共享（避免把 A 的结果当 B 的）
- 写方挂了 → 缓存过期 → 读方自动回落到自己探，**不会静默失效**
- 实测：缓存时间戳严格按 20s 步进（只有 guard 在写），三个读方都不再发请求
- **`campus-drcom` 只让"周期检查"共享**。两处必须真探，吃缓存会答错题：
  - `login()` 里那句 `p=$(probe)`：问的是"我刚提交的登录生效了吗"，缓存里是 20s 前的 302
  - `campus-drcom.sh once`：一次性判定，没有"上一轮"可复用
  - 其余场景和 guard 探的是同一个 URL、同一条默认路由，20s 内的结果就是同一件事
- 判定共享是否真生效：看缓存时间戳是否**严格 20s 步进**。若读方也在写，步进会变成 20/40/60 交替

装完这一套后，路由器上"持续对外探测"的进程就是下面这些（排查异常流量时按这张表对）：

| 进程               | 间隔                                      | 目标                                                                           | 用途                   |
| ------------------ | ----------------------------------------- | ------------------------------------------------------------------------------ | ---------------------- |
| `campus-guard.sh`  | 20s                                       | `generate_204`（主备顺序；主挂才探备。回退态改探校园口的 `<探测IP>` 每 30s）   | 出口看门狗（**写方**） |
| `diag-log.sh`      | 30s                                       | 复用缓存 + `<探测IP>` 走校园口 + `nslookup baidu 223.5.5.5`                     | 诊断日志（可选）       |
| `campus-drcom.sh`  | 60s（失败退避至 1800s）                   | 复用缓存（登录后确认、`once` 才真探）                                          | 认证保活               |
| `wb-blackbox.sh`   | 60s                                       | 复用缓存                                                                       | 故障取证触发           |
| `dns-pin.sh`       | cron 1min / 实跑 2–6min，00:00–07:59 静默 | 各域名 `https://<host>/robots.txt`（HEAD）                     | DNS 钉住               |
| `ntpd`             | 64s→1024s 退避                            | 腾讯/阿里/国家授时 NTP                                                         | 时钟                   |

表里的 `<探测IP>` 不是写死的地址，而是 `/tmp/campus-probe.ip` 里的缓存值。回退态下默认路由不在校园口，按域名请求会从热点出去，所以必须先拿到一个 IP、钉成 `/32` 才能从校园口发出去。规则是**缓存优先、探不通才重解析**：

| 情形 | 是否解析 |
| --- | --- |
| 有缓存，且缓存地址给出 204/302/200 | **不解析**（稳态 0 次 DNS 查询） |
| 没缓存（首次开机 / 重启后第一轮） | 解析一次，成功后写入缓存 |
| 缓存地址探不通 | 依次问 `223.5.5.5` → `119.29.29.29` → 本机 dnsmasq，成功就更新缓存，再用新地址探一次 |
| 解析全失败 | 沿用缓存旧值再探一次；只有连缓存都没有时才打印 `nodns` |

所以答案是：**不是解析一次就固定**。校园口健康时根本不解析；只有"没缓存"或"缓存地址不通"才解析，一次失败只重解析一次，不会每轮都打 DNS。缓存落在 `/tmp`（tmpfs），重启后首轮重新解析一次。

**不要写死一个 IP 兜底**。写死的地址会过期，而它失败后的表现和"校园口真断"在 `case` 里完全一样（都落进 `*)` 分支），于是脚本永远认为校园口没恢复——兜底反而变成静默单点。实测那个被写死的边缘地址已经掉出解析池（该域名现在解析到另外两个地址），是现成的例子。

**探针自己会不会挂？** 会。而且要分四种，应对完全不同：

| 故障形态                                               | 谁负责              | 恢复时间             | 不修的后果                                                                     |
| ------------------------------------------------------ | ------------------- | -------------------- | ------------------------------------------------------------------------------ |
| 进程**退出**                                           | procd `respawn`     | 秒级                 | 崩溃后没人管                                                                   |
| 崩溃**够多次**后 procd 放手                            | `probe-watchdog.sh` | ≤5 分钟              | 服务永久躺着，网络"看着正常"直到下次断网                                       |
| 进程还在但**循环卡死**                                 | `probe-watchdog.sh` | ≤5 分钟              | 门户一踢人就没救，且日志里毫无异常                                             |
| **探测端点本身挂了**（`connect.rom.miui.com` 404/503） | 主备顺序探测        | ≤20s（下一轮就切备） | 探针坏被判成"断网"：`netguard` 开机误回滚拓扑、`campus-guard` 摘掉校园默认路由 |

最后一条最阴：进程全活着、日志全正常，但判断依据本身失效了。**进程健康不等于判据健康**——这也是为什么探测地址必须有备选，且地址要能从 UCI 改（见第 2 步）。

`respawn 3600 5 5` 里的 `retry 5` 是**故意留的刹车**：一个 `while :` 循环真崩了会立刻反复崩，改成 `retry 0` 就变成每秒一次无限重启，烧 CPU 刷日志。所以 procd 负责止血，看门狗负责兜底：

```sh
cp scripts/probe-watchdog.sh /usr/libexec/probe-watchdog.sh
chmod 755 /usr/libexec/probe-watchdog.sh
( crontab -l 2>/dev/null | grep -v 'probe-watchdog\.sh'
  echo '*/5 * * * * /usr/libexec/probe-watchdog.sh' ) | crontab -
sh /usr/libexec/probe-watchdog.sh -v      # 手工查一轮
```

判据是**心跳**不是"进程在不在"——每个长驻探针每轮无条件刷新 `/tmp/<名字>.hb`（epoch 秒），`diag` 日志里 `pcage=` 就是共享缓存的年龄，用来从读方视角看写方还活着没：

- `pcage` ≤25 → 复用了缓存，写方正常
- `pcage` 明显更大 → 这行是自己探的，写方可能卡住了

默认监视 `campus-guard`(max 180s)、`diag-log`(180s)、`wb-blackbox`(420s)；要改就写 `/etc/probe-watchdog.conf`，每行 `服务名 心跳文件 最大年龄秒`。三条保护：**没 `enable` 的服务不管**（那是人主动停的）、**同一服务 10 分钟内只重启一次**（防抖动放大成风暴）、**心跳文件还没出现先等 3 轮**（刚启动的正常现象，不然会和 procd 抢着重启）。

**看门狗只解决"现在能不能上网"，不解决"昨晚为什么断"。** 装个黑匣子：

```sh
cp scripts/wb-blackbox.sh /usr/libexec/wb-blackbox.sh
cp scripts/wb-blackbox.init /etc/init.d/wb-blackbox
chmod 755 /usr/libexec/wb-blackbox.sh /etc/init.d/wb-blackbox
/etc/init.d/wb-blackbox enable && /etc/init.d/wb-blackbox start
```

只读取证：平时不写盘，出错时抓 `meta/syslog.tail(3000行)/net/fw/ubus/proc/dmesg/auth` 到 `/overlay/wb-blackbox/last`（覆盖式）。有 ≥100G 分区时再 `tar + xz|zstd|gzip` 追加到该盘，历史不删，超该盘 2% 才删最旧。`report` / `snap` / `disk` / `clear` 四个子命令。

包里的 `auth/` 是**认证失败现场**：`campus-drcom` 每次登录都把门户应答写到 `/tmp/campus-drcom.last`，而 `/tmp` 是 tmpfs、下一次登录（哪怕几小时后的成功登录）就覆盖 —— 结果只剩日志里一句 `http=200 probe=000`，永远看不到 AC 到底回了什么。所以认证没成功时它会另存 `body`（门户原始页面）+ `hdr`（`Location`/`Set-Cookie` 往往才是真正的裁决）+ `meta` 到 `/overlay/wb-blackbox/auth/`，只留最近 5 份，由黑匣子一起打包。**排查"登录成功但不放行"时先看 `auth/*.hdr` 的 `Location`。**

**必看：归档目录可能不在你能看到的地方。** 电脑上"挂载路由器盘"通常是 SSHFS/SMB 挂**盘里的某个子目录**，不是磁盘根。实例：Windows `Z:` = `\\sshfs\user@192.168.1.1`，实际根是 `/mnt/disk/share`，而脚本默认往 `/mnt/disk/wb-blackbox` 写——比挂载点高一层，用户在 Z 盘里永远看不到日志，还会误判成"没装/没生效"。

先确认挂载点对的是哪一层——拿一个你 Z 盘上能看到的文件名，到路由器上找它：

```sh
find /mnt -maxdepth 3 -name 'sample-file.7z' 2>/dev/null
# 输出 /mnt/disk/share/sample-file.7z
# → 挂载根就是 /mnt/disk/share，ARCHIVE_BASE 填这个目录
```

然后用 `/etc/wb-blackbox.conf` 指过去（只有一行，优先于自动探测）：

```sh
echo 'ARCHIVE_BASE=/mnt/disk/share' > /etc/wb-blackbox.conf
sh /usr/libexec/wb-blackbox.sh disk      # 确认输出就是挂载点
sh /usr/libexec/wb-blackbox.sh snap test # 抓一次，在电脑上应立刻看到 .tar.gz
```

同类坑：`/overlay` 是 overlayfs 的 upper 目录，SSHFS 下 `/overlay/wb-blackbox` 和合并视图里的 `/wb-blackbox` 是同一份，别以为存了两处。

## 第 5 步：UA3F（多设备共享必需）

已知约束：本机内核 `# CONFIG_NETFILTER_XT_TARGET_NFQUEUE is not set`；官方 ipk 外层是 gzip，opkg 不认；依赖 `iptables-mod-nfqueue` 装不上。

```sh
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

对于UA，不推荐填成FFF，建议用户去skill配套 local-toolbox.html 脚本或 https://useragent.buyaocha.com/ 查询自己的真实UA，再填写。

## 第 6 步：反检测收尾

```sh
echo 'net.ipv4.tcp_timestamps = 0' >> /etc/sysctl.conf   # UA3F 终结全部 TCP，出站即无 TS
sysctl -w net.ipv4.tcp_timestamps=0
cp scripts/firewall.dsh /etc/firewall.dsh && chmod 755 /etc/firewall.dsh
uci set firewall.dsh_include=include; uci set firewall.dsh_include.type='script'
uci set firewall.dsh_include.path='/etc/firewall.dsh'; uci set firewall.dsh_include.reload='1'
uci commit firewall && /etc/init.d/firewall reload
```

验证：`tcpdump -i <wan> -c 5 -nn -vv 'tcp[tcpflags]&tcp-syn!=0'` 里不应出现 `timestamp`，且 TTL=64。
IPID 无法改写（内核无 `xt_IPID`/`NET_ACT_PEDIT`），实测每条流随机，与普通手机一致，可接受。

## 第 7 步：WiFi（MTK 原厂驱动才有这些问题）

本机没有 `/etc/config/wireless`，配置在 `/etc/wireless/mediatek/<soc>.dbdc.b{0,1}.dat`（`<soc>` 用 `ls /etc/wireless/mediatek/` 看，如 `mt7622`），改完**必须重启**。

```
AuthMode=WPA2PSK        # 混合 WPA2/WPA3 会让部分手机"能搜到、连不上"
Channel=149             # 自动选信道会落到 60 等 DFS 信道，同样连不上
AutoChannelSelect=0
```

关 2.4G AP：`scripts/wifi24off.init`（等 `ra0` 出现再 `ifconfig ra0 down`）。
**不要写 `/etc/rc.local`**——执行太早，驱动还没建出 `ra0`，命令静默失败。

## 第 8 步：收敛暴露面（可选，建议做）

伪装只解决"流量像不像手机"；**上游端口扫描解决"你是不是一台路由器"**。先查一遍：

```sh
iptables -S zone_wan_input | tail -2          # 结尾是 ACCEPT 就说明 WAN 入站敞着
netstat -lntp | awk '/0\.0\.0\.0:|:::/'       # 0.0.0.0 上的服务 = 对校园网可见
uci show firewall | grep -E "input=" | head   # defaults / wan zone 的 input 策略
uci -q get network.campus.hostname            # 空 = 会上报系统名（ImmortalWrt）
```

只要 `zone_wan_input` 以 `src_ACCEPT` 结尾，就按下面全部收掉（改前先备份 `/etc/config/{firewall,uhttpd,network}`）：

```sh
uci set firewall.@defaults[0].input='REJECT'
uci set firewall.@zone[1].input='REJECT'
uci commit firewall

uci set uhttpd.main.listen_http='192.168.1.1:80'
uci set uhttpd.main.listen_https='192.168.1.1:443'
uci commit uhttpd

/etc/init.d/wsdd2 stop   ; /etc/init.d/wsdd2 disable      # WS-Discovery 会广播硬件型号
/etc/init.d/haproxy stop ; /etc/init.d/haproxy disable    # 发行版示例配置，纯占端口

sed -i '/^\[server\]/a allow-interfaces=br-lan' /etc/avahi/avahi-daemon.conf
/etc/init.d/avahi-daemon restart                          # 否则 mDNS 宣告 ImmortalWrt.local

uci set network.campus.hostname='*'                       # '*' = 不发 hostname 选项
uci commit network

/etc/init.d/firewall reload && /etc/init.d/uhttpd restart
```

**不要**删 `Allow-Ping`：手机也回 ICMP，完全不回 ping 反而更可疑。dnsmasq 仍监听 WAN IP 但已被防火墙挡住，需要的话再绑 LAN。

验证：`zone_wan_input` 结尾应为 `src_REJECT`；`0.0.0.0` 监听应消失（只剩 `192.168.1.1` / `127.0.0.1`）；`ip maddr show dev <WAN> | grep -c 224.0.0.251` 为 0。
改完确认 `probe=204`、`baidu=200`、UA3F 规则数不变。

顺手看一眼 **CA 信任库时效**（只影响路由器自己发起的 HTTPS，不影响手机电脑）：

```sh
opkg list-installed | grep ca-bundle
# ca-bundle - 20230311-1     ← 版本里的日期 > 18 个月就该考虑更新
```

更新优先靠 `sysupgrade`；不能刷机就 sideload `ca-bundle` / `ca-certificates`（`Architecture: all`，不挑架构）。
两条红线：**不要手工往 `/etc/ssl/certs` 塞来路不明的根证书**；**不要轻易给 UA3F 开 `--mitm`**——那等于自己造一张 CA，所有终端都要信任它。

**某个 CA 被攻破时要能立刻止血**（2026-10 的 eMudhra/emSign 就是这么处理的）：

```sh
# 1) 先确认锚点是谁 —— 不要 grep PEM，base64 里没有可读名字
openssl crl2pkcs7 -nocrl -certfile /etc/ssl/certs/ca-certificates.crt \
  | openssl pkcs7 -print_certs -noout | grep -i emsign

# 2) 干跑 → 执行（自动备份 bundle，可重复执行）
sh tools/distrust-ca.sh emSign
sh tools/distrust-ca.sh emSign --apply

# 3) 验证：应从 200 变成证书校验失败
curl -sS https://dv-g3b-emudhra.we-have-a-problem.com/
```

**别为了"干净"去删交叉签名的老根**（如 `AAA Certificate Services`）——半个互联网挂在它下面。
经它签发的中间 CA 只能等 CA 自己吊销，OpenSSL 默认不查 CRL，这种情况如实记为已知风险。
固件升级或重装 `ca-bundle` 会把证书装回来，升级后复查一次。

## 第 9 步（可选）：2.4G 做透明 AP，让同学各自认证

场景：校园网WiFi速度太低，无法使用，用户想把自己的路由器当 AP，让有校园账号的人连 2.4G 后**各自在门户登录**，不共享账号、不走本机 NAT/UA3F。

**先验证端口允许多 MAC**（不做这步后面全是白工）：

```sh
ip link add link eth0.2 name mactest0 type macvlan mode bridge
ip link set mactest0 address aa:bb:cc:dd:ee:55
ip link set mactest0 up
udhcpc -i mactest0 -n -q -t 3 -T 4 -s /bin/true    # 拿到 10.x.x.x 才可行
ip link del mactest0
```

拿到租约后再动手，**顺序不能反**：

```sh
# 1) 先让守进程/看门狗自适应接口（脚本已读 ubus l3_device，无需改）
# 2) 开放 SSID（.dat，必须重启生效；多数 MTK 固件 iwpriv 被禁）
sed -i 's/^SSID1=.*/SSID1=<开放SSID>/'      /etc/wireless/mediatek/<soc>.dbdc.b0.dat
sed -i 's/^AuthMode=.*/AuthMode=OPEN/'     /etc/wireless/mediatek/<soc>.dbdc.b0.dat
sed -i 's/^EncrypType=.*/EncrypType=NONE/' /etc/wireless/mediatek/<soc>.dbdc.b0.dat

# 3) 建桥
uci set network.br_campus=device; uci set network.br_campus.name='br-campus'
uci set network.br_campus.type='bridge'; uci add_list network.br_campus.ports='eth0.2'
uci set network.campus.device='br-campus'; uci commit network

# 4) 钩子 + 自动回退（这两个是硬性要求，见 pitfalls）
cp scripts/apbridge.init /etc/init.d/apbridge && chmod 755 /etc/init.d/apbridge && /etc/init.d/apbridge enable
cp /etc/config/network /etc/config/network.good      # 必须先存"已验证能上网"的那份
cp scripts/netguard.init /etc/init.d/netguard && chmod 755 /etc/init.d/netguard && /etc/init.d/netguard enable
/etc/init.d/wifi24off disable
reboot
```

验收：`l3_device=br-campus`、`br-campus` 成员含 `eth0.2 ra0`、`iwinfo ra0` 显示开放 SSID、`generate_204=204`；
再用 macvlan 挂在 `br-campus` 上跑 `udhcpc`，能拿到 `10.x.x.x` 就说明桥后面的客户端可用。

**三个必踩的坑（都已修，别改回去）**：

1. **守进程比接口早一步** → 它把"没有 IP"当失败，退避 120 秒，表现为"开机后两分钟没网"。
   必须在循环里 `if [ -z "$(iface_ip)" ]; then sleep 10; continue; fi`。
2. **apbridge 不能用 procd**：一次性任务 `exit 0` 会被反复拉起，6 次后 crash loop。用 `start() { ( ... ) & }`。
3. **必须装 netguard**：开机 3 分钟仍无网就恢复 `network.good`。否则改错一次，人不在现场就只能拔电。

回退：

```sh
cp /etc/config/network.good /etc/config/network
uci set campus-drcom.main.iface='eth0.2'; uci commit campus-drcom; uci commit network
/etc/init.d/apbridge disable
brctl delif br-campus ra0 2>/dev/null; brctl addif br-lan ra0 2>/dev/null
/etc/init.d/network reload
```

**提醒用户**：开放 SSID = 对整栋楼开放；2.4G 客户端不受 UA3F 保护（这正是 AP 模式的意义）；一旦学校做端口 MAC 绑定，2.4G 客户端会集体失效。

## 第 10 步（可选）：装一个不占资源的状态面板

用户常问"能不能看实时 CPU/温度/网速"。软件源已死，`luci-app-statistics` 装不了，**不要尝试 opkg**——用自带的 uhttpd 就能做：

```sh
# monitor/ 目录整个传上去
sh monitor/install.sh
# 打开 http://<LAN IP>/monitor/
```

结构：`monitor-daemon`（1 秒采样 → `/tmp/monitor.json`）+ `/www/cgi-bin/monitor`（CGI 吐 JSON）+ `/www/monitor/index.html`（单文件页面，无外部依赖）。

**面板有这些卡**：CPU（占用/温度/负载）、内存、系统存储、连接数、WAN（含"物理口合计"）、
LAN（对客户端方向）、无线 5G/2.4G（各自上下行）、累计流量；有 eMMC/U 盘时再加硬盘卡（读写速率、容量、健康度）。
装了 DNS 钉住（第 11 步）时还会多一张 **DNS 钉住** 卡：每域名一行（域名 · 当前地址），右侧只有状态——`正常` 绿、`直连` 红，超过 20 分钟没更新标「已过时」。

**六个必踩的坑**：

1. **不要用亚秒 sleep**：busybox 的 `sleep` 不认小数，`usleep` 往往没编进去，`timeout 0.3` 也只认整秒。
   写 `sleep 0.5` 会每次都失败 → 循环变成死转，CPU 打满且 JSON 不再更新（现象：`up` 字段卡住不动）。固定 1 秒最稳。
2. **`awk` 的 `getline var` 不拆字段**：`getline l < "/proc/meminfo"` 后 `$2` 是空的（`$0` 仍是主输入）。必须 `split(l, a, " ")` —— 否则内存永远显示 0。
3. **速率用 `/proc/uptime` 计时**，不要 `systime()`：后者整秒粒度，采样间隔 <1s 时 `dt` 会被算成 0 或 1，速度直接差一倍。
4. **CGI 要执行位、页面要能离线**：`/www/cgi-bin/monitor` 必须 `chmod 755`；页面别引任何 CDN，宿舍断网时面板就白屏了。
5. **接口方向极容易标反**（用户第一个反馈几乎都是"速度不对"）：
   - WAN（`br-campus`）：`rx` = 下行，`tx` = 上行；
   - LAN（`br-lan`）：`rx` = **客户端发给路由器（上行）**，`tx` = **路由器发给客户端（下行）**；
   - 无线（`ra0`/`rax0`）：`tx` = **AP 发给客户端（下行）**，`rx` = 客户端发来（上行）。
     三个接口的方向规则各不相同，照抄必错。实测现象：看视频时"下行 50 KB/s、上行 1 MB/s"，就是把无线 tx/rx 标反了。
6. **JSON 嵌套别写错**：`phys`/`wifi` 必须是顶层字段；曾经把它们夹在 `"net":{...}` 里面，前端取 `d.wifi` 全是 undefined，卡片一直是"—"。

**看不见的流量**：`br-campus` 只统计**经过路由**的流量。2.4G 客户端是二层桥到校园网、客户端访问路由器本机服务也是本地转发，
这些在 WAN 卡上永远是 0 或很低——所以才有独立的**无线卡**（读 `ra0`/`rax0`）和**物理口合计**（读 `eth0`，兜住 MTK HNAT/WARP 硬件加速那部分）。

**标定结果**（PC 单线程下载，IP 层 1742 KB/s）：`eth0` 2101（1.21x）、`br-campus` 1950（1.12x）、面板 1905（**1.09x**）。
即路由转发的流量面板是准的（±10%）；差很多就是"看错卡片"或"流量没走 WAN"。

**开销**：RSS ≈ 1 MB，CPU ≈ 0%。JSON 落在 `/tmp`（tmpfs），不磨损闪存。

**扩展**：采集器顶部的 `DEV`（看哪块盘的 I/O 与健康度，默认 `mmcblk0`）和 `SHARE_DIR`（要显示容量的挂载点）改一下即可套用到 U 盘/机械盘；eMMC 的 `life_time`/`pre_eol_info` 只在 `/sys/block/<dev>/device/` 存在时才显示。

## 第 11 步（可选）：DNS 钉住——把域名指到"当前能通的那个 IP"

某些站点在校园网里时通时不通，不一定是整站被封，而是**解析结果里有多个边缘 IP，只有一部分被黑洞**。
这时把 DNS 的 A 记录改写到可用的那个 IP 即可，客户端不用装任何东西。**先判定封锁层级，再动手**：

```sh
# 同一个 IP，只换 SNI（curl 的 --connect-to 可以在保持 SNI/Host 不变的前提下改目的地）
IP=203.0.113.10
for sni in target.example.com cdn.example.net; do
  curl -sS -o /dev/null --connect-timeout 5 --max-time 8 \
    --connect-to "$sni:443:$IP:443" "https://$sni/" \
    && echo "$sni OK" || echo "$sni 失败"
done
```

| 现象                   | 结论                  | 本方法           |
| ---------------------- | --------------------- | ---------------- |
| 同 SNI、换 IP 结果不同 | **IP 级封锁**         | ✅ 有效           |
| 同 IP、换 SNI 被 RST   | **域名级（SNI）封锁** | ❌ 无效，只能代理 |

部署（脚本 `scripts/dns-pin.sh`，示例配置 `scripts/dns-pin.conf.example`）：

```sh
cp scripts/dns-pin.sh /usr/libexec/dns-pin.sh && chmod 755 /usr/libexec/dns-pin.sh
cp scripts/dns-pin.conf.example /etc/dns-pin.conf     # 按上面的测试结果填种子候选
touch /etc/dns-pin.hosts /etc/dns-pin.pool            # 池子首轮由脚本用 conf 候选播种
uci add_list dhcp.@dnsmasq[0].addnhosts='/etc/dns-pin.hosts'
uci commit dhcp
/etc/init.d/dnsmasq reload                            # 生成新配置
echo '* * * * * /usr/libexec/dns-pin.sh' >> /etc/crontabs/root   # 每分钟唤醒，脚本内部按 2–6 分钟抖动节流
/etc/init.d/cron restart
DNS_PIN_DRY=1 /usr/libexec/dns-pin.sh                  # 干跑
/usr/libexec/dns-pin.sh                                # 实跑
```

**现场路径和默认值不一样时，不要改脚本**：写 `/etc/dns-pin.env`，脚本启动会 source 它（`DNS_PIN_CONF` / `DNS_PIN_STATE` / `DNS_PIN_HOSTS` / `DNS_PIN_POOL` / `DNS_PIN_STATUS`）。改脚本本身的话，下次从仓库同步就把改动冲掉了——这也是现场出现「两套脚本各写各的」的原因之一。

```sh
printf '%s\n' 'DNS_PIN_CONF=/etc/wb-pin.conf' 'DNS_PIN_STATE=/etc/wb-pin.state' \
  'DNS_PIN_HOSTS=/etc/wb-pin.hosts' 'DNS_PIN_POOL=/etc/wb-pin.pool' > /etc/dns-pin.env
```

**五个必须知道的坑**：

1. `ubus call dnsmasq reload` 在某些固件不存在（`Method not found`），别把它当主路径。
2. `/etc/init.d/dnsmasq reload` 在配置未变时**不重读** `addn-hosts`；只有 `kill -HUP $(pidof dnsmasq)` 有效。
3. 新加入的域名可能被 dnsmasq 旧缓存压住，HUP 也改不动 → 校验失败必须 `restart` 兜底，否则会出现"配置文件对、客户端拿到旧值"。
4. 开了 UA3F 时本机所有 TCP 都被它终结，`%{time_connect}` 只有 1–2 ms（到路由器的距离），**不能用它判断目标可达**；探针必须带 `--resolve` 发完整 HTTPS。
5. **探针必须小**：`GET 首页` / `manifest.json` 在被限速的线路上（实测 40–50 KB/s）会在超时内跑不完，被误判成"不可达"，于是每轮重钉一次 + 一次 dnsmasq HUP，形成抖动。`probe()` 现在是**先 HEAD、失败再 GET 前 1 KB**，只判可达性不看状态码；超时用 `DNS_PIN_PROBE_TIMEOUT`（默认 8 s）调。同一 IP 实测：`HEAD /robots.txt` 0.18 s，`GET /manifest.json` 6 s 超时。

**节拍**：cron 每分钟唤醒，脚本内部随机 2–6 分钟跑一轮（固定节拍比流量本身更容易被识别）；**00:00–07:59 静默**，夜间失效不修，08:00 第一轮再管；锁超过 10 分钟视为残留自动清理。

**连续失败才回落**：一轮全不通就解绑，会让 `github.com` 这类站点在抖动时反复「解绑 → 回落上游 → 再钉回」（实测同一 IP 在 17:05 被解绑、17:19 又钉回去）。现在要求**连续 3 轮**全部候选不可达才 `state_del` + 退避 600 秒；前两轮保持钉住旧地址不动，面板显示「异常」而不是「正常」。代价是阈值内该域名仍指向死 IP（本来也不通），换来的是不为了上游那点概率把好地址扔掉。阈值用 `DNS_PIN_FAIL_ROUNDS` 调。

**IP 池（奖惩机制）**：`/etc/dns-pin.pool` 每行 `域名 ip ip ...`，顺序即优先级；首次见到域名时用 conf 候选播种（conf 只是种子，之后不再回读候选）。之后自管：

| 本轮结果 | 对池的动作 |
| --- | --- |
| 当前地址通（稳定轮） | 删池尾 1 个（跳过当前地址），下限 2 |
| 当前地址不通、但找到替代 | 换地址 + 从 DoH 新地址里补 2 个，上限 8 |
| 全部候选不通 | 同样补 2 个 + 连续失败计数 +1 |

池满 8 后不再增长，改为**淘汰池尾等量的旧地址再追加**（否则 8 个全死会永远卡在同一批地址上）。淘汰和追加必须一次算完——分两步做的话，第二个新地址会把刚加进去的第一个挤掉（本地桩测踩过）。
边界可用环境变量改：`DNS_PIN_POOL_MIN`（默认 2）/ `DNS_PIN_POOL_MAX`（8）/ `DNS_PIN_POOL_GROW`（2）。
**代价**：每个「不通轮」多一次 DoH 查询；池子变大后单轮探测次数线性增长（8 个 × 8 s，最坏 64 s），靠锁保证不叠轮，日志里会看到「隔一轮才更新」。

**面板联动**：脚本每轮写 `/tmp/dns-pin.status`（每行一个 JSON：域名、状态、当前地址、连续失败轮数、时间），监控面板直接读它，只显示状态：

| 状态 | 面板 | 含义 |
| --- | --- | --- |
| `pinned` | `正常`（绿） | 当前钉住的地址探测通过 |
| `failing` | `异常`（黄） | 全部候选不通，但还没到连续阈值，仍钉着旧地址 |
| `unpinned` | `直连`（红） | 已解绑，回落上游解析（并退避） |

**别在面板上显示"几个 IP 可达"**。这个分母只有两种取值方式，两种都是坏信息：探全部候选 → 每轮多花 3–4 次请求，
在限速线路上还更容易把"慢"判成"死"；短路探测（找到能用的就停）→ 稳态恒为 `1/1`，用户会读成"只剩一个 IP 可达"，
而实测同一时刻 github 3/4、workbuddy 3/3 候选都是通的。要明细就手工探一轮，命令见 `reference/dns-pin.md` §4.10。

**客户端侧还有三个隐形坑**（第二个解析器绕过钉住、加速器的 DNS 优选覆盖、IPv6 DNS 白等 2 秒），
以及故障注入测试和回滚命令，见 `reference/dns-pin.md`。

## 验收清单

- [ ] `generate_204` = 204
- [ ] `ip route show default` 首条是校园口
- [ ] `https://www.baidu.com` 200
- [ ] `pgrep -f campus-drcom`、`campus-guard`、`ua3f` 都在
- [ ] `iptables -S FORWARD | grep 3544` 有 DROP
- [ ] 内网设备打开 `http://1.1.1.1:8888/` 立即失败，而路由器上 `curl` 同一地址仍有响应；`iptables -t mangle -S PREROUTING | head -3` 第一条是门户 RETURN（门户屏蔽规则生效）
- [ ] 抓包：单一源 IP、TTL 全 64、SYN 无 TS
- [ ] `zone_wan_input` 结尾是 `src_REJECT`，`0.0.0.0` 上无管理端口暴露（第 8 步）
- [ ] `network.campus.hostname='*'`，`ip maddr show dev <WAN>` 不含 `224.0.0.251`
- [ ] `ca-bundle` 版本日期不超过 18 个月，`/etc/ssl/certs` 里没有手工塞进去的根证书
- [ ] 已知被攻破的 CA 已撤销：`curl https://dv-g3b-emudhra.we-have-a-problem.com/` 必须**失败**
- [ ] **已向用户说明剩余破绽**（UDP / HTTPS SNI / IPv6 / TLS 指纹 / 并发规模，见 `README.md` §5.1），不要让用户误以为已经"隐身"
- [ ] 若做了 AP 模式：`l3_device=br-campus`、成员含 `eth0.2 ra0`、桥后 macvlan 能拿到校园 IP、`netguard` 已启用
- [ ] 若装了监控：`/cgi-bin/monitor` 返回 200 且 JSON 里 `up` 在变化，`monitor-daemon` 的 CPU 时间不疯涨（没空转）
- [ ] 若装了监控：**方向核对过**——播放视频时"无线 5G 下行"和"WAN 下行"应同时上涨，而不是只有"上行"涨
- [ ] 若做了 DNS 钉住：`nslookup <host> 127.0.0.1` 只返回钉住的那个 IP，客户端查同一域名结果一致
- [ ] 若做了 DNS 钉住：`/monitor/` 的 DNS 钉住卡与 `cat /tmp/dns-pin.status` 一致；断网域名显示红色 `直连` 而不是继续装成绿
- [ ] 若做了 DNS 钉住：注入不可达 IP 后能在**下一个探测轮次**（2–6 分钟）内自愈；**单轮全不通不会立刻解绑**（面板显示黄色 `异常`，`n` 递增），连续 3 轮才变红 `直连`，且只解绑该域名
- [ ] 若做了 DNS 钉住：`cat /etc/dns-pin.pool` 每个域名 2–8 个地址；抖动域名的池子会变大、稳定域名的池子会缩到 2 个后停住
- [ ] 若做了 DNS 钉住：改动前做过 `sysupgrade -b` 备份，并验证过 `sysupgrade -r` 能恢复
- [ ] **已告知用户**：每天 00:00 会被统一踢下线一次，属正常，脚本 ≤60s 自动重登（若开了夜间静默则要等静默结束）
- [ ] 断电重启后以上全部自动恢复
- [ ] 若装了黑匣子：`sh /usr/libexec/wb-blackbox.sh disk` 输出的目录，就是电脑上挂载点能看到的那一层（不是高一层的磁盘根）

## 回滚

```sh
uci set network.campus.metric='10'; uci set network.wan.metric='0'; uci commit network
/etc/init.d/network reload
/etc/init.d/campus-drcom stop; /etc/init.d/campus-guard stop
```

`/etc/config/network.bak.*` 里保留了多个时间点备份。

## 绝对不要做

- **没告知用户就做会断网的操作**（`ua3f restart`、`network reload`、改桥、重启路由器；见开头「操作纪律」）
- 把每天 00:00 的踢下线当成故障去重启 `ua3f` / `network`（下一轮会自己重登）
- 在没确认是"整夜断网"的情况下打开夜间静默（会让人整夜掉线）
- 在没有看门狗时把校园口设为唯一默认出口
- 在已认证状态下反复强制登录（门户会 503，并可能风控）
- 用 `ping 1.1.1.1` 判断认证状态
- 在没确认 `ra0` 存在时用 `rc.local` 关 WiFi
- 修改用户的账号密码、SSH/LuCI 认证配置
- 恢复出厂设置（配置全丢）

## 友情链接

- **UA3F**（核心组件）：https://github.com/SunBK201/UA3F
- **UA3F Releases**（下载 ipk/apk，注意后缀与架构）：https://github.com/SunBK201/UA3F/releases
- **OpenWrt**（上游、Wiki、硬件支持）：https://openwrt.org/
- **OpenWrt 固件选择器**（买设备前查是否有官方支持）：https://firmware-selector.openwrt.org/
- **ImmortalWrt**（国内常用分支）：https://immortalwrt.org/
- **ImmortalWrt 下载**（建议 24.10+，自带 nftables）：https://downloads.immortalwrt.org/

> 本文由 DSH 协助整理。若门户改版导致参数变化，先看 `reference/portal-protocol.md` 的抓包证据，再重新抓一次 302 的 Location。
