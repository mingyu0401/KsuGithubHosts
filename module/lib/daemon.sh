#!/system/bin/sh
# ============================================================
#  守护进程：每日定时更新 + 挂载自愈
#  不依赖 crond（Android 无系统级 crond），用轮询实现
# ============================================================

MODID="github_hosts_boost"
# 本脚本位于 lib/ 下，$0 推导会得到 lib 目录，故直接用规范路径
for _c in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
done
[ -z "$MODDIR" ] && MODDIR="${0%/*}/.."
. "$MODDIR/lib/common.sh"

# ---- 防重复启动 ----
if [ -f "$PID_FILE" ]; then
  _old="$(cat "$PID_FILE" 2>/dev/null)"
  if [ -n "$_old" ] && [ -d "/proc/$_old" ]; then
    echo "守护进程已在运行 (PID $_old)"
    exit 0
  fi
fi
echo "$$" > "$PID_FILE" 2>/dev/null

log_rotate
log "守护进程启动 (PID $$)"

# ---- 启动时补更新 ----
_days="$(conf_get BOOT_UPDATE_IF_OLDER_DAYS 1)"
if is_stale_days "$_days"; then
  log "距离上次更新已超过 $_days 天，执行补更新"
  sh "$GH_DIR/lib/update.sh" >/dev/null 2>&1
fi

# ---- 主循环 ----
while true; do
  _interval="$(conf_get DAEMON_INTERVAL 300)"
  [ -z "$_interval" ] && _interval=300

  # 中继守护：中继挂掉时 hosts 指向的 127.0.0.1 会导致全部请求失败，
  # 因此中继优先级高于 hosts 挂载自愈。
  if [ "$(conf_get RELAY_ENABLE 1)" = "1" ]; then
    if ! relay_alive; then
      log "检测到中继未运行，尝试重启"
      start_relay >/dev/null 2>&1
      relay_log_rotate
    fi
  fi

  # 挂载自愈：被意外卸载、或上下文异常导致 netd 读不到时修复
  _t="$(detect_sys_hosts)"
  if [ "$(conf_get MOUNT_ENABLE 1)" = "1" ]; then
    _ctx="$(ls -Z "$MERGED_HOSTS" 2>/dev/null)"
    case "$_ctx" in
      *system_file*)
        is_our_mount "$_t" || { log "检测到 hosts 未被本模块挂载，尝试恢复"; mount_hosts >/dev/null 2>&1; }
        ;;
      *)
        log "检测到合并文件上下文异常，重新生成并挂载"
        umount_hosts >/dev/null 2>&1
        mount_hosts >/dev/null 2>&1
        ;;
    esac

    # 共存保护：叠加模式下若去广告规则意外消失（被对方重挂顶掉），
    # 需要重新叠加，否则去广告会失效。判断依据是生效记录数显著减少。
    _mode="$(conf_get COEXIST_MODE auto)"
    if [ "$_mode" = "auto" ] || [ "$_mode" = "merge" ]; then
      _other="$(detect_other_hosts_module 2>/dev/null)"
      if [ -n "$_other" ]; then
        _cur="$(grep -cvE '^[[:space:]]*(#|$)' "$SYS_HOSTS" 2>/dev/null)"
        _ours="$(grep -cvE '^[[:space:]]*(#|$)' "$MERGED_HOSTS" 2>/dev/null)"
        [ -z "$_cur" ] && _cur=0
        [ -z "$_ours" ] && _ours=0
        # 本模块规则仅几十条；若当前生效数远小于合并文件，说明被顶掉了
        if [ "$_ours" -gt 100 ] && [ "$_cur" -lt $((_ours / 2)) ] 2>/dev/null; then
          log "共存保护：生效记录 $_cur 条远少于合并文件 $_ours 条，重新叠加"
          umount_hosts >/dev/null 2>&1
          mount_hosts >/dev/null 2>&1
        fi
      fi
    fi

    # 解析自检：中继模式下 127.0.0.1 属于预期，不做处理。
    # 非中继模式下 127.0.0.1 说明 netd 读不到合并文件，需强制重挂。
    if [ "$(conf_get RELAY_ENABLE 1)" != "1" ] || ! relay_alive; then
      _probe="$(ping -c 1 -W 2 github.com 2>&1 | head -1 | sed -E 's/.*\(([0-9.]+)\).*/\1/')"
      case "$_probe" in
        127.0.0.1|"")
          log "自检发现 github.com -> [$_probe]，强制重新生成并挂载"
          umount_hosts >/dev/null 2>&1
          mount_hosts >/dev/null 2>&1
          ;;
      esac
    fi
  fi

  # 每日定时更新
  if [ "$(conf_get UPDATE_ENABLE 1)" = "1" ]; then
    if ! updated_today && past_update_time; then
      log "到达每日更新时间 $(conf_get UPDATE_TIME 04:30)，执行更新"
      sh "$GH_DIR/lib/update.sh" >/dev/null 2>&1
    fi
  fi

  sleep "$_interval"
done
