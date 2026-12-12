#!/system/bin/sh
# ============================================================
#  WebUI 健康面板数据：{status, health}
#  复用 snapshot.sh 的结构，但不带 sources —— 3 秒轮询只取
#  状态与健康数据，避免每次都把源列表重新解析一遍。
# ============================================================

. "${0%/*}/_collect.sh"

_t0="$(date +%s%N 2>/dev/null)"
collect_status
collect_health
_t1="$(date +%s%N 2>/dev/null)"

case "$_t0" in ''|*[!0-9]*) _gen=0 ;; *)
  case "$_t1" in ''|*[!0-9]*) _gen=0 ;; *)
    _gen=$(( (_t1 - _t0) / 1000000 ))
  esac
  ;;
esac
[ -z "$_gen" ] && _gen=0

printf '{\n  "genMs": %s,\n  "status": {\n' "$_gen"
emit_status_body
printf '\n  },\n  "health": {\n'
emit_health_body
printf '\n  }\n}\n'
