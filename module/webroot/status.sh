#!/system/bin/sh
# ============================================================
#  WebUI 状态采集：输出一段 JSON 供前端渲染
#  用法：sh webroot/status.sh
#  由 WebUI 通过 ksu.exec 调用，不做任何修改性操作。
# ============================================================

MODID="github_hosts_boost"
for _c in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
done
[ -z "$MODDIR" ] && MODDIR="${0%/*}/.."

. "$MODDIR/lib/common.sh" 2>/dev/null

SYS="/system/etc/hosts"

# ---- JSON 转义（只处理必要字符）----
esc() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\000' | tr '\n' ' '
}

# ---- 数值字段：非数字一律给 0，避免 JSON 语法错误 ----
num() {
  case "$1" in
    ''|*[!0-9]*) echo 0 ;;
    *) echo "$1" ;;
  esac
}

# ---- 1. 挂载状态 ----
if is_our_mount "$SYS"; then
  mount_state="ours"
  mount_text="已生效（本模块挂载）"
elif is_hosts_mounted "$SYS"; then
  mount_state="other"
  mount_text="被其他模块占用"
else
  mount_state="none"
  mount_text="未挂载"
fi

# 当前生效 hosts 的来源
effective_src="$(awk '$5 == "/system/etc/hosts" { print $4 }' /proc/self/mountinfo 2>/dev/null | tail -n 1)"
[ -z "$effective_src" ] && effective_src=""

# ---- 2. 生效规则统计 ----
eff_total="$(grep -cvE '^[[:space:]]*(#|$)' "$SYS" 2>/dev/null)"
eff_relay="$(grep -c '^127\.0\.0\.1	' "$SYS" 2>/dev/null)"
eff_bytes="$(wc -c < "$SYS" 2>/dev/null | tr -d ' ')"
eff_nonzero="$(tr -d '\000' < "$SYS" 2>/dev/null | wc -c | tr -d ' ')"

# ---- 3. 合并文件健康度 ----
if [ -f "$MERGED_HOSTS" ]; then
  merged_total="$(grep -cvE '^[[:space:]]*(#|$)' "$MERGED_HOSTS" 2>/dev/null)"
  merged_bytes="$(wc -c < "$MERGED_HOSTS" 2>/dev/null | tr -d ' ')"
  merged_nonzero="$(tr -d '\000' < "$MERGED_HOSTS" 2>/dev/null | wc -c | tr -d ' ')"
  merged_ctx="$(ls -Z "$MERGED_HOSTS" 2>/dev/null)"
  case "$merged_ctx" in
    *system_file*) merged_ctx_ok=1 ;;
    *) merged_ctx_ok=0 ;;
  esac
  # 外来 bind 检测：merged_hosts 路径上不该有别人的挂载
  if awk -v t="$MERGED_HOSTS" '$5 == t { found=1 } END { exit(found ? 0 : 1) }' /proc/self/mountinfo 2>/dev/null; then
    foreign_bind=1
  else
    foreign_bind=0
  fi
else
  merged_total=0; merged_bytes=0; merged_nonzero=0; merged_ctx_ok=0; foreign_bind=0
fi

# ---- 4. 共存信息 ----
other_mod="$(detect_other_hosts_module 2>/dev/null)"
[ -z "$other_mod" ] && other_mod=""
if [ -n "$other_mod" ]; then
  if other_module_effective "$other_mod"; then
    other_effective=1
  else
    other_effective=0
  fi
  other_src="$(find_other_source "$other_mod" 2>/dev/null)"
  [ -z "$other_src" ] && other_src=""
  other_rules="$(grep -cvE '^[[:space:]]*(#|$)' "$other_src" 2>/dev/null)"
else
  other_effective=0; other_src=""; other_rules=0
fi

# ---- 5. 中继状态 ----
# 必须读运行中进程的真实参数，不能只信配置文件。
# 进程可能带着过期参数在服务（绑定表换了但没重启成功），
# 那样 WebUI 显示的状态就是假的。
if relay_alive; then
  relay_state="running"
  relay_pid="$(relay_pids | head -n 1)"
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
relay_listen="$(netstat -ltn 2>/dev/null | grep -c '127.0.0.1:443')"
allow_n=0
[ -f "$RELAY_ALLOWLIST" ] && allow_n="$(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_ALLOWLIST" 2>/dev/null)"
domain_n=0
[ -f "$RELAY_DOMAINS" ] && domain_n="$(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_DOMAINS" 2>/dev/null)"
pinned_n=0
[ -f "$RELAY_PINNED_IPS" ] && pinned_n="$(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_PINNED_IPS" 2>/dev/null)"
deny_n=0
[ -f "$RELAY_DENY_IPS" ] && deny_n="$(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_DENY_IPS" 2>/dev/null)"

# 绑定表里的域名数（去重）与候选表条数
pinned_domains=0
[ -f "$RELAY_PINNED_IPS" ] && pinned_domains="$(grep -vE '^[[:space:]]*(#|$)' "$RELAY_PINNED_IPS" 2>/dev/null | awk '{print $1}' | sort -u | wc -l | tr -d ' ')"
[ -z "$pinned_domains" ] && pinned_domains=0
cand_n=0
[ -f "$RELAY_CANDIDATES" ] && cand_n="$(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_CANDIDATES" 2>/dev/null)"
[ -z "$cand_n" ] && cand_n=0

# ---- 6. 优选信息 ----
opt_on="$(conf_get HOSTS_OPTIMIZE 0)"
opt_last="从未"
[ -f "$OPTIMIZE_STAMP" ] && opt_last="$(cat "$OPTIMIZE_STAMP" 2>/dev/null)"
opt_result=""
[ -f "$OPTIMIZE_RESULT" ] && opt_result="$(cat "$OPTIMIZE_RESULT" 2>/dev/null)"

# ---- 7. 更新信息 ----
last_update="$(last_update_text)"
last_source="$(last_source_text)"
upd_enable="$(conf_get UPDATE_ENABLE 1)"
upd_hours="$(conf_get UPDATE_INTERVAL_HOURS 2)"
upd_ago="$(hours_since_update)"

# ---- 8. 版本 ----
mod_version="$(grep '^version=' "$MODDIR/module.prop" 2>/dev/null | cut -d= -f2)"

# ---- 输出 JSON ----
cat <<EOF
{
  "version": "$(esc "$mod_version")",
  "mount": {
    "state": "$mount_state",
    "text": "$(esc "$mount_text")",
    "source": "$(esc "$effective_src")"
  },
  "effective": {
    "rules": $(num "$eff_total"),
    "relay": $(num "$eff_relay"),
    "bytes": $(num "$eff_bytes"),
    "nonzero": $(num "$eff_nonzero")
  },
  "merged": {
    "rules": $(num "$merged_total"),
    "bytes": $(num "$merged_bytes"),
    "nonzero": $(num "$merged_nonzero"),
    "ctxOk": $(num "$merged_ctx_ok"),
    "foreignBind": $(num "$foreign_bind")
  },
  "coexist": {
    "module": "$(esc "$other_mod")",
    "effective": $(num "$other_effective"),
    "source": "$(esc "$other_src")",
    "rules": $(num "$other_rules")
  },
  "relay": {
    "state": "$relay_state",
    "pid": "$(esc "$relay_pid")",
    "liveMode": "$relay_live_mode",
    "listening": $(num "$relay_listen"),
    "allowlist": $(num "$allow_n"),
    "domains": $(num "$domain_n"),
    "pinned": $(num "$pinned_n"),
    "pinnedDomains": $(num "$pinned_domains"),
    "deny": $(num "$deny_n")
  },
  "optimize": {
    "enabled": $(num "$opt_on"),
    "last": "$(esc "$opt_last")",
    "result": "$(esc "$opt_result")",
    "candidates": $(num "$cand_n")
  },
  "update": {
    "last": "$(esc "$last_update")",
    "source": "$(esc "$last_source")",
    "enabled": $(num "$upd_enable"),
    "intervalHours": $(num "$upd_hours"),
    "hoursAgo": $(num "$upd_ago")
  }
}
EOF
