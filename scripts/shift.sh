#!/usr/bin/env bash
# Move the live counter to a published version through CodeDeploy, sending test traffic meanwhile.
#   API_URL=... scripts/shift.sh staging|production <version> [--emergency]
# Exit 0 only if the version is live afterwards. A cancelled run rolls its deployment back.
# --emergency: all at once through the group that has no alarms, stopping a canary that is under way.
set -euo pipefail
export AWS_PAGER=""
env=${1:?usage: shift.sh staging|production <version> [--emergency]}
version=${2:?usage: shift.sh staging|production <version> [--emergency]}
mode=${3:-}
function=resume-$env-counter
alias_of=(aws lambda get-alias --function-name "$function" --name live --output text)

current=$("${alias_of[@]}" --query FunctionVersion)
if [[ $current == "$version" ]]; then
  echo "version $version is already live"
  exit 0
fi

appspec=$(jq -cn --arg name "$function" --arg current "$current" --arg target "$version" \
  '{version: 0.0, Resources: [{counter: {Type: "AWS::Lambda::Function",
    Properties: {Name: $name, Alias: "live", CurrentVersion: $current, TargetVersion: $target}}}]}')
revision=$(jq -cn --arg content "$appspec" '{revisionType: "AppSpecContent", appSpecContent: {content: $content}}')
running() {
  aws deploy list-deployments --application-name resume --deployment-group-name "$1" \
    --include-only-statuses Created Queued InProgress Ready --query deployments --output text
}

group=resume-$env
if [[ $mode == --emergency ]]; then
  # A canary left running would later finish, or roll back, over the top of this.
  for other in $(running "$group"); do
    echo "stopping deployment $other"
    aws deploy stop-deployment --deployment-id "$other" --no-auto-rollback-enabled >/dev/null
  done
  group=resume-$env-emergency
elif [[ -n $mode ]]; then
  echo "unknown option: $mode" >&2
  exit 1
else
  # CodeDeploy refuses to start while one of the group's alarms is on, and after a rollback they take minutes to clear.
  give_up=$((SECONDS + ${ALARM_WAIT:-900}))
  while :; do
    firing=$(aws cloudwatch describe-alarms --alarm-names "resume-$env-errors" "resume-$env-server-errors" "resume-$env-slow" \
      --state-value ALARM --query 'MetricAlarms[].AlarmName' --output text)
    [[ -z $firing ]] && break
    if ((SECONDS >= give_up)); then
      echo "still firing: $firing. If the live version is the broken one, run again with the emergency box." >&2
      exit 1
    fi
    echo "waiting for alarms to clear: $firing"
    sleep "${PROBE_PAUSE:-20}"
  done
fi

if ! id=$(aws deploy create-deployment --application-name resume --deployment-group-name "$group" \
  --revision "$revision" --query deploymentId --output text); then
  echo "CodeDeploy did not start. Deployments still running in $group:" >&2
  running "$group" >&2
  exit 1
fi
echo "deployment $id: version $current -> $version"

# Left alone, CodeDeploy would finish without test traffic, so nothing would have judged the version.
# shellcheck disable=SC2329  # run by the trap
cancelled() {
  echo "cancelled: rolling back deployment $id" >&2
  aws deploy stop-deployment --deployment-id "$id" --auto-rollback-enabled >/dev/null
  exit 130
}
trap cancelled INT TERM

deadline=$((SECONDS + 900))
while :; do
  status=$(aws deploy get-deployment --deployment-id "$id" --query deploymentInfo.status --output text)
  case $status in
    Succeeded) echo "version $version is live"; exit 0 ;;
    Failed | Stopped) break ;;
  esac
  ((SECONDS < deadline)) || { echo "still $status after 15 minutes: look at deployment $id" >&2; exit 1; }
  # About two requests a second for ten seconds, so the alarms have something to judge. They add nothing to the count.
  for _ in {1..20}; do
    curl -s -o /dev/null --max-time 5 -X POST -H 'x-probe: 1' "${API_URL:?}/visit" || true
    sleep "${PROBE_PAUSE:-0.5}"
  done
done

echo "deployment $id ended as $status:" >&2
aws deploy get-deployment --deployment-id "$id" --query deploymentInfo.errorInformation --output text >&2
# The traffic goes back in a moment; wait until nothing is shared with the new version.
for _ in {1..24}; do
  [[ $("${alias_of[@]}" --query RoutingConfig) == None ]] && break
  sleep "${PROBE_PAUSE:-5}"
done
echo "version $("${alias_of[@]}" --query FunctionVersion) is live, routing: $("${alias_of[@]}" --query RoutingConfig)" >&2
exit 1
