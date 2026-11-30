#!/usr/bin/env bash
set -euo pipefail
[[ $EUID == 0 && $# == 1 ]] || { echo 'Usage: sudo bash verify.sh PATH_TO_PROBE_SH' >&2; exit 2; }
export KUBECONFIG=/etc/rusternetes/admin.conf
probe=$(realpath "$1")
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
bash "$probe" rusternetes verify
kubectl -n kube-system wait --for=condition=Ready pod/coredns --timeout=120s
kubectl -n kube-system logs coredns > "$tmp/coredns.log"
grep -F 'CoreDNS-' "$tmp/coredns.log"
rc=0
kubectl -n k8s-ram-probe exec client -- sh -c \
    'echo hello-stdout; echo hello-stderr >&2; exit 42' >"$tmp/out" 2>"$tmp/err" || rc=$?
test "$rc" = 42
grep -Fx hello-stdout "$tmp/out"
grep -Fx hello-stderr "$tmp/err"
test "$(printf 'stdin-check\n' | kubectl -n k8s-ram-probe exec -i client -- cat)" = stdin-check
printf '%s\n' 'CoreDNS readiness and logs, separate stdout/stderr, exit 42 and exec stdin passed.'
