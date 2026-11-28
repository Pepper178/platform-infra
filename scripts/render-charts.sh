#!/usr/bin/env bash
# helm lint + helm template every chart in .charts/ that has values files, into .rendered/<svc>.yaml.
# Charts with no values/base/<svc>.yaml and no values/dev/<svc>.yaml yet are skipped.
#   scripts/render-charts.sh [svc ...]
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
source scripts/namespaces.sh
rm -rf ./.rendered
mkdir -p ./.rendered

svcs=("$@"); [[ ${#svcs[@]} -gt 0 ]] || mapfile -t svcs < <(ls .charts)
rc=0
for svc in "${svcs[@]}"; do
  args=()
  for layer in base dev; do
    f="values/$layer/$svc.yaml"; [[ -f "$f" ]] && args+=(-f "$f")
  done
  if [[ ${#args[@]} -eq 0 ]]; then echo "-- $svc: no values files yet, skipped"; continue; fi
  ns="$(svc_namespace "$svc")"
  echo "== $svc (namespace $ns)"
  helm lint ".charts/$svc" "${args[@]}" --namespace "$ns" || rc=1
  helm template "$svc" ".charts/$svc" "${args[@]}" --namespace "$ns" --include-crds > "./.rendered/$svc.yaml" || rc=1
done
exit $rc
