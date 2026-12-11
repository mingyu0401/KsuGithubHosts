#!/system/bin/sh
# ============================================================
#  GitHub Hosts 加速模块 - 公共函数库
#  实现方式：mount --bind 覆盖 /system/etc/hosts
#  不写系统分区、不动任何分区镜像、不修改 SELinux 状态
# ============================================================

MODID="github_hosts_boost"

# ---- 路径推导 ----
# 注意：$0 在被 source 时不可靠（可能指向 /system/bin/sh），
# 因此必须校验推导结果，不含 module.prop 时回退到规范安装路径。
if [ -z "$MODDIR" ]; then
  MODDIR="${0%/*}"
  [ "$MODDIR" = "$0" ] && MODDIR="."
fi

if [ ! -f "$MODDIR/module.prop" ]; then
  for _c in \
    "/data/adb/modules/$MODID" \
    "/data/adb/modules_update/$MODID" \
    "/data/adb/ksu/modules/$MODID" \
    "$(pwd)"
  do
    if [ -f "$_c/module.prop" ]; then
      MODDIR="$_c"
      break
    fi
  done
fi
export MODDIR

GH_DIR="$MODDIR"
CONF_FILE="$GH_DIR/conf/config.prop"
SOURCES_FILE="$GH_DIR/conf/sources.prop"
EXTRA_DOMAINS_FILE="$GH_DIR/conf/extra_domains.prop"  # 内置补充域名（源里一般没有）
FALLBACK_IPS_FILE="$GH_DIR/conf/fallback_ips.prop"    # 同域兜底地址池（主源 IP 被屏蔽时用）
HOSTS_DIR="$GH_DIR/hosts"
STATE_DIR="$GH_DIR/state"
LOG_DIR="$GH_DIR/logs"

# 旧版固定文件名（仅用于升级迁移，见 lib/sources.sh 的 migrate_legacy_sources）
GITHUB_HOSTS="$HOSTS_DIR/github_hosts.txt"      # 源一 ineo6/hosts 的旧文件名
GH520_HOSTS="$HOSTS_DIR/github520_hosts.txt"    # 源二 GitHub520 的旧文件名

RELAY_CANDIDATES="$HOSTS_DIR/relay_candidates.txt"    # 优选引擎输入（域名 IP）
RELAY_SEED_IPS="$HOSTS_DIR/relay_seed_ips.txt"  # 中继静态候选 IP（已废弃，仅保留文件）
RELAY_DENY_IPS="$HOSTS_DIR/relay_deny_ips.txt"  # 中继拒绝列表（永不作为上游）
RELAY_PINNED_IPS="$HOSTS_DIR/relay_pinned_ips.txt"  # 域名 -> IP 严格绑定（中继唯一上游来源）
RELAY_VHOST="$HOSTS_DIR/relay_vhost.txt"        # 回环地址分组（域名 -> 127.0.0.x）
CUSTOM_HOSTS="$HOSTS_DIR/custom_hosts.txt"      # 用户自定义附加规则
RELAY_DOMAINS="$HOSTS_DIR/relay_domains.txt"    # 中继模式域名清单
SYSTEM_BAK="$HOSTS_DIR/system_hosts.bak"        # 系统原始 hosts 备份

# ---- 合并 hosts 的存放位置（必须留在 /data/adb 之外）----
# KernelSU 的「卸载模块挂载」会在每个应用进程的私有 mount namespace 里
# 卸掉所有【源路径位于 /data/adb】的挂载，用来向应用隐藏模块文件。
# 我们的 hosts 正是用 mount --bind 覆盖 /system/etc/hosts，如果源文件在
# /data/adb 下，就会被一并卸掉：
#   · root shell / init / netd 里看得到（所以自检、curl 全部正常）
#   · 普通应用进程里看不到（hosts 退回系统原始的两行 localhost）
#   · 浏览器于是按 DNS 结果直连，在投毒网络下落到 Fastly 边缘，
#     报 "Fastly error: unknown domain: github.com"。
# 实测对照（同一份内容、同一挂载点，只换源路径）：
#   /data/adb/modules/.../merged_hosts  -> 应用里 hosts 只剩 localhost
#   /data/adb/ghb_hosts/merged_hosts    -> 同上（整个 /data/adb 都会被剥）
#   /data/misc/.../merged_hosts         -> 应用里规则完好
# 因此合并文件必须放在 /data/adb 之外。/data/misc 属设备加密区（DE），
# post-fs-data 阶段即可读写，且不会被开机清理。
_pick_merged_dir() {
  for _d in /data/misc/github_hosts_boost \
            /data/system/github_hosts_boost \
            /data/local/tmp/github_hosts_boost; do
    mkdir -p "$_d" 2>/dev/null || continue
    if ( : > "$_d/.wtest" ) 2>/dev/null; then
      rm -f "$_d/.wtest" 2>/dev/null
      echo "$_d"
      return 0
    fi
  done
  # 全部失败时退回模块目录（会被 KSU 剥掉，但至少能留下记录）
  echo "$HOSTS_DIR"
}
MERGED_DIR=""  # 由下方初始化
MERGED_HOSTS=""

STAMP_FILE="$STATE_DIR/last_update"
SOURCE_FILE="$STATE_DIR/last_source"
PID_FILE="$STATE_DIR/daemon.pid"
LOG_FILE="$LOG_DIR/update.log"
OPTIMIZE_STAMP="$STATE_DIR/last_optimize"
OPTIMIZE_RESULT="$STATE_DIR/optimize_result"

# 后台应用任务：WebUI 里的「换源」「开关优选」只做毫秒级的配置写入 + 快速重建，
# 耗时的下载与测速交给后台，避免 exec 同步阻塞把页面卡七八秒。
JOB_STATE="$STATE_DIR/job.state"   # 首行：running <label> / done / failed <label>
JOB_PID="$STATE_DIR/job.pid"
JOB_REQ="$STATE_DIR/job.req"       # 任务运行期间又有新变更时登记，结束后自动再跑一轮
# 中继启动时各输入文件的「指纹」（mtime:size）。中继不热加载绑定表/分组表，
# 文件变了就必须重启，否则 hosts 指向新地址、中继却还在用旧绑定。
RELAY_SIG="$STATE_DIR/relay.sig"

SYS_HOSTS="/system/etc/hosts"

mkdir -p "$HOSTS_DIR" "$STATE_DIR" "$LOG_DIR" 2>/dev/null

# 合并文件实际存放位置（详见上方说明：必须在 /data/adb 之外）
MERGED_DIR="$(_pick_merged_dir)"
MERGED_HOSTS="$MERGED_DIR/merged_hosts"
mkdir -p "$MERGED_DIR" 2>/dev/null
# 迁移：旧版本把合并文件放在模块目录，内容先搬过去，
# 免得换路径后第一次启动出现「挂载点还在、源文件却是空的」。
if [ "$MERGED_DIR" != "$HOSTS_DIR" ] && [ ! -s "$MERGED_HOSTS" ] && [ -s "$HOSTS_DIR/merged_hosts" ]; then
  cp -f "$HOSTS_DIR/merged_hosts" "$MERGED_HOSTS" 2>/dev/null
fi

# 中继管理函数（依赖上面的 conf_get / log / BB / CURL_BIN）
. "$GH_DIR/lib/relay.sh" 2>/dev/null

# 源注册表、源选择、绑定表生成
. "$GH_DIR/lib/sources.sh" 2>/dev/null

# 与其他 hosts 模块共存（依赖上面的变量与函数）
. "$GH_DIR/lib/coexist.sh" 2>/dev/null

# ---- 工具探测 ----
find_busybox() {
  for b in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox /system/bin/busybox; do
    [ -x "$b" ] && { echo "$b"; return 0; }
  done
  command -v busybox 2>/dev/null
}
BB="$(find_busybox)"

# 优先用系统 curl，其次 busybox wget
CURL_BIN=""
for c in /system/bin/curl /system/xbin/curl; do
  [ -x "$c" ] && { CURL_BIN="$c"; break; }
done
[ -z "$CURL_BIN" ] && command -v curl >/dev/null 2>&1 && CURL_BIN="$(command -v curl)"

# ---- 日志 ----
log() {
  _ts="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
  echo "[$_ts] $*" >> "$LOG_FILE" 2>/dev/null
  [ -n "$GH_VERBOSE" ] && echo "[$_ts] $*"
}

log_rotate() {
  [ -f "$LOG_FILE" ] || return 0
  _max="$(conf_get LOG_MAX_BYTES 524288)"
  _sz="$(wc -c < "$LOG_FILE" 2>/dev/null | tr -d ' ')"
  [ -z "$_sz" ] && return 0
  if [ "$_sz" -gt "$_max" ] 2>/dev/null; then
    mv -f "$LOG_FILE" "$LOG_FILE.old" 2>/dev/null
  fi
}

# ============================================================
#  后台应用任务
#
#  ksu.exec 是同步阻塞的（管理器新建 root shell、等命令结束再回调），
#  所以 WebUI 里凡是「下载 + 测速 + 重启中继 + 重挂」这种秒级动作，
#  都必须放到后台去做，页面只能等毫秒级的配置写入与快速重建。
#  进度用 state/job.state 首行表达，前端轮询 snapshot.sh 读取。
# ============================================================
_job_pid() {
  _jp=""
  { read -r _jp < "$JOB_PID"; } 2>/dev/null
  printf '%s' "$_jp" | tr -d ' '
}

# 后台任务是否仍在跑。除了 PID 存活，还要防「刚 spawn 还没写出 PID」的竞态。
job_running() {
  _jr_pid="$(_job_pid)"
  case "$_jr_pid" in
    ''|*[!0-9]*) _jr_pid="" ;;
  esac
  if [ -n "$_jr_pid" ] && kill -0 "$_jr_pid" 2>/dev/null; then
    return 0
  fi
  if [ -f "$JOB_STATE" ]; then
    _jr_s=""
    { read -r _jr_s < "$JOB_STATE"; } 2>/dev/null
    case "$_jr_s" in
      running*)
        _jr_now="$(date +%s 2>/dev/null)"
        _jr_mt="$(stat -c %Y "$JOB_STATE" 2>/dev/null)"
        case "$_jr_now" in ''|*[!0-9]*) _jr_now=0 ;; esac
        case "$_jr_mt" in ''|*[!0-9]*) _jr_mt=0 ;; esac
        _jr_age=$((_jr_now - _jr_mt))
        [ "$_jr_age" -ge 0 ] && [ "$_jr_age" -le 10 ] && return 0
        ;;
    esac
  fi
  return 1
}

job_label() {
  _jl=""
  { read -r _jl < "$JOB_STATE"; } 2>/dev/null
  case "$_jl" in
    "running "*) printf '%s' "${_jl#running }" ;;
    *) printf '%s' "" ;;
  esac
}

job_set() {
  printf '%s\n' "$1" > "$JOB_STATE" 2>/dev/null
  chown 0:0 "$JOB_STATE" 2>/dev/null
  chmod 0644 "$JOB_STATE" 2>/dev/null
}

# 提交一个后台应用任务。
# 返回 0 = 已启动；2 = 已有任务在运行（不是错误）；1 = 启动失败。
spawn_apply_bg() {
  _sp_label="$1"
  [ -n "$_sp_label" ] || _sp_label="应用新配置"
  if job_running; then
    log "已有后台任务在运行（$(_job_pid)），忽略本次触发：$_sp_label"
    return 2
  fi
  job_set "running $_sp_label"
  rm -f "$JOB_PID" "$JOB_REQ" 2>/dev/null
  # setsid：脱离当前会话，exec 的 shell 退出不会把任务带走。
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$GH_DIR/lib/apply_bg.sh" "$_sp_label" >/dev/null 2>&1 </dev/null &
  else
    nohup sh "$GH_DIR/lib/apply_bg.sh" "$_sp_label" >/dev/null 2>&1 </dev/null &
  fi
  log "已提交后台任务：$_sp_label"
  return 0
}

# 提交后台任务；已有任务在跑时不阻塞调用方，只登记「结束后再跑一轮」。
# WebUI 的换源/开关优选必须走这个 —— 同步等一轮重建会让页面冻结一秒以上。
queue_apply_bg() {
  _qa_label="$1"
  spawn_apply_bg "$_qa_label"
  _qa_rc=$?
  if [ "$_qa_rc" = "2" ]; then
    printf '%s\n' "$_qa_label" > "$JOB_REQ" 2>/dev/null
    chown 0:0 "$JOB_REQ" 2>/dev/null
    chmod 0644 "$JOB_REQ" 2>/dev/null
    log "已有后台任务在运行，登记重跑：$_qa_label"
  fi
  return "$_qa_rc"
}

# 源选择缓存代次：conf_set 每写一次就自增，selected_sources 据此失效重算。
# 换源/重建一次会反复问「当前选中哪些源」，每次都 grep 配置 + 逐个校验 ID
# 要十几个进程，缓存后只剩第一次的开销。
SEL_GEN=0

# ---- 配置读取 ----
# 只起一个 awk：原来是 grep + tail + sed 三个进程，
# 一次「换源」要读几十个键，光这一项就是几百毫秒。
# 取值语义与旧版一致：同名键取最后一个，去首尾空白，去包裹引号。
conf_get() {
  _key="$1"
  _def="$2"
  [ -f "$CONF_FILE" ] || { printf '%s\n' "$_def"; return 0; }
  _val="$(awk -v k="$_key" '
    {
      key = $0
      sub(/=.*$/, "", key)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
      if (key != k) next
      v = $0
      sub(/^[^=]*=/, "", v)
    }
    END {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
      sub(/^["\047]/, "", v); sub(/["\047]$/, "", v)
      print v
    }
  ' "$CONF_FILE" 2>/dev/null)"
  [ -z "$_val" ] && _val="$_def"
  printf '%s\n' "$_val"
}

# ---- 配置写入 ----
# 键已存在则原地替换，否则追加到文件末尾。
# 注意：值里不能含 | （sed 分隔符）；源 ID 与开关值都满足这个约束。
conf_set() {
  _k="$1"
  _v="$2"
  [ -f "$CONF_FILE" ] || : > "$CONF_FILE" 2>/dev/null
  if grep -qE "^[[:space:]]*${_k}=" "$CONF_FILE" 2>/dev/null; then
    sed -i "s|^[[:space:]]*${_k}=.*|${_k}=${_v}|" "$CONF_FILE" 2>/dev/null
  else
    printf '%s=%s\n' "$_k" "$_v" >> "$CONF_FILE" 2>/dev/null
  fi
  chown 0:0 "$CONF_FILE" 2>/dev/null
  chmod 0644 "$CONF_FILE" 2>/dev/null
  # 配置变了，源选择缓存必须失效
  SEL_GEN=$((SEL_GEN + 1))
  [ "$(conf_get "$_k" "$_v")" = "$_v" ]
}

# ---- 系统 hosts 路径探测 ----
detect_sys_hosts() {
  if [ -f "$SYS_HOSTS" ]; then
    echo "$SYS_HOSTS"
    return 0
  fi
  for f in /system_ext/etc/hosts /vendor/etc/hosts /product/etc/hosts; do
    [ -f "$f" ] && { echo "$f"; return 0; }
  done
  echo "$SYS_HOSTS"
}

# ---- 当前 /system/etc/hosts 是否被 bind 挂载 ----
# /proc/mounts 格式：设备 挂载点 文件系统 选项...
# 注意：实测会出现多层 bind 叠加在同一路径，这里只判断「有无」，
# 彻底卸载由调用方循环处理。
is_hosts_mounted() {
  _target="$1"
  awk -v t="$_target" '$2 == t { found=1 } END { exit(found ? 0 : 1) }' /proc/mounts 2>/dev/null
}

# ---- 文件是否含 NUL 字节（写入损坏的典型特征）----
# 实测：回环写入会把文件变成「大小正常但内容全为 \0」，
# 这种文件挂载后 netd 读不到任何规则，必须在挂载前拦截。
has_nul_bytes() {
  _f="$1"
  [ -f "$_f" ] || return 1
  _total="$(wc -c < "$_f" 2>/dev/null | tr -d ' ')"
  _nonzero="$(tr -d '\000' < "$_f" 2>/dev/null | wc -c | tr -d ' ')"
  [ -z "$_total" ] && _total=0
  [ -z "$_nonzero" ] && _nonzero=0
  [ "$_total" -gt 0 ] && [ "$_nonzero" -lt "$_total" ]
}

# 挂载源是否是本模块：用 设备号:inode 比对（bind 挂载后两者相同）
is_our_mount() {
  _target="$1"
  [ -f "$_target" ] || return 1
  [ -f "$MERGED_HOSTS" ] || return 1
  _a="$(stat -c '%d:%i' "$_target" 2>/dev/null)"
  _b="$(stat -c '%d:%i' "$MERGED_HOSTS" 2>/dev/null)"
  [ -n "$_a" ] && [ -n "$_b" ] && [ "$_a" = "$_b" ]
}

# ---- 备份系统原始 hosts ----
backup_system_hosts() {
  [ -f "$SYSTEM_BAK" ] && return 0
  _t="$(detect_sys_hosts)"
  if is_hosts_mounted "$_t"; then
    log "备份跳过：$_t 当前已被其他模块挂载"
    return 1
  fi
  if [ -f "$_t" ]; then
    cp -f "$_t" "$SYSTEM_BAK" 2>/dev/null && log "已备份系统原始 hosts -> $SYSTEM_BAK"
  fi
}

# ---- 内置补充域名 ----
# 输出「域名 IP」映射，一行一条。源列表普遍不收这些域名（例如 2025 年
# GitHub 把 Release 产物迁到 release-assets.githubusercontent.com），
# 缺了它们浏览器会绕过 hosts 直接解析，在投毒网络下会连到 Fastly 边缘
# 并返回「unknown domain」。
extra_domain_lines() {
  [ -f "$EXTRA_DOMAINS_FILE" ] || return 0
  grep -vE '^[[:space:]]*(#|$)' "$EXTRA_DOMAINS_FILE" 2>/dev/null |
    awk -F'|' '
      {
        d = $1
        gsub(/[[:space:]]/, "", d)
        if (d == "") next
        n = split($2, ips, " ")
        for (i = 1; i <= n; i++) {
          if (ips[i] ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) print d, ips[i]
        }
      }
    '
}

# 把补充域名追加到一张「域名 IP」表里，已被源覆盖的域名整条跳过
# （源给了 IP 就以源为准，默认模式的严格绑定语义不变）。
# 用法：append_extra_mappings <已有映射表> > <输出>
append_extra_mappings() {
  _ae_tgt="$1"
  [ -f "$_ae_tgt" ] || return 0
  extra_domain_lines > "$STATE_DIR/.extra_map" 2>/dev/null || return 0
  [ -s "$STATE_DIR/.extra_map" ] || { rm -f "$STATE_DIR/.extra_map" 2>/dev/null; return 0; }
  awk '
    NR == FNR { have[$1] = 1; next }
    ($1 in have) { next }
    { print $1, $2; have[$1] = 1 }
  ' "$_ae_tgt" "$STATE_DIR/.extra_map" 2>/dev/null
  rm -f "$STATE_DIR/.extra_map" 2>/dev/null
}

# ---- 构造合并后的 hosts ----
# 中继模式：域名指向 127.0.0.1，真实 IP 由绑定表提供（见 lib/sources.sh）。
# 直连模式（RELAY_ENABLE=0）：直接写「IP 域名」，不经过中继。
build_merged() {
  _out="$MERGED_HOSTS"
  _tmp="$_out.tmp"
  _relay_on=0
  [ "$(conf_get RELAY_ENABLE 1)" = "1" ] && [ -f "$RELAY_DOMAINS" ] && _relay_on=1

  # 中继模式下的域名清单（每行一个域名）
  _rd=""
  if [ "$_relay_on" = "1" ]; then
    _rd="$(grep -vE '^[[:space:]]*(#|$)' "$RELAY_DOMAINS" 2>/dev/null | awk '{print $NF}' | sed 's/[[:space:]]*$//' | sort -u)"
  fi

  {
    echo "# ================================================"
    echo "#  由模块 $MODID 生成，请勿直接编辑"
    echo "#  覆盖方式：mount --bind（不修改系统分区）"
    echo "#  生成时间：$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
    echo "#  模式：$([ "$_relay_on" = "1" ] && echo "中继（域名 -> 本地回环地址）" || echo "直连（域名 -> 真实 IP）")"
    echo "#  来源：$(selected_sources 2>/dev/null | tr '\n' ' ')"
    echo "# ================================================"
    echo ""
    echo "# ---- 系统原始 hosts ----"
    if [ -f "$SYSTEM_BAK" ]; then
      cat "$SYSTEM_BAK"
    else
      echo "127.0.0.1       localhost"
      echo "::1             ip6-localhost"
    fi
    echo ""

    if [ -n "$_rd" ]; then
      echo "# ---- 中继模式域名（指向本地回环地址，真实 IP 由绑定表提供）----"
      # 回环地址分组（关键）：上游 IP 相同的域名共用一个 127.0.0.x，
      # 上游 IP 不同的域名分配不同地址。
      #
      # 为什么必须分开：浏览器把「解析到同一个 IP 的不同域名」视为同一台
      # 服务器，证书 SAN 重叠时会复用已有的 HTTP/2 连接（连接合并）。
      # 实测 Fastly 边缘对任何 SNI 都返回 CN=*.github.io 的证书，SAN 里
      # 连 github.com 都有 —— 于是 github.com 的请求可能被发到 github.io
      # 的连接上，走到 Fastly 却报「Fastly error: unknown domain: github.com」。
      # 每个上游 IP 组用不同回环地址，从根上让浏览器没有可复用的连接。
      printf '%s\n' "$_rd" > "$STATE_DIR/.relay_hosts_tmp" 2>/dev/null
      if [ -f "$RELAY_VHOST" ]; then
        awk '
          NR == FNR {
            if ($1 ~ /^#/) next
            for (i = 2; i <= NF; i++) vmap[$i] = $1
            next
          }
          NF { printf "%s\t%s\n", (($1 in vmap) ? vmap[$1] : "127.0.0.1"), $1 }
        ' "$RELAY_VHOST" "$STATE_DIR/.relay_hosts_tmp" 2>/dev/null
      else
        awk 'NF { printf "127.0.0.1\t%s\n", $1 }' "$STATE_DIR/.relay_hosts_tmp" 2>/dev/null
      fi
      rm -f "$STATE_DIR/.relay_hosts_tmp" 2>/dev/null
      echo ""
    else
      echo "# ---- 直连模式规则（源 hosts 原样映射）----"
      # 补充域名同样写入；源已覆盖的域名不重复写 —— 同一域名写成两个地址
      # 会让浏览器在两者间轮询，选中不服务该域名的那个就报 unknown domain。
      _dm="$STATE_DIR/.direct_map"
      emit_source_mappings > "$_dm" 2>/dev/null
      append_extra_mappings "$_dm" > "$_dm.extra" 2>/dev/null
      [ -s "$_dm.extra" ] && cat "$_dm.extra" >> "$_dm" 2>/dev/null
      awk '!/^[[:space:]]*(#|$)/ && !seen[$1]++ { print $2, $1 }' "$_dm" 2>/dev/null
      rm -f "$_dm" "$_dm.extra" 2>/dev/null
      echo ""
    fi

    # 自定义规则
    # 中继模式下必须剔除与中继域名同名的记录：同一域名若同时有 127.0.0.1
    # 和真实 IP 两个地址，浏览器会在两者间轮询，选中真实 IP 时就可能连到
    # 不服务该域名的节点（实测复现「Fastly error: unknown domain」）。
    if [ "$(conf_get CUSTOM_HOSTS_ENABLE 1)" = "1" ] && [ -f "$CUSTOM_HOSTS" ]; then
      _custom=""
      if [ -n "$_rd" ]; then
        echo "$_rd" > "$STATE_DIR/.relay_names"
        _custom="$(awk '
          NR == FNR { relay[$1] = 1; next }
          /^[[:space:]]*(#|$)/ { print; next }
          { keep = 1; for (i = 2; i <= NF; i++) if ($i in relay) keep = 0; if (keep) print }
        ' "$STATE_DIR/.relay_names" "$CUSTOM_HOSTS" 2>/dev/null)"
        rm -f "$STATE_DIR/.relay_names"
      else
        _custom="$(grep -vE '^[[:space:]]*(#|$)' "$CUSTOM_HOSTS" 2>/dev/null)"
      fi
      if [ -n "$_custom" ]; then
        echo "# ---- 自定义规则 ----"
        echo "$_custom"
        echo ""
      fi
    fi
  } > "$_tmp" 2>/dev/null

  [ -s "$_tmp" ] || { rm -f "$_tmp"; log "合并失败：临时文件为空"; return 1; }

  # 关键：写入前必须解除该路径上的外来 bind。
  # 实测：去广告模块会把它自己的 hosts bind 到 merged_hosts 上，
  # 此时「原地写入」会直接写坏对方的规则文件（实测 17297 条 → 35 条）。
  # 清理失败必须中止，绝不能带着别人的挂载去写。
  clear_foreign_bind_on_merged "$_out" || { rm -f "$_tmp"; return 1; }

  # 写入前记录 inode，写入后比对 —— 若期间路径又被外来挂载覆盖，
  # stat 会返回对方的 inode，据此可第一时间发现并告警。
  _pre_id="$(stat -c '%d:%i' "$_out" 2>/dev/null)"

  # 关键：必须原地写入（保持 inode 不变）。
  # 若用 mv 替换文件，已有 bind 挂载仍指向旧 inode，新内容不会生效。
  if [ -f "$_out" ]; then
    cat "$_tmp" > "$_out" 2>/dev/null || { rm -f "$_tmp"; log "合并失败：原地写入失败"; return 1; }
    rm -f "$_tmp" 2>/dev/null
  else
    mv -f "$_tmp" "$_out" 2>/dev/null || { cp -f "$_tmp" "$_out"; rm -f "$_tmp"; }
  fi

  # 写入后 inode 校验：路径若被外来挂载覆盖，说明内容写进了别人的文件
  _post_id="$(stat -c '%d:%i' "$_out" 2>/dev/null)"
  if [ -n "$_pre_id" ] && [ -n "$_post_id" ] && [ "$_pre_id" != "$_post_id" ]; then
    log "严重：$_out 的 inode 在写入期间变化（$_pre_id -> $_post_id），内容可能已写入其他模块的文件"
  fi

  # 权限与 SELinux 上下文必须与系统 hosts 一致，否则 netd 读不到内容。
  # 实测：上下文为 shell_data_file 时挂载成功但解析全部失败（返回 127.0.0.1）。
  chown 0:0 "$_out" 2>/dev/null
  chmod 0644 "$_out" 2>/dev/null
  if ! chcon u:object_r:system_file:s0 "$_out" 2>/dev/null; then
    log "警告：chcon 设置 system_file 失败"
  fi

  # 校验上下文确实生效，未生效则中止（避免挂载一个 netd 读不到的文件）
  # 注意：ls -Z 输出中上下文位置不固定，故用整行匹配而非取字段
  _ctx="$(ls -Z "$_out" 2>/dev/null)"
  case "$_ctx" in
    *system_file*) : ;;
    *)
      log "错误：SELinux 上下文非 system_file [$_ctx]，中止合并"
      return 1
      ;;
  esac

  # 写入后校验：含 NUL 说明写入过程损坏，绝不能挂载
  if has_nul_bytes "$_out"; then
    log "合并失败：$_out 含 NUL 字节（写入损坏），拒绝挂载"
    return 1
  fi

  log "已生成合并 hosts：$(grep -cvE '^[[:space:]]*(#|$)' "$_out" 2>/dev/null) 条有效记录"
  return 0
}

# ---- 挂载 ----
mount_hosts() {
  # 用法：mount_hosts [force]
  #   force = 强制重挂：换源、开关优选、更新完成后必须走这条路。
  #   合并文件是【原地写入】（刻意保持 inode，才能让已有 bind 立即看到新内容），
  #   所以单看 is_our_mount 永远判定「已挂好」而跳过重挂；重挂的意义在于
  #   让 netd / 浏览器侧重新读一次规则 —— 否则会出现「文件改了、解析没变」。
  _force=0
  [ "$1" = "force" ] && _force=1

  _t="$(detect_sys_hosts)"
  [ -f "$_t" ] || { log "挂载失败：未找到系统 hosts ($_t)"; return 1; }

  # ---- 选择合并策略：叠加 / 独占 ----
  # 关键：只有当其他 hosts 模块「确实已生效」时才走叠加模式。
  # 仅仅「装了」不算 —— 对方可能没启用、没挂载，或已被禁用，
  # 此时叠加会拿到一个空基底，白白丢掉系统原始 hosts。
  _mode="$(conf_get COEXIST_MODE auto)"
  _other=""
  _other_src=""
  if [ "$_mode" = "auto" ] || [ "$_mode" = "merge" ]; then
    _other="$(detect_other_hosts_module 2>/dev/null)"
    if [ -n "$_other" ]; then
      if other_module_effective "$_other"; then
        _mode="merge"
        log "检测到其他 hosts 模块 [$_other] 已生效，采用叠加模式"
      else
        log "检测到其他 hosts 模块 [$_other] 但尚未生效，改用独占模式"
        _other=""
        _mode="replace"
      fi
    else
      _mode="replace"
    fi
  fi

  if [ "$_mode" = "merge" ]; then
    # 基底取对方的「规则源文件」，绝不读「当前生效的 hosts」——
    # 后者会与本模块自己的 merged_hosts 形成回环，导致双方规则同时被清零。
    _other_src="$(find_other_source "$_other" 2>/dev/null)"
    if [ -z "$_other_src" ]; then
      log "叠加失败：找不到 [$_other] 的规则源文件，回退到独占模式"
      build_merged || return 1
    elif ! build_merged_overlay "$_other_src"; then
      log "叠加失败，回退到独占模式"
      build_merged || return 1
    fi
  else
    # 每次都要重新生成，不能因为文件已存在就沿用。
    # 域名清单、绑定表、回环地址分组都可能已经变了；沿用旧文件会出现
    # 「中继按分组监听 127.0.0.x，hosts 却仍写 127.0.0.1」这种不一致，
    # 新增的域名也不会出现在 hosts 里。
    # 重建会换 inode，下面的 is_our_mount 随即判为「不是本模块挂载」，
    # 自动走到重挂分支 —— 正是需要的效果。
    build_merged || return 1
  fi

  if [ "$(conf_get MOUNT_ENABLE 1)" != "1" ]; then
    log "MOUNT_ENABLE 不为 1，跳过挂载"
    return 0
  fi

  # 已经是本模块挂载时仍要校验合并文件健康度：
  # 实测出现过「挂载正常但文件内容被写成全零」的情况，
  # 此时跳过会让坏文件一直生效，必须先检测再决定是否跳过。
  if has_nul_bytes "$MERGED_HOSTS"; then
    log "检测到合并文件含 NUL 字节（写入损坏），强制重新生成"
    umount "$_t" 2>/dev/null
    umount -l "$_t" 2>/dev/null
    if [ "$_mode" = "merge" ] && [ -n "$_other_src" ]; then
      build_merged_overlay "$_other_src" || build_merged || return 1
    else
      build_merged || return 1
    fi
    chcon u:object_r:system_file:s0 "$MERGED_HOSTS" 2>/dev/null
  fi

  # 已经是本模块挂载且指向当前合并文件则跳过（force 时不跳过）。
  if [ "$_force" != "1" ] && is_our_mount "$_t"; then
    log "本模块已挂载，无需重复挂载"
    return 0
  fi

  # 强制重挂：先卸掉【自己的】旧 bind，再走下面的挂载流程。
  # 不先卸会进入「目标已被挂载」的接管分支，CONFLICT_TAKEOVER=0 时直接失败。
  if [ "$_force" = "1" ] && is_our_mount "$_t"; then
    _fg=0
    while [ "$_fg" -lt 5 ] && is_our_mount "$_t"; do
      _fg=$((_fg + 1))
      umount "$_t" 2>/dev/null || umount -l "$_t" 2>/dev/null || break
    done
  fi

  # 目标已被挂载（其他模块，或本模块的旧 inode 残留）
  # 残留挂载会导致后续 mount --bind 报 ENOENT，必须先彻底卸载。
  # 实测会出现多层 bind 叠加（对方先挂、我们再挂、对方又挂），
  # 单次 umount 只能卸掉最上面一层，因此循环卸载直到干净。
  if is_hosts_mounted "$_t"; then
    if [ "$(conf_get CONFLICT_TAKEOVER 1)" = "1" ]; then
      log "检测到 $_t 已被挂载（其他模块或旧 inode 残留），执行接管"
      _guard=0
      while [ "$_guard" -lt 10 ] && is_hosts_mounted "$_t"; do
        _guard=$((_guard + 1))
        umount "$_t" 2>/dev/null || umount -l "$_t" 2>/dev/null || break
        sleep 1
      done
      if is_hosts_mounted "$_t"; then
        log "警告：$_t 仍有残留挂载，继续尝试挂载"
      fi
    else
      log "检测到 $_t 已被挂载，CONFLICT_TAKEOVER=0，不接管"
      return 1
    fi
  fi

  chcon u:object_r:system_file:s0 "$MERGED_HOSTS" 2>/dev/null

  # 挂载前必须确认上下文正确，否则 netd 读不到（解析全部返回 127.0.0.1）
  _mctx="$(ls -Z "$MERGED_HOSTS" 2>/dev/null)"
  case "$_mctx" in
    *system_file*) : ;;
    *)
      log "错误：合并文件上下文非 system_file [$_mctx]，放弃挂载"
      return 1
      ;;
  esac

  # 挂载前最后一道闸：含 NUL 的文件挂上去等于 hosts 全空，绝不能放行
  if has_nul_bytes "$MERGED_HOSTS"; then
    log "错误：$MERGED_HOSTS 含 NUL 字节，放弃挂载（避免 hosts 变空）"
    return 1
  fi

  # 最多尝试 3 次：失败时强制卸载残留后重试
  _try=1
  while [ "$_try" -le 3 ]; do
    if mount --bind "$MERGED_HOSTS" "$_t" 2>/dev/null || mount -o bind "$MERGED_HOSTS" "$_t" 2>/dev/null; then
      if is_our_mount "$_t"; then
        log "挂载成功：$MERGED_HOSTS -> $_t（第 $_try 次尝试）"
        return 0
      fi
      log "mount 返回成功但 inode 校验未通过，清理后重试"
      umount "$_t" 2>/dev/null
      umount -l "$_t" 2>/dev/null
    else
      log "mount --bind 失败（第 $_try 次），清理残留挂载后重试"
      umount "$_t" 2>/dev/null
      umount -l "$_t" 2>/dev/null
    fi
    _try=$((_try + 1))
    sleep 1
  done

  log "挂载失败：3 次尝试均未成功"
  return 1
}

# ---- 卸载 ----
umount_hosts() {
  _t="$(detect_sys_hosts)"
  if is_hosts_mounted "$_t"; then
    umount "$_t" 2>/dev/null && { log "已卸载 $_t"; return 0; }
    umount -l "$_t" 2>/dev/null && { log "已懒卸载 $_t"; return 0; }
    log "卸载 $_t 失败"
    return 1
  fi
  return 0
}

# ---- 校验下载内容 ----
# 用法：validate_hosts <文件> [起始标记]
# 不同源的包裹标记不同（ineo6 用 "GitHub Host Start"，GitHub520 用
# "GitHub520 Host Start"），故标记可传入；自定义源没有标记时传 "-"
# 表示只校验「不是 HTML 页面」与「有效记录数达标」。
validate_hosts() {
  _f="$1"
  _marker="${2:-GitHub Host Start}"
  [ -s "$_f" ] || { echo "文件为空"; return 1; }
  if [ "$_marker" != "-" ]; then
    grep -q "$_marker" "$_f" 2>/dev/null || { echo "缺少 $_marker 标记"; return 1; }
    grep -q "Host End" "$_f" 2>/dev/null || { echo "缺少 Host End 标记"; return 1; }
    grep -qE '^[[:space:]]*[0-9]{1,3}(\.[0-9]{1,3}){3}[[:space:]]+github\.com' "$_f" 2>/dev/null || { echo "缺少 github.com 记录"; return 1; }
  fi
  # 拒绝 HTML 页面
  grep -qiE '<[[:space:]]*html|<!DOCTYPE' "$_f" 2>/dev/null && { echo "内容疑似 HTML 页面"; return 1; }
  _n="$(grep -cE '^[[:space:]]*[0-9]{1,3}(\.[0-9]{1,3}){3}[[:space:]]+' "$_f" 2>/dev/null | tr -d ' ')"
  [ -z "$_n" ] && _n=0
  _min="$(conf_get MIN_ENTRY_COUNT 20)"
  if [ "$_n" -lt "$_min" ] 2>/dev/null; then
    echo "有效记录数 $_n 少于下限 $_min"
    return 1
  fi
  echo ""
  return 0
}

# ---- 下载 ----
# 用法：download_url <url> <输出文件>
download_url() {
  _url="$1"
  _out="$2"
  _to="$(conf_get SOURCE_TIMEOUT 25)"

  if [ -n "$CURL_BIN" ]; then
    "$CURL_BIN" -fsSL --connect-timeout 10 --max-time "$_to" -o "$_out" "$_url" 2>/dev/null
    return $?
  fi
  if [ -n "$BB" ]; then
    "$BB" wget -q -T "$_to" -O "$_out" "$_url" 2>/dev/null
    return $?
  fi
  return 1
}

# ---- 状态记录 ----
mark_updated() {
  _src="$1"
  date '+%Y-%m-%d %H:%M:%S' > "$STAMP_FILE" 2>/dev/null
  echo "$_src" > "$SOURCE_FILE" 2>/dev/null
}

last_update_text() {
  [ -f "$STAMP_FILE" ] && cat "$STAMP_FILE" 2>/dev/null || echo "从未更新"
}

last_source_text() {
  [ -f "$SOURCE_FILE" ] && cat "$SOURCE_FILE" 2>/dev/null || echo "-"
}

# 距离上次更新是否超过 N 小时
# 用法：is_stale_hours <小时数>；0 表示不判定（永远不算过期）
is_stale_hours() {
  _hours="$1"
  [ -z "$_hours" ] && _hours=2
  [ "$_hours" = "0" ] && return 1
  [ -f "$STAMP_FILE" ] || return 0
  _last="$(date -d "$(cat "$STAMP_FILE" 2>/dev/null)" +%s 2>/dev/null)"
  [ -z "$_last" ] && return 0
  _now="$(date +%s 2>/dev/null)"
  [ -z "$_now" ] && return 1
  _diff=$(( (_now - _last) / 3600 ))
  [ "$_diff" -ge "$_hours" ] 2>/dev/null
}

# 距离上次更新过去了多少小时（用于 WebUI 展示）
hours_since_update() {
  [ -f "$STAMP_FILE" ] || { echo -1; return 0; }
  _last="$(date -d "$(cat "$STAMP_FILE" 2>/dev/null)" +%s 2>/dev/null)"
  [ -z "$_last" ] && { echo -1; return 0; }
  _now="$(date +%s 2>/dev/null)"
  [ -z "$_now" ] && { echo -1; return 0; }
  echo $(( (_now - _last) / 3600 ))
}
