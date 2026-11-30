#!/bin/bash
# Stand up the BYOVA Lex gateway in the account currently logged in to CloudShell.
set -euo pipefail

STACK_NAME=""
HOST_NAME=""
CERTIFICATE_ARN=""
HOSTED_ZONE_ID=""
ROOT="$(cd "$(dirname "$0")" && pwd)"

usage() {
  cat <<'EOF'
Usage:
  ./deploy.sh --hostname byova.example.com \
    --certificate-arn arn:aws:acm:REGION:ACCOUNT:certificate/ID \
    --hosted-zone-id Z1234567890ABC

The certificate and the public hosted zone must already exist. Run the
command once for each hostname. Each hostname gets its own load balancer
and its own Fargate task. The stack name is the first label of the hostname
unless you pass --stack-name. Run this from AWS CloudShell in the same
region as the certificate.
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
    --certificate-arn)
      CERTIFICATE_ARN="${2:-}"
      shift 2
      ;;
    --hosted-zone-id)
      HOSTED_ZONE_ID="${2:-}"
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

[ -n "$HOST_NAME" ] || die "Pass --hostname"
if [ -z "$STACK_NAME" ]; then
  STACK_NAME="${HOST_NAME%%.*}"
fi
[ -n "$CERTIFICATE_ARN" ] || die "Pass --certificate-arn"
[ -n "$HOSTED_ZONE_ID" ] || die "Pass --hosted-zone-id"
HOSTED_ZONE_ID="${HOSTED_ZONE_ID#/hostedzone/}"

echo "$HOST_NAME" | grep -Eq '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$' \
  || die "Hostname must be a lowercase DNS name"
echo "$STACK_NAME" | grep -Eq '^[a-z][a-z0-9-]{0,27}$' \
  || die "Stack name must be 1-28 lowercase letters, numbers, or hyphens, and start with a letter"
echo "$CERTIFICATE_ARN" | grep -Eq '^arn:aws[a-zA-Z-]*:acm:[a-z0-9-]+:[0-9]{12}:certificate/[A-Za-z0-9-]+$' \
  || die "Certificate ARN is not an ACM certificate ARN"
echo "$HOSTED_ZONE_ID" | grep -Eq '^Z[A-Z0-9]+$' \
  || die "Hosted zone id should look like Z0123456789ABC"

REGION="$(echo "$CERTIFICATE_ARN" | cut -d: -f4)"
export AWS_REGION="$REGION"
export AWS_DEFAULT_REGION="$REGION"
ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
[ -n "$ACCOUNT" ] && [ "$ACCOUNT" != "None" ] || die "AWS CLI is not logged in"

python3 - "$HOST_NAME" "$CERTIFICATE_ARN" "$REGION" <<'PY'
import json, subprocess, sys
host, arn, region = sys.argv[1:4]
raw = subprocess.check_output([
    "aws", "acm", "describe-certificate",
    "--certificate-arn", arn,
    "--region", region,
    "--output", "json",
])
cert = json.loads(raw)["Certificate"]
if cert.get("Status") != "ISSUED":
    sys.exit(f"Certificate status is {cert.get('Status')}. Wait until it is ISSUED.")
names = [cert.get("DomainName") or ""]
names.extend(cert.get("SubjectAlternativeNames") or [])

def covers(name: str) -> bool:
    name = name.lower().rstrip(".")
    if name == host:
        return True
    if name.startswith("*."):
        suffix = name[1:]
        return host.endswith(suffix) and host.count(".") == name.count(".")
    return False

if not any(covers(name.lower()) for name in names if name):
    sys.exit(f"Certificate does not cover {host}. Names: {', '.join(names)}")
PY

ZONE_NAME="$(aws route53 get-hosted-zone --id "$HOSTED_ZONE_ID" --query "HostedZone.Name" --output text)"
ZONE_PRIVATE="$(aws route53 get-hosted-zone --id "$HOSTED_ZONE_ID" --query "HostedZone.Config.PrivateZone" --output text | tr '[:upper:]' '[:lower:]')"
[ "$ZONE_PRIVATE" = "false" ] || die "Hosted zone $HOSTED_ZONE_ID is private. Webex needs a public zone."
ZONE_NAME="${ZONE_NAME%.}"
case "$HOST_NAME" in
  "$ZONE_NAME"|*."$ZONE_NAME") ;;
  *) die "Hostname $HOST_NAME is not inside hosted zone $ZONE_NAME" ;;
esac

VPC="$(aws ec2 describe-vpcs --filters Name=isDefault,Values=true --query "Vpcs[0].VpcId" --output text)"
[ -n "$VPC" ] && [ "$VPC" != "None" ] || die "No default VPC in $REGION. Create one before running this script."

SUBNET_CSV="$(python3 - "$VPC" "$REGION" <<'PY'
import json, subprocess, sys
vpc, region = sys.argv[1:3]
raw = subprocess.check_output([
    "aws", "ec2", "describe-subnets",
    "--region", region,
    "--filters", f"Name=vpc-id,Values={vpc}", "Name=default-for-az,Values=true",
    "--output", "json",
])
subnets = json.loads(raw).get("Subnets", [])
chosen = []
seen = set()
for subnet in sorted(subnets, key=lambda item: item["AvailabilityZone"]):
    zone = subnet["AvailabilityZone"]
    if zone in seen:
        continue
    seen.add(zone)
    chosen.append(subnet["SubnetId"])
    if len(chosen) == 2:
        break
if len(chosen) < 2:
    sys.exit("The default VPC needs public subnets in at least two Availability Zones.")
print(",".join(chosen))
PY
)"

ARTIFACT="byova-cfn-${ACCOUNT}-${REGION}"
if ! aws s3api head-bucket --bucket "$ARTIFACT" >/dev/null 2>&1; then
  if [ "$REGION" = "us-east-1" ]; then
    aws s3api create-bucket --bucket "$ARTIFACT" --region "$REGION"
  else
    aws s3api create-bucket --bucket "$ARTIFACT" --region "$REGION" \
      --create-bucket-configuration "LocationConstraint=$REGION"
  fi
fi
aws s3api put-public-access-block --bucket "$ARTIFACT" --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-encryption --bucket "$ARTIFACT" --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'

PACKAGE="$ROOT/packaged.yaml"
aws cloudformation package \
  --template-file "$ROOT/template.yaml" \
  --s3-bucket "$ARTIFACT" \
  --s3-prefix "packaged/${STACK_NAME}" \
  --output-template-file "$PACKAGE" \
  --region "$REGION"

existing_image=""
if aws cloudformation describe-stacks --stack-name "$STACK_NAME" --region "$REGION" >/dev/null 2>&1; then
  existing_image="$(aws cloudformation describe-stacks --stack-name "$STACK_NAME" --region "$REGION" \
    --query "Stacks[0].Parameters[?ParameterKey=='ImageUri'].ParameterValue" --output text)"
  [ "$existing_image" = "None" ] && existing_image=""
fi

deploy_stack() {
  local image_uri="$1"
  aws cloudformation deploy \
    --template-file "$PACKAGE" \
    --stack-name "$STACK_NAME" \
    --region "$REGION" \
    --capabilities CAPABILITY_NAMED_IAM \
    --no-fail-on-empty-changeset \
    --tags "ByovaHostname=${HOST_NAME}" "ByovaZoneId=${HOSTED_ZONE_ID}" "ByovaDomain=${ZONE_NAME}" \
    --parameter-overrides \
      "HostName=$HOST_NAME" \
      "CertificateArn=$CERTIFICATE_ARN" \
      "HostedZoneId=$HOSTED_ZONE_ID" \
      "VpcId=$VPC" \
      "SubnetIds=$SUBNET_CSV" \
      "ImageUri=$image_uri"
}

echo "Creating stack $STACK_NAME for $HOST_NAME"
deploy_stack "$existing_image"

output_value() {
  aws cloudformation describe-stacks --stack-name "$STACK_NAME" --region "$REGION" \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text
}

CONFIG_BUCKET="$(output_value ConfigBucket)"
PROJECT="$(output_value CodeBuildProject)"
WORKDIR="$(mktemp -d)"
python3 - "$HOST_NAME" "$REGION" "$ROOT/config/gateway.yaml.tpl" "$WORKDIR/gateway.yaml" <<'PY'
import pathlib, sys
host, region, src, dest = sys.argv[1:5]
text = pathlib.Path(src).read_text(encoding="utf-8")
text = text.replace("HOSTNAME_VALUE", host).replace("REGION_VALUE", region)
if "HOSTNAME_VALUE" in text or "REGION_VALUE" in text:
    sys.exit("Gateway config still contains a placeholder.")
pathlib.Path(dest).write_text(text, encoding="utf-8")
PY
aws s3 cp "$WORKDIR/gateway.yaml" "s3://${CONFIG_BUCKET}/gateway.yaml" --sse AES256 --region "$REGION"
rm -rf "$WORKDIR"

echo "Building the gateway image. This usually takes a few minutes..."
BUILD_ID="$(aws codebuild start-build --project-name "$PROJECT" --region "$REGION" --query "build.id" --output text)"
while true; do
  STATUS="$(aws codebuild batch-get-builds --ids "$BUILD_ID" --region "$REGION" --query "builds[0].buildStatus" --output text)"
  echo "Image build: $STATUS"
  case "$STATUS" in
    SUCCEEDED) break ;;
    FAILED|FAULT|STOPPED|TIMED_OUT) die "Image build $STATUS. See CloudWatch log group /aws/codebuild/$STACK_NAME" ;;
  esac
  sleep 20
done

REPO="$(output_value ImageRepository)"
DIGEST="$(aws ecr describe-images --repository-name "$REPO" --region "$REGION" \
  --image-ids imageTag=lab --query "imageDetails[0].imageDigest" --output text)"
IMAGE_URI="${ACCOUNT}.dkr.ecr.${REGION}.amazonaws.com/${REPO}@${DIGEST}"

echo "Starting the Fargate task..."
deploy_stack "$IMAGE_URI"
if [ -n "$existing_image" ] && [ "$IMAGE_URI" = "$existing_image" ]; then
  aws ecs update-service --cluster "$STACK_NAME" --service "$STACK_NAME" --region "$REGION" --force-new-deployment >/dev/null
fi

echo
echo "Gateway is ready."
echo "WebSocket URL: $(output_value WebSocketUrl)"
echo "Service App domain: $(output_value HostName)"
echo "Lab users group: $(output_value LabUserGroup)"
echo "Gateway logs: $(output_value GatewayLogGroup)"
echo "Lex logs: $(output_value LexLogGroup)"
echo
echo "Add the people who will create Lex bots to the IAM group above."
echo "Then register the WebSocket URL in Webex. The README has the exact steps."
