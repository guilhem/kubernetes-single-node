#!/usr/bin/env bash
set -euo pipefail

image=mirror.gcr.io/library/busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
namespace=k8s-ram-probe

case "${1:-}" in
  k3s) export KUBECONFIG=/etc/rancher/k3s/k3s.yaml ;;
  kubesolo) export KUBECONFIG=/var/lib/kubesolo/pki/admin/admin.kubeconfig ;;
  rusternetes) export KUBECONFIG=/etc/rusternetes/admin.conf ;;
  *) echo "Usage: sudo bash probe.sh k3s|kubesolo|rusternetes setup|verify|replace|state|identity|density|measure|clean [argument]" >&2; exit 2 ;;
esac

k() { kubectl --request-timeout=12s -n "$namespace" "$@"; }

verify_network() {
  local expected ip direct service
  for _ in {1..30}; do
    if read -r expected ip < <(
         k get pod -l app=server -o jsonpath='{.items[0].metadata.name}{" "}{.items[0].status.podIP}{"\n"}'
       ) && [[ -n "$ip" ]] &&
       direct=$(k exec client -- wget -T 2 -qO- "http://$ip:8080/") &&
       service=$(k exec client -- wget -T 2 -qO- "http://server.$namespace.svc.cluster.local/") &&
       [[ "$direct" == "$expected" && "$service" == "$expected" ]]; then
      printf 'Pod IP and Service DNS both reached %s (%s)\n' "$expected" "$ip"
      return
    fi
    sleep 2
  done
  return 1
}

case "${2:-}" in
  setup)
    k apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: $namespace
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: server
spec:
  replicas: 1
  selector:
    matchLabels: {app: server}
  template:
    metadata:
      labels: {app: server}
    spec:
      automountServiceAccountToken: false
      containers:
        - name: http
          image: $image
          command: [sh, -ec, 'mkdir -p /www; printenv POD_NAME > /www/index.html; exec httpd -f -p 8080 -h /www']
          env:
            - name: POD_NAME
              valueFrom:
                fieldRef: {fieldPath: metadata.name}
          readinessProbe:
            httpGet: {path: /, port: 8080}
---
apiVersion: v1
kind: Service
metadata:
  name: server
spec:
  selector: {app: server}
  ports:
    - {port: 80, targetPort: 8080}
---
apiVersion: v1
kind: Pod
metadata:
  name: client
spec:
  automountServiceAccountToken: false
  containers:
    - name: client
      image: $image
      command: [sleep, '2147483647']
EOF
    k rollout status deployment/server --timeout=180s
    k wait --for=condition=Ready pod/client --timeout=180s
    verify_network
    ;;
  verify)
    k rollout status deployment/server --timeout=120s
    k wait --for=condition=Ready pod/client --timeout=120s
    verify_network
    ;;
  replace)
    old=$(k get pod -l app=server -o jsonpath='{.items[0].metadata.name}')
    k delete pod "$old" --timeout=90s
    for _ in {1..30}; do
      pod=$(k get pod -l app=server -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
      [[ -z "$pod" || "$pod" == "$old" ]] || break
      sleep 2
    done
    [[ -n "$pod" && "$pod" != "$old" ]]
    k wait --for=condition=Ready "pod/$pod" --timeout=180s
    verify_network
    ;;
  identity)
    k get pod -o custom-columns='NAME:.metadata.name,UID:.metadata.uid,CONTAINER-ID:.status.containerStatuses[0].containerID,STARTED:.status.containerStatuses[0].state.running.startedAt' --no-headers
    ;;
  state)
    k get namespace/"$namespace" deployment/server service/server \
      -o custom-columns='KIND:.kind,NAME:.metadata.name,UID:.metadata.uid' --no-headers
    ;;
  density)
    [[ "${3:-}" =~ ^(1|10|30)$ ]]
    runtime_class=
    case "${4:-}" in
      '') ;;
      rustrunc) runtime_class='      runtimeClassName: rustrunc' ;;
      *) echo "Unknown experimental runtime class: $4" >&2; exit 2 ;;
    esac
    kubectl create namespace "$namespace" --dry-run=client -o yaml | k apply -f -
    k apply -f - <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: sleepers}
spec:
  replicas: $3
  selector:
    matchLabels: {app: sleepers}
  template:
    metadata:
      labels: {app: sleepers}
    spec:
$runtime_class
      containers:
        - name: busybox
          image: $image
          command: [sleep, '2147483647']
EOF
    k rollout status deployment/sleepers --timeout=180s
    [[ $(k get deploy sleepers -o jsonpath='{.status.readyReplicas}') == "$3" ]]
    ;;
  measure)
    args=()
    if [[ $1 == rusternetes ]]; then
      ids=$(k get pods -o jsonpath='{range .items[*]}{.status.containerStatuses[0].containerID}{"\n"}{end}')
      while IFS= read -r id; do
        [[ ${id#*://} =~ ^[a-f0-9]{64}$ ]] || exit 1
        args+=(--witness-container-id "${id#*://}")
      done <<< "$ids"
      pauses=$(podman ps --no-trunc --filter 'name=_pause$' --format '{{.ID}}')
      while IFS= read -r id; do
        [[ $id =~ ^[a-f0-9]{64}$ ]] || exit 1
        args+=(--pause-container-id "$id")
      done <<< "$pauses"
      args+=(--audit-processes --cgroup machine.slice)
      for unit in rusternetes.service podman.service; do
        path=$(systemctl show --property=ControlGroup --value "$unit")
        [[ -n "$path" ]] || exit 1
        [[ $path == /machine.slice/* ]] || args+=(--cgroup "${path#/}")
      done
    else
      uids=$(k get pods --ignore-not-found -o jsonpath='{range .items[*]}{.metadata.uid}{"\n"}{end}')
      while IFS= read -r uid; do
        [[ -z "$uid" ]] || args+=(--witness-uid "$uid")
      done <<< "$uids"
    fi
    exec python3 "$(dirname "$0")/measure.py" sample --seconds "${3:-60}" --interval 2 "${args[@]}"
    ;;
  clean) k delete namespace "$namespace" --ignore-not-found --timeout=120s ;;
  *) echo "Invalid probe action: ${2:-}" >&2; exit 2 ;;
esac
