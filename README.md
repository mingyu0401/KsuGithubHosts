# KsuGithubHosts

KernelSU / Magisk 模块：通过 hosts + 本地中继加速 GitHub 访问。

## 工作原理

```
hosts 把 GitHub 域名指向 127.0.0.1
   ↓ 任何应用解析这些域名都得到 127.0.0.1
本地中继 (127.0.0.1:80/443)
   ↓ 从 TLS ClientHello 的 SNI（或 HTTP Host）取出真实域名
   ↓ 按「域名 → IP 绑定表」选上游（不做 DNS 解析、不做并发探测）
   ↓ 端到端字节转发（不装证书、不解密 TLS）
```

绑定表由模块在更新时生成，有两种模式：

| | 默认模式 | hosts 优选模式（实验性） |
|---|---|---|
| 源数量 | 只能一个 | 可多个 |
| 绑定表 | 该源 hosts 原样映射 | 多个源的候选实测后按速度排序 |
| IP 失效时 | 只能等下一次更新 | 下次优选会重新挑 |

优选引擎的判据是「多轮 TCP 握手取中位数」+「完整 TLS 握手后发 HTTP 请求确认该节点
确实服务这个域名」。第二步不能省：GitHub 的 Fastly 边缘用一张 `CN=*.github.io`
的通配证书应答任何 SNI，SAN 里还包含 `github.com`，TLS 层区分不出来，
要到 HTTP 应用层才会返回 `Fastly error: unknown domain`。

相比「hosts 直接写死 IP」的做法：

- 可解决 Edge / Chrome 自带「安全 DNS」绕过 hosts 的问题
  （它们解析到 127.0.0.1 后连接落到本地中继，由中继按绑定表转发）
- 优选模式能自动绕开失效节点，默认模式则零探测开销

## 目录结构

```
module/          模块本体（可直接打包安装）
  bin/access_relay          中继程序 + 优选引擎（arm64，Go 编译）
  lib/common.sh             公共函数、合并与挂载
  lib/sources.sh            源注册表、源选择、绑定表与优选
  lib/relay.sh              中继启停、白名单生成
  lib/coexist.sh            与其他 hosts 模块共存
  lib/update.sh             下载 + 校验 + 应用
  lib/daemon.sh             守护进程（定间隔更新 + 自愈 + 开机优选）
  conf/config.prop          配置
  conf/sources.prop         源注册表
  hosts/src_<ID>.txt        各源规则
  hosts/relay_domains.txt   中继域名清单（由选中源生成）
  hosts/relay_allowlist.txt 中继白名单（自动生成）
  hosts/relay_pinned_ips.txt 域名 → IP 绑定表（运行时生成）
  webroot/                  WebUI
relay_src/       中继与优选引擎源码（Go）
```

## 构建

```sh
cd relay_src
GOOS=android GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o ../module/bin/access_relay .
go test ./...
```

## 打包安装

运行 `python make_zip.py`：读取 `module/module.prop` 的版本号，把 `module/` 下的内容打包为
`Downloads\KsuGithubHosts-<版本>.zip`（文件在压缩包根目录），用 KernelSU 管理器安装。

免重启生效：

```sh
sh /data/adb/modules/github_hosts_boost/apply_now.sh
```

## 配置

`conf/config.prop`：

| 项 | 默认 | 说明 |
|---|---|---|
| `HOSTS_OPTIMIZE` | 0 | 0=默认模式；1=hosts 优选模式（实验性） |
| `ACTIVE_SOURCE` | github520 | 默认模式唯一生效的源 |
| `SELECTED_SOURCES` | github520 | 优选模式选中的源（空格分隔） |
| `UPDATE_INTERVAL_HOURS` | 2 | 自动更新间隔（小时） |
| `RELAY_ENABLE` | 1 | 启用本地中继；0 = hosts 直连模式 |
| `RELAY_ALLOWLIST_ENABLE` | 1 | 只转发白名单内的域名 |
| `COEXIST_MODE` | auto | 与其他 hosts 模块的共存策略 |

`conf/sources.prop` 每行一个源：`ID|名称|校验标记|URL列表|类型`。
WebUI 可直接添加自定义源。

## 与其他 hosts 模块共存

默认 `COEXIST_MODE=auto`：检测到其他 hosts 模块（如去广告模块）时自动切换为叠加模式——

1. 等对方先完成挂载（含屏幕解锁后的第二次重挂）
2. 读取对方的**规则源文件**作为基底（不是当前生效的 hosts，那会与本模块形成回环）
3. 追加本模块的中继规则
4. bind 挂载合并结果

双方规则同时生效，互不覆盖。实测与 1.7 万条规则的去广告模块共存，对方规则零丢失。

## 安全说明

- 中继只做 TCP 字节转发，**不终止 TLS**，看不到明文，不装证书
- 默认启用域名白名单，只转发 GitHub 相关域名，不会变成通用出网代理
- 覆盖方式为 `mount --bind`，不写系统分区、不动分区镜像、不改 SELinux 状态
- 中继仅监听 `127.0.0.1`，局域网其他设备无法访问

## 已知限制

- 默认模式没有选优能力，绑定表里的 IP 失效时只能等下一次源更新
- 绑定表不验证节点是否服务该域名，Fastly 那类错配只能靠
  `hosts/relay_deny_ips.txt` 静态排除
- `raw.githubusercontent.com` 可能被网络侧按 SNI 拦截（实测四个 Fastly 边缘 IP
  全部 TLS 握手失败，而同段的 `avatars.githubusercontent.com` 正常），与模块无关
