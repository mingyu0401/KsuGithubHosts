#!/system/bin/sh
# ============================================================
#  customize：安装脚本
#  注意：本模块不使用 system/ 目录，不做任何 systemless 替换，
#        仅通过 mount --bind 覆盖 /system/etc/hosts。
# ============================================================

ui_print "================================"
ui_print "  GitHub Hosts 加速"
ui_print "================================"

# 不使用 systemless 挂载机制
SKIPMOUNT=true

MODID="github_hosts_boost"

# ---- 环境检查 ----
if [ ! -d /data/adb/ksu ] && [ ! -d /data/adb/magisk ]; then
  abort "! 未检测到 KernelSU / Magisk 环境"
fi

ui_print "- 检查系统 hosts..."
SYS_HOSTS="/system/etc/hosts"
if [ ! -f "$SYS_HOSTS" ]; then
  for f in /system_ext/etc/hosts /vendor/etc/hosts /product/etc/hosts; do
    [ -f "$f" ] && SYS_HOSTS="$f" && break
  done
fi
[ -f "$SYS_HOSTS" ] || abort "! 未找到系统 hosts 文件"
ui_print "  目标路径：$SYS_HOSTS"

# ---- 冲突检测 ----
# /proc/mounts 格式：设备 挂载点 文件系统 选项...
if awk -v t="$SYS_HOSTS" '$2 == t { f=1 } END { exit(f ? 0 : 1) }' /proc/mounts 2>/dev/null; then
  ui_print "! 检测到已有模块挂载了 $SYS_HOSTS"
  ui_print "  本模块将在下次启动时按 CONFLICT_TAKEOVER 配置处理"
fi

# ---- 备份系统原始 hosts ----
if [ ! -f "$MODPATH/hosts/system_hosts.bak" ]; then
  if awk -v t="$SYS_HOSTS" '$2 == t { f=1 } END { exit(f ? 0 : 1) }' /proc/mounts 2>/dev/null; then
    ui_print "- 系统 hosts 已被挂载，跳过备份"
  else
    cp -f "$SYS_HOSTS" "$MODPATH/hosts/system_hosts.bak" 2>/dev/null \
      && ui_print "- 已备份系统原始 hosts" \
      || ui_print "! 备份失败，将使用默认 localhost 条目"
  fi
else
  ui_print "- 已存在系统 hosts 备份，保留"
fi

# ---- 覆盖安装（升级）时保留用户已有配置与自定义源 ----
# KernelSU / Magisk 安装更新包时先解压到 modules_update/<id>（或临时目录），
# $MODPATH 里放的是压缩包默认配置。若旧安装目录存在，把用户配置与本地已下载的
# 源文件带过来，避免更新后源选择、优选开关与自定义源被重置。
_OLD_DIR="/data/adb/modules/$MODID"
if [ -d "$_OLD_DIR" ] && [ "$_OLD_DIR" != "$MODPATH" ]; then
  if [ -f "$_OLD_DIR/conf/config.prop" ]; then
    cp -f "$_OLD_DIR/conf/config.prop" "$MODPATH/conf/config.prop"
    # 新版本新增的键若旧配置没有，补齐默认值
    for _k in LAST_SINGLE_SOURCE HTTPDNS_PROTECT HTTPDNS_PROTECT_DOMAINS; do
      if ! grep -q "^${_k}=" "$MODPATH/conf/config.prop" 2>/dev/null; then
        case "$_k" in
          LAST_SINGLE_SOURCE) echo "LAST_SINGLE_SOURCE=$(grep '^ACTIVE_SOURCE=' "$MODPATH/conf/config.prop" | head -1 | cut -d= -f2-)" ;;
          HTTPDNS_PROTECT) echo "HTTPDNS_PROTECT=1" ;;
          HTTPDNS_PROTECT_DOMAINS) echo "HTTPDNS_PROTECT_DOMAINS=httpdns.bilivideo.com" ;;
        esac >> "$MODPATH/conf/config.prop"
      fi
    done
  fi
  [ -f "$_OLD_DIR/conf/sources.prop" ] && cp -f "$_OLD_DIR/conf/sources.prop" "$MODPATH/conf/sources.prop"
  [ -f "$_OLD_DIR/hosts/custom_hosts.txt" ] && cp -f "$_OLD_DIR/hosts/custom_hosts.txt" "$MODPATH/hosts/custom_hosts.txt"
  [ -f "$_OLD_DIR/hosts/system_hosts.bak" ] && cp -f "$_OLD_DIR/hosts/system_hosts.bak" "$MODPATH/hosts/system_hosts.bak"
  for _sf in "$_OLD_DIR"/hosts/src_*.txt; do
    [ -f "$_sf" ] && cp -f "$_sf" "$MODPATH/hosts/$(basename "$_sf")"
  done
  ui_print "- 已保留原有配置与自定义源"
fi

# ---- 校验源注册表与预置规则 ----
if [ -f "$MODPATH/conf/sources.prop" ]; then
  _srcs="$(grep -cvE '^[[:space:]]*(#|$)' "$MODPATH/conf/sources.prop" 2>/dev/null | tr -d ' ')"
  [ -z "$_srcs" ] && _srcs=0
  ui_print "- 源注册表：$_srcs 个源"
else
  abort "! 缺少 conf/sources.prop"
fi

for _f in "$MODPATH"/hosts/src_*.txt; do
  [ -f "$_f" ] || continue
  _n="$(grep -cE '^[[:space:]]*[0-9]{1,3}(\.[0-9]{1,3}){3}[[:space:]]+' "$_f" 2>/dev/null | tr -d ' ')"
  [ -z "$_n" ] && _n=0
  ui_print "- 预置规则 ${_f##*/}：$_n 条"
done

# ---- 校验中继 ----
if [ -f "$MODPATH/bin/access_relay" ]; then
  ui_print "- 本地中继：已包含（解决自带 DoH 浏览器绕过 hosts）"
else
  ui_print "! 未包含中继程序，模块将以 hosts 直连模式运行"
  ui_print "  请把 conf/config.prop 中 RELAY_ENABLE 改为 0"
fi

# ---- 权限 ----
ui_print "- 设置权限..."
set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/post-fs-data.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/apply_now.sh" 0 0 0755
set_perm "$MODPATH/lib/common.sh" 0 0 0755
set_perm "$MODPATH/lib/update.sh" 0 0 0755
set_perm "$MODPATH/lib/daemon.sh" 0 0 0755
set_perm "$MODPATH/lib/relay.sh" 0 0 0755
set_perm "$MODPATH/lib/sources.sh" 0 0 0755
set_perm "$MODPATH/lib/coexist.sh" 0 0 0755
set_perm "$MODPATH/bin/access_relay" 0 0 0755
# lib 下所有脚本都要可执行（新增的 lib/apply_bg.sh 会由这里自动覆盖，
# 避免「新加脚本忘了 chmod → 后台任务静默失败」）
for _l in "$MODPATH"/lib/*.sh; do
  [ -f "$_l" ] && set_perm "$_l" 0 0 0755
done
# WebUI 采集与操作脚本需可执行（由 ksu.exec 以 sh 调用，权限给足更稳妥）
for _w in "$MODPATH"/webroot/*.sh; do
  [ -f "$_w" ] && set_perm "$_w" 0 0 0755
done
set_perm "$MODPATH/webroot/index.html" 0 0 0644

# hosts 文件需与系统 hosts 一致的 SELinux 上下文
chcon -R u:object_r:system_file:s0 "$MODPATH/hosts" 2>/dev/null

# ---- 与其他 hosts 模块共存的提示 ----
_other=""
for _d in /data/adb/modules/*; do
  [ -d "$_d" ] || continue
  _id="${_d##*/}"
  [ "$_id" = "$MODID" ] && continue
  [ -e "$_d/disable" ] && continue
  [ -f "$_d/module.prop" ] || continue
  if [ -f "$_d/system/etc/hosts" ] || find "$_d" -maxdepth 3 -type f \( -iname hosts -o -iname all -o -iname reward \) 2>/dev/null | grep -q .; then
    _other="$_id"
    break
  fi
done
if [ -n "$_other" ]; then
  ui_print ""
  ui_print "- 检测到其他 hosts 模块 [$_other]"
  ui_print "  将按 COEXIST_MODE 自动叠加：读取对方规则源文件作基底，"
  ui_print "  再追加本模块中继规则，双方规则同时生效。"
  ui_print "  本模块会等屏幕解锁后再挂载，避免被对方重挂顶掉。"
fi

ui_print ""
ui_print "- 安装完成"
ui_print "  覆盖方式：mount --bind（非 systemless，不写系统分区）"
ui_print "  加速方式：本地中继 + 域名->IP 绑定表（端到端 TLS，不装证书）"
ui_print "  自动更新：每 $(grep -E '^UPDATE_INTERVAL_HOURS=' "$MODPATH/conf/config.prop" 2>/dev/null | cut -d= -f2) 小时"
ui_print "  默认模式：单源严格绑定；可在 WebUI 打开「hosts 优选模式（实验性）」"
ui_print ""
ui_print "  WebUI：管理器模块列表中点「打开」可查看挂载状态、源管理与日志"
ui_print "  可在管理器「操作」中手动立即更新"
ui_print "  免重启生效：见 README 说明"
ui_print ""
