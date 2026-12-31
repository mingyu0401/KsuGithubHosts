#!/system/bin/sh
# ============================================================
#  WebUI：「重新挂载」按钮
#
#  ksu.exec 同步等待期间页面完全冻结，重挂 + 重启中继在高负载下要数秒，
#  所以这里只提交后台任务并立即返回，由 apply_bg.sh 用本地数据重建并
#  强制重挂（前端轮询 snapshot.sh 的 job 字段显示进度、完成后自动刷新）。
# ============================================================

MODID="github_hosts_boost"
for _c in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
done
[ -z "$MODDIR" ] && MODDIR="${0%/*}/.."
. "$MODDIR/lib/common.sh"

queue_apply_bg "重新挂载 hosts"
_rc=$?

case "$_rc" in
  0) echo "已提交后台任务：重新挂载 hosts，完成后自动刷新" ;;
  2) echo "另一个后台任务正在运行，已登记结束后重新挂载" ;;
  *) echo "提交后台任务失败，请重试" ; exit 1 ;;
esac
exit 0
