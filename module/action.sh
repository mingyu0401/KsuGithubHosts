#!/system/bin/sh
# ============================================================
#  action：KernelSU 管理器「操作」按钮 / 手动执行入口
#  立即更新一次并显示状态（手动更新会触发一次 hosts 优选）
# ============================================================

MODDIR=${0%/*}
. "$MODDIR/lib/common.sh"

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
else
  echo ""
  echo "[失败] 所有下载源均不可用，已保留本地既有规则"
  echo "       详见日志：$LOG_FILE"
fi

echo ""
echo "最近日志："
tail -n 12 "$LOG_FILE" 2>/dev/null
