#!/usr/bin/env bash
# Build the capstone, then check it. Safe to run again (also when your own address has changed).
# It costs about 0.10 US dollars an hour until down.sh removes it.
set -euo pipefail
trap 'echo "FAILED at line $LINENO" >&2' ERR
cd "$(dirname "$(readlink -f "$0")")"
source lib.sh

need_login
tf_init
plan=$(mktemp)
trap 'rm -f "$plan"' EXIT
terraform plan -input=false -out="$plan"
confirm "Apply the plan above? It bills by the hour until you run down.sh."
terraform apply -input=false "$plan"
url=$(terraform output -raw url)

echo
echo "== checks"
failed=0
check() {
  if "${@:2}" >/dev/null 2>&1; then echo "PASS $1"; else echo "FAIL $1"; failed=1; fi
}
vpc=$(aws ec2 describe-vpcs --filters Name=tag:Name,Values=resume-capstone --query 'Vpcs[0].VpcId' --output text)

# shellcheck disable=SC2329  # run through check()
public_has_way_out() {
  [[ $(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=$vpc" Name=tag:Name,Values=resume-capstone-public \
    --query "length(RouteTables[0].Routes[?starts_with(GatewayId || '', 'igw-')])" --output text) == 1 ]]
}
# shellcheck disable=SC2329
private_has_none() {
  [[ $(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=$vpc" Name=tag:Name,Values=resume-capstone-private \
    --query "length(RouteTables[0].Routes[?starts_with(GatewayId || '', 'igw-') || NatGatewayId])" --output text) == 0 ]]
}
# shellcheck disable=SC2329
no_public_address() {
  [[ -z $(aws ec2 describe-instances --filters "Name=vpc-id,Values=$vpc" Name=instance-state-name,Values=running \
    --query 'Reservations[].Instances[].PublicIpAddress' --output text) ]]
}
# shellcheck disable=SC2329
two_servers_answer() {
  local seen=""
  for _ in {1..12}; do
    seen+=$(curl -fsS --max-time 15 "$url/stats" | grep -o '"server": "i-[0-9a-f]*"')$'\n'
  done
  [[ $(sort -u <<<"$seen" | grep -c i-) == 2 ]]
}
# shellcheck disable=SC2329
shell_reaches_both() {
  for _ in {1..30}; do
    [[ $(aws ssm describe-instance-information --filters Key=tag:project,Values=resume-capstone \
      --query "length(InstanceInformationList[?PingStatus=='Online'])" --output text) == 2 ]] && return 0
    sleep 10
  done
  return 1
}

check "the public subnets route to the internet gateway" public_has_way_out
check "the private subnets have no way to the internet" private_has_none
check "the servers have no public address" no_public_address
check "/stats shows the visit count" bash -c "curl -fsS --max-time 15 '$url/stats' | grep -q '\"visits\": [0-9]'"
check "both servers answer" two_servers_answer
check "Session Manager reaches both" shell_reaches_both
check "a second plan changes nothing" terraform plan -input=false -detailed-exitcode
echo
echo "page: $url/stats"
exit "$failed"
