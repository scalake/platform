"""Writes files and has pyarrow and DuckDB read them."""

import ctypes
import datetime
import decimal
import io
import random
import struct
import sys
import tempfile
import time
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import duckdb
import pyarrow as pa
import pyarrow.compute as pc
import pyarrow.parquet as pq

import interop
from interop import Refused, compare_values, describe, lib, plain, random_type, random_value, rebuild, run_all

CODECS = ["none", "snappy", "gzip", "zstd", "lz4"]


class Options(ctypes.Structure):
    _fields_ = [("codec", ctypes.c_uint32), ("dictionary", ctypes.c_bool)] + [
        (name, ctypes.c_size_t) for name in ("page_rows", "page_bytes", "dictionary_bytes", "group_rows")
    ]


lib.writer_create.restype = ctypes.c_void_p
lib.writer_write.argtypes = [ctypes.c_void_p] * 3
lib.writer_finish.argtypes = [ctypes.c_void_p] * 3
lib.writer_close.argtypes = [ctypes.c_void_p]
lib.writer_write.restype = lib.writer_finish.restype = ctypes.c_char_p


def views(t):
    """Scalake takes text only as views."""
    return {pa.string(): pa.string_view(), pa.binary(): pa.binary_view()}.get(t, t)


def write(batches, codec="zstd", dictionary=True, page_rows=20_000, page_bytes=1 << 20, dictionary_bytes=1 << 20, group_rows=1 << 20, blooms=()):
    options = Options(CODECS.index(codec), dictionary, page_rows, page_bytes, dictionary_bytes, group_rows)
    writer = lib.writer_create(ctypes.byref(options), (ctypes.c_size_t * len(blooms))(*blooms), ctypes.c_size_t(len(blooms)))
    try:
        for batch in batches:
            batch = batch.cast(pa.schema([f.with_type(rebuild(f.type, views)) for f in batch.schema]))
            schema, array = ctypes.create_string_buffer(72), ctypes.create_string_buffer(80)
            batch._export_to_c(ctypes.addressof(array), ctypes.addressof(schema))
            if error := lib.writer_write(writer, schema, array):
                raise Refused(error.decode())
        data, size = ctypes.c_void_p(), ctypes.c_size_t()
        if error := lib.writer_finish(writer, ctypes.byref(data), ctypes.byref(size)):
            raise Refused(error.decode())
        return ctypes.string_at(data, size.value)
    finally:
        lib.writer_close(writer)


def supported(t):
    """The nearest type that Scalake has."""
    if t == pa.float16():
        return pa.float32()
    if pa.types.is_fixed_size_binary(t):
        return pa.binary()
    if pa.types.is_time(t):
        return pa.time64("us")
    if pa.types.is_timestamp(t):
        return pa.timestamp("us", t.tz)
    return t


def random_table(rng):
    rows = rng.choice([0, 1, 9, 300, 3000])
    drawn = [pa.field(f"c{i}", random_type(rng), rng.random() < 0.7) for i in range(4)]
    columns, fields = [], []
    for f in drawn:
        few = rng.random() < 0.5
        values = [random_value(rng, f.type, f.nullable, few) for _ in range(rows)]
        field = f.with_type(rebuild(f.type, supported))
        fields.append(field)
        columns.append(pa.array(values, field.type))
    return pa.table(columns, schema=pa.schema(fields))


def random_round(seed):
    rng = random.Random(seed)
    table = random_table(rng)
    options = dict(
        codec=rng.choice(CODECS),
        dictionary=rng.random() < 0.7,
        page_rows=rng.choice([1, 200, 20_000]),
        page_bytes=rng.choice([500, 1 << 20]),
        dictionary_bytes=rng.choice([100, 1 << 20]),
        group_rows=rng.choice([100, 1000, 1 << 20]),
        blooms=[i for i in range(4) if rng.random() < 0.3],
    )
    size = rng.choice([7, 1000, 10_000])
    # Slices, so that arrays start in the middle of their buffers
    batches = [table.slice(i, size).combine_chunks().to_batches()[0] if rng.random() < 0.5 else table.slice(i, size).to_batches()[0] for i in range(0, table.num_rows, size)]
    try:
        data = write(batches or [pa.RecordBatch.from_pylist([], table.schema)], **options)
        back = pq.ParquetFile(io.BytesIO(data), page_checksum_verification=True).read()
        assert [(f.name, f.nullable) for f in back.schema] == [(f.name, f.nullable) for f in table.schema]
        with tempfile.NamedTemporaryFile(suffix=".parquet") as file:
            file.write(data)
            file.flush()
            with duckdb.connect(config={"threads": 1, "TimeZone": "UTC"}) as db:
                duck = db.sql(f"from read_parquet('{file.name}')").to_arrow_table()
        for i, field in enumerate(table.schema):
            assert describe(back.schema.field(i).type) == describe(field.type), (back.schema, table.schema)
            expected = plain(table.column(i))
            compare_values(plain(back.column(i)), expected)
            compare_values(plain(duck.column(i)), expected)
            if table.num_rows:
                compare_values(plain(pa.chunked_array([b.column(0) for b in interop.ours(data, i)])), expected)
        check_index(data, table)
    except (AssertionError, Refused, duckdb.Error, pa.ArrowException, OSError) as error:
        raise AssertionError((options, str(table.schema), str(error)[:500]))
    return 1


# An independent look at the page index, which no reader in Python shows


class Thrift:
    """Reads any struct into a dictionary by field number."""

    def __init__(self, data):
        self.data, self.at = data, 0

    def byte(self):
        self.at += 1
        return self.data[self.at - 1]

    def varint(self):
        value = shift = 0
        while True:
            b = self.byte()
            value |= (b & 127) << shift
            shift += 7
            if b < 128:
                return value

    def zigzag(self):
        n = self.varint()
        return n >> 1 ^ -(n & 1)

    def struct(self):
        fields, number = {}, 0
        while (header := self.byte()) != 0:
            number = number + (header >> 4) if header >> 4 else self.zigzag()
            kind = header & 15
            fields[number] = kind == 1 if kind in (1, 2) else self.value(kind)
        return fields

    def value(self, kind):
        if kind in (1, 2):
            return self.byte() == 1
        if kind == 3:
            return struct.unpack("b", bytes([self.byte()]))[0]
        if kind in (4, 5, 6):
            return self.zigzag()
        if kind == 7:
            self.at += 8
            return struct.unpack("<d", self.data[self.at - 8 : self.at])[0]
        if kind == 8:
            n = self.varint()
            self.at += n
            return self.data[self.at - n : self.at]
        if kind == 9:
            header = self.byte()
            n = header >> 4 if header >> 4 != 15 else self.varint()
            return [self.value(header & 15) for _ in range(n)]
        assert kind == 12, kind
        return self.struct()


def footer(data):
    size = struct.unpack("<I", data[-8:-4])[0]
    return Thrift(data[-8 - size : -8]).struct()


def decode(t, v):
    if t in (pa.string(), pa.binary()):
        return v
    if t == pa.bool_():
        return v != b"\0"
    if pa.types.is_floating(t):
        return struct.unpack("<f" if len(v) == 4 else "<d", v)[0]
    if pa.types.is_decimal(t) and len(v) not in (4, 8):
        return int.from_bytes(v, "big", signed=True)
    value = int.from_bytes(v, "little", signed=True)
    # Small unsigned numbers are stored with 32 bits
    return value % 2 ** (8 * len(v)) if str(t).startswith("uint") else value


def order_values(column):
    """Values that compare like the format wants it."""
    t = column.type
    if t == pa.string():
        return [None if v is None else v.encode() for v in column.to_pylist()]
    if pa.types.is_decimal(t):
        return [None if v is None else int(v.scaleb(t.scale, decimal.Context(prec=60))) for v in column.to_pylist()]
    if pa.types.is_date(t):
        return column.cast(pa.int32()).to_pylist()
    if pa.types.is_time(t) or pa.types.is_timestamp(t):
        return column.cast(pa.int64()).to_pylist()
    return column.to_pylist()


def check_bounds(t, values, low, high, exact):
    real = [v for v in values if v is not None and v == v]
    if not real:
        assert not low and not high, (low, high)
        return
    low, high = decode(t, low), decode(t, high)
    assert low <= min(real) and high >= max(real), (low, high, min(real), max(real))
    if exact:
        assert low == min(real) and high == max(real), (low, high, min(real), max(real))
    elif t in (pa.string(), pa.binary()):
        assert len(low) <= 64 and min(real).startswith(low), (low, min(real))


def check_index(data, table, exact_text=False):
    """Compares all bounds and counts with the values. Returns the pages seen."""
    meta, pages, row = footer(data), 0, 0
    for group in meta.get(4, []):
        rows = group[3]
        for chunk in group[1]:
            path = [p.decode() for p in chunk[3][3]]
            t = table.schema.field(path[0]).type
            offsets = Thrift(data[chunk[4] : chunk[4] + chunk[5]]).struct()[1]
            starts = [p[3] for p in offsets] + [rows]
            assert starts[0] == 0 and starts == sorted(set(starts)), starts
            for p in offsets:
                header = Thrift(data[p[1] :])
                fields = header.struct()
                assert header.at + fields[3] == p[2] and fields[1] in (0, 3), (header.at, fields, p)
            pages += len(offsets)
            if len(path) > 1:
                continue
            values = order_values(table.column(path[0]).slice(row, rows).combine_chunks())
            stats = chunk[3][12]
            assert stats[3] == sum(v is None for v in values)
            is_text = t in (pa.string(), pa.binary())
            if stats.get(5) is not None or any(v is not None and v == v for v in values):
                check_bounds(t, values, stats.get(6), stats.get(5), not is_text or (stats.get(7) and stats.get(8)))
            if 6 not in chunk:
                assert pa.types.is_floating(t), path
                continue
            index = Thrift(data[chunk[6] : chunk[6] + chunk[7]]).struct()
            for i in range(len(offsets)):
                part = values[starts[i] : starts[i + 1]]
                assert index[1][i] == all(v is None for v in part)
                assert index[5][i] == sum(v is None for v in part)
                check_bounds(t, part, index[2][i], index[3][i], not is_text)
        row += rows
    return pages


def check_parser():
    """The index check must pass on pyarrow's own files, and notice errors."""
    n = 5000
    table = pa.table({"a": pa.array([None if i % 7 == 0 else i * 37 % 1001 - 500 for i in range(n)], pa.int32()), "b": [f"word {i % 90}" for i in range(n)], "c": [i / 8 for i in range(n)]})
    file = io.BytesIO()
    pq.write_table(table, file, write_page_index=True, data_page_size=2000, write_batch_size=100, use_dictionary=False)
    assert check_index(file.getvalue(), table) > 10
    wrong = table.set_column(0, "a", pc.add(table.column(0), 1))
    for data in (file.getvalue(), write(table.to_batches(), page_rows=500)):
        try:
            check_index(data, wrong)
        except AssertionError:
            continue
        raise AssertionError("wrong bounds were not noticed")


def check_blooms():
    n = 60_000
    rng = random.Random(3)
    ids = [rng.getrandbits(62) for _ in range(n)]
    table = pa.table({"id": ids, "name": [f"name {i}" for i in ids], "few": [i % 50 for i in range(n)], "day": pa.array([i % 9000 for i in range(n)], pa.int32()).cast(pa.date32())})
    with tempfile.NamedTemporaryFile(suffix=".parquet") as file, duckdb.connect() as db:
        file.write(write(table.to_batches(), blooms=[0, 1, 2], dictionary_bytes=1000, group_rows=n))
        file.flush()

        def excluded(column, values):
            return sum(all(r[0] for r in db.sql(f"select bloom_filter_excludes from parquet_bloom_probe('{file.name}', '{column}', {v!r})").fetchall()) for v in values)

        some = rng.sample(ids, 150)
        assert excluded("id", some) == 0 and excluded("name", [f"name {i}" for i in some]) == 0 and excluded("few", range(50)) == 0
        others = [rng.getrandbits(61) | 1 << 62 for _ in range(300)]
        rates = [1 - excluded("id", others) / 300, 1 - excluded("name", [f"name {i}" for i in others]) / 300]
        assert max(rates) < 0.04, rates
        try:
            assert excluded("day", ["2001-01-01"]) == 0
        except duckdb.Error:
            pass  # no filter was asked for
    return rates


def check_intervals():
    kind = pa.month_day_nano_interval()
    good = pa.table({"i": pa.array([(1, 2, 3_000_000), None, (0, 0, 0), (2**31 - 1, 5, 86_400_000_000_000)], kind)})
    with tempfile.NamedTemporaryFile(suffix=".parquet") as file, duckdb.connect() as db:
        file.write(write(good.to_batches()))
        file.flush()
        rows = db.sql(f"select datepart('year', i) * 12 + datepart('month', i), datepart('day', i), epoch_ms(to_microseconds(datepart('microsecond', i) + 60000000 * (datepart('minute', i) + 60 * datepart('hour', i)))) from '{file.name}'").fetchall()
    assert rows == [(1, 2, 3), (None, None, None), (0, 0, 0), (2**31 - 1, 5, 86_400_000)], rows
    for bad in [(-1, 0, 0), (0, -1, 0), (0, 0, -1_000_000), (0, 0, 1000)]:
        try:
            write(pa.table({"i": pa.array([bad], kind)}).to_batches())
        except Refused as error:
            assert str(error) == "UnsupportedInterval"
        else:
            raise AssertionError(bad)


def tpch(job):
    database, name, codec = job
    with duckdb.connect(database, read_only=True, config={"threads": 2}) as db:
        db.sql("set enable_progress_bar = false")
        table = db.sql(f"from {name}").to_arrow_table()
        start = time.perf_counter()
        data = write(table.to_batches(max_chunksize=1 << 17), codec=codec)
        seconds = time.perf_counter() - start
        theirs = io.BytesIO()
        start = time.perf_counter()
        pq.write_table(table, theirs, compression=codec)
        their_seconds = time.perf_counter() - start
        assert pq.read_table(io.BytesIO(data)).cast(table.schema).equals(table), (name, codec)
        path = Path(database).with_name(f"{name}-{codec}.parquet")
        path.write_bytes(data)
        # Rows in any order, by the sum of their hashes
        digest = "select count(*), sum(hash(t)) from {} t"
        assert db.sql(digest.format(name)).fetchall() == db.sql(digest.format(f"'{path}'")).fetchall(), (name, codec)
        ratio = len(data) / theirs.tell()
        line = (f"{name:9} {codec:6} {len(data):>11,} bytes, {ratio:5.3f} of pyarrow's, {seconds:5.1f} s against {their_seconds:4.1f} s")
        if ratio > 1.1:
            raise AssertionError(line)
    return [line]  # a plain string is a failure


def check_details():
    check_parser()
    print("bloom filters: false positives", check_blooms())
    check_intervals()


def check_random():
    with ProcessPoolExecutor() as pool:
        print(f"{sum(run_all(pool, random_round, range(1000)))} random files read back equal by pyarrow and DuckDB")


def check_sizes():
    with tempfile.TemporaryDirectory() as folder:
        database = f"{folder}/tpch.db"
        with duckdb.connect(database) as db:
            db.sql("set enable_progress_bar = false; install tpch; load tpch; call dbgen(sf = 1)")
            names = [row[0] for row in db.sql("select table_name from duckdb_tables() order by estimated_size desc").fetchall()]
        with ProcessPoolExecutor(3) as pool:
            jobs = [(database, name, codec) for name in names for codec in ("snappy", "zstd")]
            for [line] in run_all(pool, tpch, jobs, 1):
                print(line)


def main():
    for name in sys.argv[1:] or ["details", "random", "sizes"]:
        globals()[f"check_{name}"]()
    if interop.FAILURES:
        sys.exit(f"{len(interop.FAILURES)} failures")


if __name__ == "__main__":
    main()
