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
#
#  性能约定：这个脚本会被 ksu.exec 同步等待（页面在这期间完全冻结），
#  所以只写配置就返回，几十毫秒。重建、重启中继、重挂、下载、测速
#  全部交给 lib/apply_bg.sh；前端轮询 snapshot.sh 的 job 字段看进度。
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
_ids="${_ids# }"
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
  # 优选模式里只选了一个源时，它也算「上次选择的节点」，
  # 退出优选时回退到它；多选时不改 LAST_SINGLE_SOURCE，保留进入优选前选的那个。
  if [ "$_cnt" = "1" ]; then
    conf_set LAST_SINGLE_SOURCE "$_ids"
  fi
else
  conf_set ACTIVE_SOURCE "$_ids" || { echo "写入 ACTIVE_SOURCE 失败"; exit 1; }
  # 关键：默认模式下 SELECTED_SOURCES 必须同步收敛成同一个值
  conf_set SELECTED_SOURCES "$_ids"
  # 记下用户在默认模式下选中的源：之后开优选、再关优选时要回退到它
  conf_set LAST_SINGLE_SOURCE "$_ids"
fi

enforce_source_selection || { echo "源选择收敛失败"; exit 1; }

log "WebUI 选源：[$_ids]（模式：$([ "$_opt" = "1" ] && echo 优选 || echo 默认)）"

# ---- 交给后台：先快速重建生效，再下载 + 优选 ----
# 已有任务在跑时不阻塞、不排队占资源，只登记「结束后再跑一轮」，
# 这样无论点多少次，最后一次选择都一定生效。
queue_apply_bg "选源后更新$([ "$_opt" = "1" ] && echo 与优选)"
case "$?" in
  0) _note="正在后台生效（下载 + 重建$([ "$_opt" = "1" ] && echo + 优选)）" ;;
  2) _note="另一轮正在运行，结束后自动再跑一次" ;;
  *) apply_fast; _note="已用本地数据生效" ;;
esac

_sel="$(selected_sources 2>/dev/null | tr '\n' ' ')"
echo "已选源 [$_sel]；$_note"
exit 0
