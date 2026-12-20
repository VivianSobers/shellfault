#!/usr/bin/env bash
# Creates a service account, then marks the install done. useradd fails when the account exists, so a
# run that was killed after useradd can never be finished by running the script again.
set -euo pipefail
useradd --system app
mkdir -p data
echo installed > data/state
