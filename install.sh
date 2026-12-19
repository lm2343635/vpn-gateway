#!/bin/bash
# vpn-gateway one-line installer. Detects the OS and runs the matching installer.
#   curl -fsSL https://raw.githubusercontent.com/lm2343635/vpn-gateway/main/install.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/lm2343635/vpn-gateway/main/install.sh | bash -s -- status
set -euo pipefail
RAW="https://raw.githubusercontent.com/lm2343635/vpn-gateway/main"

case "$(uname -s)" in
  Darwin) platform=macos ;;
  Linux)  platform=linux ;;
  *) echo "Unsupported system: $(uname -s). macOS and Ubuntu/Debian Linux are supported." >&2; exit 1 ;;
esac

echo "Detected $platform."
curl -fsSL "$RAW/$platform/install.sh" | bash -s -- "$@"
