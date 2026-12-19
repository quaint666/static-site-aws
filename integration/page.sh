#!/usr/bin/env bash
# The page in a browser, against the stand-in counter. Staging runs the same browser check against the real one.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
python3 integration/page_server.py 8765 >/dev/null 2>&1 &
server=$!
trap 'kill "$server"' EXIT
curl -fs --retry 10 --retry-connrefused --retry-delay 1 -o /dev/null http://127.0.0.1:8765/
scripts/page.sh http://127.0.0.1:8765 local
echo "the page fills in its footer"
