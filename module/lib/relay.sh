#!/system/bin/sh
# ============================================================
#  本地中继管理（解决自带 DoH 的浏览器绕过 hosts 的问题）
#
#  原理：
#    hosts 把目标域名指向 127.0.0.1 → 浏览器无论用系统解析器还是自带
#    DoH，最终都必须连 127.0.0.1:443 → 中继从 TLS ClientHello 的 SNI
#    （或 HTTP Host 头）取出真实域名 → 自己用 DoH + UDP DNS 解析出
#    真实 IP → 并发探测多个候选 IP，选最快且确实有响应的那个 →
#    端到端字节转发（不装证书、不解密 TLS、不改 SELinux）。
#
#  为什么能解决 Edge：
#    Edge/Chrome 默认开启「安全 DNS」，用自带解析器绕过 /system/etc/hosts。
#    但它们解析出的结果若指向 127.0.0.1（或被污染成 127.0.0.1），
#    连接就会落到本地中继，由中继用干净的 DoH 重新解析。
#    实测：Edge 出现到 127.0.0.1:443 的连接，并成功加载 github.com。
# ============================================================

RELAY_BIN="$GH_DIR/bin/access_relay"
RELAY_PID="$STATE_DIR/relay.pid"
RELAY_LOG="$LOG_DIR/relay.log"
RELAY_ALLOWLIST="$HOSTS_DIR/relay_allowlist.txt"

# ---- 由 relay_domains.txt 生成中继白名单 ----
# 白名单与 hosts 中继域名必须保持一致，否则会出现「hosts 指向中继、
# 但中继拒绝转发」导致域名不可达。统一从 relay_domains.txt 派生，避免两份清单漂移。
build_relay_allowlist() {
  [ -f "$RELAY_DOMAINS" ] || { log "白名单生成失败：缺少 $RELAY_DOMAINS"; return 1; }
  _tmp="$RELAY_ALLOWLIST.tmp"
  {
    echo "# 由模块 $MODID 自动生成，请勿手改"
    echo "# 来源：hosts/relay_domains.txt"
    echo "# 中继只转发这里列出的域名，其余在 DNS 解析前即拒绝"
    grep -vE '^[[:space:]]*(#|$)' "$RELAY_DOMAINS" 2>/dev/null | awk '{print $NF}'
  } > "$_tmp" 2>/dev/null

  [ -s "$_tmp" ] || { rm -f "$_tmp"; log "白名单生成失败：结果为空"; return 1; }
  mv -f "$_tmp" "$RELAY_ALLOWLIST" 2>/dev/null || { cp -f "$_tmp" "$RELAY_ALLOWLIST"; rm -f "$_tmp"; }
  chown 0:0 "$RELAY_ALLOWLIST" 2>/dev/null
  chmod 0644 "$RELAY_ALLOWLIST" 2>/dev/null
  return 0
}

# ---- 中继是否在运行 ----
relay_alive() {
  [ -f "$RELAY_PID" ] || return 1
  _pid="$(cat "$RELAY_PID" 2>/dev/null)"
  [ -n "$_pid" ] || return 1
  [ -d "/proc/$_pid" ] || return 1
  # 确认是本模块的中继进程，避免 PID 复用误判
  _exe="$(readlink "/proc/$_pid/exe" 2>/dev/null)"
  case "$_exe" in
    *access_relay*) return 0 ;;
  esac
  # 部分环境 readlink 不可用时，退回 cmdline 校验
  _cmd="$(tr '\0' ' ' < "/proc/$_pid/cmdline" 2>/dev/null)"
  case "$_cmd" in
    *access_relay*) return 0 ;;
  esac
  return 1
}

# ---- 端口是否已被占用 ----
relay_port_busy() {
  _addr="$1"
  _host="${_addr%:*}"
  _port="${_addr##*:}"
  if [ -n "$BB" ]; then
    "$BB" nc -z -w1 "$_host" "$_port" 2>/dev/null && return 0
    return 1
  fi
  # 无 busybox 时用 /proc/net/tcp 判断（监听状态 0A）
  _hexport="$(printf '%04X' "$_port" 2>/dev/null)"
  grep -qi ":$_hexport 00000000:0000 0A" /proc/net/tcp 2>/dev/null && return 0
  return 1
}

# ---- 启动中继 ----
start_relay() {
  [ "$(conf_get RELAY_ENABLE 1)" = "1" ] || { log "RELAY_ENABLE 不为 1，跳过中继启动"; return 0; }
  [ -x "$RELAY_BIN" ] || { log "中继启动失败：缺少可执行文件 $RELAY_BIN"; return 1; }

  if relay_alive; then
    return 0
  fi

  _http="$(conf_get RELAY_HTTP 127.0.0.1:80)"
  _https="$(conf_get RELAY_HTTPS 127.0.0.1:443)"

  # 端口被其他进程占用时不能强行启动，否则中继起不来但 hosts 已指向 127.0.0.1，
  # 会导致全部请求失败。
  if relay_port_busy "$_https"; then
    log "中继启动中止：$_https 已被其他进程占用"
    return 1
  fi

  # 清理可能残留的旧实例，确保监听端口不被过期进程占用
  for _pd in /proc/[0-9]*; do
    _p="${_pd#/proc/}"
    [ "$_p" = "$$" ] && continue
    _e="$(readlink "$_pd/exe" 2>/dev/null)"
    case "$_e" in
      *access_relay*) kill "$_p" 2>/dev/null ;;
    esac
  done
  rm -f "$RELAY_PID" 2>/dev/null

  _args="-http $_http -https $_https"
  [ "$(conf_get RELAY_VERBOSE 1)" = "1" ] && _args="$_args -verbose"

  # 域名白名单：必须先生成，否则中继会因找不到文件而拒绝启动。
  # 白名单不可用时宁可失败，也不能退回「放行全部」的开放代理模式。
  if [ "$(conf_get RELAY_ALLOWLIST_ENABLE 1)" = "1" ]; then
    if build_relay_allowlist && [ -s "$RELAY_ALLOWLIST" ]; then
      _args="$_args -allowlist $RELAY_ALLOWLIST"
    else
      log "中继启动中止：白名单生成失败（拒绝以开放代理模式启动）"
      return 1
    fi
  else
    log "RELAY_ALLOWLIST_ENABLE=0，中继将转发所有域名（等同开放代理）"
  fi

  # 用 setsid 脱离当前会话，避免被调用方 shell 退出时连带终止
  if command -v setsid >/dev/null 2>&1; then
    setsid nohup "$RELAY_BIN" $_args >> "$RELAY_LOG" 2>&1 < /dev/null &
  else
    nohup "$RELAY_BIN" $_args >> "$RELAY_LOG" 2>&1 < /dev/null &
  fi
  _pid=$!
  echo "$_pid" > "$RELAY_PID" 2>/dev/null

  # 等待端口真正就绪（最多 5 秒）
  _i=0
  while [ "$_i" -lt 10 ]; do
    if relay_port_busy "$_https"; then
      log "中继已启动：PID $_pid，监听 $_http / $_https"
      return 0
    fi
    _i=$((_i + 1))
    sleep 1
  done

  log "中继启动失败：端口 $_https 在 5 秒内未就绪"
  kill "$_pid" 2>/dev/null
  rm -f "$RELAY_PID" 2>/dev/null
  return 1
}

# ---- 停止中继 ----
stop_relay() {
  if [ -f "$RELAY_PID" ]; then
    _pid="$(cat "$RELAY_PID" 2>/dev/null)"
    [ -n "$_pid" ] && kill "$_pid" 2>/dev/null
    rm -f "$RELAY_PID" 2>/dev/null
  fi
  for _pd in /proc/[0-9]*; do
    _p="${_pd#/proc/}"
    [ "$_p" = "$$" ] && continue
    _e="$(readlink "$_pd/exe" 2>/dev/null)"
    case "$_e" in
      *access_relay*) kill "$_p" 2>/dev/null ;;
    esac
  done
  log "中继已停止"
  return 0
}

# ---- 中继自检：经 127.0.0.1 能否取到内容 ----
relay_selftest() {
  _domain="${1:-api.github.com}"
  if [ -z "$CURL_BIN" ]; then
    return 0
  fi
  _code="$("$CURL_BIN" -s -m 20 -o /dev/null -w '%{http_code}' \
    --resolve "$_domain:443:127.0.0.1" "https://$_domain" 2>/dev/null)"
  case "$_code" in
    000|"") return 1 ;;
  esac
  return 0
}

# ---- 中继日志轮转 ----
relay_log_rotate() {
  [ -f "$RELAY_LOG" ] || return 0
  _sz="$(wc -c < "$RELAY_LOG" 2>/dev/null | tr -d ' ')"
  [ -z "$_sz" ] && return 0
  if [ "$_sz" -gt 1048576 ] 2>/dev/null; then
    mv -f "$RELAY_LOG" "$RELAY_LOG.old" 2>/dev/null
  fi
}
