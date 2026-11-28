# Bootstrap

All commands run from `platform-infra/bootstrap/`.

| Step | Command | Notes |
|---|---|---|
| 1 | `make cluster` | Installs k3s (pinned, Traefik disabled, data dir `/data/k3s`). Asks for sudo. |
| 2 | `make ca` | Creates `Pepper Root CA` in `bootstrap/ca/` (gitignored). Prints import steps. |
| 3 | `make helm-up SVC=traefik` | Only before ArgoCD exists; ArgoCD adopts it in task 02. |

`export KUBECONFIG=/etc/rancher/k3s/k3s.yaml` before using `kubectl`/`helm`.

## DNS: making `data-dev.pepper.io` resolve to the node

Everything is served on one host, `https://data-dev.pepper.io/<service>`. The name must resolve
to the node's LAN IP (dev node: `192.168.254.100`) on every machine you use. Pick one:

**Option A: internal DNS / router record (recommended for more than one machine)**

Add an A record on your router or internal DNS server (Pi-hole, dnsmasq, AdGuard, Windows DNS, ...):

```
data-dev.pepper.io.  A  192.168.254.100
```

dnsmasq example: `address=/data-dev.pepper.io/192.168.254.100`.

**Option B: hosts file (per machine)**

```
192.168.254.100  data-dev.pepper.io
```

- Linux/macOS: `/etc/hosts` (sudo). On the node itself `127.0.0.1` also works.
- Windows: `C:\Windows\System32\drivers\etc\hosts` (editor as Administrator).

Check: `curl -k https://data-dev.pepper.io/` returns Traefik's `404 page not found`.

Pods inside the cluster resolve the same name via a CoreDNS rewrite to Traefik (task 03).

## Root CA

`make ca` writes `bootstrap/ca/pepper-root-ca.{crt,key}`. It never overwrites an existing CA.
Import the `.crt` into your OS/browser trust store (instructions are printed by `make ca`).
Back up `bootstrap/ca/` in your password manager; task 03 uploads it to Vault `platform/pki/root-ca`.
