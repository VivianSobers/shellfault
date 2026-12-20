#!/usr/bin/env bash
set -euo pipefail

# Builds one static binary per release target into DIR as shellfault-TAG-TARGET.tar.gz, with SHA256SUMS.
# Usage: scripts/release-build.sh TAG COMMIT DIR

if [ "$#" -ne 3 ]; then
  echo "usage: $0 TAG COMMIT DIR" >&2
  exit 2
fi
tag="$1"
commit="$2"
dist="$3"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

targets=(x86_64-linux-musl aarch64-linux-musl x86_64-macos aarch64-macos)

rm -rf "$dist" .release-build
mkdir -p "$dist"
for target in "${targets[@]}"; do
  echo "==> $target"
  zig build -Doptimize=ReleaseSafe -Dtarget="$target" -Dcommit="$commit" --prefix ".release-build/$target"
  name="shellfault-$tag-$target"
  mkdir -p ".release-build/$name"
  cp ".release-build/$target/bin/shellfault" ".release-build/$name/shellfault"
  tar -C .release-build -czf "$dist/$name.tar.gz" "$name"
done
rm -rf .release-build

(
  cd "$dist"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum ./*.tar.gz > SHA256SUMS
  else
    shasum -a 256 ./*.tar.gz > SHA256SUMS
  fi
)
echo "==> $dist"
ls -l "$dist"
