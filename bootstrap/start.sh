#!/usr/bin/env bash
# make start: start the platform after `make stop` (or after a reboot): k3s, lift the cordon of `make stop`,
# unseal Vault, then wait until ArgoCD has re-checked every Application since the start and all are Healthy
# (WAIT_MINUTES, default 30). Needs sudo.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WAIT_MINUTES="${WAIT_MINUTES:-30}"
T0="$(date -u +%Y-%m-%dT%H:%M:%SZ)"   # ArgoCD keeps the health from before the stop until it re-checks an app

if ! systemctl is-active --quiet k3s; then
  echo "start: starting k3s"
  sudo systemctl start k3s
fi
for _ in $(seq 1 60); do kubectl get nodes >/dev/null 2>&1 && break; sleep 5; done
kubectl wait --for=condition=Ready node --all --timeout=300s >/dev/null
echo "start: node Ready"

"$HERE/vault-unseal.sh"   # also lifts the cordon left by make stop

echo "start: waiting for all ArgoCD Applications to be Healthy (cold start takes ~15 minutes)"
deadline=$((SECONDS + WAIT_MINUTES * 60)) last=""
while :; do
  waiting="$(kubectl -n argocd get applications -o json 2>/dev/null \
    | jq -r --arg t0 "$T0" '[.items[] | select(.status.health.status != "Healthy" or (.status.reconciledAt // "") < $t0)
        | .metadata.name] | join(" ")' 2>/dev/null || echo "?")"
  if [[ -z "$waiting" ]]; then
    echo "start: all applications Healthy after $((SECONDS / 60)) min"
    exit 0
  fi
  if ((SECONDS > deadline)); then
    echo "start: still not Healthy after $WAIT_MINUTES min: $waiting" >&2
    echo "start: check with: kubectl -n argocd get applications (README, Troubleshooting)" >&2
    exit 1
  fi
  [[ "$waiting" != "$last" ]] && echo "start: waiting for: $waiting" && last="$waiting"
  sleep 20
done
