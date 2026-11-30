#!/usr/bin/env python3
"""Sample a dedicated Linux guest, or compare saved samples with a bare-OS baseline.

Take the baseline on the same guest configuration with the stack stopped or absent.
Host memory is MemTotal minus MemAvailable. The comparison subtracts explicitly
identified witness PSS (repeat --witness-uid at collection time for every test pod)
before subtracting the baseline median. This approximates the RAM the stack adds:
application file cache, shared pages, and changes in host services affect the result.
Host CPU is busy core time (1000m = one busy core), including sampler and witnesses.
The sampled maximum covers only this window. A short-lived startup peak can be missed.
PSS splits shared resident pages across processes. Cgroup snapshots include charged
file and kernel memory; selected roots are disjoint. Never add PSS to those figures.
When available, cgroup records include memory.max (null for unlimited), the kernel's
memory.peak, and hierarchical memory.events counters. The sampler never resets them.
"""

import argparse
import json
import math
import os
import platform
import re
import statistics
import sys
import time
import uuid
from datetime import datetime, timezone
from pathlib import Path


PROC = Path("/proc")
CGROUP = Path("/sys/fs/cgroup")
SERVICE_NAMES = {
    "containerd", "crio", "etcd", "k0scontroller", "k0sworker", "k3s",
    "k3s-agent", "kube-apiserver", "kube-controller-manager", "kube-proxy",
    "kube-scheduler", "kubelet", "kubesolo", "podman", "rusternetes", "dnsmasq",
    "systemd-runner-cri",
}
COMPONENT_NAMES = SERVICE_NAMES | {
    "calico-node", "coredns", "conmon", "flanneld", "kine", "kube-router",
    "local-path-provisioner", "metrics-server", "pause", "runc", "crun", "traefik",
    "aardvark-dns", "netavark", "pasta", "slirp4netns", "fuse-overlayfs",
}
MEMORY_FIELDS = {"anon", "file", "kernel", "slab", "inactive_file", "sock"}
HOST_MEMORY_FIELDS = {"MemFree", "MemAvailable", "Active(file)", "Inactive(file)", "AnonPages",
                      "KReclaimable", "SUnreclaim", "Shmem", "KernelStack", "PageTables", "Percpu"}
MATCH_FIELDS = ("machine", "vcpu", "kernel", "mem_total_kib")


def counters(path):
    return {row[0].rstrip(":"): int(row[1])
            for line in path.read_text().splitlines() if len(row := line.split()) >= 2}


def busy_ticks(line):
    # guest and guest_nice are already included in user and nice. Steal is host time.
    values = [int(field) for field in line.split()[1:]]
    return sum(values[i] for i in (0, 1, 2, 5, 6))


def contains_container(cgroup, cid):
    scopes = {f"libpod-{cid}.scope", f"libpod-payload-{cid}.scope", f"libpod-{cid}", cid,
              f"systemd-runner-{cid}.service"}
    return not scopes.isdisjoint(cgroup.strip().split("/"))


def component(comm, argv, cgroup, witness_uids, witness_containers=(), pause_containers=()):
    program = os.path.basename(argv[0]) if argv else comm
    if program == "containerd-shim-runc-v2-rs":
        return "containerd-shim-rust"
    if program.startswith("containerd-shim") or comm.startswith("containerd-shim"):
        return "containerd-shim"
    if (program == "pause" or comm == "pause" or
            ((program == "catatonit" or comm == "catatonit") and "-P" in argv)):
        return "pause"
    if program in ("conmon", "conmon-rs") or comm in ("conmon", "conmon-rs"):
        return "conmon"
    if program in ("crun", "runc"):
        return program
    if program.lstrip(".") == "systemd-runner-init":
        return "systemd-runner-init"
    if program == "podman" and any(argv[i:i+2] == ["system", "service"] for i in range(len(argv)-1)):
        return "podman-service"
    if any(contains_container(cgroup, cid) for cid in pause_containers):
        return "pause"
    normalized = cgroup.replace("_", "-")
    if any(uid in normalized for uid in witness_uids) or any(contains_container(cgroup, cid)
                                                             for cid in witness_containers):
        return "witness"
    if comm in {"k3s-server", "k3s-agent"} or (
        program.split(" ")[0] == "k3s" and
        any(role in (program.split(" ") + argv[1:2]) for role in ("server", "agent"))
    ):
        return "k3s-combined"
    if program == "k3s":
        return None  # A transient kubectl/ctr client can also use the k3s binary.
    for name in (program, comm):
        if name in COMPONENT_NAMES:
            return name
    return ("other-pod-process"
            if any(part in cgroup for part in ("kubepods", "/libpod-", "/systemd-runner-"))
            else None)


def process_groups(witness_uids, witness_containers, audit, pause_containers):
    groups = {}
    inventory = {}
    libpod = set()
    unreadable = vanished = 0
    for process in PROC.iterdir():
        if not process.name.isdigit():
            continue
        try:
            comm = (process / "comm").read_text().strip()
            argv = (process / "cmdline").read_bytes().decode(errors="replace").rstrip("\0").split("\0")
            if not argv[0]:
                continue  # Kernel threads and zombies have no userspace address space.
            cgroup = next(line[3:].strip("/") for line in (process / "cgroup").read_text().splitlines()
                          if line.startswith("0::"))
            cgpath = Path(cgroup)
            for ancestor in (cgpath, *cgpath.parents):
                if ancestor.name.startswith("libpod-") and ancestor.name.endswith(".scope"):
                    libpod.add(ancestor)
            name = component(comm, argv, "/" + cgroup, witness_uids, witness_containers, pause_containers)
            if name is None and not audit:
                continue
            pss = None
            try:
                with (process / "smaps_rollup").open() as rollup:
                    for line in rollup:
                        if line.startswith("Pss:"):
                            pss = int(line.split()[1])
                            break
            except PermissionError:
                pass
            if pss is None:
                unreadable += 1
            for mapping, key in ((groups, name), (inventory, (cgroup, name or comm) if audit else None)):
                if key is None:
                    continue
                record = mapping.setdefault(key, {"count": 0, "pss_kib": 0, "unreadable": 0})
                record["count"] += 1
                record["pss_kib"] += pss or 0
                record["unreadable"] += int(pss is None)
        except (ProcessLookupError, FileNotFoundError):
            vanished += 1
        except (PermissionError, StopIteration):
            unreadable += 1
    audit_data = {"inventory": [{"cgroup": path, "name": name, **data}
                                for (path, name), data in sorted(inventory.items())],
                  "unreadable": unreadable, "vanished": vanished}
    return groups, libpod, audit_data


def cgroup_roots(extra=()):
    # Both systemd and cgroupfs layouts occur in the field.
    services = [path for path in (CGROUP / "system.slice").glob("*.service")
                if path.stem in SERVICE_NAMES or path.stem.startswith("snap.microk8s.daemon-")]
    pods = [base / name for base in [CGROUP, CGROUP / "system.slice", *services]
            for name in ("kubepods.slice", "kubepods")]
    selected = []
    candidates = set(services + pods) | {CGROUP / path for path in extra}
    for path in sorted(candidates, key=lambda p: (len(p.parts), p)):
        if (path / "memory.current").exists() and not any(p in path.parents for p in selected):
            selected.append(path)
    return selected


def cgroup_snapshot(extra=()):
    result = {}
    for group in cgroup_roots(extra):
        try:
            stat = counters(group / "memory.stat")
            record = {
                "current_bytes": int((group / "memory.current").read_text()),
                "stat_bytes": {key: stat[key] for key in sorted(MEMORY_FIELDS & stat.keys())},
                "cpu_usec": counters(group / "cpu.stat")["usage_usec"],
            }
            for filename, key in (("memory.max", "max_bytes"), ("memory.peak", "peak_bytes")):
                try:
                    value = (group / filename).read_text().strip()
                    record[key] = None if value == "max" else int(value)
                except FileNotFoundError:
                    continue
            try:
                record["memory_events"] = counters(group / "memory.events")
            except FileNotFoundError:
                pass
            result[str(group.relative_to(CGROUP))] = record
        except FileNotFoundError:
            continue
    return result


def sample(args):
    if not set(args.pause_container_id).isdisjoint(args.witness_container_id):
        raise SystemExit("An OCI container ID cannot be both a witness and a pause holder.")
    if not (CGROUP / "cgroup.controllers").exists():
        raise SystemExit("The sampler requires Linux cgroup v2 mounted at /sys/fs/cgroup.")
    if os.geteuid() != 0:
        print("Run as root for complete process PSS attribution.", file=sys.stderr)
    records = []
    start = time.monotonic()
    started = datetime.now(timezone.utc).isoformat()
    clock_hz = os.sysconf("SC_CLK_TCK")
    deadline = start + args.seconds
    previous_ticks = previous_time = None
    while True:
        now = time.monotonic()
        with (PROC / "stat").open() as stat:
            ticks = busy_ticks(stat.readline())
        memory = counters(PROC / "meminfo")
        processes, libpod, audit = process_groups(args.witness_uid, args.witness_container_id,
                                                 args.audit_processes, args.pause_container_id)
        record = {
            "elapsed_s": round(now - start, 3),
            "host_used_kib": memory["MemTotal"] - memory["MemAvailable"],
            "host_busy_m": None if previous_time is None else round(
                1000 * (ticks - previous_ticks) / clock_hz / (now - previous_time), 2),
            "cgroups": cgroup_snapshot([*args.cgroup, *libpod]),
            "processes": processes,
        }
        if args.audit_processes:
            record["process_audit"] = audit
            record["host_meminfo_kib"] = {name: memory[name] for name in sorted(HOST_MEMORY_FIELDS & memory.keys())}
        if args.cgroup:
            record["explicit_cgroups_present"] = [path for path in args.cgroup
                                                   if (CGROUP / path / "memory.current").is_file()]
        records.append(record)
        previous_ticks, previous_time = ticks, now
        if now >= deadline:
            break
        time.sleep(max(0, min(now + args.interval, deadline) - time.monotonic()))
    json.dump({
        "schema": 1,
        "started_utc": started,
        "boot_id": (PROC / "sys/kernel/random/boot_id").read_text().strip(),
        "uptime_at_start_s": round(float((PROC / "uptime").read_text().split()[0])
                                   - (time.monotonic() - start), 2),
        "machine": platform.machine(), "kernel": platform.release(), "vcpu": os.cpu_count(),
        "mem_total_kib": memory["MemTotal"], "cgroup_version": 2,
        "witness_uids": args.witness_uid, "witness_container_ids": args.witness_container_id,
        "pause_container_ids": args.pause_container_id,
        "explicit_cgroups": args.cgroup, "audit_processes": args.audit_processes,
        "collector_euid": os.geteuid(), "samples": records,
    }, sys.stdout, indent=2)
    print()


def corrected_used(record):
    witness = record["processes"].get("witness", {})
    return (record["host_used_kib"] - witness.get("pss_kib", 0)) / 1024


def compare(args):
    baseline_run = None
    for path in [args.baseline, *args.runs]:
        with path.open() as source:
            run = json.load(source)
        if run.get("schema") != 1 or len(run.get("samples", [])) < 2:
            raise SystemExit(f"{path}: unsupported schema or insufficient samples")
        records = run["samples"]
        used = [record["host_used_kib"] / 1024 for record in records]
        witnesses = run["witness_uids"] or run.get("witness_container_ids")
        corrected = [corrected_used(record) for record in records] if witnesses else used
        median = statistics.median
        elapsed = records[-1]["elapsed_s"] - records[0]["elapsed_s"]
        cpu = sum((right["elapsed_s"] - left["elapsed_s"]) * right["host_busy_m"]
                  for left, right in zip(records, records[1:])) / elapsed
        if baseline_run is None:
            baseline_run = run
            baseline_ram, baseline_cpu = median(corrected), cpu
        corrected_p95 = sorted(corrected)[math.ceil(0.95 * len(corrected)) - 1]
        print(f"{path.name}  [{run['machine']}, {run['vcpu']} vCPU, {elapsed:.1f}s]")
        differences = [f"{key}: {baseline_run[key]} -> {run[key]}"
                       for key in MATCH_FIELDS
                       if baseline_run[key] != run[key]]
        if differences:
            print("  WARNING: unmatched baseline; deltas include configuration changes ("
                  + ", ".join(differences) + ").")
        print(f"  Host used median / sampled max: {median(used):.1f} / {max(used):.1f} MiB")
        adjustment = "minus witness PSS" if witnesses else "no witness subtraction"
        print(f"  Over bare OS, {adjustment} (estimate), median / p95: "
              f"{median(corrected)-baseline_ram:+.1f} / {corrected_p95-baseline_ram:+.1f} MiB")
        print(f"  Host busy CPU mean: {cpu:.1f}m ({cpu-baseline_cpu:+.1f}m over baseline)")
        names = sorted(set().union(*(record["processes"] for record in records)))
        for name in names:
            observations = [record["processes"].get(name, {}) for record in records]
            mem = median(item.get("pss_kib", 0) for item in observations) / 1024
            count = median(item.get("count", 0) for item in observations)
            incomplete = " (incomplete PSS)" if any(item.get("unreadable") for item in observations) else ""
            print(f"    {name}: {mem:.2f} MiB PSS, {count:g} processes (medians){incomplete}")
        groups = sorted(set().union(*(record["cgroups"] for record in records)))
        for group in groups:
            observations = [record["cgroups"].get(group, {}) for record in records]
            current = median(item.get("current_bytes", 0) for item in observations)
            cpu_note = ""
            if all(observations):
                usage = [item["cpu_usec"] for item in observations]
                if all(b >= a for a, b in zip(usage, usage[1:])):
                    cpu_note = f", {(usage[-1] - usage[0]) / (elapsed * 1000):.1f}m CPU mean"
            print(f"    {group}: {current / 1024**2:.1f} MiB (memory.current median){cpu_note}")


def inventory_drift(baseline, candidate):
    """Compare process names rather than boot-specific PIDs or scope identifiers."""
    def totals(rows):
        snapshots = []
        for row in rows:
            snapshot = {}
            for process in row.get("process_audit", {}).get("inventory", []):
                name = process["name"]
                snapshot[name] = snapshot.get(name, 0) + process["pss_kib"] * 1024
            snapshots.append(snapshot)
        return {name: statistics.median(s.get(name, 0) for s in snapshots)
                for name in set().union(*snapshots)}

    before, after = totals(baseline), totals(candidate)
    changes = {name: after[name] - before[name] for name in before.keys() & after.keys()}
    return {"only_in_baseline": sorted(before.keys() - after.keys()),
            "only_in_candidate": sorted(after.keys() - before.keys()),
            "largest_shared_name_median_pss_changes_bytes": dict(
                sorted(changes.items(), key=lambda item: (-abs(item[1]), item[0]))[:10])}


def memory_summary(values, reference=0):
    return {"median": statistics.median(values) - reference,
            "p95": sorted(values)[math.ceil(0.95 * len(values)) - 1] - reference,
            "sampled_peak": max(values) - reference}


def cgroup_check(rows, declared, witnesses, limit):
    # Include discovered libpod scopes as well as explicitly requested service roots.
    outside, outside_declared, unclassified_inside, unavailable = set(), set(), set(), set()
    expected = list(map(Path, declared))
    direct, corrected = [], []
    all_present = bool(declared)
    audit_ok = True
    for row in rows:
        roots = list(map(Path, row["cgroups"]))
        attributed = [path for path in roots if not expected or
                      any(parent == path or parent in path.parents for parent in expected)]
        if not attributed or not all(any(parent == path or parent in path.parents for parent in attributed)
                                     for path in expected):
            all_present = False
        audit = row.get("process_audit")
        witness_pss = 0
        if audit is None or audit["unreadable"]:
            audit_ok = False
        for proc in (audit or {}).get("inventory", []):
            path = Path(proc["cgroup"])
            inside = any(root == path or root in path.parents for root in roots)
            known = proc["name"] in row["processes"]
            if known and not inside:
                outside.add((proc["name"], proc["cgroup"]))
            if known and not any(root == path or root in path.parents for root in expected):
                outside_declared.add((proc["name"], proc["cgroup"]))
            in_attributed = any(root == path or root in path.parents for root in attributed)
            if witnesses and in_attributed and proc["name"] == "witness":
                witness_pss += proc["pss_kib"] * 1024
            if in_attributed and (not known or proc["name"] == "other-pod-process"):
                unclassified_inside.add((proc["name"], proc["cgroup"]))
        total = 0
        for path in attributed:
            stat = row["cgroups"][str(path)].get("stat_bytes", {})
            if not {"anon", "kernel"} <= stat.keys():
                unavailable.add(str(path))
            else:
                total += stat["anon"] + stat["kernel"]
        if attributed:
            direct.append(total)
            corrected.append(total - witness_pss)
    complete = all_present and audit_ok and not (outside or outside_declared or unclassified_inside or unavailable)
    return {"declared_roots": sorted(declared), "complete_for_recognized_platform": complete,
            "all_declared_roots_present": all_present, "missing_stat_fields_in": sorted(unavailable),
            "outside_recognized_processes": sorted(outside),
            "recognized_processes_outside_declared_roots": sorted(outside_declared),
            "unclassified_processes_inside": sorted(unclassified_inside),
            "sampled_anon_plus_kernel_bytes": memory_summary(direct) if direct and not unavailable else None,
            "sampled_anon_plus_kernel_less_witness_pss_bytes": memory_summary(corrected) if direct and not unavailable else None,
            "sampled_corrected_charge_exceeds_limit": max(corrected) > limit if complete else None,
            "interpretation": "Diagnostic subset of charges. File pages and non-attributed OS effects are excluded."}


def verify(args):
    """Check a sampled steady-state budget using the whole guest, including workloads."""
    baseline, run = [json.loads(path.read_text()) for path in (args.baseline, args.run)]
    errors = []
    baselines = {"baseline": baseline}
    if args.second_baseline:
        baselines["second_baseline"] = json.loads(args.second_baseline.read_text())
    captures = {**baselines, "candidate": run}
    windows = {}
    for label, capture in captures.items():
        if capture.get("schema") != 1 or len(capture.get("samples", [])) < 2:
            raise SystemExit(f"{label}: unsupported schema or insufficient samples")
        rows = capture["samples"]
        steps = [b["elapsed_s"] - a["elapsed_s"] for a, b in zip(rows, rows[1:])]
        windows[label] = {"seconds": rows[-1]["elapsed_s"] - rows[0]["elapsed_s"],
                          "samples": len(rows), "median_interval_s": statistics.median(steps)}
        if len(rows) < 25 or windows[label]["seconds"] < 60 or min(steps) <= 0:
            errors.append(f"{label}: require a monotonic window of at least 60 s and 25 samples")
        if (capture.get("collector_euid") != 0 or not capture.get("audit_processes")
                or any("process_audit" not in row or row["process_audit"]["unreadable"]
                       for row in capture["samples"])):
            errors.append(f"{label}: complete process audit required (run sample as root with --audit-processes)")
    for label, capture in baselines.items():
        for field in MATCH_FIELDS:
            if capture[field] != run[field]:
                errors.append(f"{label}: unmatched {field}: {capture[field]} vs {run[field]}")
        tolerance = max(windows[label]["median_interval_s"], windows["candidate"]["median_interval_s"])
        if abs(windows[label]["seconds"] - windows["candidate"]["seconds"]) > tolerance:
            errors.append(f"{label}: capture durations differ by more than one sampling interval")
    records = run["samples"]
    for name in args.require_process:
        if any(row["processes"].get(name, {}).get("count", 0) < 1 for row in records):
            errors.append(f"required process absent in at least one sample: {name}")
        for label, capture in baselines.items():
            if any(name in row["processes"] for row in capture["samples"]):
                errors.append(f"{label}: required process already present in bare baseline: {name}")
    for key, name, entries in (("uid", "witness", run["witness_uids"]),
                               ("oci", "witness", run.get("witness_container_ids", [])),
                               ("oci", "pause", run.get("pause_container_ids", []))):
        for entry in entries:
            for row in records:
                paths = [proc["cgroup"] for proc in row.get("process_audit", {}).get("inventory", [])
                         if proc["name"] == name]
                if not any(entry in path.replace("_", "-") if key == "uid" else contains_container(path, entry)
                           for path in paths):
                    errors.append(f"declared {name} {key} absent in at least one sample: {entry}")
                    break
    declared = set(args.require_cgroup + run.get("explicit_cgroups", []))
    for path in declared:
        if any(path not in row["cgroups"] and path not in row.get("explicit_cgroups_present", [])
               for row in records):
            errors.append(f"required cgroup absent in at least one sample: {path}")
    bare = [row["host_used_kib"] * 1024 for row in baseline["samples"]]
    bare_min = min(row["host_used_kib"] * 1024 for capture in baselines.values() for row in capture["samples"])
    used = [row["host_used_kib"] * 1024 for row in records]
    witnesses = bool(run["witness_uids"] or run.get("witness_container_ids"))
    corrected = [value - (row["processes"].get("witness", {}).get("pss_kib", 0) * 1024 if witnesses else 0)
                 for value, row in zip(used, records)]
    reference = statistics.median(bare)
    upper = max(used) - bare_min
    scope_upper = max(corrected) - bare_min
    check = cgroup_check(records, declared, witnesses, args.limit_bytes)
    if errors:
        status = "invalid_capture"
    elif upper <= args.limit_bytes:
        status = "passed_raw_bound"
        if args.require_complete_cgroup and not check["complete_for_recognized_platform"]:
            status = "inconclusive_incomplete_cgroup_attribution"
            errors.append("complete attribution to declared cgroups was required")
        elif check["sampled_corrected_charge_exceeds_limit"]:
            status = "inconclusive_conflicting_cgroup_evidence"
            errors.append("observed cgroup charge conflicts with the guest delta")
    elif witnesses and scope_upper <= args.limit_bytes:
        status = "inconclusive_raw_over_corrected_within_budget"
        errors.append("raw bound exceeds limit; explicit witness subtraction brings the estimate within budget")
    else:
        status = "over_sampled_budget_estimate"
        errors.append("sampled whole-guest increment exceeds limit")
    print(json.dumps({
        "passed": status == "passed_raw_bound", "scope_status": status, "limit_bytes": args.limit_bytes, "errors": errors,
        "raw_increment_over_bare_median_bytes": memory_summary(used, reference),
        "witness_subtracted": witnesses, "corrected_increment_over_bare_median_bytes": memory_summary(corrected, reference),
        "gate_sampled_candidate_max_minus_bare_min_bytes": upper,
        "corrected_sampled_candidate_max_minus_bare_min_bytes": scope_upper,
        "reference_minimum_across_os_samples_bytes": bare_min,
        "capture_windows": windows,
        "os_reference_used_bytes": {label: memory_summary([r["host_used_kib"] * 1024 for r in capture["samples"]])
                                    for label, capture in baselines.items()},
        "process_inventory_drift": {label: inventory_drift(capture["samples"], records)
                                    for label, capture in baselines.items()},
        "candidate_samples": len(records), "baseline_samples": len(bare),
        "candidate_window_s": records[-1]["elapsed_s"] - records[0]["elapsed_s"],
        "baseline_window_s": baseline["samples"][-1]["elapsed_s"] - baseline["samples"][0]["elapsed_s"],
        "cgroups_observed": sorted(set().union(*(row["cgroups"] for row in records))),
        "platform_processes_outside_selected_cgroups": check["outside_recognized_processes"],
        "cgroup_crosscheck": check,
        "processes_exited_during_scans": {label: sum(row.get("process_audit", {}).get("vanished", 0)
                                                      for row in capture["samples"])
                                          for label, capture in captures.items()},
        "scope": "Raw bound includes workloads. The scope estimate subtracts only tagged witness PSS. "
                 "Inspect process inventory drift for differences in guest state; functional checks are separate.",
    }, indent=2))
    return 1 if errors else 0


def cgroup_path(value):
    path = Path(value.lstrip("/"))
    if not path.parts or ".." in path.parts:
        raise argparse.ArgumentTypeError("provide a cgroup path relative to /sys/fs/cgroup")
    return str(path)


def container_id(value):
    if not re.fullmatch(r"[a-f0-9]{64}", value):
        raise argparse.ArgumentTypeError("provide a full 64-character lower-case OCI container ID")
    return value


def positive(value):
    number = float(value)
    if not math.isfinite(number) or number <= 0:
        raise argparse.ArgumentTypeError("use a finite number greater than zero")
    return number


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    collect = commands.add_parser("sample", help="write raw JSON samples to stdout")
    collect.add_argument("--seconds", type=positive, default=60)
    collect.add_argument("--interval", type=positive, default=2)
    collect.add_argument("--witness-uid", action="append", default=[], type=lambda s: str(uuid.UUID(s)),
                         help="test pod UID to exclude from estimated overhead (repeatable)")
    collect.add_argument("--witness-container-id", action="append", default=[], type=container_id,
                         help="full Podman payload container ID (repeatable)")
    collect.add_argument("--pause-container-id", action="append", default=[], type=container_id,
                         help="full OCI ID of an infra container to count as platform pause (repeatable)")
    collect.add_argument("--cgroup", action="append", default=[], type=cgroup_path,
                         help="additional exact cgroup path relative to /sys/fs/cgroup (repeatable)")
    collect.add_argument("--audit-processes", action="store_true",
                         help="record every visible userspace process by name, cgroup and PSS")
    report = commands.add_parser("compare", help="compare saved samples to a bare OS reference")
    report.add_argument("baseline", type=Path)
    report.add_argument("runs", nargs="+", type=Path)
    budget = commands.add_parser("verify", help="check an audited, sampled whole-guest budget in bytes")
    budget.add_argument("baseline", type=Path)
    budget.add_argument("run", type=Path)
    budget.add_argument("--limit-bytes", type=int, required=True)
    budget.add_argument("--require-process", action="append", required=True,
                        help="expected platform process group, present throughout the candidate "
                             "and absent from the bare OS (repeatable)")
    budget.add_argument("--require-cgroup", action="append", default=[], type=cgroup_path)
    budget.add_argument("--second-baseline", type=Path, help="second matching, provisioned-OS reference")
    budget.add_argument("--require-complete-cgroup", action="store_true",
                        help="block raw passes unless declared roots cover the recognized platform with complete counters")
    args = parser.parse_args()
    return {"sample": sample, "compare": compare, "verify": verify}[args.command](args)


if __name__ == "__main__":
    sys.exit(main())
