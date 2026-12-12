#!/usr/bin/env bash
# make root: apply the app-of-apps root Application with the values of platform.env. Run again after changing them.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/scripts/platform-env.sh"

phase="$(kubectl -n argocd get application root -o jsonpath='{.status.operationState.phase}' 2>/dev/null || true)"
render_apps -s templates/root.yaml | kubectl apply -f -
# A sync that was already running goes on with the old values, and retries for up to half an hour: end it. ArgoCD then
# starts a new one by itself.
if [[ "$phase" == Running ]]; then
  kubectl -n argocd exec sts/argocd-application-controller -- argocd app terminate-op root --core || true
fi
