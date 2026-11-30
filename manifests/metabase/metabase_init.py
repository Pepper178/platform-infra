"""metabase-init (PostSync Job): makes Metabase match Git. Idempotent; safe to re-run.

1. First start only: Metabase's setup with the break-glass admin from Vault (metabase/admin). People never use it.
2. Metabase groups for the platform's LDAP groups (GROUPS) and the LDAP group mapping: at every LDAP login
   Metabase puts the person into the mapped groups (platform-admins -> Administrators).
3. One Metabase database per StarRocks database people may query (DATABASES), all with the StarRocks account
   `metabase` (Vault starrocks/metabase; Ranger lets it read warehouse.cube and warehouse.rpt only). The password
   is re-applied on every run, so a rotation in Vault reaches Metabase at the next sync.

Prints no secrets.
"""

import json
import os
import time
import urllib.error
import urllib.request

URL = os.environ["MB_URL"].rstrip("/")
LDAP_GROUPS_DN = "ou=groups,dc=platform,dc=local"
# LDAP group -> Metabase group. "Administrators" is Metabase's built-in admin group.
GROUPS = {"platform-admins": "Administrators", "data-engineers": "Data engineers", "analysts": "Analysts"}
# Metabase database name -> StarRocks database (catalog.database). Add one here when a new serving layer appears
# (and extend the Ranger policy "cube + rpt columns: analysts", which also covers the account metabase).
DATABASES = {"Warehouse: rpt": "warehouse.rpt", "Warehouse: cube": "warehouse.cube"}


def log(*args):
    print("metabase-init:", *args, flush=True)


def call(method, path, body=None, session=None):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(URL + path, data=data, method=method, headers={"Content-Type": "application/json"})
    if session:
        req.add_header("X-Metabase-Session", session)
    try:
        with urllib.request.urlopen(req, timeout=120) as resp:
            raw = resp.read()
            return json.loads(raw) if raw else None
    except urllib.error.HTTPError as e:
        raise SystemExit(f"{method} {path} -> HTTP {e.code}: {e.read().decode(errors='replace')[:300]}") from None


def wait_healthy(tries=90):
    for i in range(tries):
        try:
            if call("GET", "/api/health").get("status") == "ok":
                return
        except (SystemExit, OSError) as e:  # starting, migrations running, NetworkPolicy start-up delay
            log(f"waiting for Metabase ({i + 1}/{tries}):", str(e)[:100])
        time.sleep(10)
    raise SystemExit("Metabase not healthy")


wait_healthy()
email, password = os.environ["MB_ADMIN_EMAIL"], os.environ["MB_ADMIN_PASSWORD"]

# 1. setup (first start)
props = call("GET", "/api/session/properties")
if not props.get("has-user-setup"):
    call("POST", "/api/setup", {
        "token": props["setup-token"],
        "user": {"email": email, "password": password, "first_name": "Break-glass", "last_name": "Admin",
                 "site_name": "Data platform"},
        "prefs": {"site_name": "Data platform", "site_locale": "en", "allow_tracking": False},
    })
    log("setup done (break-glass admin from Vault metabase/admin)")
else:
    log("setup: already done")
session = call("POST", "/api/session", {"username": email, "password": password})["id"]

# 2. groups and LDAP group mapping
existing = {g["name"]: g["id"] for g in call("GET", "/api/permissions/group", session=session)}
for name in GROUPS.values():
    if name not in existing:
        existing[name] = call("POST", "/api/permissions/group", {"name": name}, session=session)["id"]
        log(f"group {name}: created")
mapping = {f"cn={ldap},{LDAP_GROUPS_DN}": [existing[mb]] for ldap, mb in GROUPS.items()}
call("PUT", "/api/setting/ldap-group-mappings", {"value": mapping}, session=session)
log("LDAP group mapping:", ", ".join(f"{ldap} -> {mb}" for ldap, mb in GROUPS.items()))

# 3. StarRocks connections (retried: a connection test can fail while Metabase is still syncing another database)
def retry(fn, what, tries=5):
    for i in range(tries):
        try:
            return fn()
        except SystemExit as e:
            if i == tries - 1:
                raise
            log(f"{what}: {str(e)[:120]} (retry {i + 1}/{tries - 1} in 20 s)")
            time.sleep(20)


dbs = call("GET", "/api/database", session=session)
dbs = {d["name"]: d for d in (dbs.get("data", []) if isinstance(dbs, dict) else dbs)}
if "Sample Database" in dbs:  # Metabase's demo database (installations before MB_LOAD_SAMPLE_CONTENT=false)
    call("DELETE", f"/api/database/{dbs['Sample Database']['id']}", session=session)
    log("database Sample Database (Metabase demo): removed")
for name, dbname in DATABASES.items():
    details = {"host": os.environ["STARROCKS_HOST"], "port": 9030, "dbname": dbname,
               "user": os.environ["STARROCKS_USER"], "password": os.environ["STARROCKS_PASSWORD"],
               "ssl": False, "tunnel-enabled": False}
    if name in dbs:
        db_id = dbs[name]["id"]
        retry(lambda: call("PUT", f"/api/database/{db_id}", {"details": details}, session=session), name)
        log(f"database {name} ({dbname}): updated")
    else:
        body = {"engine": "mysql", "name": name, "details": details, "is_full_sync": True}
        retry(lambda: call("POST", "/api/database", body, session=session), name)
        log(f"database {name} ({dbname}): created")
log("done")
