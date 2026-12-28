#!/system/bin/sh
# ============================================================
#  WebUI：触发一轮域名连通探测
#  探测本身是几十个 curl 的重活（见 lib/health_probe.sh 头注），
#  这里只负责用 setsid 把它拉到后台就返回，前端轮询 health.sh
#  读缓存看进度（probe.running）。
# ============================================================

MODID="github_hosts_boost"
for _c in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
done
[ -z "$MODDIR" ] && MODDIR="${0%/*}/.."
. "$MODDIR/lib/common.sh"

# 已有一轮在跑就不重复拉起（health_probe.sh 自身也有单实例保护，双保险）
if health_probe_running; then
  echo "探测进行中"
  exit 0
fi

# 走到这里说明没有活着的探测：残留的 state 文件/临时文件先清掉；
# 若旧进程其实还在但已超过 10 分钟（卡死），直接结束它再重开一轮。
if [ -f "$HEALTH_PROBE_STATE" ]; then
  _pb_pid=""
  { read -r _pb_pid < "$HEALTH_PROBE_STATE"; } 2>/dev/null
  case "$_pb_pid" in
    ''|*[!0-9]*) : ;;
    *)
      if [ -d "/proc/$_pb_pid" ]; then
        case "$(tr '\0' ' ' < "/proc/$_pb_pid/cmdline" 2>/dev/null)" in
          *health_probe.sh*) kill -9 "$_pb_pid" 2>/dev/null ;;
        esac
      fi
      ;;
  esac
fi
health_probe_clean_stale

if command -v setsid >/dev/null 2>&1; then
  setsid sh "$GH_DIR/lib/health_probe.sh" >/dev/null 2>&1 </dev/null &
else
  nohup sh "$GH_DIR/lib/health_probe.sh" >/dev/null 2>&1 </dev/null &
fi
echo "已开始探测，结果稍后自动出现"
exit 0
