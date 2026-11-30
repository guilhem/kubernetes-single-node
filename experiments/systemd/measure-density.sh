#!/usr/bin/env bash
set -euo pipefail

[[ $EUID == 0 && $# == 1 ]] || { echo 'Usage: sudo bash measure-density.sh OUTPUT_DIR' >&2; exit 2; }
here=$(dirname "$(realpath "$0")")
out=$(realpath "$1")
config=$(mktemp -d /run/systemd-runner-density.XXXXXX)
id="density-$(basename "$config" | cut -d . -f2)"
image='mirror.gcr.io/library/busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec'

cleanup() {
    oci-systemd remove-sandbox "$id"
    rm -r -- "$config"
}
trap cleanup EXIT
export SYSTEMD_RUNNER_CNI_BIN=${SYSTEMD_RUNNER_CNI_BIN:-/usr/lib/cni}
printf '{"id":"%s","uid":"%s","name":"density","hostname":"density","log_directory":"%s"}\n' "$id" "$id" "$config" >"$config/pod.json"
oci-systemd sandbox "$config/pod.json" >/dev/null
args=(--audit-processes --cgroup systemd.slice/systemd-runner.slice)

for count in $(seq 1 10); do
    name="$id-$count"
    printf '{"id":"%s","sandbox_id":"%s","name":"sleep","image":"%s","log_path":"%s.log","command":["sleep","9999999"]}\n' \
        "$name" "$id" "$image" "$name" >"$config/container.json"
    oci-systemd create "$config/container.json" >/dev/null
    oci-systemd start "$name"
    args+=(--witness-container-id "$(printf %s "$name" | sha256sum | cut -d' ' -f1)")
    if [[ $count == 1 || $count == 10 ]]; then
        oci-systemd exec "$name" /bin/true
        sleep 15
        python3 "$here/measure.py" sample --seconds 60 --interval 2 "${args[@]}" > "$out/density-$count.json"
    fi
done
