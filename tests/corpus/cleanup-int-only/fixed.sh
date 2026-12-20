#!/usr/bin/env bash
set -euo pipefail

# Removes its lock however the script ends; Bash runs EXIT handlers on TERM too.
trap 'rm -f app.lock' EXIT
if [ -e app.lock ]; then
  echo "another run holds app.lock" >&2
  exit 1
fi
touch app.lock
echo "done" > result
rm -f app.lock
