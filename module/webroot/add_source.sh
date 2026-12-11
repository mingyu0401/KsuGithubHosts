#!/system/bin/sh
# ============================================================
#  WebUI：添加自定义源
#
#  用法：sh webroot/add_source.sh <名称> <URL列表>
#    URL 列表用空格分隔，可给多个镜像，按顺序尝试。
#
#  只写入注册表并立即拉取一次；拉取失败不会留下一个空源。
# ============================================================

MODID="github_hosts_boost"
for _c in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
done
[ -z "$MODDIR" ] && MODDIR="${0%/*}/.."
. "$MODDIR/lib/common.sh"

_name="$1"
_urls="$2"

[ -n "$_name" ] || { echo "名称不能为空"; exit 1; }
[ -n "$_urls" ] || { echo "URL 不能为空"; exit 1; }

# ---- 名称长度与字符约束 ----
# 名称会写进注册表并被 WebUI 回显，限制长度避免把界面撑坏。
if [ "${#_name}" -gt 40 ]; then
  echo "名称过长（最多 40 个字符）"
  exit 1
fi

_res="$(add_custom_source "$_name" "$_urls")"
_rc=$?
if [ "$_rc" != "0" ]; then
  echo "$_res"
  exit 1
fi
_id="$_res"

# ---- 立即拉一次，验证这个源真的能用 ----
_marker="$(source_marker "$_id")"
[ -z "$_marker" ] && _marker="-"
_dest="$(source_file "$_id")"

if ! fetch_from_sources "$(source_urls "$_id")" "$_dest" "$_marker" "$_id" >/dev/null 2>&1; then
  # 拉不到就撤掉，避免留下一个永远空着的源误导用户
  del_custom_source "$_id" >/dev/null 2>&1
  log "自定义源 [$_id] $_name 首次拉取失败，已撤销"
  echo "拉取失败：该 URL 无法返回有效的 hosts 内容（需要至少 $(conf_get MIN_ENTRY_COUNT 20) 条 IP 记录）。源已撤销，详见 $LOG_FILE"
  exit 1
fi

_n="$(source_records "$_id")"
log "已添加自定义源 [$_id] $_name：$_n 条记录"
echo "已添加源「$_name」（$_n 条记录）。在下方源列表里选中它即可生效。"
exit 0
