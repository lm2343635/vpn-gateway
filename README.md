# vpn-gateway

Share a VPN connection with every device on a network, with nothing installed on those devices.

| Platform | How | Guide |
|---|---|---|
| macOS | Internet Sharing (Wi-Fi or Ethernet) + pf rules | This page |
| Linux (Ubuntu) | A box with several Ethernet ports acts as a router: WAN port in, LAN ports out | [linux/README.md](linux/README.md) |

Linux one-line install (run over SSH as a normal user):

```bash
curl -fsSL https://raw.githubusercontent.com/lm2343635/vpn-gateway/main/linux/install.sh | bash
```

## macOS

Turn a Mac into a VPN gateway. The Mac stays connected to a VPN, and macOS's built-in Internet Sharing hands out Wi-Fi or wired network to other devices. Every device that joins goes through the VPN automatically, with nothing installed on the device.

## Which VPNs work

Any VPN that creates a virtual network interface (utun) on the Mac:

- **Clash-family clients**, such as 5UF VPN (tested), Clash Verge, FlClash and ClashX, with TUN mode on. They are detected automatically, and DNS is handed to the client's own DNS server.
- **Other VPNs**, such as WireGuard, OpenVPN, sing-box and most commercial VPNs. The interface is detected from the route to the internet, and DNS goes to a public resolver (1.1.1.1 by default) through the VPN.

It does **not** work with:

- Proxy-only modes that create no virtual interface, such as Clash's "System Proxy" mode on its own.
- Browser-only proxy extensions.

Only 5UF VPN has been tested so far.

## One-line install

Before you start:

1. **Connect the VPN.** Clash-family clients need `TUN` or `System proxy+TUN` mode.
2. **Turn on Internet Sharing** in System Settings > General > Sharing > Internet Sharing:
   - Share your connection from: the port that goes to your upstream router (for example Ethernet).
   - To devices using: Wi-Fi and/or other Ethernet ports.

Then run this in Terminal on that Mac:

```bash
curl -fsSL https://raw.githubusercontent.com/lm2343635/vpn-gateway/main/install.sh | bash
```

You will be asked for your login password. The installer does three things:

- Loads the rules, so they take effect right away.
- Installs the `vpngw` command.
- Registers a boot-time service. It checks every 15 seconds and reloads the rules after a reboot, a VPN reconnect (the interface may change name), or an Internet Sharing restart.

Running the installer again is safe: it replaces any rules loaded earlier, including ones loaded by hand.

## Commands

After installing, use the `vpngw` command:

```bash
sudo vpngw status
```

```bash
sudo vpngw stop
```

```bash
sudo vpngw start
```

```bash
sudo vpngw uninstall
```

| Command | What it does |
|---|---|
| `status` | Shows Internet Sharing, the VPN interface, the rules and the service, and lists connected devices |
| `start` | Loads the rules |
| `stop` | Removes the rules (Internet Sharing stays on, but devices stop using the VPN) |
| `install` | Installs the boot-time service and loads the rules |
| `uninstall` | Removes the service and the rules |
| `rules` | Prints the pf rules that would be loaded; no root needed |

You can also run a single action without installing:

```bash
curl -fsSL https://raw.githubusercontent.com/lm2343635/vpn-gateway/main/install.sh | bash -s -- status
```

## How it works

Internet Sharing alone is not enough, for two reasons:

- **Traffic skips the VPN.** macOS forwards shared devices' traffic straight out of the upstream port, bypassing the VPN interface.
- **DNS gets poisoned.** Shared devices' DNS queries go to the upstream router and can come back with poisoned answers.

The script adds two rules in a separate pf anchor, `com.apple/100.vpngw`:

```
rdr on bridge100 ... to 192.168.2.1 port 53 -> 192.168.2.1 port 1053
pass in quick on bridge100 route-to (utunX 198.18.0.1) ... to ! <local networks> keep state
```

- **DNS**: queries sent to the gateway go to the local Clash DNS (port 1053) when it is running. Otherwise they go to a public resolver through the VPN.
- **Traffic**: traffic from shared devices to the internet is forced into the VPN interface. Clash-family clients then apply their own rules, for example sending domestic sites direct and everything else through the proxy.

`/etc/pf.conf` is never modified. After `stop` or `uninstall`, everything is back to how it was.

## Settings

Set these as environment variables, for example `sudo VPNGW_TUN=utun5 vpngw start`:

| Variable | Default | Meaning |
|---|---|---|
| `VPNGW_TUN` | auto | Force a VPN interface, e.g. `utun5` |
| `VPNGW_DNS_PORT` | `1053` | Local DNS (Clash) port; public DNS is used when nothing listens on it |
| `VPNGW_DNS_UPSTREAM` | `1.1.1.1` | Public DNS used when there is no local DNS |
| `VPNGW_BRIDGE` | `bridge100` | Bridge created by Internet Sharing |

The boot-time service does not see these variables. If you need them permanently, edit the defaults at the top of `/usr/local/sbin/vpngw`.

The VPN interface is chosen in this order:

1. `VPNGW_TUN`, if set.
2. The utun interface with IP `198.18.0.1`, the Clash-family default.
3. The utun, ipsec or ppp interface that carries the route to 8.8.8.8.

## Running it long term

- **Automatic login**: most VPN clients are GUI apps and only start after a user logs in. Turn on automatic login, and set the VPN client to launch at login and connect automatically.
- **Restart after power failure**:

  ```bash
  sudo pmset autorestart 1
  ```

- **Wi-Fi channel**: the Internet Sharing hotspot uses 2.4 GHz by default. You can change the channel under Wi-Fi Options.

## Logs

The boot-time service logs to `/var/log/vpngw.log`.
