#!/usr/bin/env bash
# Tests for scripts/*.sh using a stand-in `aws` on PATH. No AWS access needed.
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin" "$tmp/state"
pass=0; failn=0
check() {  # description, expected, actual
  if [ "$2" = "$3" ]; then pass=$((pass+1)); echo "  ok    $1"
  else failn=$((failn+1)); echo "  FAIL  $1"; echo "        expected: $2"; echo "        actual:   $3"; fi
}

# Stand-in aws. State files: $STATE/ssm-<region>, $STATE/cfn-<region>, $STATE/stacks (lines "region stack"),
# $STATE/bucket-<stack> (bucket name), $STATE/calls (every mutating call).
cat > "$tmp/bin/aws" <<'STUB'
#!/usr/bin/env bash
S="$FAKE_STATE"; args="$*"
region=""; prev=""
for a in "$@"; do [ "$prev" = "--region" ] && region="$a"; prev="$a"; done
stack=""; prev=""
for a in "$@"; do [ "$prev" = "--stack-name" ] && stack="$a"; prev="$a"; done
case "$1 $2" in
  "ssm get-parameter") cat "$S/ssm-$region" 2>/dev/null || exit 255 ;;
  "cloudformation describe-stacks")
    if [ -f "$S/cfn-$region" ] && [ "${stack#cd-vpn-}" != "$stack" ]; then cat "$S/cfn-$region"
    elif grep -qx "$region $stack" "$S/stacks" 2>/dev/null; then echo ok
    else exit 255; fi ;;
  "cloudformation list-stack-resources") cat "$S/bucket-$stack" 2>/dev/null ;;
  "s3api head-bucket") [ -f "$S/gone-$(echo "$args" | sed 's/.*--bucket //')" ] && exit 255; exit 0 ;;
  *) echo "$args" >> "$S/calls" ;;
esac
STUB
chmod +x "$tmp/bin/aws"
export PATH="$tmp/bin:$PATH" FAKE_STATE="$tmp/state"

echo "ami-drift.sh"
echo ami-new > "$tmp/state/ssm-eu-west-1";  echo ami-new > "$tmp/state/cfn-eu-west-1"
echo ami-new2 > "$tmp/state/ssm-us-east-1"; echo ami-old > "$tmp/state/cfn-us-east-1"
check "no drift prints nothing"        ""                             "$(bash "$here/scripts/ami-drift.sh" eu-west-1)"
check "drift is reported"              "us-east-1 ami-old -> ami-new2" "$(bash "$here/scripts/ami-drift.sh" eu-west-1 us-east-1)"
bash "$here/scripts/ami-drift.sh" us-east-1 >/dev/null; check "detect mode exits 0 on drift" 0 $?
bash "$here/scripts/ami-drift.sh" --fail-on-drift us-east-1 >/dev/null; check "--fail-on-drift exits 1 on drift" 1 $?
bash "$here/scripts/ami-drift.sh" --fail-on-drift eu-west-1 >/dev/null; check "--fail-on-drift exits 0 when current" 0 $?
echo None > "$tmp/state/cfn-eu-west-1"
bash "$here/scripts/ami-drift.sh" eu-west-1 >/dev/null 2>&1; check "unreadable deployed AMI is an error, not 'no drift'" 2 $?
echo ami-new > "$tmp/state/cfn-eu-west-1"; rm "$tmp/state/ssm-eu-west-1"
bash "$here/scripts/ami-drift.sh" eu-west-1 >/dev/null 2>&1; check "unreadable published AMI is an error" 255 $?
bash "$here/scripts/ami-drift.sh" >/dev/null 2>&1; check "no regions is a usage error" 2 $?

echo "delete-pipeline-stacks.sh"
printf 'eu-west-1 VPNPipelineStack\nus-east-1 VPNPipelineStack-support-us-east-1\n' > "$tmp/state/stacks"
echo vpnpipelinestack-artifacts-1 > "$tmp/state/bucket-VPNPipelineStack"
echo vpnpipelinestack-support-1   > "$tmp/state/bucket-VPNPipelineStack-support-us-east-1"
: > "$tmp/state/calls"
out=$(bash "$here/scripts/delete-pipeline-stacks.sh" 2>&1)
check "dry run makes no mutating calls" "" "$(cat "$tmp/state/calls")"
check "dry run plans both existing stacks" "2" "$(echo "$out" | grep -c 'delete-stack')"
check "dry run skips stacks that do not exist" "1" "$(echo "$out" | grep -c 'ap-southeast-2 VPNPipelineStack: not found')"
APPLY=1 bash "$here/scripts/delete-pipeline-stacks.sh" >/dev/null 2>&1
want="s3 rm s3://vpnpipelinestack-artifacts-1 --recursive --only-show-errors
cloudformation delete-stack --region eu-west-1 --stack-name VPNPipelineStack
cloudformation wait stack-delete-complete --region eu-west-1 --stack-name VPNPipelineStack
s3 rb s3://vpnpipelinestack-artifacts-1
s3 rm s3://vpnpipelinestack-support-1 --recursive --only-show-errors
cloudformation delete-stack --region us-east-1 --stack-name VPNPipelineStack-support-us-east-1
cloudformation wait stack-delete-complete --region us-east-1 --stack-name VPNPipelineStack-support-us-east-1
s3 rb s3://vpnpipelinestack-support-1"
check "APPLY=1 empties, deletes, waits, then removes retained buckets, pipelines first" "$want" "$(cat "$tmp/state/calls")"
echo other-bucket > "$tmp/state/bucket-VPNPipelineStack"; : > "$tmp/state/calls"
APPLY=1 bash "$here/scripts/delete-pipeline-stacks.sh" >/dev/null 2>&1; rc=$?
check "refuses a bucket it did not expect" "1" "$rc"
check "...and deletes nothing" "" "$(cat "$tmp/state/calls")"

echo; echo "$pass passed, $failn failed"; [ "$failn" = 0 ]
