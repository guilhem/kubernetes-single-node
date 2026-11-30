# Single-node Kubernetes lab results

KubeSolo used **316 MiB** of incremental RAM at idle, compared with **356 MiB** for slim K3s. At 30 sleeping test pods, the estimates were **514 MiB** and **582 MiB**. Both profiles ran a Deployment and served traffic by both direct pod IP and Service DNS after replacing its backend.

The later [64 MB experiment](64mb/RESULTS.md) measures Rūsternetes with Podman, crun and CoreDNS. That profile uses its own guest reference and budget test.

## Steady state

Each profile ran in a separate clean Multipass guest on the same x86-64 host on 29–30 November 2026. Each had Ubuntu 26.04, Linux `7.0.0-43-generic`, two vCPUs, 2 GiB provisioned, 8 GiB disk and no swap. Both ran Kubernetes 1.36.6, containerd 2.3.7 from the K3s fork and SQLite through Kine. Native K3s uses runc and starts containerd as a child. KubeSolo embeds containerd and uses crun. Both kept one replica of CoreDNS. Default profiles still differ in their scheduling, DNS builds and controller configuration.

Each run captured 60 seconds at two-second intervals after a 30-second settle period. Incremental RAM is the median of `MemTotal − MemAvailable`, less the bare-OS median and the PSS of the explicitly tagged workload processes. CoreDNS, pause containers and the runtime shims count toward overhead. The bare OS used 372 MiB and 369 MiB in the K3s and KubeSolo guests respectively.

| Workload pods | K3s overhead | KubeSolo overhead | K3s guest CPU | KubeSolo guest CPU |
|---:|---:|---:|---:|---:|
| 0 | 355.8 MiB | 316.0 MiB | 34.2m | 32.8m |
| 1 | 365.4 MiB | 311.1 MiB | 45.7m | 43.2m |
| 10 | 411.0 MiB | 356.7 MiB | 39.8m | 42.7m |
| 30 | 582.3 MiB | 513.5 MiB | 95.0m | 92.3m |

At idle, the K3s cgroup charged 335 MiB of anonymous memory and 373 MiB of file memory. KubeSolo's charged 281 MiB anonymous and 313 MiB file memory. Nearly all of the file charge was reported as `inactive_file`. The combined KubeSolo process had 586 MiB PSS and K3s plus its separate containerd had 499 MiB PSS. This illustrates why the kernel accounting views can rank the configurations differently. CoreDNS itself accounted for 58–60 MiB PSS.

From 0 to 30 pods, the total shim PSS increased by 151 MiB for K3s and 145 MiB for KubeSolo, or around **5 MiB per pod**. The full guest estimate increased by 226 and 198 MiB respectively. Runtime processes explain a large share of the density-related cost. Each guest range comes from one run. KubeSolo's 1-pod figure falls inside the variation in its idle run and does not establish a negative cost per pod.

The raw JSON is available for [K3s at idle](k3s/idle.json) and [30 pods](k3s/pods-30.json), and for [KubeSolo at idle](kubesolo/idle.json) and [30 pods](kubesolo/pods-30.json). The same directories contain the OS, 1-pod and 10-pod captures. Use `measure.py compare` to derive the tables from those files.

## Lower fixed memory with the Go collector

On a separate 2 GiB guest, KubeSolo ran the same client and HTTP Deployment before and after setting `GOMEMLIMIT=192MiB`. Each configuration restarted the service, passed the network and container identity checks, settled for 45 seconds, then recorded a 60-second window. The tuned profile also recreated the HTTP pod and passed both network paths.

| KubeSolo setting | Median overhead | p95 overhead | Mean guest CPU | KubeSolo cgroup CPU |
|---|---:|---:|---:|---:|
| Go defaults | 274.3 MiB | 284.0 MiB | 25.3m | 22.8m |
| `GOMEMLIMIT=192MiB` | 227.7 MiB | 238.5 MiB | 44.3m | 27.8m |

The paired run reduced the median by **46.6 MiB (17%)**. Its default run used a younger process and a different workload history from the 316 MiB idle run above. Use the paired values for the comparison. This is enough for the 256 MiB steady-state target in this run. The 128 MiB target remains open. [Default sample](gc/default.json) · [Tuned sample](gc/limit-192.json) · [Go GC guide](https://go.dev/doc/gc-guide)

Immediately after the third cold boot and replacement check, another window had a median overhead of 216.7 MiB and a p95 of 380.7 MiB. The ~160 MiB guest spike coincided with `fwupd-refresh.service` starting Ubuntu's firmware update daemon. KubeSolo's anonymous charge stayed within 201–204 MiB and its file charge stayed near 547 MiB through the window. The `kubepods` charge stayed near 70 MiB. A second 60-second capture after settling had **201.3 MiB** at both the median and p95. The sampler flags a 4 KiB difference in Linux `MemTotal` across the boots, with the VM allocation held at 2 GiB. Both windows are retained to show the impact of guest background activity on the subtraction. [Post-boot window](gc/after-cold-3.json) · [Settled window](gc/after-cold-settled.json)

Two authenticated Go heap profiles showed roughly 102–110 MB of live sampled allocations as displayed by `pprof`. The generated OpenAPI definitions alone accounted for 17.5–23.0 MB cumulative within those profiles. This is a candidate for a fixed-cost code change. The soft limit reduced the measured process PSS even though live sampled heap size varied in the other direction. [Default heap summary](gc/default-heap.txt) · [Tuned heap summary](gc/limit-192-heap.txt) · [Raw default profile](gc/default.heap) · [Raw tuned profile](gc/limit-192.heap)

## Lower memory per pod with the Rust shim

The same K3s guest ran 30 identical pods on each shim with the same containerd, runc, CNI and OS. CoreDNS used one default shim throughout. The Rust build used revision `88e5ca664b8eaf89cbbf775b48c1c69d95be0b60` and the supplied lockfile. The tested binary SHA-256 was `d3d6572cabfa7556211d82e57c06facd57647f3d3e0e2d0e66af9fa8ccfad359`.

| Shim for 30 workload pods | Median overhead | Aggregate shim PSS including CoreDNS | Mean guest CPU |
|---|---:|---:|---:|
| Go | 600.0 MiB | 170.9 MiB | 54.8m |
| Rust async | 517.8 MiB | 69.8 MiB | 62.3m |

The full estimate fell by **82.2 MiB**. After excluding the single CoreDNS shim, workload shim PSS averaged about **5.1 MiB per pod with Go** and **1.7 MiB with Rust**. Rust passed non-interactive `exec`, a logs request and containerd restart recovery. All 30 original container IDs and start times survived, and `exec` worked after reconnecting. This run covers ordinary OCI pods and these specific operations. [Go sample](rust-shim/default-30.json) · [Rust sample](rust-shim/rust-30.json)

## Cold-boot failure and fix

KubeSolo's initial cold boot preserved the API object UIDs and restored traffic by direct pod IP. Service DNS failed throughout the probe. CoreDNS waited for the Kubernetes API. `default/kubernetes` had no routable endpoint, while a test pod could reach the API at the node address on port 6443. The API journal showed repeated attempts to advertise `127.0.0.1`, which Kubernetes rejects as an endpoint. The upstream unit only ordered itself after `network.target`. KubeSolo chooses an address once and falls back to loopback if detection runs before DHCP. The lab adds a systemd dependency on `network-online.target` while keeping the upstream release binary. [Observed boot evidence](kubesolo/boot-diagnosis.md) · [Lab drop-in](../kubesolo-network-online.conf) · [Upstream unit](https://github.com/portainer/kubesolo/blob/v1.3.1/install.sh#L827-L836) · [Address selection](https://github.com/portainer/kubesolo/blob/v1.3.1/cmd/kubesolo/main.go#L985-L989)

At 2 GiB provisioned, the post-sample functional checks compared persisted object UIDs, queried the original backend by IP and Service DNS, then deleted it and reached its replacement. Boot peaks use the 90-second whole-guest sample before those checks. They include the OS and the two probe pods. Each successful boot log ends with the boot ID from its JSON capture.

| Profile | Cold boots passed | Sampled guest peaks |
|---|---:|---|
| Slim K3s | 3 | 708, 742, 723 MiB [captures](k3s/boot-1.json) and [last check](k3s/boot-3.txt) |
| KubeSolo with network ordering | 1 | 627 MiB [capture](kubesolo/with-network-online/boot-1.json) and [check](kubesolo/with-network-online/boot-1.txt) |
| KubeSolo with network ordering and 192 MiB Go limit | 3 | 594, 574, 557 MiB [captures](gc/boot-1.json) and [last check](gc/boot-3.txt) |

With the boot collector disabled, K3s passed with 1 GiB provisioned. At 768 MiB it temporarily served the existing backend, then timed out creating its replacement while the guest hit OOM. The kernel killed both a witness process and CoreDNS. It also killed Ubuntu's `fwupd`, which makes the tested OS part of the hardware floor. KubeSolo with corrected network ordering and default Go settings passed at 768 MiB. At 512 MiB it did not complete the functional checks within the test window. These are single observations at each tested allocation. [K3s at 1 GiB](k3s/ram-1024.txt) · [K3s at 768 MiB](k3s/ram-768.txt) · [KubeSolo at 768 MiB](kubesolo/with-network-online/ram-768.txt) · [KubeSolo at 512 MiB](kubesolo/with-network-online/ram-512.txt)

The optional classless local PV bound in the tuned KubeSolo guest. A second pod read the data written by the first pod after it was removed. A volume backed by the guest disk adds no provisioner process.
