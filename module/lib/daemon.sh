#!/system/bin/sh
# ============================================================
#  守护进程：定间隔更新 + 挂载自愈 + 开机优选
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
_hours="$(conf_get UPDATE_INTERVAL_HOURS 2)"
if [ "$(conf_get UPDATE_ENABLE 1)" = "1" ] && is_stale_hours "$_hours"; then
  log "距离上次更新已超过 $_hours 小时，执行补更新"
  sh "$GH_DIR/lib/update.sh" >/dev/null 2>&1
fi

# ---- 开机后优选（触发点之一）----
# 无论源有没有更新，开机后都要跑一次：网络环境可能已经变了
# （换 Wi-Fi / 切蜂窝），上次的测速结果不再代表当前最快。
if [ "$(conf_get HOSTS_OPTIMIZE 0)" = "1" ]; then
  log "开机优选：重新实测各候选 IP"
  if run_hosts_optimize; then
    build_relay_allowlist >/dev/null 2>&1
    start_relay >/dev/null 2>&1
  else
    log "开机优选未成功，保留原有绑定表"
  fi
fi

# ---- 主循环 ----
# 两层节奏：
#   · 慢轮（DAEMON_INTERVAL，默认 300 秒）：更新、共存巡检、上下文与 NUL
#     检查、解析自检等完整逻辑。
#   · 快检（MOUNT_WATCH_INTERVAL，默认 20 秒）：只做毫秒级的「中继还活着吗」
#     「/system/etc/hosts 还是不是本模块挂载的」。
#
# 为什么必须拆开：hosts 一旦被别的模块顶掉、或挂载丢失，GitHub 域名就会
# 回落到系统解析。本网络实测 github.com 的系统解析结果会被投毒到 Fastly
# 边缘（185.199.108.133），而 Fastly 对任何 SNI 都返回 CN=*.github.io 的证书
# 且 SAN 里含 github.com，于是 TLS 握手照样通过、到 HTTP 层才报
# 「Fastly error: unknown domain: github.com」。
# 原来最长要等 5 分钟才自愈，现在最长 20 秒。
while true; do
  _interval="$(conf_get DAEMON_INTERVAL 300)"
  [ -z "$_interval" ] && _interval=300
  case "$_interval" in ''|*[!0-9]*) _interval=300 ;; esac

  _fast="$(conf_get MOUNT_WATCH_INTERVAL 20)"
  case "$_fast" in ''|*[!0-9]*) _fast=20 ;; esac
  [ "$_fast" -lt 5 ] && _fast=5
  [ "$_fast" -gt "$_interval" ] && _fast="$_interval"

  # 中继守护：中继挂掉时 hosts 指向的 127.0.0.1 会导致全部请求失败，
  # 因此中继优先级高于 hosts 挂载自愈。
  #
  # 「参数与配置不一致」同样要重启：进程活着但带着过期参数时，
  # 用户的开关等于没生效（例如配置是非优选、实际在跑优选），
  # 光靠 relay_alive 判断不出来。
  if [ "$(conf_get RELAY_ENABLE 1)" = "1" ]; then
    if ! relay_alive; then
      log "检测到中继未运行，尝试重启"
      start_relay >/dev/null 2>&1
      relay_log_rotate
    elif ! relay_args_match; then
      # 区分两种「看起来还在跑」：
      #   · 心跳文件不刷新 = 进程假活（监听 socket 还在但不再 accept），
      #     此时所有指向它的域名都会转圈到超时；
      #   · 心跳正常 = 参数/输入文件过期，重启才能让新配置生效。
      if ! relay_heartbeat_fresh 45; then
        log "中继心跳停止（进程假活），强制重启"
      else
        log "检测到中继参数与配置不一致，重启以应用配置"
      fi
      start_relay >/dev/null 2>&1
      relay_log_rotate
    fi
  fi

  # 挂载自愈：被意外卸载、或上下文异常导致 netd 读不到时修复
  _t="$(detect_sys_hosts)"
  if [ "$(conf_get MOUNT_ENABLE 1)" = "1" ]; then
    _ctx="$(ls -Z "$MERGED_HOSTS" 2>/dev/null)"
    case "$_ctx" in
      *system_file*) : ;;
      *)
        log "检测到合并文件上下文异常，重新生成并挂载"
        umount_hosts >/dev/null 2>&1
        mount_hosts >/dev/null 2>&1
        ;;
    esac

    # 合并文件含 NUL 说明写入损坏，必须重新生成，绝不能带着坏文件去自愈
    if has_nul_bytes "$MERGED_HOSTS"; then
      log "检测到合并文件含 NUL 字节（写入损坏），重新生成并挂载"
      umount_hosts >/dev/null 2>&1
      mount_hosts >/dev/null 2>&1
    fi

    # 没有任何模块挂载 hosts 时（双方都掉了），按当前策略恢复
    if ! is_hosts_mounted "$_t"; then
      log "检测到 hosts 未被任何模块挂载，尝试恢复"
      mount_hosts >/dev/null 2>&1
    fi

    # 共存保护：叠加模式下若本模块挂载被对方重挂顶掉，需要重新叠加。
    # 典型场景：去广告模块在解锁后（或用户手动执行 action.sh）会重新
    # umount + bind，把本模块的合并文件整个顶掉，此时 GitHub 加速失效。
    #
    # 判定前必须先清掉 merged_hosts 路径上的外来 bind：
    # 对方会把它的 hosts bind 到本模块的 merged_hosts 上，此时 stat 拿到的是
    # 对方的 inode，is_our_mount 会被误判为「未挂载」，从而无谓地反复重写。
    _mode="$(conf_get COEXIST_MODE auto)"
    if [ "$_mode" = "auto" ] || [ "$_mode" = "merge" ]; then
      _other="$(detect_other_hosts_module 2>/dev/null)"
      if [ -n "$_other" ]; then
        clear_foreign_bind_on_merged "$MERGED_HOSTS" >/dev/null 2>&1
        if ! is_our_mount "$_t"; then
          # 只有对方确实还在生效时才重新叠加；对方已停用则按独占模式处理
          if other_module_effective "$_other"; then
            log "共存保护：本模块挂载已被 [$_other] 顶掉，重新叠加"
            mount_hosts >/dev/null 2>&1
          else
            log "共存保护：本模块未挂载且 [$_other] 未生效，按独占模式恢复"
            mount_hosts >/dev/null 2>&1
          fi
        fi

        # 对方规则源文件健康度巡检：规则数异常骤减说明其数据可能被污染，
        # 早发现可以避免「判定对方未生效 → 切独占 → 继续写坏」的自锁。
        _src="$(find_other_source "$_other" 2>/dev/null)"
        if [ -n "$_src" ]; then
          _sn="$(grep -cvE '^[[:space:]]*(#|$)' "$_src" 2>/dev/null)"
          [ -z "$_sn" ] && _sn=0
          if [ "$_sn" -lt "$(conf_get COEXIST_MIN_RULES 1000)" ] 2>/dev/null; then
            log "警告：[$_other] 的规则源文件 $_src 仅 $_sn 条，异常偏少，可能已损坏"
          fi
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

  # 定间隔更新：距上次成功更新超过 UPDATE_INTERVAL_HOURS 即更新一次。
  # 不再用「每天固定时间」—— 固定时间在设备长期关机或时区变化时会漏更新。
  if [ "$(conf_get UPDATE_ENABLE 1)" = "1" ]; then
    _hours="$(conf_get UPDATE_INTERVAL_HOURS 2)"
    if is_stale_hours "$_hours"; then
      # WebUI 触发的后台任务（下载/优选/重挂）正在跑时让路：
      # 两套流程同时重建派生表、同时重启中继，只会互相踩挂载。
      if job_running; then
        log "后台任务进行中，跳过本轮更新"
      else
        log "距离上次更新已超过 $_hours 小时，执行更新"
        sh "$GH_DIR/lib/update.sh" >/dev/null 2>&1
      fi
    fi
  fi

  # ---- 快检段：慢轮之间只做最便宜的两件事 ----
  # 中继比挂载更致命：中继没跑时 hosts 指向的回环地址无人转发，
  # 所有 GitHub 域名一起挂掉。所以先查中继。
  _tick=0
  while [ "$_tick" -lt "$_interval" ]; do
    if [ "$(conf_get RELAY_ENABLE 1)" = "1" ]; then
      if ! relay_alive; then
        log "快检：中继未运行，立即重启"
        start_relay >/dev/null 2>&1
        relay_log_rotate
      elif ! relay_args_match; then
        log "快检：中继参数与配置不一致，重启以应用配置"
        start_relay >/dev/null 2>&1
        relay_log_rotate
      fi
    fi

    # 挂载在快检里恢复的前提是「不是本模块挂载」这个信号可信：
    # 必须先清掉 merged_hosts 路径上的外来 bind，否则 stat 拿到的是
    # 对方的 inode，会把自己的挂载误判成「被顶掉」，每 20 秒白重挂一次。
    if [ "$(conf_get MOUNT_ENABLE 1)" = "1" ]; then
      _qt="$(detect_sys_hosts)"
      if ! is_our_mount "$_qt"; then
        log "快检：$_qt 已不是本模块挂载，立即恢复"
        clear_foreign_bind_on_merged "$MERGED_HOSTS" >/dev/null 2>&1
        mount_hosts >/dev/null 2>&1
      fi
    fi

    sleep "$_fast"
    _tick=$((_tick + _fast))
  done
done
