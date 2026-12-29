#!/bin/bash
# Delete one gateway station: its load balancer and Fargate task. DNS is left unchanged.
set -euo pipefail

HOST_NAME=""
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"

usage() {
  cat <<'EOF'
Usage:
  ./delete.sh --hostname byova-gateway.cisco-sre.com --region us-east-1
  ./delete.sh --hostname byova-gateway2.cisco-sre.com --region us-east-1

Finds the station created for that hostname and deletes the load balancer,
Fargate task, image, and log groups. The DNS record, the certificate, and
Lex bots are left in the account.
EOF
}

die() {
  echo "Error: $*" >&2
  exit 1
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --hostname)
      HOST_NAME="${2:-}"
      shift 2
      ;;
    --region)
      REGION="${2:-}"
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

[ -n "$HOST_NAME" ] || die "Pass --hostname"
[ -n "$REGION" ] || die "Pass --region, or run this in CloudShell so AWS_REGION is set."

echo "$HOST_NAME" | grep -Eq '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$' \
  || die "Hostname must be a lowercase DNS name"
echo "$REGION" | grep -Eq '^[a-z]{2}-[a-z]+-[0-9]+$' \
  || die "Region must look like us-east-1"

export AWS_REGION="$REGION"
export AWS_DEFAULT_REGION="$REGION"

STACK_NAME="$(python3 - "$HOST_NAME" "$REGION" <<'PY'
import json, subprocess, sys
host, region = sys.argv[1:3]

def aws(*args):
    return json.loads(subprocess.check_output(["aws", *args, "--output", "json"]))

tagged = aws(
    "resourcegroupstaggingapi", "get-resources",
    "--region", region,
    "--resource-type-filters", "cloudformation:stack",
    "--tag-filters", f"Key=ByovaHostname,Values={host}",
)
names = []
for item in tagged.get("ResourceTagMappingList", []):
    arn = item.get("ResourceARN", "")
    marker = ":stack/"
    if marker not in arn:
        continue
    names.append(arn.split(marker, 1)[1].split("/", 1)[0])

if not names:
    candidate = host.split(".", 1)[0]
    probe = subprocess.run(
        ["aws", "cloudformation", "describe-stacks", "--region", region, "--stack-name", candidate],
        capture_output=True, text=True,
    )
    if probe.returncode == 0:
        names.append(candidate)

matched = []
for name in names:
    data = aws("cloudformation", "describe-stacks", "--region", region, "--stack-name", name)
    params = {item["ParameterKey"]: item.get("ParameterValue", "") for item in data["Stacks"][0].get("Parameters", [])}
    if params.get("HostName") == host:
        matched.append(name)

matched = sorted(set(matched))
if len(matched) != 1:
    sys.exit(f"Expected one station for {host}, found {len(matched)}.")
print(matched[0])
PY
)"

echo "Deleting stack $STACK_NAME for $HOST_NAME. DNS records are not changed."

CONFIG_BUCKET="$(aws cloudformation describe-stacks --stack-name "$STACK_NAME" --region "$REGION" \
  --query "Stacks[0].Outputs[?OutputKey=='ConfigBucket'].OutputValue" --output text)"
if [ -n "$CONFIG_BUCKET" ] && [ "$CONFIG_BUCKET" != "None" ] \
  && aws s3api head-bucket --bucket "$CONFIG_BUCKET" >/dev/null 2>&1; then
  echo "Emptying s3://$CONFIG_BUCKET"
  aws s3 rm "s3://$CONFIG_BUCKET" --recursive
fi

aws cloudformation delete-stack --stack-name "$STACK_NAME" --region "$REGION"
aws cloudformation wait stack-delete-complete --stack-name "$STACK_NAME" --region "$REGION"
aws ssm delete-parameter --name "/byova/${STACK_NAME}/known-bots" --region "$REGION" >/dev/null 2>&1 || true

echo "Deleted the load balancer and Fargate task for $HOST_NAME. DNS, the certificate, and Lex bots were not removed."
