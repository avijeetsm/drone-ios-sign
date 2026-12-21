#!/bin/bash
# Build macOS and Linux binaries and compress them as .zst, the format the runner downloads.
set -euo pipefail
VERSION="${1:-dev}"
mkdir -p dist
for target in darwin/arm64 darwin/amd64 linux/arm64 linux/amd64; do
  goos="${target%/*}"; arch="${target#*/}"
  out="dist/drone-ios-sign-$goos-$arch"
  GOOS=$goos GOARCH=$arch CGO_ENABLED=0 go build -trimpath -ldflags "-s -w" -o "$out" .
  zstd -q -f "$out" -o "$out.zst"
done
( cd dist && shasum -a 256 *.zst > checksums.txt )
echo "built version $VERSION:"; ls -l dist
