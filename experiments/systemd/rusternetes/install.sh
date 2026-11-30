#!/usr/bin/env bash
set -euo pipefail
[[ $EUID == 0 && $# == 3 && -x $1 && -x $2 && -f $3 ]] || {
    echo 'Usage in a fresh VM: sudo bash install.sh RUSTERNETES SYSTEMD_RUNNER_INIT BRIDGE_JSON' >&2
    exit 1
}
[[ ! -e /etc/rusternetes/admin.conf && ! -e /etc/kubernetes/pki/sa.key ]] || {
    echo 'Existing cluster credentials found.' >&2; exit 1;
}

for tool in ip iptables iptables-save iptables-restore skopeo umoci systemd-run systemctl unshare curl openssl python3; do
    command -v "$tool" >/dev/null || { echo "Missing required executable: $tool" >&2; exit 1; }
done
install -D -m 755 "$2" /usr/local/libexec/systemd-runner-init
install -D -m 644 "$3" /etc/systemd-runner/bridge.json
install -d /opt/cni/bin
for plugin in bridge host-local; do
    if [[ ! -x /opt/cni/bin/$plugin ]]; then
        test -x "/usr/lib/cni/$plugin" || { echo "Missing CNI plugin: $plugin" >&2; exit 1; }
        ln -s "/usr/lib/cni/$plugin" "/opt/cni/bin/$plugin"
    fi
done
printf 'net.ipv4.ip_forward=1\n' >/etc/sysctl.d/96-systemd-runner.conf
sysctl -q -p /etc/sysctl.d/96-systemd-runner.conf
install -d -m 700 /etc/rusternetes /etc/kubernetes/pki /var/lib/rusternetes
install -m 755 "$1" /usr/local/bin/rusternetes
cd /etc/rusternetes
umask 077

curl -fsSL --retry 3 https://dl.k8s.io/release/v1.36.6/bin/linux/amd64/kubectl -o kubectl.download
printf '%s  %s\n' 29818b6729dc9262b692307470d0558d027725e738be5dd47c760261868a2634 kubectl.download | sha256sum -c
install -m 755 kubectl.download /usr/local/bin/kubectl
rm -- kubectl.download

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -sha256 \
    -days 30 -subj /CN=k8s-ram-lab-ca -keyout ca.key -out ca.crt
install -m 644 ca.crt /etc/kubernetes/pki/ca.crt
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -subj /CN=kubernetes -keyout server.key -out server.csr
openssl x509 -req -days 30 -sha256 -in server.csr -CA ca.crt -CAkey ca.key \
    -CAcreateserial -extfile <(printf 'subjectAltName=IP:127.0.0.1,IP:10.96.0.1,DNS:kubernetes.default.svc.cluster.local\nextendedKeyUsage=serverAuth\n') \
    -out server.crt
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out /etc/kubernetes/pki/sa.key 2>/dev/null
openssl pkey -in /etc/kubernetes/pki/sa.key -pubout -out /etc/kubernetes/pki/sa.pub

python3 - <<'PY'
import base64
import json
import subprocess
import time
import uuid

def encoded(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=")

issued_at = int(time.time())
claims = dict(sub="system:admin", namespace="kube-system", uid=str(uuid.uuid4()),
              iat=issued_at, exp=issued_at + 86400,
              iss="rusternetes-api-server", aud=["rusternetes"])
unsigned = encoded(b'{"alg":"RS256","typ":"JWT"}') + b"." + encoded(json.dumps(claims).encode())
signature = subprocess.run(["openssl", "dgst", "-sha256", "-sign", "/etc/kubernetes/pki/sa.key"],
                           input=unsigned, capture_output=True, check=True).stdout
token = (unsigned + b"." + encoded(signature)).decode()
with open("admin.conf", "x") as config:
    json.dump({"apiVersion": "v1", "kind": "Config", "current-context": "lab",
               "clusters": [{"name": "lab", "cluster": {"server": "https://127.0.0.1:6443",
                                                        "certificate-authority": "/etc/rusternetes/ca.crt"}}],
               "users": [{"name": "admin", "user": {"token": token}}],
               "contexts": [{"name": "lab", "context": {"cluster": "lab", "user": "admin"}}]}, config)
PY

cat >/etc/systemd/system/rusternetes.service <<'EOF'
[Unit]
Description=Rūsternetes with the embedded systemd runtime
Wants=network-online.target
After=network-online.target

[Service]
Type=exec
Slice=machine.slice
Environment=RUSTERNETES_RUNTIME=systemd
Environment=CA_CERT_PATH=/etc/rusternetes/ca.crt
Environment=SA_SIGNING_KEY_PATH=/etc/kubernetes/pki/sa.key
WorkingDirectory=/var/lib/rusternetes
ExecStart=/usr/local/bin/rusternetes --tls --tls-cert-file=/etc/rusternetes/server.crt --tls-key-file=/etc/rusternetes/server.key --skip-auth=false --data-dir=/var/lib/rusternetes/state.db --volume-dir=/var/lib/rusternetes/volumes --kubernetes-service-host=10.96.0.1 --pod-prefer-cluster-dns --log-level=warn
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now rusternetes.service
for _ in {1..60}; do
    if kubectl --kubeconfig=/etc/rusternetes/admin.conf --request-timeout=3s get nodes >/dev/null 2>&1; then
        break
    fi
    sleep 1
done
kubectl --kubeconfig=/etc/rusternetes/admin.conf --request-timeout=5s get nodes
code=$(curl -sS --cacert ca.crt -o /dev/null -w '%{http_code}' \
    -H 'Content-Type: application/json' --data '{"apiVersion":"v1","kind":"Namespace","metadata":{"name":"unauthenticated-probe"}}' \
    https://127.0.0.1:6443/api/v1/namespaces)
[[ $code == 401 || $code == 403 ]] || { echo "Anonymous write returned $code" >&2; exit 1; }
