#!/system/bin/sh
# ============================================================
#  WebUI 源列表采集：输出 JSON
#  用法：sh webroot/sources.sh
#  只读，不做任何修改性操作。
#
#  注意：曾经在这里调用 enforce_source_selection（会 sed -i 重写
#  config.prop）。那属于写操作，不该在页面加载时做 —— 既拖慢首屏，
#  也让「打开 WebUI」变成了会改配置的动作。收敛逻辑保留在真正修改
#  源选择的入口（select_source.sh / toggle_optimize.sh / update.sh）。
# ============================================================

. "${0%/*}/_collect.sh"

collect_sources
printf '{\n'
emit_sources_body
printf '\n}\n'
