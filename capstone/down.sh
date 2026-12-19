#!/usr/bin/env bash
# Remove everything up.sh built, then check nothing that bills is left.
set -euo pipefail
trap 'echo "FAILED at line $LINENO" >&2' ERR
cd "$(dirname "$(readlink -f "$0")")"
source lib.sh

need_login
tf_init
plan=$(mktemp)
trap 'rm -f "$plan"' EXIT
terraform plan -destroy -input=false -out="$plan"
confirm "Destroy everything listed above?"
terraform apply -input=false "$plan"

echo
echo "== checks (nothing below may be left)"
failed=0
gone() {
  local found
  if ! found=$("${@:2}" 2>&1); then echo "FAIL could not look for $1: $found"; failed=1
  elif [[ -z $found || $found == None ]]; then echo "PASS no $1"
  else echo "FAIL left over $1: $found"; failed=1; fi
}
gone "servers" aws ec2 describe-instances --filters Name=tag:project,Values=resume-capstone \
  Name=instance-state-name,Values=pending,running,stopping,stopped --query 'Reservations[].Instances[].InstanceId' --output text
gone "load balancer" aws elbv2 describe-load-balancers --query "LoadBalancers[?LoadBalancerName=='resume-capstone'].LoadBalancerName" --output text
gone "endpoints" aws ec2 describe-vpc-endpoints --filters Name=tag:project,Values=resume-capstone \
  --query "VpcEndpoints[?State!='deleted'].VpcEndpointId" --output text
gone "network" aws ec2 describe-vpcs --filters Name=tag:project,Values=resume-capstone --query 'Vpcs[].VpcId' --output text
gone "disks" aws ec2 describe-volumes --filters Name=tag:project,Values=resume-capstone --query 'Volumes[].VolumeId' --output text
exit "$failed"
