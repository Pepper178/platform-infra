#!/usr/bin/env bash
# Render every manifests/<dir> into .rendered/manifests-<dir>.yaml (run after render-charts.sh, which resets .rendered/).
# Folders with a kustomization.yaml are built with kustomize (as ArgoCD does); others are concatenated.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
mkdir -p ./.rendered
for d in manifests/*/; do
  name="$(basename "$d")"; out="./.rendered/manifests-$name.yaml"
  if [[ -f "$d/kustomization.yaml" ]]; then
    kubectl kustomize "$d" > "$out"
  else
    : > "$out"
    for f in "$d"*.yaml "$d"*.yml; do [[ -f "$f" ]] && { cat "$f"; echo; echo '---'; } >> "$out"; done
  fi
  echo "== manifests/$name -> $out"
done
