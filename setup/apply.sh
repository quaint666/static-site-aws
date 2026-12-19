#!/usr/bin/env bash
# One-time AWS and GitHub setup for static-site-aws. Safe to run again. You are asked before anything is changed.
set -euo pipefail
trap 'echo "FAILED at line $LINENO" >&2' ERR

repo=quaint666/static-site-aws
export AWS_PROFILE=${AWS_PROFILE:-quaint-admin} AWS_PAGER=""
cd "$(dirname "$(readlink -f "$0")")"
# shellcheck source=/dev/null
source ../config.env
export TF_VAR_region=$AWS_REGION
plan=$(mktemp)
trap 'rm -f "$plan"' EXIT

confirm() {
  local answer
  read -r -p "$1 [y/N] " answer
  [[ $answer == y ]] || { echo "stopped, nothing further changed"; exit 1; }
}

for tool in aws gh terraform; do
  command -v "$tool" >/dev/null || { echo "missing: $tool" >&2; exit 1; }
done
if ! account=$(aws sts get-caller-identity --query Account --output text); then
  echo "run: aws sso login --profile $AWS_PROFILE" >&2
  exit 1
fi
gh auth status >/dev/null

if ! gh repo view "$repo" >/dev/null 2>&1; then
  confirm "Create the PUBLIC GitHub repo $repo (empty, nothing is pushed)?"
  gh repo create "$repo" --public
fi

export TF_VAR_state_bucket="resume-tfstate-$account"
if ! aws s3api head-bucket --bucket "$TF_VAR_state_bucket" 2>/dev/null; then
  confirm "Create the private state bucket $TF_VAR_state_bucket?"
  aws s3api create-bucket --bucket "$TF_VAR_state_bucket" \
    --create-bucket-configuration "LocationConstraint=$TF_VAR_region" >/dev/null
  aws s3api put-bucket-versioning --bucket "$TF_VAR_state_bucket" --versioning-configuration Status=Enabled
fi

# GitHub says what its tokens will call this repo; newer repos carry numeric IDs in the name.
TF_VAR_github_sub_prefix=$(gh api "repos/$repo/actions/oidc/customization/sub" --jq '.sub_claim_prefix // empty')
if [[ -z $TF_VAR_github_sub_prefix ]]; then
  echo "GitHub returned no subject prefix; paste this to Claude:" >&2
  gh api "repos/$repo/actions/oidc/customization/sub" >&2
  exit 1
fi
export TF_VAR_github_sub_prefix
echo "OIDC subject prefix: $TF_VAR_github_sub_prefix"

# Production alarms are emailed here. Read from the existing subscription, else asked; never written to the repo.
alerts_topic="arn:aws:sns:$AWS_REGION:$account:resume-alerts"
if [[ -z ${ALERT_EMAIL:-} ]]; then
  ALERT_EMAIL=$(aws sns list-subscriptions-by-topic --topic-arn "$alerts_topic" --query 'Subscriptions[0].Endpoint' --output text 2>/dev/null) || ALERT_EMAIL=""
fi
until [[ $ALERT_EMAIL == *@*.* ]]; do
  read -r -p "Email address for production alarms: " ALERT_EMAIL
done
export TF_VAR_alert_email=$ALERT_EMAIL

# The hourly check needs the production site's address.
site=$(aws cloudfront list-distributions --query "DistributionList.Items[?Comment=='resume-production'].DomainName" --output text)
[[ $site == *.cloudfront.net ]] || { echo "no production distribution yet: run the production workflow first" >&2; exit 1; }
export TF_VAR_site_url="https://$site"

terraform init -input=false \
  -backend-config="bucket=$TF_VAR_state_bucket" -backend-config="key=setup/terraform.tfstate" \
  -backend-config="region=$TF_VAR_region" -backend-config="use_lockfile=true"
terraform plan -input=false -out="$plan"
confirm "Apply the plan above?"
terraform apply -input=false "$plan"

confirm "Create the GitHub environments (main branch only) and store the outputs as secrets?"
for env in staging production; do
  echo '{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}' |
    gh api -X PUT "repos/$repo/environments/$env" --input - >/dev/null
  if ! gh api "repos/$repo/environments/$env/deployment-branch-policies" --jq '.branch_policies[].name' | grep -qx main; then
    gh api -X POST "repos/$repo/environments/$env/deployment-branch-policies" -f name=main >/dev/null
  fi
done
# Secrets, not variables: these carry the account ID, and GitHub masks secrets in public logs.
gh secret set AWS_ACCOUNT_ID -R "$repo" --body "$account"
for env in pr staging production; do
  gh secret set "AWS_ROLE_${env^^}" -R "$repo" --body "arn:aws:iam::$account:role/resume-github-$env"
done
gh variable set API_IDS -R "$repo" --body "$(terraform output -json api_ids | tr -d '\n')"
gh variable set OAC_IDS -R "$repo" --body "$(terraform output -json oac_ids | tr -d '\n')"

echo
confirm "AWS has emailed a confirmation link (unless it was confirmed earlier). Clicked it?"

echo
echo "== checks"
failed=0
check() {
  if "${@:2}" >/dev/null 2>&1; then echo "PASS $1"; else echo "FAIL $1"; failed=1; fi
}
for role in github-pr github-staging github-production staging-lambda production-lambda; do
  check "role resume-$role exists" aws iam get-role --role-name "resume-$role"
done
check "packages bucket exists" aws s3api head-bucket --bucket "resume-packages-$account"
for env in staging production; do
  check "GitHub environment $env exists" gh api "repos/$repo/environments/$env"
done
# shellcheck disable=SC2329  # run through check()
confirmed() {
  aws sns list-subscriptions-by-topic --topic-arn "$alerts_topic" --query 'Subscriptions[].SubscriptionArn' --output text | grep -q '^arn:'
}
check "the alert email is confirmed" confirmed
for env in staging production; do
  for group in "resume-$env" "resume-$env-emergency"; do
    check "deployment group $group exists" aws deploy get-deployment-group --application-name resume --deployment-group-name "$group"
  done
  for alarm in errors server-errors slow; do
    check "alarm resume-$env-$alarm exists" \
      test "$(aws cloudwatch describe-alarms --alarm-names "resume-$env-$alarm" --query 'length(MetricAlarms)' --output text)" = 1
  done
done
# The first run starts as soon as the canary exists and takes a minute or two.
# shellcheck disable=SC2329  # run through check()
last_run_passed() {
  local state
  for _ in {1..30}; do
    state=$(aws synthetics get-canary-runs --name resume-production --max-results 1 --query 'CanaryRuns[0].Status.State' --output text)
    [[ $state == PASSED ]] && return 0
    [[ $state == FAILED ]] && return 1
    sleep 10
  done
  return 1
}
check "the hourly check has run and passed" last_run_passed
check "alarm resume-production-down exists" \
  test "$(aws cloudwatch describe-alarms --alarm-names resume-production-down --query 'length(MetricAlarms)' --output text)" = 1
check "dashboard resume-production exists" aws cloudwatch get-dashboard --dashboard-name resume-production
check "a second plan changes nothing" terraform plan -input=false -detailed-exitcode
exit "$failed"
