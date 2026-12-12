#!/usr/bin/env bash
# ldap-user.sh: manage people and their groups in the LDAP directory (lldap, namespace ldap). Run on a machine
# with kubectl access to the cluster (e.g. the node), from the repo root.
#
#   scripts/ldap-user.sh list                                  people, their groups
#   scripts/ldap-user.sh groups                                groups and their members
#   scripts/ldap-user.sh add <user> <email> <first> <last> [<group> ...]
#   scripts/ldap-user.sh passwd <user>                         set a password, 8+ characters (hidden prompt, or stdin)
#   scripts/ldap-user.sh join <user> <group>  |  leave <user> <group>
#   scripts/ldap-user.sh remove <user>                         delete the person (asks; YES=1 skips the question)
#   scripts/ldap-user.sh sync                                  bring group changes to StarRocks now (ranger-usersync)
#
# Groups that grant something: platform-admins, data-engineers, analysts (README "Identity and access").
# Group changes apply at the person's next login; in StarRocks (Ranger) within 15 minutes, or now with `sync`.
# Passwords go over stdin only, never in argv or output. lldap's own accounts (admin, svc-*) and groups (lldap_*) are
# refused: they are managed by ldap-init.
# LDAP_NS=<namespace> points it at another lldap (default: ldap).
set -euo pipefail
export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
die() { echo "ldap-user: $*" >&2; exit 1; }
usage() { sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

# Runs inside the lldap pod (bash, curl, jq, lldap_set_password; admin password in its environment).
# $1 = command, $2.. = arguments; a password, when needed, is the first line of stdin.
REMOTE='
set -euo pipefail
URL=http://localhost:17170
TOKEN="$(jq -n "{username: \"admin\", password: env.LLDAP_LDAP_USER_PASS}" \
  | curl -fsS -H "Content-Type: application/json" --data @- "$URL/auth/simple/login" | jq -r .token)"
gql() { jq -n --arg q "$1" --argjson v "${2:-"{}"}" "{query: \$q, variables: \$v}" \
  | curl -fsS -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" --data @- "$URL/api/graphql" \
  | jq -e "if .errors then error(.errors[0].message) else .data end"; }
gid() { gql "{groups {id displayName}}" | jq -er --arg n "$1" ".groups[] | select(.displayName == \$n) | .id" \
  || { echo "ldap-user: no group $1" >&2; exit 1; }; }
has_user() { gql "{users {id}}" | jq -e --arg u "$1" ".users[] | select(.id == \$u)" >/dev/null; }
cmd="$1"; shift
case "$cmd" in
  list)
    gql "{users {id email displayName groups {displayName}}}" | jq -r ".users[]
      | select(any(.groups[]; .displayName | startswith(\"lldap_\")) | not)
      | [.id, .email, .displayName, ([.groups[].displayName] | join(\",\"))] | @tsv" ;;
  groups)
    gql "{groups {displayName users {id}}}" | jq -r ".groups[] | select(.displayName | startswith(\"lldap_\") | not)
      | [.displayName, ([.users[].id] | join(\",\"))] | @tsv" ;;
  add)
    user="$1" email="$2" first="$3" last="$4"; shift 4
    has_user "$user" && { echo "ldap-user: $user exists" >&2; exit 1; }
    gql "mutation(\$u: CreateUserInput!) {createUser(user: \$u) {id}}" "$(jq -n --arg i "$user" --arg e "$email" \
      --arg f "$first" --arg l "$last" "{u: {id: \$i, email: \$e, firstName: \$f, lastName: \$l, displayName: (\$f + \" \" + \$l)}}")" >/dev/null
    echo "created $user"
    for g in "$@"; do
      gql "mutation(\$u: String!, \$g: Int!) {addUserToGroup(userId: \$u, groupId: \$g) {ok}}" \
        "$(jq -n --arg u "$user" --argjson g "$(gid "$g")" "{u: \$u, g: \$g}")" >/dev/null; echo "$user joined $g"
    done ;;
  passwd)
    has_user "$1" || { echo "ldap-user: no user $1" >&2; exit 1; }
    IFS= read -r LLDAP_USER_PASSWORD; export LLDAP_USER_PASSWORD
    /app/lldap_set_password --base-url "$URL" --token "$TOKEN" --username "$1" >/dev/null && echo "password set for $1" ;;
  join|leave)
    has_user "$1" || { echo "ldap-user: no user $1" >&2; exit 1; }
    m=$([ "$cmd" = join ] && echo addUserToGroup || echo removeUserFromGroup)
    gql "mutation(\$u: String!, \$g: Int!) {$m(userId: \$u, groupId: \$g) {ok}}" \
      "$(jq -n --arg u "$1" --argjson g "$(gid "$2")" "{u: \$u, g: \$g}")" >/dev/null; echo "$1: $cmd $2" ;;
  remove)
    has_user "$1" || { echo "ldap-user: no user $1" >&2; exit 1; }
    gql "mutation(\$u: String!) {deleteUser(userId: \$u) {ok}}" "$(jq -n --arg u "$1" "{u: \$u}")" >/dev/null
    echo "deleted $1" ;;
esac
'
remote() { kubectl -n "${LDAP_NS:-ldap}" exec -i deploy/lldap -c lldap -- bash -c "$REMOTE" ldap-user "$@"; }

sync_now() { # one ranger-usersync run: LDAP people and groups -> Ranger (StarRocks rights, Ranger admins)
  kubectl -n ranger create job --from=cronjob/ranger-usersync "usersync-now-$(date +%s)" >/dev/null
  echo "ranger-usersync started (StarRocks sees group changes about a minute after it finishes)"
}

read_password() { # <user> -> PASSWORD (hidden prompt twice, or one line on stdin)
  if [[ -t 0 ]]; then
    read -rsp "New password for $1: " PASSWORD; echo; read -rsp "Again: " p2; echo
    [[ "$PASSWORD" == "$p2" ]] || die "passwords differ"; unset p2
  else
    IFS= read -r PASSWORD || [[ -n "${PASSWORD:-}" ]] || die "no password on stdin"   # a last line without newline is fine
  fi
  [[ ${#PASSWORD} -ge 8 ]] || die "at least 8 characters"
}

[[ $# -ge 1 ]] || usage
cmd="$1"; shift
reserved() { [[ "$1" == admin || "$1" == svc-* ]] && die "$1 is a system account (ldap-init, Vault ldap/*), not a person"; true; }
case "$cmd" in
  list|groups) [[ $# -eq 0 ]] || usage; remote "$cmd" ;;
  add)
    [[ $# -ge 4 ]] || usage; reserved "$1"
    [[ "$1" =~ ^[a-z][a-z0-9._-]*$ ]] || die "user names: lower case letters, digits, . _ - (also the SQL user name)"
    for g in "${@:5}"; do [[ "$g" == lldap_* ]] && die "$g is an lldap admin group, not a platform group"; done
    remote add "$@"
    echo "next: scripts/ldap-user.sh passwd $1   (then: scripts/ldap-user.sh sync)" ;;
  passwd)
    [[ $# -eq 1 ]] || usage; reserved "$1"
    read_password "$1"; printf '%s\n' "$PASSWORD" | remote passwd "$1"; unset PASSWORD ;;
  join|leave)
    [[ $# -eq 2 ]] || usage; reserved "$1"; [[ "$2" == lldap_* ]] && die "$2 is an lldap admin group"
    remote "$cmd" "$@" ;;
  remove)
    [[ $# -eq 1 ]] || usage; reserved "$1"
    if [[ "${YES:-}" != 1 ]]; then read -rp "Delete $1 from the directory? [y/N] " a; [[ "$a" == [yY]* ]] || die cancelled; fi
    remote remove "$1" ;;
  sync) [[ $# -eq 0 ]] || usage; sync_now ;;
  *) usage ;;
esac
