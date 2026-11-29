# Bootstrap

Everything needed to build the platform on an empty machine. All commands run from `platform-infra/bootstrap/`
(or `make -C bootstrap <target>` from the repo root). Placeholders (`<host>`, `<node-ip>`, `<org>`, `<realm>`,
`<data-dir>`) are explained in the [main README](../README.md#0-installation-specific-values).

## Targets

| Target | Does | Notes |
|---|---|---|
| `make cluster` | Node pull credentials for GHCR (runs `make registry` when missing), then pinned k3s: Traefik disabled, data in `<data-dir>`, system images from `ghcr.io/<org>`. | sudo; prompts for the GHCR read token |
| `make registry` | Writes `/etc/rancher/k3s/registries.yaml` (root-only) from Vault, else prompts. `RESTART_K3S=1` applies it now. | sudo |
| `make ca` | Creates the root CA in `bootstrap/ca/` (gitignored). Never overwrites an existing CA. | |
| `make argocd` | Installs ArgoCD from `.charts/argo-cd` and a read-only deploy key for platform-infra (once). | needs `gh` |
| `make root` | Applies the app-of-apps (`apps/dev/root.yaml`). | |
| `make vault-init` | Initialises/unseals Vault, generates every secret, policies and roles, the platform-dags git-sync deploy key. Idempotent. | prompts for the GHCR read token; writes `.vault-keys.json` |
| `make vault-unseal` | Unseals Vault from `.vault-keys.json`. **After every reboot.** | |
| `make vault-backup` | Vault raft snapshot **now**, saved to `bootstrap/vault-snapshots/` (or `VAULT_BACKUP_DIR`). Copy it off the machine. Restoring needs `.vault-keys.json` (main README, section 9). | |
| `make seed-samples [LOAD_DATE=yyyy-mm-dd]` | Loads the sample data (main README, section 10). | needs a Kaggle token |
| `make vendor [SVC=<svc>]` | Re-vendors charts from `charts.lock.yaml`. | |
| `make helm-up SVC=<svc>` | Manual Helm deploy with the layered values (debugging, or before ArgoCD exists). | |

Order for a new installation: `cluster` → `ca` → `argocd` → `root` → `vault-init` → wait for all apps Healthy →
`seed-samples` → create your user (below). Then `export KUBECONFIG=/etc/rancher/k3s/k3s.yaml` before `kubectl`/`helm`.

**Keep in a password manager:** `bootstrap/.vault-keys.json` (Vault unseal key + root token), `bootstrap/ca/` (root
CA certificate and key), the GHCR read token. Keep a recent Vault snapshot (`make vault-backup`) outside the node too. They exist only on the node and are gitignored.

## DNS: making `<host>` resolve to the node

Everything is served on one host, `https://<host>/<service>`. The name must resolve to `<node-ip>` on every machine
you use. Pick one:

**Option A: internal DNS / router record (recommended for more than one machine)**

An A record on your router or internal DNS server (Pi-hole, dnsmasq, AdGuard, Windows DNS, ...):

```
<host>.  A  <node-ip>
```

dnsmasq example: `address=/<host>/<node-ip>`.

**Option B: hosts file (per machine)**

```
<node-ip>  <host>
```

- Linux/macOS: `/etc/hosts` (sudo). On the node itself use `<node-ip>` too, not `127.0.0.1`: admin routes check the
  source address.
- Windows: `C:\Windows\System32\drivers\etc\hosts` (editor as Administrator).

Check: `curl -k https://<host>/` returns Traefik's `404 page not found`.

Pods inside the cluster resolve the same name through a CoreDNS rewrite to Traefik (`manifests/pki/coredns-custom.yaml`),
so services can call each other on the public URL.

Admin-only routes (`/silo`, `/ranger`, `/starrocks`, TCP 9030) accept only `<admin-cidr>` and the node itself:
`manifests/routing/middlewares.yaml`.

## Root CA

`make ca` writes the CA certificate and key to `bootstrap/ca/` and never overwrites an existing CA. Rebuilding? Put
your backed-up `bootstrap/ca/` back **before** `make ca` so clients keep trusting the platform. `make vault-init`
uploads it to Vault (`platform/pki/root-ca`); cert-manager issues the host certificate from it, trust-manager puts the
CA bundle in every namespace.

Import the `.crt` into the OS/browser trust store of every machine that opens the UIs (instructions printed by
`make ca`), and into DBeaver/JDBC trust stores for SQL over TLS.

## Users

### Three kinds of accounts

| Kind | What it is | Who uses it |
|---|---|---|
| **People** (realm `<realm>`) | One login for every UI through SSO (ArgoCD, Airflow, Silo) and for StarRocks SQL (token). What they may do comes from their **group**. | everyone, every day |
| **Keycloak admin** (realm `master`) | Manages **Keycloak only**: users, realm settings. It is **not** a login for any other service. | you, to add/remove people; the Jobs `keycloak-config-cli` (applies the realm from Git) and `airflow-keycloak-authz` (creates Airflow's permissions) |
| **Each service's own break-glass account** | A local admin inside one service, for emergencies (Keycloak down, SSO broken). Separate passwords. | emergencies only |

Services do not log in to Keycloak with the admin either: each one has its own **OIDC client** (`argocd`, `airflow`,
`silo`, `starrocks`, ...) with its own secret (Vault `keycloak/clients/<name>`). Keycloak checks the person's login
and tells the service who they are and which groups they have; the service decides what they may do (ArgoCD RBAC,
Airflow roles, Ranger policies).

Break-glass accounts (show one with `scripts/vault-secret.sh get <path>`, from the repo root):

| Service | Emergency login | Vault path |
|---|---|---|
| Keycloak | `admin`, realm `master` | `keycloak/admin` |
| Ranger UI | `admin` | `ranger/admin` |
| StarRocks (SQL, FE UI) | `root` | `starrocks/root` |
| Silo | root user | `silo/root` |
| Polaris | root principal | `polaris/root` |
| ArgoCD | none: local admin disabled (SSO only); in an emergency re-enable `admin.enabled` in `values/base/argo-cd.yaml`, or use `kubectl` | |
| Airflow | none: Keycloak only | |

These passwords are read by each service **once, at its first start**: to change one, change it in the service
first, then store the same value in Vault (main README, section 6). Anyone with the Keycloak admin can make themselves
a `platform-admins` user, so protect it like the others (password manager, 2FA on the account).

### Where the realm comes from

You never create the realm by hand. `manifests/keycloak/realm-*.yaml` (realm `<realm>`: groups, client scopes, OIDC
clients, group → Airflow roles) is applied by the `keycloak-config-cli` Job on every sync of `manifests-keycloak`.
Change groups or clients there (PR); groups not listed in the file are removed. **People are the only thing created
by hand**, because users never go into Git.
What the file contains, renaming the realm, adding a second realm: main README, section 7, *Keycloak realm*.

### Add a person

```bash
scripts/vault-secret.sh get keycloak/admin          # from the repo root: the Keycloak admin login
```

1. Open `https://<host>/auth/admin/` and log in with the Keycloak admin.
2. Realm selector (top left): switch from **master** to **`<realm>`**. Users in `master` cannot log in to the platform.
3. **Users** → **Create new user**: username (also their StarRocks SQL user name), email, first/last name,
   **Email verified** on, **Join groups**: one of the groups below. **Create**.
4. **Credentials** → **Set password**: a temporary password, **Temporary = On** (Keycloak forces a new password at
   first login). Recommend 2FA (account page → *Signing in* → authenticator app), especially for `platform-admins`
   (not enforced by the realm today).
5. The person checks the login at `https://<host>/auth/realms/<realm>/account`.

| Group | Gets |
|---|---|
| `platform-admins` | admin everywhere (ArgoCD `role:admin`, Airflow Admin, Silo `consoleAdmin`, all data in StarRocks) |
| `data-engineers` | build and run pipelines: ArgoCD read-only, Airflow User, Silo `readwrite`, read all data in StarRocks |
| `analysts` | Airflow Viewer; read curated data in StarRocks (`warehouse.cube`, `warehouse.rpt`) |

UIs pick up group changes at the next login. StarRocks (SQL) access follows within ~15 minutes (`ranger-usersync`
mirrors Keycloak into Ranger); run it now: `kubectl -n ranger create job --from=cronjob/ranger-usersync usersync-now`.
SQL login (DBeaver etc.): `scripts/starrocks-token.sh --watch` (main README, section 7, *SQL clients*).

Remove a person: disable or delete them in Keycloak. Their UI sessions end at expiry; SQL group access is removed at
the next usersync.
