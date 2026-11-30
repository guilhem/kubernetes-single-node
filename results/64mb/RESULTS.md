# The 64 MB single-node experiment

The final profile passed the sampled 64 MB budget at **44,257,280 bytes** of added guest memory pressure, with both test applications included. Two runs of the preceding recovery build passed at 59.3 MB and 60.6 MB. The final binary also recovered from a power cycle with both units already enabled. [Final budget verdict](v3-1-verdict.json) · [Final unattended recovery](v3-auto.txt)

This profile replaces the upstream Kubernetes binaries used by the earlier lab with Rūsternetes. One process runs the API server, scheduler, controller manager, kubelet and service proxy, with SQLite on the same disk. Rootful Podman exposes a Unix socket for its Docker-compatible API and uses crun, conmon and a local bridge. CoreDNS resolves Kubernetes Services. The guest uses Ubuntu 26.04 amd64, two vCPUs, 2 GiB provisioned RAM and no swap. [Reproduction guide](../../experiments/rusternetes/REPRODUCE.md) · [Rūsternetes architecture](https://calfonso.github.io/rusternetes/guide/all-in-one.html) · [Podman API service](https://docs.podman.io/en/stable/markdown/podman-system-service.1.html)

Versions in the guest were Linux `7.0.0-43-generic`, Podman `5.7.0+ds2-3build1`, conmon `2.1.13+ds1-2`, crun `1.21-1ubuntu3`, netavark `1.16.1-3.1` and CoreDNS `1.14.4`.

## Functionality checked

The VM authenticated a real `kubectl` client using TLS and a short-lived signed token. The setup test rejected an anonymous write. A BusyBox HTTP Deployment and a separate BusyBox client got distinct Pod IPs. The client reached the same backend through its Pod IP and through the Service name. Deleting the backend produced a new pod and IP. Both paths reached the new backend. After a VM power cycle, the Namespace, Deployment and Service kept their UIDs. The probe recovered Pod IP and DNS access and replaced the backend again. [Cold recovery transcript](cold-recovery.txt)

The test covers a narrow Kubernetes API and workload profile. Upstream Kubernetes conformance, multi-node behavior, NetworkPolicy, application volumes, and a production security review are outside these measurements.

## Where the first runs used memory

| Measurement | Stock Podman service | Tuned Podman service |
|---|---:|---:|
| Rūsternetes cgroup, median `memory.current` | 23.8 MiB | 24.7 MiB |
| Podman service cgroup, median `memory.current` | 30.7 MiB | 18.1 MiB |
| Selected cgroups, median `anon + kernel` before witness adjustment | 63.9 MiB | 52.5 MiB |
| Whole guest increment above warm bare-OS median, less witness PSS | 74.4 MiB | 67.3 MiB |
| Podman service CPU mean | 22.0m | 91.8m |

The tuned run used `GOMEMLIMIT=12MiB` and `GOGC=30`. The median Podman charge fell by roughly 13 MiB. Its CPU rose from roughly 2.2% to 9.2% of one core. Go's memory target is soft, so both measurements depend on workload and runtime activity. [Stock capture](rusternetes-steady.json) · [Tuned capture](rusternetes-podman-limited.json) · [Go GC guide](https://go.dev/doc/gc-guide)

The three infrastructure containers that hold the network namespaces, six container monitors, extra exec monitors and CoreDNS ran under `machine.slice`. The stock capture found about 56 MiB PSS for CoreDNS, compared with about 10.5 MiB charged to its payload cgroup. PSS includes executable and other file-backed mappings. Cgroup charges and guest `MemAvailable` account for those pages differently, and already cached pages can be charged outside a service cgroup. The figures cannot be added across methods. Podman's exec monitors carried a 300-second `--exit-delay` for post-exit cleanup. An exec-heavy test window can therefore include more monitors than the number of running containers. [Linux proc accounting](https://docs.kernel.org/filesystems/proc.html) · [cgroup v2 accounting](https://docs.kernel.org/admin-guide/cgroup-v2.html) · [Podman exec cleanup options](https://github.com/podman-container-tools/podman/blob/v5.7.0/libpod/oci_conmon_exec_common.go#L389-L402)

## Budget test

For the 64 MB decision, subtract the lowest audited bare-OS `MemTotal − MemAvailable` sample from the highest candidate sample. This strict figure includes the two witness payloads. A second view subtracts their measured PSS. A disjoint cgroup cross-check covers the control plane, runtime service, Podman scopes, sandbox holders and CoreDNS. These figures describe observed intervals at two-second cadence. Provisioned RAM, boot peaks and sustained workload capacity are separate outcomes.

In the first same-boot pair, the largest candidate sample was 417,095,680 bytes and the smallest bare-OS sample was 362,328,064 bytes. The observed increment was **54,767,616 bytes** with the witnesses included. The verdict independently covered all classified platform processes in the declared cgroups. Their `anon + kernel` charge, including the witnesses, reached 58,007,552 bytes. The sum of known platform PSS reached about 175 MB, and the platform cgroup charges including file pages reached about 233 MB. The 64 MB target uses the whole-guest available-memory difference. [Bare reference](os-after-shutdown.json) · [Candidate](rusternetes-cold-after.json) · [Strict verdict](cold-after-verdict.json)

The second and third same-boot pairs kept the same code and settings. The guest gate passed twice across the three runs. Their similar platform charges show the gap in using a system-wide estimate near a tight threshold. [Second pair verdict](cold-2-verdict.json) · [Third pair verdict](cold-3-verdict.json)

| Paired run | Whole-guest sampled bound | `anon + kernel` charge, sampled high | Guest budget |
|---|---:|---:|---|
| 1 | 54,767,616 B | 58,007,552 B | Pass |
| 2 | 71,454,720 B | 57,761,792 B | Over |
| 3 | 60,985,344 B | 58,855,424 B | Pass |

The 16.7 MB gap between pairs 1 and 2 combines a 9.8 MB higher candidate maximum with a 6.9 MB lower OS minimum. The identifiable OS process inventory was similar, and those captures lack the guest page-pool counters needed to attribute the difference. [Pair 1 verdict](cold-after-verdict.json) · [Pair 2 verdict](cold-2-verdict.json)

The earlier tuned window on the provisioning boot measured 83.4 MB by the same gate and 56.6 MB in the cgroup cross-check, with a different workload and OS history. [Provisioning-boot verdict](podman-limited-verdict.json)

## Autonomous startup investigation

The paired runs started the services explicitly after the bare-OS sample. A separate run with both units already enabled exposed a mismatch after power-off. Kubernetes still reported the witness pods as `Running`, while Podman held their containers in `Exited (137)`. The DNS sandbox cleanup failed when Podman refused to remove a pause container with a dependent container. Rūsternetes used the container list summary to find the dependent. The guest's list response omitted the effective network mode. The full inspect endpoint returned `container:<pause-id>`. [Unattended boot transcript](trim-autostart.txt) · [Guest API observations](trim-cold-diagnosis.txt) · [Podman 5.7.0 compatibility code](https://github.com/podman-container-tools/podman/blob/v5.7.0/pkg/api/handlers/compat/containers.go#L377-L403)

## Smaller allocator and runtime settings

A follow-up run lowered Podman's Go target to 10 MiB and CoreDNS's to 6 MiB, gave each one Go worker, and tried smaller glibc malloc thresholds for Rūsternetes. After manually restoring the fixture, the observed guest bound was 57.1 MB and the attributed anonymous and kernel peak was 56.5 MB. The Podman service's median anonymous and kernel charge fell from about 25 MB to 21 MB across the captured profiles. The whole-guest CPU mean rose to 157m. This sample establishes the tuned footprint after recovery and includes a different workload history from the original same-boot pairs. [Tuned capture](trim-candidate-1.json) · [Tuned verdict](trim-1-verdict.json)

That pair also captured `/proc/meminfo` in every observation. The medians show about 45 MB more guest anonymous pages, 8.3 MB more unreclaimable slab, and 2.3 MB more page tables. Active and inactive file cache grew by about 280 MB in total. Linux's estimated available-memory loss was 55.4 MB at the median. These host counters include both the platform and the OS. [Bare memory counters](trim-bare-1.json) · [Candidate memory counters](trim-candidate-1.json) · [Linux 7.0 `MemAvailable` calculation](https://github.com/torvalds/linux/blob/v7.0/mm/show_mem.c#L30-L66)

## Recovery patch and hard-limit test

The lab patch switches sandbox dependency detection to full inspection, protects existing volumes when the desired-pod list fails, and leaves temporary sandbox acquisition errors retryable. It tracks recent retries separately from the cumulative API `restartCount`, so a fresh kubelet can try the first restart even for an old pod that has crashed many times. It withdraws an obsolete Pod IP and resets readiness if sandbox acquisition fails. The current build passed 192 release-mode kubelet library tests. [Patch](../../experiments/rusternetes/podman-cold-recovery.patch) · [Unattended recovery before the readiness follow-up](v2-auto.txt)

At `memory.max = 64,000,000` across `machine.slice`, the earlier recovery build stayed close to that value and briefly reached 64,258,048 bytes. `memory.events` counted more than 4.3 million attempts to cross the limit. The slice had no OOM kills and spent about 36% of the preceding minute in full memory pressure. Most CPU time in the slice accumulated in the kernel, and SQLite connection acquisition took several seconds. The test stopped before workload acceptance. The experimental cap was removed. [Pressure and kernel counters](cap-diagnostics.txt) · [Linux hard-limit behavior](https://www.kernel.org/doc/html/v7.0/admin-guide/cgroup-v2.html#memory)

Two paired runs of the corrected-backoff build passed the budget gate with both witness payloads included. The first run reached 237,469,696 bytes of total cgroup charge at the sampled times with file pages counted. Platform CPU averaged 84.8m and 104.9m in the two runs. [First paired verdict](v2-1-verdict.json) · [Second paired verdict](v2-2-verdict.json) · [First candidate counters](v2-candidate-1.json)

| Candidate | Whole-guest sampled bound | Bound after witness PSS | Platform `anon + kernel` peak |
|---|---:|---:|---:|
| Corrected backoff, run 1 | 60,551,168 B | 59,011,072 B | 53,272,576 B |
| Corrected backoff, run 2 | 59,338,752 B | 57,769,984 B | 54,554,624 B |
| Final readiness and endpoint follow-up | 44,257,280 B | 42,712,064 B | 53,293,056 B |

The final run's declared `machine.slice` covered all recognized platform processes and both witnesses. Its mean CPU was 86.4m. The platform's anonymous and kernel charges stayed similar across the three successful runs. The endpoint correction affects the sandbox failure path, while the whole-guest delta also reflects the guest's memory state. The final unattended boot retained the stored object UIDs and recovered direct Pod IP and Service DNS before replacing the backend. Early probes retried while the OCI processes and DNS were still starting. [Final paired counters](v3-candidate-1.json) · [Final bare reference](v3-bare-1.json) · [Final boot transcript](v3-auto.txt)
