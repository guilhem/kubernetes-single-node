# Compare Podman with the embedded systemd runtime

The paired benchmark runs the same Rūsternetes binary, SQLite database, Deployment, client Pod, CoreDNS configuration and Service objects on one VM. Each pair starts from a separate cold boot and measures the bare guest before activating its selected runtime. The JSON files include process PSS, control-group memory and CPU, and guest-wide memory. Guest-wide deltas include cache reclaim. Use the process and control-group counters as independent checks.

## Prepare both profiles

Start with [the working embedded cluster](INTEGRATION.md). Verify the HTTPS API, Service DNS and the HTTP witness. Copy `paired.sh`, this directory’s `measure.sh`, the lab’s `measure.py` and `probe.sh`, and `experiments/rusternetes/podman-memory.conf` to the same guest directory. Keep the version and VM hardware fixed for the full series. Run these preparation commands in that directory as root. They are intended for a disposable VM.

```sh
apt-get update
apt-get install podman crun netavark
install -D -m 644 podman-memory.conf /etc/systemd/system/podman.service.d/50-memory.conf
systemctl daemon-reload
systemctl mask --now apt-daily.timer apt-daily-upgrade.timer fwupd-refresh.timer fwupd.service \
  netavark-firewalld-reload.service netavark-dhcp-proxy.socket netavark-dhcp-proxy.service
busybox='mirror.gcr.io/library/busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec'
podman pull "$busybox"
podman tag "$busybox" docker.io/library/busybox:latest
podman pull docker.io/coredns/coredns@sha256:3e98f280fd601b37411c5fb7075fd9f337833c480f1644970b727ae0af067782
mkdir -p observations
```

The Podman sandbox implementation requires the BusyBox tag for its pause process. The embedded runtime already populated its OCI cache during cluster verification. The temporary runtime profile only changes service environment and dependencies. Podman runs with the supplied 10 MiB Go memory target, GC percentage of 30 and one Go processor. Both sides retain the same settings for CoreDNS, the Kubernetes API and its clients. The Linux guest has the same installed packages and timer masks throughout.

## Run one pair

For Podman pair 1, run the following commands as root in the directory containing the scripts. The `prepare` operation disables autostart for the control plane and Podman socket and selects the next runtime. Power the VM off and back on between preparation and sampling, or restart it with the VM manager. The runner services are transient and disappear when the VM reboots.

```sh
bash paired.sh prepare podman "$PWD" "$PWD/observations/podman-1"
```

After the fresh boot, return to the same directory and run both commands.

```sh
bash paired.sh bare      podman "$PWD" "$PWD/observations/podman-1"
bash paired.sh candidate podman "$PWD" "$PWD/observations/podman-1"
```

`bare` checks that the cluster service, Podman service and application units are inactive, initializes the local Podman state with a read-only `podman ps` operation for both profiles, waits 20 seconds, then collects 60 seconds at two-second intervals. It creates the Podman bridge configuration when first needed. `candidate` starts the selected stack, waits for the production-style Deployment, client, direct Pod IP and Service DNS checks to pass, waits 25 seconds, and collects another 60 seconds. Podman remains socket-activated only in its own active window. The first pull and cold package installation are outside the sampling windows.

Repeat the procedure in this order. The profile and number form the filename prefix for each pair.

| Window | Profile | Pair |
| --- | --- | --- |
| 1 | Podman | 1 |
| 2 | systemd | 1 |
| 3 | systemd | 2 |
| 4 | Podman | 2 |
| 5 | Podman | 3 |
| 6 | systemd | 3 |

The `paired.sh` profile arguments are lowercase. Save each `NAME-bare.json` and `NAME-candidate.json` together. The following command recomputes the per-pair console report from the raw observations.

```sh
python3 measure.py compare observations/systemd-1-bare.json observations/systemd-1-candidate.json
```

## Check unattended operation

Switch back to the embedded profile after the series. The first command clears the Podman drop-in. Enable the control-plane unit again, reboot, and check operations without starting the unit manually.

```sh
bash paired.sh prepare systemd "$PWD" "$PWD/observations/recovery"
systemctl enable rusternetes.service
# Reboot the guest, then run:
bash verify.sh ./probe.sh
bash probe.sh rusternetes replace
```

The [run record](VERIFICATION.md) identifies the executable hashes, guest versions and measured outcomes.
