"""Says whether one build runs queries faster than another.

Both run each query of TPC-H and ClickBench in pairs, one right after the other,
so that what else the machine does hits both. From how much the pairs scatter
follows the noise floor of a query: a smaller difference is not told from none.
"""

import argparse
import hashlib
import json
import math
import os
import platform
import random
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
sys.path.insert(0, str(HERE.parent / "files/tests"))
import clickbench  # noqa: E402
from tpch_files import TABLES, on_files  # noqa: E402

CACHE = Path.home() / ".cache/scalake"
SCALE = 0.1
# A run repeats short queries until it takes about so long
SHORTEST = 0.06
# No smaller difference counts, however sure it is
LEAST = {"query": 0.02, "suite": 0.01}
# How often chance alone may claim a difference
# Pairs of a query
LEAST_PAIRS, MOST = 6, 40
CHANCE = {"query": 0.01, "suite": 0.001}


def git(*args, **more):
    return subprocess.run(["git", "-C", str(REPO), *args], check=True, capture_output=True, **more).stdout


# In Query.next. All operators run inside of this call.
CALL = "const found = q.root.next() catch |err| return q.ctx.explain(err);"
PLANTED = """const linux = std.os.linux;
            var t0: linux.timespec = undefined;
            _ = linux.clock_gettime(.MONOTONIC, &t0);
            const found = q.root.next() catch |err| return q.ctx.explain(err);
            var t1: linux.timespec = undefined;
            _ = linux.clock_gettime(.MONOTONIC, &t1);
            const took = (t1.sec - t0.sec) * 1_000_000_000 + (t1.nsec - t0.nsec);
            var t2 = t1;
            while (((t2.sec - t1.sec) * 1_000_000_000 + (t2.nsec - t1.nsec)) * 1000 < took * PERMILLE) _ = linux.clock_gettime(.MONOTONIC, &t2);"""


def build(name, slower=0):
    """The program of a commit, or of the files as they are. Gives its path and what it is."""
    if name == "work":
        files = [f for f in git("ls-files", "-z", "--cached", "--others", "--exclude-standard", text=True).split("\0") if f and (REPO / f).is_file()]
        files = [f for f in files if f.startswith(("packages/", "apps/scalake/")) and not f.startswith("packages/bench/")]
        digest = hashlib.sha256()
        for f in sorted(files):
            digest.update(f.encode() + b"\0" + (REPO / f).read_bytes())
        label, commit = f"work-{digest.hexdigest()[:12]}", git("rev-parse", "HEAD", text=True).strip() + " with changes"
    else:
        commit = git("rev-parse", "--verify", f"{name}^{{commit}}", text=True).strip()
        label = commit[:12]
    if slower:
        label, commit = f"{label}-slower-{slower}", f"{commit}, {slower}% slower on purpose"
    program = CACHE / "builds" / label / "scalake"
    if not program.exists():
        print(f"builds {label}", flush=True)
        with tempfile.TemporaryDirectory() as folder:
            source = Path(folder)
            if name == "work":
                for f in files:
                    (source / f).parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(REPO / f, source / f)
            else:
                archive = git("archive", commit.split(",")[0], "packages", "apps/scalake", ".prototools")
                subprocess.run(["tar", "-x", "-C", folder], input=archive, check=True)
            if slower:
                operators = source / "packages/exec/src/operators.zig"
                text = operators.read_text()
                assert text.count(CALL) == 1
                operators.write_text(text.replace(CALL, PLANTED.replace("PERMILLE", str(slower * 10))))
            command = ["zig", "build", "-Doptimize=ReleaseSafe", f"-Dcpu={os.environ.get('ZIG_CPU', 'native')}"]
            subprocess.run(command, cwd=source / "apps/scalake", check=True)
            program.parent.mkdir(parents=True, exist_ok=True)
            partial = program.with_name(f"scalake.{os.getpid()}")
            shutil.copy2(source / "apps/scalake/zig-out/bin/scalake", partial)
            partial.rename(program)
    return program, commit


def tpch():
    import duckdb

    folder = CACHE / f"tpch-{SCALE}-duckdb-{duckdb.__version__}"
    db = duckdb.connect()
    db.sql("install tpch; load tpch")
    if not folder.exists():
        db.sql(f"call dbgen(sf = {SCALE})")
        partial = folder.with_name(f"{folder.name}.{os.getpid()}")
        partial.mkdir(parents=True)
        for table in TABLES:
            db.sql(f"copy {table} to '{partial / table}.parquet'")
        partial.rename(folder)
    return {f"tpch-{number:02}": on_files(text, folder).strip().rstrip(";") for number, text in db.sql("from tpch_queries()").fetchall()}


def fast_core():
    """Some processors have cores of different speed. Both programs run on one, a fast one."""
    if not hasattr(os, "sched_setaffinity"):
        return None

    def speed(core):
        path = Path(f"/sys/devices/system/cpu/cpu{core}/cpufreq/cpuinfo_max_freq")
        return int(path.read_text()) if path.exists() else 0

    # Not the first, which has more to do for the system
    return max(sorted(os.sched_getaffinity(0), reverse=True), key=speed)


def run(program, text, times, threads=1):
    """Seconds of one query, on the clock and on the processor, and its bytes of memory"""
    start = time.perf_counter()
    p = subprocess.Popen([program, "sql", ";".join([text] * times)], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, env={**os.environ, "SCALAKE_THREADS": str(threads)})
    message = p.stderr.read()
    _, status, usage = os.wait4(p.pid, 0)
    p.returncode = os.waitstatus_to_exitcode(status)
    seconds = time.perf_counter() - start
    assert p.returncode == 0, message.decode()
    return seconds / times, (usage.ru_utime + usage.ru_stime) / times, usage.ru_maxrss * 1024


def quantile(chance, freedom):
    """What Student's t passes on either side only with this chance"""
    # The tail is an integral over an angle that has no end at infinity
    scale = math.exp(math.lgamma((freedom + 1) / 2) - math.lgamma(freedom / 2)) / math.sqrt(math.pi)

    def tail(t):
        from_, steps = math.atan(t / math.sqrt(freedom)), 2000
        width = (math.pi / 2 - from_) / steps
        return 2 * scale * width * sum(math.cos(from_ + (i + 0.5) * width) ** (freedom - 1) for i in range(steps))

    low, high = 0.0, 1e4
    for _ in range(80):
        middle = (low + high) / 2
        low, high = (middle, high) if tail(middle) > chance else (low, middle)
    return high


def middle(ratios):
    """The mean without the fifth at either end, and its error. A spike moves neither."""
    n = len(ratios)
    cut = n // 5
    ordered = sorted(ratios)
    kept = ordered[cut : n - cut]
    # What was cut counts as the nearest that was not
    drawn_in = [kept[0]] * cut + kept + [kept[-1]] * cut
    return statistics.fmean(kept), statistics.stdev(drawn_in) * math.sqrt(n) / len(kept), len(kept) - 1


def verdict(change, floor):
    return {
        "change": math.expm1(change),
        "floor": math.expm1(floor),
        "verdict": "slower" if change > floor else "faster" if change < -floor else "no difference",
    }


def judge(times, repeats, suites, measure):
    """From the times of all pairs: for each query and suite the change, its noise floor and the verdict"""
    at = ["wall", "processor"].index(measure)
    middles = {name: middle([math.log(pair[1][at] / pair[0][at]) for pair in pairs]) for name, pairs in times.items()}
    queries = {}
    for name, (change, error, freedom) in middles.items():
        floor = max(math.log1p(LEAST["query"]), quantile(CHANCE["query"] / len(times), freedom) * error)
        queries[name] = {"seconds": statistics.median(pair[0][at] for pair in times[name]), **verdict(change, floor), "repeats": repeats[name], "times": times[name]}
    totals = {}
    for suite, names in {**suites, "all": times}.items():
        # The mean of many queries scatters much less than each of them
        change = statistics.fmean(middles[n][0] for n in names)
        error = math.sqrt(sum(middles[n][1] ** 2 for n in names)) / len(names)
        totals[suite] = verdict(change, max(math.log1p(LEAST["suite"]), quantile(CHANCE["suite"], len(names)) * error))
    return queries, totals


def machine():
    lines = Path("/proc/cpuinfo").read_text() if Path("/proc/cpuinfo").exists() else ""
    model = re.search(r"^model name\s*: (.*)", lines, re.M)
    # Not its name: results can be shared
    return {"processor": model[1] if model else platform.processor(), "cores": os.cpu_count(), "system": f"{platform.system()} {platform.release()}", "memory": os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES")}


def compare(a, b, seconds, measure, slower=0, seed=21):
    (first, commit_a), (second, commit_b) = build(a), build(b, slower)
    suites = {"tpch": tpch(), "clickbench": {f"clickbench-{i:02}": q for i, q in enumerate(clickbench.queries(), 1)}}
    texts = {name: text for suite in suites.values() for name, text in suite.items()}
    r = random.Random(seed)
    times, repeats, plan = {name: [] for name in texts}, {}, []
    load, core = os.getloadavg()[0], fast_core()
    if core is not None:
        os.sched_setaffinity(0, {core})
    with tempfile.TemporaryDirectory() as folder:
        # Copies, so that also the same program is two files
        programs = [shutil.copy2(p, Path(folder) / n) for p, n in [(first, "a"), (second, "b")]]
        start = time.monotonic()
        for name, text in texts.items():
            once = min(run(p, text, 1)[0] for p in programs)
            repeats[name] = max(1, min(40, math.ceil(SHORTEST / once)))
            pairs = min(MOST, max(LEAST_PAIRS, round(seconds / (2 * once * repeats[name]))))
            # Both orders as often
            plan += [(name, k % 2 == 0) for k in range(pairs)]
        # What changes on the machine meets all queries, and both programs of a pair
        r.shuffle(plan)
        for name, a_first in plan:
            pair = [None, None]
            for which in [0, 1] if a_first else [1, 0]:
                pair[which] = run(programs[which], texts[name], repeats[name])
            times[name].append(pair)
        print(f"{len(plan)} pairs took {time.monotonic() - start:.0f} s", flush=True)
    queries, totals = judge(times, repeats, suites, measure)
    result = {
        "at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "a": commit_a,
        "b": commit_b,
        "machine": {**machine(), "load": load},
        "settings": {"scale": SCALE, "seconds": seconds, "measure": measure, "seed": seed, "least": LEAST, "chance": CHANCE},
        "suites": totals,
        "queries": queries,
    }
    folder = HERE / "results"
    folder.mkdir(exist_ok=True)
    path = folder / f"{result['at'].replace(':', '')}-{first.parent.name}-{second.parent.name}.json"
    path.write_text(json.dumps(result, indent=1))
    show(result, path)
    return result


def show(result, path):
    print(f"\n{'':15}{'seconds':>9}{'change':>9}{'floor':>8}")
    for name, q in result["queries"].items():
        print(f"{name:15}{q['seconds']:9.3f}{q['change']:+9.1%}{q['floor']:8.1%}  {'' if q['verdict'] == 'no difference' else q['verdict']}")
    print()
    for name, t in result["suites"].items():
        print(f"{name:24}{t['change']:+9.2%}{t['floor']:8.2%}  {t['verdict']}")
    print(f"\n{path}", flush=True)


def check(parts, seconds, measure):
    """The harness must find nothing where nothing is, and find what is there."""
    if "same" in parts:
        result = compare("work", "work", seconds, measure)
        found = [n for n, t in {**result["suites"], **result["queries"]}.items() if t["verdict"] != "no difference"]
        assert not found, f"the same program differs from itself in {found}"
        print("the same program twice: no difference", flush=True)
    if "planted" in parts:
        result = compare("work", "work", seconds, measure, slower=5)
        missed = [n for n, t in result["suites"].items() if t["verdict"] != "slower"]
        assert not missed, f"5% slower, and not found in {missed}"
        wrong = [n for n, q in result["queries"].items() if q["verdict"] == "faster"]
        assert not wrong, wrong
        found = sum(q["verdict"] == "slower" for q in result["queries"].values())
        print(f"5% slower is found in each suite, and in {found} of {len(result['queries'])} queries alone", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    one = commands.add_parser("compare")
    one.add_argument("a")
    one.add_argument("b")
    two = commands.add_parser("check")
    two.add_argument("parts", nargs="*", choices=["same", "planted", []], default=["same", "planted"])
    for p in (one, two):
        p.add_argument("--seconds", type=float, default=2, help="for each query, more if it is slow")
        p.add_argument("--measure", choices=["wall", "processor"], default="processor")
    args = parser.parse_args()
    if args.command == "compare":
        compare(args.a, args.b, args.seconds, args.measure)
    else:
        check(args.parts or ["same", "planted"], args.seconds, args.measure)


if __name__ == "__main__":
    main()
