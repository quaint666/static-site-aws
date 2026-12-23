#!/usr/bin/env bash
# Fault 1 of Session 6. Do not read below this line until you have diagnosed it.
#   capstone/faults/1.sh        break it
#   capstone/faults/1.sh undo   put it back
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
role=resume-capstone-server
policy() {
  local table="arn:aws:dynamodb:$AWS_REGION:$account:table/$1"
  aws iam put-role-policy --role-name "$role" --policy-name read-the-visit-count --policy-document \
    "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":\"dynamodb:GetItem\",\"Resource\":\"$table\"}]}"
}
inject() { policy resume-production-visit; }
repair() { policy resume-production-visits; }

if [[ ${1:-} == undo ]]; then
  repair >/dev/null
  echo "fault 1 undone at $(date +%T). Give it a few minutes, then check the page."
else
  inject >/dev/null
  echo "fault 1 is in at $(date +%T). Find the cause."
fi
