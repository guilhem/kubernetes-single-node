# Direct systemd runtime measurements

sdoci uses the host systemd manager and one small broker per container. Rūsternetes can link the core directly. The upstream kubelet connects to the same core over CRI v1. The saved transcripts use the executable names from the benchmark builds. [Reproduction guide](../../experiments/systemd/REPRODUCE.md)

The direct probes exercised namespaces, application credentials, read-only roots with writable volumes, streams, log rotation and authenticated image transfer. The kubeadm checks also cover Service DNS, Deployment replacement, upstream streaming transports and unattended reboot. [Direct probe output](direct-validation.txt) · [Upstream kubelet test record](https://github.com/guilhem/cri-sdoci/blob/35116d0d45c868d2eea74a867449ca3e9ab4bd70/tests/kubelet/TESTING.md)

## Full Rūsternetes stack on the same guest

Three cold paired runs per profile used the same Ubuntu 26.10 VM, Rūsternetes benchmark binary, CoreDNS and two BusyBox witnesses. Each pair took a 60-second bare-OS reference and a 60-second loaded window on the same boot. The Podman profile used the lab's Go memory tuning. [Paired procedure](../../experiments/systemd/rusternetes/BENCHMARK.md) · [Per-run data and executable versions](../../experiments/systemd/rusternetes/VERIFICATION.md)

| Median across the three pairs | Tuned Podman | Direct systemd |
|---|---:|---:|
| Guest RAM increment, less witness PSS | 63.2 MiB | 29.5 MiB |
| Cgroup anonymous and kernel charges, less witness PSS | 51.0 MiB | 27.5 MiB |
| Mean guest CPU increment above the paired OS reference | 145.8m | 240.8m |

The guest RAM estimate fell by 33.7 MiB, or 53%. Mean CPU increment increased by 95m at the median. All three direct systemd pairs passed the lab's 64,000,000-byte sampled gate with complete cgroup attribution. With the witnesses included, the maximum loaded sample minus the minimum bare sample was **32,194,560 B**, **37,040,128 B** and **43,446,272 B**. This is a steady-state measurement at two-second cadence. The comparison used the frozen benchmark executable listed in the test record. [Pair 1](budget-systemd-1.json) · [Pair 2](budget-systemd-2.json) · [Pair 3](budget-systemd-3.json)

## Two containers without a control plane

Ubuntu 26.10 amd64, systemd 261.3, Linux 7.3.0-11-generic, two vCPUs, 2 GiB provisioned RAM and no swap. Each profile used one sandbox, one BusyBox HTTP server and one BusyBox client. Functionality was confirmed before taking 31 samples over 60 seconds. Each profile has its own bare-OS reference from the same boot. For Podman, the warmed API service stayed active with GOMEMLIMIT=10MiB, GOGC=30, GOMAXPROCS=1 and a disabled idle timeout. [systemd capture](direct-1.json) · [systemd reference](direct-bare-1.json) · [Podman capture](podman-1.json) · [Podman reference](podman-bare-1.json)

| Median PSS by process group | systemd | Podman 5.8.6 |
|---|---:|---:|
| Direct runtime brokers | 1.98 MiB | — |
| Runtime API | — | 43.18 MiB |
| Container monitors | — | 1.30 MiB |
| Sandbox holder | — | 0.69 MiB |
| Two witness payloads | 2.71 MiB | 2.75 MiB |

The process attribution measures roughly 43 MiB less PSS in runtime helpers. The whole-guest memory estimate moved by less than its background variance in this runtime-only comparison. The maximum sampled loaded value minus the minimum bare reference was 1,007,616 B for systemd and −4,141,056 B for Podman. Use process and cgroup attribution to interpret these small profiles. The guest CPU difference from its own bare reference was +0.3m for systemd and +69.5m for tuned Podman.

## Density and import

| Direct runtime with BusyBox sleep | 1 container | 10 containers |
|---|---:|---:|
| Median broker PSS, all instances | 1.98 MiB | 3.48 MiB |
| Median payload PSS, all instances | 2.28 MiB | 3.75 MiB |
| Median container slice memory.current | 6.0 MiB | 14.6 MiB |

The two density windows used one Pod namespace, identical images and one idle sleeper per container. The measured container slice grew by about 1 MiB per additional container, including each payload and its cgroup charges. [One container](density-1.json) · [Ten containers](density-10.json)

A follow-up on the same systemd and kernel versions compared the same application with sdoci-init and in direct PID 1 mode at one and ten containers, idle and under load. [Paired PID 1 benchmark](init-vs-pid1/RESULTS.md)

A single cold import of Alpine 3.23 in each runtime used the same VM, registry and separate image stores with no cached Alpine image. systemd reported the import service's cgroup peak as 33M for the Rust CLI, Skopeo and umoci, and 44.5M for Podman. The jobs ran for 809 and 857 ms, consuming 246 and 429 ms of CPU respectively. This measures the import jobs alone. [Import output](import-peak.txt)
