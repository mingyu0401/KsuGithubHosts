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
    # 用纯 shell 通配匹配代替 find：少一个子进程，WebUI 打开时正好跑这条路。
    # 覆盖对方常见的规则文件名（hosts / all / reward），深度 1~3 层。
    for _g in "$_d/system/etc/hosts" "$_d/hosts" \
              "$_d/Host/hosts" "$_d/Host/all" "$_d/Host/reward" \
              "$_d"/*/hosts "$_d"/*/all "$_d"/*/reward \
              "$_d"/*/*/hosts "$_d"/*/*/all "$_d"/*/*/reward; do
      if [ -f "$_g" ]; then
        echo "$_id"
        return 0
      fi
    done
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

  # 优先选当前正被 bind 的那个：一次读出所有挂载点再比对，不逐个起 awk
  _mnts="$(awk '{ print $5 }' /proc/self/mountinfo 2>/dev/null)"
  for _c in $_cands; do
    case " $_mnts " in
      *" $_c "*) echo "$_c"; return 0 ;;
    esac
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

# ---- HTTPDNS 保护：过滤基底里指向回环/0.0.0.0 的保护域名屏蔽规则 ----
# 背景：去广告模块把 httpdns.bilivideo.com 指到 0.0.0.0 后，Linux 下连接
# 0.0.0.0:443/80 会被内核转到本机回环，落到本模块监听的本地中继上。
# 只在本模块生成的合并产物里剔除这些保护域名的屏蔽记录（一行多域名时只摘出
# 保护域名，其余广告规则原样保留），绝不修改对方模块的任何文件。
httpdns_protect_domains() {
  [ "$(conf_get HTTPDNS_PROTECT 1)" = "1" ] || return 0
  conf_get HTTPDNS_PROTECT_DOMAINS "httpdns.bilivideo.com"
}

filter_protected_block_rules() {
  _fpr_domains="$(httpdns_protect_domains | tr '\n' ' ')"
  _fpr_domains="${_fpr_domains# }"
  _fpr_domains="${_fpr_domains% }"
  if [ -z "$_fpr_domains" ]; then
    cat
    return 0
  fi
  awk -v list="$_fpr_domains" '
    BEGIN {
      n = split(list, a, /[[:space:]]+/)
      for (i = 1; i <= n; i++) {
        d = tolower(a[i]); sub(/\.$/, "", d)
        if (d != "") prot[d] = 1
      }
    }
    /^[[:space:]]*(#|$)/ { print; next }
    {
      ip = $1
      if (ip != "0.0.0.0" && ip != "::" && ip != "::1" && ip !~ /^127\./) { print; next }
      out = ip
      for (i = 2; i <= NF; i++) {
        d = tolower($i); sub(/\.$/, "", d)
        if (d in prot) continue
        out = out " " $i
      }
      if (out != ip) print out
    }
  '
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

  _fbase="$STATE_DIR/.base_filtered.$$"
  filter_protected_block_rules < "$_src" > "$_fbase" 2>/dev/null

  {
    echo "# ================================================"
    echo "#  由模块 $MODID 生成（叠加模式），请勿直接编辑"
    echo "#  覆盖方式：mount --bind（不修改系统分区）"
    echo "#  基底来源：$_src"
    echo "#  生成时间：$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
    echo "# ================================================"
    echo ""
    echo "# ---- 基底（其他模块规则，已放行 HTTPDNS 保护域名）----"
    cat "$_fbase"
    echo ""
    echo "# ---- 本模块追加的规则（置于基底之后）----"
  } > "$_tmp" 2>/dev/null

  {
    if [ -n "$_rd" ]; then
      # 回环地址必须按 vhost 表逐个域名分配，绝不能用统一的 127.0.0.1。
      #
      # 事故记录：这里原来写死 127.0.0.1，导致叠加模式下 49 个域名全部
      # 落在同一个地址，把 vhost 分组（127.0.0.1/3/5/9/10/12/30…）彻底作废，
      # 中继开的那 30 个监听等于白开。浏览器看到所有域名解析到同一 IP、
      # 证书 SAN 又互相重叠，就会把不同域名合并进同一条 HTTP/2 连接；
      # 中继是透明 TCP 转发，只在握手时读一次 SNI，无法按 :authority 再分流。
      # 于是 github.com 的请求可能被送进 avatars 那条连接（上游 185.199.110.133），
      # Fastly 直接回「unknown domain: github.com」—— 这就是偶发报错的来源。
      # 顺带所有请求挤在一条连接上互相排队，下载速度也从 10MB/s 掉到几十 KB/s。
      #
      # 独占模式下 build_merged() 本来就是这么做的，这里必须与它一致。
      printf '%s\n' "$_rd" > "$STATE_DIR/.relay_hosts_ov" 2>/dev/null
      if [ -f "$RELAY_VHOST" ]; then
        awk '
          NR == FNR {
            if ($1 ~ /^#/) next
            for (i = 2; i <= NF; i++) vmap[$i] = $1
            next
          }
          NF { printf "%s\t%s\n", (($1 in vmap) ? vmap[$1] : "127.0.0.1"), $1 }
        ' "$RELAY_VHOST" "$STATE_DIR/.relay_hosts_ov" 2>/dev/null
      else
        awk 'NF { printf "127.0.0.1\t%s\n", $1 }' "$STATE_DIR/.relay_hosts_ov" 2>/dev/null
      fi
      rm -f "$STATE_DIR/.relay_hosts_ov" 2>/dev/null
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
  _base_n="$(awk 'NR==FNR { d[$1]=1; next } !/^[[:space:]]*(#|$)/ { if ($2 in d) next; c++ } END { print c+0 }' "$_names" "$_fbase" 2>/dev/null)"
  _kept_n="$(awk 'NR==FNR { d[$1]=1; next } !/^[[:space:]]*(#|$)/ { if ($2 in d) next; c++ } END { print c+0 }' "$_names" "$_tmp" 2>/dev/null)"
  rm -f "$_names" "$_fbase" 2>/dev/null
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

  # 原地写入，保持 inode 不变（已有 bind 挂载才不会失效）。
  # write_inplace 不先截断，避免读写方撞见「hosts 变空」的窗口。
  if [ -f "$_out" ]; then
    write_inplace "$_tmp" "$_out" || { rm -f "$_tmp"; log "叠加失败：原地写入失败"; return 1; }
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

