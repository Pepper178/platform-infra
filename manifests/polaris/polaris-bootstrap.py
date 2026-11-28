"""polaris-bootstrap: idempotent catalog/namespaces/roles/principals setup for realm POLARIS.

Runs as an ArgoCD PostSync Job. Python stdlib only. Never prints secrets.
- Catalog `warehouse` (INTERNAL, S3 on Silo, path-style, no STS) with namespaces stg/marts/cube/rpt.
- Catalog roles warehouse_rw / warehouse_ro, principal roles engine_rw / reader_ro / service_admin wiring.
- Principals starrocks (engine_rw) and reader (reader_ro). Their client id/secret are written to Vault
  (platform/polaris/<principal>) only when newly created, or rotated if Vault has lost them.
"""
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

BASE = os.environ["POLARIS_URL"].rstrip("/")          # http://polaris.polaris:8181
REALM = os.environ.get("POLARIS_REALM", "POLARIS")
VAULT = os.environ["VAULT_ADDR"].rstrip("/")
VAULT_ROLE = os.environ["VAULT_ROLE"]
CATALOG = "warehouse"
NAMESPACES = ["stg", "marts", "cube", "rpt"]

CATALOG_ROLES = {
    # VIEW_FULL_METADATA: engines (dbt via StarRocks) list views when they list a namespace.
    "warehouse_rw": ["TABLE_FULL_METADATA", "TABLE_READ_DATA", "TABLE_WRITE_DATA", "NAMESPACE_FULL_METADATA",
                     "VIEW_FULL_METADATA"],
    "warehouse_ro": ["TABLE_READ_DATA", "TABLE_READ_PROPERTIES", "TABLE_LIST",
                     "NAMESPACE_LIST", "NAMESPACE_READ_PROPERTIES", "CATALOG_READ_PROPERTIES", "VIEW_LIST"],
}
PRINCIPAL_ROLES = {"engine_rw": "warehouse_rw", "reader_ro": "warehouse_ro"}
PRINCIPALS = {"starrocks": "engine_rw", "reader": "reader_ro"}


def log(msg):
    print(f"polaris-bootstrap: {msg}", flush=True)


def call(method, url, body=None, token=None, form=None, headers=None, ok=(200, 201, 204)):
    h = {"Polaris-Realm": REALM, **(headers or {})}
    data = None
    if form is not None:
        data = urllib.parse.urlencode(form).encode()
        h["Content-Type"] = "application/x-www-form-urlencoded"
    elif body is not None:
        data = json.dumps(body).encode()
        h["Content-Type"] = "application/json"
    if token:
        h["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, data=data, method=method, headers=h)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            payload = json.loads(raw) if raw else None
        except ValueError:
            payload = raw.decode(errors="replace")[:300]
        if e.code in ok:
            return e.code, payload
        return e.code, payload


def must(status, payload, what, allowed=(200, 201, 204)):
    if status not in allowed:
        log(f"FAILED {what}: HTTP {status} {payload}")
        sys.exit(1)


# ------------------------------------------------------------------ wait for Polaris + root token
def root_token():
    form = {"grant_type": "client_credentials", "client_id": os.environ["ROOT_CLIENT_ID"],
            "client_secret": os.environ["ROOT_CLIENT_SECRET"], "scope": "PRINCIPAL_ROLE:ALL"}
    deadline = time.time() + 900
    while True:
        try:
            st, p = call("POST", f"{BASE}/api/catalog/v1/oauth/tokens", form=form)
            if st == 200 and p and p.get("access_token"):
                return p["access_token"]
            log(f"token endpoint not ready (HTTP {st}), retrying")
        except Exception as e:  # connection refused, DNS, NetworkPolicy start-up delay ...
            log(f"Polaris not reachable yet ({type(e).__name__}), retrying")
        if time.time() > deadline:
            log("gave up waiting for Polaris")
            sys.exit(1)
        time.sleep(10)


# ------------------------------------------------------------------ Vault (kubernetes auth, audience vault)
def vault_token():
    jwt = open("/var/run/secrets/vault/token").read().strip()
    req = urllib.request.Request(f"{VAULT}/v1/auth/kubernetes/login", method="POST",
                                 data=json.dumps({"role": VAULT_ROLE, "jwt": jwt}).encode(),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.loads(r.read())["auth"]["client_token"]


def vault_get(vt, path):
    req = urllib.request.Request(f"{VAULT}/v1/platform/data/{path}", headers={"X-Vault-Token": vt})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return json.loads(r.read())["data"]["data"]
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return None
        raise


def vault_put(vt, path, data):
    req = urllib.request.Request(f"{VAULT}/v1/platform/data/{path}", method="POST",
                                 data=json.dumps({"data": data}).encode(),
                                 headers={"X-Vault-Token": vt, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=30) as r:
        r.read()


# ------------------------------------------------------------------ main
def main():
    t = root_token()
    mgmt = f"{BASE}/api/management/v1"
    log("authenticated as root")

    # catalog
    st, _ = call("GET", f"{mgmt}/catalogs/{CATALOG}", token=t)
    if st == 404:
        body = {"catalog": {
            "name": CATALOG, "type": "INTERNAL",
            "properties": {"default-base-location": "s3://warehouse/"},
            "storageConfigInfo": {
                "storageType": "S3",
                "allowedLocations": ["s3://warehouse/"],
                "endpoint": "http://silo.storage:9000",
                "endpointInternal": "http://silo.storage:9000",
                "pathStyleAccess": True,
                "stsUnavailable": True,
                "region": "us-east-1",
            }}}
        must(*call("POST", f"{mgmt}/catalogs", body=body, token=t), "create catalog")
        log(f"created catalog {CATALOG}")
    else:
        must(st, None, "get catalog", (200,))
        log(f"keep catalog {CATALOG}")

    # namespaces
    for ns in NAMESPACES:
        st, _ = call("GET", f"{BASE}/api/catalog/v1/{CATALOG}/namespaces/{ns}", token=t)
        if st == 404:
            must(*call("POST", f"{BASE}/api/catalog/v1/{CATALOG}/namespaces", body={"namespace": [ns]}, token=t),
                 f"create namespace {ns}")
            log(f"created namespace {ns}")
        else:
            must(st, None, f"get namespace {ns}", (200,))
            log(f"keep namespace {ns}")

    # catalog roles + grants (PUT grant is idempotent)
    for role, privs in CATALOG_ROLES.items():
        st, p = call("POST", f"{mgmt}/catalogs/{CATALOG}/catalog-roles", body={"catalogRole": {"name": role}}, token=t)
        must(st, p, f"create catalog role {role}", (200, 201, 409))
        for priv in privs:
            must(*call("PUT", f"{mgmt}/catalogs/{CATALOG}/catalog-roles/{role}/grants",
                       body={"grant": {"type": "catalog", "privilege": priv}}, token=t), f"grant {priv} to {role}")
        log(f"catalog role {role}: {', '.join(privs)}")

    # principal roles -> catalog roles
    for prole, crole in PRINCIPAL_ROLES.items():
        st, p = call("POST", f"{mgmt}/principal-roles", body={"principalRole": {"name": prole}}, token=t)
        must(st, p, f"create principal role {prole}", (200, 201, 409))
        must(*call("PUT", f"{mgmt}/principal-roles/{prole}/catalog-roles/{CATALOG}",
                   body={"catalogRole": {"name": crole}}, token=t), f"assign {crole} to {prole}")
        log(f"principal role {prole} -> catalog role {crole}")
    # platform-admins (Keycloak) map to service_admin; give it full access to this catalog too.
    must(*call("PUT", f"{mgmt}/principal-roles/service_admin/catalog-roles/{CATALOG}",
               body={"catalogRole": {"name": "catalog_admin"}}, token=t), "assign catalog_admin to service_admin")

    # principals; credentials -> Vault only when newly created (or rotated when Vault lost them)
    vt = vault_token()
    for name, prole in PRINCIPALS.items():
        path = f"polaris/{name}"
        st, p = call("POST", f"{mgmt}/principals",
                     body={"principal": {"name": name}, "credentialRotationRequired": False}, token=t)
        creds = None
        if st in (200, 201):
            creds = p["credentials"]
            log(f"created principal {name}")
        elif st == 409:
            if vault_get(vt, path):
                log(f"keep principal {name} (credentials already in Vault)")
            else:
                st, p = call("POST", f"{mgmt}/principals/{name}/rotate", token=t)
                must(st, p, f"rotate credentials of {name}", (200, 201))
                creds = p["credentials"]
                log(f"principal {name} existed but Vault had no credentials: rotated")
        else:
            must(st, p, f"create principal {name}")
        if creds:
            vault_put(vt, path, {"client_id": creds["clientId"], "client_secret": creds["clientSecret"]})
            log(f"wrote platform/{path} to Vault")
        must(*call("PUT", f"{mgmt}/principals/{name}/principal-roles",
                   body={"principalRole": {"name": prole}}, token=t), f"assign {prole} to {name}")
        log(f"principal {name} -> principal role {prole}")

    log("done")


if __name__ == "__main__":
    main()
