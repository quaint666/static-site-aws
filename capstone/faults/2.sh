#!/usr/bin/env bash
# Fault 2 of Session 6. Do not read below this line until you have diagnosed it.
#   capstone/faults/2.sh        break it
#   capstone/faults/2.sh undo   put it back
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
target=$(aws elbv2 describe-target-groups --names resume-capstone --query 'TargetGroups[0].TargetGroupArn' --output text)
inject() { aws elbv2 modify-target-group --target-group-arn "$target" --health-check-path /healthz; }
repair() { aws elbv2 modify-target-group --target-group-arn "$target" --health-check-path /health; }

if [[ ${1:-} == undo ]]; then
  repair >/dev/null
  echo "fault 2 undone at $(date +%T). Give it a few minutes, then check the page."
else
  inject >/dev/null
  echo "fault 2 is in at $(date +%T). Find the cause."
fi
