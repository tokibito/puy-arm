#!/bin/sh
# Fetches the official arm64 Linux release of Puy to build/puy-arm64/puy, checked against the
# SHA256SUMS of the release.
set -eu
cd "$(dirname "$0")/.."
VERSION=0.3.0
BASE=https://github.com/puy-lang/puy/releases/download/v$VERSION
NAME=puy-$VERSION-linux-arm64
[ -x build/puy-arm64/puy ] && exit 0
mkdir -p build/download build/puy-arm64
curl -fsSL --retry 3 -o build/download/SHA256SUMS "$BASE/SHA256SUMS"
curl -fsSL --retry 3 -o "build/download/$NAME.tar.gz" "$BASE/$NAME.tar.gz"
(cd build/download && grep "  $NAME.tar.gz\$" SHA256SUMS | sha256sum -c - >&2)
tar -xzf "build/download/$NAME.tar.gz" -C build/puy-arm64 --strip-components=1
