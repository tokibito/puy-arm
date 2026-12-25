#!/usr/bin/env python3
"""Sorts instruction words by their form (objdump). As a program it makes the list of the
instructions that Puy uses, tests/data/instructions.txt, from traces:

    tools/instructions.py <file with lines `WORD <hex>`, or a log of qemu -d in_asm>... > list

A line of the list: form | sample words."""
import collections
import os
import re
import struct
import subprocess
import sys
import tempfile

OBJDUMP = "aarch64-linux-gnu-objdump"
PC_RELATIVE = ("b", "bl", "cbz", "cbnz", "tbz", "tbnz", "adr", "adrp")


def disassemble(words):
    """Gives (mnemonic, operands) for each word."""
    with tempfile.NamedTemporaryFile(delete=False) as f:
        f.write(b"".join(struct.pack("<I", w) for w in words))
    try:
        out = subprocess.run(
            [OBJDUMP, "-Dz", "-b", "binary", "-m", "aarch64", "-M", "no-aliases", f.name],
            capture_output=True, text=True, check=True).stdout
    finally:
        os.unlink(f.name)
    result = []
    for line in out.splitlines():
        m = re.match(r"\s*[0-9a-f]+:\s+[0-9a-f]{8}\s+(\S+)\s*(.*)", line)
        if m:
            operands = re.sub(r"\s*(//|<).*", "", m[2]).strip()
            result.append((m[1], operands))
    assert len(result) == len(words)
    return result


def form(mnemonic, operands):
    s = operands
    if mnemonic in PC_RELATIVE or mnemonic.startswith("b."):
        s = re.sub(r"(0x)?[0-9a-f]+$", "#", s)
    s = re.sub(r"#?-?0x[0-9a-f]+|#-?[\d.e+-]+", "#", s)
    s = re.sub(r"\b(xzr|sp)\b", "x", s)
    s = re.sub(r"\b(wzr|wsp)\b", "w", s)
    s = re.sub(r"\b([xwqdshbv])\d+", r"\1", s)
    return (mnemonic + " " + re.sub(r"\[\d+\]", "[i]", s)).strip()


def main():
    counts = collections.Counter()
    for name in sys.argv[1:]:
        with open(name) as f:
            for line in f:
                if line.startswith("WORD "):
                    counts[int(line.split()[1], 16)] += 1
                elif line.startswith("OBJD-T: "):
                    code = bytes.fromhex(line[8:].strip())
                    for (word,) in struct.iter_unpack("<I", code):
                        counts[word] += 1
    words = [w for w, _ in counts.most_common()]
    forms = collections.defaultdict(list)
    for word, (mnemonic, operands) in zip(words, disassemble(words)):
        forms[form(mnemonic, operands)].append(word)
    for name in sorted(forms):
        print(name, "|", " ".join(f"{w:08x}" for w in forms[name][:4]))


if __name__ == "__main__":
    main()
