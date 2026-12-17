#!/bin/bash
# vpn-gateway 一键安装 / 管理入口
#   curl -fsSL https://raw.githubusercontent.com/lm2343635/vpn-gateway/main/install.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/lm2343635/vpn-gateway/main/install.sh | bash -s -- stop
set -euo pipefail
RAW="https://raw.githubusercontent.com/lm2343635/vpn-gateway/main"
ACTION="${1:-install}"
tmp="$(mktemp -d /tmp/vpngw.XXXXXX)"
trap 'rm -rf "$tmp"' EXIT
echo "下载 vpngw.sh …"
curl -fsSL "$RAW/vpngw.sh" -o "$tmp/vpngw.sh"
bash -n "$tmp/vpngw.sh"
[ "$(uname)" = "Darwin" ] || { echo "只支持 macOS"; exit 1; }
if [ "$(id -u)" -ne 0 ]; then echo "需要管理员权限，请输入本机登录密码："; fi
sudo /bin/bash "$tmp/vpngw.sh" "$ACTION" < /dev/tty
