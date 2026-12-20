#!/usr/bin/env bash
set -euo pipefail

# Refuses to start while app.lock exists, and a killed run never removes it.
if [ -e app.lock ]; then
  echo "app.lock exists, another run is in progress" >&2
  exit 1
fi
echo "$$" > app.lock
echo "installed" > state
rm -f app.lock
