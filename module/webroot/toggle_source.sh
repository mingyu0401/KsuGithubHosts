#!/system/bin/sh
# ============================================================
#  WebUI 源开关：启用/停用某个下载源
#
#  用法：sh webroot/toggle_source.sh <1|2> <0|1>
#    toggle_source.sh 1 0   → 停用源一（ineo6/hosts）
#    toggle_source.sh 2 1   → 启用源二（GitHub520）
#
#  切换后必须重新生成域名清单与静态候选，并重启中继 ——
#  白名单和 seed 都是中继启动时读进内存的，只改配置不会生效。
#
#  注意：停用某个源**不会删除**它已下载的规则文件，
#  只是不再参与后续更新。这样反复切换不会丢数据。
# ============================================================

MODID="github_hosts_boost"
for _c in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
done
[ -z "$MODDIR" ] && MODDIR="${0%/*}/.."
. "$MODDIR/lib/common.sh"

_which="$1"
_val="$2"

case "$_which" in
  1|2) : ;;
  *) echo "参数错误：第一个参数必须是 1 或 2"; exit 1 ;;
esac
case "$_val" in
  0|1) : ;;
  *) echo "参数错误：第二个参数必须是 0 或 1"; exit 1 ;;
esac

_key="SOURCE${_which}_ENABLE"
_label="源$_which"
[ "$_which" = "1" ] && _label="源一（ineo6/hosts）"
[ "$_which" = "2" ] && _label="源二（GitHub520）"

# ---- 写入配置 ----
# 键已存在则原地替换，否则追加到文件末尾。
if grep -qE "^[[:space:]]*${_key}=" "$CONF_FILE" 2>/dev/null; then
  sed -i "s|^[[:space:]]*${_key}=.*|${_key}=${_val}|" "$CONF_FILE" 2>/dev/null
else
  printf '%s=%s\n' "$_key" "$_val" >> "$CONF_FILE" 2>/dev/null
fi
chown 0:0 "$CONF_FILE" 2>/dev/null
chmod 0644 "$CONF_FILE" 2>/dev/null

_now="$(conf_get "$_key" "$_val")"
if [ "$_now" != "$_val" ]; then
  echo "写入失败：$_key 仍为 $_now"
  exit 1
fi

log "WebUI 切换：$_label -> $([ "$_val" = "1" ] && echo 启用 || echo 停用)"

# ---- 重新生成派生文件 ----
# 域名清单只增不删（保留历史域名），静态候选按当前启用的源重建。
sync_relay_domains >/dev/null 2>&1

# 静态候选：只有源二提供经可用性验证的 IP。
# 源二停用时清空 seed —— 留着过期的 IP 反而会污染候选池。
if [ "$(conf_get SOURCE2_ENABLE 1)" = "1" ]; then
  build_relay_seed_ips >/dev/null 2>&1
else
  : > "$RELAY_SEED_IPS" 2>/dev/null
  log "源二已停用，清空静态候选"
fi

build_relay_allowlist >/dev/null 2>&1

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

_n_dom="$(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_DOMAINS" 2>/dev/null | tr -d ' ')"
_n_seed="$(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_SEED_IPS" 2>/dev/null | tr -d ' ')"
[ -z "$_n_dom" ] && _n_dom=0
[ -z "$_n_seed" ] && _n_seed=0

echo "$_label 已$([ "$_val" = "1" ] && echo 启用 || echo 停用)；域名 $_n_dom 个，静态候选 $_n_seed 条；$_r"
exit 0
