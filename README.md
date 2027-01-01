# 校园网 × OpenWrt / ImmortalWrt

高校校园网的 Dr.COM 自动认证、掉线诊断和路由器监控脚本。实测环境为一台 MTK Filogic 路由器、ImmortalWrt 21.02-SNAPSHOT 和中国移动线路。电信线路未验证。

[部署skill](SKILL.md) · [验收清单](SKILL.md#验收清单) · [回滚](SKILL.md#回滚) · [网络状态说明](reference/net-state.md) · [日志约定](reference/logging.md) · [接口契约](reference/interfaces.md) · [目录树](TREE.md) · [历史变更记录](CHANGELOG.md)

> **安装前请备份网络和防火墙配置，保留有线 LAN 管理通道。** 即使不传 `--switch`，[安装脚本](scripts/install.sh) 也会暂停 LAN 外发。校园口未成为默认出口时，客户端会一直无法上网。

## 1. 适用范围

- 实测门户为城市热点 Dr.COM BOSS。楼栋 VLAN 和门户参数可能变化，换楼后需重新核对，详见[门户协议记录](reference/portal-protocol.md)。
- 主安装脚本面向 `fw3`、`iptables` 和 `ipset`。IPv6 已启用时还需 `ip6tables`。`fw4` 及绕过防火墙的流量分载、硬件加速不适用。
- 仅供个人学习和授权使用。学校禁止多设备共享，请遵守校园网管理规定。

## 2. 整体架构

下图以校园口已切换为唯一默认出口的部署为例。

```
        ┌──────────── 电脑 / 手机（LAN 192.168.1.0/24）
        │
   br-lan 192.168.1.1
        │
   ┌────┴─────────────────────────────────────────┐
   │  UA3F (TPROXY :1080)                         │  ← 终结全部 TCP，改 UA、TTL=64、无 TS
   │  campus-drcom  (每 60s 探测，掉线自动重登)    │
   │  net-guardian.sh guard (12–28s，续期认证许可) │
   └────┬───────────────────────────────────────────┘
        │ eth0.2 (campus)
   校园网 10.x.x
   metric 0（唯一默认出口）
```

### 安装前检查

1. **备份配置和服务清单**。记录默认路由、接口优先级、计划任务和自启服务。安装脚本会改写计划任务，还会关闭 Tailscale、ZeroTier、MosDNS 等服务的开机自启。
2. **上传完整的 [scripts/](scripts/) 目录**。主安装脚本会安装 [wan-probe.sh](scripts/wan-probe.sh)、[urandom.sh](scripts/urandom.sh)、[net-lib.sh](scripts/net-lib.sh) 和 [net-state.sh](scripts/net-state.sh)。单独安装[面板](monitor/install.sh)时，若路由器尚无探测库，请同时上传同级 `scripts/` 下的 `wan-probe.sh` 和 `net-state.sh`。安装脚本支持 `--dry-run` 只读预演（不写任何文件，账号打码）。
3. **确认是否切换出口**。新建 `campus` 时设置 `defaultroute=0`，重装保留已有接口配置。只有传入 `--switch` 才会启用默认路由并将 `metric` 设为 `0`。试切失败时，脚本会尝试恢复这两项设置，其他安装改动会保留。

## 3. 运行状态

[认证服务](scripts/campus-drcom.sh)负责登录和掉线重试。看护脚本 [net-guardian.sh](scripts/net-guardian.sh) 一个文件四个角色：`guard` 是出口看门狗，连续探测失败 3 次后标记 `degraded`（门户也没响应）或 `curfew`（门户仍应答、能认证但外网不通），不修改路由；`gate` 是伪装闸门；`box` 是断网黑匣子；`check` 是进程看门狗，检查服务心跳。公共函数在 [net-lib.sh](scripts/net-lib.sh)，各脚本 `source` 它。

### 未认证时的流量阻断

校园口未确认在线、正在登录或认证许可过期时，路由型 LAN 默认丢弃所有外发流量，包括备用 WAN。路由器本机仍可认证，客户端仍可管理路由器。恢复转发还需本机处理服务正常。当前只支持 IPv4 转发，透明桥接 AP 不在控制范围内。

- 面板可用时，客户端打开普通 HTTP 网页会收到 `302`，跳到 `http://<路由器 LAN 地址>/monitor/`。面板未装或自检失败时，直接丢弃，不跳转。
- HTTPS 和 QUIC 直接阻断。设备是否自动弹窗由系统决定，未弹窗时可直接访问面板。详见[操作纪律](SKILL.md#操作纪律先读违反一次就可能让人当场断网)。

### 3.1 状态面板与 DNS 钉住

安装[监控面板](monitor/)后，从局域网打开 `http://<路由器 LAN 地址>/monitor/`。面板从 `/tmp/monitor.json` 读取快照。若读数长期不变，间隔几秒查看两次 `/cgi-bin/monitor`，确认 `up` 在增长。页面显示“实时”时也可能读到旧快照。

[DNS 钉住卡片](reference/edge-dns.md)上的“正常”表示当前地址可达，“异常”表示本轮探测全部失败，“直连”表示已恢复上游解析，“静默”“无网”表示夜间静默或当前无网、本轮未探测。默认连续 3 轮失败才解除钉住。悬停时的数字是本轮实际探测的地址数。

### 3.2 安装模式与资源占用

在隔离的 OpenWrt 21.02 环境里逐模块安装实测：储存为安装文件与新增配置的实际字节数（不含 4K 块对齐），内存为常驻进程 RSS（1 MB = 1024 KB），随固件版本与连接数小幅浮动。

| 模式 | 包含内容 | 储存 | 常驻内存 |
| --- | --- | --- | --- |
| 精简（仅装必要内容） | UA3F＋自动认证最小集：campus-drcom.sh 及其直接引用的 lan-gate.sh、wan-probe.sh、net-lib.sh，含对应配置与自启 | ≈15.24 MB | ≈21.9 MB |
| 全量 | 精简＋看门狗、黑匣子、伪装闸门、状态面板、edge-dns、netscope、diag-log、2.4G 钩子 | ≈15.55 MB | ≈27.3 MB |
| 用户自定义 | 精简＋按需选装（增量见下） | 15.24 MB ＋所选增量 | 21.9 MB ＋所选增量 |

- 占用大头仍是 UA3F：安装文件 15.20 MB，运行 RSS ≈20.9 MB；自动认证部分（campus-drcom 加它直接引用的三份库 net-lib.sh、lan-gate.sh、wan-probe.sh）约 40 KB 储存、1.0 MB 内存。campus-drcom 启动即 `source net-lib.sh` 与 `source lan-gate.sh`，缺了会直接退出，所以精简要保留这两份库（net-lib.sh 还会 source wan-probe.sh）。
- 内存随并发连接数上升：UA3F 空闲 ≈21 MB，100 条并发 ≈27 MB、500 条 ≈41 MB、1000 条 ≈54–55 MB、2000 条 ≈72 MB（每千条约 +25–33 MB）；连接断开后 RSS 2 分钟内不回落，只释放文件描述符。
- 跨版本全量占用（含 OpenWrt 基础系统与内核，1100 条并发连接）：OpenWrt 21.02.7 ≈88 MB、22.03.7 ≈94 MB、23.05.6 ≈93 MB、24.10.8 ≈98 MB、25.12.7 ≈97 MB（空闲时约 55–66 MB，UA3F 在 1100 条时 RSS ≈47–49 MB）。128 MB 内存可跑完 1100 连接（25.12 仅余 ≈3 MB 可用），96 MB 会 OOM。**路由器内存要求：最少 128 MB，推荐 256 MB 及以上。**
- 可选增量：看护脚本（net-guardian.sh，四个角色，含 4 个 init 包装与 guardian-gate.dsh）+64.2 KB / 每个常驻角色 +1.0 MB（伪装闸门另加跳转 uhttpd 0.6 MB，即 +1.6 MB；进程看门狗走 cron，0，瞬间 ≈1.5 MB）；其余公共库与钩子 +18.6 KB / 0；面板 +60.9 KB / +0.9 MB；edge-dns +76.2 KB / 0（峰值 ≈3 MB）；netscope +92 KB / 0（cron 每分钟 tick，单轮 240–380 ms；7 个 ipset 集合内核内存约 176.8 KB）；diag-log +5.3 KB / +0.9 MB；2.4G 钩子 +1 KB 左右 / 0。例：精简＋面板＋edge-dns ≈15.37 MB 储存、22.8 MB 内存；补齐看护脚本与其余公共库（即原第 0–8 步完整核心）≈15.32 MB、25.5 MB。
- 进程看门狗（`net-guardian.sh check`）不常驻（cron 每 5 分钟，运行瞬间 ≈1.5 MB）；选做 A/E/G 只改配置或一次性执行，不增加常驻占用。

## 4. 断网排查

### 4.1 单出口没有自动回退

默认方案只使用校园口。没有可用的备用 WAN 时，删除唯一的默认路由会让整个局域网断网。恢复原上网方式前，先确认原 WAN 仍可用。单独调高 `metric` 无法恢复已断开的线路。

在路由器上运行 `sh /usr/libexec/net-state.sh -j`，查看 `state`、`code` 和数据来源。下表中的 HTTP 状态码仅针对 `generate_204` 探测。

| 状态 | 常见结果 | 优先检查 |
| --- | --- | --- |
| `online` | `204` | 路由器可出网。若只有客户端断网，查看面板横幅和局域网转发状态 |
| `captive` | `302` 或 `200` | 线路有响应，可能需要认证。检查门户状态和登录日志 |
| `curfew` | `000`，且门户仍应答 | 能认证但外网不通，常见于学校只放行认证服务器的时段。重登无用，等恢复；若白天持续出现，查校园网上游 |
| `offline` | `000`、超时或 `noroute` | 检查网线、DHCP 地址和默认路由 |
| `unknown` | 缺少探测库或配置 | 先检查依赖，暂时无法判断线路是否正常 |

排查过去的故障可运行 `sh /usr/libexec/net-guardian.sh box report`，查看[看护脚本](scripts/net-guardian.sh)的黑匣子角色保留的最近一次快照和归档位置。重要归档请验证能否解压。

日志在哪、有多大、怎么按级别筛见[日志约定](reference/logging.md)：syslog 统一为 `event=<事件> level=<级别> ts=<epoch>` 单行，高频事件已限频；`/tmp/edge-dns.log` 按 256 KB 滚动最多两份；`/tmp/campusnet-install-summary` 记录安装每一步的 `step/status/ts`。状态文件字段、命令行退出码与隐私门禁口径见[接口契约](reference/interfaces.md)。

## 5. 常见问题

| 场景 | 说明 |
| --- | --- |
| 5.1 流量可见性 | UA3F 无法保证全量隐藏设备特征。UDP、IPv6、TLS 指纹及连接规模等仍可能被观察到。 |
| 5.2 零点掉线 | 实测线路曾在零点断开认证。若启用了夜间静默，服务会等静默结束后再登录。 |
| 5.3 门户打不开 | 默认安装会限制局域网设备访问门户，路由器本机和客户端的访问结果可能不同。 |
| 5.4 透明 AP | 桥接客户端各自认证，路由器的在线状态不能代表这些客户端。 |
| 5.5 伪装闸门 | UA3F 状态异常时，闸门可能阻断局域网到校园口的转发，路由器本机仍能联网。切换和开机顺序见[部署手册](SKILL.md)第 6.5、6.6 步。 |

## 6. 参考资料

[探测间隔与实测记录](reference/probe-cadence.md) · [DNS 配置示例](scripts/edge-dns.conf.example) · [OpenWrt](https://openwrt.org/) · [ImmortalWrt](https://immortalwrt.org/) · [UA3F](https://github.com/SunBK201/UA3F)

## 7. 安全与合规

- 仅使用本人账号，不得转售、共享账号或绕过计费。项目为个人实践记录，使用风险由使用者承担。
- `/etc/config/campus-drcom` 以明文保存口令，应仅允许 root 读写（`0600`）。配置备份、日志、快照和截图在分享前都要脱敏，提交前按[提交纪律](AGENTS.md)自检。
- 各模块按配置访问校内门户、连通性探测站点、公共 DNS 和指定目标站点。目的地与用途见[合规说明](SKILL.md#合规说明本仓库所有模块通用)。

## 许可证

本项目按 [PolyForm Noncommercial 1.0.0](LICENSE) 提供源码，仅授予非商业使用权。再分发须保留许可条款或其链接及 `Required Notice`。商业权利由作者保留，fork 和衍生作品不继承。详见 [NOTICE](NOTICE) 和[中文说明](LICENSE.zh-CN.md)，许可条款以英文原文为准。
