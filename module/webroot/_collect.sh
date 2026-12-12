#!/system/bin/sh
# ============================================================
#  WebUI 数据采集（status.sh / sources.sh / snapshot.sh 共用）
#
#  设计原则：WebUI 一打开就要出数，不能逐个字段 fork 子进程。
#    · 一次 awk 读多个文件，代替「一项一个 grep」
#    · 用 shell 内建 read 读小文件，代替 cat
#    · 一次 awk 取多个配置键，代替多次 conf_get
#    · 只读路径上绝不写配置（旧版 sources.sh 每次加载都跑
#      enforce_source_selection，会 sed -i 重写 config.prop，
#      纯属无谓写盘 + 拖慢首屏）
#
# 输出约定：emit_*_body 只输出对象【内部】字段，
# 由调用方拼上外层 {} —— 这样 snapshot.sh 可以把两份塞进一个对象。
# ============================================================

MODID="github_hosts_boost"
for _c in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
done
[ -z "$MODDIR" ] && MODDIR="${0%/*}/.."

. "$MODDIR/lib/common.sh" 2>/dev/null

SYS="/system/etc/hosts"

# ---- 只允许纯数字，避免 JSON 语法错误 ----
_num() {
  case "$1" in
    ''|*[!0-9]*) echo 0 ;;
    *) echo "$1" ;;
  esac
}

# ---- 允许负数（hoursAgo 用 -1 表示「没有记录」）----
_nums() {
  case "$1" in
    -[0-9]*) case "${1#-}" in ''|*[!0-9]*) echo 0 ;; *) echo "$1" ;; esac ;;
    ''|*[!0-9]*) echo 0 ;;
    *) echo "$1" ;;
  esac
}

# ---- 自由文本：去掉引号/反斜杠/NUL，换行制表改空格 ----
# 比「sed + tr」每次两个子进程便宜，且足够满足 JSON 字符串要求。
_esc() {
  printf '%s' "$1" | tr -d '"\\\000' | tr '\n\r\t' '   '
}

# ---- 一次读多个配置键 ----
# 用法：_conf_multi 键1 默认1 键2 默认2 键3 默认3 -> 三个值，一行一个
#
# 为什么一行一个、再用 while read 装回变量：
#   SELECTED_SOURCES 这类值本身就含空格（"ineo6 github520"），
#   如果用空格分隔再 `set -- $()` 会被二次拆词，多选源在页面上只剩第一个。
#   值里绝不会出现换行，所以换行做分隔符是安全的。
#   注意不能用 awk 的 %c / \037：不同 awk 实现对 %c 的处理不一致
#   （实测设备上的 awk 会输出字符 "3" 而不是字节 0x1F）。
_conf_multi() {
  awk -F= -v k1="$1" -v d1="$2" -v k2="$3" -v d2="$4" -v k3="$5" -v d3="$6" '
    {
      key = $1
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
      if (key == k1) v1 = $2
      else if (key == k2) v2 = $2
      else if (key == k3) v3 = $2
    }
    END {
      if (v1 == "") v1 = d1
      if (v2 == "") v2 = d2
      if (v3 == "") v3 = d3
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", v1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", v2)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", v3)
      gsub(/["\047]/, "", v1); gsub(/["\047]/, "", v2); gsub(/["\047]/, "", v3)
      printf "%s\n%s\n%s\n", v1, v2, v3
    }
  ' "$CONF_FILE" 2>/dev/null
}

# 装进 CF1 / CF2 / CF3（在【当前 shell】里赋值，不起子进程）
_conf3() {
  CF1=""; CF2=""; CF3=""
  _c3_i=0
  while IFS= read -r _c3_v; do
    _c3_i=$((_c3_i + 1))
    case "$_c3_i" in
      1) CF1="$_c3_v" ;;
      2) CF2="$_c3_v" ;;
      3) CF3="$_c3_v" ;;
    esac
  done <<EOF
$(_conf_multi "$1" "$2" "$3" "$4" "$5" "$6")
EOF
}

# ---- 读一个小文件里的单行值（内建 read，不起子进程）----
_read_one() {
  _ro_v=""
  { read -r _ro_v < "$1"; } 2>/dev/null
  printf '%s' "$_ro_v"
}

# ============================================================
#  状态采集
# ============================================================
collect_status() {
  # ---- 1. 挂载状态 ----
  # 一次读 /proc/self/mountinfo，同时拿到：
  #   f1 = /system/etc/hosts 是否被挂载（1/0）
  #   f2 = merged_hosts 路径上是否有外来 bind（1/0）
  #   src = hosts 的 bind 来源（第 4 字段 root 就是被绑定文件的路径）
  set -- $(awk -v t1="$SYS" -v t2="$MERGED_HOSTS" '
    {
      if ($5 == t1) { f1 = 1; s = $4 }
      if ($5 == t2) f2 = 1
    }
    END { printf "%d %d %s\n", f1 + 0, f2 + 0, (s == "" ? "-" : s) }
  ' /proc/self/mountinfo 2>/dev/null)

  _mounted="${1:-0}"
  foreign_bind="${2:-0}"
  effective_src="$3"
  [ "$effective_src" = "-" ] && effective_src=""

  # 是否本模块挂载：用 设备号:inode 比对（bind 后两者相同），一次 stat 取两个
  set -- $(stat -c '%d:%i' "$SYS" "$MERGED_HOSTS" 2>/dev/null)
  if [ -n "$1" ] && [ -n "$2" ] && [ "$1" = "$2" ]; then
    mount_state="ours"
    mount_text="已生效（本模块挂载）"
  elif [ "$_mounted" = "1" ]; then
    mount_state="other"
    mount_text="被其他模块占用"
  else
    mount_state="none"
    mount_text="未挂载"
  fi

  # ---- 2. 生效规则统计（一次 awk 拿条数与中继条数）----
  # 中继域名不再统一写 127.0.0.1：不同上游 IP 的域名被分到不同的回环地址
  # （127.0.0.x），避免浏览器按 IP 复用 HTTP/2 连接而串到别的上游。
  # 所以这里统计「以 127. 开头」的规则，而不是只认 127.0.0.1。
  set -- $(awk '
    /^[[:space:]]*(#|$)/ { next }
    { t++; if ($1 ~ /^127\./) r++ }
    END { printf "%d %d\n", t + 0, r + 0 }
  ' "$SYS" 2>/dev/null)
  eff_total="${1:-0}"
  eff_relay="${2:-0}"
  eff_bytes="$(_num "$(wc -c < "$SYS" 2>/dev/null | tr -d ' ')")"
  eff_nonzero="$(_num "$(tr -d '\000' < "$SYS" 2>/dev/null | wc -c | tr -d ' ')")"

  # ---- 3. 合并文件健康度 ----
  if [ -f "$MERGED_HOSTS" ]; then
    set -- $(awk '
      /^[[:space:]]*(#|$)/ { next }
      { t++ }
      END { printf "%d\n", t + 0 }
    ' "$MERGED_HOSTS" 2>/dev/null)
    merged_total="${1:-0}"
    merged_bytes="$(_num "$(wc -c < "$MERGED_HOSTS" 2>/dev/null | tr -d ' ')")"
    merged_nonzero="$(_num "$(tr -d '\000' < "$MERGED_HOSTS" 2>/dev/null | wc -c | tr -d ' ')")"

    _ctx="$(ls -Z "$MERGED_HOSTS" 2>/dev/null)"
    case "$_ctx" in
      *system_file*) merged_ctx_ok=1 ;;
      *) merged_ctx_ok=0 ;;
    esac
  else
    merged_total=0
    merged_bytes=0
    merged_nonzero=0
    merged_ctx_ok=0
  fi

  # ---- 4. 共存信息 ----
  other_mod="$(detect_other_hosts_module 2>/dev/null)"
  [ -z "$other_mod" ] && other_mod=""
  if [ -n "$other_mod" ]; then
    other_src="$(find_other_source "$other_mod" 2>/dev/null)"
    [ -z "$other_src" ] && other_src=""
    other_rules=0
    if [ -n "$other_src" ]; then
      other_rules="$(_num "$(grep -cvE '^[[:space:]]*(#|$)' "$other_src" 2>/dev/null | tr -d ' ')")"
    fi
    _co_min="$(_num "$(conf_get COEXIST_MIN_RULES 1000)")"
    if [ "$other_rules" -ge "$_co_min" ] 2>/dev/null && [ "$_co_min" -gt 0 ]; then
      other_effective=1
    else
      other_effective=0
    fi
  else
    other_effective=0
    other_src=""
    other_rules=0
  fi

  # ---- 5. 中继状态（必须读运行中进程的真实参数，不能只信配置文件）----
  relay_pid="$(relay_probe_pid 2>/dev/null)"
  if [ -z "$relay_pid" ]; then
    # PID 文件失效时才扫全表（可能有好几个孤儿实例，需要都找出来）
    relay_pid="$(relay_pids | head -n 1)"
  fi
  if [ -n "$relay_pid" ]; then
    relay_state="running"
    _cmd="$(relay_cmdline "$relay_pid")"
    case "$_cmd" in
      *"-pinned $RELAY_PINNED_IPS"*) relay_live_mode="pinned" ;;
      *-pinned*) relay_live_mode="stale" ;;
      *) relay_live_mode="unbound" ;;
    esac
  else
    relay_state="stopped"
    relay_pid=""
    relay_live_mode="none"
  fi

  # 监听判断：直接读 /proc/net/tcp{,6} 找 LISTEN 状态，比 netstat 快且不依赖工具
  relay_listen=0
  _hexport="$(printf '%04X' 443)"
  if awk -v hp=":$_hexport" \
      '$4 == "0A" && $2 ~ hp "$" { f = 1; exit } END { exit !f }' \
      /proc/net/tcp /proc/net/tcp6 2>/dev/null; then
    relay_listen=1
  fi

  # ---- 6. 各清单条数（一次 awk 读全部文件）----
  allow_n=0; domain_n=0; pinned_n=0; deny_n=0; cand_n=0; pinned_domains=0; pinned_ips=0
  _files=""
  for _f in "$RELAY_ALLOWLIST" "$RELAY_DOMAINS" "$RELAY_PINNED_IPS" "$RELAY_DENY_IPS" "$RELAY_CANDIDATES"; do
    [ -f "$_f" ] && _files="$_files $_f"
  done
  if [ -n "$_files" ]; then
    set -- $(awk -v A="$RELAY_ALLOWLIST" -v D="$RELAY_DOMAINS" -v P="$RELAY_PINNED_IPS" \
                 -v Y="$RELAY_DENY_IPS" -v C="$RELAY_CANDIDATES" '
      FNR == 1 { cnt[FILENAME] = 0 }
      /^[[:space:]]*(#|$)/ { next }
      {
        cnt[FILENAME]++
        if (FILENAME == P) { dom[$1] = 1; addr += NF - 1 }
      }
      END {
        pd = 0; for (k in dom) pd++
        printf "%d %d %d %d %d %d %d\n", cnt[A] + 0, cnt[D] + 0, cnt[P] + 0, cnt[Y] + 0, cnt[C] + 0, pd, addr + 0
      }
    ' $_files 2>/dev/null)
    allow_n="${1:-0}"; domain_n="${2:-0}"; pinned_n="${3:-0}"
    deny_n="${4:-0}"; cand_n="${5:-0}"; pinned_domains="${6:-0}"
    pinned_ips="${7:-0}"
  fi

  # ---- 7. 配置：一次取三个键 ----
  _conf3 HOSTS_OPTIMIZE 0 UPDATE_ENABLE 1 UPDATE_INTERVAL_HOURS 2
  opt_on="$(_num "$CF1")"
  upd_enable="$(_num "$CF2")"
  upd_hours="$(_num "$CF3")"

  # ---- 8. 优选信息 ----
  opt_last="从未"
  [ -f "$OPTIMIZE_STAMP" ] && opt_last="$(_read_one "$OPTIMIZE_STAMP")"
  [ -z "$opt_last" ] && opt_last="从未"
  opt_result=""
  [ -f "$OPTIMIZE_RESULT" ] && opt_result="$(_read_one "$OPTIMIZE_RESULT")"

  # ---- 9. 更新信息 ----
  last_update="从未更新"
  [ -f "$STAMP_FILE" ] && last_update="$(_read_one "$STAMP_FILE")"
  [ -z "$last_update" ] && last_update="从未更新"

  last_source="-"
  [ -f "$SOURCE_FILE" ] && last_source="$(_read_one "$SOURCE_FILE")"
  [ -z "$last_source" ] && last_source="-"

  upd_ago="$(hours_since_update 2>/dev/null)"
  [ -z "$upd_ago" ] && upd_ago=-1

  # ---- 10. 版本 ----
  mod_version=""
  [ -f "$MODDIR/module.prop" ] && mod_version="$(_read_one_ver "$MODDIR/module.prop")"

  # ---- 11. 后台任务（换源 / 开关优选后触发的下载与实测）----
  # 状态文件首行形如 "running 选源后更新与优选"。
  # 只认「running 且进程真的还活着」，避免进程被杀后页面永远转圈。
  job_word=""
  job_text=""
  if [ -f "$JOB_STATE" ]; then
    _js=""
    { read -r _js < "$JOB_STATE"; } 2>/dev/null
    case "$_js" in
      "running "*) job_word="running"; job_text="${_js#running }" ;;
      "done "*)    job_word="done";    job_text="${_js#done }" ;;
      "failed "*)  job_word="failed";  job_text="${_js#failed }" ;;
    esac
  fi
  job_on=0
  if [ "$job_word" = "running" ] && job_running; then job_on=1; fi
  [ "$job_on" = "0" ] && [ "$job_word" = "running" ] && job_word="stale"
}

# module.prop 里 version 不在首行，单独按 key 取
_read_one_ver() {
  [ -f "$1" ] || return 1
  grep -m1 '^version=' "$1" 2>/dev/null | cut -d= -f2-
}

emit_status_body() {
  cat <<EOF
  "version": "$(_esc "$mod_version")",
  "mount": {
    "state": "$mount_state",
    "text": "$(_esc "$mount_text")",
    "source": "$(_esc "$effective_src")"
  },
  "effective": {
    "rules": $(_num "$eff_total"),
    "relay": $(_num "$eff_relay"),
    "bytes": $(_num "$eff_bytes"),
    "nonzero": $(_num "$eff_nonzero")
  },
  "merged": {
    "rules": $(_num "$merged_total"),
    "bytes": $(_num "$merged_bytes"),
    "nonzero": $(_num "$merged_nonzero"),
    "ctxOk": $(_num "$merged_ctx_ok"),
    "foreignBind": $(_num "$foreign_bind")
  },
  "coexist": {
    "module": "$(_esc "$other_mod")",
    "effective": $(_num "$other_effective"),
    "source": "$(_esc "$other_src")",
    "rules": $(_num "$other_rules")
  },
  "relay": {
    "state": "$relay_state",
    "pid": "$(_esc "$relay_pid")",
    "liveMode": "$relay_live_mode",
    "listening": $(_num "$relay_listen"),
    "allowlist": $(_num "$allow_n"),
    "domains": $(_num "$domain_n"),
    "pinned": $(_num "$pinned_n"),
    "pinnedDomains": $(_num "$pinned_domains"),
    "pinnedIps": $(_num "$pinned_ips"),
    "deny": $(_num "$deny_n")
  },
  "optimize": {
    "enabled": $(_num "$opt_on"),
    "last": "$(_esc "$opt_last")",
    "result": "$(_esc "$opt_result")",
    "candidates": $(_num "$cand_n")
  },
  "update": {
    "last": "$(_esc "$last_update")",
    "source": "$(_esc "$last_source")",
    "enabled": $(_num "$upd_enable"),
    "intervalHours": $(_num "$upd_hours"),
    "hoursAgo": $(_nums "$upd_ago")
  },
  "job": {
    "running": $(_num "$job_on"),
    "state": "$(_esc "$job_word")",
    "label": "$(_esc "$job_text")"
  }
EOF
}

# ============================================================
#  源列表采集（只读，不做 enforce —— 那是写操作，不该在加载时做）
# ============================================================
collect_sources() {
  migrate_legacy_sources >/dev/null 2>&1

  _conf3 HOSTS_OPTIMIZE 0 ACTIVE_SOURCE "" SELECTED_SOURCES ""
  _opt="$(_num "$CF1")"
  _active="$CF2"
  _sel_raw="$CF3"

  # 当前生效的源：与 selected_sources 的语义保持一致，但不做写回
  if [ "$_opt" = "1" ]; then
    _sel_raw="$_sel_raw"
  else
    _sel_raw="$_active"
  fi

  _sel_all=""
  for _id in $_sel_raw; do
    source_exists "$_id" || continue
    case " $_sel_all " in *" $_id "*) continue ;; esac
    _sel_all="$_sel_all $_id"
  done
  _sel_all="$(echo "$_sel_all" | sed 's/^ *//; s/ *$//')"

  _sel_json=""
  for _id in $_sel_all; do
    [ -n "$_sel_json" ] && _sel_json="$_sel_json,"
    _sel_json="$_sel_json\"$(_esc "$_id")\""
  done

  _items=""
  for _id in $(source_ids 2>/dev/null); do
    _name="$(source_name "$_id")"
    _kind="$(source_kind "$_id")"
    _urls="$(source_urls "$_id")"
    _rec="$(_num "$(source_records "$_id")")"
    _on=0
    case " $_sel_all " in *" $_id "*) _on=1 ;; esac
    [ -n "$_items" ] && _items="$_items,"
    _items="$_items{\"id\":\"$(_esc "$_id")\",\"name\":\"$(_esc "$_name")\",\"kind\":\"$(_esc "$_kind")\",\"records\":$_rec,\"selected\":$_on,\"urls\":\"$(_esc "$_urls")\"}"
  done
}

emit_sources_body() {
  cat <<EOF
  "optimize": $(_num "$_opt"),
  "active": "$(_esc "$_active")",
  "selected": [$_sel_json],
  "list": [$_items]
EOF
}

# ============================================================
#  健康面板采集（3 秒轮询，必须全走只读 + 内建命令）
#  内容：域名 -> 绑定 IP / 回环分组 / 连通探测缓存；中继监听地址明细；
#        挂载链路（merged_hosts、外来 bind、SELinux、心跳）。
#  连通探测是重活（几十个 curl），不在轮询里跑 —— 这里只读
#  state/health_probe.txt 缓存；缓存过期由前端触发 webroot/probe.sh。
# ============================================================
collect_health() {
  # ---- 各域名绑定与分组：一次 awk 同时吃两张表 ----
  # 绑定表：域名 -> 上游 IP（行首为主地址，行内其余是兜底地址）
  # 分组表：域名 -> 127.0.0.x（它决定 hosts 写哪个回环地址）
  # 探测缓存：域名 -> 状态/耗时（可能缺，缓存还没生成时按「未测」处理）
  _h_bindings=""
  [ -f "$RELAY_PINNED_IPS" ] && _h_bindings="$RELAY_PINNED_IPS"
  _h_vhost=""
  [ -f "$RELAY_VHOST" ] && _h_vhost="$RELAY_VHOST"
  _h_probe=""
  [ -f "$HEALTH_PROBE" ] && _h_probe="$HEALTH_PROBE"

  if [ -n "$_h_bindings" ] && [ -s "$_h_bindings" ]; then
    _h_rows=$(awk -v P="$_h_bindings" -v V="$_h_vhost" -v PBE="$_h_probe" '
      FILENAME == P && /^[[:space:]]*(#|$)/ { next }
      FILENAME == P && NF >= 2 && $2 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {
        ips = $2
        for (i = 3; i <= NF; i++) ips = ips "," $i
        bind[$1] = ips
        order[++m] = $1
        next
      }
      FILENAME == V && /^[[:space:]]*(#|$)/ { next }
      FILENAME == V {
        for (i = 2; i <= NF; i++) vh[$i] = $1
        next
      }
      FILENAME == PBE && /^[[:space:]]*(ts|total|ok)=/ { next }
      FILENAME == PBE && split($0, a, "|") >= 3 { probed[a[1]] = 1; pr[a[1]] = a[3]; pms[a[1]] = a[4] }
      END {
        for (j = 1; j <= m; j++) {
          d = order[j]
          gsub(/["\\]/, "", d)
          printf "%s|%s|%s|%d|%d|%d\n", d, bind[d], vh[d], probed[d] + 0, pr[d] + 0, pms[d] + 0
        }
      }
    ' "$_h_bindings" $_h_vhost $_h_probe 2>/dev/null)
  fi

  # 探测缓存头部（时间 / 总数 / 成功数）。等号分隔，read 拆键值。
  _h_ts=""; _h_total=""; _h_ok=""
  if [ -f "$HEALTH_PROBE" ]; then
    while IFS='=' read -r _hk _hv; do
      case "$_hk" in
        ts)    _h_ts="$_hv" ;;
        total) _h_total="$_hv" ;;
        ok)    _h_ok="$_hv"; break ;;
      esac
    done < "$HEALTH_PROBE"
  fi

  # 探测是否在跑 / 缓存年龄（秒）。老于 300 秒视为过期，前端会重新触发。
  _h_probe_running=0
  if [ -f "$HEALTH_PROBE_STATE" ]; then
    _h_ppid=""
    { read -r _h_ppid < "$HEALTH_PROBE_STATE"; } 2>/dev/null
    case "$_h_ppid" in
      ''|*[!0-9]*) : ;;
      *) [ -d "/proc/$_h_ppid" ] && _h_probe_running=1 ;;
    esac
  fi
  _h_age=-1
  if [ -f "$HEALTH_PROBE" ]; then
    _h_mt="$(stat -c '%Y' "$HEALTH_PROBE" 2>/dev/null | tr -d ' ')"
    _h_now="$(date +%s 2>/dev/null | tr -d ' ')"
    case "$_h_mt" in ''|*[!0-9]*) : ;;
      *) case "$_h_now" in ''|*[!0-9]*) : ;;
           *) _h_age=$((_h_now - _h_mt)) ;;
         esac ;;
    esac
    case "$_h_age" in ''|*[!0-9]*) _h_age=-1 ;; esac
  fi

  # ---- 中继监听地址明细：一次 awk 取全部 LISTEN 项 ----
  _h_listens="$(relay_listen_addrs 443 2>/dev/null | sort | tr '\n' ' ')"
  _h_vhost_want="$(relay_vhost_addrs 2>/dev/null | sort | tr '\n' ' ')"
  # 期望但未监听的地址数（十六进制比较，逻辑同 relay_vhost_missing）
  _h_miss=0
  for _h_a in $(relay_vhost_addrs 2>/dev/null | awk -F. '{ printf "%02X%02X%02X%02X\n", $4, $3, $2, $1 }' 2>/dev/null); do
    case " $_h_listens " in
      *" ${_h_a} "*) : ;;
      *) _h_miss=$((_h_miss + 1)) ;;
    esac
  done

  # ---- 中继心跳 ----
  _h_hb=0
  if relay_heartbeat_fresh 45 2>/dev/null; then _h_hb=1; fi

  # ---- 挂载链路 ----
  _h_sys="$(detect_sys_hosts 2>/dev/null)"
  _h_mount_src="$(hosts_mount_source 2>/dev/null)"
  _h_our=0
  is_our_mount "$_h_sys" 2>/dev/null && _h_our=1
  _h_mounted=0
  is_hosts_mounted "$_h_sys" 2>/dev/null && _h_mounted=1
  _h_foreign=0
  awk -v t2="$MERGED_HOSTS" '$5 == t2 { f = 1 } END { exit !f }' /proc/self/mountinfo 2>/dev/null && _h_foreign=1
  _h_nul=0
  has_nul_bytes "$MERGED_HOSTS" 2>/dev/null && _h_nul=1
}

emit_health_body() {
  printf '    "probe": {"ts": "%s", "total": %s, "ok": %s, "age": %s, "running": %s},\n' \
    "$(_esc "$_h_ts")" "$(_num "$_h_total")" "$(_num "$_h_ok")" \
    "$(_nums "$_h_age")" "$(_num "$_h_probe_running")"
  printf '    "relayListen": ['
  _h_first=1
  for _h_a in $_h_listens; do
    [ "$_h_first" = "1" ] || printf ', '
    printf '"%s"' "$_h_a"
    _h_first=0
  done
  printf '],\n'
  printf '    "vhostWant": %d, "listenMiss": %d, "heartbeat": %d,\n' \
    "$(_num "$(printf '%s' "$_h_vhost_want" | wc -w | tr -d ' ')")" \
    "$(_num "$_h_miss")" "$(_num "$_h_hb")"
  printf '    "mount": {"our": %d, "mounted": %d, "foreign": %d, "nul": %d, "src": "%s", "merged": "%s"},\n' \
    "$(_num "$_h_our")" "$(_num "$_h_mounted")" "$(_num "$_h_foreign")" \
    "$(_num "$_h_nul")" "$(_esc "$_h_mount_src")" "$(_esc "$MERGED_HOSTS")"
  printf '    "rows": ['
  printf '%s\n' "$_h_rows" | awk -F'|' '
    $1 == "" { next }
    {
      gsub(/["\\]/, "", $1); gsub(/["\\]/, "", $2); gsub(/["\\]/, "", $3)
      if (NR > 1) printf ","
      printf "{\"d\":\"%s\",\"ip\":\"%s\",\"vh\":\"%s\",\"pb\":%d,\"st\":%d,\"ms\":%d}", $1, $2, $3, $4, $5, $6
    }
  ' 2>/dev/null
  printf ']\n'
}
