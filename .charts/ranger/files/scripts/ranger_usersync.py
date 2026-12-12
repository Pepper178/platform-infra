"""ranger-usersync (CronJob): LDAP people + groups -> Ranger users, groups, memberships, admin role.

Reads the groups in LDAP_GROUPS and their members. Upserts them in Ranger and makes each group's Ranger membership
equal to LDAP's. Members of ADMIN_GROUP get Ranger's admin role (ROLE_SYS_ADMIN), everybody else ROLE_USER.
Never deletes a Ranger user or group: people who leave LDAP or a group only lose the membership (and the role),
which removes every group-based grant. Ranger's built-in accounts and the native StarRocks users are skipped.
Stops without changing anything when LDAP does not return every configured group.
"""
import json
import time
import urllib.parse

import ldap3

from ranger_api import Ranger, env, log

RESERVED = {"admin", "rangerusersync", "rangertagsync", "keyadmin", "root", "dbt", "metabase", "starrocks-plugin"}
SOURCE = json.dumps({"sync_source": "ldap"})
GROUPS = json.loads(env("LDAP_GROUPS"))
ADMIN_GROUP = env("ADMIN_GROUP")
PEOPLE_DN, GROUPS_DN = env("LDAP_PEOPLE_DN"), env("LDAP_GROUPS_DN")


def ldap_connect(tries=60):
    """Bind as the read-only account; retries for ~10 min (lldap still starting after a stop or reboot)."""
    server = ldap3.Server(env("LDAP_URL"), connect_timeout=10, get_info=ldap3.NONE)
    for i in range(tries):
        try:
            c = ldap3.Connection(server, env("LDAP_BIND_DN"), env("LDAP_BIND_PASSWORD"), receive_timeout=30)
            if c.bind():
                return c
            raise SystemExit(f"LDAP bind refused: {c.result['description']}")  # wrong password: retrying does not help
        except ldap3.core.exceptions.LDAPCommunicationError as e:
            log(f"waiting for LDAP ({i + 1}/{tries}):", str(e)[:120])
            time.sleep(10)
    raise SystemExit("LDAP not reachable")


def search(c, base, flt, attrs):
    if not c.search(base, flt, attributes=attrs) and c.result["result"] != 0:
        raise SystemExit(f"LDAP search {base} failed: {c.result['description']}")
    return [(e["dn"], e["attributes"]) for e in c.response if e["type"] == "searchResEntry"]


def many(v):
    """Attribute value(s) as a list of text (no schema is read, so values come as bytes and/or lists)."""
    return [x.decode() if isinstance(x, bytes) else str(x) for x in (v if isinstance(v, (list, tuple)) else [v] if v else [])]


def one(v):
    return (many(v) or [""])[0]


c = ldap_connect()
by_dn = {}
for dn, a in search(c, PEOPLE_DN, "(objectClass=person)", ["uid", "givenName", "sn"]):
    by_dn[dn.lower()] = {"name": one(a.get("uid")), "first": one(a.get("givenName")), "last": one(a.get("sn"))}
groups = {}
for _, a in search(c, GROUPS_DN, "(objectClass=groupOfUniqueNames)", ["cn", "member"]):
    if one(a.get("cn")) in GROUPS:
        groups[one(a.get("cn"))] = {by_dn[m.lower()]["name"] for m in many(a.get("member")) if m.lower() in by_dn}
c.unbind()
if set(groups) != set(GROUPS):
    raise SystemExit(f"LDAP did not return the groups {sorted(set(GROUPS) - set(groups))}: nothing changed")

names = set().union(*groups.values())
for name in sorted(RESERVED & names):
    log(f"skip LDAP user {name!r}: name is reserved in Ranger/StarRocks")
names -= RESERVED
groups = {g: m & names for g, m in groups.items()}
people = {u["name"]: u for u in by_dn.values() if u["name"] in names}
admins = set(groups[ADMIN_GROUP])

r = Ranger(env("RANGER_URL"), "rangerusersync", env("RANGER_USERSYNC_PASSWORD"))
r.wait(tries=120)

new_groups = [{"name": g, "description": f"LDAP group {g}", "groupSource": 1, "otherAttributes": SOURCE}
              for g in groups if not r.get_group(g)]
if new_groups:
    r.call("POST", "/service/xusers/ugsync/groups", {"vXGroups": new_groups})

new_users = [{"name": n, "firstName": u["first"] or n, "lastName": u["last"] or "-", "userSource": 1, "status": 1,
              "isVisible": 1, "userRoleList": ["ROLE_USER"], "otherAttributes": SOURCE}
             for n, u in people.items() if not r.get_user(n)]
if new_users:
    r.call("POST", "/service/xusers/ugsync/users", {"vXUsers": new_users})

# Groups synced earlier but not configured any more: empty them.
for g in (r.call("GET", "/service/xusers/groups?pageSize=1000") or {}).get("vXGroups", []):
    if g["name"] not in groups and "sync_source" in (g.get("otherAttributes") or ""):
        groups[g["name"]] = set()

changes, added, removed = [], 0, 0
for g, want in sorted(groups.items()):
    info = r.call("GET", "/service/xusers/groupusers/groupName/" + urllib.parse.quote(g), ok404=True) or {}
    have = {u["name"] for u in info.get("xuserInfo") or []}
    add, rem = sorted(want - have), sorted((have - want) - RESERVED)
    if add or rem:
        changes.append({"groupName": g, "addUsers": add, "delUsers": rem})
        added, removed = added + len(add), removed + len(rem)
if changes:
    r.call("POST", "/service/xusers/ugsync/groupusers", changes)

# Admin role: exactly the members of ADMIN_GROUP among the external (synced) users.
roles = {}
for u in (r.call("GET", "/service/xusers/users?pageSize=1000") or {}).get("vXUsers", []):
    if u["name"] in RESERVED or u.get("userSource") != 1:
        continue
    want = "ROLE_SYS_ADMIN" if u["name"] in admins else "ROLE_USER"
    if u.get("userRoleList") != [want]:
        roles[u["name"]] = want
if roles:
    r.call("POST", "/service/xusers/users/roleassignments",
           {"users": sorted(roles), "userRoleAssignments": roles, "groupRoleAssignments": {},
            "whiteListUserRoleAssignments": {}, "whiteListGroupRoleAssignments": {}, "reset": False, "lastPage": True})
    for n, role in sorted(roles.items()):
        log(f"role {n}: {role}")
log(f"usersync: {len(people)} users ({len(new_users)} new), {len(GROUPS)} groups ({len(new_groups)} new), "
    f"memberships +{added} -{removed}, {len(admins)} admins")
