#!/system/bin/sh
# ============================================================
#  本地中继管理
#
#  原理：
#    hosts 把目标域名指向 127.0.0.1 → 任何应用（无论用系统解析器还是
#    自带 DoH）最终都必须连 127.0.0.1:443 → 中继从 TLS ClientHello 的
#    SNI（或 HTTP Host 头）取出真实域名 → 按当前模式选定上游 IP →
#    端到端字节转发（不装证书、不解密 TLS、不改 SELinux）。
#
#  中继对所有使用 hosts 的应用一视同仁，不存在「只服务某个浏览器」。
#  它存在的意义是让 hosts 可以指向回环地址，从而绕开「浏览器自带 DoH
#  不读 /system/etc/hosts」这个问题 —— 只要连接落到 127.0.0.1，
#  由谁发起并不重要。
#
#  两种模式：
#    优选模式   DoH + UDP 解析 → 并发探测候选 → 选最快且有 TLS 响应的
#    非优选模式 域名 → IP 严格绑定，不解析、不探测，按顺序直连
# ============================================================

RELAY_BIN="$GH_DIR/bin/access_relay"
RELAY_PID="$STATE_DIR/relay.pid"
RELAY_LOG="$LOG_DIR/relay.log"
RELAY_ALLOWLIST="$HOSTS_DIR/relay_allowlist.txt"
RELAY_SEED_IPS="$HOSTS_DIR/relay_seed_ips.txt"
RELAY_DENY_IPS="$HOSTS_DIR/relay_deny_ips.txt"
RELAY_PINNED_IPS="$HOSTS_DIR/relay_pinned_ips.txt"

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

# ---- 列出所有中继进程 PID ----
# 不能只信 PID 文件：进程崩溃后 PID 文件会残留一个不存在的 PID，
# 而真正在服务的可能是另一个更早启动、参数已经过期的实例。
# 实测踩过这个坑：PID 文件写的是已崩溃的新进程，实际服务的是
# 一个只有 -allowlist 的残缺旧实例，配置却显示「非优选已开启」。
relay_pids() {
  for _pd in /proc/[0-9]*; do
    _p="${_pd#/proc/}"
    [ "$_p" = "$$" ] && continue
    case "$(readlink "$_pd/exe" 2>/dev/null)" in
      *access_relay*) echo "$_p" ;;
    esac
  done
}

# ---- 中继是否在运行 ----
relay_alive() {
  _found="$(relay_pids)"
  [ -n "$_found" ]
}

# ---- 读某个中继进程的启动参数 ----
relay_cmdline() {
  [ -n "$1" ] || return 1
  tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null
}

# ---- 运行中的实例是否符合当前配置的模式 ----
# 开关切换、每日更新后，配置可能已经变了但旧进程还在用过期参数服务。
# 这类「配置与实际不符」必须能被发现，否则用户看到的 WebUI 状态是假的。
relay_args_match() {
  _want_nonopt="$(conf_get RELAY_NONOPTIMAL 0)"
  for _p in $(relay_pids); do
    _cmd="$(relay_cmdline "$_p")"
    case "$_cmd" in
      *access_relay*) : ;;
      *) continue ;;
    esac
    case "$_cmd" in
      *-pinned*) _has_pinned=1 ;;
      *) _has_pinned=0 ;;
    esac
    if [ "$_want_nonopt" = "1" ] && [ "$_has_pinned" = "0" ]; then
      return 1
    fi
    if [ "$_want_nonopt" != "1" ] && [ "$_has_pinned" = "1" ]; then
      return 1
    fi
    return 0
  done
  return 1
}

# ---- 端口是否已被占用 ----
# 用 /proc/net/tcp 判断监听状态（0A=LISTEN），不用 busybox nc：
# nc -z 在某些环境下对已监听的回环端口会失败，导致「端口明明被占着
# 却判成空闲」，进而让新实例启动后立刻 bind 失败退出。
relay_port_busy() {
  _addr="$1"
  _port="${_addr##*:}"
  _hexport="$(printf '%04X' "$_port" 2>/dev/null)"
  [ -n "$_hexport" ] || return 1
  for _f in /proc/net/tcp /proc/net/tcp6; do
    [ -r "$_f" ] || continue
    if awk -v hp=":$_hexport" '$4 == "0A" && $2 ~ hp"$" { found = 1; exit } END { exit !found }' "$_f" 2>/dev/null; then
      return 0
    fi
  done
  return 1
}

# ---- 杀掉所有中继进程并等它们真正退出 ----
kill_all_relays() {
  for _p in $(relay_pids); do
    kill "$_p" 2>/dev/null
  done
  rm -f "$RELAY_PID" 2>/dev/null

  # 必须等旧进程真正退出再继续。旧进程尚未释放端口时启动新实例，
  # 新实例会 bind 失败立刻退出，而旧进程带着过期参数继续服务 ——
  # 这正是「配置显示非优选、实际跑的是优选」的成因。
  _w=0
  while [ "$_w" -lt 30 ]; do
    [ -z "$(relay_pids)" ] && return 0
    sleep 1
    _w=$((_w + 1))
  done
  log "警告：旧中继进程 30 秒内未退出"
  return 1
}

# ---- 启动中继 ----
start_relay() {
  [ "$(conf_get RELAY_ENABLE 1)" = "1" ] || { log "RELAY_ENABLE 不为 1，跳过中继启动"; return 0; }
  [ -x "$RELAY_BIN" ] || { log "中继启动失败：缺少可执行文件 $RELAY_BIN"; return 1; }

  # 已在运行且参数与当前配置一致时无需重启。
  # 参数不一致必须重启 —— 否则改了开关却不生效。
  if relay_alive; then
    if relay_args_match; then
      return 0
    fi
    log "运行中的中继参数与当前配置不一致，重启以应用配置"
  fi

  _http="$(conf_get RELAY_HTTP 127.0.0.1:80)"
  _https="$(conf_get RELAY_HTTPS 127.0.0.1:443)"

  # 关键顺序：先清掉所有旧实例，再检查端口。
  # 反过来做的话，残留的旧实例会占着端口让检查直接中止，
  # 残缺实例就能一直服务下去，永远没有自愈的机会。
  kill_all_relays

  # 走到这里端口上不该再有中继。若仍被占用，说明是外部进程，
  # 强行启动只会让 hosts 指向的 127.0.0.1 无人转发。
  if relay_port_busy "$_https"; then
    log "中继启动中止：$_https 已被其他进程占用"
    return 1
  fi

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

  # 静态候选 IP：DoH/UDP 全部失败时的兜底。
  # 文件缺失不算错误 —— 静态池是可选增强，绝不能因它不存在而让中继起不来
  # （那会导致 hosts 已指向 127.0.0.1 但无人转发，GitHub 全部不可达）。
  if [ "$(conf_get RELAY_SEED_ENABLE 1)" = "1" ] && [ -s "$RELAY_SEED_IPS" ]; then
    _args="$_args -seed $RELAY_SEED_IPS"
  fi

  # 拒绝列表：Fastly 边缘在 TLS 层无法分辨「不服务该域」，只能静态排除。
  # 文件缺失不算错误 —— 它是安全网，不是启动的必要条件。
  if [ "$(conf_get RELAY_DENY_ENABLE 1)" = "1" ] && [ -s "$RELAY_DENY_IPS" ]; then
    _args="$_args -deny $RELAY_DENY_IPS"
  fi

  # 非优选模式：域名 -> IP 严格绑定，中继不解析、不探测、不选优。
  # 仍然监听 127.0.0.1:80/443 —— 本地转发能力保留，只是上游固定为绑定的 IP。
  #
  # 显式选了非优选却生成不出绑定表时必须中止：静默退回优选模式会违背
  # 用户的选择，等于「关了开关却还在优选」。
  _nonopt=0
  if [ "$(conf_get RELAY_NONOPTIMAL 0)" = "1" ]; then
    if [ -s "$RELAY_PINNED_IPS" ]; then
      _args="$_args -pinned $RELAY_PINNED_IPS"
      _nonopt=1
      log "中继以非优选模式启动：域名与 IP 严格绑定，不做选优探测"
    else
      log "中继启动中止：非优选模式缺少 $RELAY_PINNED_IPS（拒绝退回优选模式）"
      return 1
    fi
  fi

  # 用 setsid 脱离当前会话，避免被调用方 shell 退出时连带终止
  if command -v setsid >/dev/null 2>&1; then
    setsid nohup "$RELAY_BIN" $_args >> "$RELAY_LOG" 2>&1 < /dev/null &
  else
    nohup "$RELAY_BIN" $_args >> "$RELAY_LOG" 2>&1 < /dev/null &
  fi
  _pid=$!

  # 等待端口真正就绪（最多 5 秒）。
  # 不能只看端口是否被监听：必须确认「这个新进程」还活着。
  # 新进程可能因 bind 冲突已经崩溃退出，此时端口上是旧实例在监听，
  # 旧代码会把这种情况误报成启动成功。
  _i=0
  while [ "$_i" -lt 10 ]; do
    if [ ! -d "/proc/$_pid" ]; then
      log "中继启动失败：进程 $_pid 已退出（端口可能被占用或参数有误）"
      rm -f "$RELAY_PID" 2>/dev/null
      return 1
    fi
    if relay_port_busy "$_https"; then
      echo "$_pid" > "$RELAY_PID" 2>/dev/null
      # 最后一道校验：实际跑起来的参数必须真的带上了 -pinned。
      if [ "$_nonopt" = "1" ]; then
        case "$(relay_cmdline "$_pid")" in
          *-pinned*) : ;;
          *)
            log "中继启动失败：非优选参数未生效"
            kill "$_pid" 2>/dev/null
            rm -f "$RELAY_PID" 2>/dev/null
            return 1
            ;;
        esac
      fi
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
  kill_all_relays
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
