#!/system/bin/sh
# ============================================================
#  WebUI：hosts 优选模式（实验性）开关
#
#  用法：sh webroot/toggle_optimize.sh <0|1>
#    1 → 开启优选：允许多选源，对每个域名的多个候选 IP 实测后选最快
#    0 → 关闭优选：回到默认模式，强制收敛成【单个】源，严格绑定
#
#  性能约定：这个脚本会被 ksu.exec 同步等待（页面在这期间完全冻结）。
#  实测一轮优选要 20~30 秒，绝不能在这里跑，否则页面直接冻住七八秒以上。
#  这里只切开关、收敛源选择就返回；重建、下载、实测交给 lib/apply_bg.sh，
#  前端轮询 snapshot.sh 的 job 字段看进度。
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

# ---- 交给后台：不阻塞，已有任务则登记重跑 ----
if [ "$_val" = "1" ]; then
  _label="开启优选：实测各候选 IP"
else
  _label="关闭优选：重建严格绑定"
fi

queue_apply_bg "$_label"
case "$?" in
  0) _note="正在后台生效" ;;
  2) _note="另一轮正在运行，结束后自动再跑一次" ;;
  *) apply_fast; _note="已用本地数据生效" ;;
esac

_sel="$(selected_sources 2>/dev/null | tr '\n' ' ')"
if [ "$_val" = "1" ]; then
  echo "优选模式已开启：源 [$_sel]；$_note，稍后给出实测结果"
else
  echo "已回到默认模式：源 [$_sel]，严格绑定；$_note"
fi
exit 0
