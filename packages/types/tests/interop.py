"""Checks the recorded casts against DuckDB and the time zones against zoneinfo."""

import ctypes
import os
import random
import struct
import sys
from datetime import datetime, timedelta, timezone
from importlib import resources
from pathlib import Path

os.environ["PYTHONTZPATH"] = ""  # the pinned tzdata package, not the machine's
import zoneinfo

import make_zones
import record_casts

HERE = Path(__file__).parent
EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)
FROM, TO = -2208988800, 4102444800  # 1900 to 2100

suffix = "dylib" if sys.platform == "darwin" else "so"
lib = ctypes.CDLL(str(HERE.parent / "zig-out/lib" / f"libinterop.{suffix}"))
lib.zone_table.restype = ctypes.c_bool
lib.zone_table.argtypes = [ctypes.c_char_p, ctypes.c_size_t] + [ctypes.c_void_p, ctypes.c_size_t] + [ctypes.c_void_p] * 2


def transitions(data):
    """The instants of change in the 64-bit half of a TZif file."""

    def counts(at):
        return struct.unpack(">6I", data[at + 20 : at + 44])

    utc, std, leap, times, types, chars = counts(0)
    second = 44 + times * 5 + types * 6 + chars + leap * 8 + std + utc
    times = counts(second)[3]
    return struct.unpack(f">{times}q", data[second + 44 : second + 44 + 8 * times])


def check_zones(rng):
    names = sorted(zoneinfo.available_timezones() - {"localtime"})
    checked = 0
    for name in names:
        with resources.files("tzdata").joinpath("zoneinfo", *name.split("/")).open("rb") as f:
            changes = transitions(f.read())
        # Around every recorded change, both as an instant and as a local time
        points = {t + d for t in changes for d in (-90000, -7200, -3600, -1800, -1, 0, 1, 1800, 3600, 7200, 90000)}
        points.update(rng.randrange(FROM, TO) for _ in range(300))
        # Around the yearly changes the rule makes after the recorded ones
        year_2060 = 2840140800
        points.update(range(year_2060, year_2060 + 366 * 86400, 1800 * 7))
        points = [p for p in points if -62135596800 + 200000 < p < 253402300799 - 200000]
        n = len(points)
        seconds = (ctypes.c_int64 * n)(*points)
        offsets, utc = (ctypes.c_int32 * n)(), (ctypes.c_int64 * n)()
        encoded = name.encode()
        assert lib.zone_table(encoded, len(encoded), seconds, n, offsets, utc), name
        zone = zoneinfo.ZoneInfo(name)
        for i, p in enumerate(points):
            instant = EPOCH + timedelta(seconds=p)
            expected = instant.astimezone(zone).utcoffset().total_seconds()
            assert offsets[i] == expected, (name, instant, offsets[i], expected)
            local = instant.replace(tzinfo=zone)
            expected = p - local.utcoffset().total_seconds()
            assert utc[i] == expected, (name, "local", instant, utc[i], expected)
        checked += n
    return len(names), checked


assert make_zones.TARGET.read_bytes() == make_zones.build(), "run tests/make_zones.py"
assert record_casts.TARGET.read_text() == record_casts.record(), "run tests/record_casts.py"
print("casts.tsv is what DuckDB answers")
zones, points = check_zones(random.Random(20261225))
print(f"{zones} zones agree with zoneinfo at {points} instants and local times")
