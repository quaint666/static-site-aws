#!/usr/bin/env bash
# Deploy a stored package:  scripts/deploy.sh staging|production <commit> [--emergency]
# The counter goes first, through CodeDeploy, with the page still on the old release; the page follows.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
source scripts/lib.sh

env=${1:?usage: deploy.sh staging|production <commit> [--emergency]}
build=${2:?usage: deploy.sh staging|production <commit> [--emergency]}
emergency=${3:-}
tf_setup "$env" "$build"
account=$(aws sts get-caller-identity --query Account --output text)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
aws s3 cp --only-show-errors "s3://resume-packages-$account/releases/$build/site.tar.gz" "$work/site.tar.gz"
mkdir "$work/site"
tar -C "$work/site" -xzf "$work/site.tar.gz"

bucket="resume-$env-site-$account"
api_url="https://$TF_VAR_api_id.execute-api.$AWS_REGION.amazonaws.com"
printf 'window.CONFIG = { apiUrl: "%s", build: "%s" };\n' "$api_url" "$build" >"$work/config.js"

# Each release gets its own folder; CloudFront's origin_path says which one is live.
upload() {
  aws s3 cp --only-show-errors --recursive --exclude config.js "$work/site" "s3://$bucket/$build/"
  aws s3 cp --only-show-errors --cache-control no-cache --content-type text/javascript "$work/config.js" "s3://$bucket/$build/config.js"
}

# Fill the folder before CloudFront is pointed at it. A new environment has no bucket until the first apply.
uploaded=false
if aws s3api head-bucket --bucket "$bucket" >/dev/null 2>&1; then
  upload
  uploaded=true
fi

apply_app() {
  terraform -chdir=app plan -input=false -out="$work/plan"
  if [[ -t 0 ]]; then
    read -r -p "Apply the plan above to $env? [y/N] " answer
    [[ $answer == y ]] || { echo "stopped here"; exit 1; }
  fi
  terraform -chdir=app apply -input=false "$work/plan"
}

# 1. Publish the new counter; nothing is sent to it yet, and the page stays.
page=$(live_page "$build")
export TF_VAR_page_build_id=$page
apply_app
[[ $uploaded == true ]] || upload

# 2. Shift the counter. A rollback stops the script here, with the old page still served.
API_URL=$api_url scripts/shift.sh "$env" "$(terraform -chdir=app output -raw counter_version)" ${emergency:+"$emergency"}

# 3. Switch the page.
if [[ $page != "$build" ]]; then
  export TF_VAR_page_build_id=$build
  apply_app
fi

distribution=$(terraform -chdir=app output -raw distribution_id)
site_url=$(terraform -chdir=app output -raw site_url)

invalidation=$(aws cloudfront create-invalidation --distribution-id "$distribution" --paths '/*' --query Invalidation.Id --output text)
aws cloudfront wait invalidation-completed --distribution-id "$distribution" --id "$invalidation"

scripts/smoke.sh "$site_url" "$api_url" "$build"
