#!/usr/bin/env bash
set -euo pipefail
[[ $EUID == 0 && $# == 4 ]] || { echo 'Usage: sudo bash paired.sh prepare|bare|candidate systemd|podman LAB_DIRECTORY RESULT_PREFIX' >&2; exit 2; }
action=$1
profile=$2
lab=$(realpath "$3")
output=$4
[[ $profile == systemd || $profile == podman ]] || exit 2
dropin=/etc/systemd/system/rusternetes.service.d/85-runtime-benchmark.conf
case "$action" in
  prepare)
    # Services must stay disabled for the bare half of the next cold boot.
    systemctl disable rusternetes.service podman.socket
    install -d /etc/systemd/system/rusternetes.service.d
    if [[ $profile == podman ]]; then
      cat >"$dropin" <<'UNIT'
[Unit]
Requires=podman.socket
After=podman.socket
[Service]
UnsetEnvironment=RUSTERNETES_RUNTIME
Environment=DOCKER_HOST=unix:///run/podman/podman.sock
ExecStartPre=/usr/bin/podman ps --quiet
UNIT
    else
      rm -f -- "$dropin"
    fi
    systemctl daemon-reload
    ;;
  bare)
    if systemctl is-active --quiet rusternetes.service || systemctl is-active --quiet podman.service; then
      echo 'Cold boot the guest with both profiles disabled before sampling.' >&2; exit 1
    fi
    test -z "$(systemctl list-units --state=running --plain --no-legend 'systemd-runner-*.service')"
    test -z "$(podman ps --quiet)"
    if [[ $profile == podman ]] && ! podman network exists rusternetes-network; then
      podman network create --disable-dns --subnet 10.89.0.0/24 --gateway 10.89.0.1 rusternetes-network
    fi
    sleep 20
    python3 "$lab/measure.py" sample --seconds 60 --interval 2 --audit-processes >"$output-bare.json"
    ;;
  candidate)
    systemctl start rusternetes.service
    for _ in {1..60}; do
      kubectl --kubeconfig=/etc/rusternetes/admin.conf get nodes --request-timeout=2s >/dev/null 2>&1 && break
      sleep 1
    done
    bash "$lab/probe.sh" rusternetes verify
    sleep 25
    if [[ $profile == systemd ]]; then
      bash "$lab/measure.sh" "$lab/measure.py" "$output-candidate.json"
    else
      bash "$lab/probe.sh" rusternetes measure 60 >"$output-candidate.json"
    fi
    python3 "$lab/measure.py" compare "$output-bare.json" "$output-candidate.json"
    ;;
  *) exit 2 ;;
esac
