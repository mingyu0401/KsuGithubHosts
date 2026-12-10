#!/system/bin/sh
# ============================================================
#  uninstall：卸载模块时恢复原状
# ============================================================

MODDIR=${0%/*}
. "$MODDIR/lib/common.sh"

# 停止守护进程
if [ -f "$PID_FILE" ]; then
  _pid="$(cat "$PID_FILE" 2>/dev/null)"
  [ -n "$_pid" ] && kill "$_pid" 2>/dev/null
  rm -f "$PID_FILE" 2>/dev/null
fi

# 必须先停中继：hosts 把域名指向 127.0.0.1，中继停掉后这些域名会失效，
# 所以要先卸载 hosts 挂载，再停中继。
umount_hosts
stop_relay

log "模块已卸载，hosts 已恢复为系统原始内容"
