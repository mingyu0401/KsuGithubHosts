#!/system/bin/sh
# ============================================================
#  WebUI 非优选模式开关
#
#  用法：sh webroot/toggle_nonoptimal.sh <0|1>
#    toggle_nonoptimal.sh 1   → 开启非优选模式（域名与 IP 严格绑定，不选优）
#    toggle_nonoptimal.sh 0   → 回到优选模式（DoH 解析 + 并发探测选最快）
#
#  两种模式下中继都监听 127.0.0.1:80/443，本地转发能力始终保留：
#  Edge 等自带 DoH 的浏览器解析到 127.0.0.1 后仍由中继转发，
#  区别只在上游 IP 是「严格绑定」还是「动态选优」。
#
#  切换后必须重建绑定表并重启中继 —— 绑定表与模式都是启动时读入的，
#  只改配置不会生效。
# ============================================================

MODID="github_hosts_boost"
for _c in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
done
[ -z "$MODDIR" ] && MODDIR="${0%/*}/.."
. "$MODDIR/lib/common.sh"

_val="$1"
case "$_val" in
  0|1) : ;;
  *) echo "参数错误：必须传 0 或 1"; exit 1 ;;
esac

# ---- 写入配置 ----
if grep -qE "^[[:space:]]*RELAY_NONOPTIMAL=" "$CONF_FILE" 2>/dev/null; then
  sed -i "s|^[[:space:]]*RELAY_NONOPTIMAL=.*|RELAY_NONOPTIMAL=${_val}|" "$CONF_FILE" 2>/dev/null
else
  printf 'RELAY_NONOPTIMAL=%s\n' "$_val" >> "$CONF_FILE" 2>/dev/null
fi
chown 0:0 "$CONF_FILE" 2>/dev/null
chmod 0644 "$CONF_FILE" 2>/dev/null

_now="$(conf_get RELAY_NONOPTIMAL "$_val")"
if [ "$_now" != "$_val" ]; then
  echo "写入失败：RELAY_NONOPTIMAL 仍为 $_now"
  exit 1
fi

log "WebUI 切换：非优选模式 -> $([ "$_val" = "1" ] && echo 开启 || echo 关闭)"

# ---- 重建绑定表 ----
# 开启时必须生成成功，否则 start_relay 会中止（拒绝静默退回优选模式）。
# 关闭时不必生成 —— 优选模式不读这个文件。
if [ "$_val" = "1" ]; then
  if ! build_relay_pinned_ips >/dev/null 2>&1; then
    echo "开启失败：严格绑定表生成失败（保持优选模式）"
    exit 1
  fi
fi

# ---- 重启中继使其生效 ----
if relay_alive; then
  stop_relay >/dev/null 2>&1
  sleep 1
fi
if start_relay >/dev/null 2>&1; then
  _r="中继已重启"
else
  _r="警告：中继重启失败"
fi

_n_pin="$(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_PINNED_IPS" 2>/dev/null | tr -d ' ')"
[ -z "$_n_pin" ] && _n_pin=0

if [ "$_val" = "1" ]; then
  echo "非优选模式已开启：域名与 IP 严格绑定（$_n_pin 条），不做选优探测；$_r"
else
  echo "非优选模式已关闭：恢复 DoH 解析与并发选优；$_r"
fi
exit 0
