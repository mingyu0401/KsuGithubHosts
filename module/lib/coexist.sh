#!/system/bin/sh
# ============================================================
#  与去广告模块共存（叠加模式）
#
#  背景：
#    多个 hosts 模块都 bind 挂载 /system/etc/hosts，后挂载的会覆盖先挂载的。
#    去广告模块（GGAT_10007）在 post-fs-data 阶段挂载 1.7 万条规则，
#    若本模块直接挂载会把它整个顶掉 —— 去广告失效；
#    若不挂载则 GitHub 加速失效。
#
#  方案：晚加载 + 内容叠加
#    1. 等去广告模块先完成挂载（service 阶段 + 轮询等待）
#    2. 读取「当前 /system/etc/hosts 的实际内容」作为基底
#       —— 注意不是读它的源文件，因为去广告模块可能按包名动态改写
#    3. 在基底上追加本模块的中继规则
#    4. bind 挂载合并结果
#
#  效果：去广告的 1.7 万条规则原样保留，GitHub 域名额外指向本地中继。
#  两边互不覆盖，功能同时生效。
#
#  与 COEXIST_MODE=replace 的区别：
#    replace = 独占挂载（本模块的规则 + 系统原始 hosts），会顶掉去广告
#    merge   = 叠加挂载（去广告当前生效内容 + 本模块规则），两者共存
# ============================================================

# ---- 检测是否存在其他 hosts 模块 ----
# 返回值：0=存在，1=不存在
detect_other_hosts_module() {
  _self="$MODID"
  for _d in /data/adb/modules/*; do
    [ -d "$_d" ] || continue
    _id="${_d##*/}"
    [ "$_id" = "$_self" ] && continue
    # 跳过已禁用或待移除的模块
    [ -e "$_d/disable" ] && continue
    [ -e "$_d/remove" ] && continue
    # 跳过 KSU 的占位空目录（无 module.prop）
    [ -f "$_d/module.prop" ] || continue
    # 判断该模块是否管理 hosts：含 system/etc/hosts，或目录内有 hosts 源文件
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

# ---- 等待其他模块完成挂载 ----
# 去广告模块在 post-fs-data 挂载，但它的 mod/*.sh 会在 service 阶段
# 再次挂载（按包名动态改写），因此需要等到内容稳定后再叠加。
wait_other_module_settled() {
  _timeout="${1:-60}"
  _i=0
  _last=""
  _stable=0
  while [ "$_i" -lt "$_timeout" ]; do
    # 以「生效 hosts 的有效行数」作为内容指纹
    _cur="$(grep -cvE '^[[:space:]]*(#|$)' "$SYS_HOSTS" 2>/dev/null)"
    [ -z "$_cur" ] && _cur=0
    if [ "$_cur" = "$_last" ] && [ "$_cur" != "0" ]; then
      _stable=$((_stable + 1))
      # 连续 3 次（6 秒）内容不变，视为已稳定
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

# ---- 生成叠加模式的合并文件 ----
# 用法：build_merged_overlay
# 与 build_merged 的区别：基底是「当前生效的 hosts 内容」而非系统原始备份。
build_merged_overlay() {
  _out="$MERGED_HOSTS"
  _tmp="$_out.tmp"

  _relay_on=0
  [ "$(conf_get RELAY_ENABLE 1)" = "1" ] && [ -f "$RELAY_DOMAINS" ] && _relay_on=1
  _rd=""
  if [ "$_relay_on" = "1" ]; then
    _rd="$(grep -vE '^[[:space:]]*(#|$)' "$RELAY_DOMAINS" 2>/dev/null | awk '{print $NF}')"
  fi

  # 基底：当前生效的 hosts（已含去广告规则）
  # 若当前未被任何模块挂载，则退化为系统原始备份
  _base="$_out.base"
  if is_hosts_mounted "$SYS_HOSTS"; then
    cat "$SYS_HOSTS" > "$_base" 2>/dev/null
    log "叠加模式：基底取自当前生效 hosts"
  elif [ -f "$SYSTEM_BAK" ]; then
    cp -f "$SYSTEM_BAK" "$_base" 2>/dev/null
    log "叠加模式：基底取自系统原始备份"
  else
    printf '127.0.0.1\tlocalhost\n::1\tip6-localhost\n' > "$_base" 2>/dev/null
    log "叠加模式：使用最小基底"
  fi
  [ -s "$_base" ] || { log "叠加失败：基底为空"; return 1; }

  {
    echo "# ================================================"
    echo "#  由模块 $MODID 生成（叠加模式），请勿直接编辑"
    echo "#  覆盖方式：mount --bind（不修改系统分区）"
    echo "#  基底来源：$(is_hosts_mounted "$SYS_HOSTS" && echo "其他 hosts 模块的生效内容" || echo "系统原始 hosts")"
    echo "#  生成时间：$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
    echo "# ================================================"
    echo ""
    echo "# ---- 基底（其他模块 / 系统原始规则，原样保留）----"
    cat "$_base"
    echo ""
    echo "# ---- 本模块追加的规则（置于基底之后）----"
  } > "$_tmp" 2>/dev/null

  {
    # 中继规则
    if [ -n "$_rd" ]; then
      echo "$_rd" | while read -r _d; do
        [ -n "$_d" ] && printf '127.0.0.1\t%s\n' "$_d"
      done
    fi
    # 自定义规则
    if [ "$(conf_get CUSTOM_HOSTS_ENABLE 1)" = "1" ] && [ -f "$CUSTOM_HOSTS" ]; then
      grep -vE '^[[:space:]]*(#|$)' "$CUSTOM_HOSTS" 2>/dev/null
    fi
  } >> "$_tmp" 2>/dev/null

  rm -f "$_base" 2>/dev/null
  [ -s "$_tmp" ] || { rm -f "$_tmp"; log "叠加失败：结果为空"; return 1; }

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

  log "叠加完成：共 $(grep -cvE '^[[:space:]]*(#|$)' "$_out" 2>/dev/null) 条有效记录"
  return 0
}

# ---- 同步中继域名清单 ----
# 从上游 hosts 提取域名并并入 relay_domains.txt，保证新域名自动获得加速。
# 只增不删：用户可能手工加了自定义域名，删除会破坏其配置。
# 域名白名单会在中继下次启动时由 relay_domains.txt 重新生成。
sync_relay_domains() {
  [ -f "$GITHUB_HOSTS" ] || { log "域名同步跳过：缺少上游规则文件"; return 1; }

  _new="$RELAY_DOMAINS.new"
  {
    echo "# ============================================================"
    echo "#  中继模式域名清单（由上游 ineo6/hosts 自动同步）"
    echo "#  中继启用时这些域名在 hosts 中指向 127.0.0.1，"
    echo "#  真实 IP 由本地中继用 DoH 实时解析。"
    echo "#  本文件同时是白名单来源，改动后需重启中继才生效。"
    echo "# ============================================================"
    # 上游域名（取第二字段）
    grep -vE '^[[:space:]]*(#|$)' "$GITHUB_HOSTS" 2>/dev/null | awk '{print $2}' | grep -vE '^$'
    # 保留已有的额外域名（上游没有的），避免丢失手工配置
    if [ -f "$RELAY_DOMAINS" ]; then
      grep -vE '^[[:space:]]*(#|$)' "$RELAY_DOMAINS" 2>/dev/null | awk '{print $NF}' | grep -vE '^$'
    fi
  } | sort -u | awk '
    /^#/ { print; next }
    { print }
  ' > "$_new" 2>/dev/null

  [ -s "$_new" ] || { rm -f "$_new"; log "域名同步失败：结果为空"; return 1; }

  # 统计变化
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
