#!/bin/bash
# vpngw - turn an Ubuntu box into a LAN gateway behind the 5UF VPN client.
#
# Usage (as your normal user, NOT with sudo; it asks for sudo itself):
#   vpngw install      install everything (packages, 5UF, LAN, autostart)
#   vpngw status       show the gateway status
#   vpngw clients      list LAN devices: IP, name, port, online state (sudo adds connections/speed)
#   vpngw lan          (re)apply only the LAN configuration
#   vpngw autostart    (re)apply only the 5UF autostart services
#   vpngw restart-vpn  restart the 5UF client (e.g. after changing the WAN port)
#   vpngw uninstall    remove the LAN configuration and autostart services
#
# Settings (environment variables, or saved in /etc/vpngw.conf after the first install):
#   WAN_IF="enp1s0f0"  LAN_IFS="enp1s0f1 enp1s0f2"  LAN_IP="192.168.50.1"
#   FALLBACK_DNS="223.5.5.5"  FIVEUF_DEB_URL="https://..."
#   VPNGW_DESKTOP=auto|1|0   1 = also install XFCE + xrdp remote desktop; 0 = VNC only
#                            (Xvfb + 5UF + x11vnc); auto (default) = 1 only with >= 2 GB RAM
#   VPNGW_GUI_LIMIT=1|0      1 (default) = run the 5UF window at idle priority on one CPU so its
#                            constant redrawing cannot slow the VPN core down
set -euo pipefail

SELF="/usr/local/bin/vpngw"
CONF="/etc/vpngw.conf"

# ---------- settings ----------
_ENV_WAN_IF="${WAN_IF:-}"; _ENV_LAN_IFS="${LAN_IFS:-}"; _ENV_LAN_IP="${LAN_IP:-}"; _ENV_DESKTOP="${VPNGW_DESKTOP:-}"
# shellcheck disable=SC1090
[ -f "$CONF" ] && . "$CONF"
WAN_IF="${_ENV_WAN_IF:-${WAN_IF:-}}"
LAN_IFS="${_ENV_LAN_IFS:-${LAN_IFS:-}}"
LAN_IP="${_ENV_LAN_IP:-${LAN_IP:-192.168.50.1}}"
VPNGW_DESKTOP="${_ENV_DESKTOP:-${VPNGW_DESKTOP:-auto}}"
if [ "$VPNGW_DESKTOP" = auto ]; then
  # MemTotal of a "2 GB" box is a bit under 2 GiB, so the cut-off is 1.75 GiB
  if [ "$(awk '/^MemTotal:/{print $2}' /proc/meminfo)" -ge 1835008 ]; then VPNGW_DESKTOP=1; else VPNGW_DESKTOP=0; fi
fi
FALLBACK_DNS="${FALLBACK_DNS:-223.5.5.5}"
VPNGW_GUI_LIMIT="${VPNGW_GUI_LIMIT:-1}"
CLASH_DNS="127.0.0.1#1053"
WAN_METRIC=50
BR="br0"
DISPLAY_NUM=":99"
VNC_PORT=5900

# Official 5UF download links (https://www.5ufclub.com/download_app)
FIVEUF_DEB_AMD64="https://www.5ufclub.com/file_download?id=02Whk"
FIVEUF_DEB_ARM64="https://www.5ufclub.com/file_download?id=YBJcZ"

CORE="/usr/share/wufclub/5UFClashCore"
APP="/usr/share/wufclub/wufclub"
APP_DATA="com.top.wuf.wufclub"

NETPLAN_FILE="/etc/netplan/60-vpngw-lan.yaml"
NETWORKD_DROPIN="/etc/systemd/networkd.conf.d/10-vpngw-keep-foreign.conf"
SYSCTL_FILE="/etc/sysctl.d/99-vpngw.conf"
DNSMASQ_FILE="/etc/dnsmasq.d/vpngw-lan.conf"
NFT_FILE="/etc/vpngw-lan.nft"
NFT_UNIT="/etc/systemd/system/vpngw-nat.service"

# ---------- helpers ----------
say()  { printf '%s\n' "$*"; }
step() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
ok()   { printf '\033[32m✔\033[0m %s\n' "$*"; }
warn() { printf '\033[33m!\033[0m %s\n' "$*"; }
die()  { printf '\033[31m✘\033[0m %s\n' "$*" >&2; exit 1; }

ask() { # ask "question" "default" -> answer (reads the terminal even when piped)
  local q="$1" d="$2" a=""
  if [ -r /dev/tty ]; then
    printf '%s [%s]: ' "$q" "$d" > /dev/tty
    IFS= read -r a < /dev/tty || true
  fi
  printf '%s' "${a:-$d}"
}

physical_ifs() { # wired/wireless NICs backed by a real device
  local i
  for i in /sys/class/net/*; do
    i="${i##*/}"
    [ -e "/sys/class/net/$i/device" ] || continue
    case "$i" in br*|docker*|veth*|virbr*|tun*|tap*|utun*) continue ;; esac
    echo "$i"
  done
}

if_info() {
  local i="$1" sp drv mac st
  sp="$(cat "/sys/class/net/$i/speed" 2>/dev/null || true)"; { [ -z "$sp" ] || [ "$sp" -lt 0 ] 2>/dev/null; } && sp="?"
  drv="$(basename "$(readlink -f "/sys/class/net/$i/device/driver" 2>/dev/null)" 2>/dev/null || echo ?)"
  mac="$(cat "/sys/class/net/$i/address" 2>/dev/null)"
  st="$(cat "/sys/class/net/$i/operstate" 2>/dev/null)"
  printf '  %-12s %-17s driver=%-8s link=%-5s speed=%sMb/s\n' "$i" "$mac" "$drv" "$st" "$sp"
}

pick_interfaces() {
  local all def_wan def_lan i
  all="$(physical_ifs | tr '\n' ' ')"
  [ -n "$all" ] || die "No network interfaces found"
  def_wan="${WAN_IF:-$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')}"
  if [ -z "$LAN_IFS" ]; then
    def_lan=""; for i in $all; do [ "$i" != "$def_wan" ] && def_lan="$def_lan $i"; done
    def_lan="${def_lan# }"
  else def_lan="$LAN_IFS"; fi
  say "Network interfaces on this machine:"
  for i in $all; do if_info "$i"; done
  say ""
  say "WAN = the port connected to your router/modem. LAN = ports for the devices that should use the VPN."
  say "Tip: use a gigabit port for the WAN. Ports that are down show no link light until configured."
  WAN_IF="$(ask "WAN interface" "$def_wan")"
  LAN_IFS="$(ask "LAN interface(s), space separated" "$def_lan")"
  LAN_IP="$(ask "LAN gateway address" "$LAN_IP")"
  for i in $WAN_IF $LAN_IFS; do [ -e "/sys/class/net/$i" ] || die "Interface $i not found"; done
  for i in $LAN_IFS; do [ "$i" != "$WAN_IF" ] || die "$i cannot be both WAN and LAN"; done
  [ -n "$LAN_IFS" ] || die "At least one LAN interface is required"
  case "$LAN_IP" in *.*.*.*) ;; *) die "Invalid LAN address $LAN_IP" ;; esac
}

save_conf() {
  sudo tee "$CONF" >/dev/null <<EOF
# vpngw settings (written by 'vpngw install')
WAN_IF="$WAN_IF"
LAN_IFS="$LAN_IFS"
LAN_IP="$LAN_IP"
FALLBACK_DNS="$FALLBACK_DNS"
VPNGW_DESKTOP="$VPNGW_DESKTOP"
VPNGW_GUI_LIMIT="$VPNGW_GUI_LIMIT"
EOF
}

# ---------- root steps (run through: sudo vpngw _root <step> <user>) ----------
root_packages() {
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  if [ "$VPNGW_DESKTOP" = 1 ]; then
    # Desktop for remote desktop (xrdp needs xorgxrdp + Xorg; they are only "recommends")
    apt-get install -y xfce4 xfce4-terminal dbus-x11 xrdp xorgxrdp xserver-xorg-core \
                       xvfb x11vnc curl python3 nftables conntrack
    adduser xrdp ssl-cert >/dev/null 2>&1 || true
    systemctl restart xrdp || true
  else
    # VNC only: 5UF runs on Xvfb and is managed over x11vnc; no desktop, saves RAM and disk
    apt-get install -y --no-install-recommends xvfb x11vnc xauth curl ca-certificates python3 nftables conntrack
  fi
}

root_5uf() {
  local url arch tmp
  if ! dpkg -s vpn5uf >/dev/null 2>&1; then
    arch="$(dpkg --print-architecture)"
    case "$arch" in
      amd64) url="${FIVEUF_DEB_URL:-$FIVEUF_DEB_AMD64}" ;;
      arm64) url="${FIVEUF_DEB_URL:-$FIVEUF_DEB_ARM64}" ;;
      *) die "Unsupported architecture $arch" ;;
    esac
    tmp="$(mktemp -d)"; chmod 755 "$tmp"
    say "Downloading 5UF VPN ($arch) ..."
    # The download (~60 MB) is often slow or reset from China; retry and resume where it stopped
    curl -fL --retry 10 --retry-all-errors --retry-delay 3 -C - -o "$tmp/5uf.deb" "$url"
    dpkg-deb -I "$tmp/5uf.deb" >/dev/null || die "The download is not a valid .deb package"
    chmod 644 "$tmp/5uf.deb"
    apt-get install -y "$tmp/5uf.deb"
    rm -rf "$tmp"
  fi
  # Let the core create the TUN device without a password prompt (as the 5UF FAQ describes)
  chown root:root "$CORE" && chmod u+s,g+s,a+x "$CORE"
  ok "5UF VPN $(dpkg-query -W -f='${Version}' vpn5uf) installed"
}

# Files from older hand-made setups (lan-gateway-setup.sh) that would clash with ours
remove_legacy() {
  if systemctl list-unit-files lan-gateway-nft.service >/dev/null 2>&1; then
    systemctl disable --now lan-gateway-nft.service 2>/dev/null || true
  fi
  nft delete table ip lan_gateway 2>/dev/null || true
  rm -f /etc/systemd/system/lan-gateway-nft.service /etc/lan-gateway.nft \
        /etc/netplan/60-lan-bridge.yaml /etc/dnsmasq.d/lan-gateway.conf \
        /etc/sysctl.d/99-lan-gateway.conf /etc/systemd/networkd.conf.d/10-keep-foreign.conf
}

root_lan() {
  local i prefix lan_list
  prefix="${LAN_IP%.*}"
  remove_legacy
  lan_list="$(echo "$LAN_IFS" | sed 's/ \+/, /g')"

  # networkd must not delete the routes/rules 5UF adds when it restarts
  mkdir -p "$(dirname "$NETWORKD_DROPIN")"
  printf '[Network]\nManageForeignRoutingPolicyRules=no\nManageForeignRoutes=no\n' > "$NETWORKD_DROPIN"

  {
    echo "network:"
    echo "  version: 2"
    echo "  renderer: networkd"
    echo "  ethernets:"
    echo "    $WAN_IF:"
    echo "      dhcp4: true"
    echo "      dhcp4-overrides: {route-metric: $WAN_METRIC}"
    echo "      optional: true"
    for i in $LAN_IFS; do
      echo "    $i: {dhcp4: false, dhcp6: false, link-local: []}"
    done
    echo "  bridges:"
    echo "    $BR:"
    echo "      interfaces: [$lan_list]"
    echo "      addresses: [$LAN_IP/24]"
    echo "      dhcp4: false"
    echo "      dhcp6: false"
    echo "      link-local: []"
    echo "      ignore-carrier: true"
    echo "      parameters: {stp: false, forward-delay: 0}"
  } > "$NETPLAN_FILE"
  chmod 600 "$NETPLAN_FILE"
  netplan generate
  systemctl daemon-reload
  systemctl restart systemd-networkd
  netplan apply

  echo "net.ipv4.ip_forward=1" > "$SYSCTL_FILE"
  sysctl -w net.ipv4.ip_forward=1 >/dev/null

  # Write the dnsmasq config before installing it, so it never binds port 53 on every interface
  mkdir -p /etc/dnsmasq.d
  cat > "$DNSMASQ_FILE" <<EOF
interface=$BR
except-interface=lo
bind-dynamic
no-resolv
strict-order
server=$CLASH_DNS
server=$FALLBACK_DNS
domain-needed
bogus-priv
cache-size=1000
dhcp-authoritative
dhcp-range=$prefix.100,$prefix.250,255.255.255.0,12h
dhcp-option=option:router,$LAN_IP
dhcp-option=option:dns-server,$LAN_IP
EOF
  dpkg -s dnsmasq >/dev/null 2>&1 || DEBIAN_FRONTEND=noninteractive apt-get install -y dnsmasq
  systemctl enable dnsmasq >/dev/null 2>&1
  systemctl restart dnsmasq

  cat > "$NFT_FILE" <<EOF
table ip vpngw
delete table ip vpngw
table ip vpngw {
  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
    ip saddr $prefix.0/24 oifname != "$BR" masquerade
  }
  chain forward {
    type filter hook forward priority mangle; policy accept;
    tcp flags syn tcp option maxseg size set rt mtu
  }
}
EOF
  cat > "$NFT_UNIT" <<EOF
[Unit]
Description=vpngw LAN NAT rules
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/sbin/nft -f $NFT_FILE
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable vpngw-nat.service >/dev/null 2>&1
  systemctl restart vpngw-nat.service
  ok "LAN: $BR ($LAN_IFS) $LAN_IP/24, DHCP $prefix.100-250, WAN $WAN_IF"
}

root_linger() { loginctl enable-linger "$1"; }

# On Xvfb the 5UF window (Flutter, wufclub) is drawn in software and redraws all the time, which
# takes most of a small CPU. The VPN runs in 5UFClashCore, a separate (setuid root) process that
# wufclub starts and talks to over a socket. Freezing wufclub is not an option: the core blocks
# once the socket fills up. Instead wufclub gets SCHED_IDLE on one CPU, and the core (which
# inherits that when wufclub restarts it) is put back to normal priority on all CPUs.
gui_limit_once() {
  local g c all
  all="0-$(( $(nproc) - 1 ))"
  for g in $(pgrep -x wufclub); do
    taskset -a -p -c 0 "$g" >/dev/null 2>&1 || true
    chrt -a -i -p 0 "$g" 2>/dev/null || true
  done
  for c in $(pgrep -x 5UFClashCore); do
    taskset -a -p -c "$all" "$c" >/dev/null 2>&1 || true
    chrt -a -o -p 0 "$c" 2>/dev/null || true
    for t in /proc/"$c"/task/*; do renice -n 0 -p "${t##*/}" >/dev/null 2>&1 || true; done
  done
}
gui_limit_watch() { while :; do gui_limit_once; sleep 10; done; }

GUI_LIMIT_UNIT="/etc/systemd/system/vpngw-gui-limit.service"
root_gui_limit() {
  if [ "$VPNGW_GUI_LIMIT" = 1 ]; then
    cat > "$GUI_LIMIT_UNIT" <<EOF
[Unit]
Description=Keep the 5UF window from starving the 5UF VPN core of CPU

[Service]
ExecStart=$SELF _root gui-limit-watch
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable vpngw-gui-limit.service >/dev/null 2>&1
    systemctl restart vpngw-gui-limit.service
    ok "5UF window limited to idle CPU time"
  else
    systemctl disable --now vpngw-gui-limit.service 2>/dev/null || true
    rm -f "$GUI_LIMIT_UNIT"; systemctl daemon-reload
  fi
}

root_uninstall() {
  systemctl disable --now vpngw-gui-limit.service 2>/dev/null || true
  rm -f "$GUI_LIMIT_UNIT"
  systemctl disable --now vpngw-nat.service 2>/dev/null || true
  nft delete table ip vpngw 2>/dev/null || true
  rm -f "$NETPLAN_FILE" "$SYSCTL_FILE" "$DNSMASQ_FILE" "$NFT_FILE" "$NFT_UNIT" "$NETWORKD_DROPIN"
  systemctl daemon-reload
  systemctl disable --now dnsmasq 2>/dev/null || true
  sysctl -w net.ipv4.ip_forward=0 >/dev/null
  netplan apply
  ip link del "$BR" 2>/dev/null || true
  loginctl disable-linger "$1" 2>/dev/null || true
  ok "LAN configuration removed"
}

# ---------- user steps ----------
user_desktop() {
  [ "$VPNGW_DESKTOP" = 1 ] || return 0
  echo startxfce4 > "$HOME/.xsession"
}

user_vnc_password() {
  mkdir -p "$HOME/.vnc"
  if [ ! -s "$HOME/.vnc/passwd" ]; then
    say "Choose a VNC password (6-8 characters). You will use it to see the 5UF window."
    x11vnc -storepasswd "$HOME/.vnc/passwd" < /dev/tty > /dev/tty 2>&1
  fi
  chmod 600 "$HOME/.vnc/passwd"
}

stop_5uf() {
  systemctl --user stop 5uf-vpn.service 2>/dev/null || true
  pkill -TERM -x wufclub 2>/dev/null || true
  local n; for n in 1 2 3 4 5; do pgrep -x wufclub >/dev/null || break; sleep 1; done
  pkill -KILL -x wufclub 2>/dev/null || true
  pkill -TERM -x 5UFClashCore 2>/dev/null || true
  sleep 2
}

# Turn on "connect automatically when the app starts" and TUN in 5UF's own settings store.
# 5UF regenerates config.json from shared_preferences.json, so both are patched. Never fails.
patch_autorun() {
  python3 -I - "$HOME/.local/share/$APP_DATA" <<'PY' || true
import json, os, sys
d = sys.argv[1]
def fix(cfg):
    a = cfg.setdefault("appSetting", {})
    a["autoRun"] = True
    a["silentLaunch"] = False
    a["autoLaunch"] = False
    tun = cfg.get("patchClashConfig", {}).get("tun")
    if isinstance(tun, dict):
        tun["enable"] = True
    return cfg
sp = os.path.join(d, "shared_preferences.json")
if os.path.exists(sp):
    p = json.load(open(sp))
    if isinstance(p.get("flutter.config"), str):
        p["flutter.config"] = json.dumps(fix(json.loads(p["flutter.config"])), ensure_ascii=False, separators=(",", ":"))
        json.dump(p, open(sp, "w"), ensure_ascii=False)
cj = os.path.join(d, "config.json")
if os.path.exists(cj):
    json.dump(fix(json.load(open(cj))), open(cj, "w"), ensure_ascii=False)
PY
}

user_autostart() {
  local u="$HOME/.config/systemd/user"
  mkdir -p "$u"
  cat > "$u/5uf-xvfb.service" <<EOF
[Unit]
Description=Virtual display $DISPLAY_NUM for 5UF VPN

[Service]
ExecStart=/usr/bin/Xvfb $DISPLAY_NUM -screen 0 1280x800x24 -nolisten tcp
Restart=always
RestartSec=3

[Install]
WantedBy=default.target
EOF
  cat > "$u/5uf-vpn.service" <<EOF
[Unit]
Description=5UF VPN client on the virtual display
Requires=5uf-xvfb.service
After=5uf-xvfb.service network-online.target

[Service]
Environment=DISPLAY=$DISPLAY_NUM
Environment=NO_AT_BRIDGE=1
ExecStartPre=/bin/sleep 3
ExecStartPre=-$SELF _patch-autorun
ExecStart=$APP
Restart=always
RestartSec=10

[Install]
WantedBy=default.target
EOF
  cat > "$u/5uf-vnc.service" <<EOF
[Unit]
Description=VNC view of the 5UF virtual display (port $VNC_PORT)
Requires=5uf-xvfb.service
After=5uf-xvfb.service

[Service]
ExecStart=/usr/bin/x11vnc -display $DISPLAY_NUM -rfbport $VNC_PORT -rfbauth %h/.vnc/passwd -forever -shared -noxdamage -quiet
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
EOF
  systemctl --user daemon-reload
  systemctl --user enable 5uf-xvfb.service 5uf-vpn.service 5uf-vnc.service >/dev/null 2>&1
  stop_5uf
  systemctl --user restart 5uf-xvfb.service
  systemctl --user restart 5uf-vpn.service 5uf-vnc.service
  ok "5UF runs at boot on virtual display $DISPLAY_NUM; VNC on port $VNC_PORT"
}

user_uninstall_autostart() {
  systemctl --user disable --now 5uf-vpn.service 5uf-vnc.service 5uf-xvfb.service 2>/dev/null || true
  rm -f "$HOME/.config/systemd/user/"5uf-{xvfb,vpn,vnc}.service
  systemctl --user daemon-reload
  ok "Autostart services removed"
}

my_ip() { ip -4 -br addr show dev "$WAN_IF" 2>/dev/null | awk '{print $3}' | cut -d/ -f1; }

do_status() {
  step "vpngw status"
  say "WAN: ${WAN_IF:-?}   LAN: ${LAN_IFS:-?} -> $BR ${LAN_IP}"
  for i in $WAN_IF $LAN_IFS; do if_info "$i"; done
  ip -br addr show dev "$BR" 2>/dev/null | sed 's/^/  /' || warn "$BR not found"
  printf '  services: dnsmasq=%s nat=%s' "$(systemctl is-active dnsmasq 2>/dev/null)" "$(systemctl is-active vpngw-nat 2>/dev/null)"
  if [ "$VPNGW_DESKTOP" = 1 ]; then printf ' xrdp=%s\n' "$(systemctl is-active xrdp 2>/dev/null)"; else printf ' (VNC-only, no desktop)\n'; fi
  printf '  5UF: xvfb=%s app=%s vnc=%s gui-limit=%s\n' "$(systemctl --user is-active 5uf-xvfb 2>/dev/null)" "$(systemctl --user is-active 5uf-vpn 2>/dev/null)" "$(systemctl --user is-active 5uf-vnc 2>/dev/null)" "$(systemctl is-active vpngw-gui-limit 2>/dev/null)"
  if ip link show 5UF_VPN >/dev/null 2>&1; then ok "VPN (TUN 5UF_VPN) is up"; else warn "VPN is not connected"; fi
  printf '  ip_forward=%s  boot-autostart(linger)=%s\n' "$(sysctl -n net.ipv4.ip_forward)" "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null)"
  say "  test: google=$(curl -s -m 8 -o /dev/null -w '%{http_code}' https://www.google.com || true) baidu=$(curl -s -m 8 -o /dev/null -w '%{http_code}' https://www.baidu.com || true) country=$(curl -s -m 8 https://ipinfo.io/country || true)"
  say "LAN devices:"
  do_clients | sed 's/^/  /'
}

# Connection-tracking table (root only). Prints nothing when it cannot be read.
conntrack_dump() {
  if command -v conntrack >/dev/null 2>&1; then conntrack -L -f ipv4 2>/dev/null || true
  elif [ -r /proc/net/nf_conntrack ]; then cat /proc/net/nf_conntrack
  fi
}

# One table of LAN devices: DHCP leases + ARP state + bridge port + live connections/speed.
do_clients() {
  local tmp sample=2
  tmp="$(mktemp -d)"
  cp /var/lib/misc/dnsmasq.leases "$tmp/leases" 2>/dev/null || : > "$tmp/leases"
  ip -4 neigh show dev "$BR" > "$tmp/neigh" 2>/dev/null || :
  bridge fdb show br "$BR" > "$tmp/fdb" 2>/dev/null || :
  : > "$tmp/ct1"; : > "$tmp/ct2"; local ctok=0
  if [ "$(id -u)" -eq 0 ] && { command -v conntrack >/dev/null 2>&1 || [ -r /proc/net/nf_conntrack ]; }; then
    ctok=1
    # per-connection byte counters (off by default in the kernel); needed for the speed columns
    sysctl -qw net.netfilter.nf_conntrack_acct=1 2>/dev/null || true
    conntrack_dump > "$tmp/ct1"; sleep "$sample"; conntrack_dump > "$tmp/ct2"
  fi
  python3 -I - "$tmp" "${LAN_IP%.*}." "$sample" "$(id -u)" "$ctok" <<'PY' || true
import os, re, sys, time
d, prefix, sample, uid, ctok = sys.argv[1], sys.argv[2], float(sys.argv[3]), sys.argv[4], sys.argv[5] == "1"
def read(n):
    try: return [l.strip() for l in open(os.path.join(d, n)).read().splitlines()]
    except OSError: return []
dev = {}  # mac -> info
def get(mac):
    return dev.setdefault(mac.lower(), {"mac": mac.lower(), "ip": "", "name": "", "port": "", "state": "", "lease": ""})
now = time.time()
for l in read("leases"):
    f = l.split()
    if len(f) >= 4:
        x = get(f[1]); x["ip"] = f[2]; x["name"] = "" if f[3] == "*" else f[3]
        left = int(f[0]) - now
        x["lease"] = "static" if f[0] == "0" else ("expired" if left <= 0 else f"{int(left//3600)}h{int(left%3600//60):02d}m")
for l in read("neigh"):
    m = re.match(r"(\S+) lladdr (\S+).*?(\w+)$", l)
    if m and m.group(1).startswith(prefix):
        x = get(m.group(2)); x["ip"] = x["ip"] or m.group(1); x["state"] = m.group(3)
for l in read("fdb"):
    m = re.match(r"([0-9a-f:]{17}) dev (\S+)", l)
    if m and "permanent" not in l and m.group(1).lower() in dev:
        dev[m.group(1).lower()]["port"] = m.group(2)
def ct(n):
    out = {}
    for l in read(n):
        s = re.search(r"src=(\S+)", l)
        if not s or not s.group(1).startswith(prefix): continue
        key = l.split(" packets=")[0] if " packets=" in l else re.sub(r" bytes=\d+", "", l)
        key = re.sub(r"^\S+\s+\d+\s+(?=\w+\s+\d+)", "", key)          # drop /proc "ipv4 2" prefix
        key = re.sub(r"^(\w+\s+\d+)\s+\d+\s+", r"\1 ", key)           # drop the timeout counter
        b = [int(v) for v in re.findall(r"bytes=(\d+)", l)]
        out[key] = (s.group(1), b[0] if b else 0, b[1] if len(b) > 1 else 0)
    return out
c1, c2 = ct("ct1"), ct("ct2")
have_ct = ctok
conns, up, down = {}, {}, {}
for k, (ip, o, r) in c2.items():
    conns[ip] = conns.get(ip, 0) + 1
    po, pr = c1.get(k, (ip, 0, 0))[1:]
    up[ip] = up.get(ip, 0) + max(o - po, 0); down[ip] = down.get(ip, 0) + max(r - pr, 0)
acct = any(v for v in list(up.values()) + list(down.values())) or any(b for _, b, _ in c2.values())
def rate(v):
    v = v * 8 / sample
    return "-" if not acct else (f"{v/1e6:.1f}M" if v >= 1e6 else f"{v/1e3:.0f}k" if v >= 1e3 else "0")
def status(x):
    if conns.get(x["ip"]): return "online"
    return {"REACHABLE": "online", "DELAY": "online", "PROBE": "online", "STALE": "idle"}.get(x["state"], "offline")
rows = sorted(dev.values(), key=lambda x: tuple(int(p) for p in x["ip"].split(".")) if x["ip"].count(".") == 3 else (999,))
order = {"online": 0, "idle": 1, "offline": 2}
rows.sort(key=lambda x: order[status(x)])
hdr = ["IP", "NAME", "MAC", "PORT", "STATUS", "LEASE"] + (["CONNS", "DOWN/s", "UP/s"] if have_ct else [])
tab = [hdr]
for x in rows:
    r = [x["ip"] or "?", x["name"] or "-", x["mac"], x["port"] or "-", status(x), x["lease"] or "no lease"]
    if have_ct: r += [str(conns.get(x["ip"], 0)), rate(down.get(x["ip"], 0)), rate(up.get(x["ip"], 0))]
    tab.append(r)
w = [max(len(r[i]) for r in tab) for i in range(len(hdr))]
for r in tab: print("  ".join(c.ljust(w[i]) for i, c in enumerate(r)).rstrip())
on = sum(1 for x in rows if status(x) == "online")
print(f"\n{len(rows)} device(s), {on} online.", end=" ")
if uid != "0": print("Run 'sudo vpngw clients' to add connections and speed.")
elif not ctok: print("Install 'conntrack' for connections and speed: sudo apt install -y conntrack")
elif not acct: print("Speed shows once traffic flows (connection byte counters were just enabled).")
else: print(f"Speed is averaged over {sample:g}s, in bits per second.")
PY
  rm -rf "$tmp"
}

final_notes() {
  local ip; ip="$(my_ip)"
  step "Done"
  say "LAN devices plugged into $LAN_IFS get $(echo "$LAN_IP" | sed 's/\.[0-9]*$/.x/') addresses and use the VPN."
  if ip link show 5UF_VPN >/dev/null 2>&1; then
    ok "5UF is connected."
  else
    say ""
    say "First time only: log in to 5UF and connect."
    say "  1. Open VNC: vnc://${ip:-<this machine>}:$VNC_PORT (macOS: Finder > Go > Connect to Server; Windows: any VNC viewer)"
    say "  2. Log in, pick a server, choose TUN or 'System proxy+TUN' in Settings, and connect."
    say "  From then on 5UF connects by itself at every boot."
  fi
  [ "$VPNGW_DESKTOP" = 1 ] && say "Do not open 5UF inside a remote-desktop (xrdp) session; use VNC to manage it."
  say "Check later with: vpngw status"
}

# ---------- commands ----------
cmd="${1:-}"
case "$cmd" in
  _root)
    [ "$(id -u)" -eq 0 ] || die "internal: needs root"
    case "${2:-}" in
      packages) root_packages ;;
      5uf) root_5uf ;;
      lan) root_lan ;;
      linger) root_linger "$3" ;;
      gui-limit) root_gui_limit ;;
      gui-limit-watch) gui_limit_watch ;;
      uninstall) root_uninstall "$3" ;;
      *) die "internal: unknown root step" ;;
    esac ;;
  _patch-autorun) patch_autorun ;;
  install)
    [ "$(id -u)" -ne 0 ] || die "Run as your normal user (not with sudo); it will ask for sudo"
    [ -x "$SELF" ] || die "Install the script to $SELF first (use install.sh)"
    step "1/6 Choose interfaces"; pick_interfaces
    sudo -v
    save_conf
    if [ "$VPNGW_DESKTOP" = 1 ]; then say "Mode: desktop (XFCE + xrdp) + VNC"; else say "Mode: VNC only (no desktop; set VPNGW_DESKTOP=1 to add XFCE + xrdp)"; fi
    step "2/6 Desktop, remote desktop and VNC packages"; sudo "$SELF" _root packages; user_desktop
    step "3/6 5UF VPN"; sudo "$SELF" _root 5uf
    step "4/6 LAN (bridge, DHCP/DNS, forwarding, NAT)"; sudo "$SELF" _root lan
    step "5/6 Start 5UF at boot"; sudo "$SELF" _root linger "$(id -un)"; user_vnc_password; user_autostart; sudo "$SELF" _root gui-limit
    step "6/6 Waiting up to 60s for the VPN"
    for _ in $(seq 1 30); do ip link show 5UF_VPN >/dev/null 2>&1 && break; sleep 2; done
    final_notes ;;
  lan)
    [ "$(id -u)" -ne 0 ] || die "Run as your normal user"
    pick_interfaces; sudo -v; save_conf; sudo "$SELF" _root lan ;;
  autostart)
    [ "$(id -u)" -ne 0 ] || die "Run as your normal user"
    sudo "$SELF" _root linger "$(id -un)"; user_vnc_password; user_autostart; sudo "$SELF" _root gui-limit ;;
  restart-vpn)
    stop_5uf; systemctl --user start 5uf-vpn.service
    for _ in $(seq 1 30); do ip link show 5UF_VPN >/dev/null 2>&1 && break; sleep 2; done
    ip link show 5UF_VPN >/dev/null 2>&1 && ok "VPN is up" || warn "VPN not up yet; check with VNC" ;;
  status) do_status ;;
  clients) do_clients ;;
  uninstall)
    [ "$(id -u)" -ne 0 ] || die "Run as your normal user"
    user_uninstall_autostart; sudo "$SELF" _root uninstall "$(id -un)"
    say "5UF itself is still installed (remove with: sudo apt remove vpn5uf)." ;;
  *) sed -n '2,/^set -euo/p' "$0" | sed '$d'; exit 1 ;;
esac
