#!/usr/bin/env bash
# make vault-init: initialise + unseal Vault, write every platform secret and the access policies. Idempotent.
#  - What to create and who may read it: bootstrap/secrets.yaml (the secret catalog). Add a secret there.
#  - Never overwrites an existing secret. Change one: scripts/vault-secret.sh change (README "Secrets (Vault)").
#  - Never prints secret values. Values reach Vault over `kubectl exec` stdin, never argv.
#  - Unseal key + root token go to bootstrap/.vault-keys.json (gitignored). Back it up.
# Interactive prompts (catalog fields with `prompt`, e.g. the GHCR read token) are skipped with a warning when stdin
# is not a terminal. Written here, not from the catalog: the root CA (bootstrap/ca/) and the platform-dags git-sync
# deploy key (created and registered with gh; only when DAGS_REPO_URL in platform.env is an SSH address).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KEYS="$HERE/.vault-keys.json"
CA_CRT="$HERE/ca/pepper-root-ca.crt"
CA_KEY="$HERE/ca/pepper-root-ca.key"
source "$HERE/../scripts/platform-env.sh"
DAGS_REPO="${DAGS_REPO_URL#*github.com[:/]}"; DAGS_REPO="${DAGS_REPO%.git}"
GH_OWNER="${GH_OWNER:-${DAGS_REPO%%/*}}"
GIT_SYNC_KEY_TITLE="airflow-git-sync-dev (read-only)"
CATALOG="$HERE/secret_catalog.py"
export GH_OWNER
VNS=vault
VPOD=vault-0

log() { echo "vault-init: $*"; }
die() { echo "vault-init: ERROR: $*" >&2; exit 1; }
for t in kubectl jq python3 ssh-keygen; do command -v "$t" >/dev/null || die "$t not found"; done

# ---------------------------------------------------------------- helpers
vexec() { kubectl exec -i -n "$VNS" "$VPOD" -- "$@"; }
# vsh: run a shell script (from stdin) inside the Vault pod, authenticated with the root token.
vsh() { { printf 'set -e\nexport VAULT_TOKEN=%s\n' "$ROOT_TOKEN"; cat; } | vexec sh -s; }
vstatus() { vexec vault status -format=json 2>/dev/null || true; }

kv_exists() { printf 'vault kv metadata get -mount=platform %s >/dev/null 2>&1\n' "$1" | vsh 2>/dev/null; }

# kv_put_new <path> <json-on-stdin>: write only if the path does not exist yet.
kv_put_new() { if kv_exists "$1"; then log "keep    platform/$1"; cat >/dev/null; else kv_put "$1"; fi; }
# kv_fields <path>: field names, comma separated (no values); fails when the path's latest version is deleted.
kv_fields() {
  local out
  out="$(printf 'vault read -format=json platform/subkeys/%s\n' "$1" | vsh 2>/dev/null)" || return 1
  jq -er '.data.subkeys // {} | keys | join(",")' <<<"$out"
}
# kv_put <path> [put|patch] <json-on-stdin>: put = new path, patch = add these fields (callers check what exists).
kv_put() {
  local path="$1" verb="${2:-put}" cas="" json
  [[ "$verb" == put ]] && cas="-cas=0"   # refused by Vault if the path exists after all
  json="$(cat)"
  [[ -n "$json" ]] || die "no data for platform/$path"
  printf "vault kv %s %s -mount=platform %s - >/dev/null <<'__JSON__'\n%s\n__JSON__\n" "$verb" "$cas" "$path" "$json" | vsh
  if [[ "$verb" == patch ]]; then log "added   platform/$path: $(jq -r 'keys | join(", ")' <<<"$json")"; else log "created platform/$path"; fi
}

# JSON from env vars named on the command line: j key1=ENV1 key2=ENV2 ...
j() { python3 -c 'import json,os,sys; print(json.dumps({k: os.environ[v] for k,v in (a.split("=",1) for a in sys.argv[1:])}))' "$@"; }

# slurp VAR FILE: VAR = file content with its trailing newline kept. Never wrap it in "$(...)":
# command substitution strips trailing newlines, and OpenSSH keys need theirs.
slurp()  { local v; v="$(cat "$2"; printf x)"; printf -v "$1" '%s' "${v%x}"; }

python3 "$CATALOG" check >/dev/null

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

# ---------------------------------------------------------------- 3. secrets from the catalog
# Every bootstrap/secrets.yaml path with fields: random values generated, `prompt` fields typed at the terminal.
# The list comes in on fd 3, so stdin stays the terminal for the prompts.
# A path that exists only gets the fields it misses; existing values are never changed (only field names are read).
while read -r path <&3; do
  have="" verb=put
  if kv_exists "$path"; then
    verb=patch
    have="$(kv_fields "$path")" || { log "keep    platform/$path (deleted in Vault: restore it)"; continue; }
  fi
  rc=0; json="$(python3 "$CATALOG" value "$path" "$have")" || rc=$?
  if [[ $rc == 3 ]]; then
    log "WARN    platform/$path needs typed values and this is not a terminal. Re-run 'make vault-init' in a terminal."
    continue
  fi
  [[ $rc == 0 ]] || exit "$rc"
  if [[ "$json" == "{}" ]]; then log "keep    platform/$path"; continue; fi
  printf '%s' "$json" | kv_put "$path" "$verb"; unset json
done 3< <(python3 "$CATALOG" to-create)

# ---------------------------------------------------------------- 4. root CA
if kv_exists pki/root-ca; then log "keep    platform/pki/root-ca"; else
  [[ -f "$CA_CRT" && -f "$CA_KEY" ]] || die "CA files missing in $HERE/ca (run make ca)"
  slurp C "$CA_CRT"; slurp K "$CA_KEY"
  C="$C" K="$K" j tls.crt=C tls.key=K ca.crt=C | kv_put_new pki/root-ca
fi

# ---------------------------------------------------------------- 5. git-sync deploy key (platform-dags)
if kv_exists airflow/git-sync; then log "keep    platform/airflow/git-sync"
elif [[ "$DAGS_REPO_URL" == https://* ]]; then
  printf '{"gitSshKey": "unused", "known_hosts": "unused"}' | kv_put_new airflow/git-sync   # public repo: no key needed
else
  command -v gh >/dev/null || die "gh not found (needed to register the platform-dags deploy key)"
  tmp="$(mktemp -d)"; trap 'rm -rf -- "$tmp"' EXIT
  ssh-keygen -q -t ed25519 -N '' -C "airflow-git-sync@$HOST" -f "$tmp/key"
  for id in $(gh repo deploy-key list -R "$DAGS_REPO" --json id,title -q ".[] | select(.title==\"$GIT_SYNC_KEY_TITLE\") | .id"); do
    gh repo deploy-key delete "$id" -R "$DAGS_REPO"
  done
  gh repo deploy-key add "$tmp/key.pub" -R "$DAGS_REPO" --title "$GIT_SYNC_KEY_TITLE" >/dev/null
  KH="$(gh api meta -q '.ssh_keys[]' | sed 's/^/github.com /')"
  slurp K "$tmp/key"
  KH="$KH" K="$K" j gitSshKey=K known_hosts=KH | kv_put_new airflow/git-sync
fi

# ---------------------------------------------------------------- 6. policies + kubernetes roles
# One policy + role per namespace, from the catalog `readers`: platform/<ns>/* plus every path listing <ns> (or "*").
declare -A POLICY=()
while read -r ns p; do POLICY[$ns]+="$p "; done < <(python3 "$CATALOG" policies)
for ns in "${!POLICY[@]}"; do
  {
    for p in ${POLICY[$ns]}; do printf 'path "platform/data/%s" { capabilities = ["read"] }\n' "$p"; done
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

# Job vault-sync (namespace vault) applies the catalog after every merge (manifests/vault/vault-sync-job.yaml). It may
# create paths, add fields and list field names (subkeys), but not read a value. It writes the per-namespace policies
# and roles; the exact paths denied below win over "+", so it cannot touch the special ones (or its own).
{ printf "vault policy write vault-sync - >/dev/null <<'__HCL__'\n"
  printf 'path "platform/data/*" { capabilities = ["create", "patch"] }\n'
  printf 'path "platform/subkeys/*" { capabilities = ["read"] }\n'
  printf 'path "sys/policies/acl/+" { capabilities = ["create", "read", "update"] }\n'
  printf 'path "auth/kubernetes/role/+" { capabilities = ["create", "read", "update"] }\n'
  for n in default default-ceiling vault-sync vault-snapshot vault-admin polaris-bootstrap; do
    printf 'path "sys/policies/acl/%s" { capabilities = ["deny"] }\npath "auth/kubernetes/role/%s" { capabilities = ["deny"] }\n' "$n" "$n"
  done
  printf '__HCL__\n'
  printf 'vault write auth/kubernetes/role/vault-sync bound_service_account_names=vault-sync bound_service_account_namespaces=vault policies=vault-sync audience=vault ttl=10m >/dev/null\n'
} | vsh
log "policy+role vault-sync"

# ---------------------------------------------------------------- 7. LDAP login for people (UI /vault, CLI)
# Only members of platform-admins can log in (userfilter); they get policy vault-admin: every secret under platform/, no
# policies, no auth settings. The root token stays break-glass. Vault stores its own copy of the bind password: re-run
# this after changing ldap/svc-vault. lldap does not have to be running yet.
if kv_exists ldap/svc-vault; then
  vsh <<'__SH__'
vault policy write vault-admin - >/dev/null <<'__HCL__'
path "platform/data/*" { capabilities = ["create", "read", "update", "patch", "delete"] }
path "platform/metadata/*" { capabilities = ["list", "read", "update", "delete"] }
path "platform/subkeys/*" { capabilities = ["read"] }
path "platform/delete/*" { capabilities = ["update"] }
path "platform/undelete/*" { capabilities = ["update"] }
path "platform/destroy/*" { capabilities = ["update"] }
__HCL__
vault auth list -format=json | grep -q '"ldap/"' || vault auth enable ldap >/dev/null
vault auth tune -listing-visibility=unauth ldap/ >/dev/null
vault kv get -mount=platform -field=password ldap/svc-vault | vault write auth/ldap/config bindpass=- \
  url=ldap://lldap.ldap:3890 binddn=uid=svc-vault,ou=people,dc=platform,dc=local \
  userdn=ou=people,dc=platform,dc=local userattr=uid \
  userfilter='(&({{.UserAttr}}={{.Username}})(memberOf=cn=platform-admins,ou=groups,dc=platform,dc=local))' \
  groupdn=ou=groups,dc=platform,dc=local groupattr=cn \
  groupfilter='(&(objectClass=groupOfUniqueNames)(member={{.UserDN}}))' \
  token_ttl=1h token_max_ttl=8h >/dev/null
vault write auth/ldap/groups/platform-admins policies=vault-admin >/dev/null
__SH__
  log "LDAP login for platform-admins (policy vault-admin)"
fi

log "done."
