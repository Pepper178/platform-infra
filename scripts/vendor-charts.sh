#!/usr/bin/env bash
# Vendor Helm charts listed in charts.lock.yaml into .charts/<service>/.
#   scripts/vendor-charts.sh            # all services
#   scripts/vendor-charts.sh <service>  # one service
# Requires: helm (v3), yq (mikefarah v4), git. Never uses `helm repo add`.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOCK="$ROOT/charts.lock.yaml"
CHARTS_DIR="$ROOT/.charts"

die() { echo "vendor-charts: $*" >&2; exit 1; }
command -v helm >/dev/null || die "helm not found"
command -v yq >/dev/null || die "yq not found"
yq --version | grep -q 'version v4' || die "yq v4 (mikefarah) required"

field() { yq -r ".charts[\"$1\"].$2 // \"\"" "$LOCK"; }

vendor_one() {
  local svc="$1" type repo chart version path tmp dest
  type="$(field "$svc" type)"
  [[ -n "$type" ]] || die "unknown service '$svc' (not in charts.lock.yaml)"
  repo="$(field "$svc" repo)"; chart="$(field "$svc" chart)"
  version="$(field "$svc" version)"; path="$(field "$svc" path)"
  dest="$CHARTS_DIR/$svc"

  if [[ "$type" == "local" ]]; then
    [[ -f "$dest/Chart.yaml" ]] || die "$svc: local chart missing $dest/Chart.yaml"
    echo "== $svc (local) kept as-is"
    return
  fi
  [[ -n "$repo" && -n "$version" ]] || die "$svc: repo and version are required"

  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  case "$type" in
    helm)
      [[ -n "$chart" ]] || die "$svc: chart is required"
      helm pull "$chart" --repo "$repo" --version "$version" --untar --untardir "$tmp" >/dev/null
      src="$tmp/$chart" ;;
    oci)
      [[ -n "$chart" ]] || die "$svc: chart is required"
      helm pull "${repo%/}/$chart" --version "$version" --untar --untardir "$tmp" >/dev/null 2>&1 \
        || helm pull "${repo%/}/$chart" --version "$version" --untar --untardir "$tmp"
      src="$tmp/$chart" ;;
    git)
      [[ -n "$path" ]] || die "$svc: path is required"
      git -c advice.detachedHead=false clone -q --depth 1 --branch "$version" "$repo" "$tmp/src"
      src="$tmp/src/$path" ;;
    *) die "$svc: unsupported type '$type'" ;;
  esac
  [[ -f "$src/Chart.yaml" ]] || die "$svc: no Chart.yaml at $src"

  rm -rf "$dest"
  mkdir -p "$CHARTS_DIR"
  cp -R "$src" "$dest"
  echo "== $svc ($type) $version -> .charts/$svc"
}

if [[ $# -gt 0 ]]; then
  for svc in "$@"; do vendor_one "$svc"; done
else
  while IFS= read -r svc; do vendor_one "$svc"; done < <(yq -r '.charts | keys | .[]' "$LOCK")
fi
