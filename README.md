# KsuGithubHosts

![KsuGithubHosts 项目介绍](docs/overview.png)

适用于已 Root 的 ARM64 Android 设备，通过 Hosts 与 Go 本地中继改善 GitHub 仓库浏览、图片加载和 Release 下载体验。

**KernelSU / Magisk · ARM64 · [模块版本](module/module.prop) · [下载](https://github.com/mingyu0401/KsuGithubHosts/releases)**

## 功能

- **本地中继** — 根据域名绑定表连接上游，支持同域备用 IP、错峰重试以及 TLS 握手响应检查。HTTPS 端到端加密，无需安装 CA 证书。
- **多源管理** — 内置四个 Hosts 源，可在 WebUI 添加自定义源并自动校验。
- **自动维护** — 默认每 2 小时更新规则，下载失败时保留旧规则，守护进程检查并恢复异常挂载与中继。
- **WebUI** — 查看模块状态、实时连通性（仅 WebUI 可见时）、域名绑定、HTTPS 连通探测和日志，支持一键导出诊断 ZIP、更新规则、切换来源与重新挂载。
- **规则共存** — 自动检测可用的去广告 Hosts 模块规则并合并，保留双方规则。
- **HTTPDNS 保护** — 合并时放行 `httpdns.bilivideo.com`（可在 `HTTPDNS_PROTECT_DOMAINS` 配置），避免被去广告规则指向 `0.0.0.0` 后落入本地中继导致 HTTPDNS 超时；误入中继的拒绝连接立即回 TCP RST。

## 使用方式

1. 前往 [Releases](https://github.com/mingyu0401/KsuGithubHosts/releases) 下载模块 ZIP。
2. 在 KernelSU 或 Magisk 管理器中安装，按管理器提示使模块生效。
3. 在支持 WebUI 的管理器内打开本模块，检查挂载与中继状态。

已安装的模块可在 Root shell 中免重启应用：

```sh
sh /data/adb/modules/github_hosts_boost/apply_now.sh
```

### Hosts 来源与模式

| 模式 | 来源选择 | 特点 |
| --- | --- | --- |
| 默认（推荐） | 单源，默认 GitHub520 | 基于绑定表连接，同域备用 IP 自动尝试 |
| Hosts 优选（实验性） | 可同时选择多源 | 多轮 TCP 延迟测量及 TLS + HTTP 响应验证，排序候选 IP |

开启优选模式时默认选中全部源，退出优选时自动回退到开启前（或优选内单选时）最后选择的单个源。

内置来源：[GitHub520](https://github.com/521xueweihan/GitHub520)、[ineo6/hosts](https://github.com/ineo6/hosts)、[godfather1103/github-hosts](https://github.com/godfather1103/github-hosts)、[ittuann/GitHub-IP-hosts](https://github.com/ittuann/GitHub-IP-hosts)。

配置文件：[config.prop](module/conf/config.prop) · [sources.prop](module/conf/sources.prop)。

## 安全与兼容性

- 通过 bind 挂载覆盖 Hosts，保留系统分区与 SELinux 状态。
- 默认监听本机回环地址，并按 GitHub 相关域名白名单转发。
- 加速效果取决于实际网络和上游节点状态，部分域名可能仍不可达。
- 当前仅作者双设备测试，欢迎在 [Issues](https://github.com/mingyu0401/KsuGithubHosts/issues) 反馈兼容性问题。

## 本地构建

模块本体位于 [module/](module/)，Go 中继源码位于 [relay_src/](relay_src/)。

```sh
cd relay_src
go test ./...
GOOS=android GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o ../module/bin/access_relay .
cd ..
python make_zip.py
```

Windows 打包脚本会读取模块版本号，将 ZIP 输出到 Downloads。更多配置和操作说明见 [模块文档](module/README.md)。

## 许可证

本项目的原创代码采用 [GNU AGPL v3.0](LICENSE)（AGPL-3.0-only）。内置的第三方 Hosts 规则遵循各来源的许可条款。

---

作者：酷安 @明雨MY
