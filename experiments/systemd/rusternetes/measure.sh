#!/usr/bin/env bash
set -euo pipefail
[[ $EUID == 0 && $# == 2 && -f $1 ]] || { echo 'Usage: sudo bash measure.sh PATH_TO_MEASURE_PY OUTPUT_JSON' >&2; exit 2; }
export KUBECONFIG=/etc/rusternetes/admin.conf
ids=$(kubectl -n k8s-ram-probe get pods -o jsonpath='{range .items[*]}{.status.containerStatuses[0].containerID}{"\n"}{end}')
args=(--audit-processes)
while IFS= read -r id; do
  [[ $id == systemd://* ]] || { echo "Unexpected witness runtime: $id" >&2; exit 1; }
  args+=(--witness-container-id "$(printf %s "${id#systemd://}" | sha256sum | cut -d' ' -f1)")
done <<< "$ids"
for unit in rusternetes.service systemd-runner.slice; do
  cgroup=$(systemctl show -p ControlGroup --value "$unit")
  [[ -n $cgroup ]] || { echo "Inactive cgroup: $unit" >&2; exit 1; }
  args+=(--cgroup "${cgroup#/}")
done
python3 "$1" sample --seconds 60 --interval 2 "${args[@]}" > "$2"
