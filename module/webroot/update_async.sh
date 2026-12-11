#!/system/bin/sh
# ============================================================
#  WebUI：「立即更新」按钮
#
#  为什么不在按钮里直接跑 action.sh：
#    ksu.exec 是同步阻塞的，action.sh 在优选模式下要下载 + 实测，
#    十几秒里页面完全冻住、连「更新中…」都来不及重绘。
#  这里只提交后台任务后立刻返回，前端轮询 snapshot.sh 的 job 字段看进度。
#
#  想在终端里看逐行输出时仍可用 action.sh（KernelSU 的「运行」按钮）。
# ============================================================

MODID="github_hosts_boost"
for _c in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
done
[ -z "$MODDIR" ] && MODDIR="${0%/*}/.."
. "$MODDIR/lib/common.sh"

if [ "$(conf_get HOSTS_OPTIMIZE 0)" = "1" ]; then
  _label="手动更新 + 优选实测"
else
  _label="手动更新"
fi

queue_apply_bg "$_label"
_rc=$?

case "$_rc" in
  0) echo "已提交后台任务：$_label。完成后自动生效" ;;
  2) echo "另一个后台任务正在进行，已登记：结束后自动再跑一次" ;;
  *) echo "提交失败，请重试或执行 action.sh"; exit 1 ;;
esac
exit 0
