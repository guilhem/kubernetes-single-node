#!/usr/bin/env bash
set -euo pipefail
[[ $EUID == 0 && $# == 2 ]] || exit 2
export KUBECONFIG=/etc/rusternetes/admin.conf
ns=$1
server=$2
tmp=$(mktemp -d)
pid=
trap 'if [[ -n $pid ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi; rm -rf -- "$tmp"' EXIT
kubectl -n "$ns" port-forward --address 127.0.0.1 "pod/$server" :8080 >"$tmp/forward" 2>&1 &
pid=$!
port=
for _ in {1..50}; do
    port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\).*/\1/p' "$tmp/forward" | head -1)
    [[ -z $port ]] || break
    kill -0 "$pid" 2>/dev/null || break
    sleep .2
done
if [[ -n $port ]]; then
    test "$(curl --fail --silent --max-time 4 "http://127.0.0.1:$port/")" = "$server"
    echo 'kubectl port-forward reached the intended Pod.'
    exit
fi
grep -F 'No ports specified for port forwarding' "$tmp/forward"
python3 - "$ns" "$server" <<'PY'
import json
import os
import ssl
import sys
from urllib.parse import quote
from websockets.sync.client import connect

with open(os.environ["KUBECONFIG"]) as file:
    conf = json.load(file)
token = conf["users"][0]["user"]["token"]
ca = conf["clusters"][0]["cluster"]["certificate-authority"]
namespace, pod = map(quote, sys.argv[1:])
url = f"wss://127.0.0.1:6443/api/v1/namespaces/{namespace}/pods/{pod}/portforward?ports=8080"
context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
context.load_verify_locations(cafile=ca)
with connect(url, ssl=context, subprotocols=["v4.channel.k8s.io"],
             additional_headers={"Authorization": f"Bearer {token}"}, open_timeout=4, close_timeout=2) as ws:
    assert ws.subprotocol == "v4.channel.k8s.io"
    expected = {bytes([channel]) + (8080).to_bytes(2, "little") for channel in (0, 1)}
    assert {ws.recv(timeout=4), ws.recv(timeout=4)} == expected
    ws.send(b"\0GET / HTTP/1.0\r\nHost: localhost\r\n\r\n")
    data = b""
    while (pod + "\n").encode() not in data:
        chunk = ws.recv(timeout=4)
        assert isinstance(chunk, bytes) and chunk[0] == 0, "port-forward error channel"
        data += chunk[1:]
    assert data.partition(b"\r\n\r\n")[2].decode().strip() == pod
print("The upstream v4 WebSocket with ?ports=8080 reached the intended Pod.")
PY
