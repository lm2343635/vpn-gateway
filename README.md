# vpn-gateway

Share a VPN connection with every device on a network, with nothing installed on those devices. The gateway machine runs the VPN client, and every device behind it goes through the VPN automatically.

| Platform | How it works | Guide |
|---|---|---|
| macOS | Internet Sharing (Wi-Fi or Ethernet) plus pf rules that push shared traffic into the VPN | [macos/README.md](macos/README.md) |
| Linux (Ubuntu) | A box with several Ethernet ports acts as a router: WAN port in, LAN ports out | [linux/README.md](linux/README.md) |

Tested with the 5UF VPN client. On macOS, any VPN that creates a utun interface should work.

## One-line install

Run this on the gateway machine. It detects macOS or Linux and runs the matching installer:

```bash
curl -fsSL https://raw.githubusercontent.com/lm2343635/vpn-gateway/main/install.sh | bash
```

- **macOS**: connect the VPN and turn on Internet Sharing first. See [macos/README.md](macos/README.md).
- **Linux**: run it over SSH as a normal user (not root). It asks which port is WAN and which are LAN. See [linux/README.md](linux/README.md).

Both platforms install a `vpngw` command afterwards:

| | macOS | Linux |
|---|---|---|
| Status | `sudo vpngw status` | `vpngw status` |
| LAN devices | `sudo vpngw status` (end of output) | `sudo vpngw clients` |
| Remove | `sudo vpngw uninstall` | `vpngw uninstall` |

To run another action through the one-liner, add it at the end, for example `... | bash -s -- status`.

## Repository layout

```
install.sh          detects the OS and runs macos/install.sh or linux/install.sh
macos/
  install.sh        one-line installer for macOS
  vpngw.sh          the vpngw command (pf rules + boot-time LaunchDaemon)
  README.md
linux/
  install.sh        one-line installer for Ubuntu/Debian
  vpngw.sh          the vpngw command (5UF, LAN bridge, DHCP/DNS, NAT, autostart)
  README.md
```
