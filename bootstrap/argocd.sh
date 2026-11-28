#!/usr/bin/env bash
# make argocd: install ArgoCD from the vendored chart, then (once) create the read-only deploy key
# for platform-infra and the ArgoCD repository Secret. Safe to re-run.
# Requires: helm, kubectl, gh (authenticated, admin on the repo), ssh-keygen.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_SLUG="${REPO_SLUG:-Pepper178/platform-infra}"
REPO_URL="git@github.com:${REPO_SLUG}.git"
SECRET=repo-platform-infra
KEY_TITLE="argocd-dev (read-only)"

helm upgrade --install argocd "$ROOT/.charts/argo-cd" -n argocd --create-namespace \
  -f "$ROOT/values/base/argo-cd.yaml" -f "$ROOT/values/dev/argo-cd.yaml" --wait --timeout 10m

if kubectl -n argocd get secret "$SECRET" >/dev/null 2>&1; then
  echo "repo credential $SECRET already exists (not touched)"
else
  tmp="$(mktemp -d)"
  trap 'rm -rf -- "$tmp"' EXIT
  ssh-keygen -q -t ed25519 -N '' -C "argocd@data-dev" -f "$tmp/key"
  # Replace any stale key with the same title, then add the new one read-only.
  for id in $(gh repo deploy-key list -R "$REPO_SLUG" --json id,title -q ".[] | select(.title==\"$KEY_TITLE\") | .id"); do
    gh repo deploy-key delete "$id" -R "$REPO_SLUG"
  done
  gh repo deploy-key add "$tmp/key.pub" -R "$REPO_SLUG" --title "$KEY_TITLE"
  kubectl -n argocd create secret generic "$SECRET" \
    --from-literal=type=git --from-literal=url="$REPO_URL" \
    --from-file=sshPrivateKey="$tmp/key"
  kubectl -n argocd label secret "$SECRET" argocd.argoproj.io/secret-type=repository
  echo "created deploy key '$KEY_TITLE' and secret argocd/$SECRET"
fi

echo
echo "UI: https://data-dev.pepper.io/argocd  (user admin; until SSO in task 05)"
echo "initial password: kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d"
