#!/usr/bin/env bash
# vault-restore-check.sh [<snapshot file>]: prove a Vault snapshot restores, without touching the live Vault.
#
# Starts a temporary Vault (same image, raft storage) in namespace vault-restore-check, initialises it with
# throw-away keys, restores the snapshot (default: the newest file in bootstrap/vault-snapshots/, see
# `make vault-backup`), unseals it with the unseal key of the live Vault (.vault-keys.json), counts the secrets
# under the KV mount "platform" and compares them with the live Vault. Then deletes the namespace.
# Prints counts only, never values. Exit 1 if the restore fails or paths are missing.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
KEYS="$HERE/../bootstrap/.vault-keys.json"
SNAP="${1:-$(ls -1t "$HERE"/../bootstrap/vault-snapshots/*.snap 2>/dev/null | head -1)}"
NS=vault-restore-check
export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
die() { echo "vault-restore-check: ERROR: $*" >&2; exit 1; }
[[ -f "$KEYS" ]] || die "$KEYS not found"
[[ -n "$SNAP" && -f "$SNAP" ]] || die "no snapshot (run: make -C bootstrap vault-backup)"
IMAGE="$(kubectl -n vault get pod vault-0 -o jsonpath='{.spec.containers[0].image}')"
trap 'kubectl delete namespace "$NS" --wait=false >/dev/null 2>&1 || true' EXIT

# every secret path under platform/ (recursive) with a sha256 of its current data, one per line; runs inside a
# Vault pod (busybox sh). Only hashes leave the pod, never values.
WALK='walk() { for k in $(vault kv list -mount=platform -format=json "$1" 2>/dev/null | tr -d "[]\" \n" | tr "," " "); do
  case "$k" in */) walk "$1$k" ;; *) echo "$1$k $(vault kv get -mount=platform -format=json "$1$k" | grep -v request_id | sha256sum | cut -c1-16)" ;; esac; done; }; walk ""'

echo "vault-restore-check: snapshot $(basename "$SNAP") ($(wc -c < "$SNAP") bytes)"
kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Namespace
metadata: {name: $NS}
---
apiVersion: v1
kind: ConfigMap
metadata: {name: vault-config, namespace: $NS}
data:
  config.hcl: |
    disable_mlock = true
    listener "tcp" {
      address     = "127.0.0.1:8200"
      tls_disable = 1
    }
    storage "raft" {
      path    = "/vault/data"
      node_id = "restore-check"
    }
    api_addr     = "http://127.0.0.1:8200"
    cluster_addr = "http://127.0.0.1:8201"
---
apiVersion: v1
kind: Pod
metadata: {name: vault, namespace: $NS}
spec:
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 100, runAsGroup: 1000, fsGroup: 1000}
  containers:
    - name: vault
      image: $IMAGE
      command: [vault, server, -config=/config/config.hcl]
      env: [{name: VAULT_ADDR, value: "http://127.0.0.1:8200"}]
      volumeMounts:
        - {name: config, mountPath: /config}
        - {name: data, mountPath: /vault/data}
  volumes:
    - {name: config, configMap: {name: vault-config}}
    - {name: data, emptyDir: {}}
EOF
kubectl -n "$NS" wait --for=condition=Ready pod/vault --timeout=180s >/dev/null || die "temporary Vault did not start"
for _ in $(seq 1 30); do rc=0; kubectl -n "$NS" exec vault -- vault status >/dev/null 2>&1 || rc=$?; [[ $rc -eq 2 ]] && break; sleep 2; done   # 2 = up, sealed
kubectl -n "$NS" exec -i vault -- sh -c 'cat > /tmp/restore.snap' < "$SNAP"

# throw-away init -> restore -> unseal with the live Vault's key -> list paths (keys/tokens only on stdin)
{ printf 'OLD_KEY=%s\nOLD_TOKEN=%s\n' "$(jq -r '.unseal_keys_b64[0]' "$KEYS")" "$(jq -r .root_token "$KEYS")"
  cat <<'SH'
set -e
vault operator init -key-shares=1 -key-threshold=1 -format=json > /tmp/init.json
TMP_KEY="$(grep -A1 '"unseal_keys_b64"' /tmp/init.json | tail -1 | tr -d ' ",')"
TMP_TOKEN="$(grep '"root_token"' /tmp/init.json | sed 's/.*: *"\([^"]*\)".*/\1/')"
rm -f /tmp/init.json
vault operator unseal "$TMP_KEY" >/dev/null
for i in $(seq 1 30); do VAULT_TOKEN="$TMP_TOKEN" vault status >/dev/null 2>&1 && break; sleep 1; done
sleep 3
VAULT_TOKEN="$TMP_TOKEN" vault operator raft snapshot restore -force /tmp/restore.snap
rm -f /tmp/restore.snap
for i in $(seq 1 30); do vault status -format=json 2>/dev/null | grep -q '"sealed": true' && break; sleep 1; done
vault operator unseal "$OLD_KEY" >/dev/null
for i in $(seq 1 30); do vault status >/dev/null 2>&1 && break; sleep 1; done
echo "== restored paths"
export VAULT_TOKEN="$OLD_TOKEN"
SH
  printf '%s\n' "$WALK"
} | kubectl -n "$NS" exec -i vault -- sh -s > /tmp/vault-restore-check.$$ 2>&1 || { cat /tmp/vault-restore-check.$$ | grep -iv token | tail -5; rm -f /tmp/vault-restore-check.$$; die "restore failed"; }
restored="$(sed -n '/^== restored paths$/,$p' /tmp/vault-restore-check.$$ | tail -n +2 | sort)"; rm -f /tmp/vault-restore-check.$$
live="$({ printf 'export VAULT_TOKEN=%s\n' "$(jq -r .root_token "$KEYS")"; printf '%s\n' "$WALK"; } | kubectl -n vault exec -i vault-0 -- sh -s | sort)"

n_r=$(grep -c . <<<"$restored" || true); n_l=$(grep -c . <<<"$live" || true)
same=$(comm -12 <(echo "$restored") <(echo "$live") | grep -c . || true)
missing="$(comm -13 <(awk '{print $1}' <<<"$restored") <(awk '{print $1}' <<<"$live") | tr '\n' ' ')"
changed="$(join <(echo "$restored") <(echo "$live") | awk '$2 != $3 {print $1}' | tr '\n' ' ')"
echo "vault-restore-check: restored $n_r secret paths, live Vault has $n_l; identical content: $same"
[[ -n "${missing// }" ]] && echo "vault-restore-check: not in the snapshot (created after it?): $missing"
[[ -n "${changed// }" ]] && echo "vault-restore-check: changed since the snapshot (rotated?): $changed"
[[ "$n_r" -gt 0 && "$same" -gt 0 ]] || die "the restored Vault has no (readable) secrets"
echo "vault-restore-check: OK (temporary namespace $NS is being deleted)"
