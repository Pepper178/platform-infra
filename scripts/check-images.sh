#!/usr/bin/env bash
# Fail if any rendered chart or manifest references an image outside our private GHCR (ghcr.io/pepper178/).
# Run after scripts/render-charts.sh and scripts/render-manifests.sh (reads .rendered/*.yaml).
# Checks every string field named `image` or `imageName` (Pods, Jobs, CNPG Cluster/Pooler, StarRocks CRs, ...).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
PREFIX="${IMAGE_PREFIX:-ghcr.io/pepper178/}"
shopt -s nullglob
files=(./.rendered/*.yaml)
[[ ${#files[@]} -gt 0 ]] || { echo "check-images: nothing rendered (run render-charts.sh + render-manifests.sh first)"; exit 1; }

bad=0; n=0
while IFS=$'\t' read -r file img; do
  [[ -z "$img" ]] && continue
  n=$((n+1))
  if [[ "$img" != "$PREFIX"* ]]; then
    echo "::error file=$file::image '$img' is not from $PREFIX"
    bad=1
  fi
done < <(
  for f in "${files[@]}"; do
    # skip `helm test` hooks: ArgoCD never runs them
    yq -N 'select(((.metadata.annotations["helm.sh/hook"] // "") | test("test")) | not)
           | .. | select(tag == "!!map") | (.image, .imageName) | select(tag == "!!str")' "$f" 2>/dev/null \
      | sed "s#^#$(basename "$f")\t#"
  done | sort -u
)
[[ $bad -eq 0 ]] && echo "check-images: OK ($n image references, all from $PREFIX)"
exit $bad
