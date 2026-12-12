#!/usr/bin/env python3
"""vault-sync: applies bootstrap/secrets.yaml to Vault after a merge (ArgoCD hook Job, manifests/vault/vault-sync-job.yaml).

Creates missing paths and missing fields (random, fernet, fixed text) and writes one policy + Kubernetes role per
namespace from `readers`. Never changes an existing value, never deletes anything. `prompt` fields cannot be
automated: they are reported as WAIT (type them with `make vault-init`).

Its Vault role (vault-init.sh, policy vault-sync) sees field NAMES only (KV v2 "subkeys"), it cannot read a value.
Nothing secret is logged.
"""
import json
import os
import sys
import time
import urllib.error
import urllib.request

import secret_catalog as sc

ADDR = os.environ.get("VAULT_ADDR", "http://vault.vault:8200")
JWT_FILE = os.environ.get("VAULT_JWT_FILE", "/var/run/vault/token")
MOUNT = "platform"


def log(msg):
    print(f"vault-sync: {msg}", flush=True)


class Vault:
    token = None

    def call(self, method, path, body=None, ctype="application/json"):
        """(status, json). Error bodies carry Vault's message, never request data."""
        req = urllib.request.Request(f"{ADDR}/v1/{path}", method=method, headers={"Content-Type": ctype},
                                     data=None if body is None else json.dumps(body).encode())
        if self.token:
            req.add_header("X-Vault-Token", self.token)
        try:
            with urllib.request.urlopen(req, timeout=15) as r:
                raw = r.read()
                return r.status, json.loads(raw) if raw else {}
        except urllib.error.HTTPError as e:
            raw = e.read()
            try:
                return e.code, json.loads(raw)
            except ValueError:
                return e.code, {}

    def must(self, method, path, body=None, ctype="application/json"):
        st, out = self.call(method, path, body, ctype)
        if st >= 300:
            sys.exit(f"vault-sync: ERROR: {method} {path}: HTTP {st} {out.get('errors', '')}")
        return out

    def login(self):
        """Retry for 10 minutes: Vault sealed or starting, or vault-init has not written the role yet."""
        for i in range(60):
            try:
                with open(JWT_FILE) as f:
                    st, out = self.call("POST", "auth/kubernetes/login", {"role": "vault-sync", "jwt": f.read().strip()})
                if st == 200:
                    self.token = out["auth"]["client_token"]
                    return
                why = f"HTTP {st} {out.get('errors', '')}"
            except OSError as e:
                why = str(e)
            log(f"waiting for Vault ({i + 1}/60): {why}")
            time.sleep(10)
        sys.exit("vault-sync: ERROR: cannot log in to Vault (sealed? role missing: run make -C bootstrap vault-init)")


def sync_path(v, path, fields):
    st, out = v.call("GET", f"{MOUNT}/subkeys/{path}")
    meta = (out.get("data") or {}).get("metadata")
    if st == 404 and meta:
        log(f"keep    {MOUNT}/{path} (deleted in Vault: restore it, or remove it from the catalog)")
        return 0, 0
    if st not in (200, 404):
        sys.exit(f"vault-sync: ERROR: {path}: HTTP {st} {out.get('errors', '')}")
    have = set(out["data"]["subkeys"] or {}) if st == 200 else set()
    missing = {k: s for k, s in fields.items() if k not in have}
    typed = [k for k, s in missing.items() if isinstance(s, dict) and "prompt" in s]
    new = {k: s if isinstance(s, str) else sc.generated(s) for k, s in missing.items() if k not in typed}
    if typed:
        log(f"WAIT    {MOUNT}/{path}: {', '.join(typed)} must be typed by a person: make -C bootstrap vault-init")
    if new:
        # cas: refuse when somebody wrote the path since the check above
        body = {"options": {"cas": meta["version"] if meta else 0}, "data": new}
        if st == 200:
            v.must("PATCH", f"{MOUNT}/data/{path}", body, "application/merge-patch+json")
            log(f"added   {MOUNT}/{path}: {', '.join(new)}")
        else:
            v.must("POST", f"{MOUNT}/data/{path}", body)
            log(f"created {MOUNT}/{path}: {', '.join(new)}")
    return len(new), len(typed)


def sync_policy(v, ns, patterns):
    changed = []
    want = sc.hcl(patterns)
    st, out = v.call("GET", f"sys/policies/acl/{ns}")
    if st != 200 or out["data"]["policy"].strip() != want.strip():
        v.must("PUT", f"sys/policies/acl/{ns}", {"policy": want})
        changed.append("policy")
    role = {"bound_service_account_names": ["vault-auth"], "bound_service_account_namespaces": [ns],
            "token_policies": [ns], "audience": "vault", "token_ttl": 3600}
    st, out = v.call("GET", f"auth/kubernetes/role/{ns}")
    if st != 200 or any(out["data"].get(k) != x for k, x in role.items()):
        v.must("POST", f"auth/kubernetes/role/{ns}", role)
        changed.append("role")
    if changed:
        log(f"access  {ns}: {' + '.join(changed)} written")
    return bool(changed)


def main():
    cat = sc.load()
    errs = sc.validate(cat)
    if errs:
        sys.exit("vault-sync: ERROR: bootstrap/secrets.yaml:\n  " + "\n  ".join(errs))
    v = Vault()
    v.login()
    try:
        added = waiting = 0
        for path, e in cat.items():
            if "fields" in e:
                a, w = sync_path(v, path, e["fields"])
                added += a
                waiting += w
        pol = sc.policies(cat)
        changed = sum(sync_policy(v, ns, pats) for ns, pats in pol.items())
        log(f"done: {added} fields written, {waiting} waiting for a person, {changed} of {len(pol)} namespaces' access changed")
    finally:
        v.call("POST", "auth/token/revoke-self")


if __name__ == "__main__":
    main()
