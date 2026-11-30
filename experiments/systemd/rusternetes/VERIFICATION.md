# Embedded runtime qualification

The lab uses upstream Rūsternetes `e1469c06933c7e50015aa9b1c52d2e9f47976fa5`, the earlier Podman cold-recovery patch and the embedded adapter. Rust 1.93.1 and protoc 33.5 produced a release build using the checked-in Cargo lock. The compiler settings were `CARGO_PROFILE_RELEASE_OPT_LEVEL=s`, `CARGO_PROFILE_RELEASE_LTO=false`, `CARGO_PROFILE_RELEASE_CODEGEN_UNITS=8`, four Cargo jobs, and `--offline --locked --release`. The incremental patch passed `git apply --check` on a clean checkout containing only the required cold-recovery patch.

## Functional observations

The disposable Ubuntu VM ran systemd 261.3 on amd64 with four vCPUs, a rootful bridge/host-local CNI, SQLite on disk and an authenticated local API. The all-in-one installer downloaded `kubectl` v1.36.6 and verified its SHA-256. It read the Node with the lab credential and required an anonymous namespace write to return 401 or 403.

On the first working numeric-credential pair, `rusternetes` SHA-256 was `44b30d8bff96fae8625ccd9922512c815eef5cabd6e4404ef5ab703c643a31e2` and the static init SHA-256 was `cf807b332d85078ca3703bc28789f1f89e38c0e99f9036f3729679544197af24`. CoreDNS 1.14.4 reached Ready and used the projected CA and token to watch the API. Its logs returned the actual startup banner. The client reached backend `server-e9b121e2-412c5` over both its direct IP and its Service DNS. After deleting that Pod, the Deployment produced `server-e9b121e2-7a5f6` at 10.89.0.8 and both paths returned the new name. A separate exec probe verified distinct stdout and stderr, exit status 42, and input through a pipe. Restarting only `rusternetes.service` preserved the namespace, Deployment and Service UIDs and passed the same checks.

| Object | Persisted UID |
| --- | --- |
| Namespace `k8s-ram-probe` | `0501934a-6f9a-4e11-82b5-d698fa9c9d41` |
| Deployment `server` | `7711e395-b524-4b8d-8f84-8550e20ac3e5` |
| Service `server` | `6190a85e-6852-4d75-9a46-3b97672e58c0` |

## Why the first integration failed

* The original runtime rejected the kubelet’s regular-file bind at `/dev/termination-log`. The fixed validation permits that exact target for a regular non-symlink source.
* CoreDNS uses UID 65532. The original unit asked systemd to resolve that UID through the host user database and failed with `217/USER`. The launcher now applies the numeric OCI credentials inside the unit.
* The original service proxy masqueraded all locally sourced packets. With Ubuntu’s stub resolver this made `dig @127.0.0.53 mirror.gcr.io` time out, while querying the upstream DNS directly worked. Removing only the LOCAL masquerade rule immediately restored DNS and the registry’s anonymous HTTP 401 response. The embedded profile uses the existing DNAT-specific masquerade rule and the configured CNI bridge.
* Sending the exec exit status followed by a WebSocket close frame with no status made `kubectl` report 1005 and exit 1 even after a command returned 42. Sending normal closure 1000 after the Kubernetes Status frame preserved the actual exit status.
* A four-second idle trace on the first working pair counted 232 `Hello`, 232 `GetUnit`, 457 `GetAll`, 457 `GetNameOwner`, 462 `AddMatch` and 458 `RemoveMatch` calls. Each status lookup reconnected to the bus and refreshed all containers. The benchmark version uses a shared bus connection, direct property reads and a status refresh scoped to the selected container.

## Matched measurements

The six windows use the same executable pair. Control plane SHA-256 is `804ed04776e81d6b2eee7a7620cdbda013b17c53603de889e50fcf47e2a86872`. Static init SHA-256 is `11b39f9a62bfbd46332305436a5d0cf635b29cf867a36d7953c6ace66e12cab3`. Both runtime implementations are present in that one executable. Selecting the Podman profile enables rootful Podman 5.8.6, its three pause containers and crun/conmon. The embedded profile uses three service units with their launchers and application processes. The Linux packages and CoreDNS, HTTP and client fixtures are identical. The matched binary precedes the additional API streaming and private-registry work. The [benchmark instructions](BENCHMARK.md) give the commands, ordering and cgroup attribution.

Ubuntu 26.10 ran kernel `7.3.0-11-generic`, systemd `261.3-0ubuntu3`, CNI plugins `1.9.1+ds1-1`, skopeo `1.22.0+ds1-1`, umoci `0.6.0+ds-1` and Podman `5.8.6+ds1-2`. Every pair has the same boot ID for its bare and active samples. The six pairs have distinct boot IDs. Each window ran for 60 seconds at a two-second interval. Service DNS and direct HTTP succeeded before every active window.

| Window | Guest Δ | Guest Δ p95 | Raw peak Δ | Cgroup anon + kernel | Process PSS | CPU Δ |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| podman 1 | 65.1 | 79.6 | 82.9 | 51.0 | 175.1 | 145.8 |
| systemd 1 | 25.6 | 26.6 | 30.7 | 27.1 | 110.7 | 270.3 |
| systemd 2 | 29.5 | 32.5 | 35.3 | 27.5 | 112.1 | 240.8 |
| podman 2 | 57.7 | 58.7 | 61.4 | 51.5 | 168.3 | 280.8 |
| podman 3 | 63.2 | 65.4 | 68.6 | 50.4 | 167.6 | 100.0 |
| systemd 3 | 37.6 | 38.2 | 41.4 | 27.5 | 111.8 | 169.3 |

Memory figures are MiB. Guest Δ is the candidate median of `MemTotal − MemAvailable − witness PSS` minus bare median usage. The p95 uses the same bare median. Raw peak Δ includes the application witnesses and subtracts the minimum bare usage from the maximum candidate usage. The cgroup column totals anonymous and kernel memory in the disjoint selected roots and subtracts witness PSS. Process PSS includes the classified stack processes and excludes application witnesses. CPU Δ gives mean guest-wide additional millicores over the paired baseline. Higher values represent more busy CPU time. File-backed executable pages contribute to PSS and are partly reclaimable in the guest-wide memory calculation. The columns quantify different properties of this VM.

Across the three paired medians, Podman used 63.2 MiB and the embedded runtime used 29.5 MiB on the guest estimate, a difference of 33.7 MiB. With cgroup anonymous and kernel memory, the medians were 51.0 and 27.5 MiB. Process PSS medians were 168.3 and 111.8 MiB. For CPU, the respective medians were 145.8 and 240.8 millicores, with overlapping ranges. These are three observations on one machine with three Pods. Once the shared connection and scoped lookups were in place, the same four-second idle D-Bus trace counted 37 `GetUnit` and 71 `Get` calls. It captured zero `Hello`, `GetAll`, `AddMatch` and `RemoveMatch` calls.

The [raw observations](evidence) retain every sample as gzip-compressed JSON. Run `python3 summarize.py evidence` in this directory to reproduce the table. The [measurement protocol](BENCHMARK.md) explains how to collect another series.

## Unattended recovery and extended API checks

With the matched binary and `rusternetes.service` enabled, an additional VM restart recovered all three Pods without a manual service start. Direct Pod IP and Service DNS returned the pre-reboot Pod name. The CoreDNS logs, stdin, split stdout/stderr and exit-42 probes passed. The three object UIDs above remained identical. A replacement changed the backend to `server-e9b121e2-5b14d` at 10.89.0.5 and both paths returned the new identity.

A subsequent run outside the memory windows used the `REGISTRY_PROBE_CLIENT` callback with a real local TLS Distribution registry, bcrypt credentials and `imagePullPolicy: Always`. An isolated namespace referencing a missing local Secret could not pull. Two Pods in the authorized namespace reached Ready and executed a command using first an explicit Pod Secret, then a ServiceAccount Secret. The registry-scope/credential-decoding Rust unit test passed separately.

The actual `kubectl port-forward --address 127.0.0.1 pod/SERVER :8080` exited with “No ports specified for port forwarding”. The API handler requires ports in the URL before protocol negotiation. Its public `v4.channel.k8s.io` WebSocket accepted `?ports=8080`, returned both little-endian channel headers and forwarded a real HTTP request to the correct Pod. Standard `kubectl attach -i` sent one line to a BusyBox `cat` primary process with stdinOnce and returned that same line. The old SPDY attach handler remains a stub.

The final feature binary had SHA-256 `3ba93a623f3897b23a4718fb0e0c8791c514642dbe1a947c884f0518c96e81a6` with static init `52223ab398cd5719ad319325f05308e016446d5b25d886f5cb41a9dee813bc84`. A real BusyBox process wrote a marker and exited 42, then its replacement wrote another marker and continued emitting output. The kubelet stored the terminated container ID in lastState before removing the old attempt. Current logs, one line appended after opening `--tail=0 --follow`, and the previous attempt's marker all matched. The same final executable repeated the DNS, HTTP, exec, attach and private-registry checks, with the same persistent object UIDs. See the [actual command output](evidence/final-functional.txt).
