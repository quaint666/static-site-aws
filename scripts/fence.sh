#!/usr/bin/env bash
# Run with the STAGING role: each of these on production must be refused.  scripts/fence.sh <production distribution id>
# The attempts change nothing (at worst CloudFront refetches the page), so a hole costs nothing to find.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
source scripts/lib.sh

distribution=${1:?production distribution id}
account=$(aws sts get-caller-identity --query Account --output text)
failed=0

refused() {
  local what=$1 out
  shift
  if out=$("$@" 2>&1); then
    echo "FAIL allowed: $what"
    failed=1
  elif grep -q AccessDenied <<<"$out"; then
    echo "PASS refused: $what"
  else
    echo "FAIL $what failed for another reason: $out"
    failed=1
  fi
}

# First something staging may do, so that a refusal below is not just a broken login.
aws lambda get-function-configuration --function-name resume-staging-counter --query FunctionName
echo "PASS staging can read its own function"

refused "read the production function" aws lambda get-function-configuration --function-name resume-production-counter
refused "list the production page bucket" aws s3api list-objects-v2 --bucket "resume-production-site-$account" --max-items 1
refused "read the production table" aws dynamodb describe-table --table-name resume-production-visits
refused "clear the production cache" aws cloudfront create-invalidation --distribution-id "$distribution" --paths /index.html
exit "$failed"
