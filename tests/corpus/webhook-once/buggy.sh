#!/usr/bin/env bash
# Builds, tells the deploy service about the build, then records that it is done. A run killed after the
# notification sends it again when the script is run again.
set -euo pipefail
mkdir -p build
echo "version=1" > build/out
curl -fsS -X POST -d "version=1" https://hooks.example.com/deploy
echo finished > build/status
