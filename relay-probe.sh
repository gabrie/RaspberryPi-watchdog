#!/data/data/com.termux/files/usr/bin/bash
# Yoga relay-path probe (hzai 2026-12-18).
# Why: Pi->Yoga tailscale ping goes via LAN direct endpoint, so it stays
# green even when Yoga's DERP/relay path (the path the Muse VMs use) is
# dead. 2026-12-18 13:23-14:21 and 15:01-15:25 Muses were cut off while
# Pi probes and LAN services were healthy.
# This probe pings two Muse peers that are only reachable via relay.
# Both fail = relay path down. State file is read by Pi over LAN ssh;
# Pi alarms on its own ntfy (independent of Yoga relay).
# Env overrides (simulation): RELAY_PEERS, RELAY_DIR, RELAY_ONCE=1,
# RELAY_INTERVAL (seconds, default 60)
set -u
PEERS="${RELAY_PEERS:-100.121.6.113 100.89.199.106}"
DIR="${RELAY_DIR:-$HOME/relay-probe}"
mkdir -p "$DIR"
STATE="$DIR/state"
LOG="$DIR/relay-probe.log"
INTERVAL="${RELAY_INTERVAL:-60}"
log(){ echo "$(date '+%F %T') $*" >> "$LOG"; }
fails=0
[ -f "$DIR/fail-count" ] && fails=$(cat "$DIR/fail-count" 2>/dev/null || echo 0)
case "$fails" in *[!0-9]*|'') fails=0;; esac
while true; do
  ok=0; detail=""
  for ip in $PEERS; do
    if timeout 6 ping -c 1 -W 3 "$ip" >/dev/null 2>&1; then
      ok=1; detail="$detail $ip=ok"
    else
      detail="$detail $ip=fail"
    fi
  done
  now=$(date +%s)
  if [ "$ok" = 1 ]; then
    [ "$fails" -gt 0 ] && log "relay recovered after $fails fails:$detail"
    fails=0
    echo "$now" > "$DIR/last-ok"
  else
    fails=$((fails+1))
    log "relay probe fail ($fails):$detail"
  fi
  echo "$fails" > "$DIR/fail-count"
  last_ok=$(cat "$DIR/last-ok" 2>/dev/null || echo 0)
  printf 'epoch=%s\nfail_count=%s\nlast_ok=%s\ndetail=%s\n' "$now" "$fails" "$last_ok" "$detail" > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
  [ "${RELAY_ONCE:-0}" = 1 ] && exit 0
  sleep "$INTERVAL"
done
