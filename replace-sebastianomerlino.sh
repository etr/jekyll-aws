#!/usr/bin/env bash
# Replace sebastianomerlino.com's drifted infrastructure with a fresh stack
# from this repo's cloudformation.yml, then redeploy content via pipeline.
#
# Current state (verified 2026-12-16):
#   - Stack sebastianomerlino-com: pipeline + dev bucket + approval only.
#   - Stack sebastianomerlino-com-edge: CleanUrlsFunction + OAC.
#   - Production bucket sebastianomerlino.com and CloudFront distribution
#     E1ZKP0H6NRP4WF are orphans in no stack.
# This script deletes all of the above and creates one stack from
# cloudformation.yml. The dev-staging/manual-approval flow is NOT recreated
# (repo template deploys straight to production). Site content is rebuilt
# from the GitHub repo by the pipeline; nothing in S3 is irreplaceable.
#
# Usage:
#   ./replace-sebastianomerlino.sh            # dry run: preflight + backups + plan
#   GITHUB_TOKEN=... GITHUB_SECRET=... ./replace-sebastianomerlino.sh --execute
#
# Required env for --execute (NoEcho params cannot be read back from AWS):
#   GITHUB_TOKEN   GitHub personal access token for CodePipeline source
#   GITHUB_SECRET  webhook secret (make one up; keep it for your records)
# Optional env: AWS_PROFILE (default prod-blogs-and-shops), TEMPLATE
#   (default ./cloudformation.yml), ACM_CERT_ARN, HOSTED_ZONE_ID overrides.
#
# UNTESTED against AWS. Read it before running with --execute.
set -euo pipefail

REGION=us-east-1
export AWS_PROFILE="${AWS_PROFILE:-prod-blogs-and-shops}"
DOMAIN=sebastianomerlino.com
STACK=sebastianomerlino-com
EDGE_STACK=sebastianomerlino-com-edge
DIST_ID=E1ZKP0H6NRP4WF
TEMPLATE="${TEMPLATE:-./cloudformation.yml}"
EXECUTE=0
[ "${1:-}" = "--execute" ] && EXECUTE=1

say() { printf '\n== %s\n' "$*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

command -v aws >/dev/null || die "aws cli not found"
command -v jq >/dev/null || die "jq not found"
[ -f "$TEMPLATE" ] || die "template not found: $TEMPLATE (run from ~/progs/jekyll-aws)"
grep -q 'ruby: 3.2.11' "$TEMPLATE" || die "template lacks ruby 3.2.11 pin; git pull first"

say "Identity"
aws sts get-caller-identity --output table

# ---- Capture current parameters (secrets come back masked; env supplies them)
say "Capturing existing stack parameters"
PARAMS_JSON=$(aws cloudformation describe-stacks --stack-name "$STACK" \
  --region "$REGION" --query 'Stacks[0].Parameters' --output json)
get_param() { echo "$PARAMS_JSON" | jq -r --arg k "$1" \
  '.[] | select(.ParameterKey==$k) | .ParameterValue // empty'; }
PROJECT_NAME=$(get_param ProjectName)
GH_OWNER=$(get_param GitHubOwner)
GH_REPO=$(get_param GitHubRepositoryName)
GH_BRANCH=$(get_param GitHubBranchName)
PRICE_CLASS=$(get_param CloudFrontPriceClass)
ZONE_ID="${HOSTED_ZONE_ID:-$(get_param Route53HostedZoneId)}"
CERT_ARN="${ACM_CERT_ARN:-$(get_param AcmCertificateArn)}"
# Fall back to the live distribution's certificate / Route53 lookup
if [ -z "$CERT_ARN" ] || [ "$CERT_ARN" = "****" ]; then
  CERT_ARN=$(aws cloudfront get-distribution-config --id "$DIST_ID" \
    --query 'DistributionConfig.ViewerCertificate.ACMCertificateArn' --output text)
fi
if [ -z "$ZONE_ID" ]; then
  ZONE_ID=$(aws route53 list-hosted-zones-by-name --dns-name "$DOMAIN" \
    --query "HostedZones[?Name=='$DOMAIN.'].Id" --output text | sed 's|/hostedzone/||')
fi
for v in PROJECT_NAME GH_OWNER GH_REPO GH_BRANCH PRICE_CLASS ZONE_ID CERT_ARN; do
  echo "$v=${!v:-<missing>}"
  [ -n "${!v:-}" ] || die "could not determine $v; set it via env or check the stack"
done

# ---- Backups (always, even in dry run)
BACKUP="backup-$DOMAIN-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP"
say "Backing up current state to $BACKUP/"
aws cloudformation get-template --stack-name "$STACK" --region "$REGION" \
  --output json > "$BACKUP/main-template.json"
aws cloudformation get-template --stack-name "$EDGE_STACK" --region "$REGION" \
  --output json > "$BACKUP/edge-template.json" || true
echo "$PARAMS_JSON" | jq 'map(if .ParameterKey|test("Secret|Token") then .ParameterValue="REDACTED" else . end)' \
  > "$BACKUP/params-redacted.json"
aws cloudfront get-distribution-config --id "$DIST_ID" \
  > "$BACKUP/distribution-config.json"
aws cloudfront get-function --name sebastianomerlino-com-clean-urls \
  --stage LIVE "$BACKUP/clean-urls.js" || true
aws route53 list-resource-record-sets --hosted-zone-id "$ZONE_ID" \
  > "$BACKUP/dns-records.json"
aws s3 ls "s3://$DOMAIN" > "$BACKUP/prod-bucket-listing.txt" || true
ls -la "$BACKUP"

say "Plan"
cat <<PLAN
1. Disable + delete orphan CloudFront distribution $DIST_ID (waits for propagation)
2. Delete apex + www alias records in zone $ZONE_ID
3. Empty + delete orphan production bucket s3://$DOMAIN
4. Empty stack buckets, delete stacks $EDGE_STACK and $STACK
5. Create stack $STACK from $TEMPLATE (ProjectName=$PROJECT_NAME)
6. Start pipeline, wait, verify https://$DOMAIN/
Downtime: from step 1 until the new distribution propagates + first build.
PLAN

if [ "$EXECUTE" -ne 1 ]; then
  echo; echo "Dry run only. Re-run with --execute (and GITHUB_TOKEN/GITHUB_SECRET set) to proceed."
  exit 0
fi
if [ -z "${GITHUB_TOKEN:-}" ]; then
  GITHUB_TOKEN=$(aws ssm get-parameter --name /jekyll-aws/github-token \
    --with-decryption --query Parameter.Value --output text \
    --region "$REGION" 2>/dev/null) || die "GITHUB_TOKEN env or SSM /jekyll-aws/github-token required"
  echo "GitHub token loaded from SSM Parameter Store."
fi
[ -n "${GITHUB_SECRET:-}" ] || die "GITHUB_SECRET env required for --execute"
printf '\nType REPLACE to destroy and recreate %s infrastructure: ' "$DOMAIN"
read -r CONFIRM
[ "$CONFIRM" = "REPLACE" ] || die "aborted"

# ---- 1. Disable and delete the orphan distribution
say "Disabling distribution $DIST_ID"
ETAG=$(aws cloudfront get-distribution-config --id "$DIST_ID" --query ETag --output text)
aws cloudfront get-distribution-config --id "$DIST_ID" \
  --query DistributionConfig > /tmp/dist-config.json
jq '.Enabled=false' /tmp/dist-config.json > /tmp/dist-config-disabled.json
aws cloudfront update-distribution --id "$DIST_ID" --if-match "$ETAG" \
  --distribution-config file:///tmp/dist-config-disabled.json >/dev/null
echo "Waiting for distribution to deploy disabled state (can take ~15 min)..."
aws cloudfront wait distribution-deployed --id "$DIST_ID"
ETAG=$(aws cloudfront get-distribution-config --id "$DIST_ID" --query ETag --output text)
aws cloudfront delete-distribution --id "$DIST_ID" --if-match "$ETAG"
echo "Distribution deleted."

# ---- 2. Delete apex + www alias records
say "Deleting apex/www DNS alias records"
for NAME in "$DOMAIN." "www.$DOMAIN."; do
  RECORD=$(jq -c --arg n "$NAME" \
    '.ResourceRecordSets[] | select(.Name==$n and .Type=="A")' "$BACKUP/dns-records.json")
  if [ -n "$RECORD" ]; then
    jq -n --argjson r "$RECORD" \
      '{Changes:[{Action:"DELETE",ResourceRecordSet:$r}]}' > /tmp/dns-delete.json
    aws route53 change-resource-record-sets --hosted-zone-id "$ZONE_ID" \
      --change-batch file:///tmp/dns-delete.json >/dev/null
    echo "deleted $NAME"
  else
    echo "no A record for $NAME (skipping)"
  fi
done

# ---- 3. Empty + delete orphan production bucket
say "Emptying and deleting s3://$DOMAIN"
aws s3 rm "s3://$DOMAIN" --recursive || true
aws s3api delete-bucket --bucket "$DOMAIN" --region "$REGION" || \
  aws s3 rb "s3://$DOMAIN" --force

# ---- 4. Empty stack buckets, delete both stacks
say "Emptying stack buckets"
for S in "$STACK" "$EDGE_STACK"; do
  for B in $(aws cloudformation describe-stack-resources --stack-name "$S" \
      --region "$REGION" \
      --query "StackResources[?ResourceType=='AWS::S3::Bucket'].PhysicalResourceId" \
      --output text 2>/dev/null || true); do
    echo "emptying s3://$B"
    aws s3 rm "s3://$B" --recursive || true
  done
done
for S in "$EDGE_STACK" "$STACK"; do
  say "Deleting stack $S"
  aws cloudformation delete-stack --stack-name "$S" --region "$REGION"
  aws cloudformation wait stack-delete-complete --stack-name "$S" --region "$REGION"
done

# ---- 5. Create the new stack from the repo template
say "Creating stack $STACK from $TEMPLATE"
aws cloudformation create-stack --stack-name "$STACK" --region "$REGION" \
  --template-body "file://$TEMPLATE" \
  --capabilities CAPABILITY_IAM \
  --parameters \
    ParameterKey=ProjectName,ParameterValue="$PROJECT_NAME" \
    ParameterKey=GitHubOwner,ParameterValue="$GH_OWNER" \
    ParameterKey=GitHubRepositoryName,ParameterValue="$GH_REPO" \
    ParameterKey=GitHubBranchName,ParameterValue="$GH_BRANCH" \
    ParameterKey=GitHubSecret,ParameterValue="$GITHUB_SECRET" \
    ParameterKey=GitHubPersonalAccessToken,ParameterValue="$GITHUB_TOKEN" \
    ParameterKey=WebsiteURL,ParameterValue="$DOMAIN" \
    ParameterKey=CloudFrontPriceClass,ParameterValue="$PRICE_CLASS" \
    ParameterKey=Route53HostedZoneId,ParameterValue="$ZONE_ID" \
    ParameterKey=AcmCertificateArn,ParameterValue="$CERT_ARN"
aws cloudformation wait stack-create-complete --stack-name "$STACK" --region "$REGION"
echo "Stack created."

# ---- 6. Redeploy content and verify
say "Starting pipeline"
aws codepipeline start-pipeline-execution --name "$PROJECT_NAME" --region "$REGION"
echo "Pipeline started. First build compiles Ruby 3.2.11 from source; expect several minutes."
echo "Watch: aws codepipeline get-pipeline-state --name $PROJECT_NAME --region $REGION"
say "Verifying (may 404/403 until build + propagation finish)"
for i in $(seq 1 30); do
  CODE=$(curl -s -o /dev/null -w '%{http_code}' "https://$DOMAIN/" || echo 000)
  echo "attempt $i: https://$DOMAIN/ -> $CODE"
  [ "$CODE" = "200" ] && break
  sleep 60
done
curl -sI "https://$DOMAIN/index.html" | head -3 || true
echo "Done. Backups in $BACKUP/"
