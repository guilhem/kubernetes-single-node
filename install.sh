#!/usr/bin/env bash
# Provision one fresh, disposable Ubuntu amd64 VM. Run a different VM for each profile.
set -euo pipefail

die() { echo "$*" >&2; exit 1; }
[[ $# == 1 && ( $1 == k3s || $1 == kubesolo ) ]] || die "Usage: sudo bash install.sh k3s|kubesolo"
profile=$1
[[ $EUID == 0 ]] || die "Run as root inside the disposable guest."
# shellcheck source=/dev/null
source /etc/os-release
[[ $ID == ubuntu && $(uname -m) == x86_64 && -d /run/systemd/system ]] ||
    die "Expected an Ubuntu amd64 systemd guest."
for path in /etc/rancher/k3s /var/lib/rancher/k3s /etc/kubesolo /var/lib/kubesolo \
            /etc/kubernetes/admin.conf /run/containerd/containerd.sock /var/run/docker.sock; do
    [[ ! -e $path ]] || die "Existing cluster or runtime at $path. Use a clean guest."
done
if compgen -G '/etc/cni/net.d/*' >/dev/null; then
    die "Existing CNI configuration. Use a clean guest."
fi

stage=$(mktemp -d "${TMPDIR:-/var/tmp}/kube-profile.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
fetch() {
    local url=$1 digest=$2 name=$3
    curl --fail --silent --show-error --location --retry 3 --output "$stage/$name" "$url"
    (cd "$stage" && printf '%s  %s\n' "$digest" "$name" | sha256sum --check --status)
}

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y --no-install-recommends ca-certificates curl kmod iptables nftables apparmor

if [[ $profile == k3s ]]; then
    tag='v1.36.6+k3s1'
    fetch "https://github.com/k3s-io/k3s/releases/download/$tag/k3s" \
        66ceb8e67edfa547195135d74783bfadc2ecc04a91059e90ae5f70a3dbc98c15 k3s
    fetch "https://raw.githubusercontent.com/k3s-io/k3s/$tag/install.sh" \
        46177d4c99440b4c0311b67233823a8e8a2fc09693f6c89af1a7161e152fbfad installer
    fetch https://github.com/containernetworking/plugins/releases/download/v1.9.0/cni-plugins-linux-amd64-v1.9.0.tgz \
        58c03705426e929658f45a851df15a86d06ef680cacbf3f2dc127731ca265c28 cni.tgz
    install -d /opt/cni/bin /etc/cni/net.d /usr/local/bin
    tar -xzf "$stage/cni.tgz" -C /opt/cni/bin ./bridge ./host-local ./portmap ./loopback
    cat > /etc/cni/net.d/10-bridge.conflist <<'EOF'
{
  "cniVersion": "1.0.0",
  "name": "single-node",
  "plugins": [
    {
      "type": "bridge", "bridge": "cni0", "isGateway": true, "ipMasq": true, "hairpinMode": true,
      "ipam": {
        "type": "host-local",
        "ranges": [[{"subnet": "10.42.0.0/16"}]],
        "routes": [{"dst": "0.0.0.0/0"}]
      }
    },
    {"type": "portmap", "capabilities": {"portMappings": true}},
    {"type": "loopback"}
  ]
}
EOF
    install -m 0755 "$stage/k3s" /usr/local/bin/k3s
    INSTALL_K3S_SKIP_DOWNLOAD=true sh "$stage/installer" server \
        --disable=traefik,servicelb,metrics-server,local-storage \
        --disable-helm-controller --disable-network-policy --flannel-backend=none \
        --cluster-cidr=10.42.0.0/16 --service-cidr=10.43.0.0/16 \
        --kube-controller-manager-arg=node-cidr-mask-size-ipv4=16
    kubeconfig=/etc/rancher/k3s/k3s.yaml
else
    tag=v1.3.1
    fetch "https://raw.githubusercontent.com/portainer/kubesolo/$tag/install.sh" \
        deaf1b534fb7d9020146e2ccd74a78c50834f99ddfc6578ab1b89d41ffa2b1a2 installer
    fetch https://dl.k8s.io/release/v1.36.6/bin/linux/amd64/kubectl \
        29818b6729dc9262b692307470d0558d027725e738be5dd47c760261868a2634 kubectl
    install -D -m 0644 "$(dirname "$0")/kubesolo-network-online.conf" \
        /etc/systemd/system/kubesolo.service.d/20-network-online.conf
    KUBESOLO_SHA256=c901645616d0828d477f1beae7962b45537be65abf728a551a9014d59c135d82 \
        sh "$stage/installer" "--version=$tag" --offline --local-storage=false --load-balancer=false
    install -m 0755 "$stage/kubectl" /usr/local/bin/kubectl
    kubeconfig=/var/lib/kubesolo/pki/admin/admin.kubeconfig
fi

echo "Waiting for the API, the node and CoreDNS..."
for ((i=0; i<120; i++)); do
    if kubectl --kubeconfig "$kubeconfig" --request-timeout=3s get node -o name 2>/dev/null |
        grep -q '^node/'; then
        break
    fi
    sleep 2
done
kubectl --kubeconfig "$kubeconfig" wait --for=condition=Ready node --all --timeout=180s
kubectl --kubeconfig "$kubeconfig" -n kube-system wait --for=create deployment/coredns --timeout=180s
kubectl --kubeconfig "$kubeconfig" -n kube-system rollout status deployment/coredns --timeout=180s
echo "Ready. Use: sudo kubectl --kubeconfig $kubeconfig get nodes"
