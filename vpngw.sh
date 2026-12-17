#!/bin/bash
# vpngw — 让 macOS「互联网共享」下的设备全部走本机 VPN（任意 utun 类 VPN，Clash 系自动识别）
#
# 用法：
#   vpngw.sh start      加载规则（默认）
#   vpngw.sh stop       移除规则
#   vpngw.sh status     查看状态
#   vpngw.sh rules      只打印将要加载的规则（不需要 root）
#   vpngw.sh install    安装为开机自启的系统服务（自动检测并重载规则）
#   vpngw.sh uninstall  卸载系统服务并移除规则
#   vpngw.sh watch      前台循环检测（系统服务内部使用）
#
# 前提：已在「系统设置 → 通用 → 共享 → 互联网共享」中开启共享，
#       并且 VPN 已连接（Clash 系客户端需使用 TUN 或「System proxy+TUN」模式）。

set -u

ANCHOR="com.apple/100.vpngw"
CLASH_TUN_ADDR="198.18.0.1"         # Clash 系客户端 TUN 的默认地址
DNS_PORT="${VPNGW_DNS_PORT:-1053}"  # 本机 DNS（Clash）监听端口；没有在监听时改用公共 DNS
DNS_UPSTREAM="${VPNGW_DNS_UPSTREAM:-1.1.1.1}"  # 公共 DNS，查询本身也走 VPN
FORCE_TUN="${VPNGW_TUN:-}"          # 手动指定 VPN 网卡，例如 utun5
BRIDGE="${VPNGW_BRIDGE:-bridge100}" # 互联网共享创建的网桥
INTERVAL=15                    # watch 模式检测间隔（秒）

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
    say "需要管理员权限，请输入本机登录密码："
    exec sudo /bin/bash "$0" "$@"
  fi
}

# 找到 VPN 的虚拟网卡：手动指定 > Clash 的 198.18.0.1 > 去往公网的路由所在的 utun/ipsec/ppp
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

# VPN 网卡上的下一跳：路由表里的网关 > 网卡对端地址 > 网卡自身地址
tun_gw() {
  local tun="$1" gw
  gw=$(route -n get -ifscope "$tun" 8.8.8.8 2>/dev/null | awk '/gateway:/{print $2}')
  case "$gw" in *.*.*.*) echo "$gw"; return;; esac
  ifconfig "$tun" 2>/dev/null | awk '$1=="inet"{ if ($3=="-->") print $4; else print $2; exit }'
}

# 本机是否有程序在监听 DNS_PORT（Clash 系客户端的 DNS）
local_dns_up() {
  netstat -an -p udp 2>/dev/null | awk -v p=".$DNS_PORT" '{ if (substr($4, length($4)-length(p)+1) == p) f=1 } END { exit !f }'
}

# 网桥的 IPv4 地址（如 192.168.2.1）
bridge_ip() {
  ifconfig "$BRIDGE" 2>/dev/null | awk '$1=="inet"{print $2; exit}'
}

# 网桥所在网段（按 /24 处理，互联网共享默认就是 /24）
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

# 检查前提，成功时设置 TUN/BIP/BNET
precheck() {
  TUN=$(find_tun); BIP=$(bridge_ip); BNET=$(bridge_net); GW=""
  [ -n "$TUN" ] && GW=$(tun_gw "$TUN")
  if local_dns_up; then DNSMODE=local; else DNSMODE=upstream; fi
  local bad=0
  if [ -z "$BIP" ]; then
    err "没找到 $BRIDGE：请先在 系统设置 → 通用 → 共享 中打开「互联网共享」"; bad=1
  fi
  if [ -z "$TUN" ]; then
    err "没找到 VPN 网卡：请确认 VPN 已连接（Clash 系需开 TUN 模式），或用 VPNGW_TUN=utunN 手动指定"; bad=1
  elif [ -z "$GW" ]; then
    err "VPN 网卡 $TUN 没有 IPv4 地址，无法转发"; bad=1
  fi
  return $bad
}

# 当前已加载的规则里用的是哪个 utun（没有则为空）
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
    if [ "$DNSMODE" = local ]; then ok "已生效：$BNET 的流量 → $TUN（VPN），DNS → 本机 $DNS_PORT 端口"
    else ok "已生效：$BNET 的流量 → $TUN（VPN），DNS → $DNS_UPSTREAM（经 VPN）"; fi
    return 0
  fi
  err "规则加载失败，请运行 status 查看"
  return 1
}

do_stop() {
  pfctl -a "$ANCHOR" -F all >/dev/null 2>&1
  ok "已移除规则（互联网共享本身不受影响，设备会恢复为不走 VPN）"
}

do_status() {
  local tun bip lt
  tun=$(find_tun); bip=$(bridge_ip)
  say "== VPN 网关状态"
  [ -n "$bip" ] && ok "互联网共享：已开启（$BRIDGE $bip）" || warn "互联网共享：未开启"
  [ -n "$tun" ] && ok "VPN 网卡：$tun（下一跳 $(tun_gw "$tun")）" || warn "VPN 网卡：未找到，VPN 可能没连（Clash 系需开 TUN 模式）"
  if [ "$(id -u)" -eq 0 ]; then
    lt=$(loaded_tun)
    if [ -z "$lt" ]; then warn "转发规则：未加载"
    elif [ "$lt" = "$tun" ]; then ok "转发规则：已加载（→ $lt）"
    else warn "转发规则：指向 $lt，但当前 TUN 是 ${tun:-无}，需要重新 start"; fi
  else
    say "  （规则加载情况需要 sudo 才能查看）"
  fi
  if launchctl print "system/$LABEL" >/dev/null 2>&1; then
    ok "开机自启服务：已安装"
  else
    say "  开机自启服务：未安装（可运行 install）"
  fi
  if [ -n "$bip" ]; then
    say "== 已连接设备"
    arp -an -i "$BRIDGE" 2>/dev/null | awk -v g="$bip" '{gsub(/[()]/,"",$2)} $2!=g && $2 !~ /^224\./ {print "  " $2 "  " $4}'
  fi
}

do_watch() {
  say "$(ts) vpngw watch 启动，每 ${INTERVAL}s 检测一次"
  local last=""
  while true; do
    local tun bip state
    tun=$(find_tun); bip=$(bridge_ip)
    if [ -n "$tun" ] && [ -n "$bip" ]; then
      if [ "$(loaded_tun)" != "$tun" ]; then
        say "$(ts) 规则缺失或 TUN 变化（当前 $tun），重新加载"
        do_start
      fi
      state="up:$tun:$bip"
    else
      state="wait:tun=${tun:-none}:bridge=${bip:-none}"
    fi
    if [ "$state" != "$last" ]; then say "$(ts) 状态：$state"; last="$state"; fi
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
  ok "已安装开机自启服务：$LABEL（日志 $LOG）"
  say "  以后开机、VPN 重连、互联网共享开关后都会自动重新加载规则"
}

do_uninstall() {
  launchctl bootout "system/$LABEL" >/dev/null 2>&1
  rm -f "$PLIST" "$INSTALL_PATH"
  do_stop
  ok "已卸载开机自启服务"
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
  *) sed -n '2,13p' "$0"; exit 1 ;;
esac
