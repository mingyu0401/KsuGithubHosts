#!/system/bin/sh
# ============================================================
#  WebUI 访问日志采集：解析中继日志，输出 JSON
#  用法：sh webroot/access.sh
#  只读，不做任何修改性操作。
#
#  中继日志行格式（Go log，UTC 时间）：
#    2026/12/11 08:40:33 relay api.github.com via 20.205.243.168:443
#    2026/12/11 08:41:06 blocked release-assets.githubusercontent.com: not in allowlist
#    2026/12/11 08:41:35 connect raw.githubusercontent.com: 185.199.110.133: no response within 6s
# ============================================================

MODID="github_hosts_boost"
for _c in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
done
[ -z "$MODDIR" ] && MODDIR="${0%/*}/.."

RELAY_LOG="$MODDIR/logs/relay.log"
# 最多解析多少行，避免日志过大时前端卡顿
MAX_LINES="${1:-2000}"

esc() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\000'
}

num() {
  case "$1" in
    ''|*[!0-9]*) echo 0 ;;
    *) echo "$1" ;;
  esac
}

if [ ! -f "$RELAY_LOG" ]; then
  printf '{"relay":0,"blocked":0,"failed":0,"lines":[]}\n'
  exit 0
fi

# ---- 统计（对全量日志计数，不受显示行数限制）----
n_relay="$(grep -c ' relay ' "$RELAY_LOG" 2>/dev/null)"
n_block="$(grep -c ' blocked ' "$RELAY_LOG" 2>/dev/null)"
n_fail="$(grep -c ' connect ' "$RELAY_LOG" 2>/dev/null)"

# ---- 逐行分类输出 ----
# 用 awk 生成 JSON 数组，避免 shell 循环在几千行时过慢
tail -n "$MAX_LINES" "$RELAY_LOG" 2>/dev/null | awk '
BEGIN { print "["; first = 1 }
{
  line = $0
  gsub(/\\/, "\\\\", line)
  gsub(/"/, "\\\"", line)
  gsub(/\000/, "", line)

  kind = ""
  if (index(line, " relay ") > 0)        kind = "relay"
  else if (index(line, " blocked ") > 0) kind = "block"
  else if (index(line, " connect ") > 0) kind = "fail"
  else if (index(line, "resolve ") > 0)  kind = "fail"
  else                                   kind = ""

  if (kind == "") next

  if (!first) print ","
  first = 0
  printf "{\"kind\":\"%s\",\"text\":\"%s\"}", kind, line
}
END { print ""; print "]" }
' > /data/local/tmp/.ghb_access 2>/dev/null

printf '{"relay":%s,"blocked":%s,"failed":%s,"lines":' \
  "$(num "$n_relay")" "$(num "$n_block")" "$(num "$n_fail")"
cat /data/local/tmp/.ghb_access 2>/dev/null
printf '}\n'

rm -f /data/local/tmp/.ghb_access 2>/dev/null
exit 0
