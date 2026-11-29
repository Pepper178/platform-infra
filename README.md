# platform-infra

GitOps source of truth for a single-node data platform on Kubernetes (k3s). ArgoCD syncs `main` of this repo:
everything running in the cluster is declared here. Companion repos (same GitHub owner):

- **platform-images**: every container image, built and pushed to GHCR. The cluster pulls only from there.
- **platform-dags**: Airflow DAGs and dbt projects.

---

## 0. Installation-specific values

These docs never hard-code an installation. They use the placeholders below; the actual values live in the files
listed (find every use with `git grep -n '<current value>'`, in all three repos).

| Placeholder | Meaning | Set in |
|---|---|---|
| `<org>` | GitHub owner of the three repos; images are `ghcr.io/<org>/<name>` (lower case) | `apps/dev/*.yaml` (`repoURL`), image repositories in `values/` and `manifests/`, `bootstrap/Makefile` (`SYSTEM_REGISTRY`), `bootstrap/argocd.sh`, `scripts/check-images.sh`, `.github/` (workflows, CODEOWNERS); platform-images `infra-tags.yaml` + workflows; platform-dags workflows |
| `<host>` | The one hostname of the platform; every UI is `https://<host>/<service>` | `values/base/*.yaml`, `manifests/routing/`, `manifests/pki/` (host certificate, CoreDNS rewrite), `manifests/keycloak/`, `manifests/starrocks/`, `bootstrap/make-ca.sh`, `scripts/check-hosts.sh`, `scripts/starrocks-token.sh`, `.github/workflows/infra-pr.yml`; platform-dags `dbt/*/profiles.yml` |
| `<node-ip>` | LAN address of the node (what `<host>` resolves to) | DNS / hosts files only (see [bootstrap/README.md](bootstrap/README.md)) |
| `<admin-cidr>` | Network allowed to reach admin-only routes | `manifests/routing/middlewares.yaml` (`ip-allowlist-admin`, plus the node's pod-network gateway) |
| `<realm>` | Keycloak realm used for SSO | `manifests/keycloak/realm-*.yaml` and every OIDC setting in `values/base/*.yaml`, `manifests/starrocks/starrocks-init.sh`, `manifests/secrets/ranger.yaml`, `scripts/starrocks-token.sh` |
| `<data-dir>` | k3s data directory (images and local-path volumes) on the node's large disk | `bootstrap/Makefile` (`K3S_DATA_DIR`) |
| root CA name | Subject of the self-made root CA | `bootstrap/make-ca.sh`, `manifests/pki/` |

**New installation:** create the three repos under your owner, replace the values above (one PR per repo), then
follow section 4. Everything else (names of namespaces, buckets, catalogs, Vault paths, groups) is part of the
platform design and stays as is.

---

## 1. Architecture

```
                         https://<host>/<service>          TCP 9030 (SQL)
 people ──► DNS ──► Traefik (ingress) ─────────────────────────────┐
                      │ /auth  /argocd /airflow /silo /ranger /starrocks /polaris
                      ▼
   Keycloak (SSO) ◄── every UI logs in here (groups: platform-admins, data-engineers, analysts)

   Airflow ──(Cosmos runs dbt in task pods)──► StarRocks ──► Iceberg tables via Polaris ──► S3 (Silo)
                                                  │  ▲
                              raw_olist (JDBC) ◄──┘  └── Ranger (authorization, policies from Git)
                              raw_ldz (FILES() views over S3)

   Vault ──► External Secrets ──► Kubernetes Secrets (every password, key, token)
   CloudNativePG: ONE Postgres for all services (airflow, polaris, ranger, keycloak + sample source)
   cert-manager + trust-manager: TLS from our own root CA, CA bundle in every namespace
```

| Component | Namespace | URL / endpoint | Sync wave |
|---|---|---|---|
| Namespaces | (cluster) | | -10 |
| Traefik (ingress, TCP 9030) | `ingress` | `https://<host>` | 0 |
| cert-manager | `cert-manager` | | 0 |
| ArgoCD | `argocd` | `/argocd` | 0 |
| Shared Traefik middlewares, IngressRoutes | (several) | | 1 |
| Vault (KV v2 at `platform/`) | `vault` | internal `vault.vault:8200` | 5 (**manual gate: `make vault-init`**) |
| External Secrets + one `SecretStore vault` per namespace | `external-secrets` | | 10 |
| Root CA, ClusterIssuer, host certificate, trust-manager bundle, CoreDNS rewrite | `cert-manager`, `ingress`, `kube-system` | | 12 |
| CloudNativePG operator | `cnpg-system` | | 15 |
| Postgres `platform-pg` (+ PgBouncer `platform-pg-pooler-rw`) | `platform-db` | internal `platform-pg-rw.platform-db:5432` | 20 |
| Keycloak (realm `<realm>`) | `keycloak` | `/auth` | 22 |
| Silo (S3, pgsty MinIO fork) | `storage` | console `/silo/` (admin network), S3 internal `silo.storage:9000` | 25 |
| Apache Polaris (Iceberg REST catalog `warehouse`) | `polaris` | `/polaris` (API only) | 30 |
| Apache Ranger | `ranger` | `/ranger` (admin network) | 40 |
| StarRocks (shared-data, FE + CN) | `starrocks` | SQL `<host>:9030` (TLS available), FE UI `/starrocks` (admin network) | 50 |
| Airflow 3 (KubernetesExecutor) | `airflow` | `/airflow` | 60 |

### URLs and who gets in

| URL | Login | `platform-admins` | `data-engineers` | `analysts` |
|---|---|---|---|---|
| `/auth/realms/<realm>/account` | Keycloak | own account | own account | own account |
| `/argocd` | Keycloak SSO | admin | read-only | no access |
| `/airflow` | Keycloak SSO | Admin | User (trigger/edit DAGs) | Viewer |
| `/silo/` (admin network) | Keycloak SSO | `consoleAdmin` | `readwrite` | no access |
| `/ranger` (admin network) | break-glass `admin` only (no SSO in Ranger 2.9) | | | |
| `/starrocks` (admin network) | native `root` only (break-glass) | | | |
| `/polaris` | API only (Polaris principals) | | | |
| `<host>:9030` (SQL) | Keycloak token (see *Data access*) | everything | read everything | read `cube`, `rpt` |

Data layout:

- Postgres databases: `airflow`, `polaris`, `ranger`, `keycloak` (one role each) and `sample_olist` (sample source).
- Silo buckets: `warehouse` (Iceberg; layers as namespaces `stg`, `marts`, `cube`, `rpt`), `ldz` (landed raw files),
  `starrocks-data` (StarRocks storage volume), `airflow-logs`, `dbt-artifacts` (each dbt task's `target/` tarball,
  30 days; written by platform-dags), `backups` (Postgres dumps 7 days, Vault snapshots 30 days; section 9).
- StarRocks: catalog `warehouse` (Iceberg via Polaris), JDBC catalog `raw_olist` (to `sample_olist`), database
  `raw_ldz` (views over `FILES()` on `s3://ldz`).

Local admin accounts exist only where a service cannot disable them; their passwords are break-glass values in Vault
(section 6). The Keycloak admin manages Keycloak only, not the other services: the three kinds of accounts and how to
add a person are in [bootstrap/README.md](bootstrap/README.md#users).

---

## 2. Repository layout

| Path | Contents | Edit? |
|---|---|---|
| `charts.lock.yaml` | Every Helm chart, pinned (repo, chart, version). | yes |
| `.charts/<svc>/` | Vendored charts, pulled by `scripts/vendor-charts.sh`. The directory *is* the chart. | **no** (except in-house `.charts/ranger/`) |
| `values/base/<svc>.yaml` | Our settings on top of the chart's own `values.yaml`. Image **repositories** live here. | yes |
| `values/dev/<svc>.yaml` | Environment overrides: image **tags**, resources. | yes |
| `apps/dev/` | ArgoCD Applications (app-of-apps; `root.yaml` manages the rest). | yes |
| `manifests/<area>/` | Plain manifests; one Application `manifests-<area>` per folder (kustomize when a `kustomization.yaml` exists). | yes |
| `bootstrap/` | Makefile + scripts to build the platform on an empty machine ([bootstrap/README.md](bootstrap/README.md)). | yes |
| `scripts/` | Tooling: vendoring, rendering, CI checks, sample data, `vault-secret.sh`, `pg-restore-check.sh`, `pg-restore.sh`, `vault-restore-check.sh`, `starrocks-token.sh`, `check-fe-log-secrets.sh`. | yes |
| `samples/olist/` | Sample-data schema. The data itself (`samples/.data/`) is never committed. | yes |
| `images.lock.yaml` | Latest image pushed by platform-images CI, per package. Written by CI; ArgoCD ignores it. | no |

Values layering for every chart: `.charts/<svc>/values.yaml` → `values/base/<svc>.yaml` → `values/dev/<svc>.yaml`.
ArgoCD Applications use multi-source with a `$values` ref to this repo. Manual deploy (only before ArgoCD exists, or
for debugging): `make -C bootstrap helm-up SVC=<svc>`.

Service → namespace map (scripts and `make helm-up`): [scripts/namespaces.sh](scripts/namespaces.sh).

---

## 3. Tools you need

`kubectl`, `helm` **v3.22**, `yq` **v4** (mikefarah), `git`, `gh` (logged in, admin on the repos), `docker`, `jq`,
`openssl`, `make`. Cluster access: `export KUBECONFIG=/etc/rancher/k3s/k3s.yaml` on the node (or a copy of it).

Every machine that opens the UIs must resolve `<host>` to `<node-ip>` and trust the root CA (`bootstrap/ca/*.crt`).
How: [bootstrap/README.md](bootstrap/README.md).

---

## 4. Building the platform from scratch

Run from `bootstrap/` on the node. Total about 45 minutes, most of it ArgoCD rolling out the waves.

| Step | Command | What it does |
|---|---|---|
| 1 | `make cluster` | Writes node pull credentials for GHCR (`make registry`, prompts for a GHCR read token), installs pinned k3s (Traefik disabled, data in `<data-dir>`, system images from GHCR). Needs sudo. |
| 2 | `make ca` | Creates the root CA in `bootstrap/ca/` (gitignored). Never overwrites an existing CA: restore yours from the password manager before this step to keep it. |
| 3 | `make argocd` | Installs ArgoCD and a read-only deploy key for this repo. |
| 4 | `make root` | Applies the app-of-apps; ArgoCD deploys everything wave by wave and stops at Vault (wave 5). |
| 5 | `make vault-init` | Initialises and unseals Vault, generates every secret, writes policies and roles, registers the platform-dags deploy key. Prompts for the GHCR read token. Safe to re-run (never overwrites). |
| 6 | wait | All Applications Synced/Healthy: `kubectl -n argocd get applications`. |
| 7 | `make seed-samples` | Loads the Olist sample data (needs a Kaggle token; section 10). |
| 8 | first user | Create yourself in Keycloak ([bootstrap/README.md](bootstrap/README.md#users)). |

GHCR read token: a classic personal access token with **only** `read:packages`
(GitHub → Settings → Developer settings → Tokens (classic)). Keep it in your password manager.

**Back up** `bootstrap/.vault-keys.json` (Vault unseal key + root token) and `bootstrap/ca/` in a password manager.
Both are gitignored and exist only on the node. Copy a Vault snapshot off the node too (`make vault-backup`,
section 9).

**Rebuild on an empty machine:** uninstall k3s **with its data dir**
(`sudo K3S_DATA_DIR=<data-dir> /usr/local/bin/k3s-uninstall.sh`; without the variable the script removes only the
default directory and the old volumes survive), move the old `.vault-keys.json` aside (it belongs to the old Vault),
then steps 1–8.

**After a node reboot:** `make -C bootstrap vault-unseal`. Everything else recovers by itself (allow ~15 minutes:
all services cold-start at once).

---

## 5. Everyday changes

All changes go through a pull request to `main`; CI must pass (section 8), then merge and ArgoCD applies it (it polls
Git about every 3 minutes; force: `kubectl -n argocd annotate app <name> argocd.argoproj.io/refresh=hard --overwrite`).

### Change a setting of a service
Edit `values/base/<svc>.yaml` (or `values/dev/` for environment values). **Read `.charts/<svc>/values.yaml` for the
exact key names first**; never guess keys. Render locally: `scripts/render-charts.sh <svc>`.

### Upgrade a chart
1. Bump `version` in `charts.lock.yaml` (note the date in the comment).
2. `make -C bootstrap vendor SVC=<svc>` and commit the whole `.charts/<svc>/` diff.
3. Diff the chart's `values.yaml` for renamed keys; adjust `values/`.
4. If the chart's default image changed, mirror the new image first (platform-images), then point `values/` at it.
5. PR; CI renders and validates; merge.

### Add a new service
1. Add it to `charts.lock.yaml`, vendor it, add its namespace to `scripts/namespaces.sh` and `manifests/namespaces/`.
2. Mirror every image it uses into platform-images (`mirror/<name>/Dockerfile`), then use `ghcr.io/<org>/...` in `values/`.
3. Write `values/base/<svc>.yaml` + `values/dev/<svc>.yaml`; disable bundled databases/Redis (one-Postgres rule).
4. Add `apps/dev/<svc>.yaml` (copy an existing one; set `sync-wave`, namespace, `releaseName`).
5. Secrets: section 6 (*Add a secret*).
6. Route: an IngressRoute in `manifests/routing/` under its own path (prefer the app's native base path; use a
   Traefik `stripPrefix` middleware only if the app has none).
7. SSO: a client in `manifests/keycloak/realm-*.yaml` with its secret from Vault.

### Images (all from `ghcr.io/<org>`)
The cluster pulls **only** from GHCR (CI step `check-images` fails anything else). Images are built in platform-images;
a merge there opens **one PR here** (`chore(images): bump from platform-images <sha>`) that updates every reference;
merge it to roll out. To pin a tag by hand, edit `values/dev/<svc>.yaml` (`image.tag`) or the full `image:` line in
`manifests/`; list tags with `gh api /user/packages/container/<name>/versions -q '.[].metadata.container.tags[]'`.
Where an image is used: `git grep -n 'ghcr.io/<org>/<name>' values manifests`.

### Init / bootstrap Jobs
Every bootstrap step is an ArgoCD hook Job (`PreSync`/`PostSync`, `hook-delete-policy: BeforeHookCreation`) and must be
safe to re-run: `keycloak-config-cli`, `airflow-keycloak-authz`, `polaris-admin-bootstrap`, `polaris-bootstrap`,
`starrocks-init`, `ranger-init`, `airflow-pools`. They run again on every sync of their app.

- Hooks run only inside a sync operation, and ArgoCD does not count hooks as app resources: an app holding **only**
  hooks is Synced from the start and its hooks never fire. Ship the hook's input as a normal resource (ConfigMap) in
  the same app; changing it then triggers a sync and the hook.
- Jobs that connect to Postgres or other protected services must retry their first connection: NetworkPolicy rules
  need a few seconds to admit a new pod.

---

## 6. Secrets (Vault)

**Nothing secret goes in Git** (gitleaks runs in CI). Every password, key and token lives in **Vault** and reaches
pods as a normal Kubernetes Secret.

### How it fits together

```
bootstrap/vault-init.sh          Vault (KV v2, mount "platform")         External Secrets (per namespace)      pod
generates the value once  ──►    platform/db/airflow               ──►   ExternalSecret "airflow-metadata" ──► env / file
                                   {username, password}                  writes Secret "airflow-metadata"
                                 Vault policy "airflow" decides which
                                 paths namespace airflow may read
```

- **A Vault path** (`platform/<area>/<name>`) holds one or more fields, e.g. `platform/db/airflow` has `username` and
  `password`. Areas: `db`, `silo`, `polaris`, `starrocks`, `airflow`, `ranger`, `keycloak`, `pki`, `github`.
- **Pods never talk to Vault.** In each namespace a `SecretStore vault` logs in to Vault with that namespace's
  ServiceAccount (`vault-auth`, Vault role = namespace name). An **`ExternalSecret`** (in Git, no values) says
  "copy field X of path Y into Secret Z, key K" and refreshes it on its `refreshInterval`.
- **Access control:** the Vault policy of a namespace allows `platform/<namespace>/*` plus the shared paths listed for
  it in `bootstrap/vault-init.sh` (`SHARED=...`). A namespace cannot read another namespace's secrets.
- **Generation:** `make vault-init` creates every value that does not exist yet (random passwords, keys) and never
  changes an existing one. That is why it is safe to re-run.

**Day-to-day tool: `scripts/vault-secret.sh`** (run on the node, from the repo root). It logs in to Vault with the
root token from `bootstrap/.vault-keys.json`, sends values on stdin (never in argv, logs or output), syncs every
ExternalSecret that reads the path and prints who uses it and what to do next.

| Command | Does |
|---|---|
| `scripts/vault-secret.sh get <path> [<field>]` | show the values (all fields, or one raw value: `... \| xclip -selection clipboard`) |
| `scripts/vault-secret.sh fields <path>` | field names only |
| `scripts/vault-secret.sh refs <path>` | who uses `platform/<path>`: ExternalSecrets, Secrets, workloads; what applies a change |
| `scripts/vault-secret.sh rotate <path> <field> [--length N]` | new random value (A-Za-z0-9, default 32), synced to Kubernetes |
| `scripts/vault-secret.sh set <path> <field>` | a value you type at a hidden prompt (or pipe on stdin); creates the path if new |

`<path>` is relative to the mount, e.g. `db/airflow`, `keycloak/clients/argocd`. Break-glass paths (set once at a
service's first start) are refused unless `FORCE=1` (see the table below).

Example, the Keycloak break-glass admin: `scripts/vault-secret.sh get keycloak/admin`. Without the script (any
Kubernetes Secret): `kubectl -n <ns> get secret <name> -o jsonpath='{.data.<key>}' | base64 -d`.
Vault CLI as root, if you need it: `kubectl -n vault exec -it vault-0 -- sh`, `export VAULT_TOKEN=<root_token from
bootstrap/.vault-keys.json>`, then e.g. `vault kv get -mount=platform db/airflow`.

### Add a secret

Example: a new service `foo` (namespace `foo`) needs an API key.

`bootstrap/vault-init.sh` has two parts that matter here: section *3. generated secrets* **creates values**,
`declare -A SHARED=(...)` (section 7) only says **which namespace may read which extra paths**.

1. **Create the value.**
   - Random (a password, a key): add one line to section 3 of `vault-init.sh`, next to the similar ones, e.g.
     `K="$(pw 40)" j api_key=K | kv_put_new foo/api`
     (`pw 40` = 40 random characters, `j api_key=K` = the JSON `{"api_key": <value of K>}`, `kv_put_new` = write it
     to `platform/foo/api` only if that path does not exist yet). New installations then get it automatically.
   - Given to you (a vendor token): `scripts/vault-secret.sh set foo/api api_key` and type it at the prompt. Note the
     path in the service's README: `vault-init` cannot generate it on a new installation.
2. **Allow access.** Paths under `platform/foo/*` are readable by namespace `foo` automatically: nothing to do. If
   another namespace needs it (e.g. `airflow` reads `foo/api`), append the path to that namespace's line in
   `SHARED=(...)`: `[airflow]="db/airflow ... foo/api"`.
3. **Apply:** `make -C bootstrap vault-init` (creates what's missing, rewrites the policies, changes nothing else).
4. **Deliver it:** in `manifests/secrets/foo.yaml` add an `ExternalSecret` (copy one from another file):
   `remoteRef: {key: foo/api, property: api_key}` → Secret `foo-api`, key `api_key`. Reference that Secret in the
   chart values (`valueFrom.secretKeyRef` / `existingSecret`). PR, merge. Check: `scripts/vault-secret.sh refs foo/api`.

### Rotate a secret

Rotation = put a new value in Vault, then make every consumer use it.

1. `scripts/vault-secret.sh rotate <path> <field>` (or `set` for a value you were given). This writes the new value
   (other fields of the path are kept), syncs every ExternalSecret that reads it, and lists the workloads using it.
2. Do what the table below says for that secret: most programs read secrets only at start (restart them), some
   changes are applied by a sync of their ArgoCD app.

Example: `scripts/vault-secret.sh rotate keycloak/usersync client_secret`, then re-sync `manifests-keycloak` (the
next `ranger-usersync` run uses the new secret).

| Secret | What applies it | What you do |
|---|---|---|
| Postgres role passwords `db/*` | CNPG changes the role password automatically | restart the service using it (`kubectl -n <ns> rollout restart deploy/<name>`); `db/raw_reader`: re-sync `manifests-starrocks` (starrocks-init recreates the `raw_olist` catalog) |
| StarRocks `starrocks/dbt` | starrocks-init sets it on its next run | re-sync `manifests-starrocks`; Airflow task pods read it at start (nothing to restart) |
| StarRocks catalog credentials (`polaris/starrocks`, `silo/starrocks`, `silo/ldz-reader`) | starrocks-init recreates the catalog when the credentials change (fingerprint in the catalog comment) | change the source system first (Polaris principal, Silo user), then re-sync `manifests-starrocks` |
| Silo service users `silo/<user>` | the Silo chart's user provisioning on sync | re-sync `silo`, then restart/re-sync the consumers |
| Keycloak client secrets `keycloak/clients/*` | keycloak-config-cli writes them into Keycloak on sync | re-sync `manifests-keycloak`, then restart the service using the client |
| Ranger plugin account `ranger/plugins` | ranger-init sets the password on sync | re-sync `ranger`, then restart `starrocks-fe-0` |
| GHCR pull token `github/ghcr-pull` | ESO refreshes the namespaces' pull Secrets | node credentials: `make -C bootstrap registry RESTART_K3S=1` |
| **Set once at first start** (break-glass): Keycloak `keycloak/admin`, Ranger `ranger/admin`, StarRocks `starrocks/root`, Silo `silo/root` | nothing: the service keeps its own copy after the first start | **change it in the service first** (admin console / `SET PASSWORD` / ...), **then** write the same value to Vault |
| Vault unseal key / root token | not stored in Vault | `vault operator rekey` / new root token; update `bootstrap/.vault-keys.json` and its backup |

Re-sync an app: `kubectl -n argocd exec argocd-application-controller-0 -- argocd app sync argocd/<app> --core --async`.
A re-sync is needed even when nothing in Git changed: ArgoCD only runs the init Jobs during a sync. After rotating
StarRocks catalog credentials, check `scripts/check-fe-log-secrets.sh` (counts secrets in FE logs, prints no values).
Vault keeps old versions of every path (`vault kv rollback -mount=platform -version=<n> <path>` to undo).

Break-glass logins (avoid day to day): Keycloak `keycloak/admin` (realm `master`), Silo `silo/root`, Polaris
`polaris/root`, StarRocks `starrocks/root`, Ranger `ranger/admin`. The Keycloak admin is created by Keycloak on its
first start from `KC_BOOTSTRAP_ADMIN_*` (Secret `keycloak-admin`); later Vault changes do not change it.

---

## 7. Common tasks per service

| Task | How |
|---|---|
| Add a user | Keycloak admin console, realm `<realm>` ([bootstrap/README.md](bootstrap/README.md#add-a-person)). Users are never in Git. |
| Change realm, groups, OIDC clients; rename the realm; add a realm | `manifests/keycloak/realm-<realm>.yaml`: see *Keycloak realm* below. |
| ArgoCD access | `values/base/argo-cd.yaml` `configs.rbac` (`platform-admins` → admin, `data-engineers` → read-only). Local admin is disabled. |
| New Postgres database/role | `values/base/cnpg-cluster.yaml` `cluster.roles` + `manifests/postgres/databases.yaml` + `role-secrets.yaml` + Vault `platform/db/<db>`. `pg_hba` only allows each role into the database with its own name (`sameuser`). |
| New bucket / S3 user | `values/base/silo.yaml` (`buckets`, `policies`, `users`) + Vault `platform/silo/<user>`. |
| Polaris catalog roles / principals | `manifests/polaris/polaris-bootstrap.py`. New principals' credentials are written back to Vault. |
| StarRocks native users, catalogs, raw views, security integrations | `manifests/starrocks/starrocks-init.sh`. Quote the reserved word `` `cube` ``. Never `ALTER CATALOG` (section 11). |
| Who may read/write what in StarRocks | Ranger policies in `.charts/ranger/files/policies/*.json` (*Data access* below). No `GRANT`s. |
| New raw source: database | A JDBC `CREATE EXTERNAL CATALOG` in `starrocks-init.sh` through its `catalog()` helper (the driver is in the FE and CN images), a read-only Postgres role + Vault path, a Ranger policy for `dbt` (and `data-engineers`), a `sources:` entry in the dbt project. |
| New raw source: files | Land them in `s3://ldz/<source>/<dataset>/load_date=<date>/` with a stamped `load_date` column (see `scripts/seed-samples.sh`), add a `raw_ldz` view in `starrocks-init.sh` (views can only be created once files exist), add it to the dbt sources. |
| New dbt project | In platform-dags: `dbt/<name>/` with its own `profiles.yml` and a DAG `dags/dbt_<name>.py` + `.md` (its `dags/README.md`). Here: a Ranger policy if it writes outside `warehouse`. |
| Airflow access per group | Keycloak client roles of `airflow` per group in `realm-*.yaml`. Permissions are created by the `airflow-keycloak-authz` PostSync Job. |
| DAGs and dbt models | platform-dags; Airflow git-syncs its branch `deploy/dev` (main + dbt manifest, written by its CI). |
| Airflow pools | `manifests/airflow/airflow-pools-configmap.yaml` (`pools.json`); the `airflow-pools` PostSync Job imports it on every change. |
| Backups, restore | Section 9. |
| Bucket lifecycle rules (expiry) | `manifests/storage/<bucket>-lifecycle.json` + the ConfigMap list in `manifests/storage/kustomization.yaml`; applied by the `silo-bucket-lifecycle` PostSync Job. |

### Keycloak realm (`manifests/keycloak/realm-<realm>.yaml`)

The realm definition in code: everything about SSO **except the people**. The file name carries the realm's name.

| Section | Defines |
|---|---|
| top (`realm`, `enabled`, `sslRequired`, `bruteForceProtected`, ...) | the realm and its security settings |
| `groups` | `platform-admins`, `data-engineers`, `analysts`, and what each gets in services (`clientRoles` for Airflow, `attributes` such as the Silo `policy`) |
| `roles.client.airflow` | the role names Airflow's auth manager looks for (`Viewer` ... `SuperAdmin`) |
| `clientScopes` | the `groups` scope: puts a `groups` claim in every token (ArgoCD, Ranger, Silo, ... read it) |
| `clients` | one OIDC client per service (redirect URLs, allowed flows, extra claims), plus `starrocks-cli` (SQL tokens, device flow) and `ranger-usersync` (machine account) |
| `users` | **only** service accounts (`service-account-ranger-usersync` and its read-only role), never people |

- **No secrets in it:** client secrets are written `$(env:<CLIENT>_CLIENT_SECRET)` and filled in at run time from
  Vault (`keycloak/clients/<name>`) through the Secret `keycloak-client-secrets` (`manifests/keycloak/secrets.yaml`).
- **How it is applied:** every sync of `manifests-keycloak` runs the PostSync Job `keycloak-config-cli`
  (`config-cli-job.yaml`). It logs in with the Keycloak admin, substitutes the secrets and makes Keycloak match the
  file. It imports every file of the ConfigMap built in `kustomization.yaml` (`IMPORT_FILES_LOCATIONS=/config/*`),
  on every run (import cache off, so rotated client secrets get through).
- **Groups are fully managed** (`IMPORT_MANAGED_GROUP=full`): a group removed from the file is deleted in Keycloak.
- **Don't change in the console** what the file defines (clients, groups, realm settings): the next sync overwrites
  it. The console is for people only ([bootstrap/README.md](bootstrap/README.md#add-a-person)).

When to edit it (PR → merge → ArgoCD applies it):

- **New service with SSO:** add a client (copy a similar one); its secret: a line in `bootstrap/vault-init.sh`
  (`keycloak/clients/<name>`), `make vault-init`, and the env key in the `keycloak-client-secrets` ExternalSecret.
- **Change what a group gets in a service:** the group's `clientRoles` / `attributes`.
- **New group:** add it here, then grant it access in each service (Ranger policies, ArgoCD RBAC, Airflow roles).

**Rename the platform's realm** (e.g. a new installation): every service is configured for **one** realm, so rename
it instead of copying it.

1. Rename the file to `realm-<new>.yaml` and set `realm: <new>` in it.
2. `kustomization.yaml`: the ConfigMap `name` and `files`; `config-cli-job.yaml`: the ConfigMap volume name.
3. Every reference to the realm: the `<realm>` row of section 0 lists them
   (`git grep -n 'realms/<old>\|realm: <old>\|realm=<old>\|KEYCLOAK_REALM'`).
4. PR, merge. The old realm is not deleted automatically: remove it in the console once nothing uses it. People are
   per realm: re-create them in the new one.

**Add a second realm** (another team, tenant or app with its own users). The platform's UIs keep using `<realm>`; a
second realm is a separate set of users, groups and clients.

1. Copy the file to `realm-<new>.yaml`, set `realm: <new>`, keep only the groups and clients it needs (the file is
   the truth: what stays is what exists).
2. Give its clients **their own secrets**: new env names (`$(env:<NEW>_<CLIENT>_CLIENT_SECRET)`), new Vault paths in
   `vault-init.sh` (e.g. `keycloak/clients/<new>-<client>`), the env keys in the `keycloak-client-secrets`
   ExternalSecret, then `make vault-init`. Never reuse another realm's secret.
3. Add the file to the ConfigMap in `kustomization.yaml` (`files: [realm-<realm>.yaml, realm-<new>.yaml]`); the Job
   needs no change.
4. PR, merge; the next sync creates the realm. Add its people in the console (switch the realm selector to it).

### Data access: Ranger + StarRocks

StarRocks authorizes every statement with **Apache Ranger** (fe.conf `access_control = ranger`; external catalogs
`"catalog.access.control" = "ranger"`). Ranger service `starrocks_dev`, policies from Git:

| Who | Access |
|---|---|
| `platform-admins`, native `root` | everything (all catalogs, system, storage volumes, ...) |
| native `dbt` (Airflow/Cosmos) | read `raw_olist`, `default_catalog.raw_ldz`; everything in `warehouse` |
| `data-engineers` | read every table and view (incl. `raw_ldz`); no writes |
| `analysts` | read `warehouse.cube` and `warehouse.rpt` only |

- **Change a policy:** edit `.charts/ranger/files/policies/*.json`, PR, merge. ArgoCD syncs `ranger`; the
  `ranger-init` PostSync Job creates/updates policies by name and **deletes policies not in Git** (UI edits are
  overwritten). The FE polls Ranger every 30 s. Ranger allows each access type only on one resource level (`usage`:
  catalog, `create table`: database, `insert`/`delete`/`drop`: table, `select`: column or view) and rejects two
  policies with identical resources, so add principals to the existing policy instead of copying it.
- **Users and groups** come from Keycloak: CronJob `ranger-usersync` (every 15 min) mirrors users, groups and
  memberships into Ranger; the FE plugin reads memberships from Ranger's userstore. Adding a person to a Keycloak
  group gives SQL access within ~15 min (now: `kubectl -n ranger create job --from=cronjob/ranger-usersync
  usersync-now`). It never deletes Ranger users; leavers lose their memberships.
- **SQL login (people):** Keycloak username + a Keycloak token as credential, over TLS (*SQL clients* below).
  `root` and `dbt` are native users (`authentication_chain = native,keycloak_jwt,keycloak`).
- **Audit:** the plugin writes decisions as JSON lines to `/opt/starrocks/fe/log/ranger-audit/starrocks_ranger_audit.log`
  in the FE pod (`"result":0` = denied).
- **Ranger UI** (`/ranger`, admin network): break-glass `admin` only; look, don't edit: Git is the source of truth.
- **Plugin account:** the FE downloads policies and the userstore as internal Ranger user `starrocks-plugin`
  (Vault `ranger/plugins`, kept in sync by `ranger-init`).

#### SQL clients (DBeaver, mysql, Python)

StarRocks checks the Keycloak token **when a connection opens**; an open connection keeps working after the token
expires. Tokens are short-lived (5 minutes), so keep the token file fresh with the watcher:

```bash
PEPPER_CA=<root-ca.crt> scripts/starrocks-token.sh --watch        # log in once in the browser, leave it running
# or in the background:
PEPPER_CA=<root-ca.crt> nohup scripts/starrocks-token.sh --watch > ~/.starrocks/watch.log 2>&1 &
```

It writes `~/.starrocks/token` (mode 0600) and renews it shortly before it expires, until you stop it or your Keycloak
session ends (realm idle/max limits, at most ~10 hours): then it exits with "Keycloak session ended" and you run it
again. Without `--watch` it writes one token (connect within 5 minutes). It needs `bash`, `curl`, `python3` (on
Windows: WSL or Git Bash). `PEPPER_CA` is only needed if the root CA is not in the system trust store.

**DBeaver** (needs MySQL Connector/J **9.1+**: *Database → Driver Manager → MySQL → Libraries*, update to 9.x):

| Tab | Setting |
|---|---|
| Main | Host `<host>`, port `9030`, database empty; *Database Native*, username = your Keycloak username, password empty |
| SSL | Use SSL, Require SSL, Verify server certificate; CA certificate = the platform root CA (`bootstrap/ca/*.crt`) |
| Driver properties | `sslMode` = `VERIFY_IDENTITY`; `idTokenFile` = full path of the token file (e.g. `/home/<you>/.starrocks/token`) |

If the driver reports that `authentication_openid_connect_client` is not supported, it is older than 9.1; on 9.x add
the driver property `authenticationPlugins` = `com.mysql.cj.protocol.a.authentication.AuthenticationOpenidConnect`.

**mysql 9.2+:** `mysql -h <host> -P 9030 -u <you> --ssl-mode=VERIFY_IDENTITY --ssl-ca=<root-ca.crt>
--authentication-openid-connect-client-id-token-file=$HOME/.starrocks/token`.
**Python (mysql-connector-python 9.x):** `mysql.connector.connect(host=..., port=9030, user=..., ssl_ca=...,
ssl_verify_identity=True, openid_token_file=...)`.

Querying: DBeaver's tree shows StarRocks' default catalog only (`raw_ldz`); use full names for the others
(`warehouse.rpt.<table>`, `` warehouse.`cube`.<table> ``) or `set catalog warehouse;`. What you can read depends on
your group (table above).

| Problem | Cause |
|---|---|
| "connection is insecure" / SSL errors | SSL not enabled, or wrong CA file |
| Access denied for user | token expired (watcher not running?) or the user is not in Ranger yet (usersync, ~15 min) |
| Timeout | not on `<admin-cidr>`, or `<host>` does not resolve to the node |

---

## 8. CI (`.github/workflows/infra-pr.yml`)

Runs on every PR and on `main`. All jobs are required by branch protection.

| Job | Checks | Run locally |
|---|---|---|
| `charts-verify` | `.charts/` exactly matches `charts.lock.yaml` | `scripts/vendor-charts.sh && git status --porcelain .charts` |
| `lint-template` | `helm lint`/`template` of every chart with values; kustomize build of `manifests/`; every image from `ghcr.io/<org>/`; kubeconform | `scripts/render-charts.sh && scripts/render-manifests.sh && scripts/check-images.sh` |
| `gitleaks` | no secrets in the PR's commits | `docker run --rm -v "$PWD:/repo" -w /repo ghcr.io/gitleaks/gitleaks:v8.30.1 dir . --config .gitleaks.toml` |
| `hosts` | `values/` references no host other than `<host>` (cluster-internal names allowed) | `scripts/check-hosts.sh` |

Conventions: small commits, one concern each, conventional messages (`feat(polaris): ...`, `fix(...)`, `chore(...)`);
rebase-merge (linear history). CODEOWNERS covers `values/` and `.charts/`.

---

## 9. Backups and restore

### What is backed up

| What | How | Where | Kept |
|---|---|---|---|
| Postgres: `airflow`, `polaris`, `ranger`, `keycloak`, `sample_olist` | CronJob `pg-dump-nightly` (02:00 UTC), plain `pg_dump --no-owner`, gzip | `s3://backups/postgres/<db>/<yyyy-mm-dd>.sql.gz` | 7 days (bucket lifecycle rule) |
| Vault (every secret of the platform) | CronJob `vault-snapshot-nightly` (02:15 UTC, namespace `vault`), raft snapshot | `s3://backups/vault/<yyyy-mm-dd>.snap` | 30 days |
| Vault, **off the cluster** | `make -C bootstrap vault-backup` (by hand, e.g. weekly and after secret changes) | `bootstrap/vault-snapshots/` on the node (gitignored), then **your password manager / another machine** | you decide |

- **Access:** only the Silo users `pg-backup` and `vault-backup` (Vault `silo/<user>`, policy `backup-write`) write
  there: upload and read, **no delete**. A leaked key can add files but never destroy backups; old files expire
  through the lifecycle rules (`manifests/storage/backups-lifecycle.json`; change `Days` there, the
  `manifests-storage` app applies it). No other service user can read or change `backups`.
- **Vault snapshots** are taken with the Kubernetes auth role `vault-snapshot`, whose policy allows reading
  `sys/storage/raft/snapshot` and nothing else. A snapshot is encrypted with Vault's own keys: **without the unseal
  key of this Vault (`bootstrap/.vault-keys.json`) it is useless**, and with it, it is every secret. Keep both, but
  apart (snapshot copies may live on another machine; the key only in the password manager).
- **Why the off-cluster copy matters:** the S3 key needed to fetch a snapshot from `s3://backups` is itself stored
  in Vault. After losing the cluster, only a copy outside it helps.
- **Run a backup now:** Postgres `kubectl -n platform-db create job --from=cronjob/pg-dump-nightly pgdump-now`;
  Vault `kubectl -n vault create job --from=cronjob/vault-snapshot-nightly vault-snapshot-now` (S3) or
  `make -C bootstrap vault-backup` (local file). A second run on the same day replaces that day's S3 file.
- **Not backed up (know the limits):**
  - Everything lives on the one node: Silo stores the dumps on the same disk as Postgres. Losing the disk or the
    machine loses both. For real disaster recovery, copy `s3://backups` to storage outside the node.
  - Granularity is one day: a restore loses what changed since the last dump.
  - Silo's other buckets (Iceberg warehouse, landed files) and StarRocks metadata are not backed up. The warehouse
    can be rebuilt by dbt from the sources and landed files; landed files themselves only exist in `ldz`.

### Check that backups restore (do it monthly, and after changing the backup job)

`scripts/pg-restore-check.sh [--date yyyy-mm-dd] [<db> ...]` restores each dump (newest by default) into a scratch
database next to the real one, compares tables and row counts with the live database, and drops the scratch
database. It only reads the real databases. Example result:

```
airflow       dump 2026-11-29: restored OK, tables 68/68, rows 1009 (live now 1009)
sample_olist  dump 2026-11-29: restored OK, tables 9/9, rows 1550922 (live now 1550922)
```

Row counts differ a little for busy databases (the dump is from last night); a missing table or a failed restore
makes the script exit 1.

Vault: `scripts/vault-restore-check.sh [<snapshot file>]` (default: the newest file from `make vault-backup`) starts
a temporary Vault in namespace `vault-restore-check`, restores the snapshot, unseals it with the live Vault's key,
and compares every secret path and a checksum of its content with the live Vault (prints counts only). Then it
deletes the namespace. Expect `identical content: N` = all paths; paths rotated since the snapshot are listed.

### Restore a database

`scripts/pg-restore.sh <db> [--date yyyy-mm-dd] --yes` replaces a database with a backup, without dropping anything:

1. restores the dump into a new database `<db>_restore`, as `<db>`'s owner role (the application keeps owning its
   tables);
2. disconnects every client of `<db>`;
3. renames `<db>` → `<db>_before_restore_<yyyymmddhhmm>` and `<db>_restore` → `<db>`.

| Database | Used by | Notes |
|---|---|---|
| `airflow` | Airflow (`airflow` namespace) | pause DAGs first, so no runs write during the restore |
| `keycloak` | Keycloak | users, sessions, credentials of the realm |
| `polaris` | Polaris | Iceberg catalog metadata: must match the files in `s3://warehouse` |
| `ranger` | Ranger admin | policies come back from Git anyway (`ranger-init`); users from `ranger-usersync` |
| `sample_olist` | StarRocks `raw_olist` catalog | sample data: `make seed-samples` reloads it too |

- Services reconnect by themselves after the swap (tested with Ranger and StarRocks). Writes made between the dump
  and the swap are lost; to avoid writes *during* the restore, stop the users first. ArgoCD self-heal undoes
  `kubectl scale`, so for a planned restore pause the app's auto-sync (and root's) in the ArgoCD UI, or accept the
  short window.
- Afterwards: check the service, then drop the old copy (as the Postgres superuser):
  `kubectl -n platform-db exec platform-pg-1 -c postgres -- psql -c 'drop database <db>_before_restore_<stamp>'`.
- Going back: rename the databases the other way round (`alter database ... rename to ...`).

### Restore Vault (lost cluster or lost Vault data)

Restore Vault **before** anything else that needs secrets, and **instead of** letting `make vault-init` generate new
values (new random values would not match what the services and the restored databases still have). You need the
snapshot file and the old `.vault-keys.json`. These are the steps `scripts/vault-restore-check.sh` runs against its
temporary Vault:

1. Build up to Vault: `make cluster`, restore `bootstrap/ca/` from the password manager, `make ca` (keeps it),
   `make argocd`, `make root`. Wait for pod `vault-0` to run (uninitialised). **Do not run `make vault-init` yet.**
2. Initialise it with throw-away keys and restore the snapshot:
   ```bash
   kubectl -n vault exec -i vault-0 -- sh -c 'cat > /tmp/restore.snap' < vault-<stamp>.snap
   kubectl -n vault exec -it vault-0 -- sh
   vault operator init -key-shares=1 -key-threshold=1        # temporary key + token, only for the next 2 commands
   vault operator unseal <temporary key>
   VAULT_TOKEN=<temporary token> vault operator raft snapshot restore -force /tmp/restore.snap
   rm /tmp/restore.snap; exit
   ```
3. Put the old `.vault-keys.json` back into `bootstrap/` and run `make -C bootstrap vault-unseal`: Vault now has the
   snapshot's data, unseal key and root token.
4. `make -C bootstrap vault-init`: changes nothing that exists (it only adds what is missing and re-applies policies
   and roles), then ArgoCD continues with the waves. Restore the Postgres databases afterwards if needed.

---

## 10. Sample data

`make -C bootstrap seed-samples [LOAD_DATE=yyyy-mm-dd]` (default: today) needs a Kaggle credential on the machine
(`~/.kaggle/kaggle.json`, or `KAGGLE_USERNAME`+`KAGGLE_KEY`, or `KAGGLE_API_TOKEN`) and accepted dataset terms for
`olistbr/brazilian-ecommerce` and `olistbr/marketing-funnel-olist`. It reloads `sample_olist` (truncate + copy, safe
to re-run), lands the marketing CSVs in `ldz/olist_marketing/*/load_date=<date>/`, and re-syncs `starrocks-init` so the
`raw_ldz` views cover the new batch. Data licence: CC BY-NC-SA 4.0 (non-commercial); never bake it into an image.

---

## 11. Troubleshooting

| Symptom | Fix |
|---|---|
| Everything with secrets broken after a reboot | `make -C bootstrap vault-unseal` |
| Vault image changed but pod didn't restart | The chart uses `OnDelete`: `kubectl -n vault delete pod vault-0`, then `make vault-unseal`. |
| `make vault-init` refuses: "not initialised but .vault-keys.json exists" | The file belongs to an old Vault: move it aside (keep it until you're sure), re-run. |
| An app keeps retrying an old commit | A running sync doesn't switch commits. Cancel it: `kubectl -n argocd exec argocd-application-controller-0 -- argocd app terminate-op argocd/<app> --core`; auto-sync then starts on `main`. |
| A PostSync hook never ran | The app contains only hooks (section 5, *Init / bootstrap Jobs*). Add the hook's input as a ConfigMap to the app. |
| Rotated a Keycloak client secret, service still gets 401 | Re-sync `manifests-keycloak` (keycloak-config-cli writes client secrets only during a sync; its import cache is disabled so it always applies). |
| ExternalSecret stuck in error after Vault was sealed | `kubectl -n <ns> annotate externalsecret <name> force-sync=$(date +%s) --overwrite` |
| A new pod can't reach Postgres for a few seconds | Expected (NetworkPolicy start-up delay); clients must retry. |
| Pods crash-loop on liveness right after a reboot | Cold start: every service starts at once. Give the probe more time (`initialDelaySeconds`, `failureThreshold`), as done for Polaris. |
| `ImagePullBackOff` with `lookup ghcr.io: Try again` | Transient DNS on the node; kubelet retries by itself. Persistent: check the node's DNS and `make registry`. |
| `/silo` blank page | Use `/silo/` (Traefik redirects); the console only works with the trailing slash. |
| Admin route returns 403 | Your source address is outside `<admin-cidr>`; on the node itself, `<host>` must resolve to `<node-ip>`, not `127.0.0.1`. |
| `raw_ldz` filter/aggregation on a path column returns nothing | StarRocks 4.1.8 bug with `columns_from_path`; read `load_date` from the file (already done). |
| Airflow pods stuck in `wait-for-airflow-migrations` | Migrations run as an ArgoCD **Sync** hook (`migrateDatabaseJob.useHelmHooks: false`); re-sync the `airflow` app. |
| Airflow login loops / "Invalid redirect uri" | The api-server needs `--proxy-headers` (set in `values/base/airflow.yaml`). |
| Airflow user gets 403 everywhere | Check the `airflow-keycloak-authz` Job log: resource server and `Admin` permission must be AFFIRMATIVE; the user's group needs an `airflow` client role. |
| Airflow ↔ Keycloak 404 on token calls | `[keycloak_auth_manager] server_url` must end with `/`. |
| git-sync `Load key ... error in libcrypto` | The SSH key lost its final newline; the `airflow-git-sync` ExternalSecret re-adds it. |
| StarRocks FE crash-loops after a Ranger config change | Parse error in `ranger-starrocks-*.xml` (e.g. `--` inside an XML comment) hides the whole plugin config ("Ranger URL is null"). Check `fe.log` on the FE log volume. |
| `Access denied; you need ... privilege` in StarRocks | No policy matches: see the Ranger audit log, then the policy files. New group member: wait for `ranger-usersync` or run it now. |
| SQL client: `authentication_openid_connect_client cannot be loaded` / "connection is insecure" | Token logins need a MySQL OpenID Connect client **and** TLS (section 7, *SQL clients*). |
| Catalog secrets in FE logs | StarRocks 4.1.8 logs all catalog properties in plain text on `ALTER CATALOG` (and on journal replay): starrocks-init never alters catalogs; never do it by hand. Known limitations: `raw_ldz` view SQL (read-only `ldz-reader` key) is logged when views are created; `fe.audit.log` does not mask `iceberg.catalog.oauth2.credential` (once per catalog creation). Check: `scripts/check-fe-log-secrets.sh`. |
| SQL TLS certificate renewed but clients see the old one | The FE reads its keystore at start: `kubectl -n starrocks delete pod starrocks-fe-0` (yearly). |
| ArgoCD shows `ComparisonError` for a service | Its values files don't exist yet (service not built yet): deploys nothing, harmless. |
