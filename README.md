# Single-node Kubernetes memory lab

Measure how much RAM and CPU a single-node Kubernetes stack adds to a bare Linux guest. The lab compares slim K3s, KubeSolo and Rūsternetes with two container backends, using working Pods and Service DNS as the functional check.

## What the measurements show

![Rūsternetes median incremental RAM on the same guest was 63.2 MiB with tuned Podman and 29.5 MiB with sdoci.](assets/readme/rusternetes-memory.svg)

On one systemd 261 VM running three Pods, Rūsternetes used a median **63.2 MiB** above bare Linux with tuned Podman and **29.5 MiB** with sdoci, after subtracting application-process PSS. Each backend has three paired observations. Median additional CPU went from **146m** to **241m**, with overlapping ranges. [Matched measurements](experiments/systemd/rusternetes/VERIFICATION.md#matched-measurements)

In a separate comparison, idle overhead was **356 MiB** for slim K3s and **316 MiB** for KubeSolo. Both profiles served traffic by direct Pod IP and Service DNS after replacing a Deployment backend. [K3s and KubeSolo results](results/RESULTS.md)

## Reproduce a result

Recalculate the six Rūsternetes observations from their saved JSON. From the lab root, run this command with Python 3.

```sh
python3 experiments/systemd/rusternetes/summarize.py experiments/systemd/rusternetes/evidence
```

The table prints guest RAM deltas, observed peaks, cgroup memory, process PSS and CPU for each of three cold boots per backend.

## Choose an experiment

| Goal | Start here |
| --- | --- |
| Compare slim K3s and KubeSolo on fresh guests | [Run the comparison](#run-the-comparison) |
| Run OCI workloads as systemd services, with Rūsternetes or upstream kubelet | [Reproduce the systemd experiments](experiments/systemd/REPRODUCE.md) |
| Inspect overhead by process, cgroup or feature | [Read the measurements](#read-the-measurements) and [trace reduction options](DESIGN.md) |

The [sdoci runtime](https://github.com/guilhem/sdoci) runs application processes as transient systemd services. The lab pins it at `experiments/systemd/runner` for the direct and embedded experiments. Upstream kubelet uses the separate [cri-sdoci adapter](https://github.com/guilhem/cri-sdoci). Access to the corresponding private repository is required for each build.

## Find your way around

- `install.sh` sets up a comparison profile. `probe.sh` exercises Pods, Services and recovery.
- `measure.py` samples process PSS, cgroups and guest usage. It compares saved windows against the paired baseline.
- [experiments/](experiments/) holds runtime builds and reproduction steps. [results/](results/) holds measurements and transcripts.

## Run the comparison

Use two fresh amd64 Ubuntu 26.04 systemd guests with cgroup v2, two vCPUs, 2 GiB provisioned RAM and 8 GiB of disk per guest. Start both from the same image. Run without swap and keep the same OS services active across guests. Allow downloads from GitHub and the container registries used by Kubernetes and the probes. The installer needs root and starts a Kubernetes service, so run it inside the disposable guests.

Copy `install.sh`, `measure.py` and `probe.sh` into each guest and change to that directory. Include `kubesolo-network-online.conf` for KubeSolo and `boot-sample.service` for the boot test. Run the following once per guest. Set `profile=kubesolo` on the second guest.

```bash
profile=k3s
sudo python3 measure.py sample > baseline.json
sudo bash install.sh "$profile"
sudo bash probe.sh "$profile" setup
sudo bash probe.sh "$profile" replace
sudo bash probe.sh "$profile" clean
sleep 30
sudo bash probe.sh "$profile" measure > idle.json
for count in 1 10 30; do
  sudo bash probe.sh "$profile" density "$count"
  sleep 30
  sudo bash probe.sh "$profile" measure > "pods-$count.json"
done
python3 measure.py compare baseline.json idle.json pods-{1,10,30}.json
sudo bash probe.sh "$profile" clean
```

The network probe prints the backend pod it reached by direct IP and through Service DNS. `replace` deletes that backend, waits for its Deployment to recreate it, and checks both paths against the new pod. The comparison prints the median and p95 overhead in MiB, the maximum observed guest memory, the mean CPU in millicores and the component PSS. Keep the JSON to inspect individual samples and cgroups.

## Measure boot memory and recovery

Install the boot collector in each guest. The sampler starts before the Kubernetes systemd unit and records the first 90 seconds from sampler start.

```bash
sudo install -d /opt/k8s-ram
sudo install -m 644 measure.py probe.sh /opt/k8s-ram/
sudo install -m 644 boot-sample.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable boot-sample.service
sudo bash probe.sh "$profile" setup
sudo bash probe.sh "$profile" state > before-boot.txt
```

Power off the guest and start it again. Give the boot collector 90 seconds before running probes. Save the output of `state` again and `diff` it against `before-boot.txt`. Run `verify` to check the existing workload and `replace` to prove the Deployment can create a fresh pod. Record `identity` before and after a runtime restart to verify that the original container IDs and start times survive. K3s starts containerd as a child. KubeSolo embeds containerd in its service, so restarting its bundled runtime also restarts the control plane.

After the boot collector completes, copy `/var/tmp/k8s-ram-boot.json` off the guest before the next boot. Check `boot_id` for every boot and repeat three times. Use the `Host used … sampled max` row from `measure.py compare` as the guest boot peak. A one-second cadence can miss shorter spikes. Find a RAM floor by reducing provisioned memory on the stopped guest and repeating the same functional test, with the same disk and pre-pulled images. Record the tested step sizes with the result.

## Choose the storage and network features

The network probes cover pod IPs, `ClusterIP` and cluster DNS. The guide uses a local bridge with masquerading configured for egress, a single DNS replica and local SQLite for Kubernetes state. The KubeSolo unit waits for the guest network to be online before detecting its IPv4 address. The lab excludes ingress, an external load balancer for applications, metrics-server and dynamic persistent volume provisioning. KubeSolo assigns pods directly to the node. The normal Kubernetes scheduler in K3s provides additional placement checks, including resource requests.

For a persistent application volume, use the [static volume example](local-volume.yaml). Create `/var/lib/ram-local-data` on the node. Replace `NODE_HOSTNAME` with the value of the node's `kubernetes.io/hostname` label, then apply the manifest with the kubeconfig printed by `install.sh`. The `ram-local-claim` PVC should become `Bound` in `default` and can be mounted there. It is prebound to a named PV and uses the `Retain` reclaim policy. The directory remains on the guest disk after application or claim deletion. Its capacity field is a binding attribute, so use filesystem quotas or a dedicated filesystem if the volume needs a hard limit. [Local volumes](https://kubernetes.io/docs/concepts/storage/volumes/#local)

## Try the measured reductions

For KubeSolo, copy [the Go memory drop-in](experiments/kubesolo-limit.conf) into the guest. Kubernetes and its embedded containerd will restart when you apply it.

```bash
sudo install -D -m 644 kubesolo-limit.conf /etc/systemd/system/kubesolo.service.d/50-gomemlimit.conf
sudo systemctl daemon-reload
sudo systemctl restart kubesolo
```

Recheck the network and sample memory and CPU under the same workload. `GOMEMLIMIT` is a soft Go runtime limit. Lower values can increase GC CPU. To revert, remove `50-gomemlimit.conf`, reload systemd and restart KubeSolo. [Go GC guide](https://go.dev/doc/gc-guide)

For K3s, use [the Rust shim experiment](experiments/rust-shim/README.md) when the memory cost grows with pod count.

## Read the measurements

`MemTotal − MemAvailable` gives the system-level memory estimate. The main overhead subtracts the same guest's bare-OS median and the PSS of witness containers. App file-cache and kernel charges cannot be assigned exactly by this estimate. Cgroup totals include charged file cache and kernel memory. Use disjoint cgroup totals and PSS as alternative views for attribution. CPU covers the guest and includes the collector and witness activity. One CPU core at full utilization is `1000m`. [Linux proc accounting](https://docs.kernel.org/filesystems/proc.html) · [cgroup v2](https://docs.kernel.org/admin-guide/cgroup-v2.html)

The initial steady-state targets were **256 MiB** and **128 MiB** of incremental overhead for the control plane, node agent, runtime, sandboxes, shims and cluster networking. Use the [boot procedure](#measure-boot-memory-and-recovery) to measure the RAM needed to start the entire machine.
