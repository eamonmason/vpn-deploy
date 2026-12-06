#!/usr/bin/env bash
# Deletes the CodePipeline stacks that .github/workflows/deploy.yml replaces:
#   VPNPipelineStack            (eu-west-1 and a stray duplicate in ap-southeast-2)
#   VPNPipelineStack-support-*  (cross-region artifact buckets)
# The cd-vpn-* and cd-lambda-* stacks it deployed are separate stacks and are NOT touched.
# DRY RUN unless APPLY=1. Needs an admin profile (not the read-only one).
set -euo pipefail

APPLY="${APPLY:-0}"
PIPELINE_REGIONS="eu-west-1 ap-southeast-2"
SUPPORT_REGIONS="us-east-1 eu-west-2 eu-north-1 ap-southeast-2 ca-central-1 eu-west-3"

run() {
  echo "    + $*"
  if [ "$APPLY" = 1 ]; then "$@"; fi
}

stack_exists() { aws cloudformation describe-stacks --region "$1" --stack-name "$2" >/dev/null 2>&1; }

buckets_of() {
  aws cloudformation list-stack-resources --region "$1" --stack-name "$2" \
    --query "StackResourceSummaries[?ResourceType=='AWS::S3::Bucket'].PhysicalResourceId" --output text
}

# Only ever touch buckets the pipeline stacks created.
check_bucket_name() {
  case "$1" in
    vpnpipelinestack-*) ;;
    *) echo "refusing to touch unexpected bucket '$1'" >&2; exit 1 ;;
  esac
}

empty_bucket() {
  if aws s3api head-bucket --bucket "$1" >/dev/null 2>&1; then run aws s3 rm "s3://$1" --recursive --only-show-errors; fi
}

delete_stack() {  # region stack
  case "$2" in
    VPNPipelineStack|VPNPipelineStack-support-*) ;;
    *) echo "refusing to delete unexpected stack '$2'" >&2; exit 1 ;;
  esac
  if ! stack_exists "$1" "$2"; then echo "  $1 $2: not found, skipping"; return 0; fi
  echo "  $1 $2"
  local buckets b
  buckets=$(buckets_of "$1" "$2")
  # Buckets must be empty or the stack ends in DELETE_FAILED. The pipeline's own
  # artifact bucket is retained on stack deletion, so remove it afterwards.
  for b in $buckets; do check_bucket_name "$b"; empty_bucket "$b"; done
  run aws cloudformation delete-stack --region "$1" --stack-name "$2"
  run aws cloudformation wait stack-delete-complete --region "$1" --stack-name "$2"
  for b in $buckets; do
    if aws s3api head-bucket --bucket "$b" >/dev/null 2>&1; then run aws s3 rb "s3://$b"; fi
  done
}

echo "== pipelines (delete first so nothing uses the support buckets)"
for r in $PIPELINE_REGIONS; do delete_stack "$r" VPNPipelineStack; done
echo "== cross-region support stacks"
for r in $SUPPORT_REGIONS; do delete_stack "$r" "VPNPipelineStack-support-$r"; done

[ "$APPLY" = 1 ] || echo "(dry run: re-run with APPLY=1 to delete)"
echo "Not removed here: the CodeConnections connection 'eamonmason/vpn-deploy' (delete it in the console or with 'aws codeconnections delete-connection')."
