# 历史变更记录

[返回项目首页](README.md) · [目录树](TREE.md)

以下记录保留原文和当时的章节编号。当前部署步骤见[部署手册](SKILL.md)。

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
- 2026-12-13 **新增 `net-state.sh`：把"有网/没网"变成标准接口**，四态 `online` / `captive`（门户劫持，能修不是断网）/ `offline` / `unknown`（判不了就不做推断）。判据"先便宜后贵"：无默认路由 → 40s 内缓存 → 过期自己探（原子写回，不与写方抢）→ 门狗已标 degraded 且码非 204 则认它的结论。库调用 `net_state` / `net_is_online` / `net_wait`，命令行 `-g` / `-r` / `-j` / `-w`。**`dns-pin` 已接上这道闸**：非 `online` 直接跳过本轮、不改 status，避免断网期间把候选全判死再解绑。见 `reference/net-state.md`。
- 2026-12-13 **探测节拍去指纹**：新增 `urandom.sh`（`/dev/urandom` + 拒绝采样，本固件没有 `od` 时走 `hexdump`）；`campus-guard` 从固定 20 s 改为真随机三段式（稳态 12–28 s、疑似断网 5–10 s、degraded 20–40 s），`diag-log` 30±10 s，`dns-pin` 的 2–6 分钟由 `awk srand(时间)` 换成 120–360 s 真随机；读方 TTL 25→35 s 跟随。依据是对本网一台真实 REDMI 的实测：19 分钟内对 `connect.rom.miui.com` **零请求**，探测是事件驱动的，所以只取"不规则 + 失败收紧"这个形状，不照抄其稀疏频率（照抄会让四个读方各自回探、净请求反增）。见 `reference/probe-cadence.md`。
- 2026-12-13 **DNS 钉住接上前置闸并部署**：`dns-pin.sh` 在节流后判 `net-state.sh`，非 `online` 跳过本轮、不动 `status`；`trap` 扩到 `EXIT INT TERM HUP`（Ctrl-C 不再留锁）。现场已部署 `urandom.sh` / `net-state.sh` / 新版 `dns-pin.sh`。
- 2026-12-13 **澄清 DNS 钉住的落点与介质**（此前 SKILL 第 12 步的表述会把人带偏）：`state/hosts/pool/conf` 在 `/etc`（overlay）是**刻意设计**，不是疏漏——`addnhosts` 指向 `hosts`，启动时文件不存在就没有钉住记录，且重启后要等 2–6 分钟才有首轮探测；真正在 tmpfs 的只有 `status/log/lock/sched/skip/fail` 六个运行期文件。"落 `/tmp` 不磨闪存"只适用于 monitor 的 JSON 和这六个文件。实测写入 1.8 次重建/小时、单次约 1 KB（<50 KB/天），**不建议**把 state 迁到 `/tmp`。脚本头部、`reference/dns-pin.md` §4.12、SKILL 第 12 步同步修订。
- 2026-12-13 **伪装闸门（fail-closed）**：新增 `disguise-gate.sh/.init/.dsh`。起因是一次只读健壮性审计算出来：UA3F 失效有两类结局，只有"TPROXY 规则不在了"这一类会造成封号（原始指纹直接出网），而它在开机、`ua3f restart`、`firewall reload` 三个窗口都真实存在。闸门每 15 s 做三重证明（进程 / `mangle` 三条规则 / `:1080` 监听），证不出来就在 `FORWARD` 的 `DISGUISE_GATE` 链落 `DROP`，`br-lan → br-campus` 全断。链底恒 `DROP`、健康才插 `ACCEPT`，所以 reload 窗口是 fail-closed。**认证不受影响**（走 `OUTPUT`），也**不自动重启 ua3f**（那会连带掉认证 4–6 分钟）。见 §5.5。
- 2026-12-13 **`campus-drcom` 补心跳并进看门狗**：它是真正维持上网的进程，此前既无 `.hb` 也不在 `probe-watchdog` 名单里——卡死即静默失效（procd 只认"进程退出"）。现在主循环每 30 s 刷 `/tmp/campus-drcom.hb`，watchdog 阈值 120 s。长退避不能直接 `sleep`（最长 1800 s 会让心跳一直过期、被反复误杀），改用 `nap` 分片睡眠，心跳表达的是"循环还在推进"。
- 2026-12-13 **开机顺序收成一处**：`scripts/boot-order.sh` 幂等、`--dry-run` 可预演，目标顺序 `disguise-gate(40) → diag-log(93) → probe-watchdog(94) → campus-guard(95) → campus-drcom(96) → ua3f(99)`。配套 `probe-watchdog.init` 在开机 75 s 补判一轮，把"服务起不来"的最坏发现时间从 5 分钟压到 75 秒。
- 2026-12-13 **踩坑：把 ua3f 提前到 S39 会断网（当日实测，已回滚到 S99）**。动机是"伪装层应先于任何出网流量"，实际结果是开机后 20 分钟内网全断。原因不在 fw3 reload——事后专门验证过，`/etc/init.d/firewall reload` **不会**清掉 UA3F 的链；真正的原因是 **ua3f 在 S39 太早，自己没把规则建出来**：开机 +7 s 时 1080 还没监听，之后进程起来了但 mangle 里始终没有它的链。留在 S99 则排在那次 `ifup of campus` 触发的 reload 之后，规则能活下来（已稳定运行数周）。**这个数字别动**，除非先接受"闸门会因规则缺失把内网一起关掉"。
- 2026-12-13 **闸门补上"规则快照 / 自愈"**：UA3F 的 mangle 链一旦整体消失而 ua3f 进程还在，闸门按 `/etc/ua3f.mangle.snapshot` 逐条重放补回，不重启 ua3f（避免掉认证 4–6 分钟）。快照只在"证明通过"时写，恢复前校验 ipset 存在、且 ua3f 已运行 ≥20 s（避免和它自己建规则撞车），60 s 内只尝试一次。实测：手工删掉三条链 + 两个跳转后跑一轮 `once`，**1 秒重建完毕、闸门保持 open**。
- 2026-12-13 **闸门加 cron 自检兜底**：`* * * * * /usr/libexec/disguise-gate.sh once`。闸门是 fail-closed，进程一旦死掉链就停在最后状态（关着 = 全内网断），而 **procd 对"退出码 0"是不 respawn 的**——当日就踩到了：守护进程静默退出，内网黑了 9 分钟没人管。这条 cron 让闸门状态每分钟跟一次现实，进程死不死都不会把内网焊死；`EXIT` trap 里也补了一行日志，下次退出至少留痕。
- 2026-12-13 **看门狗修掉"时钟步进假阳性"**：开机后 sysntpd 会把 RTC 步进（本机 +11 分钟），所有"步进前"写下的心跳会在同一瞬间一起变老 11 分钟，于是看门狗把四个刚起来的服务全部重启一遍（日志实证：`RESTART campus-guard：心跳 700s`×4，发生在开机后 40 秒）。现在用**进程自己活了多久**（`/proc/<pid>/stat` 第 22 字段 + uptime，不受 NTP 影响）做交叉校验：进程比心跳年轻得多 → 判为时钟步进，刷新心跳、不重启。
- 2026-12-13 **面板加"断网原因"大字横幅**：新增 `monitor/monitor-health.sh`，把"为什么上不了网"收成一处判定（闸门关 > 链路断 > 未认证 > 降级标记），`monitor-daemon` 每 10 秒把结论拼进 `/tmp/monitor.json` 的 `health` 字段，页面异常时在顶部显示大字号横幅、恢复后自动消失，也可点 `×` 只关这一次。判定排第一的是**闸门关着**——那种情况下路由器自己有网、只有客户端上不了，最容易被误判成"路由器坏了"，横幅会直接写明是"主动切断"。
- 2026-12-13 **停用 9 个空转服务的开机自启**：`mosdns / tailscale / zerotier / shadowsocks-libev / miniupnpd / msd_lite / p910nd / wechatpush / nettest` —— 装了就 enable、开机拉起立刻退出或根本起不来，排障时会伪装成"已部署"。只 `disable`（删 `rc.d` 符号链接），不卸载；`install.sh` 会先把当前启用状态列出来再动手。
- 2026-12-13 **口令从脚本 argv 里拿掉**：`campus-drcom.sh` 原先用 `--data-urlencode "passwd=$PASSWORD"`，口令会出现在 curl 的 command line 里，同机任意进程 `ps w` 可读（busybox ps 不遮挡）。现在改为把表单写成 curl 配置文件、`curl -K -` 从管道喂入——percent-encoding 仍由 curl 负责，argv 里只剩 URL。附带：日志里的账号打码为 `1341****964`；口令含换行时直接拒绝（换行会把 `-K` 配置切断，发出半截表单）。
- 2026-12-13 **归档/导出不再带凭据**：`wb-blackbox.sh` 新增 `scrub_dir`，快照落 `$LAST` 前与打包前各擦一次 `passwd= / password= / pwd= / JSESSIONID=`（门户错误页会把登录表单原样回吐）；`install.sh` 对 `network.bak.*` 也设 600（`/etc/config/network` 可能含 PPPoE 账号）；文档明确 `/etc/config` 必然进 sysupgrade 备份与 LuCI 导出，`backup.tar.gz` 用完即删。
- 2026-12-13 **凭据问题进面板但**不**混进"没网"横幅**：`monitor-health.sh` 多一个 `cred` 字段（`/etc/config/campus-drcom`、`/etc/config/campus-auth-guardian` 的权限/属主，用 `ls -l` 判、不依赖 `stat`），页面在顶部单出一行橙色提示；`campus-drcom` 每轮写 `/tmp/campus-drcom.fail`，未认证且连续失败 ≥3 次时横幅直接点明"先确认口令没被改、账号没被风控"。见 SKILL 第 12.5 步。
- 2026-12-13 **钉住卡的"全不通"说清楚**：悬停文案从「连续 N 轮全部候选不可达，仍钉住旧地址」改成「新旧 N 个IP全不可达qwq」，N 是本轮**真正探过**的地址数（旧地址 + 池内 + DoH 新解析）。原句里的"候选"被读成"池里那几个旧的"，看起来像脚本偷懒没去解析；而实际顺序是旧地址 → 池内逐个 → DoH 新解析，三步全灭才计数。为此脚本新增状态字段 `c`（仅 `st=failing` 有值）。顺带修掉文档与实现的漂移：`stale` 文档写"悬停看 `n/3`"，但面板拿不到 `FAIL_ROUNDS`，实现一直只显示 `n`。见 `reference/dns-pin.md` §4.10。
- 2026-12-13 **文档补「合规说明」**：`SKILL.md` 与 README §7 各出一节，把出站请求按目的地列成表（腾讯云 `doh.pub` 的 DoH、阿里云 `223.5.5.5` 的 UDP 53、校内门户 `1.1.1.1:8888`、`generate_204` 探测点、自选目标站点、UA3F 检测页），并给三条只读核对方式（黑匣子报告 / `nft list ruleset` / 面板）。同时写明不做的事：不扫描、不爆破、不做 DoS、不下载业务内容、不上传用户数据、不绕过计费。
- 2026-12-15 **DNS 钉住扩池/缩池调整**：池 ≤3 时 DoH 发现与扩池改用双源（腾讯 `doh.pub` / 阿里 `dns.alidns.com/resolve`，顺序由 `urandom.sh` 随机决定；第一个源探到可用地址即短路，不再问第二个源；两源都问了仍全不通时两边应答一起进池），池 >3 保持单源。缩池改为**连续 2 个稳定轮**才删池尾 1 个（连续计数落 `/tmp/dns-pin-ok/<host>`，中途不通即归零，下限仍 2），避免失败轮刚扩进池的地址 2–6 分钟后就被缩掉。新增 `DNS_PIN_POOL_MULTI_MAX` / `DNS_PIN_SHRINK_ROUNDS`。见 `reference/dns-pin.md` §4.11。
- 2026-12-15 **DoH 重复应答重试**：两个 DoH 源都返回了且 IP 去重排序后完全相同（只拿到一个候选）、当前池 >3（`DNS_PIN_DUP_RETRY_POOL_MIN`）时，向先请求的那个源再请求一次，利用 DoH 轮换应答拿另一个边缘地址；发现与扩池两条路径都生效。现场 `/etc/dns-pin.env` 增加 `DNS_PIN_POOL_MULTI_MAX=8`（池上限就是 8，等于所有池大小都走双源）。
- 2026-12-16 **面板修复复制文字困难**：根因是每 2 秒刷新重建 DNS 钉住行 DOM、且全量 `textContent=` 即使值没变也会替换文本节点，用户刚拖出的选区立刻被清掉。改为 `setText()` 原地改写已有文本节点（值不变不写）、`renderPin` 按分组复用行节点且顺序不变时不动 DOM；不新增任何按钮或组件。
