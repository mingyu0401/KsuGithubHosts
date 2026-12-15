#!/system/bin/sh
# ============================================================
#  更新脚本：按源注册表拉取最新 GitHub hosts 规则
#
#  源定义在 conf/sources.prop（内置四个源 + WebUI 添加的自定义源）。
#  只下载【当前选中的源】：
#    默认模式        只下载 ACTIVE_SOURCE 这一个
#    hosts 优选模式  下载 SELECTED_SOURCES 里的全部
#
#  产物：
#    hosts/src_<ID>.txt          各源原始规则
#    hosts/relay_domains.txt     域名清单（同时是白名单来源）
#    hosts/relay_candidates.txt  候选表（域名 IP）
#    hosts/relay_pinned_ips.txt  绑定表（中继唯一上游来源）
# ============================================================

MODID="github_hosts_boost"
# 本脚本位于 lib/ 下，$0 推导会得到 lib 目录，故直接用规范路径
for _c in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
done
[ -z "$MODDIR" ] && MODDIR="${0%/*}/.."
. "$MODDIR/lib/common.sh"

# fetch_from_sources 定义在 lib/sources.sh（WebUI 添加自定义源时也要用）

do_update() {
  _force="$1"
  log_rotate
  log "===== 开始更新（force=$_force）====="

  if [ "$(conf_get UPDATE_ENABLE 1)" != "1" ] && [ "$_force" != "1" ]; then
    log "UPDATE_ENABLE 不为 1，跳过"
    return 0
  fi

  # 先把源选择收敛成自洽状态：
  # 默认模式只允许一个源，优选模式允许多个但至少一个。
  enforce_source_selection || { log "源选择收敛失败，中止更新"; return 1; }

  _sel="$(selected_sources)"
  if [ -z "$_sel" ]; then
    log "没有任何选中的源，中止更新"
    return 1
  fi
  log "当前生效源：$(echo "$_sel" | tr '\n' ' ')"

  _ok=0
  _hit_all=""
  _local_only=""
  _min_rec="$(conf_get MIN_ENTRY_COUNT 20)"
  for _id in $_sel; do
    _urls="$(source_urls "$_id")"
    _marker="$(source_marker "$_id")"
    _dest="$(source_file "$_id")"
    [ -z "$_marker" ] && _marker="-"

    if [ -z "$_urls" ]; then
      # 注册表里读不到 URL。内置源必然带 URL，所以这属于异常。
      # 不能让整次更新因此失败：本地已有数据仍然可以用来重建派生表，
      # 否则一次取字段失败就等于「更新失败、规则不动」，用户只会看到误导性的报错。
      _rec="$(source_records "$_id")"
      _ln="$(source_line "$_id")"
      log "[$_id] 注册表里没有读到 URL（异常）"
      log "      诊断：行长度=${#_ln} 字段数=$(source_field_count "$_id") 注册表=$SOURCES_FILE"
      log "      诊断：原始行 [$_ln]"
      if [ -f "$_dest" ] && [ "$_rec" -ge "$_min_rec" ] 2>/dev/null; then
        log "[$_id] 改用本地已有数据继续（$_rec 条）"
        _ok=1
        _local_only="$_local_only $_id"
      else
        log "[$_id] 本地也没有可用数据，跳过该源"
      fi
      continue
    fi

    if fetch_from_sources "$_urls" "$_dest" "$_marker" "$_id"; then
      _ok=1
      _hit="$(cat "$STATE_DIR/.src_hit" 2>/dev/null)"
      _hit_all="$_hit_all $_id"
      [ -n "$_hit" ] && echo "$_hit" > "$STATE_DIR/last_source_$_id" 2>/dev/null
    else
      log "[$_id] 所有 URL 均失败"
    fi
  done
  rm -f "$STATE_DIR/.src_hit" 2>/dev/null

  if [ "$_ok" != "1" ]; then
    log "所有选中源均不可用（既没有可用 URL，也没有本地数据），保留本地既有规则"
    return 1
  fi

  _hit_all="$(echo "$_hit_all" | sed 's/^ *//; s/ *$//')"
  _local_only="$(echo "$_local_only" | sed 's/^ *//; s/ *$//')"
  [ -n "$_local_only" ] && log "以下源本次沿用本地数据：$_local_only"
  mark_updated "$_hit_all"

  # ---- 重建派生表并生效 ----
  # 域名清单必须与绑定表同源：hosts 指向 127.0.0.1 的域名若没有绑定 IP，
  # 中继会直接关闭连接，表现为该域名彻底不可达。
  # 绑定表也必须跟着重建 —— 不重建的话中继会继续用昨天的 IP，
  # 而它没有选优能力，IP 失效就是彻底不可达。
  # 优选模式在这里跑测速（这是「源自动更新后」「手动更新后」两个触发点）。
  apply_all || { log "===== 更新完成但生效失败 ====="; return 1; }

  log "===== 更新完成 ====="
  return 0
}

# 直接运行时执行一次强制更新
do_update "1"
