#!/system/bin/sh
# One short test round, requested only by an open WebUI. Network I/O runs
# outside ksu.exec so the WebUI bridge never waits for a network timeout.
MODDIR=${MODDIR:-${0%/*}/..}
. "$MODDIR/lib/common.sh"

action="$1"
round="$2"
case "$round" in
  ''|*[!a-zA-Z0-9_-]*) exit 2 ;;
esac
[ "${#round}" -le 64 ] || exit 2
base="$STATE_DIR/connectivity"
dir="$base/round-$round"
umask 077

case "$action" in
  start)
    [ -n "$CURL_BIN" ] || { echo "curl unavailable" >&2; exit 1; }
    mkdir -p "$base" || exit 1
    # Clean abandoned results from previous WebUI sessions. Active rounds
    # expire in seconds, so directories older than three minutes are safe.
    now="$(date +%s)"
    for old in "$base"/round-*; do
      [ -d "$old" ] || continue
      age="$(stat -c %Y "$old" 2>/dev/null)"
      case "$age" in ''|*[!0-9]*) continue ;; esac
      [ "$((now - age))" -gt 180 ] && rm -rf "$old"
    done
    mkdir "$dir" || exit 1
    touch "$dir/lease" || { rmdir "$dir"; exit 1; }
    if command -v setsid >/dev/null 2>&1; then
      setsid sh "$0" run "$round" </dev/null >/dev/null 2>&1 &
    else
      nohup sh "$0" run "$round" </dev/null >/dev/null 2>&1 &
    fi
    echo started
    ;;
  read)
    [ -d "$dir" ] || { echo expired; exit 0; }
    touch "$dir/lease"
    status=running
    [ -f "$dir/done" ] && status=done
    echo "$status"
    # curl emits a newline-terminated record only after each request.
    for result in "$dir"/*.result; do
      [ -s "$result" ] && cat "$result"
    done
    [ "$status" = done ] && rm -rf "$dir"
    exit 0
    ;;
  stop)
    [ -d "$dir" ] || exit 0
    if [ -f "$dir/done" ]; then
      rm -rf "$dir"
    else
      touch "$dir/stop"
    fi
    ;;
  run)
    [ -d "$dir" ] || exit 0
    pids=""
    cancel_round() {
      [ -n "$pids" ] && kill $pids 2>/dev/null
      wait 2>/dev/null
      rm -rf "$dir"
      exit 0
    }
    trap cancel_round HUP INT TERM
    [ ! -f "$dir/stop" ] || cancel_round

    # Use the normal system hosts/resolver and disable proxy configuration.
    # HEAD only, no redirects, normal certificate verification.
    while IFS='|' read -r key url; do
      "$CURL_BIN" -q --noproxy '*' --silent --head --connect-timeout 18 --max-time 26 \
        -o /dev/null -w "$key|%{http_code}|%{time_starttransfer}|%{time_total}|%{remote_ip}\n" \
        "$url" > "$dir/$key.result" 2>/dev/null &
      pids="$pids $!"
    done <<'ENDPOINTS'
github|https://github.com/
api|https://api.github.com/
raw|https://raw.githubusercontent.com/
codeload|https://codeload.github.com/
avatars|https://avatars.githubusercontent.com/
release|https://release-assets.githubusercontent.com/
ENDPOINTS
    while [ -n "$pids" ]; do
      [ ! -f "$dir/stop" ] || cancel_round
      lease="$(stat -c %Y "$dir/lease" 2>/dev/null)"
      case "$lease" in ''|*[!0-9]*) cancel_round ;; esac
      [ "$(($(date +%s) - lease))" -le 6 ] || cancel_round
      active=""
      for pid in $pids; do
        if kill -0 "$pid" 2>/dev/null; then
          active="$active $pid"
        else
          wait "$pid" 2>/dev/null
        fi
      done
      pids="$active"
      [ -z "$pids" ] || sleep 1
    done
    [ ! -f "$dir/stop" ] || cancel_round
    touch "$dir/done"
    ;;
  *) exit 2 ;;
esac
