#!/usr/bin/env bash
# Temporary AmneziaWG test, run by hand on ONE running VPN server.
#
# Adds a second tunnel (awg0) beside WireGuard (wg0), with its own keys, port and
# subnet, to find out whether disguised traffic gets through a network that blocks
# WireGuard. Nothing survives the instance being terminated.
#
#   sudo bash awg-test.sh start    build, start, and save a client profile
#   sudo bash awg-test.sh qr       show the client profile as a QR code (SECRET)
#   sudo bash awg-test.sh config   show the client profile as text (SECRET)
#   sudo bash awg-test.sh status   show whether packets arrive (safe to share)
#   sudo bash awg-test.sh stop     remove the tunnel
#
# The security group must also allow inbound UDP on AWG_PORT.
set -euo pipefail

AWG_PORT="${AWG_PORT:-41443}"
# Pinned upstream commits: amneziawg-go v3.1.20261221, amneziawg-tools v3.1.20260812
GO_COMMIT=1015ffbe5c7c17b1911521bdd9c8f63b8bfc5c11
TOOLS_COMMIT=ee0f0a9aa34ff0a0da4b3433b9512781cfe02843

DIR=/opt/awg-test
IFACE=awg0
TABLE=awgtest
SERVER_IP=10.66.66.1
CLIENT_IP=10.66.66.2
MTU=1280

fetch() { # fetch <repo> <commit> <dir>
  rm -rf "$3"
  git init -q "$3"
  git -C "$3" fetch -q --depth 1 "https://github.com/amnezia-vpn/$1" "$2"
  git -C "$3" -c advice.detachedHead=false checkout -q FETCH_HEAD
}

build() {
  if [ -x "$DIR/amneziawg-go" ] && [ -x "$DIR/awg" ]; then return; fi
  echo "Installing build tools..."
  dnf install -y -q golang git make gcc qrencode >/dev/null
  echo "Building AmneziaWG (this can take a few minutes)..."
  fetch amneziawg-go "$GO_COMMIT" "$DIR/src-go"
  fetch amneziawg-tools "$TOOLS_COMMIT" "$DIR/src-tools"
  # Amazon Linux's Go fetches modules from many separate sites by default; use the
  # standard module proxy. HOME is set because Go needs it.
  (cd "$DIR/src-go" && HOME="$DIR" GOTOOLCHAIN=auto \
    GOPROXY=https://proxy.golang.org,direct go build -o "$DIR/amneziawg-go" .)
  make -s -C "$DIR/src-tools/src" wg >/dev/null
  install -m 755 "$DIR/src-tools/src/wg" "$DIR/awg"
}

rand() { shuf -i "$1-$2" -n 1; }

write_configs() {
  if [ -f "$DIR/client.conf" ]; then return; fi
  local server_key client_key psk public_ip token s1 s2 h junk
  server_key=$("$DIR/awg" genkey)
  client_key=$("$DIR/awg" genkey)
  psk=$("$DIR/awg" genpsk)
  public_ip="${AWG_ENDPOINT_IP:-}"
  if [ -z "$public_ip" ]; then
    token=$(curl -sf -m 5 -X PUT http://169.254.169.254/latest/api/token \
      -H 'X-aws-ec2-metadata-token-ttl-seconds: 60')
    public_ip=$(curl -sf -m 5 -H "X-aws-ec2-metadata-token: $token" \
      http://169.254.169.254/latest/meta-data/public-ipv4)
  fi

  # Only the original AmneziaWG settings, so any version of the app accepts them.
  # The two padded handshakes must not be the same size (148+S1 != 92+S2).
  s1=$(rand 15 150)
  s2=$(rand 15 150)
  while [ $((s1 + 56)) -eq "$s2" ]; do s2=$(rand 15 150); done
  mapfile -t h < <(shuf -i 5-2147483647 -n 4)
  junk="S1 = $s1
S2 = $s2
H1 = ${h[0]}
H2 = ${h[1]}
H3 = ${h[2]}
H4 = ${h[3]}"

  cat >"$DIR/server.conf" <<EOF
[Interface]
PrivateKey = $server_key
ListenPort = $AWG_PORT
$junk

[Peer]
PublicKey = $("$DIR/awg" pubkey <<<"$client_key")
PresharedKey = $psk
AllowedIPs = $CLIENT_IP/32
EOF
  cat >"$DIR/client.conf" <<EOF
[Interface]
PrivateKey = $client_key
Address = $CLIENT_IP/32
DNS = 1.1.1.1
MTU = $MTU
Jc = 5
Jmin = 50
Jmax = 1000
$junk

[Peer]
PublicKey = $("$DIR/awg" pubkey <<<"$server_key")
PresharedKey = $psk
Endpoint = $public_ip:$AWG_PORT
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF
}

down() {
  ip link del "$IFACE" 2>/dev/null || true
  nft delete table inet "$TABLE" 2>/dev/null || true
}

# The earlier port 443 test redirected UDP 443 to WireGuard. Left in place it would
# also catch this tunnel's own web traffic (HTTP/3).
remove_443_redirect() {
  local handle
  for handle in $(nft -a list chain inet wireguard prerouting 2>/dev/null |
    sed -n 's/.*udp dport 443 .*redirect.*# handle \([0-9]*\)$/\1/p'); do
    nft delete rule inet wireguard prerouting handle "$handle"
  done
}

start() {
  mkdir -p "$DIR"
  chmod 700 "$DIR"
  umask 077
  build
  write_configs
  down
  remove_443_redirect

  "$DIR/amneziawg-go" "$IFACE" >/dev/null 2>&1
  "$DIR/awg" setconf "$IFACE" "$DIR/server.conf"
  ip addr add "$SERVER_IP/24" dev "$IFACE"
  ip link set "$IFACE" mtu "$MTU" up

  nft -f - <<EOF
table inet $TABLE {
  chain arrivals {
    type filter hook input priority -10; policy accept;
    udp dport $AWG_PORT counter
  }
  chain postrouting {
    type nat hook postrouting priority 100; policy accept;
    iifname "$IFACE" oifname != "$IFACE" masquerade
  }
  chain forward {
    type filter hook forward priority 0; policy accept;
    oifname "$IFACE" tcp flags syn tcp option maxseg size set rt mtu
    iifname "$IFACE" tcp flags syn tcp option maxseg size set rt mtu
  }
}
EOF
  echo
  echo "AmneziaWG is running on UDP port $AWG_PORT."
  echo "Next: allow UDP $AWG_PORT in the security group, then run this script with 'qr'."
}

status() {
  local arrived handshake
  if ! ip link show "$IFACE" >/dev/null 2>&1; then
    echo "The test tunnel is not running."
    exit 1
  fi
  arrived=$(nft list chain inet "$TABLE" arrivals | sed -n 's/.*counter packets \([0-9]*\).*/\1/p')
  handshake=$("$DIR/awg" show "$IFACE" latest-handshakes | awk '{print $2}')
  echo "Packets arrived on UDP $AWG_PORT: $arrived"
  if [ "${handshake:-0}" -gt 0 ]; then
    echo "Last handshake: $(($(date +%s) - handshake)) seconds ago"
  else
    echo "Last handshake: never"
  fi
  "$DIR/awg" show "$IFACE" transfer | awk '{print "Received: " $2 " bytes, sent: " $3 " bytes"}'
}

[ "$(id -u)" -eq 0 ] || { echo "Run this with sudo." >&2; exit 1; }
case "${1:-}" in
  start) start ;;
  qr) # Drop spaces and use a thin border so the code fits on a small screen
    clear 2>/dev/null || true
    sed 's/ = /=/' "$DIR/client.conf" | qrencode -t ansiutf8 -l L -m 1 ;;
  config) cat "$DIR/client.conf" ;;
  status) status ;;
  stop) down; rm -f "$DIR/server.conf" "$DIR/client.conf"; echo "Test tunnel removed." ;;
  *) echo "usage: sudo bash $0 start|qr|config|status|stop" >&2; exit 2 ;;
esac
