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
HOSTS_DIR="$GH_DIR/hosts"
STATE_DIR="$GH_DIR/state"
LOG_DIR="$GH_DIR/logs"

GITHUB_HOSTS="$HOSTS_DIR/github_hosts.txt"      # 上游下载的原始规则（ineo6/hosts）
GH520_HOSTS="$HOSTS_DIR/github520_hosts.txt"    # 第二源：521xueweihan/GitHub520
RELAY_SEED_IPS="$HOSTS_DIR/relay_seed_ips.txt"  # 中继静态候选 IP（域名 IP 映射）
RELAY_DENY_IPS="$HOSTS_DIR/relay_deny_ips.txt"  # 中继拒绝列表（永不作为上游）
RELAY_PINNED_IPS="$HOSTS_DIR/relay_pinned_ips.txt"  # 非优选模式：域名 -> IP 严格绑定
CUSTOM_HOSTS="$HOSTS_DIR/custom_hosts.txt"      # 用户自定义附加规则
RELAY_DOMAINS="$HOSTS_DIR/relay_domains.txt"    # 中继模式域名清单
SYSTEM_BAK="$HOSTS_DIR/system_hosts.bak"        # 系统原始 hosts 备份
MERGED_HOSTS="$HOSTS_DIR/merged_hosts"          # 实际挂载用的合并文件

STAMP_FILE="$STATE_DIR/last_update"
SOURCE_FILE="$STATE_DIR/last_source"
PID_FILE="$STATE_DIR/daemon.pid"
LOG_FILE="$LOG_DIR/update.log"

SYS_HOSTS="/system/etc/hosts"

mkdir -p "$HOSTS_DIR" "$STATE_DIR" "$LOG_DIR" 2>/dev/null

# 中继管理函数（依赖上面的 conf_get / log / BB / CURL_BIN）
. "$GH_DIR/lib/relay.sh" 2>/dev/null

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

# ---- 配置读取 ----
conf_get() {
  _key="$1"
  _def="$2"
  _val=""
  if [ -f "$CONF_FILE" ]; then
    _val="$(grep -E "^[[:space:]]*${_key}=" "$CONF_FILE" 2>/dev/null | tail -n 1 | sed -E "s/^[[:space:]]*${_key}=[[:space:]]*//; s/[[:space:]]*$//; s/^[\"']//; s/[\"']$//")"
  fi
  [ -z "$_val" ] && _val="$_def"
  echo "$_val"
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

# ---- 构造合并后的 hosts ----
build_merged() {
  _out="$MERGED_HOSTS"
  _tmp="$_out.tmp"
  _relay_on=0
  [ "$(conf_get RELAY_ENABLE 1)" = "1" ] && [ -f "$RELAY_DOMAINS" ] && _relay_on=1

  # 中继模式下的域名清单（每行一个域名）
  _rd=""
  if [ "$_relay_on" = "1" ]; then
    _rd="$(grep -vE '^[[:space:]]*(#|$)' "$RELAY_DOMAINS" 2>/dev/null | awk '{print $NF}')"
  fi

  {
    echo "# ================================================"
    echo "#  由模块 $MODID 生成，请勿直接编辑"
    echo "#  覆盖方式：mount --bind（不修改系统分区）"
    echo "#  生成时间：$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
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

    # 中继模式：把域名指向 127.0.0.1，真实 IP 由本地中继用 DoH 实时解析。
    # 好处：不受上游 IP 失效影响，也不受浏览器自带 DoH 绕过 hosts 的影响
    # （浏览器解析到 127.0.0.1 后连接落到本地中继，中继按 SNI 重新解析）。
    if [ -n "$_rd" ]; then
      echo "# ---- 中继模式域名（指向本地中继，真实 IP 由 DoH 解析）----"
      echo "$_rd" | while read -r _d; do
        [ -n "$_d" ] && printf '127.0.0.1\t%s\n' "$_d"
      done
      echo ""
    fi

    # 自定义规则
    if [ "$(conf_get CUSTOM_HOSTS_ENABLE 1)" = "1" ] && [ -f "$CUSTOM_HOSTS" ]; then
      _custom="$(grep -vE '^[[:space:]]*(#|$)' "$CUSTOM_HOSTS" 2>/dev/null)"
      if [ -n "$_custom" ]; then
        echo "# ---- 自定义规则 ----"
        echo "$_custom"
        echo ""
      fi
    fi

    echo "# ---- GitHub 加速规则（来源 ineo6/hosts）----"
    if [ -f "$GITHUB_HOSTS" ]; then
      if [ -n "$_rd" ]; then
        # 关键：中继模式下必须剔除上游的同名域名记录。
        # 否则同一域名会同时解析出 127.0.0.1 和上游真实 IP 两个地址，
        # 浏览器在两者间轮询——选中继时正常，选上游 IP 时就会连到
        # 不匹配该域名的服务器，出现
        # 「Fastly error: unknown domain」（实测复现：
        # github.com 连到 185.199.110.133，该 IP 属于 raw.githubusercontent.com）。
        echo "$_rd" > "$STATE_DIR/.relay_names"
        awk '
          NR == FNR { relay[$1] = 1; next }
          /^[[:space:]]*(#|$)/ { print; next }
          { if ($2 in relay) next; print }
        ' "$STATE_DIR/.relay_names" "$GITHUB_HOSTS"
        rm -f "$STATE_DIR/.relay_names"
      else
        cat "$GITHUB_HOSTS"
      fi
    else
      log "警告：未找到 $GITHUB_HOSTS"
    fi
    echo ""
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
    [ -f "$MERGED_HOSTS" ] || build_merged || return 1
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

  # 已经是本模块挂载且指向当前合并文件则跳过
  if is_our_mount "$_t"; then
    log "本模块已挂载，无需重复挂载"
    return 0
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
# "GitHub520 Host Start"），故标记可传入；默认按 ineo6 的格式校验。
validate_hosts() {
  _f="$1"
  _marker="${2:-GitHub Host Start}"
  [ -s "$_f" ] || { echo "文件为空"; return 1; }
  grep -q "$_marker" "$_f" 2>/dev/null || { echo "缺少 $_marker 标记"; return 1; }
  grep -q "Host End" "$_f" 2>/dev/null || { echo "缺少 Host End 标记"; return 1; }
  grep -qE '^[[:space:]]*[0-9]{1,3}(\.[0-9]{1,3}){3}[[:space:]]+github\.com' "$_f" 2>/dev/null || { echo "缺少 github.com 记录"; return 1; }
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

# 距离上次更新是否超过 N 天
is_stale_days() {
  _days="$1"
  [ "$_days" = "0" ] && return 1
  [ -f "$STAMP_FILE" ] || return 0
  _last="$(date -d "$(cat "$STAMP_FILE" 2>/dev/null)" +%s 2>/dev/null)"
  [ -z "$_last" ] && return 0
  _now="$(date +%s 2>/dev/null)"
  [ -z "$_now" ] && return 1
  _diff=$(( (_now - _last) / 86400 ))
  [ "$_diff" -ge "$_days" ] 2>/dev/null
}

# 今天是否已更新
updated_today() {
  [ -f "$STAMP_FILE" ] || return 1
  _d="$(date '+%Y-%m-%d' 2>/dev/null)"
  grep -q "^$_d" "$STAMP_FILE" 2>/dev/null
}

# 是否已过今天的设定时间
past_update_time() {
  _cfg="$(conf_get UPDATE_TIME 04:30)"
  _now="$(date '+%H:%M' 2>/dev/null)"
  [ -z "$_now" ] && return 1
  # 统一去掉冒号做数值比较
  _a="$(echo "$_now" | tr -d ':')"
  _b="$(echo "$_cfg" | tr -d ':')"
  [ -z "$_b" ] && _b="0430"
  [ "$_a" -ge "$_b" ] 2>/dev/null
}
