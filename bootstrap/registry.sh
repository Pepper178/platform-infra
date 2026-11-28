#!/usr/bin/env bash
# make registry: give the k3s node (containerd) credentials for the private GHCR packages ghcr.io/pepper178/*.
# Writes /etc/rancher/k3s/registries.yaml (root-only, 0600). Needs sudo. Safe to re-run.
#  - token = GitHub classic PAT with ONLY read:packages
#  - taken from Vault platform/github/ghcr-pull when Vault is up (needs bootstrap/.vault-keys.json),
#    otherwise prompted (fresh install: run before `make cluster` installs k3s)
#  - RESTART_K3S=1 restarts k3s afterwards so containerd picks it up
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GH_OWNER="${GH_OWNER:-Pepper178}"
FILE=/etc/rancher/k3s/registries.yaml
export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"

user=""; token=""
if [[ -f "$HERE/.vault-keys.json" ]] && kubectl -n vault get pod vault-0 >/dev/null 2>&1; then
  creds="$( { printf 'export VAULT_TOKEN=%s\n' "$(jq -r .root_token "$HERE/.vault-keys.json")"
              echo 'vault kv get -mount=platform -format=json github/ghcr-pull 2>/dev/null || true'; } \
            | kubectl exec -i -n vault vault-0 -- sh -s 2>/dev/null | jq -c '.data.data // empty' || true)"
  if [[ -n "$creds" ]]; then
    user="$(jq -r .username <<<"$creds")"; token="$(jq -r .token <<<"$creds")"; unset creds
    echo "registry: using GHCR pull token from Vault platform/github/ghcr-pull"
  fi
fi
if [[ -z "$token" ]]; then
  [[ -t 0 ]] || { echo "registry: no token in Vault and stdin is not a terminal" >&2; exit 1; }
  echo "GHCR pull token: classic PAT with ONLY read:packages"
  read -r -p "  GitHub username [$GH_OWNER]: " user; user="${user:-$GH_OWNER}"
  read -r -s -p "  token (input hidden): " token; echo
  [[ -n "$token" ]] || { echo "registry: empty token" >&2; exit 1; }
fi

sudo install -d -m 755 /etc/rancher/k3s
U="$user" T="$token" python3 -c '
import json, os
print("# Managed by platform-infra/bootstrap/registry.sh. Pull credentials for private GHCR packages.")
print(json.dumps({"configs": {"ghcr.io": {"auth": {"username": os.environ["U"], "password": os.environ["T"]}}}}, indent=2))
' | sudo install -m 600 -o root -g root /dev/stdin "$FILE"
unset token
echo "registry: wrote $FILE (0600 root)"

if [[ "${RESTART_K3S:-0}" == 1 ]] && systemctl is-active --quiet k3s; then
  sudo systemctl restart k3s
  echo "registry: k3s restarted"
fi
