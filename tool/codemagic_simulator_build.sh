#!/usr/bin/env bash
# Builds the iOS simulator app on Codemagic and downloads it.
#
# Usage: tool/codemagic_simulator_build.sh [branch]
#
# Starts the ios-simulator workflow for the branch (main by default), waits
# for it and saves the app to build/appetize/lauschi-simulator.zip, which
# tool/appetize_screenshots.sh takes. A build takes about ten minutes.
# CODEMAGIC_API_TOKEN and CODEMAGIC_APP_ID come from .env.
set -euo pipefail

branch=${1:-main}
api=https://api.codemagic.io
out=build/appetize/lauschi-simulator.zip

codemagic() { curl -sfS -H "x-auth-token: $CODEMAGIC_API_TOKEN" "$@"; }
field() { python3 -c "import json, sys; print(json.load(sys.stdin)$1)"; }

build=$(codemagic -X POST -H 'Content-Type: application/json' \
  -d "{\"appId\": \"$CODEMAGIC_APP_ID\", \"workflowId\": \"ios-simulator\", \"branch\": \"$branch\"}" \
  "$api/builds" | field '["buildId"]')
echo "Started build $build"

while true; do
  status=$(codemagic "$api/builds/$build" | field '["build"]["status"]')
  case "$status" in
    finished | warning) break ;;
    failed | canceled | timeout | skipped)
      echo "Build $build ended as $status" >&2
      exit 1
      ;;
  esac
  sleep 30
done

url=$(codemagic "$api/builds/$build" | field '["build"]["artefacts"][0]["url"]')
mkdir -p "$(dirname "$out")"
codemagic -L -o "$out" "$url"
echo "$out"
