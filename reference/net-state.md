# net-state.sh：把"有网 / 没网"变成一个标准接口

> 2026-12-13 新增。前面四五个脚本各自判断"有没有网"，同一件事有四种写法；
> 这份文档定义唯一的四态口径与调用方式，新模块只消费，不再自己抄 `case`。

## 1. 为什么不是二态

`generate_204` 探测有四个真实返回值，前三个各有明确含义，不能压成布尔：

| 探测码 | 含义 | 该做什么 | 状态词 |
|---|---|---|---|
| `204` | 线路通、已认证 | 可以出网 | `online` |
| `302` / `200` | 线路通、被门户劫持（未认证） | 催登录，**不是断网** | `captive` |
| `000` / 超时 | 真不通 | 报障、等 DHCP/链路恢复 | `offline` |
| 无默认路由 | 连 NAT 都出不去 | 同上，且不必再花 6 秒探测 | `offline`（code=`noroute`） |
| 探测库缺失 / 无探测地址 | 判不了 | **不要做任何"网坏了"的推断** | `unknown` |

把 302 当断网，历史上真出过事故：开机 180 秒时认证还没走完，`netguard` 用
`network.good` 覆盖了当前配置并把 AP 桥接回退掉——一次"误判没网"造成写盘级持久破坏。
所以 `captive` 必须单独存在。

**`unknown` 也要单独存在**：探针坏了（UCI 配置丢了、`wan-probe.sh` 没装）时，
四个脚本都会"什么都探不出来"，如果这时候把它当成 `offline`，看门狗就会去摘路由、
dns-pin 会把所有候选判死。判不了就别说话，是这个状态存在的全部理由。

## 2. 判据顺序（从便宜到贵）

```
1) 没有默认路由                    → offline / code=noroute   （0 次请求）
2) 共享缓存够新（默认 40s）         → 直接用                  （0 次请求）
3) 缓存过期                        → 自己探一次并原子写回缓存  （1 次请求）
4) 看门狗已标 degraded 且码非 204   → offline（source 带 +guard）
```

为什么默认 TTL 是 40 秒：写方 `campus-guard` 每 20 秒一轮写 `/tmp/wan-probe.cache`，
40 秒覆盖两轮。读方在这个窗口里拿到的都是"别人刚探过的结果"，不会额外产生请求。

为什么第 4 条要看门狗：单次超时不等于链路死了（同一 IP 连测两次才判死，是 dns-pin 的
教训）。`campus-guard` 要求**连续 3 次**失败才标 `degraded`，它的结论比单次码稳；
但它只在状态切换时写标记文件，所以只作为"降级确认"，不能反过来推翻 `204`。

## 3. 库用法（推荐）

```sh
. /usr/libexec/net-state.sh

net_state                                 # 刷新状态，不打印
echo "$NET_STATE $NET_CODE $NET_SOURCE $NET_AGE"
# online 204 cache 3

net_is_online && do_something_needs_internet     # 只认 online
net_is_linked && echo "线路是活的"                 # online 或 captive

net_wait online 120 || echo "两分钟还没网"          # 等，超时返回 124
```

调用后可直接用的变量：

| 变量 | 值 |
|---|---|
| `NET_STATE` | `online` / `captive` / `offline` / `unknown` |
| `NET_CODE` | 原始码：`204` / `302` / `000` / `noroute` |
| `NET_SOURCE` | `cache`（复用） / `probe`（自己探） / `route`（无默认路由） / `nolib` / `nourl`；命中门狗时带 `+guard` |
| `NET_AGE` | 缓存年龄（秒），无缓存时为空 |
| `NET_READY` | `1` = online，`0` = 其它 |

## 4. 命令行用法

```sh
net-state.sh -g                 # online / captive / offline / unknown
                                # 退出码：0=online 1=offline 2=captive 3=unknown
net-state.sh -r                 # 原始码，便于排障时区分 302 与 000
net-state.sh -j                 # {"state":"online","code":"204","age":"3","source":"cache"}
net-state.sh -w online -t 120   # 等到 online；超时退 124
```

退出码是给 `if`/`&&` 用的，状态词是给日志和面板用的——两者都稳定，不要自己再解析。

## 5. 谁在用

| 模块 | 关系 |
|---|---|
| `campus-guard.sh` | **写方**：每 20 秒真探，写 `/tmp/wan-probe.cache` 与 `degraded` 标记。它不调用本库（自己探，不能吃缓存） |
| `wan-probe.sh` | 底层：地址来源（UCI）+ 主备短路探测 + 缓存读写 |
| `diag-log.sh` / `wb-blackbox.sh` / `campus-drcom.sh` | 读方，可直接换成 `net_state`（尚未改，行为等价） |
| `dns-pin.sh` | 2026-12-13 起以它为前置闸：非 `online` 就跳过本轮 |

## 6. 新增模块的推荐写法

```sh
#!/bin/sh
. /usr/libexec/net-state.sh

# 一次性的活：有网就干，没网就直接退出（下次定时再来）
net_state >/dev/null 2>&1
[ "$NET_STATE" = online ] || { logger -t mymod "skip: network $NET_STATE"; exit 0; }

# 常驻循环的活：等网回来，别自己写循环和 sleep
while :; do
    net_wait online 0          # 0 = 只判当前状态，不等
    ...
    sleep 60
done
```

两条纪律：

1. **必须出网的事只认 `online`**。`captive` 下任何 HTTP/HTTPS 都会被门户劫持，
   拿去做质量判断只会得到假阴性。
2. **不要自己 `curl generate_204`**。多一个探测器就多一份"探针坏了"的可能，
   而且会和 `campus-guard` 的结论打架——结论打架时没法判断谁对。

## 7. 已知边界

- 本库只回答"现在能不能出网"，不回答"为什么不能"。原因看 `diag-log` 的
  `p_def=/st=/dns=` 与 `wb-blackbox` 的现场。
- `unknown` 不触发任何动作。若它持续出现，说明 UCI 里的探测地址或
  `wan-probe.sh` 出了问题，应单独修，而不是让下游模块各自兜底。
- 缓存是**按主地址记键**的：换 UCI 里的地址后旧缓存自动失效（`wan_probe_get` 比对 URL）。
