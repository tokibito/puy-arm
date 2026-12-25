#!/bin/sh
# Fetches the license files of the Puy runtime that a built program contains, from the archives of
# the runtimes of Puy 0.3.0, to build/notices/<target>/: fetch-notices.sh <target>...
set -eu
cd "$(dirname "$0")/.."
VERSION=0.3.0
for target in "$@"; do
    case $target in
        web) sha=d133b893fc7a22f3c0b921bc374c86517e865dd7f25adc72499c6b365b74ac9e ;;
        linux-x64) sha=8310a9be8e451c969b106d356bab18725c70bec798c6ce84c04f6d639dc523df ;;
        linux-arm64) sha=e14b275f62129dbab64080e5780263205e4e1f2abbe66ffd7f57153bb016ad72 ;;
        *) echo "no notices for $target" >&2; exit 1 ;;
    esac
    out=build/notices/$target
    [ -f "$out/THIRD-PARTY-NOTICES" ] && continue
    mkdir -p "$out"
    name=puy-runtime-$VERSION-$target
    curl -fsSL --retry 3 -o "build/$name.tar.gz" "https://github.com/puy-lang/puy/releases/download/v$VERSION/$name.tar.gz"
    echo "$sha  build/$name.tar.gz" | sha256sum -c - >&2
    for file in LICENSE NOTICE THIRD-PARTY-NOTICES; do
        tar -xzOf "build/$name.tar.gz" "$name/$file" > "$out/$file"
        test -s "$out/$file"
    done
done
