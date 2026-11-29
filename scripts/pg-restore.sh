#!/usr/bin/env bash
# pg-restore.sh <db> [--date yyyy-mm-dd] --yes: replace database <db> with a backup (newest by default).
#
# Safe swap, nothing is dropped:
#   1. restore s3://backups/postgres/<db>/<date>.sql.gz into a new database <db>_restore, as <db>'s owner role
#      (so the application keeps owning its objects);
#   2. disconnect every client of <db>;
#   3. rename <db> -> <db>_before_restore_<yyyymmddhhmm>, <db>_restore -> <db>.
# Stop the database's users first (README "Backups and restore" lists them) and start them again afterwards.
# Once you are happy, drop the old copy: DROP DATABASE <db>_before_restore_<...>;  (as the Postgres superuser).
set -euo pipefail
export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
NS=platform-db DATE="" YES=0 DB=""
die() { echo "pg-restore: ERROR: $*" >&2; exit 1; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --date) DATE="$2"; shift 2 ;;
    --yes) YES=1; shift ;;
    -*) die "unknown option $1" ;;
    *) DB="$1"; shift ;;
  esac
done
[[ "$DB" =~ ^[a-z_][a-z0-9_]*$ ]] || die "usage: pg-restore.sh <db> [--date yyyy-mm-dd] --yes"
[[ -z "$DATE" || "$DATE" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "--date yyyy-mm-dd"
[[ "$YES" == 1 ]] || die "this replaces database '$DB' (the current one is kept as ${DB}_before_restore_<time>). Stop its users, then re-run with --yes."
read -r PG_IMAGE MC_IMAGE < <(kubectl -n "$NS" get cronjob pg-dump-nightly -o json \
  | jq -r '.spec.jobTemplate.spec.template.spec | "\(.containers[0].image) \(.initContainers[0].image)"')
JOB="pg-restore-$(date +%s)" STAMP="$(date -u +%Y%m%d%H%M)"

kubectl apply -f - >/dev/null <<EOF
apiVersion: batch/v1
kind: Job
metadata: {name: $JOB, namespace: $NS, labels: {app: pg-restore}}
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 86400
  template:
    spec:
      restartPolicy: Never
      securityContext: {runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, fsGroup: 26}
      volumes:
        - {name: tools, emptyDir: {}}
        - {name: work, emptyDir: {}}
      initContainers:
        - name: mc
          image: $MC_IMAGE
          command: [/usr/bin/cp, /usr/bin/mc, /tools/mc]
          volumeMounts: [{name: tools, mountPath: /tools}]
      containers:
        - name: restore
          image: $PG_IMAGE
          env:
            - {name: PGHOST, value: platform-pg-rw}
            - {name: PGSSLMODE, value: require}
            - {name: PGUSER, valueFrom: {secretKeyRef: {name: platform-pg-superuser, key: username}}}
            - {name: PGPASSWORD, valueFrom: {secretKeyRef: {name: platform-pg-superuser, key: password}}}
            - {name: DB, value: "$DB"}
            - {name: DUMP_DATE, value: "$DATE"}
            - {name: STAMP, value: "$STAMP"}
            - {name: MC_CONFIG_DIR, value: /work/.mc}
            - {name: HOME, value: /work}
          envFrom:
            - secretRef: {name: pg-dump-s3}
          command: [/bin/bash, -ceu]
          args:
            - |
              set -o pipefail
              export MC_HOST_silo="http://\${AWS_ACCESS_KEY_ID}:\${AWS_SECRET_ACCESS_KEY}@silo.storage:9000"
              mc=/tools/mc; q() { psql -d postgres -XAtq -v ON_ERROR_STOP=1 "\$@"; }
              owner="\$(q -c "select pg_get_userbyid(datdba) from pg_database where datname = '\$DB'")"
              [ -n "\$owner" ] || { echo "database \$DB does not exist"; exit 1; }
              f="\${DUMP_DATE:-\$(\$mc ls "silo/backups/postgres/\$DB/" | awk '{print \$NF}' | sort | tail -1 | sed 's/.sql.gz\$//')}"
              [ -n "\$f" ] || { echo "no backup for \$DB"; exit 1; }
              \$mc cp --quiet "silo/backups/postgres/\$DB/\$f.sql.gz" /work/dump.sql.gz >/dev/null
              echo "restoring \$DB from dump \$f into \${DB}_restore (owner \$owner)"
              q -c "drop database if exists \${DB}_restore" -c "create database \${DB}_restore owner \"\$owner\"" 2>/dev/null
              { echo "set role \"\$owner\";"; gunzip -c /work/dump.sql.gz; } | psql -d "\${DB}_restore" -Xq -v ON_ERROR_STOP=1 >/work/restore.log 2>&1 \
                || { echo "RESTORE FAILED (\$DB untouched):"; grep -iE 'error|fatal' /work/restore.log | head -5; q -c "drop database \${DB}_restore"; exit 1; }
              tables="\$(psql -d "\${DB}_restore" -XAtq -c "select count(*) from pg_tables where schemaname not in ('pg_catalog','information_schema')")"
              echo "restored \$tables tables; swapping (clients of \$DB are disconnected)"
              q -c "alter database \"\$DB\" allow_connections false" \
                -c "select count(pg_terminate_backend(pid)) from pg_stat_activity where datname = '\$DB' and pid <> pg_backend_pid()" >/dev/null
              q -c "alter database \"\$DB\" rename to \${DB}_before_restore_\$STAMP" \
                -c "alter database \${DB}_restore rename to \"\$DB\"" \
                -c "alter database \${DB}_before_restore_\$STAMP allow_connections true"
              echo "done: \$DB = dump \$f; previous database kept as \${DB}_before_restore_\$STAMP"
          volumeMounts:
            - {name: tools, mountPath: /tools}
            - {name: work, mountPath: /work}
          resources:
            requests: {cpu: 200m, memory: 256Mi}
EOF
echo "pg-restore: job $NS/$JOB started"
until kubectl -n "$NS" get job "$JOB" -o jsonpath='{.status.succeeded}{.status.failed}' | grep -q .; do sleep 5; done
kubectl -n "$NS" logs "job/$JOB" -c restore
[[ "$(kubectl -n "$NS" get job "$JOB" -o jsonpath='{.status.succeeded}')" == 1 ]] || die "restore failed (job $NS/$JOB kept for a day)"
kubectl -n "$NS" delete job "$JOB" --wait=false >/dev/null
echo "pg-restore: start the database's users again and check them; drop ${DB}_before_restore_${STAMP} when happy."
