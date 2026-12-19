# shellcheck shell=bash
# Shared by plan.sh and deploy.sh, sourced from the repo root: point Terraform at one environment.
export AWS_PAGER=""
set -a
# shellcheck source=/dev/null
source config.env
set +a

# tf_setup <env> <commit>: sets the TF_VAR_ values and initialises app/ against that environment's state.
# The pipeline passes API_IDS and OAC_IDS; by hand they are read from the GitHub repo variables.
tf_setup() {
  local env=$1 build=$2 account
  [[ $env == staging || $env == production ]] || { echo "unknown environment: $env" >&2; exit 1; }
  API_IDS=${API_IDS:-$(gh variable get API_IDS)}
  OAC_IDS=${OAC_IDS:-$(gh variable get OAC_IDS)}
  TF_VAR_region=$AWS_REGION
  TF_VAR_env=$env
  TF_VAR_build_id=$build
  TF_VAR_page_build_id=$build # deploy.sh holds the page back while the counter is shifted
  TF_VAR_api_id=$(jq -re ".$env" <<<"$API_IDS")
  TF_VAR_oac_id=$(jq -re ".$env" <<<"$OAC_IDS")
  export TF_VAR_region TF_VAR_env TF_VAR_build_id TF_VAR_page_build_id TF_VAR_api_id TF_VAR_oac_id

  account=$(aws sts get-caller-identity --query Account --output text)
  terraform -chdir=app init -input=false -reconfigure \
    -backend-config="bucket=resume-tfstate-$account" -backend-config="key=app/$env/terraform.tfstate" \
    -backend-config="region=$AWS_REGION" -backend-config="use_lockfile=true"
}

# live_page <commit>: the release folder the distribution serves now, or <commit> where there is none yet.
# Needs tf_setup first. Terraform prints a warning, not an error, when a state has no outputs.
live_page() {
  local distribution path
  distribution=$(terraform -chdir=app output -raw distribution_id 2>/dev/null) || distribution=""
  if [[ ! $distribution =~ ^[A-Z0-9]+$ ]]; then
    echo "$1"
    return
  fi
  path=$(aws cloudfront get-distribution --id "$distribution" \
    --query 'Distribution.DistributionConfig.Origins.Items[0].OriginPath' --output text)
  echo "${path#/}"
}
