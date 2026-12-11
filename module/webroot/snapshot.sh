#!/system/bin/sh
# ============================================================
#  WebUI 首屏数据：一次 exec 返回 {status, sources, genMs}
#
#  为什么要有这个文件：
#    WebUI 用 ksu.exec 取数据时，管理器是【在原生方法里同步等 shell 结束】的，
#    每次 exec 都有固定开销。旧版首屏要跑两次 exec（status.sh + sources.sh），
#    开销翻倍。合并成一次，页面加载少等一轮。
#
#  genMs 是脚本在设备侧自测的采集耗时，前端把「exec 往返时间 - genMs」
#  算出来写进 logs/webui.log，用于区分「脚本慢」还是「桥接慢」。
# ============================================================

. "${0%/*}/_collect.sh"

_t0="$(date +%s%N 2>/dev/null)"
collect_status
collect_sources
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
printf '\n  },\n  "sources": {\n'
emit_sources_body
printf '\n  }\n}\n'
