#!/bin/bash
# Build macOS binaries and compress them as .zst, the format the runner downloads.
set -euo pipefail
VERSION="${1:-dev}"
mkdir -p dist
for arch in arm64 amd64; do
  out="dist/drone-ios-sign-darwin-$arch"
  GOOS=darwin GOARCH=$arch CGO_ENABLED=0 go build -trimpath -ldflags "-s -w" -o "$out" .
  zstd -q -f "$out" -o "$out.zst"
done
( cd dist && shasum -a 256 *.zst > checksums.txt )
echo "built version $VERSION:"; ls -l dist
