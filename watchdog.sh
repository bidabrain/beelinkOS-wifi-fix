#!/bin/sh
# WiFi watchdog: keeps a NAS's WiFi link healthy.
#   1. turns WiFi power saving off (and keeps it off)
#   2. when latency/packet loss shows the link is stuck -> reconnect WiFi
#   3. when the AP->NAS rate stays stuck at a very low value (e.g. 6.5Mbps MCS0) -> reconnect WiFi
#      (this state still passes ping, so latency/loss alone cannot see it)
#   4. if the link is still stuck after reconnecting -> reboot the host (rate limited)
#   5. optional daily proactive reconnect (e.g. right after the router's scheduled reboot)
# Runs inside a container with --network host, NET_ADMIN and /run/dbus mounted.

IF=${WIFI_IF:-wlan0}
TARGETS=${PING_TARGETS:-"1.1.1.1 8.8.8.8"}
INTERVAL=${CHECK_INTERVAL:-30}            # seconds between checks
LOSS_LIMIT=${LOSS_LIMIT:-60}              # % packet loss counted as bad
RTT_LIMIT=${RTT_LIMIT:-800}               # ms average latency counted as bad
BAD_LIMIT=${BAD_LIMIT:-3}                 # consecutive bad checks before reconnect
COOLDOWN=${COOLDOWN:-300}                 # min seconds between reconnects
RX_MIN=${RX_MIN:-20}                      # Mbps; rx bitrate below this counts as stuck (0 = disabled)
RX_BAD_LIMIT=${RX_BAD_LIMIT:-10}          # consecutive low-rx checks before reconnect (~5 min)
RX_COOLDOWN=${RX_COOLDOWN:-1800}          # min seconds between low-rx reconnects
DAILY_AT=${DAILY_AT-0105}                 # HHMM daily reconnect; empty = disabled
POWER_SAVE_OFF=${POWER_SAVE_OFF:-1}
REBOOT_ON_FAIL=${REBOOT_ON_FAIL:-1}       # reboot host when reconnect does not help
REBOOT_MIN_INTERVAL=${REBOOT_MIN_INTERVAL:-21600}  # at most one reboot per 6h
BOOT_GRACE=${BOOT_GRACE:-900}             # no checks during the first 15 min after host boot
DATA=${DATA_DIR:-/data}
LOG=${LOG_FILE:-$DATA/watchdog.log}
REBOOT_STAMP=$DATA/last_reboot

mkdir -p "$DATA" "$(dirname "$LOG")"

log() {
  line="$(date '+%F %T') $*"
  echo "$line"
  echo "$line" >> "$LOG"
  s=$(wc -c < "$LOG")
  if [ "$s" -gt 2000000 ]; then tail -n 3000 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"; fi
}

host_uptime() { cut -d. -f1 /proc/uptime; }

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

rx_rate() { iw dev "$IF" link 2>/dev/null | awk '/rx bitrate/{print $3; exit}'; }

# true when rx bitrate is known and below RX_MIN
rx_low() {
  [ "$RX_MIN" != "0" ] && [ -n "$1" ] && awk -v r="$1" -v m="$RX_MIN" 'BEGIN{exit !(r+0 < m+0)}'
}

is_bad() { [ "$1" -ge "$LOSS_LIMIT" ] || [ "$2" -ge "$RTT_LIMIT" ]; }

# LAN check via ARP (works even when the router ignores ping).
# Returns 0 when the WiFi hop to the router is healthy (>=3 of 5 replies, all < 200ms).
lan_ok() {
  gw=$(ip route 2>/dev/null | awk -v i="$IF" '$1=="default" && $0 ~ ("dev " i) {print $3; exit}')
  [ -z "$gw" ] && return 1
  out=$(arping -c 5 -w 8 -I "$IF" "$gw" 2>/dev/null)
  replies=$(echo "$out" | grep -c "reply from")
  slow=$(echo "$out" | grep "reply from" | sed -n 's/.* \([0-9.]*\)ms.*/\1/p' | awk '$1>200' | wc -l)
  log "arp gw=$gw replies=$replies/5 slow=$slow"
  [ "$replies" -ge 3 ] && [ "$slow" -eq 0 ]
}

# returns 0 if the link is healthy after reconnecting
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
  last_rc=$(date +%s)
  sleep 20; ps_off
  set -- $(probe)
  log "after reconnect: loss=$1% avg=${2}ms $(linkinfo)"
  is_bad "$1" "$2" || return 0
  sleep 60
  set -- $(probe)
  log "after reconnect +60s: loss=$1% avg=${2}ms $(linkinfo)"
  ! is_bad "$1" "$2"
}

reboot_host() {
  [ "$REBOOT_ON_FAIL" = "1" ] || { log "reconnect did not help; REBOOT_ON_FAIL=0, not rebooting"; return; }
  if lan_ok; then
    log "WiFi hop to router looks healthy -> internet/router problem, not rebooting"
    return
  fi
  now=$(date +%s); last=$(cat "$REBOOT_STAMP" 2>/dev/null || echo 0)
  if [ $((now-last)) -lt "$REBOOT_MIN_INTERVAL" ]; then
    log "reconnect did not help, but last reboot was $(( (now-last)/60 )) min ago (< $((REBOOT_MIN_INTERVAL/60)) min) -> not rebooting"
    return
  fi
  echo "$now" > "$REBOOT_STAMP"
  log "REBOOT: reconnect did not fix the link, rebooting host $(linkinfo)"
  sync
  dbus-send --system --print-reply --dest=org.freedesktop.login1 /org/freedesktop/login1 \
    org.freedesktop.login1.Manager.Reboot boolean:false >/dev/null 2>&1 \
    || log "REBOOT request via logind failed (is /run/dbus mounted?)"
  sleep 300
}

log "watchdog start if=$IF targets='$TARGETS' interval=${INTERVAL}s daily_at='${DAILY_AT}' rx_min=${RX_MIN}Mbps reboot_on_fail=$REBOOT_ON_FAIL host_uptime=$(host_uptime)s $(linkinfo)"
ps_off
bad=0; rxbad=0; last_rx_rc=0; last_rc=0; last_daily=""; n=0; grace_logged=0
while true; do
  ps_off
  up=$(host_uptime)
  if [ "$up" -lt "$BOOT_GRACE" ]; then
    [ "$grace_logged" = 0 ] && { log "host booted ${up}s ago, waiting until ${BOOT_GRACE}s before checking"; grace_logged=1; }
    sleep "$INTERVAL"; continue
  fi
  now=$(date +%s); hm=$(date +%H%M); day=$(date +%F)
  if [ -n "$DAILY_AT" ] && [ "$hm" = "$DAILY_AT" ] && [ "$last_daily" != "$day" ]; then
    last_daily=$day
    reconnect "daily $DAILY_AT" || reboot_host
  fi
  set -- $(probe); loss=$1; avg=$2
  if is_bad "$loss" "$avg"; then
    bad=$((bad+1))
    log "BAD $bad/$BAD_LIMIT loss=${loss}% avg=${avg}ms $(linkinfo)"
    if [ "$bad" -ge "$BAD_LIMIT" ] && [ $((now-last_rc)) -ge "$COOLDOWN" ]; then
      reconnect "link bad" || reboot_host
      bad=0
    fi
  else
    [ "$bad" -gt 0 ] && log "recovered loss=${loss}% avg=${avg}ms"
    bad=0
    # ping just ran, so the rx bitrate reflects fresh traffic
    rx=$(rx_rate)
    if rx_low "$rx"; then
      rxbad=$((rxbad+1))
      { [ "$rxbad" -le "$RX_BAD_LIMIT" ] || [ $((rxbad % 60)) -eq 0 ]; } && log "LOW-RX $rxbad/$RX_BAD_LIMIT rx=${rx}Mbps (< ${RX_MIN}) loss=${loss}% avg=${avg}ms $(linkinfo)"
      if [ "$rxbad" -ge "$RX_BAD_LIMIT" ] && [ $((now-last_rx_rc)) -ge "$RX_COOLDOWN" ]; then
        last_rx_rc=$now
        reconnect "rx stuck at ${rx}Mbps" || reboot_host
        rxbad=0
      fi
    else
      [ "$rxbad" -gt 0 ] && log "rx recovered rx=${rx}Mbps"
      rxbad=0
    fi
  fi
  n=$((n+1))
  [ $((n % 120)) -eq 0 ] && log "heartbeat loss=${loss}% avg=${avg}ms $(linkinfo)"
  sleep "$INTERVAL"
done
