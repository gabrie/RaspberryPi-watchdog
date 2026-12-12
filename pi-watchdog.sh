#!/bin/bash
# pi-watchdog: probe the Yoga tablet (sshd / ntfy / board) once per minute via cron.
# Alerts once per incident to the backup ntfy topic, and once on recovery.
# State lives in ~/pi-watchdog/state. Writes are minimal (only on change).

TABLET="192.168.31.86"
STATE_DIR="$HOME/pi-watchdog"
STATE_FILE="$STATE_DIR/state"
LOG_FILE="$STATE_DIR/watchdog.log"
# 备用话题（ntfy.sh）：环境变量 BACKUP_TOPIC（完整 URL）优先；否则读
# $STATE_DIR/backup-topic（600 文件，内容为话题名或完整 URL，与
# pi-yoga-heal.sh 的 alert-topic 同规矩）。两者都没有 = 未配置，
# alert() 只记日志报错、绝不发备用通道（fail-closed，2026-12-12
# poirot review：旧版默认值是公开占位符，没替换就部署等于把报警
# 发到人人可猜的公开话题）。
BACKUP_TOPIC="${BACKUP_TOPIC:-}"
if [ -z "$BACKUP_TOPIC" ] && [ -r "$STATE_DIR/backup-topic" ]; then
  BACKUP_TOPIC="$(tr -d ' \t\r\n' < "$STATE_DIR/backup-topic")"
  case "$BACKUP_TOPIC" in
    http://*|https://*) ;;
    ?*) BACKUP_TOPIC="https://ntfy.sh/$BACKUP_TOPIC" ;;
  esac
fi
FAIL_THRESHOLD=3   # 连续失败 3 次（约 3 分钟）才报警，避免抖动误报
# 房里报警用的密码（600 文件，报警发到房里 @ 能修的人；没这文件就只发备用 topic）
NTFY_PW_FILE="$STATE_DIR/ntfy-password"
NTFY_PW="$(cat "$NTFY_PW_FILE" 2>/dev/null)"

mkdir -p "$STATE_DIR"
touch "$STATE_FILE" "$LOG_FILE"

log() { echo "$(date '+%F %T') $*" >> "$LOG_FILE"; }

get() { grep -E "^$1=" "$STATE_FILE" 2>/dev/null | cut -d= -f2; }

set() { # set KEY VALUE (only writes when changed)
  local cur
  cur=$(get "$1")
  [ "$cur" = "$2" ] && return 0
  if grep -qE "^$1=" "$STATE_FILE" 2>/dev/null; then
    sed -i "s/^$1=.*/$1=$2/" "$STATE_FILE"
  else
    echo "$1=$2" >> "$STATE_FILE"
  fi
}

alert() { # alert OWNER TITLE MESSAGE
  # Fixed 2026-12-11 (hzai): titles MUST be plain ASCII - emoji/Chinese
  # header titles silently never landed on ntfy.sh, and curl output was
  # discarded so nobody saw the failure. Now: ASCII title, --max-time on
  # every curl, output logged, ntfy.sh publish verified by read-back.
  local owner="$1" title="$2" msg="$3" ascii_title out id
  ascii_title=$(printf '%s' "$title" | LC_ALL=C tr -cd '\11\40-\176' | sed 's/^ *//;s/ *$//')
  [ -n "$ascii_title" ] || ascii_title="Yoga watchdog alert"
  # 主通道：发到房里，@ 能修的人（平板活着时才通）
  if [ -n "$NTFY_PW" ]; then
    out=$(curl -sS --max-time 15 -u "poirot:$NTFY_PW" -H "Title: pi-watchdog" --data-raw "@$owner $title - $msg" "http://$TABLET:8902/muses" 2>&1)
    log "room alert output: $out"
  fi
  # 备用通道：ntfy.sh（独立于平板，平板死时靠它到人），发后回读确认。
  # fail-closed：话题未配置或仍是占位符时不发，只记日志报错。
  case "$BACKUP_TOPIC" in
    ""|*REPLACE_WITH_YOUR_BACKUP_TOPIC*)
      log "ALERT FAILED backup topic not configured (set BACKUP_TOPIC or $STATE_DIR/backup-topic); backup channel skipped: $title: $msg"
      return 1 ;;
  esac
  out=$(curl -sS --max-time 15 -H "Title: $ascii_title" --data-raw "$msg" "$BACKUP_TOPIC" 2>&1)
  log "backup alert output: $out"
  id=$(printf '%s' "$out" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
  if [ -n "$id" ] && curl -sS --max-time 15 "$BACKUP_TOPIC/json?poll=1&since=10m" 2>/dev/null | grep -q "\"id\":\"$id\""; then
    log "ALERT DELIVERED id=$id (read-back verified) $title: $msg"
  else
    log "ALERT FAILED (no read-back) $title: $msg"
  fi
}

probe_sshd() {
  local out
  out=$(timeout 6 bash -c 'exec 3<>/dev/tcp/'"$TABLET"'/8022; IFS= read -r -t 4 line <&3; printf %s "$line"' 2>/dev/null)
  case "$out" in SSH-*) return 0 ;; *) return 1 ;; esac
}
probe_ntfy() {
  curl -s --max-time 10 "http://$TABLET:8902/v1/health" | grep -q '"healthy":true'
}
probe_board() {
  [ "$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "http://$TABLET:8903/")" = "401" ]
}

check() { # check NAME PROBE_FN DISPLAY OWNER
  local name="$1" fn="$2" disp="$3" owner="$4"
  local fail alerted
  fail=$(get "${name}_fail"); fail=${fail:-0}
  alerted=$(get "${name}_alerted"); alerted=${alerted:-0}
  if "$fn"; then
    if [ "$fail" -gt 0 ] || [ "$alerted" = "1" ]; then
      log "$disp recovered"
      [ "$alerted" = "1" ] && alert "$owner" "✅ $disp 已恢复" "$disp 已恢复正常（平板 $TABLET）"
    fi
    set "${name}_fail" 0
    set "${name}_alerted" 0
  else
    fail=$((fail + 1))
    set "${name}_fail" "$fail"
    log "$disp probe fail ($fail/$FAIL_THRESHOLD)"
    if [ "$fail" -ge "$FAIL_THRESHOLD" ] && [ "$alerted" != "1" ]; then
      alert "$owner" "🚨 $disp 死了" "$disp 连续 $fail 次探活失败（平板 $TABLET），请检查"
      set "${name}_alerted" 1
    fi
  fi
}

check sshd probe_sshd "sshd" "hzai"
check ntfy probe_ntfy "ntfy" "hzai"
check board probe_board "看板" "mex"
