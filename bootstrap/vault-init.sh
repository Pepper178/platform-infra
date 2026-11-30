#!/usr/bin/env bash
# make vault-init: initialise + unseal Vault and write every platform secret. Idempotent.
#  - Never overwrites an existing secret. Rotate or set one: scripts/vault-secret.sh (README "Secrets (Vault)").
#  - Never prints secret values. Values reach Vault over `kubectl exec` stdin, never argv.
#  - Unseal key + root token go to bootstrap/.vault-keys.json (gitignored). Back it up.
# Interactive prompts (skipped with a warning when stdin is not a terminal):
#  - GHCR read token (classic PAT, scope read:packages only) -> platform/github/ghcr-pull
# Generated automatically:
#  - git-sync deploy key for platform-dags (read-only, added via gh) -> platform/airflow/git-sync
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KEYS="$HERE/.vault-keys.json"
CA_CRT="$HERE/ca/pepper-root-ca.crt"
CA_KEY="$HERE/ca/pepper-root-ca.key"
GH_OWNER="${GH_OWNER:-Pepper178}"
DAGS_REPO="$GH_OWNER/platform-dags"
GIT_SYNC_KEY_TITLE="airflow-git-sync-dev (read-only)"
VNS=vault
VPOD=vault-0

log() { echo "vault-init: $*"; }
die() { echo "vault-init: ERROR: $*" >&2; exit 1; }
for t in kubectl jq python3 openssl ssh-keygen; do command -v "$t" >/dev/null || die "$t not found"; done

# ---------------------------------------------------------------- helpers
vexec() { kubectl exec -i -n "$VNS" "$VPOD" -- "$@"; }
# vsh: run a shell script (from stdin) inside the Vault pod, authenticated with the root token.
vsh() { { printf 'set -e\nexport VAULT_TOKEN=%s\n' "$ROOT_TOKEN"; cat; } | vexec sh -s; }
vstatus() { vexec vault status -format=json 2>/dev/null || true; }

kv_exists() { printf 'vault kv metadata get -mount=platform %s >/dev/null 2>&1\n' "$1" | vsh 2>/dev/null; }

# kv_put_new <path> <json-on-stdin>: write only if the path does not exist yet.
kv_put_new() {
  local path="$1" json
  json="$(cat)"
  [[ -n "$json" ]] || die "no data for platform/$path"
  if kv_exists "$path"; then log "keep    platform/$path"; return; fi
  printf "vault kv put -mount=platform %s - >/dev/null <<'__JSON__'\n%s\n__JSON__\n" "$path" "$json" | vsh
  log "created platform/$path"
}

# JSON from env vars named on the command line: j key1=ENV1 key2=ENV2 ...
j() { python3 -c 'import json,os,sys; print(json.dumps({k: os.environ[v] for k,v in (a.split("=",1) for a in sys.argv[1:])}))' "$@"; }

# slurp VAR FILE: VAR = file content with its trailing newline kept. Never wrap it in "$(...)":
# command substitution strips trailing newlines, and OpenSSH keys need theirs.
slurp()  { local v; v="$(cat "$2"; printf x)"; printf -v "$1" '%s' "${v%x}"; }
pw()     { openssl rand -base64 64 | tr -dc 'A-Za-z0-9' | head -c "${1:-32}"; }
fernet() { openssl rand -base64 32 | tr '+/' '-_'; }

# ---------------------------------------------------------------- 1. init + unseal
log "waiting for pod $VNS/$VPOD"
kubectl -n "$VNS" wait --for=jsonpath='{.status.phase}'=Running "pod/$VPOD" --timeout=300s >/dev/null

if [[ "$(vstatus | jq -r .initialized)" != "true" ]]; then
  [[ -f "$KEYS" ]] && die "Vault is not initialised but $KEYS exists. Refusing to overwrite; move it away first."
  log "initialising (1 key share, threshold 1)"
  ( umask 077; vexec vault operator init -key-shares=1 -key-threshold=1 -format=json > "$KEYS" )
  log "wrote $KEYS  <-- back this up in your password manager"
fi
[[ -f "$KEYS" ]] || die "Vault is initialised but $KEYS is missing."
chmod 600 "$KEYS"
ROOT_TOKEN="$(jq -r .root_token "$KEYS")"

"$HERE/vault-unseal.sh"

# ---------------------------------------------------------------- 2. engines + auth
printf '%s\n' \
  'vault secrets list -format=json | grep -q "\"platform/\"" || vault secrets enable -path=platform -version=2 kv' \
  'vault auth list -format=json | grep -q "\"kubernetes/\"" || vault auth enable kubernetes' \
  'vault write auth/kubernetes/config kubernetes_host=https://kubernetes.default.svc >/dev/null' | vsh
log "kv-v2 at platform/, kubernetes auth configured"

# ---------------------------------------------------------------- 3. generated secrets
for db in airflow polaris ranger keycloak raw_reader lldap metabase; do
  U="$db" P="$(pw)" j username=U password=P | kv_put_new "db/$db"
done

U=silo-root P="$(pw 40)" j username=U password=P | kv_put_new silo/root
for u in polaris starrocks ldz-reader ldz-writer airflow pg-backup vault-backup; do
  A="$u" S="$(pw 40)" j access_key=A secret_key=S | kv_put_new "silo/$u"
done

I=root S="$(pw 40)" j client_id=I client_secret=S | kv_put_new polaris/root

P="$(pw)" j password=P | kv_put_new starrocks/root
U=dbt P="$(pw)" j username=U password=P | kv_put_new starrocks/dbt
U=metabase P="$(pw)" j username=U password=P | kv_put_new starrocks/metabase   # Metabase -> StarRocks (read cube, rpt)

F="$(fernet)" A="$(pw 48)" J="$(pw 48)" j fernet_key=F api_secret_key=A jwt_secret=J | kv_put_new airflow/core

A="$(pw 24)1a" U="$(pw 24)1a" T="$(pw 24)1a" K="$(pw 24)1a" \
  j admin_password=A rangerusersync_password=U rangertagsync_password=T keyadmin_password=K | kv_put_new ranger/admin
U=starrocks-plugin P="$(pw 24)1a" j username=U password=P | kv_put_new ranger/plugins

U=admin P="$(pw)" j username=U password=P | kv_put_new keycloak/admin
for c in argocd airflow polaris ranger silo vault; do
  I="$c" S="$(pw 40)" j client_id=I client_secret=S | kv_put_new "keycloak/clients/$c"
done
I=ranger-usersync S="$(pw 40)" j client_id=I client_secret=S | kv_put_new keycloak/usersync

# LDAP directory (lldap): its admin (break-glass, read by lldap at its first start), the JWT secret and key seed
# of its web UI/API, and one bind account per consumer (ldap-init creates them in lldap with these passwords).
U=admin P="$(pw)" J="$(pw 48)" K="$(pw 48)" j username=U password=P jwt_secret=J key_seed=K | kv_put_new ldap/admin
for c in keycloak starrocks metabase; do
  U="svc-$c" P="$(pw)" j username=U password=P | kv_put_new "ldap/svc-$c"
done

# Metabase: break-glass local admin (created by metabase-init at the first start) and the key that encrypts the
# database connection details Metabase stores.
E=metabase-admin@platform.invalid P="$(pw)" j email=E password=P | kv_put_new metabase/admin
K="$(pw 48)" j encryption_key=K | kv_put_new metabase/core

# ---------------------------------------------------------------- 4. root CA
if kv_exists pki/root-ca; then log "keep    platform/pki/root-ca"; else
  [[ -f "$CA_CRT" && -f "$CA_KEY" ]] || die "CA files missing in $HERE/ca (run make ca)"
  slurp C "$CA_CRT"; slurp K "$CA_KEY"
  C="$C" K="$K" j tls.crt=C tls.key=K ca.crt=C | kv_put_new pki/root-ca
fi

# ---------------------------------------------------------------- 5. git-sync deploy key (platform-dags)
if kv_exists airflow/git-sync; then log "keep    platform/airflow/git-sync"; else
  command -v gh >/dev/null || die "gh not found (needed to register the platform-dags deploy key)"
  tmp="$(mktemp -d)"; trap 'rm -rf -- "$tmp"' EXIT
  ssh-keygen -q -t ed25519 -N '' -C "airflow-git-sync@data-dev" -f "$tmp/key"
  for id in $(gh repo deploy-key list -R "$DAGS_REPO" --json id,title -q ".[] | select(.title==\"$GIT_SYNC_KEY_TITLE\") | .id"); do
    gh repo deploy-key delete "$id" -R "$DAGS_REPO"
  done
  gh repo deploy-key add "$tmp/key.pub" -R "$DAGS_REPO" --title "$GIT_SYNC_KEY_TITLE" >/dev/null
  KH="$(gh api meta -q '.ssh_keys[]' | sed 's/^/github.com /')"
  slurp K "$tmp/key"
  KH="$KH" K="$K" j gitSshKey=K known_hosts=KH | kv_put_new airflow/git-sync
fi

# ---------------------------------------------------------------- 6. GHCR pull token (prompt)
if kv_exists github/ghcr-pull; then log "keep    platform/github/ghcr-pull"
elif [[ -t 0 ]]; then
  echo
  echo "GHCR pull token: a classic GitHub PAT with ONLY the read:packages scope"
  echo "  (github.com -> Settings -> Developer settings -> Personal access tokens -> Tokens (classic))"
  read -r -p "  GitHub username [$GH_OWNER]: " GHU; GHU="${GHU:-$GH_OWNER}"
  read -r -s -p "  token (input hidden): " GHT; echo
  [[ -n "$GHT" ]] || die "empty token"
  U="$GHU" T="$GHT" j username=U token=T | kv_put_new github/ghcr-pull
  unset GHT
else
  log "WARN    platform/github/ghcr-pull missing; not a terminal, so not prompting. Re-run 'make vault-init' in a terminal."
fi

# ---------------------------------------------------------------- 7. policies + kubernetes roles
# Each namespace reads platform/<ns>/* plus the shared paths below, plus the GHCR pull secret.
declare -A SHARED=(
  [platform-db]="db/* silo/pg-backup"  # silo/pg-backup: pg-dump-nightly writes to s3://backups
  [airflow]="db/airflow starrocks/dbt silo/airflow keycloak/clients/airflow"
  [polaris]="db/polaris silo/polaris keycloak/clients/polaris"
  [starrocks]="polaris/starrocks silo/starrocks silo/ldz-reader db/raw_reader ranger/plugins ldap/svc-starrocks"
  [ranger]="db/ranger keycloak/clients/ranger keycloak/usersync"
  [keycloak]="db/keycloak ldap/svc-keycloak"
  [storage]="silo/* keycloak/clients/silo"
  [vault]="silo/vault-backup"          # vault-snapshot-nightly uploads to s3://backups/vault
  [argocd]="keycloak/clients/argocd"
  [cert-manager]="pki/root-ca"
  [ldap]="db/lldap"                     # plus ldap/* (own area): admin and the bind accounts it creates
  [metabase]="db/metabase starrocks/metabase ldap/svc-metabase"
)
for ns in "${!SHARED[@]}"; do
  {
    printf 'path "platform/data/%s/*" { capabilities = ["read"] }\n' "$ns"
    printf 'path "platform/data/github/ghcr-pull" { capabilities = ["read"] }\n'
    for p in ${SHARED[$ns]}; do printf 'path "platform/data/%s" { capabilities = ["read"] }\n' "$p"; done
  } > "/dev/shm/vault-policy-$ns.hcl"
  { printf "vault policy write %s - >/dev/null <<'__HCL__'\n" "$ns"; cat "/dev/shm/vault-policy-$ns.hcl"; printf '__HCL__\n'
    printf 'vault write auth/kubernetes/role/%s bound_service_account_names=vault-auth bound_service_account_namespaces=%s policies=%s audience=vault ttl=1h >/dev/null\n' "$ns" "$ns" "$ns"
  } | vsh
  rm -f "/dev/shm/vault-policy-$ns.hcl"
  log "policy+role $ns"
done

# Write-back role: polaris-bootstrap (PostSync Job) stores generated principal credentials.
{ printf "vault policy write polaris-bootstrap - >/dev/null <<'__HCL__'\n"
  printf 'path "platform/data/polaris/starrocks" { capabilities = ["create", "read", "update"] }\n'
  printf 'path "platform/data/polaris/reader" { capabilities = ["create", "read", "update"] }\n'
  printf '__HCL__\n'
  printf 'vault write auth/kubernetes/role/polaris-bootstrap bound_service_account_names=polaris-bootstrap bound_service_account_namespaces=polaris policies=polaris-bootstrap audience=vault ttl=10m >/dev/null\n'
} | vsh
log "policy+role polaris-bootstrap (write-back)"

# Snapshot role: vault-snapshot-nightly (namespace vault) may take raft snapshots and nothing else.
{ printf "vault policy write vault-snapshot - >/dev/null <<'__HCL__'\n"
  printf 'path "sys/storage/raft/snapshot" { capabilities = ["read"] }\n'
  printf '__HCL__\n'
  printf 'vault write auth/kubernetes/role/vault-snapshot bound_service_account_names=vault-snapshot bound_service_account_namespaces=vault policies=vault-snapshot audience=vault ttl=15m >/dev/null\n'
} | vsh
log "policy+role vault-snapshot"

log "done."
