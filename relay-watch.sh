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
# 2026-12-19 fix (11:07 incident): adb dropped mid-restart after force-stop,
# all 6 CONNECT_VPN broadcasts went to a nonexistent device, tun stayed
# down ~10min, and the failed attempt still burned hourly quota. Now every
# adb step re-ensures the connection (disconnect+connect retry), and quota/
# cooldown are recorded ONLY on verified success (new pid + tun inet).
# A transmission failure records a short fail-cooldown instead, so the next
# cron rounds retry recovery without burning the 3/hour quota.
# 2026-12-19 statistics (relay-probe.log, 108 episodes): median interval
# 9.8min, median 5 fails, 104/108 episodes self-recovered at <=6 fails,
# while hzai deadman probes to Yoga mostly succeeded -- ICMP ping to idle
# Muse VM peers is not representative of relay health; threshold 3 caused
# 87 alarms + 53 Tailscale restarts in ~22h, each restart cutting VPN.
# Alarm+restart threshold raised to 8 fails (~8min): normal flap (<=6)
# only logged; real long outages (2026-12-18 58min/24min) still trigger.
set -u
LOG="${RELAY_LOG:-$HOME/pi-watchdog/relay-watch.log}"
ALERTED="${RELAY_ALERTED:-$HOME/.pi-yoga-heal/relay-alerted}"
RESTART_LAST="${RELAY_RESTART_LAST:-$HOME/.pi-yoga-heal/relay-restart-last}"
RESTART_HIST="${RELAY_RESTART_HIST:-$HOME/.pi-yoga-heal/relay-restart-history}"
RESTART_COOLDOWN="${RELAY_RESTART_COOLDOWN:-600}"
RESTART_MAX="${RELAY_RESTART_MAX:-3}"
FAIL_LAST="${RELAY_FAIL_LAST:-$HOME/.pi-yoga-heal/relay-restart-fail-last}"
FAIL_COOLDOWN="${RELAY_FAIL_COOLDOWN:-120}"
FAIL_THRESHOLD="${RELAY_FAIL_THRESHOLD:-8}"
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

SERIAL=""
ensure_adb(){ # (re)connect adb to Yoga; sets SERIAL, returns 0 on success
  local port i
  port=$(tr -d ' \t\r\n' < "$LAST_PORT_FILE" 2>/dev/null)
  [ -n "$port" ] || { log "adb ensure FAILED: no last port recorded"; return 1; }
  SERIAL="$YOGA_IP:$port"
  i=1
  while [ "$i" -le 3 ]; do
    timeout 15 "$ADB" connect "$SERIAL" >> "$LOG" 2>&1
    if timeout 15 "$ADB" -s "$SERIAL" shell echo ok 2>/dev/null | grep -q ok; then
      [ "$i" -gt 1 ] && log "adb reconnected on try $i serial=$SERIAL"
      return 0
    fi
    log "adb ensure try $i failed serial=$SERIAL; disconnect+retry"
    timeout 10 "$ADB" disconnect "$SERIAL" >> "$LOG" 2>&1
    sleep 2
    i=$((i+1))
  done
  log "adb ensure FAILED after 3 tries serial=$SERIAL"
  return 1
}
adb_shell(){ # run adb shell cmd, reconnect+retry once on device drop; output to stdout
  local out
  out=$(timeout 20 "$ADB" -s "$SERIAL" shell "$@" 2>&1)
  if printf '%s' "$out" | grep -qiE "device .*not found|offline|no devices"; then
    log "adb dropped mid-command ($*): $out -- reconnecting"
    if ensure_adb; then
      out=$(timeout 20 "$ADB" -s "$SERIAL" shell "$@" 2>&1)
    fi
  fi
  printf '%s\n' "$out"
}
record_fail(){ echo "$(date +%s)" > "$FAIL_LAST"; }

restart_tailscale(){ # 0=verified success, 1=skipped(cooldown/quota), 2=transmission failed (quota NOT burned)
  local now last flast count oldpid newpid tun attempt
  now=$(date +%s)
  last=$(cat "$RESTART_LAST" 2>/dev/null); case "$last" in *[!0-9]*|'') last=0;; esac
  if [ $((now-last)) -lt "$RESTART_COOLDOWN" ]; then
    log "tailscale restart skipped: cooldown $((now-last))s < ${RESTART_COOLDOWN}s"; return 1
  fi
  flast=$(cat "$FAIL_LAST" 2>/dev/null); case "$flast" in *[!0-9]*|'') flast=0;; esac
  if [ $((now-flast)) -lt "$FAIL_COOLDOWN" ]; then
    log "tailscale restart skipped: fail-cooldown $((now-flast))s < ${FAIL_COOLDOWN}s (last transmission failed, quota intact)"; return 1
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
  if ! ensure_adb; then
    log "tailscale restart FAILED: adb cannot reach Yoga; quota NOT burned"
    record_fail; return 2
  fi
  oldpid=$(adb_shell pidof com.tailscale.ipn | tr -d '\r' | head -1)
  log "restarting Tailscale app on Yoga via adb serial=$SERIAL oldpid=${oldpid:-none}"
  adb_shell am force-stop com.tailscale.ipn >> "$LOG" 2>&1
  sleep 3
  # force-stop may itself drop the adb session (11:07); re-ensure before start
  ensure_adb || { log "tailscale restart FAILED: adb lost after force-stop, reconnect failed; quota NOT burned"; record_fail; return 2; }
  adb_shell am start -n com.tailscale.ipn/.MainActivity >> "$LOG" 2>&1
  sleep 5
  # MainActivity alone does not bring the VPN up (verified 2026-12-18);
  # CONNECT_VPN broadcast, retried until tun<N> has an inet address.
  # Each attempt re-ensures adb first, so a mid-restart drop is recovered
  # in-round instead of broadcasting to a nonexistent device (11:07).
  tun=""
  attempt=1
  while [ "$attempt" -le 6 ]; do
    if ensure_adb; then
      adb_shell am broadcast -a com.tailscale.ipn.CONNECT_VPN -n com.tailscale.ipn/.IPNReceiver >> "$LOG" 2>&1
    else
      log "CONNECT_VPN attempt $attempt: adb unavailable, will retry"
    fi
    sleep 10
    if ensure_adb; then
      tun=$(adb_shell 'ip -o addr show' | tr -d '\r' | awk '$2 ~ /^tun[0-9]+$/ && $3 == "inet" {print $2" inet "$4; exit}' | sed 's#/.*##')
    else
      tun=""
    fi
    log "CONNECT_VPN attempt $attempt tun=${tun:-none}"
    [ -n "$tun" ] && break
    attempt=$((attempt+1))
  done
  [ "$attempt" -gt 6 ] && attempt=6
  newpid=""
  if ensure_adb; then
    newpid=$(adb_shell pidof com.tailscale.ipn | tr -d '\r' | head -1)
  fi
  if [ -n "$newpid" ] && [ -n "$tun" ]; then
    echo "$now" > "$RESTART_LAST"; echo "$now" >> "$RESTART_HIST"
    rm -f "$FAIL_LAST"
    log "tailscale restart done newpid=$newpid tun=$tun attempts=$attempt"
    return 0
  fi
  log "tailscale restart FAILED newpid=${newpid:-none} tun=${tun:-none} attempts=$attempt; quota NOT burned, fail-cooldown ${FAIL_COOLDOWN}s then retry"
  record_fail
  return 2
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
if [ "$fails" -ge 3 ] && [ "$fails" -lt "$FAIL_THRESHOLD" ]; then
  log "relay flap fails=$fails age=${age}s (below threshold $FAIL_THRESHOLD, log only, no alarm/restart)"
elif [ "$fails" -ge "$FAIL_THRESHOLD" ]; then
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
