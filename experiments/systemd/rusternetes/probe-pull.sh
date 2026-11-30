#!/usr/bin/env bash
set -euo pipefail
[[ $EUID == 0 && $# == 2 && -f $2 ]] || { echo 'Use this script as REGISTRY_PROBE_CLIENT for probe-auth.sh.' >&2; exit 2; }
export KUBECONFIG=/etc/rusternetes/admin.conf
image=$1
auth=$2
tag=$$
allow=rn-pull-allow-$tag
deny=rn-pull-deny-$tag
kubectl create namespace "$allow" >/dev/null
cleanup() {
  kubectl delete namespace "$allow" "$deny" --ignore-not-found --wait=false >/dev/null || true
}
trap cleanup EXIT
kubectl create namespace "$deny" >/dev/null
kubectl -n "$allow" create secret generic registry-auth --type=kubernetes.io/dockerconfigjson \
  --from-file=".dockerconfigjson=$auth" >/dev/null
pod() {
  local ns=$1 name=$2 fields=$3
  cat <<YAML | kubectl -n "$ns" apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: $name}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  $fields
  containers:
  - name: busybox
    image: $image
    imagePullPolicy: Always
    command: [sleep, '1000']
YAML
}
# The reference in the second namespace must never use the identically
# named credential that exists only in the first one.
pod "$deny" "blocked-$tag" 'imagePullSecrets: [{name: registry-auth}]'
for _ in {1..50}; do
  status=$(kubectl -n "$deny" get pod "blocked-$tag" -o json)
  if jq -e '[.status.message, .status.containerStatuses[]?.state.waiting.message] | any(. != null and test("pull|unauthoriz|authentication"; "i"))' <<< "$status" >/dev/null; then
    rejected=1
    break
  fi
  sleep 1
done
test "${rejected:-0}" = 1
test "$(jq -r .status.phase <<< "$status")" != Running
kubectl -n "$deny" delete pod "blocked-$tag" --wait=false >/dev/null
pod "$allow" "explicit-$tag" 'imagePullSecrets: [{name: registry-auth}]'
kubectl -n "$allow" wait --for=condition=Ready "pod/explicit-$tag" --timeout=90s
test "$(kubectl -n "$allow" exec "explicit-$tag" -- echo authenticated)" = authenticated
cat <<YAML | kubectl -n "$allow" apply -f - >/dev/null
apiVersion: v1
kind: ServiceAccount
metadata: {name: puller}
imagePullSecrets: [{name: registry-auth}]
YAML
pod "$allow" "adopted-$tag" 'serviceAccountName: puller'
kubectl -n "$allow" wait --for=condition=Ready "pod/adopted-$tag" --timeout=90s
test "$(kubectl -n "$allow" exec "adopted-$tag" -- echo inherited)" = inherited
echo 'Authenticated pulls with Pod and ServiceAccount Secrets passed. The cross-namespace reference was rejected.'
