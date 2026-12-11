#!/system/bin/sh
# ============================================================
#  记录一次 WebUI 首屏耗时分解，只追加一行，不参与任何逻辑。
#  用法：sh webroot/perf.sh "<一行文本>"
#
#  用途：把「页面从导航开始到渲染完成」拆成几段，判断慢在
#        脚本采集 / ksu.exec 往返 / 页面渲染 / 管理器加载哪一环。
# ============================================================

MODID="github_hosts_boost"
for _c in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
done
[ -z "$MODDIR" ] && MODDIR="${0%/*}/.."

LOG="$MODDIR/logs/webui.log"
mkdir -p "$MODDIR/logs" 2>/dev/null

# 超过 64KiB 就轮转一次，避免无限增长
if [ -f "$LOG" ]; then
  _sz="$(wc -c < "$LOG" 2>/dev/null | tr -d ' ')"
  case "$_sz" in
    ''|*[!0-9]*) _sz=0 ;;
  esac
  [ "$_sz" -gt 65536 ] 2>/dev/null && mv -f "$LOG" "$LOG.old" 2>/dev/null
fi

printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" >> "$LOG" 2>/dev/null
exit 0
