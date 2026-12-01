#!/usr/bin/env bash
# Run inside a disposable systemd >= 261 guest with sdoci and its CNI set up.
# Usage: sudo bash benchmark-init.sh OUTPUT_DIR [--reverse]
# BENCH_SECONDS overrides the default 20-second windows.
set -euo pipefail
exec python3 - "$@" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time
import uuid

C_GROUP = Path("/sys/fs/cgroup")
STATE = Path("/var/lib/systemd-runner")
APP = "/init-bench-app"
CONTROL = "/init-bench-control"
IMAGE = "mirror.gcr.io/library/busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec"
stop_requested = False
APP_SOURCE = r"""
#define _POSIX_C_SOURCE 200809L
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>

static volatile sig_atomic_t stopped;
static void stop(int signal_number) { (void)signal_number; stopped = 1; }

int main(void) {
    struct sigaction action = {.sa_handler = stop};
    sigemptyset(&action.sa_mask);
    if (sigaction(SIGTERM, &action, NULL) != 0)
        return 2;
    setvbuf(stdout, NULL, _IOLBF, 0);
    printf("bench ready pid=%ld\n", (long)getpid());

    struct timespec next;
    clock_gettime(CLOCK_MONOTONIC, &next);
    uint32_t checksum = 1;
    unsigned ticks = 0;
    while (!stopped) {
        if (access("/init-bench-control/load", F_OK) == 0) {
            for (unsigned i = 0; i < 655360; ++i) {
                checksum ^= checksum << 13;
                checksum ^= checksum >> 17;
                checksum ^= checksum << 5;
            }
            if (++ticks % 10 == 0)
                printf("bench load ticks=%u checksum=%u\n", ticks, checksum);
        }
        next.tv_nsec += 100000000;
        if (next.tv_nsec >= 1000000000) {
            next.tv_nsec -= 1000000000;
            ++next.tv_sec;
        }
        clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &next, NULL);
    }
    printf("bench stopped ticks=%u checksum=%u\n", ticks, checksum);
    return 42;
}
"""


def command(*args, check=True, **kwargs):
    return subprocess.run(args, check=check, text=True, stdout=subprocess.PIPE, **kwargs).stdout


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


def write_json(path, data):
    path.write_text(json.dumps(data, indent=2) + "\n")


def file_digest(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def property_of(unit, prop):
    return command("systemctl", "show", unit, "--value", "--property", prop).strip()


def fields(path, separator=None):
    return dict(line.split(separator, 1) for line in path.read_text().splitlines())


def process(pid):
    return Path("/proc") / str(pid)


def process_sample(pid):
    values = fields(process(pid) / "smaps_rollup", ":")
    return int(values["Pss"].split()[0])


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def request_stop(_signum, _frame):
    global stop_requested
    stop_requested = True


def check_stop():
    if stop_requested:
        raise SystemExit(128 + signal.SIGTERM)


def host_cpu():
    ticks = [int(value) for value in Path("/proc/stat").read_text().splitlines()[0].split()[1:9]]
    return sum(ticks) - ticks[3] - ticks[4]


def sample(cgroup, workloads, duration, journal_cgroup):
    rows = []
    start = time.monotonic()
    for offset in range(0, duration + 1):
        time.sleep(max(0, start + offset - time.monotonic()))
        check_stop()
        usage = int(fields(cgroup / "cpu.stat")["usage_usec"])
        current = int((cgroup / "memory.current").read_text())
        now = time.monotonic()
        memory = fields(cgroup / "memory.stat")
        rows.append({
            "elapsed_s": now - start,
            "cpu_usec": usage,
            "host_busy_ticks": host_cpu(),
            "journald_cpu_usec": int(fields(journal_cgroup / "cpu.stat")["usage_usec"]),
            "memory_current_bytes": current,
            **{f"memory_{key}_bytes": int(memory[key]) for key in ("anon", "file", "kernel")},
            "init_pss_kib": sum(process_sample(role["init"]) for role in workloads if "init" in role),
            "app_pss_kib": sum(process_sample(role["app"]) for role in workloads),
        })
    elapsed = rows[-1]["elapsed_s"] - rows[0]["elapsed_s"]
    summary = {
        f"median_{key}": statistics.median(row[key] for row in rows)
        for key in rows[0] if key.startswith("memory_") or key.endswith("_pss_kib")
    }
    summary["workload_cpu_millicores"] = (rows[-1]["cpu_usec"] - rows[0]["cpu_usec"]) / elapsed / 1000
    summary["host_cpu_millicores"] = (
        (rows[-1]["host_busy_ticks"] - rows[0]["host_busy_ticks"])
        / os.sysconf("SC_CLK_TCK") / elapsed * 1000
    )
    summary["journald_cpu_millicores"] = (
        (rows[-1]["journald_cpu_usec"] - rows[0]["journald_cpu_usec"]) / elapsed / 1000
    )
    return {"summary": summary, "samples": rows}


def inspect_unit(unit, profile, namespace, executable):
    main_pid = int(property_of(unit, "MainPID"))
    cgroup = C_GROUP / property_of(unit, "ControlGroup").lstrip("/")
    pids = {int(value) for value in (cgroup / "cgroup.procs").read_text().split()}
    expected = 2 if profile == "init" else 1
    require(len(pids) == expected and main_pid in pids, f"{unit}: unexpected processes {pids}")
    app_pid = next(iter(pids - {main_pid})) if profile == "init" else main_pid
    require(os.path.samefile(process(app_pid) / "exe", executable),
            f"{unit}: unexpected application executable")
    main_status = fields(process(main_pid) / "status", ":")
    status = fields(process(app_pid) / "status", ":")
    app_nspid = list(map(int, status["NSpid"].split()))
    require(len(app_nspid) > 1 and (app_nspid[-1] == 1) == (profile == "direct"),
            f"{unit}: unexpected application NSpid {app_nspid}")
    require(int(main_status["NSpid"].split()[-1]) == 1, f"{unit}: expected namespace init")
    require(all(int(status[field].strip(), 16) == 0 for field in ("CapEff", "CapBnd")),
            f"{unit}: expected zero application capabilities")
    require(status["NoNewPrivs"].strip() == "1" and status["Seccomp"].strip() == "2",
            f"{unit}: missing no-new-privileges or seccomp")
    for kind, path in namespace.items():
        require(os.stat(process(app_pid) / f"ns/{kind}").st_ino == os.stat(path).st_ino,
                f"{unit}: application is outside the sandbox {kind} namespace")
    return {
        "unit": unit, "app": app_pid, "app_namespace_pid": app_nspid[-1],
        **({"init": main_pid} if profile == "init" else {}),
    }


def start_direct(unit, token, slice_name, work, rootfs, resolv, namespace):
    stack = work / token / "root.mstack"
    (stack / "rw").mkdir(parents=True)
    (stack / "layer@0").symlink_to(rootfs)
    props = {
        "RootMStack": stack, "PrivateUsers": "full", "PrivatePIDs": "yes",
        "PrivateDevices": "yes", "ProtectKernelTunables": "yes",
        "ProtectKernelModules": "yes", "ProtectControlGroups": "yes",
        "NoNewPrivileges": "yes", "RestrictNamespaces": "yes",
        "CapabilityBoundingSet": "",
        "SystemCallFilter": "~@mount @reboot @swap @obsolete @debug @module bpf keyctl add_key request_key",
        "SystemCallErrorNumber": "EPERM", "KillMode": "mixed", "TimeoutStopSec": 30,
        "IPCNamespacePath": namespace["ipc"], "NetworkNamespacePath": namespace["net"],
        "ProtectHostname": "yes:density", "TemporaryFileSystem": "/dev/shm:mode=1777,nosuid,nodev,noexec,size=64M",
        "BindReadOnlyPaths": f"{work / APP[1:]}:{APP} {work / 'control'}:{CONTROL} {resolv}:/etc/resolv.conf",
        "MemoryAccounting": "yes", "CPUAccounting": "yes", "OOMScoreAdjust": 0,
        "StandardInput": "null", "StandardOutput": "journal", "StandardError": "journal",
        "LogRateLimitIntervalSec": 0,
    }
    command("systemd-run", "--quiet", "--unit", unit, "--slice", slice_name, "--service-type=exec",
            "--remain-after-exit", "--working-directory=/", "--setenv=HOSTNAME=density",
            *(f"--property={key}={value}" for key, value in props.items()), APP)


def stop_and_check(profile, entries, work, workloads):
    if profile == "direct":
        command("systemctl", "kill", "--kill-whom=main", "--signal=TERM", *(unit for _, unit in entries))
    stops = []
    for token, unit in entries:
        if profile == "init":
            command("sdoci", "stop", token)
            status = json.loads(command("sdoci", "status", token))
            code, disposition = status["exit_code"], status["state"]
            logs = (work / f"{token}.log").read_text()
        else:
            deadline = time.monotonic() + 5
            while int(property_of(unit, "ExecMainCode")) == 0 and time.monotonic() < deadline:
                time.sleep(0.05)
            code = int(property_of(unit, "ExecMainStatus"))
            disposition = property_of(unit, "Result")
            require(property_of(unit, "ExecMainCode") == "1", f"{unit}: process didn't exit normally")
            deadline = time.monotonic() + 5
            while True:
                logs = command("journalctl", "--boot", "--unit", unit, "--output=cat", "--no-pager")
                if "bench stopped ticks=" in logs or time.monotonic() >= deadline:
                    break
                time.sleep(0.1)
        require(code == 42, f"{unit}: expected signal handler exit status 42, got {code}")
        lines = [line.partition("bench ")[2] for line in logs.splitlines() if "bench " in line]
        app_pid = next(app["app_namespace_pid"] for app in workloads if app["unit"] == unit)
        require(f"ready pid={app_pid}" in lines, f"{unit}: missing application readiness log")
        last = next((line for line in reversed(lines) if line.startswith("stopped ticks=")), "")
        require(last, f"{unit}: missing clean shutdown log")
        ticks = int(last.split()[1].split("=")[1])
        stops.append({"unit": unit, "code": code, "disposition": disposition, "load_iterations": ticks})
    return stops


def benchmark(output, work, image, rootfs, sandbox, namespace, profile, count, seconds, journal):
    token_prefix = f"{sandbox}{profile}{count}"
    slice_name = f"systemd-{token_prefix}.slice"
    os.environ["SYSTEMD_RUNNER_SLICE"] = slice_name
    resolv = STATE / "sandboxes" / sandbox / "resolv.conf"
    entries = []
    flag = work / "control" / "load"
    try:
        for index in range(count):
            check_stop()
            token = f"{token_prefix}-{index}"
            unit = f"systemd-runner-{digest(token)}.service" if profile == "init" else f"{token}.service"
            entries.append((token, unit))
            if profile == "init":
                spec = {
                    "id": token, "sandbox_id": sandbox, "name": "init-bench", "image": image,
                    "log_path": f"{token}.log", "command": [APP], "working_dir": "/",
                    "uid": 0, "gid": 0, "drop_all_caps": True,
                    "mounts": [{"source": str(source), "target": target, "read_only": True}
                               for source, target in ((work / APP[1:], APP), (work / "control", CONTROL))],
                }
                write_json(work / "container.json", spec)
                command("sdoci", "create", work / "container.json")
                command("sdoci", "start", token)
            else:
                start_direct(unit, token, slice_name, work, rootfs, resolv, namespace)
        time.sleep(3)
        cgroup = C_GROUP / property_of(slice_name, "ControlGroup").lstrip("/")
        workloads = [inspect_unit(unit, profile, namespace, work / APP[1:]) for _, unit in entries]
        idle = sample(cgroup, workloads, seconds, journal)
        flag.touch()
        time.sleep(2)
        loaded = sample(cgroup, workloads, seconds, journal)
        flag.unlink()
        stops = stop_and_check(profile, entries, work, workloads)
        for stop in stops:
            require(abs(stop["load_iterations"] - (seconds + 2) * 10) <= 5,
                    f"{stop['unit']}: unexpected amount of delivered work")
        results = {
            "profile": profile, "containers": count, "slice_cgroup": str(cgroup),
            "processes": workloads, "idle": idle, "loaded": loaded, "stops": stops,
        }
        write_json(output / f"{count}-{profile}.json", results)
        print(json.dumps({key: results[key]["summary"] for key in ("idle", "loaded")}), flush=True)
    finally:
        flag.unlink(missing_ok=True)
        if profile == "init":
            for token, _ in entries:
                command("sdoci", "remove", token, check=False)
        else:
            for _, unit in entries:
                command("systemctl", "stop", unit, check=False)
                command("systemctl", "reset-failed", unit, check=False, stderr=subprocess.DEVNULL)


def run(output, reverse):
    require(os.geteuid() == 0, "the benchmark requires root inside a disposable guest")
    require(Path("/proc/1/comm").read_text().strip() == "systemd", "systemd must be the guest PID 1")
    require((C_GROUP / "cgroup.controllers").is_file(), "cgroup v2 is required")
    systemd_version = command("systemctl", "--version").splitlines()[0]
    require(int(systemd_version.split()[1]) >= 261, "systemd >= 261 is required")
    seconds = int(os.environ.get("BENCH_SECONDS", "20"))
    require(seconds >= 4, "BENCH_SECONDS must be at least 4")
    output.mkdir(parents=True, exist_ok=True)
    image = os.environ.get("BENCH_IMAGE", IMAGE)
    sandbox = "initbench" + uuid.uuid4().hex[:8]
    namespace_token = "sdcr-" + digest(sandbox)[:32]
    namespace = {"net": Path("/run/netns") / namespace_token,
                 "ipc": Path("/run/systemd-runner") / f"{namespace_token}.ipc"}
    journal = C_GROUP / property_of("systemd-journald.service", "ControlGroup").lstrip("/")
    os.environ.setdefault("SYSTEMD_RUNNER_CNI_BIN", "/usr/lib/cni")
    with tempfile.TemporaryDirectory(prefix="sdoci-bench-", dir=os.getenv("TMPDIR", "/var/tmp")) as tmp:
        work = Path(tmp)
        (work / "control").mkdir()
        command("cc", "-Wall", "-Wextra", "-Werror", "-static", "-O2",
                "-x", "c", "-", "-o", work / APP[1:], input=APP_SOURCE)
        image_id = json.loads(command("sdoci", "pull", image))["id"].removeprefix("sha256:")
        rootfs = STATE / "images" / image_id / "bundle" / "rootfs"
        require(rootfs.is_dir(), f"missing shared image rootfs {rootfs}")
        write_json(work / "pod.json", {
            "id": sandbox, "uid": sandbox, "name": "density", "hostname": "density",
            "log_directory": str(work),
        })
        launcher = Path(os.environ.get("SYSTEMD_RUNNER_LAUNCHER", "/usr/local/libexec/sdoci-init"))
        sdoci = shutil.which("sdoci")
        require(sdoci, "sdoci CLI is required")
        # Read both executables before starting the measured cgroups.
        write_json(output / "environment.json", {
            "systemd": systemd_version, "kernel": os.uname().release, "architecture": os.uname().machine,
            "cpus": os.cpu_count(), "image": image, "local_image_id": image_id,
            "boot_id": Path("/proc/sys/kernel/random/boot_id").read_text().strip(),
            "sdoci_sha256": file_digest(Path(sdoci)),
            "sdoci_init_sha256": file_digest(launcher),
            "app_sha256": file_digest(work / APP[1:]),
            "executable_cache_prewarmed": True,
            "window_seconds": seconds, "reverse": reverse,
        })
        try:
            check_stop()
            command("sdoci", "sandbox", work / "pod.json")
            for count in (1, 10):
                profiles = ("init", "direct") if reverse == (count == 10) else ("direct", "init")
                for profile in profiles:
                    print(f"Sampling {count} containers with {profile} profile", flush=True)
                    benchmark(output, work, image, rootfs, sandbox, namespace, profile, count, seconds, journal)
        finally:
            command("sdoci", "remove-sandbox", sandbox)
    check_stop()


if sys.argv[1:] == ["--self-check"]:
    with tempfile.TemporaryDirectory(prefix="sdoci-bench-", dir=os.getenv("TMPDIR", "/var/tmp")) as tmp:
        binary = Path(tmp) / APP[1:]
        command("cc", "-Wall", "-Wextra", "-Werror", "-static", "-O2",
                "-x", "c", "-", "-o", binary, input=APP_SOURCE)
        with subprocess.Popen([binary], text=True, stdout=subprocess.PIPE) as child:
            require(child.stdout.readline().strip() == f"bench ready pid={child.pid}", "bad readiness")
            child.terminate()
            logs, _ = child.communicate(timeout=5)
            require(child.returncode == 42 and "bench stopped ticks=0 checksum=1" in logs,
                    "unexpected shutdown behavior")
elif len(sys.argv) in (2, 3) and (len(sys.argv) == 2 or sys.argv[2] == "--reverse"):
    signal.signal(signal.SIGTERM, request_stop)
    run(Path(sys.argv[1]).resolve(), len(sys.argv) == 3)
else:
    raise SystemExit("Usage: sudo bash benchmark-init.sh OUTPUT_DIR [--reverse]")
PY
