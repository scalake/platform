"""Writes src/zones.bin: the compiled IANA zone files of the pinned tzdata.

u32 count, then per zone, sorted by name: u32 name offset, u32 name length,
u32 data offset, u32 data length. Little-endian, offsets from the file start.
"""

import struct
from importlib import resources
from pathlib import Path

TARGET = Path(__file__).parent.parent / "src/zones.bin"


def build():
    package = resources.files("tzdata")
    names = sorted((package / "zones").read_text().split(), key=str.encode)
    entries, blob, seen = [], b"", {}
    start = 4 + 16 * len(names)

    def add(data):
        nonlocal blob
        if data not in seen:
            seen[data] = start + len(blob)
            blob += data
        return seen[data], len(data)

    for name in names:
        data = package.joinpath("zoneinfo", *name.split("/")).read_bytes()
        assert data[:4] == b"TZif" and data[4:5] >= b"2", name
        entries.append(struct.pack("<4I", *add(name.encode()), *add(data)))
    return struct.pack("<I", len(names)) + b"".join(entries) + blob


if __name__ == "__main__":
    TARGET.write_bytes(build())
    print(TARGET, TARGET.stat().st_size)
