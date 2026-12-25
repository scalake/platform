"""Exchanges batches with pyarrow, the reference for the Arrow layout."""

import ctypes
import gc
import math
import random
import sys
from pathlib import Path

import pyarrow as pa

suffix = "dylib" if sys.platform == "darwin" else "so"
lib = ctypes.CDLL(str(Path(__file__).parent.parent / "zig-out/lib" / f"libinterop.{suffix}"))
lib.live_bytes.restype = ctypes.c_size_t
POINTER = ctypes.c_void_p
lib.round_trip.argtypes, lib.round_trip.restype = [POINTER] * 4, ctypes.c_char_p
lib.build.argtypes, lib.build.restype = [ctypes.c_size_t] * 2 + [POINTER] * 2, ctypes.c_char_p

INTEGERS = {f"{sign}int{bits}": bits for sign in ("", "u") for bits in (8, 16, 32, 64)}
TYPES = {
    "boolean": pa.bool_(),
    **{name: getattr(pa, name)() for name in INTEGERS},
    "float32": pa.float32(),
    "float64": pa.float64(),
    "string": pa.string_view(),
    "binary": pa.binary_view(),
}


class Slots:
    """Space for one ArrowSchema (72 bytes) and one ArrowArray (80 bytes)."""

    def __init__(self):
        self.memory = (ctypes.c_uint64 * 19)()
        self.schema = ctypes.addressof(self.memory)
        self.array = self.schema + 72

    def take(self):
        batch = pa.RecordBatch._import_from_c(self.array, self.schema)
        batch.validate(full=True)
        return batch


def round_trip(batch):
    source, result = Slots(), Slots()
    batch._export_to_c(source.array, source.schema)
    error = lib.round_trip(source.schema, source.array, result.schema, result.array)
    if error:
        # The caller still owns the input. Importing it back proves it is intact.
        assert source.take().equals(batch)
        return error.decode()
    return result.take()


def built_value(name, row):
    if name == "boolean":
        return row % 3 == 0
    if name.startswith("float"):
        return row / 4
    if name == "string":
        return f"né {row}{'x' * (row % 40)}"
    if name == "binary":
        return bytes([row % 256]) * (row % 64)
    bits = INTEGERS[name]
    value = row * 40503 % 2**bits
    return value - 2**bits if not name.startswith("u") and value >= 2 ** (bits - 1) else value


def random_value(rng, name):
    if name == "boolean":
        return rng.random() < 0.5
    if name.startswith("float"):
        return rng.choice([0.0, -0.0, math.inf, -math.inf, float(rng.randint(-1000, 1000))])
    if name == "string":
        return "".join(rng.choice("aé漢🌊") for _ in range(rng.choice([0, 1, 3, 4, 12, 13, 200])))
    if name == "binary":
        return rng.randbytes(rng.choice([0, 1, 12, 13, 5000]))
    bits = INTEGERS[name]
    low = 0 if name.startswith("u") else -(2 ** (bits - 1))
    return rng.choice([low, low + 2**bits - 1, rng.randint(low, low + 2**bits - 1)])


def test_build():
    for rows in (0, 1, 7, 8, 9, 64, 1000, 20_000):
        for null_every in (0, 1, 3):
            slots = Slots()
            error = lib.build(rows, null_every, slots.schema, slots.array)
            assert not error, error
            batch = slots.take()
            assert batch.schema.names == list(TYPES), batch.schema
            for name, kind in TYPES.items():
                expected = pa.array(
                    [None if null_every and r % null_every == 0 else built_value(name, r) for r in range(rows)], kind
                )
                assert batch[name].equals(expected), (name, rows, null_every)
            assert round_trip(batch).equals(batch)


def test_round_trip(rng):
    for rows in (0, 1, 9, 100, 3000):
        for nulls in (0, 0.3, 1):
            columns = [
                pa.array([None if rng.random() < nulls else random_value(rng, name) for _ in range(rows)], kind)
                for name, kind in TYPES.items()
            ]
            schema = pa.schema(
                [pa.field(n, k, nullable=nulls > 0, metadata={"unit": n, "é": ""}) for n, k in TYPES.items()],
                metadata={"origin": "interop"},
            )
            batch = pa.record_batch(columns, schema=schema)
            for start, length in ((0, rows), (rows // 3, rows // 2), (rows, 0)):
                part = batch.slice(start, length)
                back = round_trip(part)
                assert not isinstance(back, str), back
                assert back.equals(part, check_metadata=True), (rows, nulls, start)
    empty = pa.record_batch([], schema=pa.schema([]))
    assert round_trip(empty).num_columns == 0


def test_refusals():
    for column, expected in (
        (pa.array(["offsets"]), "UnsupportedType"),
        (pa.array([[1]]), "UnsupportedType"),
        (pa.array(["a"]).dictionary_encode(), "UnsupportedDictionary"),
    ):
        batch = pa.record_batch([column], names=["c"])
        assert round_trip(batch) == expected, (column.type, round_trip(batch))


before = pa.total_allocated_bytes()
test_build()
test_round_trip(random.Random(20261225))
test_refusals()
gc.collect()
assert lib.live_bytes() == 0, f"{lib.live_bytes()} bytes still held by Scalake"
assert pa.total_allocated_bytes() == before, "pyarrow buffers were never released"
print(f"{len(TYPES)} types agree with pyarrow {pa.__version__}, nothing leaked")
