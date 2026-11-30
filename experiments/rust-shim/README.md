# Compare containerd shims on K3s

Use the same K3s guest, containerd, runc engine, CNI and workload in both runs. The RuntimeClass selects the Rust shim for new test pods. CoreDNS uses the default shim in both runs.

Build the async shim on Linux amd64 with Rust 1.93.1 and `protoc` 33.5. The upstream source revision is `88e5ca664b8eaf89cbbf775b48c1c69d95be0b60`. Copy this directory's `Cargo.lock` into the upstream checkout, then build with `cargo build --release --locked --bin containerd-shim-runc-v2-rs`. [Upstream project](https://github.com/containerd/rust-extensions/tree/88e5ca664b8eaf89cbbf775b48c1c69d95be0b60/crates/runc-shim)

Copy the built binary and both configuration files into the fresh K3s benchmark guest. Add the runtime handler before creating any test workloads.

```bash
sudo install -m 755 containerd-shim-runc-v2-rs /usr/local/bin/
sudo install -m 644 containerd-config.toml.tmpl /var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.tmpl
sudo systemctl restart k3s
sudo kubectl apply -f runtimeclass.yaml

sudo bash probe.sh k3s density 30
sleep 30
sudo bash probe.sh k3s measure > default-30.json
sudo bash probe.sh k3s clean
sudo bash probe.sh k3s density 30 rustrunc
sleep 30
sudo bash probe.sh k3s measure > rust-30.json
python3 measure.py compare baseline.json default-30.json rust-30.json
```

The Rust run should show 30 `containerd-shim-rust` processes and one default shim for CoreDNS. Use the aggregate PSS and shim counts to calculate memory per pod. Upstream tests on containerd 2.3.7 skip some operations such as PTYs, attach and task resizing. Exercise your runtime operations explicitly before adopting the variant. [Upstream integration run](https://github.com/containerd/rust-extensions/actions/runs/46182780471/job/141095884266)
