#!/usr/bin/env bash
# ldap-init: makes lldap contain what directory.json lists. Creates missing groups and service accounts, puts each
# service account in its lldap group, sets its password from Vault (every run, so a rotation applies on the next
# sync), and deletes svc-* accounts that are no longer listed. Never touches groups' members or people. Passwords travel in env and stdin only.
set -euo pipefail
log() { echo "ldap-init: $*"; }

login() {
  jq -n '{username: "admin", password: env.LLDAP_ADMIN_PASSWORD}' \
    | curl -fsS -H 'Content-Type: application/json' --data @- "$LLDAP_URL/auth/simple/login" | jq -r .token
}
TOKEN=""
for i in $(seq 1 60); do   # lldap starting, NetworkPolicy start-up delay
  TOKEN="$(login 2>/dev/null || true)"; [[ -n "$TOKEN" && "$TOKEN" != null ]] && break
  log "waiting for lldap ($i/60)"; sleep 10
done
[[ -n "$TOKEN" && "$TOKEN" != null ]] || { log "lldap not reachable or admin password wrong"; exit 1; }

gql() { # <query> [<variables json>] -> .data, fails on GraphQL errors
  jq -n --arg q "$1" --argjson v "${2:-"{}"}" '{query: $q, variables: $v}' \
    | curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' --data @- "$LLDAP_URL/api/graphql" \
    | jq -e 'if .errors then error(.errors[0].message) else .data end'
}
group_id() { gql '{groups {id displayName}}' | jq -r --arg n "$1" '.groups[] | select(.displayName == $n) | .id'; }

# groups
for g in $(jq -r '.groups[]' "$DIRECTORY"); do
  if [[ -z "$(group_id "$g")" ]]; then
    gql 'mutation($n: String!) {createGroup(name: $n) {id}}' "$(jq -n --arg n "$g" '{n: $n}')" >/dev/null
    log "group $g: created"
  else
    log "group $g: present"
  fi
done

# service accounts
users="$(gql '{users {id groups {displayName}}}')"
for name in $(jq -r '.service_accounts | keys[]' "$DIRECTORY"); do
  lgroup="$(jq -r --arg n "$name" '.service_accounts[$n]' "$DIRECTORY")"
  var="$(tr 'a-z-' 'A-Z_' <<<"$name")_PASSWORD"
  [[ -n "${!var:-}" ]] || { log "$name: no $var in the environment (Vault ldap/$name)"; exit 1; }
  if ! jq -e --arg n "$name" '.users[] | select(.id == $n)' <<<"$users" >/dev/null; then
    gql 'mutation($u: CreateUserInput!) {createUser(user: $u) {id}}' \
      "$(jq -n --arg n "$name" '{u: {id: $n, email: ($n + "@ldap.invalid"), displayName: ($n + " (service account)")}}')" >/dev/null
    log "$name: created"
  fi
  if ! jq -e --arg n "$name" --arg g "$lgroup" '.users[] | select(.id == $n) | .groups[] | select(.displayName == $g)' <<<"$users" >/dev/null; then
    gql 'mutation($u: String!, $g: Int!) {addUserToGroup(userId: $u, groupId: $g) {ok}}' \
      "$(jq -n --arg u "$name" --argjson g "$(group_id "$lgroup")" '{u: $u, g: $g}')" >/dev/null
    log "$name: added to $lgroup"
  fi
  LLDAP_USER_PASSWORD="${!var}" /app/lldap_set_password --base-url "$LLDAP_URL" --token "$TOKEN" --username "$name" >/dev/null
  log "$name: password set from Vault ldap/$name ($lgroup)"
done

# svc-* accounts that are no longer listed
for name in $(jq -r '.users[].id | select(startswith("svc-"))' <<<"$users"); do
  jq -e --arg n "$name" '.service_accounts | has($n)' "$DIRECTORY" >/dev/null && continue
  gql 'mutation($u: String!) {deleteUser(userId: $u) {ok}}' "$(jq -n --arg u "$name" '{u: $u}')" >/dev/null
  log "$name: deleted (not in directory.serviceAccounts any more)"
done

people="$(gql '{users {id groups {displayName}}}' | jq '[.users[] | select(any(.groups[]; .displayName | startswith("lldap_")) | not)] | length')"
log "done; $people people in the directory (managed with scripts/ldap-user.sh, not here)"
