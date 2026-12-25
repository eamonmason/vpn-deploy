#!/usr/bin/env bash
# Manages the devices that can use AmneziaWG, the disguised version of the VPN for
# networks that block WireGuard. Run it in AWS CloudShell, or anywhere with the AWS
# CLI, wireguard-tools and qrencode.
#
#   bash amneziawg-devices.sh add NAME      add a device and show its QR code (SECRET)
#   bash amneziawg-devices.sh list          list devices
#   bash amneziawg-devices.sh remove NAME   remove a device
#
# Everything is kept in one encrypted SSM parameter, which each server reads when it
# starts. The first `add` creates it. A device's private key is shown once, in its
# QR code, and is not stored.
set -euo pipefail

REGION=eu-west-1
PARAM=/vpn-wireguard/AWG_SERVER_CONFIG
# Keep in step with WORLD_OPEN_PORTS in src/vpn_toggle/aws_helpers.py
PORT=41443
# Keep in step with awg0.sh in the vpn-image repo
SUBNET=10.66.66
MTU=1280

die() { echo "$*" >&2; exit 1; }
usage() { die "usage: bash $0 add NAME | list | remove NAME"; }

need() {
  local missing=0 tool
  for tool in "$@"; do command -v "$tool" >/dev/null || missing=1; done
  [ "$missing" = 0 ] && return
  command -v dnf >/dev/null || die "Install these first: $*"
  sudo dnf install -y -q wireguard-tools qrencode >/dev/null
}

# Prints the stored config, or nothing if it has not been created. Any other error
# stops the script, so a failed read can never lead to overwriting the config.
load() {
  local output
  if output=$(aws ssm get-parameter --region "$REGION" --name "$PARAM" --with-decryption \
    --query Parameter.Value --output text 2>&1); then
    printf '%s\n' "$output"
  elif [[ "$output" != *ParameterNotFound* ]]; then
    die "Cannot read $PARAM: $output"
  fi
}

save() { # config on stdin; passed as a file so keys do not appear in the process list
  local file
  file=$(mktemp)
  cat >"$file"
  if ! aws ssm put-parameter --region "$REGION" --name "$PARAM" --type SecureString \
    --overwrite --value "file://$file" >/dev/null; then
    rm -f "$file"
    die "Cannot save $PARAM. Nothing was changed."
  fi
  rm -f "$file"
}

rand() { shuf -i "$1-$2" -n 1; }

new_server() {
  local s1 s2 h
  # Only the original AmneziaWG settings, so any version of the app accepts them.
  # The two padded handshakes must not be the same size (148+S1 != 92+S2).
  s1=$(rand 15 150)
  s2=$(rand 15 150)
  while [ $((s1 + 56)) -eq "$s2" ]; do s2=$(rand 15 150); done
  mapfile -t h < <(shuf -i 5-2147483647 -n 4)
  cat <<EOF
[Interface]
PrivateKey = $(wg genkey)
ListenPort = $PORT
S1 = $s1
S2 = $s2
H1 = ${h[0]}
H2 = ${h[1]}
H3 = ${h[2]}
H4 = ${h[3]}
EOF
}

check_name() {
  [[ "$1" =~ ^[A-Za-z0-9-]{1,15}$ ]] ||
    die "A device name can be up to 15 letters, numbers and hyphens."
}

has_device() { grep -qxF "# device: $2" <<<"$1"; }

add() {
  local name=$1 config endpoint ip="" n client_key psk server_public
  check_name "$name"
  need wg qrencode
  config=$(load)
  [ -n "$config" ] || config=$(new_server)
  if has_device "$config" "$name"; then
    die "$name already exists. Remove it first to create a new profile."
  fi
  for n in $(seq 2 254); do
    if ! grep -qxF "AllowedIPs = $SUBNET.$n/32" <<<"$config"; then ip="$SUBNET.$n"; break; fi
  done
  [ -n "$ip" ] || die "There are no free addresses."
  endpoint=$(aws ssm get-parameter --region "$REGION" --name /vpn-wireguard/RECORD_NAME \
    --query Parameter.Value --output text)

  client_key=$(wg genkey)
  psk=$(wg genpsk)
  server_public=$(sed -n 's/^PrivateKey = //p' <<<"$config" | wg pubkey)
  save <<EOF
$config

# device: $name
[Peer]
PublicKey = $(wg pubkey <<<"$client_key")
PresharedKey = $psk
AllowedIPs = $ip/32
EOF

  clear 2>/dev/null || true
  # No spaces and a thin border, so the code fits on a small screen
  qrencode -t ansiutf8 -l L -m 1 <<EOF
[Interface]
PrivateKey=$client_key
Address=$ip/32
DNS=1.1.1.1
MTU=$MTU
Jc=5
Jmin=50
Jmax=1000
$(grep -E '^(S[12]|H[1-4]) = ' <<<"$config" | sed 's/ = /=/')
[Peer]
PublicKey=$server_public
PresharedKey=$psk
Endpoint=$endpoint:$PORT
AllowedIPs=0.0.0.0/0
PersistentKeepalive=25
EOF
  echo "Scan with the AmneziaWG app, then restart the VPN. Do not share this code."
}

list() {
  local config
  config=$(load)
  [ -n "$config" ] || die "AmneziaWG is not set up. Add a device to set it up."
  awk '/^# device: /{name=$3} /^AllowedIPs = /{print name, $3}' <<<"$config"
}

remove() {
  local name=$1 config
  check_name "$name"
  config=$(load)
  has_device "$config" "$name" || die "There is no device called $name."
  # A device runs from its comment to the next device's comment
  awk -v target="# device: $name" '/^# device: /{skip = ($0 == target)} !skip' <<<"$config" | save
  echo "Removed $name. A running VPN server accepts it until the VPN is restarted."
}

case "${1:-}" in
  add) [ $# -eq 2 ] || usage; add "$2" ;;
  list) list ;;
  remove) [ $# -eq 2 ] || usage; remove "$2" ;;
  *) usage ;;
esac
