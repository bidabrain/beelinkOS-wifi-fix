#!/bin/sh
# WiFi watchdog: keeps a NAS's WiFi link healthy.
# - turns WiFi power saving off (and keeps it off)
# - reconnects WiFi when latency/packet loss shows the link is stuck
# - optional daily proactive reconnect (e.g. right after the router's scheduled reboot)
# Runs inside a container with --network host and NET_ADMIN.

IF=${WIFI_IF:-wlan0}
TARGETS=${PING_TARGETS:-"1.1.1.1 8.8.8.8"}
INTERVAL=${CHECK_INTERVAL:-30}     # seconds between checks
LOSS_LIMIT=${LOSS_LIMIT:-60}       # % packet loss counted as bad
RTT_LIMIT=${RTT_LIMIT:-800}        # ms average latency counted as bad
BAD_LIMIT=${BAD_LIMIT:-3}          # consecutive bad checks before reconnect
COOLDOWN=${COOLDOWN:-300}          # min seconds between reconnects
DAILY_AT=${DAILY_AT-0105}          # HHMM daily reconnect; empty = disabled
POWER_SAVE_OFF=${POWER_SAVE_OFF:-1}
LOG=${LOG_FILE:-/data/watchdog.log}

mkdir -p "$(dirname "$LOG")"

log() {
  line="$(date '+%F %T') $*"
  echo "$line"
  echo "$line" >> "$LOG"
  s=$(wc -c < "$LOG")
  if [ "$s" -gt 2000000 ]; then tail -n 3000 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"; fi
}

ps_off() {
  [ "$POWER_SAVE_OFF" = "1" ] || return 0
  cur=$(iw dev "$IF" get power_save 2>/dev/null | awk '{print $NF}')
  if [ "$cur" = "on" ]; then iw dev "$IF" set power_save off && log "power_save was on -> set off"; fi
}

linkinfo() {
  iw dev "$IF" link 2>/dev/null | awk '/freq/{f=$2} /signal/{s=$2} /rx bitrate/{r=$3} /tx bitrate/{t=$3} END{printf "freq=%s sig=%s rx=%sMbps tx=%sMbps",f,s,r,t}'
}

# prints "loss avg_ms" of the best target
probe() {
  best_loss=100; best_avg=99999
  for t in $TARGETS; do
    out=$(ping -c 5 -W 2 -q "$t" 2>/dev/null)
    loss=$(echo "$out" | sed -n 's/.* \([0-9]*\)% packet loss.*/\1/p'); [ -z "$loss" ] && loss=100
    avg=$(echo "$out" | sed -n 's/.*= [0-9.]*\/\([0-9.]*\)\/.*/\1/p' | cut -d. -f1); [ -z "$avg" ] && avg=99999
    if [ "$loss" -lt "$best_loss" ]; then best_loss=$loss; best_avg=$avg; fi
  done
  echo "$best_loss $best_avg"
}

reconnect() {
  log "RECONNECT ($1) before: $(linkinfo)"
  if nmcli -t general status >/dev/null 2>&1; then
    nmcli device disconnect "$IF" >/dev/null 2>&1
    sleep 3
    nmcli device connect "$IF" >/dev/null 2>&1 || log "nmcli connect failed"
  else
    log "nmcli unavailable, using ip link down/up"
    ip link set "$IF" down; sleep 3; ip link set "$IF" up
  fi
  sleep 20
  ps_off
  set -- $(probe)
  log "after reconnect: loss=$1% avg=${2}ms $(linkinfo)"
  last_rc=$(date +%s)
}

log "watchdog start if=$IF targets='$TARGETS' interval=${INTERVAL}s daily_at='${DAILY_AT}' $(linkinfo)"
ps_off
bad=0; last_rc=0; last_daily=""; n=0
while true; do
  ps_off
  now=$(date +%s); hm=$(date +%H%M); day=$(date +%F)
  if [ -n "$DAILY_AT" ] && [ "$hm" = "$DAILY_AT" ] && [ "$last_daily" != "$day" ]; then
    last_daily=$day
    reconnect "daily $DAILY_AT"
  fi
  set -- $(probe); loss=$1; avg=$2
  if [ "$loss" -ge "$LOSS_LIMIT" ] || [ "$avg" -ge "$RTT_LIMIT" ]; then
    bad=$((bad+1))
    log "BAD $bad/$BAD_LIMIT loss=${loss}% avg=${avg}ms $(linkinfo)"
    if [ "$bad" -ge "$BAD_LIMIT" ] && [ $((now-last_rc)) -ge "$COOLDOWN" ]; then
      reconnect "link bad"; bad=0
    fi
  else
    [ "$bad" -gt 0 ] && log "recovered loss=${loss}% avg=${avg}ms"
    bad=0
  fi
  n=$((n+1))
  [ $((n % 120)) -eq 0 ] && log "heartbeat loss=${loss}% avg=${avg}ms $(linkinfo)"
  sleep "$INTERVAL"
done
