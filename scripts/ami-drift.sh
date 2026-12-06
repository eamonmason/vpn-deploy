#!/usr/bin/env bash
# Compares the AMI each regional VM stack was last deployed with against the
# AMI vpn-image has published to SSM. Prints one line per drifted region:
#   <region> <deployed-ami> -> <published-ami>
# Usage: ami-drift.sh [--fail-on-drift] <region>...
# Exit: 0 no drift (or drift, without --fail-on-drift); 1 drift with
# --fail-on-drift; 2 a value could not be read (never guess).
set -euo pipefail

fail_on_drift=0
if [ "${1:-}" = "--fail-on-drift" ]; then fail_on_drift=1; shift; fi
[ "$#" -ge 1 ] || { echo "usage: $0 [--fail-on-drift] region..." >&2; exit 2; }

drift=0
for region in "$@"; do
  published=$(aws ssm get-parameter --region "$region" --name /vpn-wireguard/WIREGUARD_IMAGE \
    --query Parameter.Value --output text)
  # CloudFormation records the AMI the SSM parameter resolved to at the last update.
  deployed=$(aws cloudformation describe-stacks --region "$region" \
    --stack-name "cd-vpn-${region}-VPNVMDeployStack" \
    --query "Stacks[0].Parameters[?contains(ParameterKey, 'WIREGUARDIMAGE')].ResolvedValue | [0]" \
    --output text)
  case "$published" in ami-*) ;; *) echo "$region: cannot read published AMI ('$published')" >&2; exit 2 ;; esac
  case "$deployed" in ami-*) ;; *) echo "$region: cannot read deployed AMI ('$deployed')" >&2; exit 2 ;; esac
  if [ "$published" != "$deployed" ]; then
    echo "$region $deployed -> $published"
    drift=1
  fi
done

if [ "$fail_on_drift" = 1 ] && [ "$drift" = 1 ]; then exit 1; fi
exit 0
