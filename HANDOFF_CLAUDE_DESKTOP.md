# 交接提示词 · GitHub Hosts 加速（KernelSU 模块）

> **用法**：把本文件全文粘贴到 Claude Desktop 的 Project Instructions，或作为新对话的第一条消息。
> 之后每次提问都不用重复背景，直接说「改 XXX」「查 XXX」即可。

---

## 0. 协作方式（先读这条，决定后面一切）

**你（Claude Desktop）默认没有设备访问权。**

- 你**不能**直接跑 `adb`、不能读手机文件、不能看 `/proc`。
- 涉及设备的操作，请给我**可直接整段粘贴的单行命令**，我执行后把输出贴回给你。
- 涉及本地文件的操作，如果你有文件访问能力就自己读；没有就让我贴内容。

**我的回答习惯**：我贴回来的输出可能带编码/换行问题，你不要假设它完整；关键判断请让我用 `wc -l`、`md5sum`、`grep -c` 之类的**计数命令**复核，而不是靠肉眼比对。

**环境**：Windows 11 + Git Bash（`MSYS_NO_PATHCONV=1`），adb 走**无线调试**，IP:端口每次都不一样（近期用过 `192.168.137.169:35491`、`192.168.137.207:42145`）。每次开头我都会给你新的 `adb connect` 地址。

---

## 1. 项目是什么

一个 **KernelSU / Magisk 模块**，目标是让 Android 手机在**校园网（DNS 投毒 + 针对 GitHub 网段丢包限速）**环境下正常访问 GitHub。

核心手法两条，都**不碰分区、不装证书、不解密 TLS**：

1. **`mount --bind` 覆盖 `/system/etc/hosts`** —— 把 GitHub 域名指向回环地址。
2. **本地 Go 中继（`bin/access_relay`）** —— 在 `127.0.0.x:80/443` 监听，从 TLS SNI / HTTP Host 取域名，按**静态绑定表**选上游 IP，做 TCP 层端到端转发。

为什么需要中继：浏览器自带 DoH 不读 `/system/etc/hosts`。把域名指到回环地址后，连接必然落到本地中继，由中继决定出网 IP。**与具体哪个浏览器无关**，所有走 hosts 的应用一视同仁。

设计上中继**只认绑定表**（`hosts/relay_pinned_ips.txt`），运行时**零 DNS 解析、零探测**。所有选路都在生成绑定表时完成。

---

## 2. 路径与环境

| 用途 | 路径 |
|---|---|
| 开发目录（git 仓库，唯一） | `C:\ClaudePLAY\KsuGithubHosts\` |
| 模块本体（打包源） | `C:\ClaudePLAY\KsuGithubHosts\module\` |
| 中继 Go 源码 | `C:\ClaudePLAY\KsuGithubHosts\relay_src\`（`main.go` / `optimize.go`） |
| 打包脚本 | `C:\ClaudePLAY\KsuGithubHosts\make_zip.py` |
| 调试探针（**不打包**，已 gitignore） | `C:\ClaudePLAY\KsuGithubHosts\.probe\` |
| 参考资料（不打包，已 gitignore） | `C:\ClaudePLAY\KsuGithubHosts\ref\` |
| 产物输出 | `C:\Users\Elaina\Downloads\` |
| 设备内模块目录 | `/data/adb/modules/github_hosts_boost/` |
| hosts 挂载源（运行时） | `/data/misc/github_hosts_boost/merged_hosts` |

**注意**：`C:\ClaudePLAY\KsuGithubHosts` 既是 git 仓库也是唯一开发目录（2026-12-28 合并了原 `C:\ClaudePLAY\hostsspeed2`，后者已删除）。远端 `https://github.com/mingyu0401/KsuGithubHosts.git`，提交后不主动 push。

**中继二进制**：`module/bin/access_relay` 是预编译的 **ELF64 AArch64**（约 5.7 MB）。改了 `relay_src/*.go` 必须重新交叉编译替换，否则只改 Go 源码等于没改。

---

## 3. 红线（任何改动都不能违反）

1. **不写** boot / init_boot / vendor_boot / dtbo / recovery / vbmeta / super。
2. **不用** `fastboot` / `dd` 写分区；不碰块设备。
3. **不绕过** AVB / dm-verity。
4. **SELinux 保持 Enforcing**。只允许对模块自身文件打 `chcon system_file`（与系统 hosts 一致，供 netd 读）。
5. **不把** `/system` `/vendor` `/product` 重挂为可写。只用 `mount --bind` 做路径遮盖。
6. **不使用** systemless 机制（无 `system/` 目录），覆盖路径**只有一条**：`/system/etc/hosts`。
7. **AI 不得自行重启手机**。需要重启必须先问我。
8. **不装证书、不解密 TLS**。中继是 TCP 层透明转发。
9. 中继有**域名白名单**（`RELAY_ALLOWLIST_ENABLE=1`），不得改成开放代理。

---

## 4. 不可回退的既有行为（六项）

这些是之前明确要求实现并验收过的，**改代码时不能顺手"优化"掉**：

1. **每 2 小时自动更新**（`UPDATE_INTERVAL_HOURS=2`），开机后若已超期立即补一次。
2. **非优选为默认**（`HOSTS_OPTIMIZE=0`），优选是实验性功能。
3. **默认单源**（`ACTIVE_SOURCE=github520`），且不变量：关掉优选时 `SELECTED_SOURCES` 强制收敛为该单源，不会出现「关了优选还选两个源」。
4. **WebUI 自定义源**（`webroot/add_source.sh` / `del_source.sh`），用户可自行增删源。
5. **优选多源测速**（`OPTIMIZE_ROUNDS/TIMEOUT/CONCURRENCY/TOTAL_TIMEOUT`）：多轮 TCP 握手取中位数 + 完整 TLS 后发一次 HTTP 确认「该节点确实服务这个域名」。第二步不能省（见第 7 节第 3 条）。
6. **四个优选触发时机**：开机后、源自动更新后、手动更新后、打开优选开关后。

另外：**与去广告模块 `GGAT_10007` 共存**（`COEXIST_MODE=auto` → 叠加模式），不得顶掉对方的 1.7 万条规则。

---

## 5. 代码地图

```
module/
├── module.prop          版本号（version / versionCode），打包脚本从这里读
├── post-fs-data.sh      最早阶段：拉起挂载（此时 /data 刚解密）
├── service.sh           开机服务：等解锁 → 建 hosts → 起中继 → ensure_daemon
├── apply_now.sh         免重启生效（手动执行）
├── action.sh            KernelSU 管理器里的「操作」按钮
├── uninstall.sh         卸载清理（含 /data/adb 外的运行时目录）
├── customize.sh         安装期钩子
├── conf/
│   ├── config.prop      主配置（间隔、模式、共存、中继参数）
│   ├── sources.prop     源注册表
│   ├── fallback_ips.prop 同域兜底地址
│   └── extra_domains.prop 额外域名
├── hosts/
│   ├── src_github520.txt / src_ineo6.txt   源规则（下载缓存）
│   ├── custom_hosts.txt                    用户自定义规则
│   ├── relay_domains.txt                   中继白名单（自动生成）
│   ├── relay_deny_ips.txt                  永久排除的上游 IP
│   └── relay_allowlist.txt
├── lib/
│   ├── common.sh   (968 行) 路径/配置/日志/build_merged/mount_hosts/ensure_daemon
│   ├── sources.sh  (815 行) 源下载、解析、优选引擎、绑定表生成
│   ├── relay.sh    (494 行) 中继启停、vhost 分组、健康检查、签名比对
│   ├── coexist.sh  (327 行) 叠加模式（读对方规则作基底再追加）
│   ├── daemon.sh   (299 行) 守护主循环：慢轮巡检 + 快检
│   ├── update.sh   (111 行) 一次完整更新的编排
│   └── apply_bg.sh  (82 行) 后台应用的包装
├── bin/access_relay     Go 中继（预编译）
└── webroot/             WebUI（_collect.sh 出 JSON，ui.js 渲染）
```

**运行时产物（不打包）**：`logs/`、`state/`、`hosts/merged_hosts*`、`hosts/system_hosts.bak`、`hosts/relay_pinned_ips.txt`、`hosts/relay_candidates.txt`。

---

## 6. 必须理解的五个机制

### 6.1 挂载接管（`mount_hosts`）

三层 `umount` 尝试 → `mount --bind` → **inode 校验**（`%d:%i` 比对，确认挂上的确实是我们的文件）→ `chcon system_file` → **NUL 字节校验**。

`build_merged()` 必须**原地写入**（保持 inode 不变）。若用 `mv` 替换文件，已有 bind 挂载仍指向旧 inode，新内容不生效。

### 6.2 原地写入（`write_inplace`）

`cat tmp > out` 会**先把文件截断为 0 再写**，1.7 万行重写期间读方会撞见空文件 → hosts 变空 → GitHub 全挂。

现在用 `dd conv=notrunc` + `truncate -s`：保持 inode 且不产生空窗口。**任何重写 merged_hosts 的地方都必须走这个函数。**

### 6.3 守护进程单实例（`ensure_daemon`）

- 权威锁：目录锁 `state/.daemon.lock`（目录 `mkdir` 是原子的）。
- 代码指纹：`lib/*.sh` + `module.prop` 的 md5 存进 `state/daemon.build`。
- 启动时 `prune_daemons` 干掉所有其它实例；指纹不一致则 `exec` 原地重启。
- **所有入口**（`service.sh` / `apply_now.sh` / `action.sh`）统一走 `ensure_daemon`。
- `trap` 的 TERM 分支**必须 `exit`**，否则杀不掉只能 `-9`。

### 6.4 vhost 分组（回环地址分散）

`hosts/relay_vhost.txt`（运行时生成）把域名分到 `127.0.0.1 ~ 127.0.0.30`。中继为**每个地址各开一个监听**。

原因见第 7 节第 3 条。**`build_merged()` 和 `build_merged_overlay()` 两条路径都必须按 vhost 分配，不得硬编码 `127.0.0.1`。**

### 6.5 叠加模式（`coexist.sh`）

检测到其他模块已挂载 hosts（规则数 ≥ `COEXIST_MIN_RULES=1000`）时：
读对方规则源文件作基底 → 追加本模块规则 → 写自己的 `merged_hosts` → 接管挂载。

还要**等屏幕解锁**（`COEXIST_UNLOCK_WAIT`），因为去广告模块会在解锁后重新挂载顶掉我们。

---

## 7. 已修复的根因（含证据，请勿"简化"回来）

### 7.1 hosts 挂载源不能在 `/data/adb` 下（v3.0.3）

**KernelSU 会从每个应用进程的 mount namespace 里剥掉所有「源路径位于 `/data/adb`」的挂载**（这是它向应用隐藏模块文件的手段）。

后果：root shell 里自检全绿、`curl` 返回 200，但**浏览器读不到 hosts**，按投毒 DNS 直连 Fastly 边缘 → `Fastly error: unknown domain: github.com`。

A/B 实测（同内容、同挂载点，只换源）：

| 挂载源 | 新启动应用内可见 |
|---|---|
| `/data/adb/modules/.../hosts/merged_hosts` | ❌ 0 条 |
| `/data/adb/ghb_hosts/merged_hosts` | ❌ 0 条 |
| `/data/local/tmp/h`、`/data/misc/ghb/h`、`/dev/ghb/h`、`/data/system/ghb/h` | ✅ 11 条 |

修复：`_pick_merged_dir()` 按 `/data/misc` → `/data/system` → `/data/local/tmp` 降级选取，`MERGED_HOSTS` 迁出 `/data/adb`。`uninstall.sh` 需显式清理该目录。

**判定方法**：`grep -c` 应用进程的 `/proc/<pid>/root/system/etc/hosts`，若只有 `127.0.0.1 localhost` 就是被剥了。

### 7.2 守护进程多实例互抢挂载（v3.0.4）

现象：4 个 `daemon.sh` 同时在跑，挂载源每 10 秒在 `/data/adb/...` 和 `/data/misc/...` 之间翻转；翻到 `/data/adb` 时应用立刻失效。

三个叠加缺陷：
1. 防重复**只靠 pid 文件** → 模块重装 / `state` 被清后旧进程永生。
2. 旧进程内存里是**旧代码**（旧 `MERGED_HOSTS`），新旧互判「不是我挂的」，你卸我挂死循环。
3. `trap ... TERM` 的清理函数**没有 `exit`** → 杀不掉只能 `-9`，越杀越多。

修复见 6.2 / 6.3。

### 7.3 叠加模式把 vhost 分组废掉 → HTTP/2 串域（v3.0.5）

叠加模式那段代码**硬编码了 `127.0.0.1`**，把 49 个域名全压到一个地址；而 `relay_vhost.txt` 要求分散到 `.3/.5/.9/.10/.12/.30`。中继确实开了 30 个监听，但 hosts 只用一个，分组形同虚设。

串域链条（**理解这个，才能理解为什么不能合并地址**）：

1. 浏览器看到所有 GitHub 域名解析到**同一 IP**。
2. Fastly 边缘对任意 SNI 都回 `CN=*.github.io`，SAN 里**含 `github.com`** → 证书校验通过。
3. 浏览器触发 **HTTP/2 连接合并**（同 IP + 端口 & 证书覆盖 → 复用同一条 TCP/TLS）。
4. 中继是透明 TCP 转发，**只在 ClientHello 读一次 SNI**，之后无法按 `:authority` 再分流。
5. `github.com` 的请求被塞进 `avatars` 那条连接（上游 `185.199.110.133`）→ Fastly 回 **`unknown domain: github.com`**。

副带影响：所有请求挤一条连接共享拥塞窗口，大文件下载从 10 MB/s 掉到几十 KB/s。

修复：`build_merged_overlay()` 复用 `build_merged()` 的 vhost 映射逻辑。

**关键结论：不能用"合并到某个冷门地址"来简化。** `127.0.0.0/8` 整段等价，没有冷门之分；443 非 root 绑不了，能干扰的只有 root 级本地代理且是整段劫持。多地址的唯一目的是**逼浏览器拆连接**。若要避开 `.1`，正确做法是给兜底组换专用地址（如 `.99`），不是合并。

### 7.4 中继识别「TCP 通但 TLS 被掐」（更早）

本网络对 GitHub 边缘 IP 做**分钟级轮换屏蔽**：TCP 三次握手成功，ServerHello 之后被 RST。只测 TCP 会选到假活地址。所以优选必须做到**完整 TLS 握手 + 一次 HTTP 请求确认服务该域名**。

### 7.5 Fastly 通配证书 → 静态排除（`relay_deny_ips.txt`）

`185.199.x` 用 `CN=*.github.io` 应答任意 SNI，TLS 层无从分辨，直到 HTTP 层才报 `Domain Not Found`。只能把这段地址静态列入拒绝表。

---

## 8. 当前状态与产物

- **版本**：`v3.0.10` / `versionCode=310`
- **包**：`C:\Users\Elaina\Downloads\KsuGithubHosts-v3.0.10.zip`（45 文件 / 2.43 MB，由 `make_zip.py` 生成）
- **仓库**：`KsuGithubHosts` 最新提交见 `git log -1`，**未推送**（提交后不主动 push 是硬规则，等用户明说）
- **设备**：HES-W00 / PLK110 双机，KernelSU（MapleSU 5.2.0 / KSU v3.3.1），装了去广告模块 `GGAT_10007` → 走叠加模式；HES-W00 已实装 v3.0.10
- **v3.0.10 改动**：中继非优选探测改为读完整个上游 TLS 握手 flight（拒绝 ServerHello 后被掐断的半截握手，拉黑时长 3 分钟→45 秒，首包超时 1.5→2.5 秒，多候选错峰并发竞速）；健康面板探测增加 PID/cmdline 存活校验与残留 state/临时文件清理。
- **已验证**：hosts 与 vhost 逐条一致、中继 30 个监听、`curl github.com` 连续 4/4 = 200、Edge 加载时到 Fastly 的连接 `uid` 全为 0（中继）且浏览器零直连；v3.0.10 真机 `curl github.com` 12/12 = 200、api.github.com 3/3、codeload.github.com 3/3，relay.log 可见半截握手被拒并自动切换候选

---

## 9. 未解决问题（不要当成 bug 反复修）

1. **release 包下载慢（15~24 KB/s）—— 不是模块的问题。**
   证据：PC 直连同一资源也 **22 KB/s**；手机直连各 `185.199.x` 只有 24~32 KB/s；`ping` GitHub 各 IP **丢包 20~30%**，而 `223.5.5.5` / `8.8.8.8` / `1.1.1.1` / `202.96.209.133` 全部 **0% 丢包**。校园网对 GitHub 网段做丢包式限速，RTT 77 ms + 20% 丢包下 TCP 单流就这速度。**只能走代理，hosts 压不住。**

2. **`raw.githubusercontent.com` 绑的 `185.199.110.133` 返回 000**（该上游超时）。可考虑挪进兜底池，未做。

3. **每次更新完成后中继被重启两次**：`relay.sig` 在起中继之后又被更新的输入文件弄脏。只断一瞬连接，不影响功能。要修得调 `apply_all` 的步骤顺序。

4. **`post-fs-data.sh` 阶段 `/data/misc` 是否已可写，尚未在真实重启后验证。** 万一不可写，`_pick_merged_dir()` 会自动降级到 `/data/system` 或 `/data/local/tmp`，功能不受影响但目录会变（排查时先看实际路径）。

---

## 10. 调试方法论（踩过的坑，直接用）

### 10.1 设备 shell 的限制

设备的 `sh` 是 **toybox**，不是 bash：

- ❌ `for x in ... 2>/dev/null` → `syntax error: unexpected '2> '`（`for` 后面不能带重定向）
- ❌ 进程替换 `<(...)` → `syntax error: unexpected '('`
- ❌ `awk` 没有 `strtonum()`
- ❌ `nsenter -t $P -m` 当 `$P` 为空 → `nsenter: not integer: -m`

### 10.2 adb 引号会被吃坏（最大的坑）

`adb shell 'su -c "..."'` 里的嵌套引号、`awk '$1'`、括号经常被 Windows / adb / su 三层解析吃掉，报 `syntax error at source line 1` 之类。

**正确做法（固定套路）**：

1. 脚本写成 `C:\ClaudePLAY\KsuGithubHosts\.probe\xxx.sh`
2. `export MSYS_NO_PATHCONV=1`
3. `adb -s $D push C:/.../.probe/xxx.sh /data/local/tmp/xxx.sh`
4. `adb -s $D shell 'su -c "sh /data/local/tmp/xxx.sh"'`

**push 源路径必须用 `C:/...` 正斜杠形式**，否则报 `cannot stat`。

### 10.3 起后台进程不能用 nohup

`nohup sh lib/daemon.sh &` 会随 adb shell 退出被连带杀掉。必须：

```sh
setsid sh lib/daemon.sh >/dev/null 2>&1 </dev/null &
```

### 10.4 判断「浏览器到底走了哪条路」

- `grep -c` 应用进程的 `/proc/<pid>/root/system/etc/hosts` → 判断 hosts 可见性
- `/proc/<pid>/net/tcp` 的 `uid` 列 → **`uid=0` 是中继，非 0 是应用直连**。这是区分「串域」和「挂载失效」的关键
- `relay.log` 有转发但页面报错 → 中继没问题，是应用没读到 hosts 或串域
- `relay.log` 一行不增但页面报错 → 应用直连了，抓 `/proc/net/tcp`

### 10.5 日志时区

`relay.log` 自 v3.0.7 起用 **CST（UTC+8）**，与设备 `date` 一致；更早的日志是 UTC（`22:43` = `06:43 CST`）。

### 10.6 常见误判

- ❌ 以为中继假活 → 实际 `curl` 200、日志有转发，中继健康。
- ❌ 以为浏览器缓存旧页面 → 加 `?nocache=` 后 `relay.log` 仍无新增，才转向 mount namespace。
- ❌ 以为 IP 绑定错了导致下载慢 → 查权威 DNS 确认绑定正确，是链路丢包。

---

## 11. 提交规范

1. **默认只做本地 commit，绝不 push。** 只有我明说「推送 / push / 发布 release」才允许碰远端。
2. 一轮对话结束**统一提交一次**，不要中途频繁 commit。
3. **产物文件名必须带版本号**，从 `module.prop` 的 `version=` 读取，不要手写。
4. 改版本流程：先升 `module\module.prop` 的 `version` + `versionCode` → 在仓库根目录跑 `python make_zip.py`（从 `module\` 打包到 Downloads）→ 本地 commit。
5. 提交信息用中文，写清「现象 / 根因 / 修复 / 实测」，本仓库历史提交都是这个格式，可参考。

---

## 12. 接手后第一步

在我提出具体需求前，**不要主动改代码**。先做这三件事即可：

1. 读 `conf/config.prop`，确认你理解了默认模式（单源、非优选）与优选模式的差别。
2. 读 `lib/common.sh` 里的 `_pick_merged_dir()`、`mount_hosts()`、`write_inplace()`、`ensure_daemon()` 四个函数 —— 这是全项目最容易被误改的地方。
3. 告诉我：**你认为当前架构里最脆弱的一环是什么**，以及你会怎么验证它。我会据此判断你是否真的读懂了。

之后按我的指令做事。遇到和本文档冲突的信息，**以本文档 + 我当场给的设备输出为准**，并且**明确告诉我冲突在哪**，不要自己猜。
