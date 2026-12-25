#!/usr/bin/env bash
# Tests scripts/amneziawg-devices.sh with stand-ins for aws, wg and qrencode.
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
pass=0; failn=0
check() {  # description, expected, actual
  if [ "$2" = "$3" ]; then pass=$((pass+1)); echo "  ok    $1"
  else failn=$((failn+1)); echo "  FAIL  $1"; echo "        expected: $2"; echo "        actual:   $3"; fi
}

# The parameter is the file $FAKE_STATE/config. $FAIL makes that call fail.
cat > "$tmp/bin/aws" <<'STUB'
#!/usr/bin/env bash
case "$2 $*" in
  "$FAIL "*) echo "An error occurred (AccessDeniedException)" >&2; exit 254 ;;
  get-parameter*RECORD_NAME*) echo vpn.example.com ;;
  get-parameter*) cat "$FAKE_STATE/config" 2>/dev/null && exit
    echo "An error occurred (ParameterNotFound)" >&2; exit 254 ;;
  put-parameter*) args="$*"; value=${args##*--value file://}; cp "${value%% *}" "$FAKE_STATE/config" ;;
esac
STUB
cat > "$tmp/bin/wg" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  pubkey) echo "pub-$(cat)" ;;
  *) echo "$1-$RANDOM$RANDOM$RANDOM" ;;
esac
STUB
printf '#!/usr/bin/env bash\ncat\n' > "$tmp/bin/qrencode"
chmod +x "$tmp"/bin/*
export PATH="$tmp/bin:$PATH" FAKE_STATE="$tmp" FAIL=none
run() { bash "$here/scripts/amneziawg-devices.sh" "$@" 2>&1; }
config="$tmp/config"
value() { sed -n "s/^$1 *= *//p" <<<"$2" | head -1; }

echo "amneziawg-devices.sh"
run list >/dev/null; check "list before set-up is an error" 1 $?
profile=$(run add ipad); check "the first add succeeds" 0 $?
check "the config has one server section" 1 "$(grep -c '^\[Interface\]' "$config")"
for key in S1 S2 H1 H2 H3 H4; do
  check "$key is the same on both sides" "$(value $key "$(cat "$config")")" "$(value $key "$profile")"
done
check "the profile uses the server's key" "pub-$(value PrivateKey "$(cat "$config")")" "$(value PublicKey "$profile")"
check "the server knows the device's key" "pub-$(value PrivateKey "$profile")" "$(value PublicKey "$(cat "$config")")"
check "the profile uses the shared VPN name" "vpn.example.com:41443" "$(value Endpoint "$profile")"
check "the device's private key is not stored" 0 "$(grep -cF "$(value PrivateKey "$profile")" <(grep -v PublicKey "$config"))"
check "the port matches the one the Lambda opens" 1 "$(grep -c "WORLD_OPEN_PORTS = .*(\"udp\", $(value ListenPort "$(cat "$config")"))" "$here/src/vpn_toggle/aws_helpers.py")"

server=$(sed '/^# device/,$d' "$config")
run add phone >/dev/null
run add laptop >/dev/null
check "each device has its own address" "ipad 10.66.66.2/32
phone 10.66.66.3/32
laptop 10.66.66.4/32" "$(run list)"
check "adding devices keeps the server settings" "$server" "$(sed '/^# device/,$d' "$config")"

run remove phone >/dev/null
check "remove takes out only that device" "ipad 10.66.66.2/32
laptop 10.66.66.4/32" "$(run list)"
check "...and its whole section" 2 "$(grep -c '^\[Peer\]' "$config")"
run add tablet >/dev/null
check "a freed address is used again" "tablet 10.66.66.3/32" "$(run list | tail -1)"

before=$(cat "$config")
run add ipad >/dev/null; check "a duplicate name is refused" 1 $?
run add 'bad name' >/dev/null; check "an invalid name is refused" 1 $?
run remove nobody >/dev/null; check "removing an unknown device is an error" 1 $?
FAIL=get-parameter run add new >/dev/null; check "stops if the config cannot be read" 1 $?
FAIL=put-parameter run remove ipad >/dev/null; check "remove reports a failed save" 1 $?
out=$(FAIL=put-parameter run add new); check "add reports a failed save" 1 $?
check "...and shows no profile" 0 "$(grep -c PrivateKey <<<"$out")"
check "none of these changed the config" "$before" "$(cat "$config")"

echo; echo "$pass passed, $failn failed"; [ "$failn" = 0 ]
