#!/system/bin/sh
# ============================================================
#  源注册表、源选择与派生表生成
#
#  两种模式（由 conf/config.prop 的 HOSTS_OPTIMIZE 决定）：
#
#    默认模式（HOSTS_OPTIMIZE=0）
#      只能有【一个】源生效：ACTIVE_SOURCE。
#      域名 -> IP 严格按该源 hosts 里的映射绑定，中继不解析、不探测、不选优。
#
#    hosts 优选模式（实验性，HOSTS_OPTIMIZE=1）
#      可以选【多个】源：SELECTED_SOURCES。
#      把各源里同一域名的多个 IP 交给优选引擎实测（延迟 + 该节点是否真的
#      服务这个域名），为每个域名挑出最快的一条，产出新的绑定表。
#
#  不变量（由 enforce_source_selection 保证，WebUI 每次改动后都会调用）：
#    · 默认模式下 SELECTED_SOURCES 必须恰好等于 ACTIVE_SOURCE。
#      绝不能出现「关了优选却还选中两个源」——那会让默认模式语义不明。
#    · 优选模式下 SELECTED_SOURCES 至少一项，且 ACTIVE_SOURCE 取其首项，
#      这样关掉优选时收敛到哪个源是确定的（就是刚才多选里的第一个）。
# ============================================================

# ---- 旧文件名迁移 ----
# 早期版本把两个内置源固定写成 github_hosts.txt / github520_hosts.txt。
# 升级到源注册表后统一为 hosts/src_<ID>.txt，这里做一次性迁移，
# 避免升级后源文件「消失」导致域名清单与绑定表为空。
migrate_legacy_sources() {
  [ -f "$GITHUB_HOSTS" ] && [ ! -f "$HOSTS_DIR/src_ineo6.txt" ] &&
    cp -f "$GITHUB_HOSTS" "$HOSTS_DIR/src_ineo6.txt" 2>/dev/null
  [ -f "$GH520_HOSTS" ] && [ ! -f "$HOSTS_DIR/src_github520.txt" ] &&
    cp -f "$GH520_HOSTS" "$HOSTS_DIR/src_github520.txt" 2>/dev/null
  return 0
}

# ---- 注册表读取 ----
# 输出所有已注册源的 ID，每行一个。
# 一个 awk 取齐（旧版 grep|cut|sed|grep 是四个进程，这里每多一次调用
# 就是多 15ms 左右，重建派生表时会被调用好几轮）。
source_ids() {
  [ -f "$SOURCES_FILE" ] || return 1
  awk -F'|' '
    /^[[:space:]]*(#|$)/ { next }
    {
      id = $1
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", id)
      if (id != "") print id
    }
  ' "$SOURCES_FILE" 2>/dev/null
}

# 取某个源的整行注册信息。
# 用「锚定 ID 的 grep」而不是 awk 比较，少一次解析且更直接。
source_line() {
  [ -n "$1" ] || return 1
  [ -f "$SOURCES_FILE" ] || return 1
  grep -m1 -E "^[[:space:]]*$1[[:space:]]*\|" "$SOURCES_FILE" 2>/dev/null
}

# 取某个源的第 N 个字段。
# 注意：这里刻意用 cut 的【字面量字段号】，不再用 awk -v n=4 的 `$n` 间接取字段。
# 实测出现过 3 次「[github520] 注册表里没有 URL，跳过」——同一份注册表、
# 同一个脚本，前一秒能取到 URL，后一秒取到空。间接取字段这类写法一旦在
# 某个环境下取不到值，就会让整次更新被静默跳过，代价太大，不冒这个险。
source_field() {
  _sf_line="$(source_line "$1")" || return 1
  [ -n "$_sf_line" ] || return 1
  case "$2" in
    1) _sf_v="$(printf '%s\n' "$_sf_line" | cut -d'|' -f1)" ;;
    2) _sf_v="$(printf '%s\n' "$_sf_line" | cut -d'|' -f2)" ;;
    3) _sf_v="$(printf '%s\n' "$_sf_line" | cut -d'|' -f3)" ;;
    4) _sf_v="$(printf '%s\n' "$_sf_line" | cut -d'|' -f4)" ;;
    5) _sf_v="$(printf '%s\n' "$_sf_line" | cut -d'|' -f5)" ;;
    *) return 1 ;;
  esac
  printf '%s\n' "$_sf_v" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

# 某个源的字段数（诊断用）
source_field_count() {
  _sfc_line="$(source_line "$1")" || { echo 0; return 1; }
  printf '%s\n' "$_sfc_line" | awk -F'|' '{ print NF }'
}

source_name()   { source_field "$1" 2; }
source_marker() { source_field "$1" 3; }
source_urls()   { source_field "$1" 4; }
source_kind()   { _k="$(source_field "$1" 5)"; [ -z "$_k" ] && _k="custom"; echo "$_k"; }

# 某个源的数据文件路径（下载产物）。
source_file() { echo "$HOSTS_DIR/src_$1.txt"; }

# 是否存在该源。用 grep -q 直接判定，省掉「取整行再判空」的一次命令替换。
source_exists() {
  [ -n "$1" ] || return 1
  [ -f "$SOURCES_FILE" ] || return 1
  grep -qE "^[[:space:]]*$1[[:space:]]*\|" "$SOURCES_FILE" 2>/dev/null
}

# 某个源已下载的记录条数。
source_records() {
  _f="$(source_file "$1")"
  [ -f "$_f" ] || { echo 0; return 0; }
  _n="$(grep -cE '^[[:space:]]*[0-9]{1,3}(\.[0-9]{1,3}){3}[[:space:]]+' "$_f" 2>/dev/null | tr -d ' ')"
  [ -z "$_n" ] && _n=0
  echo "$_n"
}

# ---- 源选择 ----
# 当前生效的源 ID 列表，每行一个，顺序即优先级。
# 调用前应先跑 enforce_source_selection，保证配置自洽。
#
# 带缓存：重建一次派生表会反复调用它（候选表、域名清单、白名单、日志），
# 每次都是「读配置 + 逐个校验 ID 存在」，几十个进程白跑。
# 缓存按 conf_set 的代次失效，配置一改立刻重算。
SEL_CACHE=""
SEL_CACHE_GEN=-1

selected_sources() {
  if [ "$SEL_CACHE_GEN" = "$SEL_GEN" ] && [ -n "$SEL_CACHE" ]; then
    printf '%s\n' "$SEL_CACHE"
    return 0
  fi

  if [ "$(conf_get HOSTS_OPTIMIZE 0)" = "1" ]; then
    _raw="$(conf_get SELECTED_SOURCES "")"
  else
    _raw="$(conf_get ACTIVE_SOURCE "")"
  fi
  [ -n "$_raw" ] || return 1
  _out=""
  _cache=""
  for _id in $_raw; do
    source_exists "$_id" || continue
    case " $_out " in *" $_id "*) continue ;; esac
    _out="$_out $_id"
    _cache="$_cache$_id
"
  done
  [ -z "$_out" ] && return 1
  SEL_CACHE="${_cache%
}"
  SEL_CACHE_GEN="$SEL_GEN"
  printf '%s\n' "$SEL_CACHE"
}

# 收敛源选择，把配置写成自洽状态。
# 这是「关闭优选后不能残留两个源被选中」的唯一保证点，
# 所有会改源的入口（WebUI 开关、选源、更新）都必须调用它。
enforce_source_selection() {
  migrate_legacy_sources

  _all="$(source_ids)"
  if [ -z "$_all" ]; then
    log "源注册表为空（$SOURCES_FILE），无法选择源"
    return 1
  fi
  _first_all="$(echo "$_all" | head -n 1)"

  if [ "$(conf_get HOSTS_OPTIMIZE 0)" = "1" ]; then
    # ---- 优选模式：多选 ----
    _raw="$(conf_get SELECTED_SOURCES "")"
    _valid=""
    for _id in $_raw; do
      source_exists "$_id" || continue
      case " $_valid " in *" $_id "*) continue ;; esac
      _valid="$_valid $_id"
    done
    # 一个都没选上时退回当前单源，再不行退回注册表第一项
    if [ -z "$_valid" ]; then
      _a="$(conf_get ACTIVE_SOURCE "")"
      if source_exists "$_a"; then
        _valid="$_a"
      else
        _valid="$_first_all"
      fi
      log "优选模式未选中任何有效源，回退到 $_valid"
    fi
    _valid="$(echo "$_valid" | sed 's/^ *//; s/ *$//')"
    _primary="$(echo "$_valid" | awk '{print $1}')"
    conf_set SELECTED_SOURCES "$_valid"
    conf_set ACTIVE_SOURCE "$_primary"
  else
    # ---- 默认模式：只能一个 ----
    # 优先用「上次在默认模式选中的源」（LAST_SINGLE_SOURCE），再退回 ACTIVE_SOURCE，
    # 最后退回注册表第一项。这样从优选模式退出时，能回到进入优选前选的那个源，
    # 而不是优选多选里的第一个（那个只是内部按字母/顺序取的首项）。
    _a="$(conf_get LAST_SINGLE_SOURCE "")"
    if ! source_exists "$_a"; then
      _a="$(conf_get ACTIVE_SOURCE "")"
    fi
    source_exists "$_a" || _a="$_first_all"
    conf_set ACTIVE_SOURCE "$_a"
    # 关键：无论之前多选了几个，这里强制收敛成一个。
    conf_set SELECTED_SOURCES "$_a"
  fi
  return 0
}

# ---- 派生表 ----
# 按选中源的顺序输出「域名 IP」映射。
# 一行 hosts 可能有多个域名（1.2.3.4 a.com b.com），必须全部展开，
# 否则第二个域名会丢映射、变成不可达。
#
# 一次 awk 处理所有选中源文件（不漏源、不少进程）：
# 源文件的先后顺序就是优先级顺序，输出顺序与旧版逐个 grep|awk 完全一致。
emit_source_mappings() {
  _em_files=""
  for _id in $(selected_sources); do
    _f="$(source_file "$_id")"
    [ -f "$_f" ] && _em_files="$_em_files $_f"
  done
  [ -n "$_em_files" ] || return 0
  # shellcheck disable=SC2086
  awk '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {
         for (i = 2; i <= NF; i++) if ($i != "") print $i, $1
       }' $_em_files 2>/dev/null
}

# 生成候选表：优选引擎的输入。
build_relay_candidates() {
  _tmp="$RELAY_CANDIDATES.tmp"
  {
    echo "# 由模块 $MODID 自动生成，请勿手改"
    echo "# 优选引擎输入：域名 IP（同一域名可有多行）"
    echo "# 来源：$(selected_sources | tr '\n' ' ')"
  } > "$_tmp" 2>/dev/null
  emit_source_mappings >> "$_tmp" 2>/dev/null
  # 内置补充域名：源里没有的才追加（例如 Release 产物下载域名）
  append_extra_mappings "$_tmp" > "$_tmp.extra" 2>/dev/null
  [ -s "$_tmp.extra" ] && cat "$_tmp.extra" >> "$_tmp" 2>/dev/null
  rm -f "$_tmp.extra" 2>/dev/null

  _n="$(grep -cvE '^[[:space:]]*(#|$)' "$_tmp" 2>/dev/null | tr -d ' ')"
  [ -z "$_n" ] && _n=0
  if [ "$_n" -lt 1 ]; then
    rm -f "$_tmp"
    log "候选表生成失败：选中源里没有任何有效映射"
    return 1
  fi
  mv -f "$_tmp" "$RELAY_CANDIDATES" 2>/dev/null || { cp -f "$_tmp" "$RELAY_CANDIDATES"; rm -f "$_tmp"; }
  chown 0:0 "$RELAY_CANDIDATES" 2>/dev/null
  chmod 0644 "$RELAY_CANDIDATES" 2>/dev/null
  log "候选表已生成：$_n 条映射"
  return 0
}

# 默认模式下的「同域兜底地址」。
#
# 主源对每个域名只给一个 IP，而这个 IP 一旦被网络屏蔽，整个域名就彻底失联
# —— 实测 github.com 的 140.82.112.3 与 57.155.223.240 都会间歇性 TCP 超时，
# 表现就是「刚开机能用、过一会儿又不行」。中继的 dialPinned 本来就支持
# 同一个域名按顺序试多个地址（每个 5 秒超时），所以这里把「其他内置源」
# 为同一域名提供的地址按固定顺序附在末尾：
#   · 不做测速、不做选优，只是主地址连不上时依次试下一个；
#   · 只给主源已经有的域名补地址，不会凭空引入新域名；
#   · 关掉 SOURCE_FALLBACK_IPS 就退回纯主源。
append_fallback_ips() {
  _af_tgt="$1"
  [ "$(conf_get SOURCE_FALLBACK_IPS 1)" = "1" ] || return 0
  [ -f "$_af_tgt" ] || return 0

  _af_active="$(selected_sources 2>/dev/null | tr '\n' ' ')"

  # 未选中的内置源全部一次性喂给 awk（旧版每个源一次 grep+awk）
  _af_files=""
  for _af_id in $(source_ids); do
    case " $_af_active " in
      *" $_af_id "*) continue ;;
    esac
    _af_f="$(source_file "$_af_id")"
    [ -f "$_af_f" ] && _af_files="$_af_files $_af_f"
  done
  : > "$STATE_DIR/.fb_map" 2>/dev/null
  if [ -n "$_af_files" ]; then
    # shellcheck disable=SC2086
    awk '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {
           for (i = 2; i <= NF; i++) if ($i != "") print $i, $1
         }' $_af_files > "$STATE_DIR/.fb_map" 2>/dev/null
  fi

  # 人工维护的兜底池（conf/fallback_ips.prop）追加在自动兜底之后。
  # 网络对 GitHub 边缘的屏蔽是轮换的，光靠「其他内置源」可能全被屏蔽
  # （尤其所有源都被选中时，上面的自动兜底一条都不会有），
  # 这个池子提供几个实测可用的备用地址。
  # 注意顺序：必须在「.fb_map 是否为空」判断之前追加，
  # 否则全选源时会因为 .fb_map 为空而把整个兜底池一起跳过。
  if [ -f "$FALLBACK_IPS_FILE" ]; then
    awk '
      !/^[[:space:]]*(#|$)/ {
        d = $1
        for (i = 2; i <= NF; i++)
          if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) print d, $i
      }
    ' "$FALLBACK_IPS_FILE" >> "$STATE_DIR/.fb_map" 2>/dev/null
  fi

  [ -s "$STATE_DIR/.fb_map" ] || { rm -f "$STATE_DIR/.fb_map" 2>/dev/null; return 0; }

  # 只补「目标表里已有的域名」，并且跳过已经出现过的「域名 IP」对。
  # 目标表可能已经是「域名 ip1 ip2 ...」的多地址行，第一遍要把整行都收进来，
  # 否则会把同一个地址重复追加（实测出现过 github.com 同一行里同一 IP 两次）。
  awk '
    NR == FNR {
      if ($1 !~ /^#/) {
        dom[$1] = 1
        for (i = 2; i <= NF; i++) pair[$1 "|" $i] = 1
      }
      next
    }
    {
      d = $1
      if (!(d in dom)) next
      key = d "|" $2
      if (key in pair) next
      if (key in seen) next
      seen[key] = 1
      print d, $2
    }
  ' "$_af_tgt" "$STATE_DIR/.fb_map" 2>/dev/null
  rm -f "$STATE_DIR/.fb_map" 2>/dev/null
}

# 把「域名 IP」逐行表压成「域名 ip1 ip2 ...」—— 一个域名一行。
#
# 为什么必须压：
#   · 优选模式的语义是「为每个域名选出一条最快 IP」，产出的表应当等于
#     域名条数。原来保留「一行一个候选」的写法，40 + 32 条源合起来会写
#     出 66 行，看起来像「只去重了 8 条」，与需求完全不符。
#   · 中继的 dialPinned 本来就按顺序尝试同一行里的多个地址，同域备用地址
#     保留在行内不增加任何成本，只是不再占用独立行数。
collapse_pinned() {
  _cp_src="$1"
  _cp_dst="$2"
  [ -f "$_cp_src" ] || return 1
  awk '
    /^[[:space:]]*(#|$)/ { print; next }
    {
      d = $1
      if (!(d in seen)) { seen[d] = 1; order[++n] = d }
      for (i = 2; i <= NF; i++) {
        ip = $i
        if (ip == "") continue
        # 行内去重：兜底池会把源里已有的地址再列一遍，
        # 不去重会出现「域名 A A」这种重复地址，白白多试一次。
        key = d SUBSEP ip
        if (key in dup) continue
        dup[key] = 1
        acc[d] = acc[d] " " ip
      }
    }
    END {
      for (i = 1; i <= n; i++) {
        d = order[i]
        s = acc[d]
        gsub(/[[:space:]]+/, " ", s)
        sub(/^ /, "", s)
        printf "%s %s\n", d, s
      }
    }
  ' "$_cp_src" > "$_cp_dst" 2>/dev/null
  [ -s "$_cp_dst" ]
}

# 人工兜底池（conf/fallback_ips.prop）里的地址提到每个域名的行首。
#
# 为什么需要：这些地址是人工在不同时刻实测过可用的，而本网络对 GitHub
# 边缘 IP 的屏蔽是按分钟到小时轮换的。优选模式测出来的「最快地址」可能
# 几分钟后就整段被墙，此时行首那个地址每次请求都要白等一个超时，
# 人工池里的备用地址排在后面迟迟轮不到 —— 用户看到的就是「一直响应时间过长」。
#
# 输入输出都是「域名 IP [IP...]」一行一条，注释行原样保留。
prioritize_manual_fallback() {
  _pmf_src="$1"
  [ -f "$_pmf_src" ] || return 1
  if [ ! -f "$FALLBACK_IPS_FILE" ]; then
    cat "$_pmf_src" 2>/dev/null
    return 0
  fi
  awk '
    NR == FNR {
      if ($0 ~ /^[[:space:]]*(#|$)/) next
      d = $1
      for (i = 2; i <= NF; i++)
        if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) man[d] = man[d] " " $i
      next
    }
    /^[[:space:]]*(#|$)/ { print; next }
    {
      d = $1
      out = ""
      if (d in man) {
        k = split(man[d], a, " ")
        for (i = 1; i <= k; i++) {
          if (a[i] == "") continue
          out = out " " a[i]
          used[a[i]] = 1
        }
      }
      for (i = 2; i <= NF; i++) {
        ip = $i
        if (ip == "") continue
        if (ip in used) continue
        out = out " " ip
      }
      for (x in used) delete used[x]
      sub(/^ /, "", out)
      printf "%s %s\n", d, out
    }
  ' "$FALLBACK_IPS_FILE" "$_pmf_src" 2>/dev/null
}

# 默认模式：直接把候选表当作严格绑定表用（不测速、不选优）。
build_relay_pinned_ips() {
  build_relay_candidates || return 1
  _raw="$RELAY_PINNED_IPS.raw"
  _tmp="$RELAY_PINNED_IPS.tmp"
  {
    echo "# 由模块 $MODID 自动生成，请勿手改"
    echo "# 默认模式：域名 -> IP 严格绑定（中继不解析、不探测、不选优）"
    echo "# 格式：域名 IP [IP...]   同一域名一行，行内地址按顺序尝试"
    echo "# 来源：$(selected_sources | tr '\n' ' ')"
    echo "# 注意：同一域名的多个 IP 按顺序尝试，不做并发竞速。"
    grep -vE '^[[:space:]]*#' "$RELAY_CANDIDATES" 2>/dev/null
  } > "$_raw" 2>/dev/null

  # 同域兜底地址：主源的 IP 被网络屏蔽时，按固定顺序继续试其他内置源给
  # 同一域名提供的地址（不测速、不选优）。
  append_fallback_ips "$_raw" > "$_raw.fb" 2>/dev/null
  [ -s "$_raw.fb" ] && cat "$_raw.fb" >> "$_raw" 2>/dev/null
  rm -f "$_raw.fb" 2>/dev/null

  if ! collapse_pinned "$_raw" "$_tmp.raw"; then
    rm -f "$_raw" "$_tmp.raw"
    log "严格绑定生成失败：结果为空"
    return 1
  fi
  rm -f "$_raw" 2>/dev/null

  # 人工池地址提到行首：源给的地址可能整组被墙，先试人工验证过的。
  if ! prioritize_manual_fallback "$_tmp.raw" > "$_tmp" 2>/dev/null || [ ! -s "$_tmp" ]; then
    mv -f "$_tmp.raw" "$_tmp" 2>/dev/null || cp -f "$_tmp.raw" "$_tmp"
  fi
  rm -f "$_tmp.raw" 2>/dev/null

  mv -f "$_tmp" "$RELAY_PINNED_IPS" 2>/dev/null || { cp -f "$_tmp" "$RELAY_PINNED_IPS"; rm -f "$_tmp"; }
  chown 0:0 "$RELAY_PINNED_IPS" 2>/dev/null
  chmod 0644 "$RELAY_PINNED_IPS" 2>/dev/null

  _n="$(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_PINNED_IPS" 2>/dev/null | tr -d ' ')"
  [ -z "$_n" ] && _n=0
  _a="$(grep -vE '^[[:space:]]*(#|$)' "$RELAY_PINNED_IPS" 2>/dev/null | awk '{ c += NF - 1 } END { print c + 0 }')"
  log "严格绑定表已生成：$_n 个域名 / $_a 个地址"
  return 0
}

# 生成回环地址分组表：上游 IP 完全相同的域名共用同一个 127.0.0.x，
# 上游 IP 不同的域名分配不同地址。
#
# 为什么必须分组：浏览器把「解析到同一个 IP 的不同域名」视为同一台服务器，
# 证书 SAN 重叠时会复用已有的 HTTP/2 连接（connection coalescing）。
# 实测 Fastly 边缘对任何 SNI 都返回 CN=*.github.io 的证书，且 SAN 里包含
# github.com —— 所有域名都写在 127.0.0.1 时，github.com 的请求可能被发到
# github.io / raw.githubusercontent.com 的连接上，走到 Fastly 后返回
# 「Fastly error: unknown domain: github.com」。分组之后每个上游 IP 有自己的
# 回环地址，浏览器没有可复用的连接，这一类串域问题从根上消失。
build_relay_vhost() {
  [ -s "$RELAY_PINNED_IPS" ] || { log "回环地址分组跳过：绑定表不存在"; return 1; }

  _tmp="$RELAY_VHOST.new"
  {
    echo "# 由模块 $MODID 自动生成，请勿手改"
    echo "# 回环地址分组：同一行的域名，其上游 IP 完全相同"
    echo "# 格式：本地地址<TAB>域名 [域名...]"
    echo "# 用途：hosts 按此表写地址，中继按此表监听；改动后需重启中继"
    grep -vE '^[[:space:]]*(#|$)' "$RELAY_PINNED_IPS" 2>/dev/null | awk '
      # 同一域名可能有多行（主源地址 + 兜底地址），先把该域名的完整地址序列
      # 拼起来，再按「地址序列完全相同」分组 —— 只看第一行会把同域地址拆散。
      {
        d = $1
        ids = ""
        for (i = 2; i <= NF; i++) ids = ids " " $i
        if (d in key) { key[d] = key[d] ids; next }
        order[++m] = d
        key[d] = ids
      }
      END {
        for (j = 1; j <= m; j++) {
          d = order[j]
          k = key[d]
          if (!(k in gid)) { gid[k] = ++n }
          members[gid[k]] = members[gid[k]] " " d
        }
        for (i = 1; i <= n; i++) {
          addr = (i <= 120) ? ("127.0.0." i) : "127.0.0.1"
          s = members[i]
          gsub(/^[[:space:]]+/, "", s)
          gsub(/[[:space:]]+$/, "", s)
          printf "%s\t%s\n", addr, s
        }
      }
    ' 2>/dev/null
  } > "$_tmp" 2>/dev/null

  [ -s "$_tmp" ] || { rm -f "$_tmp"; log "回环地址分组失败：结果为空"; return 1; }
  mv -f "$_tmp" "$RELAY_VHOST" 2>/dev/null || { cp -f "$_tmp" "$RELAY_VHOST"; rm -f "$_tmp"; }
  chown 0:0 "$RELAY_VHOST" 2>/dev/null
  chmod 0644 "$RELAY_VHOST" 2>/dev/null

  _g="$(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_VHOST" 2>/dev/null | tr -d ' ')"
  [ -z "$_g" ] && _g=0
  log "回环地址分组已生成：$_g 组（不同上游 IP 走不同回环地址）"
  return 0
}

# hosts 优选模式（实验性）：对候选表实测，为每个域名挑出最快且确实服务该域的 IP。
# 成功才替换绑定表；失败必须保留旧表 —— 否则中继会因缺少绑定表而拒绝启动，
# hosts 却仍指向 127.0.0.1，等于 GitHub 全部不可达。
run_hosts_optimize() {
  [ "$(conf_get HOSTS_OPTIMIZE 0)" = "1" ] || return 0
  [ -x "$RELAY_BIN" ] || { log "优选跳过：缺少可执行文件 $RELAY_BIN"; return 1; }

  build_relay_candidates || return 1

  _out="$RELAY_PINNED_IPS.new"
  rm -f "$_out" 2>/dev/null

  _rounds="$(conf_get OPTIMIZE_ROUNDS 3)"
  _timeout="$(conf_get OPTIMIZE_TIMEOUT 5)"
  _conc="$(conf_get OPTIMIZE_CONCURRENCY 6)"
  [ -z "$_rounds" ] && _rounds=3
  [ -z "$_timeout" ] && _timeout=5
  [ -z "$_conc" ] && _conc=6

  log "开始 hosts 优选（候选 $(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_CANDIDATES" 2>/dev/null | tr -d ' ') 条，$_rounds 轮取中位数）"
  # 总超时：候选多、链路又整体不通时，每轮每个候选都要等满 timeout，
  # 一轮下来就可能是几分钟（实测在本网络下跑过 5 分钟没结束）。
  # 后台任务不能无限期占着，超时就放弃并把界面切回可用状态。
  _opt_to="$(conf_get OPTIMIZE_TOTAL_TIMEOUT 180)"
  case "$_opt_to" in ''|*[!0-9]*) _opt_to=180 ;; esac
  _tb=""
  if [ "$_opt_to" -gt 0 ] 2>/dev/null && command -v timeout >/dev/null 2>&1; then
    _tb="timeout $_opt_to"
  fi
  if ! $_tb "$RELAY_BIN" -optimize "$RELAY_CANDIDATES" -optimize-out "$_out" \
       -optimize-rounds "$_rounds" -optimize-timeout "${_timeout}s" \
       -optimize-concurrency "$_conc" >> "$LOG_DIR/optimize.log" 2>&1; then
    rm -f "$_out" 2>/dev/null
    log "优选失败或超时（${_opt_to}s）：保留原有绑定表（详见 $LOG_DIR/optimize.log）"
    return 1
  fi

  [ -s "$_out" ] || { rm -f "$_out" 2>/dev/null; log "优选失败：结果为空，保留原有绑定表"; return 1; }

  # 人工兜底池（conf/fallback_ips.prop）里的同域地址附在行内：
  # 不占行数，只在最快的那条连不上时才会被尝试。
  append_fallback_ips "$_out" > "$_out.fb" 2>/dev/null
  [ -s "$_out.fb" ] && cat "$_out.fb" >> "$_out" 2>/dev/null
  rm -f "$_out.fb" 2>/dev/null

  # 压成「域名 最快IP 备用IP...」：一个域名一行。
  if ! collapse_pinned "$_out" "$_out.collapsed"; then
    rm -f "$_out" "$_out.collapsed" 2>/dev/null
    log "优选失败：结果为空，保留原有绑定表"
    return 1
  fi
  rm -f "$_out" 2>/dev/null

  # 人工池地址提到行首：测速出的「最快地址」在几分钟后可能整段被墙，
  # 而人工池里的地址是不同时刻都验证过的。只调整顺序，不删改任何地址，
  # 所以即使某天池子里的地址全失效，后面仍然跟着测速结果。
  if prioritize_manual_fallback "$_out.collapsed" > "$_out.pri" 2>/dev/null && [ -s "$_out.pri" ]; then
    mv -f "$_out.pri" "$_out.collapsed" 2>/dev/null
  fi
  rm -f "$_out.pri" 2>/dev/null

  mv -f "$_out.collapsed" "$RELAY_PINNED_IPS" 2>/dev/null ||
    { cp -f "$_out.collapsed" "$RELAY_PINNED_IPS"; rm -f "$_out.collapsed"; }
  chown 0:0 "$RELAY_PINNED_IPS" 2>/dev/null
  chmod 0644 "$RELAY_PINNED_IPS" 2>/dev/null

  date '+%Y-%m-%d %H:%M:%S' > "$OPTIMIZE_STAMP" 2>/dev/null
  tail -n 1 "$LOG_DIR/optimize.log" > "$OPTIMIZE_RESULT" 2>/dev/null

  _n="$(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_PINNED_IPS" 2>/dev/null | tr -d ' ')"
  [ -z "$_n" ] && _n=0
  _a="$(grep -vE '^[[:space:]]*(#|$)' "$RELAY_PINNED_IPS" 2>/dev/null | awk '{ c += NF - 1 } END { print c + 0 }')"
  log "优选完成：$_n 个域名 / $_a 个地址"
  return 0
}

# 重建绑定表（按当前模式走不同路径）。优选失败时退回严格绑定，
# 保证绑定表一定存在 —— 中继没有它会拒绝启动。
refresh_pinned_table() {
  if [ "$(conf_get HOSTS_OPTIMIZE 0)" = "1" ]; then
    if run_hosts_optimize; then
      build_relay_vhost >/dev/null 2>&1
      return 0
    fi
    log "优选未成功，退回按源严格绑定"
    build_relay_pinned_ips || return 1
    build_relay_vhost >/dev/null 2>&1
    return 0
  fi
  build_relay_pinned_ips || return 1
  build_relay_vhost >/dev/null 2>&1
  return 0
}

# 重建域名清单与绑定表（不涉及下载）
rebuild_tables() {
  sync_relay_domains || return 1
  refresh_pinned_table || return 1
  build_relay_allowlist >/dev/null 2>&1
  return 0
}

# 快速重建：不下载、不测速，只用当前本地源文件按顺序合成严格绑定表。
# WebUI 的「换源」「开关优选」先用它把可用状态立刻落地（几百毫秒内），
# 耗时的下载与测速交给后台任务，完成后再完整重建一次。
rebuild_tables_fast() {
  sync_relay_domains || return 1
  build_relay_pinned_ips || return 1
  build_relay_vhost >/dev/null 2>&1
  build_relay_allowlist >/dev/null 2>&1
  return 0
}

# 快速生效：快速重建 + 重启中继 + 强制重挂。
apply_fast() {
  rebuild_tables_fast || { log "快速重建失败"; return 1; }
  start_relay || log "警告：中继重启失败，GitHub 域名可能不可达"
  mount_hosts force || { log "挂载失败"; return 1; }
  return 0
}

# 重建派生表 + 挂载 + 重启中继，让当前配置完整生效。
# 源选择变更、开关切换、下载失败后的兜底都走这里。
apply_all() {
  rebuild_tables || { log "派生表重建失败"; return 1; }
  # 顺序很重要：先起中继，再写 hosts。
  # 回环地址分组要求每个 127.0.0.x 都已经在监听；反过来的话中间会出现
  # 「hosts 指向尚未监听的地址」的空窗，那几个域名直接连接被拒。
  # start_relay 发现某个地址没起来时会自愈回退成单一 127.0.0.1，
  # 此时 build_merged 看到分组表已被移走，自然会写回 127.0.0.1。
  start_relay || log "警告：中继重启失败，GitHub 域名可能不可达"
  # 必须 force：合并文件是原地写入（inode 不变），
  # 不强制重挂的话 netd 侧仍持着旧规则，表现为「换源/优选后解析没变」。
  mount_hosts force || { log "挂载失败"; return 1; }
  return 0
}

# ---- 同步中继域名清单 ----
# 域名清单同时是 hosts 里「指向 127.0.0.1」的来源和中继白名单的来源，
# 必须与绑定表同源，否则会出现「hosts 指向中继、中继却拒绝转发」。
#
# 这里改成【按当前选中的源重建】，不再「只增不删」：
# 源被取消选中或被删除后，它的域名若还留在清单里，就会指向 127.0.0.1
# 却没有绑定 IP —— 中继会直接关闭连接，表现为该域名彻底不可达。
sync_relay_domains() {
  _tmp="$RELAY_DOMAINS.new"
  {
    echo "# ============================================================"
    echo "#  中继域名清单（由选中源自动生成）"
    echo "#  来源：$(selected_sources | tr '\n' ' ')"
    echo "#  这些域名在 hosts 中指向 127.0.0.1，真实 IP 由绑定表提供。"
    echo "#  本文件同时是白名单来源，改动后需重启中继才生效。"
    echo "# ============================================================"
    emit_source_mappings | awk '{print $1}'
    # 内置补充域名同样要进白名单 —— 否则 hosts 把它们指向中继，
    # 中继却因「不在白名单」直接拒绝，域名反而从「直连不通」变成「必不通」。
    extra_domain_lines | awk '{print $1}'
    # 自定义附加规则里的域名也要纳入，否则自定义规则会被中继拦掉
    if [ "$(conf_get CUSTOM_HOSTS_ENABLE 1)" = "1" ] && [ -f "$CUSTOM_HOSTS" ]; then
      grep -vE '^[[:space:]]*(#|$)' "$CUSTOM_HOSTS" 2>/dev/null |
        awk '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ { for (i = 2; i <= NF; i++) if ($i != "") print $i }'
    fi
  } | sort -u > "$_tmp" 2>/dev/null

  [ -s "$_tmp" ] || { rm -f "$_tmp"; log "域名同步失败：结果为空（保留原清单）"; return 1; }

  _old_n=0
  [ -f "$RELAY_DOMAINS" ] && _old_n="$(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_DOMAINS" 2>/dev/null | tr -d ' ')"
  _new_n="$(grep -cvE '^[[:space:]]*(#|$)' "$_tmp" 2>/dev/null | tr -d ' ')"
  [ -z "$_old_n" ] && _old_n=0
  [ -z "$_new_n" ] && _new_n=0

  mv -f "$_tmp" "$RELAY_DOMAINS" 2>/dev/null || { cp -f "$_tmp" "$RELAY_DOMAINS"; rm -f "$_tmp"; }
  chown 0:0 "$RELAY_DOMAINS" 2>/dev/null
  chmod 0644 "$RELAY_DOMAINS" 2>/dev/null

  if [ "$_old_n" != "$_new_n" ]; then
    log "中继域名清单已同步：$_old_n -> $_new_n 个域名（需重启中继使白名单生效）"
  else
    log "中继域名清单已同步：$_new_n 个域名，无变化"
  fi
  return 0
}

# ---- 下载 ----
# 依次尝试一组 URL，成功返回 0。
# 成功时把实际命中的 URL 写入 $STATE_DIR/.src_hit，供调用方读取。
#
# 注意：不能用 echo 返回 URL —— log() 在 GH_VERBOSE 非空时会写 stdout，
# 命令替换会把日志行一起吃进返回值。用状态文件传递才干净。
# 用法：fetch_from_sources <URL列表> <输出文件> <校验标记> <源ID>
fetch_from_sources() {
  _list="$1"
  _dest="$2"
  _marker="$3"
  _label="$4"
  _tmp="$HOSTS_DIR/.download.tmp"
  _hit="$STATE_DIR/.src_hit"

  rm -f "$_hit" 2>/dev/null

  for _src in $_list; do
    [ -z "$_src" ] && continue
    log "[$_label] 尝试源：$_src"
    rm -f "$_tmp"

    if ! download_url "$_src" "$_tmp"; then
      log "  下载失败"
      continue
    fi

    _err="$(validate_hosts "$_tmp" "$_marker")"
    if [ -n "$_err" ]; then
      log "  校验未通过：$_err"
      continue
    fi

    if [ -f "$_dest" ] && cmp -s "$_tmp" "$_dest" 2>/dev/null; then
      log "  内容与本地一致，无需替换"
      rm -f "$_tmp"
      echo "$_src" > "$_hit" 2>/dev/null
      return 0
    fi

    cp -f "$_tmp" "$_dest" 2>/dev/null || { log "  写入失败"; continue; }
    chown 0:0 "$_dest" 2>/dev/null
    chmod 0644 "$_dest" 2>/dev/null
    _n="$(grep -cE '^[[:space:]]*[0-9]{1,3}(\.[0-9]{1,3}){3}[[:space:]]+' "$_dest" 2>/dev/null | tr -d ' ')"
    log "  更新成功，共 $_n 条记录"
    rm -f "$_tmp"
    echo "$_src" > "$_hit" 2>/dev/null
    return 0
  done

  rm -f "$_tmp" 2>/dev/null
  return 1
}

# ---- 自定义源增删 ----
# 用法：add_custom_source <名称> <URL列表>
# 返回值 0=成功；失败时 echo 原因。
add_custom_source() {
  _name="$1"
  _urls="$2"
  [ -n "$_name" ] || { echo "名称不能为空"; return 1; }
  [ -n "$_urls" ] || { echo "URL 不能为空"; return 1; }

  # URL 必须是 http(s)，且不能含会破坏字段分隔的字符
  for _u in $_urls; do
    case "$_u" in
      http://*|https://*) : ;;
      *) echo "URL 必须以 http:// 或 https:// 开头：$_u"; return 1 ;;
    esac
    case "$_u" in
      *"|"*) echo "URL 不能包含 | 字符：$_u"; return 1 ;;
    esac
  done
  case "$_name" in
    *"|"*) echo "名称不能包含 | 字符"; return 1 ;;
  esac

  # 生成不冲突的 ID
  _n=1
  while [ "$_n" -le 99 ]; do
    _id="custom$_n"
    source_exists "$_id" || break
    _n=$((_n + 1))
  done
  if source_exists "$_id"; then
    echo "自定义源数量已达上限（99）"
    return 1
  fi

  printf '%s|%s|-|%s|custom\n' "$_id" "$_name" "$_urls" >> "$SOURCES_FILE" 2>/dev/null || {
    echo "写入 $SOURCES_FILE 失败"; return 1;
  }
  chown 0:0 "$SOURCES_FILE" 2>/dev/null
  chmod 0644 "$SOURCES_FILE" 2>/dev/null
  echo "$_id"
  return 0
}

# 用法：del_custom_source <ID>
del_custom_source() {
  _id="$1"
  [ -n "$_id" ] || { echo "缺少源 ID"; return 1; }
  source_exists "$_id" || { echo "源不存在：$_id"; return 1; }
  if [ "$(source_kind "$_id")" = "builtin" ]; then
    echo "内置源不可删除：$_id"
    return 1
  fi

  _tmp="$SOURCES_FILE.tmp"
  # 注释行原样保留，只剔除目标源那一行
  awk -F'|' -v id="$_id" '
    /^[[:space:]]*(#|$)/ { print; next }
    { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $1); if ($1 != id) print }
  ' "$SOURCES_FILE" 2>/dev/null > "$_tmp"
  [ -s "$_tmp" ] || { rm -f "$_tmp"; echo "重写 $SOURCES_FILE 失败"; return 1; }
  mv -f "$_tmp" "$SOURCES_FILE" 2>/dev/null || { cp -f "$_tmp" "$SOURCES_FILE"; rm -f "$_tmp"; }
  chown 0:0 "$SOURCES_FILE" 2>/dev/null
  chmod 0644 "$SOURCES_FILE" 2>/dev/null

  # 数据文件一并清掉，避免残留的旧 IP 被误用
  rm -f "$(source_file "$_id")" 2>/dev/null
  return 0
}
