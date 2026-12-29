"""Reads the files of apache/parquet-testing and compares with pyarrow."""

import ctypes
import datetime
import decimal
import io
import random
import struct
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import pyarrow as pa
import pyarrow.parquet as pq

COMMIT = "dd09f3582a7aa86ad6cc6d8445972c845b7b9698"
CORPUS = Path.home() / ".cache/scalake" / f"parquet-testing-{COMMIT}"
HERE = Path(__file__).parent
OUT = HERE.parent / "zig-out"

suffix = "dylib" if sys.platform == "darwin" else "so"
lib = ctypes.CDLL(str(OUT / f"lib/libinterop.{suffix}"))
for name in ("open", "next"):
    getattr(lib, name).restype = ctypes.c_char_p
lib.open.argtypes = [ctypes.c_char_p, ctypes.c_size_t, ctypes.c_int64, ctypes.c_size_t, ctypes.POINTER(ctypes.c_void_p)]
lib.next.argtypes = [ctypes.c_void_p] * 3
lib.close.argtypes = [ctypes.c_void_p]
lib.column_count.argtypes = [ctypes.c_void_p]
lib.column_count.restype = ctypes.c_size_t


class Refused(Exception):
    pass


def ours(data, column=-1, max_rows=1000):
    """The batches of all row groups, or of one column."""
    handle = ctypes.c_void_p()
    if error := lib.open(data, len(data), column, max_rows, ctypes.byref(handle)):
        raise Refused(error.decode())
    try:
        batches = []
        while True:
            schema, array = ctypes.create_string_buffer(72), ctypes.create_string_buffer(80)
            error = lib.next(handle, schema, array)
            if error == b"end":
                return batches
            if error:
                raise Refused(error.decode())
            batch = pa.RecordBatch._import_from_c(ctypes.addressof(array), ctypes.addressof(schema))
            batch.validate(full=True)
            assert batch.num_rows <= max_rows
            batches.append(batch)
    finally:
        lib.close(handle)


def column_count(data):
    handle = ctypes.c_void_p()
    if error := lib.open(data, len(data), -1, 1, ctypes.byref(handle)):
        raise Refused(error.decode())
    try:
        return lib.column_count(handle)
    finally:
        lib.close(handle)


def describe(t):
    """A type as Scalake should read it."""

    def field(f, name=""):
        return f"{name}{describe(f.type)}{'' if f.nullable else '!'}"

    if isinstance(t, pa.BaseExtensionType):
        return describe(t.storage_type)
    if pa.types.is_map(t):
        return f"map<{describe(t.key_type)}, {field(t.item_field)}>"
    if pa.types.is_list(t) or pa.types.is_large_list(t) or pa.types.is_fixed_size_list(t):
        return f"list<{field(t.value_field)}>"
    if pa.types.is_struct(t):
        return f"struct<{', '.join(field(f, f.name + ' ') for f in t)}>"
    if pa.types.is_fixed_size_binary(t) or t in (pa.binary_view(), pa.large_binary()):
        return "binary"
    if t in (pa.string_view(), pa.large_string()):
        return "string"
    if pa.types.is_timestamp(t):
        return "timestamp_tz" if t.tz else "timestamp"
    if pa.types.is_time(t):
        return "time"
    if t == pa.float16():
        return "float"
    if pa.types.is_dictionary(t):
        return describe(t.value_type)
    if pa.types.is_decimal256(t):
        return describe(pa.decimal128(t.precision, t.scale))
    if t == pa.null():
        return "int32"
    return str(t)


def plain(values):
    """Python values without what differs only in the unit."""
    return [comparable(v) for v in simple(values).to_pylist()]


def simple(values):
    """Timestamps as numbers, on any level: Python has no dates after 9999."""
    if isinstance(values, pa.ChunkedArray):
        return pa.chunked_array([simple(c) for c in values.chunks], numbers(values.type)) if values.num_chunks else values
    if isinstance(values, pa.ExtensionArray):
        return simple(values.storage)
    return values.cast(micros(values.type)).cast(numbers(values.type))


def micros(t):
    return loosen(t, lambda t: pa.timestamp("us", t.tz) if pa.types.is_timestamp(t) else t)


def numbers(t):
    return loosen(t, lambda t: pa.int64() if pa.types.is_timestamp(t) else t)


def rebuild(t, change):
    if isinstance(t, pa.BaseExtensionType):
        return rebuild(t.storage_type, change)
    if pa.types.is_map(t):
        return pa.map_(rebuild(t.key_type, change), t.item_field.with_type(rebuild(t.item_type, change)))
    if pa.types.is_list(t) or pa.types.is_fixed_size_list(t):
        return pa.list_(t.value_field.with_type(rebuild(t.value_type, change)))
    if pa.types.is_struct(t):
        return pa.struct([f.with_type(rebuild(f.type, change)) for f in t])
    return change(t.value_type if pa.types.is_dictionary(t) else t)


def loosen(t, change):
    """Like rebuild, with nulls allowed everywhere: Arrow refuses to cast a
    required field with nulls, even those below a null struct."""
    t = rebuild(t, change)
    if pa.types.is_map(t):
        return pa.map_(loosen(t.key_type, change), loosen(t.item_type, change))
    if pa.types.is_list(t):
        return pa.list_(loosen(t.value_type, change))
    if pa.types.is_struct(t):
        return pa.struct([pa.field(f.name, loosen(f.type, change)) for f in t])
    return t


def comparable(v):
    if isinstance(v, float):
        # By bits, so that zeros have a sign. A NaN is a NaN.
        return "nan" if v != v else struct.pack("<d", v)
    if isinstance(v, (list, tuple)):
        return [comparable(x) for x in v]
    if isinstance(v, dict):
        return {k: comparable(x) for k, x in v.items()}
    return v


def compare(batches, theirs, field):
    assert batches or len(theirs) == 0, "no rows"
    if not batches:
        return
    ours_field = batches[0].schema.field(0)
    assert ours_field.name == field.name, ours_field.name
    kinds = [describe(f.type) + ("" if f.nullable else "!") for f in (ours_field, field)]
    assert kinds[0] == kinds[1], kinds
    compare_values(plain(pa.chunked_array([b.column(0) for b in batches])), plain(theirs))


def compare_values(a, b):
    assert len(a) == len(b), (len(a), len(b))
    if repr(a) != repr(b):
        i = next(i for i in range(len(a)) if repr(a[i]) != repr(b[i]))
        raise AssertionError((i, a[i], b[i]))


# Every refusal is listed here, by column or for the whole file. A file that is
# not listed must be equal to what pyarrow reads.
BAD = {
    # Column 18 has 2 rows, the others 5, which pyarrow only sees when it reads all.
    # Column 23 has nanoseconds. What else is wrong with these, pyarrow refuses too
    "bad_data/ARROW-GH-41317.parquet": {18: "Corrupt", 23: "InexactTimestamp"},
    "bad_data/ARROW-GH-41321.parquet": {23: "InexactTimestamp"},
    "data/datapage_v1-corrupt-checksum.parquet": {0: "ChecksumMismatch", 1: "ChecksumMismatch"},
    "data/rle-dict-uncompressed-corrupt-checksum.parquet": {0: "ChecksumMismatch", 1: "ChecksumMismatch"},
    "data/alp_extended.zstd.parquet": dict.fromkeys(range(2, 8), "UnsupportedEncoding"),
    "data/large_string_map.brotli.parquet": {0: "UnsupportedCodec"},
    # Finer than a microsecond, on purpose
    "data/int96_timestamp_order.parquet": {0: "InexactTimestamp"},
    "data/encrypt_columns_plaintext_footer.parquet.encrypted": {3: "InexactTimestamp", 4: "Encrypted", 5: "Encrypted"},
    "data/encrypt_columns_plaintext_footer_ctr.parquet.encrypted": {3: "InexactTimestamp", 4: "Encrypted", 5: "Encrypted"},
    "data/aes256/encrypt_columns_plaintext_footer.parquet.encrypted": dict.fromkeys(range(8), "Encrypted"),
}


def documented():
    """What the notes of the corpus say, where pyarrow refuses or is wrong."""
    hello, png = b"hello", bytes.fromhex("89504e470d0a1a0a")
    sha = "SHA-256:2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"

    def ref(**fields):
        return dict.fromkeys(["uri", "offset", "size", "content_type", "checksum", "inline"]) | fields

    references = [
        ref(inline=png, content_type="image/png"),
        ref(inline=b"", content_type="text/plain"),
        ref(uri="s3://bucket/images/cat.jpg", content_type="image/jpeg"),
        ref(uri="https://example.com/archive.tar", size=1024),
        ref(uri="s3://bucket/archive.tar", offset=4096, size=51200, content_type="image/png"),
        ref(uri="s3://bucket/archive.tar", offset=0, size=0),
        ref(uri="s3://bucket/greeting.txt", offset=0, size=5, content_type="text/plain", checksum=sha, inline=hello),
        ref(uri="images/cat.jpg", content_type="image/jpeg"),
        *(ref(checksum=c, inline=hello) for c in ["MD5:5d41402abc4b2a76b9719d911017c592", "CRC32:3610a686", "CRC32C:9a71bb4c", sha]),
        ref(uri="s3://bucket/images/cat.jpg", checksum='ETAG:"9b2cf535f27731c974343645a3985328"'),
        None,
        ref(checksum="UNKNOWN:0123456789abcdef", inline=hello),
    ]
    shapes = {
        "id": [0, 1, 2],
        "inline_file": [{"inline": png, "content_type": "image/png"}, None, {"inline": b"", "content_type": None}],
        "external_file": [
            {"uri": "s3://bucket/images/cat.jpg", "content_type": "image/jpeg", "checksum": 'ETAG:"9b2cf535f27731c974343645a3985328"'},
            None,
            {"uri": "images/cat.jpg", "content_type": None, "checksum": None},
        ],
        "reordered_file": [{"size": 1024, "inline": None, "uri": "s3://bucket/archive.tar"}, None, {"size": None, "inline": png, "uri": None}],
        "required_file": [ref(inline=hello), ref(uri="s3://bucket/images/cat.jpg"), ref(uri="s3://bucket/archive.tar", offset=4096, size=51200)],
        "attachments": [[ref(inline=hello, content_type="text/plain"), None, ref(uri="s3://bucket/report.pdf", content_type="application/pdf")], [], None],
        "renditions": [[("thumbnail", ref(uri="s3://bucket/archive.tar", offset=0, size=100)), ("original", None)], [], None],
    }
    rows = range(6)
    D = decimal.Decimal
    vectors = {
        "vector_float": [[i + 0.5, -0.0, 2.0**-149, -0.25, 100.0] for i in rows],
        "vector_double": [[i + 0.25, -0.0, 2.0**-1074] for i in rows],
        "vector_flba": [[-0.0, 2.0**-24]] * 6,
        "vector_i64": [[9, 10]] * 6,
        "vector_i32": [[i] for i in rows],
        "vector_short": [[-7]] * 6,
        "vector_unsigned_long": [[2**64 - 1]] * 6,
        "vector_int_decimal": [[D("1.25")]] * 6,
        "vector_flba_decimal": [[D("317.44")]] * 6,
        "vector_decimal64": [[D("1234567890123456.78")]] * 6,
        "vector_boolean": [[True, False]] * 6,
        "vector_nested": [None if i in (1, 4) else {"vec": [7, 8]} for i in rows],
        "vector_nullable": [None if i < 2 else [7, 8] for i in rows],
        "vector_list": [[], [None], [[1, 2]], [[3, 4], [5, 6]], [None, [7, 8]], [[9, 10], None, [11, 12]]],
    }
    seconds = [0, 1, -1, 9223372036, 253402300799, -62135596800]
    # As written by the C++ tests of Arrow, which made these files
    plaintext = {
        "boolean_field": [i % 2 == 0 for i in range(50)],
        "int32_field": [datetime.time(microsecond=i * 1000) for i in range(50)],
        "int64_field": [[i * 10**12, (i + 1) * 10**12] for i in range(0, 100, 2)],
        "ba_field": [b"parquet%d%d%d" % (i // 100, i // 10 % 10, i % 10) if i % 2 == 0 else None for i in range(50)],
        "flba_field": [bytes([i]) * 10 for i in range(50)],
    }
    return {
        "data/empty_data_pages_v1.parquet": {"int64": [1, 2, 3]},
        "data/empty_data_pages_v2.parquet": {"int64": [1, 2, 3]},
        "data/file_reference.parquet": {"id": list(range(15)), "file": references},
        "data/file_reference_shapes.parquet": shapes,
        "data/finite_vector_v1.parquet": vectors,
        "data/finite_vector_v2.parquet": vectors,
        "data/flba12_timestamp.parquet": dict.fromkeys(["timestamp_millis", "timestamp_micros", "timestamp_nanos"], [s * 10**6 for s in seconds]),
        "data/incorrect_map_schema.parquet": {"my_map": [[("parent", "another"), ("name", "report")]]},
        "data/int96_from_spark.parquet": {"a": [1704141296123456, 1704070800000000, 253402225200000000, 1735599600000000, None, 9089380393200000000]},
        "data/encrypt_columns_plaintext_footer.parquet.encrypted": plaintext,
        "data/encrypt_columns_plaintext_footer_ctr.parquet.encrypted": plaintext,
    }


def check(path):
    """Returns how many columns were equal and how many refused."""
    name = str(path.relative_to(CORPUS))
    data = path.read_bytes()
    if data[-4:] == b"PARE":
        try:
            column_count(data)
        except Refused as error:
            assert str(error) == "Encrypted", (name, error)
            return 0, 1
        raise AssertionError(name)
    known, refusals = documented().get(name), BAD.get(name, {})
    equal = refused = 0
    bad = name.startswith("bad_data/")

    def theirs(column):
        file = pq.ParquetFile(io.BytesIO(data), coerce_int96_timestamp_unit="us")
        field = file.schema_arrow.field(column)
        return file.read(columns=[field.name]).column(0), field

    for column in range(column_count(data)):
        try:
            batches = ours(data, column)
        except Refused as error:
            refused += 1
            if refusals.get(column) != str(error):
                assert bad, (name, column, str(error))
                try:
                    theirs(column)
                except Exception:
                    continue
                raise AssertionError((name, column, str(error), "but pyarrow reads it"))
            continue
        assert column not in refusals, (name, column, "was read")
        try:
            if known:
                title = batches[0].schema.field(0).name
                compare_values(plain(pa.chunked_array([b.column(0) for b in batches])), [comparable(v) for v in known[title]])
            else:
                compare(batches, *theirs(column))
            if len(data) < 100_000:
                small = ours(data, column, 7)
                compare_values(*(plain(pa.chunked_array([b.column(0) for b in part])) if part else [] for part in (small, batches)))
        except AssertionError as error:
            raise AssertionError((name, column, str(error)[:500]))
        equal += 1
    return equal, refused


def random_type(rng, depth=0):
    if depth < 3 and rng.random() < 0.35:
        kind = rng.randrange(3)
        if kind == 0:
            return pa.list_(pa.field("element", random_type(rng, depth + 1), rng.random() < 0.7))
        if kind == 1:
            return pa.struct([pa.field(f"f{i}", random_type(rng, depth + 1), rng.random() < 0.7) for i in range(rng.randint(1, 3))])
        return pa.map_(rng.choice([pa.string(), pa.int32()]), pa.field("value", random_type(rng, depth + 1), rng.random() < 0.7))
    return rng.choice([
        pa.bool_(), pa.int8(), pa.int16(), pa.int32(), pa.int64(), pa.uint8(), pa.uint16(), pa.uint32(), pa.uint64(),
        pa.float16(), pa.float32(), pa.float64(), pa.string(), pa.string(), pa.binary(), pa.binary(7), pa.date32(),
        pa.time32("ms"), pa.time64("us"), pa.timestamp("ms"), pa.timestamp("us"), pa.timestamp("us", "UTC"),
        pa.decimal128(7, 2), pa.decimal128(18, 0), pa.decimal128(38, 10),
    ])  # fmt: skip


def random_value(rng, t, nullable, few):
    if nullable and rng.random() < 0.2:
        return None
    if pa.types.is_list(t):
        return [random_value(rng, t.value_type, t.value_field.nullable, few) for _ in range(rng.choice([0, 1, 2, 5]))]
    if pa.types.is_struct(t):
        return {f.name: random_value(rng, f.type, f.nullable, few) for f in t}
    if pa.types.is_map(t):
        return [(random_value(rng, t.key_type, False, few), random_value(rng, t.item_type, t.item_field.nullable, few)) for _ in range(rng.choice([0, 1, 3]))]
    n = rng.randrange(20) if few else rng.getrandbits(rng.choice([4, 16, 60]))
    if t == pa.bool_():
        return n % 2 == 0
    if pa.types.is_integer(t):
        low = 0 if str(t).startswith("u") else -(2 ** (t.bit_width - 1))
        return low + (n * 0x9E3779B97F4A7C15) % 2**t.bit_width if rng.random() < 0.5 else n % 2 ** (t.bit_width - 1)
    if pa.types.is_floating(t):
        return rng.choice([n / 7, -0.0, float("inf"), float("nan"), float(n)]) if t != pa.float16() else float(n % 2000) / 4
    if t == pa.string():
        return rng.choice(["", "é", "a long string that all share, then "]) + str(n)
    if t == pa.binary():
        return n.to_bytes(8, "big")[rng.randrange(8) :]
    if t == pa.binary(7):
        return (n % 2**56).to_bytes(7, "big")
    if t == pa.date32():
        return datetime.date(1970, 1, 1) + datetime.timedelta(n % 80000 - 40000)
    if pa.types.is_time(t):
        return (datetime.datetime(1, 1, 1) + datetime.timedelta(milliseconds=n % 86_400_000)).time()
    if pa.types.is_timestamp(t):
        zone = datetime.timezone.utc if t.tz else None
        return datetime.datetime(1970, 1, 1, tzinfo=zone) + datetime.timedelta(milliseconds=n % 10**14 - 5 * 10**13)
    return decimal.Decimal((-1) ** n * (n % 10**t.precision)).scaleb(-t.scale)


ENCODINGS = {
    "int": ["PLAIN", "DELTA_BINARY_PACKED", "BYTE_STREAM_SPLIT"],
    "float": ["PLAIN", "BYTE_STREAM_SPLIT"],
    "bytes": ["PLAIN", "DELTA_LENGTH_BYTE_ARRAY", "DELTA_BYTE_ARRAY"],
    "fixed": ["PLAIN", "DELTA_BYTE_ARRAY", "BYTE_STREAM_SPLIT"],
    "bool": ["PLAIN", "RLE"],
}
PHYSICAL = {"INT32": "int", "INT64": "int", "FLOAT": "float", "DOUBLE": "float", "BYTE_ARRAY": "bytes", "FIXED_LEN_BYTE_ARRAY": "fixed", "BOOLEAN": "bool"}


def random_file(seed):
    """Writes a random table with pyarrow and reads it back."""
    rng = random.Random(seed)
    rows = rng.choice([0, 1, 9, 300, 3000])
    schema = pa.schema([pa.field(f"c{i}", random_type(rng), rng.random() < 0.7) for i in range(4)])
    few = [rng.random() < 0.5 for _ in schema]
    table = pa.table([pa.array([random_value(rng, f.type, f.nullable, few[i]) for _ in range(rows)], f.type) for i, f in enumerate(schema)], schema=schema)
    dictionary = rng.random() < 0.5
    options = dict(
        compression=rng.choice(["none", "snappy", "gzip", "zstd", "lz4"]),
        data_page_version=rng.choice(["1.0", "2.0"]),
        data_page_size=rng.choice([100, 5000, 1 << 20]),
        write_batch_size=rng.choice([10, 1024]),
        row_group_size=rng.choice([100, 1000, 10000]),
        write_page_checksum=rng.random() < 0.5,
        store_decimal_as_integer=rng.random() < 0.5,
        dictionary_pagesize_limit=rng.choice([200, 1 << 20]),
        use_dictionary=dictionary,
        store_schema=False,
        version="2.6",
    )
    if not dictionary:
        # The encodings go by leaf, whose types are only known from a file
        probe = io.BytesIO()
        pq.write_table(table.slice(0, 0), probe, store_schema=False, store_decimal_as_integer=options["store_decimal_as_integer"])
        leaves = pq.ParquetFile(probe).schema
        options["column_encoding"] = {leaves.column(i).path: rng.choice(ENCODINGS[PHYSICAL[leaves.column(i).physical_type]]) for i in range(len(leaves))}
    file = io.BytesIO()
    pq.write_table(table, file, **options)
    data = file.getvalue()
    max_rows = rng.choice([1, 13, 1000, 100_000]) if rows < 1000 else rng.choice([13, 1000, 100_000])
    try:
        for column, field in enumerate(schema):
            batches = ours(data, column, max_rows)
            if rows:
                compare(batches, table.column(column), field)
        assert sum(b.num_rows for b in ours(data, -1, max_rows)) == rows
    except (AssertionError, Refused) as error:
        raise AssertionError((seed, options, str(schema), str(error)[:500]))
    return 1


def fetch():
    if CORPUS.exists():
        return
    url = f"https://codeload.github.com/apache/parquet-testing/tar.gz/{COMMIT}"
    CORPUS.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=CORPUS.parent) as folder:
        with urllib.request.urlopen(url) as answer, tarfile.open(fileobj=answer, mode="r|gz") as archive:
            archive.extractall(folder, filter="data")
        (Path(folder) / f"parquet-testing-{COMMIT}").rename(CORPUS)


def attempt(job):
    """Failures are collected, to see all of them at once."""
    function, argument = job
    try:
        return function(argument)
    except Exception as error:
        return f"{getattr(argument, 'name', argument)}: {type(error).__name__} {str(error)[:900]}"


def run_all(pool, function, arguments, chunksize=4):
    results = list(pool.map(attempt, [(function, a) for a in arguments], chunksize=chunksize))
    failures = [r for r in results if isinstance(r, str)]
    for failure in failures[:40]:
        print("FAILED", failure)
    FAILURES.extend(failures)
    return [r for r in results if not isinstance(r, str)]


FAILURES = []


def main():
    fetch()
    files = sorted(p for p in CORPUS.rglob("*") if ".parquet" in p.name and p.suffix != ".json" and p.parent.name != "shredded_variant")
    shredded = sorted((CORPUS / "shredded_variant").glob("*.parquet"))
    with ProcessPoolExecutor() as pool:
        results = run_all(pool, check, files)
        print(f"{len(files)} files of parquet-testing: {sum(r[0] for r in results)} columns equal, {sum(r[1] for r in results)} refused by name")
        print(f"{sum(run_all(pool, check_variant, shredded))} files with a VARIANT refused")
        print(f"{sum(run_all(pool, random_file, range(1500)))} random files of pyarrow {pa.__version__} read back equal")
    if FAILURES:
        sys.exit(f"{len(FAILURES)} failures")
    sys.stdout.flush()
    # Small files change more where it matters
    small = [str(p) for p in files if p.stat().st_size < 50_000]
    subprocess.run([str(OUT / "bin/fuzz"), "10", *small], check=True)


def check_variant(path):
    data = path.read_bytes()
    refused = 0
    for column in range(column_count(data)):
        try:
            ours(data, column)
        except Refused as error:
            assert str(error) == "UnsupportedType", (path.name, column, str(error))
            refused = 1
    assert refused, path.name
    return refused


if __name__ == "__main__":
    main()
