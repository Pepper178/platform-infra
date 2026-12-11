#!/usr/bin/env bash
# vault-secret.sh: change one field of a platform secret in Vault, safely, and push it to Kubernetes.
#
#   scripts/vault-secret.sh rotate <path> <field> [--length N]   new value by the catalog rule (else 32 chars A-Za-z0-9)
#   scripts/vault-secret.sh set    <path> <field>                value typed at a hidden prompt (or piped on stdin)
#   scripts/vault-secret.sh refs   <path>                        who uses it (ExternalSecrets, Secrets, workloads)
#   scripts/vault-secret.sh fields <path>                        field names only (no values)
#   scripts/vault-secret.sh get    <path> [<field>]              show values: all fields, or one field's raw value
#
#   <path> is relative to the KV mount "platform", e.g. db/airflow, keycloak/clients/argocd, foo/api.
#
# rotate follows the field's rule in bootstrap/secrets.yaml (length, suffix, Fernet key); --length overrides the
# length. A new secret is added to that catalog, not here (README "Add a secret").
# What it does: writes the field (other fields of the path are kept; a new path is created by `set`), force-syncs
# every ExternalSecret that reads the path, waits until they are synced, then prints which workloads use the
# resulting Secrets and what else applies the change (see platform-infra README, "Rotate a secret").
# Values never appear in argv, logs or output: they reach Vault on stdin. The root token comes from
# bootstrap/.vault-keys.json.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
KEYS="${VAULT_KEYS:-$HERE/../bootstrap/.vault-keys.json}"
export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
VNS=vault VPOD=vault-0 MOUNT=platform
die() { echo "vault-secret: ERROR: $*" >&2; exit 1; }
log() { echo "vault-secret: $*"; }
for t in kubectl jq python3; do command -v "$t" >/dev/null || die "$t not found"; done

usage() { sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
[[ $# -ge 2 ]] || usage
CMD="$1" SPATH="${2#platform/}" FIELD="${3:-}" LEN=""
CATALOG="$HERE/../bootstrap/secret_catalog.py"
shift 2; [[ $# -gt 0 ]] && shift
while [[ $# -gt 0 ]]; do case "$1" in --length) LEN="$2"; shift 2 ;; *) usage ;; esac; done
[[ -z "$LEN" || "$LEN" =~ ^[0-9]+$ ]] || die "--length must be a number"
[[ "$SPATH" =~ ^[a-z0-9_-]+(/[a-z0-9_.-]+)+$ ]] || die "path must look like area/name (got '$SPATH')"
[[ -z "$FIELD" || "$FIELD" =~ ^[A-Za-z0-9_.-]+$ ]] || die "field must be a plain name (got '$FIELD')"

# ---------------------------------------------------------------- Vault access (root token on stdin)
vsh() { # run a shell script (stdin) in the Vault pod, logged in as root
  [[ -f "$KEYS" ]] || die "$KEYS not found (Vault root token)"
  { printf 'set -e\nexport VAULT_TOKEN=%s\n' "$(jq -r .root_token "$KEYS")"; cat; } | kubectl exec -i -n "$VNS" "$VPOD" -- sh -s
}
path_exists()  { printf 'vault kv metadata get -mount=%s %s >/dev/null 2>&1\n' "$MOUNT" "$SPATH" | vsh 2>/dev/null; }
read_json() { printf 'vault kv get -mount=%s -format=json %s\n' "$MOUNT" "$SPATH" | vsh | jq -c '.data.data'; }
field_exists() { printf 'vault kv get -mount=%s -field=%s %s >/dev/null 2>&1\n' "$MOUNT" "$FIELD" "$SPATH" | vsh 2>/dev/null; }
write_field() { # value on stdin; patch an existing path (keeps other fields), put a new one
  local json verb=patch
  json="$(python3 -c 'import json,sys; print(json.dumps({sys.argv[1]: sys.stdin.read()}))' "$FIELD")"
  path_exists || verb=put
  printf "vault kv %s -mount=%s %s - >/dev/null <<'__JSON__'\n%s\n__JSON__\n" "$verb" "$MOUNT" "$SPATH" "$json" | vsh
  echo "$verb"
}

# ---------------------------------------------------------------- who uses the path
ext_secrets() { # "<ns>/<externalsecret>/<target secret>" for every ExternalSecret reading the path
  kubectl get externalsecret -A -o json | jq -r --arg p "$SPATH" '.items[]
    | select(([.spec.data[]?.remoteRef.key] + [.spec.dataFrom[]?.extract.key]) | index($p))
    | "\(.metadata.namespace)/\(.metadata.name)/\(.spec.target.name // .metadata.name)"'
}
workloads() { # "<kind>/<name>" in <ns> whose pods use Secret <name>
  local ns="$1" sec="$2"
  kubectl -n "$ns" get deploy,statefulset,cronjob -o json | jq -r --arg s "$sec" '.items[]
    | . as $w | ($w.spec.template.spec // $w.spec.jobTemplate.spec.template.spec) as $p
    | select(([$p.containers[]?, $p.initContainers[]?] | map((.env // [])[]?.valueFrom.secretKeyRef.name, (.envFrom // [])[]?.secretRef.name))
             + [$p.volumes[]?.secret.secretName] + [$p.imagePullSecrets[]?.name] | index($s))
    | "\($w.kind | ascii_downcase)/\($w.metadata.name)"'
}
show_refs() {
  local found=0 ns es sec
  while IFS=/ read -r ns es sec; do
    found=1
    echo "  ExternalSecret $ns/$es -> Secret $sec"
    workloads "$ns" "$sec" | sed "s|^|      used by $ns |"
  done < <(ext_secrets)
  [[ $found == 1 ]] || echo "  (no ExternalSecret reads platform/$SPATH)"
}
# What applies a change besides a restart (keep in sync with README "Secrets (Vault)" → "Rotate a secret").
advice() {
  case "$SPATH" in
    db/raw_reader)        echo "CNPG updates the Postgres role; re-sync manifests-starrocks (starrocks-init recreates catalog raw_olist)." ;;
    db/*)                 echo "CNPG updates the Postgres role by itself; restart the workloads listed above." ;;
    starrocks/dbt)        echo "Re-sync manifests-starrocks (starrocks-init sets the password); Airflow task pods read it at start." ;;
    polaris/starrocks|silo/starrocks|silo/ldz-reader)
                          echo "Change the source system first (Polaris principal / Silo user), then re-sync manifests-starrocks (catalogs are recreated)." ;;
    silo/*)               echo "Re-sync app silo (user provisioning), then restart/re-sync the consumers." ;;
    keycloak/clients/*|keycloak/usersync)
                          echo "Re-sync manifests-keycloak (keycloak-config-cli writes the client secret into Keycloak), then restart the consumers." ;;
    ranger/plugins)       echo "Re-sync app ranger (ranger-init sets the plugin password), then restart starrocks-fe-0." ;;
    ldap/admin)           echo "lldap re-applies its admin password at every start: kubectl -n ldap rollout restart deploy/lldap, then re-sync the lldap app (ldap-init logs in with it)." ;;
    ldap/svc-keycloak)    echo "Re-sync the lldap app (ldap-init sets it in lldap), then re-sync manifests-keycloak (user federation bind password)." ;;
    ldap/svc-starrocks)   echo "Re-sync the lldap app (ldap-init sets it in lldap), then re-sync manifests-starrocks (security integration ldap is recreated)." ;;
    ldap/svc-metabase)    echo "Re-sync the lldap app (ldap-init sets it in lldap), then: kubectl -n metabase rollout restart deploy/metabase" ;;
    starrocks/metabase)   echo "Re-sync manifests-starrocks (sets the password), then re-sync the metabase app (metabase-init updates the connections)." ;;
    metabase/core)        echo "Metabase encrypts stored connection details with this key: rotate it with Metabase's rotate-encryption-key command (Metabase docs), never only here." ;;
    github/ghcr-pull)     echo "Node credentials too: make -C bootstrap registry RESTART_K3S=1" ;;
    *)                    echo "Restart the workloads listed above (most programs read secrets only at start)." ;;
  esac
  echo "Re-sync an app: kubectl -n argocd exec argocd-application-controller-0 -- argocd app sync argocd/<app> --core --async"
}
sync_all() {
  local ns es sec t0 n=0; t0="$(date +%s)"
  while IFS=/ read -r ns es sec; do
    kubectl -n "$ns" annotate externalsecret "$es" force-sync="$t0" --overwrite >/dev/null; n=$((n + 1))
  done < <(ext_secrets)
  [[ $n -gt 0 ]] || { log "no ExternalSecret reads platform/$SPATH yet (add one in manifests/secrets/)"; return; }
  for _ in $(seq 1 30); do # refreshTime >= t0 and Ready on all of them
    local pending=0
    while IFS=/ read -r ns es sec; do
      st="$(kubectl -n "$ns" get externalsecret "$es" -o json | jq -r --argjson t "$t0" \
        '((.status.refreshTime // "1970-01-01T00:00:00Z") | fromdateiso8601) >= $t and ([.status.conditions[]? | select(.type=="Ready")][0].status == "True")')"
      [[ "$st" == true ]] || pending=1
    done < <(ext_secrets)
    [[ $pending == 0 ]] && { log "synced $n ExternalSecret(s)"; return; }
    sleep 2
  done
  log "WARN: not every ExternalSecret synced within 60 s; check: kubectl get externalsecret -A"
}

BREAK_GLASS='^(keycloak/admin|ranger/admin|starrocks/root|silo/root|polaris/root|metabase/admin|metabase/core)$'
case "$CMD" in
  fields)
    path_exists || die "platform/$SPATH does not exist"
    read_json | jq -r 'keys[]' ;;
  get)
    path_exists || die "platform/$SPATH does not exist"
    [[ "$SPATH" =~ $BREAK_GLASS ]] && echo "vault-secret: break-glass account: use it for administration only." >&2
    if [[ -n "$FIELD" ]]; then   # raw value, no newline added when piped (e.g. | xclip -selection clipboard)
      read_json | jq -j --arg f "$FIELD" 'if has($f) then .[$f] else error("no field \($f)") end'
      [[ -t 1 ]] && echo
    else
      read_json | jq -r 'to_entries[] | "\(.key): \(.value)"'
    fi
    [[ -t 1 ]] && echo "vault-secret: shown on screen; clear it afterwards (clear / Ctrl-L) and don't paste it into chats or tickets." >&2
    true ;;
  refs)
    path_exists || die "platform/$SPATH does not exist"
    echo "platform/$SPATH:"; show_refs; echo; advice ;;
  rotate|set)
    [[ -n "$FIELD" ]] || usage
    if [[ "$SPATH" =~ $BREAK_GLASS && "${FORCE:-0}" != 1 ]]; then
      die "platform/$SPATH is set once at the service's first start: change the password IN THE SERVICE first, then run again with FORCE=1 to store the same value here."
    fi
    if [[ "$CMD" == rotate ]]; then
      path_exists && field_exists || die "platform/$SPATH has no field '$FIELD' (rotate changes existing fields; use set to add one)"
      v1="$(python3 "$CATALOG" generate "$SPATH" "$FIELD" $LEN)" || exit 1   # $LEN unquoted: empty = catalog length
      verb="$(printf '%s' "$v1" | write_field)"; unset v1
    else
      if [[ -t 0 ]]; then
        read -r -s -p "value for platform/$SPATH ($FIELD), input hidden: " v1; echo
        read -r -s -p "again: " v2; echo
        [[ -n "$v1" && "$v1" == "$v2" ]] || die "empty or not matching"
        verb="$(printf '%s' "$v1" | write_field)"; unset v1 v2
      else
        verb="$(tr -d '\n' | write_field)"   # piped: one line, final newline dropped
      fi
    fi
    log "platform/$SPATH field '$FIELD' written (vault kv $verb)"
    python3 "$CATALOG" listed "$SPATH" || log "NOTE: platform/$SPATH is not in bootstrap/secrets.yaml: add it there (README \"Add a secret\") so a new installation has it."
    sync_all
    echo; echo "Uses:"; show_refs; echo; echo "Next:"; advice ;;
  *) usage ;;
esac
