#!/usr/bin/env bash
# make argocd: install ArgoCD from the vendored chart. REPO_URL (platform.env) over SSH: also create (once) a read-only
# deploy key and the ArgoCD repository Secret. Over https the repo is public and needs no credential. Safe to re-run.
# Requires: helm, kubectl, python3; for an SSH address also gh (authenticated, admin on the repo) and ssh-keygen.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/scripts/platform-env.sh"
REPO_SLUG="${REPO_URL#*github.com[:/]}"; REPO_SLUG="${REPO_SLUG%.git}"
SECRET=repo-platform-infra
KEY_TITLE="argocd-dev (read-only)"

helm upgrade --install argocd "$ROOT/.charts/argo-cd" -n argocd --create-namespace \
  -f "$ROOT/values/base/argo-cd.yaml" -f "$ROOT/values/dev/argo-cd.yaml" -f <(app_values argo-cd) --wait --timeout 10m

if [[ "$REPO_URL" == https://* ]]; then
  echo "repo $REPO_URL: public over https, no credential needed"
elif kubectl -n argocd get secret "$SECRET" >/dev/null 2>&1; then
  echo "repo credential $SECRET already exists (not touched)"
else
  tmp="$(mktemp -d)"
  trap 'rm -rf -- "$tmp"' EXIT
  ssh-keygen -q -t ed25519 -N '' -C "argocd@$HOST" -f "$tmp/key"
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
echo "UI: https://$HOST/argocd  (LDAP login, once lldap runs)"
