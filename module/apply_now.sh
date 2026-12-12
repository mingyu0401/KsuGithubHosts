#!/system/bin/sh
# ============================================================
#  免重启立即生效脚本
#  用法（在设备 root shell 中）：
#    sh /data/adb/modules/github_hosts_boost/apply_now.sh
#  作用：启动中继、生成合并 hosts 并 bind 挂载，不重启设备
# ============================================================

MODDIR="${0%/*}"
[ "$MODDIR" = "$0" ] && MODDIR="."
. "$MODDIR/lib/common.sh"

chmod 0755 "$MODDIR/bin/access_relay" 2>/dev/null

# 旧代码守护进程必须先清掉：它内存里还是旧的 MERGED_HOSTS 路径，
# 下面刚挂好的东西会在 20 秒内被它改回 /data/adb（应用读不到）。
prune_stale_daemons

echo "=== GitHub Hosts 加速：免重启应用 ==="

# ---- 中继必须先启动 ----
# hosts 会把域名指向 127.0.0.1，中继未起时所有请求都会失败。
if [ "$(conf_get RELAY_ENABLE 1)" = "1" ]; then
  echo ""
  echo "[1/3] 启动本地中继 ..."
  # 中继只认绑定表，缺表会拒绝启动。先用本地源文件重建，不够再拉一次源。
  if [ ! -s "$RELAY_PINNED_IPS" ]; then
    echo "      绑定表缺失，正在重建 ..."
    enforce_source_selection >/dev/null 2>&1
    refresh_pinned_table >/dev/null 2>&1
  fi
  if [ ! -s "$RELAY_PINNED_IPS" ]; then
    echo "      本地源文件不可用，执行一次更新 ..."
    sh "$MODDIR/lib/update.sh" >/dev/null 2>&1
  fi
  if start_relay; then
    echo "      中继已启动，监听 $(conf_get RELAY_HTTP 127.0.0.1:80) / $(conf_get RELAY_HTTPS 127.0.0.1:443)"
    echo "      绑定表 $(grep -cvE '^[[:space:]]*(#|$)' "$RELAY_PINNED_IPS" 2>/dev/null | tr -d ' ') 条（$([ "$(conf_get HOSTS_OPTIMIZE 0)" = "1" ] && echo "优选模式" || echo "默认模式")）"
    if relay_selftest api.github.com; then
      echo "      自检通过：api.github.com 经中继可达"
    else
      echo "      [警告] 中继自检失败，可能影响访问，详见 $RELAY_LOG"
    fi
  else
    echo "      [失败] 中继启动失败，详见 $LOG_FILE"
    echo "      建议把 conf/config.prop 中 RELAY_ENABLE 改为 0 以回退到直连模式"
    exit 1
  fi
else
  echo ""
  echo "[1/3] 中继已禁用（RELAY_ENABLE=0），使用 hosts 直连模式"
fi

echo ""
echo "[2/3] 生成合并 hosts ..."
backup_system_hosts
# 注意：不要在这里直接调 build_merged。
# 合并策略（叠加 / 独占）必须由 mount_hosts 统一判定 ——
# 若此处先按独占模式写一次，会绕过共存检测并可能写坏其他模块的规则文件。

echo ""
echo "[3/3] 挂载 ..."
if mount_hosts force; then
  echo "[成功] hosts 已覆盖生效（未重启）"
  echo ""
  echo "当前生效记录数：$(grep -cE '^[[:space:]]*[0-9]{1,3}(\.[0-9]{1,3}){3}[[:space:]]+' "$SYS_HOSTS" 2>/dev/null | tr -d ' ')"
  echo ""
  echo "解析验证："
  for d in github.com raw.githubusercontent.com codeload.github.com api.github.com; do
    printf "  %-32s " "$d"
    ping -c 1 -W 2 "$d" 2>&1 | head -1 | awk '{print $3}'
  done
  if [ "$(conf_get RELAY_ENABLE 1)" = "1" ]; then
    echo ""
    echo "  （中继模式下解析到 127.0.0.1 属于正常，真实 IP 由中继按绑定表转发）"
  fi
else
  echo "[失败] 挂载失败，详见 $LOG_FILE"
  exit 1
fi

echo ""
echo "[守护] 校验守护进程 ..."
if ensure_daemon; then
  echo "      运行中（PID $(cat "$PID_FILE" 2>/dev/null)，代码指纹 $(daemon_build_id | cut -c1-8)）"
  _src="$(hosts_mount_source)"
  case "$_src" in
    */$MODID/*|*/github_hosts_boost/*) echo "      挂载源：$_src" ;;
    "") echo "      挂载源：（未读到，可能未挂载）" ;;
    *)  echo "      [警告] 挂载源不在本模块目录下：$_src" ;;
  esac
else
  echo "      [警告] 守护进程未能启动，自动更新与挂载自愈将不可用"
fi
