#!/usr/bin/env python3
"""Read bootstrap/secrets.yaml, the catalog of every platform secret. Used by vault-init.sh,
vault_sync.py (Job vault-sync) and vault-secret.sh.

  secret_catalog.py check [<rendered-dir>]       validate the catalog; with a directory of rendered manifests, also
                                                 check every ExternalSecret: path listed, field listed, namespace may read it
  secret_catalog.py to-create                    every path with fields (what vault-init creates or completes)
  secret_catalog.py value <path> [<have>]        JSON of the fields to write (prompts on the terminal for `prompt` fields);
                                                 <have>: comma-separated fields that exist already, left out
  secret_catalog.py policies                     "<namespace> <path pattern>" for every Vault policy rule
  secret_catalog.py source <path> <field>        "generate" (random/fernet in the catalog) or "type" (anything else)
  secret_catalog.py generate <path> <field> [N]  a new value by the field's rule (random of N chars if not listed)
  secret_catalog.py listed <path>                exit 0 if the path is in the catalog

Values go to stdout only (never argv, never logs); prompts and messages go to stderr.
"""
import base64
import getpass
import json
import os
import re
import secrets
import string
import subprocess
import sys
from pathlib import Path

CATALOG = Path(os.environ.get("SECRET_CATALOG", Path(__file__).resolve().parent / "secrets.yaml"))
ALNUM = string.ascii_letters + string.digits
PATH_RE = re.compile(r"^[a-z0-9_-]+(/[a-z0-9_.-]+)+$")
WILD_RE = re.compile(r"^[a-z0-9_-]+(/[a-z0-9_.-]+)*/\*$")
# Vault policies/roles that are not per namespace: a reader must never overwrite them.
RESERVED = {"root", "default", "default-ceiling", "vault-sync", "vault-snapshot", "vault-admin", "polaris-bootstrap"}
NS_RE = re.compile(r"^[a-z0-9]([-a-z0-9]*[a-z0-9])?$")


def die(msg, code=1):
    print(f"secret-catalog: ERROR: {msg}", file=sys.stderr)
    sys.exit(code)


def load_yaml_docs(path):
    """All YAML documents of a file, as Python objects (PyYAML if installed, otherwise yq)."""
    try:
        import yaml
        with open(path) as f:
            return [d for d in yaml.safe_load_all(f) if d is not None]
    except ImportError:
        out = subprocess.run(["yq", "-o=json", "-I=0", ".", str(path)], check=True, capture_output=True, text=True).stdout
        return [d for d in (json.loads(line) for line in out.splitlines() if line.strip()) if d is not None]


def load():
    docs = load_yaml_docs(CATALOG)
    if len(docs) != 1 or not isinstance(docs[0], dict):
        die(f"{CATALOG}: expected one mapping of <path>: <entry>")
    return docs[0]


def validate(cat):
    errs = []
    for p, e in cat.items():
        where = f"{p}:"
        if not isinstance(e, dict):
            errs.append(f"{where} entry must be a mapping"); continue
        extra = set(e) - {"fields", "readers", "by", "help"}
        if extra:
            errs.append(f"{where} unknown keys {sorted(extra)}")
        wild = p.endswith("/*")
        if wild:
            if not WILD_RE.match(p): errs.append(f"{where} bad path")
            if set(e) - {"readers"}: errs.append(f"{where} a /* path only grants access (readers)")
        elif not PATH_RE.match(p):
            errs.append(f"{where} bad path (area/name, lower case)")
        elif "fields" not in e and "by" not in e:
            errs.append(f"{where} needs fields, or by (who writes it)")
        r = e.get("readers", [])
        if not isinstance(r, list) or not all(isinstance(n, str) and (n == "*" or NS_RE.match(n)) for n in r):
            errs.append(f"{where} readers must be a list of namespaces or \"*\"")
        elif RESERVED & set(r):
            errs.append(f"{where} {sorted(RESERVED & set(r))} is the name of a Vault policy, not a namespace")
        f = e.get("fields")
        if f is None:
            if "help" in e: errs.append(f"{where} help without fields")
            continue
        if not isinstance(f, dict) or not f:
            errs.append(f"{where} fields must be a non-empty mapping"); continue
        for k, s in f.items():
            w = f"{p} {k}:"
            if not re.match(r"^[A-Za-z0-9_.-]+$", str(k)):
                errs.append(f"{w} bad field name")
            if isinstance(s, str):
                if not s: errs.append(f"{w} empty fixed value")
                continue
            if not isinstance(s, dict):
                errs.append(f"{w} must be text or {{random|fernet|prompt: ...}}"); continue
            kinds = [x for x in ("random", "fernet", "prompt") if x in s]
            if len(kinds) != 1:
                errs.append(f"{w} needs exactly one of random, fernet, prompt"); continue
            allowed = {"random": {"random", "suffix"}, "fernet": {"fernet"}, "prompt": {"prompt", "hidden", "default", "optional"}}[kinds[0]]
            if set(s) - allowed:
                errs.append(f"{w} unknown keys {sorted(set(s) - allowed)}")
            if "random" in s and not (isinstance(s["random"], int) and 16 <= s["random"] <= 128):
                errs.append(f"{w} random must be a length from 16 to 128")
            if "fernet" in s and s["fernet"] is not True:
                errs.append(f"{w} fernet must be true")
            if "prompt" in s and not (isinstance(s["prompt"], str) and s["prompt"]):
                errs.append(f"{w} prompt needs a text")
    return errs


def generated(spec, length=None):
    if "fernet" in spec:
        return base64.urlsafe_b64encode(os.urandom(32)).decode()
    return "".join(secrets.choice(ALNUM) for _ in range(length or spec["random"])) + str(spec.get("suffix", ""))


def ask(path, field, spec):
    text = f"  {spec['prompt']}"
    default = os.path.expandvars(str(spec.get("default", "")))
    if default:
        text += f" [{default}]"
    if spec.get("hidden", True):
        v = getpass.getpass(text + " (input hidden): ", stream=sys.stderr)
    else:
        sys.stderr.write(text + ": "); sys.stderr.flush()
        v = sys.stdin.readline().rstrip("\n")
    v = v or default
    if not v and not spec.get("optional"):
        die(f"platform/{path} {field}: empty value")
    return v


def value(cat, path, have=()):
    e = cat.get(path)
    if not e or "fields" not in e:
        die(f"platform/{path}: not in the catalog with fields")
    fields = {k: s for k, s in e["fields"].items() if k not in have}
    if any(isinstance(s, dict) and "prompt" in s for s in fields.values()):
        if not sys.stdin.isatty():
            die(f"platform/{path}: needs a person to type values (run in a terminal)", 3)
        sys.stderr.write(f"\nplatform/{path}\n" + (e.get("help") or ""))
    out = {}
    for k, s in fields.items():
        if isinstance(s, str):
            out[k] = s
        elif "prompt" in s:
            out[k] = ask(path, k, s)
        else:
            out[k] = generated(s)
    return out


def policies(cat):
    """{namespace: [path patterns]} in catalog order, own area first."""
    named = {n for e in cat.values() for n in e.get("readers", []) if n != "*"}
    pol = {ns: [f"{ns}/*"] for ns in sorted(named)}
    for p, e in cat.items():
        r = e.get("readers", [])
        for ns in pol:
            if ("*" in r or ns in r) and p not in pol[ns]:
                pol[ns].append(p)
    return pol


def hcl(patterns):
    return "".join(f'path "platform/data/{p}" {{ capabilities = ["read"] }}\n' for p in patterns)


def may_read(pol, ns, key):
    for pat in pol.get(ns, []):
        if pat == key or (pat.endswith("/*") and key.startswith(pat[:-1])):
            return True
    return False


def check_rendered(cat, pol, rdir):
    errs, n = [], 0
    for f in sorted(Path(rdir).glob("*.yaml")):
        for d in load_yaml_docs(f):
            if not isinstance(d, dict) or d.get("kind") != "ExternalSecret":
                continue
            md, spec = d.get("metadata", {}), d.get("spec", {})
            ns, name = md.get("namespace", "?"), md.get("name", "?")
            store = (spec.get("secretStoreRef") or {}).get("name")
            refs = [(x.get("remoteRef", {}).get("key"), x.get("remoteRef", {}).get("property")) for x in spec.get("data") or []]
            refs += [((x.get("extract") or {}).get("key"), None) for x in spec.get("dataFrom") or []]
            for key, prop in refs:
                if not key:
                    continue
                n += 1
                where = f"{f.name}: ExternalSecret {ns}/{name} reads {key}"
                e = cat.get(key)
                if e is None:
                    errs.append(f"{where}: path not in bootstrap/secrets.yaml"); continue
                if prop and "fields" in e and prop not in e["fields"]:
                    errs.append(f"{where}: field {prop} not listed for it")
                if store == "vault" and not may_read(pol, ns, key):
                    errs.append(f"{where}: namespace {ns} may not read it (add {ns} to its readers)")
    return list(dict.fromkeys(errs)), n


def main(argv):
    if not argv:
        print(__doc__.strip(), file=sys.stderr); sys.exit(2)
    cmd, args = argv[0], argv[1:]
    cat = load()
    errs = validate(cat)
    if errs:
        die("bootstrap/secrets.yaml:\n  " + "\n  ".join(errs))
    if cmd == "check":
        pol = policies(cat)
        msg = f"{len(cat)} catalog entries, {len(pol)} namespace policies"
        if args:
            errs, n = check_rendered(cat, pol, args[0])
            if errs:
                die("\n  " + "\n  ".join(errs))
            msg += f", {n} ExternalSecret references OK"
        print(f"secret-catalog: OK: {msg}")
    elif cmd == "to-create":
        print("\n".join(p for p, e in cat.items() if "fields" in e))
    elif cmd == "value" and len(args) in (1, 2):
        print(json.dumps(value(cat, args[0], set(args[1].split(",")) if len(args) == 2 else ())))
    elif cmd == "policies":
        for ns, pats in policies(cat).items():
            for p in pats:
                print(ns, p)
    elif cmd == "source" and len(args) == 2:
        spec = ((cat.get(args[0]) or {}).get("fields") or {}).get(args[1])
        print("generate" if isinstance(spec, dict) and ("random" in spec or "fernet" in spec) else "type")
    elif cmd == "generate" and len(args) in (2, 3):
        path, field = args[0], args[1]
        length = int(args[2]) if len(args) == 3 else None
        spec = ((cat.get(path) or {}).get("fields") or {}).get(field)
        if spec is None:
            spec = {"random": 32}   # not listed: plain random value
        elif isinstance(spec, str):
            die(f"platform/{path} {field} is a fixed value in the catalog ({spec!r}); type it (change --type)", 2)
        elif "prompt" in spec:
            die(f"platform/{path} {field} is typed by a person (change asks for it)", 2)
        if length is not None and not 16 <= length <= 128:
            die("length must be from 16 to 128", 2)
        sys.stdout.write(generated(spec, length))
    elif cmd == "listed" and len(args) == 1:
        sys.exit(0 if args[0] in cat else 1)
    else:
        print(__doc__.strip(), file=sys.stderr); sys.exit(2)


if __name__ == "__main__":
    main(sys.argv[1:])
