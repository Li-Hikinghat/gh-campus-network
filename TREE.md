# 目录树

[返回项目首页](README.md) · [历史变更记录](CHANGELOG.md)

```
campus-network/
├── README.md                      # 项目概览、整体架构和断网排查
├── CHANGELOG.md                   # 历史变更记录
├── AGENTS.md                      # AGENT 贡献纪律（文档脱敏 / 语言 / 提交规范）
├── TREE.md                        # 目录树（本文）
├── SKILL.md                       # 可执行手册（部署命令 / 验证 / 回滚 / 纪律）
├── LICENSE / LICENSE.zh-CN.md     # PolyForm Noncommercial 1.0.0（禁止商用）
├── NOTICE                         # 作者保留商业权利 + 权利不继承
├── .gitignore / .gitattributes    # 排除凭据与产物 / 强制 LF（脚本带 CRLF 到路由器跑不起来）
├── .github/
│   ├── CODEOWNERS                 # 隐私门禁相关文件的所有者（需在 main 分支保护开启 Code Owners 审查才生效）
│   ├── workflows/privacy.yml      # 旧版隐私检查（继续作为必需拦截项）
│   ├── workflows/privacy-observe.yml # 新版自研隐私检查（从 Rust 仓库构建共享程序，只观察，不拦截，上传结果 artifact）
│   └── workflows/checks.yml       # 代码正确性检查（sh -n 语法检查 + python3 -m py_compile + logger -p lint + edge-dns 离线自测 + env 示例一致性）
├── scripts/
│   ├── campus-drcom.sh / .init    # 认证保活（每轮重读配置，改密码无需重启）
│   ├── net-guardian.sh            # 看护脚本一个文件四个角色：guard（出口看门狗）/ gate（伪装闸门）/ box（黑匣子）/ check（进程看门狗）
│   ├── net-lib.sh                 # 公共库：接口设备/网关/IPv4、心跳、真随机区间、探测兜底（各脚本 source）
│   ├── guardian-guard.init        # 出口看门狗服务（START=95）
│   ├── guardian-gate.init         # 伪装闸门服务（START=40，含跳转实例 jump）
│   ├── guardian-gate.dsh          # fw3 include：重载后重建阻断规则，等待重新验证
│   ├── guardian-box.init          # 断网黑匣子服务（出错时抓现场，可归档到大盘）
│   ├── guardian-check.init        # 开机 75s 补一轮进程看门狗（cron 要等开机后 0–5 分钟）
│   ├── lan-gate.sh                # LAN 外发阻断规则、短期许可与面板自检
│   ├── monitor-jump.sh            # 独立本地站点的 HTTP 302 跳转 CGI
│   ├── wan-probe.sh               # 出口探测库：地址来源、主备顺序、结果共享
│   ├── net-state.sh               # "有网/没网"五态判定（online/captive/curfew/offline/unknown），所有模块共用
│   ├── boot-order.sh              # 开机顺序唯一出处（幂等，UA3F 升级后重跑）
│   ├── diag-log.sh / .init        # 可选：断网取证采样器（30±10s 一行，定位完就停）
│   ├── urandom.sh                 # 真随机节拍（/dev/urandom + 拒绝采样，无取模偏置）
│   ├── edge-dns.sh                # DNS 钉住（评分 + 多 A/AAAA + IPv6 双栈 + 首次自动建池）：域名钉到"当前可用"的边缘 IP，向面板上报钉住状态
│   ├── edge-dns.conf.example      # 候选 IP 配置样例（host|探测URL[|候选IP[|测速URL]]，候选可留空自动问 DoH）
│   ├── edge-dns.env.example       # 全部 EDNS_* 环境变量样例（运维可调 / 内部与排障 / 离线测试桩三栏）
│   ├── netscope.sh                # 境外非白名单限速：观察/限速/关闭（iptables + ipset + hashlimit）
│   ├── netscope.env.example       # 白名单、放行网段、限速参数样例
│   ├── netscope.init              # 开机 sync / 停止 down
│   ├── firewall.netscope.dsh      # fw3 include：重载后重新 sync
│   ├── wifi24off.init             # 关 2.4G AP（等 ra0 出现再 down）
│   ├── apbridge.init              # 开机把 ra0 挪进 br-campus（一次性任务）
│   ├── firewall.dsh               # 封 Teredo
│   ├── portal-block.dsh           # 门户流量在 UA3F 之前 RETURN，交给 FORWARD 的 REJECT
│   ├── local-toolbox.html         # 本地工具箱（生成 WiFi 密码 / 查真实 UA，浏览器直接开）
│   └── install.sh                 # 一键安装（默认不切换出口）
├── monitor/                       # 状态面板（shell + uhttpd CGI）
│   ├── monitor-daemon / monitor.init / cgi-monitor / index.html / install.sh
│   └── monitor-health.sh          # "为什么没网"的唯一判定处（面板横幅 + 手工排查共用）
├── reference/
│   ├── portal-protocol.md         # 门户协议与抓包证据
│   ├── net-state.md               # "有网/没网"的口径：五态理由、判据顺序、新增模块怎么写
│   ├── probe-cadence.md           # 探测节拍实测：路由器各脚本的真实间隔 + 小米设备的行为
│   ├── edge-dns.md                # DNS 钉住：判定方法、评分/池规则、IPv6 与自动建池、客户端侧坑、故障注入与回滚
│   ├── netscope.md                # 境外非白名单限速：策略、规则、文件清单、运维与实测数据
│   ├── logging.md                 # 日志约定：统一字段、级别、tag、轮转、限频、logd 容量与隐私口径
│   └── interfaces.md              # 对外接口契约：edge-dns.status、net-state/edge-dns/install CLI、安装摘要、隐私工具
├── tests/
│   └── test-edge-dns.sh            # edge-dns.sh 离线自测（FAKE 桩，覆盖扫池并发、评分表、日志级别/干跑、IPv6 双栈、--check-config）
└── tools/
    ├── privacy-audit.py           # 发布前自检：手机号/身份证/MAC/内网IPv4/IPv6/口令/令牌/私钥/本地路径，支持 --history
    ├── privacy-check.sh           # 用本机 .privacy-terms 黑名单扫暂存区 + 全部历史（含提交信息与二进制 blob）
    ├── privacy-patterns.txt       # 隐私检查的匹配规则
    ├── privacy-allowlist.txt      # 允许的保留地址与基础设施地址清单
    └── distrust-ca.sh             # 按关键字撤销某个 CA（重建 bundle，自动备份）
```
