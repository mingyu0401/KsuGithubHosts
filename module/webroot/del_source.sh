#!/system/bin/sh
# ============================================================
#  WebUI：删除自定义源
#
#  用法：sh webroot/del_source.sh <ID>
#
#  内置源不可删除。删除后该源不再参与任何更新，
#  若它当前正被选中，源选择会自动收敛到剩下的源。
# ============================================================

MODID="github_hosts_boost"
for _c in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
done
[ -z "$MODDIR" ] && MODDIR="${0%/*}/.."
. "$MODDIR/lib/common.sh"

_id="$1"
[ -n "$_id" ] || { echo "缺少源 ID"; exit 1; }

_name="$(source_name "$_id")"
_res="$(del_custom_source "$_id")"
_rc=$?
if [ "$_rc" != "0" ]; then
  echo "${_res:-删除失败}"
  exit 1
fi

log "WebUI 删除自定义源 [$_id] $_name"

# 删除后源选择可能失效（它正是当前唯一选中的源），必须重新收敛并生效
if ! enforce_source_selection; then
  echo "已删除「$_name」，但源注册表已空 —— 请先添加一个源"
  exit 1
fi

if ! apply_all; then
  echo "已删除「$_name」，但重新生效失败，详见 $LOG_FILE"
  exit 1
fi

echo "已删除源「$_name」；当前生效源 [$(selected_sources 2>/dev/null | tr '\n' ' ')]"
exit 0
