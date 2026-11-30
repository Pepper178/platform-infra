"""ranger-init (PostSync, idempotent): StarRocks service definition, service, principals, policies from Git.

Git is the source of truth for the policies of the service: files/policies/*.json are created or updated by
name, and every other policy of the service (including Ranger's auto-created defaults) is deleted.
"""
import glob
import json
import os

from ranger_api import Ranger, env, log

SD_FILE = env("SERVICEDEF_FILE", "/opt/ranger/servicedefs/ranger-servicedef-starrocks.json")
SERVICE = env("SERVICE_NAME")
POLICY_DIR = env("POLICY_DIR", "/policies")
API = "/service/public/v2/api"

r = Ranger(env("RANGER_URL"), "admin", env("RANGER_ADMIN_PASSWORD"))
r.wait()

# 1. service definition (type "starrocks")
sd = json.load(open(SD_FILE))
cur = r.call("GET", f"{API}/servicedef/name/{sd['name']}", ok404=True)
if cur:
    sd["id"] = cur["id"]
    r.call("PUT", f"{API}/servicedef/name/{sd['name']}", sd)
    log(f"servicedef {sd['name']}: updated (id {cur['id']})")
else:
    sd.pop("id", None)
    log(f"servicedef {sd['name']}: created (id {r.call('POST', f'{API}/servicedef', sd)['id']})")

# 2. principals referenced by policies. Keycloak users/groups come from ranger-usersync; the groups are also
#    created here so policies validate before the first usersync run. Native StarRocks users: root, dbt, metabase.
groups = [{"name": g, "description": f"Keycloak group {g}", "groupSource": 1,
           "otherAttributes": json.dumps({"sync_source": "keycloak"})}
          for g in ("platform-admins", "data-engineers", "analysts")]
missing = [g for g in groups if not r.get_group(g["name"])]
if missing:
    r.call("POST", "/service/xusers/ugsync/groups", {"vXGroups": missing})
log("groups:", ", ".join(g["name"] for g in groups), f"({len(missing)} created)")
svc_users = [{"name": u, "firstName": u, "lastName": "starrocks", "userSource": 1, "status": 1, "isVisible": 1,
              "userRoleList": ["ROLE_USER"], "otherAttributes": json.dumps({"sync_source": "starrocks-native"})}
             for u in ("root", "dbt", "metabase")]
missing = [u for u in svc_users if not r.get_user(u["name"])]
if missing:
    r.call("POST", "/service/xusers/ugsync/users", {"vXUsers": missing})
log("native users: root, dbt, metabase", f"({len(missing)} created)")

# 3. plugin account: StarRocks FEs download policies/userstore with it (Ranger 2.9 refuses anonymous downloads).
#    Internal user (password = Vault platform/ranger/plugins); an external user of that name (auto-created by
#    Ranger from the service's lookup config) is replaced.
PLUGIN_USER, PLUGIN_PW = env("LOOKUP_USER"), env("LOOKUP_PASSWORD")
u = r.get_user(PLUGIN_USER)
if u and u.get("userSource") != 0:
    r.call("DELETE", f"/service/xusers/secure/users/id/{u['id']}?forceDelete=true")
    u = None
if u:
    r.call("PUT", f"/service/xusers/secure/users/{u['id']}", dict(u, password=PLUGIN_PW))
    log(f"plugin user {PLUGIN_USER}: password synced")
else:
    r.call("POST", "/service/xusers/secure/users",
           {"name": PLUGIN_USER, "firstName": PLUGIN_USER, "lastName": "plugin", "password": PLUGIN_PW, "userSource": 0,
            "status": 1, "isVisible": 1, "userRoleList": ["ROLE_USER"]})
    log(f"plugin user {PLUGIN_USER}: created")

# 4. service
svc = {"name": SERVICE, "displayName": SERVICE, "type": sd["name"], "isEnabled": True,
       "description": "StarRocks (dev): policies from platform-infra .charts/ranger/files/policies",
       "configs": {"username": PLUGIN_USER, "password": PLUGIN_PW,
                   "jdbc.driverClassName": "com.mysql.cj.jdbc.Driver", "jdbc.url": env("STARROCKS_JDBC_URL"),
                   "policy.download.auth.users": PLUGIN_USER, "userstore.download.auth.users": PLUGIN_USER,
                   "tag.download.auth.users": PLUGIN_USER}}
cur = r.call("GET", f"{API}/service/name/{SERVICE}", ok404=True)
if cur:
    svc["id"] = cur["id"]
    r.call("PUT", f"{API}/service/name/{SERVICE}", svc)
    log(f"service {SERVICE}: updated")
else:
    r.call("POST", f"{API}/service", svc)
    log(f"service {SERVICE}: created")

# 5. policies: delete unmanaged first (resource signatures must stay unique), then create/update by name
want = {}
for f in sorted(glob.glob(os.path.join(POLICY_DIR, "*.json"))):
    for p in json.load(open(f)):
        if p["name"] in want:
            raise SystemExit(f"duplicate policy name {p['name']!r} in {f}")
        want[p["name"]] = dict(p, service=SERVICE)
have = {p["name"]: p for p in r.call("GET", f"{API}/service/{SERVICE}/policy") or []}
for name, p in have.items():
    if name not in want:
        r.call("DELETE", f"{API}/policy/{p['id']}")
        log(f"policy deleted (not in Git): {name}")
created = updated = 0
for name, p in want.items():
    if name in have:
        r.call("PUT", f"{API}/policy/{have[name]['id']}", dict(p, id=have[name]["id"]))
        updated += 1
    else:
        r.call("POST", f"{API}/policy", p)
        created += 1
log(f"policies: {created} created, {updated} updated, {len(want)} in Git")
