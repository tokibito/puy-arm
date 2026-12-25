#!/usr/bin/env python3
"""Writes an assembly program that runs random variants of the instructions in
tests/data/instructions.txt (what Puy uses) and families.txt (the rest of what puy-arm has) on random registers, and prints the registers after each one and the
memory at the end: gentest.py <seed> <variants of each form> <output.S> <output.txt>

The .txt names the instruction of each record. X0 to X25 are free; X26 is an index, X27 the
address of a load or store, X28 the harness, and X30 and SP are left alone."""
import random
import struct
import sys

from instructions import disassemble, form

RECORD = 26 * 8 + 32 * 16 + 16
BUFFER = 1 << 17
LEFT_OUT = ("svc", "bl", "b", "br", "blr", "ret", "sha256h", "sha256h2", "sha256su0", "sha256su1")


def is_memory(name):
    return name.startswith(("ld", "st")) or name == "sys"


def is_jump(name):
    return name.startswith("b.") or name in ("cbz", "cbnz", "tbz", "tbnz")


def mutate(word, form_name):
    name = form_name.split()[0]
    if name in ("dmb", "msr", "mrs"):
        return word if name == "dmb" else word & ~31 | random.randrange(26)
    if is_memory(name):
        if name == "sys":
            return word & ~31 | 27
        word = word & ~0x3FF | 27 << 5 | random.randrange(26)
        if name.startswith(("ldp", "stp")):
            word = word & ~(31 << 10) | random.choice([r for r in range(26) if r != word & 31]) << 10
            if "#" not in form_name:
                return word
            return word ^ random.getrandbits(7) << 15
        if name.startswith(("stxr", "stlxr")):
            return word & ~(31 << 16) | random.choice([r for r in range(26) if r != word & 31]) << 16
        if "#" not in form_name and "lsl" not in form_name and "xtw" not in form_name:
            return word & ~(31 << 16) | 26 << 16 if word & 0x3B200C00 == 0x38200800 else word
        if word & 0x3B200C00 == 0x38200800:  # register offset
            return word & ~(31 << 16) | 26 << 16
        if word & 0x3B200000 == 0x38000000:  # 9-bit offset
            return word ^ random.getrandbits(9) << 12
        if word & 0x3B000000 == 0x39000000:  # 12-bit offset, scaled
            return word ^ random.getrandbits(10) << 10
        return word
    if is_jump(name):
        word = word & ~31 | random.randrange(16 if name.startswith("b.") else 26)
        mask = 0x3FFF if name.startswith("tb") else 0x7FFFF
        return word & ~(mask << 5) | 2 << 5  # over the next instruction
    fields = ((0, 5), (5, 5), (10, 6), (16, 6), (22, 1))
    for low, width in random.choice((fields, fields[:2])):
        if random.random() < 0.7:
            word ^= random.getrandbits(width) << low
    return word


def uses_reserved(name, operands):
    if is_memory(name):
        return False
    text = operands.replace("[", " ").replace("]", " ").replace(",", " ").split()
    return any(t in ("sp", "wsp") or t[0] in "xw" and t[1:] in ("26", "27", "28", "29", "30") for t in text)


def choose(variants):
    samples = []
    for path in ("tests/data/instructions.txt", "tests/data/families.txt"):
        for line in open(path):
            name, words = line.split("|")
            if name.split()[0] not in LEFT_OUT:
                samples.append((name.strip(), [int(w, 16) for w in words.split()]))
    chosen = []
    candidates = []
    for name, words in samples:
        for _ in range(variants * 12):
            candidates.append((name, mutate(random.choice(words), name)))
    counts = {}
    for (name, word), (mnemonic, operands) in zip(candidates, disassemble([w for _, w in candidates])):
        if counts.get(name, 0) < variants and form(mnemonic, operands) == name and \
                not uses_reserved(mnemonic, operands):
            counts[name] = counts.get(name, 0) + 1
            chosen.append((word, mnemonic, operands))
    missing = [name for name, _ in samples if name not in counts]
    for name in missing:
        print("no variant of", name, file=sys.stderr)
    assert not missing
    random.shuffle(chosen)
    return chosen


def values():
    """64-bit values: edges, small numbers, doubles and random ones."""
    edges = [0, 1, -1, 2**31, 2**31 - 1, 2**32 - 1, 2**32, 2**63, 2**63 - 1, -2**31, 0x8000, 0x7F, 0x80, 0xFF]
    while True:
        kind = random.random()
        if kind < 0.25:
            v = random.choice(edges)
        elif kind < 0.4:
            v = random.randrange(-70, 70)
        elif kind < 0.6:
            d = random.choice([0.0, -0.0, 1.0, float("inf"), float("-inf"), 5e-324, 1.7e308, 3.5, -2.25,
                               random.gauss(0, 1e6), random.gauss(0, 1e-300)])
            v = struct.unpack("<q", struct.pack("<d", d))[0]
        elif kind < 0.65:
            v = random.choice([0x7FF8000000000001, 0x7FF0000000000001, 0xFFF8000000000123])
        elif kind < 0.75:
            byte = random.getrandbits(8)
            v = sum(random.choice([byte, 0, 255]) << (8 * i) for i in range(8))
        else:
            v = random.getrandbits(64)
        yield v & 2**64 - 1


def main():
    random.seed(int(sys.argv[1]))
    chosen = choose(int(sys.argv[2]))
    out = ["""// Made by tools/gentest.py
    .macro save
    stp x0, x1, [x28]
    stp x2, x3, [x28, #16]"""]
    for r in range(4, 26, 2):
        out.append(f"    stp x{r}, x{r + 1}, [x28, #{r * 8}]")
    out.append("""    cset x0, mi
    cset x1, eq
    add x0, x1, x0, lsl #1
    cset x1, cs
    add x0, x1, x0, lsl #1
    cset x1, vs
    add x0, x1, x0, lsl #1
    stp x0, x27, [x28, #208]
    add x1, x28, #224""")
    for r in range(0, 32, 2):
        out.append(f"    stp q{r}, q{r + 1}, [x1, #{r * 16}]")
    out.append("""    mov x0, #1
    mov x1, x28
    mov x2, #RECORD
    mov x8, #64
    svc #0
    .endm
    .macro address to, value
    movz \\to, #:abs_g1:\\value
    movk \\to, #:abs_g0_nc:\\value
    .endm
    .macro restore at, flags
    adrp x28, pool
    add x28, x28, :lo12:pool
    add x28, x28, #(\\at * 8)""")
    for r in range(0, 32, 2):
        out.append(f"    ldp q{r}, q{r + 1}, [x28, #{208 + r * 16}]")
    out.append("""    cmp xzr, xzr
    ccmp xzr, xzr, #\\flags, ne""")
    for r in range(0, 26, 2):
        out.append(f"    ldp x{r}, x{r + 1}, [x28, #{r * 8}]")
    out.append("""    address x28, record
    .endm
    .text
    .globl _start
_start:""")
    out[0:0] = [f".set RECORD, {RECORD}"]
    names = []
    for n, (word, mnemonic, operands) in enumerate(chosen):
        names.append(f"{word:08x} {mnemonic} {operands}")
        out.append(f"    restore {random.randrange(400)}, {random.randrange(16)}")
        aligned = 16
        if is_memory(mnemonic):
            if mnemonic.startswith(("ldr", "ldur", "str", "stur", "ldp", "stp", "ld1", "st1", "st2")) and \
                    not mnemonic.startswith("stxr"):
                aligned = random.choice([1, 8, 16])
            offset = BUFFER // 2 + random.randrange(0, 4096, aligned)
            out.append(f"    address x27, buffer+{offset}")
            out.append(f"    mov x26, #{random.randrange(200)}")
            if mnemonic.startswith(("stxr", "stlxr")) and random.random() < 0.7:
                out.append(f"    .inst 0x{word & 0xC0000000 | 0x085FFC00 | 27 << 5 | 26:08x} // ldaxr")
        else:
            out.append("    mov x27, #0")
        out.append(f"    .inst 0x{word:08x} // {mnemonic} {operands}")
        if is_jump(mnemonic):
            out.append("    mov x27, #1")
        out.append("    save")
    out.append(f"""    mov x0, #1
    address x1, buffer
    address x2, {BUFFER}
    mov x8, #64
    svc #0
    mov x0, #0
    mov x8, #94
    svc #0
    .data
    .balign 4096
pool:""")
    source = values()
    for _ in range(600):
        out.append(f"    .quad 0x{next(source):x}")
    out.append("    .balign 4096\nbuffer:")
    for _ in range(BUFFER // 64):
        out.append("    .quad " + ", ".join(hex(random.getrandbits(64)) for _ in range(8)))
    out.append("    .bss\n    .balign 16\nrecord: .skip RECORD")
    with open(sys.argv[3], "w") as f:
        f.write("\n".join(out) + "\n")
    with open(sys.argv[4], "w") as f:
        f.write("\n".join(names) + "\n")


if __name__ == "__main__":
    main()
