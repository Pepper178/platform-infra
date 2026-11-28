#!/usr/bin/env bash
# starrocks-init: idempotent bootstrap of the StarRocks cluster (ArgoCD PostSync Job).
# SQL is rendered from env vars at runtime and sent on stdin; secrets never appear in argv or logs.
set -euo pipefail
H="${FE_HOST:-starrocks-fe-service.starrocks}"; P="${FE_PORT:-9030}"
sql() { mysql -h "$H" -P "$P" -u root --connect-timeout 5 --batch --skip-column-names "$@"; }
log() { echo "starrocks-init: $*"; }

# 1. wait for the FE (also covers the NetworkPolicy start-up delay)
for i in $(seq 1 120); do
  if MYSQL_PWD="$ROOT_PASSWORD" sql -e 'SELECT 1' >/dev/null 2>&1 || MYSQL_PWD= sql -e 'SELECT 1' >/dev/null 2>&1; then break; fi
  [ "$i" = 120 ] && { log "FE not reachable"; exit 1; }
  sleep 5
done

# 2. root password (first run: root has no password)
if MYSQL_PWD="$ROOT_PASSWORD" sql -e 'SELECT 1' >/dev/null 2>&1; then
  log "root password already set"
else
  printf "SET PASSWORD FOR 'root' = PASSWORD('%s');\n" "$ROOT_PASSWORD" | MYSQL_PWD= sql
  log "root password set"
fi
export MYSQL_PWD="$ROOT_PASSWORD"

# 3. wait for at least one alive CN (it registers itself once the root password matches its MYSQL_PWD)
for i in $(seq 1 120); do
  alive="$(sql -e 'SHOW COMPUTE NODES' 2>/dev/null | awk -F'\t' '{for (c=1;c<=NF;c++) if ($c=="true") n++} END {print n+0}')"
  [ "${alive:-0}" -gt 0 ] && break
  [ "$i" = 120 ] && { log "no alive compute node"; exit 1; }
  sleep 5
done
log "compute node(s) alive"

# 4. storage volume, users, roles, catalog
sql <<SQL
CREATE STORAGE VOLUME IF NOT EXISTS def_volume
  TYPE = S3
  LOCATIONS = ("s3://starrocks-data/")
  PROPERTIES (
    "enabled" = "true",
    "aws.s3.region" = "us-east-1",
    "aws.s3.endpoint" = "http://silo.storage:9000",
    "aws.s3.enable_path_style_access" = "true",
    "aws.s3.use_aws_sdk_default_behavior" = "false",
    "aws.s3.use_instance_profile" = "false",
    "aws.s3.access_key" = "${SILO_ACCESS_KEY}",
    "aws.s3.secret_key" = "${SILO_SECRET_KEY}"
  );
SET def_volume AS DEFAULT STORAGE VOLUME;

CREATE USER IF NOT EXISTS 'dbt'@'%' IDENTIFIED BY '${DBT_PASSWORD}';
ALTER USER 'dbt'@'%' IDENTIFIED BY '${DBT_PASSWORD}';
CREATE ROLE IF NOT EXISTS dbt_rw;
CREATE ROLE IF NOT EXISTS analyst_ro;

CREATE EXTERNAL CATALOG IF NOT EXISTS warehouse
  COMMENT "Iceberg via Apache Polaris (catalog warehouse)"
  PROPERTIES (
    "type" = "iceberg",
    "iceberg.catalog.type" = "rest",
    "iceberg.catalog.uri" = "http://polaris.polaris:8181/api/catalog",
    "iceberg.catalog.warehouse" = "warehouse",
    "iceberg.catalog.security" = "oauth2",
    "iceberg.catalog.oauth2.credential" = "${POLARIS_CLIENT_ID}:${POLARIS_CLIENT_SECRET}",
    "iceberg.catalog.oauth2.scope" = "PRINCIPAL_ROLE:ALL",
    "iceberg.catalog.vended-credentials-enabled" = "false",
    "aws.s3.region" = "us-east-1",
    "aws.s3.endpoint" = "http://silo.storage:9000",
    "aws.s3.enable_path_style_access" = "true",
    "aws.s3.access_key" = "${SILO_ACCESS_KEY}",
    "aws.s3.secret_key" = "${SILO_SECRET_KEY}"
  );

-- dbt: everything in catalog warehouse (Ranger takes over in task 12)
GRANT USAGE ON CATALOG warehouse TO ROLE dbt_rw;
SET CATALOG warehouse;
GRANT ALL ON ALL DATABASES TO ROLE dbt_rw;
GRANT ALL ON ALL TABLES IN ALL DATABASES TO ROLE dbt_rw;
SET CATALOG default_catalog;
GRANT dbt_rw TO USER 'dbt'@'%';
SET DEFAULT ROLE dbt_rw TO 'dbt'@'%';

-- analysts: curated layers only
GRANT USAGE ON CATALOG warehouse TO ROLE analyst_ro;
SET CATALOG warehouse;
GRANT SELECT ON ALL TABLES IN DATABASE \`cube\` TO ROLE analyst_ro;   -- cube is a reserved word in StarRocks
GRANT SELECT ON ALL TABLES IN DATABASE \`rpt\` TO ROLE analyst_ro;
SET CATALOG default_catalog;
SQL
log "storage volume, users, roles, catalog warehouse: OK"
sql -e 'SHOW CATALOGS' | awk '{print "  catalog: " $1}'
log "done"
