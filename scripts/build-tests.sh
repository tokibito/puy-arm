#!/bin/sh
# Builds the guest programs of the tests in build/tests/. Needs qemu-user-static,
# gcc-aarch64-linux-gnu and python3; the tests compare puy-arm with qemu.
set -eu
cd "$(dirname "$0")/.."
command -v qemu-aarch64-static >/dev/null || { echo "qemu-aarch64-static is missing" >&2; exit 1; }
scripts/fetch-puy.sh
mkdir -p build/tests
CC="aarch64-linux-gnu-gcc -static -march=armv8-a -mno-outline-atomics"
BARE="-nostdlib -ffreestanding -fno-builtin -fno-stack-protector"
$CC -O2 -o build/tests/hello tests/programs/hello.c
$CC -O1 $BARE -o build/tests/compute tests/programs/compute.c
$CC -O2 $BARE -o build/tests/threads tests/programs/threads.c
$CC -O2 $BARE -o build/tests/files tests/programs/files.c
$CC -O2 $BARE -o build/tests/unknown tests/programs/unknown.c
for seed in 1 2 3; do
    python3 tools/gentest.py "$seed" 20 "build/tests/random$seed.S" "build/tests/random$seed.txt"
    $CC -nostdlib -o "build/tests/random$seed" "build/tests/random$seed.S"
done
