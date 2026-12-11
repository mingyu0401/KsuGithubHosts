#!/system/bin/sh
# ============================================================
#  action：KernelSU 管理器「操作」按钮 / 手动执行入口
#  立即更新一次并显示状态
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

echo "[规则] $(grep -cE '^[[:space:]]*[0-9]{1,3}(\.[0-9]{1,3}){3}[[:space:]]+' "$GITHUB_HOSTS" 2>/dev/null | tr -d ' ') 条 GitHub 记录（源一 ineo6/hosts）"
echo "[规则] $(grep -cE '^[[:space:]]*[0-9]{1,3}(\.[0-9]{1,3}){3}[[:space:]]+' "$GH520_HOSTS" 2>/dev/null | tr -d ' ') 条 GitHub 记录（源二 GitHub520）"
echo "[中继] $(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_DOMAINS" 2>/dev/null | tr -d ' ') 个加速域名，$(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_SEED_IPS" 2>/dev/null | tr -d ' ') 条静态候选 IP"
echo "[上次更新] $(last_update_text)"
echo "[来源] $(last_source_text)"
echo "[定时] 每天 $(conf_get UPDATE_TIME 04:30)  （$(conf_get UPDATE_ENABLE 1) = 启用）"
echo ""
echo "正在更新..."
echo ""

if sh "$MODDIR/lib/update.sh"; then
  echo ""
  echo "[成功] 已更新并生效"
  echo "[规则] $(grep -cE '^[[:space:]]*[0-9]{1,3}(\.[0-9]{1,3}){3}[[:space:]]+' "$GITHUB_HOSTS" 2>/dev/null | tr -d ' ') 条记录（源一）"
  echo "[规则] $(grep -cE '^[[:space:]]*[0-9]{1,3}(\.[0-9]{1,3}){3}[[:space:]]+' "$GH520_HOSTS" 2>/dev/null | tr -d ' ') 条记录（源二）"
  echo "[来源] $(last_source_text)"
else
  echo ""
  echo "[失败] 所有下载源均不可用，已保留本地既有规则"
  echo "       详见日志：$LOG_FILE"
fi

echo ""
echo "最近日志："
tail -n 12 "$LOG_FILE" 2>/dev/null
