"""ranger-usersync (CronJob): Keycloak realm users + groups -> Ranger users, groups, memberships.

Upserts users (enabled ones) and groups, and makes each synced group's Ranger membership equal to Keycloak's.
Never deletes a Ranger user or group: people who leave Keycloak (or are disabled) only lose their memberships,
which removes every group-based grant. Ranger's built-in accounts and the native StarRocks users are skipped.
"""
import json
import time
import urllib.error
import urllib.parse
import urllib.request

from ranger_api import Ranger, env, log

KC = env("KEYCLOAK_URL").rstrip("/")
REALM = env("KEYCLOAK_REALM")
RESERVED = {"admin", "rangerusersync", "rangertagsync", "keyadmin", "root", "dbt", "metabase", "starrocks-plugin"}
SOURCE = json.dumps({"sync_source": "keycloak"})


def kc_token(tries=60):
    """Service-account token; retries for up to ~10 min (Keycloak/Traefik still starting after a stop or reboot)."""
    body = urllib.parse.urlencode({"grant_type": "client_credentials", "client_id": env("KC_CLIENT_ID"),
                                   "client_secret": env("KC_CLIENT_SECRET")}).encode()
    for i in range(tries):
        try:
            with urllib.request.urlopen(f"{KC}/realms/{REALM}/protocol/openid-connect/token", body, timeout=30) as r:
                return json.load(r)["access_token"]
        except (urllib.error.URLError, OSError) as e:
            if isinstance(e, urllib.error.HTTPError) and e.code in (400, 401, 403):
                raise  # wrong client or secret: retrying does not help
            log(f"waiting for Keycloak ({i + 1}/{tries}):", str(e)[:120])
            time.sleep(10)
    raise SystemExit("Keycloak not reachable")


def kc_get(token, path, **params):
    out, first = [], 0
    while True:
        q = urllib.parse.urlencode(dict(params, first=first, max=200))
        req = urllib.request.Request(f"{KC}/admin/realms/{REALM}{path}?{q}", headers={"Authorization": f"Bearer {token}"})
        with urllib.request.urlopen(req, timeout=30) as resp:
            page = json.load(resp)
        out += page
        if len(page) < 200:
            return out
        first += 200


tok = kc_token()
kc_users = {u["username"]: u for u in kc_get(tok, "/users", briefRepresentation="true") if u.get("enabled")}
kc_groups = {}
for g in kc_get(tok, "/groups", briefRepresentation="true"):
    members = kc_get(tok, f"/groups/{g['id']}/members", briefRepresentation="true")
    kc_groups[g["name"]] = {m["username"] for m in members if m["username"] in kc_users}
for name in sorted(RESERVED & set(kc_users)):
    log(f"skip Keycloak user {name!r}: name is reserved in Ranger/StarRocks")
    kc_users.pop(name)
    for m in kc_groups.values():
        m.discard(name)

r = Ranger(env("RANGER_URL"), "rangerusersync", env("RANGER_USERSYNC_PASSWORD"))
r.wait(tries=120)

new_groups = [{"name": g, "description": f"Keycloak group {g}", "groupSource": 1, "otherAttributes": SOURCE}
              for g in kc_groups if not r.get_group(g)]
if new_groups:
    r.call("POST", "/service/xusers/ugsync/groups", {"vXGroups": new_groups})

new_users = [{"name": n, "firstName": u.get("firstName") or n, "lastName": u.get("lastName") or "-",
              "userSource": 1, "status": 1, "isVisible": 1, "userRoleList": ["ROLE_USER"], "otherAttributes": SOURCE}
             for n, u in kc_users.items() if not r.get_user(n)]
if new_users:
    r.call("POST", "/service/xusers/ugsync/users", {"vXUsers": new_users})

# Ranger groups synced from Keycloak earlier but gone there now: empty them.
for g in (r.call("GET", "/service/xusers/groups?pageSize=1000") or {}).get("vXGroups", []):
    if g["name"] not in kc_groups and "keycloak" in (g.get("otherAttributes") or ""):
        kc_groups[g["name"]] = set()

changes, added, removed = [], 0, 0
for g, want in sorted(kc_groups.items()):
    info = r.call("GET", "/service/xusers/groupusers/groupName/" + urllib.parse.quote(g), ok404=True) or {}
    have = {u["name"] for u in info.get("xuserInfo") or []}
    add, rem = sorted(want - have), sorted((have - want) - RESERVED)
    if add or rem:
        changes.append({"groupName": g, "addUsers": add, "delUsers": rem})
        added, removed = added + len(add), removed + len(rem)
if changes:
    r.call("POST", "/service/xusers/ugsync/groupusers", changes)
log(f"usersync: {len(kc_users)} users ({len(new_users)} new), {len(kc_groups)} groups ({len(new_groups)} new), "
    f"memberships +{added} -{removed}")
