# netscope：境外非白名单流量观察与限速

[返回项目首页](../README.md) · [部署手册](../SKILL.md) · [目录树](../TREE.md)

netscope 在路由器上用 `iptables`（legacy）与 `ipset` 区分“白名单/放行集合”和“其他境外 IPv4 地址”。`observe` 模式只统计各集合的包数与字节数，`enforce` 模式对“其他境外”流量按设备做令牌桶限速。当前实现只覆盖 IPv4 转发流量。

## 1. 放行与限速策略

所有集合都按目的地址（入向按源地址）归类，规则顺序固定为：

1. `NS_WL`：白名单设备。支持静态 IP 列表与 `/tmp/dhcp.leases` 中的主机名动态匹配；命中的设备全部流量直接放行。
2. `NS_EDGE`：edge-dns 当前钉住的域名地址（`/etc/wb-pin.hosts` 与 `/etc/wb-pin.pool` 里的 IPv4 地址）。
3. `NS_BIG3`：静态放行网段（Apple、Microsoft；Cloudflare 不在放行范围内）。
4. `NS_CN`：国内 IPv4 网段（默认文件 `/etc/netscope/cn.txt`，每天 04:17 从 `NS_CN_URL` 下载更新）。
5. `NS_LOCAL`：本地与保留网段。

不在以上任何集合里的 IPv4 目的地址归为“其他境外”，在 `enforce` 模式下进入限速。限速只按 IP 集合归类，无法区分域名或协议。

## 2. 模式

| 模式 | 行为 |
| --- | --- |
| `observe` | 只挂统计规则，不丢包；`observe.csv` 里的 `pre_*` / `out_*` / `in_*` / `rep_*` 计数有效 |
| `enforce` | 对“其他境外”流量双向限速，默认每台设备 `10kb/s`、突发桶 `20kb` |
| `off` | 拆掉 netscope 的规则跳转，集合保留；可随时重新切回 `enforce` 或 `observe` |

`NS_LIMIT_MODE=perdevice` 时，出向按源 IP、入向按目的 IP 分别计费；`NS_LIMIT_MODE=global` 时所有非白名单设备共享同一条 hashlimit 桶。

## 3. 数据包路径与规则

1. **mangle `PREROUTING`**：在 `UA3F` 跳转之前插入 `-i br-lan -p tcp -j NS_ENF_SKIP`。
   - `NS_ENF_SKIP` 依次匹配 `NS_WL` 源地址、`NS_EDGE` 目的地址、`NS_BIG3` 目的地址、`NS_CN` 目的地址、`NS_LOCAL` 目的地址，命中则 `RETURN`（继续走后面的 `UA3F`）。
   - 全部不命中时 `ACCEPT`，结束 mangle 表处理（跳过 `UA3F`）。
2. **filter `FORWARD`**：最前面两条跳转分别是 `-o br-lan -j NS_ENF_IN` 与 `-i br-lan -j NS_ENF_OUT`。
   - `NS_ENF_OUT` 按 `srcip`、`NS_ENF_IN` 按 `dstip` 每设备限速；两个链都先按 `NS_WL → NS_EDGE → NS_BIG3 → NS_CN → NS_LOCAL` 逐个放行，再用 hashlimit 丢弃超出额度的包。
   - `burst` 是令牌桶容量：长期平均 `NS_LIMIT_RATE`，允许一次 `NS_LIMIT_BURST` 的突发后再回落到平均速率。
3. **ipset 集合**：`NS_CN`、`NS_LOCAL`、`NS_BIG3`、`NS_EDGE`、`NS_WL`、`NS_DEV_OUT`、`NS_DEV_IN`。
   - 前五个由 `sync` 用“临时集合 + 条目数校验 + `ipset swap`”原子重建。
   - `NS_DEV_OUT` / `NS_DEV_IN` 维护 DHCP 租约与白名单设备的成员，供 observe 模式统计按设备计数。

## 4. 文件清单

| 仓库文件 | 路由器路径 | 用途 |
| --- | --- | --- |
| `scripts/netscope.sh` | `/usr/libexec/netscope.sh` | 主脚本（`sync` / `tick` / `observe` / `enforce` / `off` / `down` / `update-cn` / `status`） |
| `scripts/netscope.env.example` | `/etc/netscope.env` | 白名单、放行网段、限速参数 |
| `scripts/netscope.init` | `/etc/init.d/netscope` | 开机启动时 `sync`，停止时 `down` |
| `scripts/firewall.netscope.dsh` | `/etc/firewall.netscope.dsh` | 防火墙重载后重新 `sync` |
| — | `/etc/netscope/cn.txt` | 国内 IPv4 网段清单（由 `netscope.sh update-cn` 下载） |
| — | `/etc/netscope/phase` | 当前模式，内容为 `observe` / `enforce` / `off` |
| — | `/etc/netscope/data/` | `observe.csv`、`devices.csv`、`events.log` |
| — | `/etc/netscope/state/` | `cpu.prev`、`edge.md5`、`wl.md5`、`cn.updated` |

持久化入口：

- UCI include：`firewall.netscope`，`type=include`、`path=/etc/firewall.netscope.dsh`、`reload=1`、`enabled=1`。
- init 自启：`/etc/init.d/netscope enable`。
- 计划任务：

```sh
* * * * * /usr/libexec/netscope.sh tick
17 4 * * * /usr/libexec/netscope.sh update-cn
```

`tick` 每分钟同步 `NS_EDGE`、`NS_WL`、`NS_DEV_OUT`、`NS_DEV_IN` 并写状态 CSV；`update-cn` 每日下载国内网段并重建 `NS_CN`。

## 5. 日常运维

```sh
/usr/libexec/netscope.sh status       # phase、集合条目与内存、相关规则
/usr/libexec/netscope.sh off          # 临时关闭限速（只拆规则跳转，集合保留）
/usr/libexec/netscope.sh enforce      # 重新启用限速
/usr/libexec/netscope.sh sync         # 改完 /etc/netscope.env 后立即生效
/usr/libexec/netscope.sh update-cn    # 手动刷新国内 IPv4 网段
/usr/libexec/netscope.sh tick         # 手动跑一次统计与集合同步
```

改白名单：编辑 `/etc/netscope.env` 的 `NS_WL_IPS` 或 `NS_WL_HOSTNAMES`，保存后执行 `sync`；新租约在下一分钟 `tick` 自动纳入 `NS_WL`。改限速：编辑 `NS_LIMIT_RATE` / `NS_LIMIT_BURST` / `NS_LIMIT_MODE` 后执行 `sync` 重建规则。

### 验证

```sh
cat /etc/netscope/phase                          # enforce / observe / off
/usr/libexec/netscope.sh status                  # 集合与规则
ipset list NS_WL | sed -n '/Members:/,$p'        # 白名单成员
iptables -t mangle -S PREROUTING                 # NS_ENF_SKIP 位于 UA3F 之前
iptables -S NS_ENF_OUT ; iptables -S NS_ENF_IN   # hashlimit 限速规则
ls -l /proc/net/ipt_hashlimit/                   # 存在 NS_IN、NS_OUT
iptables -v -n -L NS_ENF_OUT | head -12          # 白名单 RETURN 计数随上网增长
tail -3 /etc/netscope/data/observe.csv | cut -d, -f1-11
tail -5 /etc/netscope/data/events.log
```

`enforce` 模式下观察计数组（`NS_OBS_*`）不挂载，`observe.csv` 里的 `pre_*` / `out_*` / `in_*` / `rep_*` 计数为 0；判断限速是否命中看 `iptables -v -n -L NS_ENF_OUT` / `NS_ENF_IN` 的丢弃行计数，以及 `/proc/net/ipt_hashlimit/NS_OUT`、`NS_IN` 的设备条目。

### 完全卸载

```sh
/usr/libexec/netscope.sh down
for spec in "-t mangle PREROUTING -i br-lan -p tcp -j NS_ENF_SKIP" \
            "-i br-lan -j NS_ENF_OUT" "-o br-lan -j NS_ENF_IN"; do
  while iptables $spec -D 2>/dev/null; do :; done
done
for chain in NS_OBS_PRE NS_ENF_SKIP NS_OBS_OUT NS_OBS_IN NS_OBS_REP NS_ENF_OUT NS_ENF_IN; do
  iptables -t mangle -F "$chain" 2>/dev/null; iptables -F "$chain" 2>/dev/null
  iptables -t mangle -X "$chain" 2>/dev/null; iptables -X "$chain" 2>/dev/null
done
for set_name in NS_CN NS_LOCAL NS_BIG3 NS_EDGE NS_WL NS_DEV_OUT NS_DEV_IN; do
  ipset destroy "$set_name" 2>/dev/null
done
uci -q delete firewall.netscope && uci commit firewall
/etc/init.d/netscope disable 2>/dev/null
crontab -l 2>/dev/null | grep -v '/usr/libexec/netscope\.sh' | crontab -
/etc/init.d/cron restart
rm -f /usr/libexec/netscope.sh /etc/netscope.env /etc/firewall.netscope.dsh /etc/init.d/netscope
rm -rf /etc/netscope
```

## 6. 实测数据

| 项目 | 数值 |
| --- | ---: |
| `NS_CN` | 4299 条 / 173,576 B |
| `NS_LOCAL` | 10 条 / 1,088 B |
| `NS_BIG3` | 2 条 / 576 B |
| `NS_EDGE` | 101 条 / 4,328 B |
| `NS_WL` | 3 条 / 344 B |
| `NS_DEV_OUT` / `NS_DEV_IN` | 3 条 / 584 B 各 |
| 7 个集合合计内存 | 181,080 B（约 176.8 KB） |
| `MemAvailable` | 756–758 MB（部署前 759.9 MB） |
| 每分钟 `tick` 耗时（`tick_ms`） | 240–380 ms |
| 磁盘占用 | `cn.txt` 66,941 B + 脚本与钩子约 27 KB + 数据 CSV |

## 7. 注意事项

- **仅 IPv4 规则**。路由器没有全局 IPv6 地址与 IPv6 默认路由时，iptables 规则覆盖全部实际出网流量；启用 IPv6 后需要另行补 ip6tables 规则。
- 白名单设备完全不限速；规则按源/目的 IP 命中 `NS_WL` 直接放行。
- 手机靠 DHCP 租约主机名匹配。设备开启随机 MAC 导致租约主机名变化时，`NS_WL` 会漏掉它，需要把新主机名加入 `NS_WL_HOSTNAMES` 并执行 `sync`。
- 未被任何集合覆盖的境外 IPv4（包括 Cloudflare、未收录的域名地址和代理节点地址）全部进入限速；`NS_CN` 是每日更新的国内网段，不是“国内域名清单”。
- `ct` 与 `conntrack_max`、`tick_ms` 等字段写入 `observe.csv` 便于观察性能影响；CSV 超过 `NS_CSV_MAX_BYTES` 时轮转为 `.1`。
- `NS_CN` 文件下载失败或校验条目少于 1000 条时保留旧集合，不覆盖现有规则。
