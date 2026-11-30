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

-- Authorization is Apache Ranger (fe.conf access_control = ranger; service starrocks_dev, policies from
-- platform-infra .charts/ranger/files/policies). Native users only authenticate: root, dbt, metabase.
CREATE USER IF NOT EXISTS 'dbt'@'%' IDENTIFIED BY '${DBT_PASSWORD}';
ALTER USER 'dbt'@'%' IDENTIFIED BY '${DBT_PASSWORD}';
SET DEFAULT ROLE NONE TO 'dbt'@'%';
CREATE USER IF NOT EXISTS 'metabase'@'%' IDENTIFIED BY '${METABASE_PASSWORD}';
ALTER USER 'metabase'@'%' IDENTIFIED BY '${METABASE_PASSWORD}';
SET DEFAULT ROLE NONE TO 'metabase'@'%';
DROP ROLE IF EXISTS dbt_rw;       -- native roles from before Ranger (task 08..11)
DROP ROLE IF EXISTS analyst_ro;

CREATE DATABASE IF NOT EXISTS raw_ldz;
SQL
log "storage volume, users, database raw_ldz: OK"

# 5. external catalogs (Ranger-authorized). Never ALTER CATALOG: StarRocks 4.1.8 writes every catalog property,
#    secrets included, in plain text to fe.log on ALTER (and again on every journal replay). CREATE/DROP do not.
#    The COMMENT carries a fingerprint of the credentials; when it changes (rotation), the catalog is recreated.
catalog() { # <name> <fingerprint> <CREATE statement>
  local name="$1" fp="$2" ddl="$3" comment
  comment="$(sql -e 'SHOW CATALOGS' | awk -F'\t' -v n="$name" '$1==n {print $3}')"
  if [[ "$comment" == *"[cfg $fp]"* ]]; then log "catalog $name: up to date"; return; fi
  [[ -n "$comment" ]] && { sql -e "DROP CATALOG $name"; log "catalog $name: credentials or settings changed, recreating"; }
  printf '%s\n' "$ddl" | sql
  log "catalog $name: created"
}
fpr() { printf '%s|' "$@" | sha256sum | cut -c1-12; }   # not reversible; bump the "v" when the DDL changes

fp="$(fpr v1 "$POLARIS_CLIENT_ID" "$POLARIS_CLIENT_SECRET" "$SILO_ACCESS_KEY" "$SILO_SECRET_KEY")"
catalog warehouse "$fp" "$(cat <<SQL
CREATE EXTERNAL CATALOG warehouse
  COMMENT "Iceberg via Apache Polaris (catalog warehouse) [cfg ${fp}]"
  PROPERTIES (
    "type" = "iceberg",
    "iceberg.catalog.type" = "rest",
    "iceberg.catalog.uri" = "http://polaris.polaris:8181/api/catalog",
    "iceberg.catalog.warehouse" = "warehouse",
    "catalog.access.control" = "ranger",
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
SQL
)"

# raw_olist: Postgres sample_olist, read-only role raw_reader (driver baked into FE and CN images)
fp="$(fpr v1 "$RAW_READER_PASSWORD")"
catalog raw_olist "$fp" "$(cat <<SQL
CREATE EXTERNAL CATALOG raw_olist
  COMMENT "Postgres sample_olist (JDBC, read-only) [cfg ${fp}]"
  PROPERTIES (
    "type" = "jdbc",
    "user" = "raw_reader",
    "password" = "${RAW_READER_PASSWORD}",
    "jdbc_uri" = "jdbc:postgresql://platform-pg-rw.platform-db:5432/sample_olist?sslmode=require",
    "driver_url" = "file:///opt/starrocks/drivers/postgresql.jar",
    "driver_class" = "org.postgresql.Driver",
    "catalog.access.control" = "ranger"
  );
SQL
)"

# 6. People log in with their LDAP username and password (fe.conf authentication_chain = native,ldap; clients
#    must use TLS and the mysql_clear_password plugin). Ranger decides what they may do: their groups come from
#    Keycloak, which reads them from LDAP (ranger-usersync). root, dbt, metabase stay native.
#    One method per chain: StarRocks asks every client for the method of the first integration in the chain, so
#    password (LDAP) and token (Keycloak JWT) logins cannot both work; the token integrations of task 12 are gone.
#    The integration is recreated, never altered, when its settings or the bind password change (fingerprint in
#    the comment), like the catalogs above.
sql -e 'ADMIN SET FRONTEND CONFIG ("authentication_chain" = "native,ldap")'   # now; fe.conf keeps it on restart
for old in keycloak_jwt keycloak; do
  if sql -e 'SHOW SECURITY INTEGRATIONS' | awk '{print $1}' | grep -qx "$old"; then
    sql -e "DROP SECURITY INTEGRATION $old"; log "security integration $old: dropped (replaced by ldap)"
  fi
done
LDAP_BASE="dc=platform,dc=local"
fp="$(fpr v1 "$LDAP_BIND_PASSWORD" "$LDAP_BASE")"
comment="$(sql -e 'SHOW SECURITY INTEGRATIONS' | awk -F'\t' '$1=="ldap" {print $3}')"
if [[ "$comment" == *"[cfg $fp]"* ]]; then
  log "security integration ldap: up to date"
else
  [[ -n "$comment" ]] && { sql -e 'DROP SECURITY INTEGRATION ldap'; log "security integration ldap: bind password or settings changed, recreating"; }
  sql <<SQL
CREATE SECURITY INTEGRATION ldap PROPERTIES (
  "type" = "authentication_ldap_simple",
  "authentication_ldap_simple_server_host" = "lldap.ldap.svc.cluster.local",
  "authentication_ldap_simple_server_port" = "3890",
  "authentication_ldap_simple_bind_base_dn" = "ou=people,${LDAP_BASE}",
  "authentication_ldap_simple_user_search_attr" = "uid",
  "authentication_ldap_simple_bind_root_dn" = "uid=svc-starrocks,ou=people,${LDAP_BASE}",
  "authentication_ldap_simple_bind_root_pwd" = "${LDAP_BIND_PASSWORD}",
  "comment" = "LDAP password login (lldap, namespace ldap) [cfg ${fp}]"
);
SQL
  log "security integration ldap: created"
fi

# 7. raw_ldz views over the landing zone. StarRocks validates a FILES() view against the files, so the views
#    can only be created once data has landed (make seed-samples re-syncs this Job after each load).
ldz_files() { # <s3 glob> -> number of matching files (0 when none or not listable)
  printf '%s\n' "SELECT count(*) FROM FILES(\"path\" = \"$1\", \"list_files_only\" = \"true\", \"aws.s3.endpoint\" = \"http://silo.storage:9000\", \"aws.s3.enable_path_style_access\" = \"true\", \"aws.s3.region\" = \"us-east-1\", \"aws.s3.access_key\" = \"${LDZ_ACCESS_KEY}\", \"aws.s3.secret_key\" = \"${LDZ_SECRET_KEY}\");" \
    | sql 2>/dev/null | tail -1 | grep -E '^[0-9]+$' || echo 0
}
mql_files="$(ldz_files 's3://ldz/olist_marketing/marketing_qualified_leads/*/*.csv')"
deal_files="$(ldz_files 's3://ldz/olist_marketing/closed_deals/*/*.csv')"
if [ "$mql_files" -gt 0 ] && [ "$deal_files" -gt 0 ]; then
  sql <<SQL
-- raw_ldz: views over FILES() on s3://ldz (ldz-reader). FILES() does not name CSV columns from the header
-- on StarRocks 4.1.8 (they come back as \$1..\$n), so every column is aliased and lightly typed here.
CREATE OR REPLACE VIEW raw_ldz.olist_mql
  COMMENT "Olist marketing qualified leads (ldz/olist_marketing/marketing_qualified_leads, one folder per load_date)"
AS SELECT
  NULLIF(\$1, '')                                   AS mql_id,
  CAST(NULLIF(\$2, '') AS DATE)                     AS first_contact_date,
  NULLIF(\$3, '')                                   AS landing_page_id,
  NULLIF(\$4, '')                                   AS origin,
  CAST(NULLIF(\$5, '') AS DATE)                    AS load_date
FROM FILES(
  "path" = "s3://ldz/olist_marketing/marketing_qualified_leads/*/*.csv",
  "format" = "csv", "csv.column_separator" = ",", "csv.enclose" = '"', "csv.skip_header" = "1",
  "aws.s3.endpoint" = "http://silo.storage:9000", "aws.s3.enable_path_style_access" = "true", "aws.s3.region" = "us-east-1",
  "aws.s3.access_key" = "${LDZ_ACCESS_KEY}", "aws.s3.secret_key" = "${LDZ_SECRET_KEY}");
CREATE OR REPLACE VIEW raw_ldz.olist_closed_deals
  COMMENT "Olist closed deals (ldz/olist_marketing/closed_deals, one folder per load_date)"
AS SELECT
  NULLIF(\$1, '')                                   AS mql_id,
  NULLIF(\$2, '')                                   AS seller_id,
  NULLIF(\$3, '')                                   AS sdr_id,
  NULLIF(\$4, '')                                   AS sr_id,
  CAST(NULLIF(\$5, '') AS DATETIME)                 AS won_date,
  NULLIF(\$6, '')                                   AS business_segment,
  NULLIF(\$7, '')                                   AS lead_type,
  NULLIF(\$8, '')                                   AS lead_behaviour_profile,
  CASE \$9  WHEN 'True' THEN TRUE WHEN 'False' THEN FALSE END AS has_company,
  CASE \$10 WHEN 'True' THEN TRUE WHEN 'False' THEN FALSE END AS has_gtin,
  NULLIF(\$11, '')                                  AS average_stock,
  NULLIF(\$12, '')                                  AS business_type,
  CAST(NULLIF(\$13, '') AS DOUBLE)                  AS declared_product_catalog_size,
  CAST(NULLIF(\$14, '') AS DOUBLE)                  AS declared_monthly_revenue,
  CAST(NULLIF(\$15, '') AS DATE)                   AS load_date
FROM FILES(
  "path" = "s3://ldz/olist_marketing/closed_deals/*/*.csv",
  "format" = "csv", "csv.column_separator" = ",", "csv.enclose" = '"', "csv.skip_header" = "1",
  "aws.s3.endpoint" = "http://silo.storage:9000", "aws.s3.enable_path_style_access" = "true", "aws.s3.region" = "us-east-1",
  "aws.s3.access_key" = "${LDZ_ACCESS_KEY}", "aws.s3.secret_key" = "${LDZ_SECRET_KEY}");
SQL
  log "raw_ldz views: OK (${mql_files} MQL file(s), ${deal_files} closed-deal file(s))"
else
  log "WARN raw_ldz views skipped: no landed files yet (MQL=${mql_files}, deals=${deal_files}); run make seed-samples"
fi

sql -e 'SHOW CATALOGS' | awk '{print "  catalog: " $1}'
log "done"
