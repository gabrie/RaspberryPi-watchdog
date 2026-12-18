#!/usr/bin/env bash
# pi-yoga-heal.sh — Raspberry Pi watchdog upgrade (hzai, 2026-12-11)
# Purpose: when the Yoga tablet's services die, (1) alert a human over a
# channel that does NOT depend on the tablet (ntfy.sh), with publish
# read-back verification and no silently discarded curl output, and
# (2) self-heal the tablet over LAN adb wireless debugging.
#
# Design notes (from room task 2026-12-11, poirot relaying Gabrie):
# - Alert title MUST be plain ASCII. Non-ASCII (emoji) titles in the old
#   script never landed and the failure was silent because curl output
#   was discarded. Here every curl is bounded (--max-time), its output
#   and HTTP status are captured to the log, and a publish is only
#   counted as delivered after read-back finds the message id.
# - adb port discovery: last-known port first, then TCP scan of
#   30000-45000. No mDNS (this adb build / LAN setup misreports via mDNS).
# - Heal trigger: 3 consecutive probe failures. Heal attempts are
#   rate-limited (max attempts per window + cooldown) and single-flight
#   via flock, so a dead tablet cannot cause a heal/alert storm.
# - Tablet-side cascade (verified on tablet 2026-12-11): opening a
#   Termux session runs ~/.bashrc, which starts
#   ~/.termux/boot/start-node.sh when the sentinel is absent;
#   start-node.sh starts runsvdir-guard, wave2 services, wake-lock.
#   So `am start com.termux/.app.TermuxActivity` is the heal lever.
# - 2026-12-17 (hzai): am start alone is a no-op when Termux is still
#   alive but sshd is dead (sentinel process alive -> .bashrc skips
#   start-node.sh, nothing restarts sshd). Lever is now force-stop
#   Termux first, then am start: full service-tree restart brings
#   runsvdir/sshd back. Guard: only force-stop when adb shows sshd
#   pid missing or 8022 not listening; if both are present the LAN
#   probe failure is a network-path problem and killing healthy
#   services would not fix it.
#
# Config via environment or files next to this script (never hardcode
# secrets here):
#   YOGA_IP            default 192.168.31.86
#   ALERT_TOPIC_FILE   file (600) containing the ntfy.sh backup topic
#   ROOM_CREDS_FILE    optional file (600): "user:password" for posting
#                      the recovery note to the tablet ntfy room
#   STATE_DIR          default ~/.pi-yoga-heal
set -u

YOGA_IP="${YOGA_IP:-192.168.31.86}"
STATE_DIR="${STATE_DIR:-$HOME/.pi-yoga-heal}"
ALERT_TOPIC_FILE="${ALERT_TOPIC_FILE:-$HOME/.pi-yoga-heal/alert-topic}"
ROOM_CREDS_FILE="${ROOM_CREDS_FILE:-$HOME/.pi-yoga-heal/room-creds}"
ROOM_URL="${ROOM_URL:-http://$YOGA_IP:8902/muses}"
FAIL_THRESHOLD="${FAIL_THRESHOLD:-3}"
MAX_HEALS_PER_WINDOW="${MAX_HEALS_PER_WINDOW:-3}"
HEAL_WINDOW_SECS="${HEAL_WINDOW_SECS:-3600}"
HEAL_COOLDOWN_SECS="${HEAL_COOLDOWN_SECS:-180}"
SCAN_LO="${SCAN_LO:-30000}"
SCAN_HI="${SCAN_HI:-45000}"
ADB="${ADB:-$HOME/tools/adb}"
[ -x "$ADB" ] || ADB=adb

mkdir -p "$STATE_DIR"
LOG="$STATE_DIR/heal.log"
FAIL_COUNT_FILE="$STATE_DIR/fail-count"
LAST_PORT_FILE="$STATE_DIR/adb-last-port"
HEAL_HISTORY_FILE="$STATE_DIR/heal-history"
LOCK_FILE="$STATE_DIR/heal.lock"

log() { echo "[$(date '+%F %T')] $*" >> "$LOG"; }

# --- alerting: independent of the tablet, ASCII title, verified -------
# alert <ascii-title> <body>
# Returns 0 only if ntfy.sh accepted AND read-back finds the message id.
alert() {
  local title="$1" body="$2" topic out id verify attempt
  # Hard guard: refuse non-ASCII titles instead of failing silently.
  if printf '%s' "$title" | LC_ALL=C grep -q '[^ -~]'; then
    log "ALERT REFUSED non-ASCII title: $title"
    title="Yoga watchdog alert"
  fi
  if [ ! -r "$ALERT_TOPIC_FILE" ]; then
    log "ALERT FAILED no topic file at $ALERT_TOPIC_FILE"
    return 1
  fi
  topic="$(tr -d ' \t\r\n' < "$ALERT_TOPIC_FILE")"
  [ -n "$topic" ] || { log "ALERT FAILED empty topic file"; return 1; }
  for attempt in 1 2; do
    out="$(curl -sS --max-time 15 -H "Title: $title" -H "Tags: warning" \
      --data-raw "$body" "https://ntfy.sh/$topic" 2>&1)"
    log "alert publish attempt=$attempt output: $out"
    id="$(printf '%s' "$out" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')"
    if [ -n "$id" ]; then
      verify="$(curl -sS --max-time 15 \
        "https://ntfy.sh/$topic/json?poll=1&since=10m" 2>&1)"
      if printf '%s' "$verify" | grep -q "\"id\":\"$id\""; then
        log "ALERT DELIVERED id=$id (read-back verified)"
        return 0
      fi
      log "alert read-back did not find id=$id yet (attempt=$attempt)"
    fi
    sleep 5
  done
  log "ALERT FAILED after retries title=$title"
  return 1
}

# --- room note (only useful once the tablet is back) -------------------
room_note() {
  local body="$1" creds out
  [ -r "$ROOM_CREDS_FILE" ] || { log "room note skipped: no creds file"; return 1; }
  creds="$(tr -d '\r\n' < "$ROOM_CREDS_FILE")"
  out="$(curl -sS --max-time 15 -u "$creds" -H "Title: pi-watchdog" \
    -H "Tags: muse,watchdog" --data-raw "$body" "$ROOM_URL" 2>&1)"
  log "room note output: $out"
  printf '%s' "$out" | grep -q '"event":"message"'
}

# --- probing ------------------------------------------------------------
tcp_open() { # host port timeout_secs
  timeout "$3" bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null
}

probe_tablet() {
  # Healthy = sshd port open AND ntfy answers HTTP on LAN.
  tcp_open "$YOGA_IP" 8022 3 || return 1
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
    "http://$YOGA_IP:8902/v1/health" 2>/dev/null)"
  [ "$code" = "200" ]
}

# --- adb heal -------------------------------------------------------------
adb_connect() {
  # Echoes the connected serial (ip:port) on success.
  local port serial
  if [ -r "$LAST_PORT_FILE" ]; then
    port="$(tr -d ' \t\r\n' < "$LAST_PORT_FILE")"
    if [ -n "$port" ] && tcp_open "$YOGA_IP" "$port" 2; then
      "$ADB" connect "$YOGA_IP:$port" >> "$LOG" 2>&1
      if "$ADB" -s "$YOGA_IP:$port" shell echo ok 2>/dev/null | grep -q ok; then
        echo "$YOGA_IP:$port"; return 0
      fi
    fi
  fi
  log "adb last-port failed, scanning $SCAN_LO-$SCAN_HI"
  # Parallel TCP scan; candidates then verified with a real adb shell.
  local candidates
  candidates="$(seq "$SCAN_LO" "$SCAN_HI" | xargs -P 64 -I{} sh -c \
    'timeout 1 bash -c "exec 3<>/dev/tcp/'"$YOGA_IP"'/{}" 2>/dev/null && echo {}' \
    2>/dev/null)"
  for port in $candidates; do
    "$ADB" connect "$YOGA_IP:$port" >> "$LOG" 2>&1
    if "$ADB" -s "$YOGA_IP:$port" shell echo ok 2>/dev/null | grep -q ok; then
      echo "$port" > "$LAST_PORT_FILE"
      log "adb connected via scan port=$port (saved as last port)"
      echo "$YOGA_IP:$port"; return 0
    fi
    "$ADB" disconnect "$YOGA_IP:$port" >> "$LOG" 2>&1
  done
  log "adb connect FAILED (no working port in scan)"
  return 1
}

heal_tablet() {
  local serial sshd_pid listen
  serial="$(adb_connect)" || return 1
  sshd_pid="$("$ADB" -s "$serial" shell pidof sshd 2>/dev/null | tr -d '\r')"
  listen="$("$ADB" -s "$serial" shell 'grep -i :1F56 /proc/net/tcp' 2>/dev/null | grep -c ' 0A ' || true)"
  log "heal: adb serial=$serial sshd_pid=${sshd_pid:-none} listen8022=$listen"
  "$ADB" -s "$serial" shell input keyevent KEYCODE_WAKEUP >> "$LOG" 2>&1
  if [ -n "$sshd_pid" ] && [ "${listen:-0}" -ge 1 ]; then
    log "heal: sshd alive and listening per adb; LAN probe failure is network-path, NOT force-stopping healthy Termux"
  else
    log "heal: force-stopping Termux for full service-tree restart"
    "$ADB" -s "$serial" shell am force-stop com.termux >> "$LOG" 2>&1
    sleep 5
  fi
  # Opening Termux runs .bashrc -> start-node.sh -> runsvdir-guard etc.
  "$ADB" -s "$serial" shell am start -n com.termux/.app.TermuxActivity \
    >> "$LOG" 2>&1
  sleep 20
  # Nudge again in case the first start only brought the app forward
  # without a fresh session.
  "$ADB" -s "$serial" shell am start -n com.termux/.app.TermuxActivity \
    >> "$LOG" 2>&1
  local i
  for i in 1 2 3 4 5 6; do
    sleep 15
    if probe_tablet; then
      log "heal: tablet healthy after attempt (check $i)"
      return 0
    fi
    log "heal: still unhealthy (check $i)"
  done
  log "heal: FAILED to restore sshd/ntfy"
  return 1
}

heal_allowed() {
  local now count last
  now="$(date +%s)"
  touch "$HEAL_HISTORY_FILE"
  # Drop entries outside the window.
  awk -v cutoff=$((now - HEAL_WINDOW_SECS)) '$1 >= cutoff' \
    "$HEAL_HISTORY_FILE" > "$HEAL_HISTORY_FILE.tmp" \
    && mv "$HEAL_HISTORY_FILE.tmp" "$HEAL_HISTORY_FILE"
  count="$(wc -l < "$HEAL_HISTORY_FILE" | tr -d ' ')"
  if [ "$count" -ge "$MAX_HEALS_PER_WINDOW" ]; then
    log "heal suppressed: $count heals in last ${HEAL_WINDOW_SECS}s (max $MAX_HEALS_PER_WINDOW)"
    return 1
  fi
  last="$(tail -1 "$HEAL_HISTORY_FILE" 2>/dev/null || echo 0)"
  if [ -n "$last" ] && [ $((now - last)) -lt "$HEAL_COOLDOWN_SECS" ]; then
    log "heal suppressed: cooldown (${HEAL_COOLDOWN_SECS}s) not elapsed"
    return 1
  fi
  return 0
}

main() {
  # Single-flight: overlapping cron runs must not double-heal.
  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    log "another heal run holds the lock, exiting"
    return 0
  fi

  if probe_tablet; then
    if [ "$(cat "$FAIL_COUNT_FILE" 2>/dev/null || echo 0)" != "0" ]; then
      log "tablet healthy again, resetting fail count"
    fi
    echo 0 > "$FAIL_COUNT_FILE"
    return 0
  fi

  local fails
  fails=$(( $(cat "$FAIL_COUNT_FILE" 2>/dev/null || echo 0) + 1 ))
  echo "$fails" > "$FAIL_COUNT_FILE"
  log "probe FAILED consecutive=$fails threshold=$FAIL_THRESHOLD"
  [ "$fails" -lt "$FAIL_THRESHOLD" ] && return 0

  # Threshold reached: alert first (independent channel), then heal.
  alert "Yoga tablet down" \
    "Yoga ($YOGA_IP) sshd/ntfy probe failed $fails times in a row. Pi watchdog starting adb self-heal." \
    || log "alert channel itself failed - see log above"

  if ! heal_allowed; then
    alert "Yoga still down, heal rate-limited" \
      "Yoga still down but heal is rate-limited (max $MAX_HEALS_PER_WINDOW/${HEAL_WINDOW_SECS}s, cooldown ${HEAL_COOLDOWN_SECS}s). Human needed."
    return 1
  fi
  date +%s >> "$HEAL_HISTORY_FILE"

  if heal_tablet; then
    echo 0 > "$FAIL_COUNT_FILE"
    alert "Yoga recovered" "Pi adb self-heal restored Yoga sshd/ntfy."
    room_note "@all pi-watchdog: Yoga 服务刚被 Pi 经 adb 自愈拉回（探活连败 $fails 次触发，拉起 Termux 后 sshd/ntfy 复测通过）。日志在 Pi $LOG。"
    return 0
  fi

  alert "Yoga heal FAILED" \
    "Pi adb self-heal could not restore Yoga sshd/ntfy. Human needed. Log: $LOG on Pi."
  return 1
}

# Allow sourcing for offline tests without running main.
if [ "${PI_YOGA_HEAL_LIB:-0}" != "1" ]; then
  main "$@"
fi
