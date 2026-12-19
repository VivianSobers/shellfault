#!/usr/bin/env bash
set -euo pipefail

# -f replaces the link and -n treats an existing link to a directory as the link itself.
mkdir -p releases/1.0
ln -sfn releases/1.0 current
