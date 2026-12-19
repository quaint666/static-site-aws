#!/usr/bin/env bash
# Load the page in a real browser and wait for its JavaScript to fill in the footer:  scripts/page.sh <site url> <build>
set -euo pipefail
site=${1:?site url}
build=${2:?expected build}
chrome=$(command -v google-chrome chromium-browser | head -1) || { echo "no Chrome or Chromium found" >&2; exit 1; }
profile=$(mktemp -d)
trap 'rm -rf "$profile"' EXIT

dom=$(timeout 60 "$chrome" --headless=new --disable-gpu --user-data-dir="$profile" --virtual-time-budget=15000 --dump-dom "$site/" 2>/dev/null)
if grep -Eq '<span id="count">[0-9]+</span>' <<<"$dom" && grep -qF "<span id=\"build\">$build</span>" <<<"$dom"; then
  exit 0
fi
echo "the footer a visitor would see:" >&2
grep -o '<footer>.*</footer>' <<<"$dom" >&2 || echo "(no footer)" >&2
exit 1
