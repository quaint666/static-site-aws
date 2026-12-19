#!/usr/bin/env bash
# What would deploying this commit change? Writes nothing:  scripts/plan.sh staging|production <commit>
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
source scripts/lib.sh

tf_setup "${1:?environment}" "${2:?commit}"
terraform -chdir=app plan -input=false -lock=false
