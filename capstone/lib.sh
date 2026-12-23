# Shared by up.sh, down.sh and experiment.sh.
export AWS_PROFILE=${AWS_PROFILE:-quaint-admin} AWS_PAGER=""
# shellcheck source=/dev/null
source ../config.env
export TF_VAR_region=$AWS_REGION AWS_REGION

confirm() {
  local answer
  read -r -p "$1 [y/N] " answer
  [[ $answer == y ]] || { echo "stopped, nothing further changed"; exit 1; }
}

need_login() {
  if ! account=$(aws sts get-caller-identity --query Account --output text); then
    echo "run: aws sso login --profile $AWS_PROFILE" >&2
    exit 1
  fi
  TF_VAR_my_ip=$(curl -fsS --max-time 10 https://checkip.amazonaws.com)
  export TF_VAR_my_ip
}

tf_init() {
  terraform init -input=false \
    -backend-config="bucket=resume-tfstate-$account" -backend-config="key=capstone/terraform.tfstate" \
    -backend-config="region=$AWS_REGION" -backend-config="use_lockfile=true"
}
