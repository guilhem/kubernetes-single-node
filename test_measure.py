"""Run with python3 -B -m unittest test_measure from this directory."""

import io
import json
import tempfile
import unittest
from argparse import Namespace
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

import measure


class MeasureTests(unittest.TestCase):
    def test_busy_time_excludes_idle_iowait_steal_and_duplicate_guest_fields(self):
        self.assertEqual(measure.busy_ticks("cpu 100 10 20 1000 8 2 3 4 50 5"), 135)

    def test_witness_in_systemd_pod_keeps_shims_and_pause_in_runtime(self):
        uid = "24c43417-8321-4658-920f-c95ceb519ec7"
        cgroup = "0::/kubepods.slice/kubepods-pod" + uid.replace("-", "_") + ".slice"
        for program, expected in [("sleep", "witness"), ("custom-app", "witness"),
                                  ("pause", "pause"), ("containerd-shim-runc-v2", "containerd-shim"),
                                  ("containerd-shim-runc-v2-rs", "containerd-shim-rust")]:
            self.assertEqual(measure.component(program[:15], ["/bin/" + program], cgroup, [uid]), expected)
        self.assertEqual(measure.component("sleep", ["sleep"], cgroup, []), "other-pod-process")
        self.assertEqual(measure.component("httpd", ["busybox", "httpd"], cgroup, []), "other-pod-process")
        self.assertEqual(measure.component("sleep", ["sleep"], cgroup, ["different"]), "other-pod-process")
        self.assertIsNone(measure.component("sleep", ["sleep"], "0::/system.slice", []))
        self.assertEqual(measure.component("k3s-server", ["k3s server"], "", []), "k3s-combined")
        self.assertIsNone(measure.component("k3s", ["k3s", "kubectl"], "", []))

    def test_overhead_excludes_only_witness_pss(self):
        result = measure.corrected_used({"host_used_kib": 32768, "processes": {
            "witness": {"pss_kib": 4096}, "pause": {"pss_kib": 1024}, "coredns": {"pss_kib": 2048}}})
        self.assertEqual(result, 28)

    def test_oci_witness_and_podman_service(self):
        cid = "a" * 64
        path = f"/machine.slice/libpod-{cid}.scope/container"
        for argv, expected in [(["/bin/busybox", "sleep"], "witness"), (["/conmon"], "conmon"),
                               (["/catatonit", "-P"], "pause"), (["/usr/bin/crun"], "crun")]:
            self.assertEqual(measure.component(Path(argv[0]).name, argv, path, [], [cid]), expected)
        self.assertEqual(measure.component("podman", ["podman", "system", "service", "-t", "0"],
                                           "/system.slice/podman.service", []), "podman-service")
        self.assertEqual(measure.component("sleep", ["sleep"], path, [], []), "other-pod-process")
        self.assertFalse(measure.contains_container(f"/machine.slice/libpod-conmon-{cid}.scope", cid))

    def test_explicit_busybox_pause_is_charged_to_runtime(self):
        cid = "b" * 64
        path = f"/machine.slice/libpod-{cid}.scope/container"
        self.assertEqual(measure.component("sleep", ["sleep", "infinity"], path, [], [], [cid]), "pause")
        self.assertEqual(measure.component("sleep", ["sleep"], path, [], [], ["c" * 64]), "other-pod-process")
        with self.assertRaisesRegex(SystemExit, "both a witness and a pause"):
            measure.sample(Namespace(witness_container_id=[cid], pause_container_id=[cid]))

    def test_nested_kubepods_is_not_counted_twice(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(measure, "CGROUP", Path(directory)):
            root = Path(directory)
            service = root / "system.slice/k3s.service"
            nested = service / "kubepods"
            top = root / "kubepods.slice"
            for path in (service, nested, top):
                path.mkdir(parents=True, exist_ok=True)
                (path / "memory.current").touch()
            self.assertEqual(set(measure.cgroup_roots()), {service, top})
            parent = root / "machine.slice"
            pod = parent / "libpod-test.scope"
            pod.mkdir(parents=True)
            for path in [parent, pod]:
                (path / "memory.current").touch()
            self.assertEqual(set(measure.cgroup_roots(["machine.slice", "machine.slice/libpod-test.scope"])),
                             {service, top, parent})

    def test_direct_systemd_witness_excludes_the_broker(self):
        cid = "e" * 64
        path = f"/systemd.slice/systemd-runner.slice/systemd-runner-{cid}.service"
        self.assertEqual(measure.component("sleep", ["/bin/sleep"], path, [], [cid]), "witness")
        self.assertEqual(measure.component("systemd-runner-", ["systemd-runner-init"], path, [], [cid]),
                         "systemd-runner-init")
        self.assertEqual(measure.component("sleep", ["/bin/sleep"], path, []), "other-pod-process")

    def test_optional_cgroup_enforcement_evidence(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(measure, "CGROUP", Path(directory)):
            root = Path(directory) / "machine.slice"
            root.mkdir()
            for filename, content in {"memory.current": "512", "memory.stat": "anon 256\nkernel 128\n",
                                      "cpu.stat": "usage_usec 345\n"}.items():
                (root / filename).write_text(content)
            def snapshot():
                return measure.cgroup_snapshot(["machine.slice"])["machine.slice"]

            old = snapshot()
            for key in ("max_bytes", "peak_bytes", "memory_events"):
                self.assertNotIn(key, old)
            (root / "memory.max").write_text("64000000\n")
            (root / "memory.peak").write_text("61000000\n")
            (root / "memory.events").write_text("max 3\noom 1\noom_kill 1\noom_group_kill 0\n")
            observed = snapshot()
            self.assertEqual(observed["max_bytes"], 64000000)
            self.assertEqual(observed["peak_bytes"], 61000000)
            self.assertEqual(observed["memory_events"], {"max": 3, "oom": 1, "oom_kill": 1, "oom_group_kill": 0})
            (root / "memory.max").write_text("max\n")
            self.assertIsNone(snapshot()["max_bytes"])

    def test_raw_budget_includes_witness_and_unregistered_runtime_outside_service(self):
        cid = "c" * 64
        payload = f"machine.slice/libpod-{cid}.scope"
        record = {"host_used_kib": 10240, "host_busy_m": 10, "cgroups": {}, "processes": {},
                  "process_audit": {"unreadable": 0, "vanished": 0, "inventory": []}}
        baseline = {
            "schema": 1, "machine": "x86_64", "vcpu": 2, "mem_total_kib": 2000000,
            "kernel": "6.1", "witness_uids": [], "audit_processes": True, "collector_euid": 0,
            "samples": [dict(record, elapsed_s=i*2) for i in range(31)]}
        candidate = json.loads(json.dumps(baseline))
        candidate["witness_container_ids"] = [cid]
        for row in candidate["samples"]:
            row["host_used_kib"] += 62500
            row["processes"] = {"rusternetes": {"count": 1, "pss_kib": 1024},
                                "witness": {"count": 1, "pss_kib": 4096}}
            row["process_audit"]["inventory"] = [
                {"cgroup": "system.slice/odd.service", "name": "rusternetes", "pss_kib": 1024},
                {"cgroup": payload, "name": "witness", "pss_kib": 4096}]
            row["cgroups"] = {payload: {"stat_bytes": {"anon": 4096 * 1024, "kernel": 80 * 1024}}}
        with tempfile.TemporaryDirectory() as directory:
            bare, loaded = [Path(directory) / f"{name}.json" for name in ("bare", "loaded")]
            bare.write_text(json.dumps(baseline))
            loaded.write_text(json.dumps(candidate))
            args = Namespace(baseline=bare, second_baseline=None, run=loaded, limit_bytes=64000000,
                             require_cgroup=[payload], require_complete_cgroup=False, require_process=["rusternetes"])
            with redirect_stdout(io.StringIO()) as report:
                self.assertEqual(measure.verify(args), 0)
            output = json.loads(report.getvalue())
            self.assertEqual(output["raw_increment_over_bare_median_bytes"]["p95"], 64000000)
            self.assertEqual(output["corrected_increment_over_bare_median_bytes"]["median"], 64000000 - 4096*1024)
            self.assertEqual(output["platform_processes_outside_selected_cgroups"],
                             [["rusternetes", "system.slice/odd.service"]])
            self.assertFalse(output["cgroup_crosscheck"]["complete_for_recognized_platform"])
            args.require_complete_cgroup = True
            with redirect_stdout(io.StringIO()) as report:
                self.assertEqual(measure.verify(args), 1)
            self.assertEqual(json.loads(report.getvalue())["scope_status"], "inconclusive_incomplete_cgroup_attribution")
            args.require_complete_cgroup = False
            args.limit_bytes -= 1
            with redirect_stdout(io.StringIO()) as report:
                self.assertEqual(measure.verify(args), 1)
            scoped = json.loads(report.getvalue())
            self.assertEqual(scoped["scope_status"], "inconclusive_raw_over_corrected_within_budget")
            self.assertEqual(scoped["corrected_sampled_candidate_max_minus_bare_min_bytes"],
                             64000000 - 4096 * 1024)
            args.limit_bytes += 1
            second = Path(directory) / "second.json"
            restored = json.loads(bare.read_text())
            restored["samples"][0]["host_used_kib"] -= 8192
            second.write_text(json.dumps(restored))
            args.second_baseline = second
            with redirect_stdout(io.StringIO()) as report:
                self.assertEqual(measure.verify(args), 1)
            bracketed = json.loads(report.getvalue())
            self.assertEqual(bracketed["gate_sampled_candidate_max_minus_bare_min_bytes"], 64000000 + 8192*1024)
            self.assertIn("rusternetes", bracketed["process_inventory_drift"]["second_baseline"]["only_in_candidate"])
            args.second_baseline = None
            for row in candidate["samples"]:
                row["cgroups"]["system.slice/odd.service"] = {"stat_bytes": {"anon": 128000000, "kernel": 1000000}}
            args.require_cgroup.append("system.slice/odd.service")
            loaded.write_text(json.dumps(candidate))
            with redirect_stdout(io.StringIO()) as report:
                self.assertEqual(measure.verify(args), 1)
            conflict = json.loads(report.getvalue())
            self.assertTrue(conflict["cgroup_crosscheck"]["complete_for_recognized_platform"])
            self.assertEqual(conflict["scope_status"], "inconclusive_conflicting_cgroup_evidence")
            for row in candidate["samples"]:
                row["cgroups"]["system.slice/odd.service"]["stat_bytes"]["anon"] = 1000000
            candidate["samples"] = candidate["samples"][:2]
            loaded.write_text(json.dumps(candidate))
            with redirect_stdout(io.StringIO()) as report:
                self.assertEqual(measure.verify(args), 1)
            self.assertIn("at least 60 s", " ".join(json.loads(report.getvalue())["errors"]))
            candidate["samples"][0]["process_audit"]["inventory"] = []
            loaded.write_text(json.dumps(candidate))
            with redirect_stdout(io.StringIO()) as report:
                self.assertEqual(measure.verify(args), 1)
            self.assertTrue(any("declared witness" in err for err in json.loads(report.getvalue())["errors"]))

    def test_unmatched_reference_is_flagged_and_no_implicit_witness_is_subtracted(self):
        sample = {"host_used_kib": 32768, "host_busy_m": 10, "cgroups": {}, "processes": {}}
        run = {
            "schema": 1, "machine": "x86_64", "vcpu": 2, "mem_total_kib": 2000000,
            "kernel": "6.1", "witness_uids": [], "samples": [
                dict(sample, elapsed_s=0), dict(sample, elapsed_s=1)],
        }
        with tempfile.TemporaryDirectory() as directory, redirect_stdout(io.StringIO()) as report:
            baseline, unmatched = [Path(directory) / f"{name}.json" for name in ("bare", "different")]
            baseline.write_text(json.dumps(run))
            run.update(machine="aarch64", vcpu=1, mem_total_kib=1000000, kernel="6.12")
            for record in run["samples"]:
                record["processes"] = {"witness": {"pss_kib": 4096}}
            unmatched.write_text(json.dumps(run))
            measure.compare(Namespace(baseline=baseline, runs=[unmatched]))
            output = report.getvalue()
        self.assertEqual(output.count("WARNING: unmatched baseline"), 1)
        for key in ("machine", "vcpu", "kernel", "mem_total_kib"):
            self.assertIn(key + ":", output)
        self.assertEqual(output.count("no witness subtraction (estimate), median / p95: +0.0 / +0.0"), 2)


if __name__ == "__main__":
    unittest.main()
