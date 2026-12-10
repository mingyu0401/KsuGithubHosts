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

### 下载源（按顺序 fallback）

1. `https://raw.githubusercontent.com/ineo6/hosts/master/hosts`（主源）
2. `https://fastly.jsdelivr.net/gh/ineo6/hosts@master/hosts`
3. `https://gcore.jsdelivr.net/gh/ineo6/hosts@master/hosts`
4. `https://cdn.jsdelivr.net/gh/ineo6/hosts@master/hosts`
5. `https://github.com/ineo6/hosts/raw/master/hosts`
6. `https://gitlab.com/ineo6/hosts/-/raw/master/hosts`

全部失败时**保留本地既有规则**，不会清空。

### 内容校验

下载后必须满足才接受：
- 含 `GitHub Host Start` / `GitHub Host End` 标记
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
| `DAEMON_INTERVAL` | 300 | 守护轮询间隔（秒） |

## 与其他 hosts 模块共存

若设备上已有其他 hosts 模块（如去广告模块）：

- 两者都挂载 `/system/etc/hosts` 会冲突，只有后挂载的生效
- `CONFLICT_TAKEOVER=1`（默认）：本模块卸载对方挂载后接管
- `CONFLICT_TAKEOVER=0`：仅告警，不接管
- 建议：**停用其中一个**，或让去广告模块把 GitHub 域名加入放行名单

## 目录结构

```
module.prop
customize.sh          安装脚本
post-fs-data.sh       开机早期挂载
service.sh            启动守护进程
action.sh             管理器「操作」按钮 / 手动更新
uninstall.sh          卸载恢复
apply_now.sh          免重启立即生效
conf/config.prop      配置
lib/common.sh         公共函数库
lib/update.sh         下载 + 校验 + 应用
lib/daemon.sh         定时更新 + 挂载自愈
hosts/github_hosts.txt   上游规则
hosts/custom_hosts.txt   自定义规则
hosts/system_hosts.bak   系统原始 hosts 备份
hosts/merged_hosts       实际挂载文件
state/                状态（上次更新时间、来源、PID）
logs/update.log       日志
```

## 卸载

在管理器中卸载即可。`uninstall.sh` 会停止守护进程并卸载 bind 挂载，
系统原始 hosts 自动恢复可见（因为从未被修改过）。
