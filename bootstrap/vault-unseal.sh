#!/usr/bin/env bash
# make vault-unseal: unseal Vault with the key in bootstrap/.vault-keys.json (run after node reboots).
# The key is sent over stdin, never on the command line.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KEYS="$HERE/.vault-keys.json"
[[ -f "$KEYS" ]] || { echo "vault-unseal: $KEYS not found" >&2; exit 1; }

# `make stop` leaves the node cordoned and marked; lift that first (also when the machine was rebooted instead of
# `make start`), otherwise no pod, Vault included, can start.
for node in $(kubectl get nodes -o json | jq -r '.items[] | select(.metadata.annotations["data-platform/stopped-by"]) | .metadata.name'); do
  kubectl uncordon "$node" >/dev/null
  kubectl annotate node "$node" data-platform/stopped-by- >/dev/null
  echo "vault-unseal: node $node uncordoned (it was stopped by make stop)"
done

kubectl -n vault wait --for=jsonpath='{.status.phase}'=Running pod/vault-0 --timeout=300s >/dev/null
# Wait until Vault answers (a freshly started pod may not yet), and act only on an explicit answer.
sealed=""
for i in $(seq 1 60); do
  sealed="$(kubectl exec -n vault vault-0 -- vault status -format=json 2>/dev/null | jq -r .sealed 2>/dev/null || true)"
  [[ "$sealed" == "true" || "$sealed" == "false" ]] && break
  sleep 3
done
[[ "$sealed" == "true" || "$sealed" == "false" ]] || { echo "vault-unseal: Vault did not answer" >&2; exit 1; }
if [[ "$sealed" == "true" ]]; then
  jq -r '.unseal_keys_b64[0]' "$KEYS" | kubectl exec -i -n vault vault-0 -- vault write sys/unseal key=- >/dev/null
  echo "vault-unseal: unsealed"
else
  echo "vault-unseal: already unsealed"
fi
kubectl -n vault wait --for=condition=Ready pod/vault-0 --timeout=120s >/dev/null && echo "vault-unseal: vault-0 Ready"
