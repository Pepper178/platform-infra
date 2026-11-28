#!/usr/bin/env bash
# make seed-samples [LOAD_DATE=yyyy-mm-dd]: load the Olist sample data. Runs on your machine. Safe to re-run.
#  1. Downloads olistbr/brazilian-ecommerce + olistbr/marketing-funnel-olist into samples/.data/ (gitignored)
#     with the Kaggle CLI in a container. Credentials stay on this machine; one of:
#       ~/.kaggle/kaggle.json | KAGGLE_USERNAME + KAGGLE_KEY | KAGGLE_API_TOKEN
#     FORCE_DOWNLOAD=1 re-downloads.
#  2. sample_olist (Postgres): applies samples/olist/schema.sql, then TRUNCATE + COPY each table in one
#     transaction, streamed into the platform-pg primary with `kubectl exec` (no local psql needed).
#  3. ldz (Silo): uploads the two marketing CSVs (plus a trailing load_date column) to
#       ldz/olist_marketing/{marketing_qualified_leads,closed_deals}/load_date=<LOAD_DATE>/
#     as Silo user ldz-writer, streamed through the Silo pod with `kubectl exec` (no local mcli needed).
#  Data license: CC BY-NC-SA 4.0 (non-commercial). Never bake it into an image.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DATA="$ROOT/samples/.data"
SCHEMA="$ROOT/samples/olist/schema.sql"
LOAD_DATE="${LOAD_DATE:-$(date +%F)}"
KAGGLE_IMAGE="${KAGGLE_IMAGE:-ghcr.io/pepper178/python:3.12.16-slim-348f22e}"
KAGGLE_PIP="kaggle==2.2.5 six==1.17.0"     # kaggle 2.2.5 imports six without declaring it
export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"

log() { echo "seed-samples: $*"; }
die() { echo "seed-samples: ERROR: $*" >&2; exit 1; }
[[ "$LOAD_DATE" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "LOAD_DATE must be yyyy-mm-dd"
for t in kubectl docker; do command -v "$t" >/dev/null || die "$t not found"; done

# ---------------------------------------------------------------- 1. download
download() {
  local args=()
  if [[ -n "${KAGGLE_API_TOKEN:-}" ]]; then args+=(-e KAGGLE_API_TOKEN)
  elif [[ -n "${KAGGLE_USERNAME:-}" && -n "${KAGGLE_KEY:-}" ]]; then args+=(-e KAGGLE_USERNAME -e KAGGLE_KEY)
  elif [[ -f "$HOME/.kaggle/kaggle.json" ]]; then args+=(-v "$HOME/.kaggle/kaggle.json:/tmp/.kaggle/kaggle.json:ro")
  else die "no Kaggle credentials (~/.kaggle/kaggle.json, KAGGLE_USERNAME+KAGGLE_KEY or KAGGLE_API_TOKEN)"; fi
  mkdir -p "$DATA"
  docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp "${args[@]}" -v "$DATA:/data" "$KAGGLE_IMAGE" sh -ec "
    pip -q install --user --no-warn-script-location $KAGGLE_PIP 2>&1 | grep -v notice || true
    export PATH=\$HOME/.local/bin:\$PATH
    kaggle datasets download olistbr/brazilian-ecommerce  -p /data/brazilian-ecommerce --unzip -q --force
    kaggle datasets download olistbr/marketing-funnel-olist -p /data/marketing-funnel  --unzip -q --force"
}
if [[ "${FORCE_DOWNLOAD:-0}" == 1 || ! -f "$DATA/brazilian-ecommerce/olist_orders_dataset.csv" \
      || ! -f "$DATA/marketing-funnel/olist_marketing_qualified_leads_dataset.csv" ]]; then
  log "downloading datasets from Kaggle"; download
else
  log "datasets already in samples/.data (FORCE_DOWNLOAD=1 to refresh)"
fi

# ---------------------------------------------------------------- 2. Postgres sample_olist
pg="$(kubectl -n platform-db get pod -l cnpg.io/cluster=platform-pg,cnpg.io/instanceRole=primary -o name | head -1)"
[[ -n "$pg" ]] || die "platform-pg primary pod not found"
psql() { kubectl -n platform-db exec -i "$pg" -c postgres -- psql -X -q -v ON_ERROR_STOP=1 -d sample_olist "$@"; }

log "applying schema to sample_olist"
psql < "$SCHEMA"

declare -A FILES=(
  [customers]=olist_customers_dataset.csv
  [geolocation]=olist_geolocation_dataset.csv
  [orders]=olist_orders_dataset.csv
  [order_items]=olist_order_items_dataset.csv
  [order_payments]=olist_order_payments_dataset.csv
  [order_reviews]=olist_order_reviews_dataset.csv
  [products]=olist_products_dataset.csv
  [sellers]=olist_sellers_dataset.csv
  [product_category_name_translation]=product_category_name_translation.csv
)
for t in customers geolocation orders order_items order_payments order_reviews products sellers product_category_name_translation; do
  f="$DATA/brazilian-ecommerce/${FILES[$t]}"
  [[ -f "$f" ]] || die "missing $f"
  # one transaction per table: truncate + load, so a re-run never doubles rows
  psql -1 -c "TRUNCATE olist.$t" -c "\\copy olist.$t FROM pstdin WITH (FORMAT csv, HEADER true, ENCODING 'UTF8')" < "$f"
  log "loaded olist.$t"
done
psql -c "ANALYZE" >/dev/null

# ---------------------------------------------------------------- 3. Silo ldz
silo="$(kubectl -n storage get pod -l app=silo -o name | head -1)"
[[ -n "$silo" ]] || die "silo pod not found"
sk="$(kubectl -n storage get secret silo-users -o jsonpath='{.data.ldz-writer}' | base64 -d)"
# Landed files get a trailing `load_date` column (header + one value per row). StarRocks 4.1.8 returns no
# rows when a FILES() path column (columns_from_path) is filtered or aggregated, so raw_ldz reads the date
# from the file itself. The load_date=<date>/ folder layout stays. Source columns are not changed.
stamp() { # <local csv> -> stdout; aborts on multi-line records (odd quote count on a line)
  awk -v d="$LOAD_DATE" '
    { sub(/\r$/, "") }
    { q = gsub(/"/, "\""); if (q % 2) { print "multi-line CSV record at line " NR > "/dev/stderr"; exit 2 } }
    NR == 1 { print $0 ",load_date"; next }
    { print $0 "," d }' "$1"
}
upload() { # <local file> <object path under bucket ldz>
  stamp "$1" >/dev/null || die "cannot stamp $1"
  # first stdin line = ldz-writer secret key (never in argv), the rest = file content
  { printf '%s\n' "$sk"; stamp "$1"; } | kubectl -n storage exec -i "$silo" -- sh -c \
    'IFS= read -r SK; MC_HOST_ldz="http://ldz-writer:${SK}@127.0.0.1:9000" mc pipe --quiet "ldz/ldz/$0" >/dev/null' "$2"
}
upload "$DATA/marketing-funnel/olist_marketing_qualified_leads_dataset.csv" \
  "olist_marketing/marketing_qualified_leads/load_date=$LOAD_DATE/olist_marketing_qualified_leads_dataset.csv"
upload "$DATA/marketing-funnel/olist_closed_deals_dataset.csv" \
  "olist_marketing/closed_deals/load_date=$LOAD_DATE/olist_closed_deals_dataset.csv"
log "uploaded marketing CSVs to ldz/olist_marketing/*/load_date=$LOAD_DATE/"

# ---------------------------------------------------------------- 4. row counts
log "row counts (sample_olist.olist):"
psql -A -t -F $'\t' -c "
  SELECT 'customers', count(*) FROM olist.customers UNION ALL
  SELECT 'geolocation', count(*) FROM olist.geolocation UNION ALL
  SELECT 'orders', count(*) FROM olist.orders UNION ALL
  SELECT 'order_items', count(*) FROM olist.order_items UNION ALL
  SELECT 'order_payments', count(*) FROM olist.order_payments UNION ALL
  SELECT 'order_reviews', count(*) FROM olist.order_reviews UNION ALL
  SELECT 'products', count(*) FROM olist.products UNION ALL
  SELECT 'sellers', count(*) FROM olist.sellers UNION ALL
  SELECT 'product_category_name_translation', count(*) FROM olist.product_category_name_translation" \
  | awk -F'\t' '{printf "  %-36s %9s\n", $1, $2}'
log "ldz objects:"
printf '%s\n' "$sk" | kubectl -n storage exec -i "$silo" -- sh -c \
  'IFS= read -r SK; MC_HOST_ldz="http://ldz-writer:${SK}@127.0.0.1:9000" mc ls --recursive ldz/ldz/olist_marketing/' \
  | awk '{print "  " $NF " (" $(NF-2) $(NF-1) ")"}'
unset sk

# ---------------------------------------------------------------- 5. refresh raw_ldz views
# starrocks-init (ArgoCD PostSync hook of manifests-starrocks) creates/refreshes the raw_ldz views once data exists.
log "re-syncing manifests-starrocks so starrocks-init refreshes the raw_ldz views"
kubectl -n argocd patch application manifests-starrocks --type merge \
  -p '{"operation":{"initiatedBy":{"username":"seed-samples"},"sync":{"revision":"main"}}}' >/dev/null
for i in $(seq 1 60); do
  phase="$(kubectl -n argocd get application manifests-starrocks -o jsonpath='{.status.operationState.phase}')"
  started="$(kubectl -n argocd get application manifests-starrocks -o jsonpath='{.status.operationState.operation.initiatedBy.username}')"
  [[ "$started" == seed-samples && "$phase" =~ ^(Succeeded|Failed|Error)$ ]] && break
  sleep 10
done
kubectl -n starrocks logs job/starrocks-init 2>/dev/null | grep -E 'raw_ldz|done' | sed 's/^/  /' || true
[[ "$phase" == Succeeded ]] || die "manifests-starrocks sync: ${phase:-timeout} (check ArgoCD)"
