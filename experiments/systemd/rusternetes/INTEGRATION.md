# Run Rūsternetes with the embedded systemd runtime

This single-node experiment links oci-systemd into the Rūsternetes process alongside the Kubernetes-compatible control plane, scheduler, controllers, kubelet and service proxy. PID 1 supervises a transient service per application container. A Pod has persistent network and IPC namespace mounts and one bridge address. CoreDNS, its service account, the HTTP Deployment, the client and both Services use the Kubernetes API.

## Build and install in a disposable VM

Use a Linux build host with Rust 1.93.1, a C toolchain, CMake, Git and protoc 33.5. The script fetches upstream Rūsternetes at `e1469c06933c7e50015aa9b1c52d2e9f47976fa5`, applies the lab's cold-recovery patch and this adapter, and copies the oci-systemd core from the submodule. Cargo resolves from the checked-in lockfiles. Allow disk space for both the Rust artifacts and the OCI layers. The first build requires access to GitHub, the private oci-systemd repository and crates.io.

Run the following from the lab's `kubernetes-single-node` directory, with `TMPDIR` pointing at disk-backed build storage. The output directory must be new.

```sh
git submodule update --init experiments/systemd/runner
bash experiments/systemd/rusternetes/build.sh "$PWD/rn-systemd-binaries"
```

Copy the two executables to a fresh systemd 261 Linux amd64 VM alongside the files listed below. The installer creates a local HTTPS API on port 6443, its signing key, a private lab kubeconfig with a 24-hour admin token, an opt-in service and IPv4 forwarding. It uses the fixture's `10.89.0.0/24` bridge and `10.96.0.0/12` Service range. Choose a guest network outside both subnets when provisioning the VM. Use these commands inside the guest, from the folder containing the copied files.

| Source in the lab | Guest filename |
| --- | --- |
| `experiments/systemd/rusternetes/install.sh` | `install.sh` |
| `experiments/systemd/rusternetes/verify.sh` | `verify.sh` |
| `experiments/systemd/runner/tests/bridge.json` | `bridge.json` |
| `experiments/rusternetes/dns.yaml` | `dns.yaml` |
| `probe.sh` | `probe.sh` |

```sh
sudo apt-get update
sudo apt-get install skopeo umoci containernetworking-plugins iptables iproute2 curl openssl python3
sudo bash install.sh ./rusternetes ./oci-systemd-init ./bridge.json
sudo kubectl --kubeconfig=/etc/rusternetes/admin.conf apply -f dns.yaml
sudo bash probe.sh rusternetes setup
sudo bash verify.sh ./probe.sh
sudo bash probe.sh rusternetes replace
```

A successful check prints the same server name through its Pod IP and Service DNS. The exec probe captures separate outputs, exits with 42, and echoes bytes sent over stdin. CoreDNS serves real Service records using a projected token, trusted CA and a mounted ConfigMap. The fresh installer fails if the guest already contains cluster credentials. Install the control-plane binary and the statically linked companion `oci-systemd-init` built from the same runtime source together.

## Exercise recovery

```sh
sudo bash probe.sh rusternetes state > before.txt
sudo systemctl restart rusternetes
sudo bash verify.sh ./probe.sh
sudo bash probe.sh rusternetes state | diff -u before.txt -
```

Power the VM off and on with the unit enabled. After logging back in, repeat the final two commands. A replacement must keep the namespace, Service and Deployment UIDs while returning a new backend Pod name. Inspect the resulting unit and process layout using these commands.

```sh
sudo systemctl list-units 'systemd-runner-*.service'
sudo kubectl --kubeconfig=/etc/rusternetes/admin.conf get pods -A -o wide
sudo journalctl -b -u rusternetes
```

## Check streaming and private pulls

Install `python3-websockets`, copy `probe-forward.sh` and `probe-streams.sh` to the guest, and run `sudo bash probe-streams.sh`. It exercises the upstream port-forward protocol, restarts a logging container after exit 42, then checks previous, current and follow output and attaches stdin to a running process. The v4 WebSocket with an explicit `?ports=8080` query reached the backend. Standard `kubectl port-forward` v1.36.6 was rejected with “No ports specified for port forwarding”. Its negotiated stream supplies ports after upgrading, while the upstream server requires them in the URL before upgrade. The upstream handler dials the routable Pod IP, so the fixture listener binds beyond localhost.

To check image credentials, install `docker-registry`, `apache2-utils` and `jq` in the disposable guest. Copy `experiments/systemd/runner/tests/probe-auth.sh` and this directory’s executable `probe-pull.sh` into the same folder. Run `sudo env REGISTRY_PROBE_CLIENT="$PWD/probe-pull.sh" bash probe-auth.sh`. The fixture serves an authenticated TLS registry on the loopback interface and removes its temporary certificate and credentials at exit. The callback uses a new namespace pair, verifies that the unauthenticated Pod fails, then runs one Pod with its own Secret and one through its ServiceAccount.

## Integration boundaries

* `RUSTERNETES_RUNTIME=systemd` selects the embedded runtime for the kubelet and API server. Native bridge CNI (`bridge`, `host-local`) owns the Pod IP. The service proxy reads that bridge configuration before the first Pod exists. Its local NodePort/ClusterIP masquerading follows destination NAT so the host loopback DNS stub can continue resolving OCI registries.
* Image preparation calls skopeo and umoci. Concurrent requests for one reference share the in-flight pull. Pod UID and container attempt ID link engine records to Pods. The Rūsternetes runtime still has node-wide volume directories and aliases keyed by Pod name. Give every Pod a distinct name across namespaces on this experimental node.
* Pod file/config/credential projections use the kubelet volume manager. The runtime supports ordinary isolated Pods, a numeric UID/GID, read-only root filesystems and supported bind mounts. Custom Pod DNS settings, privileged Pods, host namespace sharing, host ports and CSI/Docker named volumes are outside this adapter profile.
* Private image pulls use namespace-local Pod imagePullSecrets, or the selected ServiceAccount when the Pod has none. Docker config JSON and legacy dockercfg Secrets accept exact Docker registry hosts and optional repository path prefixes. The runtime sends matched credentials only to the same registry. Pulls issued with distinct Secret versions do not share a download. Registry credential-helper and glob entries are outside this adapter.
* `kubectl logs` reads the active attempt's CRI log. The native handler supports timestamps, since, tail and byte bounds. Follow streams appended CRI records. Previous resolves the last terminated container ID in Pod status and reads that attempt under the same Pod UID. Previous logs depend on retained files. Native streaming exec and attach use Kubernetes WebSocket channels. Legacy SPDY attach retains upstream limitations. Noninteractive SPDY uses the synchronous runner path.
* Runtime and application cgroups are independent. The earlier Podman-oriented `probe.sh rusternetes measure` looks for Podman IDs and pause processes. Copy this directory’s `measure.sh` and the lab’s `measure.py` into the guest. Run `sudo bash measure.sh ./measure.py candidate.json`. The script derives the witness cgroup hashes from Kubernetes container IDs and samples both the control plane and runtime slice.
