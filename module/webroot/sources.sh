#!/system/bin/sh
# ============================================================
#  WebUI 源列表采集：输出 JSON
#  用法：sh webroot/sources.sh
#  只读，不做任何修改性操作。
# ============================================================

MODID="github_hosts_boost"
for _c in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
done
[ -z "$MODDIR" ] && MODDIR="${0%/*}/.."

. "$MODDIR/lib/common.sh" 2>/dev/null

esc() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\000' | tr '\n' ' '
}

num() {
  case "$1" in
    ''|*[!0-9]*) echo 0 ;;
    *) echo "$1" ;;
  esac
}

enforce_source_selection >/dev/null 2>&1

_opt="$(conf_get HOSTS_OPTIMIZE 0)"
_active="$(conf_get ACTIVE_SOURCE "")"
_sel_all="$(selected_sources 2>/dev/null | tr '\n' ' ')"

# 选中列表 → JSON 数组
_sel_json=""
for _id in $_sel_all; do
  [ -n "$_sel_json" ] && _sel_json="$_sel_json,"
  _sel_json="$_sel_json\"$(esc "$_id")\""
done

# 源清单
_items=""
for _id in $(source_ids 2>/dev/null); do
  _name="$(source_name "$_id")"
  _kind="$(source_kind "$_id")"
  _urls="$(source_urls "$_id")"
  _rec="$(source_records "$_id")"
  _on=0
  case " $_sel_all " in *" $_id "*) _on=1 ;; esac
  [ -n "$_items" ] && _items="$_items,"
  _items="$_items{\"id\":\"$(esc "$_id")\",\"name\":\"$(esc "$_name")\",\"kind\":\"$(esc "$_kind")\",\"records\":$(num "$_rec"),\"selected\":$_on,\"urls\":\"$(esc "$_urls")\"}"
done

cat <<EOF
{
  "optimize": $(num "$_opt"),
  "active": "$(esc "$_active")",
  "selected": [$_sel_json],
  "list": [$_items]
}
EOF
