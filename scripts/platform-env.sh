# Sourced by scripts that need the values of this installation (bootstrap/platform.env, written by `make env`).
# Sets HOST, REPO_URL, DAGS_REPO_URL, REVISION, TITLE. PLATFORM_ENV=<file> reads another file (CI uses an example).
PLATFORM_ENV="${PLATFORM_ENV:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../bootstrap" && pwd)/platform.env}"
[[ -f "$PLATFORM_ENV" ]] || { echo "no $PLATFORM_ENV: run  make -C bootstrap env HOST=<your host>  first" >&2; exit 1; }
# shellcheck source=/dev/null
source "$PLATFORM_ENV"

# render_apps [helm args]: the Applications of apps/dev with these values
render_apps() {
  helm template platform-apps "$(dirname "${BASH_SOURCE[0]}")/../apps/dev" --set-string "host=$HOST" \
    --set-string "repoURL=$REPO_URL" --set-string "dagsRepoURL=$DAGS_REPO_URL" \
    --set-string "revision=$REVISION" --set-string "title=${TITLE//,/\\,}" --set renderRoot=true "$@"
}
# app_values <application>: the per-installation Helm values that Application passes to its chart (YAML, may be {})
app_values() {
  render_apps -s "templates/$1.yaml" | python3 -c '
import sys, yaml
s = yaml.safe_load(sys.stdin)["spec"]
src = s["sources"][0] if "sources" in s else s["source"]
yaml.safe_dump((src.get("helm") or {}).get("valuesObject") or {}, sys.stdout)'
}
