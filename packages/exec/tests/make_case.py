"""Records in packages/types/src/case.bin how DuckDB changes letters between upper and lower case.

Two tables, first to lower, then to upper: the number of pairs, then for each the
letter and what it becomes, all as little-endian u32, sorted.
"""

import struct
from pathlib import Path

import duckdb

with open(Path(__file__).parents[2] / "types/src/case.bin", "wb") as f:
    for function in "lower", "upper":
        rows = duckdb.sql(f"""
            SELECT i, unicode({function}(chr(i::INT))) FROM range(128, 1114112) t(i)
            WHERE i NOT BETWEEN 55296 AND 57343 AND {function}(chr(i::INT)) <> chr(i::INT) ORDER BY i""").fetchall()
        f.write(struct.pack("<I", len(rows)))
        for pair in rows:
            f.write(struct.pack("<II", *pair))
        print(function, len(rows))
