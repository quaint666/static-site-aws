#!/usr/bin/env bash
# shellcheck disable=SC2016  # the backticks are JMESPath, not a shell substitution
# Package the current commit and store it as releases/<commit>/. A stored package is never replaced.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
export AWS_PAGER=""

[[ -z $(git status --porcelain) ]] || { echo "commit first: the package is named after the commit" >&2; exit 1; }
build=$(git rev-parse --short=12 HEAD)
account=$(aws sts get-caller-identity --query Account --output text)
bucket="resume-packages-$account"

stored=$(aws s3api list-objects-v2 --bucket "$bucket" --prefix "releases/$build/" --query 'length(Contents || `[]`)' --output text)
if [[ $stored == 2 ]]; then
  echo "already stored: $build"
  exit 0
fi

python3 -m unittest discover -s tests
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
python3 -m zipfile -c "$out/function.zip" function/counter.py
tar -C site --exclude=config.js -czf "$out/site.tar.gz" .
aws s3 cp --only-show-errors "$out/function.zip" "s3://$bucket/releases/$build/function.zip"
aws s3 cp --only-show-errors "$out/site.tar.gz" "s3://$bucket/releases/$build/site.tar.gz"
echo "stored: $build"
