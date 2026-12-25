#!/bin/sh
# Counts how often each operation of the instruction loop runs, and orders the loop by it
set -eu
cd "$(dirname "$0")/.."
trap 'puy run tools/genloop.pas && puy fmt src/Arm/Cpu.pas' EXIT
puy run tools/genloop.pas --count
puy --define COUNT_OPS run tools/profile.pas tests/programs/hello.pas tests/programs/calc.pas \
    tests/programs/samples/primes.pas tests/programs/samples/life.pas
