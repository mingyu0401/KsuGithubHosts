#!/system/bin/sh
# ============================================================
#  域名连通探测（健康面板数据源）
#
#  背景：绑定表（relay_pinned_ips.txt）只说明「域名应该连哪个 IP」，
#  不说明「这个 IP 现在通不通」。校园网会对 GitHub 网段做分钟级轮换
#  屏蔽（TCP 握手成功但 TLS 后被 RST，见 HANDOFF 第 7.4 节），
#  所以连通检查必须做到完整 TLS + 一次 HTTP 请求，只测 TCP 会选到假活地址。
#
#  为什么放后台：几十个域名逐个 curl 要一两分钟，ksu.exec 又是同步阻塞，
#  直接在 3 秒轮询里跑会把 WebUI 卡死。这里由 webroot/probe.sh 用
#  setsid 拉起，结果写进 state/health_probe.txt，前端轮询只读缓存。
#
#  探测方式：curl --resolve 域名:443:IP 直连绑定表里的上游 IP。
#  不经过本地中继 —— 中继自身的健康由心跳/监听检查覆盖（relay_args_match），
#  混在一起测反而分不清「上游断了」还是「中继没起」。
#  也不发 SNI 之外的任何数据，与优选引擎的确认步骤一致（第 4 节第 5 条）。
# ============================================================

MODID="github_hosts_boost"
for _c in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
done
[ -z "$MODDIR" ] && MODDIR="${0%/*}/.."
. "$MODDIR/lib/common.sh"

# 单实例：探测进行中时再次触发直接退出（health_probe_running 会核对 cmdline，
# 不会把残留 state 里的旧 PID / 被复用的 PID 当成还在跑）。
if health_probe_running; then
  exit 0
fi
# 上一轮被强杀留下的临时文件先清掉，避免旧 .rows 混进本轮结果。
rm -f "$HEALTH_PROBE.tmp" "$HEALTH_PROBE.rows" "$HEALTH_PROBE.new" 2>/dev/null
echo "$$" > "$HEALTH_PROBE_STATE" 2>/dev/null
chown 0:0 "$HEALTH_PROBE_STATE" 2>/dev/null
chmod 0644 "$HEALTH_PROBE_STATE" 2>/dev/null

_hp_cleanup() {
  if [ "$(cat "$HEALTH_PROBE_STATE" 2>/dev/null)" = "$$" ]; then
    rm -f "$HEALTH_PROBE_STATE" "$HEALTH_PROBE.tmp" "$HEALTH_PROBE.rows" "$HEALTH_PROBE.new" 2>/dev/null
  fi
  return 0
}
trap '_hp_cleanup' EXIT
trap '_hp_cleanup; exit 130' INT
trap '_hp_cleanup; exit 143' TERM

# 读绑定表为「域名 IP」对。跳过注释/空行/畸形行（IP 字段非法会让
# curl --resolve 报错，进而把整轮探测拖满超时）。
if [ -f "$RELAY_PINNED_IPS" ]; then
  grep -vE '^[[:space:]]*(#|$)' "$RELAY_PINNED_IPS" 2>/dev/null | \
    awk 'NF >= 2 && $2 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ { print $1, $2 }' \
    > "$HEALTH_PROBE.tmp" 2>/dev/null
fi

_hp_total=0
_hp_ok=0

# 每个域名只测绑定表行首地址（collapse 后行首就是当前生效的主地址；
# 行内兜底地址只在中继转发失败时才依次尝试，静态探测不重复它们）。
# while 重定向自文件（非管道），计数器留在当前 shell。
if [ -s "$HEALTH_PROBE.tmp" ]; then
  while read -r _hp_d _hp_ip; do
    [ -n "$_hp_d" ] && [ -n "$_hp_ip" ] || continue
    _hp_t0="$(date +%s%N 2>/dev/null)"
    _hp_code="$("$CURL_BIN" -s -m 8 -o /dev/null -w '%{http_code}' \
      --resolve "$_hp_d:443:$_hp_ip" "https://$_hp_d" 2>/dev/null)"
    _hp_t1="$(date +%s%N 2>/dev/null)"
    _hp_ms=0
    case "$_hp_t0" in ''|*[!0-9]*) : ;;
      *) case "$_hp_t1" in ''|*[!0-9]*) : ;;
           *) _hp_ms=$(( (_hp_t1 - _hp_t0) / 1000000 )) ;;
         esac ;;
    esac
    case "$_hp_ms" in ''|*[!0-9]*) _hp_ms=0 ;; esac
    case "$_hp_code" in
      000|"") _hp_st=0 ;;
      *)      _hp_st=1 ;;
    esac
    _hp_total=$((_hp_total + 1))
    [ "$_hp_st" = "1" ] && _hp_ok=$((_hp_ok + 1))
    printf '%s|%s|%d|%d\n' "$_hp_d" "$_hp_ip" "$_hp_st" "$_hp_ms"
  done < "$HEALTH_PROBE.tmp" > "$HEALTH_PROBE.rows" 2>/dev/null
fi
rm -f "$HEALTH_PROBE.tmp" 2>/dev/null

# 先拼完整再 mv：轮询方读到的永远是完整文件，不会撞见只有表头的半截
{
  printf 'ts=%s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
  printf 'total=%d\n' "$_hp_total"
  printf 'ok=%d\n' "$_hp_ok"
  cat "$HEALTH_PROBE.rows" 2>/dev/null
} > "$HEALTH_PROBE.new" 2>/dev/null
rm -f "$HEALTH_PROBE.rows" 2>/dev/null
mv -f "$HEALTH_PROBE.new" "$HEALTH_PROBE" 2>/dev/null || {
  cp -f "$HEALTH_PROBE.new" "$HEALTH_PROBE" 2>/dev/null
  rm -f "$HEALTH_PROBE.new" 2>/dev/null
}

_hp_cleanup
trap - EXIT INT TERM
exit 0
