# GitHub Hosts 加速（KernelSU / Magisk 模块）

通过 `mount --bind` 覆盖 `/system/etc/hosts`，实现 GitHub 访问加速。
每日定时从 [ineo6/hosts](https://github.com/ineo6/hosts) 拉取最新规则。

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

1. 首次安装时备份系统原始 hosts 到 `hosts/system_hosts.bak`
2. 合并三部分内容生成 `hosts/merged_hosts`：
   - 系统原始 hosts
   - 上游 GitHub 规则
   - 用户自定义规则（`hosts/custom_hosts.txt`）
3. `chcon` 设为 `u:object_r:system_file:s0`（**关键**：否则 netd 读不到）
4. `mount --bind hosts/merged_hosts /system/etc/hosts`
5. 守护进程每 5 分钟检查：挂载丢失则恢复；到达设定时间且当天未更新则拉取

> 更新时采用**原地写入**（`cat > file`）保持 inode 不变，
> 这样已生效的 bind 挂载能直接看到新内容，无需重新挂载。

## 定时更新

- 默认每天 **04:30** 自动更新
- 守护进程轮询实现（Android 无系统级 crond）
- 开机时若距上次更新超过 1 天则立即补更新

### 下载源（双源，互相独立）

**源一 · ineo6/hosts**（域名覆盖广，作为主源）

1. `https://raw.githubusercontent.com/ineo6/hosts/master/hosts`
2. `https://fastly.jsdelivr.net/gh/ineo6/hosts@master/hosts`
3. `https://gcore.jsdelivr.net/gh/ineo6/hosts@master/hosts`
4. `https://cdn.jsdelivr.net/gh/ineo6/hosts@master/hosts`
5. `https://github.com/ineo6/hosts/raw/master/hosts`
6. `https://gitlab.com/ineo6/hosts/-/raw/master/hosts`

**源二 · 521xueweihan/GitHub520**（IP 经可用性验证）

1. `https://raw.hellogithub.com/hosts`（官方更新地址）
2. `https://raw.githubusercontent.com/521xueweihan/GitHub520/main/hosts`
3. `https://fastly.jsdelivr.net/gh/521xueweihan/GitHub520@main/hosts`
4. `https://gcore.jsdelivr.net/gh/521xueweihan/GitHub520@main/hosts`
5. `https://github.com/521xueweihan/GitHub520/raw/main/hosts`

两个源各自 fallback，**任一成功即视为更新成功**；全部失败时**保留本地既有规则**，不会清空。

### 两个源分别提供什么

| 产物 | 来源 | 作用 |
|---|---|---|
| `hosts/relay_domains.txt` | 两源**并集** | 中继加速域名清单（同时是白名单来源） |
| `hosts/relay_seed_ips.txt` | **仅源二** | 中继静态候选 IP，DoH/UDP 全失败时的兜底 |

> 静态候选**只取 GitHub520**。ineo6/hosts 只保证域名齐全，不保证 IP 对应该域名；
> 把它混进候选池会自己制造 `Fastly error: unknown domain` 这类错配故障
> （实测其 `140.82.114.4` 并不服务 `github.com` 主站）。

### 内容校验

下载后必须满足才接受：
- 含对应源的起始标记（源一 `GitHub Host Start`，源二 `GitHub520 Host Start`）
- 含 `Host End` 标记
- 含 `github.com` 记录
- 有效记录数 ≥ 20
- 非 HTML 页面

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
| `UPDATE_ENABLE` | 1 | 是否启用定时更新 |
| `UPDATE_TIME` | 04:30 | 每日更新时间 |
| `BOOT_UPDATE_IF_OLDER_DAYS` | 1 | 开机补更新阈值（天） |
| `SOURCE_TIMEOUT` | 25 | 单源超时（秒） |
| `MIN_ENTRY_COUNT` | 20 | 最少有效记录数 |
| `CUSTOM_HOSTS_ENABLE` | 1 | 是否追加自定义规则 |
| `CONFLICT_TAKEOVER` | 1 | 与其他 hosts 模块冲突时是否接管 |
| `SOURCE1_ENABLE` | 1 | 是否启用源一（ineo6/hosts） |
| `SOURCE2_ENABLE` | 1 | 是否启用源二（GitHub520） |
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
解锁时刻取决于用户何时解锁屏幕，所以本模块等的是「解锁」这个条件，
而不是固定的两分钟。

| 键 | 默认 | 说明 |
|---|---|---|
| `COEXIST_MODE` | auto | `auto` / `merge` / `replace` |
| `COEXIST_MIN_RULES` | 1000 | 判定对方源文件可用的最小规则数 |
| `COEXIST_WAIT_SECONDS` | 60 | 等待对方内容稳定的超时 |
| `COEXIST_UNLOCK_WAIT` | 300 | 等待屏幕解锁的超时 |
| `RELAY_SEED_ENABLE` | 1 | 是否启用静态候选 IP 兜底 |

## WebUI

在 KernelSU / APatch 管理器的模块列表中点本模块的「打开」即可看到：

- **状态**：hosts 挂载是否生效、生效规则数、健康检查（文件完整性、
  外来挂载、SELinux 上下文、中继状态、对方规则是否保留）、共存信息、更新信息
- **下载源**：源一 / 源二的开关。切换后自动重建域名清单与静态候选并重启中继。
  停用某个源**不会删除**它已下载的规则文件，只是不再参与后续更新。
- **访问日志**：中继转发记录，按成功 / 白名单拦截 / 连接失败分类着色
- **模块日志**：更新与挂载日志、中继运行日志

底部可直接执行「立即更新」和「重新挂载」。

### 关于关闭源一（ineo6/hosts）

**关闭它不会改变中继的候选 IP 来源**，实测产物完全不变：

| 产物 | 关闭源一前 | 关闭源一后 |
|---|---|---|
| 加速域名 | 43 | 43 |
| 静态候选 IP | 40 | 40 |

原因：域名清单**只增不删**（保留历史域名，源一的 32 个已全部在内），
静态候选本来就只取源二。源一的价值是**域名覆盖广**（比源二多 `raw.github.com`、
`copilot-proxy.githubusercontent.com` 等），停用它会导致这些域名不再跟进上游变化。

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
lib/common.sh         公共函数库
lib/relay.sh          本地中继管理
lib/coexist.sh        与其他 hosts 模块共存
lib/update.sh         下载 + 校验 + 应用
lib/daemon.sh         定时更新 + 挂载自愈
bin/access_relay      中继程序
webroot/index.html    WebUI 界面
webroot/status.sh     WebUI 状态采集
webroot/access.sh     WebUI 访问日志采集
webroot/toggle_source.sh  WebUI 源开关（写配置 + 重建派生文件 + 重启中继）
hosts/github_hosts.txt      源一规则（ineo6/hosts）
hosts/github520_hosts.txt   源二规则（GitHub520）
hosts/custom_hosts.txt      自定义规则
hosts/relay_domains.txt     中继域名清单（两源并集，同时是白名单来源）
hosts/relay_allowlist.txt   中继白名单（由 relay_domains.txt 自动派生）
hosts/relay_seed_ips.txt    中继静态候选 IP（仅源二，运行时生成）
hosts/system_hosts.bak      系统原始 hosts 备份
hosts/merged_hosts          实际挂载文件（运行时生成）
state/                状态（上次更新时间、来源、PID）
logs/update.log       更新与挂载日志
logs/relay.log        中继运行日志
```

## 卸载

在管理器中卸载即可。`uninstall.sh` 会停止守护进程并卸载 bind 挂载，
系统原始 hosts 自动恢复可见（因为从未被修改过）。
