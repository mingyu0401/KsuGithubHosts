#!/system/bin/sh
# ============================================================
#  更新脚本：拉取最新 GitHub hosts 规则（双源）
#
#  源一：ineo6/hosts        —— 域名覆盖广，作为主源
#  源二：521xueweihan/GitHub520 —— IP 经人工/脚本验证，作为静态候选池
#
#  两个源互相独立：任一成功即视为更新成功，全部失败才保留本地旧规则。
#  产物：
#    hosts/github_hosts.txt     源一原始规则
#    hosts/github520_hosts.txt  源二原始规则
#    hosts/relay_domains.txt   域名清单（两源并集，只增不删）
#    hosts/relay_seed_ips.txt  中继静态候选 IP（域名 -> IP 映射）
# ============================================================

MODID="github_hosts_boost"
# 本脚本位于 lib/ 下，$0 推导会得到 lib 目录，故直接用规范路径
for _c in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
done
[ -z "$MODDIR" ] && MODDIR="${0%/*}/.."
. "$MODDIR/lib/common.sh"

# ---- 源一：ineo6/hosts ----
# 主源为用户指定的 ineo6/hosts 仓库 raw 地址
# 备用源为 jsDelivr CDN（本机实测 raw.githubusercontent.com 存在 TLS 重置）
SOURCES="
https://raw.githubusercontent.com/ineo6/hosts/master/hosts
https://fastly.jsdelivr.net/gh/ineo6/hosts@master/hosts
https://gcore.jsdelivr.net/gh/ineo6/hosts@master/hosts
https://cdn.jsdelivr.net/gh/ineo6/hosts@master/hosts
https://github.com/ineo6/hosts/raw/master/hosts
https://gitlab.com/ineo6/hosts/-/raw/master/hosts
"

# ---- 源二：521xueweihan/GitHub520 ----
# 该项目的 IP 经过验证，对国内网络更友好；主要价值是给中继提供静态候选 IP。
# 官方更新地址是 raw.hellogithub.com（见其 hosts 文件内的 Update url）。
SOURCES_520="
https://raw.hellogithub.com/hosts
https://raw.githubusercontent.com/521xueweihan/GitHub520/main/hosts
https://fastly.jsdelivr.net/gh/521xueweihan/GitHub520@main/hosts
https://gcore.jsdelivr.net/gh/521xueweihan/GitHub520@main/hosts
https://github.com/521xueweihan/GitHub520/raw/main/hosts
"

# ---- 依次尝试一组源，成功返回 0 ----
# 成功时把实际命中的 URL 写入 $STATE_DIR/.src_hit，供调用方读取。
#
# 注意：不能用 echo 返回 URL —— log() 在 GH_VERBOSE 非空时会写 stdout，
# 命令替换会把日志行一起吃进返回值。用状态文件传递才干净。
# 用法：fetch_from_sources <源列表> <输出文件> <标记> <源名称>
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

do_update() {
  _force="$1"
  log_rotate
  log "===== 开始更新（force=$_force）====="

  if [ "$(conf_get UPDATE_ENABLE 1)" != "1" ] && [ "$_force" != "1" ]; then
    log "UPDATE_ENABLE 不为 1，跳过"
    return 0
  fi

  _ok=0

  # ---- 源一 ----
  if [ "$(conf_get SOURCE1_ENABLE 1)" = "1" ]; then
    if fetch_from_sources "$SOURCES" "$GITHUB_HOSTS" "GitHub Host Start" "源一"; then
      _ok=1
      _src1="$(cat "$STATE_DIR/.src_hit" 2>/dev/null)"
      [ -n "$_src1" ] && mark_updated "$_src1"
    else
      log "[源一] 所有源均失败"
    fi
  else
    log "SOURCE1_ENABLE 不为 1，跳过源一"
  fi

  # ---- 源二 ----
  if [ "$(conf_get SOURCE2_ENABLE 1)" = "1" ]; then
    if fetch_from_sources "$SOURCES_520" "$GH520_HOSTS" "GitHub520 Host Start" "源二"; then
      _ok=1
      _src2="$(cat "$STATE_DIR/.src_hit" 2>/dev/null)"
      [ -n "$_src2" ] && echo "$_src2" > "$STATE_DIR/last_source_520" 2>/dev/null
    else
      log "[源二] 所有源均失败"
    fi
  else
    log "SOURCE2_ENABLE 不为 1，跳过源二"
  fi

  rm -f "$STATE_DIR/.src_hit" 2>/dev/null

  if [ "$_ok" != "1" ]; then
    log "两个源均失败，保留本地既有规则"
    return 1
  fi

  # ---- 同步中继域名清单 ----
  # 上游新增域名时，中继清单与白名单必须同步跟进，
  # 否则新域名会缺少加速（甚至因 hosts 指向中继但白名单拒绝而不可达）。
  sync_relay_domains

  # ---- 生成中继静态候选 IP ----
  # 中继模式剔除了 hosts 里的真实 IP（全部指向 127.0.0.1），
  # 真实 IP 靠中继自己用 DoH/UDP 解析。DoH 全超时或被污染时就没有候选可用，
  # 这份静态池就是兜底 —— 尤其源二的 IP 是经过验证的。
  build_relay_seed_ips

  # ---- 生成非优选严格绑定表 ----
  # 源更新后绑定表会过期，必须跟着重建。不重建的话，非优选模式会继续
  # 用昨天的 IP —— 而它没有选优能力，IP 失效就是彻底不可达。
  if [ "$(conf_get RELAY_NONOPTIMAL 0)" = "1" ]; then
    build_relay_pinned_ips || log "警告：严格绑定表重建失败，非优选模式可能使用过期 IP"
  fi

  # 重新合并并挂载
  mount_hosts || { log "重新挂载失败"; return 1; }

  # ---- 重启中继，让新的白名单与静态池生效 ----
  # 白名单和 seed 都是中继启动时读进内存的，只重建文件不会生效。
  # 不重启的话：上游新增的域名会被中继拒绝（hosts 已指向 127.0.0.1 却无人转发，
  # 表现为该域名完全不可达），新增的静态候选也用不上。
  #
  # start_relay 内部会先清掉旧实例并校验参数，参数与配置不一致时也会重启，
  # 因此这里不需要再手动 stop + sleep。
  log "重启中继以应用新的白名单与静态候选"
  start_relay || log "警告：中继重启失败，GitHub 域名可能不可达"

  log "===== 更新完成 ====="
  return 0
}

# 直接运行时执行一次强制更新
do_update "1"
