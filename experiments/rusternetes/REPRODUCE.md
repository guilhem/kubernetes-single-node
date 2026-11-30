# Run the 64 MB Rūsternetes experiment

The profile runs one Rūsternetes process with local SQLite, a rootful Podman API socket, crun, conmon, a Podman bridge and one CoreDNS pod. It measures the whole Linux guest with two small application witnesses and checks the observed increment against 64,000,000 bytes. The stack uses a Kubernetes-compatible implementation and the public `kubectl` CLI. Scope and measured outcomes are in the [run record](../../results/64mb/RESULTS.md).

Use a disposable amd64 Ubuntu 26.04 systemd VM with two vCPUs, 2 GiB RAM, 8 GiB of disk, cgroup v2 and no swap. Copy `install.sh`, `dns.yaml`, `podman-memory.conf`, the lab's `probe.sh` and `measure.py`, and the built `rusternetes` executable to the same directory in the VM. The installer uses root, binds the API to port 6443 in the guest, enables the rootful Podman socket and creates private keys under `/etc`. The lab admin token expires after 24 hours. Keep the guest and its credentials private.

## Build the control plane

Build the [pinned upstream source](https://github.com/calfonso/rusternetes/tree/e1469c06933c7e50015aa9b1c52d2e9f47976fa5) with the [lab recovery patch](podman-cold-recovery.patch), Rust 1.93.1, a native C toolchain, CMake and `protoc` 33.5. Put `protoc` on `PATH` or set `PROTOC` to its absolute path. Use a build environment with a glibc ABI compatible with the guest. The workspace default for the `rusternetes` package selects SQLite. The [official x86-64 protoc archive](https://github.com/protocolbuffers/protobuf/releases/download/v33.5/protoc-33.5-linux-x86_64.zip) has SHA-256 `24e58fb231d50306ee28491f33a170301e99540f7e29ca461e0e80fd1239f8d1`.

The Rūsternetes patches include upstream source context under the [Apache License 2.0](LICENSE.upstream).

```bash
patch_file=$(realpath experiments/rusternetes/podman-cold-recovery.patch)
git clone https://github.com/calfonso/rusternetes.git
cd rusternetes
git checkout --detach e1469c06933c7e50015aa9b1c52d2e9f47976fa5
git apply "$patch_file"
CARGO_NET_GIT_FETCH_WITH_CLI=true cargo fetch --locked
CARGO_PROFILE_RELEASE_OPT_LEVEL=s CARGO_PROFILE_RELEASE_LTO=false \
  CARGO_PROFILE_RELEASE_CODEGEN_UNITS=8 \
  cargo build --offline --locked --release -j 4 -p rusternetes
```

Run the build commands from the `kubernetes-single-node` lab directory. The patched lab binary was `64,824,080` bytes on disk, with SHA-256 `377eddda601798dac0f717e0a88b75851aefbfb9d027d3ee68c784d417d541f4`. The build path and toolchain can affect binary reproducibility. The measurement uses running memory counters.

## Prepare the VM and check functionality

```bash
sudo apt-get update
sudo apt-get install podman crun nftables
sudo systemctl disable --now apt-daily.timer apt-daily-upgrade.timer \
  fwupd-refresh.timer netavark-firewalld-reload.service \
  netavark-dhcp-proxy.socket netavark-dhcp-proxy.service
sudo systemctl mask apt-daily.timer apt-daily-upgrade.timer fwupd-refresh.timer \
  fwupd.service netavark-firewalld-reload.service \
  netavark-dhcp-proxy.socket netavark-dhcp-proxy.service
sudo systemctl stop podman.socket podman.service

sudo podman pull mirror.gcr.io/library/busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
sudo podman tag mirror.gcr.io/library/busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec docker.io/library/busybox:latest
sudo podman pull docker.io/coredns/coredns@sha256:3e98f280fd601b37411c5fb7075fd9f337833c480f1644970b727ae0af067782
sudo install -D -m 644 podman-memory.conf /etc/systemd/system/podman.service.d/50-memory.conf
sudo bash install.sh ./rusternetes
sudo kubectl --kubeconfig=/etc/rusternetes/admin.conf apply -f dns.yaml
sudo bash probe.sh rusternetes setup
sudo bash probe.sh rusternetes replace
```

The probes should print the correct backend by Pod IP and Service DNS before and after replacement. `install.sh` also checks that an anonymous API write receives HTTP 401 or 403. The static Podman bridge uses `10.89.0.0/24` and disables the bridge's DNS, so the Service names in the probe exercise Kubernetes DNS.

The two units and the Podman containers share `machine.slice` in the disposable VM for cgroup attribution. The Podman and CoreDNS Go limits are soft. The `memory.max` experiment is described in the run record.

## Measure a paired cold run

Save the object UIDs and disable autostart for one boot.

```bash
sudo bash probe.sh rusternetes state > before.txt
sudo systemctl disable rusternetes.service podman.socket
```

Power off the VM from the host and start it again. In the guest, confirm the two services are inactive and that Podman shows no running containers. Wait 20 seconds, then take the bare reference. Start the stack within that same boot.

```bash
for unit in rusternetes.service podman.service; do
  if systemctl is-active --quiet "$unit"; then
    echo "$unit is active" >&2
    exit 1
  fi
done
test -z "$(sudo podman ps -q)" || exit 1
sleep 20
sudo python3 measure.py sample --seconds 60 --interval 2 --audit-processes > bare.json
sudo systemctl enable --now podman.socket rusternetes.service
for attempt in {1..60}; do
  if sudo bash probe.sh rusternetes state > after.txt 2>/dev/null; then break; fi
  sleep 1
done
diff -u before.txt after.txt
if ! sudo bash probe.sh rusternetes verify; then
  sleep 10
  sudo bash probe.sh rusternetes verify
fi
sudo bash probe.sh rusternetes replace
sleep 25
sudo bash probe.sh rusternetes measure 60 > candidate.json
```

The verifier uses the largest observed candidate value minus the smallest bare-OS value. Its raw gate includes the witnesses. The cross-check attributes cgroup charges to the runtime and control plane. `compare` prints the CPU cost and memory estimates, including the result after subtracting witness PSS. Preserve the bare and candidate JSON for each run.

```bash
python3 measure.py verify bare.json candidate.json --limit-bytes 64000000 \
  --require-process rusternetes --require-process podman-service \
  --require-process conmon --require-process coredns --require-process pause \
  --require-complete-cgroup
python3 measure.py compare bare.json candidate.json
```

Repeat with distinct output files. For an unattended recovery test, power the VM off with both units enabled, start it and run `verify` without manually starting either service. Compare `state` against the saved UIDs and run `replace` again.
