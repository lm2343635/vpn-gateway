#!/bin/bash
# vpn-gateway one-line installer / manager
#   curl -fsSL https://raw.githubusercontent.com/lm2343635/vpn-gateway/main/macos/install.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/lm2343635/vpn-gateway/main/macos/install.sh | bash -s -- stop
set -euo pipefail
RAW="https://raw.githubusercontent.com/lm2343635/vpn-gateway/main"
ACTION="${1:-install}"
tmp="$(mktemp -d /tmp/vpngw.XXXXXX)"
trap 'rm -rf "$tmp"' EXIT
echo "Downloading vpngw.sh ..."
curl -fsSL "$RAW/macos/vpngw.sh" -o "$tmp/vpngw.sh"
bash -n "$tmp/vpngw.sh"
[ "$(uname)" = "Darwin" ] || { echo "macOS only"; exit 1; }
if [ "$(id -u)" -ne 0 ]; then echo "Administrator rights required. Enter your login password:"; fi
sudo /bin/bash "$tmp/vpngw.sh" "$ACTION" < /dev/tty
