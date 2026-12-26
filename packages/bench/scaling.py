"""How much faster TPC-H gets with more cores.

Each number of threads is pinned to as many cores of one kind, and only full
cores: a hyperthread or a slower core would not say what one core more brings.

A processor may slow down when all its cores work, and they share the memory. So
`apart` runs as many separate programs with one thread each, all at the same time:
what they lose is not up to the threads. A query cannot get faster by more than
the number of cores times one alone, divided by the time of these.
"""

import argparse
import json
import os
import re
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from pathlib import Path

import bench


def equal_cores():
    """The largest group of cores of the same speed, one thread of each"""
    groups, seen = defaultdict(list), set()
    for cpu in sorted(os.sched_getaffinity(0)):
        folder = Path(f"/sys/devices/system/cpu/cpu{cpu}")
        core = tuple((folder / "topology" / f).read_text().strip() for f in ["physical_package_id", "core_id"])
        speed = folder / "cpufreq/cpuinfo_max_freq"
        if core not in seen:
            seen.add(core)
            groups[int(speed.read_text()) if speed.exists() else 0].append(cpu)
    return max(groups.items(), key=lambda g: (len(g[1]), g[0]))


def apart(program, text, cores):
    """Seconds that one of as many programs takes on average, each on its core"""
    def one(core):
        os.sched_setaffinity(0, {core})  # of this thread, and the program that it starts
        return bench.run(program, text, 1, 1)[0]

    with ThreadPoolExecutor(len(cores)) as pool:
        return sum(pool.map(one, cores)) / len(cores)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("threads", nargs="*", type=int, default=[1, 8])
    parser.add_argument("--build", default="work")
    parser.add_argument("--scale", type=float, default=10)
    parser.add_argument("--rounds", type=int, default=1)
    parser.add_argument("--queries", default=".")
    parser.add_argument("--apart", action="store_true", help="also measure what the machine allows")
    args = parser.parse_args()
    bench.SCALE = int(args.scale) if args.scale == int(args.scale) else args.scale
    program, commit = bench.build(args.build)
    texts = {n: t for n, t in bench.tpch().items() if re.search(args.queries, n)}
    speed, cores = equal_cores()
    assert max(args.threads) <= len(cores), f"there are only {len(cores)} equal cores"
    print(f"cores {cores} of {speed / 1e6} GHz, load {os.getloadavg()[0]:.1f}", flush=True)
    times, limits = {name: {} for name in texts}, {}
    for name, text in texts.items():
        # Fills the memory of the system with the files
        memory = bench.run(program, text, 1, len(cores))[2]
        for n in args.threads:
            os.sched_setaffinity(0, cores[:n])
            times[name][n] = min(bench.run(program, text, 1, n)[0] for _ in range(args.rounds))
        if args.apart:
            most = max(args.threads)
            free = int(re.search(r"MemAvailable:\s+(\d+)", Path("/proc/meminfo").read_text())[1]) * 1024
            # So many programs must not take the memory of everything else
            if memory * most < free / 2:
                limits[name] = apart(program, text, cores[:most])
        first = times[name][args.threads[0]]
        print(f"{name}  " + "  ".join(f"{n}: {t:7.2f} s ({first / t:4.1f}x)" for n, t in times[name].items()) + (f"  apart: {limits[name]:7.2f} s (at most {max(args.threads) * first / limits[name]:4.1f}x)" if name in limits else ""), flush=True)
    totals = {n: sum(t[n] for t in times.values()) for n in args.threads}
    print("total    " + "  ".join(f"{n}: {t:7.2f} s ({totals[args.threads[0]] / t:4.1f}x)" for n, t in totals.items()))
    if limits:
        alone, together = (sum(times[name][n] for name in limits) for n in (args.threads[0], max(args.threads)))
        print(f"{len(limits)} queries apart: {alone / together:.1f}x of at most {max(args.threads) * alone / sum(limits.values()):.1f}x")
    result = {"at": datetime.now(timezone.utc).isoformat(timespec="seconds"), "commit": commit, "machine": bench.machine(), "cores": cores, "speed": speed, "scale": bench.SCALE, "times": times, "apart": limits, "totals": totals}
    folder = bench.HERE / "results"
    folder.mkdir(exist_ok=True)
    (folder / f"{result['at'].replace(':', '')}-scaling.json").write_text(json.dumps(result, indent=1))


if __name__ == "__main__":
    main()
