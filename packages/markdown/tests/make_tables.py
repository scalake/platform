"""Builds src/tables/*: entities, case folding and punctuation."""

import html.entities
import struct
import sys
import unicodedata
from pathlib import Path

out = Path(__file__).parent.parent / "src/tables"
out.mkdir(exist_ok=True)
assert unicodedata.unidata_version == "17.0.0", unicodedata.unidata_version

# Sorted lines, for a binary search
names = {k[:-1]: v for k, v in html.entities.html5.items() if k.endswith(";")}
(out / "entities.txt").write_bytes(b"".join(sorted(f"{k} {v}\n".encode() if v != "\n" else f"{k} \\n\n".encode() for k, v in names.items())))
folds = {chr(c): chr(c).casefold() for c in range(0x80, 0x110000) if not 0xD800 <= c < 0xE000 and chr(c).casefold() != chr(c)}
(out / "folds.txt").write_bytes(b"".join(sorted(f"{k} {v}\n".encode() for k, v in folds.items())))

# First and last of each range, little-endian
ranges = []
for c in range(0x80, 0x110000):
    if unicodedata.category(chr(c))[0] in "PS":
        if ranges and ranges[-1][1] == c - 1:
            ranges[-1][1] = c
        else:
            ranges.append([c, c])
(out / "punctuation.bin").write_bytes(b"".join(struct.pack("<II", *r) for r in ranges))
print(f"{len(names)} entities, {len(folds)} folds, {len(ranges)} ranges of punctuation", file=sys.stderr)
