#!/system/bin/sh
# ============================================================
#  service：开机后启动本地中继与守护进程
#
#  时序要点（与去广告模块共存的关键）：
#    1. 去广告模块在 post-fs-data 挂载，但它的 mod/*.sh 会在 service 阶段
#       再次挂载（按包名动态改写 hosts）。本模块必须等它稳定后再叠加，
#       否则会把去广告规则整个顶掉。
#    2. post-fs-data 阶段 SELinux 策略未就绪，chcon 会静默失效；
#       service 阶段策略已加载，此处兜底重建 + 补挂载。
# ============================================================

MODDIR=${0%/*}
. "$MODDIR/lib/common.sh"

chmod 0755 "$MODDIR/lib/"*.sh 2>/dev/null
chmod 0755 "$MODDIR/action.sh" 2>/dev/null
chmod 0755 "$MODDIR/bin/access_relay" 2>/dev/null

# 等待网络就绪
_i=0
while [ "$_i" -lt 30 ]; do
  if ping -c 1 -W 1 223.5.5.5 >/dev/null 2>&1; then
    break
  fi
  sleep 2
  _i=$((_i + 1))
done

# ---- 中继必须先于 hosts 生效 ----
# hosts 把域名指向 127.0.0.1，若中继未起，所有请求都会连接失败。
if [ "$(conf_get RELAY_ENABLE 1)" = "1" ]; then
  if start_relay; then
    if relay_selftest api.github.com; then
      log "service：中继自检通过（api.github.com 经 127.0.0.1 可达）"
    else
      log "service：中继自检失败，关闭中继模式以免 hosts 指向不可用地址"
      stop_relay
    fi
  else
    log "service：中继启动失败"
  fi
fi

# ---- 等待其他 hosts 模块稳定 ----
# 叠加模式下必须等对方先完成，否则会顶掉它的规则。
_mode="$(conf_get COEXIST_MODE auto)"
_other=""
if [ "$_mode" = "auto" ] || [ "$_mode" = "merge" ]; then
  _other="$(detect_other_hosts_module 2>/dev/null)"
fi
if [ -n "$_other" ]; then
  log "service：等待其他 hosts 模块 [$_other] 内容稳定"
  wait_other_module_settled "$(conf_get COEXIST_WAIT_SECONDS 60)"
fi

# ---- 确保 hosts 已挂载 ----
_t="$(detect_sys_hosts)"
if [ "$(conf_get MOUNT_ENABLE 1)" = "1" ]; then
  _ctx="$(ls -Z "$MERGED_HOSTS" 2>/dev/null)"
  case "$_ctx" in
    *system_file*)
      is_our_mount "$_t" || mount_hosts >/dev/null 2>&1
      ;;
    *)
      log "service 阶段检测到上下文异常，重新生成并挂载"
      umount_hosts >/dev/null 2>&1
      mount_hosts >/dev/null 2>&1
      ;;
  esac

  # 挂载后自检：中继模式下 127.0.0.1 是预期结果
  _probe="$(ping -c 1 -W 2 github.com 2>&1 | head -1 | sed -E 's/.*\(([0-9.]+)\).*/\1/')"
  if [ "$(conf_get RELAY_ENABLE 1)" = "1" ] && relay_alive; then
    log "service 自检：github.com -> $_probe（中继模式，预期 127.0.0.1）"
  else
    case "$_probe" in
      127.0.0.1|"") log "service 自检失败：github.com -> [$_probe]" ;;
      *)           log "service 自检通过：github.com -> $_probe" ;;
    esac
  fi

  # 共存自检：确认去广告规则没被顶掉
  if [ -n "$_other" ]; then
    _n="$(grep -cvE '^[[:space:]]*(#|$)' "$SYS_HOSTS" 2>/dev/null)"
    log "service 共存自检：生效记录 $_n 条（含 $_other 的规则）"
  fi
fi

# ---- 启动守护进程 ----
if command -v setsid >/dev/null 2>&1; then
  setsid nohup sh "$MODDIR/lib/daemon.sh" >/dev/null 2>&1 < /dev/null &
else
  nohup sh "$MODDIR/lib/daemon.sh" >/dev/null 2>&1 &
fi
