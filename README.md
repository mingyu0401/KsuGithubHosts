# KsuGithubHosts

KernelSU / Magisk 模块：通过 hosts + 本地中继加速 GitHub 访问。

## 工作原理

```
hosts 把 GitHub 域名指向 127.0.0.1
   ↓ 任何应用解析这些域名都得到 127.0.0.1
本地中继 (127.0.0.1:80/443)
   ↓ 从 TLS ClientHello 的 SNI（或 HTTP Host）取出真实域名
   ↓ 用 DoH + UDP DNS 解析真实 IP（4 个 DoH + 3 个 UDP 并行）
   ↓ 并发探测候选 IP，要求「连上且有首字节响应」，选最快者
   ↓ 端到端字节转发（不装证书、不解密 TLS）
```

相比「hosts 直接写死 IP」的做法：

- 不受上游 IP 失效影响，IP 每次动态选优
- 可解决 Edge / Chrome 自带「安全 DNS」绕过 hosts 的问题
  （它们解析到 127.0.0.1 后连接落到本地中继，由中继重新解析）

## 目录结构

```
module/          模块本体（可直接打包安装）
  bin/access_relay     中继程序（arm64，Go 编译）
  lib/common.sh        公共函数、合并与挂载
  lib/relay.sh         中继启停、白名单生成
  lib/coexist.sh       与其他 hosts 模块共存
  lib/update.sh        每日更新
  lib/daemon.sh        守护进程（定时更新 + 自愈）
  hosts/relay_domains.txt   中继域名清单
  hosts/relay_allowlist.txt 中继白名单（自动生成）
  conf/config.prop          配置
relay_src/       中继源码（Go）
```

## 构建

```sh
cd relay_src
GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -ldflags="-s -w" -o ../module/bin/access_relay .
go test ./...
```

## 打包安装

把 `module/` 下的内容打包为 zip（文件在压缩包根目录），用 KernelSU 管理器安装。

免重启生效：

```sh
sh /data/adb/modules/github_hosts_boost/apply_now.sh
```

## 配置

`conf/config.prop`：

| 项 | 默认 | 说明 |
|---|---|---|
| `RELAY_ENABLE` | 1 | 启用本地中继；0 = hosts 直连模式 |
| `RELAY_ALLOWLIST_ENABLE` | 1 | 只转发白名单内的域名 |
| `COEXIST_MODE` | auto | 与其他 hosts 模块的共存策略 |
| `UPDATE_TIME` | 04:30 | 每日更新时间 |

## 与其他 hosts 模块共存

默认 `COEXIST_MODE=auto`：检测到其他 hosts 模块（如去广告模块）时自动切换为叠加模式——

1. 等对方先完成挂载
2. 读取对方当前生效的 hosts 内容作为基底
3. 追加本模块的中继规则
4. bind 挂载合并结果

双方规则同时生效，互不覆盖。实测与 1.7 万条规则的去广告模块共存，对方规则零丢失。

## 安全说明

- 中继只做 TCP 字节转发，**不终止 TLS**，看不到明文，不装证书
- 默认启用域名白名单，只转发 GitHub 相关域名，不会变成通用出网代理
- 覆盖方式为 `mount --bind`，不写系统分区、不动分区镜像、不改 SELinux 状态
- 中继仅监听 `127.0.0.1`，局域网其他设备无法访问
