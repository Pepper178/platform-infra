#!/usr/bin/env bash
# starrocks-token.sh [file]: log in to Keycloak (realm pepper) in your browser and write an access token for
# StarRocks SQL logins to [file] (default ~/.starrocks/token, mode 0600). The token is valid ~5 minutes: connect
# within that time (a running session stays open). Uses the public client starrocks-cli (OAuth2 device flow).
#
#   mysql 9.2+:  mysql -h data-dev.pepper.io -P 9030 -u <you> --ssl-mode=VERIFY_IDENTITY --ssl-ca=pepper-root-ca.crt \
#                  --authentication-openid-connect-client-id-token-file=~/.starrocks/token
#   DBeaver / JDBC (Connector/J 9.1+): user=<you>, sslMode=VERIFY_IDENTITY, idTokenFile=<file>
#   Python (mysql-connector-python 9.x): connect(..., user=<you>, openid_token_file=<file>, ssl_ca=...)
set -euo pipefail
OUT="${1:-$HOME/.starrocks/token}"
KC="${KEYCLOAK_URL:-https://data-dev.pepper.io/auth}/realms/pepper/protocol/openid-connect"
CA=()
[[ -n "${PEPPER_CA:-}" ]] && CA=(--cacert "$PEPPER_CA")
command -v python3 >/dev/null || { echo "python3 is required" >&2; exit 1; }
json() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get(sys.argv[1], ""))' "$1"; }

dev="$(curl -sf "${CA[@]}" -d client_id=starrocks-cli -d scope=openid "$KC/auth/device")"
echo "Open this URL and log in (code $(json user_code <<<"$dev")):"
echo "  $(json verification_uri_complete <<<"$dev")"
interval="$(json interval <<<"$dev")"; code="$(json device_code <<<"$dev")"
for _ in $(seq 1 120); do
  sleep "${interval:-5}"
  resp="$(curl -s "${CA[@]}" -d grant_type=urn:ietf:params:oauth:grant-type:device_code -d client_id=starrocks-cli \
    --data-urlencode "device_code=$code" "$KC/token")"
  tok="$(json access_token <<<"$resp")"
  if [[ -n "$tok" ]]; then
    mkdir -p "$(dirname "$OUT")"; ( umask 077; printf '%s' "$tok" > "$OUT" )
    echo "token written to $OUT"; exit 0
  fi
  case "$(json error <<<"$resp")" in authorization_pending|slow_down) ;; *) echo "login failed: $resp" >&2; exit 1 ;; esac
done
echo "timed out waiting for the browser login" >&2; exit 1
