#!/system/bin/sh
# ============================================================
#  WebUI：hosts 优选模式（实验性）开关
#
#  用法：sh webroot/toggle_optimize.sh <0|1>
#    1 → 开启优选：允许多选源，对每个域名的多个候选 IP 实测后选最快
#    0 → 关闭优选：回到默认模式，强制收敛成【单个】源，严格绑定
#
#  开启时必须跑一次优选（这是需求里「手动打开此模式开关之后」的触发点）。
#  关闭时必须把多选收敛回单选 —— enforce_source_selection 负责这件事。
# ============================================================

MODID="github_hosts_boost"
for _c in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
done
[ -z "$MODDIR" ] && MODDIR="${0%/*}/.."
. "$MODDIR/lib/common.sh"

_val="$1"
case "$_val" in
  0|1) : ;;
  *) echo "参数错误：必须传 0 或 1"; exit 1 ;;
esac

_was="$(conf_get HOSTS_OPTIMIZE 0)"

if ! conf_set HOSTS_OPTIMIZE "$_val"; then
  echo "写入失败：HOSTS_OPTIMIZE 仍为 $(conf_get HOSTS_OPTIMIZE 0)"
  exit 1
fi

log "WebUI 切换：hosts 优选模式 -> $([ "$_val" = "1" ] && echo 开启 || echo 关闭)"

# ---- 收敛源选择 ----
# 关闭时把 SELECTED_SOURCES 压成 ACTIVE_SOURCE 单个值，
# 绝不能残留「关了优选却还选中两个源」的状态。
enforce_source_selection || {
  conf_set HOSTS_OPTIMIZE "$_was"
  echo "源选择收敛失败，已恢复原开关状态"
  exit 1
}

# ---- 让配置生效 ----
# 优先走完整更新（新选中的源可能还没下载过）。
# 下载失败时仍要用本地已有文件重建，否则 hosts 会指向没有绑定 IP 的中继。
if ! sh "$MODDIR/lib/update.sh" >/dev/null 2>&1; then
  log "优选开关后更新失败，改用本地源文件重建"
  if ! apply_all; then
    conf_set HOSTS_OPTIMIZE "$_was"
    enforce_source_selection >/dev/null 2>&1
    echo "生效失败，已恢复原开关状态"
    exit 1
  fi
fi

_n_pin="$(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_PINNED_IPS" 2>/dev/null | tr -d ' ')"
[ -z "$_n_pin" ] && _n_pin=0
_sel="$(selected_sources 2>/dev/null | tr '\n' ' ')"

if [ "$_val" = "1" ]; then
  _opt_note="已实测各候选 IP"
  [ -f "$OPTIMIZE_STAMP" ] && _opt_note="已实测（$(cat "$OPTIMIZE_STAMP" 2>/dev/null)）"
  echo "hosts 优选模式已开启：源 [$_sel]，绑定 $_n_pin 条，$_opt_note"
else
  echo "已回到默认模式：源 [$_sel]，严格绑定 $_n_pin 条"
fi
exit 0
