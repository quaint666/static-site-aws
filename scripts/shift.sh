#!/usr/bin/env bash
# Move the live counter to a published version through CodeDeploy, sending test traffic meanwhile.
#   API_URL=... scripts/shift.sh staging|production <version> [--emergency]
# Exit 0 only if the version is live afterwards. --emergency: all at once, alarms ignored.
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
options=()
if [[ $mode == --emergency ]]; then
  options=(--deployment-config-name CodeDeployDefault.LambdaAllAtOnce --override-alarm-configuration enabled=false)
elif [[ -n $mode ]]; then
  echo "unknown option: $mode" >&2
  exit 1
fi

if ! id=$(aws deploy create-deployment --application-name resume --deployment-group-name "resume-$env" \
  "${options[@]}" --revision "$revision" --query deploymentId --output text); then
  echo "CodeDeploy did not start. Deployments still running for $env:" >&2
  aws deploy list-deployments --application-name resume --deployment-group-name "resume-$env" \
    --include-only-statuses Created Queued InProgress Ready --query deployments --output text >&2
  exit 1
fi
echo "deployment $id: version $current -> $version"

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
