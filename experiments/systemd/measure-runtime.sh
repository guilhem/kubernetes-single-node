#!/usr/bin/env bash
set -euo pipefail

case "$#" in
  2) ;;
  *) echo 'Usage: sudo bash measure-runtime.sh bare|systemd|podman OUTPUT.json' >&2; exit 2 ;;
esac
[[ $EUID == 0 ]] || exit 1
here=$(dirname "$(realpath "$0")")
output=$2
image='mirror.gcr.io/library/busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec'
export SYSTEMD_RUNNER_CNI_BIN=${SYSTEMD_RUNNER_CNI_BIN:-/usr/lib/cni}
args=(--audit-processes)
require_inactive() {
  for unit in "$@"; do
    if systemctl is-active --quiet "$unit"; then
      echo "Stop $unit before sampling this profile." >&2
      exit 1
    fi
  done
}
case "$1" in
  bare)
    require_inactive podman.service rusternetes.service oci-systemd-cri.service runner-cri-test.service
    test -z "$(systemctl list-units --state=running --plain --no-legend 'systemd-runner-*.service')"
    ;;
  systemd)
    require_inactive podman.service
    bash "$here/probe-direct.sh" start
    args+=(--cgroup systemd.slice/systemd-runner.slice)
    for id in probe-server probe-client; do
      args+=(--witness-container-id "$(printf %s "$id" | sha256sum | cut -d' ' -f1)")
    done
    ;;
  podman)
    test -z "$(systemctl list-units --state=running --plain --no-legend 'systemd-runner-*.service')"
    systemctl start podman.socket
    curl --fail --silent --show-error --unix-socket /run/podman/podman.sock http://local/_ping >/dev/null
    args+=(--cgroup machine.slice)
    podman pod create --name systemd-runner-reference >/dev/null
    podman run --pull=never --pod systemd-runner-reference --name sdcr-server -d "$image" sh -ec \
      'mkdir -p /www; echo server > /www/index.html; echo ready; exec httpd -f -p 8080 -h /www'
    podman run --pull=never --pod systemd-runner-reference --name sdcr-client -d "$image" sleep 9999999
    for name in sdcr-server sdcr-client; do
      args+=(--witness-container-id "$(podman inspect "$name" --format '{{.ID}}')")
    done
    test "$(podman exec sdcr-client wget -qO- http://127.0.0.1:8080/)" = server
    ;;
  *) exit 2 ;;
esac

sleep 20
python3 "$here/measure.py" sample --seconds 60 --interval 2 "${args[@]}" > "$output"
