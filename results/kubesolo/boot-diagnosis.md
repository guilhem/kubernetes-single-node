# KubeSolo's first cold boot lost its API Service endpoint

The failed capture began at `23:56:03.969 CET` and already saw the KubeSolo process. The host's DHCP log recorded an IPv4 acknowledgement at `23:56:06 CET`. The guest unit had `After=network.target` and empty `Wants`. Its generated `network.nodeIP` was `""`.

The KubeSolo journal reported these messages from `23:56:11 CET` onward.

```text
external host was not specified, using 127.0.0.1
Resetting endpoints for master service "kubernetes" to [127.0.0.1]
Unable to perform initial Kubernetes service initialization: Endpoints "kubernetes" is invalid: subsets[0].addresses[0].ip: Invalid value: "127.0.0.1": may not be in the loopback range (127.0.0.0/8, ::1/128)
```

The `default/kubernetes` Endpoints and EndpointSlice both had empty addresses. A request from the same test pod to `10.43.0.1:443` received a connection refusal. The API returned HTTP 200 from the node IP on port 6443. CoreDNS reported `starting server with unsynced Kubernetes API` and remained unready. The probe still connected to the HTTP server by pod IP.

The added [systemd drop-in](../../kubesolo-network-online.conf) orders KubeSolo after the guest's enabled systemd-networkd wait-online service. It lets the upstream address detection use the DHCP address. [Initial capture](boot-1.json) · [Initial functional check](boot-1.txt)
