#!/system/bin/sh
# ============================================================
#  action.sh：KernelSU 管理器「运行」按钮 / 手动执行入口
#  立即更新一次并显示状态（手动更新会触发一次 hosts 优选）
#
#  注意：这里只显示【本次运行】产生的日志行。
#  以前直接 tail 日志尾部，会把上一轮的历史失败信息一起打出来，
#  看起来像是本次被「跳过」，实际上本次可能已经成功更新了。
# ============================================================

MODDIR=${0%/*}
. "$MODDIR/lib/common.sh"

# 收敛陈旧实例：旧代码守护进程会在 20 秒内把挂载改回旧路径，
# 让刚才的更新白做。
prune_stale_daemons

echo "================================"
echo "  GitHub Hosts 加速  $(grep '^version=' "$MODDIR/module.prop" 2>/dev/null | cut -d= -f2)"
echo "================================"

_t="$(detect_sys_hosts)"
if is_our_mount "$_t"; then
  echo "[挂载] 已生效（bind -> $MODID）"
elif is_hosts_mounted "$_t"; then
  echo "[挂载] 被其他模块占用"
else
  echo "[挂载] 未挂载"
fi

enforce_source_selection >/dev/null 2>&1
echo "[模式] $([ "$(conf_get HOSTS_OPTIMIZE 0)" = "1" ] && echo "hosts 优选模式（实验性）" || echo "默认模式（严格绑定）")"
for _id in $(selected_sources 2>/dev/null); do
  printf "[源]   %-14s %5s 条  %s\n" "$_id" "$(source_records "$_id")" "$(source_name "$_id")"
done
echo "[绑定] $(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_PINNED_IPS" 2>/dev/null | tr -d ' ') 条域名->IP"
echo "[中继] $(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_DOMAINS" 2>/dev/null | tr -d ' ') 个加速域名"
echo "[上次更新] $(last_update_text)"
if [ "$(conf_get HOSTS_OPTIMIZE 0)" = "1" ]; then
  echo "[上次优选] $([ -f "$OPTIMIZE_STAMP" ] && cat "$OPTIMIZE_STAMP" 2>/dev/null || echo 从未)"
fi
echo "[更新间隔] 每 $(conf_get UPDATE_INTERVAL_HOURS 2) 小时（$(conf_get UPDATE_ENABLE 1) = 启用）"

# 记录起始行号，用于只显示本次新增的日志
_log_from=0
[ -f "$LOG_FILE" ] && _log_from="$(wc -l < "$LOG_FILE" 2>/dev/null | tr -d ' ')"
case "$_log_from" in ''|*[!0-9]*) _log_from=0 ;; esac

echo ""
echo "正在更新..."
echo ""

if sh "$MODDIR/lib/update.sh"; then
  echo ""
  echo "[成功] 已更新并生效"
  for _id in $(selected_sources 2>/dev/null); do
    printf "[源]   %-14s %5s 条  %s\n" "$_id" "$(source_records "$_id")" "$(source_name "$_id")"
  done
  echo "[绑定] $(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_PINNED_IPS" 2>/dev/null | tr -d ' ') 条域名->IP"
  echo "[来源] $(last_source_text)"
  _rc=0
else
  echo ""
  echo "[失败] 没有任何可用数据，已保留本地既有规则"
  echo "       详见日志：$LOG_FILE"
  _rc=1
fi

echo ""
echo "本次运行日志："
tail -n +$((_log_from + 1)) "$LOG_FILE" 2>/dev/null | tail -n 40
echo ""

# 守护进程：保证跑的是当前代码版本，且只有一个实例
if ensure_daemon >/dev/null 2>&1; then
  echo "[守护] 运行中（PID $(cat "$PID_FILE" 2>/dev/null)）"
else
  echo "[守护] [警告] 未能启动，自动更新与挂载自愈将不可用"
fi
echo ""
exit $_rc
