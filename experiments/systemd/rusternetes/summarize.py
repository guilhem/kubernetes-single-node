#!/usr/bin/env python3
"""Summarize paired measure.py observations in the lab's recorded order."""
import gzip
import json
import math
import sys
from pathlib import Path
from statistics import median

MIB = 1024**2
SERIES = (("podman", 1), ("systemd", 1), ("systemd", 2),
          ("podman", 2), ("podman", 3), ("systemd", 3))


def read(folder, prefix, side):
    path = folder / f"{prefix}-{side}.json"
    if path.exists():
        return json.loads(path.read_bytes())
    with gzip.open(str(path) + ".gz", "rt") as source:
        return json.load(source)


def cpu(rows):
    elapsed = rows[-1]["elapsed_s"] - rows[0]["elapsed_s"]
    return sum((b["elapsed_s"] - a["elapsed_s"]) * b["host_busy_m"]
               for a, b in zip(rows, rows[1:])) / elapsed


def summary(folder, profile, number):
    prefix = f"{profile}-{number}"
    baseline, candidate = (read(folder, prefix, side) for side in ("bare", "candidate"))
    for field in ("boot_id", "machine", "vcpu", "kernel", "mem_total_kib"):
        if baseline[field] != candidate[field]:
            raise ValueError(f"{prefix}: mismatched {field}")
    bare, run = baseline["samples"], candidate["samples"]
    bare_kib = [r["host_used_kib"] for r in bare]
    peak = (max(r["host_used_kib"] for r in run) - min(bare_kib)) / 1024
    active = []
    layers = []
    pss = []
    for r in run:
        witness = r["processes"]["witness"]["pss_kib"]
        active.append((r["host_used_kib"] - witness - median(bare_kib)) / 1024)
        stats = [g["stat_bytes"] for g in r["cgroups"].values()]
        layers.append((sum(s["anon"] + s["kernel"] for s in stats) - witness * 1024) / MIB)
        pss.append(sum(v["pss_kib"] for k, v in r["processes"].items() if k != "witness") / 1024)
    p95 = sorted(active)[math.ceil(len(active) * .95) - 1]
    return (median(active), p95, peak, median(layers), median(pss), cpu(run)-cpu(bare))


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: summarize.py OBSERVATIONS_DIRECTORY")
    print("| Window | Guest Δ | Guest Δ p95 | Raw peak Δ | Cgroup anon + kernel | Process PSS | CPU Δ |")
    print("| --- | ---: | ---: | ---: | ---: | ---: | ---: |")
    for profile, number in SERIES:
        values = summary(Path(sys.argv[1]), profile, number)
        print(f"| {profile} {number} | " + " | ".join(f"{v:.1f}" for v in values) + " |")
