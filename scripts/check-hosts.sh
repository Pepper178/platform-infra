#!/usr/bin/env bash
# Fail if any file under values/ references a host other than data-dev.pepper.io.
# Checked: every scheme://host URL and every bare *.pepper.io name. s3:// and s3a:// are skipped
# (the part after // is a bucket, not a host).
# Allowed besides data-dev.pepper.io: cluster-internal names (<svc>.<namespace>[.svc[.cluster.local]])
# for the platform namespaces, localhost, and the image/git hosts github.com / ghcr.io.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
DIR="${1:-values}"

NS='ingress|cert-manager|argocd|vault|external-secrets|cnpg-system|platform-db|keycloak|storage|polaris|starrocks|airflow|ranger|ldap|metabase|portal|kube-system|default'
ALLOW="^(data-dev\.pepper\.io|localhost|127\.0\.0\.1|github\.com|ghcr\.io|[a-z0-9-]+(\.($NS))(\.svc(\.cluster\.local)?)?|[a-z0-9-]+\.svc(\.cluster\.local)?)$"

[[ -d "$DIR" ]] || { echo "check-hosts: $DIR not found, nothing to check"; exit 0; }

bad=0
while IFS=: read -r file line host; do
  host="${host,,}"
  if ! [[ "$host" =~ $ALLOW ]]; then
    echo "::error file=$file,line=$line::host '$host' is not allowed (only data-dev.pepper.io or cluster-internal)"
    bad=1
  fi
done < <(
  grep -rnoE '[a-zA-Z][a-zA-Z0-9+.-]*://[^/"'"'"' ]+|[A-Za-z0-9.-]+\.pepper\.io' "$DIR" \
    | grep -vE '^[^:]+:[0-9]+:s3a?://' \
    | sed -E 's#^([^:]+):([0-9]+):([a-zA-Z][a-zA-Z0-9+.-]*://)?(.*@)?#\1:\2:#; s#:[0-9]+$##' 
)
if [[ $bad -eq 0 ]]; then echo "check-hosts: OK"; fi
exit $bad
