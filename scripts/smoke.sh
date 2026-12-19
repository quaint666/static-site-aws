#!/usr/bin/env bash
# shellcheck disable=SC2329  # the functions are run through check()
# Is the deployed site working?  scripts/smoke.sh <site url> <api url> <expected commit>
set -euo pipefail
site=${1:?site url}
api=${2:?api url}
build=${3:?expected commit}
failed=0

check() {
  if "${@:2}"; then echo "PASS $1"; else echo "FAIL $1"; failed=1; fi
}
get() { curl -fsS --retry 5 --retry-all-errors --max-time 15 "$@"; }
post() { curl -fsS --max-time 15 -X POST "$@"; }

page_is_served() { get "$site/" | grep -q 'id="count"'; }
config_points_here() { get "$site/config.js" | grep -qF "\"$api\""; }
files_are_this_build() { get "$site/config.js" | grep -qF "build: \"$build\""; }
missing_page_is_404() { [[ $(curl -sS --max-time 15 -o /dev/null -w '%{http_code}' "$site/no-such-page") == 404 ]]; }
counter_counts_and_is_this_build() {
  local first second
  # No retries here: an error on the first request is what a visitor would get.
  first=$(post "$api/visit") && second=$(post "$api/visit") || return 1
  [[ $(jq -r .build <<<"$second") == "$build" ]] &&
    (($(jq -r .count <<<"$second") > $(jq -r .count <<<"$first")))
}

check "page is served" page_is_served
check "config names this environment's API" config_points_here
check "page files are from build $build" files_are_this_build
check "a missing page answers 404" missing_page_is_404
check "counter counts and runs build $build" counter_counts_and_is_this_build
check "a browser shows the count" "$(dirname "$0")/page.sh" "$site" "$build"
echo "site: $site"
exit "$failed"
