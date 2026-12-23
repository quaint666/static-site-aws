#!/usr/bin/env bash
# Restore the production visit table to a new table, compare the counts, delete the copy.
# The live table is only read.
set -euo pipefail
trap 'echo "FAILED at line $LINENO" >&2' ERR
cd "$(dirname "$(readlink -f "$0")")"
source lib.sh

live=resume-production-visits
copy=$live-drill
need_login

recovery() {
  aws dynamodb describe-continuous-backups --table-name "$live" \
    --query "ContinuousBackupsDescription.PointInTimeRecoveryDescription.$1" --output text
}
count() {
  aws dynamodb get-item --table-name "$1" --consistent-read --key '{"id":{"S":"resume"}}' \
    --query Item.visits.N --output text
}

[[ $(recovery PointInTimeRecoveryStatus) == ENABLED ]] || { echo "point-in-time recovery is off on $live" >&2; exit 1; }
if aws dynamodb describe-table --table-name "$copy" >/dev/null 2>&1; then
  echo "$copy already exists; look at it before deleting it" >&2
  exit 1
fi
confirm "Restore $live into $copy, then delete $copy again?"

latest=$(recovery LatestRestorableDateTime)
lag=$(($(date +%s) - $(date -d "$latest" +%s)))
start=$SECONDS
aws dynamodb restore-table-to-point-in-time --source-table-name "$live" --target-table-name "$copy" \
  --use-latest-restorable-time >/dev/null
echo "restoring (started $(date +%T)); this usually takes several minutes"
until [[ $(aws dynamodb describe-table --table-name "$copy" --query Table.TableStatus --output text) == ACTIVE ]]; do
  ((SECONDS - start < 3600)) || { echo "still not ready after 60 minutes; $copy is left in place" >&2; exit 1; }
  sleep 20
done
took=$((SECONDS - start))
live_count=$(count "$live")
copy_count=$(count "$copy")

aws dynamodb delete-table --table-name "$copy" >/dev/null
aws dynamodb wait table-not-exists --table-name "$copy"

echo
echo "== checks"
failed=0
check() {
  if "${@:2}"; then echo "PASS $1"; else echo "FAIL $1"; failed=1; fi
}
check "the copy has the live count (live $live_count, copy $copy_count)" test "$live_count" = "$copy_count"
check "data at risk under 5 minutes (${lag}s behind)" test "$lag" -le 300
check "restore under 30 minutes (took $((took / 60))m $((took % 60))s)" test "$took" -lt 1800
check "the copy is deleted" bash -c "! aws dynamodb describe-table --table-name $copy >/dev/null 2>&1"
exit "$failed"
