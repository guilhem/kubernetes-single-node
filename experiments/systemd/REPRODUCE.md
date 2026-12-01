# Run OCI containers directly under systemd

This experiment uses sdoci to run OCI application containers directly under systemd on a single Linux node. Rūsternetes embeds the Rust runtime. The separate cri-sdoci adapter serves CRI v1 to an upstream Kubernetes kubelet. systemd owns each container unit and its cgroup. One small process inside the unit handles exec, attached streams and CRI logging.

Use a disposable Linux VM with systemd 261 or later, cgroup v2, OverlayFS, and root access. The tests use Ubuntu 26.10 amd64 with systemd 261.3. Use a host with Rust 1.93.1 or later and a Linux C toolchain. Build against a libc compatible with the guest. Access to the private sdoci repository is needed to populate the submodule.

## Run two containers in one sandbox

Initialize the submodule and build from the lab root.

~~~sh
git submodule update --init experiments/systemd/runner
cd experiments/systemd/runner
cargo build --locked --release --bin sdoci
cargo rustc --locked --release --bin sdoci-init -- -C target-feature=+crt-static
~~~

With Cargo's default target directory, copy both executables from `target/release/` and copy `bridge.json`, `probe-direct.sh`, `probe-exec.sh` and `probe-stream.py` from the submodule's `tests/` directory. Run the following inside the guest from the directory containing the copied files.

~~~sh
sudo apt-get update
sudo apt-get install -y containernetworking-plugins skopeo umoci jq
sudo install -D -m 755 sdoci /usr/local/bin/sdoci
sudo install -D -m 755 sdoci-init /usr/local/libexec/sdoci-init
sudo install -D -m 644 bridge.json /etc/systemd-runner/bridge.json
sudo sysctl -w net.ipv4.ip_forward=1
sudo bash probe-direct.sh setup
sudo bash probe-exec.sh
sudo python3 probe-stream.py
~~~

The first probe checks that two BusyBox containers share localhost, keep independent writable roots and return separate stdout and stderr with exit code 42. The second runs an image with no shell under UID 65532 and tests namespace isolation, credentials, a read-only root with a writable mounted file, orphan reaping and the last log records of a short-lived container. The pause binary in that probe is a fixture. The last probe checks attach, log rotation and a terminal resize.

Run the first probe again with the verify argument to connect from a fresh CLI process to existing containers. Use its cleanup argument to remove the test sandbox. The runtime stores container and image records in /var/lib/systemd-runner and puts private exec sockets and Pod namespace handles in /run/systemd-runner.

## Embed the runner in Rūsternetes

Build the pinned Rūsternetes revision with the embedded backend patch, boot it in a dedicated guest, and verify Service DNS, logs and exec with the Kubernetes probes. [Rūsternetes integration guide](rusternetes/INTEGRATION.md)

## Use the upstream kubelet

The private cri-sdoci repository contains the CRI server and the kubelet fixtures. Follow its installation guide to run a static Pod through the CRI socket or use kubeadm to exercise CoreDNS, Services and streaming in a disposable guest. [cri-sdoci installation guide](https://github.com/guilhem/cri-sdoci/blob/c38a2e40d291ff9098c90ff2198010b35a956c71/README.md) · [Kubelet test guide](https://github.com/guilhem/cri-sdoci/blob/c38a2e40d291ff9098c90ff2198010b35a956c71/tests/kubelet/TESTING.md)

## Scope of the direct execution profile

Linux capabilities are bounded in a private user namespace. Mounted roots get private PID and mount namespaces, and ordinary containers in one sandbox share network and IPC namespaces. The broker runs as the namespace init and starts the application under the same execution restrictions. It drains logs when the application exits and passes back the application's exit code.

The runtime uses Skopeo and umoci on demand for image transfer and extraction. The unpacked root is shared by images with the same selected manifest digest, with a separate writable upper directory for each container attempt. Skopeo selects the host platform and accepts supported registry credentials through a temporary root-only file.

To verify an authenticated transfer, copy `tests/probe-auth.sh` from the sdoci submodule into the guest. Install the `docker-registry` and `apache2-utils` packages, then run `sudo bash probe-auth.sh`. The probe creates a temporary loopback TLS registry and removes its data and credentials.

Start with ordinary Pod workloads. Review the adapter's unsupported fields before deploying workloads requiring privileged mode, custom security profiles, device passthrough, non-default namespace modes, or custom Linux resource controls.

## Repeat the runtime measurements

Copy the lab's `measure.py` and the submodule's `tests/probe-direct.sh` beside `measure-runtime.sh` in the guest. Prepare the BusyBox image in both runtimes before measuring. Use the same guest and OS services for both profiles. Run `measure-runtime.sh` with the `bare` profile after a restart, then with `systemd` or `podman`. The second argument specifies the output JSON path. The Podman run uses the lab Go memory settings and a non-expiring API service. [Podman Go memory settings](../rusternetes/podman-memory.conf) · [Measurement record](../../results/systemd/RESULTS.md)

Run `measure-density.sh` with an existing output directory while the other test workloads are stopped. It starts one then ten identical containers, collects both windows and deletes its temporary Pod.

Run `benchmark-init.sh` to compare sdoci-init with the same application running directly as PID 1 at each density. [Procedure and results](../../results/systemd/init-vs-pid1/RESULTS.md)

The [systemd whiteout investigation](upstream/VALIDATION.md) describes the local patch and its tests.
