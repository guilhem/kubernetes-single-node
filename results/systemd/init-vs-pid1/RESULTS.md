# sdoci-init versus direct PID 1

On 1 December 2026, both profiles ran in one disposable Ubuntu 26.10 amd64 VM with two vCPUs, 2 GiB of RAM, Linux 7.3.0-11-generic, systemd 261.3 and cgroup v2. Both used the same pinned BusyBox image, application binary, Pod network and IPC namespaces, and zero application capabilities. The baseline used sdoci at `8ab4610672aa964b040b5e57df011f2e91eeeb8d` with its standard CRI log writer. The direct profile launched the application from a transient systemd service with stdout and stderr routed to the journal. [Original lab](https://github.com/guilhem/kubernetes-single-node/blob/main/results/systemd/RESULTS.md#density-and-import)

Each round tested one container, then ten, with the two profiles running sequentially. The second round reversed the profile order at each density. Each idle or loaded window lasted 20 seconds and included 21 samples. The idle application checked a flag at 10 Hz. Under load it performed 655,360 xorshift steps per tick and emitted one log line every ten ticks. Every instance completed 220 or 221 load ticks, including the two-second settling period.

| Containers | Phase | Total process PSS, MiB | Cgroup memory.current, MiB | Cgroup CPU, millicores |
|---:|---|---:|---:|---:|
| 1 | Idle | 2.53 → 0.75 | 1.22 → 0.81 | 0.33 → 0.32 |
| 1 | Loaded | 2.53 → 0.75 | 0.96 → 0.68 | 9.29 → 9.33 |
| 10 | Idle | 4.62 → 1.23 | 8.82 → 4.74 | 2.22 → 2.12 |
| 10 | Loaded | 4.62 → 1.23 | 8.78 → 6.20 | 103.79 → 94.05 |

Arrows show sdoci-init to direct PID 1. Memory values are the medians of the two per-window medians. CPU is the mean of the two per-window rates derived from `cpu.stat`.

- At ten containers, cgroup memory savings were 3.77–4.39 MiB idle and 2.38–2.78 MiB loaded across the two rounds. This is memory charged to the workload slices. The journal and other system services have separate cgroups.
- At ten containers under load, the workload used 6.76 and 12.70 fewer millicores across the two rounds. Journald used 1.88 and 1.74 more millicores, leaving an observed reduction of 4.89 and 10.96 millicores across those two cgroups. At one container the loaded CPU difference changed sign between rounds.
- All 22 direct application instances ran as namespace PID 1. All 44 application instances handled `SIGTERM`, recorded their shutdown and exited normally with code 42. The direct shutdown records were present in the journal. The fixture has no child processes.

## Repeat of the original idle density test

The original BusyBox sleeper script ran with the existing image and executable cache before the paired tests. Each window sampled for 60 seconds. Init PSS was 1.69 MiB for one and 3.41 MiB for ten, versus the published 1.98 and 3.48 MiB. The rerun measured 1.18 and 9.30 MiB in the container slice, compared with about 6.0 and 14.6 MiB in the original run. The file-backed charge fell from 4.88 to 0.07 MiB at one and from 5.02 to 0.31 MiB at ten. The idle cgroup CPU counter showed no increment in either window.

## Reproduce

Follow the lab guide to build the pinned CLI and static init and configure CNI in a disposable guest. Install GCC with static libc support and Python 3, then run both orders in the same guest. [Lab setup](https://github.com/guilhem/kubernetes-single-node/blob/main/experiments/systemd/REPRODUCE.md)

```sh
sudo bash benchmark-init.sh paired-a
sudo bash benchmark-init.sh paired-b --reverse
```

To cancel a run, send `SIGTERM` to the benchmark process. It leaves the sampling loop, removes the test units and sandbox, and exits with status 143. The stored measurements used script SHA-256 `5de16ff1ac9c728e760deabe6ac833474ea9c14aa376827f5a7e9a2414cd204c`. The cancellation checks ran separately.

[Benchmark script](../../../experiments/systemd/benchmark-init.sh) · [First round](paired-a) · [Reversed round](paired-b) · [Original protocol rerun](legacy-density)
