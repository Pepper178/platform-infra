#!/usr/bin/env bash
# starrocks-token.sh [--watch] [file]: log in to Keycloak in your browser (device flow, public client starrocks-cli)
# and write an access token for StarRocks SQL logins to [file] (default ~/.starrocks/token, mode 0600).
#
#   once     (default): one token, valid ~5 minutes. Connect within that time; an open session stays open.
#   --watch           : log in once, then keep the file fresh (a new token shortly before the old one expires) until
#                       you stop it (Ctrl-C) or your Keycloak session ends (idle/max limits of the realm, ~10 h max).
#                       Tokens stay short-lived; DBeaver/JDBC read the file at every new connection.
#                       Background: nohup scripts/starrocks-token.sh --watch >~/.starrocks/watch.log 2>&1 &
#
# Clients (TLS required; trust the platform root CA):
#   mysql 9.2+:  mysql -h <host> -P 9030 -u <you> --ssl-mode=VERIFY_IDENTITY --ssl-ca=<root-ca.crt> \
#                  --authentication-openid-connect-client-id-token-file=~/.starrocks/token
#   DBeaver / JDBC (Connector/J 9.1+): user=<you>, sslMode=VERIFY_IDENTITY, idTokenFile=<file>
#   Python (mysql-connector-python 9.x): connect(..., user=<you>, openid_token_file=<file>, ssl_ca=...)
#
# Env: PEPPER_CA=<root-ca.crt> (if the CA is not in the system trust store), KEYCLOAK_URL, KEYCLOAK_REALM.
set -euo pipefail
WATCH=0
[[ "${1:-}" == --watch ]] && { WATCH=1; shift; }
OUT="${1:-$HOME/.starrocks/token}"
KC="${KEYCLOAK_URL:-https://data-dev.pepper.io/auth}/realms/${KEYCLOAK_REALM:-pepper}/protocol/openid-connect"
CA=()
[[ -n "${PEPPER_CA:-}" ]] && CA=(--cacert "$PEPPER_CA")
command -v python3 >/dev/null || { echo "python3 is required" >&2; exit 1; }
json() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get(sys.argv[1], ""))' "$1"; }
say() { echo "$(date +%H:%M:%S) $*"; }

write_token() { # atomic: a client never reads a half-written file
  mkdir -p "$(dirname "$OUT")"
  ( umask 077; printf '%s' "$1" > "$OUT.tmp" ); mv -f "$OUT.tmp" "$OUT"
}

# ---- 1. browser login (device flow)
dev="$(curl -sf "${CA[@]}" -d client_id=starrocks-cli -d scope=openid "$KC/auth/device")"
echo "Open this URL and log in (code $(json user_code <<<"$dev")):"
echo "  $(json verification_uri_complete <<<"$dev")"
interval="$(json interval <<<"$dev")"; code="$(json device_code <<<"$dev")"; resp=""
for _ in $(seq 1 120); do
  sleep "${interval:-5}"
  resp="$(curl -s "${CA[@]}" -d grant_type=urn:ietf:params:oauth:grant-type:device_code -d client_id=starrocks-cli \
    --data-urlencode "device_code=$code" "$KC/token")"
  [[ -n "$(json access_token <<<"$resp")" ]] && break
  case "$(json error <<<"$resp")" in authorization_pending|slow_down) ;; *) echo "login failed: $resp" >&2; exit 1 ;; esac
done
[[ -n "$(json access_token <<<"$resp")" ]] || { echo "timed out waiting for the browser login" >&2; exit 1; }
write_token "$(json access_token <<<"$resp")"
say "token written to $OUT (valid $(json expires_in <<<"$resp") s)"
[[ "$WATCH" == 1 ]] || exit 0

# ---- 2. --watch: refresh shortly before expiry, until stopped or the Keycloak session ends
refresh="$(json refresh_token <<<"$resp")"
[[ -n "$refresh" ]] || { echo "no refresh token from Keycloak; --watch not possible" >&2; exit 1; }
trap 'say "stopped; the last token in $OUT expires on its own"; exit 0' INT TERM
say "watching: the token is renewed before it expires. Stop with Ctrl-C."
while :; do
  exp="$(json expires_in <<<"$resp")"
  wait_s=$(( ${STARROCKS_TOKEN_REFRESH_EVERY:-$(( ${exp:-300} - 60 ))} ))
  (( wait_s < 15 )) && wait_s=15
  sleep "$wait_s" & wait $!
  resp="$(curl -s "${CA[@]}" -d grant_type=refresh_token -d client_id=starrocks-cli \
    --data-urlencode "refresh_token=$refresh" "$KC/token" || true)"
  tok="$(json access_token <<<"$resp" 2>/dev/null || true)"
  if [[ -z "$tok" ]]; then
    err="$(json error_description <<<"$resp" 2>/dev/null || true)"
    say "Keycloak session ended (${err:-no answer}); run the script again to log in." >&2
    exit 1
  fi
  write_token "$tok"
  refresh="$(json refresh_token <<<"$resp")"
  say "token renewed (valid $(json expires_in <<<"$resp") s)"
done
