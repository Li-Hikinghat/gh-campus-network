# 目录树

[返回项目首页](README.md) · [历史变更记录](CHANGELOG.md)

```
gh-campus-network/
├── README.md                      # 项目概览、整体架构和断网排查
├── CHANGELOG.md                   # 历史变更记录
├── AGENTS.md                      # AGENT 贡献纪律（文档脱敏 / 提交规范）
├── TREE.md                        # 目录树（本文）
├── SKILL.md                       # 可执行手册（部署命令 / 验证 / 回滚 / 纪律）
├── LICENSE / LICENSE.zh-CN.md     # PolyForm Noncommercial 1.0.0（禁止商用）
├── NOTICE                         # 作者保留商业权利 + 权利不继承
├── .gitignore / .gitattributes    # 排除凭据与产物 / 强制 LF（脚本带 CRLF 到路由器跑不起来）
├── .github/workflows/privacy.yml  # 提交和合并请求的隐私检查
├── scripts/
│   ├── campus-drcom.sh / .init    # 认证保活（每轮重读配置，改密码无需重启）
│   ├── campus-guard.sh / .init    # 校园口探测、续期认证许可、标记 degraded，不改路由
│   ├── lan-gate.sh                # LAN 外发阻断规则、短期许可与面板自检
│   ├── monitor-jump.sh            # 独立本地站点的 HTTP 302 跳转 CGI
│   ├── wb-blackbox.sh / .init     # 断网黑匣子（出错时抓现场，可归档到大盘）
│   ├── wan-probe.sh               # 出口探测库：地址来源、主备顺序、结果共享
│   ├── net-state.sh               # "有网/没网"四态判定（online/captive/offline/unknown），所有模块共用
│   ├── disguise-gate.sh / .init   # 检查认证和本机处理状态，按需启动本地跳转服务
│   ├── disguise-gate.dsh          # fw3 include：重载后重建阻断规则，等待重新验证
│   ├── probe-watchdog.sh          # 进程心跳检查与故障恢复
│   ├── probe-watchdog.init        # 开机 75s 补一轮看门狗（cron 要等开机后 0–5 分钟）
│   ├── boot-order.sh              # 开机顺序唯一出处（幂等，UA3F 升级后重跑）
│   ├── diag-log.sh / .init        # 可选：断网取证采样器（30±10s 一行，定位完就停）
│   ├── urandom.sh                 # 真随机节拍（/dev/urandom + 拒绝采样，无取模偏置）
│   ├── dns-pin.sh                 # 域名钉到"当前可用"的边缘 IP，向面板上报钉住状态
│   ├── dns-pin.conf.example       # 候选 IP 配置样例（host|探测URL|候选IP）
│   ├── edge-dns.sh                # 替代实现：评分选路 + 多 A 钉住（与 dns-pin 二选一）
│   ├── edge-dns.conf.example      # EdgeDNS 配置样例（域名|探测URL|候选IP[|测速URL]）
│   ├── edge-dns.env.example       # EdgeDNS 现场覆盖样例（路径与开关）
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
│   ├── net-state.md               # "有网/没网"的口径：四态理由、判据顺序、新增模块怎么写
│   ├── probe-cadence.md           # 探测节拍实测：路由器各脚本的真实间隔 + 小米设备的行为
│   ├── dns-pin.md                 # DNS 钉住的客户端侧坑、故障注入与回滚
│   └── edge-dns.md                # EdgeDNS（评分 + 多 A）的规则、状态契约、部署与共存注意
└── tools/
    ├── privacy-audit.py           # 发布前自检：手机号/MAC/内网IP/口令/令牌/私钥/身份证/本地路径
    ├── privacy-check.sh           # 用本机 .privacy-terms 黑名单扫暂存区 + 全部历史
    ├── privacy-patterns.txt       # 隐私检查的匹配规则
    ├── privacy-allowlist.txt      # 允许的「基础设施地址」清单
    └── distrust-ca.sh             # 按关键字撤销某个 CA（重建 bundle，自动备份）
```
