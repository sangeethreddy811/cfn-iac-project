#!/usr/bin/env bash
# Project 09 - CloudFormation Lifecycle Helper (Linux/macOS/Git Bash)
# Usage: scripts/lifecycle.sh <validate|deploy|verify|update|drift|teardown|all>
# Optional env overrides: STACK_NAME, AWS_REGION
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STACK_NAME="${STACK_NAME:-iac-demo-stack}"
CONFIGURED_REGION="$(aws configure get region 2>/dev/null || true)"
AWS_REGION="${AWS_REGION:-${CONFIGURED_REGION:-ap-southeast-2}}"
export AWS_DEFAULT_REGION="$AWS_REGION"
PYTHON_BIN="$(command -v python3 || command -v python)"

cd "$ROOT"

out() {
  aws cloudformation describe-stacks --stack-name "$STACK_NAME" --region "$AWS_REGION" \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text
}

publish_site() {
  local sync_assets="${1:-false}"
  local extra_json="${2:-{}}"
  local stack_json site_bucket public_enabled

  stack_json="$(aws cloudformation describe-stacks --stack-name "$STACK_NAME" --region "$AWS_REGION" --output json)"

  "$PYTHON_BIN" - "$STACK_NAME" "$AWS_REGION" "$extra_json" <<'PY' <<< "$stack_json"
import datetime, json, os, sys

stack_name, region, extra_raw = sys.argv[1], sys.argv[2], sys.argv[3]
extra = json.loads(extra_raw)
stack = json.load(sys.stdin)["Stacks"][0]
outputs = {x["OutputKey"]: x["OutputValue"] for x in stack.get("Outputs", [])}
params = {x["ParameterKey"]: x["ParameterValue"] for x in stack.get("Parameters", [])}

cfg_path = os.path.join("site", "config.json")
prev = {}
if os.path.exists(cfg_path):
    try:
        with open(cfg_path, "r", encoding="utf-8") as fh:
            prev = json.load(fh)
    except Exception:
        prev = {}

prev_checks = prev.get("checks", {})
checks = {
    "siteHttpStatus": prev_checks.get("siteHttpStatus"),
    "dataBucketPublicStatus": prev_checks.get("dataBucketPublicStatus"),
    "dynamoSmokeTest": prev_checks.get("dynamoSmokeTest", "NOT_RUN"),
    "lifecycleStatus": prev_checks.get("lifecycleStatus", f"Enabled ({outputs.get('ExpirationDays', '7')}d)"),
    "ttlStatus": prev_checks.get("ttlStatus", "ENABLED" if outputs.get("TtlAttribute") != "none" else "DISABLED"),
    "driftStatus": prev_checks.get("driftStatus", "NOT_CHECKED"),
    "driftedResources": prev_checks.get("driftedResources", []),
}
checks.update(extra.get("checks", {}))

change_set = extra["changeSet"] if "changeSet" in extra else prev.get("changeSet", [])
public_enabled = outputs.get("PublicSiteEnabled") == "true"

payload = {
    "stackName": stack_name,
    "stackStatus": stack["StackStatus"],
    "projectName": params.get("ProjectName", "iac-demo"),
    "envName": params.get("EnvName", "dev"),
    "region": region,
    "templateVersion": outputs.get("TemplateVersion", "v1"),
    "updatedAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "outputs": {
        "siteBucket": outputs.get("SiteBucketName", ""),
        "dataBucket": outputs["BucketName"],
        "dataBucketArn": outputs["BucketArn"],
        "tableName": outputs["TableName"],
        "tableArn": outputs["TableArn"],
        "websiteUrl": outputs.get("WebsiteURL", ""),
        "expirationDays": int(outputs["ExpirationDays"]),
        "ttlAttribute": outputs["TtlAttribute"],
        "publicSiteEnabled": public_enabled,
    },
    "checks": checks,
    "changeSet": change_set,
}

with open(cfg_path, "w", encoding="utf-8") as fh:
    json.dump(payload, fh, indent=2)
PY

  public_enabled="$(out PublicSiteEnabled)"
  if [[ "$public_enabled" == "true" ]]; then
    site_bucket="$(out SiteBucketName)"
    if [[ "$sync_assets" == "true" ]]; then
      echo "== Uploading dashboard assets to s3://$site_bucket =="
      aws s3 sync site "s3://$site_bucket" --delete --exclude config.json \
        --cache-control "max-age=60" --region "$AWS_REGION"
    fi
    aws s3 cp site/config.json "s3://$site_bucket/config.json" \
      --content-type application/json --cache-control "no-cache" --region "$AWS_REGION"
    echo "Dashboard URL: $(out WebsiteURL)"
  fi
}

validate() {
  echo "== 1/2 AWS CloudFormation template syntax validation ($AWS_REGION) =="
  aws cloudformation validate-template --template-body file://template.yaml \
    --region "$AWS_REGION" --query 'Parameters[].ParameterKey' --output table

  echo "== 2/2 cfn-lint checks against dev-v1.json and dev-v2.json =="
  if command -v cfn-lint >/dev/null 2>&1; then
    cfn-lint --parameter-files params/dev-v1.json -- template.yaml
    cfn-lint --parameter-files params/dev-v2.json -- template.yaml
    echo "Validation passed: AWS validate-template + cfn-lint (v1 & v2)."
  else
    echo "cfn-lint not installed; skipped extended linting."
  fi
}

deploy() {
  echo "== Deploying v1 stack: $STACK_NAME ($AWS_REGION) =="
  if ! aws cloudformation describe-stacks --stack-name "$STACK_NAME" --region "$AWS_REGION" >/dev/null 2>&1; then
    aws cloudformation create-stack \
      --stack-name "$STACK_NAME" \
      --template-body file://template.yaml \
      --parameters file://params/dev-v1.json \
      --region "$AWS_REGION"
    echo "Waiting for CREATE_COMPLETE..."
    aws cloudformation wait stack-create-complete --stack-name "$STACK_NAME" --region "$AWS_REGION"
  else
    echo "Stack '$STACK_NAME' already exists. Refreshing site assets and outputs..."
  fi

  aws cloudformation describe-stacks --stack-name "$STACK_NAME" --region "$AWS_REGION" \
    --query 'Stacks[0].Outputs[].{Key:OutputKey,Value:OutputValue}' --output table
  publish_site true '{"changeSet":[]}'
}

verify() {
  local bucket table url lc_summary ttl_status site_code private_code dynamo_res
  bucket="$(out BucketName)"
  table="$(out TableName)"
  url="$(out WebsiteURL 2>/dev/null || true)"

  echo "== Verifying provisioned resources =="
  echo "Data bucket : $bucket"
  echo "DynamoDB    : $table"
  [[ -n "$url" && "$url" != "None" ]] && echo "Website URL : $url"

  lc_summary="$(aws s3api get-bucket-lifecycle-configuration --bucket "$bucket" --region "$AWS_REGION" \
    --query "Rules[?ID=='ExpireObjects']|[0].join(' ', [Status, join('', ['(', to_string(Expiration.Days), 'd)'])])" --output text)"
  ttl_status="$(aws dynamodb describe-time-to-live --table-name "$table" --region "$AWS_REGION" \
    --query 'TimeToLiveDescription.TimeToLiveStatus' --output text)"

  printf "hello from CloudFormation" > hello-smoke.tmp
  aws s3 cp hello-smoke.tmp "s3://$bucket/hello.txt" --region "$AWS_REGION" >/dev/null
  aws dynamodb put-item --table-name "$table" --item '{"pk":{"S":"demo-1"},"source":{"S":"cloudformation-verify"}}' --region "$AWS_REGION"
  if aws dynamodb get-item --table-name "$table" --key '{"pk":{"S":"demo-1"}}' --region "$AWS_REGION" | grep -q "demo-1"; then
    dynamo_res="PASSED (pk: demo-1)"
  else
    dynamo_res="FAILED"
  fi
  rm -f hello-smoke.tmp

  site_code="0"
  if [[ -n "$url" && "$url" != "None" ]]; then
    site_code="$(curl -s -o /dev/null -w '%{http_code}' "$url")"
  fi
  private_code="$(curl -s -o /dev/null -w '%{http_code}' "https://$bucket.s3.$AWS_REGION.amazonaws.com/hello.txt")"

  echo "S3 Lifecycle: $lc_summary"
  echo "DynamoDB TTL: $ttl_status"
  echo "DynamoDB R/W: $dynamo_res"
  echo "Site HTTP   : $site_code (expect 200)"
  echo "Data HTTP   : $private_code (expect 403)"

  local extra
  extra="$("$PYTHON_BIN" -c 'import json,sys; print(json.dumps({"checks":{"siteHttpStatus":int(sys.argv[1]),"dataBucketPublicStatus":int(sys.argv[2]),"dynamoSmokeTest":sys.argv[3],"lifecycleStatus":sys.argv[4],"ttlStatus":sys.argv[5]}}))' \
    "$site_code" "$private_code" "$dynamo_res" "$lc_summary" "$ttl_status")"
  publish_site false "$extra"
}

update() {
  local cs_name desc_json status reason changes_json
  cs_name="update-v2-$(date +%Y%m%d-%H%M%S)"
  echo "== Creating Change Set $cs_name (ExpirationDays: 7 -> 3, EnableTtl: false -> true) =="

  aws cloudformation create-change-set \
    --stack-name "$STACK_NAME" \
    --change-set-name "$cs_name" \
    --template-body file://template.yaml \
    --parameters file://params/dev-v2.json \
    --change-set-type UPDATE \
    --region "$AWS_REGION" >/dev/null

  aws cloudformation wait change-set-create-complete \
    --stack-name "$STACK_NAME" --change-set-name "$cs_name" --region "$AWS_REGION" || true

  desc_json="$(aws cloudformation describe-change-set \
    --stack-name "$STACK_NAME" --change-set-name "$cs_name" --region "$AWS_REGION" --output json)"

  status="$("$PYTHON_BIN" -c 'import json,sys; print(json.load(sys.stdin)["Status"])' <<< "$desc_json")"
  if [[ "$status" == "FAILED" ]]; then
    reason="$("$PYTHON_BIN" -c 'import json,sys; print(json.load(sys.stdin).get("StatusReason",""))' <<< "$desc_json")"
    aws cloudformation delete-change-set --stack-name "$STACK_NAME" --change-set-name "$cs_name" --region "$AWS_REGION" || true
    if [[ "$reason" == *"didn't contain changes"* ]]; then
      echo "No infrastructure changes detected (stack is already at v2)."
      verify
      return
    fi
    echo "Change set failed: $reason" >&2
    exit 1
  fi

  echo "== Change Set Preview =="
  aws cloudformation describe-change-set \
    --stack-name "$STACK_NAME" --change-set-name "$cs_name" --region "$AWS_REGION" \
    --query 'Changes[].ResourceChange.{LogicalId:LogicalResourceId,Type:ResourceType,Action:Action,Replacement:Replacement}' \
    --output table

  changes_json="$("$PYTHON_BIN" -c '
import json, sys
d = json.load(sys.stdin)
items = [{
    "logicalId": c["ResourceChange"]["LogicalResourceId"],
    "resourceType": c["ResourceChange"]["ResourceType"],
    "action": c["ResourceChange"]["Action"],
    "replacement": c["ResourceChange"].get("Replacement", "False"),
} for c in d.get("Changes", [])]
print(json.dumps({"changeSet": items}))
' <<< "$desc_json")"

  echo "== Executing Change Set $cs_name =="
  aws cloudformation execute-change-set --stack-name "$STACK_NAME" --change-set-name "$cs_name" --region "$AWS_REGION"
  aws cloudformation wait stack-update-complete --stack-name "$STACK_NAME" --region "$AWS_REGION"
  echo "Stack updated cleanly to v2."
  publish_site true "$changes_json"
  verify
}

drift() {
  local detect_id status drift_status res_json drifted_json
  echo "== Running CloudFormation Drift Detection =="
  detect_id="$(aws cloudformation detect-stack-drift --stack-name "$STACK_NAME" --region "$AWS_REGION" \
    --query 'StackDriftDetectionId' --output text)"

  status="DETECTION_IN_PROGRESS"
  while [[ "$status" == "DETECTION_IN_PROGRESS" ]]; do
    sleep 3
    status="$(aws cloudformation describe-stack-drift-detection-status \
      --stack-drift-detection-id "$detect_id" --region "$AWS_REGION" --query 'DetectionStatus' --output text)"
  done

  drift_status="$(aws cloudformation describe-stack-drift-detection-status \
    --stack-drift-detection-id "$detect_id" --region "$AWS_REGION" --query 'StackDriftStatus' --output text)"
  echo "Overall Stack Drift Status: $drift_status"

  res_json="$(aws cloudformation describe-stack-resource-drifts --stack-name "$STACK_NAME" --region "$AWS_REGION" --output json)"
  aws cloudformation describe-stack-resource-drifts --stack-name "$STACK_NAME" --region "$AWS_REGION" \
    --query 'StackResourceDrifts[].{LogicalId:LogicalResourceId,Type:ResourceType,DriftStatus:StackResourceDriftStatus}' \
    --output table

  drifted_json="$("$PYTHON_BIN" -c '
import json, sys
d = json.load(sys.stdin)
drifted = [f"{r[\"LogicalResourceId\"]} ({r[\"StackResourceDriftStatus\"]})"
           for r in d.get("StackResourceDrifts", []) if r["StackResourceDriftStatus"] != "IN_SYNC"]
print(json.dumps({"checks": {"driftStatus": sys.argv[1], "driftedResources": drifted}}))
' "$drift_status" <<< "$res_json")"

  publish_site false "$drifted_json"
}

teardown() {
  local data site table
  data="$(out BucketName 2>/dev/null || true)"
  site="$(out SiteBucketName 2>/dev/null || true)"
  table="$(out TableName 2>/dev/null || true)"
  echo "== Tearing down $STACK_NAME ($AWS_REGION) =="

  for b in "$data" "$site"; do
    if [[ -n "$b" && "$b" != "None" ]]; then
      aws s3 rm "s3://$b" --recursive --region "$AWS_REGION" || true
    fi
  done

  aws cloudformation delete-stack --stack-name "$STACK_NAME" --region "$AWS_REGION"
  aws cloudformation wait stack-delete-complete --stack-name "$STACK_NAME" --region "$AWS_REGION"
  rm -f site/config.json

  echo "Stack deleted. Confirming resources are gone:"
  aws cloudformation describe-stacks --stack-name "$STACK_NAME" --region "$AWS_REGION" 2>&1 | head -1 || true
  for b in "$data" "$site"; do
    if [[ -n "$b" && "$b" != "None" ]]; then
      aws s3api head-bucket --bucket "$b" --region "$AWS_REGION" 2>&1 | head -1 || true
    fi
  done
  if [[ -n "$table" && "$table" != "None" ]]; then
    aws dynamodb describe-table --table-name "$table" --region "$AWS_REGION" 2>&1 | head -1 || true
  fi
}

case "${1:-}" in
  validate) validate ;;
  deploy)   deploy ;;
  verify)   verify ;;
  update)   update ;;
  drift)    drift ;;
  teardown) teardown ;;
  all)      validate; deploy; verify; update; drift; teardown ;;
  *) echo "Usage: $0 <validate|deploy|verify|update|drift|teardown|all>"; exit 1 ;;
esac