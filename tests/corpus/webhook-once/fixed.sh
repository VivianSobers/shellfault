#!/usr/bin/env bash
# Records the notification before sending it, so it is sent at most once. A run killed in between does
# not send it at all; the marker file says it may need sending by hand.
set -euo pipefail
mkdir -p build
echo "version=1" > build/out
if [ ! -e build/notified ]; then
  echo "version=1" > build/notified
  curl -fsS -X POST -d "version=1" https://hooks.example.com/deploy
fi
echo finished > build/status
