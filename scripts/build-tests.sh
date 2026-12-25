#!/bin/sh
# Builds the guest programs of the tests in build/tests/. Needs qemu-user-static, qemu-system-arm,
# gcc-aarch64-linux-gnu and python3; the tests compare puy-arm with qemu.
set -eu
cd "$(dirname "$0")/.."
for tool in qemu-aarch64-static qemu-system-aarch64; do
    command -v "$tool" >/dev/null || { echo "$tool is missing" >&2; exit 1; }
done
scripts/fetch-puy.sh
mkdir -p build/tests
CC="aarch64-linux-gnu-gcc -static -march=armv8-a -mno-outline-atomics"
BARE="-nostdlib -ffreestanding -fno-builtin -fno-stack-protector"
$CC -O2 -o build/tests/hello tests/programs/hello.c
$CC -O1 $BARE -o build/tests/compute tests/programs/compute.c
$CC -O2 $BARE -o build/tests/threads tests/programs/threads.c
$CC -O2 $BARE -o build/tests/files tests/programs/files.c
$CC -O2 $BARE -o build/tests/unknown tests/programs/unknown.c
# A program without an operating system, which prints exceptions and changes page tables
$CC -O1 $BARE -fno-pic -no-pie -mgeneral-regs-only -DREPEAT=1000 -Wl,--build-id=none,--no-warn-rwx-segments \
    -T tests/kernel/link.ld -o build/tests/kernel.elf tests/kernel/start.S tests/kernel/main.c
aarch64-linux-gnu-objcopy -O binary build/tests/kernel.elf build/tests/kernel
for seed in 1 2 3; do
    python3 tools/gentest.py "$seed" 20 "build/tests/random$seed.S" "build/tests/random$seed.txt"
    $CC -nostdlib -o "build/tests/random$seed" "build/tests/random$seed.S"
done
