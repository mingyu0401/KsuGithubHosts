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
#  上游 IP 只有一个来源：hosts/relay_pinned_ips.txt（域名 -> IP 绑定表）。
#  这份表由 lib/sources.sh 生成，两种模式下内容不同：
#    默认模式            选中源的 hosts 原样映射，严格绑定，不测速
#    hosts 优选模式      多个源的候选实测后按速度排序（实验性）
#  中继自身不做 DoH 解析、不做并发探测 —— 选路全部在生成绑定表时完成。
# ============================================================

RELAY_BIN="$GH_DIR/bin/access_relay"
RELAY_PID="$STATE_DIR/relay.pid"
RELAY_LOG="$LOG_DIR/relay.log"
RELAY_ALLOWLIST="$HOSTS_DIR/relay_allowlist.txt"
RELAY_DENY_IPS="$HOSTS_DIR/relay_deny_ips.txt"
RELAY_PINNED_IPS="$HOSTS_DIR/relay_pinned_ips.txt"
RELAY_VHOST="$HOSTS_DIR/relay_vhost.txt"
# 心跳文件：中继每 15 秒刷新一次，守护进程用它的 mtime 判断进程是否「假活」。
RELAY_ALIVE="$STATE_DIR/relay.alive"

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
#
# 性能：第一道筛选用 shell 内建的 read 读 /proc/<pid>/comm（不起子进程）。
# 旧写法对每个 /proc 条目做一次 readlink，三百多个进程时要 120~150ms，
# 而 WebUI 每次打开都要跑一遍，是首屏卡顿的主要来源之一。
# 命中 comm 的再用 readlink 复核 exe，避免 comm 被伪造。
relay_pids() {
  _rp_found=""
  for _pd in /proc/[0-9]*; do
    _p="${_pd#/proc/}"
    [ "$_p" = "$$" ] && continue
    _comm=""
    { read -r _comm < "$_pd/comm"; } 2>/dev/null
    [ "$_comm" = "access_relay" ] || continue
    case "$(readlink "$_pd/exe" 2>/dev/null)" in
      *access_relay*) _rp_found="$_rp_found $_p" ;;
    esac
  done

  # 兜底：若 comm 被隐藏（个别内核对跨域进程不开放），退回逐个 readlink。
  # 绝不能因为快速路径失效就判定「中继没在跑」—— 那会导致误杀/误启动。
  if [ -z "$_rp_found" ]; then
    for _pd in /proc/[0-9]*; do
      _p="${_pd#/proc/}"
      [ "$_p" = "$$" ] && continue
      case "$(readlink "$_pd/exe" 2>/dev/null)" in
        *access_relay*) _rp_found="$_rp_found $_p" ;;
      esac
    done
  fi

  for _p in $_rp_found; do echo "$_p"; done
}

# ---- 快速探测当前中继 PID（只读状态用）----
# 全表扫描 /proc 在三百多个进程的设备上要 40~90ms，而 WebUI 每次打开
# 都要读一次状态。这里先信 PID 文件并验证 exe，命中就直接返回；
# 只有 PID 文件失效（崩溃残留、被清空）时才退回全表扫描 —— 也就是
# relay_pids 的慢路径，那种情况本来就该慢，因为它要找出孤儿实例。
relay_probe_pid() {
  _rpp=""
  { read -r _rpp < "$RELAY_PID"; } 2>/dev/null
  case "$_rpp" in
    ''|*[!0-9]*) return 1 ;;
  esac
  case "$(readlink "/proc/$_rpp/exe" 2>/dev/null)" in
    *access_relay*) printf '%s\n' "$_rpp"; return 0 ;;
  esac
  return 1
}

# ---- 中继是否在运行 ----
relay_alive() {
  _found="$(relay_probe_pid 2>/dev/null)"
  [ -n "$_found" ] && return 0
  _found="$(relay_pids)"
  [ -n "$_found" ]
}

# ---- 心跳是否新鲜 ----
# 中继每 15 秒刷新一次 relay.alive 的 mtime，所以「文件在 N 秒内更新过」
# 就说明进程不但在，而且 goroutine 还在正常调度。
# 这是唯一能查出「进程假活」的手段：这种状态下 PID、命令行、监听 socket
# 全都正常，但它不再 accept 任何连接，hosts 指向它的域名一律超时。
relay_heartbeat_fresh() {
  _rh_max="${1:-45}"
  [ -f "$RELAY_ALIVE" ] || return 1
  # mtime 与当前时间都取自系统时钟，同源相减，不受时区/时制调整影响。
  _rh_t="$(stat -c '%Y' "$RELAY_ALIVE" 2>/dev/null | tr -d ' ')"
  _rh_now="$(date +%s 2>/dev/null | tr -d ' ')"
  case "$_rh_t" in ''|*[!0-9]*) return 1 ;; esac
  # 取不到当前时间时不误杀（宁可多留一个坏进程，也别把好进程重启）。
  case "$_rh_now" in ''|*[!0-9]*) return 0 ;; esac
  [ $((_rh_now - _rh_t)) -le "$_rh_max" ]
}

# ---- 读某个中继进程的启动参数 ----
relay_cmdline() {
  [ -n "$1" ] || return 1
  tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null
}

# ---- 中继输入文件的指纹 ----
# 中继把绑定表/分组表/白名单在启动时读进内存，之后不再重读。
# 所以「文件内容变了但进程没重启」= hosts 按新表写地址、中继按旧表转发，
# 按内容判断规则是否变化，定时更新重写相同规则时保留连接。
relay_signature() {
  for _rs_f in "$RELAY_PINNED_IPS" "$RELAY_VHOST" "$RELAY_ALLOWLIST" "$RELAY_DENY_IPS"; do
    _rs_s="$(sha256sum "$_rs_f" 2>/dev/null)"
    _rs_s="${_rs_s%% *}"
    [ -z "$_rs_s" ] && _rs_s="-"
    printf '%s|' "$_rs_s"
  done
  printf '%s|%s|%s|%s|%s|%s\n' \
    "$(stat -c '%i:%Y:%s' "$RELAY_BIN" 2>/dev/null)" \
    "$(conf_get RELAY_HTTP 127.0.0.1:80)" "$(conf_get RELAY_HTTPS 127.0.0.1:443)" \
    "$(conf_get RELAY_VERBOSE 1)" "$(conf_get RELAY_ALLOWLIST_ENABLE 1)" "$(conf_get RELAY_DENY_ENABLE 1)"
}

# ---- 运行中的实例是否带上了绑定表 ----
# 开关切换、源变更、优选重跑之后，配置可能已经变了但旧进程还在用过期参数服务。
# 这类「配置与实际不符」必须能被发现，否则 WebUI 显示的状态是假的。
#
# 现在中继只有一个上游来源（-pinned），所以判据很简单：
# 运行中的实例必须带 -pinned，且指向的必须就是当前的绑定表路径。
# 回环地址分组表同理：文件在就该带 -vhost，文件不在就不该带。
relay_args_match() {
  # 先比指纹：输入文件变过就必须重启（命令行看不出内容变化）。
  # 指纹文件缺失（旧版本启动的实例、或升级后第一次检查）也按不一致处理，
  # 让它重启一次把指纹补上 —— 否则这项保护永远不生效。
  _ram_cur="$(relay_signature)"
  _ram_old=""
  { read -r _ram_old < "$RELAY_SIG"; } 2>/dev/null
  if [ "$_ram_old" != "$_ram_cur" ]; then
    return 1
  fi

  # 心跳新鲜度：进程存在 ≠ 进程在工作。
  # 实测中继会进入「监听 socket 还在、但不再 accept 任何连接」的状态
  # （日志停在一分钟前，上下文切换停在个位数），按 PID/命令行看完全正常。
  # 心跳文件超过 45 秒没刷新（15 秒一次，容忍三次漏拍）就判为不健康。
  if relay_alive; then
    relay_heartbeat_fresh 45 || return 1
  fi

  _want_vhost=0
  [ -s "$RELAY_VHOST" ] && _want_vhost=1
  for _p in $(relay_pids); do
    _cmd="$(relay_cmdline "$_p")"
    case "$_cmd" in
      *access_relay*) : ;;
      *) continue ;;
    esac
    case "$_cmd" in
      *"-pinned $RELAY_PINNED_IPS"*) : ;;
      *) return 1 ;;
    esac
    # 老版本二进制没有 -alive，顺带把它当作「需要重启」的信号，
    # 这样升级后第一次检查就会把新二进制换上去。
    case "$_cmd" in
      *"-alive $RELAY_ALIVE"*) : ;;
      *) return 1 ;;
    esac
    if [ "$_want_vhost" = "1" ]; then
      case "$_cmd" in
        *"-vhost $RELAY_VHOST"*) : ;;
        *) return 1 ;;
      esac
      # 分组表内容变化（切源、源更新、增删域名）在命令行里看不出来，
      # 但新地址如果没被监听，hosts 指向它的域名会直接连接被拒。
      # 一次 awk 取齐全部监听地址再比较（逐个检查要几十个进程，这个函数
      # 守护进程每 20 秒就要调一次）。
      _vh_port="$(conf_get RELAY_HTTPS 127.0.0.1:443)"
      _vh_port="${_vh_port##*:}"
      [ -z "$(relay_vhost_missing "$_vh_port" 2>/dev/null)" ] || return 1
    else
      case "$_cmd" in
        *"-vhost "*) return 1 ;;
      esac
    fi
    return 0
  done
  return 1
}

# ---- 分组表里的本地地址 ----
relay_vhost_addrs() {
  [ -s "$RELAY_VHOST" ] || return 0
  grep -vE '^[[:space:]]*(#|$)' "$RELAY_VHOST" 2>/dev/null | awk '{print $1}' | sort -u
}

# ---- 某个回环地址是否真的在监听 ----
# 只查端口不够：中继没为某个地址开监听时，hosts 指向该地址的域名会直接
# 「连接被拒」，比整个中继没起更隐蔽 —— 表现是部分域名不通。
relay_addr_listening() {
  _a="$1"
  _ap="${2:-443}"
  _hexa="$(printf '%s' "$_a" | awk -F. '{ printf "%02X%02X%02X%02X", $4, $3, $2, $1 }' 2>/dev/null)"
  _hexp="$(printf '%04X' "$_ap" 2>/dev/null)"
  [ -n "$_hexa" ] && [ -n "$_hexp" ] || return 1
  awk -v want="$_hexa:$_hexp" 'toupper($2) == want && $4 == "0A" { found = 1; exit } END { exit !found }' \
    /proc/net/tcp 2>/dev/null
}

# ---- 一次性取出某个端口上全部 LISTEN 的本地地址（十六进制，大写）----
# 替代「每个地址起一次 awk」：分组表有 30 个地址时，逐个检查要 60 个进程，
# 这里只要 1 个。启动中继的等待循环每轮都要查，差别是几百毫秒。
relay_listen_addrs() {
  _lp="${1:-443}"
  _lhp="$(printf '%04X' "$_lp" 2>/dev/null)"
  [ -n "$_lhp" ] || return 1
  awk -v hp=":$_lhp" '
    toupper($4) == "0A" {
      n = split($2, a, ":")
      if (":" a[n] == hp) print toupper(a[1])
    }
  ' /proc/net/tcp 2>/dev/null
}

# ---- 期望的回环地址集合里，有没有没在监听的 ----
# 输出没监听的地址（十六进制），全部就绪时无输出。
relay_vhost_missing() {
  _vm_port="${1:-443}"
  _vm_want="$(relay_vhost_addrs 2>/dev/null | awk -F. '{ printf "%02X%02X%02X%02X\n", $4, $3, $2, $1 }' 2>/dev/null)"
  [ -n "$_vm_want" ] || return 0
  _vm_have=" $(relay_listen_addrs "$_vm_port" 2>/dev/null | tr '\n' ' ')"
  for _vm_a in $_vm_want; do
    case "$_vm_have" in
      *" $_vm_a "*) : ;;
      *) printf '%s ' "$_vm_a" ;;
    esac
  done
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
  # 0.1 秒一轮：旧进程通常在几十毫秒内退出，
  # 固定 sleep 1 会让每次重启白等将近 1 秒。
  _w=0
  while [ "$_w" -lt 20 ]; do
    [ -z "$(relay_pids)" ] && return 0
    sleep 0.1
    _w=$((_w + 1))
  done

  # 还没退出说明它不响应 SIGTERM：典型是被 SIGSTOP 冻住的「假活」进程，
  # 信号只会排队、永远送不到。这种进程仍然占着全部监听端口，不发 SIGKILL
  # 就会让后续 start_relay 一直卡在「端口被占用」而拒绝启动 ——
  # 实测过：心跳检测正确发现了假活，但重启没成功，GitHub 一直不通。
  for _p in $(relay_pids); do
    kill -9 "$_p" 2>/dev/null
  done
  _w=0
  while [ "$_w" -lt 100 ]; do
    [ -z "$(relay_pids)" ] && return 0
    sleep 0.1
    _w=$((_w + 1))
  done
  log "警告：旧中继进程 12 秒内未退出（已尝试 SIGKILL）"
  return 1
}

# 守护巡检、手动应用和后台更新可能同时启停中继。锁随调用进程退出而释放。
with_relay_lock() (
  if command -v flock >/dev/null 2>&1; then
    flock -x 9 || return 1
  else
    for _lock_busybox in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox; do
      [ -x "$_lock_busybox" ] || continue
      "$_lock_busybox" flock -x 9 || return 1
      break
    done
  fi
  "$@"
) 9>> "$STATE_DIR/relay.lock"

# ---- 启动中继 ----
start_relay() {
  with_relay_lock start_relay_locked
}

start_relay_locked() {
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

  # 心跳文件：中继每 15 秒刷新一次 mtime。
  # 进程还在但 goroutine 停摆时这个文件会停止更新，守护进程据此重启，
  # 单看 PID 是否存在查不出这种「假活」状态。
  rm -f "$RELAY_ALIVE" 2>/dev/null
  _args="$_args -alive $RELAY_ALIVE"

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

  # 拒绝列表：Fastly 边缘在 TLS 层无法分辨「不服务该域」，只能静态排除。
  # 文件缺失不算错误 —— 它是安全网，不是启动的必要条件。
  if [ "$(conf_get RELAY_DENY_ENABLE 1)" = "1" ] && [ -s "$RELAY_DENY_IPS" ]; then
    _args="$_args -deny $RELAY_DENY_IPS"
  fi

  # 绑定表：中继唯一的上游来源。缺失必须中止启动 ——
  # 静默退回「DoH 解析 + 并发探测」会违背「域名与 IP 严格绑定」的设计，
  # 而且那正是 Fastly unknown domain 故障的来源。
  if [ ! -s "$RELAY_PINNED_IPS" ]; then
    log "中继启动中止：缺少绑定表 $RELAY_PINNED_IPS（先执行更新或切换源以生成）"
    return 1
  fi
  _args="$_args -pinned $RELAY_PINNED_IPS"
  _pin_n="$(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_PINNED_IPS" 2>/dev/null | tr -d ' ')"
  [ -z "$_pin_n" ] && _pin_n=0
  log "中继以绑定模式启动：$_pin_n 条域名->IP 绑定，不做解析与探测"

  # 回环地址分组：分组表存在才传。中继会按表为每个本地地址各开一组监听，
  # 这样不同上游 IP 的域名不会共用同一个「服务器身份」，
  # 浏览器也就没机会把 A 域名的请求复用成 B 域名的连接（见 lib/sources.sh）。
  if [ -s "$RELAY_VHOST" ]; then
    _args="$_args -vhost $RELAY_VHOST"
    _vh_n="$(relay_vhost_addrs | wc -l | tr -d ' ')"
    log "回环地址分组：$_vh_n 个本地地址"
  fi

  # 用 setsid 脱离当前会话，避免被调用方 shell 退出时连带终止
  if command -v setsid >/dev/null 2>&1; then
    setsid nohup "$RELAY_BIN" $_args 9>&- >> "$RELAY_LOG" 2>&1 < /dev/null &
  else
    nohup "$RELAY_BIN" $_args 9>&- >> "$RELAY_LOG" 2>&1 < /dev/null &
  fi
  _pid=$!

  # 等待端口真正就绪（最多 5 秒）。
  # 不能只看端口是否被监听：必须确认「这个新进程」还活着。
  # 新进程可能因 bind 冲突已经崩溃退出，此时端口上是旧实例在监听，
  # 旧代码会把这种情况误报成启动成功。
  _i=0
  while [ "$_i" -lt 25 ]; do   # 25 × 0.2s ≈ 5 秒
    if [ ! -d "/proc/$_pid" ]; then
      log "中继启动失败：进程 $_pid 已退出（端口可能被占用或参数有误）"
      rm -f "$RELAY_PID" 2>/dev/null
      return 1
    fi
    if relay_port_busy "$_https"; then
      echo "$_pid" > "$RELAY_PID" 2>/dev/null
      # 记下本次启动所依据的输入文件指纹，供 relay_args_match 判断是否需要重启
      relay_signature > "$RELAY_SIG" 2>/dev/null
      # 最后一道校验：实际跑起来的参数必须真的带上了当前绑定表。
      case "$(relay_cmdline "$_pid")" in
        *"-pinned $RELAY_PINNED_IPS"*) : ;;
        *)
          log "中继启动失败：绑定表参数未生效"
          kill "$_pid" 2>/dev/null
          rm -f "$RELAY_PID" 2>/dev/null
          return 1
          ;;
      esac
      # 分组表要求每个地址都真的在监听。只要有一个没起来，就回退成
      # 单一 127.0.0.1 —— 否则 hosts 指向那个地址的域名会直接连接被拒，
      # 表现为「部分域名不通」，比整体不可用更难排查。
      # 一次 awk 取齐所有监听地址再比较，别在这里按地址数起几十个进程。
      _vh_bad="$(relay_vhost_missing "${_https##*:}" 2>/dev/null)"
      if [ -n "$_vh_bad" ]; then
        log "警告：中继未能监听回环地址 $_vh_bad，回退为单一 127.0.0.1"
        mv -f "$RELAY_VHOST" "$RELAY_VHOST.bad" 2>/dev/null
        kill "$_pid" 2>/dev/null
        rm -f "$RELAY_PID" 2>/dev/null
        if [ "${_relay_vh_retried:-0}" = "0" ]; then
          _relay_vh_retried=1
          start_relay_locked && return 0
        fi
        return 1
      fi

      log "中继已启动：PID $_pid，监听 $_http / $_https"
      return 0
    fi
    _i=$((_i + 1))
    # 0.2 秒一轮：中继绑定几十个回环地址通常 <100ms，
    # 固定 sleep 1 会让每次启动白等接近 1 秒（换源按钮的体感就来自这里）。
    sleep 0.2
  done

  log "中继启动失败：端口 $_https 在 5 秒内未就绪"
  kill "$_pid" 2>/dev/null
  rm -f "$RELAY_PID" 2>/dev/null
  return 1
}

# ---- 停止中继 ----
stop_relay() {
  with_relay_lock stop_relay_locked
}

stop_relay_locked() {
  kill_all_relays
  rm -f "$RELAY_ALIVE" 2>/dev/null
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
