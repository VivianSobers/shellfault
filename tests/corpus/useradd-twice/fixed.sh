#!/usr/bin/env bash
# Creates the service account only when it does not exist yet.
set -euo pipefail
if ! getent passwd app >/dev/null; then
  useradd --system app
fi
mkdir -p data
echo installed > data/state
