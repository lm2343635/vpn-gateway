# vpn-gateway for Linux (Ubuntu)

Turn a small Ubuntu box with two or more network ports into a VPN router:

- One port (**WAN**) connects to your existing router or modem.
- The other ports (**LAN**) are bridged together. Devices plugged into them get an address by DHCP, and all their traffic goes through the VPN. Nothing is installed on those devices.

The VPN client is **5UF VPN** (a Clash-family GUI app). It runs on a virtual display, so it works on a headless server and starts by itself at boot.

Tested on Ubuntu Server 24.04 with a Celeron G1840, 4 GB RAM and an Intel X550-T2 NIC. LAN clients reached Google through the VPN after a reboot with nobody logged in.

## Requirements

- Ubuntu 22.04 or 24.04 (Server is fine), amd64 or arm64. About 1 GB of RAM is enough; 2 GB or more is more comfortable.
- At least two Ethernet ports. Use a gigabit port for the WAN.
- SSH access as a normal user with sudo rights.
- A 5UF VPN account.

## One-line install

SSH into the box as your normal user (not root) and run:

```bash
curl -fsSL https://raw.githubusercontent.com/lm2343635/vpn-gateway/main/linux/install.sh | bash
```

The installer:

1. Lists the network ports and asks which is the WAN, which are the LAN, and the LAN address (default `192.168.50.1`). The defaults are the port with the current default route as the WAN and all other ports as the LAN.
2. Installs Xvfb and x11vnc. On boxes with 2 GB of RAM or more it also installs XFCE and xrdp (remote desktop). Smaller boxes get VNC only, which is all 5UF needs. Override with `VPNGW_DESKTOP=1` (desktop) or `VPNGW_DESKTOP=0` (VNC only), e.g. `curl -fsSL .../install.sh | VPNGW_DESKTOP=0 bash`.
3. Downloads and installs 5UF VPN from the official site, and lets its core create the TUN device without a password prompt.
4. Sets up the LAN: a `br0` bridge, DHCP and DNS (dnsmasq), IP forwarding and NAT (nftables).
5. Makes 5UF start at boot on a virtual display, viewable over VNC on port 5900. It asks you to choose a VNC password.

It asks for your sudo password. Running it again is safe; it keeps your saved choices as defaults.

> If you run it over SSH through the port you choose as WAN, the connection may drop for a moment while the network is reconfigured. If the WAN port changes, the box may get a new address from your router.

## First login (once)

5UF has no command-line login, so do this once with a VNC viewer:

1. Connect to `vnc://<box address>:5900` (macOS: Finder > Go > Connect to Server; Windows: any VNC viewer) with the VNC password you chose.
2. Log in to 5UF, pick a server, choose `TUN` or `System proxy+TUN` mode, and connect.

From then on, 5UF connects by itself at every boot, and the gateway works with nobody logged in.

Use VNC, not remote desktop (if installed), to manage 5UF. Opening a second copy of 5UF inside an xrdp session conflicts with the one already running.

## Commands

```bash
vpngw status
```

```bash
vpngw restart-vpn
```

| Command | What it does |
|---|---|
| `status` | Shows ports, bridge, services, VPN state, a connectivity test and LAN devices |
| `clients` | Lists LAN devices (see below) |
| `install` | Runs the full install again |
| `lan` | Asks for the ports again and re-applies only the LAN setup |
| `autostart` | Re-applies only the 5UF boot services |
| `restart-vpn` | Restarts 5UF. Needed after the WAN port or WAN address changes |
| `uninstall` | Removes the LAN setup and boot services. 5UF itself stays installed |

Run them as your normal user; they ask for sudo when needed. Choices are saved in `/etc/vpngw.conf`. You can also set `WAN_IF`, `LAN_IFS`, `LAN_IP` and `FALLBACK_DNS` as environment variables.

### Seeing the devices on the LAN

```bash
sudo vpngw clients
```

```
IP              NAME        MAC                PORT      STATUS   LEASE     CONNS  DOWN/s  UP/s
192.168.50.134  PC-10       aa:bb:cc:00:00:01  enp1s0f1  online   11h06m    41     10.0M   80k
192.168.50.20   -           aa:bb:cc:00:00:09  enp1s0f2  online   no lease  3      0       0
192.168.50.150  iPhone      aa:bb:cc:00:00:02  -         idle     0h49m     0      0       0
```

It combines:

- **DHCP leases** (`/var/lib/misc/dnsmasq.leases`): name and lease time. A lease stays for 12 hours after a device leaves, so a lease alone does not mean it is online.
- **ARP state** (`ip neigh show dev br0`): `online` means it talked recently, `idle` means quiet for a while, `offline` means it no longer answers. Devices with a fixed IP and no lease show up here too.
- **Bridge MAC table** (`bridge fdb show br br0`): which LAN port the device is plugged into.
- **Connection tracking** (`conntrack -L`, root only): the number of open connections and the download/upload speed over 2 seconds, in bits per second. The first run turns on the kernel's per-connection byte counters, so speed shows from connections opened after that.

Without `sudo` it shows only the first five columns. To keep it on screen: `sudo watch -n 3 vpngw clients`.

For a closer look:

```bash
sudo conntrack -L -s 192.168.50.134
```

```bash
sudo apt install -y iftop && sudo iftop -i br0 -n
```

## How it works

- **Routing**: 5UF creates a TUN device (`5UF_VPN`) and adds policy routing rules (`not from all iif lo lookup 2022`). Forwarded LAN traffic therefore enters the VPN by itself, and Clash rules decide what goes direct and what goes through the proxy.
- **Keeping 5UF's routes**: a systemd-networkd drop-in sets `ManageForeignRoutingPolicyRules=no` and `ManageForeignRoutes=no`. Without it, any networkd restart deletes 5UF's rules and the LAN silently stops using the VPN.
- **DNS**: dnsmasq on `br0` forwards to the Clash DNS on `127.0.0.1:1053` (fake-IP), with a public resolver (`223.5.5.5`) as fallback when 5UF is not running.
- **NAT**: nftables masquerades LAN traffic leaving any interface except `br0`, and clamps TCP MSS to the path MTU.
- **Boot**: `loginctl enable-linger` plus three systemd user services: `5uf-xvfb` (virtual display `:99`), `5uf-vpn` (the 5UF app) and `5uf-vnc` (x11vnc). Before each start, the script turns on 5UF's "connect on launch" setting in `~/.local/share/com.top.wuf.wufclub/shared_preferences.json`.
- **CPU use of the 5UF window**: on a virtual display the 5UF window (Flutter) is drawn in software and redraws all the time, which can take most of a small CPU and slow the VPN down. The VPN itself runs in a separate process (`5UFClashCore`). The `vpngw-gui-limit` system service keeps the window at idle priority (`SCHED_IDLE`) on one CPU, and the core at normal priority on all CPUs. The window still works over VNC, just more slowly while the CPU is busy. Turn it off with `VPNGW_GUI_LIMIT=0` in `/etc/vpngw.conf`, then run `vpngw autostart`. (Pausing the window instead does not work: the core stops forwarding once the window stops reading its messages.)

Files created:

| File | Purpose |
|---|---|
| `/etc/netplan/60-vpngw-lan.yaml` | WAN DHCP and the `br0` bridge |
| `/etc/systemd/networkd.conf.d/10-vpngw-keep-foreign.conf` | Keeps 5UF's routes |
| `/etc/sysctl.d/99-vpngw.conf` | IP forwarding |
| `/etc/dnsmasq.d/vpngw-lan.conf` | DHCP and DNS for the LAN |
| `/etc/vpngw-lan.nft`, `vpngw-nat.service` | NAT rules |
| `~/.config/systemd/user/5uf-*.service` | 5UF at boot |

## Troubleshooting

- **No link light on a port**: some NICs (e.g. Intel X550) power down a port that is administratively down. It lights up once the port is configured as WAN or LAN.
- **LAN devices are online but not through the VPN**: run `vpngw status`. If the WAN port or address changed, run `vpngw restart-vpn`.
- **A node stops working**: open VNC and pick another server in 5UF.
- **After updating 5UF**: the update replaces the core and removes its root permission. Run `vpngw install` again.
- **Remote desktop shows a black screen**: log out of the old session, or end it with `pkill -u $USER xfce4-session`, then reconnect.
- **Power failure**: enable "Restore on AC power loss" in the BIOS so the box boots by itself.
