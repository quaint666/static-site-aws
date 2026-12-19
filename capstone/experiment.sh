#!/usr/bin/env bash
# Break something on purpose and watch:  capstone/experiment.sh one|both|door
#   one   one server dies
#   both  both servers die at once
#   door  the load balancer stops letting you in while the servers stay healthy (run up.sh to repair)
# Prints one line a second or so: what you get from the page, how many servers are healthy, and the two alarms.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
source lib.sh

what=${1:?usage: experiment.sh one|both|door}
[[ $what == one || $what == both || $what == door ]] || { echo "usage: experiment.sh one|both|door" >&2; exit 1; }
need_login

url="http://$(aws elbv2 describe-load-balancers --names resume-capstone --query 'LoadBalancers[0].DNSName' --output text)"
target=$(aws elbv2 describe-target-groups --names resume-capstone --query 'TargetGroups[0].TargetGroupArn' --output text)
read -r -a servers <<<"$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names resume-capstone \
  --query 'AutoScalingGroups[0].Instances[].InstanceId' --output text)"

case $what in
  one)
    confirm "Terminate server ${servers[0]}?"
    aws ec2 terminate-instances --instance-ids "${servers[0]}" >/dev/null ;;
  both)
    confirm "Terminate servers ${servers[*]}?"
    aws ec2 terminate-instances --instance-ids "${servers[@]}" >/dev/null ;;
  door)
    confirm "Remove the rule that lets your address reach the load balancer?"
    group=$(aws ec2 describe-security-groups --filters Name=group-name,Values=resume-capstone-lb --query 'SecurityGroups[0].GroupId' --output text)
    aws ec2 revoke-security-group-ingress --group-id "$group" --protocol tcp --port 80 --cidr "$TF_VAR_my_ip/32" >/dev/null ;;
esac

echo "time      page  healthy  alarms (one-down all-down). Watching 10 minutes; Ctrl-C to stop."
end=$((SECONDS + 600))
while ((SECONDS < end)); do
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$url/stats" || true)
  healthy=$(aws elbv2 describe-target-health --target-group-arn "$target" \
    --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text)
  alarms=$(aws cloudwatch describe-alarms --alarm-names resume-capstone-one-down resume-capstone-all-down \
    --query 'MetricAlarms[].[AlarmName,StateValue]' --output text | sort -r | awk '{printf "%s ", $2}')
  printf '%s  %s   %s        %s\n' "$(date +%T)" "$code" "$healthy" "$alarms"
  sleep 1
done
