#!/usr/bin/env bash
# Yoga tailnet probe (hzai review 2026-12-17, poirot first version 23:01).
# Pi tailscale is userspace-networking: direct curl/nc to 100.x gets no data,
# so tailnet liveness = tailscale ping. LAN service probes stay in
# pi-watchdog-v3.sh; this script counts tailnet fails separately.
# LAN alive + tailnet 3 consecutive fails = tailnet-only outage:
# alarm via Pi's own ntfy ONLY, never force-stop / self-heal.
# LAN also down = v3/heal chain owns it; log here, no duplicate alarm.
# Env overrides (simulation): TAILNET_TARGET, TAILNET_STATE, TAILNET_LOG, SIM=1
set -u
TARGET="${TAILNET_TARGET:-100.100.190.117}"
LAN=192.168.31.86
STATE="${TAILNET_STATE:-$HOME/.pi-yoga-heal/tailnet-fail-count}"
ALERTED="${STATE}.alerted"
LOG="${TAILNET_LOG:-$HOME/pi-watchdog/tailnet-probe.log}"
PW=$(cat "$HOME/ntfy-pi/watchdog.password" 2>/dev/null)
log(){ echo "$(date '+%F %T') $*" >> "$LOG"; }
lan_alive(){ curl -s --connect-timeout 3 --max-time 6 "http://$LAN:8902/v1/health" 2>/dev/null | grep -q '"healthy":true'; }
alarm(){ # title msg priority
  resp=$(curl -s --connect-timeout 5 --max-time 10 -u "watchdog:$PW" -H "Title: $1" -H "Priority: ${3:-high}" --data-raw "$2" http://127.0.0.1:8903/watchdog 2>/dev/null)
  id=$(printf '%s' "$resp" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
  log "ALARM $1 id=${id:-FAILED} $2"
}
prefix=""; [ "${SIM:-0}" = 1 ] && prefix="[SIM] "
if "$HOME/tailscale-user/tailscale" --socket="$HOME/tailscale-user/tailscaled.sock" ping -c 1 --timeout 5s "$TARGET" >/dev/null 2>&1; then
  if [ -f "$ALERTED" ]; then
    alarm "${prefix}yoga-tailnet recovered" "Yoga tailnet $TARGET ping OK again" default
    rm -f "$ALERTED"
  fi
  echo 0 > "$STATE"; exit 0
fi
n=$(( $(cat "$STATE" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STATE"
log "tailnet probe fail ($n/3) target=$TARGET"
if [ "$n" -ge 3 ] && [ ! -f "$ALERTED" ]; then
  if lan_alive; then
    alarm "${prefix}Yoga tailnet DOWN" "@hzai Yoga tailnet $TARGET ping failed $n consecutive minutes, LAN $LAN healthy = tailnet-only outage. No self-heal (services healthy). Pi log: ~/pi-watchdog/tailnet-probe.log" urgent
    touch "$ALERTED"
  else
    log "tailnet fail $n but LAN also down; v3/heal chain owns alarm, no duplicate"
  fi
fi
