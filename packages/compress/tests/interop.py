"""Compares every codec with the reference libraries that pyarrow carries."""

import ctypes
import random
import struct
import sys
import time
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import pyarrow as pa

HERE = Path(__file__).parent
suffix = "dylib" if sys.platform == "darwin" else "so"
lib = ctypes.CDLL(str(HERE.parent / "zig-out/lib" / f"libinterop.{suffix}"))
lib.run.restype = ctypes.c_int64
lib.run.argtypes = [ctypes.c_uint32, ctypes.c_bool, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_size_t]

# In the order of `Codec`
CODECS = ["snappy", "lz4_raw", "lz4", "gzip", "zstd"]
LEVELS = {"zstd": [-5, 1, 3, 7, 12, 19, 22], "gzip": [1, 6, 9], "lz4": [1, 9], "lz4_raw": [1, 9]}


def run(codec, encode, data, capacity):
    out = ctypes.create_string_buffer(max(capacity, 1))
    start = time.perf_counter()
    n = lib.run(CODECS.index(codec), encode, data, len(data), out, capacity)
    seconds = time.perf_counter() - start
    assert n >= 0, (codec, encode, len(data))
    return out.raw[:n], seconds


def texts():
    """Data as it is found in tables, 2 MiB each."""
    rng = random.Random(6)
    size = 2 << 20
    words = [bytes(rng.choices(b"etaoinshrdlucmfw", k=rng.randint(2, 9))) for _ in range(5000)]
    weights = [1 / (i + 1) for i in range(len(words))]
    source = b"".join(p.read_bytes() for p in sorted((HERE.parent.parent).glob("*/src/*.zig")))
    return {
        "source code": (source * (size // len(source) + 1))[:size] if len(source) > size else source,
        "words": b" ".join(rng.choices(words, weights, k=size // 6))[:size],
        "integers": b"".join(struct.pack("<q", 10**9 + i * 7 + rng.randrange(1000)) for i in range(size // 8)),
        "doubles": b"".join(struct.pack("<d", round(rng.gauss(50, 9), 2)) for _ in range(size // 8)),
        "log lines": b"".join(b"2026-12-26T%02d:%02d:%02d INFO user=%d path=/api/v1/%s status=%d\n" % (i // 3600 % 24, i // 60 % 60, i % 60, rng.randrange(9999), rng.choice(words[:50]), rng.choice([200, 200, 200, 404, 500])) for i in range(size // 70)),
    }


def edges():
    rng = random.Random(7)
    noise = rng.randbytes(300_000)
    for n in [0, 1, 2, 3, 5, 12, 13, 20, 63, 64, 255, 256, 1000, 1024, 16383, 16384, 65535, 65536, 65537, 131071, 131072, 131073, 300_000]:
        yield noise[:n]
        yield bytes(n)
        yield bytes(b % 3 for b in noise[:n])
        yield bytes(min(b, c) for b, c in zip(noise[:n], noise[n // 2 :] + noise))
        yield (noise[:97] * (n // 97 + 1))[:n]


def compare(name):
    checked = 0
    noise = random.Random(8).randbytes(9 << 20)
    # Further than the window that we write with, and that small readers have
    far = noise + noise[: 1 << 20]
    for data in [*edges(), *texts().values(), far]:
        ours, _ = run(name, True, data, len(data) * 2 + 1000)
        assert pa.decompress(ours, len(data), name, asbytes=True) == data, (name, len(data))
        for level in LEVELS.get(name, [None]):
            # The highest levels take long
            part = data[: 200_000] if level is not None and level > 9 and data is not far else data
            theirs = pa.Codec(name, level).compress(part, asbytes=True)
            assert run(name, False, theirs, len(part))[0] == part, (name, level, len(part))
            checked += 1
    return checked


def main():
    with ProcessPoolExecutor() as pool:
        checked = sum(pool.map(compare, CODECS))
    print(f"{checked} streams read, and ours read back, by the libraries in pyarrow {pa.__version__}")

    samples = texts()
    print(f"{'size of ours / theirs':22}" + "".join(f"{c:>18}" for c in CODECS))
    for title, data in samples.items():
        line = f"{title:22}"
        for name in CODECS:
            ours, packing = run(name, True, data, len(data) * 2)
            _, unpacking = run(name, False, ours, len(data))
            codec = pa.Codec(name, 1 if name == "zstd" else None)
            theirs = codec.compress(data, asbytes=True)
            ratio = len(ours) / len(theirs)
            line += f"{ratio:6.2f} {len(data) / packing / 1e6:5.0f}{len(data) / unpacking / 1e6:5.0f} "
            assert ratio < 1.1, (title, name, ratio)
        print(line)
    print("each with MB/s to compress and decompress")


if __name__ == "__main__":
    main()
