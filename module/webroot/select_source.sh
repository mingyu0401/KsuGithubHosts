#!/system/bin/sh
# ============================================================
#  WebUI：选择生效的源
#
#  用法：sh webroot/select_source.sh <ID> [ID...]
#    默认模式（HOSTS_OPTIMIZE=0）只接受【一个】ID。
#    优选模式（HOSTS_OPTIMIZE=1）可以传多个。
#
#  传入的 ID 数量与当前模式不符时直接拒绝，不做静默截断 ——
#  「默认模式只能选一个」是硬约束，悄悄丢掉多选的源会让用户以为选上了。
# ============================================================

MODID="github_hosts_boost"
for _c in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
done
[ -z "$MODDIR" ] && MODDIR="${0%/*}/.."
. "$MODDIR/lib/common.sh"

[ -n "$1" ] || { echo "参数错误：至少要传一个源 ID"; exit 1; }

# ---- 校验 ID 全部存在 ----
_ids=""
for _a in "$@"; do
  if ! source_exists "$_a"; then
    echo "源不存在：$_a"
    exit 1
  fi
  case " $_ids " in *" $_a "*) continue ;; esac
  _ids="$_ids $_a"
done
_ids="$(echo "$_ids" | sed 's/^ *//; s/ *$//')"
_cnt="$(echo "$_ids" | wc -w | tr -d ' ')"

_opt="$(conf_get HOSTS_OPTIMIZE 0)"

# ---- 模式约束 ----
if [ "$_opt" != "1" ] && [ "$_cnt" -gt 1 ]; then
  echo "默认模式只能选择一个源（收到 $_cnt 个）。要同时用多个源，请先打开「hosts 优选模式（实验性）」。"
  exit 1
fi

# ---- 写入配置 ----
if [ "$_opt" = "1" ]; then
  conf_set SELECTED_SOURCES "$_ids" || { echo "写入 SELECTED_SOURCES 失败"; exit 1; }
  conf_set ACTIVE_SOURCE "$(echo "$_ids" | awk '{print $1}')"
else
  conf_set ACTIVE_SOURCE "$_ids" || { echo "写入 ACTIVE_SOURCE 失败"; exit 1; }
  # 关键：默认模式下 SELECTED_SOURCES 必须同步收敛成同一个值
  conf_set SELECTED_SOURCES "$_ids"
fi

enforce_source_selection || { echo "源选择收敛失败"; exit 1; }

log "WebUI 选源：[$_ids]（模式：$([ "$_opt" = "1" ] && echo 优选 || echo 默认)）"

# ---- 让配置生效 ----
# 新选中的源可能还没下载过，优先走完整更新；失败则用本地文件重建。
if ! sh "$MODDIR/lib/update.sh" >/dev/null 2>&1; then
  log "选源后更新失败，改用本地源文件重建"
  if ! apply_all; then
    echo "生效失败，详见 $LOG_FILE"
    exit 1
  fi
fi

_n_pin="$(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_PINNED_IPS" 2>/dev/null | tr -d ' ')"
[ -z "$_n_pin" ] && _n_pin=0
echo "已选源 [$(selected_sources 2>/dev/null | tr '\n' ' ')]，绑定 $_n_pin 条"
exit 0
