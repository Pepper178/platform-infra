"""Tiny Ranger admin REST client (Python stdlib only). Shared by ranger-init and ranger-usersync."""
import base64
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request


def log(*a):
    print(*a, flush=True)


def env(name, default=None):
    v = os.environ.get(name, default)
    if v is None:
        sys.exit(f"missing env {name}")
    return v


class Ranger:
    def __init__(self, url, user, password):
        self.url = url.rstrip("/")
        self.auth = "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode()

    def call(self, method, path, body=None, ok404=False):
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(self.url + path, data=data, method=method)
        req.add_header("Authorization", self.auth)
        req.add_header("Accept", "application/json")
        req.add_header("X-Requested-By", "ranger")  # Ranger's CSRF filter wants a header on writes
        if data is not None:
            req.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                raw = r.read()
                return json.loads(raw) if raw else None
        except urllib.error.HTTPError as e:
            if ok404 and e.code in (400, 404):
                return None
            detail = e.read().decode(errors="replace")[:600]
            raise SystemExit(f"{method} {path} -> HTTP {e.code}: {detail}")

    def wait(self, tries=120):
        for _ in range(tries):
            try:
                self.call("GET", "/service/public/v2/api/servicedef?pageSize=1")
                return
            except (SystemExit, OSError) as e:  # admin starting / NetworkPolicy start-up delay
                log("waiting for Ranger admin:", str(e)[:120])
                time.sleep(5)
        raise SystemExit("Ranger admin not reachable")

    # users and groups: xusers API (the public v2 API has no user/group endpoints)
    def get_user(self, name):
        return self.call("GET", "/service/xusers/users/userName/" + urllib.parse.quote(name), ok404=True)

    def get_group(self, name):
        return self.call("GET", "/service/xusers/groups/groupName/" + urllib.parse.quote(name), ok404=True)
