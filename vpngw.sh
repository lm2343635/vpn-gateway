#!/bin/bash
# vpngw - route every device behind macOS Internet Sharing through this Mac's VPN
#         (any utun-based VPN; Clash-family clients are detected automatically)
#
# Usage:
#   vpngw.sh start      load the rules (default)
#   vpngw.sh stop       remove the rules
#   vpngw.sh status     show status
#   vpngw.sh rules      print the rules that would be loaded (no root needed)
#   vpngw.sh install    install a boot-time service that keeps the rules loaded
#   vpngw.sh uninstall  remove the service and the rules
#   vpngw.sh watch      foreground loop used by the service
#
# Requires: Internet Sharing turned on (System Settings > General > Sharing),
#           and the VPN connected (Clash-family clients in TUN or System proxy+TUN mode).

set -u

ANCHOR="com.apple/100.vpngw"
CLASH_TUN_ADDR="198.18.0.1"         # default TUN address of Clash-family clients
DNS_PORT="${VPNGW_DNS_PORT:-1053}"  # local DNS (Clash) port; falls back to public DNS if nothing listens
DNS_UPSTREAM="${VPNGW_DNS_UPSTREAM:-1.1.1.1}"  # public DNS, queried through the VPN
FORCE_TUN="${VPNGW_TUN:-}"          # force a VPN interface, e.g. utun5
BRIDGE="${VPNGW_BRIDGE:-bridge100}" # bridge created by Internet Sharing
INTERVAL=15                    # watch interval in seconds

LABEL="local.vpngw"
INSTALL_PATH="/usr/local/sbin/vpngw"
PLIST="/Library/LaunchDaemons/${LABEL}.plist"
LOG="/var/log/vpngw.log"

say()  { printf '%s\n' "$*"; }
ok()   { printf '\033[32m✔\033[0m %s\n' "$*"; }
warn() { printf '\033[33m!\033[0m %s\n' "$*"; }
err()  { printf '\033[31m✘\033[0m %s\n' "$*" >&2; }
ts()   { date '+%F %T'; }

need_root() {
  if [ "$(id -u)" -ne 0 ]; then
    say "Administrator rights required. Enter your login password:"
    exec sudo /bin/bash "$0" "$@"
  fi
}

# Find the VPN interface: VPNGW_TUN > utun with 198.18.0.1 (Clash) > utun/ipsec/ppp carrying the route to the internet
find_tun() {
  if [ -n "$FORCE_TUN" ]; then echo "$FORCE_TUN"; return; fi
  local i
  i=$(ifconfig | awk -v a="$CLASH_TUN_ADDR" '
    /^[a-z0-9]+:/ { i=$1; sub(":","",i) }
    $1=="inet" && $2==a && i ~ /^utun/ { print i; exit }')
  if [ -z "$i" ]; then
    i=$(route -n get 8.8.8.8 2>/dev/null | awk '/interface:/{print $2}')
    case "$i" in utun*|ipsec*|ppp*|tun*) ;; *) i="" ;; esac
  fi
  echo "$i"
}

# Next hop on the VPN interface: route gateway > peer address > own address
tun_gw() {
  local tun="$1" gw
  gw=$(route -n get -ifscope "$tun" 8.8.8.8 2>/dev/null | awk '/gateway:/{print $2}')
  case "$gw" in *.*.*.*) echo "$gw"; return;; esac
  ifconfig "$tun" 2>/dev/null | awk '$1=="inet"{ if ($3=="-->") print $4; else print $2; exit }'
}

# Is something (Clash DNS) listening on DNS_PORT?
local_dns_up() {
  netstat -an -p udp 2>/dev/null | awk -v p=".$DNS_PORT" '{ if (substr($4, length($4)-length(p)+1) == p) f=1 } END { exit !f }'
}

# IPv4 address of the bridge, e.g. 192.168.2.1
bridge_ip() {
  ifconfig "$BRIDGE" 2>/dev/null | awk '$1=="inet"{print $2; exit}'
}

# Bridge subnet (Internet Sharing always uses a /24)
bridge_net() {
  local ip; ip=$(bridge_ip)
  [ -n "$ip" ] && printf '%s.0/24\n' "${ip%.*}"
}

gen_rules() {
  local tun="$1" gw="$2" bip="$3" bnet="$4" dns_to dns_port
  if [ "${5:-local}" = "local" ]; then dns_to="$bip"; dns_port="$DNS_PORT"
  else dns_to="$DNS_UPSTREAM"; dns_port=53; fi
  cat <<EOF
table <vpngw_local> const { 192.168.0.0/16, 10.0.0.0/8, 172.16.0.0/12, 169.254.0.0/16, 127.0.0.0/8, 224.0.0.0/4, 255.255.255.255 }
rdr on $BRIDGE inet proto { tcp udp } from $bnet to $bip port 53 -> $dns_to port $dns_port
pass in quick on $BRIDGE route-to ($tun $gw) inet from $bnet to ! <vpngw_local> keep state
EOF
}

# Check prerequisites; sets TUN/GW/BIP/BNET/DNSMODE
precheck() {
  TUN=$(find_tun); BIP=$(bridge_ip); BNET=$(bridge_net); GW=""
  [ -n "$TUN" ] && GW=$(tun_gw "$TUN")
  if local_dns_up; then DNSMODE=local; else DNSMODE=upstream; fi
  local bad=0
  if [ -z "$BIP" ]; then
    err "$BRIDGE not found: turn on Internet Sharing in System Settings > General > Sharing"; bad=1
  fi
  if [ -z "$TUN" ]; then
    err "VPN interface not found: make sure the VPN is connected (TUN mode for Clash clients), or set VPNGW_TUN=utunN"; bad=1
  elif [ -z "$GW" ]; then
    err "VPN interface $TUN has no IPv4 address, cannot forward"; bad=1
  fi
  return $bad
}

# utun used by the currently loaded rules (empty if none)
loaded_tun() {
  pfctl -a "$ANCHOR" -sr 2>/dev/null | sed -n 's/.*route-to (\(utun[0-9]*\) .*/\1/p' | head -1
}

do_start() {
  precheck || return 1
  local f; f=$(mktemp /tmp/vpngw.XXXXXX)
  gen_rules "$TUN" "$GW" "$BIP" "$BNET" "$DNSMODE" > "$f"
  pfctl -a "$ANCHOR" -f "$f" 2>&1 | grep -vE 'ALTQ|flushing of rules|present in the main|pf.conf|^$' || true
  rm -f "$f"
  pfctl -E >/dev/null 2>&1
  if [ "$(loaded_tun)" = "$TUN" ]; then
    if [ "$DNSMODE" = local ]; then ok "Active: $BNET traffic -> $TUN (VPN), DNS -> local port $DNS_PORT"
    else ok "Active: $BNET traffic -> $TUN (VPN), DNS -> $DNS_UPSTREAM (via VPN)"; fi
    return 0
  fi
  err "Failed to load the rules, run status for details"
  return 1
}

do_stop() {
  pfctl -a "$ANCHOR" -F all >/dev/null 2>&1
  ok "Rules removed (Internet Sharing stays on; devices no longer use the VPN)"
}

do_status() {
  local tun bip lt
  tun=$(find_tun); bip=$(bridge_ip)
  say "== VPN gateway status"
  [ -n "$bip" ] && ok "Internet Sharing: on ($BRIDGE $bip)" || warn "Internet Sharing: off"
  [ -n "$tun" ] && ok "VPN interface: $tun (next hop $(tun_gw "$tun"))" || warn "VPN interface: not found, VPN may be disconnected (TUN mode for Clash clients)"
  if [ "$(id -u)" -eq 0 ]; then
    lt=$(loaded_tun)
    if [ -z "$lt" ]; then warn "Forwarding rules: not loaded"
    elif [ "$lt" = "$tun" ]; then ok "Forwarding rules: loaded (-> $lt)"
    else warn "Forwarding rules: point to $lt but the VPN is on ${tun:-none}, run start again"; fi
  else
    say "  (run with sudo to see whether the rules are loaded)"
  fi
  if launchctl print "system/$LABEL" >/dev/null 2>&1; then
    ok "Boot service: installed"
  else
    say "  Boot service: not installed (run install)"
  fi
  if [ -n "$bip" ]; then
    say "== Connected devices"
    arp -an -i "$BRIDGE" 2>/dev/null | awk -v g="$bip" '{gsub(/[()]/,"",$2)} $2!=g && $2 !~ /^224\./ {print "  " $2 "  " $4}'
  fi
}

do_watch() {
  say "$(ts) vpngw watch started, checking every ${INTERVAL}s"
  local last=""
  while true; do
    local tun bip state
    tun=$(find_tun); bip=$(bridge_ip)
    if [ -n "$tun" ] && [ -n "$bip" ]; then
      if [ "$(loaded_tun)" != "$tun" ]; then
        say "$(ts) rules missing or VPN interface changed (now $tun), reloading"
        do_start
      fi
      state="up:$tun:$bip"
    else
      state="wait:tun=${tun:-none}:bridge=${bip:-none}"
    fi
    if [ "$state" != "$last" ]; then say "$(ts) state: $state"; last="$state"; fi
    sleep "$INTERVAL"
  done
}

do_install() {
  mkdir -p "$(dirname "$INSTALL_PATH")"
  cp "$0" "$INSTALL_PATH" && chmod 755 "$INSTALL_PATH" && chown root:wheel "$INSTALL_PATH"
  cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$INSTALL_PATH</string><string>watch</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
EOF
  chown root:wheel "$PLIST"; chmod 644 "$PLIST"
  launchctl bootout "system/$LABEL" >/dev/null 2>&1
  launchctl bootstrap system "$PLIST"
  ok "Boot service installed: $LABEL (log: $LOG)"
  say "  Rules are reloaded automatically after reboot, VPN reconnect, or Internet Sharing restart"
}

do_uninstall() {
  launchctl bootout "system/$LABEL" >/dev/null 2>&1
  rm -f "$PLIST" "$INSTALL_PATH"
  do_stop
  ok "Boot service removed"
}

cmd="${1:-start}"
case "$cmd" in
  rules)
    TUN=$(find_tun); BIP=$(bridge_ip); BNET=$(bridge_net); GW=""
    [ -n "$TUN" ] && GW=$(tun_gw "$TUN")
    if local_dns_up; then m=local; else m=upstream; fi
    gen_rules "${TUN:-utunX}" "${GW:-0.0.0.0}" "${BIP:-192.168.2.1}" "${BNET:-192.168.2.0/24}" "$m" ;;
  status)    [ "$(id -u)" -ne 0 ] && [ "${2:-}" != "--no-sudo" ] && need_root "$@"; do_status ;;
  start)     need_root "$@"; do_start && do_status ;;
  stop)      need_root "$@"; do_stop ;;
  watch)     need_root "$@"; do_watch ;;
  install)   need_root "$@"; do_install; do_start; do_status ;;
  uninstall) need_root "$@"; do_uninstall ;;
  *) sed -n '2,15p' "$0"; exit 1 ;;
esac
