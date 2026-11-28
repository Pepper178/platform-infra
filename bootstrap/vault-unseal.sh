#!/usr/bin/env bash
# make vault-unseal: unseal Vault with the key in bootstrap/.vault-keys.json (run after node reboots).
# The key is sent over stdin, never on the command line.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KEYS="$HERE/.vault-keys.json"
[[ -f "$KEYS" ]] || { echo "vault-unseal: $KEYS not found" >&2; exit 1; }

kubectl -n vault wait --for=jsonpath='{.status.phase}'=Running pod/vault-0 --timeout=300s >/dev/null
sealed="$(kubectl exec -n vault vault-0 -- vault status -format=json 2>/dev/null | jq -r .sealed || true)"
if [[ "$sealed" == "true" ]]; then
  jq -r '.unseal_keys_b64[0]' "$KEYS" | kubectl exec -i -n vault vault-0 -- vault write sys/unseal key=- >/dev/null
  echo "vault-unseal: unsealed"
else
  echo "vault-unseal: already unsealed"
fi
kubectl -n vault wait --for=condition=Ready pod/vault-0 --timeout=120s >/dev/null && echo "vault-unseal: vault-0 Ready"
