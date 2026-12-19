#!/bin/bash
# throttled-watch: record Pi under-voltage/throttling state changes, alert Pi ntfy watchdog topic.
STATE="$HOME/.pi-yoga-heal/throttled.state"
LOG="$HOME/.pi-yoga-heal/throttled.log"
CUR=$(vcgencmd get_throttled 2>/dev/null | cut -d= -f2)
[ -z "$CUR" ] && exit 0
PREV=$(cat "$STATE" 2>/dev/null || echo none)
if [ "$CUR" != "$PREV" ]; then
  echo "$(date -Is) throttled $PREV -> $CUR" >> "$LOG"
  echo "$CUR" > "$STATE"
  PW=$(cat "$HOME/ntfy-pi/watchdog.password" 2>/dev/null)
  if [ -n "$PW" ]; then
    curl -s --max-time 10 -u "watchdog:$PW" -H "Title: pi-watchdog" -H "Tags: pi,power" \
      --data-raw "@hzai Pi 电源状态变化：throttled $PREV -> $CUR（0x1=当前低电压，0x4=当前降频）。日志 ~/.pi-yoga-heal/throttled.log" \
      http://127.0.0.1:8903/watchdog >/dev/null || true
  fi
fi
