#!/usr/bin/env bash
# Render every manifests/<dir> into .rendered/manifests-<dir>.yaml (run after render-charts.sh, which resets .rendered/).
# As ArgoCD does: a folder with a Chart.yaml is a Helm chart (it needs the host: PLATFORM_ENV, default
# scripts/example.env), one with a kustomization.yaml is built with kustomize, others are concatenated.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
PLATFORM_ENV="${PLATFORM_ENV:-scripts/example.env}"
source scripts/platform-env.sh
mkdir -p ./.rendered
for d in manifests/*/; do
  name="$(basename "$d")"; out="./.rendered/manifests-$name.yaml"
  if [[ -f "$d/Chart.yaml" ]]; then
    app_values "manifests-$name" | helm template "manifests-$name" "$d" -f - > "$out"
  elif [[ -f "$d/kustomization.yaml" ]]; then
    kubectl kustomize "$d" > "$out"
  else
    : > "$out"
    for f in "$d"*.yaml "$d"*.yml; do [[ -f "$f" ]] && { cat "$f"; echo; echo '---'; } >> "$out"; done
  fi
  echo "== manifests/$name -> $out"
done
