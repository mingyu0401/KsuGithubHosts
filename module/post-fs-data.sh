#!/system/bin/sh
# ============================================================
#  post-fs-data：开机早期挂载 hosts
#  仅使用 mount --bind，不写系统分区、不动分区镜像
# ============================================================

MODDIR=${0%/*}
. "$MODDIR/lib/common.sh"

# 备份系统原始 hosts（仅首次）
backup_system_hosts

# 生成合并文件并挂载
if build_merged; then
  if mount_hosts; then
    # 挂载后自检：确认 netd 实际能读到（上下文正确）
    _probe="$(ping -c 1 -W 2 github.com 2>&1 | head -1 | sed -E 's/.*\(([0-9.]+)\).*/\1/')"
    case "$_probe" in
      127.0.0.1|"")
        log "警告：挂载完成但 github.com 解析为 [$_probe]，netd 可能未读到新 hosts"
        ;;
      *)
        log "自检通过：github.com -> $_probe"
        ;;
    esac
  fi
fi
