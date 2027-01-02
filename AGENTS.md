# AGENT 贡献纪律

面向在本仓库工作的 AI / 自动化贡献者。动手前先读本文件；涉及路由器操作的，另见 [SKILL.md](SKILL.md) 的操作纪律与部署步骤。

## 0. 两个仓库等权重开发

- 本仓库（sh 版，`gh-campus-network`）与 `gh-campus-network-rust`（Rust 版）是**等权重**的两个仓库：同一个功能、修复或文档改动，除用户明确说明只改其中一个外，两个仓库都要同步落实。
- 没有主次、新旧之分：不要因为改动先在其中一个仓库做过，就默认另一个仓库不用跟进，也不要把其中一个当成另一个的草稿或附属。

## 1. 文档描述要模糊化，不列具体域名

- 面向人的说明（CHANGELOG、README、SKILL、reference、页面文案、demo 说明、提交说明、PR 描述等）**不要写“X 个域名合并为一行 / 某站点的 N 个域名……”这类过细描述**，也不要罗列具体域名、站点清单或真实配置里的域名。
- 需要举例时**最多写一个例子**。用概括说法代替清单：
  - 不要写：`GitHub 的 10 个域名合并为一行、Steam 的 6 个域名合并为一行、example.ai 的 3 个域名合并为一行`。
  - 改写为：`按服务或主域归组，同一服务的多个域名合并为一行（如 GitHub）`。
  - 不要写：`现场追加 a.com、b.net、c.io 等 14 个域名`。
  - 改写为：`现场追加一批直连正常的域名（例如 github.dev）`。
- 功能实现所必需的映射表 / 后缀数组 / 白名单可以留在代码里，但不要在文档、CHANGELOG、提交说明里展开。
- 个人 / 现场信息（真实域名清单、IP、账号、备份文件名中的敏感信息等）不进仓库文档，只写“现场配置已更新 / 已备份”。
- **修改功能时顺带检查历史描述**：同主题的 CHANGELOG 历史条目、相关 README / SKILL / reference 段落、页面文案与 demo 说明；发现过细的域名清单或逐项数量描述，一并模糊化。
- 新增内容先脱敏再写入；不确定是否敏感时按敏感处理。
- 发布说明（GitHub Release 正文）和文档不写“本次仅完成……未改动路由器上的现有配置 / 未改动路由器配置”这类声明句；已经写过的发布说明和文档一并删掉。
- **不写某一次现场部署的实测运行数据**：文档（SKILL、README、CHANGELOG、reference 等）只写固定参数、文件大小与隔离环境下的资源基线，不写某次现场部署前与部署后的可用内存变化、运行时集合占用内存、单轮执行耗时、运行时条目数这类现场测量值。测试记录留在本地报告，不进仓库；改动文档时发现这类残留一并删除。`checks` 工作流会扫描仓库内所有 Markdown 文件拦截这类内容。

## 2. 文档语言纪律

- 面向人的说明（SKILL、README、reference、CHANGELOG、AGENTS、页面文案、demo 说明、提交说明、PR 描述等）除**专有名词**和**文件名**外，一律不准用英文；状态、动作、结果、策略名都要用中文写。
- 典型错误是把命令词、策略名直接当成中文句子的成分：
  - 不要写：`内网访问 1.1.1.1:8888 被 REJECT`。
  - 应写：`内网访问 1.1.1.1:8888 被拒绝`。
- 常见对照：`REJECT` → 拒绝，`ACCEPT` → 放行，`DROP` → 丢弃，`pinned` → 已钉住，`failing` → 异常，`unpinned` → 直连，`online` → 在线，`captive` → 待认证，`offline` → 离线，`unknown` → 未知。确需保留原值时，中文在前、原值放反引号附后，如“被拒绝（`REJECT`）”。
- 允许保留英文的仅限必须逐字照抄的内容：专有名词（OpenWrt、ImmortalWrt、UA3F、Dr.COM、WiFi、HTTP、HTTPS、DoH、IP、MAC、DNS 等）、文件名与路径、命令与参数、代码标识（配置键、字段、函数名）、日志原文、链接。
- 引用命令输出、日志、报错原文时保持原样，不要翻译；解释与结论用中文。

## 3. 避让其他 AGENT 的工作

- 本仓库可能同时有多个 AGENT / 会话在工作（有的在其它分支或工作区 worktree 里）。动手前先 `git status` 看清有没有别人未提交的改动，只改自己任务相关的文件。
- 改文件前重新读取最新内容，其他 AGENT 可能刚改过；不要用基于旧内容的整文件覆盖。
- 不要清理、覆盖、回退或提交别人正在改的文件：不要随手 `git checkout -- .`、`git reset --hard`、`git clean`、`git stash`，也不要顺手把别人没完成的改动一起 `git add` 或提交。
- 提交时只暂存自己改的文件（`git add <文件>`），不要 `git add -A` / `git add .`。
- 不要切换、删除或重置别人正在使用的分支或 worktree；需要并行开发时用自己独立的分支或 worktree。
- 推送或合并前先同步远端最新 `main`，有冲突时只解决自己这边的改动，不要覆盖别人的提交。

## 4. 提交纪律（每次 commit 前必做）

- 未经用户明确要求，不要 `git commit` / `git push`。
- **不要擅自修改版本号**：不得自行决定或顺带改版本号；需要改动版本号时，必须先停手询问用户采用什么版本，并在询问里列出当前的版本，等用户确认后再改。

**网络问题导致命令行推送失败时，等一会多重试几次就行，不要换别的方法提交。** 用 `git push` 时可能因网络超时、连接中断等原因失败，稍等片刻后重试即可（可以多试几次）；不要改用网页、API、其它客户端等方式绕过命令行提交。

**推送：`main` 开了分支保护，不能直接推送，必须创建 PR，等 `privacy` 检查通过后合并。** 做法是把提交推到新分支（如 `git push origin HEAD:refs/heads/<分支名>`），创建以 `main` 为目标的 PR，等待 `privacy` 状态检查通过后合并，最后删除临时分支并把本地 `main` 同步到最新。不要在未通过 PR 的情况下尝试直接推送 `main` 或绕过检查。

**这个仓库是公开的，提交即公开，而且 git 历史不可撤回。** 一次疏忽，真实参数就永久留在 `git log` 里；事后改工作区**没用**，只能重写全部历史 + `force push`，GitHub 上旧对象还可能被缓存。

提交前逐条过：



| 类别            | 占位写法                                 | 真实值绝不能进                         |
| ------------- | ------------------------------------ | ------------------------------- |
| 楼栋 VLAN       | `<楼栋VLAN>`                           | 四位数字，每栋不同                       |
| 校园网 IP        | `10.x.x.x`、`10.x.x.1`、`<探测IP>`       | DHCP 段、网关、解析到的探测地址              |
| 设备 / 芯片       | `<soc>.dbdc.b0.dat`、`MTK Filogic 系列` | 具体型号、整机型号                       |
| 挂载点           | `/mnt/disk`                          | 含房间号 / 姓名的共享盘名                  |
| 账号密码          | `<账号>`、`<密码>`                        | 手机号即账号，绝不写入                     |
| 客户端 IP / MAC  | `10.x.x.x`、`aa:bb:cc:dd:ee:ff`       | 本人或同网段同学的                       |
| 本机路径          | —                                    | `C:/Users/<name>`、`D:/file/...` |
| 令牌 / 私钥 / 身份证 | —                                    | 任何形式                            |

**注意：真实值本身也不能写进文档**，哪怕是以 "举例说这里曾经是 xxx" 的形式 —— 那样等于又泄一次。要拦具体值，用一个**只在本地存在**的黑名单：



```
# 一次性：把真实值写进本地黑名单（已被 .gitignore 忽略，永不提交）
cat > .privacy-terms <<'EOF'
<把真实挂载名、VLAN、网关、芯片型号、整机型号一行一个粘进来>
EOF

# 提交前跑这两条，必须全过
python3 tools/privacy-audit.py     # 期望 CLEAN（加 --history 同时扫提交历史与二进制 blob）
sh tools/privacy-check.sh          # 期望 OK（同时扫暂存区和全部历史）
```

装成钩子，让它自动挡：



```
cat > .git/hooks/pre-commit <<'EOF'
#!/bin/sh
python3 tools/privacy-audit.py || { echo "!! 有敏感信息，提交已阻止"; exit 1; }
sh tools/privacy-check.sh || { echo "!! 命中本地黑名单，提交已阻止"; exit 1; }
EOF
chmod +x .git/hooks/pre-commit
```

**已经提交了才发现**：不要只改文件再提交一次（旧值还在历史里）。用 `git filter-branch -f --tree-filter '<替换脚本>' -- --all`，然后依次 `git update-ref -d refs/original/*` → `git reflog expire --expire=now --all` → `git gc --prune=now`，最后 `git push --force`。少任何一步，`git log --all -p | grep` 都还能搜到。

更省事的等价做法（2026-12-13 实际用过）：装 `pip install git-filter-repo`（国内加 `-i https://mirrors.huaweicloud.com/repository/pypi/simple`），把替换规则写成文件后一次跑完，它会连带清 `refs/original` 和不可达对象：



```
# 规则文件：一行一条 old==>new，长值在前（避免被短值先吃掉）
/mnt/<真实盘名>/<子目录>==>/mnt/disk/share
<真实芯片型号>==><soc>
<校园网关IP>==><探测地址>

git bundle create ~/pre-rewrite.bundle --all        # 先备份，重写不可逆
git filter-repo --force --replace-text replace.txt  # 会移除 origin，跑完重新 add
git remote add origin <url>
git log --all -p | grep -icE '<黑名单用 | 拼起来>'   # 必须为 0
git push --force --all && git push --force --tags
```

**远端不会立刻干净**：force push 只换了分支指向，旧提交仍能按 SHA 取到（GitHub 的 PR 引用 `refs/pull/*`、缓存页面、以及别人本地的旧 clone 都算）。真要抹干净还得：删掉 / 重建那些未合并的 PR 分支 → 向 GitHub Support 发请求清理缓存对象（或直接删库重建）。**在这之前，那个口令 / 值必须视为已泄露，先轮换。**

> 出处：2026-12 这个仓库把真实挂载名、楼栋 VLAN、校园网关、芯片型号、整机型号一起推到了公开仓库，最终靠 19 个提交全量重写才清掉。

## 5. 变量命名纪律

- 脚本（shell / awk / JS 等）里的变量一律用完整可读的英文单词或下划线短语，例如 `host`、`current_ip`、`score_mode`、`probe_ms`、`measure_latency_ms`。
- **禁止单字母变量名**（`i`、`j`、`k`、`n`、`t`、`x`、`h`、`s`、`c`、`p` 等），也禁止无说明的缩写（`psz`、`ch`、`ct`、`cr`、`bs`、`to_n`、`nmeas`、`maxspd`）。
- 循环下标也要写清楚：用 `index` / `inner_idx` / `attempt_index`，不要用 `i` / `j`。
- 内嵌 awk 程序同样适用：数组用 `values` / `ip_list` / `decision_score_list`，循环用 `idx`，临时交换用 `swap_value`；`-v name=` 的参数名必须与 awk 内部变量同步改名。
- 函数参数、`read` 读入的变量、`for` 循环变量、`case` / `$(( ))` 里的裸变量都在约束内；改完同步更新注释里提到的变量名。
- 同一短名在不同函数含义不同时，按函数分别取有意义的名字（例如 `score_mode` 里的 `speed_value`、`opt_switch` 里的 `candidate_score`），不要为了省字复用一个含糊名字。
- **允许保留的短名仅限**：`ip`、`url` 这类通用技术词、位置参数 `$1`/`$2`、外部契约字段（状态行 JSON 的 `h`/`st`/`ip`/`n`/`c`/`sc`/`iv`/`po`/`v`）、环境变量（`EDNS_*` / `DNS_PIN_*`）、文件与目录名。
- **外部契约不改名**：状态行 JSON 字段、环境变量名、配置文件路径、函数名与调用约定属于对外接口，内部变量重命名时不得改动它们；行为保持不变。
- 改名后必须跑语法检查（如 `sh -n <脚本>`、`python3 -m py_compile tools/privacy-audit.py`），确认行为不变再提交。
