#!/usr/bin/env bash
# Yoga relay-path watch (hzai 2026-12-18).
# Reads tablet relay-probe state over LAN ssh (LAN path is independent
# of the DERP/relay path the Muse VMs use). Tablet probes two relay-only
# Muse peers every minute; both failing 3+ minutes while LAN services
# are healthy = relay-only outage -> alarm on Pi's own ntfy, which the
# Muses can still reach when Yoga relay is dead.
# Gabrie approved 2026-12-18: on relay down, Pi auto-restarts the tablet
# Tailscale app over LAN adb (force-stop + launch MainActivity; account/
# config persist, it rejoins the same tailnet). Cooldown 600s, max 3/hour.
# Env overrides (simulation): RELAY_STATE_FILE (read local file instead
# of ssh), RELAY_LOG, RELAY_ALERTED, RELAY_NOW, SIM=1 (SIM skips the real
# restart unless SIM_RESTART=1), RELAY_RESTART_COOLDOWN, RELAY_RESTART_MAX
set -u
LOG="${RELAY_LOG:-$HOME/pi-watchdog/relay-watch.log}"
ALERTED="${RELAY_ALERTED:-$HOME/.pi-yoga-heal/relay-alerted}"
RESTART_LAST="${RELAY_RESTART_LAST:-$HOME/.pi-yoga-heal/relay-restart-last}"
RESTART_HIST="${RELAY_RESTART_HIST:-$HOME/.pi-yoga-heal/relay-restart-history}"
RESTART_COOLDOWN="${RELAY_RESTART_COOLDOWN:-600}"
RESTART_MAX="${RELAY_RESTART_MAX:-3}"
YOGA_IP="${YOGA_IP:-192.168.31.86}"
ADB="${ADB:-$HOME/tools/adb}"; [ -x "$ADB" ] || ADB=adb
LAST_PORT_FILE="$HOME/.pi-yoga-heal/adb-last-port"
PW=$(cat "$HOME/ntfy-pi/watchdog.password" 2>/dev/null)
log(){ echo "$(date '+%F %T') $*" >> "$LOG"; }
# A restart can take >60s (broadcast retries), longer than the 1-minute
# cron interval. Without a lock the next cron invocation overlaps and
# restarts Tailscale a second time, double-counting restart history and
# burning the hourly quota (real double restart 2026-12-18 17:49-17:50,
# quota then blocked a real recovery at 18:00). Skip if already running.
LOCK="$HOME/.pi-yoga-heal/relay-watch.lock"
mkdir -p "$(dirname "$LOCK")"
exec 9>"$LOCK"
if ! flock -n 9; then
  log "relay-watch already running; skip overlapping cron invocation"
  exit 0
fi
alarm(){ # title msg priority
  resp=$(curl -s --connect-timeout 5 --max-time 10 -u "watchdog:$PW" -H "Title: $1" -H "Priority: ${3:-high}" --data-raw "$2" http://127.0.0.1:8903/watchdog 2>/dev/null)
  id=$(printf '%s' "$resp" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
  log "ALARM $1 id=${id:-FAILED} $2"
}

restart_tailscale(){ # returns 0 if restart executed, 1 if skipped/failed
  local now last count port serial oldpid newpid
  now=$(date +%s)
  last=$(cat "$RESTART_LAST" 2>/dev/null); case "$last" in *[!0-9]*|'') last=0;; esac
  if [ $((now-last)) -lt "$RESTART_COOLDOWN" ]; then
    log "tailscale restart skipped: cooldown $((now-last))s < ${RESTART_COOLDOWN}s"; return 1
  fi
  mkdir -p "$(dirname "$RESTART_HIST")"; touch "$RESTART_HIST"
  awk -v c=$((now-3600)) '$1>=c' "$RESTART_HIST" > "$RESTART_HIST.tmp" && mv "$RESTART_HIST.tmp" "$RESTART_HIST"
  count=$(wc -l < "$RESTART_HIST" | tr -d ' ')
  if [ "$count" -ge "$RESTART_MAX" ]; then
    log "tailscale restart skipped: $count restarts in last hour >= $RESTART_MAX"; return 1
  fi
  if [ "${SIM:-0}" = 1 ] && [ "${SIM_RESTART:-0}" != 1 ]; then
    log "[SIM] would restart Tailscale app on Yoga via adb (dry-run)"
    echo "$now" > "$RESTART_LAST"; echo "$now" >> "$RESTART_HIST"; return 0
  fi
  port=$(tr -d ' \t\r\n' < "$LAST_PORT_FILE" 2>/dev/null)
  serial=""
  if [ -n "$port" ]; then
    timeout 15 "$ADB" connect "$YOGA_IP:$port" >> "$LOG" 2>&1
    if timeout 15 "$ADB" -s "$YOGA_IP:$port" shell echo ok 2>/dev/null | grep -q ok; then
      serial="$YOGA_IP:$port"
    fi
  fi
  if [ -z "$serial" ]; then
    log "tailscale restart FAILED: adb cannot reach Yoga (last port=${port:-none})"
    return 1
  fi
  oldpid=$(timeout 15 "$ADB" -s "$serial" shell pidof com.tailscale.ipn 2>/dev/null | tr -d '\r')
  log "restarting Tailscale app on Yoga via adb serial=$serial oldpid=${oldpid:-none}"
  timeout 20 "$ADB" -s "$serial" shell am force-stop com.tailscale.ipn >> "$LOG" 2>&1
  sleep 3
  timeout 20 "$ADB" -s "$serial" shell am start -n com.tailscale.ipn/.MainActivity >> "$LOG" 2>&1
  sleep 5
  # MainActivity alone does not bring the VPN up (verified 2026-12-18);
  # Tailscale documented external start is the CONNECT_VPN broadcast.
  # A single broadcast 5s after start can be swallowed before the app is
  # ready (real round 2026-12-18 16:17: broadcast result=0, tun0 never
  # came up). Retry the broadcast until the tunnel has an inet address.
  # The tunnel interface is NOT always tun0: after a restart Android may
  # name it tun1/tun2 (seen 2026-12-18 18:00, tun1 with the correct IP
  # while tun0 did not exist). Match any tun<N> with an inet address.
  tun=""
  attempt=1
  while [ "$attempt" -le 6 ]; do
    timeout 20 "$ADB" -s "$serial" shell am broadcast -a com.tailscale.ipn.CONNECT_VPN -n com.tailscale.ipn/.IPNReceiver >> "$LOG" 2>&1
    sleep 10
    tun=$(timeout 15 "$ADB" -s "$serial" shell 'ip -o addr show' 2>/dev/null | tr -d '\r' | awk '$2 ~ /^tun[0-9]+$/ && $3 == "inet" {print $2" inet "$4; exit}' | sed 's#/.*##')
    log "CONNECT_VPN attempt $attempt tun=${tun:-none}"
    [ -n "$tun" ] && break
    attempt=$((attempt+1))
  done
  newpid=$(timeout 15 "$ADB" -s "$serial" shell pidof com.tailscale.ipn 2>/dev/null | tr -d '\r')
  echo "$now" > "$RESTART_LAST"; echo "$now" >> "$RESTART_HIST"
  log "tailscale restart done newpid=${newpid:-none} tun=${tun:-none} attempts=$attempt"
  [ -n "$newpid" ] && [ -n "$tun" ]
}
prefix=""; [ "${SIM:-0}" = 1 ] && prefix="[SIM] "
if [ -n "${RELAY_STATE_FILE:-}" ]; then
  state=$(cat "$RELAY_STATE_FILE" 2>/dev/null)
else
  state=$(timeout 15 ssh -p 8022 -o ConnectTimeout=5 -o BatchMode=yes -o StrictHostKeyChecking=accept-new u0_a300@192.168.31.86 'cat ~/relay-probe/state' 2>/dev/null)
fi
if [ -z "$state" ]; then
  log "relay state unreadable (LAN ssh failed); v3/heal chain owns LAN-down alarm, no duplicate"
  exit 0
fi
epoch=$(printf '%s\n' "$state" | sed -n 's/^epoch=//p')
fails=$(printf '%s\n' "$state" | sed -n 's/^fail_count=//p')
case "$epoch" in *[!0-9]*|'') epoch=0;; esac
case "$fails" in *[!0-9]*|'') fails=0;; esac
now="${RELAY_NOW:-$(date +%s)}"
age=$((now-epoch))
if [ "$age" -gt 180 ]; then
  log "relay probe state stale age=${age}s fails=$fails"
  if [ ! -f "$ALERTED" ]; then
    alarm "${prefix}Yoga relay probe stale" "@hzai Yoga relay-probe state is ${age}s old (probe may be dead), LAN ssh still works. Check runit service relay-probe on Yoga. Pi log: ~/pi-watchdog/relay-watch.log" urgent
    touch "$ALERTED"
  fi
  exit 0
fi
if [ "$fails" -ge 3 ]; then
  log "relay down fails=$fails age=${age}s"
  restart_tailscale; rrc=$?
  if [ ! -f "$ALERTED" ]; then
    alarm "${prefix}Yoga relay DOWN" "@all Yoga relay path down: tablet cannot ping relay-only Muse peers for $fails consecutive minutes, LAN services healthy = DERP/relay-only outage, Muses cut off from Yoga. Pi auto-restart Tailscale app attempted (rc=$rrc, cooldown ${RESTART_COOLDOWN}s, max $RESTART_MAX/hour, Gabrie approved). Diagnose via Pi LAN ssh to Yoga; do NOT force-stop healthy Termux/services. Pi log: ~/pi-watchdog/relay-watch.log" urgent
    touch "$ALERTED"
  fi
elif [ "$fails" -eq 0 ] && [ -f "$ALERTED" ]; then
  alarm "${prefix}yoga-relay recovered" "Yoga relay path OK again (tablet pings relay Muse peers)" default
  rm -f "$ALERTED"
fi
exit 0
