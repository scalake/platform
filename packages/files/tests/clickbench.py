"""The queries of ClickBench, and the first of the 100 parts of its table: a
million rows. Both are downloaded, as their license does not fit into this
repository."""

import hashlib
import os
import re
import time
import urllib.error
import urllib.request
from pathlib import Path

COMMIT = "444204f619616d7e8250989309268c80cc99a261"
FILES = {
    f"clickbench-{COMMIT[:12]}.sql": (
        f"https://raw.githubusercontent.com/ClickHouse/ClickBench/{COMMIT}/duckdb-parquet/queries.sql",
        "e84ea26e1ed13a1dc1e46e76ddc9e49ead67a0444cdd5ae92085daad269c5508",
    ),
    "clickbench-hits-0.parquet": (
        "https://datasets.clickhouse.com/hits_compatible/athena_partitioned/hits_0.parquet",
        "fa134fe101e68324e0de851146fda69624f5cbb707d387141d1c2a88a219a16d",
    ),
}
CACHE = Path.home() / ".cache/scalake"


def download(name):
    path = CACHE / name
    url, digest = FILES[name]
    if not path.exists():
        CACHE.mkdir(parents=True, exist_ok=True)
        # The site turns away what does not look like a program that people use
        request = urllib.request.Request(url, headers={"User-Agent": "curl/8"})
        for wait in (5, 20, 60, None):
            try:
                with urllib.request.urlopen(request) as response:
                    data = response.read()
                break
            except urllib.error.HTTPError as e:
                # The site is busy for a moment
                if e.code < 500 or wait is None:
                    raise
                time.sleep(wait)
        partial = path.with_name(f"{name}.{os.getpid()}")
        partial.write_bytes(data)
        partial.rename(path)
    found = hashlib.sha256(path.read_bytes()).hexdigest()
    assert found == digest, f"{path} is not the file that was expected: {found}"
    return path


def queries():
    """On the file, with the changes that ClickBench makes with a view and a macro"""
    text = download(next(iter(FILES))).read_text()
    table = f"read_parquet('{download('clickbench-hits-0.parquet')}', binary_as_string = true)"
    out = []
    for query in text.strip().split("\n"):
        query = re.sub(r"toDateTime\((\w+)\)", r"epoch_ms(\1 * 1000)", query.rstrip(";"))
        query = query.replace("EventDate", "make_date(EventDate)")
        out.append(re.sub(r"\bFROM hits\b", f"FROM {table}", query))
    return out
