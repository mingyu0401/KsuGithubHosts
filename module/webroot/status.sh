#!/system/bin/sh
# ============================================================
#  WebUI 状态采集：输出一段 JSON 供前端渲染
#  用法：sh webroot/status.sh
#  由 WebUI 通过 ksu.exec 调用，不做任何修改性操作。
#
#  采集逻辑在 webroot/_collect.sh（与 sources.sh / snapshot.sh 共用）。
# ============================================================

. "${0%/*}/_collect.sh"

collect_status
printf '{\n'
emit_status_body
printf '\n}\n'
