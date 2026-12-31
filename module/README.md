# GitHub Hosts 加速（KernelSU / Magisk 模块）

[项目源码](https://github.com/mingyu0401/KsuGithubHosts) · 原创代码采用 GNU AGPL v3.0（AGPL-3.0-only），协议全文见模块包内的 LICENSE。第三方 Hosts 规则遵循各来源的许可条款。

通过 `mount --bind` 覆盖 `/system/etc/hosts` + 本地中继，实现 GitHub 访问加速。
每 2 小时从源注册表拉取最新规则；可在 WebUI 自行添加源。

## 安全性说明

本模块严格遵守以下限制：

| 限制项 | 本模块做法 |
|---|---|
| 不碰内核及分区镜像 | 不使用 fastboot / dd / 块设备写入，不触碰 boot、init_boot、vendor_boot、dtbo、recovery、vbmeta、super |
| 不直接写系统分区 | 不重新挂载 /system、/vendor、/product 等为可写。仅用 `mount --bind` 做路径遮盖 |
| 不绕过 AVB / dm-verity | 不涉及 |
| 不关 SELinux | 保持 Enforcing，仅对模块自身文件设置 `system_file` 上下文（与系统 hosts 一致，供 netd 读取） |

**本模块不使用 systemless 挂载机制**（无 `system/` 目录），
覆盖路径仅一条：`/system/etc/hosts`。

## 工作原理

```
hosts：GitHub 域名 → 127.0.0.1
  → 本地中继监听 127.0.0.1:80/443
  → 从 TLS SNI / HTTP Host 取出域名
  → 按「域名 → IP 绑定表」选上游
  → TCP/TLS 端到端转发（不装证书、不解密）
```

中继对**所有使用 hosts 的应用一视同仁**，不存在「只服务某个浏览器」。
它存在的意义是让 hosts 可以指向回环地址，从而绕开
「浏览器自带 DoH 不读 `/system/etc/hosts`」这个问题 ——
只要连接落到 `127.0.0.1`，由谁发起并不重要。

中继**只认绑定表**（`hosts/relay_pinned_ips.txt`），自身不做 DNS 解析、
不做并发探测。选路全部在生成绑定表时完成，运行时零探测开销。

### 两种模式

| | 默认模式 | hosts 优选模式（实验性） |
|---|---|---|
| 开关 | `HOSTS_OPTIMIZE=0` | `HOSTS_OPTIMIZE=1` |
| 源数量 | **只能一个**（`ACTIVE_SOURCE`） | 可多个（`SELECTED_SOURCES`） |
| 绑定表来源 | 该源 hosts 原样映射，严格绑定 | 多个源的候选实测后按速度排序 |
| IP 失效时 | 只能等下一次更新 | 下次优选会重新挑 |
| 额外开销 | 无 | 每次优选要实测全部候选 |

**不变量**：默认模式下 `SELECTED_SOURCES` 会被强制收敛成 `ACTIVE_SOURCE` 单个值，
不会出现「关了优选却还选中两个源」。优选模式下 `ACTIVE_SOURCE` 取 `SELECTED_SOURCES`
首项。开启优选时默认选中全部源，并把开启前的单源记入 `LAST_SINGLE_SOURCE`；关闭优选时
自动回退到 `LAST_SINGLE_SOURCE`（优选模式下只选一个源时也会更新它）。

### 优选引擎判据

对同一域名的每个候选 IP：

1. **延迟** —— 多轮 TCP 握手取中位数（单次测量噪声太大）
2. **可用性** —— 完整 TLS 握手后发一次 HTTP 请求，确认该节点**确实服务这个域名**

第二步不能省。实测 GitHub 的 Fastly 边缘用一张 `CN=*.github.io` 的通配证书
应答任何 SNI，SAN 里还包含 `github.com`，所以 TLS 握手与证书校验都通过，
直到 HTTP 应用层才返回 `Fastly error: unknown domain`。

排序：验证通过的按延迟升序在前，未通过的保持原顺序在后（作兜底，
全部验证失败时至少还有连上的机会）。

### 优选的触发时机

- 开机后（守护进程启动时）
- 源 hosts 自动更新后（每 2 小时）
- 手动更新后（`action.sh` / WebUI「立即更新」）
- 手动打开优选开关后

## 源管理

源定义在 `conf/sources.prop`，每行一个源：

```
ID|名称|校验标记|URL列表|类型
```

| 字段 | 说明 |
|---|---|
| `ID` | 小写字母/数字/下划线；数据文件为 `hosts/src_<ID>.txt` |
| `名称` | WebUI 显示用 |
| `校验标记` | 下载内容必须包含的包裹标记；`-` 表示只校验记录数 |
| `URL列表` | 空格分隔，按顺序尝试，第一个通过校验的即采用 |
| `类型` | `builtin` 不可删除；`custom` 可在 WebUI 删除 |

内置四个源：

- **ineo6/hosts** —— 域名覆盖广，但 IP 不保证对应该域名
- **GitHub520** —— 每个「域名 → IP」都来自 DNS 解析并做过连通性测试（默认源）
- **godfather1103/github-hosts** —— 定时更新的 GitHub 常用域名 hosts
- **ittuann/GitHub-IP-hosts** —— 每周自动维护，每个域名给出多个实测 IP

WebUI「添加自定义源」填名称 + hosts 文件地址即可，添加时会自动拉取验证一次，
拉不到会撤销，不会留下空源。

### 内容校验

下载后必须满足才接受：

- 含对应源的包裹标记（自定义源可跳过）
- 非 HTML 页面
- 有效记录数 ≥ `MIN_ENTRY_COUNT`（默认 20）

全部 URL 失败时**保留本地既有规则**，不会清空。

## 免重启生效

安装后无需重启，在 root shell 中执行：

```sh
sh /data/adb/modules/github_hosts_boost/apply_now.sh
```

## 配置文件

`conf/config.prop`：

| 键 | 默认 | 说明 |
|---|---|---|
| `MOUNT_ENABLE` | 1 | 是否启用 hosts 覆盖 |
| `UPDATE_ENABLE` | 1 | 是否启用自动更新 |
| `UPDATE_INTERVAL_HOURS` | 2 | 自动更新间隔（小时） |
| `HOSTS_OPTIMIZE` | 0 | 0=默认模式；1=hosts 优选模式（实验性） |
| `ACTIVE_SOURCE` | github520 | 默认模式唯一生效的源 |
| `SELECTED_SOURCES` | github520 | 优选模式选中的源（空格分隔） |
| `OPTIMIZE_ROUNDS` | 3 | 每个候选测几轮，取中位数 |
| `OPTIMIZE_TIMEOUT` | 5 | 单次尝试超时（秒） |
| `OPTIMIZE_CONCURRENCY` | 6 | 同时测多少个候选 |
| `SOURCE_TIMEOUT` | 25 | 单源下载超时（秒） |
| `MIN_ENTRY_COUNT` | 20 | 最少有效记录数 |
| `CUSTOM_HOSTS_ENABLE` | 1 | 是否追加 `hosts/custom_hosts.txt` |
| `CONFLICT_TAKEOVER` | 1 | 与其他 hosts 模块冲突时是否接管 |
| `RELAY_ENABLE` | 1 | 是否启用本地中继（0 时 hosts 直接写真实 IP） |
| `RELAY_ALLOWLIST_ENABLE` | 1 | 中继是否只转发白名单域名 |
| `RELAY_DENY_ENABLE` | 1 | 是否启用拒绝列表 |
| `DAEMON_INTERVAL` | 300 | 守护轮询间隔（秒） |

## 与其他 hosts 模块共存

本模块支持与去广告等 hosts 模块同时工作，双方规则都不丢。

**叠加模式**（`COEXIST_MODE=auto`，默认）：

- 检测到其他 hosts 模块**规则可用**（其源文件规则数 ≥ `COEXIST_MIN_RULES`）时自动启用
- 读取对方的**规则源文件**作为基底，再追加本模块的中继规则
- 双方规则同时生效：去广告规则原样保留，GitHub 域名额外指向本地中继

> 判定依据是「对方源文件规则数够不够」，而不是「`/system/etc/hosts` 当前是否由对方挂载」。
> 后者会自锁：本模块一旦挂上去，挂载源就变成自己的了，于是永远判定「对方未生效」
> → 走独占模式 → 对方的规则被整个丢弃（实测 17297 条掉到 35 条）。

**独占模式**：未检测到其他模块，或对方源文件本身已损坏时启用。
本模块规则 + 系统原始 hosts。

**为什么不用固定等待时间**：去广告模块在开机后会挂载两次——
`post-fs-data` 一次，**屏幕解锁后**再挂一次（会顶掉本模块）。
解锁时刻取决于用户何时解锁屏幕，所以本模块等的是「解锁」这个条件。

| 键 | 默认 | 说明 |
|---|---|---|
| `COEXIST_MODE` | auto | `auto` / `merge` / `replace` |
| `COEXIST_MIN_RULES` | 1000 | 判定对方源文件可用的最小规则数 |
| `COEXIST_WAIT_SECONDS` | 60 | 等待对方内容稳定的超时 |
| `COEXIST_UNLOCK_WAIT` | 300 | 等待屏幕解锁的超时 |

## WebUI

在 KernelSU / APatch 管理器的模块列表中点本模块的「打开」即可看到：

- **实时连通性**：WebUI 可见时并行检测 GitHub 的六个核心 HTTPS 端点，显示 HTTP 状态、耗时及实际连接 IP。每轮结束后间隔 15 秒，页面隐藏或关闭时暂停。
- **状态**：hosts 挂载是否生效、生效规则数、健康检查（文件完整性、外来挂载、
  SELinux 上下文、中继状态、对方规则是否保留）、共存信息、中继与绑定表信息
- **hosts 优选模式（实验性）**：开关 + 上次优选时间 / 候选与绑定条数
- **hosts 源**：默认模式单选、优选模式多选；自定义源可删除
- **添加自定义源**：名称 + hosts 文件地址
- **访问日志**：中继转发记录，按成功 / 白名单拦截 / 连接失败分类着色
- **模块日志**：更新与挂载日志、中继运行日志、优选引擎日志

底部可直接执行「立即更新」和「重新挂载」。

> WebUI 会读**运行中进程的真实参数**来判断模式，不只信配置文件。
> 进程带着过期参数在服务时，界面会给出橙色警告。

## 目录结构

```
module.prop
customize.sh          安装脚本
post-fs-data.sh       开机早期挂载
service.sh            启动中继与守护进程
action.sh             管理器「操作」按钮 / 手动更新
uninstall.sh          卸载恢复
apply_now.sh          免重启立即生效
conf/config.prop      配置
conf/sources.prop     源注册表
lib/common.sh         公共函数库
lib/sources.sh        源注册表、源选择、绑定表与优选
lib/relay.sh          本地中继管理
lib/coexist.sh        与其他 hosts 模块共存
lib/update.sh         下载 + 校验 + 应用
lib/daemon.sh         定间隔更新 + 挂载自愈 + 开机优选
bin/access_relay      中继程序（含优选引擎）
webroot/index.html        WebUI 界面
webroot/status.sh         WebUI 状态采集
webroot/sources.sh        WebUI 源列表采集
webroot/access.sh         WebUI 访问日志采集
webroot/toggle_optimize.sh  优选模式开关
webroot/select_source.sh    选择生效的源
webroot/add_source.sh       添加自定义源
webroot/del_source.sh       删除自定义源
hosts/src_ineo6.txt        源一规则（ineo6/hosts）
hosts/src_github520.txt    源二规则（GitHub520）
hosts/src_godfather.txt    源三规则（godfather1103/github-hosts）
hosts/src_ittuann.txt      源四规则（ittuann/GitHub-IP-hosts）
hosts/custom_hosts.txt     自定义附加规则
hosts/relay_deny_ips.txt   中继拒绝列表
hosts/relay_domains.txt    中继域名清单（由选中源生成，同时是白名单来源）
hosts/relay_allowlist.txt  中继白名单（由 relay_domains.txt 自动派生）
hosts/relay_candidates.txt 优选引擎输入（运行时生成）
hosts/relay_pinned_ips.txt 域名 -> IP 绑定表（运行时生成，中继唯一上游来源）
hosts/system_hosts.bak     系统原始 hosts 备份
hosts/merged_hosts         实际挂载文件（运行时生成）
state/                状态（上次更新、上次优选、来源、PID）
logs/update.log       更新与挂载日志
logs/relay.log        中继运行日志
logs/optimize.log     优选引擎日志
```

## 已知限制

- **默认模式没有选优能力**：绑定表里的 IP 失效时只能等下一次源更新。
  需要自动换节点请打开「hosts 优选模式（实验性）」。
- **绑定表不验证节点是否服务该域名**：默认模式连上就转发。
  Fastly 那种「握手成功但不服务该域」的节点只能靠 `relay_deny_ips.txt` 静态排除。
- **同一域名的多个绑定 IP 按顺序尝试**，不并发竞速；第一个连不上才试下一个。
- **`raw.githubusercontent.com` 可能被网络侧按 SNI 拦截**：
  实测该域名在部分网络下四个 Fastly 边缘 IP 全部 TLS 握手失败，
  而同段的 `avatars.githubusercontent.com` 正常。这与模块无关。

## 卸载

在管理器中卸载即可。`uninstall.sh` 会停止守护进程并卸载 bind 挂载，
系统原始 hosts 自动恢复可见（因为从未被修改过）。
