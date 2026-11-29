#!/usr/bin/env bash
# make vault-backup [VAULT_BACKUP_DIR=dir]: take a Vault raft snapshot now and save it OUTSIDE the cluster
# (default bootstrap/vault-snapshots/, gitignored, mode 0600). Copy the file to your password manager or another
# machine: the nightly snapshots in s3://backups cannot be fetched after a disaster without Vault itself.
# A snapshot is useless without the unseal key of this Vault (.vault-keys.json): keep both, but apart.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
KEYS="$HERE/.vault-keys.json"
OUT_DIR="${VAULT_BACKUP_DIR:-$HERE/vault-snapshots}"
export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
die() { echo "vault-backup: ERROR: $*" >&2; exit 1; }
[[ -f "$KEYS" ]] || die "$KEYS not found (root token)"
mkdir -p "$OUT_DIR"; chmod 700 "$OUT_DIR"
f="$OUT_DIR/vault-$(date -u +%Y%m%dT%H%M%SZ).snap"
# snapshot inside the pod (root token on stdin), stream it out, remove the copy in the pod
{ printf 'export VAULT_TOKEN=%s\n' "$(jq -r .root_token "$KEYS")"; echo 'vault operator raft snapshot save /tmp/backup.snap'; } \
  | kubectl exec -i -n vault vault-0 -- sh -s >/dev/null
( umask 077; kubectl exec -n vault vault-0 -- cat /tmp/backup.snap > "$f" )
kubectl exec -n vault vault-0 -- rm -f /tmp/backup.snap
gzip -t "$f" 2>/dev/null || die "snapshot $f is not a valid archive"
echo "vault-backup: $f ($(wc -c < "$f") bytes, sha256 $(sha256sum "$f" | cut -c1-16)...)"
echo "vault-backup: copy it off this machine now; test it with scripts/vault-restore-check.sh $f"
