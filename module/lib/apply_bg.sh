#!/system/bin/sh
# ============================================================
#  后台应用任务
#
#  由 webroot/select_source.sh、webroot/toggle_optimize.sh、
#  webroot/update_async.sh 通过 queue_apply_bg 提交。
#  做的是它们「来不及」做的部分：
#    先用本地数据快速生效 -> 下载最新 hosts -> 完整重建
#    （优选模式下跑测速）-> 重启中继 -> 强制重挂
#
#  为什么放后台：ksu.exec 是同步阻塞的，这一串要 5~30 秒，
#  放在前台会把 WebUI 冻住。前端轮询 snapshot.sh 的 job 字段看进度。
#
#  重跑机制：任务运行期间用户又换了源/开关，调用方只写 state/job.req。
#  这里每轮结束时检查一次，有请求就再跑一轮，保证最后一次改动一定生效。
# ============================================================

MODID="github_hosts_boost"
# 本脚本位于 lib/ 下，$0 推导会得到 lib 目录，故直接用规范路径
for _c in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
done
[ -z "$MODDIR" ] && MODDIR="${0%/*}/.."
. "$MODDIR/lib/common.sh"

_label="$1"
[ -n "$_label" ] || _label="应用新配置"

# 自己写 PID：setsid 可能会 fork，父进程拿到的 $! 不可靠。
echo "$$" > "$JOB_PID" 2>/dev/null
chown 0:0 "$JOB_PID" 2>/dev/null
job_set "running $_label"

_rc=0
_finish() {
  if [ "$_rc" = "0" ]; then
    job_set "done $_label"
  else
    job_set "failed $_label"
  fi
  rm -f "$JOB_PID" 2>/dev/null
  log "后台任务结束（$_label，rc=$_rc）"
}
trap '_finish' EXIT HUP INT TERM

log "后台任务开始：$_label"

_round=1
while [ "$_round" -le 3 ]; do
  # 第一步：先用本地源文件把新配置立刻落地（不下载、不测速，几百毫秒）。
  # 换源/开关优选返回时只写了配置，这一步负责让 hosts 与中继尽快一致；
  # 后面的下载与测速只是把结果做得更好，慢一点也没关系。
  if apply_fast >/dev/null 2>&1; then
    log "后台任务[$_round]：已用本地数据快速生效"
  else
    log "后台任务[$_round]：快速生效失败，继续走完整更新"
  fi

  # 第二步：下载最新 hosts 并完整重建（优选模式下会跑测速）。
  # update.sh 内部已经会调 apply_all（含优选与强制重挂）。
  if sh "$GH_DIR/lib/update.sh" >/dev/null 2>&1; then
    log "后台任务[$_round]：更新成功"
  else
    log "后台任务[$_round]：更新失败，改用本地源文件重建"
    apply_all || _rc=1
  fi

  # 期间又有新的改动请求？再跑一轮（配置在每一轮开头重新读取）。
  if [ -f "$JOB_REQ" ]; then
    _newlabel=""
    { read -r _newlabel < "$JOB_REQ"; } 2>/dev/null
    rm -f "$JOB_REQ" 2>/dev/null
    [ -n "$_newlabel" ] && _label="$_newlabel"
    job_set "running $_label"
    log "后台任务：收到新的变更请求，重新跑一轮（第 $((_round + 1)) 轮）"
    _round=$((_round + 1))
    continue
  fi
  break
done

exit "$_rc"
