#!/usr/bin/env bash
# The pnpm repository (github.com/pnpm/get) has no license file, so its install script is not copied into
# this repository. This fetches the pinned copy next to the scenario and checks it.
set -euo pipefail
url="https://raw.githubusercontent.com/pnpm/get/03bd13d9583430df07092e0d7090dbfb43150a02/install.sh"
sum="853da9b9fadf7304e1dfa00a2d642f6311581c4a577fa7885e599c27efd18625"
dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL -o "$dir/install.sh.part" "$url"
if [[ "$(sha256sum "$dir/install.sh.part" | cut -d ' ' -f 1)" != "$sum" ]]; then
  rm -f "$dir/install.sh.part"
  echo "fetch.sh: checksum mismatch for $url" >&2
  exit 1
fi
mv "$dir/install.sh.part" "$dir/install.sh"
