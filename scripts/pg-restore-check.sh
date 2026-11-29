#!/usr/bin/env bash
# pg-restore-check.sh [--date yyyy-mm-dd] [<db> ...]: prove the Postgres backups can be restored.
#
# For each database (default: all that pg-dump-nightly backs up) a temporary Job in namespace platform-db downloads
# s3://backups/postgres/<db>/<date>.sql.gz (default: the newest), restores it into a scratch database
# restore_check_<db>, compares tables and row counts with the live database, and drops the scratch database.
# The live databases are only read. Exit 1 if a restore fails or tables are missing.
#
# Real restore (replacing a database) is a manual procedure: platform-infra README, "Backups and restore".
set -euo pipefail
export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
NS=platform-db DATE=""
die() { echo "pg-restore-check: ERROR: $*" >&2; exit 1; }
[[ "${1:-}" == --date ]] && { DATE="$2"; shift 2; [[ "$DATE" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "--date yyyy-mm-dd"; }
DBS="$*"
if [[ -z "$DBS" ]]; then
  DBS="$(kubectl -n "$NS" get cronjob pg-dump-nightly -o json \
    | jq -r '.spec.jobTemplate.spec.template.spec.containers[0].env[] | select(.name=="DATABASES") | .value')"
fi
for db in $DBS; do [[ "$db" =~ ^[a-z_][a-z0-9_]*$ ]] || die "bad database name '$db'"; done
# same images as the backup job, so restore uses the backup's own pg/mc versions
read -r PG_IMAGE MC_IMAGE < <(kubectl -n "$NS" get cronjob pg-dump-nightly -o json \
  | jq -r '.spec.jobTemplate.spec.template.spec | "\(.containers[0].image) \(.initContainers[0].image)"')
JOB="pg-restore-check-$(date +%s)"

kubectl apply -f - >/dev/null <<EOF
apiVersion: batch/v1
kind: Job
metadata: {name: $JOB, namespace: $NS, labels: {app: pg-restore-check}}
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 3600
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
        - name: check
          image: $PG_IMAGE
          env:
            - {name: PGHOST, value: platform-pg-rw}
            - {name: PGSSLMODE, value: require}
            - {name: PGUSER, valueFrom: {secretKeyRef: {name: platform-pg-superuser, key: username}}}
            - {name: PGPASSWORD, valueFrom: {secretKeyRef: {name: platform-pg-superuser, key: password}}}
            - {name: DATABASES, value: "$DBS"}
            - {name: DUMP_DATE, value: "$DATE"}
            - {name: MC_CONFIG_DIR, value: /work/.mc}
            - {name: HOME, value: /work}
          envFrom:
            - secretRef: {name: pg-dump-s3}
          command: [/bin/bash, -ceu]
          args:
            - |
              export MC_HOST_silo="http://\${AWS_ACCESS_KEY_ID}:\${AWS_SECRET_ACCESS_KEY}@silo.storage:9000"
              set -o pipefail; mc=/tools/mc; rc=0
              # table -> exact row count, for every user table of a database
              counts() { psql -d "\$1" -XAtq -v ON_ERROR_STOP=1 -c "select format('select %L, count(*) from %I.%I;', n.nspname||'.'||c.relname, n.nspname, c.relname) from pg_class c join pg_namespace n on n.oid=c.relnamespace where c.relkind in ('r','p') and n.nspname not in ('pg_catalog','information_schema') and n.nspname not like 'pg_toast%' order by 1" | psql -d "\$1" -XAtq -v ON_ERROR_STOP=1 -F' ' | sort; }
              for db in \$DATABASES; do
                f="\${DUMP_DATE:-\$(\$mc ls "silo/backups/postgres/\$db/" | awk '{print \$NF}' | sort | tail -1 | sed 's/.sql.gz\$//')}"
                [ -n "\$f" ] || { echo "\$db: NO BACKUP FOUND"; rc=1; continue; }
                \$mc cp --quiet "silo/backups/postgres/\$db/\$f.sql.gz" /work/dump.sql.gz >/dev/null
                scratch="restore_check_\$db"
                psql -d postgres -XAtq -c "drop database if exists \$scratch" -c "create database \$scratch" 2>/dev/null
                if gunzip -c /work/dump.sql.gz | psql -d "\$scratch" -Xq -v ON_ERROR_STOP=1 >/work/restore.log 2>&1; then
                  if ! counts "\$scratch" > /work/restored || ! counts "\$db" > /work/live; then
                    echo "\$db dump \$f: COUNTING FAILED"; rc=1; psql -d postgres -XAtq -c "drop database if exists \$scratch"; continue
                  fi
                  t_r=\$(wc -l < /work/restored); t_l=\$(wc -l < /work/live)
                  missing=\$(join -v2 /work/restored /work/live | awk '{print \$1}' | tr '\n' ' ')
                  r_r=\$(awk '{s+=\$2} END {print s+0}' /work/restored); r_l=\$(awk '{s+=\$2} END {print s+0}' /work/live)
                  printf '%-13s dump %s: restored OK, tables %s/%s, rows %s (live now %s)%s\n' "\$db" "\$f" "\$t_r" "\$t_l" "\$r_r" "\$r_l" "\${missing:+, MISSING: \$missing}"
                  [ -z "\$missing" ] && [ "\$t_l" -gt 0 ] && [ "\$t_r" -gt 0 ] || { echo "  -> FAIL (missing tables or none found)"; rc=1; }
                else
                  echo "\$db dump \$f: RESTORE FAILED:"; grep -iE 'error|fatal' /work/restore.log | head -5; rc=1
                fi
                psql -d postgres -XAtq -c "drop database if exists \$scratch"
                rm -f /work/dump.sql.gz /work/restore.log /work/restored /work/live
              done
              exit \$rc
          volumeMounts:
            - {name: tools, mountPath: /tools}
            - {name: work, mountPath: /work}
          resources:
            requests: {cpu: 200m, memory: 256Mi}
EOF
echo "pg-restore-check: job $NS/$JOB started (databases: $DBS)"
until kubectl -n "$NS" get job "$JOB" -o jsonpath='{.status.succeeded}{.status.failed}' | grep -q .; do sleep 5; done
kubectl -n "$NS" logs "job/$JOB" -c check
if [[ "$(kubectl -n "$NS" get job "$JOB" -o jsonpath='{.status.succeeded}')" == 1 ]]; then
  kubectl -n "$NS" delete job "$JOB" --wait=false >/dev/null; echo "pg-restore-check: all restores OK"
else
  die "a restore failed (job $NS/$JOB kept for an hour: kubectl -n $NS logs job/$JOB -c check)"
fi
