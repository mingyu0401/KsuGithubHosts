#!/system/bin/sh
# ============================================================
#  更新脚本：从 ineo6/hosts 拉取最新 GitHub hosts 规则
#  多源 fallback + 内容校验 + 失败保留旧规则
# ============================================================

MODID="github_hosts_boost"
# 本脚本位于 lib/ 下，$0 推导会得到 lib 目录，故直接用规范路径
for _c in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -f "$_c/module.prop" ] && { MODDIR="$_c"; break; }
done
[ -z "$MODDIR" ] && MODDIR="${0%/*}/.."
. "$MODDIR/lib/common.sh"

# ---- 下载源（按顺序尝试）----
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

do_update() {
  _force="$1"
  log_rotate
  log "===== 开始更新（force=$_force）====="

  if [ "$(conf_get UPDATE_ENABLE 1)" != "1" ] && [ "$_force" != "1" ]; then
    log "UPDATE_ENABLE 不为 1，跳过"
    return 0
  fi

  _tmp="$HOSTS_DIR/.download.tmp"
  _ok=0

  for _src in $SOURCES; do
    [ -z "$_src" ] && continue
    log "尝试源：$_src"
    rm -f "$_tmp"

    if ! download_url "$_src" "$_tmp"; then
      log "  下载失败"
      continue
    fi

    _err="$(validate_hosts "$_tmp")"
    if [ -n "$_err" ]; then
      log "  校验未通过：$_err"
      continue
    fi

    # 与现有规则比对，相同则不重写文件但仍刷新时间戳
    if [ -f "$GITHUB_HOSTS" ] && cmp -s "$_tmp" "$GITHUB_HOSTS" 2>/dev/null; then
      log "  内容与本地一致，无需替换"
      mark_updated "$_src"
      _ok=1
      rm -f "$_tmp"
      break
    fi

    cp -f "$_tmp" "$GITHUB_HOSTS" 2>/dev/null || { log "  写入失败"; continue; }
    chown 0:0 "$GITHUB_HOSTS" 2>/dev/null
    chmod 0644 "$GITHUB_HOSTS" 2>/dev/null
    _n="$(grep -cE '^[[:space:]]*[0-9]{1,3}(\.[0-9]{1,3}){3}[[:space:]]+' "$GITHUB_HOSTS" 2>/dev/null | tr -d ' ')"
    log "  更新成功，共 $_n 条记录"
    mark_updated "$_src"
    _ok=1
    rm -f "$_tmp"
    break
  done

  rm -f "$_tmp" 2>/dev/null

  if [ "$_ok" != "1" ]; then
    log "所有源均失败，保留本地既有规则"
    return 1
  fi

  # ---- 同步中继域名清单 ----
  # 上游新增域名时，中继清单与白名单必须同步跟进，
  # 否则新域名会缺少加速（甚至因 hosts 指向中继但白名单拒绝而不可达）。
  sync_relay_domains

  # 重新合并并挂载
  mount_hosts || { log "重新挂载失败"; return 1; }

  log "===== 更新完成 ====="
  return 0
}

# 直接运行时执行一次强制更新
do_update "1"
