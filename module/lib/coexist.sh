#!/system/bin/sh
# ============================================================
#  与其他 hosts 模块（如去广告模块）共存
#
#  背景：
#    多个 hosts 模块都 bind 挂载 /system/etc/hosts，后挂载的会覆盖先挂载的。
#    去广告模块（GGAT_10007）有 1.7 万条规则，若本模块直接挂载会把它整个
#    顶掉 —— 去广告失效；若不挂载则 GitHub 加速失效。
#
#  方案：晚加载 + 内容叠加
#    1. 等对方完成挂载（对方在 post-fs-data 挂一次，解锁后还会再挂一次）
#    2. 读取对方的「规则源文件」作为基底
#    3. 在基底上追加本模块的中继规则
#    4. bind 挂载合并结果
#
#  关键设计（均为实测踩坑后的修正）：
#    · 基底必须读对方的「源文件」，绝不能读「当前生效的 /system/etc/hosts」。
#      实测：读生效文件会与本模块自己的 merged_hosts 形成回环 ——
#      对方把它自己的 hosts bind 到了我们的 merged_hosts 路径上，
#      于是「读生效内容 → 写回 merged_hosts」变成自己读自己写自己，
#      两个文件都被写成全零（3685 字节 \0），双方规则同时丢失。
#    · 写入前必须解除 merged_hosts 路径上的外来 bind，
#      否则写入会落到对方的文件里（实测污染了去广告模块的 hosts）。
#    · 排除中继域名时必须「精确匹配第二字段」，
#      用子串匹配会误删对方的规则（实测误删 corp-github.com、
#      googleads.github.io —— 因为它们包含 github.io / github.com 子串）。
#    · 写入后校验非零字节数，全零则中止，绝不挂载一个空文件。
# ============================================================

# ---- 检测是否存在其他 hosts 模块（仅看安装，不看是否生效）----
# 返回值：0=存在，1=不存在
detect_other_hosts_module() {
  _self="$MODID"
  for _d in /data/adb/modules/*; do
    [ -d "$_d" ] || continue
    _id="${_d##*/}"
    [ "$_id" = "$_self" ] && continue
    [ -e "$_d/disable" ] && continue
    [ -e "$_d/remove" ] && continue
    [ -f "$_d/module.prop" ] || continue
    if [ -f "$_d/system/etc/hosts" ]; then
      echo "$_id"
      return 0
    fi
    if find "$_d" -maxdepth 3 -type f \( -iname hosts -o -iname all -o -iname reward \) 2>/dev/null | grep -q .; then
      echo "$_id"
      return 0
    fi
  done
  return 1
}

# ---- 找出其他模块实际使用的规则源文件 ----
# 对方可能按配置在 all / reward 之间切换（去广告模块的「广告奖励」开关），
# 因此优先选「当前正被 bind 到 /system/etc/hosts」的那个。
# 用法：find_other_source <模块ID>，成功时输出源文件路径
find_other_source() {
  _id="$1"
  _dir="/data/adb/modules/$_id"
  [ -d "$_dir" ] || return 1

  _cands=""
  for _n in Host/all Host/reward Host/hosts system/etc/hosts hosts; do
    [ -f "$_dir/$_n" ] && _cands="$_cands $_dir/$_n"
  done
  [ -n "$_cands" ] || return 1

  # 优先选当前正被 bind 的那个
  for _c in $_cands; do
    if awk -v t="$_c" '$5 == t { found=1 } END { exit(found ? 0 : 1) }' /proc/self/mountinfo 2>/dev/null; then
      echo "$_c"
      return 0
    fi
  done

  # 无挂载信息时，退回第一个规则数足够的候选
  for _c in $_cands; do
    _n="$(grep -cvE '^[[:space:]]*(#|$)' "$_c" 2>/dev/null)"
    [ -z "$_n" ] && _n=0
    if [ "$_n" -gt 100 ] 2>/dev/null; then
      echo "$_c"
      return 0
    fi
  done

  return 1
}

# ---- 其他模块的 hosts 规则是否可用 ----
# 「可用」= 对方的规则源文件存在且规则数足够多。
# 系统原始 hosts 只有几行，用量级即可区分「源文件坏了」与「正常」。
#
# 注意：绝不能要求「/system/etc/hosts 当前由对方挂载」。
# 实测那会自锁：本模块一旦挂上去，挂载源就变成自己的了，
# 于是永远判定「对方未生效」→ 走独占模式 → 对方的 17297 条规则被整个丢弃
# （实测 merged_hosts 只剩 35 条）。
# 基底既然改读对方源文件，判断源文件本身是否可用就够了。
# 用法：other_module_effective <模块ID>
other_module_effective() {
  _id="$1"
  _min="$(conf_get COEXIST_MIN_RULES 1000)"

  _src="$(find_other_source "$_id" 2>/dev/null)"
  [ -n "$_src" ] || return 1

  _n="$(grep -cvE '^[[:space:]]*(#|$)' "$_src" 2>/dev/null)"
  [ -z "$_n" ] && _n=0
  [ "$_n" -ge "$_min" ] 2>/dev/null
}

# ---- 等待解锁（与去广告模块 kernel_su.sh 的触发条件对齐）----
# 去广告模块在解锁后会重新挂一次并顶掉本模块，
# 因此本模块必须在同一个时间点之后动手，否则会被顶掉。
wait_until_unlocked() {
  _timeout="${1:-300}"
  _i=0
  while [ "$_i" -lt "$_timeout" ]; do
    [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ] || { sleep 2; _i=$((_i + 2)); continue; }
    [ -e "/data/media/0/Android/data" ] && return 0
    sleep 2
    _i=$((_i + 2))
  done
  log "等待解锁超时（${_timeout}s），继续执行"
  return 1
}

# ---- 等待其他模块内容稳定 ----
# 用法：wait_other_module_settled [超时秒数]
wait_other_module_settled() {
  _timeout="${1:-60}"
  _min="$(conf_get COEXIST_MIN_RULES 1000)"
  _i=0
  _last=""
  _stable=0
  while [ "$_i" -lt "$_timeout" ]; do
    _cur="$(grep -cvE '^[[:space:]]*(#|$)' "$SYS_HOSTS" 2>/dev/null)"
    [ -z "$_cur" ] && _cur=0
    # 必须达到量级门槛，否则系统原始那几行会被误判为「已稳定」
    if [ "$_cur" -ge "$_min" ] 2>/dev/null && [ "$_cur" = "$_last" ]; then
      _stable=$((_stable + 1))
      [ "$_stable" -ge 3 ] && { log "其他模块内容已稳定（$_cur 条）"; return 0; }
    else
      _stable=0
      _last="$_cur"
    fi
    sleep 2
    _i=$((_i + 2))
  done
  log "等待其他模块稳定超时（当前 $_last 条），继续执行"
  return 1
}

# ---- 解除目标路径上的外来 bind ----
# 实测：去广告模块会把它自己的 hosts 文件 bind 到本模块的 merged_hosts 上，
# 此时对 merged_hosts 的任何写入都会落到对方文件里（实测把对方的 Host/all
# 从 17297 条写成了 35 条），必须先彻底解除。
#
# 返回值至关重要：
#   0 = 路径已干净，可以安全写入
#   1 = 仍有无法解除的外来挂载，调用方必须【放弃写入】
# 绝不能在没清理干净时继续写 —— 那会直接破坏其他模块的数据。
clear_foreign_bind_on_merged() {
  _target="${1:-$MERGED_HOSTS}"
  _found=0
  _guard=0
  # 实测会出现 3 层以上叠加，单次 umount 只卸最上面一层
  while [ "$_guard" -lt 20 ]; do
    _guard=$((_guard + 1))
    awk -v t="$_target" '$5 == t { found=1 } END { exit(found ? 0 : 1) }' /proc/self/mountinfo 2>/dev/null || break
    _found=1
    umount "$_target" 2>/dev/null || umount -l "$_target" 2>/dev/null || break
    sleep 1
  done

  # 最终确认：必须真的干净了才放行
  if awk -v t="$_target" '$5 == t { found=1 } END { exit(found ? 0 : 1) }' /proc/self/mountinfo 2>/dev/null; then
    log "错误：$_target 上的外来 bind 无法解除，放弃写入（避免写坏其他模块的文件）"
    return 1
  fi

  [ "$_found" = "1" ] && log "已解除 $_target 上的外来 bind（${_guard} 次尝试）"
  return 0
}

# ---- 生成叠加模式的合并文件 ----
# 用法：build_merged_overlay <对方源文件>
build_merged_overlay() {
  _src="$1"
  _out="$MERGED_HOSTS"
  _tmp="$_out.tmp"

  [ -f "$_src" ] || { log "叠加失败：对方源文件不存在 ($_src)"; return 1; }

  _relay_on=0
  [ "$(conf_get RELAY_ENABLE 1)" = "1" ] && [ -f "$RELAY_DOMAINS" ] && _relay_on=1

  # 中继域名清单：严格提取，去注释去空行，每行只取一个域名
  _rd=""
  if [ "$_relay_on" = "1" ]; then
    _rd="$(grep -vE '^[[:space:]]*(#|$)' "$RELAY_DOMAINS" 2>/dev/null | awk '{print $NF}' | sed 's/[[:space:]]*$//' | sort -u)"
  fi

  # 关键：写入前先清掉自身路径上的外来 bind。
  # 清理失败必须中止 —— 否则写入会落到对方的规则文件里。
  clear_foreign_bind_on_merged "$_out" || { rm -f "$_tmp" 2>/dev/null; return 1; }

  {
    echo "# ================================================"
    echo "#  由模块 $MODID 生成（叠加模式），请勿直接编辑"
    echo "#  覆盖方式：mount --bind（不修改系统分区）"
    echo "#  基底来源：$_src"
    echo "#  生成时间：$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
    echo "# ================================================"
    echo ""
    echo "# ---- 基底（其他模块规则，原样保留）----"
    cat "$_src"
    echo ""
    echo "# ---- 本模块追加的规则（置于基底之后）----"
  } > "$_tmp" 2>/dev/null

  {
    if [ -n "$_rd" ]; then
      echo "$_rd" | while read -r _d; do
        [ -n "$_d" ] && printf '127.0.0.1\t%s\n' "$_d"
      done
    fi
    if [ "$(conf_get CUSTOM_HOSTS_ENABLE 1)" = "1" ] && [ -f "$CUSTOM_HOSTS" ]; then
      grep -vE '^[[:space:]]*(#|$)' "$CUSTOM_HOSTS" 2>/dev/null
    fi
  } >> "$_tmp" 2>/dev/null

  [ -s "$_tmp" ] || { rm -f "$_tmp"; log "叠加失败：结果为空"; return 1; }

  # ---- 校验：基底规则必须一条不丢 ----
  # 排除时用「第二字段精确匹配」，绝不能用子串匹配，
  # 否则会误删对方的 corp-github.com、googleads.github.io 之类规则。
  _names="$STATE_DIR/.relay_names"
  if [ -n "$_rd" ]; then
    echo "$_rd" > "$_names"
  else
    : > "$_names"
  fi
  _base_n="$(grep -cvE '^[[:space:]]*(#|$)' "$_src" 2>/dev/null)"
  _kept_n="$(grep -vE '^[[:space:]]*(#|$)' "$_tmp" 2>/dev/null | awk 'NR==FNR { d[$1]=1; next } { if ($2 in d) next; print }' "$_names" - 2>/dev/null | wc -l | tr -d ' ')"
  rm -f "$_names" 2>/dev/null
  [ -z "$_base_n" ] && _base_n=0
  [ -z "$_kept_n" ] && _kept_n=0

  if [ "$_kept_n" -lt "$_base_n" ] 2>/dev/null; then
    log "叠加中止：对方规则丢失（应有 $_base_n 条，实际保留 $_kept_n 条）"
    rm -f "$_tmp"
    return 1
  fi

  # ---- 校验：不得出现全零文件 ----
  _total="$(wc -c < "$_tmp" 2>/dev/null | tr -d ' ')"
  _nonzero="$(tr -d '\000' < "$_tmp" 2>/dev/null | wc -c | tr -d ' ')"
  [ -z "$_total" ] && _total=0
  [ -z "$_nonzero" ] && _nonzero=0
  if [ "$_total" -gt 0 ] && [ "$_nonzero" -lt "$_total" ]; then
    log "叠加中止：内容含 NUL 字节（总 $_total / 非零 $_nonzero）"
    rm -f "$_tmp"
    return 1
  fi

  # 原地写入，保持 inode 不变（已有 bind 挂载才不会失效）
  if [ -f "$_out" ]; then
    cat "$_tmp" > "$_out" 2>/dev/null || { rm -f "$_tmp"; log "叠加失败：原地写入失败"; return 1; }
    rm -f "$_tmp" 2>/dev/null
  else
    mv -f "$_tmp" "$_out" 2>/dev/null || { cp -f "$_tmp" "$_out"; rm -f "$_tmp"; }
  fi

  chown 0:0 "$_out" 2>/dev/null
  chmod 0644 "$_out" 2>/dev/null
  chcon u:object_r:system_file:s0 "$_out" 2>/dev/null

  _ctx="$(ls -Z "$_out" 2>/dev/null)"
  case "$_ctx" in
    *system_file*) : ;;
    *)
      log "错误：叠加文件上下文非 system_file [$_ctx]"
      return 1
      ;;
  esac

  # ---- 写入后最终校验：含 NUL 则拒绝挂载 ----
  _total="$(wc -c < "$_out" 2>/dev/null | tr -d ' ')"
  _nonzero="$(tr -d '\000' < "$_out" 2>/dev/null | wc -c | tr -d ' ')"
  [ -z "$_total" ] && _total=0
  [ -z "$_nonzero" ] && _nonzero=0
  if [ "$_total" -gt 0 ] && [ "$_nonzero" -lt "$_total" ]; then
    log "叠加失败：写入后文件含 NUL（总 $_total / 非零 $_nonzero），拒绝挂载"
    return 1
  fi

  log "叠加完成：共 $(grep -cvE '^[[:space:]]*(#|$)' "$_out" 2>/dev/null) 条有效记录（基底 $_base_n 条全部保留）"
  return 0
}

# ---- 同步中继域名清单 ----
# 从两个上游源提取域名并并入 relay_domains.txt，保证新域名自动获得加速。
# 只增不删：用户可能手工加了自定义域名，删除会破坏其配置。
sync_relay_domains() {
  [ -f "$GITHUB_HOSTS" ] || [ -f "$GH520_HOSTS" ] || {
    log "域名同步跳过：两个上游规则文件都不存在"; return 1;
  }

  _new="$RELAY_DOMAINS.new"
  {
    echo "# ============================================================"
    echo "#  中继模式域名清单（由上游自动同步）"
    echo "#  来源：ineo6/hosts + 521xueweihan/GitHub520（取并集）"
    echo "#  中继启用时这些域名在 hosts 中指向 127.0.0.1，"
    echo "#  真实 IP 由本地中继用 DoH 实时解析，静态候选见 relay_seed_ips.txt。"
    echo "#  本文件同时是白名单来源，改动后需重启中继才生效。"
    echo "# ============================================================"
    for _f in "$GITHUB_HOSTS" "$GH520_HOSTS"; do
      [ -f "$_f" ] || continue
      grep -vE '^[[:space:]]*(#|$)' "$_f" 2>/dev/null | awk '{print $2}' | grep -vE '^$'
    done
    if [ -f "$RELAY_DOMAINS" ]; then
      grep -vE '^[[:space:]]*(#|$)' "$RELAY_DOMAINS" 2>/dev/null | awk '{print $NF}' | grep -vE '^$'
    fi
  } | awk '/^#/ { print; next } { print }' | sort -u > "$_new" 2>/dev/null

  [ -s "$_new" ] || { rm -f "$_new"; log "域名同步失败：结果为空"; return 1; }

  _old_n=0
  [ -f "$RELAY_DOMAINS" ] && _old_n="$(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_DOMAINS" 2>/dev/null | tr -d ' ')"
  _new_n="$(grep -cvE '^[[:space:]]*(#|$)' "$_new" 2>/dev/null | tr -d ' ')"
  [ -z "$_old_n" ] && _old_n=0
  [ -z "$_new_n" ] && _new_n=0

  mv -f "$_new" "$RELAY_DOMAINS" 2>/dev/null || { cp -f "$_new" "$RELAY_DOMAINS"; rm -f "$_new"; }
  chown 0:0 "$RELAY_DOMAINS" 2>/dev/null
  chmod 0644 "$RELAY_DOMAINS" 2>/dev/null

  if [ "$_old_n" != "$_new_n" ]; then
    log "中继域名清单已同步：$_old_n -> $_new_n 个域名（需重启中继使白名单生效）"
  else
    log "中继域名清单已同步：$_new_n 个域名，无变化"
  fi
  return 0
}

# ---- 生成非优选模式的严格绑定表 ----
# 非优选模式下中继不做 DoH/UDP 解析、不做并发探测选优，
# 域名只连这里绑定的 IP。来源是【两个源的 hosts 原样映射】——
# 需求就是「各个源里设定的 IP 和对应域名严格绑定」，所以两个源都要收。
#
# 顺序：源二（GitHub520，IP 经可用性验证）优先，源一（ineo6/hosts）补充。
# 同一域名两个源都有时，两个 IP 都保留，由中继按顺序尝试（不竞速）。
#
# 输出格式：每行「域名 IP」，中继按域名精确查表。
build_relay_pinned_ips() {
  _tmp="$RELAY_PINNED_IPS.tmp"
  {
    echo "# 由模块 $MODID 自动生成，请勿手改"
    echo "# 非优选模式：域名 -> IP 严格绑定（中继不解析、不探测、不选优）"
    echo "# 格式：域名 IP"
    echo "# 来源：源二 GitHub520（优先）+ 源一 ineo6/hosts（补充）"
    echo "# 注意：同一域名的多个 IP 按顺序尝试，不做并发竞速。"
    for _f in "$GH520_HOSTS" "$GITHUB_HOSTS"; do
      [ -f "$_f" ] || continue
      grep -vE '^[[:space:]]*(#|$)' "$_f" 2>/dev/null |
        awk '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $2 != "" { print $2, $1 }'
    done
  } > "$_tmp" 2>/dev/null

  [ -s "$_tmp" ] || { rm -f "$_tmp"; log "严格绑定生成失败：结果为空"; return 1; }

  mv -f "$_tmp" "$RELAY_PINNED_IPS" 2>/dev/null || { cp -f "$_tmp" "$RELAY_PINNED_IPS"; rm -f "$_tmp"; }
  chown 0:0 "$RELAY_PINNED_IPS" 2>/dev/null
  chmod 0644 "$RELAY_PINNED_IPS" 2>/dev/null

  _n="$(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_PINNED_IPS" 2>/dev/null | tr -d ' ')"
  [ -z "$_n" ] && _n=0
  log "非优选严格绑定已生成：$_n 条"
  return 0
}

# ---- 生成中继静态候选 IP ----
# 中继模式下 hosts 里的真实 IP 会被剔除（全部指向 127.0.0.1），
# 真实 IP 靠中继自己用 DoH/UDP 解析。当 DoH 全部超时或被污染时，
# 中继就没有任何候选可用 —— 这份静态池就是兜底。
#
# 只取 GitHub520 的 IP：该项目对每个「域名 -> IP」做过可用性验证，
# 映射是可信的。
#
# 绝不能把 ineo6/hosts 的 IP 也并进来：那份文件只保证「域名齐全」，
# IP 不保证对应该域名。实测它的 140.82.114.4 被当成 github.com 的候选，
# 而该 IP 并不服务 github.com 主站 —— 混进候选池等于自己制造
# 「Fastly error: unknown domain」和「Whoa there」这类错配故障。
#
# 输出格式：每行「域名 IP」，中继按域名查表。
build_relay_seed_ips() {
  _tmp="$RELAY_SEED_IPS.tmp"
  {
    echo "# 由模块 $MODID 自动生成，请勿手改"
    echo "# 中继静态候选 IP（DoH/UDP 全部失败时的兜底）"
    echo "# 格式：域名 IP"
    echo "# 来源：521xueweihan/GitHub520（IP 经可用性验证）"
    echo "# 注意：只用该源。ineo6/hosts 的 IP 不保证对应该域名，混入会造成错配。"
    if [ -f "$GH520_HOSTS" ]; then
      grep -vE '^[[:space:]]*(#|$)' "$GH520_HOSTS" 2>/dev/null |
        awk '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $2 != "" { print $2, $1 }'
    fi
  } > "$_tmp" 2>/dev/null

  [ -s "$_tmp" ] || { rm -f "$_tmp"; log "静态候选生成失败：结果为空"; return 1; }

  mv -f "$_tmp" "$RELAY_SEED_IPS" 2>/dev/null || { cp -f "$_tmp" "$RELAY_SEED_IPS"; rm -f "$_tmp"; }
  chown 0:0 "$RELAY_SEED_IPS" 2>/dev/null
  chmod 0644 "$RELAY_SEED_IPS" 2>/dev/null

  _n="$(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_SEED_IPS" 2>/dev/null | tr -d ' ')"
  [ -z "$_n" ] && _n=0
  if [ "$_n" -lt 10 ] 2>/dev/null; then
    log "警告：静态候选仅 $_n 条，兜底能力可能不足"
  fi
  log "中继静态候选 IP 已生成：$_n 条"
  return 0
}
