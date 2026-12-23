#!/usr/bin/env bash
# Fault 3 of Session 6. Do not read below this line until you have diagnosed it.
#   capstone/faults/3.sh        break it
#   capstone/faults/3.sh undo   put it back
#
#
#
#
#
set -euo pipefail
trap 'echo "FAILED at line $LINENO" >&2' ERR
cd "$(dirname "$(readlink -f "$0")")/.."
source lib.sh
need_login
endpoint=$(aws ec2 describe-vpc-endpoints --filters Name=tag:Name,Values=resume-capstone-dynamodb \
  --query 'VpcEndpoints[0].VpcEndpointId' --output text)
table=$(aws ec2 describe-route-tables --filters Name=tag:Name,Values=resume-capstone-private \
  --query 'RouteTables[0].RouteTableId' --output text)
inject() { aws ec2 modify-vpc-endpoint --vpc-endpoint-id "$endpoint" --remove-route-table-ids "$table"; }
repair() { aws ec2 modify-vpc-endpoint --vpc-endpoint-id "$endpoint" --add-route-table-ids "$table"; }

if [[ ${1:-} == undo ]]; then
  repair >/dev/null
  echo "fault 3 undone at $(date +%T). Give it a few minutes, then check the page."
else
  inject >/dev/null
  echo "fault 3 is in at $(date +%T). Find the cause."
fi
