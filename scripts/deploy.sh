#!/usr/bin/env bash
# Deploy a stored package:  scripts/deploy.sh staging|production <commit>
# The pipeline passes API_IDS and OAC_IDS; by hand they are read from the GitHub repo variables.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
export AWS_PAGER=""
export TF_VAR_region=ap-southeast-1

env=${1:?usage: deploy.sh staging|production <commit>}
build=${2:?usage: deploy.sh staging|production <commit>}
[[ $env == staging || $env == production ]] || { echo "unknown environment: $env" >&2; exit 1; }

repo=quaint666/static-site-aws
API_IDS=${API_IDS:-$(gh variable get API_IDS -R "$repo")}
OAC_IDS=${OAC_IDS:-$(gh variable get OAC_IDS -R "$repo")}
TF_VAR_env=$env
TF_VAR_build_id=$build
TF_VAR_api_id=$(jq -re ".$env" <<<"$API_IDS")
TF_VAR_oac_id=$(jq -re ".$env" <<<"$OAC_IDS")
export TF_VAR_env TF_VAR_build_id TF_VAR_api_id TF_VAR_oac_id

account=$(aws sts get-caller-identity --query Account --output text)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
aws s3 cp --only-show-errors "s3://resume-packages-$account/releases/$build/site.tar.gz" "$work/site.tar.gz"
mkdir "$work/site"
tar -C "$work/site" -xzf "$work/site.tar.gz"

terraform -chdir=app init -input=false -reconfigure \
  -backend-config="bucket=resume-tfstate-$account" -backend-config="key=app/$env/terraform.tfstate" \
  -backend-config="region=$TF_VAR_region" -backend-config="use_lockfile=true"
terraform -chdir=app plan -input=false -out="$work/plan"
if [[ -t 0 ]]; then
  read -r -p "Apply the plan above to $env? [y/N] " answer
  [[ $answer == y ]] || { echo "stopped, nothing changed"; exit 1; }
fi
terraform -chdir=app apply -input=false "$work/plan"

bucket=$(terraform -chdir=app output -raw site_bucket)
distribution=$(terraform -chdir=app output -raw distribution_id)
site_url=$(terraform -chdir=app output -raw site_url)
api_url=$(terraform -chdir=app output -raw api_url)

aws s3 sync --only-show-errors --delete --exclude config.js "$work/site" "s3://$bucket"
printf 'window.CONFIG = { apiUrl: "%s" };\n' "$api_url" >"$work/config.js"
aws s3 cp --only-show-errors --cache-control no-cache --content-type text/javascript "$work/config.js" "s3://$bucket/config.js"
invalidation=$(aws cloudfront create-invalidation --distribution-id "$distribution" --paths '/*' --query Invalidation.Id --output text)
aws cloudfront wait invalidation-completed --distribution-id "$distribution" --id "$invalidation"

scripts/smoke.sh "$site_url" "$api_url" "$build"
