# Service -> namespace map (source of truth: CLAUDE.md stack table). Sourced by scripts and the Makefile.
svc_namespace() {
  case "$1" in
    argo-cd) echo argocd ;;
    traefik) echo ingress ;;
    cert-manager|trust-manager) echo cert-manager ;;
    vault) echo vault ;;
    external-secrets) echo external-secrets ;;
    cloudnative-pg) echo cnpg-system ;;
    cnpg-cluster) echo platform-db ;;
    keycloak) echo keycloak ;;
    silo) echo storage ;;
    polaris) echo polaris ;;
    starrocks) echo starrocks ;;
    airflow) echo airflow ;;
    ranger) echo ranger ;;
    lldap|ldap) echo ldap ;;
    metabase) echo metabase ;;
    *) echo "unknown service: $1" >&2; return 1 ;;
  esac
}
