#!/usr/bin/env bash
# check-fe-log-secrets.sh: count how often each StarRocks catalog/user secret appears in the FE logs.
# Prints counts only, never values. Exit 1 on an unexpected leak.
# Known (StarRocks 4.1.8 limitations, see README Troubleshooting):
#  - ldz-reader key: inside the raw_ldz view SQL, logged when views are created/replayed (fe.log, audit).
#  - Polaris credential: the audit log does not mask iceberg.catalog.oauth2.credential in CREATE CATALOG
#    (once per catalog creation; starrocks-init recreates only on credential change).
# Unexpected: anything else, in particular secrets in fe.log (ALTER CATALOG logs every property; never do it).
set -euo pipefail
export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
NS=starrocks POD="${FE_POD:-starrocks-fe-0}"
{
  for n in RAW_READER_PASSWORD SILO_SECRET_KEY POLARIS_CLIENT_SECRET DBT_PASSWORD LDZ_SECRET_KEY METABASE_PASSWORD LDAP_BIND_PASSWORD; do
    printf '%s %s\n' "$n" "$(kubectl -n "$NS" get secret starrocks-init -o jsonpath="{.data.$n}" | base64 -d)"
  done
  printf 'ROOT_PASSWORD %s\n' "$(kubectl -n "$NS" get secret starrocks-root -o jsonpath='{.data.password}' | base64 -d)"
} | kubectl -n "$NS" exec -i "$POD" -c fe -- bash -c '
  cd /opt/starrocks/fe/log; rc=0
  count() { cat $1 2>/dev/null | grep -cF -- "$2" || true; }
  printf "%-22s %8s %8s\n" secret fe.log audit
  while read -r name value; do
    [ -n "$value" ] || { echo "$name: (empty, skipped)"; continue; }
    s=$(count "fe.log* fe.warn.log*" "$value"); a=$(count "fe.audit.log*" "$value"); note=""
    case "$name" in
      LDZ_SECRET_KEY) note="known (raw_ldz view SQL)" ;;
      POLARIS_CLIENT_SECRET) [ "$s" -gt 0 ] && { note="LEAK in fe.log"; rc=1; } || note="audit: known (CREATE CATALOG)" ;;
      *) [ $((s + a)) -gt 0 ] && { note="LEAK"; rc=1; } ;;
    esac
    printf "%-22s %8s %8s  %s\n" "$name" "$s" "$a" "$note"
  done
  exit $rc'
