#!/system/bin/sh
MODDIR=${MODDIR:-${0%/*}/..}
. "$MODDIR/lib/common.sh"
umask 077

action="$1"
id="$2"
case "$id" in ''|*[!a-zA-Z0-9_-]*) exit 2 ;; esac
[ "${#id}" -le 64 ] || exit 2
base="$STATE_DIR/diagnostics"
dir="$base/$id"

case "$action" in
  start)
    mkdir -p "$base" || exit 1
    now="$(date +%s)"
    for old in "$base"/*; do
      [ -d "$old" ] || continue
      [ -f "$old/result" ] || continue
      stamp="$(stat -c %Y "$old/result" 2>/dev/null)"
      case "$stamp" in ''|*[!0-9]*) continue ;; esac
      [ "$((now - stamp))" -gt 600 ] && rm -rf "$old"
    done
    mkdir "$dir" || exit 1
    printf '%s\n' "${3:-null}" > "$dir/connectivity.json" || exit 1
    if command -v setsid >/dev/null 2>&1; then
      setsid sh "$0" run "$id" </dev/null >/dev/null 2>&1 &
    else
      nohup sh "$0" run "$id" </dev/null >/dev/null 2>&1 &
    fi
    echo started
    ;;
  read)
    [ -d "$dir" ] || { echo expired; exit 0; }
    if [ -f "$dir/result" ]; then
      cat "$dir/result"
      rm -rf "$dir"
    else
      echo running
    fi
    ;;
  run)
    [ -d "$dir" ] || exit 1
    finish() {
      printf '%s\n%s\n' "$1" "$2" > "$dir/result.tmp"
      mv -f "$dir/result.tmp" "$dir/result"
    }
    if ! sh "$MODDIR/webroot/health.sh" > "$dir/health.json" 2>"$dir/error"; then
      finish failed "采集模块状态失败"
      exit 1
    fi
    {
      printf 'ACTIVE_SOURCE=%s\n' "$(conf_get ACTIVE_SOURCE '')"
      printf 'SELECTED_SOURCES=%s\n' "$(conf_get SELECTED_SOURCES '')"
    } > "$dir/selection.txt"
    if path="$("$MODDIR/bin/access_relay" -diagnostics-dir "$MODDIR" -diagnostics-state "$dir" -diagnostics-output /sdcard/Download 2>"$dir/error")"; then
      finish done "$path"
    else
      finish failed "$(cat "$dir/error")"
    fi
    ;;
  *) exit 2 ;;
esac
