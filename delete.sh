#!/bin/bash
# Remove the gateway stack, its config files, and the small upload bucket.
set -euo pipefail

STACK_NAME="byova-gateway"
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"

usage() {
  cat <<'EOF'
Usage:
  ./delete.sh --region us-east-1
  ./delete.sh --region us-east-1 --stack-name byova-gateway

This deletes the CloudFormation stack and the two S3 buckets the deploy
script uses. Lex bots are left in the account.
EOF
}

die() {
  echo "Error: $*" >&2
  exit 1
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --region)
      REGION="${2:-}"
      shift 2
      ;;
    --stack-name)
      STACK_NAME="${2:-}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "Unknown argument: $1"
      ;;
  esac
done

[ -n "$REGION" ] || die "Pass --region, or run this in CloudShell so AWS_REGION is set."
export AWS_REGION="$REGION"
export AWS_DEFAULT_REGION="$REGION"
ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"

empty_bucket() {
  local bucket="$1"
  if aws s3api head-bucket --bucket "$bucket" >/dev/null 2>&1; then
    echo "Emptying s3://$bucket"
    aws s3 rm "s3://$bucket" --recursive
  fi
}

empty_bucket "byova-config-${ACCOUNT}-${REGION}"
empty_bucket "byova-cfn-${ACCOUNT}-${REGION}"

if aws cloudformation describe-stacks --stack-name "$STACK_NAME" >/dev/null 2>&1; then
  echo "Deleting stack $STACK_NAME"
  aws cloudformation delete-stack --stack-name "$STACK_NAME"
  aws cloudformation wait stack-delete-complete --stack-name "$STACK_NAME"
fi

aws ssm delete-parameter --name "/byova/${STACK_NAME}/known-bots" >/dev/null 2>&1 || true

if aws s3api head-bucket --bucket "byova-cfn-${ACCOUNT}-${REGION}" >/dev/null 2>&1; then
  aws s3 rb "s3://byova-cfn-${ACCOUNT}-${REGION}"
fi

echo "Deleted. Lex bots were not removed."
