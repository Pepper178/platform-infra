#!/usr/bin/env bash
# Create the root CA in bootstrap/ca/ (gitignored): root-ca.crt + root-ca.key, RSA 4096, 10 years. Its name: CA_NAME,
# default "<TITLE of platform.env> Root CA".
# Idempotent: an existing CA is never overwritten (re-creating it would break every trust import).
# The key is uploaded to Vault (platform/pki/root-ca) by `make vault-init` in task 03.
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ca"
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/platform-env.sh"
CRT="$DIR/root-ca.crt"
KEY="$DIR/root-ca.key"

mkdir -p "$DIR"
chmod 700 "$DIR"

if [[ -f "$CRT" && -f "$KEY" ]]; then
  echo "CA already exists in $DIR (not overwritten)."
else
  [[ -f "$CRT" || -f "$KEY" ]] && { echo "ERROR: only one of $CRT / $KEY exists; fix by hand." >&2; exit 1; }
  umask 077
  openssl genrsa -out "$KEY" 4096 2>/dev/null
  openssl req -x509 -new -key "$KEY" -sha256 -days 3650 -out "$CRT" \
    -subj "/CN=${CA_NAME:-$TITLE Root CA}" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -addext "subjectKeyIdentifier=hash"
  chmod 600 "$KEY"; chmod 644 "$CRT"
  echo "Created $CRT"
fi

openssl x509 -in "$CRT" -noout -subject -enddate -fingerprint -sha256

cat <<EOF

Import $CRT on every machine that opens https://$HOST

  macOS:    sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain root-ca.crt
  Windows:  certutil -addstore -f Root root-ca.crt   (admin prompt; or certmgr.msc ->
            Trusted Root Certification Authorities -> Certificates -> All Tasks -> Import)
  Linux:    sudo cp root-ca.crt /usr/local/share/ca-certificates/platform-root-ca.crt
            sudo update-ca-certificates
  Firefox:  Settings -> Privacy & Security -> Certificates -> View Certificates -> Authorities ->
            Import -> tick "Trust this CA to identify websites"
            (or set security.enterprise_roots.enabled=true to use the OS store)

Keep a copy of bootstrap/ca/ in your password manager. The key never goes into Git.
EOF
