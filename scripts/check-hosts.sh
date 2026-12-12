#!/usr/bin/env bash
# Fail if the hostname of an installation is written in Git. It is set once, in bootstrap/platform.env (`make env`),
# and reaches the services through apps/dev/templates/ and {{ .Values.host }}.
#  1. values/: every scheme://host URL must be cluster-internal (<svc>.<namespace>[.svc[.cluster.local]]), localhost or
#     github.com / ghcr.io. s3:// and s3a:// are skipped (the part after // is a bucket).
#  2. manifests/ and apps/: routes, redirects and certificates must use {{ .Values.host }}, never a literal name.
#  3. with bootstrap/platform.env present (your machine): its HOST must not appear in any tracked file.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

NS='ingress|cert-manager|argocd|vault|external-secrets|cnpg-system|platform-db|storage|polaris|starrocks|airflow|ranger|ldap|metabase|portal|kube-system|default'
ALLOW="^(localhost|127\.0\.0\.1|github\.com|ghcr\.io|[a-z0-9-]+(\.($NS))(\.svc(\.cluster\.local)?)?|[a-z0-9-]+\.svc(\.cluster\.local)?)$"

bad=0
err() { echo "::error file=$1,line=$2::$3"; bad=1; }
while IFS=: read -r file line host; do
  host="${host,,}"
  [[ "$host" =~ $ALLOW ]] || err "$file" "$line" "host '$host' is not allowed: use {{ .Values.host }} / apps/dev/templates, or a cluster-internal name"
done < <(
  grep -rnoE '[a-zA-Z][a-zA-Z0-9+.-]*://[^/"'"'"' ]+' values \
    | grep -vE '^[^:]+:[0-9]+:s3a?://|://(<host>|\{\{)' \
    | sed -E 's#^([^:]+):([0-9]+):([a-zA-Z][a-zA-Z0-9+.-]*://)?(.*@)?#\1:\2:#; s#:[0-9]+$##'
)
while IFS=: read -r file line text; do
  err "$file" "$line" "literal hostname, use {{ .Values.host }}: $text"
done < <(grep -rnE 'Host(SNI)?\(`[^{*]|(commonName|replacement|regex): *"?\^?(https?://)?[a-z0-9-]+\\?\.[a-z]|rewrite name [^{]' manifests apps --include='*.yaml')
if [[ -f bootstrap/platform.env ]]; then
  # shellcheck source=/dev/null
  h="$(source bootstrap/platform.env; echo "$HOST")"
  while IFS=: read -r file line _; do err "$file" "$line" "the hostname of this installation ($h)"; done < <(git grep -nIF "$h" || true)
fi
[[ $bad -eq 0 ]] && echo "check-hosts: OK"
exit $bad
