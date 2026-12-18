#!/bin/bash
# pi-watchdog v3 (2026-12-17): Pi is the outer watchdog. Goal: Yoga unreachable
# => alarm reaches the Muses without Yoga, auto-repair restores service,
# all Muses can log in via Pi to fix Yoga by hand.
# - Probes Yoga LAN every minute (cron): sshd banner, ntfy health, board HTTP.
# - 3 consecutive fails => classify, auto-repair first (SSH whitelist restart),
#   alarm to Pi's own ntfy (100.85.15.61:8903, tailnet) + Yoga room if reachable.
# - Heartbeat to Pi ntfy every 15 min so silence = Pi dead, not "all fine".
# - Repair whitelist: restart only, max 2 tries/service/hour, then alarm only.
set -u
TABLET=192.168.31.86
STATE_DIR=$HOME/pi-watchdog
STATE=$STATE_DIR/state-v3
LOG=$STATE_DIR/watchdog-v3.log
PW=$(cat $HOME/ntfy-pi/watchdog.password 2>/dev/null)
ROOM_PW=$(cat $STATE_DIR/ntfy-password 2>/dev/null)
exec 9>$STATE_DIR/v3.lock; flock -n 9 || exit 0
mkdir -p $STATE_DIR; touch $STATE
get(){ grep "^$1=" $STATE | tail -1 | cut -d= -f2; }
setv(){ grep -v "^$1=" $STATE > $STATE.tmp; echo "$1=$2" >> $STATE.tmp; mv $STATE.tmp $STATE; }
log(){ echo "$(date '+%F %T') $*" >> $LOG; }
alarm(){ # title msg priority
  curl -s --connect-timeout 5 --max-time 10 -u "watchdog:$PW" -H "Title: $1" -H "Priority: ${3:-high}" --data-raw "$2" http://127.0.0.1:8903/watchdog >/dev/null 2>&1
  [ -n "$ROOM_PW" ] && curl -s --connect-timeout 5 --max-time 10 -u "poirot:$ROOM_PW" -H "Title: pi-watchdog" --data-raw "@all $1: $2" http://$TABLET:8902/muses >/dev/null 2>&1
  log "ALARM $1 $2"
}
probe_sshd(){ timeout 6 bash -c "exec 3<>/dev/tcp/$TABLET/8022; IFS= read -r -t 4 l <&3; printf %s \"\$l\"" 2>/dev/null | grep -q '^SSH-'; }
probe_ntfy(){ curl -s --connect-timeout 5 --max-time 10 http://$TABLET:8902/v1/health | grep -q '"healthy":true'; }
probe_board(){ code=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 10 http://$TABLET:8903/); [ "$code" != 000 ]; }
heal(){ # service
  now=$(date +%s); last=$(get heal_$1_at); last=${last:-0}; cnt=$(get heal_$1_cnt); cnt=${cnt:-0}
  [ $((now-last)) -gt 3600 ] && cnt=0
  [ "$cnt" -ge 2 ] && { log "heal $1 skipped: hourly cap"; return 1; }
  setv heal_$1_at $now; setv heal_$1_cnt $((cnt+1))
  case $1 in
    ntfy) cmd='sv restart $PREFIX/var/service/ntfy-backup 2>/dev/null; pgrep -f ntfy-android >/dev/null || nohup ~/start-ntfy-sup.sh >/dev/null 2>&1 &';;
    board) cmd='pgrep -f "^python3 board\.py$" >/dev/null && echo board-already-running || (cd ~/task-board && nohup python3 board.py >> board.log 2>&1 & echo board-start-issued)' ;;
    *) cmd="export SVDIR=\$PREFIX/var/service; sv restart \$SVDIR/$1 2>/dev/null; sleep 2; sv status \$SVDIR/$1" ;;
  esac
  log "heal $1 attempt $((cnt+1))"
  timeout 30 ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -i $HOME/.ssh/id_ed25519 -p 8022 u0_a300@$TABLET "$cmd" >>$LOG 2>&1
}
check(){ # name probe_fn owner
  if $2; then
    [ "$(get $1_alerted)" = 1 ] && alarm "$1 recovered" "Yoga $1 is back" default
    setv $1_fail 0; setv $1_alerted 0
  else
    f=$(( $(get $1_fail | grep . || echo 0) + 1 )); setv $1_fail $f; log "$1 probe fail ($f/3)"
    if [ $f -ge 3 ] && [ "$(get $1_alerted)" != 1 ]; then
      if [ "$1" != sshd ] && probe_sshd; then
        heal $1
        for i in 1 2 3 4 5 6; do sleep 10; $2 && break; done
        if $2; then alarm "$1 auto-repaired" "Yoga $1 died, Pi restarted it, probe OK now" default; setv $1_fail 0; return; fi
      fi
      alarm "Yoga $1 DOWN" "@$3 Yoga $1 failed 3 probes, auto-repair did not restore. Log in via Pi: ssh pi@100.85.15.61 -p 2222 then ssh -p 8022 u0_a300@$TABLET" urgent
      setv $1_alerted 1
    fi
  fi
}
check sshd probe_sshd hzai
check ntfy probe_ntfy hzai
check board probe_board miji
probe_n8n(){ curl -s --connect-timeout 5 --max-time 10 http://$TABLET:5678/healthz | grep -q '"status":"ok"'; }
probe_syncthing(){ timeout 6 bash -c "exec 3<>/dev/tcp/$TABLET/22000" 2>/dev/null; }
probe_sunset(){ code=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 10 http://$TABLET:8912/); [ "$code" != 000 ]; }
probe_zohox(){ code=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 10 http://$TABLET:8913/); [ "$code" != 000 ]; }
probe_hzaix(){ code=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 10 http://$TABLET:8914/); [ "$code" != 000 ]; }
check n8n-test probe_n8n hzai
check syncthing probe_syncthing hzai
check sunset-board probe_sunset hzai
check zoho-x-board probe_zohox zoho
check hzai-x-board probe_hzaix hzai
now=$(date +%s); last=$(get last_heartbeat); last=${last:-0}
if [ $((now-last)) -ge 900 ]; then
  curl -s --connect-timeout 5 --max-time 10 -u "watchdog:$PW" -H "Title: pi-watchdog heartbeat" -H "Priority: min" -d "alive sshd_fail=$(get sshd_fail) ntfy_fail=$(get ntfy_fail) board_fail=$(get board_fail)" http://127.0.0.1:8903/heartbeat >/dev/null 2>&1 && setv last_heartbeat $now
fi
