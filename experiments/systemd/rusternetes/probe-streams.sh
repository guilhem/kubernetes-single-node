#!/usr/bin/env bash
set -euo pipefail
[[ $EUID == 0 ]] || exit 2
export KUBECONFIG=/etc/rusternetes/admin.conf
ns=k8s-ram-probe
name=history-$$
attach=attach-$$
tmp=$(mktemp -d)
pid=
cleanup() {
    [[ -z $pid ]] || { kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; }
    kubectl -n "$ns" delete pod "$name" "$attach" --ignore-not-found --wait=false >/dev/null || true
    rm -rf -- "$tmp"
}
trap cleanup EXIT
check_logs() {
    kubectl -n "$ns" apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $name}
spec:
  restartPolicy: Always
  automountServiceAccountToken: false
  containers:
  - name: logger
    image: mirror.gcr.io/library/busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
    command:
    - sh
    - -ec
    - |
      if [ ! -f /state/once ]; then
        touch /state/once
        echo previous-attempt
        sleep 3
        exit 42
      fi
      echo current-attempt
      while true; do echo live-line; sleep 1; done
    volumeMounts: [{name: state, mountPath: /state}]
  volumes: [{name: state, emptyDir: {}}]
YAML
    for _ in {1..100}; do
        if kubectl -n "$ns" logs "$name" 2>/dev/null | grep -Fxq current-attempt; then break; fi
        sleep 1
    done
    kubectl -n "$ns" logs "$name" | grep -Fx current-attempt
    kubectl -n "$ns" logs "$name" --tail=0 --follow >"$tmp/follow" &
    pid=$!
    for _ in {1..25}; do
        if grep -Fxq live-line "$tmp/follow"; then break; fi
        kill -0 "$pid" 2>/dev/null || break
        sleep .2
    done
    grep -Fx live-line "$tmp/follow" | head -1
    kubectl -n "$ns" logs "$name" --previous | grep -Fx previous-attempt
    echo 'Current attempt, previous exit-42 attempt and newly appended follow output passed.'

    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    pid=
}

check_attach() {
    kubectl -n "$ns" apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $attach}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  containers:
  - name: echo
    image: mirror.gcr.io/library/busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
    stdin: true
    stdinOnce: true
    command: [cat]
YAML
    kubectl -n "$ns" wait --for=condition=Ready "pod/$attach" --timeout=60s
    printf 'attachment-input\n' | timeout 10 kubectl -n "$ns" attach -i "pod/$attach" >"$tmp/attached"
    grep -Fx attachment-input "$tmp/attached"
    echo 'kubectl attach returned bytes written to the running primary process.'
}

case ${1:-all} in
    all)
        server=$(kubectl -n "$ns" get pod -l app=server -o jsonpath='{.items[0].metadata.name}')
        bash "$(dirname "$0")/probe-forward.sh" "$ns" "$server"
        check_logs
        check_attach
        ;;
    logs) check_logs ;;
    attach) check_attach ;;
    *) exit 2 ;;
esac
