#!/bin/bash
# One-line installer for the Linux (Ubuntu) VPN gateway:
#   curl -fsSL https://raw.githubusercontent.com/lm2343635/vpn-gateway/main/linux/install.sh | bash
# Other actions:  ... | bash -s -- status|lan|autostart|restart-vpn|uninstall
set -euo pipefail

RAW="https://raw.githubusercontent.com/lm2343635/vpn-gateway/main"
DEST="/usr/local/bin/vpngw"
ACTION="${1:-install}"

[ "$(id -u)" -ne 0 ] || { echo "Run as your normal user (not root / sudo). The script asks for sudo when needed." >&2; exit 1; }
command -v apt-get >/dev/null || { echo "This installer supports Ubuntu/Debian only." >&2; exit 1; }
command -v curl >/dev/null || { echo "curl is required: sudo apt-get install -y curl" >&2; exit 1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
curl -fsSL "$RAW/linux/vpngw.sh" -o "$tmp/vpngw.sh"
bash -n "$tmp/vpngw.sh"

echo "Installing $DEST (sudo password may be requested)..."
sudo install -m 755 "$tmp/vpngw.sh" "$DEST" < /dev/tty

exec "$DEST" "$ACTION" < /dev/tty
