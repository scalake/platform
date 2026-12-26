"""Compares the CSV and JSON readers and writers with Python's own modules.

Files are JSONTestSuite and random ones, broken in random ways. For CSV the
expected rejects come from a second implementation of the rules, around the
csv module in strict mode.
"""

import csv
import ctypes
import decimal
import io
import json
import math
import random
import re
import subprocess
import sys
import tarfile
import urllib.request
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import pyarrow as pa

COMMIT = "1ef36fa01286573e846ac449e8683f8833c5b26a"
CORPUS = Path.home() / f".cache/scalake/JSONTestSuite-{COMMIT}"
PACKAGE = Path(__file__).parent.parent
suffix = "dylib" if sys.platform == "darwin" else "so"
lib = ctypes.CDLL(str(PACKAGE / f"zig-out/lib/libinterop.{suffix}"))
for name in ("open", "next", "write"):
    getattr(lib, name).restype = ctypes.c_char_p


class Options(ctypes.Structure):
    _fields_ = [("header", ctypes.c_bool), ("delimiter", ctypes.c_uint8), ("escape", ctypes.c_uint8), ("chunk", ctypes.c_size_t), ("max_rejects", ctypes.c_uint64)]


class Refused(Exception):
    pass


def exported(batch):
    schema, array = ctypes.create_string_buffer(72), ctypes.create_string_buffer(80)
    batch._export_to_c(ctypes.addressof(array), ctypes.addressof(schema))
    return schema, array


def read(data, is_csv, schema=None, header=True, delimiter=",", escape='"', chunk=1 << 20):
    """All rows as one table, and the rejects as tuples."""
    options = Options(header, ord(delimiter), ord(escape), chunk, 1 << 60)
    given = exported(pa.RecordBatch.from_pylist([], schema)) if schema else (None, None)
    handle = ctypes.c_void_p()
    if error := lib.open(data, ctypes.c_size_t(len(data)), is_csv, ctypes.byref(options), *given, ctypes.byref(handle)):
        raise Refused(error.decode())
    batches, rejects = [], []
    try:
        while True:
            s, a = ctypes.create_string_buffer(72), ctypes.create_string_buffer(80)
            text, size = ctypes.c_void_p(), ctypes.c_size_t()
            if error := lib.next(handle, s, a, ctypes.byref(text), ctypes.byref(size)):
                if error == b"end":
                    return batches, rejects
                raise Refused(error.decode())
            batches.append(pa.RecordBatch._import_from_c(ctypes.addressof(a), ctypes.addressof(s)))
            for line in ctypes.string_at(text, size.value).decode().splitlines():
                *numbers, reason = line.split()
                rejects.append((*map(int, numbers), reason))
    finally:
        lib.close(handle)


def rows_of(batches):
    return [list(row.values()) for b in batches for row in b.to_pylist()]


def write(batch, is_csv, delimiter=","):
    data, size = ctypes.c_void_p(), ctypes.c_size_t()
    if error := lib.write(*exported(batch), is_csv, ctypes.c_uint8(ord(delimiter)), ctypes.byref(data), ctypes.byref(size)):
        raise Refused(error.decode())
    try:
        return ctypes.string_at(data, size.value)
    finally:
        lib.free(data, size)


# CSV


def by_pattern(text, delimiter):
    """The first record and its length if a backslash escapes. The csv module
    is not strict then."""
    row, at = [], 0
    while True:
        if text.startswith('"', at):
            match = re.compile(r'"((?:[^"\\]|\\.)*)"', re.S).match(text, at)
            if not match:
                raise csv.Error("unexpected end")
            row.append(re.sub(r"\\(.)", r"\1", match[1], flags=re.S))
        else:
            match = re.compile(rf"[^{re.escape(delimiter)}\r\n]*").match(text, at)
            row.append(match[0] or None)
        at = match.end()
        end = re.compile(r"\r\n|\r|\n|\Z").match(text, at)
        if end:
            return ([] if row == [None] else row), end.end()
        if text[at] != delimiter:
            raise csv.Error("expected after")
        at += 1


def reference(data, columns, delimiter, backslash):
    """What should come out: rows, and (line, offset, length, reason)."""
    lines = re.findall(r"[^\r\n]*(?:\r\n|\r|\n)|[^\r\n]+\Z", data.decode("latin-1"))
    rows, rejects, at, offset = [], [], 0, 0
    dialect = dict(delimiter=delimiter, strict=True, quoting=csv.QUOTE_NOTNULL, lineterminator="\n")
    while at < len(lines):
        reason = None
        try:
            if backslash:
                row, size = by_pattern("".join(lines[at:]), delimiter)
                used = next(n for n in range(1, len(lines) + 1) if sum(map(len, lines[at : at + n])) >= size)
            else:
                reader = csv.reader(lines[at:], **dialect)
                row = next(reader)
                used = reader.line_num
        except csv.Error as error:
            reason = "unterminated_quote" if "unexpected end" in str(error) else "text_after_quote"
            assert reason == "unterminated_quote" or "expected after" in str(error), error
            used = 1
        length = sum(map(len, lines[at : at + used]))
        record = data[offset : offset + length]
        if not reason:
            if row == [] and columns == 1:
                row = [None]
            if row == []:
                at, offset = at + used, offset + length
                continue
            if len(row) != columns:
                reason = "too_few_fields" if len(row) < columns else "too_many_fields"
            else:
                try:
                    record.decode()
                except UnicodeDecodeError:
                    reason = "invalid_unicode"
        if reason:
            rejects.append((at + 1, offset, length, -1, reason))
        else:
            rows.append([None if v is None else v.encode("latin-1").decode() for v in row])
        at, offset = at + used, offset + length
    return rows, rejects


def csv_round(seed):
    rng = random.Random(seed)
    backslash = rng.random() < 0.3
    delimiter = rng.choice(",;\t|")
    columns = rng.choice([1, 2, 2, 3])
    pieces = [delimiter, delimiter, "\n", "\n", "\r\n", "\r", '"', '""', "a", "é", "word", " ", "1", "x" * 70, "\0", "\\"]
    escaped = ['"\\""', '"a\\\\"', '"\\n"', '"\\\n"'] if backslash else ['"a""b"', '"\n"', '"\r"', '"\r\n"', '""""']
    out = []
    for _ in range(rng.choice([3, 20, 150])):
        if rng.random() < 0.5:
            out.append(delimiter.join(rng.choice([*escaped, "", '""', "b", f'"{delimiter}"']) for _ in range(columns)) + "\n")
        else:
            out.append(rng.choice(pieces))
    data = "".join(out).encode()
    if rng.random() < 0.3:
        at = rng.randrange(len(data) + 1)
        data = data[:at] + b"\xff" + data[at:]
    schema = pa.schema([(f"c{i}", pa.string_view()) for i in range(columns)])
    batches, rejects = read(data, True, schema, header=False, delimiter=delimiter, escape="\\" if backslash else '"', chunk=rng.choice([1, 64, 1 << 20]))
    expected = reference(data, columns, delimiter, backslash)
    assert (rows_of(batches), rejects) == expected, (data, columns, backslash, rows_of(batches), rejects, expected)
    return len(rejects)


# JSON


class Bad(ValueError):
    pass


def unique(pairs):
    if len(dict(pairs)) != len(pairs):
        raise Bad("duplicate_key")
    return dict(pairs)


def no_constant(name):
    raise Bad("invalid_json")


def strict(data):
    """The value with numbers as text, or Bad."""
    try:
        text = data.decode()
    except UnicodeDecodeError:
        raise Bad("invalid_unicode")
    try:
        value = json.loads(text, object_pairs_hook=unique, parse_constant=no_constant, parse_int=lambda n: ("number", n), parse_float=lambda n: ("number", n))
    except Bad:
        raise
    except (ValueError, RecursionError):
        raise Bad("invalid_json")
    try:
        repr_all(value).encode()
    except UnicodeEncodeError:
        raise Bad("invalid_unicode")
    return value


def repr_all(value):
    if isinstance(value, dict):
        return "".join(k + repr_all(v) for k, v in value.items())
    if isinstance(value, (list, tuple)):
        return "".join(map(repr_all, value))
    return value if isinstance(value, str) else ""


def check_suite():
    if not CORPUS.exists():
        url = f"https://codeload.github.com/nst/JSONTestSuite/tar.gz/{COMMIT}"
        with urllib.request.urlopen(url, timeout=60) as response:
            archive = tarfile.open(fileobj=io.BytesIO(response.read()))
        CORPUS.parent.mkdir(parents=True, exist_ok=True)
        partial = CORPUS.with_suffix(".partial")
        archive.extractall(partial, [m for m in archive if "/test_parsing/" in m.name], filter="data")
        next(partial.iterdir()).rename(CORPUS)
        partial.rmdir()
    counts = {"y": 0, "n": 0, "i": 0}
    schema = pa.schema([("v", pa.string_view())])
    # The same key twice is allowed by the suite, but which value counts is not
    # defined. We refuse it.
    refused = {"y_object_duplicated_key.json", "y_object_duplicated_key_and_value.json"}
    files = sorted((CORPUS / "test_parsing").glob("*.json"))
    assert len(files) > 300, len(files)
    for path in files:
        # On one line. A return is space outside of strings and wrong inside,
        # like the end of line it stands for.
        content = path.read_bytes().replace(b"\n", b"\r")
        batches, rejects = read(b'{"v": ' + content + b"}\n" + b'{"v": "after"}\n', False, schema)
        rows = [row[0] for row in rows_of(batches)]
        assert rows[-1] == "after" and len(rows) + len(rejects) == 2, (path.name, rows, rejects)
        kind = path.name[0]
        counts[kind] += 1
        if kind == "y" and path.name not in refused:
            assert not rejects, (path.name, rejects)
            value = json.loads(content)
            got = rows[0]
            assert (got if isinstance(value, str) or got is None else json.loads(got)) == value, (path.name, got)
        elif kind != "i":
            assert rejects, (path.name, rows)
    print(f"JSONTestSuite: {counts['y'] - len(refused)} read, {counts['n']} refused, {counts['i']} of either kind")


def random_json(rng, depth=0):
    kind = rng.randrange(8 if depth < 3 else 6)
    if kind == 0:
        return rng.choice([None, True, False])
    if kind == 1:
        return rng.randint(-(10 ** rng.randrange(1, 25)), 10**9)
    if kind == 2:
        return rng.uniform(-1, 1) * 10 ** rng.randrange(-300, 300)
    if kind < 6:
        return "".join(rng.choice(["a", "é", "😀", '"', "\\", "\n", "\x01", " ", "/", "long" * 5]) for _ in range(rng.randrange(6)))
    if kind == 6:
        return [random_json(rng, depth + 1) for _ in range(rng.randrange(4))]
    return {f"k{i}" if rng.random() < 0.8 else f"é\n{i}": random_json(rng, depth + 1) for i in range(rng.randrange(16 if depth == 1 else 4))}


def json_round(seed):
    """Every line on its own: the same value as in Python, or refused by both."""
    rng = random.Random(seed)
    lines = []
    for _ in range(rng.choice([1, 30])):
        space = rng.choice(["", " ", "\t"])
        line = json.dumps({"v": random_json(rng)}, ensure_ascii=rng.random() < 0.5, separators=("," + space, space + ":")).encode()
        for _ in range(rng.choice([0, 0, 1, 2])):
            at = rng.randrange(len(line))
            junk = rng.choice([b"", b'"', b"\\", b"{", b"}", b"[", b"]", b",", b":", b"0", b"-", b".", b"e", b"\xff", b"\\ud800", b"u", b"NaN", b" ", b"\r", b"\x1f"])
            line = line[:at] + junk + line[at + rng.randrange(2) :]
        lines.append(line)
    data = b"\n".join(lines) + rng.choice([b"", b"\n"])
    schema = pa.schema([("v", pa.string_view())])
    batches, rejects = read(data, False, schema, chunk=rng.choice([1, 50, 1 << 20]))
    rows, bad = iter([r[0] for r in rows_of(batches)]), {r[0]: r for r in rejects}
    offset = 0
    for number, line in enumerate(lines, 1):
        length = len(line) + (offset + len(line) < len(data))
        try:
            value = strict(line)
            fault = None if isinstance(value, dict) else "not_an_object"
            if not fault and set(value) - {"v"}:
                fault = "unknown_key"
        except Bad as error:
            fault = str(error)
        if fault:
            got = bad.pop(number, None)
            assert got, (line, fault)
            assert got[1:3] == (offset, length), (got, offset, length)
            # Of two faults in one line, either may be found first
            if got[4] != fault:
                assert {got[4], fault} <= {"invalid_json", "duplicate_key", "invalid_unicode"} and fault != "duplicate_key", (line, got, fault)
        else:
            got = next(rows)
            value = value.get("v")
            if got is None or isinstance(value, str):
                assert got == value, (line, got)
            else:
                assert strict(got.encode()) == value, (line, got)
        offset += length
    assert not bad and next(rows, None) is None, bad
    return len(rejects)


# Writers

SCALARS = [pa.bool_(), pa.int8(), pa.int16(), pa.int32(), pa.int64(), pa.uint8(), pa.uint16(), pa.uint32(), pa.uint64(), pa.float32(), pa.float64(), pa.string_view(), pa.binary_view(), pa.decimal128(9, 2), pa.decimal128(38, 10), pa.date32(), pa.time64("us"), pa.timestamp("us"), pa.timestamp("us", "UTC"), pa.month_day_nano_interval()]


def random_type(rng, depth):
    kind = rng.randrange(8) if depth else 9
    if kind == 0:
        return pa.list_(random_type(rng, depth - 1))
    if kind == 1:
        return pa.struct([(n, random_type(rng, depth - 1)) for n in ("a", 'q"é', "c")[: rng.randint(1, 3)]])
    if kind == 2:
        return pa.map_(rng.choice([pa.string_view(), pa.int32(), pa.date32()]), random_type(rng, depth - 1))
    return rng.choice(SCALARS)


def random_value(rng, t, nullable=True):
    if nullable and rng.random() < 0.2:
        return None
    if pa.types.is_map(t):
        keys = {random_value(rng, t.key_type, False) for _ in range(rng.randrange(3))}
        return [(k, random_value(rng, t.item_type)) for k in keys]
    if pa.types.is_list(t):
        return [random_value(rng, t.value_type) for _ in range(rng.randrange(4))]
    if pa.types.is_struct(t):
        return {f.name: random_value(rng, f.type) for f in t}
    if t == pa.bool_():
        return rng.random() < 0.5
    if pa.types.is_integer(t):
        signed = str(t).startswith("i")
        low, high = (-(2 ** (t.bit_width - 1)), 2 ** (t.bit_width - 1) - 1) if signed else (0, 2**t.bit_width - 1)
        return rng.choice([low, high, 0, rng.randint(low, high)])
    if t == pa.float32():
        return pa.scalar(rng.choice([0.0, -0.0, math.inf, 0.1, rng.uniform(-1e30, 1e30)]), t).as_py()
    if t == pa.float64():
        return rng.choice([0.0, -0.0, math.inf, -math.inf, 0.1, 5e-324, rng.uniform(-1, 1) * 10 ** rng.randrange(-300, 300)])
    if pa.types.is_decimal(t):
        return decimal.Decimal(rng.randint(-(10**t.precision) + 1, 10**t.precision - 1)).scaleb(-t.scale, decimal.Context(prec=60))
    if t == pa.string_view():
        return "".join(rng.choice(["a", "é", "😀", '"', "\\", "\n", "\r", ",", ";", "\x01", " ", "null", "1"]) for _ in range(rng.randrange(6)))
    if t == pa.binary_view():
        return rng.randbytes(rng.randrange(20))
    if pa.types.is_date(t):
        return pa.scalar(rng.randint(-700_000, 2_900_000), pa.int32()).cast(t).as_py()
    if pa.types.is_time(t):
        return pa.scalar(rng.randrange(86_400_000_000), pa.int64()).cast(t).as_py()
    if pa.types.is_timestamp(t):
        return pa.scalar(rng.randint(-60_000_000_000, 250_000_000_000) * 1_000_000 + rng.choice([0, 1, 500_000]), pa.int64()).cast(t).as_py()
    return pa.MonthDayNano([rng.randint(-99, 99), rng.randint(-99, 99), rng.randint(-(10**12), 10**12) * 1000])


def writer_round(seed):
    rng = random.Random(seed)
    nested = rng.random() < 0.6
    types = [random_type(rng, 2 if nested else 0) for _ in range(rng.randint(1, 5))]
    names = rng.sample(["a", "b,", 'c"', "é", "", " e", "f\n"], len(types))
    rows = rng.choice([0, 1, 40])
    batch = pa.record_batch([pa.array([random_value(rng, t) for _ in range(rows)], t) for t in types], names=names)

    data = write(batch, False)
    lines = data.split(b"\n")
    assert lines.pop() == b"" and len(lines) == rows
    for line, row in zip(lines, batch.to_pylist()):
        value = strict(line)
        assert list(value) == names
        for name, t in zip(names, types):
            if t in (pa.bool_(), pa.string_view()) or row[name] is None:
                assert value[name] == row[name], (line, row)
            elif pa.types.is_integer(t) or pa.types.is_decimal(t):
                assert decimal.Decimal(value[name][1]) == row[name], (line, row)
    if rows:
        back, rejects = read(data, False, batch.schema, chunk=rng.choice([100, 1 << 20]))
        assert not rejects and pa.Table.from_batches(back).equals(pa.Table.from_batches([batch])), (data, rejects, back, batch)

    delimiter = rng.choice(",;\t")
    data = write(batch, True, delimiter)
    table = list(csv.reader(io.StringIO(data.decode(), newline=""), delimiter=delimiter, strict=True, quoting=csv.QUOTE_NOTNULL))
    if len(types) > 1:
        assert len(table) == rows + 1 and table[0] == names, (data, names)
        for got, row in zip(table[1:], batch.to_pylist()):
            for cell, name, t in zip(got, names, types):
                assert (cell is None) == (row[name] is None), (data, row)
                if t == pa.string_view():
                    assert cell == row[name], (data, row)
                elif cell and pa.types.is_nested(t):
                    strict(cell.encode())
    if not any(map(pa.types.is_nested, types)):
        back, rejects = read(data, True, batch.schema, delimiter=delimiter)
        assert not rejects and pa.Table.from_batches(back, batch.schema).equals(pa.Table.from_batches([batch])), (data, rejects, back, batch)
    return 0


def attempt(job):
    name, seeds = job
    total = 0
    for seed in seeds:
        try:
            total += globals()[name](seed)
        except Exception as error:
            return f"{name} {seed}: {type(error).__name__} {str(error)[:1500]}"
    return total


def main():
    fuzzing = subprocess.Popen([PACKAGE / "zig-out/bin/fuzz", "10"])
    check_suite()
    failed = False
    with ProcessPoolExecutor() as pool:
        for name, count in (("csv_round", 20_000), ("json_round", 8_000), ("writer_round", 3_000)):
            results = list(pool.map(attempt, [(name, range(i, i + 100)) for i in range(0, count, 100)]))
            failures = [r for r in results if isinstance(r, str)]
            print(*failures[:5], sep="\n", end="\n" if failures else "")
            failed = failed or bool(failures)
            print(f"{name}: {count} files, {sum(r for r in results if isinstance(r, int))} bad rows, {len(failures)} failures")
    sys.exit(bool(fuzzing.wait()) or failed)


if __name__ == "__main__":
    main()
