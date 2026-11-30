#!/bin/bash
# Delete one gateway station: its load balancer, Fargate task, and DNS alias.
set -euo pipefail

HOST_NAME=""
DOMAIN=""
HOSTED_ZONE_ID=""
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"

usage() {
  cat <<'EOF'
Usage:
  ./delete.sh --hostname byova-gateway2.example.com \
    --domain example.com \
    --region us-east-1

Finds the station created for that hostname in that domain and deletes it.
The load balancer, Fargate task, image, log groups, and DNS alias are removed.
The certificate, the hosted zone, and Lex bots are left in the account.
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
    --domain)
      DOMAIN="${2:-}"
      shift 2
      ;;
    --hosted-zone-id)
      HOSTED_ZONE_ID="${2:-}"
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
[ -n "$DOMAIN" ] || [ -n "$HOSTED_ZONE_ID" ] || die "Pass --domain"
[ -n "$REGION" ] || die "Pass --region, or run this in CloudShell so AWS_REGION is set."
HOSTED_ZONE_ID="${HOSTED_ZONE_ID#/hostedzone/}"
DOMAIN="${DOMAIN%.}"

echo "$HOST_NAME" | grep -Eq '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$' \
  || die "Hostname must be a lowercase DNS name"
echo "$REGION" | grep -Eq '^[a-z]{2}-[a-z]+-[0-9]+$' \
  || die "Region must look like us-east-1"
if [ -n "$DOMAIN" ]; then
  echo "$DOMAIN" | grep -Eq '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$' \
    || die "Domain must be a lowercase DNS name"
  case "$HOST_NAME" in
    "$DOMAIN"|*."$DOMAIN") ;;
    *) die "Hostname $HOST_NAME is not inside domain $DOMAIN" ;;
  esac
fi
if [ -n "$HOSTED_ZONE_ID" ]; then
  echo "$HOSTED_ZONE_ID" | grep -Eq '^Z[A-Z0-9]+$' \
    || die "Hosted zone id should look like Z0123456789ABC"
fi

export AWS_REGION="$REGION"
export AWS_DEFAULT_REGION="$REGION"

if [ -z "$HOSTED_ZONE_ID" ]; then
  HOSTED_ZONE_ID="$(python3 - "$DOMAIN" <<'PY'
import json, subprocess, sys
domain = sys.argv[1].lower().rstrip(".") + "."
marker = None
found = []
while True:
    cmd = ["aws", "route53", "list-hosted-zones", "--output", "json"]
    if marker:
        cmd.extend(["--marker", marker])
    data = json.loads(subprocess.check_output(cmd))
    for zone in data.get("HostedZones", []):
        if zone.get("Name", "").lower() == domain and not zone.get("Config", {}).get("PrivateZone", False):
            found.append(zone["Id"].rsplit("/", 1)[-1])
    if not data.get("IsTruncated"):
        break
    marker = data.get("NextMarker")
    if not marker:
        break
if len(found) != 1:
    sys.exit(f"Expected one public hosted zone for {domain.rstrip('.')}, found {len(found)}.")
print(found[0])
PY
)"
fi

STACK_NAME="$(python3 - "$HOST_NAME" "$HOSTED_ZONE_ID" "$REGION" <<'PY'
import json, subprocess, sys
host, zone, region = sys.argv[1:4]

def aws(*args):
    return json.loads(subprocess.check_output(["aws", *args, "--output", "json"]))

tagged = aws(
    "resourcegroupstaggingapi", "get-resources",
    "--region", region,
    "--resource-type-filters", "cloudformation:stack",
    "--tag-filters", f"Key=ByovaHostname,Values={host}", f"Key=ByovaZoneId,Values={zone}",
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
    if params.get("HostName") == host and params.get("HostedZoneId") == zone:
        matched.append(name)

matched = sorted(set(matched))
if len(matched) != 1:
    sys.exit(f"Expected one station for {host} in zone {zone}, found {len(matched)}.")
print(matched[0])
PY
)"

echo "Deleting stack $STACK_NAME for $HOST_NAME in zone $HOSTED_ZONE_ID"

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

echo "Deleted $HOST_NAME. The certificate, the domain, and Lex bots were not removed."
